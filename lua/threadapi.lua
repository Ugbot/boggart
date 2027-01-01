-- threadapi.lua -- the /threads routes on `boggart serve`: one HTTP contract
-- for the thread loop that every client (the CLI, bmux and Fleet, Studio, a
-- web console) shares. docs/serve-threads-api.md is the contract, versioned as
-- threads/1; this file is its implementation and must match it.
--
-- Nothing here does thread work itself. Every mutation goes through the module
-- that owns it, so a surface cannot drift from the core:
--
--   threadops   open, bind, diff, commit and push (through ship and perm, the
--               default-branch guard, the Boggart-Thread trailer), history
--   threadstore the row (survives a restart), archive and remove states
--   perm        parked approvals (perm.pending / perm.resolve)
--   control     the turn queue: a thread prompt is an ordinary queued serve
--               job that names its thread; the serve loop (lua/serveloop.lua) runs
--               it in the thread's session and worktree
--
-- What this module keeps itself is in memory and rebuilt on start: the turn
-- table (one active turn per thread), commit/push operations in flight, a
-- per-thread event log with sequence numbers (so a client can reconnect with
-- ?since= and miss nothing), and a cached dirty flag refreshed off the loop by
-- a proc child, never on a request's stack.
local json = require("json")
local M = {}

M.API = "threads/1"
M.LOG_PER_THREAD = 1000       -- events kept per thread for replay
M.LOG_GLOBAL = 4000           -- events kept on the all-threads feed
M.TURNS_KEPT = 20             -- finished turns remembered per thread
M.TURNS_STORED = 10           -- of those, kept on the thread row (meta.recent_turns)
M.DIFF_MAX = 1024 * 1024      -- largest patch a client may ask for
M.DIFF_OPS_KEPT = 20          -- POST /threads/:id/diff ops kept; a running one is never dropped
M.DIFF_OPS_RUNNING = 8        -- of those, how many may run at once (all threads); past it 429
M.CLAIM_OPS_KEPT = 50         -- removals by gc, the auto cleanup or DELETE that ops/:op still finds
M.TEXT_MAX = 256 * 1024       -- largest prompt accepted
M.COMMENT_MAX = 8192          -- bytes in one review comment (BMUX-211)
M.COMMENTS_MAX = 100          -- pending review comments per thread
M.REPLAY_MAX = 4 * 1024 * 1024 -- bytes of replay sent in a stream's first frame
M.AUTO_CLEANUP_INTERVAL_S = 300 -- how often the serve looks for landed threads (auto cleanup on)
M.QUEUE_MAX = 20              -- follow-ups held per thread while a turn runs (BMUX-196)
M.AUTO_SETTLE_IDLE_S = 7 * 86400 -- an untouched thread settles after this long (BMUX-191; 0: never)

local control                 -- set by install()
local function T() return require("threadops") end
local function TS() return require("threadstore") end
local function K() return require("threadkids") end
local function TM() return require("threadmode") end
local function Q() return require("questions") end
local function P() return require("threadpr") end
local function TT() return require("threadterm") end

-- ---- responses ---------------------------------------------------------------
local function ok(body, status)
  return status or 200, json.encode(body), { content_type = "application/json" }
end

-- Every error has the same shape: {error = message, code = machine code}.
local function err(status, code, message, extra)
  local b = { error = message, code = code }
  for k, v in pairs(extra or {}) do b[k] = v end
  return status, json.encode(b), { content_type = "application/json" }
end

local STATUS = { bad_request = 400, not_found = 404, busy = 409, conflict = 409,
  forbidden = 403, confirm_required = 428, unsupported = 501, internal = 500 }
STATUS.unpushed = 409
STATUS.untrusted = 409
STATUS.leased = 409
STATUS.head_moved = 409
-- a thread's PR (BMUX-46/199/201)
STATUS.not_mergeable = 409
STATUS.checks_failed = 409
STATUS.checks_pending = 409
STATUS.changes_requested = 409
STATUS.gh_failed = 502
STATUS.timeout = 504
STATUS.rate_limited = 429
STATUS.unavailable = 503
-- moving a thread to another serve (BMUX-225)
STATUS.moved = 409
STATUS.changed = 409
STATUS.diff_mismatch = 409
STATUS.hash_mismatch = 422
local function op_err(code, why)
  return err(STATUS[code] or 500, code or "internal", tostring(why or code))
end

