-- coordinator_children.lua -- spawned children on worker actors, and the guard
-- that no agent turn runs on the main thread (actors-and-bus Phase 4;
-- BSWARM-83).
--
-- coordinator_swarm showed an actor coordinator can spawn and await, but the
-- child it spawned still ran its turn on the main loop. Here, with
-- api.agent_free_main on, any turn that starts on main is refused; the
-- coordinator (on an actor) spawns a child, the child's turn runs on an actor
-- of its own (thread.child_actors), and the whole fan-out finishes with
-- api.main_turns unchanged. Then: the child's allow-set is held on its actor,
-- a steer queued on the child's session reaches its actor, and with
-- child_actors off the guard is what the child hits.
-- Run: boggart --eval tests/coordinator_children.lua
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

-- ---- the guard -----------------------------------------------------------------
ok(bog.api.on_main_thread() == true, "the test runs on the main thread")
bog.api.agent_free_main = true
-- held on main with a real model (an in-process transport would be exempt:
-- api.main_exempt); refused before any request is made
local okr, gerr = pcall(bog.api.run_on, { messages = {} }, "hi", nil, { on_main = true,
  system = function() return "" end, tools = function() return {} end })
ok(not okr and tostring(gerr):find("refused on the main thread", 1, true),
  "with agent_free_main on, a turn on main is refused (" .. tostring(gerr) .. ")")

-- The coordinator's model, on its actor: spawn, await, report.
local COORD = [=[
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
    if round == 1 then return call("t1", "spawn", { task = "child task" }) end
    if round == 2 then
      local ok, r = pcall(json.decode, last_result(body))
      local id = ok and type(r) == "table" and r.spawned
      if not id then return say("SPAWN-FAILED " .. last_result(body), sink) end
      return call("t2", "await", { ids = { id }, timeout_s = 30 })
    end
    return say("AWAITED " .. last_result(body), sink)
  end,
}
]=]

