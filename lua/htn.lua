-- htn.lua -- hierarchical task networks: compound tasks with alternative
-- methods, planned with backtracking, executed with a replan loop, and with an
-- unordered method's subtasks run as claimable work items (lua/workitems.lua,
-- on the shared blackboard, so workers in other boggart processes take them).
--
-- lua/plan.lua is HTN's degenerate case (one method, all ordered, no
-- preconditions) and lua/goap.lua is its search half. This module is the part
-- between them that docs/planner.md §3 and docs/runtime-plan.md §2 describe:
--
--   * A compound task has ordered METHODS. Each method has a precondition
--     (`pre`, {atom=bool} over the blackboard's closed world), an `order`
--     ("ordered" | "unordered") and a list of subtasks.
--   * PLANNING is SHOP-style total-order decomposition over a simulated world
--     state: the first method whose precondition holds and whose subtasks all
--     decompose is taken; when a later subtask cannot be decomposed the planner
--     backtracks into earlier choices (continuation-passing, so every choice
--     point is revisited, not just the innermost), bounded by an expansion
--     budget.
--   * EXECUTION walks the plan. Ordered subtasks run in sequence; unordered
--     subtasks are posted to the work board as one group, which any worker may
--     take from (the executor itself included, or a worker in another process:
--     each item carries its subtree as data and the world it was planned in),
--     and the parent completes only when every item in the group is done.
--   * REPLAN: when a step fails during execution, the method that chose it is
--     banned for the rest of the run and the planner runs again from the
--     CURRENT world state (the effects of the steps that did succeed stay). A
--     task with a second method therefore falls back to it; one with none
--     backtracks to its parent's alternatives. Bounded by a replan limit.
--
-- A subtask is one of:
--   { task = "name" }                       -- a compound task
--   { action = "name" }                     -- a GOAP action (goap.define)
--   { tool = "x", args=, pre=, effect= }    -- an inline primitive
--   { achieve = {atom=bool} }               -- GOAP search for a sub-sequence
--
-- Unordered subtasks are planned against the simulated state in listed order,
-- but executed in whatever order workers take them; the author asserts they do
-- not depend on one another's effects (that is what "unordered" means).
local goap = require("goap")
local bb = require("blackboard")
local work = require("workitems")
local json = require("json")

local M = {}

M.LIMITS = {
  depth = 16,            -- decomposition depth (a recursive domain cannot run away)
  expansions = 2000,     -- planner nodes visited per plan, backtracking included
  subtasks = 64,         -- per method
  methods = 16,          -- per task
  replans = 3,           -- replans after the first plan, per run
  steps = 512,           -- primitives executed per run, across replans
  group_wait_s = 3600,   -- how long an unordered group may wait on other workers
  poll_ms = 250,         -- how often a waiting executor rechecks its group
}

M.tasks = {}   -- name -> { description=, methods={...} }
local loaded = {}   -- name -> version of the stored definition now in M.tasks (below)

-- ---- domain ----------------------------------------------------------------

local function is_error(res)
  return type(res) == "string" and res:sub(1, 11) == "Tool error:"
end

local function kind_of(s)
  local n, k = 0, nil
  for _, f in ipairs({ "task", "action", "tool", "achieve" }) do
    if s[f] ~= nil then n = n + 1; k = f end
  end
  if n ~= 1 then return nil end
  return k
end

local function validate_method(m, where)
  if type(m) ~= "table" then return where .. " must be a table" end
  if m.pre ~= nil and type(m.pre) ~= "table" then return where .. " 'pre' must be {atom=bool}" end
  if m.order ~= nil and m.order ~= "ordered" and m.order ~= "unordered" then
    return where .. " 'order' must be 'ordered' or 'unordered'"
  end
  if type(m.subtasks) ~= "table" or #m.subtasks == 0 then
    return where .. " needs at least one subtask"
  end
  if #m.subtasks > M.LIMITS.subtasks then
    return string.format("%s has too many subtasks (%d > %d)", where, #m.subtasks, M.LIMITS.subtasks)
  end
  for i, s in ipairs(m.subtasks) do
    local sw = where .. " subtask " .. i
    if type(s) ~= "table" then return sw .. " must be a table" end
    local k = kind_of(s)
    if not k then return sw .. " needs exactly one of task/action/tool/achieve" end
    if k == "achieve" and type(s.achieve) ~= "table" then return sw .. " 'achieve' must be {atom=bool}" end
    if (k == "task" or k == "action" or k == "tool") and type(s[k]) ~= "string" then
      return sw .. " '" .. k .. "' must be a name"
    end
    for _, f in ipairs({ "pre", "effect" }) do
      if s[f] ~= nil and type(s[f]) ~= "table" then return sw .. " '" .. f .. "' must be {atom=bool}" end
    end
  end
end

-- spec = { description=, methods = { {name=, pre=, order=, subtasks=}, ... } },
-- or the shorthand { subtasks=, order=, pre= } for a single method.
function M.define(name, spec)
  if type(name) ~= "string" or not name:match("^[%a_][%w_]*$") then
    return nil, "task name must match [A-Za-z_][A-Za-z0-9_]*"
  end
  if type(spec) ~= "table" then return nil, "task spec must be a table" end
  local methods = spec.methods
  if methods == nil and spec.subtasks ~= nil then
    methods = { { name = "default", pre = spec.pre, order = spec.order, subtasks = spec.subtasks } }
  end
  if type(methods) ~= "table" or #methods == 0 then return nil, "a task needs at least one method" end
  if #methods > M.LIMITS.methods then
    return nil, string.format("too many methods (%d > %d)", #methods, M.LIMITS.methods)
  end
  local out = {}
  for i, m in ipairs(methods) do
    local err = validate_method(m, "method " .. (m.name or i))
    if err then return nil, err end
    out[i] = { name = m.name or tostring(i), pre = m.pre or {},
               order = m.order or "ordered", subtasks = m.subtasks }
  end
  M.tasks[name] = { description = spec.description or name, methods = out }
  loaded[name] = nil   -- a definition made here is this process's own until stored
  return true
end

-- ---- persisted tasks ---------------------------------------------------------
-- A task defined through define_htn is kept on the shared blackboard under
-- "htn.task/<name>", so it survives a restart and every boggart process on the
-- machine can plan with it. Lua code that defines its own domain (a skill, a
-- test) keeps it in memory only; such a definition is never replaced by a
-- stored one, while a stored one already loaded is replaced when another
-- process stores a newer version.
M.STORE_PREFIX = "htn.task/"

local function shared() return require("bb") end

function M.persist(name)
  local t = M.tasks[name]
  if not t then return nil, "no HTN task named '" .. tostring(name) .. "'" end
  local ok, v = pcall(shared().put, M.STORE_PREFIX .. name,
    { description = t.description, methods = t.methods })
  if not ok then return nil, "cannot store task: " .. tostring(v) end
  loaded[name] = v
  return v
end

function M.forget(name)
  M.tasks[name] = nil
  if loaded[name] then
    loaded[name] = nil
    pcall(shared().del, M.STORE_PREFIX .. name)
  end
end

-- Pull in stored tasks this process lacks or holds an older copy of. Cheap (one
-- indexed read), so planning calls it every time rather than caching staleness.
function M.load()
  local ok, rows = pcall(shared().facts, M.STORE_PREFIX)
  if not ok then return 0 end
  local n = 0
  for _, r in ipairs(rows) do
    local name = r.key:sub(#M.STORE_PREFIX + 1)
    local stale = M.tasks[name] == nil or (loaded[name] ~= nil and loaded[name] < r.version)
    if stale and type(r.value) == "table" then
      if M.define(name, r.value) then
        loaded[name] = r.version
        n = n + 1
      end
    end
  end
  return n
end

-- ---- planning --------------------------------------------------------------

local function satisfies(state, cond)
  for atom, want in pairs(cond or {}) do
    if (state[atom] == true) ~= (want == true) then return false end
  end
  return true
end

local function apply_effect(state, effect)
  local s = {}
  for atom in pairs(state) do s[atom] = true end
  for atom, val in pairs(effect or {}) do
    if val then s[atom] = true else s[atom] = nil end
  end
  return s
end

local function action_named(name, actions)
  if actions then
    for _, a in ipairs(actions) do if a.name == name then return a end end
  end
  return goap.actions[name]
end

local function action_list(actions)
  local list = {}
  if actions then
    for _, a in ipairs(actions) do list[#list + 1] = a end
  else
    for _, a in pairs(goap.actions) do list[#list + 1] = a end
  end
  table.sort(list, function(x, y) return (x.name or "") < (y.name or "") end)
  return list
end

local function leaf(name, tool, args, pre, effect, owner)
  return { kind = "prim", name = name, tool = tool, args = args or {},
           pre = pre or {}, effect = effect or {}, owner = owner }
end

-- Continuation-passing decomposition. dec(...) calls k(tree, state) for each
-- way `sub` can be decomposed, in preference order, and returns the first truthy
-- thing k returns; so when a later sibling fails, control comes back here and
-- the next alternative is tried. That is full backtracking, not just a retry of
-- the innermost method. ctx carries the budget, bans and the last reason.
local dec

local function dec_list(list, i, state, depth, ctx, owner, acc, k)
  if i > #list then return k(acc, state) end
  return dec(list[i], state, depth, ctx, owner, function(tree, s2)
    local acc2 = {}
    for j = 1, #acc do acc2[j] = acc[j] end
    acc2[#acc2 + 1] = tree
    return dec_list(list, i + 1, s2, depth, ctx, owner, acc2, k)
  end)
end

dec = function(sub, state, depth, ctx, owner, k)
  ctx.expansions = ctx.expansions + 1
  if ctx.expansions > M.LIMITS.expansions then
    ctx.exhausted = true
    ctx.why = string.format("planner budget exhausted (%d expansions)", M.LIMITS.expansions)
    return nil
  end
  if depth > M.LIMITS.depth then
    ctx.why = string.format("decomposition depth exceeded %d (cycle?)", M.LIMITS.depth)
    return nil
  end

  if sub.task then
    local t = M.tasks[sub.task]
    if not t then ctx.why = "unknown task: " .. sub.task; return nil end
    for _, m in ipairs(t.methods) do
      local key = sub.task .. "/" .. m.name
      if ctx.banned[key] then
        ctx.why = "method " .. key .. " failed earlier in this run"
      elseif not satisfies(state, m.pre) then
        ctx.why = "method " .. key .. " precondition does not hold"
      else
        local r = dec_list(m.subtasks, 1, state, depth + 1, ctx, key, {}, function(children, s2)
          return k({ kind = "task", name = sub.task, method = m.name, key = key,
                     order = m.order, children = children }, s2)
        end)
        if r then return r end
        if ctx.exhausted then return nil end
      end
    end
    return nil
  end

  if sub.achieve then
    local names, cost = goap.search(state, sub.achieve, action_list(ctx.actions))
    if not names then ctx.why = "cannot achieve goal: " .. tostring(cost); return nil end
    local children, s = {}, state
    for _, nm in ipairs(names) do
      local a = action_named(nm, ctx.actions)
      children[#children + 1] = leaf(nm, a.tool, a.args, a.pre, a.effect, owner)
      s = apply_effect(s, a.effect)
    end
    return k({ kind = "task", name = "achieve", method = "goap", key = owner,
               order = "ordered", children = children }, s)
  end

  local l
  if sub.action then
    local a = action_named(sub.action, ctx.actions)
    if not a then ctx.why = "unknown action: " .. sub.action; return nil end
    l = leaf(a.name, a.tool, sub.args or a.args, a.pre, a.effect, owner)
  else
    l = leaf(sub.tool, sub.tool, sub.args, sub.pre, sub.effect, owner)
  end
  if not satisfies(state, l.pre) then
    ctx.why = "precondition of " .. l.name .. " does not hold"
    return nil
  end
  return k(l, apply_effect(state, l.effect))
end

-- Plan `root` from `state`. opts: banned = {["task/method"]=true}, actions =
-- inline GOAP action list. Returns tree, final_state | nil, reason.
-- plan_lua is the reference; M.plan runs the C core when it can (below).
function M.plan_lua(root, state, opts)
  opts = opts or {}
  local ctx = { expansions = 0, banned = opts.banned or {}, actions = opts.actions }
  local start = {}
  for atom, val in pairs(state or {}) do if val then start[atom] = true end end
  local tree, final
  local found = dec({ task = root }, start, 0, ctx, nil, function(t, s)
    tree, final = t, s
    return true
  end)
  if not found then return nil, ctx.why or "no method applies" end
  return tree, final
end

-- The C core returns the decomposition as preorder records naming the domain
-- entries it chose; the tree is rebuilt here from the same tables (and the
-- same leaf()) the Lua planner uses, so callers cannot tell which one ran.
local function rebuild(recs, actions, start)
  local pos, state = 0, {}
  for atom, val in pairs(start or {}) do if val then state[atom] = true end end
  local node
  node = function()
    pos = pos + 1
    local r = recs[pos]
    local m = M.tasks[r[2]].methods[r[3]]
    local key = r[2] .. "/" .. m.name
    if r[1] == "task" then
      local children = {}
      for i = 1, #m.subtasks do children[i] = node() end
      return { kind = "task", name = r[2], method = m.name, key = key,
               order = m.order, children = children }
    end
    local sub = m.subtasks[r[4]]
    if r[1] == "achieve" then
      local children = {}
      for i, nm in ipairs(r[5]) do
        local a = action_named(nm, actions)
        children[i] = leaf(nm, a.tool, a.args, a.pre, a.effect, key)
        state = apply_effect(state, a.effect)
      end
      return { kind = "task", name = "achieve", method = "goap", key = key,
               order = "ordered", children = children }
    end
    local l
    if sub.action then
      local a = action_named(sub.action, actions)
      l = leaf(a.name, a.tool, sub.args or a.args, a.pre, a.effect, key)
    else
      l = leaf(sub.tool, sub.tool, sub.args, sub.pre, sub.effect, key)
    end
    state = apply_effect(state, l.effect)
    return l
  end
  local tree = node()
  return tree, state
end

function M.plan(root, state, opts)
  M.load()
  local core = goap.core
  if core and M.use_core ~= false and type(root) == "string" then
    opts = opts or {}
    local ok, recs = core.htn(root, state or {}, M.tasks, opts.banned, opts.actions,
      goap.actions, action_list(opts.actions), M.LIMITS.depth, M.LIMITS.expansions,
      goap.LIMITS.expansions, goap.LIMITS.plan_len)
    if ok then return rebuild(recs, opts.actions, state) end
    if ok == nil then return nil, recs end
  end
  return M.plan_lua(root, state, opts)
end

-- ---- execution --------------------------------------------------------------

local function default_dispatch(name, input)
  return require("tools").run(name, input)
end

-- The net effect of a subtree, for applying when a worker outside this process's
-- Lua (a model through work_done) reports an item done.
local function net_effect(node, acc)
  acc = acc or {}
  if node.kind == "prim" then
    for atom, val in pairs(node.effect) do acc[atom] = val and true or false end
  else
    for _, c in ipairs(node.children) do net_effect(c, acc) end
  end
  return acc
end

local function describe(node)
  if node.kind == "prim" then
    return node.name == node.tool and ("tool " .. node.tool) or (node.name .. " (" .. node.tool .. ")")
  end
  return "task " .. node.name .. " via " .. node.method
end

-- Wait for other workers without stalling the loop: under the scheduler, a uv
-- timer and a "proc" yield, the same as api.lua's backoff; outside it there is
-- nobody else to make progress, so say so instead of spinning.
local function default_wait()
  if not coroutine.isyieldable() then return false end
  local uv = require("uv")
  local t = uv.new_timer()
  local fired = false
  uv.timer_start(t, M.LIMITS.poll_ms, 0, function() fired = true end)
  while not fired do coroutine.yield("proc", t) end
  pcall(uv.close, t)
  return true
end

local exec

-- Items this process posted and can run with the posting executor's own
-- dispatch and world: id -> function(worker) -> ok, err, ban. A worker anywhere
-- else runs the item from its payload instead (M.run_item).
local local_runs = {}

-- A subtree goes into the payload only if it survives JSON (inline tool args
-- from Lua code could hold a function); without it only this process runs it.
local function portable(node)
  local ok = pcall(json.encode, node)
  return ok and node or nil
end

local function exec_unordered(node, run)
  run.groups = run.groups + 1
  local gid = string.format("htn:%s:%d", run.token, run.groups)
  local specs, runs = {}, {}
  local planned = run.snapshot()
  for i, child in ipairs(node.children) do
    local c = child
    specs[i] = {
      title = describe(c),
      description = "part of " .. node.key .. " (" .. #node.children .. " unordered subtasks)",
      payload = { effect = net_effect(c), node = portable(c), state = planned, poster = run.token },
    }
    -- An in-process worker runs the subtree through the posting executor's
    -- dispatch and world, under its own worker id.
    runs[i] = function(worker)
      return exec(c, setmetatable({ worker = worker }, { __index = run }))
    end
  end
  local ids, err = work.post(gid, specs)
  if not ids then return false, err, nil end
  for i, id in ipairs(ids) do local_runs[id] = runs[i] end
  local function forget()
    for _, id in ipairs(ids) do local_runs[id] = nil end
    work.forget_group(gid)
  end
  local deadline = work.clock() + M.LIMITS.group_wait_s

  while true do
    local g = work.group(gid)
    if g.failed > 0 then
      work.cancel_group(gid)
      local first
      for _, it in ipairs(g.items) do if it.status == "failed" then first = it; break end end
      -- An item an executor ran knows which method its failing step came from
      -- (or that it was a stale precondition, which bans nothing). One a model
      -- reported through work_failed does not, so the unordered method itself
      -- is blamed.
      local why, ban = first.error, node.key
      if first.ran then ban = first.ban end
      forget()
      return false, why, ban
    end
    if g.done == g.total then
      -- Items run anywhere but through this executor's own apply (a model via
      -- work_done, a worker in another process) changed some other world;
      -- account for their planned effect in ours now.
      for _, it in ipairs(g.items) do
        if it.applied_by ~= run.token then run.apply(it.payload and it.payload.effect) end
      end
      forget()
      return true
    end
    local it = work.take_work(run.worker, gid)
    if it then
      M.run_item(it, run.worker)
    elseif work.clock() > deadline or not run.wait(gid) then
      work.cancel_group(gid)
      forget()
      return false, string.format("unordered group %s stalled: %d item(s) held by other workers",
        node.key, g.claimed), node.key
    end
  end
end

exec = function(node, run)
  if node.kind == "prim" then
    -- The world may have moved since planning (another worker, the model, a
    -- failed sibling); a step whose precondition no longer holds is a replan,
    -- not a dispatch into a state it was never planned for.
    if not satisfies(run.snapshot(), node.pre) then
      run.trace[#run.trace + 1] = { kind = "stale", name = node.name, owner = node.owner }
      return false, "precondition of " .. node.name .. " no longer holds", nil
    end
    run.count = run.count + 1
    if run.count > M.LIMITS.steps then
      return false, string.format("step budget exceeded %d", M.LIMITS.steps), nil
    end
    local res = run.dispatch(node.tool, node.args)
    local failed = is_error(res)
    run.trace[#run.trace + 1] = { kind = "tool", name = node.name, tool = node.tool,
                                  ok = not failed, worker = run.worker, owner = node.owner }
    if failed then return false, res, node.owner end
    run.apply(node.effect)
    return true
  end
  if node.order == "unordered" and #node.children > 1 then
    return exec_unordered(node, run)
  end
  for _, c in ipairs(node.children) do
    local ok, err, ban = exec(c, run)
    if not ok then return false, err, ban end
  end
  return true
end

local run_seq = 0
local token_seed = string.format("%d.%d", sys.pid(), os.time())
local function new_run(opts)
  run_seq = run_seq + 1
  return {
    id = run_seq, token = token_seed .. "." .. run_seq, groups = 0, count = 0, trace = {},
    dispatch = opts.dispatch or default_dispatch,
    snapshot = opts.snapshot, apply = opts.apply,
    worker = tostring(opts.worker or bb.current()),
    wait = opts.wait or default_wait,
  }
end

-- Run one taken item (its subtree) and record the outcome on the board. An
-- item this process posted runs in the poster's world. One posted elsewhere
-- runs from its payload against a private copy of the world it was planned in
-- (its preconditions are checked there); the poster applies its effect to the
-- real world when it sees the item done. opts.dispatch overrides the tool
-- registry for such items. Returns ok, err; nil when the item had nothing to
-- run and was handed back.
function M.run_item(it, worker, opts)
  local fn = local_runs[it.id]
  local ok, err, ban, applied_by
  if fn then
    ok, err, ban = fn(worker)
    applied_by = it.payload.poster
  elseif it.payload and it.payload.node then
    local world = {}
    for atom, v in pairs(it.payload.state or {}) do if v then world[atom] = true end end
    local run = new_run({
      dispatch = opts and opts.dispatch, worker = worker,
      snapshot = function() local s = {} for a in pairs(world) do s[a] = true end return s end,
      apply = function(e) for a, v in pairs(e or {}) do world[a] = v and true or nil end end,
    })
    ok, err, ban = exec(it.payload.node, run)
    applied_by = run.token
  else
    -- Not a plan item (posted for a model); give it back untouched.
    work.release(it)
    return nil
  end
  if ok then
    work.done(it.id, worker, "ok", { applied_by = applied_by })
  else
    work.fail(it.id, worker, err, { ban = ban })
  end
  return ok, err
end

-- Take and run one HTN item as `worker`. Returns true if it did any work.
-- opts.dispatch: see run_item.
function M.work_once(worker, group, opts)
  local it = work.take_work(worker, group)
  if not it then return false end
  return M.run_item(it, worker, opts) ~= nil
end

-- Plan and execute `root`, replanning from the current world on failure.
-- opts: dispatch(tool,args), snapshot() -> state, apply(effect), actions,
-- replans, worker, wait(group) -> bool. Defaults: the tool registry and the
-- agent's blackboard. Returns { ok, error, attempts = {...}, trace, tree }.
function M.run(root, opts)
  opts = opts or {}
  local run = new_run({
    dispatch = opts.dispatch, worker = opts.worker, wait = opts.wait,
    snapshot = opts.snapshot or function() return bb.snapshot() end,
    apply = opts.apply or function(e) bb.apply(e) end,
  })
  local banned, attempts = {}, {}
  local limit = opts.replans or M.LIMITS.replans
  local last_err
  for attempt = 0, limit do
    local tree, why = M.plan(root, run.snapshot(), { banned = banned, actions = opts.actions })
    if not tree then
      return { ok = false, attempts = attempts, trace = run.trace,
               error = "no plan" .. (last_err and (" after failure: " .. tostring(last_err)) or "")
                 .. ": " .. tostring(why) }
    end
    local ok, err, ban = exec(tree, run)
    attempts[#attempts + 1] = { tree = tree, ok = ok, error = err, banned = ban }
    if ok then
      return { ok = true, attempts = attempts, trace = run.trace, tree = tree, replans = attempt }
    end
    last_err = err
    if ban then banned[ban] = true end
  end
  return { ok = false, attempts = attempts, trace = run.trace,
           error = string.format("replan limit %d reached; last failure: %s", limit, tostring(last_err)) }
end

-- ---- presentation ----------------------------------------------------------

local function format_tree(node, indent, out)
  indent = indent or ""
  out = out or {}
  if node.kind == "prim" then
    out[#out + 1] = indent .. "- " .. describe(node)
  else
    out[#out + 1] = string.format("%s+ %s [%s]%s", indent, node.name, node.method,
      node.order == "unordered" and " (unordered)" or "")
    for _, c in ipairs(node.children) do format_tree(c, indent .. "  ", out) end
  end
  return out
end
M.format_tree = function(tree) return table.concat(format_tree(tree), "\n") end

-- ---- the tools the model is offered ----------------------------------------

M.tools = {
  define_htn = {
    description = "Define an HTN compound task: a name and ordered 'methods', each "
      .. "{name, pre:{atom:bool}, order:'ordered'|'unordered', subtasks:[...]}. A "
      .. "subtask is {task}, {action} (a define_action), {tool,args,pre,effect} or "
      .. "{achieve:{atom:bool}}. The first method whose precondition holds is used; "
      .. "if it fails, the next. Unordered subtasks run as parallel work items.",
    input_schema = { type = "object",
      properties = {
        name = { type = "string" }, description = { type = "string" },
        methods = { type = "array", items = { type = "object" } },
      }, required = { "name", "methods" } },
    run = function(a)
      local ok, err = M.define(a.name, { description = a.description, methods = a.methods })
      if not ok then return "Tool error: [validation_error] " .. tostring(err) end
      -- A model's domain outlives its turn: store it for later sessions and
      -- for workers in other processes. Failing to store is not failing to define.
      local v, why = M.persist(a.name)
      return string.format("Defined HTN task '%s' (%d method(s))%s.", a.name, #a.methods,
        v and ", stored" or (", not stored: " .. tostring(why)))
    end,
  },

  htn = {
    description = "Plan an HTN task from the blackboard and return the decomposition; "
      .. "with execute=true run it: ordered subtasks in sequence, unordered ones posted "
      .. "as work items any worker may take, and on a failed step replan from the "
      .. "current state with that method excluded (bounded by 'replans').",
    input_schema = { type = "object",
      properties = {
        task = { type = "string" },
        execute = { type = "boolean" },
        replans = { type = "integer" },
      }, required = { "task" } },
    run = function(a)
      M.load()
      if type(a.task) ~= "string" or not M.tasks[a.task] then
        return "Tool error: [validation_error] no HTN task named '" .. tostring(a.task) .. "'"
      end
      if not a.execute then
        local tree, why = M.plan(a.task, bb.snapshot())
        if not tree then return "No plan: " .. tostring(why) end
        return M.format_tree(tree) .. "\n(pass execute=true to run it)"
      end
      local r = M.run(a.task, { replans = a.replans })
      local lines = {}
      for i, att in ipairs(r.attempts) do
        lines[#lines + 1] = string.format("attempt %d: %s%s", i, att.ok and "ok" or "FAILED",
          att.ok and "" or (" -- " .. tostring(att.error)
            .. (att.banned and (" (excluding " .. att.banned .. ")") or "")))
      end
      if r.tree then lines[#lines + 1] = M.format_tree(r.tree) end
      if not r.ok then lines[#lines + 1] = tostring(r.error) end
      return table.concat(lines, "\n")
    end,
  },
}

return M
