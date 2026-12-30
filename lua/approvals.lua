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
--   POST /approvals/:id        {decision: allow|deny|always|block, scope?}
--
-- Item: {id, source, thread_id, agent_id, tool, summary, diff, why, created,
-- deadline, state, orphaned}. Sources:
--
--   serve      a parked ask in this process (perm.pending): a serve turn, a
--              thread turn, or anything else perm.track parked
--   fleet      a Fleet agent waiting_for_approval with a request (fleet.lua
--              roster rows, bmux-launched agents included); answered through
--              the agent's own approve capability
--   waitpoint  an ask a serve process parked and did not live to hear
--              answered (orphaned = true): its owner process is gone. An ask
--              parked by another serve that is still running on the same
--              home is not listed here; it is that serve's to answer. The
--              turn ended with its process; approving it runs the parked call
--              once in the thread's worktree, as a queued serve job, and
--              reports the outcome on the thread's log. Denying it writes the
--              denial. A process with no serve loop records the decision
--              ("decided") and the next serve applies it. Nothing is dropped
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
--
-- The kv store is one per BOGGART_HOME, and several serves may run on one
-- home at once. So every row names its owner {tag, pid, host}: the process
-- that parked it, or the one applying it. A row whose owner is alive belongs
-- to that process and no other serve lists, answers or replays it. Only a row
-- whose owner is gone is an orphan. Every change of state after the park is a
-- compare-and-set on the row exactly as it was read (pending -> applying,
-- pending -> decided, decided -> applying, any -> deleted), so of two
-- processes racing on one row exactly one wins and the other gets
-- stale_request.
local wp = {}
M.waitpoints = wp

M.OWNER_GRACE_S = 60          -- a pending row this long past its deadline is dead

local function wp_key(id) return M.PREFIX .. id end

local function uvmod() local ok, uv = pcall(require, "uv"); return ok and uv or nil end
local function hostname()
  local uv = uvmod()
  local ok, h = pcall(function() return uv.os_gethostname() end)
  return ok and type(h) == "string" and h or "localhost"
end
local function TS() return require("threadstore") end
function M.machine_id() return TS().machine_id() end
local function my_pid()
  local uv = uvmod()
  local ok, p = pcall(function() return uv.os_getpid() end)
  return ok and p or nil
end
local function pid_alive(pid)
  pid = math.tointeger(tonumber(pid))
  if not pid or pid < 1 then return false end
  local uv = uvmod()
  if not (uv and uv.kill) then return true end
  local ok, err = uv.kill(pid, 0)
  -- EPERM: the process exists and belongs to someone else
  return ok ~= nil or not tostring(err):find("ESRCH", 1, true)
end

-- This process as a waitpoint owner.
function M.owner() return { tag = perm().process_tag(), pid = my_pid(), host = hostname(), mid = TS().machine_id(),
  space = TS().pid_space() } end

-- owner_alive(owner, row?) -> boolean. Absent owner (a row from before owners
-- were stored): gone. This process under an older tag (a restart that got the
-- same pid): gone. Another pid on this host: probed. Another host cannot be
-- probed: alive until the row's deadline. "This host" is judged by
-- threadstore.same_machine: the pid space where there is one, else the stable
-- machine id (BMUX-235 (c)): macOS changes the hostname on a network change,
-- which made a dead owner on this very machine look remote, and so alive,
-- until deadline + OWNER_GRACE_S. The hostname is the fallback for older rows,
-- or where no id exists. A pending row more than
-- OWNER_GRACE_S past its deadline is gone whoever owns it: a live owner
-- expires its own asks at the deadline, so this only frees rows whose pid was
-- reused by an unrelated process.
function M.owner_alive(o, row)
  if type(o) ~= "table" or o.pid == nil then return false end
  if row and (row.state or "pending") == "pending" and tonumber(row.deadline)
      and os.time() > row.deadline + M.OWNER_GRACE_S then
    return false
  end
  if not TS().same_machine(o) then return true end
  if o.pid == my_pid() then return o.tag == perm().process_tag() end
  return pid_alive(o.pid)
end

-- A stored null reads as absent.
local function denull(row)
  for k, v in pairs(row) do if v == json.null then row[k] = nil end end
  return row
end

