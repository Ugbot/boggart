-- tests/testrun_controls.lua -- what the runner must not be fooled by: the
-- negative controls beside the demos (docs/testrun.md, "Demo"). One case a
-- run, named by TESTRUN_CONTROL; ctest has an entry for each,
-- testrun_control_<case>.
-- Run: TESTRUN_CONTROL=empty_dir boggart --eval tests/testrun_controls.lua
local CASE = os.getenv("TESTRUN_CONTROL") or ""
local NAME = "testrun_control_" .. CASE
local session = dofile("tests/testrun_demo_session.lua")
if sys.caps().shell_kind == "cmd" then session.skip(NAME, "POSIX only") end

local uv, util, testrun = require("uv"), require("util"), require("testrun")
local contract, cli = require("testrun.contract"), require("testrun.cli")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trctl_" .. tostring(uv.hrtime())
local dir = base .. "/project"
assert(sys.mkdir_p(dir))
local function write(name, text)
  assert(sys.mkdir_p((dir .. "/" .. name):match("^(.*)/")))
  assert(util.write_file(dir .. "/" .. name, text))
end
local OPTS = { base = base .. "/runs", evidence = false, history = false }
-- What a child working in `dir` that asked to be judged by its tests is told.
local function judged(kind) return contract.check{ verify = "testrun:" .. (kind or "gate"), workdir = dir, testrun_opts = OPTS } end
local function run()
  return testrun.test(assert(testrun.plan(assert(testrun.load(dir)))), OPTS)
end

local cases = {}

-- Nothing to run is not a pass.
function cases.empty_dir()
  local text, code = cli.main({}, { cwd = dir, run_opts = OPTS })
  ok(code == 2, "boggart test in an empty directory exits 2 (inconclusive), got " .. tostring(code) .. ": " .. text)
  local r = judged("quick")
  ok(r.ok == false and r.status == "inconclusive", "and holds a child there: " .. tostring(r.status))
end

-- ctest exits 0 when a project has no tests at all.
function cases.no_ctest_tests()
  local cmake = os.getenv("BOGGART_TEST_CMAKE")
  if cmake and cmake:find("/", 1, true) then uv.os_setenv("PATH", cmake:match("^(.*)/") .. ":" .. os.getenv("PATH")) end
  if not session.has{ "cmake", "--version" } then session.skip(NAME, "no cmake") end
  write("CMakeLists.txt", assert(util.read_file("tests/fixtures/testrun/ctest_empty/CMakeLists.txt")))
  write("boggart.tests.lua", [[
build "configure" { cmd = { "cmake", "-S", ".", "-B", "build" } }
suite "unit" { adapter = "ctest", cmd = { "ctest", "--test-dir", "build" }, needs = { "configure" } }
]])
  local v = run()
  ok(v.suites[1].status == "no_tests", "the suite is no_tests, got " .. tostring(v.suites[1].status))
  ok(v.status == "inconclusive" and v.exit_code == 2, "the run is inconclusive, got " .. tostring(v.status))
  ok(judged().ok == false, "and it holds a child")
end

-- A key in the runner's environment is not in the suite's.
function cases.no_api_key()
  uv.os_setenv("FAKE_API_KEY", "sk-not-a-real-key")
  write("boggart.tests.lua", 'suite "env" { adapter = "exit", cmd = { "env" } }\n')
  local v, info = run()
  local out = assert(util.read_file(info.res.suites[1].log))
  ok(v.status == "pass" and out:find("BOGGART_RUN_MARKER=", 1, true), "the suite printed its environment")
  ok(not out:find("FAKE_API_KEY", 1, true) and not out:find("sk-not-a-real-key", 1, true), "FAKE_API_KEY is not in it")
end

-- Words in the output decide nothing: "0 failed" is what a pass prints, and a
-- failing command may print it too.
function cases.zero_failed()
  write("boggart.tests.lua", 'suite "unit" { adapter = "exit", cmd = { "echo", "12 passed, 0 failed, 0 errors" } }\n')
  local r = judged()
  ok(r.ok == true and r.status == "pass", "exit 0 with '0 failed' in the output completes: " .. tostring(r.reason))
  write("boggart.tests.lua", 'suite "unit" { adapter = "exit", cmd = "echo 12 passed, 0 failed; exit 1" }\n')
  r = judged()
  ok(r.ok == false and r.status == "fail", "exit 1 with the same words does not: " .. tostring(r.status))
end

-- tests/ alone is a guess at pytest; a Makefile with a test target is a
-- statement of how this project is tested.
function cases.makefile()
  if not session.has{ "make", "--version" } then session.skip(NAME, "no make") end
  write("Makefile", "test:\n\t@echo made\n")
  write("tests/notes.txt", "not python\n")
  local m = assert(testrun.infer(dir))
  local p = assert(testrun.plan(m))
  ok(#p.suites == 1 and table.concat(p.suites[1].argv, " ") == "make test", "the inferred suite is `make test`")
  local text, code = cli.main({}, { cwd = dir, run_opts = OPTS })
  ok(code == 0, "and `boggart test` passes with it: " .. text)
end

-- The suite's size sets its limit, not the 120 s a shell tool call gets.
function cases.long_suite()
  write("boggart.tests.lua", 'suite "long" { adapter = "exit", cmd = { "sleep", "125" }, size = "large" }\n')
  local v = run()
  ok(v.status == "pass" and v.suites[1].ms >= 125000,
    string.format("a 125 s suite of size large passes: %s after %d ms", v.status, v.suites[1].ms))
end

if not cases[CASE] then
  io.write("testrun_controls: set TESTRUN_CONTROL to a case\n")
  os.exit(1)
end
bog.store.open()
cases[CASE]()
if failed == 0 then require("testrun.env").rmrun(base) end
io.write(string.format("%s: %d passed, %d failed\n", NAME, passed, failed))
os.exit(failed == 0 and 0 or 1)
