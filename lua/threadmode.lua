-- threadmode.lua -- a thread's permission mode and its plan (BMUX-194,
-- BMUX-195). Storage and lifecycle only: what a mode permits is decided in
-- perm.lua and nowhere else (perm.policy_for / perm.decide), and a turn takes
-- its state from perm.thread_state.
--
-- On the thread row (meta, so no schema change):
--   meta.perm_mode  the thread's mode: auto | edits | smart | manual | chat |
--                   plan. Absent: the thread follows the serve process's mode
--                   (--perm / BOGGART_PERM_MODE, POST /permissions), which is
--                   how every thread behaved before modes were per thread.
--   meta.perm_mode_source  "project" when perm_mode came from the repository's
--                   .boggart/project.json rather than from a client (see
--                   project_default: such a mode can only narrow)
--   meta.plan_prev  the mode to go back to when a plan is accepted or dropped
--                   (false: there was none, so the thread follows the process)
--   meta.plan_prev_source  perm_mode_source of plan_prev
--   meta.plan       the newest plan: {text, turn, state = proposed | accepted
--                   | rejected | superseded, created, decided}
--   meta.sandbox    {mode, network?}: the thread's own sandbox (see below)
--
-- A new thread starts in the mode it is opened with, else the `perm_mode` of
-- its repository's .boggart/project.json, else none (the process mode).
--
-- A mode from project.json is repository content, not a person's choice: a
-- cloned or untrusted repository must not raise its own threads above the
-- serve's mode (a prompt injection in it would then run commands unasked).
-- So it is capped at the process mode when the thread opens, and again at
-- every call its turns make (follow_state): it can narrow a thread, never
-- widen one. An "always" a person answers in such a thread holds for that
-- thread, as in any other (BMUX-254). A mode set by an authenticated client (POST
-- /threads {mode}, POST /threads/:id/mode, PATCH) replaces it and is the
-- thread's mode authority as before.
--
-- The sandbox (BSWARM-34). A thread can run its commands in a stricter sandbox
-- than the serve does, never in a looser one: what a command gets is the
-- stricter of the two, mode and network apart (lua/jail.lua). It holds for
-- everything the thread's turns start, the agents they spawn included, here or
-- on another machine; a thread made by that work gets it as its own
-- (threadstore), and a fork, a move and a restart keep it. It is read again for
-- each command, so a change counts from the next one; an agent whose turn runs
-- on a worker thread takes it at its next turn.
local M = {}

M.PLAN_MAX = 64 * 1024        -- bytes of plan text kept on the row
M.EXECUTE_PREFIX = "Carry out this plan, which I have accepted:\n\n"

