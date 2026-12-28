-- store_restore.lua -- `boggart store snapshots` and `boggart store restore`
-- (lua/storesnap.lua, BMUX-171), run as the real binary against throwaway
-- homes: the subcommand is dispatched before the store opens, and that wiring
-- is what this checks.
--
-- Needs BOGGART_TEST_BIN (set by CMake) and a POSIX shell; skips without them.
-- Run: BOGGART_TEST_BIN=$PWD/build/boggart build/boggart --eval tests/store_restore.lua
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, n .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "") or sys.caps().shell_kind == "cmd" then
  io.write("store_restore: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end

local store = bog.store
local ROOT = os.tmpname() .. "_store_restore"
sys.mkdir_p(ROOT)

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function boggart(home, args)
  local r = sys.exec("env -u BOGGART_STORE -u ANTHROPIC_API_KEY HOME=" .. q(home) ..
    " BOGGART_HOME=" .. q(home) .. " " .. q(bin) .. " " .. args .. " 2>&1", 60)
  return r.code, r.out or ""
end

local function schema_of(path)
  local c = db.open(path)
  local v = store.schema_version(c)
  c:close()
  return v
end

-- ---- a schema-1 store, migrated by a real start ------------------------------
local home = ROOT .. "/home"
sys.mkdir_p(home)
local dbpath = home .. "/boggart.db"
do
  local c = db.open(dbpath)
  c:exec([[
    CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
    CREATE TABLE sessions (id INTEGER PRIMARY KEY, title TEXT, model TEXT,
      created INTEGER, updated INTEGER, messages TEXT);
    CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT, updated INTEGER);
  ]])
  c:run("INSERT INTO kv(key,value) VALUES('skill:kept-row', ?)",
    { 'return { description = "kept in the store", instructions = "steep it" }' })
  c:run("INSERT INTO meta(key,value) VALUES('schema_version','1')")
  c:run("INSERT INTO sessions(title,messages) VALUES('kept from v1','[]')")
  c:close()
end
-- a skill kept as a file beside it: an upgrade and a restore leave it alone
sys.mkdir_p(home .. "/lua/skills")
bog.util.write_file(home .. "/lua/skills/kept-file.lua",
  'return { description = "kept as a file", instructions = "warm the pot" }\n')
local probe = ROOT .. "/probe.lua"
bog.util.write_file(probe, [[
io.write("snapshot=", tostring(bog.store.state.snapshot), "\n")
for _, s in ipairs(bog.skills.list()) do
  if s.name:find("^kept") then io.write("skill ", s.name, "=", bog.skills.resolve({ s.name }), "\n") end
end
return 0
]])
local function skills_kept(text, when)
  ok(text:find("skill kept%-row=.-steep it") ~= nil, "the skill in the store survives " .. when .. ": " .. text)
  ok(text:find("skill kept%-file=.-warm the pot") ~= nil, "the skill kept as a file survives " .. when .. ": " .. text)
end
local code, out = boggart(home, "--eval " .. q(probe))
eq(code, 0, "a start against the schema-1 store succeeds: " .. out)
ok(out:find("snapshot=" .. home .. "/snapshots/boggart.db.v1.", 1, true) ~= nil,
   "...and took a snapshot before migrating: " .. out)
eq(schema_of(dbpath), store.SCHEMA_VERSION, "the live store is now current")
skills_kept(out, "the upgrade")

-- ---- snapshots lists it -----------------------------------------------------
code, out = boggart(home, "store snapshots")
eq(code, 0, "store snapshots exits 0: " .. out)
local name = out:match("(boggart%.db%.v1%.%S+)")
ok(name ~= nil, "...and names the v1 snapshot: " .. out)
code, out = boggart(home, "store snapshots --json")
local okj, j = pcall(require("json").decode, out)
ok(okj and type(j) == "table" and j.snapshots and j.snapshots[1] and j.snapshots[1].schema == 1,
   "store snapshots --json carries the schema: " .. out)

-- ---- restore is refused while the store is held ----------------------------
do
  local holder = db.open(dbpath)
  holder:query("SELECT count(*) FROM sessions") -- a running boggart, idle
  code, out = boggart(home, "store restore " .. q(name or "missing"))
  eq(code, 1, "restore while another process holds the store fails: " .. out)
  ok(out:find("open in another boggart process", 1, true) ~= nil, "...saying why: " .. out)
  holder:close()
  eq(schema_of(dbpath), store.SCHEMA_VERSION, "...and changed nothing")
end

-- ---- restore brings schema 1 back --------------------------------------------
code, out = boggart(home, "store restore " .. q(name or "missing"))
eq(code, 0, "restore with the store free succeeds: " .. out)
eq(schema_of(dbpath), 1, "the store is schema 1 again")
do
  local c = db.open(dbpath)
  eq(#c:query("SELECT id FROM sessions WHERE title='kept from v1'"), 1, "...with its v1 rows")
  local cols = {}
  for _, r in ipairs(c:query("PRAGMA table_info(sessions)")) do cols[r.name] = true end
  ok(not cols.project, "...as v1 had them, unmigrated")
  c:close()
end
local replaced = out:match("the store it replaced: (%S+)")
ok(replaced and sys.stat(replaced) == "file", "the replaced store is kept, not deleted: " .. out)
if replaced then eq(schema_of(replaced), store.SCHEMA_VERSION, "...as the migrated store it was") end
local _, _, _, perm = sys.stat(dbpath)
eq(perm, 0x180, "the restored store is owner-only (0600)")

code, out = boggart(home, "--eval " .. q(probe))
eq(code, 0, "the restored store opens (and is migrated again): " .. out)
skills_kept(out, "the restore")

-- ---- bad input ---------------------------------------------------------------
code, out = boggart(home, "store restore no-such-snapshot")
eq(code, 1, "restoring a snapshot that is not there fails")
ok(out:find("no such snapshot", 1, true) ~= nil, "...naming the problem: " .. out)
code = boggart(home, "store frobnicate")
ok(code ~= 0, "an unknown verb is not a success")

-- ---- a fresh home creates no snapshot ----------------------------------------
do
  local fresh = ROOT .. "/fresh"
  sys.mkdir_p(fresh)
  code, out = boggart(fresh, "--eval " .. q(probe))
  eq(code, 0, "a first start in a fresh home succeeds: " .. out)
  ok(out:find("snapshot=nil", 1, true) ~= nil, "...taking no snapshot")
  eq(sys.stat(fresh .. "/snapshots"), nil, "...and making no snapshots directory")
  code, out = boggart(fresh, "store snapshots")
  eq(code, 0, "store snapshots in a fresh home exits 0")
  ok(out:find("no snapshots", 1, true) ~= nil, "...and says there are none: " .. out)
end

sys.rmtree(ROOT)
io.write(string.format("store_restore: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
