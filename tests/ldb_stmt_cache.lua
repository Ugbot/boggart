-- ldb_stmt_cache.lua -- the prepared-statement cache in src/ldb.c (BSWARM-50).
--
-- The checkpoint and records paths run the same few statements thousands of
-- times. Each one used to be parsed and planned again on every call; the cache
-- keeps them prepared, keyed by SQL text. What matters beyond the count is that
-- a reused statement behaves exactly like a fresh one: no bindings carried over
-- from the last call, no read transaction held open between calls, the right
-- answer after a schema change, and a clean close.
-- Run: boggart --eval tests/ldb_stmt_cache.lua
local db = require("db")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local dir = os.tmpname() .. "_ldb_cache"
sys.mkdir_p(dir)
local path = dir .. "/t.db"
local c = assert(db.open(path))
ok(type(c.stats) == "function", "conn:stats exists")
assert(c:exec("PRAGMA journal_mode=WAL; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, n INTEGER)"))

-- ---- 10,000 identical inserts prepare once ----
local base = c:stats().prepares
assert(c:exec("BEGIN"))
for i = 1, 10000 do
  local r = c:run("INSERT INTO t(v, n) VALUES (?, ?)", { "row" .. i, i })
  if not r then ok(false, "insert " .. i); break end
end
assert(c:exec("COMMIT"))
local st = c:stats()
ok(st.prepares - base <= 1, "10,000 identical inserts prepare at most once (got "
   .. (st.prepares - base) .. ")")
ok(st.hits >= 9999, "...and reuse the cached statement (hits " .. st.hits .. ")")
eq(c:query("SELECT count(*) AS n FROM t")[1].n, 10000, "every insert landed")

-- ---- a reused statement starts with no bindings ----
-- Short params on the second call: the missing ? must be NULL, not the value
-- the previous call bound.
c:run("INSERT INTO t(v, n) VALUES (?, ?)", { "full", 7 })
local r = c:run("INSERT INTO t(v, n) VALUES (?, ?)", { "short" })
eq(c:query("SELECT n FROM t WHERE id=?", { r.rowid })[1].n, nil,
   "bindings are cleared between uses")
eq(r.changes, 1, "run reports changes from a cached statement")

