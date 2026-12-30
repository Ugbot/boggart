-- proc.lua -- subprocesses on the libuv loop (lua/proc.lua), and the scheduler
-- integration that stops one agent's shell command freezing the rest.
--
-- The headline test is the last one: with the old blocking sys.exec, a peer
-- actor got exactly zero resumes while another actor sat in a shell command.
local proc = require("proc")
local uv_hrtime = require("uv").hrtime

-- The bash tool runs commands through the platform shell, so these tests have
-- to speak whichever one they are on. That fact comes from sys.caps(), like
-- everywhere else in the harness -- no test sniffs package.config either.
-- Cases with no equivalent at all are skipped on the capability that is
-- missing (signals, process groups), not on the name of the OS.
local caps = sys.caps()
local CMD = caps.shell_kind == "cmd"

-- cmd.exe has no sleep. `ping -n N 127.0.0.1` waits N-1 seconds and, unlike
-- `timeout`, works with redirected stdin (which is how ctest runs us).
local function SLEEP(sec)
  if CMD then return ("ping -n %d 127.0.0.1 >NUL"):format(math.floor(sec) + 2) end
  return ("sleep %s"):format(sec)
end
local function SEQ(n, prefix)
  if CMD then return ("for /L %%i in (1,1,%d) do @echo %s%%i"):format(n, prefix) end
  return ("for i in $(seq 1 %d); do echo %s$i; done"):format(n, prefix)
end
local SEP = CMD and " & " or "; "   -- statement separator

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
  return cond
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_proc"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

-- ---- basics ----
local r = proc.run("echo hello", 10)
eq(r.code, 0, "exit code 0")
ok(r.out:find("hello", 1, true) ~= nil, "stdout captured")
ok(not r.timed_out, "not marked timed out")
ok(not r.truncated, "not marked truncated")

eq(proc.run("exit 3", 10).code, 3, "non-zero exit code propagates")

-- stderr folds into the same buffer, as sys.exec did
local e = proc.run("echo to-stderr 1>&2", 10)
ok(e.out:find("to-stderr", 1, true) ~= nil, "stderr is captured too")
eq(e.code, 0, "stderr does not imply failure")

-- interleaved streams both arrive
local both = proc.run("echo one" .. SEP .. "echo two 1>&2" .. SEP .. "echo three", 10)
for _, want in ipairs({ "one", "two", "three" }) do
  ok(both.out:find(want, 1, true) ~= nil, "interleaved output contains " .. want)
end

-- ---- larger output arrives intact (multiple read callbacks) ----
local big = proc.run(SEQ(2000, "line-"), 60)
eq(big.code, 0, "big output command succeeded")
local n = select(2, big.out:gsub("\n", ""))
eq(n, 2000, "all 2000 lines captured across read callbacks")
ok(big.out:find("line-2000", 1, true) ~= nil, "last line present")

-- ---- a signal death reports 128 + signum, matching the old contract ----
-- POSIX only: Windows has no signals, and TerminateProcess yields an ordinary
-- exit code rather than a signal number.
if caps.signals then
  local killed = proc.run("kill -TERM $$", 10)
  ok(killed.code >= 128, "signal death reported as 128+signum (" .. tostring(killed.code) .. ")")
end

-- ---- timeout kills the child and says so ----
local t0 = uv_hrtime()
local slow = proc.run(SLEEP(10), 1)
local took = (uv_hrtime() - t0) / 1e9
ok(slow.timed_out, "timeout flagged")
ok(took < 6, string.format("timeout actually fired early (took %.1fs)", took))

-- a timeout must take the whole process tree, not just the direct child:
-- the shell's own child (`sleep`) has to die too, or we leak processes.
-- POSIX only, and deliberately so: lua/proc.lua spawns detached to get a
-- process group and signals the negated pid. Windows has no process groups,
-- luv's process_kill ends only the named process, and doing better needs a Job
-- Object that libuv does not expose. Documented there; asserted here.
if caps.process_groups then
  local marker = bog.userdir .. "/orphan_marker"
  -- the orphan's 5 s leaves room for a loaded machine to be slow killing it
  proc.run(string.format("(sleep 5; echo alive > %q) & sleep 10", marker), 1)
  sys.exec("sleep 6", 10) -- outlive the orphan's write, if it survived
  eq(sys.stat(marker), nil, "timeout killed the grandchild too (no orphan)")
end

-- ---- a failed spawn is reported, not raised ----
local bad = proc.run("this-command-definitely-does-not-exist-xyz", 10)
ok(bad.code ~= 0, "unknown command yields non-zero exit")

-- ---- handle-level API ----
-- 2 s, not a fraction: a loaded machine can deschedule this process past a
-- short child's whole life before the first poll (BTEST-33)
local h = proc.start(CMD and "ping -n 3 127.0.0.1 >NUL & echo late" or "sleep 2; echo late", 10)
local polls, deadline = 0, os.time() + 15
-- Bound by wall clock, not by iteration count: poll() never blocks, so a
-- fixed iteration cap can easily expire before a 0.3s child has finished.
while h:poll() == "running" and os.time() < deadline do polls = polls + 1 end
ok(polls > 0, "poll() reported running before completion")
eq(h:poll(), "done", "poll() eventually reports done")
local hr = h:result()
eq(hr.code, 0, "handle result exit code")
ok(hr.out:find("late", 1, true) ~= nil, "handle result output")

