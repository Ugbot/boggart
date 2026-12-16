-- tests/testrun_adapters.lua -- adapters wave 1: exit, ctest, pytest, tap (BTEST-6).
--
-- Each adapter's parse(report, code) is checked against reports recorded from
-- the real tools (tests/fixtures/testrun/<tool>-<version>/, see its README):
-- the recorded report and exit code must give the expected per-test records
-- {id, status, ms}. Also pinned here:
--   * zero tests is no_tests or error, never pass; malformed JUnit is error;
--   * a report with rerun attempts (duplicate testcases, <rerunFailure>) is error;
--   * argv() forces the machine-output flags and refuses args that would undo
--     them or rerun tests behind the runner's back, in args and in cmd
--     (presets, scripts, response files, a refused flag passed as a value);
--     args it does not understand, a wrapper program or CTEST_*/PYTEST_ADDOPTS
--     in the env lower trust to exit_only with a reason;
--   * the ctest version gate (>= 3.21 for --output-junit) names its reason;
--   * trust: exit -> exit_only, a shell string -> shell, a parsed report -> parsed;
--   * testrun.run stamps trust and per-test records on an exit and a tap suite.
-- The real-tool runs are tests/testrun_adapter_ctest.lua and
-- tests/testrun_adapter_pytest.lua.
-- Run: boggart --eval tests/testrun_adapters.lua
local adapters = require("testrun.adapters")
local testrun = require("testrun")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local FIX = "tests/fixtures/testrun"
local function read(path)
  local f = assert(io.open(path, "rb"), "missing fixture " .. path)
  local s = f:read("a")
  f:close()
  return s
end

-- Records as "id=status" in report order, for compact comparison.
local function shape(res)
  local t = {}
  for i, r in ipairs(res.tests or {}) do t[i] = r.id .. "=" .. r.status end
  return table.concat(t, ",")
end

local function by_id(res, id)
  for _, r in ipairs(res.tests or {}) do if r.id == id then return r end end
end

-- ---- registry and trust -------------------------------------------------------------

for _, n in ipairs({ "exit", "ctest", "pytest", "tap" }) do
  local a = adapters.get(n)
  ok(a and type(a.argv) == "function" and type(a.parse) == "function", n .. ": registered with argv and parse")
end
ok(adapters.get("nextest") == nil, "an adapter not built yet is not registered")
ok(adapters.weakest("parsed", "shell") == "shell", "weakest(parsed, shell) = shell")
ok(adapters.weakest("exit_only", nil) == "exit_only", "weakest(exit_only, nil) = exit_only")
ok(adapters.weakest("parsed", "inferred") == "inferred", "inferred is the weakest trust")
ok(adapters.weakest("shell", "exit_only") == "shell", "shell is weaker than exit_only")

-- ---- exit -----------------------------------------------------------------------------

do
  local exit = adapters.get("exit")
  local r0 = exit.parse(nil, 0, { name = "lint" })
  ok(r0.status == "ok" and r0.trust == "exit_only" and shape(r0) == "lint=pass", "exit: code 0 -> one passing record, exit_only")
  ok(shape(exit.parse(nil, 1, { name = "lint" })) == "lint=fail", "exit: code 1 -> fail")
  ok(shape(exit.parse(nil, 77, { name = "lint" })) == "lint=skip", "exit: code 77 -> skip")
  ok(exit.trust == "exit_only", "exit: adapter trust is exit_only")
  local argv = exit.argv({ name = "x", argv = { "make", "${root}/lint" }, args = { "-k" } }, { vars = { root = "/r" } })
  ok(argv and argv[1] == "make" and argv[2] == "/r/lint" and argv[3] == "-k", "exit: argv is cmd + args, tokens expanded")
  local none, err = exit.argv({ name = "x" }, { vars = {} })
  ok(none == nil and err and err:find("cmd"), "exit: no cmd is an error naming cmd")
end

-- ---- ctest ----------------------------------------------------------------------------

