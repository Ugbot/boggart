-- core_seams.lua -- the seams a host without a desktop's disk needs (BBONE-191):
--
--   * the store opens at a path the host chooses (open(path), bog.store_path,
--     $BOGGART_STORE), not only <data dir>/boggart.db
--   * a database round-trips through conn:serialize() / db.deserialize(),
--     including the store itself, which runs in WAL
--   * the file tools (read, write, edit, list) reach files through toolfs, and
--     a test backend put there sees every call and the disk sees none
--   * mail await stashed for `inbox` outlives the connection, i.e. a restart
--
-- Fully offline. Run: boggart --eval tests/core_seams.lua
local db = require("db")
local toolfs = require("toolfs")
local tools = require("tools")
local swarm_tools = require("tools_swarm")
local store = bog.store

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, string.format("%s (got %s, want %s)", n, tostring(a), tostring(b))) end

local base = sys.tmpdir() .. "/core-seams-" .. tostring(sys.pid and sys.pid() or os.time())
  .. "-" .. tostring(math.random(1e6))
assert(sys.mkdir_p(base))

-- ---- store path ------------------------------------------------------------
do
  local saved_sp = bog.store_path
  bog.store_path = nil
  eq(store.path(), os.getenv("BOGGART_STORE") or (bog.userdir .. "/boggart.db"),
    "default store path is the data directory's")
  bog.store_path = base .. "/embedder.db"
  eq(store.path(), base .. "/embedder.db", "bog.store_path moves the store")
  eq(store.path(base .. "/explicit.db"), base .. "/explicit.db", "an explicit path wins over bog.store_path")
  bog.store_path = saved_sp
end

-- Reopen the store somewhere else: this is what a host does at boot.
local function reopen(path)
  if bog.db then bog.db:close() end
  bog.db, bog.repo, store.state = nil, nil, nil
  store.open(path)
end

local injected = base .. "/vol/nested/store.db"
reopen(injected)
eq(store.state and store.state.path, injected, "store opened at the injected path")
eq(sys.stat(injected), "file", "the database file is at the injected path")
bog.repo:kv_set("seam.where", "injected")
eq(bog.repo:kv_get("seam.where"), "injected", "the injected store takes writes")

