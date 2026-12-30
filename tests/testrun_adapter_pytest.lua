-- tests/testrun_adapter_pytest.lua -- the pytest adapter against the real pytest (BTEST-6).
--
-- tests/fixtures/testrun/pytest_rerun is a project whose pytest.ini addopts
-- load a plugin registered as "rerunfailures" (a stand-in for
-- pytest-rerunfailures that runs every test three times). Each test appends
-- its name to $TEST_UNDECLARED_OUTPUTS_DIR/attempts.txt.
--   * control: pytest run directly, without testrun's flags, really does run
--     each test three times here, so the next check is not vacuous;
--   * through testrun.run with adapter = "pytest", each test runs exactly once
--     and the report has exactly one record per test, trust=parsed.
-- Needs python3 with pytest importable (BOGGART_TEST_PYTHON picks another
-- interpreter); exits 77 when pytest is missing, and on Windows.
-- Run: boggart --eval tests/testrun_adapter_pytest.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_adapter_pytest: skipped (POSIX-only fixture)\n")
  os.exit(77)
end

local proc = require("proc")
local testrun = require("testrun")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local PY = os.getenv("BOGGART_TEST_PYTHON") or "python3"
-- Where pytest lives. The suite runs with a private HOME, which hides a user
-- site-packages, so the path is found here and handed to the suite as
-- PYTHONPATH. ctest's own HOME is a scratch one too, so CMake finds the path
-- at configure time and passes it as BOGGART_TEST_PYTEST_PATH.
local hint = os.getenv("BOGGART_TEST_PYTEST_PATH")
local probe = proc.run{ argv = { PY, "-c",
  "import os, pytest; print(os.path.dirname(os.path.dirname(pytest.__file__)))" }, timeout_s = 30,
  env = { PATH = os.getenv("PATH") or "/usr/bin:/bin", HOME = os.getenv("HOME") or "/",
          PYTHONPATH = (hint and hint ~= "") and hint or nil } }
local site = probe.code == 0 and (probe.out or ""):match("([^\r\n]+)") or nil
if not site then
  io.write("testrun_adapter_pytest: skipped (no pytest for ", PY, ")\n")
  os.exit(77)
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end
local function write(path, s)
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end

local src = sys.cwd() .. "/tests/fixtures/testrun/pytest_rerun"
local base = sys.tmpdir() .. "/bog_trpytest_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
local proj = base .. "/proj"
assert(sys.mkdir_p(proj .. "/plugins"))
for _, f in ipairs({ "pytest.ini", "test_count.py", "plugins/rerunfailures.py" }) do
  write(proj .. "/" .. f, assert(read(src .. "/" .. f), "fixture " .. f))
end

local function attempts(path)
  local n = {}
  for line in (read(path) or ""):gmatch("[^\n]+") do n[line] = (n[line] or 0) + 1 end
  return n
end

-- Control: the stand-in plugin is live in this environment.
do
  local out = base .. "/control"
  assert(sys.mkdir_p(out))
  local r = proc.run{ argv = { PY, "-m", "pytest", "-q", "-p", "no:cacheprovider" }, cwd = proj, timeout_s = 120,
    env = { PATH = os.getenv("PATH") or "/usr/bin:/bin", HOME = base, PYTHONDONTWRITEBYTECODE = "1",
            PYTHONPATH = site .. ":" .. proj .. "/plugins", TEST_UNDECLARED_OUTPUTS_DIR = out } }
  local n = attempts(out .. "/attempts.txt")
  ok(n.test_one == 3 and n.test_two == 3, "control: without testrun's flags the plugin runs each test 3 times (got "
    .. tostring(n.test_one) .. "/" .. tostring(n.test_two) .. ", exit " .. tostring(r.code) .. ")")
end

local manifest = string.format([[
suite "rerun" { adapter = "pytest", cmd = { %q, "-m", "pytest" }, args = { "-q" },
                env = { PYTHONPATH = %q } }
]], PY, site .. ":" .. proj .. "/plugins")
local m = assert(testrun.load_source(manifest, { root = proj }))
local p = assert(testrun.plan(m))
local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0 })
ok(res.status == "ok", "run ok: " .. tostring(res.reason))
local s = res.suites[1]

local argv = table.concat(s.argv or {}, " ")
ok(argv:find("-p no:rerunfailures", 1, true) and argv:find("-p no:flaky", 1, true)
  and argv:find("-p no:cacheprovider", 1, true) and argv:find("--junitxml=" .. s.dir .. "/report/junit.xml", 1, true),
  "argv forces the plugin blocks and --junitxml=$TEST_REPORT: " .. argv)
ok(s.trust == "parsed", "trust=parsed, got " .. tostring(s.trust) .. " (" .. tostring(s.reason) .. ")")
ok(s.code == 1 and s.status == "fail", "exit 1 and status fail, got " .. tostring(s.code) .. " " .. tostring(s.status))
local ids = {}
for i, t in ipairs(s.tests or {}) do ids[i] = t.id .. "=" .. t.status end
-- Order is pytest's run order, which an installed ordering plugin (e.g.
-- pytest-randomly) may shuffle; the contract is one record per test.
table.sort(ids)
ok(table.concat(ids, ",") == "test_count::test_one=pass,test_count::test_two=fail",
  "exactly one record per test: " .. table.concat(ids, ","))
local n = attempts(s.dir .. "/out/attempts.txt")
ok(n.test_one == 1 and n.test_two == 1, "exactly one attempt per test (got " .. tostring(n.test_one) .. "/"
  .. tostring(n.test_two) .. ")")
ok(sys.stat(proj .. "/.pytest_cache") == nil, "no .pytest_cache written into the project")

-- With retries only the failed test runs again, in a process of its own. The
-- names are chosen to be picked by -k "test_flip" as well: one holds it, and
-- the module's name does, which every test in the file answers to.
do
  local rp = base .. "/rerun"
  assert(sys.mkdir_p(rp))
  write(rp .. "/test_flip.py", [[
import os
def test_flip():
    seen = os.path.join(os.path.dirname(__file__), "seen")
    first = not os.path.exists(seen)
    open(seen, "w").close()
    assert not first
def test_flip_other(): pass
def test_steady(): pass
]])
  local text = string.format('suite "r" { adapter = "pytest", cmd = { %q, "-m", "pytest" }, args = { "-q" }, retries = 2, '
    .. 'env = { PYTHONPATH = %q } }', PY, site)
  local plan = assert(testrun.plan(assert(testrun.load_source(text, { root = rp }))))
  local v, info = testrun.test(plan, { base = base .. "/runs", disk_floor = 0, mode = "gate", evidence = false,
                                       history = false, seed = 11 })
  ok(v.status == "inconclusive" and v.suites[1].rule == "flaky" and v.suites[1].flaky_level == "test",
    "rerun: flaky at test level, got " .. tostring(v.status) .. " " .. tostring(v.reasons[1]))
  ok(v.counts.tests.pass == 2 and v.counts.tests.flaky == 1, "rerun: the flaky test is not counted as a pass")
  local reruns = {}
  for l in (read(info.paths.jsonl) or ""):gmatch("[^\n]+") do
    local e = require("json").decode(l)
    if e.event == "rerun" then reruns[#reruns + 1] = e end
  end
  ok(#reruns == 1 and #reruns[1].ran == 1 and reruns[1].ran[1] == "test_flip::test_flip",
    "rerun: testlog.jsonl shows only the failed test ran again: "
    .. table.concat(reruns[1] and reruns[1].ran or {}, ","))
end

sys.rmtree(base)
io.write(string.format("testrun_adapter_pytest: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