do
  local ctest = adapters.get("ctest")
  local mixed = ctest.parse(read(FIX .. "/ctest-4.4.0/mixed.xml"), 8)
  ok(mixed.status == "ok" and mixed.trust == "parsed", "ctest mixed: parsed, trust=parsed")
  ok(shape(mixed) == "passes=pass,fails=fail,skips=skip,disabled_one=skip,needs_file=error",
    "ctest mixed: records " .. shape(mixed))
  local nf = by_id(mixed, "needs_file")
  ok(nf and nf.message and nf.message:find("Required Files Missing", 1, true), "ctest: Not Run is error with ctest's reason")
  ok(by_id(mixed, "passes").ms == 3, "ctest: ms from time= (0.00267 s -> 3 ms)")
  ok(mixed.counts.pass == 1 and mixed.counts.fail == 1 and mixed.counts.skip == 2 and mixed.counts.error == 1,
    "ctest mixed: counts")

  local pass = ctest.parse(read(FIX .. "/ctest-4.4.0/pass.xml"), 0)
  ok(pass.status == "ok" and shape(pass) == "alpha=pass,beta=pass", "ctest pass: two passing records")

  local zero = ctest.parse(read(FIX .. "/ctest-4.4.0/zero.xml"), 8)
  ok(zero.status == "no_tests" or zero.status == "error", "ctest zero tests: no_tests or error, never pass")
  ok(zero.status ~= "ok" and #zero.tests == 0, "ctest zero tests: no records")
  local zero0 = ctest.parse(read(FIX .. "/ctest-4.4.0/zero.xml"), 0)
  ok(zero0.status == "no_tests" or zero0.status == "error", "ctest zero tests with exit 0: still not ok")

  -- malformed JUnit: error, not pass
  local good = read(FIX .. "/ctest-4.4.0/pass.xml")
  local cases = {
    truncated = good:sub(1, #good - 40),
    unclosed_case = '<testsuite tests="1"><testcase name="a" status="run"></testsuite>',
    garbage = "Segmentation fault (core dumped)\n",
    empty = "",
    two_roots = '<testsuite tests="0"/><testsuite tests="0"/>',
    wrong_root = '<results><testcase name="a" status="run"/></results>',
    bad_attr = '<testsuite tests="1"><testcase name="a status="run"/></testsuite>',
    doctype = '<!DOCTYPE x [<!ENTITY e "boom">]><testsuite tests="1"><testcase name="&e;" status="run"/></testsuite>',
    stray_lt = '<testsuite tests="1"><testcase name="a" status="run"/> 1 < 2 </testsuite>',
  }
  for name, xml in pairs(cases) do
    local r = ctest.parse(xml, 0)
    ok(r.status == "error", "ctest malformed (" .. name .. "): error, got " .. tostring(r.status))
  end
  ok(ctest.parse(nil, 0).status == "error", "ctest: no report is error")
  local unknown = ctest.parse('<testsuite tests="1"><testcase name="a" status="weird"/></testsuite>', 0)
  ok(shape(unknown) == "a=error", "ctest: an unknown status is an error record")
  local gt = ctest.parse('<testsuite tests="1"><testcase name="a&gt;b" classname="x>y" status="run"/></testsuite>', 0)
  ok(gt.status == "ok" and shape(gt) == "a>b=pass", "ctest: '>' inside an attribute value parses")

  -- argv forces machine output
  local argv = ctest.argv({ name = "unit", args = { "--test-dir", "build", "-L", "quick" } },
    { vars = {}, report = "/run/report/junit.xml" })
  local s = table.concat(argv or {}, " ")
  ok(argv and argv[1] == "ctest", "ctest argv: defaults to ctest")
  ok(s:find("--no-tests=error", 1, true) and s:find("--output-junit /run/report/junit.xml", 1, true),
    "ctest argv: --no-tests=error --output-junit <report>: " .. s)
  ok(s:find("--test-dir build -L quick", 1, true), "ctest argv: suite args kept")
  local own = ctest.argv({ name = "unit", argv = { "/opt/cmake/bin/ctest" } }, { vars = {}, report = "/r.xml" })
  ok(own and own[1] == "/opt/cmake/bin/ctest", "ctest argv: a declared cmd is the base")
  for _, bad in ipairs({ { "--output-junit", "x.xml" }, { "--no-tests=ignore" }, { "--repeat", "until-pass:3" },
                         { "--repeat-until-fail", "2" }, { "--rerun-failed" } }) do
    local a, err = ctest.argv({ name = "unit", args = bad }, { vars = {}, report = "/r.xml" })
    ok(a == nil and err and err:find(bad[1], 1, true), "ctest argv refuses " .. bad[1])
  end
  -- The same flags written into cmd are refused too: cmd's flags are not a way
  -- around the args check.
  for _, bad in ipairs({ { "--repeat", "until-pass:3" }, { "--repeat=until-pass:3" }, { "--repeat-until-fail", "2" },
                         { "--rerun-failed" }, { "--output-junit", "x.xml" }, { "--no-tests=ignore" } }) do
    local cmd = { "ctest" }
    for _, b in ipairs(bad) do cmd[#cmd + 1] = b end
    local a, err = ctest.argv({ name = "unit", argv = cmd, args = { "--test-dir", "build" } }, { vars = {}, report = "/r.xml" })
    ok(a == nil and err and err:find("cmd argument 2 '" .. bad[1] .. "'", 1, true),
      "ctest argv refuses " .. bad[1] .. " in cmd: " .. tostring(err))
  end
  local tok, terr = ctest.argv({ name = "unit", argv = { "ctest", "--test-dir", "${root}/b" }, args = { "-L", "q" } },
    { vars = { root = "/p" }, report = "/r.xml" })
  ok(tok and table.concat(tok, " ") == "ctest --test-dir /p/b --no-tests=error --output-junit /r.xml -L q",
    "ctest argv: harmless flags in cmd still pass: " .. tostring(terr))
  local sh, sherr = ctest.argv({ name = "unit", argv = { "sh", "-c", "ctest" }, trust = "shell" }, { vars = {}, report = "/r.xml" })
  ok(sh == nil and sherr and sherr:find("shell"), "ctest argv: a shell-string cmd is refused")

  -- At trust=parsed the adapter owns the whole command line (review findings:
  -- flags in cmd, test presets). Every way of repeating a flake is refused,
  -- in args and in cmd, before ctest starts.
  local R = { vars = {}, report = "/r.xml" }
  local smuggle = {
    { "--preset", "ci" }, { "--preset=ci" }, { "--test-preset=ci" }, { "--list-presets" },
    { "--repeat", "until-pass:3" }, { "--repeat=until-pass:3" }, { "--repeat-until-fail", "3" },
    { "--repeat-until-fail=3" }, { "--rerun-failed" }, { "-S", "run.cmake" }, { "-SP", "run.cmake" },
    { "-D", "Experimental" }, { "-DExperimentalTest" }, { "-T", "Test" }, { "-M", "Nightly" },
    { "--dashboard", "Experimental" }, { "-F" }, { "--build-and-test", "a", "b" }, { "@flags.rsp" },
    -- a value-taking option cannot carry a refused flag as its "value"
    { "-R", "--repeat", "until-pass:3" }, { "-L", "--preset=ci" },
    { "-j", "--repeat", "until-pass:3" },
  }
  for _, bad in ipairs(smuggle) do
    local a, err = ctest.argv({ name = "unit", args = bad }, R)
    ok(a == nil and err and err:find("is refused", 1, true), "ctest argv refuses args " .. table.concat(bad, " ")
      .. ": " .. tostring(err))
    local cmd = { "ctest" }
    for _, b in ipairs(bad) do cmd[#cmd + 1] = b end
    local c, cerr = ctest.argv({ name = "unit", argv = cmd }, R)
    ok(c == nil and cerr and cerr:find("cmd argument", 1, true) and cerr:find("is refused", 1, true),
      "ctest argv refuses cmd " .. table.concat(bad, " ") .. ": " .. tostring(cerr))
  end
  local dangling, derr = ctest.argv({ name = "unit", argv = { "ctest", "-R" } }, R)
  ok(dangling == nil and derr and derr:find("needs a value", 1, true),
    "ctest argv: a value option at the end of cmd would swallow a forced flag: " .. tostring(derr))
  -- Understood options give no note: trust stays parsed.
  local good = { "-j", "4", "-j8", "--parallel=2", "--parallel", "-R", "a|b", "--tests-regex=x", "-E", "slow",
                 "-L", "quick", "-LE", "net", "-U", "-C", "Debug", "--build-config=Release", "--test-dir", "b",
                 "-I", "1,5", "--timeout", "60", "--schedule-random", "-VV", "-Q", "--no-label-summary" }
  local ga, gerr, gnote = ctest.argv({ name = "unit", args = good }, R)
  ok(ga and gnote == nil, "ctest argv: understood options keep trust parsed: "
    .. tostring(gerr) .. " " .. table.concat(gnote and gnote.reasons or {}, "; "))
  local own2, _, own2note = ctest.argv({ name = "unit", argv = { "/opt/cmake/bin/ctest.exe", "-j" } }, R)
  ok(own2 and own2note == nil, "ctest argv: ctest by path (and .exe) is ctest")
  -- Anything else is not vouched for: the suite may run, at exit_only, saying why.
  for _, odd in ipairs({ { "--output-on-failure" }, { "-N" }, { "--stop-on-failure" }, { "-Rfoo" },
                         { "--fixture-exclude-setup", "db" }, { "stray" }, { "--tests-regex" } }) do
    local a, err, note = ctest.argv({ name = "unit", args = odd }, R)
    if odd[1] == "--tests-regex" then
      ok(a == nil and err and err:find("needs a value", 1, true), "ctest argv: a value option at the end of args")
    else
      ok(a and note and note.trust == "exit_only" and note.reasons[1]:find(odd[1], 1, true),
        "ctest argv: " .. odd[1] .. " lowers trust to exit_only naming it: "
        .. tostring(err) .. " " .. table.concat(note and note.reasons or {}, "; "))
    end
  end
  local wa, _, wnote = ctest.argv({ name = "unit", argv = { "./run-ctest.sh" } }, R)
  ok(wa and wnote and wnote.trust == "exit_only" and wnote.reasons[1]:find("run-ctest.sh", 1, true),
    "ctest argv: a wrapper program lowers trust to exit_only")
  local ea, _, enote = ctest.argv({ name = "unit" },
    { vars = {}, report = "/r.xml", env = { PATH = "/bin", CTEST_OUTPUT_ON_FAILURE = "1" } })
  ok(ea and enote and enote.reasons[1]:find("CTEST_OUTPUT_ON_FAILURE", 1, true),
    "ctest argv: a CTEST_* variable in the child env lowers trust")
  local pa, _, pnote = ctest.argv({ name = "unit" }, { vars = {}, report = "/r.xml", env = { PATH = "/bin" } })
  ok(pa and pnote == nil, "ctest argv: a plain env keeps trust parsed")

  -- version gate
  ok(ctest.check_version("ctest version 4.4.0\n\nCMake suite maintained...") == true, "ctest 4.4.0 accepted")
  ok(ctest.check_version("ctest version 3.21.0") == true, "ctest 3.21.0 accepted")
  local v, why = ctest.check_version("ctest version 3.20.5")
  ok(v == nil and why and why:find("3.20.5", 1, true) and why:find("3.21", 1, true), "ctest 3.20.5 refused, naming both versions")
  local v2, why2 = ctest.check_version("not a version")
  ok(v2 == nil and why2, "ctest: unreadable version refused")
end

-- ---- pytest ---------------------------------------------------------------------------

do
  local pytest = adapters.get("pytest")
  local mixed = pytest.parse(read(FIX .. "/pytest-8.4.2/mixed.xml"), 1)
  ok(mixed.status == "ok" and mixed.trust == "parsed", "pytest mixed: parsed, trust=parsed")
  ok(shape(mixed) == "test_mix::test_ok=pass,test_mix::test_bad=fail,test_mix::test_skipped=skip,"
    .. "test_mix::test_setup_error=error,test_mix::test_xfail=skip,test_mix::test_param[1]=pass,"
    .. "test_mix::test_param[2]=pass", "pytest mixed: records " .. shape(mixed))
  ok(by_id(mixed, "test_mix::test_xfail").xfail == true, "pytest: xfail is marked")

  local zero = pytest.parse(read(FIX .. "/pytest-8.4.2/zero.xml"), 5)
  ok(zero.status == "no_tests", "pytest: exit 5 with an empty report is no_tests")
  ok(pytest.parse(read(FIX .. "/pytest-8.4.2/zero.xml"), 0).status ~= "ok", "pytest: an empty report is never ok")
  for code, what in pairs({ [2] = "interrupted", [3] = "internal", [4] = "usage" }) do
    local r = pytest.parse(read(FIX .. "/pytest-8.4.2/mixed.xml"), code)
    ok(r.status == "error" and r.reason:find(what, 1, true), "pytest exit " .. code .. " is error (" .. what .. ")")
  end
  ok(pytest.parse(nil, 1).status == "error", "pytest: no report is error")

  -- rerun attempts in the report: error
  local rr = pytest.parse(read(FIX .. "/pytest-8.4.2/rerun_plugin.xml"), 1)
  ok(rr.status == "error" and rr.reason:find("more than once", 1, true), "pytest: repeated testcases are error: " .. tostring(rr.reason))
  local blocked = pytest.parse(read(FIX .. "/pytest-8.4.2/rerun_blocked.xml"), 1)
  ok(blocked.status == "ok" and shape(blocked) == "test_count::test_one=pass,test_count::test_two=fail",
    "pytest: the blocked-plugin report has one record per test")
  local rerunel = pytest.parse('<testsuites><testsuite tests="1"><testcase classname="t" name="a" time="0.1">'
    .. '<rerunFailure message="x">boom</rerunFailure></testcase></testsuite></testsuites>', 0)
  ok(rerunel.status == "error" and rerunel.reason:find("rerun", 1, true), "pytest: a <rerunFailure> entry is error")
  local flakyel = pytest.parse('<testsuites><testsuite tests="1"><testcase classname="t" name="a" time="0.1">'
    .. '<flakyError message="x"/></testcase></testsuite></testsuites>', 0)
  ok(flakyel.status == "error", "pytest: a <flakyError> entry is error")

  local argv = pytest.argv({ name = "py", args = { "tests", "-x" } }, { vars = {}, report = "/run/report/junit.xml" })
  local s = table.concat(argv or {}, " ")
  ok(s:find("^python3 %-m pytest "), "pytest argv: defaults to python3 -m pytest: " .. s)
  ok(s:find("--junitxml=/run/report/junit.xml", 1, true) and s:find("-p no:cacheprovider", 1, true)
    and s:find("-p no:rerunfailures", 1, true) and s:find("-p no:flaky", 1, true), "pytest argv: forced flags")
  ok(s:find("tests %-x$"), "pytest argv: suite args last")
  for _, bad in ipairs({ { "--reruns", "2" }, { "--reruns=2" }, { "--lf" }, { "--last-failed" }, { "--ff" },
                         { "--junitxml=x.xml" }, { "--junit-xml", "x" }, { "-p", "rerunfailures" }, { "-prerunfailures" },
                         { "--sw" } }) do
    local a, err = pytest.argv({ name = "py", args = bad }, { vars = {}, report = "/r.xml" })
    ok(a == nil and err, "pytest argv refuses " .. table.concat(bad, " "))
  end
  for _, bad in ipairs({ { "--lf" }, { "--reruns", "2" }, { "--reruns=2" }, { "-p", "rerunfailures" }, { "-pflaky" },
                         { "-p", "cacheprovider" }, { "--junitxml=x.xml" }, { "--sw" } }) do
    local cmd = { "python3", "-m", "pytest" }
    for _, b in ipairs(bad) do cmd[#cmd + 1] = b end
    local a, err = pytest.argv({ name = "py", argv = cmd, args = { "tests" } }, { vars = {}, report = "/r.xml" })
    ok(a == nil and err and err:find("cmd argument 4", 1, true),
      "pytest argv refuses " .. table.concat(bad, " ") .. " in cmd: " .. tostring(err))
  end
  local pok = pytest.argv({ name = "py", argv = { "python3", "-m", "pytest", "-q" } }, { vars = {}, report = "/r.xml" })
  ok(pok and pok[4] == "-q", "pytest argv: harmless flags in cmd still pass")
  local rf, rferr = pytest.argv({ name = "py", args = { "@args.txt" } }, { vars = {}, report = "/r.xml" })
  ok(rf == nil and rferr and rferr:find("response file", 1, true), "pytest argv refuses an @file argument file")
  for _, k in ipairs({ "PYTEST_ADDOPTS", "PYTEST_PLUGINS" }) do
    local a, _, note = pytest.argv({ name = "py" }, { vars = {}, report = "/r.xml", env = { [k] = "x" } })
    ok(a and note and note.trust == "exit_only" and note.reasons[1]:find(k, 1, true),
      "pytest argv: " .. k .. " in the child env lowers trust to exit_only")
  end
  ok(pytest.env and pytest.env.PYTHONDONTWRITEBYTECODE == "1", "pytest: PYTHONDONTWRITEBYTECODE=1 by default")
end

-- ---- tap ------------------------------------------------------------------------------

do
  local tap = adapters.get("tap")
  local mixed = tap.parse(read(FIX .. "/tap13/mixed.tap"), 1)
  ok(mixed.status == "ok" and mixed.trust == "parsed", "tap mixed: parsed")
  ok(shape(mixed) == "adds=pass,subtracts=fail,network=skip,unicode=skip,parses=pass,6=pass",
    "tap mixed: records " .. shape(mixed))
  ok(by_id(mixed, "unicode").todo and by_id(mixed, "parses").todo, "tap: TODO marked")
  local last = tap.parse(read(FIX .. "/tap13/plan_last.tap"), 0)
  ok(last.status == "ok" and shape(last) == "first=pass,second=pass", "tap: plan at the end, no numbers, noise ignored")
  local zero = tap.parse(read(FIX .. "/tap13/zero.tap"), 0)
  ok(zero.status == "no_tests", "tap: 1..0 is no_tests")
  local short = tap.parse(read(FIX .. "/tap13/short.tap"), 0)
  ok(short.status == "error" and short.reason:find("planned 3", 1, true), "tap: fewer tests than planned is error")
  ok(tap.parse(read(FIX .. "/tap13/bail.tap"), 1).status == "error", "tap: Bail out! is error")
  ok(tap.parse(read(FIX .. "/tap13/noplan.tap"), 0).status == "error", "tap: no plan is error")
  ok(tap.parse(read(FIX .. "/tap13/dup.tap"), 0).status == "error", "tap: a repeated test number is error")
  ok(tap.parse("", 0).status == "error", "tap: empty output is error")
  ok(tap.parse(nil, 0).status == "error", "tap: no output is error")
  ok(tap.parse("1..2\nok 1\nok 2\n1..2\n", 0).status == "error", "tap: two plans is error")
  ok(tap.parse("1..1\nok 3\n", 0).status == "error", "tap: a number outside the plan is error")
  ok(tap.report == "log", "tap: reads the step's output")
  local argv, err = tap.argv({ name = "t" }, { vars = {} })
  ok(argv == nil and err and err:find("cmd"), "tap: needs a cmd")
end

-- ---- through testrun.run: trust and records on the step ------------------------------

local caps = sys.caps()
if caps.shell_kind ~= "cmd" then
  local base = sys.tmpdir() .. "/bog_tradapt_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
  assert(sys.mkdir_p(base .. "/proj"))
  local fixture = sys.cwd() .. "/" .. FIX .. "/tap13/mixed.tap"
  local src = string.format([[
suite "argv"  { adapter = "exit", cmd = { "true" } }
suite "shell" { adapter = "exit", cmd = "exit 0" }
suite "tap"   { adapter = "tap", cmd = { "cat", %q } }
suite "tapsh" { adapter = "tap", cmd = "printf '1..1\nok 1 - x\n'" }
suite "bad"   { adapter = "tap", cmd = { "true" } }
]], fixture)
  local m = assert(testrun.load_source(src, { root = base .. "/proj" }))
  local p = assert(testrun.plan(m))
  local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0, jobs = 2 })
  local S = {}
  for _, s in ipairs(res.suites) do S[s.name] = s end
  ok(res.status == "ok", "run ok: " .. tostring(res.reason))
  ok(S.argv.status == "pass" and S.argv.trust == "exit_only", "run: exit suite with argv stamped exit_only, got "
    .. tostring(S.argv.trust))
  ok(S.argv.tests and #S.argv.tests == 1 and S.argv.tests[1].id == "argv", "run: exit suite has one record")
  ok(S.shell.status == "pass" and S.shell.trust == "shell", "run: exit suite with a shell string stamped shell")
  ok(S.tap.trust == "parsed" and shape(S.tap) == "adds=pass,subtracts=fail,network=skip,unicode=skip,parses=pass,6=pass",
    "run: tap suite parsed from its output: " .. shape(S.tap))
  ok(S.tap.counts and S.tap.counts.fail == 1, "run: tap counts on the step")
  ok(S.tapsh.trust == "shell" and S.tapsh.status == "pass", "run: tap via a shell string is trust=shell")
  ok(S.bad.status == "error" and S.bad.reason and S.bad.reason:find("plan", 1, true),
    "run: a tap suite with no TAP is error, not pass: " .. tostring(S.bad.status) .. " " .. tostring(S.bad.reason))
  sys.rmtree(base)
end

-- plan: tap without a cmd is a plan error, like exit
do
  local m = assert(testrun.load_source('suite "t" { adapter = "tap" }', { root = "/tmp" }))
  local p, err = testrun.plan(m)
  ok(p == nil and err and err:find("tap", 1, true), "plan: a tap suite without cmd is an error")
end

io.write(string.format("testrun_adapters: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
