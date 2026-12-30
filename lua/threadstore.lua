-- threadstore.lua -- the thread record: one row per piece of work, tying it to
-- the session that holds its conversation, the checkout it runs in (repo, cwd,
-- branch, base) and the process that currently owns it.
--
-- Not to be confused with lua/thread.lua (the swarm actor) or the swarm
-- `thread_*` helpers in store.lua, which are session rows with swarm columns.
-- A thread record is a level above a session: it outlives a process, and every
-- surface (CLI, studio, bmux, serve) names the same piece of work by its id.
--
-- Ids are `t_` followed by 16 characters of base32 over 80 bits: a 48-bit
-- millisecond timestamp, then 32 random bits from the C entropy source. The
-- digit alphabet is the lowercase RFC 4648 set (a-z, 2-7) put in ASCII order,
-- so comparing two ids as strings compares their creation times. Ids made in
-- the same millisecond by this process count upwards from the previous one, so
-- the order holds inside a millisecond too. This is the one thread id; later
-- layers refer to a thread by it and never mint their own.
--
-- The table is created in store.lua's SCHEMA (CREATE TABLE IF NOT EXISTS), so a
-- store that predates it gains it on open with no schema version bump. `meta`
-- is a JSON object for overlays; core puts nothing there.
local json = require("json")
local uv = require("uv")
local M = {}

M.STATES = { "draft", "running", "idle", "waiting", "done", "archived", "removed", "landed",
  "setup_failed", "moved" }
local VALID_STATE = {}
for _, s in ipairs(M.STATES) do VALID_STATE[s] = true end

-- Columns a caller may write. id, created, updated and the owner/lease columns
-- are managed here (the owner columns go through lease()).
local FIELDS = {
  title = "text", session_id = "int", repo = "text", cwd = "text", branch = "text",
  base = "text", base_sha = "text", model = "text", provider = "text", state = "state",
  managed = "bool", parent_thread = "text", meta = "json",
}
local COLUMNS = "id,title,session_id,repo,cwd,branch,base,base_sha,model,provider,state,"
  .. "managed,parent_thread,owner_pid,owner_host,lease_until,created,updated,meta"

local function db()
  if not bog.db then bog.store.open() end
  return bog.db
end

-- Wall-clock milliseconds. uv.now() is the loop's monotonic clock and does not
-- survive a restart, so it cannot be compared with a stored timestamp.
local function now_ms()
  local s, us = uv.gettimeofday()
  if s then return s * 1000 + (us or 0) // 1000 end
  return os.time() * 1000
end

-- ---- ids -------------------------------------------------------------------
local ALPHABET = "234567abcdefghijklmnopqrstuvwxyz"
local last_ms, last_rand = -1, 0

local function rand32()
  local hex = serve and serve.token and serve.token(4)
  local v = hex and tonumber(hex:sub(1, 8), 16)
  if v then return v end
  -- No entropy source: ids stay unique within the process through the counter
  -- below, and the timestamp keeps them apart across processes in practice.
  return math.random(0, 0xffffffff)
end