-- ---- the point of the exercise: no scheduler stall -------------------------
-- One actor sits in a shell command; a peer actor is counted only while that
-- command is in flight. Under the old blocking sys.exec this is exactly 0.
do
  local sched = require("sched")
  local function trial(runner)
    local ticks, inflight = 0, false
    sched.actors, sched.by_id = {}, {}
    sched.add(1, coroutine.create(function() inflight = true; runner(); inflight = false end))
    sched.add(2, coroutine.create(function()
      local t0 = os.time()
      while os.time() - t0 < 3 do
        if inflight then ticks = ticks + 1 end
        coroutine.yield()
      end
    end))
    sched.run()
    return ticks
  end

  -- Both paths are asserted, because sys.exec is no longer a separate
  -- implementation: boot.lua installs it as proc.run, so the old
  -- fork/execl/poll/waitpid version in C is gone entirely. Historically the
  -- sys.exec figure here was exactly 0 -- an agent in a shell command starved
  -- every other actor for the command's whole duration. If either number ever
  -- returns to ~0, the stall is back.
  local via_proc = trial(function() proc.run(SLEEP(1), 30) end)
  local via_exec = trial(function() sys.exec(SLEEP(1), 30) end)
  -- An idle machine gives ~20000 resumes in the second; a loaded one far
  -- fewer, so the bar is set well clear of the stall (0), not near the norm.
  ok(via_proc > 100, "proc.run keeps peers running (" .. via_proc .. " resumes)")
  ok(via_exec > 100, "sys.exec keeps peers running too (" .. via_exec .. " resumes)")
end

-- ---- output written before an exit is never lost ----------------------------
-- One SIGCHLD reaps every dead child. `first` has exited, with its output and
-- its signal waiting for the same loop turn; while the turn is held in its
-- output callback, `second` writes and exits. The signal then reports both,
-- before the loop has looked at second's pipe. A git query that came back
-- empty this way read as "detached HEAD".
if not CMD then
  local sleep_ms = require("uv").sleep
  local first = proc.start({ cmd = "echo first", on_chunk = function() sleep_ms(700) end })
  local second = proc.start({ cmd = "sleep 0.5; echo second" })
  sleep_ms(250)
  local t0 = uv_hrtime()
  while (first:poll() == "running" or second:poll() == "running") and uv_hrtime() - t0 < 20e9 do sleep_ms(5) end
  local r = second:result()
  ok(first:result().out == "first\n", "the first child's output arrives")
  ok(r.code == 0 and r.out == "second\n",
    ("a child reaped on another's signal keeps its output (code %s, %q)"):format(tostring(r.code), r.out))
  first:_cleanup(); second:_cleanup()
  -- and the exit still does not wait for a descendant holding the pipe
  t0 = uv_hrtime()
  r = proc.run({ cmd = "sleep 5 & echo parent" })
  ok(r.out == "parent\n" and uv_hrtime() - t0 < 4e9, "a backgrounded descendant does not hold up the result")
end

-- ---- a wait inside a loop callback says so instead of spinning (BBONE-210) -----
do
  local uv = require("uv")
  local done, called, why
  local t = uv.new_timer()
  t:start(1, 0, function()
    done, why = pcall(proc.run, { cmd = "echo nested" })
    called = true
  end)
  local t0 = uv_hrtime()
  while not called and uv_hrtime() - t0 < 20e9 do uv.run("once") end
  t:close()
  ok(called and done == false and tostring(why):find("cannot wait inside an event-loop callback", 1, true),
    "proc.run in a callback raises: " .. tostring(why))
  ok(proc.run({ cmd = "echo after" }).out:find("after", 1, true), "and the loop still works afterwards")
end

-- ---- a signal that ends boggart ends the command it is running (BSWARM-110) -----
-- Each command has a process group of its own, so nothing else reaches it. In a
-- full-screen program the signal goes through the terminal code's own handler;
-- a command that ignores TERM is killed.
if caps.process_groups then
  local uv, util = require("uv"), require("util")
  local bin = os.getenv("BOGGART_BIN") or uv.exepath()
  local script, pidfile = bog.userdir .. "/run-and-wait.lua", bog.userdir .. "/pids"
  local body = string.format([[
local pidfile = %q
require("proc").run({ cmd = "trap '' TERM; sleep 300 & echo $$ $! > " .. pidfile .. ".t; mv " .. pidfile .. ".t " .. pidfile .. "; wait; wait" })
]], pidfile)
  local function gone(pid)
    local till = uv.hrtime() + 10e9
    -- keep reading: a program does not finish exiting while its terminal is full
    while uv.kill(pid, 0) == 0 and uv.hrtime() < till do uv.run("nowait"); uv.sleep(50) end
    return uv.kill(pid, 0) ~= 0
  end
  for _, c in ipairs({ { "plain", "sigterm" }, { "plain", "sighup" }, { "full", "sighup" }, { "full", "sigterm" } }) do
    local what = c[2] .. (c[1] == "full" and " in a full-screen program" or "")
    os.remove(pidfile)
    assert(util.write_file(script, (c[1] == "full" and "assert(tc.init())\n" or "") .. body))
    local t = assert(require("terminal").open({ cmd = bin, args = { "--eval", script }, cols = 80, rows = 24 }))
    local sh_pid, kid
    local till = uv.hrtime() + 60e9
    while not kid and uv.hrtime() < till do
      uv.run("nowait"); uv.sleep(20)
      sh_pid, kid = (util.read_file(pidfile) or ""):match("^(%d+) (%d+)\n")
    end
    if ok(kid, what .. ": the command started") then
      uv.kill(t:process_state().pid, c[2])
      ok(gone(tonumber(sh_pid)) and gone(tonumber(kid)), what .. ": the command and its child are gone")
      pcall(uv.kill, tonumber(sh_pid), "sigkill"); pcall(uv.kill, tonumber(kid), "sigkill")
    end
    pcall(t.close, t)
  end
end

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
