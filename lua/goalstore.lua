-- goalstore.lua -- a goal that outlives its process (BSWARM-13), and the one
-- place a surface goes from a goal to its workers, what they wait on and what
-- they produced (BSWARM-15).
--
-- goal.lua's supervisor kept everything in locals: a crash, a kill or a closed
-- terminal lost the task, the turns spent, every side effect and which worker
-- did what. A persisted goal is a thread row (threadstore) rather than a table
-- of its own, so it gets the thread id, the store and every thread surface for
-- free, and its workers are what they already are: child threads whose
-- parent_thread is the goal (threadkids). meta.goal holds the rest:
--
--   task, done, max_turns, react   the spec, so a resume runs the same goal
--   status       running | met | unmet | stopped | replanning
--                (interrupted is derived: running, and nobody is driving it)
--   turns, detail, stop            progress, and the last check's evidence
--   plan         the steps a replan recorded, newest plan only
--   effects      every non-read-only tool call: {n, tool, summary, hash,
--                worker, state = started | done | failed}; one still
--                "started" when the goal was interrupted is UNCERTAIN: it may
--                or may not have happened
--   transitions  {from, to, at, why}: every status change, so a human sees
--                what resume and replan did
--   owner        {pid, host, mid, space} of the process driving it
--   split        only for a goal run as tasks (BSWARM-11, lua/goaltasks.lua):
--                the tasks with their state, attempt, commit and review, and
--                the branch their accepted work is integrated on, with the
--                evidence of the last verification
--
-- Resume and replan are explicit human actions, never automatic. A resumed
-- goal never repeats an uncertain effect blindly: the identical call (same
-- tool, same input) is refused by a tool:authorize hook unless the human chose
-- to re-run that effect, and the continuation prompt says which effects are
-- uncertain so the model checks before acting.
local json = require("json")
local M = {}

local function TS() return require("threadstore") end
local function K() return require("threadkids") end
local function GT() return require("goaltasks") end

-- Goals this process is driving now: id -> {handles = {...}, session = sid}.
-- A goal whose status is running and is not here (and whose owner process is
-- gone, or is this one) was interrupted.
M.live = {}
local stack = {}      -- ids of active goals, innermost last

local function now() return os.time() end
local function emit(name, data)
  if bog and bog.events and bog.events.emit then pcall(bog.events.emit, name, data) end
end

local function my_pid()
  local ok, p = pcall(function() return require("uv").os_getpid() end)
  return ok and p or nil
end

local function headline(s, n)
  s = tostring(s or ""):match("^%s*([^\n]*)") or ""
  n = n or 60
  if #s > n then s = s:sub(1, n - 3) .. "..." end
  return s
end

-- What a call did, in one line a person can judge: the command, the path, or
-- the input itself, cut short.
local function summarize(name, input)
  if type(input) ~= "table" then return headline(tostring(input or ""), 120) end
  local s = input.command or input.cmd or input.path or input.file_path or input.file
  if type(s) ~= "string" then
    local ok, j = pcall(json.encode, input)
    s = ok and j or ""
  end
  return headline(s, 120)
end

-- A stable fingerprint of (tool, input) so the identical call can be refused.
local function call_hash(name, input)
  local ok, h = pcall(function() return require("approvals").input_hash(name, input) end)
  if ok and h then return h end
  local okj, j = pcall(json.encode, input or {})
  return tostring(name) .. "\0" .. (okj and j or "")
end

-- effect(g, n): the effect numbered n. Numbers are never used again, so once
-- the oldest settled ones have been dropped they are not positions.
M.EFFECTS_MAX = 400
local function effect(g, n)
  for i = #g.effects, 1, -1 do if g.effects[i].n == n then return g.effects[i] end end