-- 80 bits (ms:48 | rand:32) as 16 base32 digits, most significant first.
local function encode(ms, r)
  local out = {}
  for i = 15, 0, -1 do
    local shift = i * 5
    local d
    if shift >= 32 then
      d = (ms >> (shift - 32)) & 31
    elseif shift + 5 <= 32 then
      d = (r >> shift) & 31
    else
      d = ((r >> shift) | (ms << (32 - shift))) & 31
    end
    out[#out + 1] = ALPHABET:sub(d + 1, d + 1)
  end
  return table.concat(out)
end

function M.new_id()
  local ms = now_ms() & 0xffffffffffff
  local r
  if ms <= last_ms then
    -- Same (or an earlier, if the clock stepped back) millisecond: count up
    -- from the last id so this one still sorts after it.
    ms, r = last_ms, last_rand + 1
    if r > 0xffffffff then ms, r = ms + 1, 0 end
  else
    r = rand32()
  end
  last_ms, last_rand = ms, r
  return "t_" .. encode(ms, r)
end

-- ---- rows ------------------------------------------------------------------
local function decode(row)
  if not row then return nil end
  if row.meta and row.meta ~= "" then
    local ok, v = pcall(json.decode, row.meta)
    row.meta = ok and v or {}
  else
    row.meta = {}
  end
  row.managed = row.managed == 1
  return row
end

-- Validate and convert one field for storage. Returns value or nil, err.
local function coerce(name, v)
  local kind = FIELDS[name]
  if not kind then return nil, "unknown thread field: " .. tostring(name) end
  if v == nil then return nil end
  if kind == "state" then
    if not VALID_STATE[v] then return nil, "invalid thread state: " .. tostring(v) end
    return v
  elseif kind == "bool" then
    return (v == true or v == 1) and 1 or 0
  elseif kind == "int" then
    local n = math.tointeger(v)
    if not n then return nil, "thread field " .. name .. " must be an integer" end
    return n
  elseif kind == "json" then
    if type(v) ~= "table" then return nil, "thread meta must be a table" end
    return json.encode(v)
  end
  return tostring(v)
end

function M.get(id)
  if type(id) ~= "string" then return nil end
  return decode(db():query("SELECT " .. COLUMNS .. " FROM threads WHERE id=?", { id })[1])
end

-- Insert a row under `id` (a fresh one when nil).
local function insert(fields, id)
  fields = fields or {}
  -- Work held to a sandbox of its own (a thread's, an agent's) makes only
  -- threads held to it: one it opens is not a way out (lua/threadmode.lua).
  local floor = require("jail").floor()
  if floor then
    local with, meta = {}, {}
    for k, v in pairs(fields) do with[k] = v end
    for k, v in pairs(type(fields.meta) == "table" and fields.meta or {}) do meta[k] = v end
    meta.sandbox = require("jail").narrow(meta.sandbox, floor)
    with.meta, fields = meta, with
  end
  local cols, marks, vals = { "id", "created", "updated" }, { "?", "?", "?" }, {}
  local t = os.time()
  id = id or M.new_id()
  vals[1], vals[2], vals[3] = id, t, t
  local state = fields.state or "draft"
  for name in pairs(fields) do
    if not FIELDS[name] then return nil, "unknown thread field: " .. tostring(name) end
  end
  for name in pairs(FIELDS) do
    local v = fields[name]
    if name == "state" then v = state end
    if v ~= nil then
      local c, err = coerce(name, v)
      if err then return nil, err end
      cols[#cols + 1], marks[#marks + 1], vals[#vals + 1] = name, "?", c
    end
  end
  local r, err = db():run("INSERT INTO threads(" .. table.concat(cols, ",") .. ") VALUES("
    .. table.concat(marks, ",") .. ")", vals)
  if not r then return nil, err end
  return M.get(id)
end

-- create(fields) -> row | nil, err. state defaults to draft.
function M.create(fields) return insert(fields) end

-- set(id, fields) -> row | nil, err. Only the fields given change; a nil value
-- leaves its column alone, so clear a text column with an empty string.
-- meta.queued (the follow-ups waiting on the thread) has one writer,
-- threadapi's fu_save, which passes opts.queued. Any other meta write keeps
-- the list stored now, in the same statement: a snapshot read before a yield
-- must not bring back a follow-up already sent (BSWARM-64). meta.sandbox is
-- kept the same way, so that no such snapshot loosens a thread: after the
-- insert only threadmode.set_sandbox writes it (opts.sandbox).
local function keep(key, value)
  return (("CASE WHEN json_valid(meta) AND json_type(meta,'$.KEY') IS NOT NULL "
    .. "THEN json_set(VALUE,'$.KEY',json_extract(meta,'$.KEY')) ELSE json_remove(VALUE,'$.KEY') END")
    :gsub("KEY", key):gsub("VALUE", value))
end
function M.set(id, fields, opts)
  local sets, vals = {}, {}
  for name, v in pairs(fields or {}) do
    local c, err = coerce(name, v)
    if err then return nil, err end
    if c ~= nil and name == "meta" then
      local value = "?"
      if not (opts and opts.queued) then value = keep("queued", value) end
      if not (opts and opts.sandbox) then value = keep("sandbox", value) end
      sets[#sets + 1] = "meta=" .. value
      for _ in value:gmatch("%?") do vals[#vals + 1] = c end
    elseif c ~= nil then sets[#sets + 1], vals[#vals + 1] = name .. "=?", c end
  end
  sets[#sets + 1], vals[#vals + 1] = "updated=?", os.time()
  vals[#vals + 1] = id
  local r, err = db():run("UPDATE threads SET " .. table.concat(sets, ",") .. " WHERE id=?", vals)
  if not r then return nil, err end
  if r.changes == 0 then return nil, "no such thread: " .. tostring(id) end
  return M.get(id)
end

-- list{state=, repo=, parent_thread=} -> rows in creation order.
function M.list(filter)
  filter = filter or {}
  local where, vals = {}, {}
  for _, k in ipairs({ "state", "repo", "parent_thread" }) do
    if filter[k] ~= nil then where[#where + 1], vals[#vals + 1] = k .. "=?", filter[k] end
  end
  local sql = "SELECT " .. COLUMNS .. " FROM threads"
  if #where > 0 then sql = sql .. " WHERE " .. table.concat(where, " AND ") end
  local rows = db():query(sql .. " ORDER BY id", vals)
  for i, r in ipairs(rows) do rows[i] = decode(r) end
  return rows
end

-- The thread a session belongs to (the newest, should there be several).
function M.by_session(sid)
  return decode(db():query("SELECT " .. COLUMNS
    .. " FROM threads WHERE session_id=? ORDER BY id DESC LIMIT 1", { sid })[1])
end

-- Every thread whose checkout is this directory, oldest first. Unmanaged
-- threads can share a directory, so this is a list.
function M.by_cwd(path)
  local rows = db():query("SELECT " .. COLUMNS .. " FROM threads WHERE cwd=? ORDER BY id", { path })
  for i, r in ipairs(rows) do rows[i] = decode(r) end
  return rows
end

-- ---- owner lease -----------------------------------------------------------
-- A lease says which process is driving a thread, until when. lease_until is
-- wall-clock milliseconds. A lease is live while it has not expired and, when
-- the owner is on this machine (same_machine), its pid still runs -- so a crashed owner's lease
-- frees itself without waiting out the TTL. An owner on another host cannot be
-- probed from here; its lease is trusted until it expires.
local function hostname()
  local ok, h = pcall(uv.os_gethostname)
  return ok and h or "localhost"
end
M.hostname = hostname

-- The machine's stable id (sys.machine_id: the platform UUID on macOS,
-- /etc/machine-id elsewhere), or nil. Read once: it does not change.
local machine_cache
function M.machine_id()
  if machine_cache == nil then
    local ok, m = pcall(function() return sys.machine_id and sys.machine_id() end)
    machine_cache = ok and type(m) == "string" and m ~= "" and m or false
  end
  return machine_cache or nil
end

-- What a pid of this process's means: this boot of the kernel and this pid
-- namespace ("<boot id> pid:[n]"), or nil where /proc has neither (macOS).
-- Two processes that share it can probe each other's pids; a container, a
-- cloned VM or a machine since rebooted cannot, whatever ids they share.
local space_cache
function M.pid_space()
  if space_cache == nil then
    space_cache = false
    local f = io.open("/proc/sys/kernel/random/boot_id", "rb")
    local boot = f and f:read("l")
    if f then f:close() end
    local ns = uv.fs_readlink("/proc/self/ns/pid")
    if boot and boot ~= "" and ns then space_cache = boot .. " " .. ns end
  end
  return space_cache or nil
end

-- same_machine(o) -> can the pid of an owner {host, mid, space} be probed
-- here? The pid space decides when it is the same one, whatever the host is
-- called by now. A different one is this machine only under the same name (it
-- rebooted, or the container restarted): under another name the shared
-- machine id is a container's or a clone's (BMUX-303). With no space on one
-- side, the machine id says (macOS renames the host on a network change,
-- BMUX-235), and with no id either, the hostname.
function M.same_machine(o)
  local mid, space = M.machine_id(), M.pid_space()
  if o.space and space then
    if o.space == space then return true end
    if o.host ~= hostname() then return false end
  end
  if o.mid and mid then return o.mid == mid end
  return o.host == hostname()
end
local function here(row)
  return M.same_machine({ host = row.owner_host, mid = row.owner_mid, space = row.owner_space })
end
M.here = here

-- machine() -> {host, mid, space}: what an owner stores of its machine, for
-- same_machine to judge later.
function M.machine() return { host = hostname(), mid = M.machine_id(), space = M.pid_space() } end

function M.pid_alive(pid)
  pid = math.tointeger(pid)
  if not pid or pid < 1 then return false end
  local ok, err = uv.kill(pid, 0)
  -- EPERM means the process exists but belongs to someone else.
  return ok ~= nil or not tostring(err):find("ESRCH", 1, true)
end

-- pid_started(pid) -> string | nil: when the process started, as an opaque
-- token that a later process reusing the same pid does not share (BMUX-253).
-- Linux: the start time in clock ticks from /proc/<pid>/stat (field 22);
-- macOS: sys.pid_started (seconds and microseconds from the kernel). Elsewhere
-- nil, and a row is judged by its pid alone.
function M.pid_started(pid)
  pid = math.tointeger(pid)
  if not pid or pid < 1 then return nil end
  local f = io.open("/proc/" .. pid .. "/stat", "rb")
  if f then
    local s = f:read("a") or ""
    f:close()
    -- the command name (field 2) may hold spaces and parens: split after the last ')'
    local rest = s:match("^.*%)%s+(.*)$")
    if rest then
      local i = 2   -- rest starts at field 3
      for tok in rest:gmatch("%S+") do
        i = i + 1
        if i == 22 then return "ticks:" .. tok end
      end
    end
    return nil
  end
  -- elsewhere the kernel's record through C (sys.pid_started: macOS
  -- proc_pidinfo, microseconds), no child process and no wait at all on the
  -- serve loop (ruling ben-2026-11-25-1: every wait has a deadline)
  if type(sys) == "table" and sys.pid_started then
    local okc, v = pcall(sys.pid_started, pid)
    if okc and type(v) == "string" and v ~= "" then return v end
  end
  return nil
end

local OWNER = "owner_pid,owner_host,owner_mid,owner_space,lease_until"

local function live(row)
  if not row or not row.lease_until or not row.owner_pid then return false end
  if row.lease_until <= now_ms() then return false end
  if here(row) then return M.pid_alive(row.owner_pid) end
  return true
end

function M.lease_live(id)
  local row = type(id) == "string"
    and db():query("SELECT " .. OWNER .. " FROM threads WHERE id=?", { id })[1]
  return live(row)
end

-- lease_other(id, pid) -> {owner_pid, owner_host, lease_until} | nil. The live
-- lease on the thread when a process other than `pid` on this host holds it.
function M.lease_other(id, pid)
  if type(id) ~= "string" then return nil end
  local row = db():query("SELECT " .. OWNER .. " FROM threads WHERE id=?", { id })[1]
  if not live(row) then return nil end
  if row.owner_pid == math.tointeger(pid) and here(row) then return nil end
  return row
end

-- lease(id, pid, ttl_s, quiet) -> row | nil, err. Takes or renews the lease. Refused
-- while another process holds a live one. The update is conditional on the
-- owner columns read, so two takers racing for an expired lease cannot both win.
-- quiet leaves `updated` as it is: a removal that is then refused is not use of
-- the thread, and must not restart its idle clock (gc's older_than_days).
function M.lease(id, pid, ttl_s, quiet)
  pid = math.tointeger(pid)
  if not pid or pid < 1 then return nil, "lease needs a pid" end
  ttl_s = tonumber(ttl_s) or 30
  local host = hostname()
  local row = db():query("SELECT " .. OWNER .. " FROM threads WHERE id=?", { id })[1]
  if not row then return nil, "no such thread: " .. tostring(id) end
  if live(row) and not (row.owner_pid == pid and here(row)) then
    return nil, string.format("thread %s is leased by pid %s on %s", id,
      tostring(row.owner_pid), tostring(row.owner_host))
  end
  local r, err = db():run("UPDATE threads SET owner_pid=?, owner_host=?, "
    .. "owner_mid=NULLIF(?,''), owner_space=NULLIF(?,''), lease_until=?, "
    .. "updated=CASE WHEN ?=1 THEN updated ELSE ? END "
    .. "WHERE id=? AND COALESCE(owner_pid,-1)=? AND COALESCE(owner_host,'')=? "
    .. "AND COALESCE(lease_until,-1)=?",
    -- Sentinels rather than NULLs: a nil in the middle of a parameter array
    -- is a hole, and the binder may stop counting at it.
    { pid, host, M.machine_id() or "", M.pid_space() or "", now_ms() + math.floor(ttl_s * 1000), quiet and 1 or 0, os.time(), id,
      row.owner_pid or -1, row.owner_host or "", row.lease_until or -1 })
  if not r then return nil, err end
  if r.changes == 0 then return nil, "thread " .. id .. " lease changed underneath; retry" end
  return M.get(id)
end

-- release(id, pid, quiet) -> true | nil, err. Drops the lease if pid holds it.
function M.release(id, pid, quiet)
  pid = math.tointeger(pid)
  if not pid then return nil, "release needs a pid" end
  local row = db():query("SELECT " .. OWNER .. " FROM threads WHERE id=?", { id })[1]
  if not (row and row.owner_pid == pid and here(row)) then return nil, "not the lease holder" end
  local r, err = db():run("UPDATE threads SET owner_pid=NULL, owner_host=NULL, owner_mid=NULL, "
    .. "owner_space=NULL, lease_until=NULL, "
    .. "updated=CASE WHEN ?=1 THEN updated ELSE ? END WHERE id=? AND owner_pid=? AND COALESCE(owner_host,'')=?",
    { quiet and 1 or 0, os.time(), id, pid, row.owner_host or "" })
  if not r then return nil, err end
  return r.changes > 0 or nil, r.changes > 0 and nil or "not the lease holder"
end

-- ---- managed threads: a worktree on a real branch ---------------------------
-- A MANAGED thread owns its checkout. create_worktree makes a git worktree on
-- a new branch, writes the row (managed, draft), takes a turn-0 checkpoint at
-- refs/boggart/<id>/turn-0 and makes the worktree a root of the current
-- project -- all or nothing: a failure once the worktree exists removes it,
-- its branch, the ref and the row again. The model's `worktree op=add`
-- (lua/gittools.lua) goes through here, so every branch worktree boggart makes
-- is a row.
--
-- Paths are kept in one form: project.canon (absolute, symlinks resolved).
-- repo and cwd are stored canonical, the project root is attached in the same
-- form, and mark_removed canonicalizes what it is given, so a caller can tear
-- down with whichever spelling of the path it holds.

local function canon(p)
  local okp, proj = pcall(require, "project")
  if okp and type(proj) == "table" and proj.canon then return proj.canon(p) end
  return p
end
M.canon = canon

function M.slug(title)
  local s = tostring(title or ""):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if #s > 40 then s = s:sub(1, 40):gsub("%-+$", "") end
  return s ~= "" and s or "thread"
end

-- $BOGGART_HOME/worktrees/<repo basename>-<8 hex of the canonical repo>/<id>:
-- outside the user's repo, one directory per source repo.
function M.default_path(repo, id)
  local name = repo:match("([^/]+)$") or "repo"
  local okh, h = pcall(require, "hash_c")
  local hash = (okh and type(h) == "table" and h.sha256 and h.sha256(repo):sub(1, 8))
    or string.format("%08x", #repo)
  return (bog.userdir or ".") .. "/worktrees/" .. name .. "-" .. hash .. "/" .. id
end

-- git through ship.git_any: a deadline-bound proc child inside an offloop
-- actor (gc, cleanup, auto cleanup), the C git.run elsewhere (BMUX-237)
local function gitrun(dir, args)
  local out, code = require("ship").git_any(dir, args)
  if type(out) == "string" then out = out:gsub("%s+$", "") end
  return out, code
end

-- Undo what create_worktree made: the worktree, its branch, the turn-0 ref
-- and the thread row.
local function undo_worktree(repo, path, branch, id)
  pcall(require("ship").worktree_remove_any, repo, path)
  pcall(gitrun, repo, { "worktree", "prune" })
  pcall(gitrun, repo, { "branch", "-D", branch })
  -- every hidden ref of the thread (turn-N, pre-revert-K), not only turn-0
  local refs = gitrun(repo, { "for-each-ref", "--format=%(refname)", "refs/boggart/" .. id .. "/" })
  for ref in tostring(refs or ""):gmatch("[^\n]+") do pcall(gitrun, repo, { "update-ref", "-d", ref }) end
  pcall(gitrun, repo, { "update-ref", "-d", "refs/boggart/" .. id .. "/turn-0" })
  pcall(function() db():run("DELETE FROM thread_turns WHERE thread_id=?", { id }) end)
  pcall(function() db():run("DELETE FROM threads WHERE id=?", { id }) end)
  local okp, proj = pcall(require, "project")
  if okp and type(proj) == "table" and proj.detach_root then pcall(proj.detach_root, path) end
end

M.undo_worktree = undo_worktree

-- ---- multi-repo threads (BMUX-221) -------------------------------------------
-- A thread may work in several repositories at once: one worktree on the
-- thread's branch in each. The first repository is the thread's own columns
-- (repo, cwd, branch, base, base_sha), exactly as for a single-repo thread, so
-- every old row and every caller that reads those columns is unchanged. The
-- others are meta.repos, a list of {name, repo, cwd, branch, base, base_sha};
-- each worktree is a project root (BPROJ-4), and each takes the per-turn
-- checkpoints at the same refs/boggart/<id>/turn-N name in its own repository.
--
-- repos(row) -> {{name, repo, cwd, branch, base, base_sha, primary?}...}: the
-- primary first. A name is the repository's directory name, made unique.
function M.repos(row)
  if type(row) ~= "table" then return {} end
  local function base_name(p) return tostring(p or ""):match("([^/]+)/*$") or "repo" end
  local list = { { name = base_name(row.repo), repo = row.repo, cwd = row.cwd, branch = row.branch,
    base = row.base, base_sha = row.base_sha, primary = true } }
  local meta = type(row.meta) == "table" and row.meta or {}
  for _, e in ipairs(type(meta.repos) == "table" and meta.repos or {}) do
    if type(e) == "table" and type(e.cwd) == "string" then
      list[#list + 1] = { name = e.name or base_name(e.repo), repo = e.repo, cwd = e.cwd,
        branch = e.branch or row.branch, base = e.base, base_sha = e.base_sha }
    end
  end
  return list
end

-- repo_entry(row, name) -> entry | nil: nil or "" names the primary
function M.repo_entry(row, name)
  local list = M.repos(row)
  if name == nil or name == "" then return list[1] end
  for _, e in ipairs(list) do if e.name == name then return e end end
  return nil
end

function M.multi_repo(row)
  return type(row) == "table" and type(row.meta) == "table" and type(row.meta.repos) == "table"
    and #row.meta.repos > 0
end

-- unique_name(taken, repo) -> a name not in taken (the directory name, then -2, -3...)
local function unique_name(taken, repo)
  local name = tostring(repo):match("([^/]+)/*$") or "repo"
  local cand, k = name, 1
  while taken[cand] do k = k + 1; cand = name .. "-" .. k end
  taken[cand] = true
  return cand
end

-- add_extra(id, spec, branch, taken, modes) -> entry | nil, why: one more
-- worktree for thread id, on branch, with its turn-0 checkpoint. spec =
-- {repo, base?}; modes = {cow?, submodules?} (sparse names the primary's dirs).
local function add_extra(id, spec, branch, taken, modes)
  local top, tcode = gitrun(spec.repo, { "rev-parse", "--show-toplevel" })
  if tcode ~= 0 or not top or top == "" then return nil, "not a git repository: " .. tostring(spec.repo) end
  local repo = canon(top)
  local base = spec.base or "HEAD"
  local sha, scode = gitrun(repo, { "rev-parse", "--verify", "--quiet", base .. "^{commit}" })
  if scode ~= 0 or type(sha) ~= "string" or not sha:match("^%x+$") then
    return nil, "base does not resolve in " .. repo .. ": " .. tostring(base)
  end
  local path = canon(M.default_path(repo, id))
  if sys.stat(path) then return nil, "path exists: " .. path end
  local parent = path:match("^(.*)/[^/]+$")
  if parent and parent ~= "" and not sys.stat(parent) then sys.mkdir_p(parent) end
  local added, aerr = require("ship").worktree_open(repo, path, sha, branch,
    { cow = modes.cow, submodules = modes.submodules, source = repo })
  if not added then return nil, tostring(aerr) .. " (in " .. repo .. ")" end
  path = canon(path)
  local entry = { name = unique_name(taken, repo), repo = repo, cwd = path, branch = branch,
    base = base, base_sha = sha }
  local okc, cp, cerr = pcall(require("ship").checkpoint_any, path, "refs/boggart/" .. id .. "/turn-0")
  if not okc or not cp then
    undo_worktree(repo, path, branch, id)
    return nil, "turn-0 checkpoint in " .. repo .. ": " .. tostring(okc and cerr or cp)
  end
  return entry
end

-- create_worktree{repo, title?, base='HEAD', branch?, branch_prefix?, path?, model?,
-- provider?, session_id?, parent_thread?, repos?, cow?, sparse?, submodules?, sandbox?}
--   -> row, warning|nil | nil, why
-- repos: more repositories for a multi-repo thread (BMUX-221), each a path or
-- {repo, base?}; all or nothing with the first.
-- cow, sparse, submodules: checkout modes (BSWARM-89, ship.worktree_open);
-- what happened is meta.checkout = {mode = "clone"|"worktree", fallback?,
-- sparse?, submodules?}.
-- sandbox: the thread's own (lua/threadmode.lua).
function M.create_worktree(o)
  o = o or {}
  if type(_G.git) ~= "table" or type(git.worktree_add) ~= "function" then
    return nil, "git capability unavailable"
  end
  if type(o.repo) ~= "string" or o.repo == "" then return nil, "create_worktree needs a repo" end
  local okm, mwhy = require("ship").check_worktree_modes(o)
  if not okm then return nil, mwhy end

  local top, tcode = gitrun(o.repo, { "rev-parse", "--show-toplevel" })
  if tcode ~= 0 or not top or top == "" then return nil, "not a git repository: " .. o.repo end
  local repo = canon(top)

  local base = o.base or "HEAD"
  local sha, scode = gitrun(o.repo, { "rev-parse", "--verify", "--quiet", base .. "^{commit}" })
  if scode ~= 0 or type(sha) ~= "string" or not sha:match("^%x+$") then
    return nil, "base does not resolve: " .. tostring(base)
  end

  local extras = {}
  for i, e in ipairs(type(o.repos) == "table" and o.repos or {}) do
    local spec = type(e) == "string" and { repo = e } or (type(e) == "table" and { repo = e.repo or e.path, base = e.base })
    if not spec or type(spec.repo) ~= "string" or spec.repo == "" then
      return nil, "repos[" .. i .. "] must be a path or {repo, base?}"
    end
    local etop = gitrun(spec.repo, { "rev-parse", "--show-toplevel" })
    if type(etop) ~= "string" or etop == "" then return nil, "not a git repository: " .. spec.repo end
    if canon(etop) == repo then return nil, "repos[" .. i .. "] is the thread's own repository" end
    for _, x in ipairs(extras) do
      if x.top == canon(etop) then return nil, "repos[" .. i .. "] is named twice" end
    end
    spec.top = canon(etop)
    extras[#extras + 1] = spec
  end

  local id = M.new_id()
  local title = (type(o.title) == "string" and o.title ~= "") and o.title or "thread"
  -- branch_prefix: thread.branch_prefix (lua/threadconfig.lua, BMUX-215)
  local prefix = type(o.branch_prefix) == "string" and o.branch_prefix or "boggart/"
  local branch = o.branch or (prefix .. M.slug(title) .. "-" .. id:sub(-6))

  local warn
  local dirty, dcode = git.read(o.repo, { "status", "--porcelain" })
  if dcode == 0 and type(dirty) == "string" and dirty ~= "" then
    warn = "source checkout " .. repo .. " has uncommitted changes; they are not carried into the worktree"
  end

  local path = canon(o.path or M.default_path(repo, id))
  if sys.stat(path) then return nil, "path exists: " .. path end
  local parent = path:match("^(.*)/[^/]+$")
  if parent and parent ~= "" and not sys.stat(parent) then sys.mkdir_p(parent) end

  -- The C capability refuses a malformed or existing branch before git
  -- touches the filesystem ("invalid branch name:" / "branch exists:").
  local added, aerr = require("ship").worktree_open(o.repo, path, sha, branch,
    { cow = o.cow, sparse = o.sparse, submodules = o.submodules, source = repo })
  if not added then return nil, tostring(aerr) end
  path = canon(path)

  local ref = "refs/boggart/" .. id .. "/turn-0"
  local okp, proj = pcall(require, "project")
  if not (okp and type(proj) == "table") then proj = nil end
  local function rollback(why)
    undo_worktree(o.repo, path, branch, id)
    return nil, why
  end

  local row, ierr = insert({
    title = title, repo = repo, cwd = path, branch = branch, base = base, base_sha = sha,
    model = o.model, provider = o.provider, session_id = o.session_id,
    parent_thread = o.parent_thread, managed = true, state = "draft",
    meta = { checkout = { mode = added.checkout, fallback = added.fallback, sparse = added.sparse,
      submodules = added.submodules }, sandbox = o.sandbox },
  }, id)
  if not row then return rollback("thread row: " .. tostring(ierr)) end

  local okc, cp, cerr = pcall(require("ship").checkpoint_any, path, ref)
  if not okc then return rollback("turn-0 checkpoint: " .. tostring(cp)) end
  if not cp then return rollback("turn-0 checkpoint: " .. tostring(cerr)) end
  local okt, terr = M.turn_record(id, 0, { sha = cp, ref = ref, head = sha, msg_count = 0,
    session_id = o.session_id })
  if not okt then return rollback("turn-0 record: " .. tostring(terr)) end

  -- the other repositories (BMUX-221): a worktree on the same branch in each;
  -- one that fails takes back the ones made before it and the thread
  if #extras > 0 then
    local taken = { [(repo:match("([^/]+)/*$") or "repo")] = true }
    local made = {}
    for _, spec in ipairs(extras) do
      local entry, eerr = add_extra(id, spec, branch, taken, { cow = o.cow, submodules = o.submodules })
      if not entry then
        for _, m in ipairs(made) do undo_worktree(m.repo, m.cwd, m.branch, id) end
        return rollback(eerr)
      end
      made[#made + 1] = entry
    end
    local cur = M.get(id)
    local meta = cur and type(cur.meta) == "table" and cur.meta or {}
    meta.repos = made
    local okm = M.set(id, { meta = meta })
    if not okm then
      for _, m in ipairs(made) do undo_worktree(m.repo, m.cwd, m.branch, id) end
      return rollback("thread row: could not record its repositories")
    end
    if proj and proj.attach_root then for _, m in ipairs(made) do pcall(proj.attach_root, m.cwd) end end
  end

  if proj and proj.attach_root then pcall(proj.attach_root, path) end
  -- bootstrap, the synchronous part (BMUX-152): ignored files the source
  -- checkout's .boggart/project.json lists are copied in; the build seed and
  -- the setup command are left for threadlife.run_bootstrap.
  if o.bootstrap ~= false then
    local okl, life = pcall(require, "threadlife")
    if okl and type(life) == "table" then
      local okb, b = pcall(life.prepare, { id = id, repo = repo, cwd = path })
      if okb and type(b) == "table" then
        -- merged: meta already holds the checkout mode and any repos
        local cur = M.get(id)
        local m = cur and type(cur.meta) == "table" and cur.meta or {}
        m.bootstrap = b
        pcall(M.set, id, { meta = m })
      elseif not okb and bog.log then
        bog.log("threadstore: bootstrap copy failed: " .. tostring(b))
      end
    end
  end
  if warn and bog.events and bog.events.emit then
    pcall(bog.events.emit, "thread:warning", { id = id, warning = warn })
  end
  return M.get(id), warn
end

-- discard(id) -> true | nil, why: take back a managed thread that never did
-- any work (an embedder refused it right after create_worktree): its
-- worktree, branch, turn-0 ref and row are removed, so the branch name is free
-- again. Only a managed thread with no commits past its base is discarded.
function M.discard(id)
  local row = M.get(id)
  if not row then return nil, "no thread " .. tostring(id) end
  if not row.managed then return nil, "not a managed thread: " .. tostring(id) end
  if type(_G.git) ~= "table" then return nil, "git capability unavailable" end
  local head, hcode = gitrun(row.cwd, { "rev-parse", "--verify", "--quiet", "HEAD" })
  if hcode == 0 and row.base_sha and head ~= row.base_sha then
    return nil, "thread has commits past its base: " .. tostring(id)
  end
  -- a multi-repo thread's other worktrees go too (BMUX-221)
  for _, e in ipairs(M.repos(row)) do
    if not e.primary and e.repo and e.cwd then undo_worktree(e.repo, e.cwd, e.branch, row.id) end
  end
  undo_worktree(row.repo, row.cwd, row.branch, row.id)
  return true
end

-- ---- turns: one checkpoint and transcript anchor per finished turn (BMUX-140)
-- n counts from 0 (the thread's start). Rows are written by threadops.end_turn
-- and cut back by threadops.revert; refs/boggart/<id>/turn-<n> names the same
-- commit as sha.

local TURN_COLS = "thread_id,n,sha,ref,head,msg_count,session_id,created,msg_hash"

-- turn_record(id, n, {sha, ref?, head?, msg_count?, session_id?, msg_hash?}) -> true | nil, err
-- Replaces any row already at (id, n).
function M.turn_record(id, n, f)
  f = f or {}
  n = math.tointeger(n)
  if type(id) ~= "string" or not n or n < 0 then return nil, "turn_record needs a thread id and n >= 0" end
  if type(f.sha) ~= "string" or not f.sha:match("^%x+$") then return nil, "turn_record needs a sha" end
  local r, err = db():run("INSERT OR REPLACE INTO thread_turns(" .. TURN_COLS .. ") VALUES(?,?,?,?,?,?,?,?,?)",
    { id, n, f.sha, f.ref or "", f.head or "", f.foreign and -1 or math.tointeger(f.msg_count) or 0,
      math.tointeger(f.session_id) or -1, os.time(), type(f.msg_hash) == "string" and f.msg_hash or "" })
  if not r then return nil, err end
  return true
end

local function turn_row(r)
  if not r then return nil end
  if r.session_id == -1 then r.session_id = nil end
  if r.head == "" then r.head = nil end
  if r.ref == "" then r.ref = nil end
  if r.msg_hash == "" then r.msg_hash = nil end
  -- a foreign agent's turn (BMUX-153) has no message count of Boggart's
  if r.msg_count == -1 then r.msg_count = nil; r.foreign = true end
  return r
end

-- turns(id) -> rows oldest first
function M.turns(id)
  local rows = db():query("SELECT " .. TURN_COLS .. " FROM thread_turns WHERE thread_id=? ORDER BY n", { id })
  for i, r in ipairs(rows) do rows[i] = turn_row(r) end
  return rows
end

-- turn(id, n) -> row | nil
function M.turn(id, n)
  return turn_row(db():query("SELECT " .. TURN_COLS .. " FROM thread_turns WHERE thread_id=? AND n=?",
    { id, math.tointeger(n) or -1 })[1])
end

-- last_turn(id) -> row | nil: the newest turn recorded
function M.last_turn(id)
  return turn_row(db():query("SELECT " .. TURN_COLS
    .. " FROM thread_turns WHERE thread_id=? ORDER BY n DESC LIMIT 1", { id })[1])
end

-- turns_truncate(id, n) -> rows removed: drops every turn after n.
function M.turns_truncate(id, n)
  local r = db():run("DELETE FROM thread_turns WHERE thread_id=? AND n>?", { id, math.tointeger(n) or 0 })
  return r and r.changes or 0
end

-- The managed thread(s) whose checkout is `path`, under any spelling of it,
-- are marked removed (their worktree was torn down). Returns how many.
function M.mark_removed(path)
  if type(path) ~= "string" or path == "" then return 0 end
  local c = canon(path)
  local r = db():run("UPDATE threads SET state='removed', updated=? WHERE managed=1 AND cwd=? "
    .. "AND state<>'removed'", { os.time(), c })
  return r and r.changes or 0
end

-- ---- safe removal (BMUX-139) -----------------------------------------------
-- remove(id, opts) is the one way a managed thread's worktree is torn down by
-- the thread surfaces (DELETE /threads/:id, `boggart thread remove`, gc).
-- Refusals, each with a code a client can act on:
--   in_use    another live process holds the thread's lease (a turn or a job
--             is driving it); nothing overrides this -- cancel it first
--   outside   the worktree is not under $BOGGART_HOME/worktrees: removal only
--             ever deletes inside that directory
--   dirty     uncommitted changes (untracked files count) unless discard/force
--   unpushed  commits on the branch that no remote, the default branch or
--             the base has, unless force
-- Before anything is deleted the whole working tree (untracked files too) is
-- checkpointed at refs/boggart/<id>/final, so what a discard threw away can
-- still be read back with `git show refs/boggart/<id>/final:<path>`. The row
-- and its refs stay; state becomes `removed` (or opts.state). The branch is
-- kept unless opts.delete_branch: `git branch -d`, or -D when forced, when
-- every commit on it is on a remote, or when the caller has established the
-- branch landed (opts.landed).
--
-- opts: discard, force, delete_branch, landed, state, pid (the caller's own
-- pid: its own lease does not count as "in use"), expect_head.
--
-- expect_head (BMUX-248): the branch head the caller judged (landed() returns
-- it). A caller that decided "landed" and then removes with landed=true
-- skips the unpushed check and may delete the branch with -D; a commit made
-- in the worktree between the two would be on no branch afterwards. With
-- expect_head the branch head is read again before anything is deleted, and
-- once more before the branch goes: a different head refuses (head_moved)
-- and nothing more is touched. The branch itself is then deleted by
-- compare-and-delete against expect_head (delete_judged_branch), so a commit
-- made after that last read keeps the branch too.
function M.worktrees_root()
  return canon((bog.userdir or ".") .. "/worktrees")
end

-- Is `path` strictly inside $BOGGART_HOME/worktrees (canonical spellings)?
function M.inside_worktrees(path)
  if type(path) ~= "string" or path == "" then return false end
  local root = M.worktrees_root()
  local c = canon(path)
  return c:sub(1, #root + 1) == root .. "/" and not c:find("/%.%./") and not c:find("/%.%.$")
end

-- The default branch of the repo the worktree belongs to, by the same rule as
-- threadops.default_branch (remote HEAD, init.defaultBranch, main/master).
local function default_branch(cwd)
  local okt, tops = pcall(require, "threadops")
  if okt and type(tops) == "table" and tops.default_branch then
    local ok, b = pcall(tops.default_branch, cwd)
    if ok then return b end
  end
  return nil
end

-- Commits on HEAD (or `ref`) that exist nowhere else that matters: on no
-- remote-tracking ref, not on the local default branch, not in the base.
-- -> count, list
function M.unpushed(row, ref)
  local cwd = row.cwd
  local args = { "rev-list", ref or "HEAD", "--not", "--remotes" }
  if row.base_sha and row.base_sha:match("^%x+$") then args[#args + 1] = row.base_sha end
  local def = default_branch(cwd)
  if def then
    local sha, c = gitrun(cwd, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. def })
    if c == 0 and sha and sha:match("^%x+$") then args[#args + 1] = sha end
  end
  local out, code = gitrun(cwd, args)
  if code ~= 0 or type(out) ~= "string" then return nil, out end
  local list = {}
  for sha in out:gmatch("%x+") do list[#list + 1] = sha end
  return #list, list
end

-- git.read: a read-only status must not take index.lock to refresh the stat
-- cache, or a person or the model running `git add` in the same worktree at
-- that moment fails with "index.lock exists"; nor run what the worktree's
-- config names.
function M.dirty_files(cwd)
  local out, code = git.read(cwd, { "status", "--porcelain", "--untracked-files=all" })
  if code ~= 0 or type(out) ~= "string" then return nil, out end
  local n = 0
  for _ in out:gmatch("[^\n]+") do n = n + 1 end
  return n
end

-- Delete every ref under refs/boggart/<id>/ and keep one pointer at
-- refs/boggart/archive/<id> (the final checkpoint, else the newest turn, else
-- the branch head). Returns how many per-thread refs went.
function M.collapse_refs(repo, id, keep_sha)
  local out, code = gitrun(repo, { "for-each-ref", "--format=%(refname) %(objectname)",
    "refs/boggart/" .. id .. "/" })
  if code ~= 0 or type(out) ~= "string" then return 0 end
  local refs, final, newest, newest_n = {}, nil, nil, -1
  local saved = {}   -- pre-revert-<k> and pre-revert-archive: what a revert dropped
  for name, sha in out:gmatch("(%S+) (%x+)") do
    refs[#refs + 1] = name
    if name:match("/final$") then final = sha end
    local n = tonumber(name:match("/turn%-(%d+)$") or "")
    if n and n > newest_n then newest, newest_n = sha, n end
    if name:match("/pre%-revert%-%d+$") or name:match("/pre%-revert%-archive$") then saved[#saved + 1] = sha end
  end
  -- an archive from an earlier collapse is not overwritten away
  local prev = gitrun(repo, { "rev-parse", "--verify", "--quiet", "refs/boggart/archive/" .. id })
  if #refs > 0 and type(prev) == "string" and prev:match("^%x+$") then saved[#saved + 1] = prev end
  local keep = final or newest or keep_sha or saved[1]
  -- A pre-revert ref may be the only copy of unpushed commits or files a
  -- revert dropped (BMUX-251): the archive ref then is a commit whose
  -- parents are the kept checkpoint and every one of them, so all of it
  -- stays reachable (and out of git gc) from refs/boggart/archive/<id>.
  if keep and #saved > 0 then
    local tree = gitrun(repo, { "rev-parse", "--verify", "--quiet", keep .. "^{tree}" })
    if type(tree) == "string" and tree:match("^%x+$") then
      local args = { "commit-tree", tree, "-p", keep }
      local seen = { [keep] = true }
      for _, sha in ipairs(saved) do
        if not seen[sha] then seen[sha] = true; args[#args + 1] = "-p"; args[#args + 1] = sha end
      end
      args[#args + 1] = "-m"; args[#args + 1] = "boggart archive " .. id
      local c, cc = gitrun(repo, args)
      if cc ~= 0 then c, cc = gitrun(repo, require("ship").as_boggart(args)) end
      if cc == 0 and type(c) == "string" and c:match("^%x+$") then keep = c
      else return 0 end   -- could not keep them reachable: delete nothing
    else
      return 0
    end
  end
  if keep then
    local _, uc = gitrun(repo, { "update-ref", "refs/boggart/archive/" .. id, keep })
    if uc ~= 0 then return 0 end
  end
  for _, name in ipairs(refs) do gitrun(repo, { "update-ref", "-d", name }) end
  return #refs
end

-- The sha refs/heads/<branch> points at in repo, or nil.
local function branch_head(repo, branch)
  if not (repo and branch and branch ~= "") then return nil end
  local out, code = gitrun(repo, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. branch .. "^{commit}" })
  if code == 0 and type(out) == "string" and out:match("^%x+$") then return out end
  return nil
end
M.branch_head = branch_head

-- checkpoint the whole tree at ref: off the loop under an actor
-- (threadops.checkpoint_any), the C git.checkpoint elsewhere
local function checkpoint(dir, ref)
  local okt, tops = pcall(require, "threadops")
  if okt and type(tops) == "table" and tops.checkpoint_any then return tops.checkpoint_any(dir, ref) end
  return git.checkpoint(dir, ref)
end

-- Where a rebase or a bisect of refs/heads/<branch> is in progress, or nil |
-- nil, why. `git worktree list` shows such a worktree as detached, but the
-- branch is still in use there: `git branch -D` refuses it, and git reads the
-- same files to know (BMUX-302).
local function mid_operation_at(repo, branch)
  local common, code = gitrun(repo, { "rev-parse", "--git-common-dir" })
  common = type(common) == "string" and common:gsub("[\r\n]+$", "") or ""
  if code ~= 0 or common == "" then return nil, "git rev-parse failed" end
  if common:sub(1, 1) ~= "/" and not common:match("^%a:[/\\]") then common = repo .. "/" .. common end
  local function lines(path)
    if not sys.lstat(path) then return {} end
    local f = io.open(path, "rb")
    local s = f and f:read("a")
    if f then f:close() end
    if not s then return nil end
    local t = {}
    for l in s:gmatch("[^\r\n]+") do t[#t + 1] = l end
    return t
  end
  local dirs = { common }
  for _, n in ipairs(sys.listdir(common .. "/worktrees") or {}) do dirs[#dirs + 1] = common .. "/worktrees/" .. n end
  local ref = "refs/heads/" .. branch
  for i, d in ipairs(dirs) do
    for _, f in ipairs({ "rebase-merge/head-name", "rebase-apply/head-name", "rebase-merge/update-refs", "BISECT_START" }) do
      local t = lines(d .. "/" .. f)
      if not t then return nil, "cannot read " .. d .. "/" .. f end
      for _, l in ipairs(t) do
        if l == ref or (f == "BISECT_START" and l == branch) then
          local wt = i > 1 and lines(d .. "/gitdir")
          return wt and wt[1] and wt[1]:gsub("/%.git$", "") or repo
        end
      end
    end
  end
  return nil
end

-- Where refs/heads/<branch> is checked out, among repo's worktrees (the
-- main checkout included), or nil. A worktree in the middle of rebasing or
-- bisecting the branch counts.
local function checked_out_at(repo, branch)
  local out, code = gitrun(repo, { "worktree", "list", "--porcelain" })
  if code ~= 0 or type(out) ~= "string" then return nil, "git worktree list failed" end
  local path
  for line in out:gmatch("[^\n]+") do
    local p = line:match("^worktree (.+)$")
    if p then path = p end
    if line == "branch refs/heads/" .. branch then return path or "?" end
  end
  return mid_operation_at(repo, branch)
end

-- test seam (BMUX-248): hooks.before_branch_delete(repo, branch, head) runs
-- in remove() after the last head check, right before the branch is deleted
M.hooks = {}

-- delete_judged_branch(repo, branch, head) -> true | nil, why
-- Compare-and-delete (BMUX-248): the branch goes only if it still points at
-- the head that was judged. `git branch -D` deletes whatever the branch holds
-- by then, so a commit made between the last check and the delete was lost
-- from every branch; `git update-ref -d <ref> <old>` refuses a branch that
-- moved, atomically. update-ref alone would also delete a branch checked out
-- in another worktree (a person's own checkout), which `git branch` refuses:
-- so that is checked first, and checked again after the delete; a checkout
-- that appeared in between gets its branch back at the judged head (nothing
-- was committed on it, or the delete would have been refused).
function M.delete_judged_branch(repo, branch, head)
  local ref = "refs/heads/" .. branch
  local at, lerr = checked_out_at(repo, branch)
  if lerr then return nil, lerr end
  if at then return nil, branch .. " is checked out at " .. at .. "; kept" end
  local out, code = gitrun(repo, { "update-ref", "-d", ref, head })
  if code ~= 0 then
    return nil, string.format("%s moved from %s since it was judged; kept (%s)", branch,
      tostring(head):sub(1, 12), tostring(out or ""):gsub("%s+$", ""):sub(1, 200))
  end
  local again = checked_out_at(repo, branch)
  if again then
    pcall(gitrun, repo, { "update-ref", ref, head, "" })
    return nil, branch .. " was checked out at " .. again .. " while it was deleted; restored and kept"
  end
  -- what `git branch -D` also drops: the branch's config section
  pcall(gitrun, repo, { "config", "--remove-section", "branch." .. branch })
  return true
end

local function worktree_remove(repo, path)
  if require("ship").is_offloop() then
    local out, code = gitrun(repo, { "worktree", "remove", "--force", path })
    if code == 0 then return true end
    return nil, "worktree remove failed: " .. tostring(out)
  end
  return git.worktree_remove(repo, path)
end

-- how long remove holds the lease while it tears a tree down; released at the
-- end, and a dead holder's lease is not live whatever its deadline
M.REMOVE_LEASE_S = 600
function M.remove(id, opts)
  opts = opts or {}
  local row = M.get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local tree_gone = not (row.cwd and sys.stat(row.cwd))
  if row.state == "landed" and tree_gone then return row end
  -- a removed thread has nothing left to tear down unless the caller came for
  -- its branch or refs (a removed thread whose branch landed later)
  if row.state == "removed" and not (opts.delete_branch or opts.collapse_refs) then return row end
  if type(_G.git) ~= "table" then return nil, "internal", "git capability unavailable" end
  -- the last turn's checkpoints in the other repositories may still be being
  -- taken by this process: not while their worktrees are pulled from under
  -- them, nor after the refs were dropped (BMUX-314)
  local TO = package.loaded.threadops
  if TO and not opts.dry_run then
    local okw, wwhy = TO.wait_extras(row.id)
    if not okw then return nil, "busy", wwhy end
  end
  local me = math.tointeger(opts.pid) or uv.os_getpid()
  local lrow = db():query("SELECT " .. OWNER .. " FROM threads WHERE id=?", { row.id })[1]
  if live(lrow) and not (lrow.owner_pid == me and here(lrow)) then
    return nil, "in_use", string.format("thread %s is in use by pid %s on %s", row.id,
      tostring(lrow.owner_pid), tostring(lrow.owner_host))
  end
  local function moved()
    if not opts.expect_head then return nil end
    local cur = branch_head(row.repo, row.branch)
    if cur ~= opts.expect_head then
      return string.format("%s moved from %s to %s since it was judged; nothing removed, check again",
        tostring(row.branch), tostring(opts.expect_head):sub(1, 12), tostring(cur or "nothing"):sub(1, 12))
    end
    return nil
  end
  local mv = moved()
  if mv then return nil, "head_moved", mv end
  -- a multi-repo thread's other worktrees (BMUX-221): each is judged on its
  -- own, before anything goes. Landed speaks for the first repository only,
  -- so commits on no remote in another one keep the thread unless forced.
  local extras = {}
  for _, e in ipairs(M.repos(row)) do
    if not e.primary and e.cwd and sys.stat(e.cwd) == "dir" then
      if not M.inside_worktrees(e.cwd) then
        return nil, "outside", "the worktree " .. e.cwd .. " (" .. e.name .. ") is not under " .. M.worktrees_root()
      end
      local n, derr = M.dirty_files(e.cwd)
      if not n then return nil, "internal", "git status failed in " .. e.name .. ": " .. tostring(derr) end
      if n > 0 and not (opts.discard or opts.force) then
        return nil, "dirty", string.format("%s has %d uncommitted change%s; discard to throw %s away",
          e.name, n, n == 1 and "" or "s", n == 1 and "it" or "them")
      end
      local u, uerr = M.unpushed(e)
      if u == nil then return nil, "internal", "git rev-list failed in " .. e.name .. ": " .. tostring(uerr) end
      if u > 0 and not opts.force then
        return nil, "unpushed", string.format("%s in %s has %d commit%s on no remote; push it or force",
          tostring(e.branch), e.name, u, u == 1 and "" or "s")
      end
      -- what deletes the branch counts the branch: the agent may have checked
      -- out another one here (BMUX-310)
      e.branch_pushed = e.branch and M.unpushed(e, "refs/heads/" .. e.branch) == 0
      extras[#extras + 1] = e
    end
  end
  if opts.dry_run and #extras > 0 and not (row.managed and row.cwd and sys.stat(row.cwd) == "dir") then
    return row, { would = "remove" }
  end
  local has_tree = row.managed and row.cwd and sys.stat(row.cwd) == "dir"
  local report = { checkpoint = nil, branch_deleted = false, worktree_removed = false }
  local pushed = false   -- every commit on the branch is on a remote or in the default branch
  if has_tree then
    if not M.inside_worktrees(row.cwd) then
      return nil, "outside", "the worktree " .. row.cwd .. " is not under " .. M.worktrees_root()
        .. "; boggart only deletes there (remove it with git worktree remove)"
    end
    local n, derr = M.dirty_files(row.cwd)
    if not n then return nil, "internal", "git status failed: " .. tostring(derr) end
    if n > 0 and not (opts.discard or opts.force) then
      return nil, "dirty", string.format("the thread has %d uncommitted change%s; discard to throw %s away",
        n, n == 1 and "" or "s", n == 1 and "it" or "them")
    end
    if not opts.landed then
      local u, uerr = M.unpushed(row)
      if u == nil then return nil, "internal", "git rev-list failed: " .. tostring(uerr) end
      pushed = u == 0 and row.branch and M.unpushed(row, "refs/heads/" .. row.branch) == 0
      if u > 0 and not opts.force then
        return nil, "unpushed", string.format("%s has %d commit%s on no remote; push it or force",
          tostring(row.branch), u, u == 1 and "" or "s")
      end
    end
    if opts.dry_run then return row, { would = "remove" } end
    -- From here the tree goes: hold the thread's lease until it is gone, so
    -- another process (a run job) cannot start in it while the steps below
    -- yield on git. The take is a conditional update, so it is refused if
    -- one took it while the checks above ran (BMUX-237).
    local took = false
    local cur = db():query("SELECT " .. OWNER .. " FROM threads WHERE id=?", { row.id })[1]
    if not (live(cur) and cur.owner_pid == me and here(cur)) then
      local okl, lerr = M.lease(row.id, me, M.REMOVE_LEASE_S, true)
      if not okl then return nil, "in_use", "thread " .. row.id .. " was taken while it was checked: " .. tostring(lerr) end
      took = true
    end
    local function fail(code, why)
      if took then pcall(M.release, row.id, me, true) end
      return nil, code, why
    end
    -- the status and unpushed checks may have yielded: judge the head again
    mv = moved()
    if mv then return fail("head_moved", mv) end
    -- the safety net first: everything in the tree, untracked files included
    local okc, cp, cerr = pcall(checkpoint, row.cwd, "refs/boggart/" .. row.id .. "/final")
    if not okc or not cp then
      return fail("internal", "final checkpoint failed: " .. tostring(okc and cerr or cp))
    end
    report.checkpoint = "refs/boggart/" .. row.id .. "/final"
    local okr, rerr = worktree_remove(row.repo, row.cwd)
    if not okr then return fail("internal", "worktree remove failed: " .. tostring(rerr)) end
    report.worktree_removed = true
    local okp, proj = pcall(require, "project")
    if okp and type(proj) == "table" and proj.detach_root then pcall(proj.detach_root, row.cwd) end
  end
  if opts.dry_run then return row, { would = "remove" } end
  -- the other repositories: the same safety net, then the worktree. A
  -- branch the thread never committed to (its tip is still base_sha) goes
  -- (compare-and-delete, so a commit made meanwhile keeps it); one with
  -- commits stays unless ?delete_branch says otherwise, by the primary's
  -- rule: -D when forced or when every commit is on a remote, else -d.
  local function drop_extra_branch(e, er)
    if not (e.branch and e.branch ~= "" and e.repo and sys.stat(e.repo)) then return end
    local def = default_branch(e.repo)
    if e.branch == def or e.branch == "main" or e.branch == "master" then return end
    local ref = "refs/heads/" .. e.branch
    local tip, tc = gitrun(e.repo, { "rev-parse", "--verify", "--quiet", ref })
    if tc ~= 0 or type(tip) ~= "string" or tip == "" then return end
    if type(e.base_sha) == "string" and e.base_sha:match("^%x+$") and tip == e.base_sha then
      local _, c = gitrun(e.repo, { "update-ref", "-d", ref, e.base_sha })
      er.branch_deleted = c == 0
    elseif opts.delete_branch then
      local flag = (opts.force or e.branch_pushed) and "-D" or "-d"
      local _, c = gitrun(e.repo, { "branch", flag, "--", e.branch })
      er.branch_deleted = c == 0
    end
    if not er.branch_deleted then er.branch_kept = true end
  end
  if #extras > 0 then
    report.repos = {}
    local okp, proj = pcall(require, "project")
    for _, e in ipairs(extras) do
      local er = { name = e.name, worktree_removed = false }
      local okc, cp, cerr = pcall(checkpoint, e.cwd, "refs/boggart/" .. row.id .. "/final")
      if not okc or not cp then
        er.error = "final checkpoint failed: " .. tostring(okc and cerr or cp)
      else
        er.checkpoint = "refs/boggart/" .. row.id .. "/final"
        local okr, rerr = worktree_remove(e.repo, e.cwd)
        if okr then
          er.worktree_removed = true
          if okp and type(proj) == "table" and proj.detach_root then pcall(proj.detach_root, e.cwd) end
          pcall(gitrun, e.repo, { "worktree", "prune" })
          er.branch_deleted = false
          pcall(drop_extra_branch, e, er)
        else
          er.error = tostring(rerr)
        end
      end
      report.repos[#report.repos + 1] = er
    end
  end
  if row.repo and sys.stat(row.repo) then pcall(gitrun, row.repo, { "worktree", "prune" }) end
  if opts.delete_branch and row.managed and row.branch and row.branch ~= "" and row.repo then
    local def = default_branch(row.repo)
    if row.branch ~= def and row.branch ~= "main" and row.branch ~= "master" then
      -- -d asks git to check the branch is merged into HEAD or its upstream;
      -- a branch whose commits are all on a remote (checked above) or that
      -- landed is safe to drop without that, and force says so explicitly
      local flag = (opts.force or opts.landed or pushed) and "-D" or "-d"
      -- the worktree is gone, but the branch can still move in the source
      -- checkout: a head that is not the one judged keeps the branch
      local mv2 = moved()
      if not mv2 and M.hooks.before_branch_delete then
        M.hooks.before_branch_delete(row.repo, row.branch, opts.expect_head)
      end
      if mv2 then
        report.branch_kept = mv2
      elseif opts.expect_head and flag == "-D" then
        -- judged: delete only the head that was judged (compare-and-delete)
        local okd, why = M.delete_judged_branch(row.repo, row.branch, opts.expect_head)
        report.branch_deleted = okd == true
        if not okd then report.branch_kept = why end
      else
        local _, bcode = gitrun(row.repo, { "branch", flag, "--", row.branch })
        report.branch_deleted = bcode == 0
      end
    end
  end
  if opts.collapse_refs and row.repo then
    report.refs_collapsed = M.collapse_refs(row.repo, row.id)
  end
  pcall(M.release, row.id, me)
  local new = M.set(row.id, { state = opts.state or "removed" }) or row
  -- its "always" grants in this process end with it (BMUX-261)
  local tm = package.loaded.threadmode
  if tm then tm.forget(row.id) end
  return new, report
end

return M
