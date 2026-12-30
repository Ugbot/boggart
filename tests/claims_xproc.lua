-- claims_xproc.lua -- file claims are shared between boggart processes through
-- the local store (BSWARM-53). A child process A claims a file; this process
-- (B) is refused, told A holds it; a live A's lease keeps it within the lease
-- and frees it past it; once A is killed, B's claim goes through.
-- Run: BOGGART_TEST_BIN=build/boggart build/boggart --eval tests/claims_xproc.lua
if package.config:sub(1, 1) == "\\" then
  io.write("claims_xproc: skipped (POSIX shell needed to background a child)\n")
  os.exit(77)
end
bog.store.open()
local C = require("claims")
local TS = require("threadstore")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local bin = os.getenv("BOGGART_TEST_BIN") or "./boggart"
local dir = sys.tmpdir() .. "/claims-xproc-" .. sys.pid()
assert(sys.mkdir_p(dir))

local function sh(cmd) return os.execute(cmd) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- The two-agent trace (BSWARM-4's evidence): one line per step, so a run's
-- output shows who held the file, who was refused, and the recovery.
local uv = require("uv")
local t0 = uv.hrtime()
local function trace(fmt, ...)
  local ms = (uv.hrtime() - t0) // 1000000
  io.write(string.format("trace +%5dms  ", ms), string.format(fmt, ...), "\n")
end

-- A child that opens the same store, claims `path` as `agent`, says so, then
-- waits to be killed. Its pid comes back through the ready file. It waits in
-- short sleeps, and gives up once the test directory is gone or after two
-- minutes, so neither it nor a sleep it started outlives the test.
local function spawn(agent, path)
  local tag = agent .. "-" .. tostring(math.random(1e9))
  local script, ready = dir .. "/" .. tag .. ".lua", dir .. "/" .. tag .. ".ready"
  local f = assert(io.open(script, "w"))
  f:write(string.format([[
bog.store.open()
local C = require("claims")
assert(C.claim(%q, "write", %q))
local f = assert(io.open(%q, "w")); f:write(tostring(sys.pid())); f:close()
for _ = 1, 1200 do
  local alive = io.open(%q, "r")
  if not alive then break end
  alive:close()
  os.execute("sleep 0.1")
end
]], path, agent, ready, ready))
  f:close()
  sh(q(bin) .. " --eval " .. q(script) .. " >" .. q(dir .. "/" .. tag .. ".log") .. " 2>&1 &")
  for _ = 1, 200 do
    local r = io.open(ready, "r")
    if r then
      local pid = tonumber(r:read("a")); r:close()
      if pid then return pid end
    end
    sh("sleep 0.05")
  end
  error("child " .. agent .. " never claimed " .. path)
end

local function kill(pid)
  sh("kill -9 " .. pid .. " 2>/dev/null")
  for _ = 1, 200 do
    if not TS.pid_alive(pid) then return true end
    sh("sleep 0.05")
  end
  return false
end

local real_now = C.now

-- ---- a claim in A is seen by B, naming A -----------------------------------
local a = spawn("A", "xproc/a.txt")
trace("agent A (pid %d) claims xproc/a.txt for write", a)
local got, held = C.claim("xproc/a.txt", "write", "B")
trace("agent B (pid %d) claims xproc/a.txt: %s", sys.pid(), got and "granted" or ("refused, " .. tostring(held)))
ok(got == nil and held and held:find("write by A", 1, true), "B is refused, told A holds a.txt: " .. tostring(held))
ok(held and held:find("pid " .. a, 1, true), "...and which process A is")
got, held = C.claim("./xproc/a.txt", "read", "B")
ok(got == nil and held and held:find("write by A", 1, true), "B cannot read it either")
-- the same agent name in another process is another holder
got = C.claim("xproc/a.txt", "write", "A")
ok(got == nil, "an agent named A in this process is not the A in the child")
local h = C.holder("xproc/a.txt")
ok(h and h.writer == "A" and h.holders[1].pid == a, "holder reports the child's claim")
local listed = false
for _, r in ipairs(C.list()) do if r.path == "xproc/a.txt" and r.writer == "A" then listed = true end end
ok(listed, "list shows the other process's claim")

-- ---- within the lease a live owner keeps it ----------------------------------
C.now = function() return real_now() + C.LEASE_S // 2 end
ok(C.claim("xproc/a.txt", "write", "B") == nil, "half a lease later A still holds it")
C.now = real_now

-- ---- once A is killed, B's claim succeeds -------------------------------------
ok(kill(a), "child A is gone")
trace("agent A stops (kill -9 pid %d, no release)", a)
got, held = C.claim("xproc/a.txt", "write", "B")
trace("agent B claims xproc/a.txt: %s", got and "granted (A's dead claim freed)" or ("refused, " .. tostring(held)))
ok(got == true, "after A dies B's claim succeeds: " .. tostring(held))
C.release("xproc/a.txt", "B")

-- ---- a live owner whose lease ran out frees its file -------------------------
local c2 = spawn("C", "xproc/b.txt")
trace("agent C (pid %d) claims xproc/b.txt for write, then goes quiet", c2)
ok(C.claim("xproc/b.txt", "write", "B") == nil, "C holds b.txt")
trace("agent B claims xproc/b.txt: refused while C's lease runs")
C.now = function() return real_now() + C.LEASE_S + 5 end
got, held = C.claim("xproc/b.txt", "write", "B")
trace("with the clock stepped %ds on (lease %ds, never renewed) agent B claims xproc/b.txt: %s", C.LEASE_S + 5, C.LEASE_S,
  got and "granted" or ("refused, " .. tostring(held)))
ok(got == true, "past C's lease (never renewed) B takes b.txt: " .. tostring(held))
C.now = real_now
C.release("xproc/b.txt", "B")
kill(c2)

-- ---- this process's own claims renew on use -----------------------------------
ok(C.claim("xproc/mine.txt", "write", "B") == true, "B claims mine.txt")
local row = bog.db:query("SELECT lease_until FROM file_claims WHERE path='xproc/mine.txt'")[1]
C.now = function() return real_now() + 30 end
C.touch()
local row2 = bog.db:query("SELECT lease_until FROM file_claims WHERE path='xproc/mine.txt'")[1]
ok(row and row2 and row2.lease_until >= row.lease_until + 25, "touch renews this process's leases")
C.now = real_now
C.release_all("B")

-- ---- whose machine an owner is on: threadstore.same_machine, as for threads --------------
do
  local real = { pid = sys.pid, id = sys.machine_id, host = uv.os_gethostname, mid = TS.machine_id, space = TS.pid_space }
  local function as(pid, host, mid, space)
    sys.pid, uv.os_gethostname = pid and function() return pid end or real.pid, function() return host end
    sys.machine_id = function() return mid end
    TS.machine_id, TS.pid_space = sys.machine_id, function() return space end
    package.loaded.claims = nil          -- the owner is worked out once a process
    return require("claims")
  end
  local HERE = { "this-host", "mid:shared", "boot-1 pid:[1]" }
  local LIVE, DEAD = 1, a                -- pid 1 always runs; A was killed above
  -- a claim made by a process there, then what one here makes of it
  local function claim_from(path, pid, host, mid, space)
    assert(as(pid, host, mid, space).claim(path, "write", "X"))
    return as(nil, table.unpack(HERE, 1, 3)).claim(path, "write", "B")
  end
  local free, why = claim_from("xproc/renamed.txt", DEAD, "old-name", HERE[2], HERE[3])
  ok(free == true, "a dead owner from before this machine was renamed frees its file (" .. tostring(why) .. ")")
  free, why = claim_from("xproc/held.txt", LIVE, "old-name", HERE[2], HERE[3])
  ok(free == nil and why:find("pid 1)", 1, true), "a live one keeps it, and is not called remote (" .. tostring(why) .. ")")
  free, why = claim_from("xproc/container.txt", DEAD, "c0ffee", HERE[2], "boot-1 pid:[2]")
  ok(free == nil, "a container that shares the machine id is not judged by our pids")
  ok(free == nil and why:find("on c0ffee", 1, true), "and is named by its host (" .. tostring(why) .. ")")
  free = claim_from("xproc/samepid.txt", real.pid(), "c0ffee", HERE[2], "boot-1 pid:[2]")
  ok(free == nil, "nor taken for ours when its pid is the same number")
  free = claim_from("xproc/twin.txt", DEAD, HERE[1], "mid:twin", nil)
  ok(free == nil, "nor is another machine of the same name")
  -- a row an older version wrote: the machine id where the host goes
  local C2 = as(nil, table.unpack(HERE, 1, 3))
  for path, pid in pairs({ ["xproc/old-dead.txt"] = DEAD, ["xproc/old-live.txt"] = LIVE }) do
    bog.db:run("INSERT INTO file_claims(path,holder,mode,owner_pid,owner_host,owner_started,lease_until,created) "
      .. "VALUES(?,'X','write',?,?,'',?,?)", { path, pid, HERE[2], os.time() + 60, os.time() })
  end
  ok(C2.claim("xproc/old-dead.txt", "write", "B") == true, "an older version's claim is freed when its owner is dead")
  ok(C2.claim("xproc/old-live.txt", "write", "B") == nil, "and kept while it runs")
  bog.db:run("DELETE FROM file_claims WHERE path LIKE 'xproc/%'")
  sys.pid, sys.machine_id, uv.os_gethostname = real.pid, real.id, real.host
  TS.machine_id, TS.pid_space = real.mid, real.space
  package.loaded.claims = C
end

-- ---- a store from before the machine was kept -----------------------------------------
do
  local old = assert(db.open(":memory:"))
  assert(old:exec("CREATE TABLE file_claims (path TEXT NOT NULL, holder TEXT NOT NULL, mode TEXT NOT NULL, "
    .. "ticket TEXT NOT NULL DEFAULT '', owner_pid INTEGER NOT NULL DEFAULT 0, owner_host TEXT NOT NULL DEFAULT '', "
    .. "owner_started TEXT, lease_until INTEGER NOT NULL, created INTEGER, "
    .. "PRIMARY KEY (path, holder, owner_host, owner_pid))"))
  local kept = bog.db
  bog.db = old
  local okc, why = pcall(C.claim, "old.txt", "write", "B")
  ok(okc and C.holder("old.txt") ~= nil, "an older store takes a claim (" .. tostring(why) .. ")")
  bog.db = kept
  C.list()
end

sys.rmtree(dir)
io.write(string.format("claims_xproc: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