-- A copy of a row for writing back: no _raw, `patch` applied (false deletes).
local function revise(row, patch)
  local out = {}
  for k, v in pairs(row) do if k ~= "_raw" then out[k] = v end end
  for k, v in pairs(patch or {}) do if v == false then out[k] = nil else out[k] = v end end
  return out
end

function wp.encode(rec)
  local input = rec.input or {}
  local okj, enc = pcall(json.encode, input)
  local keep = okj and #enc <= M.INPUT_MAX
  return {
    v = 1, request_id = rec.request_id, tool = rec.name or rec.tool,
    input = keep and input or nil, input_hash = M.input_hash(rec.name or rec.tool, input),
    summary = rec.summary, why = rec.why, diff = perm().ask_diff(rec),
    -- where the write lands (each file of a patch), inside the workspace too:
    -- a replay after a restart checks it is still there
    resolved = rec.resolved, targets = rec.targets,
    credential = rec.credential,   -- the server and account, checked the same way
    scope = rec.scope, run_id = rec.run_id,
    thread_id = rec.thread_id, session = rec.session, job = rec.serve_job,
    agent_id = rec.agent_id, created = rec.created or os.time(),
    agent = rec.agent_name, child_thread_id = rec.child_thread,
    deadline = rec.deadline, state = "pending", owner = M.owner(),
  }
end

function wp.put(row)
  local s = store()
  if not (s and s.kv_set) then return nil, "store not open" end
  return s.kv_set(wp_key(row.request_id), json.encode(revise(row)))
end

function wp.park(rec)
  if not rec.request_id then return end
  return wp.put(wp.encode(rec))
end

-- The owner settling its own ask (perm.settle): no other process touches a
-- row whose owner is alive, so a plain delete is enough here.
function wp.settle(rec)
  local s = store()
  if s and s.kv_del and rec.request_id then pcall(s.kv_del, wp_key(rec.request_id)) end
end

-- get(id) -> row (row._raw is the stored text, for a later cas) | nil
function wp.get(id)
  local s = store()
  if not (s and s.kv_get) then return nil end
  local okg, raw = pcall(s.kv_get, wp_key(id))
  if not okg or type(raw) ~= "string" then return nil end
  local okj, row = pcall(json.decode, raw)
  if not (okj and type(row) == "table") then return nil end
  row._raw = raw
  return denull(row)
end

