-- tests/testrun_exec.lua -- hermetic suite execution (BTEST-5).
--
-- testrun.run(plan, opts) runs a plan's builds, then its suites, each in its own
-- run dir with an environment built from scratch. These cases pin:
--   * a suite sees HOME/TMPDIR/XDG_* inside its run dir, TZ=UTC, LANG=C.UTF-8,
--     the Bazel test variables, BOGGART_RUN_MARKER and nothing secret;
--   * a timeout is never a pass: TERM to the process group, then KILL after the
--     grace, and afterwards the group is gone (kill(-pgid, 0) fails);
--   * output is spooled to a capped file: 50 MB of stdout does not grow the Lua
--     heap, and the log ends with a truncation marker;
--   * a disk floor above the free space reports infra before anything runs;
--   * two suites holding the same named lock never overlap under -j2;
--   * builds run before the suites that need them; a failed build stops them;
--   * stdin is /dev/null; exit 77 is skip; size classes are 60/300/900/3600 s.
-- The slow criteria (a real 60 s small-suite timeout, a 125 s large suite) are
-- in tests/testrun_exec_slow.lua. POSIX only (sh, sleep, head): Windows skips.
-- Run: boggart --eval tests/testrun_exec.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_exec: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local uv = require("uv")
local testrun = require("testrun")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local base = sys.tmpdir() .. "/bog_trexec_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base))
local runs = base .. "/runs"
local proj = base .. "/proj"
assert(sys.mkdir_p(proj))

-- Credentials and a stray BOGGART_* name in the parent, as a developer's shell has.
assert(uv.os_setenv("FAKE_API_KEY", "fake-secret-value-1"))
assert(uv.os_setenv("BOGGART_EXEC_LEAK", "fake-boggart-value"))

local function plan_of(src, opts)
  local m, err = testrun.load_source(src, { root = proj })
  assert(m, "manifest: " .. tostring(err))
  local p, perr = testrun.plan(m, opts)
  assert(p, "plan: " .. tostring(perr))
  return p
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function by_name(res, name)
  for _, s in ipairs(res.suites or {}) do if s.name == name then return s end end
  for _, b in ipairs(res.builds or {}) do if b.name == name then return b end end
end

local function group_gone(pgid, within_s)
  local deadline = uv.hrtime() + (within_s or 3) * 1e9
  repeat
    local alive = sys.kill_tree(pgid, 0)
    if not alive then return true end
    uv.sleep(50)
  until uv.hrtime() > deadline
  return false
end

-- ---- size classes -------------------------------------------------------------------
ok(testrun.SIZES.small == 60 and testrun.SIZES.medium == 300 and testrun.SIZES.large == 900
   and testrun.SIZES.enormous == 3600, "size classes are 60/300/900/3600 s")
ok(testrun.timeout_for({ size = "small" }, 1) == 60, "a small suite gets 60 s")
ok(testrun.timeout_for({}, 1) == 300, "no size means medium (300 s)")
ok(testrun.timeout_for({ size = "large" }, 3) == 2700, "the multiplier scales the class")
ok(testrun.timeout_for({ size = "small", timeout_s = 7 }, 2) == 14, "timeout_s overrides the class, still scaled")

