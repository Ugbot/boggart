-- tests/testrun_adapter_ctest.lua -- the ctest adapter against the real ctest (BTEST-6).
--
-- Configures tests/fixtures/testrun/ctest_project (pass, fail, skip 77,
-- disabled, Not Run) and ctest_empty (no tests) in a scratch directory and runs
-- them through testrun.run with adapter = "ctest":
--   * the mixed project is stamped trust=parsed with one record per test, and
--     the Not Run test is an error record;
--   * the empty project is no_tests or error, never pass;
--   * a ctest that reports version 3.20 makes its suite infra, naming 3.21;
--   * a flake (fails once, then passes) is a fail on a plain run, and putting
--     ctest's --repeat until-pass in the suite's cmd is refused before ctest
--     starts, never a pass;
--   * the command line is testrun's at trust=parsed: a CTest test preset
--     with execution.repeat until-pass, --repeat smuggled as -R's value, a
--     wrapper program that adds --repeat, and an option testrun does not know
--     never give a flake a pass at trust=parsed;
--   * when the installed ctest is a version with recorded fixtures, the live
--     report parses to the same records as the recorded one.
-- Needs cmake and ctest (BOGGART_TEST_CMAKE / BOGGART_TEST_CTEST, else PATH);
-- exits 77 without them, and on Windows.
-- Run: boggart --eval tests/testrun_adapter_ctest.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_adapter_ctest: skipped (POSIX-only fixture)\n")
  os.exit(77)
end

local proc = require("proc")
local testrun = require("testrun")
local adapters = require("testrun.adapters")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local function which(name)
  local r = proc.run{ argv = { "sh", "-c", 'command -v "$1"', "sh", name }, timeout_s = 10 }
  local p = r.code == 0 and (r.out or ""):match("^%s*(.-)%s*$") or nil
  return p ~= "" and p or nil
end

local CTEST = os.getenv("BOGGART_TEST_CTEST") or which("ctest")
local CMAKE = os.getenv("BOGGART_TEST_CMAKE") or which("cmake")
if not CTEST or not CMAKE or sys.stat(CTEST) ~= "file" then
  io.write("testrun_adapter_ctest: skipped (no ctest/cmake)\n")
  os.exit(77)
end

local src = sys.cwd() .. "/tests/fixtures/testrun"
local base = sys.tmpdir() .. "/bog_tractest_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base .. "/proj"))

local function configure(name)
  local b = base .. "/" .. name
  local r = proc.run{ argv = { CMAKE, "-S", src .. "/" .. name, "-B", b }, timeout_s = 120 }
  assert(r.code == 0, "configure " .. name .. ": " .. tostring(r.out))
  return b
end
local b_mixed, b_empty = configure("ctest_project"), configure("ctest_empty")
-- Two build dirs of the flaky project, so each suite sees the test's first run.
local function configure_as(name, dir)
  local b = base .. "/" .. dir
  local r = proc.run{ argv = { CMAKE, "-S", src .. "/" .. name, "-B", b }, timeout_s = 120 }
  assert(r.code == 0, "configure " .. dir .. ": " .. tostring(r.out))
  return b
end
local b_flaky_plain, b_flaky_cmd = configure_as("ctest_flaky", "flaky_plain"), configure_as("ctest_flaky", "flaky_cmd")

-- A ctest that is too old for --output-junit.
local old = base .. "/old-ctest"
do
  local f = assert(io.open(old, "w"))
  f:write("#!/bin/sh\necho 'ctest version 3.20.0'\nexit 0\n")
  f:close()
  sys.chmod(old, 493)
end

local manifest = string.format([[
suite "mixed" { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q } }
suite "empty" { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q } }
suite "old"   { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q } }
suite "flaky_plain" { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q } }
suite "flaky_cmd" { adapter = "ctest", cmd = { %q, "--repeat", "until-pass:3" }, args = { "--test-dir", %q } }
]], CTEST, b_mixed, CTEST, b_empty, old, b_mixed, CTEST, b_flaky_plain, CTEST, b_flaky_cmd)
local m = assert(testrun.load_source(manifest, { root = base .. "/proj" }))
local p = assert(testrun.plan(m))
local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0 })
ok(res.status == "ok", "run ok: " .. tostring(res.reason))
local S = {}
for _, s in ipairs(res.suites) do S[s.name] = s end

local function shape(r)
  local t = {}
  for i, x in ipairs(r.tests or {}) do t[i] = x.id .. "=" .. x.status end
  return table.concat(t, ",")
end

local argv = table.concat(S.mixed.argv or {}, " ")
ok(argv:find("--no-tests=error", 1, true) and argv:find("--output-junit " .. S.mixed.dir .. "/report/junit.xml", 1, true),
  "mixed: argv forces --no-tests=error --output-junit $TEST_REPORT: " .. argv)
ok(S.mixed.trust == "parsed", "mixed: trust=parsed, got " .. tostring(S.mixed.trust))
ok(S.mixed.code == 8 and S.mixed.status == "fail", "mixed: exit 8 and status fail, got "
  .. tostring(S.mixed.code) .. " " .. tostring(S.mixed.status) .. " " .. tostring(S.mixed.reason))
