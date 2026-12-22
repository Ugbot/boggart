-- spawn_deadline.lua -- the wall-clock deadline on a native spawn and on a goal
-- (BSWARM-46, lua/limits.lua).
--
-- A spawned child whose model takes 3 s a round, under deadline_s = 1, must
-- stop with stop 'deadline' in well under 2 s -- the in-flight call abandoned,
-- not waited out -- and its coordinator's await must report it failed. A child
-- asking for more time than its parent has left gets only what is left.
--
-- Deterministic model: every agent's call goes through a scripted transport
-- (opts.stream) injected by wrapping thread.agent_opts. The swarm itself -- the
-- scheduler, the bus, await, the exit contract -- is the real one.
-- Run: boggart --eval tests/spawn_deadline.lua
local json = require("json")
local limits = require("limits")
local proc = require("proc")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

bog.userdir = os.tmpname() .. "_boggart_deadline_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)

bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
bog.thread.max_agents = 8

bog.tools.register("probe", {
  description = "test probe", input_schema = { type = "object", properties = {} },
  run = function() return "probe ok" end,
})

-- ---- scripted transport -----------------------------------------------------
local calls, scripts = {}, {}
local function text_of(msg)
  if type(msg.content) == "string" then return msg.content end
  local t = {}
  for _, b in ipairs(msg.content or {}) do
    if b.type == "text" then t[#t + 1] = b.text end
    if b.type == "tool_result" then t[#t + 1] = tostring(b.content) end
  end
  return table.concat(t, "\n")
end
local function script_for(rec, body)
  if scripts[rec.id] then return scripts[rec.id] end
  local mark = text_of(body.messages[#body.messages]):match("T:(%w+)")
  scripts[rec.id] = mark and scripts[mark]
  return scripts[rec.id]
end
local real_agent_opts = bog.thread.agent_opts
bog.thread.agent_opts = function(rec)
  local o = real_agent_opts(rec)
  o.stream = function(body, sink)
    calls[rec.id] = (calls[rec.id] or 0) + 1
    local fn = script_for(rec, body)
    local msg, stop
    if fn then msg, stop = fn(body, calls[rec.id]) end
    msg = msg or { role = "assistant", content = { { type = "text", text = "(no script)" } } }
    for _, b in ipairs(msg.content) do if b.type == "text" and sink then sink(b.text) end end
    msg.usage = { input_tokens = 10, output_tokens = 5 }
    return msg, stop or "end_turn"
  end
  return o
end

local function say(text) return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn" end
local function call(text, id, name, input)
  return { role = "assistant", content = {
    { type = "text", text = text },
    { type = "tool_use", id = id, name = name, input = input } } }, "tool_use"
end
local function last_result(body)
  local m = body.messages[#body.messages]
  for _, b in ipairs(m.content) do if b.type == "tool_result" then return b.content end end
end
local function run_agent(rec, text)
  local msg, stop
  bog.sched.add(rec.id, coroutine.create(function()
    msg, stop = bog.api.run_on(rec.session, text, nil, rec.opts)
  end))
  bog.sched.run()
  return msg, stop
end
local function root_like(title)
  local rec = bog.thread.new_agent{ title = title }
  rec.skills, rec.allow, rec.instructions = {}, nil, nil
  rec.opts = bog.thread.agent_opts(rec)
  return rec
end

-- ===== 1. a slow child under deadline_s = 1 stops at its deadline ===========
-- Each of its rounds takes 3 s (a cooperative sleep, as a slow stream yields).
local child_id, await_out, child_started, result_at
scripts.slow = function()
  child_started = child_started or limits.now_ms()
  proc.sleep(3)
  return call("still going", "tu_p" .. tostring(limits.now_ms()), "probe", {})
end
local coord = root_like("coordinator")
scripts[coord.id] = function(body, n)
  if n == 1 then return call("Spawning.", "tu_spawn", "spawn",
    { task = "T:slow take your time", deadline_s = 1 }) end
  if n == 2 then
    child_id = (json.decode(last_result(body)) or {}).spawned
    return call("Waiting.", "tu_await", "await", { ids = { child_id } })
  end
  result_at = limits.now_ms()
  await_out = last_result(body)
  return say("done")
end
run_agent(coord, "go")
ok(type(child_id) == "number", "spawn with deadline_s returned a child id")
ok(child_started and result_at and (result_at - child_started) < 2000,
  "the child stopped within 2 s of starting, not after its 3 s round (took "
  .. tostring(child_started and result_at and math.floor(result_at - child_started)) .. " ms)")
eq(calls[child_id], 1, "the child made one model call: the in-flight one was abandoned")
ok(await_out and await_out:find("0 of 1 agents succeeded", 1, true), "await reports the child failed")
ok(await_out and await_out:find("stopped at its deadline: deadline", 1, true),
  "and says it stopped at its deadline")

-- ===== 2. a child gets at most its parent's remaining time ==================
do
  local parent = root_like("parent with 2 s left")
  parent.session.deadline_at = limits.now_ms() + 2000
  local c = bog.thread.new_agent{ parent_id = parent.id, deadline_s = 10, task = "x" }
  local left = limits.remaining_s(c.session)
  ok(left and left <= 2.0 and left > 1.0, "a child asking for 10 s under a parent with 2 s left gets <= 2 s ("
    .. tostring(left) .. ")")
  local d = bog.thread.new_agent{ parent_id = parent.id, task = "y" }
  ok(limits.remaining_s(d.session) and limits.remaining_s(d.session) <= 2.0,
    "a child that asks for nothing inherits the parent's deadline")
  local e = bog.thread.new_agent{ parent_id = parent.id, deadline_s = 0.5, task = "z" }
  ok(limits.remaining_s(e.session) <= 0.5, "a shorter own deadline wins")
  local free = root_like("no deadline")
  local f = bog.thread.new_agent{ parent_id = free.id, task = "w" }
  eq(f.session.deadline_at, nil, "no deadline anywhere: none is invented")
  for _, r in ipairs({ c, d, e, f }) do bog.thread.live_recs[r.id] = nil end
end

-- ===== 3. the spawn schema offers deadline_s ================================
do
  local def = bog.tools.registry.spawn
  local props = def and def.input_schema and def.input_schema.properties or {}
  ok(props.deadline_s and props.deadline_s.type == "number", "spawn schema shows deadline_s")
end

-- ===== 4. past the deadline, a tool is not started ==========================
-- The model asks for two tools in one round; the first outlasts the deadline,
-- so the second is answered with a refusal instead of being run, and the next
-- round stops with 'deadline'.
do
  local rec = root_like("tool after deadline")
  local ran = false
  -- both declare an effect: smart mode asks about a tool that declares none
  -- (BSWARM-27), and this run has nobody to answer
  bog.tools.register("sleeper", {
    description = "sleeps", input_schema = { type = "object", properties = {} }, effect = "pure",
    -- measured on the monotonic clock: a uv timer alone can fire early when
    -- the loop's cached time is stale
    run = function()
      local t0 = limits.now_ms()
      while limits.now_ms() - t0 < 500 do proc.sleep(0.05) end
      return "slept"
    end,
  })
  bog.tools.register("marker", {
    description = "marks", input_schema = { type = "object", properties = {} }, effect = "pure",
    run = function() ran = true; return "ran" end,
  })
  rec.session.deadline_at = limits.now_ms() + 300
  scripts[rec.id] = function(_, n)
    return { role = "assistant", content = {
      { type = "tool_use", id = "a", name = "sleeper", input = {} },
      { type = "tool_use", id = "b", name = "marker", input = {} } } }, "tool_use"
  end
  local _, stop = run_agent(rec, "go")
  eq(stop, "deadline", "the turn stops with 'deadline'")
  ok(not ran, "a tool dispatched after the deadline never ran")
  eq(calls[rec.id], 1, "no model call is made after the deadline")
  local refused = false
  for _, m in ipairs(rec.session.messages) do
    if type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.tool_use_id == "b"
           and tostring(b.content):find("[deadline]", 1, true) then refused = true end
      end
    end
  end
  ok(refused, "its tool_result says it was refused at the deadline")
end

-- ===== 5. a goal stops at its deadline, and the limit does not outlive it ===
do
  local goal = require("goal")
  local s = { id = -1, messages = {} }
  local turns = 0
  local r = goal.run{ task = "never done", session = s, deadline_s = 0.5, max_turns = 20,
    done = function() return false, "not yet" end,
    runner = function() turns = turns + 1; require("uv").sleep(200) end }
  eq(r.stop, "deadline", "the goal reports stop 'deadline'")
  ok(not r.met, "and is not met")
  ok(r.turns >= 2 and r.turns <= 4, "it ran about 0.5 s worth of 0.2 s turns (" .. r.turns .. ")")
  eq(s.deadline_at, nil, "the goal's deadline is removed from the session afterwards")
  local r2 = goal.run{ task = "quick", session = s, max_turns = 3,
    done = function() return false, "no" end, runner = function() end }
  eq(r2.stop, nil, "a goal with no limits ends on its turn cap with no stop")
  eq(r2.turns, 3, "and runs all its turns")
end

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
