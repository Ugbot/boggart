-- claims.lua -- a shared "blackboard" of which agent is editing which file, so
-- concurrent agents coordinate instead of colliding. The registry is a table in
-- the local store, so the coroutines of one swarm and every other boggart
-- process on the machine read the same claims; a coordinator hands out work,
-- and agents claim the files they touch.
--
-- It is ADVISORY: a claim warns and coordinates, it does not physically lock a
-- file. The strong isolation is a git worktree per agent (see
-- docs/git-integration.md) -- separate working directories cannot collide at
-- all. Claims are for the cases worktrees do not cover: agents deliberately
-- sharing one tree, and non-git files (a folder of documents) where there are no
-- worktrees to hand out. Where the per-agent blackboard (lua/blackboard.lua)
-- holds one agent's private beliefs, this holds the shared truth all agents read.
local M = {}

M.LIMITS = { claims = 4096 }

-- What the edit tools (write, edit, multi_edit, apply_patch) do when the file
-- they are about to change is claimed by another agent. They always take the
-- write claim themselves, so a coordinator sees who is touching what without
-- the model calling `claim`. "warn" (the default) lets the edit through with a
-- note, because a claim is advisory and a lone agent must never be blocked by a
-- stale entry; "refuse" turns contention into a failed call, for runs where
-- agents share one tree and a collision is worse than a retry. Set here or with
-- BOGGART_CLAIMS=refuse|warn (the environment wins, so a run can opt in without
-- editing code).
M.MODE = "warn"

function M.mode()
  local env = os.getenv("BOGGART_CLAIMS")
  if env == "refuse" or env == "warn" then return env end
  return M.MODE == "refuse" and "refuse" or "warn"
end

-- A string, since it is stored and compared as one; a session id is a number.
function M.current()
  return tostring((bog and bog.current_agent)
    or (bog and bog.session and bog.session.id)
    or "main")
end

-- Light normalisation so "./a" and "a" are the same claim. Not a realpath (sys
-- is not always present); enough to stop the obvious ways two agents miss each
-- other on the same file.
local function norm(path)
  path = tostring(path or "")
  path = path:gsub("/+", "/"):gsub("^%./", "")
  while true do
    local n
    path, n = path:gsub("/%./", "/")
    if n == 0 then break end
  end
  return path
end

-- ---- where claims live -------------------------------------------------------
-- In the local store (bog.db), so every boggart process on this machine --
-- bmux server agents, Studio, workers, a CLI -- sees the same claims, not just
-- the coroutines of one process (BSWARM-53). A row is one holder's claim on one
-- path. Two kinds of owner:
--
--   attached  owner_pid/owner_host/owner_started name the process that took it.
--             It lives while that process does AND its lease is unexpired; the
--             process renews the lease on every tool call (M.touch), so a
--             crash frees its files at once on this host (pid probe) and within
--             one lease elsewhere (no probe across hosts).
--   detached  owner_pid 0: a claim that outlives the process that made it,
--             e.g. `tracker claim` from the CLI linking paths to a ticket
--             (BPROJ-30). It lives until its lease runs out or it is released,
--             and belongs to its holder name in any process.
--
-- Dead and expired rows are deleted when a claim, list or holder query meets
-- them, so nothing has to sweep. Before the store is open (a bare --eval
-- script) a private in-memory database stands in: claims are then
-- process-local, exactly what they were before the store held them.
M.LEASE_S = 60          -- an attached claim's lease, renewed per tool call
M.RENEW_EVERY_S = 5     -- at most one renewal write per this many seconds

function M.lease_s()
  local v = tonumber(os.getenv("BOGGART_CLAIMS_LEASE") or "")
  if v and v > 0 then return math.floor(v) end
  return M.LEASE_S
end

