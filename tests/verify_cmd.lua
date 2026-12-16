-- tests/verify_cmd.lua -- the completion gate (lua/verify_cmd.lua) must never
-- certify green when it found nothing to run (BRAIN-45). Before, green() with
-- no detectable test command returned true, so verify_complete and simplify
-- passed on any directory that simply had no tests.
--
-- Fully offline: detection runs against throwaway temp dirs, and the executor
-- (verify_cmd.exec, which runs a command hermetically after the bash-tool
-- admission in verify_cmd.run) is stubbed so no command ever executes. The real
-- executor is covered by tests/testrun_env.lua.
-- Run: boggart --eval tests/verify_cmd.lua
local vcmd = require("verify_cmd")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local stamp = tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
local root = sys.tmpdir() .. "/boggart_verify_cmd_" .. stamp
sys.mkdir_p(root)
local function mkdir(name)
  local d = root .. "/" .. name
  sys.mkdir_p(d)
  return d
end
local function touch(path)
  local f = assert(io.open(path, "w")); f:write("x\n"); f:close()
end

-- Admission is the bash tool's; let it through headless for this test.
require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")
-- Stub the executor: record the command, answer with out_text.
local saved_exec = vcmd.exec
local out_text, last_cmd, last_args, bash_calls = "[exit=0] ok", nil, nil, 0
vcmd.exec = function(cmd, timeout_sec)
  bash_calls = bash_calls + 1; last_cmd = cmd; last_args = { command = cmd, timeout_sec = timeout_sec }
  return out_text, { run_dir = "stub" }
end

-- ---- detection -----------------------------------------------------------------
local empty = mkdir("empty")
ok(vcmd.detect_test(empty) == nil, "empty dir: no test command detected")
ok(vcmd.detect_build(empty) == nil, "empty dir: no build command detected")

local cm = mkdir("cmake_nobuild")
touch(cm .. "/CMakeLists.txt")
sys.mkdir_p(cm .. "/tests")
do
  local c = vcmd.detect_test(cm)
  ok(type(c) == "string" and c:find("ctest", 1, true) ~= nil,
    "CMake + tests/ without build/: ctest command (got " .. tostring(c) .. ")")
  ok(c and not c:find("pytest", 1, true), "CMake + tests/ is not mistaken for pytest")
  ok(c and c:find("cmake -S . -B build", 1, true) ~= nil, "no build/: configures first")
  ok(vcmd.detect_build(cm) ~= nil, "CMake without build/: a build command still exists")
end

local cmb = mkdir("cmake_built")
touch(cmb .. "/CMakeLists.txt")
sys.mkdir_p(cmb .. "/build")
ok(vcmd.detect_test(cmb) == "ctest --test-dir build --output-on-failure --no-tests=error",
  "CMake + build/: ctest that fails on zero tests")
ok(vcmd.detect_build(cmb) == "cmake --build build", "CMake + build/: plain build")

local mk = mkdir("make_tests")
do
  local f = assert(io.open(mk .. "/Makefile", "w")); f:write("all:\n\ttrue\ntest:\n\t./run\n"); f:close()
  sys.mkdir_p(mk .. "/tests")
end
ok(vcmd.detect_test(mk) == "make test", "Makefile with a test target + tests/ -> make test")
local mk2 = mkdir("make_notest")
touch(mk2 .. "/Makefile")
sys.mkdir_p(mk2 .. "/tests")
ok(vcmd.detect_test(mk2) == "pytest -q", "Makefile without a test target + tests/ -> pytest")

local py = mkdir("py")
sys.mkdir_p(py .. "/tests")
ok(vcmd.detect_test(py) == "pytest -q", "tests/ alone still means pytest")

-- ---- green: nothing detected ---------------------------------------------------
bash_calls = 0
do
  local r = vcmd.green(nil, { dir = empty })
  ok(r ~= true, "empty dir: green never returns true")
  ok(type(r) == "table" and r.unverified == true, "empty dir: green returns {unverified=true}")
  ok(type(r) == "table" and type(r.reason) == "string" and r.reason:find("no test command", 1, true),
    "unverified carries a reason")
  ok(bash_calls == 0, "unverified runs nothing")
end
ok(vcmd.green(nil, { dir = empty, allow_unverified = true }) == true,
  "allow_unverified restores the old pass")

-- ---- green: a command runs -----------------------------------------------------
out_text = "[exit=0] ok"
ok(vcmd.green("x") == true, "[exit=0] is green")
ok(last_cmd == "x", "explicit command runs as given")
ok(last_args and last_args.timeout_sec == 900, "suite runs get a 900 s timeout, not bash's 120 s")
vcmd.green("x", { timeout = 30 })
ok(last_args.timeout_sec == 30, "opts.timeout overrides the timeout")
out_text = "[exit=1] boom"
do
  local r = vcmd.green("x")
  ok(type(r) == "string" and r:find("^verification failed"), "[exit=1] gives a failure string")
  ok(type(r) == "string" and r:find("boom", 1, true), "failure string carries the output")
end
out_text = "[exit=0] ok"
ok(vcmd.green(nil, { dir = cmb }) == true, "detected command in a dir is green")
ok(last_cmd and last_cmd:find("cd ", 1, true) == 1 and last_cmd:find(cmb, 1, true),
  "detected command runs in that dir (got " .. tostring(last_cmd) .. ")")

-- ---- judge ---------------------------------------------------------------------
ok(vcmd.judge("[exit=0]\nall good") == true, "judge: exit 0 passes")
ok(vcmd.judge("[exit=2]\nbad") == false, "judge: exit 2 fails")
ok(vcmd.judge("[exit=0 TIMED OUT]") == false, "judge: exit prefix with suffix parsed; TIMED OUT fails")
ok(vcmd.judge("[exit=124 TIMED OUT]") == false, "judge: timeout code fails")
ok(vcmd.judge("Tool error: no such tool") == false, "judge: Tool error fails")
ok(vcmd.judge("looked at it\nVERDICT: OK\n") == true, "judge: VERDICT: OK passes")
ok(vcmd.judge("looked at it\nVERDICT: ISSUE null deref at x.c:3") == false, "judge: VERDICT: ISSUE fails")
ok(vcmd.judge("plain text answer") == true, "judge: otherwise ok")
ok(vcmd.judge(nil) == false, "judge: non-string fails")
do
  local okv, why = vcmd.judge("VERDICT: ISSUE leak")
  ok(okv == false and type(why) == "string" and why:find("leak", 1, true), "judge: reason names the issue")
end

vcmd.exec = saved_exec
sys.rmtree(root)

io.write(string.format("verify_cmd: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
