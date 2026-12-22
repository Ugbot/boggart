-- coordinator_swarm.lua -- swarm and MCP tools called from a coordinator that
-- runs on a worker actor (actors-and-bus Phase 4; BSWARM-83).
--
-- A worker state has no `swarm` or `mcp` (lworker.c denies both), so before
-- this an actor coordinator could not fan out at all: spawn raised "swarm is
-- owned by the main thread". workers.coordinator now sends those calls back to
-- the main thread, which runs them as one scheduler actor under the
-- coordinator's own mailbox. Here the coordinator's model (scripted, on the
-- worker) spawns a child, awaits it and reports the child's answer; the child
-- (scripted too, on the main thread) is a real swarm agent. Then: a main-only
-- tool the worker never had (an mcp__* stand-in) is offered and runs on main,
-- and with main_tools = {} the old failure is what the model sees.
-- Run: boggart --eval tests/coordinator_swarm.lua
local json = require("json")
local workers = require("workers")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
bog.thread.max_agents = 4

-- The child's model, on the main thread: one answer, no tools.
local child_calls = 0
local real_agent_opts = bog.thread.agent_opts
bog.thread.agent_opts = function(rec)
  local o = real_agent_opts(rec)
  o.stream = function(_, sink)
    child_calls = child_calls + 1
    if sink then sink("child-done 42") end
    return { role = "assistant", content = { { type = "text", text = "child-done 42" } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end
  return o
end

-- The coordinator's model, on the worker: spawn, await, then report what the
-- await returned. Every round reads the previous tool result off the body.
local SETUP = [=[
local json = require("json")
local round = 0
local function last_result(body)
  local m = body.messages[#body.messages]
  for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
    if b.type == "tool_result" then
      return type(b.content) == "string" and b.content or json.encode(b.content)
    end
  end
  return ""
end
local function call(id, name, input)
  return { role = "assistant", content = { { type = "tool_use", id = id, name = name, input = input } } }, "tool_use"
end
local function say(text, sink)
  if sink then sink(text) end
  return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
end
return {
  system = function() return "" end,
  tools = function() return {} end,
  stream = function(body, sink)
    round = round + 1
    if round == 1 then return call("t1", "spawn", { task = "answer with child-done" }) end
    if round == 2 then
      local ok, r = pcall(json.decode, last_result(body))
      local id = ok and type(r) == "table" and r.spawned
      if not id then return say("SPAWN-FAILED " .. last_result(body), sink) end
      return call("t2", "await", { ids = { id }, timeout_s = 20 })
    end
    return say("AWAITED " .. last_result(body), sink)
  end,
}
]=]

-- ---- spawn + await from the actor --------------------------------------------
local calls = {}
local c = workers.coordinator("fan out", {
  id = "coord-swarm", setup = SETUP,
  on_event = function(ev) if ev.kind == "tool" then calls[#calls + 1] = ev.name end end })
local mbox_seen = c.mbox == nil
local text, err = c:wait(60)
ok(mbox_seen, "no mailbox is made before the first main-thread call")
ok(text and text:find("AWAITED", 1, true), "the coordinator got past spawn (" .. tostring(text or err) .. ")")
ok(text and text:find("child-done 42", 1, true), "await returned the child's answer to the actor")
ok(text and text:find("1 of 1 agents succeeded", 1, true), "with the computed verdict")
ok(child_calls == 1, "the child ran one model call on the main thread (" .. child_calls .. ")")
ok(table.concat(calls, ",") == "spawn,await", "the actor called spawn then await (" .. table.concat(calls, ",") .. ")")
ok(math.type(c.mbox) == "integer", "the coordinator has an integer mailbox (" .. tostring(c.mbox) .. ")")
local kid
for _, r in ipairs(bog.store.thread_list(true) or {}) do
  if c.mbox ~= nil and r.parent_id == c.mbox then kid = r end
end
ok(kid ~= nil, "the child's thread row is parented on the coordinator's mailbox")
ok(bog.sched.count() == 0, "no scheduler actor is left behind (" .. bog.sched.count() .. ")")

-- ---- a main-only tool (an MCP stand-in) is offered and runs on main ------------
local ran_on_main
bog.tools.register("mcp__fake__echo", {
  description = "echo, main thread only", effect = "read",
  input_schema = { type = "object", properties = { say = { type = "string" } } },
  run = function(a) ran_on_main = a.say; return "echo:" .. tostring(a.say) end,
})
local ECHO = [=[
local seen = bog.tools.registry["mcp__fake__echo"] ~= nil
local round = 0
return {
  system = function() return "" end,
  tools = function() return {} end,
  stream = function(body, sink)
    round = round + 1
    if round == 1 then
      return { role = "assistant", content = { { type = "tool_use", id = "e1", name = "mcp__fake__echo",
        input = { say = "hi" } } } }, "tool_use"
    end
    local m = body.messages[#body.messages]
    local r = ""
    for _, b in ipairs(m.content) do if b.type == "tool_result" then r = tostring(b.content) end end
    local text = (seen and "offered " or "missing ") .. r
    sink(text)
    return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
  end,
}
]=]
local text2 = workers.coordinator("echo", { setup = ECHO }):wait(30)
ok(text2 == "offered echo:hi", "an mcp__* tool is offered to the actor and its result comes back (" .. tostring(text2) .. ")")
ok(ran_on_main == "hi", "and it ran on the main thread")

-- ---- main_tools = {}: the worker's own (denied) swarm is all it has -------------
local text3 = workers.coordinator("fan out alone", { setup = SETUP, main_tools = {} }):wait(30)
ok(text3 and text3:find("SPAWN-FAILED", 1, true), "with no main tools spawn fails on the worker ("
  .. tostring(text3) .. ")")

-- ---- a name off the list is refused on main ---------------------------------------
local c4 = workers.coordinator("noop", { setup = ECHO, main_tools = { "mcp__fake__echo" } })
local replies = {}
local real_post = workers.raw.post
workers.raw.post = function(_, m) replies[#replies + 1] = m; return true end
c4:serve({ kind = "call", cid = 99, name = "bash", input = { command = "true" } })
workers.raw.post = real_post
ok(#replies == 1 and replies[1]:find("not a main-thread tool", 1, true) and bog.sched.count() == 0,
  "a tool not on main_tools is refused, never run on main (" .. tostring(replies[1]) .. ")")
c4:wait(30)

io.write(string.format("coordinator_swarm: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
