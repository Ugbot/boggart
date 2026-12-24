-- saved_tools_actors.lua -- saved tools load at every start, and code tools run
-- for an agent whose turn is on a worker actor (BSWARM-107).
--
--   * a home with saved tools starts without skipping any, on the main thread
--     and in a worker state: hashing a tool file used to require workflow,
--     which requires tools, which was still loading its saved tools
--   * a spawned child on an actor calls `lua` and a saved tool: both run on the
--     main thread (a worker state has no restricted allocator)
-- Run: boggart --eval tests/saved_tools_actors.lua
local uv = require("uv")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- ---- a start with saved tools ----------------------------------------------------
if package.config:sub(1, 1) == "/" then
  local tmp = os.tmpname(); os.remove(tmp)
  local home = tmp .. "_sta"
  assert(sys.mkdir_p(home .. "/lua/tools"))
  for _, name in ipairs({ "saved_one", "saved_two" }) do
    local f = assert(io.open(home .. "/lua/tools/" .. name .. ".lua", "w"))
    f:write(bog.tools.render_tool_file(name, "a saved tool", { type = "object", properties = {} }, "return 'ran'"))
    f:close()
  end
  local script = home .. "/child.lua"
  local f = assert(io.open(script, "w"))
  f:write([==[
local function have() local r = bog.tools.registry; return tostring(r.saved_one ~= nil and r.saved_two ~= nil) end
print("main has " .. have() .. " runs " .. tostring(bog.tools.call("saved_one", {})))
print("one registry " .. tostring(bog.tools == require("tools")))
local t = bog.tools.registry.saved_one
print("revision " .. tostring(t and t.revision))
local uv = require("uv")
local w = worker.spawn([[
  local r = bog.tools.registry
  worker.post("worker has " .. tostring(r.saved_one ~= nil and r.saved_two ~= nil))
]], { on_message = function(m) print(m); uv.stop() end })
local limit = uv.new_timer()
limit:start(60000, 0, function() print("worker said nothing"); uv.stop() end)
uv.run()
os.exit(0, true)
]==])
  f:close()
  local p = assert(io.popen("BOGGART_HOME=" .. q(home) .. " HOME=" .. q(home) .. " " .. q(uv.exepath())
    .. " --eval " .. q(script) .. " 2>&1"))
  local out = p:read("a"); p:close()
  ok(out:find("main has true runs ran", 1, true), "both saved tools load and run (" .. out .. ")")
  ok(out:find("one registry true", 1, true), "there is one tools module")
  ok(out:find("worker has true", 1, true), "a worker state loads them too")
  ok(not out:find("skipping", 1, true) and not out:find("stack overflow", 1, true), "nothing was skipped (" .. out .. ")")
  local text = assert(io.open(home .. "/lua/tools/saved_one.lua")):read("a")
  ok(out:find("revision " .. require("workflow").hash(text):sub(1, 12), 1, true),
    "the revision is still the hash of the file")
  sys.rmtree(home)
end

-- ---- code tools from an actor --------------------------------------------------------
if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.thread = require("thread")
auth.set("api_key", "test-key")
local perm = require("perm")
perm.state().mode = "auto"
perm.state().headless = "allow"
bog.log_tool = function() end
bog.api.agent_free_main = true
bog.tools.register_body("doubled", "twice a number",
  { type = "object", properties = { n = { type = "integer" } } }, "return tostring(args.n * 2)")

bog.thread.child_actor_setup = [=[
return { stream = function(body, sink)
  local last, out = body.messages[#body.messages], {}
  for _, b in ipairs(type(last.content) == "table" and last.content or {}) do
    if b.type == "tool_result" then
      local c = b.content
      if type(c) == "table" then c = c[1] and c[1].text end
      out[#out + 1] = tostring(c)
    end
  end
  if #out > 0 then
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local text = where .. " got <" .. table.concat(out, "> <") .. ">"
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
  end
  return { role = "assistant", content = {
    { type = "tool_use", id = "c1", name = "lua", input = { code = "return 6 * 7" } },
    { type = "tool_use", id = "c2", name = "doubled", input = { n = 21 } },
    { type = "tool_use", id = "c3", name = "lua", input = { code = "while true do end" } } } }, "tool_use"
end }
]=]
local limit = bog.tools.LIMITS.wall_ms
bog.tools.LIMITS.wall_ms = 500 -- the endless one stops here
local rec = bog.thread.new_agent{ title = "code tools" }
local res
bog.sched.add(rec.id, coroutine.create(function() res = table.pack(pcall(bog.thread._run, rec, "go")) end))
local t0 = os.time()
bog.sched.run({ should_stop = function() return res or os.time() - t0 > 60 end })
bog.tools.LIMITS.wall_ms = limit
local text = res and tostring(res[3]) or "timed out"
ok(text:find("on-actor", 1, true), "the child's turn ran on an actor (" .. text .. ")")
ok(text:find("got <42> <42>", 1, true), "its lua and generated tool calls ran (" .. text .. ")")
ok(select(2, text:gsub("Tool error", "")) == 1, "and an endless program is still stopped (" .. text .. ")")

-- a worker state itself still refuses to run a code tool that is not a stub
local refused
worker.spawn([[
  local _, err = require("invoke").call(nil, "lua", { code = "return 1" })
  worker.post(type(err) == "table" and tostring(err.code) or "ran")
]], { on_message = function(m) refused = m end })
local t = uv.new_timer(); t:start(10, 10, function() end)
t0 = os.time()
while not refused and os.time() - t0 < 60 do uv.run("once") end
t:stop(); t:close()
ok(refused == "host_capability_error", "without a stub, a worker state still refuses lua (" .. tostring(refused) .. ")")

io.write(string.format("saved_tools_actors: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
