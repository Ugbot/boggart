-- store_snapshot.lua -- store.open() copies an older store before migrating
-- it in place (lua/storesnap.lua, BMUX-171). Without the copy, the build that
-- wrote the store refuses it after the migration and its rows as they were
-- are gone.
--
-- Run: boggart --eval tests/store_snapshot.lua
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, n .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

local store, snap = bog.store, require("storesnap")
local ROOT = os.tmpname() .. "_store_snapshot"
sys.mkdir_p(ROOT)

-- A store as schema 1 left it: version stamped 1, memory titles still
-- globally UNIQUE, no project/principal columns.
local function schema1(dir)
  sys.mkdir_p(dir)
  local c = db.open(dir .. "/boggart.db")
  c:exec([[
    CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
    CREATE TABLE sessions (id INTEGER PRIMARY KEY, title TEXT, model TEXT,
      created INTEGER, updated INTEGER, messages TEXT);
    CREATE TABLE memory (id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE,
      body TEXT NOT NULL, created INTEGER, updated INTEGER);
  ]])
  c:run("INSERT INTO meta(key,value) VALUES('schema_version','1')")
  c:run("INSERT INTO sessions(title,messages) VALUES('kept from v1','[]')")
  c:run("INSERT INTO memory(title,body) VALUES('archive','the eleven-minute kettle')")
  c:close()
  return dir .. "/boggart.db"
end

local function open_at(path)
  if bog.db then bog.db:close() end
  bog.db = nil
  bog.store_path = path
  return bog.try(store.open)
end

local function count_snaps(path)
  return #snap.list(path)
end

