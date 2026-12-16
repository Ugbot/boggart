-- approvals.lua -- one approval inbox for every gated call a human must answer
-- (BMUX-163), and the waitpoints that let a serve ask outlive its process
-- (BSWARM-43).
--
-- Before this, approvals were split by surface: the TUI and the studio asked
-- inline, Fleet agents were approved one selected agent at a time, serve turns
-- only through POST /threads/:id/approvals. The inbox is one list, one shape
-- and one door over all of them:
--
--   GET  /approvals            every pending ask, newest last
--   POST /approvals/:id        {decision: allow|deny|always}
--
-- Item: {id, source, thread_id, agent_id, tool, summary, diff, why, created,
-- deadline, state, orphaned}. Sources:
--
--   serve      a parked ask in this process (perm.pending): a serve turn, a
--              thread turn, or anything else perm.track parked
--   fleet      a Fleet agent waiting_for_approval with a request (fleet.lua
--              roster rows, bmux-launched agents included); answered through
--              the agent's own approve capability
--   waitpoint  an ask a previous serve process parked and did not live to
--              hear answered (orphaned = true). Its turn ended with that
--              process; approving it runs the parked call once in the thread's
--              worktree, as a queued serve job, and reports the outcome on the
--              thread's log. Denying it writes the denial. Nothing is dropped
--              silently, and every waitpoint keeps the deadline it was parked
--              with ("every wait has a deadline": past it, it expires).
--
-- Events on the bus (and so on /events): approval:new {item} once per item,
-- approval:resolved {id, decision, reason, outcome} once per item.
local json = require("json")
local M = {}

M.PREFIX = "approval:"         -- kv key prefix of a waitpoint
M.INPUT_MAX = 256 * 1024       -- largest tool input kept for a replay
M.SWEEP_S = 1                  -- how often orphaned waitpoints are checked

local function perm() return require("perm") end
local function store() return bog and bog.store end

local function hash(s)
  local ok, h = pcall(require, "hash_c")
  if ok and type(h) == "table" and h.sha256 then return h.sha256(s) end
  -- no hashing module: a weak but stable fallback (tests run with hash_c)
  local x = 5381
  for i = 1, #s do x = (x * 33 + s:byte(i)) % 4294967296 end
  return string.format("%08x", x)
end

-- Canonical JSON (sorted keys) so the same input always hashes the same.
local function canon(v)
  local t = type(v)
  if t == "table" then
    if #v > 0 or next(v) == nil then
      local parts = {}
      for i = 1, #v do parts[i] = canon(v[i]) end
      if #parts > 0 then return "[" .. table.concat(parts, ",") .. "]" end
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = json.encode(k) .. ":" .. canon(v[k]) end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return json.encode(v)
end
function M.input_hash(name, input) return hash(tostring(name) .. "\0" .. canon(input or {})) end

-- ---- waitpoints ------------------------------------------------------------
-- One kv row per durable ask, written before the ask is announced and deleted
-- when it settles. A stopping serve leaves its rows (perm.settle skips them
-- when rec.keep_waitpoint is set) so the next process lists them again.
local wp = {}
M.waitpoints = wp

local function wp_key(id) return M.PREFIX .. id end

function wp.encode(rec)
  local input = rec.input or {}
  local okj, enc = pcall(json.encode, input)
  local keep = okj and #enc <= M.INPUT_MAX
  return {
    v = 1, request_id = rec.request_id, tool = rec.name or rec.tool,
    input = keep and input or nil, input_hash = M.input_hash(rec.name or rec.tool, input),
    summary = rec.summary, why = rec.why, diff = perm().ask_diff(rec),
    thread_id = rec.thread_id, session = rec.session, job = rec.serve_job,
    agent_id = rec.agent_id, created = rec.created or os.time(),
    deadline = rec.deadline, state = "pending",
  }
end

function wp.put(row)
  local s = store()
  if not (s and s.kv_set) then return nil, "store not open" end
  return s.kv_set(wp_key(row.request_id), json.encode(row))
end

function wp.park(rec)
  if not rec.request_id then return end
  return wp.put(wp.encode(rec))
end

function wp.settle(rec)
  local s = store()
  if s and s.kv_del and rec.request_id then pcall(s.kv_del, wp_key(rec.request_id)) end
end

function wp.get(id)
  local s = store()
  if not (s and s.kv_get) then return nil end
  local raw = s.kv_get(wp_key(id))
  if type(raw) ~= "string" then return nil end
  local okj, row = pcall(json.decode, raw)
  return okj and type(row) == "table" and row or nil
end

function wp.del(id)
  local s = store()
  if s and s.kv_del then pcall(s.kv_del, wp_key(id)) end
end

