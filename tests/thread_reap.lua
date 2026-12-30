-- thread_reap (BSWARM-39, BSTUD-87): a session left 'running' by a process
-- that died is reaped as 'interrupted', and nothing else is.
--
-- A turn's checkpoint marks its session 'running'; only the same process
-- clearing it at the turn's end ever un-marked it, so a kill -9 or a crash
-- left the row 'running' for good and store.thread_list() showed it live.
--   #6120 a row owned by an exited child -> interrupted; a live owner stays
--         running; another host's row and a 'waiting' row are untouched
--   #6121 thread_list() hides it; thread_list(true) shows 'interrupted'
--   #6122 a child kill -9'd mid-turn, then `boggart serve` prints
--         "1 interrupted thread" and the row is interrupted
-- Also store.session_owner, the check the Studio resume picker makes before
-- it opens a second driver on a session (BSTUD-87).
--
-- The cross-process parts need BOGGART_TEST_BIN and a POSIX shell, and say so
-- when they skip.
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/thread_reap.lua
local uv = require("uv")
local TS = require("threadstore")

local home = os.tmpname() .. "_boggart_thread_reap"
bog.userdir = home
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local cross = bin and bin ~= "" and posix

local me = uv.os_getpid()
local host = TS.hostname()

local function status_of(id)
  local r = bog.db:query("SELECT status, interrupted_at FROM sessions WHERE id=?", { id })[1]
  return r and r.status, r and r.interrupted_at
end
local function listed(id, all)
  for _, r in ipairs(bog.store.thread_list(all)) do if r.id == id then return r end end
end
-- a session row with an explicit owner, written straight to the table
local function row(status, pid, h, started)
  local id = bog.store.thread_create({ title = "fixture", status = "idle" })
  -- nil cannot ride in a parameter list (it ends the sequence): -1 and ''
  -- stand for NULL
  bog.db:run("UPDATE sessions SET status=?, owner_pid=NULLIF(?,-1), owner_host=NULLIF(?,''), "
    .. "owner_started=NULLIF(?,'') WHERE id=?", { status, pid or -1, h or "", started or "", id })
  return id
end
-- spawn a process, return its handle and pid
local function spawn(cmd, args)
  local exited = false
  local h, pid = uv.spawn(cmd, { args = args }, function() exited = true end)
  return h, pid, function() return exited end
end
local function drive(until_fn, ms)
  uv.update_time()
  local t0 = uv.now()
  while not until_fn() and uv.now() - t0 < ms do uv.run("once"); uv.update_time() end
end

-- ---- writing 'running' records the owner -----------------------------------------------
do
  local id = bog.store.thread_create({ title = "mine" })
  local r = bog.db:query("SELECT owner_pid, owner_host FROM sessions WHERE id=?", { id })[1]
  eq(r.owner_pid, me, "thread_create running records this pid")
  eq(r.owner_host, host, "and this host")
  bog.store.thread_set_status(id, "done")
  bog.db:run("UPDATE sessions SET owner_pid=NULL WHERE id=?", { id })
  bog.store.thread_save(id, { status = "running" })
  r = bog.db:query("SELECT owner_pid FROM sessions WHERE id=?", { id })[1]
  eq(r.owner_pid, me, "thread_save running re-claims the row for this pid")
end

-- ---- #6120 / #6121 --------------------------------------------------------------------
-- an exited child: a real process that ran and is gone
local dead_h, dead_pid, dead_exited = spawn("true", {})
drive(dead_exited, 5000)
ck(dead_exited(), "the short-lived child exited")
-- a live owner that is not this process
local live_h, live_pid = spawn("sleep", { "60" })
ck(live_pid ~= nil, "a sleeper started")
drive(function() return TS.pid_alive(live_pid) end, 2000)

local dead      = row("running", dead_pid, host, nil)
local live      = row("running", live_pid, host, TS.pid_started(live_pid))
local mine      = row("running", me, host, TS.pid_started(me))
local other     = row("running", dead_pid, "some-other-host", nil)
local waiting   = row("waiting", dead_pid, host, nil)
local unowned   = row("running", nil, nil, nil)
-- a live pid whose start token does not match: the owner died and the pid
-- was handed to another process since
local reused    = TS.pid_started(live_pid) and row("running", live_pid, host, "not-the-same-process") or nil

