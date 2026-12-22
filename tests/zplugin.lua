-- zplugin.lua -- the general ZMQ plugin contract (lua/zplugin.lua,
-- docs/zmq-plugins.md), driven over an in-memory pair with the sample plugin
-- (examples/zmq-plugin/echo.lua). The codec is in every build, so this runs
-- without libzmq; the socket wrappers only report that zmq is not built.
local zp = require("zplugin")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local clock = 1000
local events, changes = {}, {}
local plugins = {}       -- peer -> plugin half
local held = nil         -- when a table, host->plugin messages queue here
local host = zp.host{
  now = function() return clock end,
  send = function(peer, bytes)
    if held then held[#held + 1] = { peer, bytes } return end
    if plugins[peer] then plugins[peer]:receive(bytes) end
  end,
  on_event = function(name, topic, data) events[#events + 1] = { name, topic, data } end,
  on_change = function(name, state, why) changes[#changes + 1] = name .. ":" .. state .. ":" .. tostring(why) end,
}
local function connect(peer, spec)
  local p = zp.plugin(spec, { send = function(bytes) host:receive(peer, bytes) end })
  plugins[peer] = p
  p:start()
  return p
end

-- handshake and declared capabilities
local spec = dofile("examples/zmq-plugin/echo.lua")
local p = connect("peer-1", spec)
ok(p.state == "up", "hello is answered with welcome")
ok(changes[#changes] == "echo:up:hello", "host reports the plugin up")
local ds = host:descriptors("echo")
ok(#ds == 3 and ds[1].id == "plugin.echo.count", "descriptors list every declared tool")
local by = {}; for _, d in ipairs(ds) do by[d.id] = d end
ok(by["plugin.echo.echo"].effect == "read" and not by["plugin.echo.echo"].requires_approval, "a read tool needs no approval")
ok(by["plugin.echo.note"].requires_approval, "a write tool needs approval")
ok(by["plugin.echo.echo"].version == "1.0.0" and by["plugin.echo.echo"].target == "plugin:echo", "version and target come from the session")

-- invocation
local got, meta
local id = host:call("echo", "echo", { text = "hi" }, function(d, m) got, meta = d, m end)
ok(id and got == "hi" and meta.status == "succeeded", "a call returns the tool's result")
ok(host.calls[id] == nil, "a settled call is no longer in flight")
ok(select(2, host:call("echo", "nope", {})):match("no tool"), "an undeclared tool is refused by the host")
ok(select(2, host:call("ghost", "echo", {})):match("not connected"), "an unknown plugin is refused")

-- streaming progress and cancellation
local steps = {}
got, meta = nil, nil
host:call("echo", "count", { n = 3 }, function(d, m) got, meta = d, m end, function(x) steps[#steps + 1] = x end)
ok(#steps == 3 and got == 3, "progress streams before the result")
spec.on_step = function(i, ctx) if i == 1 then host:cancel(ctx.id) end end
steps = {}
host:call("echo", "count", { n = 5 }, function(d, m) got, meta = d, m end, function(x) steps[#steps + 1] = x end)
ok(meta.status == "cancelled" and #steps == 1, "a cancel stops the run between steps")
spec.on_step = nil
ok(host:cancel("echo-999") == nil, "cancelling an unknown id is refused")

-- errors: a remote error is uncertain unless the plugin refused before starting
spec.tools.echo.run = function() return nil, "disk full" end
host:call("echo", "echo", { text = "x" }, function(d, m) got, meta = d, m end)
ok(got == nil and meta.status == "uncertain" and meta.error.message == "disk full", "a remote error does not prove no effect")
spec.tools.echo.run = function() error("boom") end
host:call("echo", "echo", { text = "x" }, function(d, m) got, meta = d, m end)
ok(meta.status == "uncertain" and meta.error.code == "runtime_error", "a plugin crash mid-run is uncertain")
spec.tools.echo.run = function(a) return a.text end

-- events both ways
p:emit("echo.saw", { n = 1 })
ok(#events == 1 and events[1][1] == "echo" and events[1][2] == "echo.saw" and events[1][3].n == 1, "plugin events reach the host")
host:publish("chat.delta", "tok")
ok(spec.last_event and spec.last_event.topic == "chat.delta" and spec.last_event.data == "tok", "host events reach subscribed plugins")
spec.last_event = nil
host:publish("tool.run", "x")
ok(spec.last_event == nil, "unsubscribed topics are not delivered")

-- protocol errors
local replies = {}
local raw = zp.host{ send = function(_, b) replies[#replies + 1] = zp.decode(b) end }
raw:receive("x", "garbage")
ok(replies[1].type == "error" and replies[1].body.code == "bad_envelope", "garbage gets a bad_envelope error")
raw:receive("x", zp.encode("result", { data = 1 }, "id"))
ok(replies[2].body.code == "no_session", "messages before hello are refused")
raw:receive("x", zp.encode("call", { tool = "t" }, "id"))
ok(replies[3].body.code == "bad_type", "a plugin may not send host messages")
raw:receive("x", zp.encode("hello", { proto = 99, name = "old" }))
ok(replies[4].type == "reject" and replies[4].body.code == "proto_mismatch", "a protocol mismatch is rejected")
raw:receive("x", zp.encode("hello", { proto = zp.PROTO, name = "bad name" }))
ok(replies[5].type == "reject", "an invalid plugin name is rejected")
raw:receive("x", zp.encode("hello", { proto = zp.PROTO, name = "w", tools = { { name = "t", effect = "harmless" } } }))
ok(replies[6].type == "welcome" and raw:descriptors("w")[1].effect == "unknown" and raw:descriptors("w")[1].requires_approval,
  "an effect word outside the contract is treated as unknown")
local env = zp.decode(zp.encode("ping", nil, "p1"))
ok(env.v == zp.PROTO and env.type == "ping" and env.id == "p1" and type(env.body) == "table", "envelope round-trips")
ok(select(2, zp.decode(zmq.pack{ v = 2, type = "ping" })):match("protocol"), "a future protocol version is refused")

-- lifecycle: heartbeats, loss, and calls orphaned by it
held = {}
host:call("echo", "echo", { text = "lost" }, function(d, m) got, meta = d, m end)
clock = clock + zp.HEARTBEAT_S
host:tick()
local pinged = false
for _, m in ipairs(held) do if zp.decode(m[2]).type == "ping" then pinged = true end end
ok(pinged, "an idle plugin is pinged")
clock = clock + zp.HEARTBEAT_S * zp.MISSES
host:tick()
ok(meta.status == "uncertain" and meta.error.code == "plugin_down", "a call in flight when the plugin is lost is uncertain")
ok(host:descriptors("echo") == nil and changes[#changes] == "echo:down:heartbeat lost", "a silent plugin is dropped")
held = nil

-- a restarted plugin (new hello, same name) orphans the old session's calls
local spec2 = dofile("examples/zmq-plugin/echo.lua")
connect("peer-2", spec2)
held = {}
host:call("echo", "echo", { text = "x" }, function(d, m) got, meta = d, m end)
held = nil
connect("peer-3", dofile("examples/zmq-plugin/echo.lua"))
ok(meta.status == "uncertain" and meta.error.message:match("replaced"), "a replaced plugin's calls are uncertain")
host:call("echo", "echo", { text = "new" }, function(d, m) got, meta = d, m end)
ok(got == "new", "calls go to the new incarnation")

-- bye and shutdown
plugins["peer-3"]:stop()
ok(host:descriptors("echo") == nil, "bye ends the session")
local p4 = connect("peer-4", dofile("examples/zmq-plugin/echo.lua"))
host:shutdown()
ok(p4.state == "closed", "host shutdown says bye to every plugin")

-- hosting: a plugin's tools join the live registry on hello, calls from a
-- scheduler actor park until the reply, and they leave when the plugin goes
local sched = require("sched")
local q, plugs = {}, {}
local h2 = zp.host{ send = function(peer, b) q[#q + 1] = { "plugin", peer, b } end }
local reg = { registry = {} }
function reg.register(n, d) reg.registry[n] = d end
local published = zp.expose(h2, reg)
local function pump()
  while #q > 0 do
    local m = table.remove(q, 1)
    if m[1] == "plugin" then plugs[m[2]]:receive(m[3]) else h2:receive(m[2], m[3]) end
  end
end
local s3 = dofile("examples/zmq-plugin/echo.lua")
plugs.x = zp.plugin(s3, { send = function(b) q[#q + 1] = { "host", "x", b } end })
plugs.x:start(); pump()
local etool = reg.registry["plugin__echo__echo"]
ok(etool and etool.effect == "read" and etool.plugin.name == "echo", "a plugin's tools are registered on hello")
ok(reg.registry["plugin__echo__note"].effect == "write", "a registered tool keeps the host's effect class")
ok(#published() == 3, "every declared tool is published")

local out
sched.add("zp-call", coroutine.create(function() out = etool.run({ text = "via registry" }) end))
sched.step(false)
ok(out == nil and sched.alive("zp-call"), "the calling actor parks while the plugin works")
pump(); sched.step(false)
ok(out == "via registry" and not sched.alive("zp-call"), "the reply wakes the actor with the result")

out = nil
sched.add("zp-num", coroutine.create(function() out = reg.registry["plugin__echo__count"].run({ n = 2 }) end))
sched.step(false); pump(); sched.step(false)
ok(out == "2", "a non-string result reaches the model as text")

-- a cancelled turn kills its actor; the plugin is asked to stop the call
sched.add("zp-kill", coroutine.create(function() out = etool.run({ text = "never" }) end))
sched.step(false)
local inflight_id = next(h2.calls)
ok(sched.kill("zp-kill"), "turn actor killed mid-call")
local cancelled = false
for _, m in ipairs(q) do
  local e = zp.decode(m[3])
  if e.type == "cancel" and e.id == inflight_id then cancelled = true end
end
ok(cancelled, "killing the actor sends the plugin a cancel for its call")
pump()

-- the plugin going away mid-call: uncertain, and its tools leave the registry
out = nil
sched.add("zp-lost", coroutine.create(function() out = etool.run({ text = "lost" }) end))
sched.step(false)
plugs.x:receive(zp.encode("bye", {}))      -- the plugin side closes ...
q = {}
h2:receive("x", zp.encode("bye", {}))      -- ... and says so before answering
sched.step(false)
ok(out and out:match("^Tool error: %[uncertain%]"), "a call orphaned by the plugin leaving is uncertain")
ok(reg.registry["plugin__echo__echo"] == nil and #published() == 0, "a plugin's tools leave with it")

-- configured endpoints: each served on its own; one bad entry costs nothing else
local eps = zp.endpoints(" tcp://127.0.0.1:5591, ipc:///tmp/x  ")
ok(#eps == 2 and eps[2] == "ipc:///tmp/x", "endpoint lists split on spaces and commas")
local reg2 = { registry = {} }
function reg2.register(n, d) reg2.registry[n] = d end
local fake
zp.start({ "tcp://good", "bad://x" }, reg2, { no_timer = true, serve = function(ep)
  if ep == "bad://x" then return nil, "unsupported transport" end
  fake = zp.host{ send = function(_, b) fake.last = zp.decode(b) end }
  return fake
end })
local rows = zp.status()
ok(#rows == 2 and rows[1].up and not rows[2].up and rows[2].why == "unsupported transport",
  "status reports each endpoint, served or not")
fake:receive("p", zp.encode("hello", { proto = zp.PROTO, name = "tiny", version = "2",
  tools = { { name = "t", effect = "pure" } } }))
ok(reg2.registry["plugin__tiny__t"] and zp.status()[1].tools == 1 and zp.status()[1].plugins[1] == "tiny 2",
  "a plugin connecting to a configured endpoint publishes its tools")
zp.stop()
ok(#zp.status() == 0 and fake.last.type == "bye", "stop says bye and forgets the endpoints")

-- real ROUTER/DEALER sockets, when this build has libzmq
if zmq.built and zmq.built() then
  local uv = require("uv")
  local reg3 = { registry = {} }
  function reg3.register(n, d) reg3.registry[n] = d end
  local rows3 = zp.start({ "tcp://127.0.0.1:*" }, reg3, { no_timer = true })
  local served = rows3[1].host
  ok(served ~= nil, "serve binds a ROUTER")
  local plugin = zp.connect(served.socket:endpoint(), dofile("examples/zmq-plugin/echo.lua"))
  ok(plugin ~= nil, "connect opens a DEALER")
  local deadline = uv.hrtime() + 5e9
  while plugin.state ~= "up" and uv.hrtime() < deadline do uv.run("nowait") end
  ok(plugin.state == "up" and reg3.registry["plugin__echo__echo"], "the handshake runs over the sockets")
  local got3
  sched.add("zp-sock", coroutine.create(function() got3 = reg3.registry["plugin__echo__echo"].run({ text = "over zmq" }) end))
  local d2 = uv.hrtime() + 5e9
  while sched.alive("zp-sock") and uv.hrtime() < d2 do sched.step(false) end
  ok(got3 == "over zmq", "a registry call round-trips over real sockets")
  plugin:stop()
  local d3 = uv.hrtime() + 5e9
  while reg3.registry["plugin__echo__echo"] and uv.hrtime() < d3 do uv.run("nowait") end
  ok(reg3.registry["plugin__echo__echo"] == nil, "a plugin's bye over the socket withdraws its tools")
  plugin.socket:close()
  zp.stop()
end

-- the socket wrappers answer plainly when this build has no libzmq
if not (zmq.built and zmq.built()) then
  local h, why = zp.serve("tcp://127.0.0.1:0")
  ok(h == nil and why:match("not built"), "serve reports zmq not built")
  local c, why2 = zp.connect("tcp://127.0.0.1:1", spec)
  ok(c == nil and why2:match("not built"), "connect reports zmq not built")
end

io.write(string.format("zplugin: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