ok(shape(S.mixed) == "passes=pass,fails=fail,skips=skip,disabled_one=skip,needs_file=error",
  "mixed: records " .. shape(S.mixed))

ok(S.empty.status == "no_tests" or S.empty.status == "error", "empty: no_tests or error, got " .. tostring(S.empty.status))
ok(S.empty.status ~= "pass", "empty: never pass")

ok(S.old.status == "infra" and tostring(S.old.reason):find("3.20.0", 1, true)
  and tostring(S.old.reason):find("3.21", 1, true), "old ctest: infra naming the versions: " .. tostring(S.old.reason))
ok(S.old.dir and sys.stat(S.old.dir .. "/home") == nil and sys.stat(S.old.dir .. "/tmp") == nil,
  "old ctest: the suite that never started leaves no home or tmp")

ok(S.flaky_plain.status == "fail" and shape(S.flaky_plain) == "flaky=fail",
  "flaky plain: the first run fails, got " .. tostring(S.flaky_plain.status) .. " " .. shape(S.flaky_plain))
ok(S.flaky_cmd.status ~= "pass" and S.flaky_cmd.status ~= "ok", "flaky with --repeat in cmd: never pass, got "
  .. tostring(S.flaky_cmd.status))
ok(tostring(S.flaky_cmd.reason):find("cmd argument 2 '--repeat'", 1, true),
  "flaky with --repeat in cmd: refused naming the cmd argument: " .. tostring(S.flaky_cmd.reason))
ok(S.flaky_cmd.code == nil and sys.stat(b_flaky_cmd .. "/flaky.seen") == nil,
  "flaky with --repeat in cmd: ctest never started")

-- ---- the command line belongs to testrun at trust=parsed -----------------------
-- With retries the runner reruns the failed test alone, never the suite.
do
  local b = configure_as("ctest_flaky", "flaky_rerun")
  local f = assert(io.open(b .. "/CTestTestfile.cmake", "ab"))
  f:write('add_test(steady "true")\nadd_test(flaky_not "true")\n')
  f:close()
  local text = string.format('suite "f" { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q }, retries = 2 }',
    CTEST, b)
  local plan = assert(testrun.plan(assert(testrun.load_source(text, { root = base .. "/proj" }))))
  local v, info = testrun.test(plan, { base = base .. "/runs", disk_floor = 0, mode = "gate", evidence = false,
                                       history = false })
  ok(v.status == "inconclusive" and v.exit_code == 2 and v.suites[1].rule == "flaky",
    "rerun: a flake makes the gate inconclusive, got " .. tostring(v.status) .. " " .. tostring(v.reasons[1]))
  ok(v.counts.tests.pass == 2 and v.counts.tests.flaky == 1, "rerun: the flaky test is not counted as a pass")
  local reruns = {}
  local lf = assert(io.open(info.paths.jsonl, "rb"))
  for l in lf:lines() do
    local e = require("json").decode(l)
    if e.event == "rerun" then reruns[#reruns + 1] = e end
  end
  lf:close()
  ok(#reruns == 1 and reruns[1].test == "flaky" and #reruns[1].ran == 1 and reruns[1].ran[1] == "flaky"
    and reruns[1].status == "pass", "rerun: testlog.jsonl shows only the failed test ran again")
end

-- Every way the reviewers found to let a flake pass at trust=parsed, plus test
-- presets. Each suite runs on its own fresh build of the flaky project, so a
-- hidden rerun would turn the first-run failure into a pass.
--   * cmd and args flags: --repeat until-pass in cmd, and smuggled as -R's value;
--   * a CTest test preset whose execution.repeat is until-pass (--preset and
--     --preset=), from the preset project as the suite's root;
--   * a wrapper program that adds --repeat itself: runs, but never at parsed;
--   * an option testrun does not know (--output-on-failure): runs at exit_only.
local function never_parsed_pass(s, what)
  ok(not (s.status == "pass" and s.trust == "parsed"), what .. ": a flake never passes at trust=parsed, got "
    .. tostring(s.status) .. "/" .. tostring(s.trust))
end

local preset_src = base .. "/preset_src"
assert(sys.mkdir_p(preset_src))
do
  local f = assert(io.open(src .. "/ctest_flaky/CMakeLists.txt", "rb"))
  local cml = f:read("a")
  f:close()
  local w = assert(io.open(preset_src .. "/CMakeLists.txt", "wb"))
  w:write(cml)
  w:close()
  local presets = assert(io.open(preset_src .. "/CMakePresets.json", "wb"))
  presets:write([[{ "version": 6,
  "configurePresets": [ { "name": "dev", "binaryDir": "${sourceDir}/build-${presetName}" },
                        { "name": "dev2", "binaryDir": "${sourceDir}/build-${presetName}" },
                        { "name": "dev3", "binaryDir": "${sourceDir}/build-${presetName}" } ],
  "testPresets": [
    { "name": "hide",  "configurePreset": "dev",  "execution": { "repeat": { "mode": "until-pass", "count": 3 } } },
    { "name": "hide2", "configurePreset": "dev2", "execution": { "repeat": { "mode": "until-pass", "count": 3 } } },
    { "name": "hide3", "configurePreset": "dev3", "execution": { "repeat": { "mode": "until-pass", "count": 3 } } } ] }
]])
  presets:close()
  for _, cp in ipairs({ "dev", "dev2", "dev3" }) do
    local r = proc.run{ argv = { CMAKE, "--preset", cp }, cwd = preset_src, timeout_s = 120 }
    assert(r.code == 0, "configure preset " .. cp .. ": " .. tostring(r.out))
  end
end
-- Control: the preset really does hide the flake when ctest runs it directly.
local ctl = proc.run{ argv = { CTEST, "--preset", "hide3" }, cwd = preset_src, timeout_s = 120 }
ok(ctl.code == 0, "control: ctest --preset with execution.repeat until-pass hides the flake (exit "
  .. tostring(ctl.code) .. ")")

local b_smuggle = configure_as("ctest_flaky", "flaky_smuggle")
local b_wrap = configure_as("ctest_flaky", "flaky_wrap")
local b_odd = configure_as("ctest_flaky", "flaky_odd")
local wrap = base .. "/run-tests"
do
  local f = assert(io.open(wrap, "w"))
  f:write(string.format('#!/bin/sh\nexec %q --repeat until-pass:3 "$@"\n', CTEST))
  f:close()
  sys.chmod(wrap, 493)
end

local pm = string.format([[
suite "preset_cmd"  { adapter = "ctest", cmd = { %q, "--preset", "hide" } }
suite "preset_args" { adapter = "ctest", cmd = { %q }, args = { "--preset=hide2" } }
suite "smuggle"     { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q, "-R", "--repeat", "until-pass:3" } }
suite "wrapper"     { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q } }
suite "odd"         { adapter = "ctest", cmd = { %q }, args = { "--test-dir", %q, "--output-on-failure" } }
]], CTEST, CTEST, CTEST, b_smuggle, wrap, b_wrap, CTEST, b_odd)
local pmm = assert(testrun.load_source(pm, { root = preset_src }))
local pres = testrun.run(assert(testrun.plan(pmm)), { base = base .. "/runs2", disk_floor = 0 })
ok(pres.status == "ok", "preset run ok: " .. tostring(pres.reason))
local P = {}
for _, s in ipairs(pres.suites) do P[s.name] = s end