local function arr(t) return (t == nil or #t == 0) and json.array or t end

local function body_table(req)
  if not req.body or req.body == "" then return {} end
  local okj, t = pcall(json.decode, req.body)
  if okj and type(t) == "table" then return t end
  return nil
end

local function unescape(s)
  return (tostring(s):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- A thread id is exactly what threadstore mints: t_ and base32 digits. Anything
-- else (an encoded slash, a dot segment, a NUL) is refused before a lookup.
local function valid_id(raw)
  local id = unescape(raw)
  if #id <= 40 and id:match("^t_[2-7a-z]+$") then return id end
  return nil
end

local function query(req) return control.parse_query(req.query) end

-- ---- state (in memory; rebuilt on start) ---------------------------------------
local active = {}             -- thread id -> turn (queued or running)
local turns_by_job = {}       -- job id -> turn
local finished = {}           -- thread id -> recent finished turns, newest last
local ops = {}                -- op id -> op
local op_of = {}              -- thread id -> op in flight
local op_seq = 0
local diff_ops = {}          -- ids of diff ops, oldest first (capped at DIFF_OPS_KEPT)
local claim_ops = {}         -- ids of claims, oldest first (capped at CLAIM_OPS_KEPT)
local gc_ops, gc_running = {}, nil   -- gc operations (not per thread)
local open_ops, open_order = {}, {}  -- POST /threads from a PR or issue: op id -> op (BMUX-200/202)
local opening = {}            -- "<repo>\0pr:<n>" -> op while that open runs
local integrating             -- the integrate op running (one at a time)
local dirty = {}              -- thread id -> {dirty, files, at}
local dirty_job = {}          -- thread id -> true while a refresh runs
local dirty_seq = 0
local diffsum = {}            -- thread id -> {files, added, removed, base_sha, merge_base, at}
local last_activity = {}      -- thread id -> unix seconds of its newest event
local sid_cache = {}          -- tostring(sid) -> thread id | false
local running_job             -- id of the serve job whose turn is running
local followups = {}          -- thread id -> queued follow-ups, oldest first (BMUX-196)
-- defined with the queue below; resume_thread and prompt_thread use them
local fu_drain, fu_push, fu_view, fu_list
local fu_seq = 0

local seq = 0
local epoch = tostring(os.time())
local logs = {}               -- thread id -> {encoded envelopes...} with .first seq
local global_log = {}

local function turn_view(t)
  if not t then return nil end
  return { id = t.id, thread_id = t.thread_id, state = t.state, queued_at = t.queued_at,
    started_at = t.started_at, ended_at = t.ended_at, ok = t.ok, error = t.error,
    reason = t.reason, resumed = t.resumed or nil,
    item = t.item, goal_id = t.goal_id, cancel_requested = t.cancel_requested or nil }
end

local function op_view(o)
  if not o then return nil end
  return { id = o.id, kind = o.kind, thread_id = o.thread_id, state = o.state,
    started_at = o.started_at, ended_at = o.ended_at, result = o.result,
    error = o.error, code = o.code, guard = o.guard }
end

-- ---- the event log -------------------------------------------------------------
-- dropped: the newest seq trimmed off this list, so replay can tell "events
-- were lost" from "this list starts later than the global seq" (a thread's
-- log begins at its first event, not at 1).
local function ring_push(list, item, cap)
  list[#list + 1] = item
  if #list > cap then list.dropped = table.remove(list, 1).seq end
end

local function broadcast(channel, name, payload)
  local srv = control and control.server
  if srv then pcall(function() srv:broadcast(name, payload, channel) end) end
end

-- A read-scoped token (BMUX-217) sees a call and its result's 2 KB preview,
-- not the whole output of a command as it runs: these events are left out of
-- its logs and replays, and its live streams are channels of their own
-- (BMUX-306).
local function read_only(req) return req.scope == "read" end
local function channel_for(req, channel) return read_only(req) and channel .. ":read" or channel end

-- record(thread id | nil, event name, data): number it, keep it, push it to
-- the thread's stream and the all-threads stream. nil: what no thread has
-- (NO_THREAD below), which only the all-threads stream carries.
local function record(tid, name, data)
  seq = seq + 1
  local now = os.time()
  local okj, enc = pcall(json.encode, { seq = seq, epoch = epoch, at = now, event = name,
    thread_id = tid or json.null, data = type(data) == "table" and data or { value = tostring(data) } })
  if not okj then
    enc = json.encode({ seq = seq, epoch = epoch, at = now, event = name, thread_id = tid or json.null,
      data = { unencodable = true } })
  end
  local item = { seq = seq, enc = enc, withheld = control and control.WITHHELD_READ[name] }
  ring_push(global_log, item, M.LOG_GLOBAL)
  if tid then
    logs[tid] = logs[tid] or {}
    ring_push(logs[tid], item, M.LOG_PER_THREAD)
    last_activity[tid] = now
    broadcast("thread:" .. tid, name, enc)
    if not item.withheld then broadcast("thread:" .. tid .. ":read", name, enc) end
  end
  broadcast("threads", name, enc)
  if not item.withheld then broadcast("threads:read", name, enc) end
end

-- Events since `since` from a log, as one JSON text. gap is true when an
-- event newer than since was trimmed from this log (the client missed some
-- for good), or the reply was cut at max_bytes. `req` is who asks: events
-- withheld from its scope are left out.
local function replay(list, since, max_bytes, req)
  list = list or {}
  since = math.max(0, math.tointeger(tonumber(since) or 0) or 0)
  local parts, bytes = {}, 0
  local gap = list.dropped ~= nil and since < list.dropped
  local start = #list + 1
  for i = #list, 1, -1 do
    if list[i].seq <= since then break end
    if not (list[i].withheld and read_only(req)) then
      bytes = bytes + #list[i].enc + 1
      if max_bytes and bytes > max_bytes then gap = true; break end
    end
    start = i
  end
  for i = start, #list do
    if not (list[i].withheld and read_only(req)) then parts[#parts + 1] = list[i].enc end
  end
  return "[" .. table.concat(parts, ",") .. "]", gap
end

local function thread_for_session(sid)
  if sid == nil then return nil end
  local k = tostring(sid)
  local c = sid_cache[k]
  if c ~= nil then return c or nil end
  local okr, row = pcall(TS().by_session, tonumber(sid) or sid)
  sid_cache[k] = (okr and row and row.id) or false
  return sid_cache[k] or nil
end

-- What waits for a person is on the all-threads feed whether or not a thread
-- asked: a client that follows it shows the inbox, and a code-mode run, a Fleet
-- agent and a plain serve job ask there too.
local NO_THREAD = { ["approval:new"] = true, ["approval:resolved"] = true, ["question:asked"] = true,
  ["question:answered"] = true, ["question:expired"] = true, ["question:resolved"] = true }

-- Which thread an event on the bus belongs to, or nil.
local SKIP = { ["thread:commit"] = true, ["thread:push"] = true, ["thread:pr"] = true }  -- re-sent as committed/pushed/pr_opened
local function thread_of(name, data)
  if type(data) ~= "table" then return nil end
  if SKIP[name] or name:find("^serve:") or name:find("^swarm:") then return nil end
  -- an HTTP request to a control route runs as an invocation named
  -- control:<METHOD>:<pattern>, under whichever session is active; while a
  -- thread's turn runs that is the thread's, but the request is a client's,
  -- not the thread's work (BMUX-190: `thread prompt` showed its own GETs)
  if name:find("^tool:") and type(data.name) == "string" and data.name:find("^control:") then return nil end
  if type(data.thread_id) == "string" then return data.thread_id end
  if name == "thread:updated" and type(data.thread) == "table" then
    local th = data.thread
    if th.sid then sid_cache[tostring(th.sid)] = th.id end
    return th.id
  end
  if name:find("^thread:") and type(data.id) == "string" then return data.id end
  if data.session ~= nil then return thread_for_session(data.session) end
  if (name == "file:write" or name == "file:edit") and running_job then
    local t = turns_by_job[running_job]
    return t and t.thread_id
  end
  return nil
end

-- ---- dirty and diff: git in proc children, off the request -------------------
-- Two cached facts per thread, refreshed after each turn and op, on open, on
-- a read, and for every thread when serve starts. Both are read from one
-- staging of the worktree, so they never disagree about its files (BMUX-230):
--   dirty  uncommitted changes against HEAD
--   diff   the branch's change against base_sha, the way GET /threads/:id/diff
--          counts it: the working tree, untracked files included, against
--          merge-base(base_sha, HEAD), so it survives a commit (BMUX-144).
--          Staged into a throwaway index so the thread's own index is untouched.
local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function diff_script(base)
  return table.concat({
    "set -e",
    "mb=$(git merge-base " .. shq(base) .. " HEAD 2>/dev/null) || mb=-",   -- no common base: dirty only
    "idx=$(mktemp \"${TMPDIR:-/tmp}/boggart-idx.XXXXXX\")",
    "trap 'rm -f \"$idx\"' EXIT",
    "real=$(git rev-parse --git-path index)",
    "if [ -f \"$real\" ]; then cp \"$real\" \"$idx\"; else rm -f \"$idx\"; GIT_INDEX_FILE=\"$idx\" git read-tree HEAD; fi",
    "GIT_INDEX_FILE=\"$idx\" git add -A",
    "printf '%s\\n' \"$mb\"",
    "GIT_INDEX_FILE=\"$idx\" git diff --cached --numstat -z --no-renames HEAD",
    -- what add cannot stage: uncommitted work inside a submodule, which git
    -- status (and so DELETE's guard) counts. submodule.<name>.ignore still holds.
    "GIT_INDEX_FILE=\"$idx\" git -c diff.ignoreSubmodules=none diff --numstat -z --no-renames",
    "printf '\\0'",             -- an empty record ends the first list
    "[ \"$mb\" = - ] || GIT_INDEX_FILE=\"$idx\" git diff --cached --numstat -z --no-renames \"$mb\"",
  }, "\n")
end
-- parse_diff_summary(out) -> uncommitted files, {files, added, removed,
-- merge_base} (nil without a common base) | nil
local function parse_diff_summary(out)
  local mb, rest = (out or ""):match("^([%x%-]+)\n(.*)$")
  if not mb then return nil end
  local cut = rest:sub(1, 1) == "\0" and 1 or (rest:find("\0\0", 1, true) or #rest) + 1
  local uncommitted, seen = 0, {}
  for rec in rest:sub(1, cut - 1):gmatch("[^%z]+") do
    -- a submodule with a new commit and uncommitted work is in both lists
    local path = rec:match("^[%d%-]+\t[%d%-]+\t(.+)$") or rec
    if not seen[path] then seen[path], uncommitted = true, uncommitted + 1 end
  end
  if mb == "-" then return uncommitted end
  rest = rest:sub(cut + 1)
  local files, added, removed = 0, 0, 0
  for rec in rest:gmatch("[^%z]+") do
    local a, r = rec:match("^([%d%-]+)\t([%d%-]+)\t")
    if a then
      files = files + 1
      added = added + (tonumber(a) or 0)
      removed = removed + (tonumber(r) or 0)
    end
  end
  return uncommitted, { files = files, added = added, removed = removed, merge_base = mb }
end
M.parse_diff_summary = parse_diff_summary

local function refresh_dirty(id)
  if dirty_job[id] then dirty_job[id] = "again"; return end
  local row = TS().get(id)
  if not row or not row.cwd or row.state == "removed" or sys.stat(row.cwd) ~= "dir" then
    dirty[id], diffsum[id] = nil, nil
    return
  end
  local sched = (bog and bog.sched) or require("sched")
  local proc = require("proc")
  dirty_job[id] = true
  dirty_seq = dirty_seq + 1
  local od, os_ = dirty[id], diffsum[id]
  local before_key = (od and tostring(od.dirty) .. ":" .. od.files or "-") .. "|"
    .. (os_ and (os_.files .. ":" .. os_.added .. ":" .. os_.removed) or "-")
  sched.add("threadapi:dirty:" .. id .. ":" .. dirty_seq, coroutine.create(function()
    local base = row.base_sha or row.base or "HEAD"
    local okd, d = pcall(proc.run, { cmd = diff_script(base), cwd = row.cwd, timeout_s = 60, env = require("ship").quiet_env() })
    local n, sum
    if okd and type(d) == "table" and d.code == 0 then n, sum = parse_diff_summary(d.out) end
    if n then
      dirty[id] = { dirty = n > 0, files = n, at = os.time() }
      if sum then sum.base_sha, sum.at = base, os.time() end
      diffsum[id] = sum
    else
      -- the tree cannot be staged (an unreadable file): git status still says
      -- whether it is dirty; no diff is better than one from another moment
      local okr, out, code = pcall(git.read, row.cwd, { "status", "--porcelain", "-z", "--untracked-files=all" },
        { timeout_s = 30 })
      if okr and out and code == 0 then
        n = 0
        for _ in out:gmatch("[^%z]+") do n = n + 1 end
        dirty[id], diffsum[id] = { dirty = n > 0, files = n, at = os.time() }, nil
      end
    end
    -- a changed answer is news: clients holding the row refetch it
    local nd, ns = dirty[id], diffsum[id]
    local now_key = (nd and tostring(nd.dirty) .. ":" .. nd.files or "-") .. "|"
      .. (ns and (ns.files .. ":" .. ns.added .. ":" .. ns.removed) or "-")
    if now_key ~= before_key then
      local cur = TS().get(id)
      if cur then bog.events.emit("thread:updated", { thread = T().public(cur) }) end
    end
    local again = dirty_job[id] == "again"
    dirty_job[id] = nil
    if again then refresh_dirty(id) end
  end), { background = true })
end
M.refresh_dirty = refresh_dirty

-- ---- the thread as clients see it ----------------------------------------------
-- A thread's pending approvals are its slice of the one inbox
-- (lua/approvals.lua): its serve turn's asks, a Fleet agent working in its
-- session, and asks parked before a restart. request_id stays for clients of
-- threads/1; id is the inbox id (the same value for a serve ask).
local function pending_for(row)
  local out = {}
  local oka, approvals = pcall(require, "approvals")
  if not oka then return out end
  for _, it in ipairs(approvals.list({ thread_id = row.id })) do
    it.request_id = it.id
    out[#out + 1] = it
  end
  return out
end
M.thread_of_session = thread_for_session

local function view(row)
  local p = T().public(row)
  local meta = type(row.meta) == "table" and row.meta or {}
  p.pinned = meta.pinned == true
  p.settled = meta.settled == true
  p.turns = math.tointeger(meta.turns) or 0
  local d = dirty[row.id]
  if d then p.dirty, p.dirty_files, p.dirty_at = d.dirty, d.files, d.at
  else p.dirty = json.null end
  local ds = diffsum[row.id]
  p.diff = ds and { files = ds.files, added = ds.added, removed = ds.removed,
    base_sha = ds.base_sha, merge_base = ds.merge_base, at = ds.at } or json.null
  p.active_turn = turn_view(active[row.id]) or json.null
  local asks = pending_for(row)
  p.pending_approvals = #asks
  p.op = op_view(op_of[row.id]) or json.null
  p.prs = arr(T().prs(row))
  -- the PR's last known state and checks (BMUX-46), and whether a failing
  -- check is sent to the agent (BMUX-199)
  p.pr = P().brief(P().saved(row)) or json.null
  p.pr_watch = meta.pr_watch == true
  -- the thread's own permission mode (null: it follows the serve's), the mode
  -- its turns run in, its plan's state and its open questions (BMUX-194/195/197)
  p.perm_mode = TM().get(row) or json.null
  p.perm_mode_source = TM().source(row) or json.null
  p.effective_mode = TM().effective(row)
  -- its own sandbox (null: it runs in the serve's), and the one its commands
  -- get: {mode, network, source} (BSWARM-34)
  p.sandbox = TM().sandbox(row) or json.null
  p.effective_sandbox = TM().effective_sandbox(row)
  -- the model its turns run on: its own, else the serve's (BMUX-204)
  local okm, em = pcall(function() return require("threadmodel").effective(row) end)
  p.effective_model = okm and em or json.null
  p.fanout = type(meta.fanout) == "string" and meta.fanout or json.null
  local plan = TM().plan(row)
  p.plan = plan and { state = plan.state, turn = plan.turn, created = plan.created } or json.null
  local questions = Q().list({ thread_id = row.id })
  p.pending_questions = #questions
  -- what the thread waits on and since when (BSWARM-45): the oldest ask, else
  -- the oldest question
  local w = asks[1] and { kind = "approval", since = asks[1].created } or nil
  if not w then
    for _, q in ipairs(questions) do
      if not w or q.created < w.since then w = { kind = "question", since = q.created } end
    end
  end
  p.waiting = w or json.null
  -- open handoffs that point at it (BTEAM-20): the sidebar badges them
  p.handoffs = require("handoff").open_for_thread(row.id)
  -- a child thread says whose it is and how it ended (BMUX-206)
  if K().is_child(row) then
    local c = K().view(row)
    p.child = { name = c.name, agent_id = c.agent_id, outcome = c.outcome, live = c.live,
      error = c.error, diff_stat = c.diff_stat, commit = c.commit }
    p.state = c.state
  end
  p.queued = #(followups[row.id] or {})
  -- the last turn was cut off by a shutdown or a crash (BSWARM-41/55):
  -- POST /threads/:id/resume continues it
  local intr = type(meta.interrupted) == "table" and meta.interrupted or nil
  p.interrupted = intr and { reason = intr.reason, at = intr.at, turn = intr.turn } or json.null
  p.last_activity = math.max(tonumber(row.updated) or 0, last_activity[row.id] or 0)
  -- who holds the thread's owner lease (this serve while the thread is bound,
  -- or another process): a client must not open a second driver on its
  -- session while one is live (BSTUD-87)
  local okl, held = pcall(TS().lease_live, row.id)
  p.leased = (okl and held) and { pid = row.owner_pid, host = row.owner_host } or json.null
  -- the thread's own server terminals (BMUX-203)
  p.terminals = arr(TT().list(row.id))
  return p
end

local function load(raw)
  local id = valid_id(raw)
  if not id then return nil, err(400, "bad_request", "invalid thread id") end
  local row = TS().get(id)
  if not row then return nil, err(404, "not_found", "no thread " .. id) end
  return row
end

-- ---- turns ------------------------------------------------------------------------
-- Finished turns live in `finished` for the views, and the newest
-- TURNS_STORED summaries are written to the thread row (meta.recent_turns)
-- so a restarted serve rebuilds them and every client still shows the last
-- turn's state (BMUX-234). The read-modify-write does not yield.
local function store_turns(tid)
  local okg, row = pcall(TS().get, tid)
  if not okg or not row then return end
  local meta = type(row.meta) == "table" and row.meta or {}
  local src, list = finished[tid] or {}, {}
  for i = math.max(1, #src - M.TURNS_STORED + 1), #src do list[#list + 1] = turn_view(src[i]) end
  meta.recent_turns = list
  pcall(TS().set, tid, { meta = meta })
end

local function remember(t)
  finished[t.thread_id] = finished[t.thread_id] or {}
  ring_push(finished[t.thread_id], t, M.TURNS_KEPT)
  store_turns(t.thread_id)
end

-- The stored summaries of a row, as turn records (oldest first).
local function stored_turns(row)
  local meta = type(row.meta) == "table" and row.meta or {}
  local out = {}
  for _, t in ipairs(type(meta.recent_turns) == "table" and meta.recent_turns or {}) do
    if type(t) == "table" and t.id ~= nil and type(t.state) == "string" then
      out[#out + 1] = { id = t.id, thread_id = row.id, state = t.state, queued_at = t.queued_at,
        started_at = t.started_at, ended_at = t.ended_at, ok = t.ok, error = t.error,
        reason = type(t.reason) == "string" and t.reason or nil,
        item = type(t.item) == "string" and t.item or nil }
    end
  end
  return out
end

-- The thread holds a prompt whose turn never began (a drain cut it off,
-- BSWARM-63) and nothing has resumed it.
local function holds_prompt(row)
  local intr = type(row.meta) == "table" and row.meta.interrupted or nil
  return type(intr) == "table" and intr.unstarted and followups[row.id] and followups[row.id][1] ~= nil
end

-- prompt_thread(row, text, opts) -> status, body, headers. The one way a turn
-- reaches a thread, shared by POST /threads/:id/prompt and POST /prompt {thread}.
function M.prompt_thread(row, text, opts)
  opts = opts or {}
  if type(text) ~= "string" or not text:find("%S") then
    return err(400, "bad_request", "a prompt needs a non-empty `text`")
  end
  if #text > M.TEXT_MAX then return err(413, "too_large", "prompt too large") end
  if row.state == "moved" then
    local mv = type(row.meta) == "table" and type(row.meta.moved) == "table" and row.meta.moved or {}
    return err(409, "moved", "thread " .. row.id .. " was moved to another serve; continue it there",
      { moved_to = mv.to })
  end
  if row.state == "archived" or row.state == "removed" or row.state == "landed" then
    return err(409, "conflict", "thread " .. row.id .. " is " .. row.state)
  end
  if K().is_child(row) then
    return err(409, "child_thread", "thread " .. row.id .. " is a child of " .. tostring(row.parent_thread)
      .. "; its parent's turn drives it")
  end
  if active[row.id] then
    return err(409, "turn_active", "thread " .. row.id .. " already has a turn " .. active[row.id].state,
      { turn = turn_view(active[row.id]) })
  end
  if op_of[row.id] and not (opts.from_op and op_of[row.id] == opts.from_op) then
    return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread")
  end
  if row.cwd and sys.stat(row.cwd) ~= "dir" then
    return err(409, "conflict", "the thread's worktree is gone: " .. row.cwd)
  end
  local approvals = opts.approvals or "park"
  if approvals ~= "park" and approvals ~= "headless" then
    return err(400, "bad_request", "`approvals` must be park or headless")
  end
  -- A drain cut a prompt off before its turn began and nothing resumed it:
  -- it is older than this one, so it runs first and this one waits behind it
  -- (BSWARM-64). A send from the queue itself, or by the op holding the
  -- thread, is the prompt it names. The answer is a queued one: `item` is the
  -- caller's prompt and `running` the older one's turn. There is no `id` or
  -- `turn`, which would name a turn that is not the caller's; the turn that
  -- sends the item carries `item`.
  if holds_prompt(row) and not opts.from_queue and not opts.from_op then
    if not fu_drain(row.id) then
      return err(409, "conflict", "thread " .. row.id .. " could not start the prompt it holds from before the restart")
    end
    local turn = turn_view(active[row.id])
    -- a bound trigger's prompt is never held (it would lose its authority)
    if opts.decorate then
      return err(409, "turn_active", "thread " .. row.id .. " is running the prompt it held", { turn = turn })
    end
    local it = fu_push(row.id, text, approvals, nil, nil, true)
    it.awaited = true
    return ok({ accepted = true, delivery = "queue", thread_id = row.id, running = turn,
      item = fu_view(it), queue = arr(fu_list(row.id)) }, 202)
  end
  local jid = control.enqueue_prompt(text, opts.source or "threads",
    { thread_id = row.id, approvals = approvals, decorate = opts.decorate })
  local t = { id = jid, thread_id = row.id, state = "queued", queued_at = os.time(), item = opts.item,
    goal_id = opts.goal_id }
  active[row.id], turns_by_job[jid] = t, t
  record(row.id, "thread:turn_queued", { thread_id = row.id, turn = turn_view(t) })
  return ok({ accepted = true, id = jid, turn = turn_view(t), thread_id = row.id }, 202)
end

-- resume_thread(tid) -> job id | nil, code. Continue a thread's turn with no
-- new prompt (BMUX-241): queued after an ask parked before a restart was
-- approved and its call ran, once that call's result has replaced the
-- "[interrupted]" answer in the transcript. The model then sees the result
-- and goes on, as it would have after a live approval. Asks it makes park.
--
-- With opts.interrupted (BSWARM-41): continue a turn a shutdown or a crash
-- cut off. Before the model is asked again, every tool call the transcript
-- leaves unanswered is answered by case (serveloop: api.repair_interrupted):
-- a call parked as an approval waits for it, a call that was running is
-- "outcome unknown", anything else "not executed". Nothing is re-run.
function M.resume_thread(tid, opts)
  opts = opts or {}
  local row = TS().get(tid)
  if not row then return nil, "not_found" end
  if row.state == "archived" or row.state == "removed" then return nil, "conflict" end
  if row.state == "moved" then return nil, "moved" end
  if active[tid] then return nil, "turn_active" end
  -- a cleanup holding the thread (claim above) is removing its worktree
  if op_of[tid] then return nil, "busy" end
  if not control then return nil, "unavailable" end
  if control.draining then return nil, "draining" end
  if opts.interrupted then
    if K().is_child(row) then return nil, "child_thread" end
    if row.cwd and sys.stat(row.cwd) ~= "dir" then return nil, "conflict" end
    -- the cut-off turn never started (BSWARM-63): nothing to continue; its
    -- prompt, first in the queue, is the next turn
    local intr = type(row.meta) == "table" and row.meta.interrupted or nil
    if type(intr) == "table" and intr.unstarted and followups[tid] and followups[tid][1] then
      local jid = fu_drain(tid)
      if jid then return jid end
      return nil, "conflict"
    end
  end
  -- the cut-off turn was a goal's (BSWARM-11): the goal is taken up again,
  -- from what each of its tasks had reached
  local meta = type(row.meta) == "table" and row.meta or {}
  local gid = opts.interrupted and type(meta.interrupted) == "table" and meta.interrupted.goal or nil
  if gid and not require("goalstore").resume(gid, { why = "continued after an interruption" }) then
    return nil, "conflict"
  end
  local jid = control.enqueue_prompt(gid and "(goal " .. gid .. " continued after an interruption)"
      or opts.interrupted and "(continued after an interruption)"
      or "(continued after an approval)", opts.interrupted and "resume" or "approvals",
    { thread_id = tid, approvals = "park", resume = true, interrupted = opts.interrupted and true or nil,
      decorate = gid and function(ev) M.goal_job(ev, gid) end or nil })
  local t = { id = jid, thread_id = tid, state = "queued", queued_at = os.time(), resumed = true, goal_id = gid }
  active[tid], turns_by_job[jid] = t, t
  record(tid, "thread:turn_queued", { thread_id = tid, turn = turn_view(t), resumed = true })
  return jid
end

-- goal_job(ev, goal_id): the queued job is that goal's run (lua/goaltasks.lua),
-- not a prompt for the model.
function M.goal_job(ev, goal_id)
  ev.goal_id = goal_id
  require("goalstore").hold(goal_id)
end

-- interrupted() -> rows whose last turn was cut off, newest first.
function M.interrupted()
  local out = {}
  local okl, rows = pcall(TS().list, {})
  if not okl then return out end
  for _, r in ipairs(rows) do
    if type(r.meta) == "table" and type(r.meta.interrupted) == "table"
        and r.state ~= "removed" and r.state ~= "archived" and r.state ~= "moved" then
      out[#out + 1] = r
    end
  end
  table.sort(out, function(a, b)
    return (tonumber(a.meta.interrupted.at) or 0) > (tonumber(b.meta.interrupted.at) or 0)
  end)
  return out
end

-- resume_interrupted{reason=} -> {queued = {tid...}, skipped = {tid = why}}:
-- the serve's resume_on_start (BSWARM-55). Each thread a drain cut off
-- (reason "shutdown", the default) gets its continuation queued under the
-- same thread id; one waiting on an approval is left for the approval.
function M.resume_interrupted(opts)
  opts = opts or {}
  local want = opts.reason or "shutdown"
  local res = { queued = {}, skipped = {} }
  for _, r in ipairs(M.interrupted()) do
    if want == "*" or r.meta.interrupted.reason == want then
      if #pending_for(r) > 0 then
        res.skipped[r.id] = "approval"
      else
        local jid, code = M.resume_thread(r.id, { interrupted = true })
        if jid then res.queued[#res.queued + 1] = r.id else res.skipped[r.id] = code end
      end
    end
  end
  return res
end

-- ---- follow-ups: queue or steer while a turn runs (BMUX-196) ----------------
-- queue: held here and sent as the thread's next turn when this one ends
-- (done or failed; a cancelled turn leaves the queue for the person to send
-- or drop). steer: appended to the running turn's session inbox, which
-- api.run_on folds into its next model request. A steer that arrives after
-- the turn's last request comes back in serve:done (steer_left) and goes to
-- the front of the queue, so it is never lost and never rides into a turn
-- silently. The queue is written through to the thread row (fu_save), so a
-- drain or a restart keeps it (BSWARM-63).
function fu_view(it)
  return { id = it.id, text = it.text, queued_at = it.queued_at, approvals = it.approvals,
    from_steer = it.from_steer or nil }
end
function fu_list(tid)
  local out = {}
  for _, it in ipairs(followups[tid] or {}) do out[#out + 1] = fu_view(it) end
  return out
end
-- The queue is kept on the thread row too (meta.queued), so a restart or a
-- drain does not lose a prompt nobody has run yet (BSWARM-63). Every change
-- to followups[tid] is written through fu_save; M.start reads them back.
-- The read-modify-write does not yield, and this is the only writer: every
-- other meta write leaves the stored list as it is (threadstore.set).
local function fu_save(tid)
  local okg, row = pcall(TS().get, tid)
  if not okg or not row then return end
  local meta = type(row.meta) == "table" and row.meta or {}
  local list = {}
  for _, it in ipairs(followups[tid] or {}) do
    list[#list + 1] = { id = it.id, text = it.text, queued_at = it.queued_at, approvals = it.approvals,
      from_steer = it.from_steer or nil }
  end
  if #list == 0 then
    if meta.queued == nil then return end
    meta.queued = nil
  else
    meta.queued = list
  end
  pcall(TS().set, tid, { meta = meta }, { queued = true })
end
M.fu_save = fu_save

-- fu_restore(): the queues the rows hold, after a start
local function fu_restore()
  followups, fu_seq = {}, 0
  local okl, rows = pcall(TS().list, {})
  if not okl then return end
  -- ids go on from the highest any row names: a finished turn keeps the id of
  -- the prompt it ran, and a client waiting on a new one must not find that
  local function seen(id)
    local n = math.tointeger(tonumber(tostring(id or ""):match("^q_(%d+)$") or ""))
    if n and n > fu_seq then fu_seq = n end
  end
  for _, r in ipairs(rows) do
    for _, t in ipairs(type(r.meta) == "table" and type(r.meta.recent_turns) == "table" and r.meta.recent_turns or {}) do
      if type(t) == "table" then seen(t.item) end
    end
    local q = type(r.meta) == "table" and r.meta.queued or nil
    if type(q) == "table" and r.state ~= "removed" then
      local list = {}
      for _, it in ipairs(q) do
        if type(it) == "table" and type(it.text) == "string" and it.text ~= "" then
          seen(it.id)
          list[#list + 1] = { id = type(it.id) == "string" and it.id or nil, text = it.text,
            queued_at = tonumber(it.queued_at) or os.time(),
            approvals = (it.approvals == "headless") and "headless" or "park", from_steer = it.from_steer == true or nil }
        end
      end
      if #list > 0 then followups[r.id] = list end
    end
  end
  for _, list in pairs(followups) do
    for _, it in ipairs(list) do
      if not it.id then fu_seq = fu_seq + 1; it.id = "q_" .. fu_seq end
    end
  end
end

-- force: past QUEUE_MAX (a drained turn's prompt is never dropped for room)
function fu_push(tid, text, approvals, front, from_steer, force)
  local list = followups[tid] or {}
  if #list >= M.QUEUE_MAX and not force then return nil end
  fu_seq = fu_seq + 1
  local it = { id = "q_" .. fu_seq, text = text, queued_at = os.time(), approvals = approvals,
    from_steer = from_steer }
  if front then table.insert(list, 1, it) else list[#list + 1] = it end
  followups[tid] = list
  fu_save(tid)
  record(tid, "thread:followup_queued", { thread_id = tid, item = fu_view(it), queue = #list })
  return it
end
local function fu_take(tid, qid)
  local list = followups[tid]
  if not list then return nil end
  for i, it in ipairs(list) do
    if it.id == qid then
      table.remove(list, i)
      if #list == 0 then followups[tid] = nil end
      fu_save(tid)
      return it
    end
  end
  return nil
end

-- fu_clear(tid): the thread was archived or removed: what was queued for it
-- will not run, now or after an unarchive or a restart (BMUX-292)
local function fu_clear(tid)
  local list = followups[tid]
  if not list then return end
  followups[tid] = nil
  fu_save(tid)
  for _, it in ipairs(list) do
    record(tid, "thread:followup_removed", { thread_id = tid, item = fu_view(it) })
  end
end

-- steer(row, text) -> true | nil, code, why: into the running turn
local function steer(row, text)
  local t = active[row.id]
  if not (t and t.state == "running" and running_job == t.id) then
    return nil, "no_running_turn", "thread " .. row.id .. " has no running turn"
  end
  if T().current() ~= row.id then return nil, "no_running_turn", "the running turn is not bound to " .. row.id end
  local okS, S = pcall(function() return bog.active_session and bog.active_session() end)
  if not (okS and type(S) == "table") then return nil, "no_running_turn", "the turn has no session" end
  S.inbox = S.inbox or {}
  S.inbox[#S.inbox + 1] = text
  t.steered = (t.steered or 0) + 1
  record(row.id, "thread:steered", { thread_id = row.id, turn = turn_view(t), text = text:sub(1, 2000) })
  return true
end
M.steer = steer

-- trigger_prompt(target, text, source) -> {thread_id, turn?|item?, created?} | nil, code, why
-- A trigger's prompt into a thread (BMUX-214, lua/triggers.lua):
--   target = {thread = <id>}         that thread's next turn (queued behind a
--                                     running turn as a follow-up)
--   target = {new_thread = {repo, title?, base?, model?}}  a fresh thread per
--                                     firing, prompted like POST /threads
-- Asks park in the inbox like any thread turn's, with the park deadline.
-- decorate(job event), when given, carries the trigger's authority envelope
-- onto the queued job; such a prompt is not held as a follow-up (a follow-up
-- is queued later without it), so a busy thread refuses it (turn_active).
function M.trigger_prompt(target, text, source, decorate)
  if not control then return nil, "unavailable", "the thread API is not serving" end
  if type(text) ~= "string" or not text:find("%S") then return nil, "bad_request", "no prompt" end
  if type(target) ~= "table" then return nil, "bad_request", "no target" end
  if target.thread ~= nil then
    local row = TS().get(target.thread)
    if not row then return nil, "not_found", "no thread " .. tostring(target.thread) end
    if active[row.id] and not K().is_child(row) then
      if decorate then
        return nil, "turn_active", "thread " .. row.id .. " is running a turn; a bound trigger does not queue"
      end
      local it = fu_push(row.id, text, "park")
      if not it then return nil, "queue_full", "thread " .. row.id .. " already holds " .. M.QUEUE_MAX .. " follow-ups" end
      return { thread_id = row.id, item = fu_view(it) }
    end
    local st, body = M.prompt_thread(row, text, { source = source, approvals = "park", decorate = decorate })
    local okj, dec = pcall(json.decode, body)
    if st ~= 202 then
      return nil, okj and type(dec) == "table" and dec.code or "conflict", okj and type(dec) == "table" and dec.error or body
    end
    return { thread_id = row.id, turn = okj and dec.turn or nil, item = okj and dec.item or nil }
  end
  local nt = target.new_thread
  if type(nt) ~= "table" or type(nt.repo) ~= "string" or nt.repo:sub(1, 1) ~= "/" then
    return nil, "bad_request", "new_thread needs an absolute `repo`"
  end
  if not M._opened then return nil, "unavailable", "the thread API is not serving" end
  local title = type(nt.title) == "string" and nt.title or (tostring(source or "trigger") .. " " .. os.date("%Y-%m-%d %H:%M"))
  local row, code, why = T().open({ repo = nt.repo, title = title, base = nt.base, model = nt.model,
    provider = nt.provider })
  if not row then return nil, code, why end
  local res = M._opened(row, code, { prompt = text, approvals = "park", decorate = decorate })
  return { thread_id = row.id, created = true, turn = res and res.turn, turn_error = res and res.turn_error }
end

-- The next queued follow-up becomes the thread's next turn -> its job id.
-- Nothing starts while the serve drains: the queue waits for the next serve.
fu_drain = function(tid)
  local list = followups[tid]
  if not (list and list[1]) or active[tid] or op_of[tid] then return end
  if control and control.draining then return end
  local row = TS().get(tid)
  if not row then followups[tid] = nil; return end
  local it = table.remove(list, 1)
  if #list == 0 then followups[tid] = nil end
  local status, body = M.prompt_thread(row, it.text, { approvals = it.approvals, source = "followup",
    from_queue = true, item = it.id })
  if status ~= 202 then
    -- could not start (archived, worktree gone): the item stays first
    followups[tid] = followups[tid] or {}
    table.insert(followups[tid], 1, it)
    record(tid, "thread:followup_blocked", { thread_id = tid, item = fu_view(it),
      reason = type(body) == "string" and body:sub(1, 500) or nil })
    return
  end
  fu_save(tid)
  record(tid, "thread:followup_sent", { thread_id = tid, item = fu_view(it) })
  return active[tid] and active[tid].id
end

-- set_interrupted(tid, reason|nil, turn_id): the thread's last turn was cut
-- off (BSWARM-41/55) -- "shutdown" by a drain, "crash" when the serve died
-- under it -- or, with nil, a new turn has started and the mark goes.
-- The read-modify-write does not yield.
local function set_interrupted(tid, reason, turn_id, extra)
  local okg, row = pcall(TS().get, tid)
  if not okg or not row then return end
  local meta = type(row.meta) == "table" and row.meta or {}
  if reason == nil then
    if meta.interrupted == nil then return end
    meta.interrupted = nil
  else
    -- unstarted: the cut-off turn never began; its prompt is first in the
    -- thread's queue (BSWARM-63)
    meta.interrupted = { reason = reason, at = os.time(), turn = turn_id,
      unstarted = extra and extra.unstarted or nil, goal = extra and extra.goal or nil }
  end
  pcall(TS().set, tid, { meta = meta })
end
M.set_interrupted = set_interrupted

-- The goal the thread's running turn is (BSWARM-11), or none: written as a
-- turn starts, so a serve that dies under it leaves the next one knowing what
-- to take up again. The read-modify-write does not yield.
local function set_turn_goal(tid, goal_id)
  local okg, row = pcall(TS().get, tid)
  if not okg or not row then return end
  local meta = type(row.meta) == "table" and row.meta or {}
  if meta.turn_goal == goal_id then return end
  meta.turn_goal = goal_id
  pcall(TS().set, tid, { meta = meta })
end

-- ---- auto-settle (BMUX-191) ------------------------------------------------------
-- A settled thread drops out of ?view=active. Besides PATCH {settled}, the
-- serve settles a thread itself when its pull request merges and when nobody
-- has touched it for auto_settle_idle_s(). An auto settle records why
-- (meta.settled_by), so a new turn in the thread can undo it: work that comes
-- back belongs in the active view. A person's own settle is never undone here.
local function auto_settle(id, reason)
  local row = TS().get(id)
  if not row then return nil end
  local meta = type(row.meta) == "table" and row.meta or {}
  if meta.settled == true then return nil end
  meta.settled, meta.settled_by, meta.settled_at = true, reason, os.time()
  local new = TS().set(id, { meta = meta })
  if not new then return nil end
  bog.events.emit("thread:settled", { thread_id = id, auto = true, reason = reason })
  bog.events.emit("thread:updated", { thread = T().public(new) })
  return new
end

local function auto_unsettle(id)
  local row = TS().get(id)
  local meta = row and type(row.meta) == "table" and row.meta or nil
  if not (meta and meta.settled == true and meta.settled_by) then return end
  meta.settled, meta.settled_by, meta.settled_at = nil, nil, nil
  local new = TS().set(id, { meta = meta })
  if new then bog.events.emit("thread:updated", { thread = T().public(new) }) end
end

local function on_running(_, ev)
  if type(ev) ~= "table" then return end
  running_job = ev.id
  local t = turns_by_job[ev.id]
  if not t then return end
  t.state, t.started_at = "running", os.time()
  set_interrupted(t.thread_id, nil)
  set_turn_goal(t.thread_id, ev.goal_id)
  pcall(auto_unsettle, t.thread_id)
  bog.events.emit("thread:turn_start", { thread_id = t.thread_id, turn = turn_view(t) })
end

-- one_shot: this process ends with its command (`boggart thread` with no serve
-- running). A follow-up started as it leaves would be cut off, so the queue
-- goes on only while the prompt the command gave still waits in it.
M.one_shot = false
local function queue_goes_on(tid)
  if not M.one_shot then return true end
  for _, it in ipairs(followups[tid] or {}) do if it.awaited then return true end end
  return false
end

local function on_done(_, ev)
  if type(ev) ~= "table" then return end
  if running_job == ev.id then running_job = nil end
  local t = turns_by_job[ev.id]
  if not t then return end
  turns_by_job[ev.id] = nil
  if active[t.thread_id] == t then active[t.thread_id] = nil end
  t.ended_at = os.time()
  if ev.cancelled and t.cancel_requested then
    -- a person cancelled it: a stop that came first changes nothing
    t.state, t.ok = "cancelled", false
  elseif ev.cancelled and ev.interrupted and ev.unstarted then
    -- the serve drained before this turn started (BSWARM-63): its prompt goes
    -- back to the front of the thread's (stored) queue, and the thread is
    -- marked so resume (or resume_on_start) sends it as the next turn. A
    -- continuation (resume) that never started leaves the thread resumable.
    t.state, t.ok, t.reason = "interrupted", false, tostring(ev.interrupted)
    local kept = not ev.resume and type(ev.prompt) == "string" and ev.prompt ~= ""
      and fu_push(t.thread_id, ev.prompt, ev.approvals == "headless" and "headless" or "park", true, nil, true)
    set_interrupted(t.thread_id, t.reason, t.id, (kept or ev.goal_id) and { unstarted = kept and true or nil, goal = ev.goal_id } or nil)
  elseif ev.cancelled and ev.interrupted then
    -- the serve is draining (BSWARM-55): not a cancel anyone asked for; the
    -- thread is marked so resume (or resume_on_start) continues it
    t.state, t.ok, t.reason = "interrupted", false, tostring(ev.interrupted)
    set_interrupted(t.thread_id, t.reason, t.id, { goal = ev.goal_id })
  elseif ev.cancelled or t.cancel_requested then t.state, t.ok = "cancelled", false
  elseif ev.ok then t.state, t.ok = "done", true
  else t.state, t.ok, t.error = "failed", false, tostring(ev.result or "failed"):sub(1, 2000) end
  remember(t)
  bog.events.emit("thread:turn_end", { thread_id = t.thread_id, turn = turn_view(t),
    text = type(ev.text) == "string" and ev.text:sub(1, 16384) or nil })
  refresh_dirty(t.thread_id)
  -- steering the model never saw goes first in the queue (BMUX-196)
  if type(ev.steer_left) == "table" then
    for i = #ev.steer_left, 1, -1 do
      local txt = ev.steer_left[i]
      if type(txt) == "string" and txt ~= "" then fu_push(t.thread_id, txt, "park", true, true) end
    end
  end
  if t.state ~= "cancelled" and t.state ~= "interrupted" and queue_goes_on(t.thread_id) then fu_drain(t.thread_id) end
end

-- bound_here(id, row) -> bool: the thread this serve is bound to (its
-- current thread, or the worktree its process sits in). gc and the auto
-- cleanup never remove it under the serve (BMUX-249).
local function bound_here(id, row)
  if T().current() == id then return true end
  local okc, cwd = pcall(require("uv").cwd)
  if okc and type(cwd) == "string" and row and type(row.cwd) == "string" then
    local c, w = TS().canon(cwd), TS().canon(row.cwd)
    if c == w or c:sub(1, #w + 1) == w .. "/" then return true end
  end
  return false
end
M.bound_here = bound_here

-- child_busy(id) -> an error response | nil: active[] holds only turns the
-- serve queued; a child thread's agent runs inside its parent's (BMUX-285).
local function child_busy(id)
  local why = K().busy(id)
  if why then return err(409, "turn_active", "thread " .. id .. " is a child thread and " .. why) end
end

-- claim(id, kind) -> release | nil. Takes the thread for an op that does not
-- go through start_op: gc and the auto cleanup removing it. Refused (nil)
-- while a turn or another op is in it. Taken, it is op_of[id], so every
-- prompt, resume and op on the thread answers 409 busy until release() runs.
-- The check and the take happen with no yield between them; the removal that
-- follows yields on every git call, and a turn queued then would have its
-- worktree removed under it (BMUX-237, BMUX-258). The claim itself is the
-- second result: start_op takes over a thread held by it (sopts.held).
-- A guard hold (guard = true) takes no op id: the op it becomes takes one,
-- and a refusal uses none, as before. Any other claim is an op like the rest:
-- GET /threads/:id names it, so GET /threads/:id/ops/:op finds it, running and
-- then done, or failed with the code and why release(code, why) was given.
local function claim(id, kind, guard)
  if active[id] or op_of[id] or K().busy(id) then return nil end
  local oid
  if guard then oid = "guard_" .. tostring(kind) else op_seq = op_seq + 1; oid = "op_" .. op_seq end
  local o = { id = oid, kind = kind or "cleanup", thread_id = id, state = "running",
    started_at = os.time(), guard = guard or nil }
  op_of[id] = o
  if not guard then
    ops[oid] = o
    claim_ops[#claim_ops + 1] = oid
    while #claim_ops > M.CLAIM_OPS_KEPT do ops[table.remove(claim_ops, 1)] = nil end
  end
  return function(code, why)
    if op_of[id] == o then op_of[id] = nil end
    if o.state ~= "running" then return end
    o.state, o.ended_at = code and "failed" or "done", os.time()
    if code then o.code, o.error = tostring(code), tostring(why or code) end
  end, o
end
M.claim = claim

-- ---- operations (commit, push): started here, finished by threadops ----------
local function start_op(row, kind, fn, sopts)
  if active[row.id] and not (sopts and sopts.allow_active) then
    return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread")
  end
  local cs, cb, ch = child_busy(row.id)
  if cs then return cs, cb, ch end
  if op_of[row.id] and not (sopts and sopts.held and op_of[row.id] == sopts.held) then
    return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread")
  end
  -- the id is taken once the op has started: a refusal (428, 403...) uses none
  local o = { kind = kind, thread_id = row.id, state = "running", started_at = os.time() }
  local function take_id()
    if not o.id then op_seq = op_seq + 1; o.id = "op_" .. op_seq end
  end
  local started, code, why = fn(function(res, c, w)
    take_id()
    o.ended_at = os.time()
    if op_of[row.id] == o then op_of[row.id] = nil end
    if res then
      o.state, o.result = "done", res
      -- a revert announces itself (thread:reverted, from threadops)
      local ev = ({ commit = "thread:committed", push = "thread:pushed", pr = "thread:pr_opened",
        setup = "thread:setup_done", cleanup = "thread:cleaned", merge = "thread:merged",
        pr_fix = "thread:pr_fix_sent" })[kind]
      if ev then bog.events.emit(ev, { thread_id = row.id, op = o.id, result = res }) end
      if kind == "revert" then
        if type(res.dropped_commits) == "table" then res.dropped_commits = arr(res.dropped_commits) end
        if type(res.skipped) == "table" then res.skipped = arr(res.skipped) end
        -- the finished-turn list belongs to the turns that are gone
        finished[row.id], diffsum[row.id] = nil, nil
      end
    else
      o.state, o.code, o.error = "failed", c or "internal", tostring(w or c)
      if o.code == "unpushed" then o.code = "unpushed_commits" end
      bog.events.emit("thread:op_failed", { thread_id = row.id, op = o.id, kind = kind,
        code = o.code, error = o.error })
    end
    refresh_dirty(row.id)
  end, o)
  if not started then return op_err(code, why) end
  take_id()
  ops[o.id] = o
  if o.state == "running" then op_of[row.id] = o end
  if o.state == "running" then
    record(row.id, "thread:op_started", { thread_id = row.id, op = op_view(o) })
  end
  return ok({ accepted = true, op = op_view(o) }, 202)
end

-- cleanup_work(row, body) -> result | nil, code, why: the landed cleanup of
-- POST /threads/:id/cleanup, and of a merge with cleanup (BMUX-201). Runs in
-- an actor (threadlife.async).
local function cleanup_work(row, b)
  local life = require("threadlife")
  local opts = { gh = b.gh, fetch = b.fetch == true, discard = b.discard == true,
    dry_run = b.dry_run == true, pid = require("uv").os_getpid() }
  -- landed? (a dry run changes nothing); only then is the thread unbound
  local new, rep, why, l = life.cleanup(row.id, { gh = opts.gh, fetch = opts.fetch, dry_run = true,
    pid = opts.pid })
  if new and not opts.dry_run then
    if T().current() == row.id then
      local u, c, w = T().unbind()
      if not u then return nil, c, w end
    end
    opts.landed_result = type(rep) == "table" and rep.landed or l
    new, rep, why = life.cleanup(row.id, opts)
  end
  if not new then
    local code = ({ not_landed = "conflict", dirty = "conflict", in_use = "busy", unpushed = "conflict",
      outside = "forbidden", head_moved = "head_moved" })[rep] or rep
    return nil, code, why
  end
  dirty[row.id], diffsum[row.id] = nil, nil
  if not opts.dry_run then fu_clear(row.id) end
  bog.events.emit("thread:updated", { thread = T().public(new) })
  return { state = new.state, landed = rep.landed, checkpoint = rep.checkpoint,
    branch_deleted = rep.branch_deleted, refs_collapsed = rep.refs_collapsed, dry_run = b.dry_run == true }
end

-- ---- the thread's PR: status, the poll, failing checks to the agent --------------
-- (BMUX-46, BMUX-199). The status lives on the row (meta.pr_status, through
-- threadpr.save); this module adds the poll's schedule (in memory, rebuilt on
-- start) and the events: thread:pr_status on a change, thread:pr_merged once,
-- thread:pr_fix_sent when a failure went to the agent.
M.PR_POLL_TICK_S = 5           -- how often the poll looks for a PR that is due
local poller, pr_timer          -- threadpr.Poller and its timer, while this serve polls
local pr_fixing = {}            -- thread id -> true while a fix's logs are read
local pr_feedback_due = {}      -- thread id -> review feedback waiting for the agent (BMUX-333)

-- a status as a response carries it: lists stay lists when empty
local function pr_out(st)
  if type(st) ~= "table" then return json.null end
  local o = {}
  for k, v in pairs(st) do o[k] = v end
  o.checks = arr(st.checks)
  o.feedback = arr(st.feedback)
  if type(st.summary) == "table" then
    local s = {}
    for k, v in pairs(st.summary) do s[k] = v end
    s.failing = arr(st.summary.failing)
    o.summary = s
  end
  return o
end
M.pr_out = pr_out

local function pr_event(name, id, data)
  data.thread_id = id
  bog.events.emit(name, data)
end

local send_fix

-- apply_status(id, status, prev?): kept on the row; a change is announced; a
-- merge hands the thread to the landed lifecycle (the auto cleanup, when on);
-- with the watch on, a new failure at this head goes to the agent.
local function apply_status(id, st, prev)
  local row = TS().get(id)
  if not row or type(st) ~= "table" or P().unlinked(row, st.url) then return end
  if prev == nil then prev = P().saved(row) end
  local changed = P().fingerprint(prev) ~= P().fingerprint(st)
  local new = P().save(id, st) or row
  if changed then
    pr_event("thread:pr_status", id, { pr = P().brief(st), failing = arr(st.summary and st.summary.failing),
      was = type(prev) == "table" and prev.state or json.null })
    bog.events.emit("thread:updated", { thread = T().public(new) })
    if st.state == "merged" and not (type(prev) == "table" and prev.state == "merged") then
      pr_event("thread:pr_merged", id, { number = st.number, url = st.url, sha = st.head_sha or json.null })
      -- a merged PR is the thread's work done: out of the active view
      pcall(auto_settle, id, "pr_merged")
      pcall(M.auto_tick)
    end
  end
  -- review feedback the thread has not shown yet (BMUX-333): each appears in
  -- the thread's event log; with the watch on, it goes to the agent as a turn
  -- (held while a turn or an op is running, sent at the next poll after)
  local fresh = P().ingest(id, st)
  for _, f in ipairs(fresh) do
    pr_event("thread:pr_comment", id, { number = st.number, url = st.url, comment = f })
  end
  if st.state == "open" and P().watching(new) then
    if #fresh > 0 then
      local due = pr_feedback_due[id] or {}
      for _, f in ipairs(fresh) do due[#due + 1] = f end
      pr_feedback_due[id] = due
    end
    local due = pr_feedback_due[id]
    if due and #due > 0 and not active[id] and not op_of[id] and not pr_fixing[id] then
      pr_feedback_due[id] = nil
      local status, body = M.prompt_thread(TS().get(id) or new, P().feedback_prompt(st, due), { source = "pr_watch" })
      local okj, dec = pcall(json.decode, body or "")
      dec = okj and type(dec) == "table" and dec or {}
      if status == 202 then
        pr_event("thread:pr_feedback_sent", id, { number = st.number, comments = #due, turn = dec.turn, auto = true })
      else
        pr_feedback_due[id] = due
      end
    end
  elseif st.state ~= "open" then
    pr_feedback_due[id] = nil
  end
  if st.state == "open" and P().watching(new) then
    local sig = P().fail_sig(st)
    local meta = type(new.meta) == "table" and new.meta or {}
    if sig and meta.pr_fixed ~= sig and not active[id] and not op_of[id] and not pr_fixing[id] then
      send_fix(new, st, nil, nil, nil)
    end
  end
end
M.apply_pr_status = apply_status

-- send_fix(row, status|nil, check names|nil, on_done|nil, op|nil): read the
-- failing checks' logs (off the loop), then queue a turn that hands them to the
-- agent. With on_done it is an op's work (POST /threads/:id/pr/fix);
-- without, the watch's own (the event says auto).
send_fix = function(row, st, names, on_done, op)
  pr_fixing[row.id] = true
  require("threadlife").async(function()
    local s = st
    if not s then
      local c, w
      s, c, w = P().status(row)
      if not s then return nil, c, w end
    end
    return { status = s, logs = P().failed_logs(row, s, names) }
  end, function(res, c, w)
    pr_fixing[row.id] = nil
    local function fail(code, why) if on_done then on_done(nil, code, why) end end
    if not res then return fail(c, w) end
    if not st then apply_status(row.id, res.status) end
    if #res.logs == 0 then return fail("conflict", "no failing check to send") end
    local cur = TS().get(row.id) or row
    local status, body = M.prompt_thread(cur, P().fix_prompt(res.status, res.logs),
      { source = "pr_watch", from_op = op })
    local okj, dec = pcall(json.decode, body or "")
    dec = okj and type(dec) == "table" and dec or {}
    if status ~= 202 then return fail(dec.code or "conflict", dec.error or ("the turn was not queued: " .. tostring(status))) end
    local meta = type(cur.meta) == "table" and cur.meta or {}
    meta.pr_fixed = P().fail_sig(res.status)
    pcall(TS().set, row.id, { meta = meta })
    local sent = {}
    for _, l in ipairs(res.logs) do sent[#sent + 1] = l.name end
    local result = { checks = sent, turn = dec.turn, id = dec.id, number = res.status.number,
      sha = res.status.head_sha }
    if on_done then on_done(result)
    else pr_event("thread:pr_fix_sent", row.id, { result = result, auto = true }) end
  end, "pr_fix")
  return { pending = true }
end

local function pr_poll_on()
  local v = os.getenv("BOGGART_PR_POLL")
  return not (v == "0" or v == "off" or v == "false" or v == "no")
end

-- the threads whose PR is read, then the active ones with a branch and no PR,
-- whose branch is looked up for one opened elsewhere (BMUX-198)
local function pr_rows()
  local okl, rows = pcall(TS().list, {})
  local out, bare = {}, {}
  for _, r in ipairs(okl and rows or {}) do
    if r.state ~= "removed" and r.state ~= "landed" and r.state ~= "moved" then
      if #T().prs(r) > 0 then out[#out + 1] = r
      elseif r.branch and r.state ~= "archived" and not (type(r.meta) == "table" and r.meta.settled == true) then
        r.pr_lookup = true
        bare[#bare + 1] = r
      end
    end
  end
  return table.move(bare, 1, #bare, #out + 1, out)
end

local function stop_pr_poll()
  if pr_timer then
    local uv = require("uv")
    pcall(uv.timer_stop, pr_timer)
    if not uv.is_closing(pr_timer) then pcall(uv.close, pr_timer) end
    pr_timer = nil
  end
  poller = nil
end

local function start_pr_poll()
  stop_pr_poll()
  local tick = tonumber(os.getenv("BOGGART_PR_POLL_TICK_S") or "") or M.PR_POLL_TICK_S
  local p = P()
  p.POLL_MIN_S = tonumber(os.getenv("BOGGART_PR_POLL_MIN_S") or "") or p.POLL_MIN_S
  poller = p.Poller.new({
    list = pr_rows,
    spawn = function(work, done) require("threadlife").async(work, done, "pr_poll") end,
    on_status = function(id, st, prev) apply_status(id, st, prev) end,
  })
  local ms = math.floor(tick * 1000)
  if ms <= 0 then return end
  local uv = require("uv")
  pr_timer = uv.new_timer()
  -- closed by M.stop, so it never outlives the serve
  uv.timer_start(pr_timer, 0, ms, function() pcall(function() poller:tick() end) end)
end
M.pr_poller = function() return poller end

-- ---- routes --------------------------------------------------------------------
-- ---- route handlers off the loop (BMUX-237) ------------------------------------
-- A handler whose answer needs git runs that work on a background actor
-- under ship.offloop, so every git call is a proc child with a deadline that
-- yields, and the serve loop keeps serving meanwhile. The HTTP contract is
-- unchanged: the client gets the same status and body, only later (src/lserve.c
-- "defer"). The whole answer has a deadline too (every wait has a deadline,
-- ben-2026-11-25-1): past ROUTE_DEADLINE_S it is 504 {code = "timeout"}.
-- Without a reply handle (an in-process caller) fn runs in place.
M.ROUTE_DEADLINE_S = tonumber(os.getenv("BOGGART_ROUTE_TIMEOUT_S") or "") or 120
local route_seq = 0
local function offloop(req, name, fn)
  local reply = type(req) == "table" and req.reply or nil
  local sched = (bog and bog.sched) or require("sched")
  if type(reply) ~= "userdata" or not (sched and sched.add) then
    return require("ship").offloop(fn)
  end
  local uv = require("uv")
  route_seq = route_seq + 1
  local timer = uv.new_timer()
  local function stop_timer()
    if timer then pcall(uv.timer_stop, timer); pcall(uv.close, timer); timer = nil end
  end
  local limit = M.ROUTE_DEADLINE_S
  uv.timer_start(timer, math.max(1, math.floor(limit * 1000)), 0, function()
    stop_timer()
    -- the work goes on and may still finish: the body names the route's op
    -- so a client can look before it retries a write (POST /threads, DELETE)
    pcall(reply.send, reply, err(504, "timeout", name .. " did not finish within " .. limit .. "s; it may still complete",
      { route = name, may_complete = true }))
  end)
  sched.add("threadapi:route:" .. name .. ":" .. route_seq, coroutine.create(function()
    local res = table.pack(pcall(require("ship").offloop, fn))
    stop_timer()
    if not res[1] then
      pcall(reply.send, reply, err(500, "internal", tostring(res[2])))
    else
      pcall(reply.send, reply, table.unpack(res, 2, res.n))
    end
  end), { background = true })
  return "defer"
end
M.offloop_route = offloop

-- held_offloop(req, row, kind, fn) -> the route's answer: an op route whose
-- guards read git (commit, push, pr, revert). The thread is claimed on the
-- loop, before anything yields, so a prompt, a DELETE or another op sent
-- while the guards run off the loop answers 409 busy, as when the guards ran
-- on the loop. fn(held) runs off the loop and passes held to start_op
-- (sopts.held), which turns the claim into the op; a refusal, an error or a
-- deadline releases it once fn returns (BMUX-237).
local function held_offloop(req, row, kind, fn)
  if active[row.id] then
    return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread",
      { turn = turn_view(active[row.id]) })
  end
  local cs, cb, ch = child_busy(row.id)
  if cs then return cs, cb, ch end
  local release, held = claim(row.id, kind, true)
  if not release then
    return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread")
  end
  local okc, a, b2, c3 = pcall(offloop, req, kind, function()
    local r = table.pack(pcall(fn, held))
    release()
    if not r[1] then error(r[2], 0) end
    return table.unpack(r, 2, r.n)
  end)
  if not okc then release(); error(a, 0) end
  return a, b2, c3
end

local function routes(C)
  local R = C.route

  -- the all-threads feed: registered before /threads/<id> so "events" is not
  -- taken for an id
  R("GET", "/threads/interrupted", function()
    local out = {}
    for _, r in ipairs(M.interrupted()) do out[#out + 1] = view(r) end
    return ok({ api = M.API, threads = arr(out) })
  end, "threads whose last turn a shutdown or crash cut off, newest first")

  R("GET", "/threads/events", function(req)
    local q = query(req)
    local body, gap = replay(global_log, q.since, M.REPLAY_MAX, req)
    return "stream", channel_for(req, "threads"), '{"type":"replay","api":"' .. M.API .. '","epoch":"' .. epoch
      .. '","last_seq":' .. seq .. ',"gap":' .. tostring(gap) .. ',"events":' .. body .. '}'
  end, "SSE: every thread's events; ?since=<seq> replays what was missed first")

  R("GET", "/threads/events/log", function(req)
    local q = query(req)
    local body, gap = replay(global_log, q.since, M.REPLAY_MAX, req)
    return 200, '{"api":"' .. M.API .. '","epoch":"' .. epoch .. '","last_seq":' .. seq
      .. ',"gap":' .. tostring(gap) .. ',"events":' .. body .. '}', { content_type = "application/json" }
  end, "every thread's events since ?since=<seq>, as JSON")

  -- gc: registered before /threads/<id> so "gc" is not taken for an id
  R("POST", "/threads/gc", function(req)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if b.older_than_days ~= nil and (type(b.older_than_days) ~= "number" or b.older_than_days < 0) then
      return err(400, "bad_request", "`older_than_days` must be a number >= 0")
    end
    if gc_running then return err(409, "busy", "a gc is already running", { op = op_view(gc_running) }) end
    if M.auto_busy() then return err(409, "busy", "an auto cleanup pass is running; try again shortly") end
    op_seq = op_seq + 1
    local o = { id = "op_" .. op_seq, kind = "gc", state = "running", started_at = os.time() }
    gc_ops[o.id], gc_running = o, o
    require("threadlife").async(function()
      return require("threadlife").gc({ older_than_days = b.older_than_days, dry_run = b.dry_run == true,
        gh = b.gh, fetch = b.fetch == true, discard = b.discard == true, orphans = b.orphans == true,
        -- a thread this serve is driving holds our own lease: skip it by name
        busy = function(id) return active[id] ~= nil or op_of[id] ~= nil or K().busy(id) ~= nil end,
        claim = function(id) return claim(id, "cleanup") end,
        bound = bound_here })
    end, function(res, c, w)
      o.ended_at = os.time()
      if gc_running == o then gc_running = nil end
      if res then o.state, o.result = "done", res
      else o.state, o.code, o.error = "failed", c or "internal", tostring(w or c) end
      for _, t in ipairs(res and res.cleaned or {}) do
        if b.dry_run ~= true then fu_clear(t.id) end
        local row = TS().get(t.id)
        if row then bog.events.emit("thread:updated", { thread = T().public(row) }) end
      end
      for _, t in ipairs(res and res.removed or {}) do
        if b.dry_run ~= true then fu_clear(t.id) end
        local row = TS().get(t.id)
        if row then bog.events.emit("thread:updated", { thread = T().public(row) }) end
      end
    end, "gc")
    return ok({ accepted = true, op = op_view(o) }, 202)
  end, "clean up landed threads and old job worktrees: {older_than_days?=7, dry_run?, gh?, fetch?, "
    .. "discard?, orphans?} -> 202 {op}; GET /threads/gc/<op> for the report")

  -- auto cleanup on landing (BMUX-258): read or switch it
  R("GET", "/threads/auto_cleanup", function()
    return ok({ api = M.API, on = M.auto_cleanup_on(), interval_s = M.auto_interval(),
      env = os.getenv("BOGGART_THREADS_AUTO_CLEANUP") ~= nil or nil, last = op_view(M.last_auto) })
  end, "whether landed threads are cleaned up automatically, and the last pass")
  R("POST", "/threads/auto_cleanup", function(req)
    local b = body_table(req)
    if not b or type(b.on) ~= "boolean" then return err(400, "bad_request", "body must be {on: true|false}") end
    M.set_auto_cleanup(b.on)
    return ok({ api = M.API, on = M.auto_cleanup_on(), interval_s = M.auto_interval(),
      env = os.getenv("BOGGART_THREADS_AUTO_CLEANUP") ~= nil or nil })
  end, "switch the auto cleanup of landed threads: {on} (stored as config.threads.auto_cleanup; "
    .. "BOGGART_THREADS_AUTO_CLEANUP overrides it)")

  R("GET", "/threads/gc/([%w_]+)", function(req, oid)
    local o = gc_ops[oid]
    if not o then return err(404, "not_found", "no gc operation " .. oid) end
    return ok({ api = M.API, op = op_view(o) })
  end, "a gc operation's state and report")

  R("GET", "/threads", function(req)
    local q = query(req)
    local v = q.view or "active"
    if v ~= "active" and v ~= "all" and v ~= "archived" and v ~= "settled" and v ~= "removed" then
      return err(400, "bad_request", "view must be active, all, archived, settled or removed")
    end
    local filter = { repo = q.repo }
    -- child threads (BMUX-206) are listed under their parent: ?parent=<id>
    -- lists one thread's children, ?children=1 lists them with the rest
    local parent = q.parent ~= "" and q.parent or nil
    if parent then filter.parent_thread = parent end
    local with_kids = parent ~= nil or q.children == "1" or q.children == "true"
    -- a fan-out's threads (BMUX-207), whatever their state but removed
    local fanout = q.fanout ~= "" and q.fanout or nil
    if v == "removed" then filter.state = v end
    if q.state and q.state ~= "" then filter.state = q.state end
    local okl, rows = pcall(TS().list, filter)
    if not okl then return err(400, "bad_request", tostring(rows)) end
    -- search (BMUX-210): title, branch, linked PR number and message text
    local hits
    if q.q and q.q:find("%S") then
      local why
      hits, why = require("threadsearch").ids(rows, q.q)
      if not hits then return err(400, "bad_request", why) end
    end
    local limit = math.tointeger(tonumber(q.limit)) or 200
    local out = {}
    for i = #rows, 1, -1 do
      local r = rows[i]
      local meta = type(r.meta) == "table" and r.meta or {}
      local keep
      if hits and not hits[r.id] then keep = false
      elseif fanout then keep = meta.fanout == fanout and r.state ~= "removed"
      elseif not with_kids and K().is_child(r) then keep = false
      -- a stored goal is listed by GET /goals, with its workers under it
      elseif not with_kids and type(meta.goal) == "table" then keep = false
      elseif filter.state then keep = true
      elseif v == "archived" then keep = r.state == "archived" or r.state == "landed" or r.state == "moved"
      elseif v == "all" then keep = r.state ~= "removed"
      elseif v == "settled" then keep = meta.settled == true and r.state ~= "removed"
      else keep = r.state ~= "removed" and r.state ~= "archived" and r.state ~= "landed" and r.state ~= "moved"
        and meta.settled ~= true end
      if keep then out[#out + 1] = view(r) end
      if #out >= limit then break end
    end
    -- pinned first, then newest activity
    table.sort(out, function(a, b)
      if a.pinned ~= b.pinned then return a.pinned end
      if a.last_activity ~= b.last_activity then return a.last_activity > b.last_activity end
      return a.id > b.id
    end)
    for _, t in ipairs(out) do
      if t.dirty == json.null or t.diff == json.null then refresh_dirty(t.id) end
    end
    return ok({ api = M.API, threads = arr(out) })
  end, "list threads: ?view=active|all|archived|settled|removed&repo=&state=&limit=&q=&fanout= (q searches title, "
    .. "branch, linked PR number and message text; \"a phrase\" matches exactly, every term must match; "
    .. "fanout lists one multi-model fan-out's threads with their diff stats)")

  -- what happens once a thread exists, for every way of opening one: its
  -- view, thread:created, the bootstrap, and the first prompt
  local function opened(row, warning, b)
    local full = TS().get(row.id)
    -- a fresh worktree is its base: nothing changed yet (the refresh below
    -- confirms it off the loop); a PR thread's diff is the PR's, counted there
    -- (a thread in another's worktree, BMUX-208, starts with that checkout's
    -- state: the refresh counts it)
    if not (type(full.meta) == "table" and (full.meta.pr_source or full.meta.worktree_of)) then
      dirty[row.id] = { dirty = false, files = 0, at = os.time() }
      diffsum[row.id] = { files = 0, added = 0, removed = 0, base_sha = full.base_sha or full.base,
        merge_base = full.base_sha, at = os.time() }
    end
    bog.events.emit("thread:created", { thread_id = row.id, thread = view(full) })
    refresh_dirty(row.id)
    local meta = type(full.meta) == "table" and full.meta or {}
    -- the first prompt: the prompt given, after the seed of an issue or ticket
    -- thread when there is one; the seed alone runs with {run: true}
    local text = b.prompt
    local seed = type(meta.seed_prompt) == "string" and meta.seed_prompt or nil
    if seed and ((type(text) == "string" and text:find("%S")) or b.run == true) then
      text = seed .. ((type(text) == "string" and text:find("%S")) and ("\n\n" .. text) or "")
    end
    local res = { api = M.API, thread = view(full), warning = warning, seed = seed }
    -- bootstrap (BMUX-152): the setup runs as the thread's first op; an
    -- untrusted setup command is only run with {setup: true}
    local boot = meta.bootstrap
    local has_text = type(text) == "string" and text:find("%S") ~= nil
    if type(boot) == "table" and boot.pending then
      local st, body = start_op(full, "setup", function(on_done)
        return require("threadlife").run_bootstrap(full.id, { confirmed = b.setup == true,
          trust = b.trust_setup == true, on_done = function(r, c, w)
            on_done(r, c, w)
            -- the first prompt waits for the bootstrap, then runs (unless setup failed)
            if has_text and r then
              local cur = TS().get(full.id)
              if cur then M.prompt_thread(cur, text, { approvals = b.approvals, decorate = b.decorate }) end
            end
          end })
      end)
      local okj, decoded = pcall(json.decode, body)
      if st == 202 and okj then
        res.setup = decoded.op
        if has_text then res.turn_deferred = true; has_text = false end
      end
    end
    if has_text then
      local st, body = M.prompt_thread(full, text, { approvals = b.approvals, decorate = b.decorate })
      local okj, decoded = pcall(json.decode, body)
      if st == 202 and okj then res.turn = decoded.turn
      else res.turn_error = okj and decoded or { error = body } end
      res.thread = view(TS().get(row.id))
    end
    return res
  end
  M._opened = opened

  -- attach (BTEAM-59): a thread in a directory the client owns, with no
  -- worktree of its own; registered before /threads/<id>
  R("POST", "/threads/attach", function(req)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    for _, k in ipairs({ "cwd", "title", "model", "source" }) do
      if b[k] ~= nil and type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    if b.source ~= nil and not b.source:match("^[%w_.-]+$") then
      return err(400, "bad_request", "`source` must be a short word")
    end
    local row, code, why = T().attach({ cwd = b.cwd, title = b.title, model = b.model,
      source = b.source and b.source:sub(1, 40) or nil })
    if not row then return op_err(code, why) end
    local full = TS().get(row.id)
    bog.events.emit("thread:created", { thread_id = row.id, thread = view(full) })
    refresh_dirty(row.id)
    return ok({ api = M.API, thread = view(full) }, 201)
  end, "attach a thread to a directory: {cwd, title?, model?, source?} -> 201 {thread}; unmanaged "
    .. "(no worktree or branch of its own), its turns' workspace is cwd")

  -- the principal a token is bound to: a thread opened with it is that one's,
  -- not the serve's own person's
  local function opener(req)
    return req.token_id and require("principals").resolve("token", req.token_id) or nil
  end
  R("POST", "/threads", function(req)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if b.sandbox ~= nil then
      local oks, swhy = TM().valid_sandbox(b.sandbox)
      if not oks then return err(400, "bad_request", swhy) end
    end
    -- a new thread in an existing thread's worktree (BMUX-208): its repo,
    -- branch and base are the other thread's
    if b.reuse_worktree_of ~= nil then
      if type(b.reuse_worktree_of) ~= "string" then
        return err(400, "bad_request", "`reuse_worktree_of` must be a thread id")
      end
      for _, k in ipairs({ "base", "branch", "pr", "issue", "task_key", "repos" }) do
        if b[k] ~= nil then
          return err(400, "bad_request", "`" .. k .. "` does not go with `reuse_worktree_of`: the thread works on "
            .. "the other thread's branch and base")
        end
      end
      for _, k in ipairs({ "title", "task", "model", "provider", "prompt", "mode" }) do
        if b[k] ~= nil and type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
      end
      if b.mode ~= nil and not require("perm").valid_mode(b.mode, true) then
        return err(400, "bad_request", "unknown mode " .. b.mode .. " (auto, edits, smart, manual, chat or plan)")
      end
      local src = TS().get(b.reuse_worktree_of)
      if not src then return err(404, "not_found", "no thread " .. b.reuse_worktree_of) end
      -- a turn queued or running in it (the serve's own view, which knows
      -- about a queued turn before the row says running)
      if active[src.id] then
        return err(409, "turn_active", "a turn is " .. tostring(active[src.id].state)
          .. " in thread " .. src.id .. "; its worktree is in use")
      end
      local by = opener(req)
      return offloop(req, "open", function()
        local row, code, why = T().open({ reuse_worktree_of = src.id, title = b.title or (b.task and b.task:sub(1, 80)),
          model = b.model, provider = b.provider, perm_mode = b.mode, sandbox = b.sandbox, principal = by })
        if not row then return op_err(code, why) end
        return ok(opened(row, nil, b), 201)
      end)
    end
    local repo = b.repo
    if repo == nil and b.project ~= nil then
      if type(b.project) ~= "string" then return err(400, "bad_request", "`project` must be a name") end
      local p = require("project").get(b.project)
      if not p then return err(404, "not_found", "no project " .. b.project) end
      repo = type(p.roots) == "table" and p.roots[1]
      if not repo then return err(400, "bad_request", "project " .. b.project .. " has no roots") end
    end
    if type(repo) ~= "string" or repo == "" then return err(400, "bad_request", "`repo` (a path) or `project` required") end
    if repo:sub(1, 1) ~= "/" then return err(400, "bad_request", "`repo` must be an absolute path") end
    for _, k in ipairs({ "title", "task", "base", "branch", "model", "provider", "prompt", "mode", "task_key", "remote" }) do
      if b[k] ~= nil and type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    for _, k in ipairs({ "pr", "issue" }) do
      if b[k] ~= nil and not (type(b[k]) == "number" and math.tointeger(b[k]) and b[k] > 0) then
        return err(400, "bad_request", "`" .. k .. "` must be a positive number")
      end
    end
    if b.mode ~= nil and not require("perm").valid_mode(b.mode, true) then
      return err(400, "bad_request", "unknown mode " .. b.mode .. " (auto, edits, smart, manual, chat or plan)")
    end
    local nsrc = (b.pr ~= nil and 1 or 0) + (b.issue ~= nil and 1 or 0) + (b.task_key ~= nil and 1 or 0)
    if nsrc > 1 then return err(400, "bad_request", "a thread starts from one of `pr`, `issue` or `task_key`") end
    if b.pr ~= nil and (b.base ~= nil or b.branch ~= nil) then
      return err(400, "bad_request", "a pull request thread takes the PR's head and base; drop `base` and `branch`")
    end
    local title = b.title or (b.task and b.task:sub(1, 80)) or nil
    -- more repositories for one thread (BMUX-221): a list of absolute paths
    -- (or {repo, base?}), or "project": every other git root of `project`
    local repos = b.repos
    if repos == "project" then
      if type(b.project) ~= "string" then return err(400, "bad_request", "`repos: \"project\"` needs `project`") end
    elseif repos ~= nil then
      if type(repos) ~= "table" then return err(400, "bad_request", "`repos` must be a list of paths or \"project\"") end
      if #repos > 16 then return err(400, "bad_request", "at most 16 more repositories") end
      for i, e in ipairs(repos) do
        local pth = type(e) == "table" and (e.repo or e.path) or e
        if type(pth) ~= "string" or pth:sub(1, 1) ~= "/" then
          return err(400, "bad_request", "repos[" .. i .. "] must be an absolute path")
        end
        if type(e) == "table" and e.base ~= nil and type(e.base) ~= "string" then
          return err(400, "bad_request", "repos[" .. i .. "].base must be a string")
        end
      end
      if #repos == 0 then repos = nil end
    end
    local spec = { repo = repo, title = title, base = b.base, branch = b.branch, model = b.model, provider = b.provider,
      repos = repos, project = b.project, principal = opener(req),
      perm_mode = b.mode, sandbox = b.sandbox, pr = b.pr and math.tointeger(b.pr), issue = b.issue and math.tointeger(b.issue),
      task_key = b.task_key, remote = b.remote, cow = b.cow, sparse = b.sparse, submodules = b.submodules }
    local okm, mwhy = require("ship").check_worktree_modes(spec)
    if not okm then return err(400, "bad_request", mwhy) end
    -- multi-model fan-out (BMUX-207): one thread and worktree per model, each
    -- running the same prompt, grouped under one fanout id
    if b.models ~= nil then
      local models, seen = b.models, {}
      if type(models) ~= "table" or #models < 2 or #models > 8 then
        return err(400, "bad_request", "`models` must be a list of 2 to 8 model names")
      end
      for i, m in ipairs(models) do
        if type(m) ~= "string" or not m:find("%S") or #m > 256 then
          return err(400, "bad_request", "models[" .. i .. "] must be a model name")
        end
        if seen[m] then return err(400, "bad_request", "models lists " .. m .. " twice") end
        seen[m] = true
      end
      -- one branch name or one PR head cannot be checked out in two worktrees
      for _, k in ipairs({ "model", "branch", "pr", "issue" }) do
        if b[k] ~= nil then return err(400, "bad_request", "`models` fans out; drop `" .. k .. "`") end
      end
      local fanout = "fo_" .. serve.token(8)
      return offloop(req, "open", function()
        local opened_rows = {}
        for _, m in ipairs(models) do
          local one = {}
          for k, v in pairs(spec) do one[k] = v end
          one.model, one.fanout = m, fanout
          one.title = (title or "fanout") .. " [" .. m .. "]"
          local row, code, why = T().open(one)
          if not row then
            -- all or none: a half-opened fan-out leaves nothing to compare
            for _, r in ipairs(opened_rows) do pcall(TS().discard, r.id) end
            return op_err(code, why)
          end
          opened_rows[#opened_rows + 1] = row
        end
        local out = {}
        for _, row in ipairs(opened_rows) do
          local res = opened(row, nil, b)
          out[#out + 1] = { thread = res.thread, turn = res.turn, turn_error = res.turn_error, setup = res.setup }
        end
        return ok({ api = M.API, fanout = fanout, threads = out }, 201)
      end)
    end
    if spec.pr or spec.issue then
      -- gh and git fetch are network calls: never on this stack. The open
      -- runs in an actor; the reply is an op, GET /threads/open/<op> its state,
      -- and its result the body a direct open answers with (thread, seed...).
      local key = TS().canon(repo) .. "\0" .. (spec.pr and ("pr:" .. spec.pr) or ("issue:" .. spec.issue))
      if opening[key] then
        return err(409, "busy", "that thread is already being opened", { op = op_view(opening[key]) })
      end
      op_seq = op_seq + 1
      local o = { id = "op_" .. op_seq, kind = "open", state = "running", started_at = os.time() }
      open_ops[o.id], opening[key] = o, o
      open_order[#open_order + 1] = o.id
      while #open_order > 50 do open_ops[table.remove(open_order, 1)] = nil end
      require("threadlife").async(function()
        return T().open(spec)
      end, function(row, c, w)
        opening[key] = nil
        o.ended_at = os.time()
        if row then
          o.thread_id = row.id
          local okr, res = pcall(opened, row, c, b)
          if okr then o.state, o.result = "done", res
          else o.state, o.code, o.error = "failed", "internal", tostring(res) end
        else
          o.state, o.code, o.error = "failed", c or "internal", tostring(w or c)
        end
      end, "open")
      return ok({ accepted = true, op = op_view(o) }, 202)
    end
    -- worktree add, the checkpoint and the bootstrap copy are git: off the
    -- loop, the same 201 (BMUX-237)
    return offloop(req, "open", function()
      local row, code, why = T().open(spec)
      if not row then return op_err(code, why) end
      return ok(opened(row, code, b), 201)
    end)
  end, "open a thread: {repo|project, title|task, base?, branch?, model?, provider?, mode?, prompt?, run?, setup?, trust_setup?, "
    .. "cow?, sparse?, submodules?} "
    .. "or {reuse_worktree_of: <id>, title?, model?, mode?, prompt?}: a new thread in that thread's worktree and branch "
    .. "(409 while a turn runs there) "
    .. "-> 201, a managed worktree on a new branch; a repo bootstrap runs as its first op (`setup` in the reply). "
    .. "{models: [a, b, ...]} fans out: one thread and worktree per model, each running the prompt, "
    .. "-> 201 {fanout, threads}; GET /threads?fanout=<id> lists them. "
    .. "{task_key} starts from a tracker ticket (branch <key>-<slug>, `seed` the first prompt; it runs with "
    .. "prompt or run). {pr: N} works on an open pull request's head branch, {issue: N} on a GitHub issue: "
    .. "both answer 202 {op}, GET /threads/open/<op> for the result. "
    .. "cow: true clones the source checkout copy-on-write (APFS), else a normal checkout; sparse: [dirs] a cone "
    .. "sparse checkout; submodules: true initializes submodules. meta.checkout says which happened")

  R("GET", "/threads/open/([%w_]+)", function(req, oid)
    local o = open_ops[oid]
    if not o or (o.kind ~= "open" and o.kind ~= "fork" and o.kind ~= "import") then
      return err(404, "not_found", "no open operation " .. oid)
    end
    return ok({ api = M.API, op = op_view(o) })
  end, "a POST /threads {pr|issue} or POST /threads/:id/fork operation: its state, and on success the thread it opened")

  -- ---- integrate (BSWARM-22): thread branches merged in a scratch worktree ----
  R("POST", "/integrate", function(req)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local repo = b.repo
    if type(repo) ~= "string" or repo:sub(1, 1) ~= "/" then return err(400, "bad_request", "`repo` must be an absolute path") end
    if type(b.base) ~= "string" then return err(400, "bad_request", "`base` must be a branch name") end
    local branches = {}
    if b.threads ~= nil then
      -- threads by id: their branches
      if type(b.threads) ~= "table" then return err(400, "bad_request", "`threads` must be a list of thread ids") end
      for _, id in ipairs(b.threads) do
        local row = type(id) == "string" and valid_id(id) and TS().get(id)
        if not row then return err(404, "not_found", "no thread " .. tostring(id)) end
        if type(row.branch) ~= "string" or row.branch == "" then
          return err(400, "bad_request", "thread " .. id .. " has no branch to integrate")
        end
        branches[#branches + 1] = row.branch
      end
    end
    if b.branches ~= nil then
      if type(b.branches) ~= "table" then return err(400, "bad_request", "`branches` must be a list of names") end
      for _, n in ipairs(b.branches) do
        if type(n) ~= "string" then return err(400, "bad_request", "`branches` must be a list of names") end
        branches[#branches + 1] = n
      end
    end
    if b.strategy ~= nil and type(b.strategy) ~= "string" then return err(400, "bad_request", "`strategy` must be merge") end
    local I = require("integrate")
    local spec = { repo = repo, base = b.base, branches = branches, strategy = b.strategy,
      approve = b.approve == true, confirmed = b.confirm == true, keep = b.keep == true and not b.approve }
    if spec.approve then
      -- refused before any git runs when perm says no (428 asks for confirm)
      local okg, gcode, gwhy = T().gate(I.apply_commands(spec), spec.confirmed)
      if not okg then return op_err(gcode, gwhy) end
    end
    if integrating then return err(409, "busy", "an integrate is already running", { op = op_view(integrating) }) end
    op_seq = op_seq + 1
    local o = { id = "op_" .. op_seq, kind = spec.approve and "integrate_apply" or "integrate", state = "running",
      started_at = os.time() }
    open_ops[o.id], integrating = o, o
    open_order[#open_order + 1] = o.id
    while #open_order > 50 do open_ops[table.remove(open_order, 1)] = nil end
    require("threadlife").async(function()
      local r, c, w, partial = (spec.approve and I.apply or I.plan)(spec)
      if not r then
        o.partial = partial
        return nil, c, w
      end
      return r
    end, function(res, c, w)
      if integrating == o then integrating = nil end
      o.ended_at = os.time()
      if res then o.state, o.result = "done", res
      else o.state, o.code, o.error, o.result = "failed", c or "internal", tostring(w or c), o.partial end
      bog.events.emit("integrate:done", { op = op_view(o) })
    end, "integrate")
    return ok({ accepted = true, op = op_view(o) }, 202)
  end, "merge branches (or threads' branches) onto a base in a scratch worktree: {repo, base, branches?, threads?, "
    .. "strategy?=merge, keep?, approve?, confirm?} -> 202 {op}; GET /integrate/<op> for the report (per branch: "
    .. "merged|up_to_date|conflict with paths|missing). approve moves the base only when every branch merged clean "
    .. "(ff-only where it is checked out and clean, else update-ref with the old sha)")

  R("GET", "/integrate/([%w_]+)", function(req, oid)
    local o = open_ops[oid]
    if not o or (o.kind ~= "integrate" and o.kind ~= "integrate_apply") then
      return err(404, "not_found", "no integrate operation " .. oid)
    end
    return ok({ api = M.API, op = op_view(o) })
  end, "an integrate operation: its state and report")

  -- Where the /tracker routes read: the native store, or, with the `mcp`
  -- backend, the MCP server the `tracker` tool talks to (lua/tracker_source.lua
  -- builds the same shapes from its tables). A client of the serve then sees the
  -- tickets the agent works on, not an empty local store.
  -- -> Tk, reader | nil, status, code, why
  local function tracker_reader()
    local okt, Tk = pcall(require, "tracker_core")
    if not okt or type(Tk) ~= "table" then return nil, 503, "unavailable", "the tracker is not available" end
    if Tk.backend() == "mcp" then return Tk, require("tracker_source") end
    local okd, why = Tk.ensure_schema()
    if not okd then return nil, 503, "unavailable", "the tracker store is not open: " .. tostring(why) end
    return Tk, Tk
  end

  -- the tracker's tickets for a ticket picker (BMUX-166, read-only)
  R("GET", "/tracker/tasks", function(req)
    local q = query(req)
    local Tk, rd, rcode, rwhy = tracker_reader()
    if not Tk then return err(rd, rcode, rwhy) end
    local status = q.status
    if status ~= nil and status ~= "" and not Tk.STATUSES[status] then
      return err(400, "bad_request", "unknown status " .. tostring(status))
    end
    local okq, rows, qwhy = pcall(rd.query_tasks, { project = q.project, status = status, kind = q.kind, tag = q.tag,
      title_pattern = q.q, limit = q.limit, offset = q.offset })
    if not okq then return err(400, "bad_request", tostring(rows)) end
    -- only the remote reader returns nil: its server did not answer
    if not rows then return err(503, "unavailable", "tracker: " .. tostring(qwhy)) end
    local out = {}
    for _, t in ipairs(rows) do
      if q.open ~= "1" or not Tk.CLOSED[t.status] then
        out[#out + 1] = { key = t.key, project = t.project, kind = t.kind, status = t.status,
          priority = math.tointeger(t.priority), title = t.title, parent = t.parent }
      end
    end
    return ok({ api = M.API, backend = Tk.backend_label(), tasks = arr(out) })
  end, "tracker tickets, read-only: ?project=&status=&kind=&tag=&q=<title text>&open=1&limit=&offset=")

  -- the tracker's projects and one ticket in full (BMUX-166, read-only), from
  -- the same reader GET /tracker/tasks uses
  R("GET", "/tracker/projects", function()
    local Tk, rd, rcode, rwhy = tracker_reader()
    if not Tk then return err(rd, rcode, rwhy) end
    local rows, why = rd.projects()
    if not rows then return err(503, "unavailable", "tracker: " .. tostring(why)) end
    return ok({ api = M.API, backend = Tk.backend_label(), projects = arr(rows) })
  end, "tracker projects, read-only: key, name, policy, next key, ticket counts by status")

  R("GET", "/tracker/tasks/([^/]+)", function(req, key)
    if #key > 64 or not key:match("^[%w]+%-%d+$") then return err(400, "bad_request", "a ticket key is PROJECT-N") end
    local Tk, rd, rcode, rwhy = tracker_reader()
    if not Tk then return err(rd, rcode, rwhy) end
    local t, why, wcode = rd.task_detail(key)
    if not t then
      -- the native store only fails on a missing ticket; the remote also when its server does not answer
      if rd == Tk or wcode == "not_found" then return err(404, "not_found", tostring(why)) end
      return err(503, "unavailable", "tracker: " .. tostring(why))
    end
    for _, k in ipairs({ "criteria", "children", "depends_on", "tags", "commits" }) do t[k] = arr(t[k]) end
    t.parent = t.parent or json.null
    t.issue = t.issue or json.null
    return ok({ api = M.API, backend = Tk.backend_label(), task = t })
  end, "one tracker ticket, read-only: description, criteria (text, test, last result), children, deps, tags, commits, issue")

  R("GET", "/threads/([^/]+)", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    refresh_dirty(row.id)
    local th = view(row)
    th.recent_turns = arr((function()
      local out = {}
      for _, t in ipairs(finished[row.id] or {}) do out[#out + 1] = turn_view(t) end
      return out
    end)())
    -- the first prompt an issue or ticket thread was seeded with (BMUX-202/167)
    local meta = type(row.meta) == "table" and row.meta or {}
    th.seed = type(meta.seed_prompt) == "string" and meta.seed_prompt or json.null
    return ok({ api = M.API, thread = th })
  end, "one thread (with `seed`, the first prompt of an issue or ticket thread)")

  -- a terminal per thread (BMUX-203): a server terminal whose shell starts in
  -- the thread's worktree (lua/threadterm.lua); attach to it by id as to any
  -- server terminal (/terminals/:id/...)
  R("POST", "/threads/([^/]+)/terminals", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    for k in pairs(b) do
      if k ~= "cols" and k ~= "rows" then return err(400, "bad_request", "unsupported field `" .. tostring(k) .. "`") end
    end
    local st, code, why = TT().open(row, b)
    if not st then return op_err(code, why) end
    return ok({ api = M.API, thread_id = row.id, terminal = st }, 201)
  end, "open a server terminal in the thread's worktree: {cols?, rows?}")

  -- project commands (BMUX-53, lua/threadcmds.lua): repository content, run
  -- only through the trust gate and perm, in a terminal in the worktree
  R("GET", "/threads/([^/]+)/commands", function(_, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local l = require("threadcmds").list(row)
    return ok({ api = M.API, thread_id = row.id, commands = arr(l.commands), problems = arr(l.problems) })
  end, "the repository's project commands (.boggart/project.json commands): [{name, run, trusted}]")

  R("POST", "/threads/([^/]+)/commands/run", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    for k in pairs(b) do
      if k ~= "name" and k ~= "trust" and k ~= "run" and k ~= "confirm" and k ~= "cols" and k ~= "rows" then
        return err(400, "bad_request", "unsupported field `" .. tostring(k):sub(1, 40) .. "`")
      end
    end
    if type(b.name) ~= "string" then return err(400, "bad_request", "`name` required") end
    if (b.trust ~= nil and type(b.trust) ~= "boolean") or (b.confirm ~= nil and type(b.confirm) ~= "boolean") then
      return err(400, "bad_request", "`trust` and `confirm` are booleans")
    end
    if b.run ~= nil and type(b.run) ~= "string" then return err(400, "bad_request", "`run` is the command text shown") end
    local res, code, why, extra = require("threadcmds").run(row, b.name, b)
    if not res then return err(STATUS[code] or 500, code or "internal", tostring(why or code), extra) end
    return ok({ api = M.API, thread_id = row.id, terminal = res.terminal, command = res.command }, 201)
  end, "run a project command in a terminal in the worktree: {name, trust?, run?, confirm?, cols?, rows?}; "
    .. "409 untrusted until a person trusts its exact text (trust: true with run, the text they were shown; "
    .. "409 changed when it reads differently now), 428 when perm asks (confirm: true), "
    .. "403 when perm denies or the thread is in chat or plan mode")

  R("GET", "/threads/([^/]+)/terminals", function(_, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    return ok({ api = M.API, thread_id = row.id, terminals = arr(TT().list(row.id)) })
  end, "the thread's server terminals")

  R("PATCH", "/threads/([^/]+)", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local known = { title = "string", pinned = "boolean", settled = "boolean", archived = "boolean", mode = "string" }
    for k, v in pairs(b) do
      if not known[k] then return err(400, "bad_request", "unsupported field `" .. tostring(k) .. "`") end
      if type(v) ~= known[k] then return err(400, "bad_request", "`" .. k .. "` must be a " .. known[k]) end
    end
    if b.title and (not b.title:find("%S") or #b.title > 200) then
      return err(400, "bad_request", "`title` must be 1..200 characters")
    end
    if row.state == "removed" then return err(409, "conflict", "thread " .. row.id .. " is removed") end
    if row.state == "moved" and b.archived ~= nil then
      return err(409, "moved", "thread " .. row.id .. " was moved to another serve; it stays moved")
    end
    if b.mode ~= nil then
      local okm, mcode, mwhy = TM().set(row.id, b.mode)
      if not okm then return op_err(mcode, mwhy) end
      row = okm
    end
    local fields = {}
    local meta = type(row.meta) == "table" and row.meta or {}
    if b.title then fields.title = b.title end
    if b.pinned ~= nil then meta.pinned = b.pinned or nil; fields.meta = meta end
    if b.settled ~= nil then meta.settled = b.settled or nil; fields.meta = meta end
    local archived_change
    if b.archived == true and row.state ~= "archived" then
      if active[row.id] then return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread") end
      local cs, cb, ch = child_busy(row.id)
      if cs then return cs, cb, ch end
      if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
      if T().current() == row.id then
        local u, c, w = T().unbind()
        if not u then return op_err(c, w) end
      end
      fields.state, archived_change = "archived", "thread:archived"
      fu_clear(row.id)
    elseif b.archived == false and row.state == "archived" then
      fields.state, archived_change = "idle", "thread:unarchived"
    end
    -- unbind may have yielded (it saves the session): read meta again so a
    -- field written meanwhile is not overwritten, then apply this request's
    if fields.meta or archived_change then
      local fresh = TS().get(row.id)
      local m2 = fresh and type(fresh.meta) == "table" and fresh.meta or {}
      if b.pinned ~= nil then m2.pinned = b.pinned or nil end
      if b.settled ~= nil then m2.settled = b.settled or nil end
      if fields.meta then fields.meta = m2 end
    end
    local new, why = TS().set(row.id, fields)
    if not new then return err(500, "internal", tostring(why)) end
    -- archiving closes the thread's idle terminals; a busy one stays (BMUX-203)
    local terms = archived_change == "thread:archived" and TT().ended(row.id) or nil
    -- and its prompt attachments go: the transcript keeps their text (BMUX-219)
    local purged = archived_change == "thread:archived" and require("threadattach").purge(row.id) or nil
    if archived_change then bog.events.emit(archived_change, { thread_id = row.id }) end
    bog.events.emit("thread:updated", { thread = T().public(new) })
    return ok({ api = M.API, thread = view(new), attachments_removed = purged,
      terminals_closed = terms and arr(terms.closed) or nil, terminals_kept = terms and arr(terms.kept) or nil })
  end, "rename, pin, settle, archive/unarchive, set the mode: {title?, pinned?, settled?, archived?, mode?}")

  R("DELETE", "/threads/([^/]+)", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local q = query(req)
    local discard = q.discard == "1" or q.discard == "true"
    if row.state == "removed" then
      -- a removed thread may still hold pre-revert refs; ?discard=1 drops
      -- them. The final checkpoint stays (gc collapses it into the archive ref)
      if discard and row.managed and row.repo then pcall(T().drop_refs, row.repo, row.id, { keep_final = true }) end
      return ok({ api = M.API, thread = view(row) })
    end
    if active[row.id] then return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread") end
    local cs, cb, ch = child_busy(row.id)
    if cs then return cs, cb, ch end
    if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
    local function flag(v) return v == "1" or v == "true" end
    local opts = { discard = discard, force = flag(q.force), delete_branch = flag(q.delete_branch),
      pid = require("uv").os_getpid() }
    -- the checks and the removal are git: off the loop, holding the thread
    -- (a prompt or another op meanwhile is 409 busy), same answers (BMUX-237)
    local release = claim(row.id, "remove")
    if not release then return err(409, "busy", "thread " .. row.id .. " is busy") end
    return offloop(req, "remove", function()
      local okr, a1, a2, a3 = pcall(function()
        -- the refusals first (a dry run deletes nothing), so a refused DELETE
        -- leaves the thread bound as it was
        local probe, pcode, pwhy = TS().remove(row.id, { discard = opts.discard, force = opts.force,
          delete_branch = opts.delete_branch, pid = opts.pid, dry_run = true })
        local new, code, why = probe, pcode, pwhy
        if probe then
          if T().current() == row.id then
            local u, c, w = T().unbind()
            if not u then return op_err(c, w) end
          end
          new, code, why = TS().remove(row.id, opts)
        end
        if not new then
          local status = ({ dirty = 409, unpushed = 409, in_use = 409, busy = 409, outside = 403, not_found = 404 })[code] or 500
          return err(status, code == "outside" and "forbidden" or code, tostring(why), code == "outside" and { reason = "outside" } or nil)
        end
        local report = type(code) == "table" and code or {}
        -- the turn-N refs go with the worktree; the pre-revert-K refs (what a
        -- revert dropped) stay unless ?discard=1; the final checkpoint (BMUX-139)
        -- always stays; the branch stays unless ?delete_branch=1
        if row.managed and row.repo then
          pcall(T().drop_refs, row.repo, row.id, { keep_pre_revert = not discard, keep_final = true })
          for _, e in ipairs(TS().repos(row)) do
            if not e.primary and e.repo then
              pcall(T().drop_refs, e.repo, row.id, { keep_pre_revert = not discard, keep_final = true })
            end
          end
        end
        dirty[row.id], diffsum[row.id] = nil, nil
        fu_clear(row.id)
        local purged = require("threadattach").purge(row.id)
        bog.events.emit("thread:removed", { thread_id = row.id,
          branch_kept = (not report.branch_deleted) and row.branch or nil,
          branch_deleted = report.branch_deleted and row.branch or nil, checkpoint = report.checkpoint })
        bog.events.emit("thread:updated", { thread = T().public(new) })
        return ok({ api = M.API, thread = view(new), checkpoint = report.checkpoint or json.null,
          branch_deleted = report.branch_deleted == true, repos = report.repos, attachments_removed = purged })
      end)
      if not okr then release("internal", a1)
      elseif a1 == 200 then release()
      else
        local okd, d = pcall(json.decode, a2)
        d = okd and type(d) == "table" and d or {}
        release(d.code or "internal", d.error)
      end
      if not okr then error(a1, 0) end
      return a1, a2, a3
    end)
  end, "remove a thread's worktree after a final checkpoint (refs/boggart/<id>/final, always kept); the branch is "
    .. "kept unless ?delete_branch=1, the pre-revert refs unless ?discard=1. 409 dirty unless ?discard=1, 409 "
    .. "unpushed unless ?force=1, 409 in_use while another process drives it, 403 when the worktree is outside "
    .. "$BOGGART_HOME/worktrees")

  R("POST", "/threads/([^/]+)/prompt", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local text = b.text or b.prompt
    if b.seed == true then
      -- the thread's seed (an issue or ticket), with any text after it
      local meta = type(row.meta) == "table" and row.meta or {}
      if type(meta.seed_prompt) ~= "string" then return err(404, "not_found", "the thread has no seed prompt") end
      if text ~= nil and type(text) ~= "string" then return err(400, "bad_request", "`text` must be a string") end
      text = meta.seed_prompt .. ((text and text:find("%S")) and ("\n\n" .. text) or "")
    end
    local delivery = b.delivery
    if delivery ~= nil and delivery ~= "queue" and delivery ~= "steer" then
      return err(400, "bad_request", "`delivery` must be queue or steer")
    end
    -- @thread:<id> references name threads this serve holds (BMUX-220);
    -- refused here, before anything is stored or queued
    if type(text) == "string" then
      local okr, rcode, rwhy = require("threadrefs").check(text, row.id)
      if not okr then return err(rcode == "not_found" and 404 or 400, rcode, rwhy) end
    end
    local function send(stored)
      if delivery and active[row.id] then
        -- a follow-up while a turn is active (BMUX-196)
        if type(text) ~= "string" or not text:find("%S") then
          return err(400, "bad_request", "a prompt needs a non-empty `text`")
        end
        if #text > M.TEXT_MAX then return err(413, "too_large", "prompt too large") end
        if K().is_child(row) then
          return err(409, "child_thread", "thread " .. row.id .. " is a child; its parent's turn drives it")
        end
        local approvals = b.approvals or "park"
        if approvals ~= "park" and approvals ~= "headless" then
          return err(400, "bad_request", "`approvals` must be park or headless")
        end
        if delivery == "steer" then
          local okS = steer(row, text)
          if okS then
            return ok({ accepted = true, delivery = "steer", thread_id = row.id, turn = turn_view(active[row.id]) }, 202)
          end
          -- the turn is still queued: nothing to steer yet, so it waits its turn
        end
        local it = fu_push(row.id, text, approvals)
        if not it then return err(429, "queue_full", "thread " .. row.id .. " already holds " .. M.QUEUE_MAX .. " follow-ups") end
        return ok({ accepted = true, delivery = "queue", thread_id = row.id, item = fu_view(it),
          queue = arr(fu_list(row.id)) }, 202)
      end
      local st2, body2, h2 = M.prompt_thread(row, text, { approvals = b.approvals })
      if stored and st2 == 202 and type(body2) == "string" then
        local okd, dec = pcall(json.decode, body2)
        if okd and type(dec) == "table" then
          dec.attachments = require("threadattach").views(stored)
          body2 = json.encode(dec)
        end
      end
      return st2, body2, h2
    end
    if b.attachments == nil then return send() end
    -- files on the prompt (BMUX-219): stored under the thread, named to the model
    if type(text) ~= "string" then return err(400, "bad_request", "a prompt needs a non-empty `text`") end
    local A = require("threadattach")
    local items, st, code, why = A.check(b.attachments)
    if not items then return err(st, code, why) end
    if #items == 0 then return send() end
    if not text:find("%S") then text = "See the attached files." end
    -- up to 5 MB goes to disk, so the route waits for it off the loop (BMUX-300)
    return offloop(req, "prompt", function()
      local saved, swhy = A.store(row.id, items)
      if not saved then return err(500, "internal", swhy) end
      text = A.text(text, saved, M.TEXT_MAX - #text)
      -- the thread as it is now: other requests ran while the files were written
      local cur, n1, n2, n3 = load(raw)
      if not cur then A.remove(saved); return n1, n2, n3 end
      row = cur
      local s1, b1, h1 = send(saved)
      if s1 == 202 then
        record(row.id, "thread:attachments", { thread_id = row.id, attachments = A.views(saved) })
      else
        A.remove(saved)   -- a refused prompt keeps no files
      end
      return s1, b1, h1
    end)
  end, "run a turn in the thread's worktree: {text, approvals?=park|headless, seed?, delivery?=queue|steer, "
    .. "attachments?=[{name, content|content_base64}]} -> 202 "
    .. "{turn}; 409 while one is active unless delivery is given: queue holds it for the next turn, steer folds "
    .. "it into the running turn's next request (queued if the turn has not started); seed: true sends the "
    .. "thread's seed prompt (issue or ticket) with text after it")

  -- ---- follow-ups (BMUX-196) ----
  R("GET", "/threads/([^/]+)/queue", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    return ok({ api = M.API, thread_id = row.id, items = arr(fu_list(row.id)),
      turn = turn_view(active[row.id]) or json.null })
  end, "the follow-ups queued for the thread's next turns, oldest first")

  R("DELETE", "/threads/([^/]+)/queue/([%w_]+)", function(req, raw, qid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local it = fu_take(row.id, qid)
    if not it then return err(404, "not_found", "no queued follow-up " .. qid .. " in thread " .. row.id) end
    record(row.id, "thread:followup_removed", { thread_id = row.id, item = fu_view(it) })
    return ok({ api = M.API, removed = fu_view(it), items = arr(fu_list(row.id)) })
  end, "drop a queued follow-up")

  R("PATCH", "/threads/([^/]+)/queue/([%w_]+)", function(req, raw, qid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b or type(b.text) ~= "string" or not b.text:find("%S") then
      return err(400, "bad_request", "a follow-up needs a non-empty `text`")
    end
    if #b.text > M.TEXT_MAX then return err(413, "too_large", "prompt too large") end
    for _, it in ipairs(followups[row.id] or {}) do
      if it.id == qid then
        it.text = b.text
        fu_save(row.id)
        record(row.id, "thread:followup_edited", { thread_id = row.id, item = fu_view(it) })
        return ok({ api = M.API, item = fu_view(it) })
      end
    end
    return err(404, "not_found", "no queued follow-up " .. qid .. " in thread " .. row.id)
  end, "edit a queued follow-up's text: {text}")

  R("POST", "/threads/([^/]+)/queue/([%w_]+)/send%-now", function(req, raw, qid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local found
    for _, it in ipairs(followups[row.id] or {}) do if it.id == qid then found = it end end
    if not found then return err(404, "not_found", "no queued follow-up " .. qid .. " in thread " .. row.id) end
    if not active[row.id] then
      -- nothing running: it starts the next turn now
      fu_take(row.id, qid)
      local status, body, headers = M.prompt_thread(row, found.text, { approvals = found.approvals, source = "followup",
        from_queue = true, item = found.id })
      if status ~= 202 then
        followups[row.id] = followups[row.id] or {}
        table.insert(followups[row.id], 1, found)
        fu_save(row.id)
        return status, body, headers
      end
      record(row.id, "thread:followup_sent", { thread_id = row.id, item = fu_view(found) })
      return status, body, headers
    end
    local okS, code, why = steer(row, found.text)
    if not okS then return err(409, code, why) end
    fu_take(row.id, qid)
    record(row.id, "thread:followup_sent", { thread_id = row.id, item = fu_view(found), steered = true })
    return ok({ accepted = true, delivery = "steer", thread_id = row.id, item = fu_view(found),
      turn = turn_view(active[row.id]) }, 202)
  end, "send a queued follow-up now: steered into the running turn, or the next turn when none is active")

  -- ---- child threads (BMUX-206) ----
  R("GET", "/threads/([^/]+)/children", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local kids = K().children(row.id)
    local running = 0
    for _, c in ipairs(kids) do if c.live then running = running + 1 end end
    return ok({ api = M.API, thread_id = row.id, children = arr(kids), running = running })
  end, "the child threads a turn of this thread spawned, with their state (running, done, idle, interrupted), "
    .. "outcome, branch and diff stat")

  -- ---- goals (BSWARM-13/15): a stored goal, its workers, what they wait on
  -- and their review evidence; /goals/locate/<thread> goes back from a worker
  -- (or an attention item's thread) to its goal ----
  R("GET", "/goals", function()
    return ok({ api = M.API, goals = arr(require("goalstore").list()) })
  end, "every stored goal: id, title, status (running, interrupted, met, unmet, stopped, replanning), turns")

  R("GET", "/goals/locate/([^/]+)", function(_, raw)
    local at = require("goalstore").locate(raw)
    if not at then return err(404, "not_found", "no goal above thread " .. tostring(raw)) end
    local w = at.worker and require("goalstore").review(at.goal_id, at.worker) or nil
    return ok({ api = M.API, goal_id = at.goal_id, worker = at.worker, review = w })
  end, "the goal a worker thread serves, and that worker's review evidence")

  -- the one selection every surface shares over a goal (goalnav.lua): bmux
  -- and Studio read and move it here, the REPL through /goal nav
  local function nav_view(st)
    st.rows = arr(st.rows)
    return ok({ api = M.API, nav = st })
  end
  R("GET", "/goals/([^/]+)/nav", function(_, raw)
    local st, why = require("goalnav").state(raw)
    if not st then return err(404, "not_found", tostring(why)) end
    return nav_view(st)
  end, "a goal as keyed rows (goal, workers, attention, review evidence) with the selection every surface shares")

  R("POST", "/goals/([^/]+)/nav", function(req, raw)
    local b = body_table(req)
    if type(b) ~= "table" then return err(400, "bad_request", "body must be a JSON object") end
    if not require("goalstore").status_of(raw) then return err(404, "not_found", "no such goal: " .. tostring(raw)) end
    local st, why = require("goalnav").act(raw, { op = b.op, delta = b.delta, key = b.key, surface = b.surface })
    if not st then return err(409, "conflict", tostring(why)) end
    return nav_view(st)
  end, "move the shared selection: {op: move, delta} | {op: select, key} | {op: jump} (to the next input needed) "
    .. "| {op: back} (to the review evidence jump left); {surface} names who moved it")

  R("GET", "/goals/([^/]+)", function(_, raw)
    local s, why = require("goalstore").status(raw)
    if not s then return err(404, "not_found", tostring(why)) end
    s.workers, s.attention, s.uncertain = arr(s.workers), arr(s.attention), arr(s.uncertain)
    s.effects, s.transitions, s.artifacts = arr(s.effects), arr(s.transitions), arr(s.artifacts)
    return ok({ api = M.API, goal = s })
  end, "one stored goal: transitions, workers with terminal state, attention and review evidence, "
    .. "uncertain effects, artifacts; for a goal run as tasks also each task's state and review, and the "
    .. "integrated branch with the evidence of its verify command")

  -- a goal run as independent tasks (BSWARM-11, lua/goaltasks.lua): it is a
  -- turn of its thread, so the thread's rules, approvals, queue and cancel
  -- apply to it as to any turn
  R("POST", "/goals", function(req)
    local b = body_table(req)
    if type(b) ~= "table" then return err(400, "bad_request", "body must be a JSON object") end
    if type(b.thread) ~= "string" then return err(400, "bad_request", "a goal runs in a thread: give its id as `thread`") end
    local row, e1, e2, e3 = load(b.thread)
    if not row then return e1, e2, e3 end
    if not (row.repo and row.cwd) then
      return err(409, "conflict", "thread " .. row.id .. " has no repository to give the tasks worktrees from")
    end
    local GT = require("goaltasks")
    local o = { task = b.task, tasks = b.tasks, verify = b.verify, workers = b.workers, attempts = b.attempts,
      deadline_s = b.deadline_s, budget_usd = b.budget_usd, parent_thread = row.id, cwd = row.cwd }
    local okc, why = GT.check(o)
    if not okc then return err(400, "bad_request", why) end
    local opts = { source = "goal", approvals = b.approvals }
    opts.decorate = function(ev)
      local id, owhy = GT.open(o)
      if not id then error("goal: " .. tostring(owhy), 0) end
      opts.goal_id = id
      M.goal_job(ev, id)
    end
    local s, body, h = M.prompt_thread(row, "Goal: " .. b.task, opts)
    if s ~= 202 then return s, body, h end
    return ok({ api = M.API, accepted = true, goal_id = opts.goal_id, thread_id = row.id,
      turn = turn_view(active[row.id]) }, 202)
  end, "run a goal as independent tasks, as a turn of a thread: {thread, task, tasks: [text | {task, name?, after?, "
    .. "skills?, model?, backend?, machine?}], verify?, workers?, attempts?, deadline_s?, budget_usd?, approvals?}. Each task "
    .. "has an agent, worktree and branch of its own, is reviewed, and merged on the goal's branch, where verify runs")

  -- the goal of a route below, with the turn that runs it (or waits to)
  local function split_goal(raw)
    local g, row = require("goalstore").get(raw)
    if not g then return nil, err(404, "not_found", "no such goal: " .. tostring(raw)) end
    if not g.split then return nil, err(409, "conflict", "goal " .. row.id .. " is not run as tasks") end
    local t = row.parent_thread and active[row.parent_thread]
    return g, row, t and t.goal_id == row.id and t or nil
  end

  R("POST", "/goals/([^/]+)/retry", function(req, raw)
    local b = body_table(req)
    if type(b) ~= "table" then return err(400, "bad_request", "body must be a JSON object") end
    local g, row, t, t2 = split_goal(raw)
    if not g then return row, t, t2 end
    local GT, GS = require("goaltasks"), require("goalstore")
    local known, why = GT.has(g, b.task)
    if not known then return err(404, "not_found", why) end
    if t then
      if not GT.running(row.id) then return err(409, "turn_active", "goal " .. row.id .. " is waiting for its turn") end
      if b.task == nil then return err(409, "turn_active", "goal " .. row.id .. " is running; name the `task` to try again") end
      local okr, rwhy = GT.retry(row.id, b.task)
      if not okr then return err(409, "conflict", rwhy) end
      return ok({ api = M.API, accepted = true, goal_id = row.id, turn = turn_view(t) }, 202)
    end
    if not GS.resumable(row.id) then
      return err(409, "conflict", "goal " .. row.id .. " is " .. tostring(GS.status_of(row.id)))
    end
    local parent = row.parent_thread and TS().get(row.parent_thread)
    if not parent then return err(409, "conflict", "goal " .. row.id .. " has no thread here; /goal retry in the REPL runs it") end
    local opts = { source = "goal", approvals = b.approvals, goal_id = row.id }
    opts.decorate = function(ev)
      local spec, swhy = GS.resume(row.id, { task = b.task, why = "retried by a person" })
      if not spec then error("goal: " .. tostring(swhy), 0) end
      M.goal_job(ev, row.id)
    end
    local s, body, h = M.prompt_thread(parent, "Goal, tried again: " .. g.task, opts)
    if s ~= 202 then return s, body, h end
    return ok({ api = M.API, accepted = true, goal_id = row.id, turn = turn_view(active[parent.id]) }, 202)
  end, "try a goal's unfinished tasks again, or one: {task?}. A running goal takes up the named task at once; "
    .. "for one that ended this is a new turn of its thread")

  R("POST", "/goals/([^/]+)/stop", function(req, raw)
    local b = body_table(req)
    if type(b) ~= "table" then return err(400, "bad_request", "body must be a JSON object") end
    local g, row, t, t2 = split_goal(raw)
    if not g then return row, t, t2 end
    if not t then return err(409, "no_active_turn", "goal " .. row.id .. " is not running") end
    local GT = require("goaltasks")
    if b.task ~= nil then
      local known, why = GT.has(g, b.task)
      if not known then return err(404, "not_found", why) end
      local oks, swhy = GT.stop(row.id, b.task)
      if not oks then return err(409, "conflict", swhy) end
      return ok({ api = M.API, accepted = true, goal_id = row.id, turn = turn_view(t) }, 202)
    end
    t.cancel_requested = true
    control.cancel_job(t.id)
    record(row.parent_thread, "thread:turn_cancel_requested", { thread_id = row.parent_thread, turn = turn_view(t) })
    return ok({ api = M.API, accepted = true, goal_id = row.id, turn = turn_view(t) }, 202)
  end, "stop a running goal, or one task of it while the others go on: {task?}")

  R("POST", "/threads/([^/]+)/cancel", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req) or {}
    if K().is_child(row) then
      -- a child thread: stop its agent and what it started (BMUX-206)
      local okc, why = K().cancel(row.id)
      if not okc then return err(409, "no_active_turn", tostring(why)) end
      return ok({ accepted = true, thread_id = row.id, child = K().view(TS().get(row.id)) }, 202)
    end
    local t = active[row.id]
    if not t then return err(409, "no_active_turn", "thread " .. row.id .. " has no active turn") end
    if b.turn ~= nil and b.turn ~= t.id then return err(404, "not_found", "turn " .. tostring(b.turn) .. " is not active") end
    t.cancel_requested = true
    control.cancel_job(t.id)
    record(row.id, "thread:turn_cancel_requested", { thread_id = row.id, turn = turn_view(t) })
    return ok({ accepted = true, turn = turn_view(t) }, 202)
  end, "cancel the thread's active turn (queued or running): {turn?}")

  R("GET", "/threads/([^/]+)/events", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local q = query(req)
    local body, gap = replay(logs[row.id], q.since, M.REPLAY_MAX, req)
    return "stream", channel_for(req, "thread:" .. row.id), '{"type":"replay","api":"' .. M.API .. '","thread_id":"' .. row.id
      .. '","epoch":"' .. epoch .. '","last_seq":' .. seq .. ',"gap":' .. tostring(gap) .. ',"events":' .. body .. '}'
  end, "SSE: this thread's events (turn text, tool calls, approvals, git ops); ?since=<seq> replays first")

  R("GET", "/threads/([^/]+)/events/log", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local q = query(req)
    local body, gap = replay(logs[row.id], q.since, M.REPLAY_MAX, req)
    return 200, '{"api":"' .. M.API .. '","thread_id":"' .. row.id .. '","epoch":"' .. epoch .. '","last_seq":'
      .. seq .. ',"gap":' .. tostring(gap) .. ',"events":' .. body .. '}', { content_type = "application/json" }
  end, "this thread's events since ?since=<seq>, as JSON")

  R("GET", "/threads/([^/]+)/history", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    if row.session_id == nil then
      return ok({ api = M.API, thread_id = row.id, items = json.array, first = 1, last = 0, total = 0, more = false })
    end
    local q = query(req)
    local h, code, why = T().history(row.session_id, { before = q.before, limit = q.limit })
    if not h then return op_err(code, why) end
    h.items, h.api, h.thread_id = arr(h.items), M.API, row.id
    -- the event seq this history is as of: a client drops from it the turns
    -- its live feed already shows (BMUX-238 (4), bmux.threadview.history_trim)
    h.seq, h.epoch = seq, epoch
    return ok(h)
  end, "the thread's transcript: ?before=<message index>&limit=")

  local function diff_opts(req)
    local q = query(req)
    local mb = math.tointeger(tonumber(q.max_bytes)) or nil
    if mb then mb = math.max(1024, math.min(mb, M.DIFF_MAX)) end
    return { stat_only = q.format == "stat", max_bytes = mb, mode = q.mode, repo = q.repo }
  end

  R("GET", "/threads/([^/]+)/diff", function(req, raw)
    return offloop(req, "diff", function()
      local row, e1, e2, e3 = load(raw)
      if not row then return e1, e2, e3 end
      local o = diff_opts(req)
      if o.mode ~= nil and o.mode ~= "branch" and o.mode ~= "uncommitted" then
        return err(400, "bad_request", "mode must be branch or uncommitted")
      end
      o.to = query(req).to
      if o.to ~= nil and o.mode == "uncommitted" then return err(400, "bad_request", "`to` is for the branch diff") end
      local res, code, why = T().diff(row.id, o)
      if not res then return op_err(code, why) end
      res.files, res.api = arr(res.files), M.API
      return ok(res)
    end)
  end, "the worktree (untracked included) against the thread's base, or ?mode=uncommitted against HEAD, or ?to=turn:N against the end of turn N (what a reject to it counts hunks in): "
    .. "?mode=branch|uncommitted&to=base|turn:N&format=stat|patch&max_bytes=")

  -- The same diff without holding the loop: git runs as proc children on a
  -- background actor (lua/gitdiff.lua), and the answer is the op's result.
  -- Allowed during a turn (a diff moves nothing). BMUX-130 #5598.
  R("POST", "/threads/([^/]+)/diff", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req) or {}
    local mode = b.mode or "branch"
    if mode ~= "branch" and mode ~= "uncommitted" then return err(400, "bad_request", "mode must be branch or uncommitted") end
    if b.format ~= nil and b.format ~= "stat" and b.format ~= "patch" then
      return err(400, "bad_request", "format must be stat or patch")
    end
    if b.repo ~= nil and type(b.repo) ~= "string" then return err(400, "bad_request", "`repo` must be a name") end
    local entry = TS().repo_entry(row, b.repo)
    if not entry then return err(404, "not_found", "thread " .. row.id .. " has no repository " .. tostring(b.repo)) end
    if not entry.cwd or sys.stat(entry.cwd) ~= "dir" then return err(409, "conflict", "the thread has no worktree") end
    local mb = math.tointeger(tonumber(b.max_bytes))
    if mb then mb = math.max(1024, math.min(mb, M.DIFF_MAX)) end
    local busy = 0
    for _, oid in ipairs(diff_ops) do if ops[oid].state == "running" then busy = busy + 1 end end
    if busy >= M.DIFF_OPS_RUNNING then
      return err(429, "busy_diffs", busy .. " diffs are already running; try again when one ends")
    end
    op_seq = op_seq + 1
    local o = { id = "op_" .. op_seq, kind = "diff", thread_id = row.id, state = "running", started_at = os.time() }
    ops[o.id] = o
    diff_ops[#diff_ops + 1] = o.id
    for i = 1, #diff_ops do
      if #diff_ops <= M.DIFF_OPS_KEPT then break end
      -- the oldest finished one goes: a client is still polling a running one
      if ops[diff_ops[i]].state ~= "running" then ops[table.remove(diff_ops, i)] = nil; break end
    end
    local t = { cwd = entry.cwd, base = entry.base_sha or entry.base or "HEAD", id = row.id }
    local o2 = { stat_only = b.format == "stat", max_bytes = mb }
    local multi = TS().multi_repo(row)
    require("gitdiff").start(function()
      if mode == "uncommitted" then return require("gitdiff").uncommitted(t, o2) end
      return require("gitdiff").thread(t, o2)
    end, function(res, why)
      o.ended_at = os.time()
      if res then
        res.files, res.api, res.mode = arr(res.files), M.API, mode
        if multi then res.repo = entry.name end
        o.state, o.result = "done", res
      else
        o.state, o.code, o.error = "failed", "internal", tostring(why)
      end
    end, "thread:" .. row.id)
    return ok({ accepted = true, op = op_view(o) }, 202)
  end, "the diff of GET /threads/:id/diff computed off the loop: {mode?, format?, max_bytes?} -> 202 {op}; "
    .. "GET /threads/:id/ops/:op has the result")

  R("GET", "/threads/([^/]+)/commits", function(req, raw)
    return offloop(req, "commits", function()
      local row, e1, e2, e3 = load(raw)
      if not row then return e1, e2, e3 end
      local q = query(req)
      local res, code, why = T().diff(row.id, { mode = "commits", limit = math.tointeger(tonumber(q.limit)), repo = q.repo })
      if not res then return op_err(code, why) end
      res.commits, res.api = arr(res.commits), M.API
      return ok(res)
    end)
  end, "the thread's own commits (merge-base..HEAD), newest first: {commits:[{sha, subject, author, at}], more}")

  R("GET", "/threads/([^/]+)/commits/(%x+)/diff", function(req, raw, sha)
    return offloop(req, "commit_diff", function()
      local row, e1, e2, e3 = load(raw)
      if not row then return e1, e2, e3 end
      if #sha < 4 or #sha > 64 then return err(400, "bad_request", "commit must be 4..64 hex digits") end
      local o = diff_opts(req)
      o.commit, o.mode = sha, nil
      local res, code, why = T().diff(row.id, o)
      if not res then return op_err(code, why) end
      res.files, res.api = arr(res.files), M.API
      return ok(res)
    end)
  end, "one of the thread's commits against its parent: ?format=stat|patch&max_bytes=")

  R("GET", "/threads/([^/]+)/turns/(%d+)/diff", function(req, raw, n)
    return offloop(req, "turn_diff", function()
      local row, e1, e2, e3 = load(raw)
      if not row then return e1, e2, e3 end
      n = math.tointeger(tonumber(n))
      if not n or n < 1 then return err(400, "bad_request", "turn must be an integer >= 1") end
      if not row.cwd or sys.stat(row.cwd) ~= "dir" then return err(409, "conflict", "the thread has no worktree") end
      local o = diff_opts(req)
      -- the recorded checkpoints (BMUX-140) when the thread has them; a thread
      -- from before thread_turns falls back to its refs
      local from, to = TS().turn(row.id, n - 1), TS().turn(row.id, n)
      local last = TS().last_turn(row.id)
      if last and not to then return err(404, "not_found", "thread " .. row.id .. " has no turn " .. n) end
      -- ?repo= names one of a multi-repo thread's other repositories (BMUX-221):
      -- each is checkpointed at the same refs/boggart/<id>/turn-<n> in its own
      -- repository, so its turn diff reads those refs
      local target = { cwd = row.cwd, id = row.id, base = row.base_sha }
      local shas = { from_sha = from and from.sha, to_sha = to and to.sha }
      if o.repo ~= nil and o.repo ~= "" then
        local e = TS().repo_entry(row, o.repo)
        if not e then return err(404, "not_found", "thread " .. row.id .. " has no repository " .. tostring(o.repo)) end
        if not e.primary then
          if not e.cwd or sys.stat(e.cwd) ~= "dir" then return err(409, "conflict", "repository " .. e.name .. " has no worktree") end
          target, shas = { cwd = e.cwd, id = row.id, base = e.base_sha }, {}
        end
      end
      local res = require("review").turn(target, n,
        { max_bytes = o.max_bytes, stat_only = o.stat_only,
          from_sha = shas.from_sha, to_sha = shas.to_sha })
      if not res.available then return err(404, "not_found", tostring(res.why)) end
      res.files, res.api = arr(res.files), M.API
      res.messages = to and to.msg_count or nil
      return ok(res)
    end)
  end, "one turn's change: checkpoint turn-(n-1) .. turn-n; ?repo= for another repository of a multi-repo thread")

  R("GET", "/threads/([^/]+)/turns", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local list, code, why = T().turns(row.id)
    if not list then return op_err(code, why) end
    return ok({ api = M.API, thread_id = row.id, turns = arr(list) })
  end, "the thread's per-turn checkpoints, turn 0 (its start) first: {n, sha, head, messages, created}")

  R("POST", "/threads/([^/]+)/revert", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local n = math.tointeger(b.turn)
    if not n or n < 0 then return err(400, "bad_request", "`turn` must be an integer >= 0") end
    if b.force ~= nil and type(b.force) ~= "boolean" then return err(400, "bad_request", "`force` must be a boolean") end
    if b.files_only ~= nil and type(b.files_only) ~= "boolean" then return err(400, "bad_request", "`files_only` must be a boolean") end
    if active[row.id] then
      return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread",
        { turn = turn_view(active[row.id]) })
    end
    if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
    if b.files_only ~= true and T().foreign_agent(row) then
      return err(409, "files_only_required", "files_only required (foreign agent)")
    end
    -- it throws away files (uncommitted and untracked ones too) and messages:
    -- like commit and push, it needs a person's yes (BMUX-237)
    if b.confirm ~= true then
      return err(428, "confirm_required", "revert " .. row.id .. " to the end of turn " .. n
        .. ": later files (uncommitted and untracked ones too) and messages are dropped; "
        .. "a pre-revert ref keeps them. Send confirm: true")
    end
    -- the checks read git (HEAD, unpushed commits): off the loop (BMUX-237)
    return held_offloop(req, row, "revert", function(held)
      local unpushed
      local resp = { start_op(row, "revert", function(on_done)
        local r, code, why, extra = T().revert(row.id, n, { force = b.force == true,
          discard_foreign = b.discard_foreign == true, files_only = b.files_only == true, on_done = on_done })
        if not r and code == "unpushed" then unpushed = { why = why, commits = extra and extra.commits } end
        return r, code, why
      end, { held = held }) }
      if unpushed then
        return err(409, "unpushed_commits", tostring(unpushed.why), { commits = arr(unpushed.commits) })
      end
      return table.unpack(resp)
    end)
  end, "files and conversation back to turn N together: {turn, confirm, force?, discard_foreign?, files_only?} -> 202 {op}; 428 without confirm; 409 while a turn or run job runs, while another process holds the thread's lease, or when unpushed commits would be dropped (force); the op fails tree_changed (edits no turn made; discard_foreign), compacted or rewritten (files_only)")

  -- ---- review comments (BMUX-211) ---------------------------------------------------
  -- Pending comments live on the thread row (meta.comments), so they survive a
  -- restart and every client sees the same list. Sending turns them into one
  -- prompt with path:line anchors and clears them once the turn is accepted.
  local function comments_of(row)
    local meta = type(row.meta) == "table" and row.meta or {}
    return type(meta.comments) == "table" and meta.comments or {}
  end
  local function set_comments(id, list)
    local cur = TS().get(id)
    if not cur then return nil end
    local meta = type(cur.meta) == "table" and cur.meta or {}
    meta.comments = #list > 0 and list or nil
    meta.comment_seq = meta.comment_seq or 0
    return TS().set(id, { meta = meta })
  end

  R("GET", "/threads/([^/]+)/comments", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    return ok({ api = M.API, thread_id = row.id, comments = arr(comments_of(row)) })
  end, "the thread's pending review comments: {comments: [{id, path, line, side, text, created}]}")

  R("POST", "/threads/([^/]+)/comments/send", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req) or {}
    if b.text ~= nil and type(b.text) ~= "string" then return err(400, "bad_request", "`text` must be a string") end
    local list = comments_of(row)
    if #list == 0 then return err(409, "conflict", "thread " .. row.id .. " has no pending comments") end
    local lines = { "Review comments on your changes. Each is anchored to path:line in the thread's diff "
      .. "(the new side unless marked old). Address each one:", "" }
    for _, c in ipairs(list) do
      lines[#lines + 1] = string.format("- %s:%d%s: %s", c.path, c.line, c.side == "old" and " (old)" or "",
        (tostring(c.text):gsub("\n", "\n  ")))
    end
    if b.text and b.text:find("%S") then lines[#lines + 1] = ""; lines[#lines + 1] = b.text end
    local st, body, hd = M.prompt_thread(row, table.concat(lines, "\n"), { approvals = b.approvals })
    if st ~= 202 then return st, body, hd end
    -- only the comments that were sent: one added meanwhile stays pending
    local sent = {}
    for _, c in ipairs(list) do sent[c.id] = true end
    local left = {}
    for _, c in ipairs(comments_of(TS().get(row.id) or row)) do if not sent[c.id] then left[#left + 1] = c end end
    set_comments(row.id, left)
    record(row.id, "thread:comments_sent", { thread_id = row.id, count = #list })
    local okj, dec = pcall(json.decode, body)
    if okj and type(dec) == "table" then
      dec.sent = #list
      return ok(dec, 202)
    end
    return st, body, hd
  end, "send every pending comment to the agent as one prompt with path:line anchors, then clear them: "
    .. "{text?, approvals?} -> 202 {turn, sent}; 409 with none pending or while a turn runs")

  R("POST", "/threads/([^/]+)/comments", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    if row.state == "removed" then return err(409, "conflict", "thread " .. row.id .. " is removed") end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local p, perr = require("review").safe_path(b.path)
    if not p then return err(400, "bad_request", "`path`: " .. tostring(perr)) end
    local line = math.tointeger(b.line)
    if not line or line < 1 then return err(400, "bad_request", "`line` must be an integer >= 1") end
    local side = b.side or "new"
    if side ~= "new" and side ~= "old" then return err(400, "bad_request", "`side` must be new or old") end
    if type(b.text) ~= "string" or not b.text:find("%S") then return err(400, "bad_request", "a comment needs `text`") end
    if #b.text > M.COMMENT_MAX then return err(413, "too_large", "a comment is at most " .. M.COMMENT_MAX .. " bytes") end
    local list = comments_of(row)
    if #list >= M.COMMENTS_MAX then
      return err(409, "conflict", "thread " .. row.id .. " already has " .. M.COMMENTS_MAX .. " pending comments; send them first")
    end
    local meta = type(row.meta) == "table" and row.meta or {}
    local n = (math.tointeger(meta.comment_seq) or 0) + 1
    local c = { id = "c" .. n, path = p, line = line, side = side, text = b.text, created = os.time() }
    list[#list + 1] = c
    meta.comments, meta.comment_seq = list, n
    local new = TS().set(row.id, { meta = meta })
    if not new then return err(500, "internal", "could not store the comment") end
    record(row.id, "thread:comment_added", { thread_id = row.id, comment = c })
    return ok({ api = M.API, comment = c, pending = #list }, 201)
  end, "add a pending review comment on a diff line: {path, line, side?: new|old, text} -> 201 {comment}")

  R("DELETE", "/threads/([^/]+)/comments/([%w_]+)", function(req, raw, cid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local list, left, found = comments_of(row), {}, false
    for _, c in ipairs(list) do if c.id == cid then found = true else left[#left + 1] = c end end
    if not found then return err(404, "not_found", "no pending comment " .. cid) end
    set_comments(row.id, left)
    return ok({ api = M.API, deleted = cid, pending = #left })
  end, "drop one pending review comment")

  R("POST", "/threads/([^/]+)/reject", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    for _, k in ipairs({ "force", "confirm" }) do
      if b[k] ~= nil and type(b[k]) ~= "boolean" then return err(400, "bad_request", "`" .. k .. "` must be a boolean") end
    end
    if b.paths ~= nil and type(b.paths) ~= "table" then return err(400, "bad_request", "`paths` must be a list of paths") end
    if b.hunks ~= nil and type(b.hunks) ~= "table" then return err(400, "bad_request", "`hunks` must be a list of {path, hunk}") end
    if b.to ~= nil and type(b.to) ~= "string" then return err(400, "bad_request", "`to` must be base or turn:N") end
    if active[row.id] and b.force ~= true then
      return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread; send force: true to reject anyway",
        { turn = turn_view(active[row.id]) })
    end
    if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
    if b.confirm ~= true then
      return err(428, "confirm_required", "reject in " .. row.id .. ": the named files or hunks go back to "
        .. tostring(b.to or "base") .. "; a pre-reject ref keeps the current state. Send confirm: true")
    end
    return start_op(row, "reject", function(on_done)
      return T().reject(row.id, { paths = b.paths, hunks = b.hunks, to = b.to, force = b.force == true, on_done = on_done })
    end, { allow_active = b.force == true })
  end, "files or hunks back to the base or to turn N: {paths?, hunks?: [{path, hunk, expect?}], to?: base|turn:N, confirm, force?} "
    .. "-> 202 {op}; worktree only (index and branch unchanged), a pre-reject ref keeps the state before; 428 without "
    .. "confirm; 409 while a turn runs unless force. expect is the sha256 of the hunk as shown: the op fails "
    .. "hunk_changed, nothing moved, when that hunk has another text by then")

  R("POST", "/threads/([^/]+)/resume", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    if row.state == "moved" then
      return err(409, "moved", "thread " .. row.id .. " was moved to another serve; continue it there")
    end
    if active[row.id] then
      return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread",
        { turn = turn_view(active[row.id]) })
    end
    local cs, cb, ch = child_busy(row.id)
    if cs then return cs, cb, ch end
    local pub, sid_or_code, why = T().resume(row.id)
    if not pub then return op_err(sid_or_code, why) end
    refresh_dirty(row.id)
    -- A turn a shutdown or a crash cut off is continued (BSWARM-41), unless
    -- the caller says {continue: false}, or the thread waits on an approval
    -- (approving it runs the call and resumes the turn, BMUX-241).
    local b = body_table(req)
    local cont, waiting
    local intr = type(row.meta) == "table" and type(row.meta.interrupted) == "table"
    if intr and b["continue"] ~= false then
      if #pending_for(row) > 0 then
        waiting = "approval"
      else
        local jid, code = M.resume_thread(row.id, { interrupted = true })
        if jid then cont = turn_view(active[row.id])
        else waiting = code end
      end
    end
    local cur = TS().get(row.id)
    local turns = T().turns(row.id)
    return ok({ api = M.API, thread = cur and view(cur) or pub, sid = sid_or_code or json.null, turns = arr(turns),
      turn = cont or json.null, continued = cont ~= nil, waiting = waiting })
  end, "pick a thread back up: unarchive if archived, resume its session, enter its worktree; a turn "
    .. "cut off by a shutdown or crash is continued -> {turn, continued} ({continue: false} only binds)")

  R("GET", "/threads/([^/]+)/files/(.+)", function(req, raw, path)
    return offloop(req, "file", function()
      local row, e1, e2, e3 = load(raw)
      if not row then return e1, e2, e3 end
      path = unescape(path)
      if path:find("%z") or path:sub(1, 1) == "/" or path:match("^%a:") then
        return err(400, "bad_request", "path must be relative to the worktree")
      end
      for seg in path:gmatch("[^/\\]+") do
        if seg == ".." then return err(400, "bad_request", "path may not contain a '..' segment") end
      end
      local o = diff_opts(req)
      local res, code, why = T().diff(row.id, { path = path, max_bytes = o.max_bytes, repo = o.repo, to = query(req).to })
      if not res then return op_err(code, why) end
      res.api = M.API
      return ok(res)
    end)
  end, "one file's patch against the thread's base, or ?to=turn:N against the end of turn N")

  R("GET", "/threads/([^/]+)/approvals", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    return ok({ api = M.API, thread_id = row.id, approvals = arr(pending_for(row)) })
  end, "the thread's pending approval asks")

  R("POST", "/threads/([^/]+)/approvals/([^/]+)", function(req, raw, rid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    rid = unescape(rid)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local decision = ({ approve = "approve", allow = "approve", deny = "reject", reject = "reject",
      always = "always", block = "block" })[b.decision or ""]
    if not decision then return err(400, "bad_request", "`decision` must be approve, deny, always or block") end
    local found
    for _, p in ipairs(pending_for(row)) do
      if p.id == rid then found = p end
    end
    if not found then return err(404, "not_found", "no pending ask " .. rid .. " in thread " .. row.id) end
    local A = require("approvals")
    local res, code, why = A.decide(rid, decision, A.decider(req), b.scope)
    if not res then
      return err(code == "stale_request" and 409 or code == "unsupported" and 501 or code == "forbidden" and 403 or 400,
        code == "stale_request" and "conflict" or code, tostring(why))
    end
    return ok({ api = M.API, request_id = rid, decision = decision, outcome = res.outcome, job = res.job,
      scope = res.scope, rule_error = res.rule_error, decided_by = res.decided_by })
  end, "answer a pending ask: {decision: approve|deny|always|block, scope?: one of the ask's scopes}; always and "
    .. "block also keep a rule for the tool, in scope (default: the thread)")

  -- ---- permission mode, plan, questions (BMUX-194, BMUX-195, BMUX-197) ----
  -- ---- model (BMUX-204) and fork (BMUX-205) ------------------------------------------
  local function TMod() return require("threadmodel") end

  R("GET", "/threads/([^/]+)/model", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local d = TMod().describe(row)
    return ok({ api = M.API, thread_id = row.id, model = d.model or json.null, provider = d.provider or json.null,
      effective = d.effective or json.null, follows_serve = d.follows_serve, route = d.route,
      handoff = d.handoff or json.null, serve_model = TMod().process_model() or json.null })
  end, "the thread's model (null: it follows the serve's), the model and wire its turns use, and the "
    .. "handoff summary of its last switch")

  R("POST", "/threads/([^/]+)/model", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if type(b.model) ~= "string" then return err(400, "bad_request", "`model` must be a string (\"serve\" follows the serve)") end
    if active[row.id] then
      return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread; switch once it ends",
        { turn = turn_view(active[row.id]) })
    end
    if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
    local new, info, why = TMod().switch(row.id, { model = b.model, provider = b.provider })
    if not new then return op_err(info, why) end
    bog.events.emit("thread:updated", { thread = T().public(new) })
    local d = TMod().describe(new)
    return ok({ api = M.API, thread_id = new.id, model = d.model or json.null, provider = d.provider or json.null,
      effective = d.effective or json.null, follows_serve = d.follows_serve, route = d.route,
      changed = info.changed, from = info.from or json.null, to = info.to or json.null,
      from_wire = info.from_wire, to_wire = info.to_wire, handoff = d.handoff or json.null })
  end, "switch the thread's model: {model, provider?} (model \"serve\" follows the serve); the next turn runs on "
    .. "it, and when the conversation has messages its requests carry a handoff summary (capped at "
    .. "thread.handoff_tokens) in place of the messages before the switch; the history keeps them all. "
    .. "409 while a turn runs")

  R("POST", "/threads/([^/]+)/fork", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    -- an attached thread may fork without a turn: its whole conversation
    -- (it has no worktree for a turn's checkpoint to restore; BTEAM-79)
    local n
    if b.turn ~= nil or row.managed then
      n = math.tointeger(b.turn)
      if not n or n < 0 then return err(400, "bad_request", "`turn` must be an integer >= 0") end
    end
    for _, k in ipairs({ "title", "branch" }) do
      if b[k] ~= nil and type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    if n and not TS().turn(row.id, n) then return err(404, "not_found", "thread " .. row.id .. " has no recorded turn " .. n) end
    local key = row.id .. "\0fork:" .. tostring(n or "all")
    if opening[key] then
      return err(409, "busy", "that fork is already being made", { op = op_view(opening[key]) })
    end
    op_seq = op_seq + 1
    local o = { id = "op_" .. op_seq, kind = "fork", state = "running", started_at = os.time(), thread_id = row.id }
    open_ops[o.id], opening[key] = o, o
    open_order[#open_order + 1] = o.id
    while #open_order > 50 do open_ops[table.remove(open_order, 1)] = nil end
    -- git runs as deadline-bound proc children in an actor, never on this stack
    require("threadlife").async(function()
      return T().fork(row.id, n, { title = b.title, branch = b.branch })
    end, function(pub, c, w)
      opening[key] = nil
      o.ended_at = os.time()
      if pub then
        o.state = "done"
        local full = TS().get(pub.id)
        o.result = { thread = full and view(full) or pub, from = c and c.from, turn = c and c.turn,
          sha = c and c.sha, messages = c and c.messages, exact = c and c.exact, warning = c and c.warning }
        o.fork_id = pub.id
        refresh_dirty(pub.id)
      else
        o.state, o.code, o.error = "failed", c or "internal", tostring(w or c)
      end
    end, "fork")
    return ok({ accepted = true, op = op_view(o) }, 202)
  end, "fork the thread at the end of turn N: {turn, title?, branch?} -> 202 {op}; GET /threads/open/<op> for the "
    .. "new thread (parent_thread = this one, its worktree the turn's checkpoint, its transcript cut there). "
    .. "The source is not touched. The op fails compacted or rewritten when the conversation up to turn N was compacted or changed since. "
    .. "An attached thread forks its conversation only: a new thread attached to the same cwd, turn optional "
    .. "(the whole transcript when omitted)")

  -- ---- move a thread to another serve (BMUX-225; lua/threadmove.lua) ----
  -- export here, import there, confirm here: the source is marked moved only
  -- once the target holds an equal copy, and stays usable until then
  -- the bundle carried over HTTP (BMUX-315): the client reads it from the
  -- source in chunks and stages it here, so the two serves need no shared
  -- filesystem; POST /threads/import {staged = true} then imports the copy
  R("POST", "/threads/import/upload", function(req)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    for _, k in ipairs({ "sha256", "file", "data_base64" }) do
      if type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    local okd, data = pcall(require("b64").decode, b.data_base64)
    if not okd or type(data) ~= "string" then return err(400, "bad_request", "`data_base64` is not base64") end
    local n, c, w = require("threadmove").stage_chunk(b.sha256, b.file, b.offset or 0, data)
    if not n then
      if c == "too_large" then return err(413, c, w) end
      return op_err(c, w)
    end
    return ok({ sha256 = b.sha256:lower(), file = b.file, bytes = n })
  end, "stage one chunk of a move bundle sent from another serve: {sha256 (the manifest hash), file "
    .. "(manifest.json, branch.bundle, uncommitted.patch, transcript.json or thread.json), offset (where the "
    .. "staged file ends; 0 starts it over), data_base64} -> {bytes staged}. Then POST /threads/import "
    .. "{staged: true, sha256, repo}")

  R("GET", "/threads/([^/]+)/move/bundle", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local q = query(req)
    local r, c, w = require("threadmove").read_chunk(row.id, q.sha256, q.file, tonumber(q.offset or "0"))
    if not r then return op_err(c, w) end
    return ok({ file = r.file, offset = r.offset, size = r.size, eof = r.eof,
      data_base64 = require("b64").encode(r.data) })
  end, "read the thread's newest move export, one chunk at a time: ?sha256 (the export's hash)&file&offset "
    .. "-> {file, offset, size, eof, data_base64}; for carrying the bundle to a serve on another machine")

  R("POST", "/threads/import", function(req)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local staged = b.staged == true
    for _, k in ipairs(staged and { "sha256", "repo" } or { "bundle", "sha256", "repo" }) do
      if type(b[k]) ~= "string" or b[k] == "" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    for _, k in ipairs({ "title", "branch" }) do
      if b[k] ~= nil and type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    if (not staged and b.bundle:sub(1, 1) ~= "/") or b.repo:sub(1, 1) ~= "/" then
      return err(400, "bad_request", "`bundle` and `repo` must be absolute paths")
    end
    local key = "import\0" .. b.sha256
    if opening[key] then
      return err(409, "busy", "that bundle is already being imported", { op = op_view(opening[key]) })
    end
    op_seq = op_seq + 1
    local o = { id = "op_" .. op_seq, kind = "import", state = "running", started_at = os.time() }
    open_ops[o.id], opening[key] = o, o
    open_order[#open_order + 1] = o.id
    while #open_order > 50 do open_ops[table.remove(open_order, 1)] = nil end
    require("threadlife").async(function()
      return require("threadmove").import({ bundle = b.bundle, staged = staged, sha256 = b.sha256, repo = b.repo,
        title = b.title, branch = b.branch })
    end, function(pub, c, w)
      opening[key] = nil
      o.ended_at = os.time()
      if pub then
        o.state = "done"
        local full = TS().get(pub.id)
        o.result = { thread = full and view(full) or pub, diff_sha256 = c and c.diff_sha256, from = c and c.from,
          head = c and c.head, commits = c and c.commits, messages = c and c.messages, warning = c and c.warning }
        o.thread_id = pub.id
        refresh_dirty(pub.id)
        bog.events.emit("thread:updated", { thread = T().public(full or pub) })
      else
        o.state, o.code, o.error = "failed", c or "internal", tostring(w or c)
      end
    end, "import")
    return ok({ accepted = true, op = op_view(o) }, 202)
  end, "import a thread moved from another serve: {bundle (absolute path of the move bundle) or staged: true "
    .. "(the copy uploaded with POST /threads/import/upload; dropped after the import), sha256 (its "
    .. "manifest hash), repo (this machine's clone), title?, branch?} -> 202 {op}; GET /threads/open/<op> for "
    .. "the new thread and its diff_sha256. Verified by hash; undone unless its diff equals the source's")

  local function movable(row)
    if active[row.id] then return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread") end
    if #pending_for(row) > 0 then return err(409, "conflict", "the thread waits on an approval; answer it first") end
    if #Q().list({ thread_id = row.id }) > 0 then return err(409, "conflict", "the thread has an open question; answer it first") end
    if #(followups[row.id] or {}) > 0 then return err(409, "conflict", "the thread has queued follow-ups; send or drop them first") end
    if row.state == "moved" then return err(409, "moved", "thread " .. row.id .. " was already moved") end
    return nil
  end

  R("POST", "/threads/([^/]+)/move", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    if not body_table(req) then return err(400, "bad_request", "body must be a JSON object") end
    local s1, s2, s3 = movable(row)
    if s1 then return s1, s2, s3 end
    return start_op(row, "move_export", function(on_done)
      return require("threadlife").async(function() return require("threadmove").export(row.id) end,
        on_done, "move_export")
    end)
  end, "export the thread for a move to another serve -> 202 {op}; the op's result is {dir, sha256, manifest}: "
    .. "a bundle under this serve's home (git bundle of the branch, a patch of the uncommitted edits, the "
    .. "transcript, hashed in manifest.json). The thread is not changed and stays usable")

  R("POST", "/threads/([^/]+)/move/confirm", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if type(b.sha256) ~= "string" or type(b.diff_sha256) ~= "string" then
      return err(400, "bad_request", "`sha256` and `diff_sha256` must be strings")
    end
    if type(b.to) ~= "table" or type(b.to.thread_id) ~= "string" then
      return err(400, "bad_request", "`to` must be {thread_id, url?}")
    end
    local s1, s2, s3 = movable(row)
    if s1 then return s1, s2, s3 end
    return start_op(row, "move_confirm", function(on_done)
      return require("threadlife").async(function()
        local new, c, w = require("threadmove").confirm(row.id, { sha256 = b.sha256, diff_sha256 = b.diff_sha256,
          to = { thread_id = b.to.thread_id, url = type(b.to.url) == "string" and b.to.url or nil } })
        if not new then return nil, c, w end
        return { thread = view(new), moved = new.meta and new.meta.moved }
      end, on_done, "move_confirm")
    end)
  end, "after the target imported the bundle: {sha256, diff_sha256 (the target's), to: {thread_id, url?}} -> "
    .. "202 {op}. Marks the thread moved (it refuses prompts from then on) only while its diff, HEAD and "
    .. "conversation are still the exported ones and the target's diff equals them")

  R("GET", "/threads/([^/]+)/mode", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local modes = {}
    for _, m in ipairs(require("perm").MODES) do modes[#modes + 1] = { id = m.id, label = m.label, help = m.help } end
    local P = require("perm").PLAN
    modes[#modes + 1] = { id = P.id, label = P.label, help = P.help }
    return ok({ api = M.API, thread_id = row.id, mode = TM().get(row) or json.null,
      effective = TM().effective(row), source = TM().source(row) or json.null,
      project_default = TM().project_default(row.repo) or json.null,
      project_requested = TM().project_requested(row.repo) or json.null,
      sandbox = TM().sandbox(row) or json.null, effective_sandbox = TM().effective_sandbox(row),
      modes = modes })
  end, "the thread's permission mode (null: it follows the serve), the mode its turns run in, the modes, and the "
    .. "thread's own sandbox (null: the serve's) with the one its commands get")

  R("POST", "/threads/([^/]+)/mode", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if type(b.mode) ~= "string" and (b.mode ~= nil or b.sandbox == nil) then
      return err(400, "bad_request", "`mode` must be a mode name or \"process\"")
    end
    local sandbox = b.sandbox == json.null and "process" or b.sandbox
    if sandbox ~= nil and sandbox ~= "process" then
      local oks, swhy = TM().valid_sandbox(sandbox)
      if not oks then return err(400, "bad_request", swhy) end
    end
    if row.state == "removed" then return err(409, "conflict", "thread " .. row.id .. " is removed") end
    local new, code, why = row, nil, nil
    if b.mode ~= nil then new, code, why = TM().set(row.id, b.mode) end
    if new and sandbox ~= nil then new, code, why = TM().set_sandbox(row.id, sandbox) end
    if not new then return op_err(code, why) end
    return ok({ api = M.API, thread_id = row.id, mode = TM().get(new) or json.null, effective = TM().effective(new),
      sandbox = TM().sandbox(new) or json.null, effective_sandbox = TM().effective_sandbox(new) })
  end, "set the thread's permission mode: {mode: auto|edits|smart|manual|chat|plan|process}; a running turn sees it at its "
    .. "next tool call. And, or instead, its own sandbox: {sandbox: \"read-only\" | \"workspace-write\" | {mode, network: "
    .. "allow|loopback|deny} | \"process\"}, which only narrows the serve's and counts from the next command")

  R("GET", "/threads/([^/]+)/plan", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local p = TM().plan(row)
    if not p then return err(404, "not_found", "thread " .. row.id .. " has no plan") end
    return ok({ api = M.API, thread_id = row.id, plan = p, mode = TM().get(row) or json.null })
  end, "the thread's newest plan: {text, turn, state: proposed|accepted|rejected, created, decided}")

  R("POST", "/threads/([^/]+)/plan", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local text = b.text or b.prompt
    if type(text) ~= "string" or not text:find("%S") then
      return err(400, "bad_request", "a plan turn needs a non-empty `text`")
    end
    if active[row.id] then
      return err(409, "turn_active", "thread " .. row.id .. " already has a turn " .. active[row.id].state,
        { turn = turn_view(active[row.id]) })
    end
    if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
    if row.state == "archived" or row.state == "removed" then
      return err(409, "conflict", "thread " .. row.id .. " is " .. row.state)
    end
    -- the held prompt would run first, in plan mode, and its answer become the
    -- thread's plan (BMUX-349)
    if holds_prompt(row) then
      return err(409, "held_prompt", "thread " .. row.id .. " holds a prompt from before the serve stopped; run it "
        .. "(resume) or drop it from the queue first")
    end
    local entered = false
    if TM().get(row) ~= "plan" then
      local new, code, why = TM().set(row.id, "plan", { why = "plan turn" })
      if not new then return op_err(code, why) end
      row, entered = new, true
    end
    local st, body, hdrs = M.prompt_thread(row, text, { approvals = b.approvals })
    -- the turn was not queued (queue full, ...): do not leave the thread in plan
    if st ~= 202 and entered then TM().leave_plan(row.id, "plan turn not queued") end
    return st, body, hdrs
  end, "run a read-only plan turn: the thread enters plan mode and the turn's last message becomes its plan: {text} -> 202 {turn}")

  local function decide_plan(req, raw, accept)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    if accept then
      if active[row.id] then
        return err(409, "turn_active", "thread " .. row.id .. " already has a turn " .. active[row.id].state,
          { turn = turn_view(active[row.id]) })
      end
      if op_of[row.id] then return err(409, "busy", "a " .. op_of[row.id].kind .. " is running for this thread") end
    end
    local snap = accept and TM().plan_snapshot(row) or nil
    local new, p_or_code, why = TM().decide_plan(row.id, accept)
    if not new then return op_err(p_or_code, why) end
    local res = { api = M.API, thread_id = row.id, plan = { state = p_or_code.state, turn = p_or_code.turn },
      mode = TM().get(new) or json.null, effective = TM().effective(new) }
    if not accept then return ok(res) end
    local b = body_table(req) or {}
    local st, body, hdrs = M.prompt_thread(new, TM().execute_prompt(p_or_code), { approvals = b.approvals })
    if st ~= 202 then
      -- the execute turn was not queued: the plan is not consumed (BMUX-255).
      -- It is proposed again, the thread back in plan mode, and the client
      -- hears the refusal, so a later accept can run it.
      local back, uerr = TM().undo_decide(row.id, snap)
      if not back then
        return err(500, "internal", "the plan's turn was not queued and the plan could not be restored: "
          .. tostring(uerr))
      end
      return st, body, hdrs
    end
    local okj, decoded = pcall(json.decode, body)
    if okj then res.turn, res.id, res.delivery, res.item = decoded.turn, decoded.id, decoded.delivery, decoded.item end
    return ok(res, 202)
  end

  R("POST", "/threads/([^/]+)/plan/accept", function(req, raw) return decide_plan(req, raw, true) end,
    "accept the proposed plan: the thread returns to the mode it had before plan and runs a turn carrying the plan -> 202 {turn}")
  R("POST", "/threads/([^/]+)/plan/reject", function(req, raw) return decide_plan(req, raw, false) end,
    "drop the proposed plan: the thread returns to the mode it had before plan")

  R("GET", "/threads/([^/]+)/questions", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    return ok({ api = M.API, thread_id = row.id, questions = arr(Q().list({ thread_id = row.id })) })
  end, "the thread's open agent questions (choose): {id, prompt, options[{key,label}], allow_input, deadline}")

  local function answer(row, qid, b)
    if qid == nil then
      local list = Q().list({ thread_id = row.id })
      if #list ~= 1 then
        return err(#list == 0 and 404 or 400, #list == 0 and "not_found" or "bad_request",
          #list == 0 and ("no open question in thread " .. row.id) or (#list .. " open questions: name one"))
      end
      qid = list[1].id
    end
    local rec = Q().pending[qid]
    if not rec or rec.thread_id ~= row.id then
      return err(404, "not_found", "no open question " .. tostring(qid) .. " in thread " .. row.id)
    end
    local res, code, why = Q().answer(qid, b)
    if not res then
      return err(code == "stale_request" and 409 or code == "too_large" and 413 or 400,
        code == "stale_request" and "conflict" or code, tostring(why))
    end
    res.api = M.API
    return ok(res)
  end

  R("POST", "/threads/([^/]+)/questions/([^/]+)", function(req, raw, qid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    return answer(row, unescape(qid), b)
  end, "answer an open question: {key|index|text|cancel}")

  R("POST", "/threads/([^/]+)/answer", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if b.question ~= nil and type(b.question) ~= "string" then return err(400, "bad_request", "`question` must be an id") end
    return answer(row, b.question, b)
  end, "answer the thread's open question (the only one unless `question` names it): {question?, key|index|text|cancel}")

  -- every open question, a serve job's that names no thread included
  R("GET", "/questions", function()
    return ok({ api = M.API, questions = arr(Q().list()) })
  end, "every open agent question (choose) on this serve, threads' and other serve jobs'")

  R("POST", "/questions/([^/]+)", function(req, qid)
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    qid = unescape(qid)
    if not Q().pending[qid] then return err(404, "not_found", "no open question " .. qid) end
    local res, code, why = Q().answer(qid, b)
    if not res then
      return err(code == "stale_request" and 409 or code == "too_large" and 413 or 400,
        code == "stale_request" and "conflict" or code, tostring(why))
    end
    res.api = M.API
    return ok(res)
  end, "answer any open question: {key|index|text|cancel}")

  R("POST", "/threads/([^/]+)/commit", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    -- no message: the utility model writes one from the diff (BMUX-193)
    if b.message ~= nil and type(b.message) ~= "string" then return err(400, "bad_request", "`message` must be a string") end
    if b.repo ~= nil and type(b.repo) ~= "string" then return err(400, "bad_request", "`repo` must be a name") end
    -- the guards read git (branch, default branch): off the loop (BMUX-237)
    return held_offloop(req, row, "commit", function(held)
      return start_op(row, "commit", function(on_done)
        return T().commit(row.id, b.message, { confirmed = b.confirm == true, on_done = on_done, repo = b.repo })
      end, { held = held })
    end)
  end, "commit everything in the worktree with a Boggart-Thread trailer: {message?, confirm?, repo?} -> 202 {op}; "
    .. "with no message the utility model writes one from the diff (result.generated names it); "
    .. "a multi-repo thread commits `repo`, or every repository with changes (result.repos, partial when one failed)")

  R("POST", "/threads/([^/]+)/push", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if b.remote ~= nil and type(b.remote) ~= "string" then return err(400, "bad_request", "`remote` must be a name") end
    if b.repo ~= nil and type(b.repo) ~= "string" then return err(400, "bad_request", "`repo` must be a name") end
    -- the guards read git (branch, default branch): off the loop (BMUX-237)
    return held_offloop(req, row, "push", function(held)
      return start_op(row, "push", function(on_done)
        return T().push(row.id, { remote = b.remote, repo = b.repo, confirmed = b.confirm == true, on_done = on_done })
      end, { held = held })
    end)
  end, "push the thread's branch (never the default branch): {remote?, confirm?, repo?} -> 202 {op}; a multi-repo "
    .. "thread pushes `repo`, or every repository with commits (result.repos, partial when one failed)")

  R("POST", "/threads/([^/]+)/pr", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    for _, k in ipairs({ "title", "body", "base", "remote", "repo" }) do
      if b[k] ~= nil and type(b[k]) ~= "string" then return err(400, "bad_request", "`" .. k .. "` must be a string") end
    end
    -- the guards read git (branch, default branch): off the loop (BMUX-237)
    return held_offloop(req, row, "pr", function(held)
      return start_op(row, "pr", function(on_done)
        return T().pr(row.id, { title = b.title, body = b.body, base = b.base, remote = b.remote, repo = b.repo,
          confirmed = b.confirm == true, on_done = on_done })
      end, { held = held })
    end)
  end, "push the thread's branch and open a pull request with gh: {title?, body?, base?, remote?, confirm?, repo?} "
    .. "-> 202 {op}; a missing title or body is written by the utility model from the branch's commits; a multi-repo thread opens one per repository with commits, or in `repo` (result.repos, partial "
    .. "when one failed)")

  -- ---- the PR after it is opened (BMUX-46, BMUX-199, BMUX-201) ----
  R("GET", "/threads/([^/]+)/pr", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local q = query(req)
    if (q.refresh == "1" or q.refresh == "true") and poller and not poller:fresh(row.id) then
      poller:wake(row.id)
      pcall(function() poller:tick() end)
    end
    return ok({ api = M.API, thread_id = row.id, pr = pr_out(P().saved(row)), prs = arr(T().prs(row)),
      watch = P().watching(row), poll = poller and poller:view(row.id) or json.null })
  end, "the thread's pull request as last read: {pr: {number, url, state, draft, review, mergeable, head_sha, "
    .. "checks[{name, state: pass|fail|pending|skipped, url}], summary}, prs, watch, poll}; ?refresh=1 polls it now")

  R("POST", "/threads/([^/]+)/pr/refresh", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    -- a person's refresh is a gh call like the poll's (BMUX-276): inside the
    -- TTL of the last read it answers from that, and it counts in the budget
    local last = poller and poller:fresh(row.id)
    if last and P().unlinked(row, last.url) then last = nil end
    if not last and poller and not op_of[row.id] and not poller:take() then
      return op_err("rate_limited", "too many pull request reads in the last minute; try again shortly")
    end
    return start_op(row, "pr_status", function(on_done)
      if last then on_done({ pr = pr_out(last), cached = true }); return { pending = true } end
      return require("threadlife").async(function() return P().status(row) end, function(st, c, w)
        if not st then return on_done(nil, c, w) end
        if P().unlinked(TS().get(row.id), st.url) then       -- while gh was reading it
          return on_done(nil, "not_found", "pull request #" .. tostring(st.number) .. " was unlinked from this thread")
        end
        apply_status(row.id, st)
        if poller then poller:observe(row.id, st) end
        on_done({ pr = pr_out(st) })
      end, "pr_status")
    end, { allow_active = true })
  end, "read the thread's pull request and its checks through gh now (its linked PR, else one on its branch) -> 202 {op}")

  R("POST", "/threads/([^/]+)/links/unlink", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local number = math.tointeger(b.number)
    if (b.url == nil) == (b.number == nil) or (b.url ~= nil and type(b.url) ~= "string")
      or (b.number ~= nil and not number) then
      return err(400, "bad_request", "body must be {number} or {url} of a linked pull request")
    end
    local new, gone, why = P().unlink(row.id, { url = b.url, number = number })
    if not new then return op_err(gone, why) end
    pr_feedback_due[row.id] = nil
    if poller then poller:forget(row.id) end
    pr_event("thread:pr_unlinked", row.id, { number = gone.number, url = gone.url })
    bog.events.emit("thread:updated", { thread = T().public(new) })
    return ok({ api = M.API, thread_id = row.id, prs = arr(T().prs(new)) })
  end, "take a pull request off the thread: {number} or {url}; it is not linked again by the poll or a refresh, "
    .. "and nothing changes on GitHub")

  R("POST", "/threads/([^/]+)/pr/watch", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b or type(b.on) ~= "boolean" then return err(400, "bad_request", "body must be {on: true|false}") end
    local new, code, why = P().set_watch(row.id, b.on)
    if not new then return op_err(code, why) end
    if b.on and poller and #T().prs(new) > 0 then poller:wake(row.id) end
    pr_event("thread:pr_watch", row.id, { on = b.on })
    return ok({ api = M.API, thread_id = row.id, watch = b.on })
  end, "send a failing check to the agent as a follow-up turn, once per failure at a head: {on}")

  R("POST", "/threads/([^/]+)/pr/fix", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if b.checks ~= nil then
      if type(b.checks) ~= "table" then return err(400, "bad_request", "`checks` must be a list of names") end
      for _, n in ipairs(b.checks) do
        if type(n) ~= "string" then return err(400, "bad_request", "`checks` must be a list of names") end
      end
    end
    if #T().prs(row) == 0 then return err(404, "not_found", "the thread has no pull request") end
    if pr_fixing[row.id] then return err(409, "busy", "failing checks are already being sent") end
    return start_op(row, "pr_fix", function(on_done, o)
      return send_fix(row, nil, b.checks, on_done, o)
    end)
  end, "send the failing checks (all, or `checks` by name) with the tail of their logs to the agent as a turn: "
    .. "{checks?} -> 202 {op}; the op's result names the turn")

  R("POST", "/threads/([^/]+)/merge", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local method = b.method or "squash"
    if type(method) ~= "string" or not P().METHODS[method] then
      return err(400, "bad_request", "`method` must be squash, merge or rebase")
    end
    if b.sha ~= nil and (type(b.sha) ~= "string" or not b.sha:match("^%x%x%x%x%x%x%x+$") or #b.sha > 64) then
      return err(400, "bad_request", "`sha` must be a commit id")
    end
    local prs = T().prs(row)
    local st = P().saved(row)
    local number = (st and st.number) or (#prs > 0 and prs[#prs].number) or nil
    if not number then return err(404, "not_found", "the thread has no pull request (open one first)") end
    -- the merge is decided by perm as the command it amounts to (BMUX-201)
    local okg, gcode, gwhy = T().gate({ P().merge_command(number, method) }, b.confirm == true)
    if not okg then return op_err(gcode, gwhy) end
    -- force goes past failing checks and reviews: a rule that allows `gh pr
    -- merge` is not a yes to that (BMUX-274)
    if b.force == true and b.confirm ~= true then
      return op_err("confirm_required", "confirm to merge pull request #" .. tostring(number)
        .. " past failing or pending checks and requested changes (force)")
    end
    return start_op(row, "merge", function(on_done)
      return require("threadlife").async(function()
        local res, c, w, full = P().merge(row, { method = method, force = b.force == true, sha = b.sha })
        if full then apply_status(row.id, full) end
        if poller and full then
          poller:observe(row.id, full)
          -- in a merge queue, or not read back: the poll says how it ends
          if full.merge then poller:wake(row.id) end
        end
        if not res then return nil, c, w end
        if b.cleanup == true and res.merged then
          local cr, cc, cw = cleanup_work(TS().get(row.id) or row, { gh = true })
          res.cleanup = cr or { error = tostring(cw), code = cc }
        end
        return res
      end, on_done, "merge")
    end)
  end, "merge the thread's pull request with gh: {method: squash|merge|rebase, confirm?, force?, sha?, cleanup?} "
    .. "-> 202 {op}; refused when the PR head is not the reviewed sha (head_moved), conflicts (not_mergeable), "
    .. "or, unless force, checks fail or pend, changes were requested or it is a draft; cleanup runs the landed cleanup")

  R("POST", "/threads/([^/]+)/setup", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    local life = require("threadlife")
    local cfg = life.config(row.repo)
    if not cfg then return err(404, "not_found", "no setup: the repo's .boggart/project.json has no worktree block or thread.setup") end
    if type(cfg.setup) == "string" and not b.confirm and not life.setup_trusted(row.repo, cfg) then
      return err(428, "confirm_required", "run the repo's setup command in the worktree? " .. cfg.setup,
        { cmd = cfg.setup })
    end
    return start_op(row, "setup", function(on_done)
      return life.run_bootstrap(row.id, { confirmed = b.confirm == true, trust = b.trust == true,
        retry = b.retry == true, on_done = on_done })
    end)
  end, "run the repo's setup command once: {confirm?, trust?, retry?} -> 202 {op}")

  R("POST", "/threads/([^/]+)/cleanup", function(req, raw)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local b = body_table(req)
    if not b then return err(400, "bad_request", "body must be a JSON object") end
    if b.force ~= nil and type(b.force) ~= "boolean" then return err(400, "bad_request", "`force` must be a boolean") end
    if active[row.id] then return err(409, "turn_active", "a turn is " .. active[row.id].state .. " in this thread") end
    -- gc and the auto pass keep the thread this serve is bound to; naming it
    -- here takes a yes of its own (BMUX-265)
    if b.force ~= true and b.dry_run ~= true and bound_here(row.id, row) then
      return err(409, "bound", "thread " .. row.id .. " is the one this serve is bound to (its current thread, or it "
        .. "runs inside the worktree); send force: true (--force) to clean it up anyway")
    end
    return start_op(row, "cleanup", function(on_done)
      return require("threadlife").async(function() return cleanup_work(row, b) end, on_done, "cleanup")
    end)
  end, "after landing: archive the thread, remove its worktree, delete its branch, collapse its refs "
    .. "(only once its commits are in the default branch or its PR merged): {gh?, fetch?, discard?, dry_run?, force?} -> 202 {op}; "
    .. "409 bound for the thread this serve is bound to (force)")

  R("GET", "/threads/([^/]+)/ops/([%w_]+)", function(req, raw, oid)
    local row, e1, e2, e3 = load(raw)
    if not row then return e1, e2, e3 end
    local o = ops[oid]
    -- a hold (an op's guards, a DELETE or cleanup) is an op only while it lasts
    if not o and op_of[row.id] and op_of[row.id].id == oid then o = op_of[row.id] end
    if not o or o.thread_id ~= row.id then return err(404, "not_found", "no operation " .. oid) end
    return ok({ api = M.API, op = op_view(o) })
  end, "an operation's state and result (commit, push, revert..., or the cleanup or removal holding the thread)")
end

-- ---- lifecycle -------------------------------------------------------------------
local handles = {}

-- ---- auto cleanup on landing (BMUX-258) -----------------------------------------
-- threads.auto_cleanup, off by default. When on, the serve looks every
-- AUTO_CLEANUP_INTERVAL_S for threads that have landed (merged into
-- origin/<default> after a fetch, cherry-picked, or a PR gh reports merged)
-- and cleans each one up through threadlife.cleanup: the same path and the
-- same refusals as POST /threads/:id/cleanup and gc. A dirty, busy (a turn or
-- an op here, another process's lease) or bound thread is kept, and a head
-- that moved after it was judged keeps it too (head_moved). Nothing else that
-- gc does happens here: no job worktrees, no ref collapsing, no orphans.
-- Venus ruling ben-2026-10-24-18: worktrees live exactly as long as their packet.
-- On: kv `config.threads.auto_cleanup` = on, or BOGGART_THREADS_AUTO_CLEANUP=1
-- (the environment wins when set). Read at every tick, so it can be switched
-- without a restart. BOGGART_THREADS_AUTO_CLEANUP_INTERVAL_S sets the period.
local auto_timer, auto_running = nil, nil
local function onoff(v)
  if v == nil then return nil end
  v = tostring(v):lower()
  if v == "on" or v == "1" or v == "true" or v == "yes" then return true end
  if v == "off" or v == "0" or v == "false" or v == "no" or v == "" then return false end
  return nil
end
function M.auto_cleanup_on()
  local e = onoff(os.getenv("BOGGART_THREADS_AUTO_CLEANUP"))
  if e ~= nil then return e end
  local okk, v = pcall(function() return bog.store.kv_get("config.threads.auto_cleanup") end)
  return okk and onoff(v) == true or false
end
function M.set_auto_cleanup(on)
  bog.store.kv_set("config.threads.auto_cleanup", on and "on" or "off")
  return on and true or false
end

-- auto_tick() -> true when a pass started. One pass at a time, never while a
-- gc runs.
function M.auto_tick()
  if auto_running or gc_running or not M.auto_cleanup_on() then return false end
  local o = { kind = "auto_cleanup", state = "running", started_at = os.time() }
  auto_running = o
  require("threadlife").async(function()
    return require("threadlife").gc({ landed_only = true, fetch = true, pid = require("uv").os_getpid(),
      busy = function(id) return active[id] ~= nil or op_of[id] ~= nil or K().busy(id) ~= nil end,
      claim = function(id) return claim(id, "cleanup") end, bound = bound_here })
  end, function(res, c, w)
    o.ended_at = os.time()
    if auto_running == o then auto_running = nil end
    if res then o.state, o.result = "done", res
    else o.state, o.code, o.error = "failed", c or "internal", tostring(w or c) end
    M.last_auto = o
    for _, t in ipairs(res and res.cleaned or {}) do
      dirty[t.id], diffsum[t.id] = nil, nil
      fu_clear(t.id)
      local row = TS().get(t.id)
      if row then
        bog.events.emit("thread:cleaned", { thread_id = t.id, auto = true, how = t.how })
        bog.events.emit("thread:updated", { thread = T().public(row) })
      end
    end
  end, "auto_cleanup")
  return true
end

function M.auto_busy() return auto_running ~= nil end

-- auto_settle_idle_s() -> seconds a thread may sit untouched before the serve
-- settles it; 0 turns the idle settle off. BOGGART_THREADS_AUTO_SETTLE_IDLE_S
-- wins, else kv config.threads.auto_settle_idle_s, else AUTO_SETTLE_IDLE_S.
-- Read at every tick, so it can change without a restart.
function M.auto_settle_idle_s()
  local v = tonumber(os.getenv("BOGGART_THREADS_AUTO_SETTLE_IDLE_S") or "")
  if not v then
    local okk, kv = pcall(function() return bog.store.kv_get("config.threads.auto_settle_idle_s") end)
    v = okk and tonumber(kv) or nil
  end
  v = v or M.AUTO_SETTLE_IDLE_S
  return v > 0 and v or 0
end

-- auto_settle_tick(now?) -> ids settled. A thread settles when it has been
-- idle past auto_settle_idle_s() and nothing in it is waiting on a person:
-- no turn, op or queued follow-up, no parked approval or question, no
-- interrupted turn to resume. Pinned threads never settle on their own, and
-- archived, removed and moved ones are already out of the active view.
function M.auto_settle_tick(now)
  local limit = M.auto_settle_idle_s()
  if limit <= 0 then return {} end
  now = now or os.time()
  local okl, rows = pcall(TS().list, {})
  local out = {}
  for _, r in ipairs(okl and rows or {}) do
    local meta = type(r.meta) == "table" and r.meta or {}
    local id = r.id
    local last = math.max(tonumber(r.updated) or 0, last_activity[id] or 0)
    if r.state ~= "removed" and r.state ~= "archived" and r.state ~= "moved" and r.state ~= "running"
        and meta.settled ~= true and meta.pinned ~= true and type(meta.interrupted) ~= "table"
        and not active[id] and not op_of[id] and #(followups[id] or {}) == 0
        and now - last >= limit then
      local okp, pend = pcall(pending_for, r)
      local okq, qs = pcall(function() return Q().list({ thread_id = id }) end)
      if (okp and #pend == 0) and (okq and #qs == 0) and auto_settle(id, "idle") then
        out[#out + 1] = id
      end
    end
  end
  return out
end
-- auto_timer_on() -> bool: this serve runs the auto cleanup timer
function M.auto_timer_on() return auto_timer ~= nil end

function M.auto_interval()
  local secs = tonumber(os.getenv("BOGGART_THREADS_AUTO_CLEANUP_INTERVAL_S") or "") or M.AUTO_CLEANUP_INTERVAL_S
  return tonumber(secs) or 0
end

function M.start_auto_cleanup()
  M.stop_auto_cleanup()
  local ms = math.floor(M.auto_interval() * 1000)
  if ms <= 0 then return end
  local uv = require("uv")
  auto_timer = uv.new_timer()
  -- closed by M.stop (control.stop), so it never outlives the serve
  uv.timer_start(auto_timer, ms, ms, function() pcall(M.auto_tick); pcall(M.auto_settle_tick) end)
end

function M.stop_auto_cleanup()
  if auto_timer then
    local uv = require("uv")
    pcall(uv.timer_stop, auto_timer)
    if not uv.is_closing(auto_timer) then pcall(uv.close, auto_timer) end
    auto_timer = nil
  end
end

-- Called by control.start: reset the in-memory tables (a fresh epoch, so a
-- client holding an old seq knows to start over) and recover rows a previous
-- process left mid-turn.
function M.start(opts)
  opts = opts or {}
  M.stop()
  -- the serve's own model, before any thread's turn sets one (BMUX-204)
  pcall(function() require("threadmodel").install() end)
  active, turns_by_job, finished, ops, op_of, dirty, dirty_job = {}, {}, {}, {}, {}, {}, {}
  diff_ops, claim_ops = {}, {}
  gc_ops, gc_running = {}, nil
  open_ops, open_order, opening, integrating = {}, {}, {}, nil
  diffsum = {}
  last_activity, sid_cache, logs, global_log, seq, running_job = {}, {}, {}, {}, 0, nil
  epoch = (serve and serve.token and serve.token(6)) or tostring(os.time())
  K().detached = true
  -- queued follow-ups the rows kept across the restart (BSWARM-63)
  fu_restore()
  local okl, rows = pcall(TS().list, { state = "running" })
  if okl then
    -- a row another live process still drives (a run job's parent holds
    -- its lease) is running for real; only orphans go back to idle
    local okp, me = pcall(require("uv").os_getpid)
    for _, r in ipairs(rows) do
      local okh, holder = pcall(TS().lease_other, r.id, okp and me or nil)
      -- a run job's detached child outlives a parent that died: while it
      -- runs on this host the row is not an orphan (BMUX-237)
      -- (the same process: its start time must match, so a reused pid
      -- does not keep a finished job's row running, BMUX-253)
      local rj = type(r.meta) == "table" and type(r.meta.runjob) == "table" and r.meta.runjob or nil
      local okc, child_alive = pcall(require("runjob").child_running, rj)
      child_alive = okc and child_alive
      if not (okh and holder) and not child_alive then
        if rj and rj.child_pid ~= nil then pcall(require("runjob").clear_child, r.id) end
        pcall(TS().set, r.id, { state = "idle" })
        -- the previous process stopped during this thread's turn: say so in
        -- its turn list rather than leave the turn before it as the last state
        finished[r.id] = stored_turns(r)
        -- a drain marks its threads itself (reason "shutdown"); a row still
        -- running here was cut off by a crash (BSWARM-41)
        local tid_ = "interrupted_" .. os.time()
        remember({ id = tid_, thread_id = r.id, state = "interrupted", ok = false, reason = "crash",
          ended_at = os.time(), error = "the serve stopped during this turn" })
        set_interrupted(r.id, "crash", tid_, { goal = type(r.meta) == "table" and r.meta.turn_goal or nil })
      end
    end
  end
  -- dirty and diff for every live thread, so the first list after a start
  -- has them as soon as git answers
  local oka, all = pcall(TS().list, {})
  if oka then
    for _, r in ipairs(all) do
      if not finished[r.id] then
        local st = stored_turns(r)
        if #st > 0 then finished[r.id] = st end
      end
      if r.state ~= "removed" then refresh_dirty(r.id) end
    end
  end
  local ev = bog.events
  -- the timer belongs to `boggart serve`; the in-process serve of a `boggart
  -- thread` command (threadcli) passes auto_cleanup = false
  if opts.auto_cleanup ~= false then M.start_auto_cleanup() end
  -- the PR poll likewise (BMUX-46); BOGGART_PR_POLL=0 turns it off
  if opts.auto_cleanup ~= false and pr_poll_on() then start_pr_poll() end
  handles[#handles + 1] = ev.on("thread:pr_opened", function(_, d)
    if poller and type(d) == "table" and type(d.thread_id) == "string" then poller:wake(d.thread_id) end
  end, { desc = "threadapi: poll a new PR", source = "threadapi.lua" })
  -- a push starts new checks: read them now, also after the poll backed off
  -- or expired (BMUX-276)
  handles[#handles + 1] = ev.on("thread:pushed", function(_, d)
    if poller and type(d) == "table" and type(d.thread_id) == "string" then poller:wake(d.thread_id) end
  end, { desc = "threadapi: poll a pushed PR", source = "threadapi.lua" })
  handles[#handles + 1] = ev.on("serve:running", on_running, { desc = "threadapi: turn start", source = "threadapi.lua" })
  handles[#handles + 1] = ev.on("serve:done", on_done, { desc = "threadapi: turn end", source = "threadapi.lua" })
  handles[#handles + 1] = ev.on("*", function(name, data)
    local tid = thread_of(name, data)
    if tid or NO_THREAD[name] then record(tid, name, ev.recorded(data)) end
    -- a thread that ended by any path (archive, land cleanup, removal) closes
    -- its idle terminals (BMUX-203); only threads holding one are looked up
    if tid and name:find("^thread:") and name ~= "thread:terminals_closed" and TT().has(tid) then
      local okr, row = pcall(TS().get, tid)
      if okr and row and TT().ENDED[row.state] then pcall(TT().ended, tid) end
    end
  end, { desc = "threadapi: per-thread event log", source = "threadapi.lua" })
end

function M.stop()
  for _, h in ipairs(handles) do pcall(bog.events.off, h) end
  handles = {}
  K().detached = false
  M.stop_auto_cleanup()
  stop_pr_poll()
  pr_fixing = {}
end

-- Test and embedder access to what the routes see.
function M.active(id) return turn_view(active[id]) end
-- the thread whose turn is serve job `jid` (the Fleet roster, BMUX-161)
function M.thread_of_job(jid)
  if jid == nil then return nil end
  for tid, t in pairs(active) do if tostring(t.id) == tostring(jid) then return tid end end
  return nil
end
function M.epoch() return epoch end

function M.install(C)
  control = C
  routes(C)
end

return M