ck(listed(dead, false), "before the reap the dead owner's row is listed as live")
local n, ids = bog.store.reap_orphans()
eq(n, reused and 2 or 1, "the reap counts the orphans")
eq(status_of(dead), "interrupted", "#6120 a row owned by an exited child -> interrupted")
local _, at = status_of(dead)
ck(type(at) == "number" and at > 0, "interrupted_at is set")
eq(status_of(live), "running", "#6120 a live owner's row stays running")
eq(status_of(mine), "running", "this process's own row stays running")
eq(status_of(other), "running", "#6120 another host's row is untouched")
eq(status_of(waiting), "waiting", "#6120 a 'waiting' row is untouched")
eq(status_of(unowned), "running", "a row with no recorded owner is left (nothing proves it dead)")
if reused then eq(status_of(reused), "interrupted", "a reused pid does not keep a dead owner's row running") end
ck(ids[1] == dead or ids[2] == dead, "the reaped ids name the row")
ck(not listed(dead, false), "#6121 thread_list() hides the interrupted row")
local all = listed(dead, true)
eq(all and all.status, "interrupted", "#6121 thread_list(true) shows it as interrupted")
eq((bog.store.reap_orphans()), 0, "a second reap finds nothing")

-- ---- session_owner: the resume picker's check (BSTUD-87) --------------------------------
do
  local o = bog.store.session_owner(live)
  eq(o and o.pid, live_pid, "a session running under a live owner is in use")
  eq(bog.store.session_owner(dead), nil, "an interrupted session is free")
  eq(bog.store.session_owner(mine), nil, "this process's own session is not in use by another")
  -- a thread record on a free session whose lease a live process holds (a
  -- serve has it bound)
  local sid = row("done", nil, nil, nil)
  local t = assert(TS.create({ title = "leased", session_id = sid }))
  eq(bog.store.session_owner(sid), nil, "an unleased thread's session is free")
  ck(TS.lease(t.id, live_pid, 60), "the sleeper takes the thread's lease")
  local o2 = bog.store.session_owner(sid)
  eq(o2 and o2.thread, t.id, "a live lease on the session's thread makes it in use")
  ck(o2 and o2.why:find(t.id, 1, true), "and says which thread holds it")
  TS.release(t.id, live_pid)
  ck(TS.lease(t.id, me, 60), "this process takes the lease")
  eq(bog.store.session_owner(sid), nil, "this process's own lease does not count")
  TS.release(t.id, me)
end

