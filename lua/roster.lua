-- roster.lua -- one Fleet roster (BMUX-161): every local agent under one
-- GET /fleet, each row with a stable thread id.
--
-- The Fleet registry (lua/fleet.lua) already lists the processes the server
-- launched (Boggart panes, wrapped and structured claude/codex). Beside them
-- this module adds, as registry sources:
--
--   serve   one row for the serve session itself: running while a serve job
--           runs (its thread is that job's thread), idle otherwise
--   swarm   the scheduler's actors (sub-agents spawned in a turn), each with
--           its parent: the serve row when a serve turn spawned it, else the
--           parent actor's row
--
-- and any source registered with register{name, list, subscribe?} (the
-- generic hook a private fabric uses for its remote rows).
--
-- Every row carries
--   thread_id   the threadstore thread the agent works in; for a session that
--               is not a thread, "session:<id>". Derived from the session, so
--               a journal-restored relaunch (same session, new agent id)
--               keeps it.
--   parent_id   the parent's thread_id, for a child (a child thread's
--               parent_thread wins)
--   source      fleet | serve | swarm | the registered source's name
-- GET /agents lists the same swarm ids (control.lua).
local M = {}

local installed = {}       -- registry -> {handles}
local extra = {}           -- name -> {list, subscribe, unsubscribe}

local function store_ok() return bog and bog.db end

-- thread_for(session_id) -> thread id | "session:<id>" | nil
function M.thread_for(sid)
  if sid == nil then return nil end
  local n = math.tointeger(tonumber(sid))
  if n and store_ok() then
    local okt, ts = pcall(require, "threadstore")
    if okt and type(ts) == "table" then
      local okr, row = pcall(ts.by_session, n)
      if okr and type(row) == "table" and row.id and row.state ~= "removed" then return row.id, row end
    end
  end
  return "session:" .. tostring(sid)
end

-- A Fleet record's thread: one set on the record wins, else its session's.
function M.record_thread(rec)
  if type(rec.thread_id) == "string" then return rec.thread_id end
  return (M.thread_for(rec.session_id))
end

local function serve_job_thread(jid)
  if jid == nil then return nil end
  local okt, api = pcall(require, "threadapi")
  if okt and type(api) == "table" and api.thread_of_job then return api.thread_of_job(jid) end
  return nil
end

function M.serve_id(host_id) return "serve:" .. tostring(host_id or "local") end

-- a session's estimated spend, its sub-agents included (BMUX-338)
local function spent(sess)
  local okl, L = pcall(require, "limits")
  return okl and L.spent(sess) or nil
end
local function actor_spent(id)
  local okt, T = pcall(require, "thread")
  local rec = okt and type(T) == "table" and type(T.live_recs) == "table" and T.live_recs[id]
  return rec and spent(rec.session) or nil
end

local function serve_rows(control)
  local job = control.running_job
  local tid = serve_job_thread(job)
  return { { id = M.serve_id(control.layout and control.layout.host_id), generation = 1, provider = "boggart",
    name = "serve", kind = "serve", source = "serve", state = job ~= nil and "running" or "idle",
    activity = job ~= nil and ("serve job " .. tostring(job)) or "waiting for work",
    thread_id = tid, capabilities = {}, cost_usd = spent(bog and bog.session) } }
end

local function is_serve_actor(id)
  return id == "serve" or (type(id) == "string" and id:match("^serve:turn:") ~= nil)
end

local STATES = { runnable = "running", recv = "idle", io = "running", proc = "running" }


