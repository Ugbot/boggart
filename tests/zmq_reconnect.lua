-- tests/zmq_reconnect.lua -- sock:on_reconnect: libzmq remakes a dropped
-- connection by itself, and the socket's owner is told, once each time.
-- Run: boggart --eval tests/zmq_reconnect.lua
if not (zmq and zmq.built()) then
  io.write("zmq_reconnect: skipped (built with -DBOGGART_ZMQ=OFF)\n")
  return
end
local uv = require("uv")
local fails = 0
local function ck(c, msg) if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function spin(pred)
  local stop = uv.now() + 20000 -- a hang bound
  local t = uv.new_timer()
  t:start(10, 10, function() end)
  local done = pred()
  while not done and uv.now() < stop do uv.run("once"); uv.update_time(); done = pred() end
  t:stop(); t:close()
  return done
end

-- the peer: closed and bound again on the same address, which is a dropped
-- connection for whoever was connected to it
local peer, got, addr
local function open()
  local r = assert(zmq.socket("ROUTER"))
  local ok = r:bind(addr or "tcp://127.0.0.1:*")
  if not ok then r:close(); return false end -- the old listener is still closing
  addr = r:endpoint()
  r:on_message(function(f) got = f[#f] end)
  peer = r
  return true
end
ck(open(), "the peer listens")

local sock = assert(zmq.socket("DEALER", { identity = "w", reconnect_ivl = 20 }))
local told, whose = 0, nil
ck(sock:on_reconnect(function(s) told, whose = told + 1, s end), "on_reconnect is set before the first connection")
assert(sock:connect(addr))
assert(sock:send("one"))
ck(spin(function() return got == "one" end), "the first message arrives")
ck(told == 0, "the first connection is not a reconnection")

for i = 1, 3 do
  peer:close()
  ck(spin(open), "the peer listens again")
  ck(spin(function() return told == i end), "told of reconnection " .. i .. " (told " .. told .. ")")
end
ck(whose == sock, "the handler is given the socket")
assert(sock:send("two"))
ck(spin(function() return got == "two" end), "and the socket works on the new connection")

-- a handler that fails is reported and does not stop the next one
local n = 0
assert(sock:on_reconnect(function() n = n + 1; if n == 1 then error("first") end end))
for i = 1, 2 do
  peer:close()
  ck(spin(open), "the peer listens again")
  ck(spin(function() return n == i end), "a replaced handler is called (" .. n .. " of " .. i .. ")")
end
ck(told == 3, "and the one it replaced is not")

-- taken off, and closed from inside the handler
assert(sock:on_reconnect(nil))
peer:close(); ck(spin(open), "the peer listens again")
-- sent until one arrives: with no handler nothing says when the connection is back
ck(spin(function() sock:send("three"); return got == "three" end), "reconnected without a handler")
ck(n == 2, "a handler taken off is not called")
local closed = false
assert(sock:on_reconnect(function(s) s:close(); closed = true end))
peer:close(); ck(spin(open), "the peer listens again")
ck(spin(function() return closed end), "a handler may close its socket")
ck(sock:closed(), "which then is closed")
peer:close()

-- a handler that closes its socket may hold the last reference to it: the
-- loop, which still looks at the socket when the handler is back, keeps it
do
  local a, b = assert(zmq.socket("PAIR")), assert(zmq.socket("PAIR"))
  assert(a:bind("inproc://last-reference")); assert(b:connect("inproc://last-reference"))
  local weak = setmetatable({ b }, { __mode = "v" })
  local ran, held = false, nil
  b:on_message(function(_, s)
    s:close(); s = nil
    collectgarbage(); collectgarbage()
    ran, held = true, weak[1] ~= nil
  end)
  b = nil
  a:send("x")
  ck(spin(function() return ran end), "the handler that closes its socket ran")
  ck(held, "the socket is there until its handler is back")
  collectgarbage(); collectgarbage()
  ck(weak[1] == nil, "and is collected after it")
  a:close()
end

-- nothing here keeps the loop alive
for _ = 1, 20 do uv.run("nowait") end -- what was closed finishes closing
ck(not uv.loop_alive(), "no handle is left on the loop")

if fails > 0 then io.write("FAIL zmq_reconnect: " .. fails .. " check(s)\n"); os.exit(1) end
io.write("ok  zmq_reconnect: a remade connection is reported\n")