-- ---- whose machine an owner is on: threadstore.same_machine, as for threads --------------
do
  local real_mid, real_space = TS.machine_id, TS.pid_space
  TS.machine_id = function() return "mid:shared" end
  TS.pid_space = function() return "boot-1 pid:[1]" end
  local made = {}
  local function at(pid, h, mid, space)
    local id = row("running", pid, h, nil)
    -- a store from before the machine was kept has no such columns
    pcall(bog.db.run, bog.db, "UPDATE sessions SET owner_mid=NULLIF(?,''), owner_space=NULLIF(?,'') WHERE id=?",
      { mid or "", space or "", id })
    made[#made + 1] = id
    return id
  end
  local renamed = at(dead_pid, "old-name", "mid:shared", "boot-1 pid:[1]")
  local held    = at(live_pid, "old-name", "mid:shared", "boot-1 pid:[1]")
  local inbox   = at(dead_pid, "c0ffee", "mid:shared", "boot-1 pid:[2]")
  local twin    = at(dead_pid, host, "mid:twin", nil)
  local older   = at(dead_pid, host, nil, nil)
  local o = bog.store.session_owner(held)
  eq(o and o.pid, live_pid, "a live owner from before this machine was renamed still holds its session")
  bog.store.reap_orphans()
  eq(status_of(renamed), "interrupted", "a dead owner from before a rename is reaped")
  eq(status_of(held), "running", "a live one is not")
  eq(status_of(inbox), "running", "a container that shares the machine id is not judged by our pids")
  eq(status_of(twin), "running", "nor is another machine of the same name")
  eq(status_of(older), "interrupted", "a row from before the machine was kept is judged by its host name")
  for _, id in ipairs(made) do bog.store.thread_set_status(id, "done") end
  TS.machine_id, TS.pid_space = real_mid, real_space

  local mark = bog.store.thread_create({ title = "marked" })
  local function machine_of(id)
    local r = bog.db:query("SELECT * FROM sessions WHERE id=?", { id })[1]
    return tostring(r.owner_mid) .. " " .. tostring(r.owner_space)
  end
  local want = tostring(TS.machine_id()) .. " " .. tostring(TS.pid_space())
  eq(machine_of(mark), want, "thread_create records the machine")
  pcall(bog.db.run, bog.db, "UPDATE sessions SET owner_mid='other', owner_space='other' WHERE id=?", { mark })
  bog.store.thread_save(mark, { status = "running" })
  eq(machine_of(mark), want, "thread_save running records it again")
  bog.store.thread_set_status(mark, "done")
  -- a statement that takes a row over and leaves the last owner's machine on
  -- it would have a live owner judged by this machine's pids
  local f = assert(io.open("lua/store.lua", "r")); local src = f:read("a"); f:close()
  local n, without = 0, 0
  for pos in src:gmatch("()owner_host=NULLIF") do
    n = n + 1
    if not src:sub(pos, pos + 400):find("owner_mid=NULLIF", 1, true) then without = without + 1 end
  end
  ck(n > 0 and without == 0, "every statement of the store that writes a session's owner writes its machine too")
end
if live_h then pcall(uv.process_kill, live_h, "sigkill") end

-- ---- reaped at store open, across processes ----------------------------------------------
if not cross then
  io.write("thread_reap: cross-process part skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
else
  local script = home .. "/die.lua"
  local f = assert(io.open(script, "w"))
  -- a turn checkpoints (status running), then the process is killed outright
  f:write([[
local id = bog.store.thread_create({ title = "killed mid-turn" })
bog.store.thread_save(id, { messages = { { role = "user", content = "hi" } }, status = "running" })
io.write("SID", id, "\n"); io.flush()
os.execute("kill -KILL " .. require("uv").os_getpid())
]])
  f:close()
  local p = io.popen(string.format("BOGGART_HOME=%s %s --eval %s 2>&1", q(home), q(bin), q(script)))
  local out = p:read("a"); p:close()
  local sid = math.tointeger(tonumber(out:match("SID(%d+)")))
  ck(sid ~= nil, "the child made a session [" .. out:sub(1, 200) .. "]")
  if sid then
    eq(status_of(sid), "running", "the killed child left its session running")
    -- #6122: the serve's start says so
    local log = home .. "/serve.log"
    local pidf = home .. "/serve.pid"
    os.execute(string.format("(BOGGART_HOME=%s %s serve --port 0 --model claude-test-local >%s 2>&1 </dev/null & echo $! >%s)",
      q(home), q(bin), q(log), q(pidf)))
    local text = ""
    for _ = 1, 150 do
      local lf = io.open(log, "r")
      text = lf and lf:read("a") or ""
      if lf then lf:close() end
      if text:find("serving on", 1, true) and text:find("routes:", 1, true) then break end
      os.execute("sleep 0.1")
    end
    os.execute("sleep 0.3")
    local lf = io.open(log, "r"); text = lf and lf:read("a") or text; if lf then lf:close() end
    local pf = io.open(pidf, "r"); local spid = pf and pf:read("l"); if pf then pf:close() end
    if spid then os.execute("kill -TERM " .. spid .. " 2>/dev/null; sleep 0.5; kill -KILL " .. spid .. " 2>/dev/null") end
    ck(text:find("1 interrupted thread\n", 1, true), "#6122 the serve prints '1 interrupted thread' ["
      .. text:gsub("\n", " | "):sub(1, 400) .. "]")
    eq(status_of(sid), "interrupted", "#6122 and the store holds the row as interrupted")
  end
end

if fails > 0 then io.write(string.format("FAIL thread_reap: %d check(s) failed\n", fails)); os.exit(1) end
io.write("ok  thread_reap\n")
os.exit(0)
