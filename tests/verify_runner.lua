-- tests/verify_runner.lua -- a verification is a run of the test runner
-- (lua/verify_cmd.lua over lua/testrun), and only its verdict makes it green.
--
--   * green(cmd): an exit code of 0 the runner does not take for a pass, a skip and a
--     command that cannot start are inconclusive, and the string says why;
--   * green(nil, { dir }): the project's declared tests, its `quick` profile where there
--     is one; no test ran, or every one skipped, is not green; a manifest that does not
--     load is a failure, never a guess; without one the guess is run by its adapter;
--   * the permission rules see every command the plan runs, a shell step's own text by
--     itself, and nothing runs until all are allowed;
--   * exec: the command line is the caller's word for word, on_start gets the process,
--     and what it left running is stopped;
--   * a job's verdict and the time a benchmark took come from the same run.
-- Run: boggart --eval tests/verify_runner.lua
local uv, util, vcmd = require("uv"), require("util"), require("verify_cmd")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function show(s) return " [" .. tostring(s):gsub("\n", " | "):sub(1, 400) .. "]" end
local function has(s, t) return type(s) == "string" and s:find(t, 1, true) ~= nil end

if sys.caps().shell_kind == "cmd" then io.write("verify_runner: skipped (needs a POSIX shell)\n"); os.exit(77) end
uv.os_setenv("BOGGART_HEADLESS_POLICY", "allow")
local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_vrun_" .. tostring(uv.hrtime())
bog.userdir = base .. "/store"
assert(sys.mkdir_p(bog.userdir))
local n = 0
local function project(files)
  n = n + 1
  local dir = base .. "/p" .. n
  assert(sys.mkdir_p(dir))
  for name, text in pairs(files) do assert(util.write_file(dir .. "/" .. name, text)) end
  return dir
end
local function there(p) return sys.stat(p) ~= nil end

-- ---- a command -------------------------------------------------------------------------
ok(vcmd.green("true") == true, "a pass is green")
local r = vcmd.green("exit 77")
ok(has(r, "verification inconclusive (`exit 77`): ") and has(r, "skip"), "a skip proves nothing, and the reason is given" .. show(r))
r = vcmd.green('echo ran; : > "$TEST_PREMATURE_EXIT_FILE"')
ok(has(r, "verification inconclusive") and has(r, "[exit=0]\nran") and has(r, "quit early"), "nor does an exit 0 from a program that did not finish" .. show(r))
r = vcmd.green("echo bad; exit 3")
ok(has(r, "verification failed (`echo bad; exit 3`):\n[exit=3]\nbad"), "a failure reads as it did" .. show(r))
r = vcmd.green("sleep 30", { timeout = 0.3 })
ok(has(r, "verification failed") and has(r, "TIMED OUT"), "so does a timeout" .. show(r))
ok(vcmd.green('x=1; root=2; [ "${x}${root}" = 12 ] && [ -z "$TEST_REPORT_X" ]') == true, "the command line is not a manifest's: its own ${words} are the shell's")

-- ---- a declared project ------------------------------------------------------------------
local QUICK = [[
  suite "fast" { adapter = "exit", cmd = "echo fast >> ran; exit $(cat code)", labels = { "quick" } }
  suite "slow" { adapter = "exit", cmd = "echo slow >> ran", labels = { "slow" } }
  profile "quick" { labels = { "quick" } }]]
local p = project({ ["boggart.tests.lua"] = QUICK, code = "0" })
ok(vcmd.detect_test(p) == nil and vcmd.green(nil, { dir = p }) == true, "a manifest is enough to verify a project with nothing else to go by")
ok(util.read_file(p .. "/ran") == "fast\n", "its quick profile is what runs" .. show(util.read_file(p .. "/ran")))
assert(util.write_file(p .. "/code", "1"))
r = vcmd.green(nil, { dir = p })
ok(has(r, "verification failed") and has(r, "suite 'fast': fail"), "a failed suite is a failure, named" .. show(r))
p = project({ ["boggart.tests.lua"] = 'suite "s" { adapter = "exit", cmd = "echo what went wrong; exit 1" }' })
r = vcmd.green(nil, { dir = p })
ok(has(r, "what went wrong"), "with what it printed" .. show(r))
for what, src in pairs({
  ["no test ran"] = 'suite "s" { adapter = "tap", cmd = { "echo", "1..0" } }',
  ["every test skipped"] = 'suite "s" { adapter = "exit", cmd = "exit 77" }',
  ["a missing program"] = 'suite "s" { adapter = "exit", cmd = { "no-such-program-here" } }',
  ["an empty selection"] = 'profile "quick" { labels = { "quick" } }\nsuite "s" { adapter = "exit", cmd = "true" }',
}) do
  r = vcmd.green(nil, { dir = project({ ["boggart.tests.lua"] = src }) })
  ok(type(r) == "string" and has(r, "verification "), what .. " is not green" .. show(r))
  ok(what ~= "every test skipped" and what ~= "a missing program" or has(r, "verification inconclusive"), what .. " is inconclusive" .. show(r))