-- Seconds. Replaceable so a test can step past a lease without sleeping.
M.now = os.time

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS file_claims (
  path TEXT NOT NULL,
  holder TEXT NOT NULL,                  -- agent id or a name the claimer gave
  mode TEXT NOT NULL,                    -- write | read
  ticket TEXT NOT NULL DEFAULT '',       -- tracker key the work is for, or ''
  intent TEXT NOT NULL DEFAULT '',       -- what the holder means to do, or ''
  owner_pid INTEGER NOT NULL DEFAULT 0,  -- 0: detached (lease only)
  owner_host TEXT NOT NULL DEFAULT '',   -- which machine's pid that is: owner().host
  owner_started TEXT,
  lease_until INTEGER NOT NULL,          -- seconds
  created INTEGER,
  owner_name TEXT NOT NULL DEFAULT '',   -- threadstore.machine(), for same_machine
  owner_mid TEXT NOT NULL DEFAULT '',
  owner_space TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (path, holder, owner_host, owner_pid)
);
CREATE INDEX IF NOT EXISTS file_claims_owner ON file_claims(owner_host, owner_pid);
CREATE INDEX IF NOT EXISTS file_claims_ticket ON file_claims(ticket);
]]

local private, ready_for
local function conn()
  local c = bog and bog.db
  if not c then
    if not private then private = assert(db.open(":memory:")) end
    c = private
  end
  if ready_for ~= c then
    assert(c:exec(SCHEMA))
    -- stores made before claims carried an intent (bb.claim, BSWARM-74), or
    -- what machine they are from. Another process may add one at the same time.
    local function has(name)
      for _, col in ipairs(c:query("PRAGMA table_info(file_claims)") or {}) do
        if col.name == name then return true end
      end
      return false
    end
    for _, name in ipairs({ "intent", "owner_name", "owner_mid", "owner_space" }) do
      if not has(name) then
        local ok, e = c:exec("ALTER TABLE file_claims ADD COLUMN " .. name .. " TEXT NOT NULL DEFAULT ''")
        if not ok and not has(name) then error(e, 0) end
      end
    end
    ready_for = c
  end
  return c
end

-- This process as an owner. host is the key its rows are found by: what tells
-- its pid from the same number elsewhere, and does not change while it runs (a
-- hostname does, on macOS, with the network). A row of any other owner is
-- judged by here(), not by comparing keys.
local me
local function owner()
  if me then return me end
  local TS = require("threadstore")
  local pid, m = sys.pid(), TS.machine()
  me = { pid = pid, host = m.space or m.mid or m.host, started = TS.pid_started(pid) or "",
    name = m.host or "", mid = m.mid or "", space = m.space or "" }
  return me
end

-- Can the owner of row r be probed from here (threadstore.same_machine)? A row
-- from before the machine was kept has its id, or its hostname, as owner_host.
local function here(r)
  local function known(s) if s ~= "" then return s end end
  local name = known(r.owner_name)
  return require("threadstore").same_machine({ host = name or r.owner_host, space = known(r.owner_space),
    mid = known(r.owner_mid) or (not name and r.owner_host or nil) })
end

-- Is row r still held? Our own rows are, without a lease check: we are alive,
-- and a row under our pid but another start token is a dead predecessor's.
local function live(r, t)
  local o = owner()
  if r.owner_pid ~= 0 and r.owner_host == o.host and r.owner_pid == o.pid then
    return (r.owner_started or "") == o.started
  end
  if r.lease_until <= t then return false end
  if r.owner_pid == 0 or not here(r) then return true end
  local TS = require("threadstore")
  if not TS.pid_alive(r.owner_pid) then return false end
  if r.owner_started and r.owner_started ~= "" then
    local tok = TS.pid_started(r.owner_pid)
    if tok and tok ~= r.owner_started then return false end
  end
  return true
end

-- Does row r belong to `agent` here? An attached row only in this process; a
-- detached row by its holder name wherever the agent runs.
local function mine(r, agent)
  if r.holder ~= agent then return false end
  if r.owner_pid == 0 then return true end
  local o = owner()
  return r.owner_pid == o.pid and r.owner_host == o.host
end

local function describe(kind, r)
  local s = "held for " .. kind .. " by " .. r.holder
  if r.ticket ~= "" then s = s .. " for " .. r.ticket end
  if (r.intent or "") ~= "" then s = s .. " (" .. r.intent .. ")" end
  local o = owner()
  if r.owner_pid ~= 0 and not (r.owner_pid == o.pid and r.owner_host == o.host) then
    local on = not here(r) and (r.owner_name ~= "" and r.owner_name or r.owner_host)
    s = s .. " (pid " .. r.owner_pid .. (on and (" on " .. on) or "") .. ")"
  end
  return s
