-- htn.lua -- HTN methods, backtracking and replanning (lua/htn.lua), and
-- unordered subtasks as claimable work items (lua/workitems.lua). The planner
-- and executor are driven with a stub dispatcher and a local world table so the
-- run is hermetic; parallel workers are coroutines driven round-robin, the way
-- a swarm's actors share one Lua state. The tools are then exercised through
-- the REAL registry.
local htn = require("htn")
local work = require("workitems")
local tools = require("tools")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- A world the executor reads and writes instead of the blackboard.
local function world(init)
  local w = {}
  for k, v in pairs(init or {}) do if v then w[k] = true end end
  return {
    state = w,
    snapshot = function() local s = {} for k in pairs(w) do s[k] = true end return s end,
    apply = function(e) for k, v in pairs(e or {}) do w[k] = v and true or nil end end,
  }
end

local calls
local fail_tools = {}
local function dispatch(name, args)
  calls[#calls + 1] = name
  if fail_tools[name] then return "Tool error: [runtime] " .. name .. " failed" end
  return "ran " .. name
end

local function run(root, w, extra)
  local o = { dispatch = dispatch, snapshot = w.snapshot, apply = w.apply, worker = "lead" }
  for k, v in pairs(extra or {}) do o[k] = v end
  return htn.run(root, o)
end

local function names(tree, out)
  out = out or {}
  if tree.kind == "prim" then out[#out + 1] = tree.name
  else for _, c in ipairs(tree.children) do names(c, out) end end
  return out
end

-- ---- planning: the first method whose precondition holds -------------------
assert(htn.define("deliver", { methods = {
  { name = "drive", pre = { has_car = true }, subtasks = { { tool = "drive" } } },
  { name = "walk",  subtasks = { { tool = "walk" } } },
} }))
local tree = htn.plan("deliver", { has_car = true })
eq(tree.method, "drive", "plan picks the first applicable method")
tree = htn.plan("deliver", {})
eq(tree.method, "walk", "a failed precondition falls back to the second method")

-- ---- planning: backtracking across levels ----------------------------------
-- 'prepare' prefers 'cheap', which does not give 'ready'; the planner only
-- learns that when 'finish' (a later sibling) fails, and must come back into
-- 'prepare' for its second method. A retry of the innermost method alone
-- would not find this plan.
assert(htn.define("prepare", { methods = {
  { name = "cheap",    subtasks = { { tool = "skim", effect = { skimmed = true } } } },
  { name = "thorough", subtasks = { { tool = "study", effect = { ready = true } } } },
} }))
assert(htn.define("job", { subtasks = {
  { task = "prepare" },
  { tool = "finish", pre = { ready = true }, effect = { finished = true } },
} }))
tree = htn.plan("job", {})
ok(tree ~= nil, "backtracking finds a plan")
eq(table.concat(names(tree), ","), "study,finish", "backtracking re-chose the earlier subtask's method")

local none, why = htn.plan("job", {}, { banned = { ["prepare/thorough"] = true } })
ok(none == nil and why:find("prepare/thorough failed earlier"), "no plan when the only working method is banned")

-- ---- execution: a failing step falls back to the second method -------------
-- Method 'fast' does a real step (whose effect lands) and then fails. The
-- replan runs from the CURRENT world, where 'staged' now holds, and 'safe'
-- requires exactly that, so this also proves the replan saw the new state.
assert(htn.define("ship", { methods = {
  { name = "fast", subtasks = { { tool = "stage", effect = { staged = true } }, { tool = "boom" } } },
  { name = "safe", pre = { staged = true }, subtasks = { { tool = "upload", effect = { shipped = true } } } },
} }))
fail_tools = { boom = true }
calls = {}
local w = world()
local r = run("ship", w)
ok(r.ok, "ship eventually succeeds")
eq(#r.attempts, 2, "one failed attempt, one replan")
eq(r.attempts[1].banned, "ship/fast", "the failing method is excluded from the replan")
eq(r.tree.method, "safe", "the replan took the second method")
eq(table.concat(calls, ","), "stage,boom,upload", "steps ran in order across the replan")
ok(w.state.staged and w.state.shipped, "effects of both attempts are on the world")

-- ---- replan is bounded ------------------------------------------------------
local many = {}
for i = 1, 6 do many[i] = { name = "m" .. i, subtasks = { { tool = "boom" } } } end
assert(htn.define("hopeless", { methods = many }))
calls = {}
r = run("hopeless", world(), { replans = 2 })
ok(not r.ok, "a task that always fails does not succeed")
eq(#r.attempts, 3, "first plan plus two replans, then stop")
ok(r.error:find("replan limit 2"), "the error names the replan limit")

-- A failure with no method left reports why there is no plan.
assert(htn.define("doomed", { subtasks = { { tool = "boom" } } }))
r = run("doomed", world())
ok(not r.ok and r.error:find("no plan after failure"), "no alternative left: no plan, with the failure")
fail_tools = {}

-- ---- a stale precondition replans without banning the method --------------
-- The world drops 'door_open' after planning (as another agent would); the
-- executor notices before dispatch and replans, now through 'unlock'.
assert(htn.define("enter", { methods = {
  { name = "walk_in", pre = { door_open = true },
    subtasks = { { tool = "noop" }, { tool = "step_in", pre = { door_open = true } } } },
  { name = "unlock", subtasks = { { tool = "unlock" }, { tool = "step_in" } } },
} }))
w = world({ door_open = true })
calls = {}
r = run("enter", w, { dispatch = function(name, a)
  if name == "noop" then w.state.door_open = nil end
  return dispatch(name, a)
end })
ok(r.ok, "stale precondition: run recovers")
eq(r.attempts[1].banned, nil, "a stale precondition bans nothing")
eq(r.tree.method, "unlock", "and the replan picks the method that fits the new world")

-- ---- work board: distinct takes, dependencies, leases ----------------------
work.reset()
local ids = work.post("g", { { title = "a" }, { title = "b" }, { title = "c", depends_on = {} } })
eq(#ids, 3, "post returns an id per item")
local t1, t2, t3 = work.take_work("w1"), work.take_work("w2"), work.take_work("w3")
ok(t1 and t2 and t3, "three workers each take an item")
ok(t1.id ~= t2.id and t2.id ~= t3.id and t1.id ~= t3.id, "each worker took a distinct item")
eq(work.take_work("w4"), nil, "nothing left to take")
ok(not work.done(t1.id, "w2"), "only the holder may finish an item")
ok(work.done(t1.id, "w1", "x"), "the holder finishes it")

work.reset()
local first = work.post("d", { { title = "first" } })
work.post("d", { { title = "second", depends_on = { first[1] } } })
local a1 = work.take_work("w1")
eq(a1.title, "first", "first item taken")
eq(work.take_work("w2"), nil, "a dependent item waits for its dependency")
work.done(a1.id, "w1")
eq(work.take_work("w2").title, "second", "the dependent item opens once its dependency is done")

work.reset()
local now = 1000
-- the board's leases run on the blackboard's clock (lua/bb.lua)
local sbb = require("bb")
local real_now = sbb.now
sbb.now = function() return now end
work.post("l", { { title = "leased" } })
local held = work.take_work("dead")
eq(work.take_work("alive"), nil, "a live lease is respected")
now = now + work.LIMITS.lease_s + 1
local re = work.take_work("alive")
ok(re and re.id == held.id and re.owner == "alive", "an expired lease goes to the next taker")
ok(not work.done(held.id, "dead"), "the expired holder can no longer finish it")
sbb.now = real_now
work.reset()

-- ---- unordered subtasks run as parallel work items -------------------------
-- 'fanout' posts three unordered subtasks; three coroutine workers (the
-- executor itself plus two idle workers) each take a distinct one. Each tool
-- yields once mid-run, so the takes genuinely interleave. 'merge' is ordered
-- after the group and must only run once all three are done.
assert(htn.define("fanout", { subtasks = {
  { task = "parts" },
  { tool = "merge", pre = { a = true, b = true, c = true }, effect = { merged = true } },
} }))
assert(htn.define("parts", { order = "unordered", subtasks = {
  { tool = "part_a", effect = { a = true } },
  { tool = "part_b", effect = { b = true } },
  { tool = "part_c", effect = { c = true } },
} }))

local function scheduler()
  local by_tool, done_at = {}, {}
  local function slow(name, args)
    local who = tostring(bog and bog.current_agent or "?")
    if name:match("^part_") then
      by_tool[name] = who
      coroutine.yield()
    end
    calls[#calls + 1] = name
    done_at[name] = #calls
    if fail_tools[name] then return "Tool error: [runtime] " .. name .. " failed" end
    return "ran " .. name
  end
  return by_tool, done_at, slow
end

local function drive(actors)
  -- round-robin until every actor is dead; bounded so a bug cannot hang ctest
  for _ = 1, 1000 do
    local alive = false
    for _, a in ipairs(actors) do
      if coroutine.status(a.co) ~= "dead" then
        alive = true
        bog.current_agent = a.id
        local okr, err = coroutine.resume(a.co)
        bog.current_agent = nil
        if not okr then error(err) end
      end
    end
    if not alive then return true end
  end
  return false
end

local function worker_loop(id, stop)
  return { id = id, co = coroutine.create(function()
    while not stop.flag do
      if not htn.work_once(id) then coroutine.yield() end
    end
  end) }
end

calls = {}
w = world()
local by_tool, done_at, slow = scheduler()
local stop = { flag = false }
local result
local lead = { id = "lead", co = coroutine.create(function()
  result = htn.run("fanout", { dispatch = slow, snapshot = w.snapshot, apply = w.apply,
    worker = "lead", wait = function() coroutine.yield(); return true end })
  stop.flag = true
end) }
ok(drive({ lead, worker_loop("w1", stop), worker_loop("w2", stop) }), "the swarm finished")
ok(result and result.ok, "fanout completed")
local owners, seen = {}, 0
for _, t in ipairs({ "part_a", "part_b", "part_c" }) do
  if by_tool[t] and not owners[by_tool[t]] then owners[by_tool[t]] = true; seen = seen + 1 end
end
eq(seen, 3, "three workers each took a distinct unordered subtask")
ok(done_at.merge > done_at.part_a and done_at.merge > done_at.part_b
  and done_at.merge > done_at.part_c, "the parent continued only after every item was done")
ok(w.state.merged, "the ordered step after the group ran")
eq(#work.list(), 0, "the finished group was cleared from the board")

-- ---- a failed work item fails the parent and replans -----------------------
assert(htn.define("build", { methods = {
  { name = "parallel", order = "unordered", subtasks = {
      { tool = "part_a", effect = { a = true } }, { tool = "part_bad" } } },
  { name = "serial", subtasks = { { tool = "serial_build", effect = { built = true } } } },
} }))
fail_tools = { part_bad = true }
calls = {}
w = world()
by_tool, done_at, slow = scheduler()
stop = { flag = false }
result = nil
lead = { id = "lead", co = coroutine.create(function()
  result = htn.run("build", { dispatch = slow, snapshot = w.snapshot, apply = w.apply,
    worker = "lead", wait = function() coroutine.yield(); return true end })
  stop.flag = true
end) }
ok(drive({ lead, worker_loop("w1", stop) }), "the failing swarm finished")
ok(result and result.ok, "the parent recovered by replanning")
eq(result.attempts[1].ok, false, "the unordered attempt failed")
eq(result.attempts[1].banned, "build/parallel", "the failed item banned the unordered method")
eq(result.tree.method, "serial", "the replan took the serial method")
ok(w.state.built, "the fallback ran")
fail_tools = {}

-- ---- a model-driven worker through the take_work/work_done tools -----------
-- The executor cannot run the item itself here (it is busy elsewhere); a model
-- agent takes it through the tool, reports done, and the executor applies the
-- item's planned effect on its behalf.
work.reset()
assert(htn.define("ask", { order = "unordered", subtasks = {
  { tool = "local_part", effect = { l = true } },
  { tool = "model_part", effect = { m = true } },
} }))
w = world()
calls = {}
local model_took
result = nil
lead = { id = "lead", co = coroutine.create(function()
  result = htn.run("ask", { dispatch = function(n, a)
      -- mid-run, so the model gets a turn to take the other item
      coroutine.yield()
      return dispatch(n, a)
    end, snapshot = w.snapshot, apply = w.apply,
    worker = "lead", wait = function() coroutine.yield(); return true end })
end) }
local model = { id = "model", co = coroutine.create(function()
  while true do
    local out = tools.run("take_work", {})
    if out ~= "(no work)" then
      model_took = out
      local id = out:match("work item (%S+)")
      coroutine.yield()
      ok(tools.run("work_done", { id = id, result = "did it" }):find("done"), "work_done reports")
      return
    end
    coroutine.yield()
  end
end) }
ok(drive({ lead, model }), "model and executor finished")
ok(result and result.ok, "the group completed with a model-held item")
ok(model_took and model_took:find("work item"), "take_work handed the model an item")
ok(w.state.l and w.state.m, "the model's item effect was applied by the executor")
eq(#calls, 1, "the executor ran only the item the model did not take")

-- ---- wiring: tools in the real registry ------------------------------------
for _, n in ipairs({ "define_htn", "htn", "take_work", "work_done", "work_failed", "work_items" }) do
  ok(tools.registry[n] ~= nil, n .. " is registered")
end
work.reset()
eq(tools.run("take_work", {}), "(no work)", "take_work on an empty board")
ok(tools.run("work_done", { id = "999" }):find("Tool error"), "work_done on an unknown item is an error")

local bb = require("blackboard")
bb.clear()
local d = tools.run("define_htn", { name = "probe_htn", methods = {
  { name = "only", subtasks = { { tool = "tasks", effect = { probed = true } } } },
} })
ok(d:find("Defined HTN task 'probe_htn'"), "define_htn defines through the registry")
local shown = tools.run("htn", { task = "probe_htn" })
ok(shown:find("probe_htn") and shown:find("tool tasks"), "htn returns the decomposition")
ok(not bb.get("probed"), "plan-only did not touch the blackboard")
local ran = tools.run("htn", { task = "probe_htn", execute = true })
ok(ran:find("attempt 1: ok"), "htn execute runs through the registry")
ok(bb.get("probed"), "execute applied the effect to the blackboard")
-- define_htn stores the task on the shared blackboard: a process that never
-- saw the definition (here: the same one, its memory wiped) plans with it
ok(d:find("stored", 1, true), "define_htn stores the task: " .. d)
htn.tasks.probe_htn = nil
shown = tools.run("htn", { task = "probe_htn" })
ok(shown:find("tool tasks"), "a task missing from memory is loaded from the store: " .. shown)
local sbb2 = require("bb")
local stored = sbb2.get(htn.STORE_PREFIX .. "probe_htn")
ok(type(stored) == "table" and stored.methods[1].name == "only", "the stored form is the task's methods")
-- a newer stored version (another process redefining it) replaces the loaded copy
sbb2.put(htn.STORE_PREFIX .. "probe_htn", { methods = {
  { name = "v2", subtasks = { { tool = "tasks_v2" } } } } })
ok(tools.run("htn", { task = "probe_htn" }):find("tool tasks_v2"), "a newer stored definition wins over the loaded one")
-- but a definition this process made itself in Lua is not overridden
assert(htn.define("probe_htn", { subtasks = { { tool = "mine" } } }))
sbb2.put(htn.STORE_PREFIX .. "probe_htn", { methods = {
  { name = "v3", subtasks = { { tool = "tasks_v3" } } } } })
ok(tools.run("htn", { task = "probe_htn" }):find("tool mine"), "a local Lua definition is not replaced by the store")
htn.forget("probe_htn")
sbb2.del(htn.STORE_PREFIX .. "probe_htn")
ok(htn.tasks.probe_htn == nil and sbb2.get(htn.STORE_PREFIX .. "probe_htn") == nil, "forget drops it")
ok(tools.run("define_htn", { name = "bad", methods = { { subtasks = { { tool = "x", task = "y" } } } } })
  :find("exactly one"), "define_htn rejects an ambiguous subtask")
ok(tools.run("htn", { task = "nope" }):find("no HTN task"), "htn rejects an unknown task")

io.write(string.format("htn: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