local function swarm_rows(control)
  local sched = bog and bog.sched
  if not (sched and sched.actors) then return {} end
  local out, by = {}, {}
  for _, a in ipairs(sched.actors) do
    if not a.background and not is_serve_actor(a.id) then by[a.id] = a end
  end
  local serve_row = M.serve_id(control.layout and control.layout.host_id)
  for _, a in ipairs(sched.actors) do
    if by[a.id] then
      local tid, row = M.thread_for(a.id)
      if tid == "session:" .. tostring(a.id) and math.tointeger(tonumber(a.id)) == nil then tid = "actor:" .. tostring(a.id) end
      local r = { id = "swarm:" .. tostring(a.id), generation = 1, provider = "boggart", source = "swarm",
        name = (type(row) == "table" and row.title) or tostring(a.name or a.id), kind = "swarm",
        state = a.paused and "paused" or STATES[a.status] or "running", activity = tostring(a.status or ""),
        thread_id = tid, session_id = math.tointeger(tonumber(a.id)), capabilities = {},
        cost_usd = actor_spent(a.id) }
      local p = a.parent
      if p ~= nil and is_serve_actor(p) then
        r.parent = serve_row
        local jid = type(p) == "string" and p:match("^serve:turn:(.+)$")
        r.parent_id = serve_job_thread(jid or control.running_job)
      elseif p ~= nil and by[p] then
        r.parent = "swarm:" .. tostring(p)
        r.parent_id = (M.thread_for(p))
      elseif p ~= nil then
        r.parent_id = (M.thread_for(p))
      end
      -- a child thread knows its parent thread (BMUX-206)
      if type(row) == "table" and type(row.parent_thread) == "string" and row.parent_thread ~= "" then
        r.parent_id = row.parent_thread
      end
      out[#out + 1] = r
    end
  end
  return out
end

-- ---- threads that are stopped on something (BSWARM-45) ------------------------
-- One row per thread that will not move until somebody acts or something comes
-- in, oldest wait first: an undecided approval (answered from the row), an open
-- question, a waitpoint (ci, review, timer, external), or a turn a shutdown or
-- a crash cut off (POST /threads/:id/resume continues it). Read from where each
-- of those already lives; nothing is stored here. `wait` says what and since
-- when: {kind, since, reason?}. A thread whose turn runs is the serve row.
M.WAIT_TTL_MS = 5000   -- another process may archive a thread or answer an ask
M.WAIT_ROWS = 128
local function wait_rows()
  local by = {}
  local function add(tid, w)
    if type(tid) ~= "string" or tid:match("^session:") then return end
    local have = by[tid]
    -- what a person can answer comes before what only passes: an approval, a
    -- question, a waitpoint, then the interruption; of two alike the older
    if not have or w.rank < have.rank or (w.rank == have.rank and (w.since or 0) < (have.since or 0)) then by[tid] = w end
  end
  local okt, ts = pcall(require, "threadstore")
  if not (store_ok() and okt) then return {} end
  local api = package.loaded.threadapi
  if api then
    for _, r in ipairs(api.interrupted()) do
      if not api.active(r.id) then
        local i = r.meta.interrupted
        add(r.id, { rank = 4, kind = "interrupted", state = "interrupted", since = i.at, reason = i.reason })
      end
    end
  end
  for _, r in ipairs(require("waitpoint").list()) do
    add(r.thread_id, { rank = 3, kind = r.kind, state = "waiting", since = r.created })
  end
  for _, q in ipairs(require("questions").list()) do
    add(q.thread_id, { rank = 2, kind = "question", state = "waiting_for_answer", since = q.created })
  end
  for _, it in ipairs(require("approvals").parked()) do
    local json = require("json")
    local tid = it.child_thread_id ~= json.null and it.child_thread_id or it.thread_id
    add(tid, { rank = 1, kind = "approval", state = "waiting_for_approval", since = tonumber(it.created), item = it })
  end
  local out, rank = {}, {}
  for tid, w in pairs(by) do
    local okr, row = pcall(ts.get, tid)
    if okr and type(row) == "table" and row.state ~= "removed" and row.state ~= "archived" and row.state ~= "moved" then
      local since = math.tointeger(tonumber(w.since))
      local r = { id = "wait:" .. tid, generation = 1, provider = "boggart", source = "thread", kind = "thread",
        name = (type(row.title) == "string" and row.title ~= "") and row.title or tid, state = w.state,
        activity = w.state == "interrupted" and "interrupted: " .. tostring(w.reason or "stopped") or "waiting: " .. w.kind,
        thread_id = tid, session_id = math.tointeger(tonumber(row.session_id)), cwd = row.cwd, capabilities = {},
        wait = { kind = w.kind, since = since, reason = w.reason and tostring(w.reason) or nil } }
      if w.item then
        local diff = type(w.item.diff) == "table" and getmetatable(w.item.diff) == nil and w.item.diff or nil
        r.request = { id = w.item.id, kind = "approval", name = tostring(w.item.tool or "tool"),
          summary = tostring(w.item.summary or ""), diff = diff, created = since,
          input_preview = w.item.tool == "bash" and require("askdiff").input(w.item.summary or "") or nil }
        r.capabilities.approve = true
      end
      out[#out + 1], rank[r] = r, w.rank
    end
  end
  local function older(a, b)
    local sa, sb = a.wait.since or 0, b.wait.since or 0
    if sa ~= sb then return sa < sb end
    return a.id < b.id
  end
  -- over the cap, an ask somebody can answer is kept before old interruptions
  if #out > M.WAIT_ROWS then
    table.sort(out, function(a, b) if rank[a] ~= rank[b] then return rank[a] < rank[b] end return older(a, b) end)
    for i = #out, M.WAIT_ROWS + 1, -1 do out[i] = nil end
  end
  table.sort(out, older)
  return out
end
-- Read again when an event says something changed or the copy has aged: the
-- roster is asked for on every change of every agent.
local function cached_waits(inst)
  local now = require("uv").now()
  if inst.waits_stale ~= false or not inst.waits or now - inst.waits_at >= M.WAIT_TTL_MS then
    local okw, rows = pcall(wait_rows)
    inst.waits, inst.waits_at, inst.waits_stale = okw and rows or {}, now, false
  end
  return inst.waits
end
-- Approve and Reject on a waiting row are the inbox's own allow and deny, and
-- the inbox records the same person (payload.by, approvals.decider).
local function decide_wait(row, payload)
  local id = type(payload) == "table" and payload.request_id
  if type(row.request) ~= "table" or row.request.id ~= id then return nil, "approval request changed" end
  local d = payload.decision == "approve" and "allow" or payload.decision == "reject" and "deny" or nil
  if not d then return nil, "invalid approval decision" end
  local res, _, why = require("approvals").decide(id, d, payload.by)
  if not res then return nil, tostring(why or "the approval could not be answered") end
  return true
end

-- register{name, list = fn() -> rows, subscribe = fn(changed) -> handle?,
-- unsubscribe = fn(handle)?, command = fn(row, action, payload)?}: a roster
-- source beside the built-in ones. Rows need id, generation, provider, name,
-- state; source defaults to the name. Without command a row offers no
-- control. With it, a row's capabilities ({stop=true, prompt=true, ...}) say
-- which actions POST /fleet/commands hands to command; it returns a truthy
-- value (or true and a command id) to accept, nil and a reason to refuse.
local ACTIONS = { stop = true, prompt = true, interrupt = true, approve = true, resume = true }
function M.register(spec)
  assert(type(spec) == "table" and type(spec.name) == "string" and spec.name:match("^[%w_-]+$")
    and #spec.name <= 64 and type(spec.list) == "function", "roster source needs a name and a list function")
  assert(spec.command == nil or type(spec.command) == "function", "roster source command must be a function")
  assert(spec.name ~= "serve" and spec.name ~= "swarm" and spec.name ~= "thread" and spec.name ~= "fleet", "reserved roster source name")
  extra[spec.name] = spec
  for registry, inst in pairs(installed) do M._attach(registry, inst, spec) end
end

function M.unregister(name)
  local spec = extra[name]
  if not spec then return end
  extra[name] = nil
  for registry, inst in pairs(installed) do
    if inst.subs[name] and spec.unsubscribe then pcall(spec.unsubscribe, inst.subs[name]) end
    inst.subs[name] = nil
    registry:set_source("roster:" .. name, nil)
  end
end

function M._attach(registry, inst, spec)
  registry:set_source("roster:" .. spec.name, function()
    local okl, rows = pcall(spec.list)
    if not okl or type(rows) ~= "table" then return {} end
    local out = {}
    for _, r in ipairs(rows) do
      if type(r) == "table" and r.id ~= nil then
        local c = {}
        for k, v in pairs(r) do c[k] = v end
        c.source = c.source or spec.name
        -- only the actions a command handler can carry out are offered
        local caps = {}
        if spec.command and type(r.capabilities) == "table" then
          for action in pairs(ACTIONS) do caps[action] = r.capabilities[action] == true or nil end
        end
        c.capabilities = caps
        out[#out + 1] = c
      end
    end
    return out
  end, spec.command and { command = spec.command } or nil)
  if spec.subscribe then
    local oks, h = pcall(spec.subscribe, function() registry:_changed() end)
    if oks then inst.subs[spec.name] = h end
  end
end

-- install(control, registry): the serve and swarm sources on this registry,
-- refreshed on the scheduler's and the serve's events
function M.install(control, registry)
  if installed[registry] then return end
  local inst = { handles = {}, subs = {} }
  installed[registry] = inst
  registry:set_source("serve", function() return serve_rows(control) end)
  registry:set_source("swarm", function() return swarm_rows(control) end)
  registry:set_source("thread", function() return cached_waits(inst) end, { approve = decide_wait })
  local events = bog and bog.events
  if events then
    for _, pat in ipairs({ "swarm:actor_*", "serve:*", "thread:turn_*", "permission:*", "approval:*", "question:*", "waitpoint:*",
        "thread:approval_*", "thread:archived", "thread:unarchived", "thread:removed", "thread:moved" }) do
      local okh, h = pcall(events.on, pat, function()
        -- not on a scheduler or serve job's own ticks: those change no thread's wait
        if pat ~= "swarm:actor_*" and pat ~= "serve:*" then inst.waits_stale = true end
        registry:_changed()
      end,
        { desc = "roster: refresh the Fleet roster", source = "roster.lua" })
      if okh then inst.handles[#inst.handles + 1] = h end
    end
  end
  for _, spec in pairs(extra) do M._attach(registry, inst, spec) end
end

function M.uninstall(registry)
  local inst = installed[registry]
  if not inst then return end
  installed[registry] = nil
  for _, h in ipairs(inst.handles) do pcall(bog.events.off, h) end
  for name, h in pairs(inst.subs) do
    local spec = extra[name]
    if spec and spec.unsubscribe then pcall(spec.unsubscribe, h) end
    registry:set_source("roster:" .. name, nil)
  end
  registry:set_source("serve", nil)
  registry:set_source("swarm", nil)
  registry:set_source("thread", nil)
end

return M