-- ---- criterion 1: env from scratch, private dirs -------------------------------------
do
  local p = plan_of([[
project "envp" { env_allow = { "FAKE_API_KEY" } }
suite "probe" {
  adapter = "exit", size = "small",
  cmd = "echo HOME=$HOME; echo TMPDIR=$TMPDIR; echo TEST_TMPDIR=$TEST_TMPDIR; echo TZ=$TZ; echo LANG=$LANG;"
     .. " echo XDG=$XDG_CONFIG_HOME; echo REPORT=$TEST_REPORT; echo XML=$XML_OUTPUT_FILE;"
     .. " echo SEED=$TEST_RANDOM_SEED; echo SDE=$SOURCE_DATE_EPOCH; echo PEF=$TEST_PREMATURE_EXIT_FILE;"
     .. " echo GCN=$GIT_CONFIG_NOSYSTEM; echo MARK=$BOGGART_RUN_MARKER; echo PWD=$(pwd);"
     .. " [ -n \"$FAKE_API_KEY\" ] && echo KEY=set || echo KEY=unset;"
     .. " [ -n \"$BOGGART_EXEC_LEAK\" ] && echo LEAK=set || echo LEAK=unset; echo OUT=$MY_OUT",
  env = { MY_OUT = "${run.out}" },
}
]], { host = { os = "linux" } })
  local res = testrun.run(p, { base = runs, run_id = "envrun", seed = 4242, cell = "c1" })
  ok(res.status == "ok", "the run completes: " .. tostring(res.status) .. " " .. tostring(res.reason))
  local s = by_name(res, "probe")
  ok(s and s.status == "pass", "the probe suite passes: " .. tostring(s and s.status))
  local dir = runs .. "/envrun/c1/probe"
  ok(s and s.dir == dir, "the suite dir is <base>/<run_id>/<cell>/<suite>: " .. tostring(s and s.dir))
  local log = s and read(s.log) or ""
  local function val(k) return log:match("\n" .. k .. "=([^\n]*)") or log:match("^" .. k .. "=([^\n]*)") end
  ok(val("HOME") == dir .. "/home", "HOME is the suite's home: " .. tostring(val("HOME")))
  ok(val("TMPDIR") == dir .. "/tmp", "TMPDIR is the suite's tmp: " .. tostring(val("TMPDIR")))
  ok(val("TEST_TMPDIR") == dir .. "/tmp", "TEST_TMPDIR is the suite's tmp")
  ok(val("TZ") == "UTC", "TZ is UTC: " .. tostring(val("TZ")))
  ok(val("LANG") == require("testrun.env").lang(sys.caps()), "LANG is a UTF-8 locale this system has")
  ok(val("XDG") == dir .. "/xdg/config", "XDG_CONFIG_HOME is private")
  ok(val("REPORT") == dir .. "/report/junit.xml" and val("XML") == val("REPORT"),
    "TEST_REPORT = XML_OUTPUT_FILE under report/: " .. tostring(val("REPORT")))
  ok(val("SEED") == "4242", "TEST_RANDOM_SEED is the run's seed")
  ok(val("SDE") and val("SDE"):match("^%d+$") ~= nil, "SOURCE_DATE_EPOCH is set")
  ok(val("PEF") == dir .. "/report/premature_exit", "TEST_PREMATURE_EXIT_FILE is under report/")
  ok(val("GCN") == "1", "GIT_CONFIG_NOSYSTEM=1")
  ok(val("MARK") == dir and dir:sub(-#"/envrun/c1/probe") == "/envrun/c1/probe",
    "BOGGART_RUN_MARKER is the step's own dir (<base>/<run>/<cell>/<suite>): " .. tostring(val("MARK")))
  ok(val("PWD") == proj or val("PWD") == uv.fs_realpath(proj), "the suite runs in the project root")
  ok(val("KEY") == "unset", "a secret-looking name is refused even when env_allow lists it")
  ok(val("LEAK") == "unset", "BOGGART_* is stripped")
  ok(val("OUT") == dir .. "/out", "${run.out} expands to the suite's out dir")
  ok(log:find("fake%-secret") == nil, "no secret value reaches the log")
  local dropped = {}
  for _, d in ipairs(s and s.env_dropped or {}) do dropped[d.name] = d.reason end
  ok(dropped.FAKE_API_KEY == "secret", "the result lists the refused secret by name")
  ok(sys.stat(dir .. "/out") == "dir" and sys.stat(dir .. "/report") == "dir", "out/ and report/ exist")
  ok(sys.stat(dir .. "/home") == nil and sys.stat(dir .. "/tmp") == nil,
    "the suite's home and tmp are removed after it ends")
end

-- ---- stdin is /dev/null; exit codes --------------------------------------------------
do
  -- What a machine has installed must not decide these: one has no cargo, the
  -- other a cargo without nextest, which answers as cargo does.
  local cargo_dir = base .. "/cargo-only"
  assert(sys.mkdir_p(cargo_dir))
  local f = assert(io.open(cargo_dir .. "/cargo", "wb"))
  f:write("#!/bin/sh\necho 'error: no such command: `nextest`' >&2\nexit 101\n"); f:close()
  assert(uv.fs_chmod(cargo_dir .. "/cargo", 493))
  local p = plan_of([[
suite "stdin" { adapter = "exit", size = "small", cmd = { "sh", "-c", "cat; echo done" } }
suite "skip"  { adapter = "exit", size = "small", cmd = { "sh", "-c", "exit 77" } }
suite "bad"   { adapter = "exit", size = "small", cmd = { "sh", "-c", "exit 3" } }
suite "nope"  { adapter = "exit", size = "small", cmd = { "/nonexistent/bog-no-such-program" } }
suite "nocargo" { adapter = "nextest", size = "small", env = { PATH = "/nonexistent" } }
suite "nonextest" { adapter = "nextest", size = "small", env = { PATH = "]] .. cargo_dir .. [[" } }
]], { host = { os = "linux" } })
  local t0 = uv.hrtime()
  local res = testrun.run(p, { base = runs, run_id = "codes", jobs = 4 })
  ok((uv.hrtime() - t0) / 1e9 < 30, "a suite reading stdin does not hang")
  ok(by_name(res, "stdin").status == "pass", "stdin is /dev/null (cat sees EOF)")
  ok(by_name(res, "skip").status == "skip", "exit 77 is skip")
  local bad = by_name(res, "bad")
  ok(bad.status == "fail" and bad.code == 3, "exit 3 is fail with code 3")
  ok(by_name(res, "nope").status == "error", "a program that cannot start is error, never fail or pass")
  local nc = by_name(res, "nocargo")
  ok(nc.status == "error" and tostring(nc.reason):find("nextest", 1, true) ~= nil,
    "a suite whose adapter is not available is error, naming it: " .. tostring(nc.reason))
  nc = by_name(res, "nonextest")
  ok(nc.status == "infra" and tostring(nc.reason):find("install cargo-nextest", 1, true) ~= nil,
    "a cargo without nextest is infra and says what to install, not a failed build: " .. tostring(nc.reason))
end

-- ---- criterion 2 (fast form): TERM, grace, KILL the whole group ----------------------
do
  -- The shell ignores TERM and so does its sleep (an ignored signal stays ignored
  -- across exec), so only the KILL after the grace ends it.
  local p = plan_of([[
suite "stubborn" { adapter = "exit", size = "small", cmd = { "sh", "-c", "trap '' TERM; sleep 30 & sleep 30; wait" } }
]], { host = { os = "linux" } })
  local t0 = uv.hrtime()
  local res = testrun.run(p, { base = runs, run_id = "tmo", timeout_mult = 0.01, grace_s = 1 })
  local el = (uv.hrtime() - t0) / 1e9
  local s = by_name(res, "stubborn")
  ok(s.status == "timeout", "a timed-out suite ends status timeout, not pass: " .. tostring(s.status))
  ok(s.timed_out == true and s.timeout_s == 0.6, "the result records the timeout: " .. tostring(s.timeout_s))
  ok(el >= 1.5 and el < 10, "TERM, then KILL after the 1 s grace: " .. string.format("%.2f", el))
  ok(type(s.pgid) == "number" and s.pgid > 0, "the result records the process group")
  ok(s.pgid and group_gone(s.pgid), "kill(-pgid, 0) fails afterwards: the whole group is gone")
  local _, err = sys.kill_tree(s.pgid, 0)
  ok(err and tostring(err):lower():find("no such process") ~= nil, "the error is ESRCH: " .. tostring(err))
end

-- A suite that leaves a background child behind: the group is killed when the
-- suite ends, and the result says so.
do
  local p = plan_of([[
suite "leaver" { adapter = "exit", size = "small", cmd = { "sh", "-c", "sleep 30 >/dev/null 2>&1 & echo started" } }
]], { host = { os = "linux" } })
  local res = testrun.run(p, { base = runs, run_id = "leave" })
  local s = by_name(res, "leaver")
  ok(s.status == "pass", "the suite itself passes")
  ok(s.group_killed == true, "a process left in the group is reported")
  ok(group_gone(s.pgid), "and killed")
end

-- ---- the stray sweep (BTEST-12) ------------------------------------------------------
-- A daemon that leaves the process group survives the group kill; the sweep
-- finds it by its run marker, cwd or an open file under the step's dir (here
-- test.log, its inherited stdout), kills it and lists it. In gate mode the
-- suite is then error. A process started outside the run is never touched.
local function alive(pid)
  -- a killed orphan is a zombie until init reaps it; give that a moment
  for _ = 1, 40 do
    if not uv.kill(pid, 0) then return false end
    uv.sleep(50)
  end
  return true