end
p = project({ ["boggart.tests.lua"] = "suite {", Makefile = "test:\n\ttouch guessed\n" })
r = vcmd.green(nil, { dir = p })
ok(has(r, "verification failed") and has(r, "manifest") and not there(p .. "/guessed"), "a manifest that does not load is a failure, not a guess" .. show(r))
p = project({ ["boggart.tests.lua"] = 'suite "s" { adapter = "exit", cmd = "sleep 30" }' })
r = vcmd.green(nil, { dir = p, timeout = 0.3 })
ok(has(r, "verification failed") and has(r, "timed out after 0.3 s"), "opts.timeout is the most a step may take" .. show(r))

-- ---- a guessed one ----------------------------------------------------------------------
p = project({ Makefile = "test:\n\t@echo made; touch ran\n" })
ok(vcmd.green(nil, { dir = p }) == true and there(p .. "/ran"), "without a manifest the guess runs")
p = project({ Makefile = "all:\n\ttrue\n" })
r = vcmd.green(nil, { dir = p })
ok(has(r, "verification failed") and has(r, "make test"), "a Makefile with no test target fails, as it did" .. show(r))
r = vcmd.green(nil, { dir = project({}) })
ok(type(r) == "table" and r.unverified == true, "and nothing at all is unverified")
local ct = require("proc").run({ argv = { "ctest", "--version" }, timeout_s = 20 })
if ct.code == 0 then
  -- a configured tree with no test: ctest itself exits 0 there
  p = project({ ["CMakeLists.txt"] = "cmake_minimum_required(VERSION 3.21)\nproject(none NONE)\nenable_testing()\n" })
  r = vcmd.green(nil, { dir = p })
  ok(type(r) == "string" and has(r, "'ctest'") and there(p .. "/build"), "a CMake project with no tests is built and is not green" .. show(r))
end

-- ---- what the permission rules see ----------------------------------------------------------
do
  local perm = require("perm")
  local st, seen = perm.state(), {}
  local was, exec = st.rules, vcmd.exec
  st.rules = { bash = { ["git push *"] = "deny", ["*"] = "allow" } }
  vcmd.exec = function(cmd, ...) seen[#seen + 1] = cmd; return exec(cmd, ...) end
  -- beside a comment, a quote that is never closed and a here-document, each of which
  -- would hide what follows it on one line
  for _, first in ipairs({ "touch ran", "touch ran # ", "touch ran; echo '", "touch ran; cat <<X", "touch ran \\\\" }) do
    p = project({ ["boggart.tests.lua"] = 'suite "a" { adapter = "exit", cmd = "' .. first
      .. '" }\nsuite "b" { adapter = "exit", cmd = "true; git push origin x" }\nsuite "c" { adapter = "exit", cmd = { "true" } }' })
    r = vcmd.green(nil, { dir = p })
    ok(type(r) == "string" and has(r, "permission") and not there(p .. "/ran") and #seen == 0,
      "a denied command in a shell step after `" .. first .. "`: nothing runs" .. show(r))
  end
  p = project({ ["boggart.tests.lua"] = 'suite "a" { adapter = "exit", cmd = "true" }\nsuite "b" { adapter = "exit", cmd = { "git", "push", "origin" } }' })
  r = vcmd.green(nil, { dir = p })
  ok(type(r) == "string" and has(r, "permission") and #seen == 0, "so with one that is a list of words" .. show(r))
  p = project({ ["boggart.tests.lua"] = 'suite "a" { adapter = "exit", cmd = "touch ran" }\nsuite "b" { adapter = "exit", cmd = { "true" } }' })
  ok(vcmd.green(nil, { dir = p }) == true and #seen == 1 and there(p .. "/ran"), "and what every rule allows runs, once")
  vcmd.exec, st.rules = exec, was
end

-- ---- exec ---------------------------------------------------------------------------------------
do
  local handle
  local out, info = vcmd.exec("sleep 60 & echo $!", 30, { on_start = function(h) handle = h end })
  ok(type(handle) == "table" and handle.pid ~= nil, "on_start gets the process")
  local pid = tonumber(out:match("%[exit=0%]\n(%d+)"))
  local till = uv.hrtime() + 20e9
  while pid and uv.kill(pid, 0) == 0 and uv.hrtime() < till do uv.sleep(20) end
  ok(pid and uv.kill(pid, 0) ~= 0, "what it left in the background is stopped" .. show(out))
  ok(info.verdict == "pass" and info.ms > 0 and not there(info.run_dir), "info has the verdict and the time, and the run dir is gone")
  out, info = vcmd.exec("true", 30, { cwd = base .. "/not-there" })
  ok(info.code == 127 and info.verdict ~= "pass" and has(out, "[exit=127]"), "one that cannot start says so" .. show(out))
end
r = require("runjob").verify(base, ': > "$TEST_PREMATURE_EXIT_FILE"')
ok(r.verdict == "FAIL" and has(r.reason, "quit early"), "a job's verdict is the runner's" .. show(r.reason))
r = require("runjob").verify(base, "true")
ok(r.verdict == "PASS" and r.reason == nil, "and a pass is a pass")
do
  local m = require("perfbench").measure(base, { cmd = "sleep 0.2", runs = 1 })
  ok(m and m.value >= 200, "a benchmark's time is its command's: " .. tostring(m and m.value))
end

require("testrun.env").rmrun(base)
io.write(string.format("verify_runner: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
