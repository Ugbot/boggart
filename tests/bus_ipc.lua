-- bus_ipc.lua -- the ipc:// transport (src/lbus_ipc.c): boggart processes on
-- one host exchange pub/sub and work-queue messages through the same bus API
-- they use in-process, and a peer or broker crash does not wedge the rest.
-- The other processes are tests/fixtures/bus_ipc_peer.lua.
local uv = require("uv")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

if package.config:sub(1, 1) == "\\" then
  io.write("SKIP: ipc:// is unix sockets + flock; not on Windows\n")
  os.exit(77)
end

-- Short path: a unix socket path is capped near 104 bytes.
local dir = "/tmp/bog-ipc-" .. tostring(uv.os_getpid())
sys.mkdir_p(dir)

-- The transport never holds the loop open, so this test keeps it alive the
-- way a scheduler would; without it the reconnect timer could not fire while
-- no child process handle is live.
local keepalive = uv.new_timer()
keepalive:start(1000, 1000, function() end)

local function wait(cond, secs)
  local deadline = uv.hrtime() + (secs or 10) * 1e9
  while uv.hrtime() < deadline do
    if cond() then return true end
    uv.run("nowait")
    uv.sleep(2)
  end
  return cond() and true or false
end

local kids = {}
local function spawn(ep, name)
  local k = { name = name }
  k.handle, k.pid = uv.spawn(uv.exepath(), {
    args = { "--eval", "tests/fixtures/bus_ipc_peer.lua", "--", ep, name },
    stdio = { nil, 1, 2 },
  }, function(code) k.exited = true; k.code = code; k.handle:close() end)
  assert(k.handle, k.pid)
  kids[#kids + 1] = k
  return k
end

local pongs, dones = {}, {}
local function has(list, v) for _, x in ipairs(list) do if x == v then return true end end return false end
bus.subscribe("ipc.pong", function(_, d) pongs[#pongs + 1] = d end)
bus.subscribe("ipc.done", function(_, d) dones[#dones + 1] = d end)

-- ---- this process is the broker; two peers join ----
local ep = "ipc://" .. dir .. "/a.sock"
local bad, err = bus.connect("tcp://nope")
ok(bad == nil and tostring(err):find("ipc://", 1, true), "a non-ipc endpoint is refused with a reason")
eq(bus.connect(ep, { topics = "ipc.*", queues = "ipc.q.*" }), "broker", "first process on the endpoint is the broker")
local again, err2 = bus.connect(ep)
ok(again == nil and tostring(err2):find("already joined", 1, true), "a second connect is refused")

local A = spawn(ep, "A")
ok(wait(function() return bus.ipc().peers == 1 end), "peer A connected")

bus.publish("ipc.ping", "p1")
ok(wait(function() return has(pongs, "A:p1") end), "pub/sub crosses: A answered the ping")

bus.push("ipc.q.work", "w1")
bus.push("ipc.q.work", "w2")
ok(wait(function() return has(dones, "A:w1") and has(dones, "A:w2") end),
   "work queue crosses: A pulled both items pushed here")
eq(bus.qlen("ipc.q.work"), 0, "the broker handed the items out, none left behind")

local back
ok(wait(function() back = back or bus.pull("ipc.q.back"); return back ~= nil end),
   "a peer push lands in the broker's queue")
eq(back, "A:hello", "the pushed item arrives intact")

-- not shared: a queue outside the pattern stays local
bus.push("local.only", "x")
eq(bus.pull("local.only"), "x", "an unshared queue is untouched by the transport")

local B = spawn(ep, "B")
ok(wait(function() return bus.ipc().peers == 2 end), "peer B connected")
bus.publish("ipc.ping", "p2")
ok(wait(function() return has(pongs, "A:p2") and has(pongs, "B:p2") end), "a publish reaches every peer")
ok(wait(function() return #pongs >= 1 and has(dones, "A:w1") end), "still serving")

-- ---- a peer crash does not wedge the broker ----
uv.kill(A.pid, "sigkill")
ok(wait(function() return A.exited end), "peer A killed")
ok(wait(function() return bus.ipc().peers == 1 end), "the broker noticed A is gone")
bus.publish("ipc.ping", "p3")
ok(wait(function() return has(pongs, "B:p3") end), "delivery to B continues after A died")
bus.push("ipc.q.work", "w3")
ok(wait(function() return has(dones, "B:w3") end), "work goes to B after A died")

bus.publish("ipc.quit", "")
ok(wait(function() return B.exited end), "B left on request")
eq(B.code, 0, "B exited cleanly")
bus.disconnect()
eq(bus.ipc(), nil, "disconnect leaves the endpoint")

-- ---- a broker crash: a peer takes over and delivery resumes ----
local ep2 = "ipc://" .. dir .. "/b.sock"
local C = spawn(ep2, "C")
ok(wait(function() return uv.fs_stat(dir .. "/b.sock") ~= nil end), "C bound the second endpoint")
uv.sleep(50)
eq(bus.connect(ep2, { topics = "ipc.*", queues = "ipc.q.*" }), "peer", "joining a live broker makes a peer")
ok(wait(function() return bus.ipc().connected end), "connected to broker C")
bus.publish("ipc.ping", "p4")
ok(wait(function() return has(pongs, "C:p4") end), "a peer's publish reaches the broker process")
bus.push("ipc.q.work", "w4")
ok(wait(function() return has(dones, "C:w4") end), "a peer's push is worked by the broker process")

uv.kill(C.pid, "sigkill")
ok(wait(function() return C.exited end), "broker C killed")
ok(wait(function() return bus.ipc().role == "broker" end), "this peer took over as broker")
local D = spawn(ep2, "D")
ok(wait(function() return bus.ipc().peers == 1 end), "a new peer joins the new broker")
bus.publish("ipc.ping", "p5")
ok(wait(function() return has(pongs, "D:p5") end), "delivery resumes after the broker crash")
bus.push("ipc.q.work", "w5")
ok(wait(function() return has(dones, "D:w5") end), "the work queue resumes after the broker crash")

bus.publish("ipc.quit", "")
ok(wait(function() return D.exited end), "D left on request")
bus.disconnect()

for _, k in ipairs(kids) do if not k.exited then uv.kill(k.pid, "sigkill") end end
wait(function() for _, k in ipairs(kids) do if not k.exited then return false end end return true end, 5)
keepalive:stop(); keepalive:close()
sys.rmtree(dir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