-- ---- query results through the cache are fresh each time ----
local q = "SELECT v FROM t WHERE n=?"
eq(c:query(q, { 5 })[1].v, "row5", "cached query, first params")
eq(c:query(q, { 6 })[1].v, "row6", "cached query, second params")
eq(#c:query(q, { -1 }), 0, "cached query, no rows")

-- ---- a released statement holds no read transaction ----
-- A second connection writes and checkpoints; if a cached SELECT were left
-- un-reset it would pin the WAL and the TRUNCATE checkpoint would report busy.
c:query("SELECT v FROM t LIMIT 3")
local w = assert(db.open(path))
assert(w:run("INSERT INTO t(v, n) VALUES ('other', 0)"))
local cp = w:query("PRAGMA wal_checkpoint(TRUNCATE)")[1]
eq(cp and cp.busy, 0, "no cached statement pins the WAL")
eq(#c:query("SELECT v FROM t WHERE v='other'"), 1, "the reader sees the other connection's write")
assert(w:close())

-- ---- schema changes: the cached statement re-prepares itself ----
local sel = "SELECT * FROM t WHERE id=1"
local before = c:query(sel)[1]
eq(before.extra, nil, "no extra column yet")
assert(c:exec("ALTER TABLE t ADD COLUMN extra TEXT DEFAULT 'x'"))
eq(c:query(sel)[1].extra, "x", "a cached SELECT * sees a new column")

-- ---- errors leave the cache usable ----
local nr, err = c:run("INSERT INTO t(id, v) VALUES (?, ?)", { 1, "dup" })
ok(nr == nil and tostring(err):find("UNIQUE", 1, true), "constraint failure reported (" .. tostring(err) .. ")")
local again = c:run("INSERT INTO t(id, v) VALUES (?, ?)", { 999999, "ok" })
ok(again and again.changes == 1, "the same statement works after a failed step")
local _, perr = c:query("SELEC nonsense")
ok(perr and perr:find("prepare", 1, true), "a bad statement is a prepare error")
local _, eerr = c:query("   ")
ok(eerr ~= nil, "blank SQL is an error, not a crash")
ok(not pcall(c.query, c, "SELECT 1", "not a table"), "non-table params still raise")
eq(c:query("SELECT 1 AS one")[1].one, 1, "...and the cache still works afterwards")

-- ---- eviction: more distinct statements than slots ----
local p0 = c:stats().prepares
for i = 1, 200 do c:query("SELECT " .. i .. " AS k") end
local s2 = c:stats()
ok(s2.cached <= 64, "the cache is bounded (" .. s2.cached .. " cached)")
eq(s2.prepares - p0, 200, "distinct SQL prepares each time")
eq(c:query("SELECT 200 AS k")[1].k, 200, "a recently used statement survives eviction")
eq(c:stats().prepares, s2.prepares, "...without a new prepare")
c:query("SELECT 1 AS k")
eq(c:stats().prepares, s2.prepares + 1, "the least recently used one was evicted")

-- ---- re-entrancy: a params __index that queries the same SQL ----
-- The outer call holds the cached statement while the metamethod runs; the
-- inner call must get its own statement, not step the outer one.
local inner
local params = setmetatable({}, { __len = function() return 1 end,
  __index = function(_, i)
    if i == 1 then inner = c:query("SELECT v FROM t WHERE n=?", { 9 }) end
    return 8
  end })
local outer = c:query("SELECT v FROM t WHERE n=?", params)
eq(outer and outer[1] and outer[1].v, "row8", "outer query keeps its own statement")
eq(inner and inner[1] and inner[1].v, "row9", "inner query ran on a separate statement")

-- ---- close finalizes everything and reports success ----
local closed, cerr = c:close()
eq(closed, true, "close returns true with every cached statement finalized (" .. tostring(cerr) .. ")")
eq(c:close(), true, "close is idempotent")
ok(not pcall(c.query, c, "SELECT 1"), "a closed connection raises")

-- ---- 1,000 session checkpoints, with and without the cache ----
-- Each child is a fresh boggart whose store saves one session 1,000 times
-- (the per-turn checkpoint, store.sess_save) and reports the time and the
-- prepares it took, best of three. BOGGART_DB_STMT_CACHE=0 is the before: every statement
-- parsed and planned again. Timings vary by machine, so only the prepare
-- counts are asserted; the times are printed for the record.
local bin = os.getenv("BOGGART_TEST_BIN") or require("uv").exepath()
if bin then
  local probe = dir .. "/cp.lua"
  local f = assert(io.open(probe, "wb"))
  f:write([[
local uv = require("uv")
local store = bog.store
local id = store.sess_create("bench", "m")
local msgs = { { role = "user", content = { { type = "text", text = "checkpoint me" } } } }
store.sess_save(id, "bench", "m", msgs)
local conn = bog.db
local p0 = conn and conn:stats().prepares
local t0 = uv.hrtime()
for i = 1, 1000 do
  msgs[#msgs + 1] = { role = "assistant", content = { { type = "text", text = "turn " .. i } } }
  if #msgs > 8 then table.remove(msgs, 1) end
  store.sess_save(id, "bench", "m", msgs)
end
io.write(string.format("ms=%.1f prepares=%s\n", (uv.hrtime() - t0) / 1e6,
  p0 and tostring(conn:stats().prepares - p0) or "?"))
]])
  f:close()
  local runs = 0
  local function run(cap)
    runs = runs + 1
    local home = dir .. "/home" .. runs
    sys.mkdir_p(home)
    local env = "BOGGART_HOME='" .. home .. "'" .. (cap and (" BOGGART_DB_STMT_CACHE=" .. cap) or "")
    local p = io.popen(env .. " '" .. bin .. "' --eval '" .. probe .. "' 2>&1")
    local out = p:read("a"); p:close()
    return tonumber(out:match("ms=([%d%.]+)")), tonumber(out:match("prepares=(%d+)")), out
  end
  -- the commits' fsyncs make a single run noisy: best of three, alternating
  local ms_off, prep_off, out_off, ms_on, prep_on, out_on
  for _ = 1, 3 do
    local m, p, o = run("0")
    if m and (not ms_off or m < ms_off) then ms_off = m end
    prep_off, out_off = p or prep_off, o
    m, p, o = run(nil)
    if m and (not ms_on or m < ms_on) then ms_on = m end
    prep_on, out_on = p or prep_on, o
  end
  ok(ms_off and ms_on, "both checkpoint runs finished:\n" .. out_off .. out_on)
  if prep_off and prep_on then
    ok(prep_off >= 1000, "without the cache every checkpoint prepares (" .. prep_off .. ")")
    ok(prep_on <= 20, "with it, 1,000 checkpoints prepare a handful of statements (" .. prep_on .. ")")
  end
  io.write(string.format("1,000 checkpoints, best of 3: %.0f ms with the cache (%s prepares), %.0f ms without (%s)\n",
    ms_on or -1, tostring(prep_on), ms_off or -1, tostring(prep_off)))
end

sys.rmtree(dir)
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