-- The child's model, on ITS actor. Round 1 tries a tool outside its allow-set
-- (bash, when the test narrows it) or answers; the answer says where it ran,
-- what it was offered, what it saw and any steer that reached it.
local CHILD = [=[
local json = require("json")
local round = 0
return {
  stream = function(body, sink)
    round = round + 1
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local offered = {}
    for _, t in ipairs(body.tools or {}) do offered[#offered + 1] = t.name end
    table.sort(offered)
    local sys = type(body.system) == "string" and body.system or json.encode(body.system or "")
    local first = body.messages[1] and body.messages[1].content
    if type(first) == "table" then first = first[1] and first[1].text end
    if round == 1 and tostring(first):find("narrow", 1, true) then
      return { role = "assistant", content = { { type = "tool_use", id = "b1", name = "bash",
        input = { command = "echo hi" } } } }, "tool_use"
    end
    local seen, steer = "", ""
    for _, m in ipairs(body.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then seen = tostring(b.content) end
        if b.type == "text" and tostring(b.text):find("STEER%-ME") then steer = "steered" end
      end
      if type(m.content) == "string" and m.content:find("STEER%-ME") then steer = "steered" end
    end
    local text = string.format("child %s offered=%s sys=%s seen=[%s] %s", where,
      table.concat(offered, ","), #sys > 0 and "yes" or "no", seen, steer)
    if sink then sink(text) end
    -- what api.stream_async does around a real request (this stands in for it)
    local ev = require("events")
    if ev.any("model:request") then ev.ask("model:request", { model = "m" }) end
    if ev.any("model:usage") then ev.emit("model:usage", { model = "m", input_tokens = 7, output_tokens = 3 }) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end,
}
]=]

-- ---- coordinator and child both on actors; nothing runs on main ---------------
bog.thread.child_actors = true
bog.thread.child_actor_setup = CHILD
local main0 = bog.api.main_turns
-- a meter on this thread (a cost ledger, a spend cap) hears of the child's
-- model calls, once each and under the child's own session id (BBONE-206)
local metered, asked = {}, {}
local meter = bog.events.on("model:usage", function(_, d) metered[#metered + 1] = d end)
local gate = bog.events.on("model:request", function(_, d) asked[#asked + 1] = d end)
local c = workers.coordinator("fan out", { id = "coord-children", setup = COORD })
local text, err = c:wait(60)
ok(text and text:find("AWAITED", 1, true), "the coordinator spawned and awaited (" .. tostring(text or err) .. ")")
ok(text and text:find("child on-actor", 1, true), "the child's turn ran on a worker actor")
ok(text and text:find("1 of 1 agents succeeded", 1, true), "and the child succeeded")
ok(text and text:find("sys=yes", 1, true), "the child's system prompt (built on main) reached its actor")
ok(text and text:find("offered=[^ ]*spawn"), "spawn is offered on a child's actor (it runs back on main)")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread ("
  .. (bog.api.main_turns - main0) .. ")")
bog.events.off(meter); bog.events.off(gate)
local child_id = text and text:match("[Aa]gent (%d+)")
ok(#metered == 1 and metered[1].input_tokens == 7 and metered[1].output_tokens == 3,
  "the child's model:usage reached the main thread once (" .. #metered .. ")")
ok(metered[1] and metered[1].session ~= nil and tostring(metered[1].session) == child_id,
  "under the child's id (" .. tostring(metered[1] and metered[1].session) .. ", agent " .. tostring(child_id) .. ")")
ok(#asked == 1 and tostring(asked[1].session) == child_id,
  "and so was the model:request that preceded it (" .. tostring(asked[1] and asked[1].session) .. ")")
local kid
for _, r in ipairs(bog.store.thread_list(true) or {}) do
  if c.mbox ~= nil and r.parent_id == c.mbox then kid = r end
end
ok(kid and kid.status == "done", "the child's thread row is done (" .. tostring(kid and kid.status) .. ")")
ok(bog.sched.count() == 0, "no scheduler actor is left behind (" .. bog.sched.count() .. ")")
ok(next(workers.coordinators) == nil, "no actor coordinator is left registered")

-- ---- a child's allow-set holds on its actor; a steer reaches it -----------------
-- Driven directly (thread.new_agent + _run), as a host that spawns does.
local function run_child(p, before)
  local rec = bog.thread.new_agent(p, nil)
  if before then before(rec) end
  local result
  bog.sched.add(rec.id, coroutine.create(function() result = bog.thread._run(rec, p.task) end))
  bog.sched.run()
  return rec, result
end
ok(type(bog.thread._run) == "function" and type(bog.thread.new_agent) == "function",
  "thread exposes new_agent/_run for a host")
if bog.thread._run then
  local rec = run_child({ task = "narrow" }, function(r)
    r.allow = { read = true }   -- agent_opts' tools() reads it live
    r.session.inbox = { "STEER-ME please" }
  end)
  local last = rec.answer_text or ""
  ok(last:find("child on-actor", 1, true), "the narrowed child ran on an actor (" .. last .. ")")
  ok(last:find("offered=read ", 1, true), "only its allowed tool was offered (" .. last .. ")")
  ok(last:find("not one of this agent's tools", 1, true), "bash, off its allow-set, was refused on the actor")
  ok(last:find("steered", 1, true), "a steer queued on the child's session reached its actor")
end

-- ---- a steer that comes after the child's last request -------------------------
local LATE = [=[
local json, uv = require("json"), require("uv")
return {
  system = function() return "" end, tools = function() return {} end,
  stream = function(body, sink)
    local word = json.encode(body.messages):find("LATE-word", 1, true)
    local text = word and "then word" or "first"
    sink(text)
    -- the reply is out, and the turn goes on until the other side has steered
    while not word and not uv.fs_stat(%q) do require("proc").sleep(0.005) end
    return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
  end,
}
]=]
do
  local uv = require("uv")
  local flag = sys.tmpdir():gsub("/+$", "") .. "/bog_late_" .. tostring(uv.hrtime())
  local setup, steered = bog.thread.child_actor_setup, nil
  bog.thread.child_actor_setup = LATE:format(flag)
  local rec, result = run_child({ task = "answer" }, function(r)
    r.on_text = function()
      if steered == nil then
        steered = require("supervisor").steer(r.id, "LATE-word") or false
        io.open(flag, "w"):close()
      end
    end
  end)
  os.remove(flag)
  bog.thread.child_actor_setup = setup
  ok(steered == true, "the child took the steer")
  ok(rec.answer_text == "first\n\nthen word", "it goes on with it before it is done: " .. tostring(rec.answer_text))
  ok(#(rec.session.inbox or {}) == 0 and result ~= nil, "nothing is left unread")
end

-- ---- what a child spends on its actor counts here (lua/limits.lua) -------------
-- $3 a request. "go on" asks for a tool every time, any other task answers.
local SPENDER = [=[
table.insert(require("api").PRICING, 1, { "", 3.0, 3.0 })
local n = 0
return {
  stream = function(body)
    n = n + 1
    local more = require("json").encode(body.messages[1]):find("go on", 1, true)
    return { role = "assistant", usage = { input_tokens = 1000000, output_tokens = 0 }, content = {
      more and { type = "tool_use", id = "s" .. n, name = "read", input = { path = "none-" .. n } }
        or { type = "text", text = "an answer" } } }, more and "tool_use" or "end_turn"
  end,
}
]=]
do
  local limits, setup = require("limits"), bog.thread.child_actor_setup
  bog.thread.child_actor_setup = SPENDER
  table.insert(bog.api.PRICING, 1, { "budgettest-3", 3.0, 3.0 })
  local function spends(p, usd, what)
    local before = limits.spent(bog.session) or 0
    p.max_attempts = 1
    local rec = run_child(p)
    local own = limits.spent(rec.session) or 0
    ok(own == usd, what .. ": it spent $" .. usd .. " (" .. own .. ")")
    ok((limits.spent(bog.session) or 0) - before == usd, what .. ": and so did the one that spawned it")
    return rec
  end
  spends({ task = "answer", model = "budgettest-3" }, 3, "a child that answers at once")
  local rec = spends({ task = "go on", model = "budgettest-3", budget_usd = 5 }, 6, "a child over its own budget stops")
  ok(tostring(rec.exit and rec.exit.why or rec.answer_text):find("budget", 1, true), "for that reason")
  local restore = limits.limit_usd(bog.session, 8)
  spends({ task = "go on", model = "budgettest-3" }, 9, "a child stops at its spawner's budget")
  ok(limits.over_budget(bog.session) ~= nil and limits.left(bog.session) == 0, "which the spawner sees is spent")
  spends({ task = "go on", model = "budgettest-3" }, 0, "and the next one asks nothing")
  restore()
  ok(limits.left(bog.session) == nil, "with no budget there is nothing to be left of")
  bog.thread.child_actor_setup = setup
end

-- ---- a child kept on main: the guard is what it hits --------------------------
bog.thread.child_actors = false
bog.thread.child_actor_setup = nil
local orig = bog.thread.on_actor
bog.thread.on_actor = function() return false end
local c2 = workers.coordinator("fan out", { setup = COORD })
local text2 = c2:wait(60)
ok(text2 and text2:find("refused on the main thread", 1, true),
  "with children on main, the guard refuses the child's turn (" .. tostring(text2) .. ")")
bog.thread.on_actor = orig
bog.api.agent_free_main = false

io.write(string.format("coordinator_children: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