function wp.list()
  local s = store()
  local out = {}
  if not (s and s.kv_list) then return out end
  local okl, rows = pcall(s.kv_list, M.PREFIX)
  if not okl or type(rows) ~= "table" then return out end
  for _, r in ipairs(rows) do
    if type(r.key) == "string" and r.key:sub(1, #M.PREFIX) == M.PREFIX then
      local okj, row = pcall(json.decode, r.value or "")
      if okj and type(row) == "table" and row.request_id then out[#out + 1] = row end
    end
  end
  return out
end

perm().waitpoints = wp

-- ---- the inbox ---------------------------------------------------------------
local function thread_of_session(sid)
  if sid == nil then return nil end
  local ok, ta = pcall(require, "threadapi")
  if ok and ta.thread_of_session then return ta.thread_of_session(sid) end
  return nil
end

local function nn(v) if v == nil then return json.null end; return v end

local function fleet_registry()
  local ok, f = pcall(require, "fleet")
  return ok and f and f.default or nil
end

local ENDED = { exited = true, failed = true, stopped = true }
local function fleet_id(rec)
  return "fleet:" .. hash(tostring(rec.id) .. "\0" .. tostring(rec.generation or 1)
    .. "\0" .. tostring(rec.request.id)):sub(1, 16)
end

-- The Fleet rows with an approval request, keyed by inbox id.
local function fleet_items()
  local out = {}
  local reg = fleet_registry()
  if not reg then return out end
  local okr, recs = pcall(reg.records, reg)
  if not okr then return out end
  for _, rec in ipairs(recs) do
    if type(rec.request) == "table" and rec.request.id ~= nil and not ENDED[rec.state] then
      local id = fleet_id(rec)
      out[id] = { rec = rec, item = {
        id = id, source = "fleet", thread_id = nn(thread_of_session(rec.session_id)),
        agent_id = rec.id, agent = rec.name, tool = rec.request.name, summary = rec.request.summary,
        diff = type(rec.request.diff) == "table" and rec.request.diff or json.null,
        why = json.null, created = rec.request.created or rec.reported_at or json.null,
        deadline = json.null, state = "pending",
        decisions = (rec.capabilities and rec.capabilities.approve) and { "allow", "deny" } or json.array,
      } }
    end
  end
  return out
end

local orphans = {}            -- request id -> waitpoint row (from an earlier process)

local function serve_item(p)
  local rec = perm().pending[p.request_id] or {}
  return {
    id = p.request_id, source = "serve",
    thread_id = nn(rec.thread_id or thread_of_session(p.session)),
    agent_id = nn(rec.agent_id or (rec.serve_job and "serve") or nil),
    job = nn(rec.serve_job), tool = p.tool, summary = p.summary, diff = nn(p.diff), why = nn(p.why),
    created = nn(rec.created), deadline = nn(rec.deadline), state = "pending",
    decisions = { "allow", "deny", "always" },
  }
end

local function orphan_item(row)
  return {
    id = row.request_id, source = "waitpoint", orphaned = true,
    thread_id = nn(row.thread_id), agent_id = nn(row.agent_id), job = nn(row.job),
    tool = row.tool, summary = row.summary, diff = nn(row.diff), why = nn(row.why),
    created = nn(row.created), deadline = nn(row.deadline), state = row.state or "pending",
    decisions = { "allow", "deny" },
  }
end

-- list(filter?) -> items, oldest first. filter.thread_id narrows.
function M.list(filter)
  filter = filter or {}
  local out = {}
  for _, p in ipairs(perm().pending_list()) do out[#out + 1] = serve_item(p) end
  for _, row in pairs(orphans) do
    if not perm().pending[row.request_id] then out[#out + 1] = orphan_item(row) end
  end
  for _, f in pairs(fleet_items()) do out[#out + 1] = f.item end
  if filter.thread_id then
    local keep = {}
    for _, it in ipairs(out) do if it.thread_id == filter.thread_id then keep[#keep + 1] = it end end
    out = keep
  end
  table.sort(out, function(a, b)
    local ca, cb = tonumber(a.created) or 0, tonumber(b.created) or 0
    if ca ~= cb then return ca < cb end
    return tostring(a.id) < tostring(b.id)
  end)
  return out
end

local function emit(name, data) if bog and bog.events then bog.events.emit(name, data) end end

local announced = {}          -- id -> true once approval:new went out
local function announce_new(item)
  if announced[item.id] then return end
  announced[item.id] = true
  emit("approval:new", { id = item.id, thread_id = item.thread_id ~= json.null and item.thread_id or nil,
    item = item })
end
local function announce_resolved(id, decision, reason, outcome, thread_id)
  if not announced[id] then return end
  announced[id] = nil
  emit("approval:resolved", { id = id, decision = decision, reason = reason, outcome = outcome,
    thread_id = thread_id })
end

-- The replay of an orphaned waitpoint: queued as a serve job so it runs in
-- turn, in the thread's worktree. Set by install(); nil outside serve.
local enqueue_replay

local function finish_orphan(row, decision, reason, outcome)
  orphans[row.request_id] = nil
  wp.del(row.request_id)
  if row.thread_id then
    emit(decision == "expired" and "thread:approval_expired" or "thread:approval_decided",
      { thread_id = row.thread_id, request_id = row.request_id, decision = decision,
        reason = reason, orphaned = true })
  end
  announce_resolved(row.request_id, decision, reason, outcome, row.thread_id)
end

-- Run an orphan's parked call once. The row is marked "applying" before the
-- job is queued, so a crash in between can never run it twice: a row found in
-- that state is failed on the next start, not retried.
local function apply_orphan(row)
  if type(row.input) ~= "table" then
    finish_orphan(row, "approve", "the parked call was too large to keep", "failed")
    return nil, "failed"
  end
  if M.input_hash(row.tool, row.input) ~= row.input_hash then
    finish_orphan(row, "approve", "the parked call does not match its hash", "failed")
    return nil, "failed"
  end
  if not row.thread_id then
    finish_orphan(row, "approve", "the parked call has no thread to run in", "failed")
    return nil, "failed"
  end
  if not enqueue_replay then
    return nil, "unavailable"
  end
  row.state, row.decision = "applying", "approve"
  wp.put(row)
  local job = enqueue_replay(row)
  orphans[row.request_id] = nil
  announce_resolved(row.request_id, "approve", "approved after a restart", "queued", row.thread_id)
  return job
end

-- Called by the serve loop when a replay job ends (ok, result text).
function M.replayed(row, okr, result)
  wp.del(row.request_id)
  if row.thread_id then
    emit("thread:approval_applied", { thread_id = row.thread_id, request_id = row.request_id,
      tool = row.tool, ok = okr == true, result = tostring(result or ""):sub(1, 4000) })
  end
end

-- decide(id, decision) -> result | nil, code, message.
-- decision: allow | deny | always (approve/reject accepted as synonyms).
local DECISION = { allow = "allow", approve = "allow", deny = "deny", reject = "deny", always = "always" }
function M.decide(id, decision)
  local d = DECISION[decision or ""]
  if not d then return nil, "bad_request", "`decision` must be allow, deny or always" end
  local P = perm()
  local rec = P.pending[id]
  if rec then
    if rec.decision ~= nil then return nil, "stale_request", "approval " .. id .. " was already decided" end
    if d == "always" then
      local st = P.state()
      st.tool_policy = st.tool_policy or {}
      st.tool_policy[rec.name or rec.tool] = "allow"
    end
    local okr, why = P.resolve(id, d == "deny" and "reject" or "approve")
    if not okr then return nil, "stale_request", tostring(why) end
    local tid = rec.thread_id or thread_of_session(rec.session)
    if tid then
      emit("thread:approval_decided", { thread_id = tid, request_id = id,
        decision = d == "deny" and "reject" or "approve" })
    end
    return { id = id, source = "serve", decision = d, outcome = "resolved" }
  end
  local row = orphans[id]
  if row then
    if d == "always" then return nil, "unsupported_decision", "an orphaned ask takes allow or deny" end
    if d == "deny" then
      finish_orphan(row, "reject", "denied after a restart", "denied")
      return { id = id, source = "waitpoint", decision = d, outcome = "denied" }
    end
    local job, why = apply_orphan(row)
    if not job and why == "unavailable" then
      return nil, "unsupported", "this process cannot run the parked call"
    end
    return { id = id, source = "waitpoint", decision = d, outcome = job and "queued" or "failed", job = job }
  end
  local f = fleet_items()[id]
  if f then
    if d == "always" then return nil, "unsupported_decision", "a Fleet agent takes allow or deny" end
    local reg = fleet_registry()
    local res, why = reg:control(f.rec.id, f.rec.generation or 1, "approve",
      { request_id = f.rec.request.id, decision = d == "deny" and "reject" or "approve" })
    if not res then return nil, "stale_request", tostring(why or "the agent did not take the decision") end
    M.poll()
    return { id = id, source = "fleet", decision = d, outcome = "sent", agent_id = f.rec.id }
  end
  return nil, "stale_request", "no pending approval " .. tostring(id)
end

-- Announce what is new and what went away. Cheap; called from the bus
-- handlers below, after a Fleet roster change, and by the sweeper.
local last_ids = {}
function M.poll()
  local now = {}
  for _, it in ipairs(M.list()) do
    now[it.id] = it
    announce_new(it)
  end
  for id, it in pairs(last_ids) do
    if not now[id] and announced[id] then
      -- gone without a decision we saw (an agent answered in its own pane,
      -- a turn was cancelled): still resolved exactly once
      announce_resolved(id, json.null, "no longer pending", "gone",
        it.thread_id ~= json.null and it.thread_id or nil)
    end
  end
  last_ids = now
end

-- Expire orphaned waitpoints past their deadline.
local function sweep()
  local t = os.time()
  for _, row in pairs(orphans) do
    if tonumber(row.deadline) and t >= row.deadline then
      finish_orphan(row, "expired", "timeout", "expired")
    end
  end
end
M.sweep = sweep

-- Load what an earlier process left: pending rows become orphans; a row a
-- replay was applying when the process died is failed (its outcome is
-- unknown, and running it again could run it twice); a row decided while no
-- serve was up is applied now.
function M.recover()
  orphans = {}
  for _, row in ipairs(wp.list()) do
    if not perm().pending[row.request_id] then
      if row.state == "applying" then
        wp.del(row.request_id)
        if row.thread_id then
          emit("thread:approval_applied", { thread_id = row.thread_id, request_id = row.request_id,
            tool = row.tool, ok = false, result = "outcome unknown: the process stopped while applying it" })
        end
      elseif row.state == "decided" then
        orphans[row.request_id] = row
        announced[row.request_id] = true
        if row.decision == "approve" then apply_orphan(row)
        else finish_orphan(row, "reject", "denied while serve was down", "denied") end
      else
        orphans[row.request_id] = row
      end
    end
  end
  sweep()
  return orphans
end

-- Test access.
function M.orphans() return orphans end

-- ---- serve wiring --------------------------------------------------------------
local handles, timer = {}, nil

function M.start(opts)
  M.stop()
  opts = opts or {}
  enqueue_replay = opts.enqueue_replay or enqueue_replay
  announced, last_ids = {}, {}
  M.recover()
  local ev = bog.events
  handles[#handles + 1] = ev.on("permission:ask", function() M.poll() end,
    { desc = "approvals: a new parked ask", source = "approvals.lua" })
  handles[#handles + 1] = ev.on("permission:resolved", function(_, d)
    if type(d) == "table" and d.request_id and announced[d.request_id] then
      local it = last_ids[d.request_id]
      last_ids[d.request_id] = nil
      announce_resolved(d.request_id, d.decision, d.reason, "resolved",
        it and it.thread_id ~= json.null and it.thread_id or nil)
    end
  end, { desc = "approvals: a parked ask settled", source = "approvals.lua" })
  local reg = fleet_registry()
  if reg and reg.watch then
    pcall(reg.watch, reg, "approvals", function() M.poll() end)
  end
  local okuv, uv = pcall(require, "uv")
  if okuv and uv.new_timer then
    timer = uv.new_timer()
    timer:start(M.SWEEP_S * 1000, M.SWEEP_S * 1000, function()
      pcall(sweep); pcall(M.poll)
    end)
    if timer.unref then timer:unref() end
  end
  M.poll()
end

function M.stop()
  for _, h in ipairs(handles) do pcall(bog.events.off, h) end
  handles = {}
  local reg = fleet_registry()
  if reg and reg.watch then pcall(reg.watch, reg, "approvals", nil) end
  if timer then pcall(function() timer:stop(); timer:close() end); timer = nil end
end

local function respond(status, body)
  return status, json.encode(body), { content_type = "application/json" }
end
local STATUS = { bad_request = 400, unsupported_decision = 400, stale_request = 409, unsupported = 501 }

function M.install(C)
  enqueue_replay = function(row) return C.enqueue_replay(row) end
  C.route("GET", "/approvals", function(req)
    local q = C.parse_query(req.query)
    local items = M.list({ thread_id = (q.thread and q.thread ~= "") and q.thread or nil })
    return respond(200, { approvals = #items == 0 and json.array or items })
  end, "every pending approval (serve turns, Fleet agents, asks parked before a restart); ?thread=")
  C.route("POST", "/approvals/([^/]+)", function(req, raw)
    local id = tostring(raw):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    local b = {}
    if req.body and req.body ~= "" then
      local okj, t = pcall(json.decode, req.body)
      if not okj or type(t) ~= "table" then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
      b = t
    end
    local res, code, why = M.decide(id, b.decision)
    if not res then return respond(STATUS[code] or 500, { error = why, code = code }) end
    return respond(200, res)
  end, "answer a pending approval: {decision: allow|deny|always}; 409 stale_request when it is no longer pending")
end

return M