for _, n in ipairs({ "preset_cmd", "preset_args" }) do
  never_parsed_pass(P[n], n)
  ok(P[n].status == "error" and tostring(P[n].reason):find("preset", 1, true) and P[n].code == nil,
    n .. ": refused before ctest starts, naming the preset: " .. tostring(P[n].status) .. " " .. tostring(P[n].reason))
end
ok(sys.stat(preset_src .. "/build-dev/flaky.seen") == nil and sys.stat(preset_src .. "/build-dev2/flaky.seen") == nil,
  "presets: the flaky test never ran")

never_parsed_pass(P.smuggle, "smuggle")
ok(P.smuggle.status == "error" and tostring(P.smuggle.reason):find("'--repeat'", 1, true)
  and sys.stat(b_smuggle .. "/flaky.seen") == nil,
  "-R --repeat: --repeat is read as a flag and refused before ctest starts: " .. tostring(P.smuggle.reason))

never_parsed_pass(P.wrapper, "wrapper")
ok(P.wrapper.trust == "exit_only" and P.wrapper.trust_reasons
  and tostring(P.wrapper.trust_reasons[1]):find("run-tests", 1, true),
  "wrapper: runs at exit_only, naming the program: " .. tostring(P.wrapper.trust) .. " "
  .. table.concat(P.wrapper.trust_reasons or {}, "; "))

never_parsed_pass(P.odd, "odd")
ok(P.odd.trust == "exit_only" and P.odd.trust_reasons
  and tostring(P.odd.trust_reasons[1]):find("--output-on-failure", 1, true),
  "unknown option: runs at exit_only, naming it: " .. tostring(P.odd.trust) .. " "
  .. table.concat(P.odd.trust_reasons or {}, "; "))
ok(#(P.odd.tests or {}) == 1, "unknown option: per-test records are still read")

-- The live report against the recorded fixture for this ctest version.
local vr = proc.run{ argv = { CTEST, "--version" }, timeout_s = 10 }
local version = (vr.out or ""):match("ctest version ([%d%.]+)")
local fixture = version and src .. "/ctest-" .. version .. "/mixed.xml"
if fixture and sys.stat(fixture) == "file" then
  local f = assert(io.open(fixture, "rb"))
  local recorded = adapters.get("ctest").parse(f:read("a"), 8)
  f:close()
  ok(shape(recorded) == shape(S.mixed), "ctest " .. version .. ": live records match the recorded fixture")
else
  io.write("testrun_adapter_ctest: no recorded fixtures for ctest ", tostring(version),
    "; record them under tests/fixtures/testrun/ctest-<version>/\n")
end

sys.rmtree(base)
io.write(string.format("testrun_adapter_ctest: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