-- cas(id, expected_raw, row|nil) -> ok, new_raw. Replaces (or, with nil,
-- deletes) the row only if it is still exactly expected_raw.
function wp.cas(id, expected, row)
  local s = store()
  if not (s and s.kv_compare_set) or type(expected) ~= "string" then return false end
  local value
  if row ~= nil then
    local okj, enc = pcall(json.encode, revise(row))
    if not okj then return false end
    value = enc
  end
  local okc, matched = pcall(s.kv_compare_set, wp_key(id), expected, value)
  return okc and matched == true, value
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
      if okj and type(row) == "table" and row.request_id then
        row._raw = r.value
        out[#out + 1] = denull(row)
      end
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

-- args_view(input) -> what an item shows of a call's arguments: control bytes
-- gone, credentials redacted, bounded. A nested value is its JSON text. A key
-- named like a secret shows no string value at all. "..." = true says some
-- arguments are not shown.
M.ARG_MAX, M.ARGS_MAX = 2000, 8000
local function args_view(input)
  if type(input) ~= "table" then return nil end
  local scan, clean = require("secretscan"), require("threadsource").clean
  local function mask(v, key, depth)
    if type(v) == "string" then
      if type(key) == "string" and scan.secret_name(key) then return "[REDACTED]" end
      -- cut far past what is shown first, so the scan's own cost is bounded
      return (scan.redact(clean(v, 8 * M.ARG_MAX)))
    end
    if type(v) ~= "table" or (getmetatable(v) and next(v) == nil) then return v end
    if depth > 8 then return "(not shown)" end -- never unread, so never unredacted
    local out = {}
    for k, x in pairs(v) do out[k] = mask(x, k, depth + 1) end
    return out
  end
  local keys, out, left = {}, {}, M.ARGS_MAX
  for k in pairs(input) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do
    local v = mask(input[k], k, 0)
    if type(v) == "table" and v ~= json.null then
      local okj, enc = pcall(json.encode, v)
      v = okj and enc or "(not shown)"
    end
    local name = clean(tostring(k), 80)
    if type(v) == "string" then v = clean(v, math.min(M.ARG_MAX, math.max(0, left - #name))) end
    left = left - #name - (type(v) == "string" and #v or 8)
    if left <= 0 then out["..."] = true; break end
    out[name] = v
  end
  return next(out) ~= nil and out or nil
end
-- The code-mode program a call came from, the same way.
M.PROGRAM_MAX = 4000
local function program_view(s)
  if type(s) ~= "string" then return nil end
  local clean = require("threadsource").clean
  return clean(require("secretscan").redact(clean(s, 8 * M.PROGRAM_MAX)), M.PROGRAM_MAX)
end
local function credential_label(c) return type(c) == "table" and type(c.label) == "string" and c.label or nil end

local function fleet_registry()
  local ok, f = pcall(require, "fleet")
  return ok and f and f.default or nil
end

local ENDED = { exited = true, failed = true, stopped = true }
local function fleet_id(rec)
  return "fleet:" .. hash(tostring(rec.id) .. "\0" .. tostring(rec.generation or 1)
    .. "\0" .. tostring(rec.request.id)):sub(1, 16)
end
M.fleet_id = fleet_id

-- The Fleet rows with an approval request, keyed by inbox id.
local function fleet_items()
  local out = {}
  local reg = fleet_registry()
  if not reg then return out end
  local okr, recs = pcall(reg.records, reg)
  if not okr then return out end
  for _, rec in ipairs(recs) do
    -- a waiting thread's row (source "thread") shows an ask that is already here
    if type(rec.request) == "table" and rec.request.id ~= nil and rec.source ~= "thread" and not ENDED[rec.state] then
      local id = fleet_id(rec)
      out[id] = { rec = rec, item = {
        id = id, source = "fleet",
        -- the thread it was launched on until (and unless) its session names one
        thread_id = nn(thread_of_session(rec.session_id) or rec.thread_id), session = nn(rec.session_id),
        agent_id = rec.id, agent = rec.name, tool = rec.request.name, summary = rec.request.summary,
        diff = type(rec.request.diff) == "table" and rec.request.diff or json.null,
        args = json.null, credential = json.null, scope = json.null, run_id = json.null, program = json.null,
        why = json.null, created = rec.request.created or rec.reported_at or json.null,
        deadline = json.null, state = "pending",
        decisions = (rec.capabilities and rec.capabilities.approve) and { "allow", "deny" } or json.array,
      } }
    end
  end
  return out
end

local orphans = {}            -- request id -> waitpoint row whose owner is gone
local refresh_orphans

-- Where a standing answer ("always" or "block") can be kept, the default
-- first: the place the ask came from, for as long as this serve holds it
-- (thread, or process when it came from none), or the persisted per-tool table
-- (lua/toolpolicy.lua) for the current project or for everything.
local function current_project()
  local ok, P = pcall(require, "project")
  local name = ok and P.current() or nil
  if name and name ~= P.GLOBAL then return name end
end
local function scopes_for(thread_id)
  local out = { thread_id and "thread" or "process" }
  if current_project() then out[#out + 1] = "project" end
  out[#out + 1] = "global"
  return out
end

-- the thread an ask in this process belongs to, or nil
local function ask_thread(rec)
  local st = type(rec.perm_state) == "table" and rec.perm_state or nil
  return rec.thread_id or thread_of_session(rec.session) or (st and st.thread_id) or nil
end

local function serve_item(p)
  local rec = perm().pending[p.request_id] or {}
  return {
    -- a call on another machine keeps its rule there (lua/machines.lua)
    scopes = rec.keep and { "thread" } or scopes_for(ask_thread(rec)),
    id = p.request_id, source = "serve",
    thread_id = nn(rec.thread_id or thread_of_session(p.session)), session = nn(p.session),
    agent_id = nn(rec.agent_id or (rec.serve_job and "serve") or nil),
    -- a child thread's ask (BMUX-206): the child's name and thread
    agent = nn(rec.agent_name), child_thread_id = nn(rec.child_thread),
    job = nn(rec.serve_job), tool = p.tool, summary = p.summary, diff = nn(p.diff), why = nn(p.why),
    args = nn(args_view(rec.input)), credential = nn(credential_label(rec.credential)),
    scope = nn(rec.scope), run_id = nn(rec.run_id), program = nn(program_view(rec.program)),
    created = nn(rec.created), deadline = nn(rec.deadline), state = "pending",
    -- one a provider decides (perm.add_provider, claims) takes an answer, no rule
    decisions = rec.claim and { "allow", "deny" } or { "allow", "deny", "always", "block" },
  }
end

local function orphan_item(row)
  return {
    id = row.request_id, source = "waitpoint", orphaned = true,
    thread_id = nn(row.thread_id), session = nn(row.session), agent_id = nn(row.agent_id), job = nn(row.job),
    agent = nn(row.agent), child_thread_id = nn(row.child_thread_id),
    tool = row.tool, summary = row.summary, diff = nn(row.diff), why = nn(row.why),
    args = nn(args_view(row.input)), credential = nn(credential_label(row.credential)),
    scope = nn(row.scope), run_id = nn(row.run_id), program = json.null,
    created = nn(row.created), deadline = nn(row.deadline), state = row.state or "pending",
    -- a non-thread ask has nowhere to run once its turn is gone
    decisions = row.thread_id and { "allow", "deny" } or { "deny" },
  }
end

-- Rebuild the orphan view from the store: pending rows not parked in this
-- process whose owner is gone. A row another serve settled or claimed drops
-- out; a row whose owner died since the last look comes in.
refresh_orphans = function()
  local fresh = {}
  for _, row in ipairs(wp.list()) do
    if (row.state or "pending") == "pending" and not perm().pending[row.request_id]
        and not M.owner_alive(row.owner, row) then
      fresh[row.request_id] = row
    end
  end
  orphans = fresh
  return fresh
end

-- parked() -> the items this process can answer itself: its own parked asks
-- and the ones a dead serve left. The Fleet's agents are not in it, so the
-- roster can read it (BSWARM-45).
function M.parked()
  local out = {}
  for _, p in ipairs(perm().pending_list()) do out[#out + 1] = serve_item(p) end
  refresh_orphans()
  for _, row in pairs(orphans) do
    if not perm().pending[row.request_id] then out[#out + 1] = orphan_item(row) end
  end
  return out
end

-- asking() -> the set of thread ids with an undecided ask in this process (a
-- child's ask counts for its parent too), and [false] when one belongs to no
-- thread: what the Fleet roster marks as needing you (BMUX-41).
function M.asking()
  local out = {}
  for _, rec in pairs(perm().pending) do
    if rec.decision == nil then
      local tid = ask_thread(rec)
      if tid then out[tid] = true end
      if rec.child_thread then out[rec.child_thread] = true end
      if rec.session ~= nil then out["session:" .. tostring(rec.session)] = true end
      if not tid and rec.serve_job then out[false] = true end
    end
  end
  return out
end

-- list(filter?) -> items, oldest first. filter.thread_id narrows.
function M.list(filter)
  filter = filter or {}
  local out = {}
  for _, it in ipairs(M.parked()) do out[#out + 1] = it end
  for _, f in pairs(fleet_items()) do out[#out + 1] = f.item end
  if filter.thread_id then
    local keep = {}
    -- a child thread's asks are its own and its parent's (BMUX-206)
    for _, it in ipairs(out) do
      if it.thread_id == filter.thread_id or it.child_thread_id == filter.thread_id then keep[#keep + 1] = it end
    end
    out = keep
  end
  table.sort(out, function(a, b)
    local ca, cb = tonumber(a.created) or 0, tonumber(b.created) or 0
    if ca ~= cb then return ca < cb end
    -- same second: an orphan was parked by an earlier process, so it is older
    local oa, ob = a.orphaned == true, b.orphaned == true
    if oa ~= ob then return oa end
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
local function announce_resolved(id, decision, reason, outcome, thread_id, by)
  if not announced[id] then return end
  announced[id] = nil
  emit("approval:resolved", { id = id, decision = decision, reason = reason, outcome = outcome,
    thread_id = thread_id, decided_by = by })
end

-- Who a decision is by (BSWARM-16): {principal, token?}. A paired token is the
-- principal it is bound to (none when unbound: the token id still names it);
-- the serve's own token, and a decision made in this process, is the local
-- person. Never the token itself.
function M.decider(req)
  local P = require("principals")
  if req and req.token_id then return { principal = P.resolve("token", req.token_id), token = req.token_id } end
  return { principal = P.local_id() }
end

-- The replay of an orphaned waitpoint: queued as a serve job so it runs in
-- turn, in the thread's worktree. Set by install(); nil outside serve.
local enqueue_replay

-- End an orphan: delete its row if it is still exactly as read, then say so.
-- Returns false (and says nothing) when another process changed it first.
local function finish_orphan(row, decision, reason, outcome, by)
  orphans[row.request_id] = nil
  if not wp.cas(row.request_id, row._raw, nil) then return false end
  if row.thread_id then
    emit(decision == "expired" and "thread:approval_expired" or "thread:approval_decided",
      { thread_id = row.thread_id, request_id = row.request_id, decision = decision,
        reason = reason, orphaned = true, decided_by = by })
  end
  announce_resolved(row.request_id, decision, reason, outcome, row.thread_id, by)
  return true
end

-- Why an approved orphan cannot run, or nil.
local function unrunnable(row)
  if type(row.input) ~= "table" then return "the parked call was too large to keep" end
  if M.input_hash(row.tool, row.input) ~= row.input_hash then return "the parked call does not match its hash" end
  if not row.thread_id then return "the parked call has no thread to run in" end
end

-- Record a decision in a process that cannot apply it (no serve loop: a TUI,
-- Studio, a script): the row becomes "decided" and the next serve to start,
-- or the next sweep of a running one, applies it (M.recover).
local function decide_later(row, decision, by)
  local id = row.request_id
  local nrow = revise(row, { state = "decided", decision = decision,
    decided_by = by, decided_at = os.time() })
  if not wp.cas(id, row._raw, nrow) then orphans[id] = nil; return nil end
  orphans[id] = nil
  announce_resolved(id, decision, "decided while no serve could apply it", "decided", row.thread_id, by)
  return true
end

-- Run an orphan's parked call once. The row is claimed (compare-and-set to
-- "applying", owned by this process) before the job is queued, so neither a
-- crash in between nor a second serve can run it twice: a claimed row whose
-- owner is gone is failed on the next recover, never retried.
-- -> job | nil, "failed"|"stale"|"unavailable"
local function apply_orphan(row, by)
  local id = row.request_id
  local bad = unrunnable(row)
  if bad then
    if not finish_orphan(row, "approve", bad, "failed", by) then return nil, "stale" end
    return nil, "failed"
  end
  if not enqueue_replay then return nil, "unavailable" end
  local claim = revise(row, { state = "applying", decision = "approve", decided_by = by, owner = M.owner(),
    parked_by = row.parked_by or row.owner or false, claimed_at = os.time() })
  local won, raw = wp.cas(id, row._raw, claim)
  orphans[id] = nil
  if not won then return nil, "stale" end
  claim._raw = raw
  local job = enqueue_replay(claim)
  announce_resolved(id, "approve", "approved after a restart", "queued", row.thread_id, by)
  return job
end

-- Called by the serve loop when a replay job ends (ok, result text,
-- not_started). not_started (a reason) means nothing ran -- the thread was
-- leased by another live process, or the job was cancelled before it began --
-- so the ask goes back to pending, owned by whoever parked it, and is listed
-- again. Otherwise the claim is removed (only if it is still ours) and the
-- outcome is written to the thread.
function M.replayed(row, okr, result, not_started, extra)
  local id = row.request_id
  if not_started then
    local back = revise(row, { state = "pending", decision = false, decided_by = false, owner = row.parked_by or false,
      parked_by = false, claimed_at = false })
    wp.cas(id, row._raw, back)
    if row.thread_id then
      emit("thread:approval_deferred", { thread_id = row.thread_id, request_id = id, tool = row.tool,
        reason = tostring(not_started):sub(1, 400) })
    end
    return
  end
  wp.cas(id, row._raw, nil)
  if row.thread_id then
    -- resumed: the turn the restart cut off was queued again with this
    -- result in its transcript (BMUX-241); otherwise the result is only
    -- here, and the note says the turn needs a new prompt
    local resumed = type(extra) == "table" and extra.resumed == true
    emit("thread:approval_applied", { thread_id = row.thread_id, request_id = id,
      tool = row.tool, ok = okr == true, result = tostring(result or ""):sub(1, 4000),
      resumed = resumed, decided_by = row.decided_by or nil,
      note = (okr == true and not resumed)
        and "the turn that asked ended at the restart; send a new prompt to continue" or nil })
  end
end

-- Keep an answered ask's "always" or "block" where `scope` says. -> true, or
-- nil and why it could not be kept (the call itself is answered by then).
local function keep_rule(tool, d, scope, thread, st)
  local verdict = d == "block" and "deny" or "allow"
  if scope == "project" or scope == "global" then
    local TP = require("toolpolicy")
    local provider, short = TP.provider_of(tool)
    local e, why = TP.set({ scope = scope == "project" and current_project() or TP.GLOBAL,
      provider = provider, tool = short, verdict = verdict })
    if not e then return nil, why end
  elseif thread then
    -- An ask from a thread (its turn, a sub-agent of it, a resumed turn)
    -- changes that thread only (BMUX-246), never the process: other
    -- threads keep asking. Any other ask changes the state it came from.
    require("threadmode").grant(thread, tool, verdict)
  else
    st = st or perm().state()
    st.tool_policy = st.tool_policy or {}
    st.tool_policy[tool] = verdict
  end
  return true
end

-- decide(id, decision, by, scope) -> result | nil, code, message.
-- by: M.decider(req); without it the local person decided.
-- decision: allow | deny | always | block (approve/reject accepted as
-- synonyms). always allows this call and the tool's later ones; block refuses
-- this call and the tool's later ones. scope says where that is kept, one of
-- the item's `scopes`, and only goes with those two; the default is the place
-- the ask came from.
local fleet_by = {}           -- fleet ask id -> who answered it, until it is announced
local DECISION = { allow = "allow", approve = "allow", deny = "deny", reject = "deny", always = "always",
  block = "block" }
function M.decide(id, decision, by, scope)
  local d = DECISION[decision or ""]
  if not d then return nil, "bad_request", "`decision` must be allow, deny, always or block" end
  if scope ~= nil and d ~= "always" and d ~= "block" then
    return nil, "bad_request", "`scope` goes with always or block"
  end
  by = by or M.decider()
  -- An answer lets an agent's call through, so it is a person's to give: not
  -- one from an agent's own key, or from anyone who may not act.
  local who = require("principals")
  if who.kind_of(by.principal) == "agent" and by.token then
    return nil, "forbidden", "an agent's key cannot answer an approval; a person does"
  end
  local barred = who.refused(by.principal)
  if barred then return nil, "forbidden", barred end
  local P = perm()
  local rec = P.pending[id]
  if rec then
    if rec.decision ~= nil then return nil, "stale_request", "approval " .. id .. " was already decided" end
    local st = type(rec.perm_state) == "table" and rec.perm_state or nil
    local tid = rec.thread_id or thread_of_session(rec.session)
    local offered = rec.keep and { "thread" } or scopes_for(ask_thread(rec))
    if scope ~= nil then
      local found = false
      for _, s in ipairs(offered) do if s == scope then found = true end end
      if not found then return nil, "bad_request", "`scope` for this ask is one of: " .. table.concat(offered, ", ") end
    end
    if rec.claim then
      if d == "always" or d == "block" then
        return nil, "unsupported_decision", rec.claim.name .. " decides this approval: it takes allow or deny"
      end
      local okr, why = P.answer(rec, d == "deny" and "reject" or "approve", { by = by })
      if not okr then return nil, "stale_request", tostring(why) end
      return { id = id, source = "serve", decision = d, outcome = "sent", decided_by = by }
    end
    rec.decided_by = by
    local okr, why = P.resolve(id, (d == "deny" or d == "block") and "reject" or "approve")
    if not okr then return nil, "stale_request", tostring(why) end
    -- The grant follows a successful resolve, never precedes it (BMUX-235):
    -- an ask that went stale meanwhile grants nothing. It answers this call
    -- (invoke tolerates a tool_policy that only widened while the call
    -- waited, BMUX-240) and covers this tool's later calls inside the
    -- workspace; outside it they still ask (perm.decide).
    local kept, unkept = true, nil
    if d == "always" or d == "block" then
      if rec.keep then kept, unkept = rec.keep(d)
      else kept, unkept = keep_rule(rec.name or rec.tool, d, scope, ask_thread(rec), st) end
    end
    if tid then
      emit("thread:approval_decided", { thread_id = tid, request_id = id,
        decision = (d == "deny" or d == "block") and "reject" or "approve", decided_by = by })
    end
    return { id = id, source = "serve", decision = d, outcome = "resolved", decided_by = by,
      scope = (d == "always" or d == "block") and (scope or offered[1]) or nil,
      rule_error = not kept and tostring(unkept) or nil }
  end
  -- A waitpoint: always the row as it is in the store now, never a copy read
  -- earlier, since another serve on this home may have settled or claimed it.
  local row = type(id) == "string" and id:sub(1, 6) ~= "fleet:" and wp.get(id) or nil
  if row then
    if d == "block" or scope ~= nil then
      return nil, "unsupported_decision", "an ask parked before a restart takes no block and no scope"
    end
    local state = row.state or "pending"
    if state ~= "pending" then
      orphans[id] = nil
      return nil, "stale_request", "approval " .. id .. " is already " .. tostring(state)
    end
    if M.owner_alive(row.owner, row) then
      local o = row.owner or {}
      return nil, "stale_request", string.format(
        "approval %s belongs to a live serve (pid %s); answer it there", id, tostring(o.pid))
    end
    -- "always" on an ask parked before a restart is an allow for that call
    -- plus a grant on its thread in this process (BMUX-246); an ask with no
    -- thread has nowhere to hold one
    if d == "always" and not row.thread_id then
      return nil, "unsupported_decision", "an orphaned ask with no thread takes allow or deny"
    end
    if d ~= "deny" and not row.thread_id then
      return nil, "unsupported_decision", "this ask has no thread to run in; it can only be denied"
    end
    if not enqueue_replay then
      -- a process with no serve loop cannot hold the grant for the serve
      -- that will run the thread
      if d == "always" then
        return nil, "unsupported_decision", "always is answered on the serve that runs the thread; this process takes allow or deny"
      end
      if not decide_later(row, d == "deny" and "reject" or "approve", by) then
        return nil, "stale_request", "approval " .. id .. " changed while it was being decided"
      end
      return { id = id, source = "waitpoint", decision = d, outcome = "decided", decided_by = by }
    end
    if d == "deny" then
      if not finish_orphan(row, "reject", "denied after a restart", "denied", by) then
        return nil, "stale_request", "approval " .. id .. " changed while it was being decided"
      end
      return { id = id, source = "waitpoint", decision = d, outcome = "denied", decided_by = by }
    end
    local job, why = apply_orphan(row, by)
    if why == "stale" then
      return nil, "stale_request", "approval " .. id .. " changed while it was being decided"
    end
    if job and d == "always" then require("threadmode").grant(row.thread_id, row.tool) end
    return { id = id, source = "waitpoint", decision = d, outcome = job and "queued" or "failed", job = job,
      decided_by = by }
  end
  orphans[id] = nil
  local f = fleet_items()[id]
  if f then
    if d == "always" or d == "block" then
      return nil, "unsupported_decision", "a Fleet agent takes allow or deny"
    end
    local reg = fleet_registry()
    local res, why = reg:control(f.rec.id, f.rec.generation or 1, "approve",
      { request_id = f.rec.request.id, decision = d == "deny" and "reject" or "approve", by = by })
    if not res then return nil, "stale_request", tostring(why or "the agent did not take the decision") end
    fleet_by[id] = by
    M.poll()
    return { id = id, source = "fleet", decision = d, outcome = "sent", agent_id = f.rec.id, decided_by = by }
  end
  return nil, "stale_request", "no pending approval " .. tostring(id)
end

-- Announce what is new and what went away. Cheap; called from the bus
-- handlers below, after a Fleet roster change, and by the sweeper.
local last_ids = {}
local parked = setmetatable({}, { __mode = "v" })   -- id -> perm's record of an ask in this process
function M.poll()
  local now = {}
  for _, it in ipairs(M.list()) do
    now[it.id] = it
    if it.source == "serve" then parked[it.id] = perm().pending[it.id] end
    announce_new(it)
  end
  for id, it in pairs(last_ids) do
    if not now[id] and announced[id] then
      local tid = it.thread_id ~= json.null and it.thread_id or nil
      local rec = parked[id]
      if rec and rec.decision ~= nil then
        -- answered here; a roster change on permission:resolved may poll before
        -- the handler below has heard it
        announce_resolved(id, rec.decision, rec.reason, "resolved", tid, rec.decided_by)
      else
        -- gone without a decision we saw (an agent answered in its own pane,
        -- a turn was cancelled, another serve settled it): still resolved
        -- exactly once
        announce_resolved(id, json.null, "no longer pending", "gone", tid, fleet_by[id])
      end
    end
    if not now[id] then fleet_by[id] = nil end
  end
  last_ids = now
end

-- Expire orphaned waitpoints past their deadline (each one by whichever
-- process wins the delete).
local function sweep()
  local t = os.time()
  for _, row in pairs(orphans) do
    if tonumber(row.deadline) and t >= row.deadline then
      finish_orphan(row, "expired", "timeout", "expired")
    end
  end
end
M.sweep = sweep

-- recover(): what other processes left in the store, run at start and on
-- every sweep tick (an owner can die while this serve runs). Rows owned by a
-- live process are left alone. Of the rest: a pending row is an orphan; a
-- row a replay was applying when its owner died is failed (its outcome is
-- unknown, and running it again could run it twice); a row decided while no
-- serve could apply it is applied now. Each by compare-and-set, so when two
-- serves recover the same row, one acts and the other skips it.
-- opts.defer: leave decided rows for a later call (control.start runs before
-- the serve loop listens for jobs; serveloop.start recovers again once it
-- does, so a replay queued here would be lost).
function M.recover(opts)
  local defer = type(opts) == "table" and opts.defer
  for _, row in ipairs(wp.list()) do
    local id = row.request_id
    local state = row.state or "pending"
    if not perm().pending[id] then
      if state == "applying" then
        if not M.owner_alive(row.owner) and wp.cas(id, row._raw, nil) and row.thread_id then
          emit("thread:approval_applied", { thread_id = row.thread_id, request_id = id,
            tool = row.tool, ok = false, result = "outcome unknown: the process stopped while applying it",
            decided_by = row.decided_by })
        end
      elseif state == "decided" and enqueue_replay and not defer then
        announced[id] = true
        if row.decision == "approve" then
          if unrunnable(row) then
            finish_orphan(row, "approve", unrunnable(row), "failed", row.decided_by)
          else
            apply_orphan(row, row.decided_by)
          end
        else
          finish_orphan(row, "reject", "denied while no serve was up", "denied", row.decided_by)
        end
      end
    end
  end
  refresh_orphans()
  sweep()
  return orphans
end

-- Test access.
-- waiting_for(name, input, ctx) -> request id | nil: the call is parked as a
-- pending waitpoint (any owner) for ctx.thread_id or ctx.session. Used when an
-- interrupted turn is repaired (BSWARM-41): such a call is left for its
-- approval, never answered "outcome unknown" and never run twice.
function M.waiting_for(name, input, ctx)
  ctx = ctx or {}
  local h = M.input_hash(name, input or {})
  for _, row in ipairs(wp.list()) do
    if (row.state or "pending") == "pending" and row.tool == name and row.input_hash == h then
      local same = (ctx.thread_id ~= nil and row.thread_id == ctx.thread_id)
        or (ctx.session ~= nil and row.session ~= nil and tostring(row.session) == tostring(ctx.session))
      if same then return row.request_id end
    end
  end
  return nil
end

function M.orphans() return orphans end
-- Tests only: the replay hook (nil: this process has no serve loop).
function M.set_replayer(fn) enqueue_replay = fn end

-- ---- serve wiring --------------------------------------------------------------
local handles, timer = {}, nil

function M.start(opts)
  M.stop()
  opts = opts or {}
  enqueue_replay = opts.enqueue_replay or enqueue_replay
  announced, last_ids = {}, {}
  M.recover({ defer = true })
  local ev = bog.events
  handles[#handles + 1] = ev.on("permission:ask", function() M.poll() end,
    { desc = "approvals: a new parked ask", source = "approvals.lua" })
  handles[#handles + 1] = ev.on("permission:resolved", function(_, d)
    if type(d) == "table" and d.request_id and announced[d.request_id] then
      local it = last_ids[d.request_id]
      last_ids[d.request_id] = nil
      announce_resolved(d.request_id, d.decision, d.reason, "resolved",
        it and it.thread_id ~= json.null and it.thread_id or nil, d.decided_by)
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
      pcall(M.recover); pcall(M.poll)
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
local STATUS = { bad_request = 400, forbidden = 403, unsupported_decision = 400, stale_request = 409, unsupported = 501 }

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
    local res, code, why = M.decide(id, b.decision, M.decider(req), b.scope)
    if not res then return respond(STATUS[code] or 500, { error = why, code = code }) end
    return respond(200, res)
  end, "answer a pending approval: {decision: allow|deny|always|block, scope?: thread|process|project|global}; 409 stale_request when it is no longer pending")
end

return M