-- ---- an older store is copied first, then migrated --------------------------
do
  local path = schema1(ROOT .. "/v1")
  local good, err = open_at(path)
  ok(good, "a schema-1 store opens (" .. tostring(err) .. ")")
  local s = store.state and store.state.snapshot
  ok(type(s) == "string", "open() reports the snapshot it took")
  if s then
    local kind, _, _, perm = sys.stat(s)
    eq(kind, "file", "the snapshot is on disk")
    ok(s:find("/snapshots/boggart%.db%.v1%.%d%d%d%d%d%d%d%dT%d%d%d%d%d%dZ%.") ~= nil,
       "named boggart.db.v<found>.<UTC>.<build> in snapshots/ (" .. s .. ")")
    if sys.caps().shell_kind ~= "cmd" then -- Windows has no mode bits to check
      eq(perm, 0x180, "the snapshot is owner-only (0600)")
    end
    local c = db.open(s)
    eq(store.schema_version(c), 1, "the snapshot is still schema 1")
    eq(#c:query("SELECT id FROM sessions WHERE title='kept from v1'"), 1, "...with the original session row")
    eq((c:query("SELECT body FROM memory WHERE title='archive'")[1] or {}).body,
       "the eleven-minute kettle", "...and the original memory row")
    local cols = {}
    for _, r in ipairs(c:query("PRAGMA table_info(sessions)")) do cols[r.name] = true end
    ok(not cols.project, "...untouched by the migration")
    c:close()
  end
  eq(store.schema_version(bog.db), store.SCHEMA_VERSION, "the live store is migrated to the current schema")
  eq(#bog.db:query("SELECT id FROM sessions WHERE title='kept from v1'"), 1, "...keeping its rows")

  -- A current store is not copied again.
  local good2 = open_at(path)
  ok(good2 and not store.state.snapshot, "reopening a current store takes no snapshot")
  eq(count_snaps(path), 1, "...so there is still exactly one")
end

-- ---- a new store gets none --------------------------------------------------
do
  local dir = ROOT .. "/fresh"
  sys.mkdir_p(dir)
  local good = open_at(dir .. "/boggart.db")
  ok(good and store.state.first_run, "a new store opens as a first run")
  ok(not store.state.snapshot, "...with no snapshot")
  eq(sys.stat(dir .. "/snapshots"), nil, "...and no snapshots directory")
end

-- ---- a store from before the version key counts as v0 -----------------------
do
  local dir = ROOT .. "/unversioned"
  sys.mkdir_p(dir)
  local c = db.open(dir .. "/boggart.db")
  c:exec("CREATE TABLE sessions (id INTEGER PRIMARY KEY, title TEXT, model TEXT," ..
         " created INTEGER, updated INTEGER, messages TEXT);")
  c:close()
  local good = open_at(dir .. "/boggart.db")
  local s = good and store.state.snapshot
  ok(s and s:find("boggart%.db%.v0%.") ~= nil, "an unversioned store with tables is snapshotted as v0")
end

-- ---- a new store another process is still making is not an old one -----------
do
  local dir = ROOT .. "/half"
  sys.mkdir_p(dir)
  -- what this build leaves between its first table and its version: made here
  -- by cutting the version out of a store it just created
  open_at(dir .. "/boggart.db")
  bog.db:run("DELETE FROM meta WHERE key='schema_version'")
  local good = open_at(dir .. "/boggart.db")
  ok(good and not store.state.first_run, "a half-made store opens, and is not a first run")
  ok(not store.state.snapshot, "...and is not copied as if it were old (" .. tostring(store.state.snapshot) .. ")")
  eq(store.schema_version(bog.db), store.SCHEMA_VERSION, "...and has its version")
end
-- the same from outside: several processes start at once on a new directory
if sys.caps().shell_kind ~= "cmd" then
  local dir = ROOT .. "/together"
  local exe = require("uv").exepath()
  local cmd = {}
  for i = 1, 8 do
    cmd[#cmd + 1] = string.format("BOGGART_HOME=%q %q sessions > %q 2>&1 &", dir, exe, ROOT .. "/out" .. i)
  end
  os.execute(table.concat(cmd, " ") .. " wait")
  local said = {}
  for i = 1, 8 do
    local f = io.open(ROOT .. "/out" .. i, "r")
    said[#said + 1] = f and f:read("a") or "no output"
    if f then f:close() end
  end
  said = table.concat(said, "\n")
  ok(not said:find("snapshot", 1, true), "eight processes starting at once copy nothing [" .. said:sub(1, 300) .. "]")
  ok(not said:find("boggart: ", 1, true), "...and none of them fails [" .. tostring(said:match("boggart: .*")):sub(1, 600) .. "]")
  eq(sys.stat(dir .. "/snapshots"), nil, "...so there is no snapshots directory")
end

-- ---- a store is moved aside for damage, not for being busy ----------------------
do
  local dir = ROOT .. "/busy"
  sys.mkdir_p(dir)
  local path = dir .. "/boggart.db"
  open_at(path)
  bog.db:run("INSERT INTO meta(key,value) VALUES('kept','yes')")
  bog.db:close(); bog.db = nil
  local holder = db.open(path)
  holder:exec("PRAGMA journal_mode=DELETE; PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;")
  store.BUSY_MS, store.DAMAGE_WAIT_S = 100, 0.3
  local good, err = open_at(path)
  ok(not good and tostring(err):find("in use", 1, true), "a store held by another program is not opened, and says so ("
    .. tostring(err) .. ")")
  local moved = 0
  for _, f in ipairs(sys.listdir(dir) or {}) do
    if tostring(type(f) == "table" and f.name or f):find("corrupt", 1, true) then moved = moved + 1 end
  end
  eq(moved, 0, "...and is not moved aside")
  holder:exec("COMMIT"); holder:close()
  store.BUSY_MS, store.DAMAGE_WAIT_S = 5000, 6
  good = open_at(path)
  local kept = good and bog.db:query("SELECT value FROM meta WHERE key='kept'")
  eq(kept and kept[1] and kept[1].value, "yes", "it opens with all it had once it is free")

  bog.db:close(); bog.db = nil
  bog.util.write_file(path, string.rep("this is no database\n", 400))
  good = open_at(path)
  ok(good and store.state.recovered and sys.stat(store.state.recovered) == "file",
    "a file that is no database is moved aside and a new store made")
end

-- ---- only the newest KEEP are kept ------------------------------------------
do
  local path = schema1(ROOT .. "/keep")
  for _ = 1, snap.KEEP + 2 do
    open_at(path)
    bog.db:run("UPDATE meta SET value='1' WHERE key='schema_version'")
  end
  eq(count_snaps(path), snap.KEEP, "at most KEEP snapshots are kept")
end

-- ---- no copy, no migration --------------------------------------------------
do
  local dir = ROOT .. "/nocopy"
  local path = schema1(dir)
  bog.util.write_file(dir .. "/snapshots", "a file where the directory should be")
  local good, err = open_at(path)
  ok(not good, "a store whose snapshot cannot be taken is not opened")
  ok(type(err) == "table" and err.boggart_error and tostring(err):find("Nothing has been changed", 1, true),
     "...with a diagnosed error saying nothing changed (" .. tostring(err) .. ")")
  ok(bog.db == nil, "...and no half-open connection")
  local c = db.open(path)
  eq(store.schema_version(c), 1, "...and the store is still schema 1")
  local cols = {}
  for _, r in ipairs(c:query("PRAGMA table_info(sessions)")) do cols[r.name] = true end
  ok(not cols.project, "...with no migration applied")
  c:close()
end

bog.store_path = nil
if bog.db then bog.db:close() end
bog.db = nil
sys.rmtree(ROOT)
io.write(string.format("store_snapshot: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