M.live = {}                   -- thread id -> its permission state (hooks_for)
-- thread id -> {tool = "allow" | "deny"}: the "always" and "block" answers
-- given for that thread's asks in this process (BMUX-246). They change that thread only, never the
-- process and never another thread, and end with the process (or when the
-- thread's mode changes). A thread's state reads its tool policy from here.
M.grants = {}

-- grants_for(id) -> the thread's grant table (made on first use).
function M.grants_for(id)
  id = tostring(id)
  local g = M.grants[id]
  if not g then g = {}; M.grants[id] = g end
  return g
end

-- grant(id, tool, verdict): an "always" answered for one of the thread's asks,
-- or with verdict "deny" a "block".
function M.grant(id, tool, verdict)
  if id == nil or type(tool) ~= "string" or tool == "" then return false end
  verdict = verdict or "allow"
  M.grants_for(id)[tool] = verdict
  local st = M.live[tostring(id)]
  if st and st.tool_policy ~= M.grants[tostring(id)] and not st.follows_process then
    st.tool_policy[tool] = verdict
  end
  return true
end

-- forget(id): the thread is gone (threadstore.remove): its grants and its
-- state go too, so a long-lived serve does not collect them (BMUX-261).
function M.forget(id)
  if id == nil then return end
  M.grants[tostring(id)], M.live[tostring(id)] = nil, nil
end

local function perm() return require("perm") end
local function TS() return require("threadstore") end

local function meta_of(row)
  return type(row) == "table" and type(row.meta) == "table" and row.meta or {}
end

-- The thread's own mode, or nil when it follows the process. A stored one this
-- build does not know (another version wrote it) is the strictest there is.
function M.get(row)
  local m = meta_of(row).perm_mode
  if perm().valid_mode(m, true) then return m end
  return type(m) == "string" and perm().STRICTEST or nil
end

-- The mode its turns run in: its own, else the process's. A mode from the
-- repository is never looser than the process's (it only narrows).
function M.effective(row)
  local pm = perm().state().mode or "smart"
  local m = M.get(row)
  if not m then return pm end
  if meta_of(row).perm_mode_source == "project" then return perm().cap_mode(m, pm) end
  return m
end

-- What the repository asks for: `thread.perm_mode` (or the older top-level
-- `perm_mode`) in <repo>/.boggart/project.json, uncapped (BMUX-215,
-- lua/threadconfig.lua). A plan default makes no sense (every turn would be
-- read-only) and is ignored.
function M.project_requested(repo)
  if type(repo) ~= "string" or repo == "" then return nil end
  local okc, m = pcall(function() return (require("threadconfig").project("thread.perm_mode", repo)) end)
  if okc and perm().valid_mode(m, false) then return m end
  return nil
end

-- The project default a new thread opens in: what the repository asks for,
-- capped at the process mode (perm.cap_mode), so it is never looser.
-- With a user default (`boggart config set thread.perm_mode`) the cap is the
-- lower of the two: a repository never opens a thread above either.
function M.project_default(repo)
  local m = M.project_requested(repo)
  if not m then return nil end
  local okc, user = pcall(function() return require("threadconfig").user("thread.perm_mode") end)
  local cap = perm().state().mode or "smart"
  if okc and user then cap = perm().cap_mode(user, cap) end
  return perm().cap_mode(m, cap)
end

-- "project" when the thread's mode came from its repository, else nil.
function M.source(row)
  if M.get(row) == nil then return nil end
  return meta_of(row).perm_mode_source == "project" and "project" or nil
end

local function emit(row, previous, why)
  local m = M.get(row)
  bog.events.emit("thread:mode", { thread_id = row.id, mode = m or require("json").null,
    effective = M.effective(row), previous = previous or require("json").null, why = why,
    sandbox = M.sandbox(row) or require("json").null, effective_sandbox = M.effective_sandbox(row) })
end

-- ---- the thread's own sandbox -------------------------------------------------

-- The thread's own, or nil when it runs in the serve's. One that cannot be read
-- is the strictest there is.
function M.sandbox(row)
  local v = require("jail").limit(meta_of(row).sandbox)
  if v and (v.mode == nil or v.mode == "off") then v.mode = "read-only" end
  return v
end

-- What the thread's commands run under: {mode, network, source}, or with
-- `refused` when none of them can run.
function M.effective_sandbox(row) return require("jail").effective(M.sandbox(row)) end

-- valid_sandbox(v) -> {mode, network?} | nil, why: what a client may give a
-- thread, "read-only" or {mode = "read-only", network = "deny"}.
function M.valid_sandbox(v)
  local jail = require("jail")
  if type(v) == "string" then v = { mode = v } end
  if type(v) ~= "table" then return nil, "a sandbox is a mode name or {mode, network?}" end
  for k in pairs(v) do
    if k ~= "mode" and k ~= "network" then return nil, "unknown sandbox field " .. tostring(k) end
  end
  if v.mode == "off" then
    return nil, "a thread's own sandbox only narrows the serve's; \"process\" takes it away"
  end
  if type(v.mode) ~= "string" or not jail.MODES[v.mode] then
    return nil, "unknown sandbox mode " .. tostring(v.mode) .. " (workspace-write, read-only or process)"
  end
  if v.network ~= nil and not jail.NETWORKS[v.network] then
    return nil, "unknown sandbox network " .. tostring(v.network) .. " (allow, loopback or deny)"
  end
  if not jail.backend() then return nil, "this platform has no sandbox for commands, so they would all be refused" end
  return { mode = v.mode, network = v.network }
end

-- set_sandbox(id, v, opts) -> row | nil, code, why. v nil or "process" takes
-- the thread's own away. opts.why, opts.quiet: as for set.
function M.set_sandbox(id, v, opts)
  opts = opts or {}
  local limit, why
  if v ~= nil and v ~= "process" then
    limit, why = M.valid_sandbox(v)
    if not limit then return nil, "bad_request", why end
  end
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local meta = meta_of(row)
  meta.sandbox = limit
  local new, swhy = TS().set(id, { meta = meta }, { sandbox = true })
  if not new then return nil, "internal", tostring(swhy) end
  if not opts.quiet then emit(new, M.get(new), opts.why or "sandbox") end
  return new
end

-- sandbox_of(id[, last]) -> the limit stored for the thread now. A thread that
-- is gone or cannot be read keeps the last one known, else the strictest.
function M.sandbox_of(id, last)
  local ok, row = pcall(TS().get, id)
  if ok and row then return M.sandbox(row) end
  if last ~= nil then return last or nil end
  return { mode = "read-only", network = "deny" }
end

-- hold(job, fn) -> fn(), with everything it starts under the job's thread's
-- sandbox (lua/serveloop.lua runs each turn, and each replayed call, in it).
function M.hold(job, fn)
  local id = job.thread_id or (type(job.replay) == "table" and job.replay.thread_id) or nil
  if id == nil and not job.workflow_job and not job.replay then
    -- a job for a session runs in the thread the session belongs to
    pcall(function()
      local sid = require("serveloop").job_session(job)
      local row = sid ~= nil and TS().by_session(tonumber(sid) or sid) or nil
      id = row and row.id
    end)
  end
  if id == nil then return fn() end
  local last
  local invoke = require("invoke")
  return invoke.with_context(invoke.sandbox_context(function()
    local now = M.sandbox_of(id, last)
    last = now or false
    return now
  end), fn)
end

-- hold_session(sid): this whole process now continues session sid outside the
-- serve (`--resume`, /resume), or a new one (nil). While it is a thread's, the
-- process runs in the thread's sandbox.
function M.hold_session(sid)
  local ok, row = true, nil
  if sid ~= nil then ok, row = pcall(TS().by_session, tonumber(sid) or sid) end
  -- one that cannot be looked up is held as a thread that is gone (sandbox_of)
  require("jail").thread_id = not ok and "?" or row and row.id or nil
end

-- A turn running now sees a new mode at its next call; "always" grants end
-- with the mode they were given in.
-- source "project": the mode is the repository's, so it stays capped at the
-- process's, now and at each later call.
function M.sync_live(id, mode, source)
  M.grants[tostring(id)] = nil
  local st = M.live[id]
  if not st then return end
  if mode then
    local project = source == "project" and mode or nil
    st.mode = project and perm().cap_mode(mode, perm().state().mode or "smart") or mode
    st.approve_all, st.project_mode, st.follows_process = false, project, project and true or nil
    st.tool_policy = M.grants_for(id)
  else
    -- back to the process: the running turn continues at the process mode,
    -- not looser than it
    M.live[id] = nil
    st.project_mode = nil
    st.mode, st.tool_policy, st.approve_all = perm().state().mode or "smart", {}, false
  end
end

-- set(id, mode, opts) -> row | nil, code, why. mode nil or "process" clears
-- the thread's own mode. Entering plan remembers the mode to go back to.
-- opts.why is carried on the thread:mode event; opts.quiet skips it.
-- opts.source = "project" marks a mode taken from the repository (open
-- only); any other set is a client's and clears that mark.
function M.set(id, mode, opts)
  opts = opts or {}
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  if mode == "process" then mode = nil end
  if mode ~= nil and not perm().valid_mode(mode, true) then
    return nil, "bad_request", "unknown mode " .. tostring(mode)
      .. " (auto, edits, smart, manual, chat, plan or process)"
  end
  local meta = meta_of(row)
  local prev = M.get(row)
  if mode == "plan" and prev ~= "plan" then
    meta.plan_prev = prev or false
    meta.plan_prev_source = prev and meta.perm_mode_source or nil
  end
  if mode ~= "plan" then meta.plan_prev, meta.plan_prev_source = nil, nil end
  meta.perm_mode = mode
  meta.perm_mode_source = (mode ~= nil and opts.source == "project") and "project" or nil
  local new, why = TS().set(id, { meta = meta })
  if not new then return nil, "internal", tostring(why) end
  M.sync_live(id, mode, meta.perm_mode_source)
  -- a client's choice is what the next thread in this repository opens in
  -- (BMUX-336); open's own sets are quiet, and a project's mode is not a choice
  if not opts.quiet and opts.source ~= "project" and mode ~= "plan" then
    pcall(require("threadconfig").remember, row.repo, "perm_mode", mode)
  end
  if not opts.quiet then emit(new, prev, opts.why) end
  return new
end

-- The mode a plan returns to: what the thread was in before plan, or the
-- process mode when it had none of its own.
local function back_from_plan(row)
  local p = meta_of(row).plan_prev
  if perm().valid_mode(p, false) then return p end
  return nil
end

-- leave_plan(id, why) -> row. Puts a thread in plan mode back in the mode
-- it had before (its repository mark included); a thread not in plan is left
-- alone. Used when a plan turn could not be queued, so a failed POST
-- /threads/:id/plan does not leave the thread stuck in plan.
function M.leave_plan(id, why)
  local row = TS().get(id)
  if not row or M.get(row) ~= "plan" then return row end
  local meta = meta_of(row)
  meta.perm_mode = back_from_plan(row)
  meta.perm_mode_source = meta.perm_mode ~= nil and meta.plan_prev_source == "project"
    and "project" or nil
  meta.plan_prev, meta.plan_prev_source = nil, nil
  local new = TS().set(id, { meta = meta })
  if not new then return row end
  M.sync_live(id, meta.perm_mode, meta.perm_mode_source)
  emit(new, "plan", why)
  return new
end

function M.plan(row)
  local p = meta_of(row).plan
  return type(p) == "table" and p or nil
end

-- store_plan(id, text, turn) -> row. Called when a plan-mode turn ends: the
-- turn's last message is the plan. A proposed plan the thread already had is
-- superseded.
function M.store_plan(id, text, turn)
  local row = TS().get(id)
  if not row then return nil end
  text = tostring(text or "")
  local truncated = #text > M.PLAN_MAX
  if truncated then text = text:sub(1, M.PLAN_MAX) end
  local meta = meta_of(row)
  meta.plan = { text = text, turn = turn, state = "proposed", created = os.time(),
    truncated = truncated or nil }
  local new = TS().set(id, { meta = meta })
  bog.events.emit("thread:plan", { thread_id = id, turn = turn, state = "proposed",
    text = text:sub(1, 16384), truncated = truncated or nil })
  return new
end

-- decide_plan(id, accept) -> row, plan | nil, code, why. Accepting or
-- rejecting both leave plan mode for the mode it came from. Accepting returns
-- the prompt the execute turn runs with; the caller queues it.
function M.decide_plan(id, accept)
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local p = M.plan(row)
  if not p or p.state ~= "proposed" then
    return nil, "conflict", "thread " .. id .. " has no proposed plan"
  end
  local meta = meta_of(row)
  p.state, p.decided = accept and "accepted" or "rejected", os.time()
  meta.plan = p
  local prev = M.get(row)
  if prev == "plan" then
    meta.perm_mode = back_from_plan(row)
    meta.perm_mode_source = meta.perm_mode ~= nil and meta.plan_prev_source == "project"
      and "project" or nil
    meta.plan_prev, meta.plan_prev_source = nil, nil
  end
  local new, why = TS().set(id, { meta = meta })
  if not new then return nil, "internal", tostring(why) end
  if prev == "plan" then M.sync_live(id, meta.perm_mode, meta.perm_mode_source) end
  bog.events.emit("thread:plan", { thread_id = id, turn = p.turn, state = p.state })
  if prev == "plan" then emit(new, prev, accept and "plan accepted" or "plan rejected") end
  return new, p
end

-- The meta fields decide_plan changes, copied, so an accept whose execute
-- turn could not be queued can be undone (BMUX-255).
M.PLAN_FIELDS = { "plan", "perm_mode", "perm_mode_source", "plan_prev", "plan_prev_source" }
function M.plan_snapshot(row)
  local meta = meta_of(row)
  local json = require("json")
  local snap = {}
  for _, k in ipairs(M.PLAN_FIELDS) do
    local v = meta[k]
    if type(v) == "table" then v = json.decode(json.encode(v)) end
    snap[k] = v
  end
  return snap
end

-- undo_decide(id, snap) -> row | nil, why. Puts the plan fields back as they
-- were before decide_plan (the plan proposed again, the thread in plan mode)
-- and the live turn state with them. The rest of meta is read fresh.
function M.undo_decide(id, snap)
  local row = TS().get(id)
  if not row then return nil, "no thread " .. tostring(id) end
  local before = M.get(row)
  local meta = meta_of(row)
  for _, k in ipairs(M.PLAN_FIELDS) do meta[k] = snap[k] end
  local new, why = TS().set(id, { meta = meta })
  if not new then return nil, tostring(why) end
  if M.get(new) ~= before then M.sync_live(id, meta.perm_mode, meta.perm_mode_source) end
  local p = M.plan(new)
  bog.events.emit("thread:plan", { thread_id = id, turn = p and p.turn, state = p and p.state })
  if M.get(new) ~= before then emit(new, before, "plan accept undone: its turn was not queued") end
  return new
end

function M.execute_prompt(p)
  return M.EXECUTE_PREFIX .. tostring(p and p.text or "")
end

-- ---- the turn side (lua/serveloop.lua) -------------------------------------
-- hooks_for(job) -> hooks for perm.turn_opts. A job for a thread with its own
-- mode runs under perm.thread_state(mode) as the mode authority (owns_mode);
-- any other job gets {} and runs exactly as before. Parked jobs answer a
-- profile sub-agent's asks with deny (nobody can be asked for it).
--
-- Every thread turn runs under a state of its own, whose workspace is the
-- thread's worktree (BMUX-244) and whose tool policy is the thread's grants
-- (BMUX-246). A thread with no mode of its own gets one that follows the
-- process: at every admission it takes the process's mode, "always allow"
-- and rules, and the process's tool policy under the thread's own grants, so
-- it behaves as the process does except that an "always" answered for it
-- stays with it. A mode from the repository (project, BMUX-254) follows the
-- process too: the lower of the two modes at every admission, without the
-- process's "always allow" or per-tool allows (its asks and denies bind
-- through the process floor, invoke.lua), so it only ever narrows what a
-- thread with no mode would get, and the thread's own grants still count.
function M.follow_state(row, project)
  local P = perm()
  local id = tostring(row.id)
  local st = M.live[id]
  if not (st and st.follows_process and st.project_mode == project) then
    st = P.thread_state(P.state().mode or "smart", { thread_id = row.id, workspace = row.cwd })
    st.follows_process, st.project_mode = true, project
    M.live[id] = st
  end
  st.workspace = row.cwd
  local function refresh()
    -- the thread was given a mode of its own while this turn ran: that state
    -- is now the thread's own (sync_live), and the process no longer leads it
    if not st.follows_process then return st end
    local g = P.state()
    st.mode = g.mode or "smart"
    st.approve_all = g.approve_all == true
    st.rules = g.rules
    if st.project_mode then st.mode, st.approve_all = P.cap_mode(st.project_mode, st.mode), false end
    local policy = {}
    for k, v in pairs(g.tool_policy or {}) do
      if not st.project_mode or v ~= "allow" then policy[k] = v end
    end
    -- the process's deny stays a deny; the thread's grants add allows
    for k, v in pairs(M.grants_for(id)) do
      if policy[k] ~= "deny" then policy[k] = v end
    end
    st.tool_policy = policy
    return st
  end
  refresh()
  return st, refresh