end

-- One write transaction. BEGIN IMMEDIATE takes the write lock before the read,
-- so two processes deciding on the same free path cannot both take it. Inside
-- a caller's transaction that is not allowed, and a savepoint nests instead.
local function atomic(c, fn)
  local sp = false
  local ok, e = c:exec("BEGIN IMMEDIATE")
  if not ok then
    if not tostring(e):find("within a transaction", 1, true) then error(e, 0) end
    assert(c:exec("SAVEPOINT claims")); sp = true
  end
  local res = table.pack(pcall(fn))
  if res[1] then
    assert(c:exec(sp and "RELEASE claims" or "COMMIT"))
  else
    if sp then c:exec("ROLLBACK TO claims"); c:exec("RELEASE claims") else c:exec("ROLLBACK") end
    error(res[2], 0)
  end
  return table.unpack(res, 2, res.n)
end

-- The live rows on `path` (deleting the dead ones met on the way).
local function rows_for(c, path, t)
  local out = {}
  for _, r in ipairs(c:query("SELECT rowid AS rid, * FROM file_claims WHERE path=? ORDER BY created, holder",
                             { path }) or {}) do
    if live(r, t) then out[#out + 1] = r
    else c:run("DELETE FROM file_claims WHERE rowid=?", { r.rid }) end
  end
  return out
end

local have_attached = false
local last_touch = 0

local function claim_one(c, path, mode, agent, opts, t)
  local others, own = {}, false
  local o = owner()
  local pid, host = 0, ""
  if not opts.detached then pid, host = o.pid, o.host end
  for _, r in ipairs(rows_for(c, path, t)) do
    if not mine(r, agent) then others[#others + 1] = r
    elseif r.owner_pid == pid and r.owner_host == host then own = true end
  end
  for _, r in ipairs(others) do
    if r.mode == "write" then return nil, describe("write", r) end
  end
  if mode == "write" then
    for _, r in ipairs(others) do
      if r.mode == "read" then return nil, describe("read", r) end
    end
  end
  if not own then
    local n = c:query("SELECT COUNT(*) AS n FROM file_claims")[1].n
    assert(n < M.LIMITS.claims, "claim table budget exhausted")
  end
  local lease = opts.detached and (tonumber(opts.lease) or M.lease_s()) or M.lease_s()
  -- an upgrade to write sticks; a read claim never downgrades a write
  local att = pid ~= 0
  assert(c:run("INSERT INTO file_claims(path, holder, mode, ticket, owner_pid, owner_host, owner_started, "
    .. "lease_until, created, intent, owner_name, owner_mid, owner_space) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?) "
    .. "ON CONFLICT(path, holder, owner_host, owner_pid) DO UPDATE SET "
    .. "mode = CASE WHEN file_claims.mode='write' THEN 'write' ELSE excluded.mode END, "
    .. "ticket = CASE WHEN excluded.ticket<>'' THEN excluded.ticket ELSE file_claims.ticket END, "
    .. "intent = CASE WHEN excluded.intent<>'' THEN excluded.intent ELSE file_claims.intent END, "
    .. "lease_until = excluded.lease_until",
    { path, agent, mode, opts.ticket or "", pid, host, att and o.started or "", t + lease, t,
      tostring(opts.intent or ""), att and o.name or "", att and o.mid or "", att and o.space or "" }))
  if att then have_attached = true end
  return true
end

-- claim(path, mode, agent, opts) -> true | nil, holder_description
-- mode "write" is exclusive; "read" is shared with other readers but not a writer.
-- opts: { ticket = "KEY" } links the claim to a tracker ticket; { intent =
-- "add retry" } says what for; { detached = true, lease = seconds } makes it
-- outlive this process (see above).
function M.claim(path, mode, agent, opts)
  path = norm(path)
  agent = tostring(agent or M.current())
  mode = mode == "read" and "read" or "write"
  opts = opts or {}
  local c = conn()
  local t = M.now()
  local ok, held = atomic(c, function() return claim_one(c, path, mode, agent, opts, t) end)
  M.touch()
  return ok, held
end

-- claim_many(paths, mode, agent, opts) -> true | nil, path, holder_description
-- All or none: the first contested path undoes the rest of the batch.
function M.claim_many(paths, mode, agent, opts)
  agent = tostring(agent or M.current())
  mode = mode == "read" and "read" or "write"
  opts = opts or {}
  local c = conn()
  local t = M.now()
  local ok, bad, held = pcall(atomic, c, function()
    for _, p in ipairs(paths) do
      local got, why = claim_one(c, norm(p), mode, agent, opts, t)
      if not got then error({ path = norm(p), held = why }, 0) end
    end
    return true
  end)
  if ok then return true end
  if type(bad) == "table" then return nil, bad.path, bad.held end
  error(bad, 0)
end

-- touch() renews this process's attached leases. Called on every tool call
-- (lua/invoke.lua); throttled, and free when this process holds nothing.
function M.touch()
  if not have_attached then return end
  local t = M.now()
  -- a clock that stepped back (or a test's) renews rather than waiting it out
  if t >= last_touch and t - last_touch < M.RENEW_EVERY_S then return end
  last_touch = t
  local o = owner()
  local r = conn():run("UPDATE file_claims SET lease_until=? WHERE owner_pid=? AND owner_host=?",
                       { t + M.lease_s(), o.pid, o.host })
  if r and r.changes == 0 then have_attached = false end
end

-- release(path, agent, opts): this process's claim by `agent`; with opts.detached
-- the agent's detached claim on the path instead.
function M.release(path, agent, opts)
  path = norm(path)
  agent = tostring(agent or M.current())
  local c = conn()
  if opts and opts.detached then
    c:run("DELETE FROM file_claims WHERE path=? AND holder=? AND owner_pid=0", { path, agent })
  else
    local o = owner()
    c:run("DELETE FROM file_claims WHERE path=? AND holder=? AND owner_pid=? AND owner_host=?",
          { path, agent, o.pid, o.host })
  end
end

-- Drop everything an agent holds in this process -- wired to the scheduler's
-- actor exit so a dead agent does not hold files hostage. Detached claims stay:
-- they were made to outlive whoever made them.
function M.release_all(agent)
  agent = tostring(agent or M.current())
  local o = owner()
  conn():run("DELETE FROM file_claims WHERE holder=? AND owner_pid=? AND owner_host=?", { agent, o.pid, o.host })
end

-- release_ticket(key, paths?) -> n: drop the detached claims linked to a
-- ticket (all of them, or only these paths).
function M.release_ticket(key, paths)
  local c = conn()
  local n = 0
  if paths and #paths > 0 then
    for _, p in ipairs(paths) do
      local r = c:run("DELETE FROM file_claims WHERE ticket=? AND owner_pid=0 AND path=?", { key, norm(p) })
      n = n + (r and r.changes or 0)
    end
  else
    local r = c:run("DELETE FROM file_claims WHERE ticket=? AND owner_pid=0", { key })
    n = r and r.changes or 0
  end
  return n
end

local function shape(path, rows)
  local e = { path = path, writer = nil, readers = {}, ticket = nil, holders = {} }
  local seen = {}
  for _, r in ipairs(rows) do
    e.holders[#e.holders + 1] = { holder = r.holder, mode = r.mode, ticket = r.ticket ~= "" and r.ticket or nil,
      intent = (r.intent or "") ~= "" and r.intent or nil,
      pid = r.owner_pid ~= 0 and r.owner_pid or nil, host = r.owner_host ~= "" and r.owner_host or nil,
      lease_until = r.lease_until }
    if r.mode == "write" then
      e.writer = e.writer or r.holder
      if r.ticket ~= "" then e.ticket = e.ticket or r.ticket end
    elseif not seen[r.holder] then
      seen[r.holder] = true
      e.readers[#e.readers + 1] = r.holder
    end
  end
  table.sort(e.readers)
  e.writer_principal = e.writer and M.principal_of(e.writer) or nil
  e.reader_principals = {}
  for i, a in ipairs(e.readers) do e.reader_principals[i] = M.principal_of(a) or false end
  return e
end

-- holder(path) -> { writer, readers, ticket, holders } | nil
function M.holder(path)
  path = norm(path)
  local c = conn()
  local rows = atomic(c, function() return rows_for(c, path, M.now()) end)
  if #rows == 0 then return nil end
  return shape(path, rows)
end

-- The principal behind a claim's holder (BTEAM-8): holders are agent ids,
-- which are session ids in a swarm, so the person or agent that answers for an
-- edit is one lookup away. nil when the holder is not a session ("main") or
-- nothing is recorded.
function M.principal_of(agent)
  local ok, id = pcall(function() return require("principals").of_session(agent) end)
  return ok and id or nil
end

-- list(filter) -> { {path, writer, readers, ticket, holders} }, every live claim
-- in the store; filter.ticket keeps those linked to one ticket.
function M.list(filter)
  local c = conn()
  local t = M.now()
  return atomic(c, function()
    local paths = {}
    local sql, p = "SELECT DISTINCT path FROM file_claims ORDER BY path", {}
    if filter and filter.ticket then
      sql, p = "SELECT DISTINCT path FROM file_claims WHERE ticket=? ORDER BY path", { filter.ticket }
    end
    for _, r in ipairs(c:query(sql, p) or {}) do paths[#paths + 1] = r.path end
    local out = {}
    for _, path in ipairs(paths) do
      local rows = rows_for(c, path, t)
      if filter and filter.ticket then
        local keep = {}
        for _, r in ipairs(rows) do if r.ticket == filter.ticket then keep[#keep + 1] = r end end
        rows = keep
      end
      if #rows > 0 then out[#out + 1] = shape(path, rows) end
    end
    return out
  end)
end

-- One line per claimed path: who writes, who reads, and for which ticket, with
-- the pid when the holder is another process.
function M.lines(rows)
  local o = owner()
  local out = {}
  for _, r in ipairs(rows) do
    local parts = {}
    for _, h in ipairs(r.holders) do
      local s = h.mode .. ":" .. h.holder
      if h.ticket then s = s .. "[" .. h.ticket .. "]" end
      if h.pid and not (h.pid == o.pid and h.host == o.host) then s = s .. "(pid " .. h.pid .. ")" end
      local who = M.principal_of(h.holder)
      if who then s = s .. " (" .. who .. ")" end
      parts[#parts + 1] = s
    end
    out[#out + 1] = string.format("%-40s %s", r.path, table.concat(parts, "  "))
  end
  return out
end

-- ---- the tools the model is offered ----------------------------------------

M.tools = {
  claim = {
    description = "Claim a file before editing it, so other agents know it is taken "
      .. "(advisory; real isolation is a worktree). mode 'write' is exclusive, 'read' "
      .. "is shared. Fails with the current holder if someone else has it -- pick other "
      .. "work rather than colliding.",
    input_schema = { type = "object",
      properties = {
        path = { type = "string" },
        mode = { type = "string", description = "write (default) | read" },
      }, required = { "path" } },
    run = function(a)
      if type(a.path) ~= "string" then return "Tool error: [validation_error] claim requires 'path'" end
      local mode = a.mode == "read" and "read" or "write"
      local ok, held = M.claim(a.path, mode)
      if not ok then return "unavailable: " .. a.path .. " is " .. held .. " -- claim other work" end
      return string.format("claimed %s for %s", a.path, mode)
    end,
  },

  release = {
    description = "Release a file you claimed, so other agents can take it.",
    input_schema = { type = "object",
      properties = { path = { type = "string" } }, required = { "path" } },
    run = function(a)
      if type(a.path) ~= "string" then return "Tool error: [validation_error] release requires 'path'" end
      M.release(a.path)
      return "released " .. a.path
    end,
  },

  claims = {
    description = "Show which agent is editing which file (the shared edit blackboard), "
      .. "across every boggart process on this machine.",
    input_schema = { type = "object", properties = {} },
    run = function()
      local rows = M.list()
      if #rows == 0 then return "(no files claimed)" end
      return table.concat(M.lines(rows), "\n")
    end,
  },
}

return M
