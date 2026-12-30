-- control_ws: WebSocket routes on the serve listener (RFC 6455), driven by an
-- in-process Lua client over TCP and over a Unix socket. Covers the handshake,
-- echo of text/binary/fragmented messages, ping/pong, and every close path:
-- oversize 1009, unmasked 1002, revoked scoped token 1008, server stop 1001,
-- plus a tokenless upgrade that must be a 401 and never a 101.
local uv = require 'uv'

local function await(check, what)
  local deadline = uv.hrtime() + 5e9
  repeat
    uv.run('nowait')
    if check() then return end
    uv.sleep(1)
  until uv.hrtime() > deadline
  error('deadline: ' .. what)
end

-- The RFC's own worked example, so the accept value is checked against a
-- constant and not against a second implementation of the same hash.
local KEY, ACCEPT = 'dGhlIHNhbXBsZSBub25jZQ==', 's3pPLMBiTxaQ9kYGzzhZRbK+xOo='

local function frame(op, payload, opts)
  opts = opts or {}
  local fin = opts.fin == false and 0 or 0x80
  local n = #payload
  local masked = opts.unmasked and 0 or 0x80
  local head
  if n < 126 then head = string.char(fin | op, masked | n)
  elseif n <= 0xFFFF then head = string.char(fin | op, masked | 126) .. string.pack('>I2', n)
  else head = string.char(fin | op, masked | 127) .. string.pack('>I8', n) end
  if opts.unmasked then return head .. payload end
  local mask = { 0x12, 0x34, 0x56, 0x78 }
  local out = {}
  for i = 1, n do out[i] = string.char(payload:byte(i) ~ mask[(i - 1) % 4 + 1]) end
  return head .. string.char(table.unpack(mask)) .. table.concat(out)
end

