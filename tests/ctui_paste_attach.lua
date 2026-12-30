-- tests/ctui_paste_attach.lua -- BMUX-219, the cTUI half of #6262: in the real
-- `boggart --tui`, a bracketed paste over 32 KiB becomes a file attachment
-- chip instead of composer text. Backspace on an empty prompt drops the last
-- chip; Enter sends the prompt with the file stored 0700 under
-- $BOGGART_HOME/attachments/tui and the model receives its path and text,
-- while the transcript shows the chip name, not the paste. A paste of exactly
-- 32 KiB stays inline.
if package.config:sub(1, 1) == '\\' then return 0 end
local uv = require 'uv'; local terminal = require 'terminal'; local json = require 'json'
local P = require 'tui.pasteattach'

-- the pure part first
do
  local st = { entries = {} }
  assert(P.paste(st, string.rep('a', 32768)) == false, '32 KiB exactly is text')
  assert(P.paste(st, string.rep('b', 32769)) == true and #st.attachments == 1, 'one byte more is a chip')
  assert(P.chip_text(st):find('[paste-1.txt 33 KiB]', 1, true), P.chip_text(st))
  assert(P.paste(st, string.rep('c', 1024 * 1024 + 1)) == true and #st.attachments == 1
    and st.entries[#st.entries].role == 'error', 'over 1 MiB is refused with a message')
  assert(P.remove_last(st) == 'paste-1.txt' and P.chip_text(st) == nil, 'backspace drops the chip')
  assert(P.remove_last(st) == nil, 'nothing left to drop')
  local full, shown = P.take(st, 'plain')
  assert(full == 'plain' and shown == 'plain', 'no attachments: the prompt as typed')
end

-- BMUX-312: these pastes belong to no thread, so take() ages them out itself
do
  local saved = bog.userdir
  local home = assert(uv.fs_mkdtemp(sys.tmpdir()..'/t15-ctui-prune-XXXXXX'))
  bog.userdir = home
  local A = require 'threadattach'
  assert(sys.mkdir_p(home .. '/attachments/tui'))
  local old = home .. '/attachments/tui/' .. (os.time() - A.UNOWNED_KEEP_S - 10) .. '-1-paste-1.txt'
  local w = assert(io.open(old, 'wb')); w:write('old'); w:close()
  local st = { entries = {} }
  P.paste(st, string.rep('d', 32769))
  local full = P.take(st, 'hi')
  local fresh = full:match('at (/[^\n]-attachments/tui/[^\n:]+):')
  assert(io.open(old, 'rb') == nil, 'a paste past UNOWNED_KEEP_S is pruned on the next send')
  local fh = assert(io.open(fresh, 'rb'), 'the paste just sent is kept'); fh:close()
  os.remove(fresh); os.remove(home .. '/attachments/tui'); os.remove(home .. '/attachments'); os.remove(home)
  bog.userdir = saved
end

-- with no data directory a paste is refused, never written into the project
do
  local saved = bog.userdir
  bog.userdir = nil
  local st = { entries = {} }
  P.paste(st, string.rep('e', 32769))
  local full, why = P.take(st, 'hi')
  bog.userdir = saved
  assert(full == nil and tostring(why):find('data directory', 1, true), 'no data directory: refused, with the reason')
  assert(P.chip_text(st) ~= nil, 'and the chip is kept')
end

local dir = assert(uv.fs_mkdtemp(sys.tmpdir()..'/t15-ctui-paste-XXXXXX'))
assert(uv.fs_mkdir(dir .. '/home', 448)); assert(uv.fs_mkdir(dir .. '/work', 448))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local f = assert(io.open(dir .. '/script.json', 'w'))
f:write(json.encode({ { text = 'read the paste' }, { text = 'small one' } }))
f:close()
local srv = io.popen(string.format('python3 %q %q 60 %q', uv.cwd() .. '/tests/fixtures/http/messages_server.py',
  dir .. '/requests.jsonl', dir .. '/script.json'), 'r')
local port = tonumber(srv:read('l'))
assert(port, 'stand-in model started')

local child
local function pump() uv.run('nowait'); if child then child:events(); child:replies() end end
local function screen()
  local out = {}; local _, rows = child:geometry()
  for y = 1, rows do for _, c in ipairs(child:row(y).cells) do if c.width > 0 then out[#out + 1] = c.text end end; out[#out + 1] = '\n' end
  return table.concat(out)
end
-- A deadline only bounds a failure; a passing run leaves as soon as check
-- holds, so it is sized for a loaded machine, not a quiet one (BTEST-40).
local function await(check, label)
  local deadline = uv.hrtime() + 60e9
  repeat pump(); if check() then return end; uv.sleep(10) until uv.hrtime() > deadline
  error((label or 'deadline') .. '\n' .. screen())
end
local function requests()
  local out = {}
  local fh = io.open(dir .. '/requests.jsonl', 'r')
  if not fh then return out end
  for line in fh:lines() do local okj, v = pcall(json.decode, line); if okj then out[#out + 1] = v end end
  fh:close()
  return out
end
local function last_user_text(req)
  local body = req.body or req
  local msgs = body.messages or {}
  local m = msgs[#msgs]
  if not m then return '' end
  if type(m.content) == 'string' then return m.content end
  local parts = {}
  for _, b in ipairs(m.content or {}) do if b.type == 'text' then parts[#parts + 1] = b.text end end
  return table.concat(parts, '\n')
end
local function paste(text) child:write('\27[200~' .. text .. '\27[201~') end

local big = string.rep('line of a pasted log\n', 2000) -- 42000 bytes
local ok, why = xpcall(function()
  child = assert(terminal.open{ cmd = uv.exepath(), args = { '--tui', '--model', 'claude-test-local' }, cwd = dir .. '/work',
    cols = 120, rows = 30, history = 0,
    env = { 'HOME=' .. dir .. '/home', 'BOGGART_HOME=' .. dir .. '/home/.boggart', 'TERM=xterm-256color',
      'ANTHROPIC_API_KEY=test-key', 'ANTHROPIC_BASE_URL=http://127.0.0.1:' .. port, 'PATH=' .. (os.getenv('PATH') or '') } })
  await(function() return screen():find('boggart', 1, true) ~= nil or screen():find('%S') ~= nil end, 'the cTUI drew')
  -- The cTUI turns on bracketed paste as it puts the tty in raw mode. A paste
  -- written before that met a canonical-mode tty, which keeps only a line's
  -- worth of a 42 KiB write, so the chip never came; a fixed 300 ms nap was
  -- not enough on a loaded machine (BTEST-40).
  await(function() return child:input_state().bracketed_paste end, 'the cTUI took the tty raw')
  -- a big paste is a chip, not composer text; backspace drops it; paste again
  paste(big)
  await(function() return screen():find('[paste-1.txt 42 KiB]', 1, true) ~= nil end, 'the chip is drawn')
  assert(not screen():find('line of a pasted log', 1, true), 'the paste is not in the composer')
  child:write('\127')
  await(function() return not screen():find('paste-1.txt', 1, true) end, 'backspace dropped the chip')
  paste(big)
  await(function() return screen():find('[paste-2.txt 42 KiB]', 1, true) ~= nil end, 'a second chip')
  child:write('look at this\r')
  await(function() return #requests() >= 1 end, 'the prompt reached the model')
  local sent = last_user_text(requests()[1])
  assert(sent:find('look at this', 1, true), 'the typed text is sent')
  assert(sent:find('pasted into the composer, stored outside the project', 1, true), 'the attachment heading: ' .. sent:sub(1, 400))
  assert(sent:find('<attachment name="paste-2.txt">', 1, true) and sent:find('line of a pasted log', 1, true),
    'the paste text rides inline')
  local path = sent:match('at (/[^\n]-paste%-2%.txt)')
  assert(path and path:find(dir .. '/home/.boggart/attachments/tui/', 1, true), 'the stored path: ' .. tostring(path))
  local st = assert(uv.fs_stat(path), 'the stored file exists')
  assert(st.size == #big, 'the whole paste is stored')
  local dst = assert(uv.fs_stat(dir .. '/home/.boggart/attachments/tui'))
  assert(dst.mode % 512 == 448, 'the attachments directory is 0700: ' .. string.format('%o', dst.mode % 512))
  await(function() return screen():find('read the paste', 1, true) ~= nil end, 'the reply shows')
  assert(screen():find('[attached: paste-2.txt (42 KiB)]', 1, true), 'the transcript shows the chip name')
  assert(not screen():find('paste-2.txt 42 KiB]', 1, true), 'the chip row cleared once sent')
  -- exactly 32 KiB stays inline: it is in the next prompt as plain text
  paste(string.rep('z', 32768))
  await(function() return screen():find('zzzzzzzz', 1, true) ~= nil end, 'the 32 KiB paste reached the composer')
  assert(not screen():find('[paste-', 1, true), 'no chip for 32 KiB')
  child:write('\r')
  await(function() return #requests() >= 2 end, 'the second prompt reached the model')
  local sent2 = last_user_text(requests()[2])
  assert(sent2:find(string.rep('z', 32768), 1, true) and not sent2:find('<attachment', 1, true), 'inline text, no attachment')
end, debug.traceback)
if child then
  child:write('\4'); pcall(child.write, child, '\4')
  local deadline = uv.hrtime() + 3e9
  while uv.hrtime() < deadline and not child:process_state().exited do uv.run('nowait'); uv.sleep(20) end
  child:close()
end
os.execute(string.format('curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1', port))
srv:close()
os.execute('rm -rf ' .. q(dir))
assert(ok, why)
print('ctui_paste_attach: chip, removal, stored 0700 file, path and text in the prompt, 32 KiB inline pass')
return 0