-- ---- ldb serialize / deserialize --------------------------------------------
do
  local path = base .. "/plain.db"
  local c = assert(db.open(path))
  assert(c:exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t(v) VALUES ('a'),('b'),('c')"))
  local img = assert(c:serialize())
  ok(type(img) == "string" and #img >= 512, "serialize returns the image as a string")
  local m = assert(db.deserialize(img))
  eq(m:query("SELECT group_concat(v, '') AS s FROM t ORDER BY id")[1].s, "abc", "rows survive the round trip")
  -- The copy is private and writable; the original does not see its writes.
  ok(m:run("INSERT INTO t(v) VALUES ('d')"), "a deserialized copy takes writes")
  eq(c:query("SELECT count(*) AS n FROM t")[1].n, 3, "the original is untouched by the copy's writes")
  -- And it serializes again, so a step's result can be stored for the next.
  local m2 = assert(db.deserialize(assert(m:serialize())))
  eq(m2:query("SELECT count(*) AS n FROM t")[1].n, 4, "a second round trip carries the new row")
  ok(m2:query("SELECT geo_km(0,0,0,1) AS d")[1].d > 100, "a deserialized connection has boggart's SQL functions")
  m:close(); m2:close(); c:close()

  local empty = assert(db.open(":memory:"))
  local eimg = empty:serialize()
  ok(type(eimg) == "string", "an empty database serializes")
  local e2 = assert(db.deserialize(eimg))
  ok(e2:exec("CREATE TABLE x(a)"), "and its image loads as a usable database")
  e2:close(); empty:close()
  -- A file nobody has written to yet has no pages at all: still an image.
  local fresh = assert(db.open(base .. "/never-written.db"))
  local fimg = assert(fresh:serialize())
  local f2 = assert(db.deserialize(fimg))
  ok(f2:exec("CREATE TABLE y(a)"), "a never-written database round-trips (" .. #fimg .. " bytes)")
  f2:close(); fresh:close()

  local bad, berr = db.deserialize(string.rep("x", 4096))
  ok(bad == nil and tostring(berr):find("not a database"), "garbage is refused when loaded, not at first query")
  local short, serr = db.deserialize("SQLite")
  ok(short == nil and serr, "a truncated image is refused")
end

-- The store itself runs in WAL; its image must still load.
do
  eq(store.journal_mode, "wal", "the injected store runs in WAL")
  bog.repo:kv_set("seam.k", "seam.v")
  local img = assert(bog.db:serialize())
  local m, err = db.deserialize(img)
  ok(m, "a WAL store's image loads: " .. tostring(err))
  if m then
    eq(m:query("SELECT value FROM kv WHERE key='seam.k'")[1].value, "seam.v", "the store's rows are in the image")
    m:close()
  end
end

-- ---- toolfs seam --------------------------------------------------------------
do
  local files, calls = { ["/w/a.txt"] = "one\ntwo\n" }, {}
  local fake = {
    name = "memory",
    read = function(p) calls[#calls + 1] = "read " .. p; local d = files[p]; if d then return d end; return nil, "no such file" end,
    write = function(p, d) calls[#calls + 1] = "write " .. p; files[p] = d; return true end,
    stat = function(p)
      if files[p] then return "file", 0, #files[p] end
      for k in pairs(files) do if k:sub(1, #p + 1) == p .. "/" then return "dir", 0, 0 end end
      return nil
    end,
    listdir = function(p)
      calls[#calls + 1] = "listdir " .. p
      local out = {}
      for k in pairs(files) do
        local name = k:sub(1, #p + 1) == p .. "/" and k:sub(#p + 2)
        if name and not name:find("/") then out[#out + 1] = name end
      end
      return out
    end,
    mkdir_p = function() return true end,
  }
  local okbad = pcall(toolfs.use, { read = fake.read })
  ok(not okbad, "a backend missing functions is refused")
  ok(toolfs.is_local(), "the local disk is the default")
  local prev = toolfs.use(fake)
  ok(not toolfs.is_local(), "a backend replaces the local disk")

  local function run(name, args) return tools.registry[name].run(args) end
  local out = run("read", { path = "/w/a.txt" })
  ok(out:find("2\ttwo", 1, true), "read goes through the backend: " .. out:sub(1, 80))
  out = run("write", { path = "/w/b.txt", content = "fresh\n" })
  ok(out:find("^Wrote") and files["/w/b.txt"] == "fresh\n", "write lands in the backend")
  out = run("edit", { path = "/w/a.txt", old = "two", new = "deux" })
  ok(out:find("^Edited") and files["/w/a.txt"] == "one\ndeux\n", "edit reads and writes the backend")
  out = run("list", { path = "/w" })
  ok(out:find("a.txt", 1, true) and out:find("b.txt", 1, true), "list lists the backend")
  ok(sys.stat("/w/b.txt") ~= "file", "nothing reached the real disk")
  ok(#calls >= 5, "every file operation was seen by the backend (" .. #calls .. ")")

  toolfs.use(nil)
  ok(toolfs.is_local() and prev == toolfs.LOCAL, "use(nil) puts the local disk back")
  local real = base .. "/real.txt"
  out = run("write", { path = real, content = "disk\n" })
  eq(bog.util.read_file(real), "disk\n", "with the local backend, write reaches the disk again")
end

-- ---- persisted swarm stash ----------------------------------------------------
do
  local box = 987654321
  swarm_tools.stash_push(box, '{"kind":"msg","text":"first"}')
  swarm_tools.stash_push(box, '{"kind":"msg","text":"second"}')
  -- Restart: the connection, the module and its in-memory state all go.
  reopen(injected)
  package.loaded["tools_swarm"] = nil
  local fresh = require("tools_swarm")
  local got = fresh.stash_take(box)
  eq(#got, 2, "both stashed messages survive a reopen of the store")
  ok(got[1] and got[1]:find("first") and got[2] and got[2]:find("second"), "in the order they were stashed")
  eq(#fresh.stash_take(box), 0, "taking empties the stash")
  package.loaded["tools_swarm"] = swarm_tools
end

io.write(string.format("core_seams: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