-- Server frames out of a byte buffer: { op=, data= } list, and what is left.
local function parse_frames(buf)
  local frames, pos = {}, 1
  while #buf - pos + 1 >= 2 do
    local b1, b2 = buf:byte(pos, pos + 1)
    assert(b2 & 0x80 == 0, 'server frames are never masked')
    local n, hdr = b2 & 0x7F, 2
    if n == 126 then
      if #buf - pos + 1 < 4 then break end
      n = string.unpack('>I2', buf, pos + 2); hdr = 4
    elseif n == 127 then
      if #buf - pos + 1 < 10 then break end
      n = string.unpack('>I8', buf, pos + 2); hdr = 10
    end
    if #buf - pos + 1 < hdr + n then break end
    frames[#frames + 1] = { op = b1 & 0x0F, fin = b1 & 0x80 ~= 0, data = buf:sub(pos + hdr, pos + hdr + n - 1) }
    pos = pos + hdr + n
  end
  return frames, buf:sub(pos)
end

local function client(target, path, headers)
  local c = { data = '', closed = false, frames = {}, rest = '' }
  local handle
  local function on_connect(err)
    assert(not err, err)
    handle:read_start(function(why, chunk)
      if why or not chunk then c.closed = true; if not handle:is_closing() then handle:close() end; return end
      c.data = c.data .. chunk
      if c.upgraded then
        local got; got, c.rest = parse_frames(c.rest .. chunk)
        for _, f in ipairs(got) do c.frames[#c.frames + 1] = f end
      end
    end)
    handle:write('GET ' .. path .. ' HTTP/1.1\r\nHost: ' .. target.host .. '\r\n' .. (headers or '') .. '\r\n')
  end
  if target.socket then
    handle = uv.new_pipe(false); handle:connect(target.socket, on_connect)
  else
    handle = uv.new_tcp(); handle:connect('127.0.0.1', target.port, on_connect)
  end
  c.handle = handle
  await(function() return c.data:find('\r\n\r\n', 1, true) or c.closed end, 'response head for ' .. path)
  local head_end = c.data:find('\r\n\r\n', 1, true)
  c.head = head_end and c.data:sub(1, head_end + 3) or c.data
  c.status = tonumber(c.head:match('^HTTP/1%.1 (%d+)'))
  if c.status == 101 then
    c.upgraded = true
    local got; got, c.rest = parse_frames(c.data:sub(head_end + 4))
    for _, f in ipairs(got) do c.frames[#c.frames + 1] = f end
  end
  function c.send(bytes) handle:write(bytes) end
  function c.next_frame(what)
    await(function() return #c.frames > 0 end, what)
    return table.remove(c.frames, 1)
  end
  function c.close_code(what)
    local f = c.next_frame(what)
    assert(f.op == 8, what .. ': expected a close frame, got op ' .. f.op)
    return string.unpack('>I2', f.data), f.data:sub(3)
  end
  return c
end

local UPGRADE = 'Upgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n'
  .. 'Sec-WebSocket-Key: ' .. KEY .. '\r\nSec-WebSocket-Version: 13\r\n'

local TOKEN = 'listener-token-0123456789'
local revoked = {}
local LIMIT
local events = {}
local server
local function route(req)
  if req.path == '/ws' then
    return 'websocket', function(kind, id, data, binary)
      events[#events + 1] = { kind = kind, id = id, data = data, binary = binary, token_id = req.token_id }
      if kind == 'message' then assert(server:ws_send(id, data, binary)) end
    end
  end
  return 404, '{}'
end

local function suite(target, label)
  events = {}
  -- an upgrade with no token is refused before any route runs
  if target.token then
    local anon = client(target, '/ws', UPGRADE)
    assert(anon.status == 401, label .. ': tokenless upgrade is 401, got ' .. tostring(anon.status))
    assert(not anon.data:find(' 101 ', 1, true) and #events == 0, label .. ': no 101 and no handler call')
    local wrong = client(target, '/ws?token=nope', UPGRADE)
    assert(wrong.status == 401, label .. ': wrong query token is 401')
  end
  local auth = target.token and ('Authorization: Bearer ' .. TOKEN .. '\r\n') or ''

  -- a non-upgrade request to a websocket route is told how to upgrade
  local plain = client(target, '/ws', auth)
  assert(plain.status == 426 and plain.head:find('Sec-WebSocket-Version: 13', 1, true), label .. ': plain GET is 426')

  -- handshake + echo
  local ws = client(target, '/ws', auth .. UPGRADE)
  assert(ws.status == 101, label .. ': upgrade answered 101, got ' .. tostring(ws.status))
  assert(ws.head:find('Sec-WebSocket-Accept: ' .. ACCEPT, 1, true), label .. ': RFC accept key')
  await(function() return #events >= 1 end, 'open event')
  assert(events[1].kind == 'open' and server:ws_clients() == 1, label .. ': open event and one client')
  ws.send(frame(1, 'hello'))
  local f = ws.next_frame('text echo'); assert(f.op == 1 and f.data == 'hello', label .. ': text echo')
  ws.send(frame(2, '\0\1\2\255'))
  f = ws.next_frame('binary echo'); assert(f.op == 2 and f.data == '\0\1\2\255', label .. ': binary echo')
  -- a fragmented message with a ping between the fragments arrives whole
  ws.send(frame(1, 'frag', { fin = false }) .. frame(9, 'pp') .. frame(0, 'mented'))
  f = ws.next_frame('pong'); assert(f.op == 10 and f.data == 'pp', label .. ': ping answered with pong')
  f = ws.next_frame('reassembled'); assert(f.op == 1 and f.data == 'fragmented', label .. ': reassembled')
  local big = string.rep('z', 70000)  -- 64-bit length form
  ws.send(frame(2, big))
  f = ws.next_frame('large echo'); assert(f.data == big, label .. ': 64-bit length echo')
  -- client-initiated close is echoed with its code
  ws.send(frame(8, string.pack('>I2', 1000)))
  assert(ws.close_code('client close') == 1000, label .. ': close echoed')
  await(function() return events[#events].kind == 'close' end, 'close event')
  assert(events[#events].data == 1000, label .. ': close event carries the code')

  -- oversize message -> 1009, before its payload is buffered
  local over = client(target, '/ws', auth .. UPGRADE)
  over.send(frame(1, string.rep('x', LIMIT + 1)))
  assert(over.close_code('oversize') == 1009, label .. ': oversize is 1009')

  -- unmasked client frame -> 1002
  local bare = client(target, '/ws', auth .. UPGRADE)
  bare.send(frame(1, 'hi', { unmasked = true }))
  assert(bare.close_code('unmasked') == 1002, label .. ': unmasked is 1002')

  -- invalid UTF-8 text -> 1007
  local bad = client(target, '/ws', auth .. UPGRADE)
  bad.send(frame(1, '\xff\xfe'))
  assert(bad.close_code('utf8') == 1007, label .. ': invalid UTF-8 is 1007')

  -- a socket opened with a scoped token closes 1008 when the token is revoked
  if target.token then
    local scoped = client(target, '/ws?token=scoped-secret', UPGRADE)
    assert(scoped.status == 101, label .. ': scoped token in the query upgrades')
    await(function()
      for _, e in ipairs(events) do if e.kind == 'open' and e.token_id == 'tok1' then return true end end
    end, 'scoped open carries req.token_id')
    local other = client(target, '/ws', auth .. UPGRADE)
    assert(table.concat(server:open_tokens(), ' ') == 'tok1', label .. ': the token with a socket open is named, once')
    revoked.tok1 = true
    assert(server:ws_revoke('tok1') == 1, label .. ': revoke closes exactly the scoped socket')
    assert(scoped.close_code('revoke') == 1008, label .. ': revoked token is 1008')
    await(function() return scoped.closed end, 'revoked socket closed')
    assert(#server:open_tokens() == 0, label .. ': and then no longer')
    assert(server:ws_clients() == 1, label .. ': the listener-token socket survives')
    other.send(frame(8, string.pack('>I2', 1000))); other.close_code('other close')
    local again = client(target, '/ws?token=scoped-secret', UPGRADE)
    assert(again.status == 401, label .. ': a revoked token cannot reopen')
    revoked.tok1 = nil
  end

  -- stop: every open socket is told 1001
  local last = client(target, '/ws', auth .. UPGRADE)
  await(function() return server:ws_clients() == 1 end, 'one client before stop')
  server:stop()
  assert(last.close_code('stop') == 1001, label .. ': stop is 1001')
  await(function() return last.closed end, 'closed after stop')
end

LIMIT = 100000  -- above 65535 so the 64-bit length form is exercised
local function verify(bearer)
  if bearer == 'scoped-secret' and not revoked.tok1 then return 'tok1', 'read' end
end

assert(not pcall(serve.listen, { host = '127.0.0.1', port = 0, token = TOKEN, handler = route, ws_max_message = 0 }),
  'ws_max_message is bounded')

server = assert(serve.listen { host = '127.0.0.1', port = 0, token = TOKEN, handler = route,
  ws_max_message = LIMIT, verify = verify })
suite({ port = server:port(), host = '127.0.0.1:' .. server:port(), token = true }, 'tcp')

-- Unix socket, no token (a private socket is authenticated by its owner).
if package.config:sub(1, 1) ~= '\\' then
  local dir = dofile('tests/scratch_guard.lua').dir('ws')
  local path = dir .. '/control.sock'
  server = assert(serve.listen { socket = path, handler = route, ws_max_message = LIMIT })
  suite({ socket = path, host = 'localhost' }, 'uds')
  uv.run('nowait')
  assert(uv.fs_rmdir(dir))
end

print('control_ws: handshake, echo (text/binary/fragmented/64-bit), ping/pong, 1009, 1002, 1007, 401 not 101, revoke 1008, stop 1001, over TCP and UDS')
return 0
