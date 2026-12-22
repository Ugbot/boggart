-- planner_c.lua -- the C planner core (src/lplanner.c) against the Lua planner
-- it replaces on the hot path (BSWARM-103).
--
-- lua/goap.lua's search_lua and lua/htn.lua's plan_lua are the specification.
-- Several hundred seeded random domains go through both, including the awkward
-- cases: unreachable goals, budget exhaustion, depth limits, banned methods,
-- unknown tasks and actions, float costs. The plans, costs (and their integer
-- or float subtype), trees, final states and failure reasons must be
-- identical. Then a large domain of each kind is timed, and the core must be
-- faster; the numbers are printed for the record.
local goap = require("goap")
local htn = require("htn")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  lua: ", tostring(a), "\n  c:   ", tostring(b), "\n") end
end

ok(goap.core ~= nil, "the core is linked into the binary")
if not goap.core then
  io.write(string.format("planner_c: %d passed, %d failed\n", passed, failed))
  os.exit(1)
end
local core = goap.core

-- deterministic serialisation of plain values, for comparing results
local function ser(v)
  if type(v) ~= "table" then
    if math.type(v) == "float" then return "f" .. tostring(v) end
    return tostring(v)
  end
  local ks = {}
  for k in pairs(v) do ks[#ks + 1] = k end
  table.sort(ks, function(a, b) return tostring(a) < tostring(b) end)
  local out = {}
  for _, k in ipairs(ks) do out[#out + 1] = tostring(k) .. "=" .. ser(v[k]) end
  return "{" .. table.concat(out, ",") .. "}"
end

local function result(a, b)
  if a == nil then return "nil|" .. tostring(b) end
  return ser(a) .. "|" .. ser(b)
end

-- ---- GOAP: random domains ------------------------------------------------------
local seed = 20261222
local function rnd(n) seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n + 1 end

local function rand_cond(atoms, max)
  local c = {}
  for _ = 1, rnd(max + 1) - 1 do c[atoms[rnd(#atoms)]] = rnd(2) == 1 end
  return c
end

local function rand_actions(atoms, n)
  local acts = {}
  for i = 1, n do
    local cost = rnd(3)
    if rnd(10) == 1 then cost = cost + 0.5 end
    acts[i] = { name = "act" .. i, tool = "t" .. rnd(3), pre = rand_cond(atoms, 2),
                effect = rand_cond(atoms, 2), cost = cost }
    if next(acts[i].effect) == nil then acts[i].effect = { [atoms[rnd(#atoms)]] = true } end
    if rnd(8) == 1 then acts[i].cost = nil end
  end
  table.sort(acts, function(x, y) return x.name < y.name end)
  return acts
end

local atoms = { "a", "b", "c", "d", "e", "f", "g", "h" }
for i = 1, 400 do
  local acts = rand_actions(atoms, rnd(10))
  local start, goal = rand_cond(atoms, 4), rand_cond(atoms, 3)
  local limits = { expansions = ({ 3, 20, 5000 })[rnd(3)], plan_len = ({ 2, 64 })[rnd(2)] }
  local want = result(goap.search_lua(start, goal, acts, limits))
  local got = result(core.goap(start, goal, acts, limits.expansions, limits.plan_len))
  eq(want, got, "goap domain " .. i)
end

-- the public entry point takes the core, and an unsupported domain falls back
local function gp(ac) return { name = "x", tool = "t", effect = { [ac] = true } } end
local many = {}
for i = 1, core.max_atoms + 1 do many[i] = gp("atom" .. i) end
eq(core.goap({}, { atom1 = true }, many, 100, 10), false, "a domain over the atom cap is handed back")
local p = goap.search({}, { atom1 = true }, many)
eq(p and p[1], "x", "and goap.search still plans it in Lua")
eq(core.goap({}, { a = true }, { { name = "s", cost = "1", effect = { a = true } } }, 10, 10), false,
   "a string cost is handed back (Lua would coerce it)")

-- ---- HTN: random domains -------------------------------------------------------
local function tree_ser(node)
  if node.kind == "prim" then
    return string.format("P(%s,%s,%s,%s,%s,%s)", node.name, node.tool, ser(node.args),
      ser(node.pre), ser(node.effect), tostring(node.owner))
  end
  local cs = {}
  for i, c in ipairs(node.children) do cs[i] = tree_ser(c) end
  return string.format("T(%s,%s,%s,%s)[%s]", node.name, node.method, tostring(node.key),
    node.order, table.concat(cs, ";"))
end

local function htn_result(tree, final)
  if tree == nil then return "nil|" .. tostring(final) end
  return tree_ser(tree) .. "|" .. ser(final)
end

local saved_actions, saved_tasks = goap.actions, htn.tasks
local saved_limits = { depth = htn.LIMITS.depth, expansions = htn.LIMITS.expansions }

local function rand_sub(ntasks, acts)
  local k = rnd(10)
  if k <= 4 then
    return { task = rnd(12) == 1 and "missing" or ("T" .. rnd(ntasks)) }
  elseif k <= 6 then
    return { action = rnd(10) == 1 and "nope" or acts[rnd(#acts)].name, args = rnd(2) == 1 and { n = k } or nil }
  elseif k <= 9 then
    return { tool = "tool" .. rnd(4), pre = rand_cond(atoms, 1), effect = rand_cond(atoms, 2) }
  end
  return { achieve = rand_cond(atoms, 2) }
end

for i = 1, 400 do
  local acts = rand_actions(atoms, rnd(6) + 1)
  local reg = {}
  for _, a in ipairs(acts) do reg[a.name] = a end
  goap.actions = reg
  htn.tasks = {}
  local ntasks = rnd(4)
  for t = 1, ntasks do
    local methods = {}
    for m = 1, rnd(3) do
      local subs = {}
      for s = 1, rnd(3) do subs[s] = rand_sub(ntasks, acts) end
      methods[m] = { name = "m" .. m, pre = rand_cond(atoms, 1), subtasks = subs,
                     order = rnd(2) == 1 and "unordered" or "ordered" }
    end
    assert(htn.define("T" .. t, { methods = methods }))
  end
  htn.LIMITS.depth = ({ 2, 16 })[rnd(2)]
  htn.LIMITS.expansions = ({ 4, 60, 2000 })[rnd(3)]
  local banned = {}
  if rnd(4) == 1 then banned["T1/m1"] = true end
  local inline = rnd(4) == 1 and { acts[1] } or nil
  local start = rand_cond(atoms, 4)
  local opts = { banned = banned, actions = inline }
  local want = htn_result(htn.plan_lua("T1", start, opts))
  local okc, recs = core.htn("T1", start, htn.tasks, banned, inline, goap.actions,
    (function()
      local l = {}
      for _, a in ipairs(inline or {}) do l[#l + 1] = a end
      if not inline then for _, a in pairs(reg) do l[#l + 1] = a end end
      table.sort(l, function(x, y) return x.name < y.name end)
      return l
    end)(), htn.LIMITS.depth, htn.LIMITS.expansions, goap.LIMITS.expansions, goap.LIMITS.plan_len)
  ok(okc ~= false, "htn domain " .. i .. " is supported by the core")
  local got = htn_result(htn.plan("T1", start, opts))
  eq(want, got, "htn domain " .. i)
end
eq(htn_result(htn.plan_lua("nosuch", {})), htn_result(htn.plan("nosuch", {})), "an unknown root task")
htn.LIMITS.depth, htn.LIMITS.expansions = saved_limits.depth, saved_limits.expansions
goap.actions, htn.tasks = saved_actions, saved_tasks

-- ---- the persistent planner object (planner_c.new) ---------------------------
-- Compiled once from a declared vocabulary, then planned against many times.
-- It runs the same core, so it must give the Lua planner's answers too.
local function truthy(st)
  local t = {}
  for k, v in pairs(st or {}) do if v then t[k] = true end end
  return t
end
local function step_names(r)
  local t = {}
  for i, s in ipairs(r.steps) do t[i] = s.action end
  return t
end

for i = 1, 200 do
  local acts = rand_actions(atoms, rnd(10))
  local start, goal = rand_cond(atoms, 4), rand_cond(atoms, 3)
  local limits = { expansions = ({ 3, 20, 5000 })[rnd(3)], plan_len = ({ 2, 64 })[rnd(2)] }
  local p = core.new{ atoms = atoms }
  for _, a in ipairs(acts) do p:action(a.name, a) end
  local want = result(goap.search_lua(start, goal, acts, limits))
  local r, why = p:plan(start, { state = goal },
    { goap_expansions = limits.expansions, plan_len = limits.plan_len })
  local got = r and result(step_names(r), r.cost) or result(nil, why)
  eq(want, got, "persistent goap domain " .. i)
end

local function flat(tree, out)
  out = out or {}
  if tree.kind == "prim" then out[#out + 1] = tree.name
  else for _, c in ipairs(tree.children) do flat(c, out) end end
  return out
end

for i = 1, 200 do
  local acts = rand_actions(atoms, rnd(6) + 1)
  local reg = {}
  for _, a in ipairs(acts) do reg[a.name] = a end
  goap.actions = reg
  htn.tasks = {}
  local p = core.new{ atoms = atoms }
  for _, a in ipairs(acts) do p:action(a.name, a) end
  local ntasks = rnd(4)
  for t = 1, ntasks do
    local methods = {}
    for m = 1, rnd(3) do
      local subs = {}
      for s = 1, rnd(3) do
        local sub = rand_sub(ntasks, acts)
        if sub.action == "nope" then sub.action = acts[1].name end   -- undeclared: an error here
        subs[s] = sub
      end
      methods[m] = { name = "m" .. m, pre = rand_cond(atoms, 1), subtasks = subs }
    end
    assert(htn.define("T" .. t, { methods = methods }))
    p:task("T" .. t, methods)
  end
  htn.LIMITS.depth = ({ 2, 16 })[rnd(2)]
  htn.LIMITS.expansions = ({ 4, 60, 2000 })[rnd(3)]
  local banned = {}
  if rnd(4) == 1 then banned["T1/m1"] = true end
  local start = rand_cond(atoms, 4)
  local tree, final = htn.plan_lua("T1", start, { banned = banned })
  local want = tree and (ser(flat(tree)) .. "|" .. ser(truthy(final))) or ("nil|" .. tostring(final))
  local r, why = p:plan(start, { task = "T1" },
    { banned = banned, depth = htn.LIMITS.depth, expansions = htn.LIMITS.expansions })
  local got = r and (ser(step_names(r)) .. "|" .. ser(r.state)) or ("nil|" .. tostring(why))
  eq(want, got, "persistent htn domain " .. i)
end
htn.LIMITS.depth, htn.LIMITS.expansions = saved_limits.depth, saved_limits.expansions
goap.actions, htn.tasks = saved_actions, saved_tasks

do
  local function err(f)
    local okf, e = pcall(f)
    return not okf and tostring(e) or "no error"
  end
  local p = core.new{ atoms = { "built", "tested", "shipped" } }
  eq(core.LIMITS.max_atoms, core.max_atoms, "LIMITS carries the atom cap")
  ok(err(function() p:action("build", { effect = { biult = true } }) end):find("undeclared atom 'biult'", 1, true),
     "a misspelled atom in an action is an error, not a new atom")
  p:action("build", { effect = { built = true }, cost = 2, dispatch = { tool = "make" } })
  p:action("test", { pre = { built = true }, effect = { tested = true }, dispatch = 7 })
  ok(err(function() p:action("build", { effect = { built = true } }) end):find("already declared", 1, true),
     "an action cannot be redeclared")
  ok(err(function() p:task("ship", { { name = "m", subtasks = { { action = "deploy" } } } }) end)
     :find("undeclared action 'deploy'", 1, true), "a task naming an undeclared action is an error")
  -- that failure left nothing half-defined: the task can still be defined
  p:task("ship", { methods = {
    { name = "fast", pre = { tested = true }, subtasks = { { tool = "push", effect = { shipped = true } } } },
    { name = "full", subtasks = { { achieve = { tested = true } }, { task = "ship" } } },
  } })
  ok(err(function() p:task("ship", { { name = "x", subtasks = {} } }) end):find("already defined", 1, true),
     "a task cannot be redefined")
  local r = assert(p:plan({}, { task = "ship" }))
  eq(ser(step_names(r)), ser({ "build", "test", "push" }), "htn plan through achieve and recursion")
  eq(r.kind, "htn", "htn result kind")
  eq(r.cost, 4, "htn cost sums actions and inline steps")
  eq(ser(r.methods), ser({ "ship/full", "ship/fast" }), "the methods taken, in order")
  eq(ser(r.state), ser({ built = true, tested = true, shipped = true }), "the state after the plan")
  eq(r.steps[1].dispatch.tool, "make", "dispatch values come back untouched")
  eq(r.steps[2].dispatch, 7, "dispatch values come back untouched (number)")
  local g = assert(p:plan({ built = true, unrelated = true }, { state = { tested = true } }))
  eq(ser(step_names(g)), ser({ "test" }), "goap plan from a state with undeclared atoms in it")
  eq(g.kind, "goap", "goap result kind")
  ok(err(function() p:plan({}, { state = { tseted = true } }) end):find("undeclared atom 'tseted'", 1, true),
     "an undeclared goal atom is an error")
  local n, why = p:plan({}, { task = "nosuch" })
  eq(tostring(n) .. "|" .. tostring(why), "nil|unknown task: nosuch", "an unknown root task")
  p:task("later", { { name = "m", subtasks = { { task = "never" } } } })
  n, why = p:plan({}, { task = "later" })
  eq(why, "unknown task: never", "a task named but never defined fails as unknown")
  n, why = p:plan({}, { task = "ship" }, { banned = { ["ship/full"] = true } })
  eq(why, "method ship/full failed earlier in this run", "banned methods are honoured per call")
  ok(p:plan({}, { task = "ship" }) ~= nil, "and the ban does not outlive the call")
  local d = p:describe()
  ok(d:find("3/256 atoms, 2 actions, 3 tasks", 1, true), "describe counts the domain")
  ok(d:find("action test (cost 1): pre built => +tested", 1, true), "describe shows an action")
  ok(d:find("task ship: fast(1 steps) full(2 steps)", 1, true), "describe shows a task's methods")
  ok(d:find("task never: named but not defined", 1, true), "describe shows a dangling task name")
  local small = core.new{ max_atoms = 2 }
  ok(err(function() small:atoms{ "a", "b", "c" } end):find("atom budget of 2 exceeded by 'c'", 1, true),
     "the declared atom budget is enforced")
  ok(err(function() core.new{ max_atoms = core.max_atoms + 1 } end):find("max_atoms must be", 1, true),
     "a budget over the compile-time cap is refused")
  -- names are owned by the planner: the Lua strings they came from can go
  local q = core.new()
  q:atoms{ string.rep("z", 3) .. "x" }
  q:action(table.concat({ "dyn", "amic" }), { effect = { zzzx = true } })
  collectgarbage(); collectgarbage()
  eq(step_names(assert(q:plan({}, { state = { zzzx = true } })))[1], "dynamic", "owned names survive a GC")
end

-- ---- bench: a large domain of each kind -----------------------------------------
local function timeit(f)
  local best = math.huge
  for _ = 1, 3 do
    local t0 = os.clock()
    f()
    best = math.min(best, os.clock() - t0)
  end
  return best
end

-- GOAP: a 60-step chain to the goal among 150 always-applicable distractors,
-- so every expansion generates ~150 children.
do
  local acts, goal = {}, {}
  for i = 1, 60 do
    goal["g" .. i] = true
    acts[#acts + 1] = { name = string.format("step%03d", i), tool = "s",
      pre = i > 1 and { ["g" .. (i - 1)] = true } or {}, effect = { ["g" .. i] = true }, cost = 1 }
  end
  for j = 1, 150 do
    acts[#acts + 1] = { name = string.format("noise%03d", j), tool = "n",
      effect = { ["n" .. j] = true }, cost = 1 }
  end
  table.sort(acts, function(x, y) return x.name < y.name end)
  local lim = { expansions = 5000, plan_len = 64 }
  local a, b = goap.search_lua({}, goal, acts, lim)
  local c, d = core.goap({}, goal, acts, lim.expansions, lim.plan_len)
  eq(result(a, b), result(c, d), "large goap domain: same plan")
  eq(a and #a, 60, "large goap domain: the plan is the chain")
  local tl = timeit(function() goap.search_lua({}, goal, acts, lim) end)
  local tc = timeit(function() core.goap({}, goal, acts, lim.expansions, lim.plan_len) end)
  ok(tc < tl, "the core is faster on the large goap domain")
  io.write(string.format("bench goap 60-step/210 actions: lua %.2f ms, c %.3f ms (%.0fx)\n",
    tl * 1000, tc * 1000, tl / math.max(tc, 1e-9)))
  -- the persistent object compiles once; a caller that replans per turn pays
  -- only the search
  local atomset, names = {}, {}
  for _, a in ipairs(acts) do
    for k in pairs(a.pre or {}) do atomset[k] = true end
    for k in pairs(a.effect) do atomset[k] = true end
  end
  for k in pairs(atomset) do names[#names + 1] = k end
  table.sort(names)
  local p = core.new{ atoms = names }
  for _, x in ipairs(acts) do p:action(x.name, x) end
  local r = assert(p:plan({}, { state = goal }))
  eq(ser(step_names(r)) .. "|" .. r.cost, ser(a) .. "|" .. b, "large goap domain: the object finds the same plan")
  local tp = timeit(function() p:plan({}, { state = goal }) end)
  ok(tp < tl, "the object is faster than Lua on the large goap domain")
  io.write(string.format("bench goap object (compiled once): %.3f ms (%.0fx lua, %.1fx per-call c)\n",
    tp * 1000, tl / math.max(tp, 1e-9), tc / math.max(tp, 1e-9)))
end

-- HTN: L1..L7, each with two methods that decompose the rest of the chain and
-- then fail, and a third that works, so the planner backtracks through 3^7
-- decompositions before it finds the plan.
do
  goap.actions = {}
  htn.tasks = {}
  local N = 7
  for i = 1, N do
    local nxt = i < N and { task = "L" .. (i + 1) } or { tool = "leaf", effect = { done = true } }
    local dead = { tool = "dead", pre = { ["never" .. i] = true } }
    assert(htn.define("L" .. i, { methods = {
      { name = "a", subtasks = { nxt, dead } },
      { name = "b", subtasks = { nxt, dead } },
      { name = "c", subtasks = { nxt } },
    } }))
  end
  htn.LIMITS.expansions = 1000000
  htn.LIMITS.depth = 64
  local t1, f1 = htn.plan_lua("L1", {})
  local t2, f2 = htn.plan("L1", {})
  ok(t1 ~= nil, "large htn domain plans")
  eq(htn_result(t1, f1), htn_result(t2, f2), "large htn domain: same tree")
  local tl = timeit(function() htn.plan_lua("L1", {}) end)
  local tc = timeit(function() htn.plan("L1", {}) end)
  ok(tc < tl, "the core is faster on the large htn domain")
  io.write(string.format("bench htn 7-level backtracking: lua %.2f ms, c %.3f ms (%.0fx)\n",
    tl * 1000, tc * 1000, tl / math.max(tc, 1e-9)))
  htn.LIMITS.depth, htn.LIMITS.expansions = saved_limits.depth, saved_limits.expansions
  goap.actions, htn.tasks = saved_actions, saved_tasks
end

io.write(string.format("planner_c: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
