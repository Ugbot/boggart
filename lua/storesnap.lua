-- storesnap.lua -- copies of the store taken before a schema migration, and
-- `boggart store snapshots | restore <file>` to bring one back (BMUX-171).
--
-- store.open() migrates an older store in place. Without a copy, going back to
-- the older build after that is a refused store ("written by a newer
-- boggart"), and the rows as they were before the migration are gone. So the
-- first open that is about to migrate takes a snapshot first:
--
--   <store dir>/snapshots/boggart.db.v<found>.<UTC>.<build>   (0600, newest KEEP kept)
--
-- <found> is the schema the store had (v0: a store from before the version
-- was recorded). The copy is VACUUM INTO, one read transaction, so another
-- process writing while it is taken cannot tear it.
--
-- Restore replaces the live store, so it is refused while any other process
-- has it open, and the store it replaces is kept beside the snapshots rather
-- than deleted: what was written since the snapshot is still the user's data.

local M = {}

M.KEEP = 5
M.PREFIX = "boggart.db.v"

local function dir_of(path)
  local d = path:match("^(.*)[/\\][^/\\]+$")
  return (d and d ~= "") and d or "."
end

function M.dir(store_path) return dir_of(store_path) .. "/snapshots" end

local function utc() return os.date("!%Y%m%dT%H%M%SZ") end

-- The build that took the snapshot, short and safe in a file name: the core
-- commit when the binary carries one, else the version string.
local function build_tag()
  local b = boggart and boggart.build
  local s = (type(b) == "table" and type(b.core) == "string" and b.core:sub(1, 7))
    or tostring(bog.version or "dev")
  s = s:gsub("[^%w%.%-]", "-")
  return s ~= "" and s or "dev"
end

-- Snapshot files in the directory, newest first. The UTC stamp in the name,
-- not the mtime, orders them: a copied or restored-from-backup directory
-- keeps the names but not the times.
function M.list(store_path)
  local d = M.dir(store_path)
  local out = {}
  for _, name in ipairs(sys.listdir(d) or {}) do
    local v, at = name:match("^boggart%.db%.v(%d+)%.(%d%d%d%d%d%d%d%dT%d%d%d%d%d%dZ)")
    if v and not name:find("%-wal$") and not name:find("%-shm$") then
      local _, _, size = sys.stat(d .. "/" .. name)
      out[#out + 1] = { name = name, path = d .. "/" .. name, schema = tonumber(v), at = at,
                        size = size }
    end
  end
  table.sort(out, function(a, b)
    if a.at ~= b.at then return a.at > b.at end
    return a.name > b.name
  end)
  return out
end

local function prune(store_path)
  local all = M.list(store_path)
  for i = M.KEEP + 1, #all do os.remove(all[i].path) end
end

local function vacuum_into(conn, dest)
  local ok, r, e = pcall(conn.run, conn, "VACUUM INTO ?", { dest })
  if not ok then return nil, tostring(r) end
  if r == nil and e then return nil, tostring(e) end
  return true
end

-- take(conn, store_path, found) -> snapshot path | nil, why
-- conn is the open store, about to be migrated; found its schema (nil: none
-- recorded).
function M.take(conn, store_path, found)
  local d = M.dir(store_path)
  local okd, derr = sys.mkdir_p(d)
  if not okd then
    return nil, "cannot create " .. d .. ": " .. tostring(derr)
  end
  pcall(sys.chmod, d, 0x1C0) -- 0700: the copies hold what the store holds
  local base = d .. "/" .. M.PREFIX .. tostring(found or 0) .. "." .. utc() .. "." .. build_tag()
  local dest, n = base, 1
  while sys.stat(dest) do n = n + 1; dest = base .. "." .. n end
  local ok, err = vacuum_into(conn, dest)
  if not ok then os.remove(dest); return nil, err end
  pcall(sys.chmod, dest, 0x180) -- 0600
  prune(store_path)
  return dest
end

-- Does another process have this database open? A connection in exclusive
-- locking mode cannot take its lock while any other connection holds the
-- WAL open, even an idle one, so this answers for a boggart that is merely
-- running and not writing -- which BEGIN IMMEDIATE alone would miss.
function M.held(path)
  if sys.stat(path) ~= "file" then return false end
  local c = db.open(path)
  if not c then return true end
  c:run("PRAGMA busy_timeout=0")
  pcall(c.run, c, "PRAGMA locking_mode=EXCLUSIVE")
  local ok, r, e = pcall(c.run, c, "BEGIN EXCLUSIVE")
  local held = (not ok) or (r == nil and e ~= nil)
  if not held then
    -- the lock is only real once the database is read
    local okq, rows = pcall(c.query, c, "SELECT count(*) AS n FROM sqlite_master")
    held = not okq or rows == nil
    pcall(c.run, c, "ROLLBACK")
  end
  c:close()
  return held
end

local function resolve(store_path, file)
  if not file or file == "" then return nil end
  if sys.stat(file) == "file" then return file end
  local p = M.dir(store_path) .. "/" .. file
  if sys.stat(p) == "file" then return p end
  return nil
end

-- restore(store_path, file) -> message | nil, why
function M.restore(store_path, file)
  local snap = resolve(store_path, file)
  if not snap then return nil, "no such snapshot: " .. tostring(file) end
  -- Check the copy before touching the live store: a restore that moves the
  -- store aside and then finds the snapshot unreadable has made things worse.
  local sc = db.open(snap)
  if not sc then return nil, snap .. " is not a database" end
  local ok, rows = pcall(sc.query, sc, "PRAGMA integrity_check")
  local verdict = ok and rows and rows[1] and (rows[1].integrity_check or rows[1][1])
  local schema = verdict == "ok" and require("store").schema_version(sc) or nil
  if verdict ~= "ok" then
    sc:close()
    return nil, snap .. " is not a sound database (" .. tostring(verdict or rows) .. ")"
  end
  if M.held(store_path) then
    sc:close()
    return nil, "the store at " .. store_path .. " is open in another boggart process; " ..
      "quit it (and any `boggart serve` or studio) and run this again"
  end
  local moved
  if sys.stat(store_path) == "file" then
    local d = M.dir(store_path)
    sys.mkdir_p(d)
    moved = d .. "/boggart.db.replaced." .. utc()
    local n = 1
    while sys.stat(moved) do n = n + 1; moved = d .. "/boggart.db.replaced." .. utc() .. "." .. n end
    local okm, merr = os.rename(store_path, moved)
    if not okm then sc:close(); return nil, "cannot move the current store aside: " .. tostring(merr) end
    for _, sfx in ipairs({ "-wal", "-shm" }) do
      if sys.stat(store_path .. sfx) == "file" then os.rename(store_path .. sfx, moved .. sfx) end
    end
    pcall(sys.chmod, moved, 0x180)
  end
  local okv, verr = vacuum_into(sc, store_path)
  sc:close()
  if not okv then
    os.remove(store_path)
    if moved then os.rename(moved, store_path) end
    return nil, "cannot restore " .. snap .. ": " .. tostring(verr)
  end
  pcall(sys.chmod, store_path, 0x180)
  local lines = { "restored " .. store_path .. " from " .. snap ..
    " (schema " .. tostring(schema or 0) .. ")" }
  if moved then lines[#lines + 1] = "  the store it replaced: " .. moved end
  lines[#lines + 1] = "  a newer boggart migrates it again, and snapshots it first"
  return table.concat(lines, "\n")
end

local USAGE = [[usage: boggart store snapshots [--json]
       boggart store restore <snapshot>

snapshots  the copies taken before a schema migration, newest first
restore    replace the store with a snapshot (a name from `snapshots`, or a
           path); refused while another boggart has the store open, and the
           store it replaces is kept in the snapshots directory]]

-- cli(args) -> text, exit code. Runs before the store is opened (boot.lua),
-- so restoring never fights this process's own connection, and it works with
-- a store this build would refuse.
function M.cli(args, store_path)
  args = args or {}
  store_path = store_path or require("store").path()
  local verb = args[1]
  if verb == "snapshots" or verb == "list" or verb == "ls" then
    local rows = M.list(store_path)
    if args[2] == "--json" then
      local json = require("json")
      return json.encode({ dir = M.dir(store_path), snapshots = #rows > 0 and rows or json.array }), 0
    elseif args[2] then return USAGE, 2 end
    if #rows == 0 then return "no snapshots in " .. M.dir(store_path), 0 end
    local lines = {}
    for _, r in ipairs(rows) do
      lines[#lines + 1] = string.format("%s  schema %d  %d bytes", r.name, r.schema, r.size or 0)
    end
    return table.concat(lines, "\n"), 0
  elseif verb == "restore" then
    if not args[2] or args[3] then return USAGE, 2 end
    local out, err = M.restore(store_path, args[2])
    if not out then return "store restore: " .. err, 1 end
    return out, 0
  elseif verb == "help" or verb == "--help" or verb == "-h" then
    return USAGE, 0
  end
  return USAGE, 2
end

return M