end
do
  local escapers = {}
  local which = require("proc").run({ argv = { "sh", "-c", "command -v setsid" } })
  if which.code == 0 then
    escapers[#escapers + 1] = { name = "setsid", cmd = "setsid sleep 600 & sleep 0.5; echo started" }
  end
  -- perl is on macOS and most Linux images: fork, setsid, exec, as a daemon does
  local perl = require("proc").run({ argv = { "sh", "-c", "command -v perl" } })
  if perl.code == 0 then
    escapers[#escapers + 1] = { name = "daemon",
      cmd = [[perl -e 'use POSIX; fork and exit; POSIX::setsid(); exec "sleep", "600"'; sleep 0.5; echo started]] }
  end
  escapers[#escapers + 1] = { name = "nohup", cmd = "nohup sleep 600 & echo started", in_group = true }

  -- (each waits half a second before exiting, so the daemon has left the
-- group by then: a suite racing its own fork is not what is under test)

  -- the control: a sleeper of ours, outside any run
  local control = uv.spawn("sleep", { args = { "600" }, cwd = base }, function() end)
  local control_pid = control and uv.process_get_pid(control)

  for _, e in ipairs(escapers) do
    for _, mode in ipairs({ "loop", "gate" }) do
      local p = plan_of(string.format([[
suite "esc" { adapter = "exit", size = "small", cmd = { "sh", "-c", %q } }
]], e.cmd), { host = { os = "linux" } })
      local res = testrun.run(p, { base = runs, run_id = "stray-" .. e.name .. "-" .. mode, mode = mode })
      local s = by_name(res, "esc")
      local pids = {}
      for _, k in ipairs(s.stray_killed or {}) do pids[#pids + 1] = k.pid end
      if e.in_group then
        ok(s.group_killed == true or #pids > 0, e.name .. "/" .. mode .. ": the leftover is killed")
      else
        ok(#pids > 0, e.name .. "/" .. mode .. ": the escaped sleeper is swept (stray_killed)")
        for _, pid in ipairs(pids) do ok(not alive(pid), e.name .. "/" .. mode .. ": pid " .. pid .. " is dead") end
      end
      if mode == "gate" then
        ok(s.status == "error" and tostring(s.reason):find("left processes running", 1, true),
          e.name .. ": in gate mode the suite is error (" .. tostring(s.status) .. ": " .. tostring(s.reason) .. ")")
      else
        ok(s.status == "pass", e.name .. ": in loop mode the suite still passes (" .. tostring(s.status) .. ")")
      end
    end
  end
  ok(control_pid and alive(control_pid), "a sleeper started outside the run survives the sweep")
  if control then uv.process_kill(control, caps.SIGKILL); uv.close(control) end
end

-- ---- a concurrent run with the same run id is not swept (BTEST-33) --------------------
-- Two runs at once, in different bases, with the same run id, cell and suite
-- name: two checkouts gating together, or two ctest runs of the same suite.
-- The marker used to be <run_id>/<cell>/<suite>, the same for both, so the
-- one that finished first SIGKILLed the other's step (exit 137). The marker
-- is now the step's own dir. Here the other run is a second boggart process
-- whose step sleeps; this one runs the same id and suite to the end and
-- sweeps while that sleep is in flight. The sleeper is boggart, not sleep:
-- macOS hides a platform binary's environment, so only a non-platform one
-- (go, here boggart) is found by its marker.
if caps.process_groups then
  local started, twin_base = proj .. "/twin.started", base .. "/twin_runs"
  local suite = [[suite "twin" { adapter = "exit", size = "small", cmd = { "sh", "-c", %q } }]]
  local script, sleeper = proj .. "/twin.lua", proj .. "/twin_sleep.lua"
  local f = assert(io.open(sleeper, "wb"))
  f:write('require("uv").sleep(3000)\n')
  f:close()
  f = assert(io.open(script, "wb"))
  f:write(string.format([[
local testrun = require("testrun")
local m = assert(testrun.load_source(%q, { root = %q }))
local p = assert(testrun.plan(m, { host = { os = "linux" } }))
local s = testrun.run(p, { base = %q, run_id = "twin", mode = "loop" }).suites[1]
io.write("TWIN ", tostring(s.status), " ", tostring(s.code), "\n")
]], string.format(suite, string.format("touch '%s'; exec '%s' --eval '%s'", started, uv.exepath(), sleeper)), proj, twin_base))
  f:close()
  local other = require("proc").start({ argv = { uv.exepath(), "--eval", script } }, 120)
  local until_at = uv.hrtime() + 60e9
  while not sys.stat(started) and uv.hrtime() < until_at do uv.run("nowait"); uv.sleep(20) end
  ok(sys.stat(started) ~= nil, "twin: the other run's step started")
  local res = testrun.run(plan_of(string.format(suite, "true"), { host = { os = "linux" } }),
    { base = runs, run_id = "twin", mode = "loop" })
  ok(by_name(res, "twin").status == "pass", "twin: this run's step passes")
  local out = other:wait()
  ok(out.out:find("TWIN pass 0", 1, true) ~= nil,
    "twin: the other run's step was not killed by this run's sweep (" .. tostring(out.out:match("TWIN[^\n]*")) .. ")")
end

-- ---- criterion 4: 50 MB of stdout is spooled to a capped file ------------------------
do
  local p = plan_of([[
suite "flood" { adapter = "exit", size = "small", cmd = { "sh", "-c", "head -c 52428800 /dev/zero; echo; echo tail-line" } }
]], { host = { os = "linux" } })
  collectgarbage("collect")
  local before = collectgarbage("count")
  local peak = before
  local res
  local co = coroutine.create(function()
    res = testrun.run(p, { base = runs, run_id = "flood", out_cap = 1024 * 1024 })
  end)
  local yields, kinds = 0, {}
  while true do
    local okr, kind = coroutine.resume(co)
    assert(okr, kind)
    if coroutine.status(co) == "dead" then break end
    yields = yields + 1
    kinds[tostring(kind)] = true
    local c = collectgarbage("count")
    -- The raw count includes garbage the collector has not reached yet, and
    -- that slack grows with the heap the process booted with, not with the
    -- flood. Collect before taking a high reading so the bound is on what the
    -- runner keeps alive: an unspooled 50 MB would still be counted.
    if c > before + 4 * 1024 then collectgarbage("collect"); c = collectgarbage("count") end
    if c > peak then peak = c end
    uv.run("once")
  end
  ok(yields > 0 and kinds.proc, "under a coroutine the runner yields 'proc' to the scheduler")
  local s = by_name(res, "flood")
  ok(s.status == "pass", "the flood suite passes: " .. tostring(s.status))
  local growth_kb = peak - before
  ok(growth_kb < 8 * 1024, string.format("Lua heap growth stays under 8 MiB while 50 MB flows: %.0f KiB", growth_kb))
  local st = uv.fs_stat(s.log)
  ok(st and st.size >= 1024 * 1024 and st.size < 1024 * 1024 + 512, "the log is capped at out_cap plus a marker: "
    .. tostring(st and st.size))
  local f = io.open(s.log, "rb")
  f:seek("set", 1024 * 1024)
  local tailtext = f:read("a")
  f:close()
  ok(tailtext:find("[testrun] output truncated", 1, true) ~= nil, "the log ends with a truncation marker line")
  ok(s.out_truncated == true and s.out_bytes == 52428800 + 11, "the result counts every byte the child wrote: "
    .. tostring(s.out_bytes))
end

-- ---- criterion 5a: disk floor --------------------------------------------------------
do
  local flag = base .. "/floor_ran"
  local p = plan_of(string.format([[
build "b" { cmd = { "touch", %q } }
suite "s" { adapter = "exit", needs = { "b" }, cmd = { "touch", %q } }
]], flag, flag), { host = { os = "linux" } })
  local res = testrun.run(p, { base = runs, run_id = "floor", disk_floor = 2 ^ 62 })
  ok(res.status == "infra", "a disk floor above the free space is infra: " .. tostring(res.status))
  ok(tostring(res.reason):find("disk", 1, true) ~= nil, "the reason names the disk: " .. tostring(res.reason))
  ok(sys.stat(flag) == nil, "nothing ran")
  ok(by_name(res, "s").status == "not_run" and by_name(res, "b").status == "not_run", "every step is not_run")
  ok(sys.stat(runs .. "/floor") == nil, "no run dir is created")
  local def = testrun.run(plan_of([[suite "t" { adapter = "exit", cmd = { "true" } }]], { host = { os = "linux" } }),
    { base = runs, run_id = "floor2" })
  ok(def.disk_floor == 2 * 1024 ^ 3, "the default floor is 2 GiB: " .. tostring(def.disk_floor))
end

-- ---- criterion 5b: named locks never overlap under -j2 -------------------------------
local function lock_plan(shared, locks)
  -- Each suite marks itself in, waits, counts the marks (two at once is an
  -- overlap), then marks itself out.
  local body = string.format(
    [[touch %s/in_$$; sleep 0.6; n=$(ls %s | grep -c '^in_'); if [ "$n" -gt 1 ]; then echo x >> %s/overlap; fi; mv %s/in_$$ %s/done_$$]],
    shared, shared, shared, shared, shared)
  local lk = locks and 'locks = { "port:5432" },' or ""
  return plan_of(string.format([[
suite "a" { adapter = "exit", %s cmd = { "sh", "-c", %q } }
suite "b" { adapter = "exit", %s cmd = { "sh", "-c", %q } }
]], lk, body, lk, body), { host = { os = "linux" } })
end
do
  local shared = base .. "/locked"
  sys.mkdir_p(shared)
  local t0 = uv.hrtime()
  local res = testrun.run(lock_plan(shared, true), { base = runs, run_id = "locks", jobs = 2 })
  local el = (uv.hrtime() - t0) / 1e9
  ok(by_name(res, "a").status == "pass" and by_name(res, "b").status == "pass", "both locked suites pass")
  ok(sys.stat(shared .. "/overlap") == nil, "two suites holding port:5432 never overlap under -j2")
  ok(el >= 1.2, "they ran one after the other: " .. string.format("%.2f", el))

  local free = base .. "/unlocked"
  sys.mkdir_p(free)
  testrun.run(lock_plan(free, false), { base = runs, run_id = "nolocks", jobs = 2 })
  ok(sys.stat(free .. "/overlap") == "file", "control: without the lock, -j2 runs them together")
end

-- ---- builds before suites; a failed build stops its suites ---------------------------
do
  local mark = base .. "/built"
  local p = plan_of(string.format([[
build "ok"   { cmd = { "sh", "-c", "sleep 0.2; touch %s" } }
build "bad"  { cmd = { "false" } }
suite "uses_ok"  { adapter = "exit", needs = { "ok" }, cmd = { "test", "-e", %q } }
suite "uses_bad" { adapter = "exit", needs = { "bad" }, cmd = { "true" } }
]], mark, mark), { host = { os = "linux" } })
  local res = testrun.run(p, { base = runs, run_id = "builds", jobs = 4 })
  ok(by_name(res, "ok").status == "pass", "the good build passes")
  ok(by_name(res, "bad").status == "fail", "the failing build fails")
  ok(by_name(res, "uses_ok").status == "pass", "a suite runs after the build it needs")
  local ub = by_name(res, "uses_bad")
  ok(ub.status == "not_run" and tostring(ub.reason):find("bad", 1, true) ~= nil,
    "a suite whose build failed is not_run, naming the build: " .. tostring(ub.reason))
  ok(sys.stat(runs .. "/builds/linux/+build/ok") == "dir", "builds get their own dirs under <cell>/+build/")
end

uv.os_unsetenv("FAKE_API_KEY")
uv.os_unsetenv("BOGGART_EXEC_LEAK")
require("testrun.env").rmrun(base)

io.write(string.format("testrun_exec: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
