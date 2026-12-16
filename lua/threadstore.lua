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

M.STATES = { "draft", "running", "idle", "waiting", "done", "archived", "removed" }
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

-- create(fields) -> row | nil, err. state defaults to draft.
function M.create(fields)
  fields = fields or {}
  local cols, marks, vals = { "id", "created", "updated" }, { "?", "?", "?" }, {}
  local id, t = M.new_id(), os.time()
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

-- set(id, fields) -> row | nil, err. Only the fields given change; a nil value
-- leaves its column alone, so clear a text column with an empty string.
function M.set(id, fields)
  local sets, vals = {}, {}
  for name, v in pairs(fields or {}) do
    local c, err = coerce(name, v)
    if err then return nil, err end
    if c ~= nil then sets[#sets + 1], vals[#vals + 1] = name .. "=?", c end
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
-- the owner is on this host, its pid still runs -- so a crashed owner's lease
-- frees itself without waiting out the TTL. An owner on another host cannot be
-- probed from here; its lease is trusted until it expires.
local function hostname()
  local ok, h = pcall(uv.os_gethostname)
  return ok and h or "localhost"
end

function M.pid_alive(pid)
  pid = math.tointeger(pid)
  if not pid or pid < 1 then return false end
  local ok, err = uv.kill(pid, 0)
  -- EPERM means the process exists but belongs to someone else.
  return ok ~= nil or not tostring(err):find("ESRCH", 1, true)
end

local function live(row)
  if not row or not row.lease_until or not row.owner_pid then return false end
  if row.lease_until <= now_ms() then return false end
  if row.owner_host == hostname() then return M.pid_alive(row.owner_pid) end
  return true
end

function M.lease_live(id)
  local row = type(id) == "string"
    and db():query("SELECT owner_pid,owner_host,lease_until FROM threads WHERE id=?", { id })[1]
  return live(row)
end

-- lease(id, pid, ttl_s) -> row | nil, err. Takes or renews the lease. Refused
-- while another process holds a live one. The update is conditional on the
-- owner columns read, so two takers racing for an expired lease cannot both win.
function M.lease(id, pid, ttl_s)
  pid = math.tointeger(pid)
  if not pid or pid < 1 then return nil, "lease needs a pid" end
  ttl_s = tonumber(ttl_s) or 30
  local host = hostname()
  local row = db():query("SELECT owner_pid,owner_host,lease_until FROM threads WHERE id=?", { id })[1]
  if not row then return nil, "no such thread: " .. tostring(id) end
  if live(row) and not (row.owner_pid == pid and row.owner_host == host) then
    return nil, string.format("thread %s is leased by pid %s on %s", id,
      tostring(row.owner_pid), tostring(row.owner_host))
  end
  local r, err = db():run("UPDATE threads SET owner_pid=?, owner_host=?, lease_until=?, updated=? "
    .. "WHERE id=? AND COALESCE(owner_pid,-1)=? AND COALESCE(owner_host,'')=? "
    .. "AND COALESCE(lease_until,-1)=?",
    -- Sentinels rather than NULLs: a nil in the middle of a parameter array
    -- is a hole, and the binder may stop counting at it.
    { pid, host, now_ms() + math.floor(ttl_s * 1000), os.time(), id,
      row.owner_pid or -1, row.owner_host or "", row.lease_until or -1 })
  if not r then return nil, err end
  if r.changes == 0 then return nil, "thread " .. id .. " lease changed underneath; retry" end
  return M.get(id)
end

-- release(id, pid) -> true | nil, err. Drops the lease if pid holds it.
function M.release(id, pid)
  pid = math.tointeger(pid)
  if not pid then return nil, "release needs a pid" end
  local r, err = db():run("UPDATE threads SET owner_pid=NULL, owner_host=NULL, lease_until=NULL, "
    .. "updated=? WHERE id=? AND owner_pid=? AND owner_host=?",
    { os.time(), id, pid, hostname() })
  if not r then return nil, err end
  return r.changes > 0 or nil, r.changes > 0 and nil or "not the lease holder"
end

return M