end
local function add_effect(g, e)
  e.n = (g.effects[#g.effects] and g.effects[#g.effects].n or 0) + 1
  g.effects[#g.effects + 1] = e
  if #g.effects <= M.EFFECTS_MAX then return e end
  for i, old in ipairs(g.effects) do
    if old.state == "done" or old.state == "failed" then table.remove(g.effects, i); break end
  end
  return e
end

-- Read-only tools change nothing, so they are never an effect worth tracking.
local function is_effect(name)
  local ok, P = pcall(require, "perm")
  if ok and type(P) == "table" and type(P.PLAN_TOOLS) == "table" then
    return not P.PLAN_TOOLS[name]
  end
  return true
end

local function goal_of_row(row)
  return type(row) == "table" and type(row.meta) == "table" and type(row.meta.goal) == "table"
    and row.meta.goal or nil
end

local function load(id)
  local row = TS().get(id)
  local g = goal_of_row(row)
  if not g then return nil, "no such goal: " .. tostring(id) end
  g.effects = type(g.effects) == "table" and g.effects or {}
  g.transitions = type(g.transitions) == "table" and g.transitions or {}
  return row, g
end

local function save(row, g, state)
  row.meta.goal = g
  local fields = { meta = row.meta }
  if state then fields.state = state end
  return TS().set(row.id, fields)
end

-- This process as a goal's owner: its machine as threadstore.same_machine reads it.
local function me()
  local o = TS().machine()
  o.pid = my_pid()
  return o
end

-- The status as a reader should see it: a running goal nobody drives is
-- interrupted.
local function derived(id, g)
  if g.status ~= "running" or M.live[id] then return g.status end
  local o = type(g.owner) == "table" and g.owner or {}
  local here = o.host == nil or TS().same_machine(o)
  if o.pid and o.pid ~= my_pid() and here and TS().pid_alive(o.pid) then return "running" end
  if o.pid and not here then return "running" end   -- another machine's: not ours to judge
  return "interrupted"
end
M.status_of = function(id)
  local _, g = load(id)
  return g and derived(id, g) or nil
end

local function transition(row, g, to, why)
  local from = derived(row.id, g)
  if from == to and to ~= "running" then return end
  g.transitions[#g.transitions + 1] = { from = from, to = to, at = now(), why = why }
  g.status = to
  emit("goal:transition", { goal_id = row.id, from = from, to = to, why = why })
end

-- ---- writing ------------------------------------------------------------------

-- A done-check the store can keep. A function cannot be serialised: such a
-- goal still persists, but a resume has no check and falls back to the model.
local function done_spec(done)
  if type(done) ~= "table" then return nil, type(done) == "function" and "function" or nil end
  if done.shell then return { shell = done.shell } end
  if done.exists then return { exists = done.exists } end
  if done.fact ~= nil then return { fact = done.fact, is = done.is } end
  return nil
end

-- open(spec) -> id | nil, err. A new goal, running in this process. Its parent
-- is the thread the current turn is bound to, and it works in that thread's
-- checkout, so a worktree worker is cut from the right repository. A caller
-- outside a turn names them: spec.parent_thread, or spec.repo and spec.cwd.
function M.open(spec)
  assert(type(spec) == "table" and type(spec.task) == "string", "goalstore.open needs a task")
  local done, done_kind = done_spec(spec.done)
  local parent = spec.parent_thread
  local tops = package.loaded.threadops
  if not parent and type(tops) == "table" and type(tops.current) == "function" then
    local ok, id = pcall(tops.current)
    if ok and type(id) == "string" and id ~= "" then parent = id end
  end
  local prow = parent and TS().get(parent) or nil
  local g = {
    task = spec.task, done = done, done_kind = done_kind,
    max_turns = spec.max_turns, react = spec.react and true or nil,
    plan = type(spec.plan) == "table" and spec.plan or nil,
    status = "running", turns = 0, effects = {}, transitions = {}, split = spec.split,
    owner = me(), created = now(),
  }
  g.transitions[1] = { to = "running", at = now(), why = "opened" }
  local row, err = TS().create{ title = "goal: " .. headline(spec.task), state = "running",
    parent_thread = parent, repo = prow and prow.repo or spec.repo, cwd = prow and prow.cwd or spec.cwd,
    managed = false, meta = { goal = g } }
  if not row then return nil, err end
  emit("goal:transition", { goal_id = row.id, to = "running", why = "opened" })
  return row.id
end

-- attach(id, session_id) -- this process drives the goal from now: its tool
-- calls become effects, its spawns become its workers, and an uncertain effect
-- not chosen for a re-run is refused. Returns a detach function.
-- opts.tasks: a goal run as tasks (lua/goaltasks.lua). It names itself when it
-- spawns, so it is not the process's active goal: on a serve, another thread's
-- spawn must not become its worker. Only its workers' calls are its effects,
-- and none is refused: a task that is tried again works in a tree of its own.
function M.attach(id, session_id, opts)
  local row, g = load(id)
  if not row then return function() end end
  local ev = bog and bog.events
  local L = { handles = {}, session = session_id, pending = {}, blocked = {} }
  local tasks = opts and opts.tasks == true
  for _, e in ipairs(tasks and {} or g.effects) do
    if e.state == "uncertain" and e.hash then L.blocked[e.hash] = e end
  end
  M.live[id] = L
  if not tasks then stack[#stack + 1] = id end

  local function worker_of(sid)
    if sid == nil or sid == session_id then return nil end
    for _, r in ipairs(TS().list({ parent_thread = id })) do
      if r.session_id ~= nil and tostring(r.session_id) == tostring(sid) then return r.id end
    end
    return nil
  end

  if ev and ev.on then
    L.handles[#L.handles + 1] = ev.on("tool:authorize", function(_, d)
      if type(d) ~= "table" or not is_effect(d.name) then return nil end
      local e = L.blocked[call_hash(d.name, d.input)]
      -- another conversation in the same serve may make the same call
      if e and d.session ~= nil and session_id ~= nil and tostring(d.session) ~= tostring(session_id)
          and not worker_of(d.session) then
        return nil
      end
      if e then
        return { deny = true, reason = string.format("goal %s: this exact call (effect #%d, %s %s) may "
          .. "already have run before the goal was interrupted; check its result instead of repeating it, "
          .. "or resume with that effect chosen to re-run", id, e.n, e.tool, e.summary) }
      end
      return nil
    end, { desc = "goal: refuse uncertain effects", source = "goalstore" })
    L.handles[#L.handles + 1] = ev.on("tool:before", function(_, d)
      if type(d) ~= "table" or not is_effect(d.name) then return end
      -- only the goal's own turns and its workers': another thread's turn in
      -- the same serve is not this goal's effect
      local worker = worker_of(d.session)
      if not worker and (tasks
          or session_id ~= nil and d.session ~= nil and tostring(d.session) ~= tostring(session_id)) then
        return
      end
      local r2, g2 = load(id)
      if not r2 then return end
      local e = add_effect(g2, { tool = d.name, summary = summarize(d.name, d.input),
        hash = call_hash(d.name, d.input), worker = worker, state = "started",
        at = now(), turn = g2.turns })
      if d.invocation_id ~= nil then L.pending[tostring(d.invocation_id)] = e.n end
      pcall(save, r2, g2)
    end, { desc = "goal: record effects", source = "goalstore" })
    L.handles[#L.handles + 1] = ev.on("tool:result", function(_, d)
      if type(d) ~= "table" or d.invocation_id == nil then return end
      local n = L.pending[tostring(d.invocation_id)]
      if not n then return end
      L.pending[tostring(d.invocation_id)] = nil
      local r2, g2 = load(id)
      local e = r2 and effect(g2, n)
      if not e then return end
      e.state = d.ok and "done" or "failed"
      pcall(save, r2, g2)
    end, { desc = "goal: settle effects", source = "goalstore" })
  end

  return function()
    if M.live[id] == L then M.release(id) end
  end
end

-- hold(id): the goal waits in the serve's queue, so nobody drives it yet and
-- it is not interrupted either. release(id): this process no longer drives it
-- (its run ended, or the actor that ran it was dropped).
function M.hold(id) M.live[id] = M.live[id] or { handles = {} } end
function M.release(id)
  local L = M.live[id]
  if not L then return end
  for _, h in ipairs(L.handles) do pcall(bog.events.off, h) end
  M.live[id] = nil
  for i = #stack, 1, -1 do if stack[i] == id then table.remove(stack, i); break end end
end

-- update(id, fn) -> fn's result | nil, err. fn(goal, row) changes the stored
-- goal in place. It must not yield: another write would be lost.
function M.update(id, fn)
  local row, g = load(id)
  if not row then return nil, g end
  local r = fn(g, row)
  local okw, why = save(row, g)
  if not okw then return nil, why end
  return r == nil and true or r
end
-- get(id) -> the stored goal, its row | nil, err. A copy: change it with update.
function M.get(id)
  local row, g = load(id)
  if not row then return nil, g end
  return g, row
end

-- The goal this process is driving now (innermost), or nil. Spawns made while
-- it runs become its workers (threadkids.parent_thread_for).
function M.active() return stack[#stack] end

-- turn(id, turns, detail) -- progress after a turn.
function M.turn(id, turns, detail)
  local row, g = load(id)
  if not row then return end
  g.turns, g.detail = turns, detail and tostring(detail):sub(1, 2000) or nil
  save(row, g)
end

-- finish(id, result) -- the supervisor's verdict: met, unmet (turns ran out)
-- or stopped (a deadline or a USD budget ended it).
function M.finish(id, r)
  local row, g = load(id)
  if not row then return end
  g.turns, g.stop = r.turns, r.stop
  g.detail = r.detail and tostring(r.detail):sub(1, 2000) or nil
  local to = r.met and "met" or (r.stop and "stopped" or "unmet")
  transition(row, g, to, r.why or (r.met and "done-check passed" or (r.stop or "turn budget spent")))
  g.ended = now()
  save(row, g, "done")
end

-- ---- reading ------------------------------------------------------------------

local function attention_for(tid)
  local out = {}
  local okA, items = pcall(function() return require("approvals").list({ thread_id = tid }) end)
  if okA and type(items) == "table" then
    for _, it in ipairs(items) do
      out[#out + 1] = { kind = "approval", id = it.id, tool = it.tool, summary = it.summary,
        thread_id = tid }
    end
  end
  local okQ, qs = pcall(function() return require("questions").list({ thread_id = tid }) end)
  if okQ and type(qs) == "table" then
    for _, q in ipairs(qs) do
      out[#out + 1] = { kind = "question", id = q.id, summary = headline(q.prompt, 120), thread_id = tid }
    end
  end
  return out
end

-- The review evidence of one worker: what it changed and where to look.
local function evidence_of(w)
  return { branch = w.branch, commit = w.commit, commits = w.commits, diff_stat = w.diff_stat,
    uncommitted = w.uncommitted, outcome = w.outcome, error = w.error }
end

-- status(id) -> view | nil, err. Everything a surface needs to show a goal and
-- navigate from it: the goal, each worker with its terminal state, attention
-- and review evidence, the uncertain effects and the artifacts.
function M.status(id)
  local row, g = load(id)
  if not row then return nil, g end
  local st = derived(id, g)
  local workers, attention = {}, {}
  for _, w in ipairs(K().children(id)) do
    w.attention = attention_for(w.id)
    w.evidence = evidence_of(w)
    for _, a in ipairs(w.attention) do a.goal_id = id; a.worker = w.id; attention[#attention + 1] = a end
    workers[#workers + 1] = w
  end
  for _, a in ipairs(attention_for(id)) do a.goal_id = id; attention[#attention + 1] = a end
  local uncertain, artifacts = {}, {}
  for _, e in ipairs(g.effects) do
    -- an effect still "started" after the process stopped never reported back
    local state = e.state
    if state == "started" and st == "interrupted" then state = "uncertain" end
    if state == "uncertain" then uncertain[#uncertain + 1] = e end
    if state == "done" and (e.tool == "write" or e.tool == "edit" or e.tool == "apply_patch") then
      artifacts[#artifacts + 1] = { kind = "file", ref = e.summary, worker = e.worker }
    end
  end
  for _, w in ipairs(workers) do
    if w.commit then artifacts[#artifacts + 1] = { kind = "commit", ref = w.commit, branch = w.branch, worker = w.id } end
  end
  local tasks, integration
  if g.split then tasks, integration = GT().view(g.split, st, workers, artifacts) end
  return { id = id, title = row.title, task = g.task, status = st, turns = g.turns,
    tasks = tasks, integration = integration,
    max_turns = g.max_turns, detail = g.detail, stop = g.stop, plan = g.plan, done = g.done,
    parent_thread = row.parent_thread, effects = g.effects, uncertain = uncertain,
    transitions = g.transitions, workers = workers, attention = attention, artifacts = artifacts,
    created = g.created, ended = g.ended }
end

-- list() -> {id, title, status, turns} for every goal, oldest first.
function M.list()
  local out = {}
  for _, r in ipairs(TS().list()) do
    local g = goal_of_row(r)
    if g then out[#out + 1] = { id = r.id, title = r.title, status = derived(r.id, g), turns = g.turns } end
  end
  return out
end

-- locate(thread_id) -> {goal_id, worker} | nil. From any worker (or a
-- worker's worker) back to the goal it serves, so a surface that jumped to an
-- attention item can return to the matching review evidence.
function M.locate(tid)
  local seen, cur, worker = {}, tid, nil
  while type(cur) == "string" and not seen[cur] do
    seen[cur] = true
    local row = TS().get(cur)
    if not row then return nil end
    if goal_of_row(row) then return { goal_id = row.id, worker = worker } end
    worker = row.id
    cur = row.parent_thread
  end
  return nil
end

-- review(goal_id, worker_id) -> the worker's view with its evidence, or nil.
function M.review(goal_id, worker_id)
  local s = M.status(goal_id)
  if not s then return nil end
  for _, w in ipairs(s.workers) do if w.id == worker_id then return w end end
  return nil
end

-- nav(id) -> the selection every surface shares over this goal (goalnav.lua),
-- or nil. set_nav(id, nav) replaces it; it is not a transition and does not
-- touch the goal's status.
function M.nav(id)
  local row, g = load(id)
  if not row then return nil end
  return type(g.nav) == "table" and g.nav or nil
end
function M.set_nav(id, nav)
  local row, g = load(id)
  if not row then return nil, g end
  g.nav = nav
  save(row, g)
  return true
end

-- ---- the human's choices ----------------------------------------------------------

local RESUMABLE = { interrupted = true, unmet = true, stopped = true, replanning = true }
function M.resumable(id) return RESUMABLE[M.status_of(id) or ""] == true end

-- resume(id, opts) -> spec | nil, err. Marks every effect that never reported
-- back uncertain, keeps the ones the human chose (opts.rerun = {n,...}) free
-- to run again, and returns the goal.run spec that continues the goal.
-- opts.max_turns raises the turn budget (a goal whose turns ran out has none
-- left otherwise).
function M.resume(id, opts)
  opts = opts or {}
  local row, g = load(id)
  if not row then return nil, g end
  local st = derived(id, g)
  if not RESUMABLE[st] then
    return nil, string.format("goal %s is %s; only an interrupted, unmet, stopped or replanned goal resumes", id, st)
  end
  local rerun = {}
  for _, n in ipairs(opts.rerun or {}) do rerun[math.tointeger(tonumber(n)) or -1] = true end
  for _, e in ipairs(g.effects) do
    if e.state == "started" then e.state = "uncertain" end
    if e.state == "uncertain" and rerun[e.n] then e.state = "rerun" end
  end
  if g.split then
    local okt, twhy = GT().reset(g, opts.task)
    if not okt then return nil, twhy end
  end
  if opts.max_turns then g.max_turns = math.max(tonumber(opts.max_turns) or 0, g.turns or 0) end
  transition(row, g, "running", opts.why or ("resumed from " .. st))
  g.owner = me()
  g.ended = nil
  save(row, g, "running")
  return M.spec(id)
end

-- replan(id, plan, task?) -> view | nil, err. The goal stops where it is and
-- waits, with a new plan (and optionally a reworded task), for a resume.
function M.replan(id, plan, task)
  local row, g = load(id)
  if not row then return nil, g end
  local st = derived(id, g)
  if not RESUMABLE[st] then
    return nil, string.format("goal %s is %s; only an interrupted, unmet or stopped goal is replanned", id, st)
  end
  if g.split then
    return nil, "goal " .. id .. " is run as tasks: /goal retry " .. id .. " [TASK] tries them again; for other tasks start a new goal"
  end
  for _, e in ipairs(g.effects) do if e.state == "started" then e.state = "uncertain" end end
  if type(plan) == "string" then
    local steps = {}
    for raw in plan:gmatch("[^\n;]+") do
      local s = raw:match("^%s*(.-)%s*$")
      if s ~= "" then steps[#steps + 1] = s end
    end
    plan = steps
  end
  if type(plan) == "table" and #plan > 0 then g.plan = plan end
  if type(task) == "string" and task ~= "" then g.task = task end
  transition(row, g, "replanning", "replanned by a human")
  save(row, g, "idle")
  return M.status(id)
end

-- spec(id) -> the goal.run spec that continues the goal: same task, check
-- and budget, the turns already spent, and a note on what is uncertain.
function M.spec(id)
  local row, g = load(id)
  if not row then return nil, g end
  if g.split then
    return { task = g.task, goal_id = id, split = true, max_turns = g.max_turns,
      deadline_s = g.split.deadline_s, budget_usd = g.split.budget_usd }
  end
  local note = {}
  if type(g.plan) == "table" and #g.plan > 0 then
    note[#note + 1] = "The plan:"
    for i, s in ipairs(g.plan) do note[#note + 1] = string.format("%d. %s", i, s) end
  end
  local unc, re = {}, {}
  for _, e in ipairs(g.effects) do
    if e.state == "uncertain" then unc[#unc + 1] = e elseif e.state == "rerun" then re[#re + 1] = e end
  end
  if #unc > 0 then
    if #note > 0 then note[#note + 1] = "" end
    note[#note + 1] = "The goal was interrupted. These side effects may or may not have happened; "
      .. "check their result before acting, and do not repeat them:"
    for _, e in ipairs(unc) do note[#note + 1] = string.format("uncertain: %s %s", e.tool, e.summary) end
  end
  if #re > 0 then
    note[#note + 1] = "A person chose to re-run these:"
    for _, e in ipairs(re) do note[#note + 1] = string.format("re-run: %s %s", e.tool, e.summary) end
  end
  return { task = g.task, done = g.done, max_turns = g.max_turns, react = g.react,
    goal_id = id, turns_done = g.turns or 0, last_detail = g.detail, resume_note = #note > 0 and table.concat(note, "\n") or nil }
end

-- ---- text ------------------------------------------------------------------------

-- render(view) -> text for /goal status: the goal, its transitions, each
-- worker's terminal state with what it needs and what it produced.
function M.render(s)
  local L = {}
  L[#L + 1] = string.format("goal %s  %s  (%d/%s turns)", s.id, s.status, s.turns or 0,
    tostring(s.max_turns or "?"))
  L[#L + 1] = "  task: " .. headline(s.task, 200)
  if s.detail and s.detail ~= "" then L[#L + 1] = "  last check: " .. headline(s.detail, 200) end
  if type(s.plan) == "table" and #s.plan > 0 then
    L[#L + 1] = "  plan:"
    for i, p in ipairs(s.plan) do L[#L + 1] = string.format("    %d. %s", i, p) end
  end
  if #s.transitions > 0 then
    L[#L + 1] = "  transitions:"
    for _, t in ipairs(s.transitions) do
      L[#L + 1] = string.format("    %s -> %s%s", tostring(t.from or "-"), tostring(t.to),
        t.why and ("  (" .. t.why .. ")") or "")
    end
  end
  if s.tasks then for _, l in ipairs(GT().lines(s)) do L[#L + 1] = "  " .. l end end
  if #s.workers > 0 then
    L[#L + 1] = "  workers:"
    for _, w in ipairs(s.workers) do
      local ev = {}
      if w.commit then ev[#ev + 1] = "commit " .. tostring(w.commit):sub(1, 10) end
      if w.branch then ev[#ev + 1] = "branch " .. w.branch end
      if w.diff_stat then ev[#ev + 1] = w.diff_stat end
      if w.uncommitted then ev[#ev + 1] = w.uncommitted .. " uncommitted" end
      L[#L + 1] = string.format("    %s  %s  %s%s%s", w.id, tostring(w.state), tostring(w.name or ""),
        w.outcome and w.outcome ~= "running" and ("  outcome=" .. w.outcome) or "",
        #ev > 0 and ("  [" .. table.concat(ev, ", ") .. "]") or "")
      for _, a in ipairs(w.attention or {}) do
        L[#L + 1] = string.format("      needs %s %s: %s", a.kind, tostring(a.id), tostring(a.summary or a.tool or ""))
      end
    end
  end
  for _, a in ipairs(s.attention) do
    if not a.worker then
      L[#L + 1] = string.format("  needs %s %s: %s", a.kind, tostring(a.id), tostring(a.summary or a.tool or ""))
    end
  end
  for _, e in ipairs(s.uncertain) do
    L[#L + 1] = string.format("  #%d uncertain: %s %s%s", e.n, e.tool, e.summary,
      e.worker and ("  (worker " .. e.worker .. ")") or "")
  end
  if #s.artifacts > 0 then
    L[#L + 1] = "  artifacts:"
    for _, a in ipairs(s.artifacts) do
      L[#L + 1] = string.format("    %s %s%s", a.kind, tostring(a.ref), a.worker and ("  (" .. a.worker .. ")") or "")
    end
  end
  return table.concat(L, "\n")
end

-- command(rest, run) -> text. The /goal slash command, with the goal runner
-- injected (the REPL drives goal.run on its scheduler; a test passes its own).
--   /goal                                   every stored goal
--   /goal status <id>                       one goal, its workers and evidence
--   /goal resume <id> [rerun N...] [turns N] continue it
--   /goal replan <id> [step; step; ...]     stop it with a new plan
--   /goal split GOAL; TASK; TASK [; verify CMD]
--                                           run a goal as independent tasks
--   /goal retry <id> [TASK]                 try its unfinished tasks (or one) again
--   /goal nav <id> [next|prev|select KEY|N|jump|back]
--                                           the selection bmux and Studio share
function M.command(rest, run)
  rest = tostring(rest or ""):match("^%s*(.-)%s*$")
  local sub, id, tail = rest:match("^(%S+)%s+(%S+)%s*(.*)$")
  if rest == "" or rest == "list" then
    local gs = M.list()
    if #gs == 0 then return "no stored goals (/until <task> starts one)" end
    local L = {}
    for _, g in ipairs(gs) do
      L[#L + 1] = string.format("%s  %-12s %3d turn(s)  %s", g.id, g.status, g.turns or 0, g.title)
    end
    return table.concat(L, "\n")
  end
  if not sub then sub, id, tail = "status", rest, "" end
  if sub == "split" or sub == "retry" then return GT().command(sub, rest:match("^%S+%s+(.*)$"), run) end
  if sub == "nav" then
    return require("goalnav").command(id, tail)
  elseif sub == "status" then
    local s, err = M.status(id)
    return s and M.render(s) or tostring(err)
  elseif sub == "replan" then
    local s, err = M.replan(id, tail ~= "" and tail or nil)
    if not s then return tostring(err) end
    return M.render(s) .. "\n/goal resume " .. id .. " runs the new plan"
  elseif sub == "resume" then
    local opts, rerun = {}, {}
    local mode
    for w in tail:gmatch("%S+") do
      if w == "rerun" or w == "turns" then mode = w
      elseif mode == "rerun" and tonumber(w) then rerun[#rerun + 1] = tonumber(w)
      elseif mode == "turns" and tonumber(w) then opts.max_turns = tonumber(w)
      else return "usage: /goal resume <id> [rerun N...] [turns N]" end
    end
    opts.rerun = rerun
    local spec, err = M.resume(id, opts)
    if not spec then return tostring(err) end
    local ok, r = pcall(run, spec)
    if not ok then return "goal " .. id .. ": " .. tostring(r) end
    local s = M.status(id)
    return s and M.render(s) or ""
  end
  return "usage: /goal | /goal status <id> | /goal resume <id> [rerun N...] [turns N] | /goal replan <id> [steps]"
    .. " | /goal split GOAL; TASK; TASK [; verify CMD] | /goal retry <id> [TASK]"
    .. " | /goal nav <id> [next|prev|select KEY|jump|back]"
end

return M