end

function M.hooks_for(job)
  if type(job) ~= "table" or type(job.thread_id) ~= "string" then return {} end
  local okg, row = pcall(TS().get, job.thread_id)
  if not okg or not row then return {} end
  local mode = M.get(row)
  local project = M.source(row) == "project" and mode or nil
  if not mode or project then
    job.thread_mode = mode
    local st, refresh = M.follow_state(row, project)
    st.headless = job.approvals == "park" and "deny" or nil
    return { state = st, owns_mode = true, follow = refresh }
  end
  job.thread_mode = mode
  -- one state per thread for the life of the process, so an "always" given in
  -- one turn holds for the thread's next (never across a restart, and never
  -- for another thread)
  local st = M.live[row.id]
  if not st or st.mode ~= mode or st.follows_process then
    st = perm().thread_state(mode, { thread_id = row.id, tool_policy = M.grants_for(row.id) })
    M.live[row.id] = st
  end
  st.workspace = row.cwd
  st.headless = job.approvals == "park" and "deny" or nil
  return { state = st, owns_mode = true }
end

-- After a plan-mode turn: store what it ended with as the thread's plan.
function M.after_turn(job, ok, session)
  if not job or job.thread_mode ~= "plan" or not ok then return end
  local text = require("choose").last_assistant_text(session)
  if text then M.store_plan(job.thread_id, text, job.id) end
end

return M
