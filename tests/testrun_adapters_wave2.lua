-- tests/testrun_adapters_wave2.lua -- adapters wave 2: go, nextest, cargo,
-- vitest, jest, busted (BTEST-15).
--
-- Each parsing adapter's parse() is checked against the fixtures in
-- tests/fixtures/testrun/<tool>-<version>/ (see its README: go's are
-- recorded, the others written to the documented shape) for pass, fail, skip
-- and no tests, plus the ways a report cannot be believed (a test run twice,
-- retry entries, no report). argv() forces the machine-output flags and
-- refuses the args that would undo them or rerun tests. Through testrun.run:
--   * nextest's report is found under the store dir of the config argv()
--     wrote (a stand-in program plays nextest);
--   * jest's JEST_JUNIT_OUTPUT_FILE is expanded to the step's report;
--   * plain cargo test is stamped exit_only, and a profile with
--     require_trust = "parsed" makes its pass inconclusive.
-- The real go run is tests/testrun_adapter_go.lua.
-- Run: boggart --eval tests/testrun_adapters_wave2.lua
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
local function shape(res)
  local t = {}
  for i, r in ipairs(res.tests or {}) do t[i] = r.id .. "=" .. r.status end
  return table.concat(t, ",")
end
local function by_id(res, id)
  for _, r in ipairs(res.tests or {}) do if r.id == id then return r end end
end

for _, n in ipairs({ "go", "nextest", "cargo", "vitest", "jest", "busted" }) do
  local a = adapters.get(n)
  ok(a and type(a.argv) == "function" and type(a.parse) == "function", n .. ": registered with argv and parse")
end

-- ---- go -------------------------------------------------------------------------------

do
  local go = adapters.get("go")
  local P = "example.com/fixture/calc::"
  local mixed = go.parse(read(FIX .. "/go-1.26.5/mixed.jsonl"), 1)
  ok(mixed.status == "ok" and mixed.trust == "parsed", "go mixed: parsed")
  ok(shape(mixed) == P .. "TestAdd=pass," .. P .. "TestBroken=fail," .. P .. "TestSkipped=skip," .. P
    .. "TestTable=pass," .. P .. "TestTable/zero=pass," .. P .. "TestTable/one=pass",
    "go mixed: records " .. shape(mixed))
  ok(mixed.counts.pass == 4 and mixed.counts.fail == 1 and mixed.counts.skip == 1, "go mixed: counts")
  ok(by_id(mixed, P .. "TestAdd").ms == 0, "go: elapsed in ms")
  local pass = go.parse(read(FIX .. "/go-1.26.5/pass.jsonl"), 0)
  ok(pass.status == "ok" and pass.counts.fail == 0 and pass.counts.pass == 4, "go pass: all pass")
  local zero = go.parse(read(FIX .. "/go-1.26.5/zero.jsonl"), 0)
  ok(zero.status == "no_tests", "go: a package with no test files is no_tests")
  local bf = go.parse(read(FIX .. "/go-1.26.5/buildfail.jsonl"), 1)
  ok(bf.status == "ok" and shape(bf) == "example.com/buildfail::(build)=error",
    "go: a build failure is an error record: " .. shape(bf))
  ok(go.parse(nil, 1).status == "error", "go: no output is error")
  ok(go.parse("go: cannot find main module\n", 1).status == "error", "go: no events is error")
  local twice = read(FIX .. "/go-1.26.5/pass.jsonl")
  twice = twice .. '{"Action":"pass","Package":"example.com/fixture/calc","Test":"TestAdd","Elapsed":0}\n'
  ok(go.parse(twice, 0).status == "error", "go: a test reported twice is error")
  local cut = '{"Action":"run","Package":"p","Test":"TestHang"}\n'
  local hang = go.parse(cut, 2)
  ok(shape(hang) == "p::TestHang=error", "go: a test that never finished is an error record")
  ok(go.parse(read(FIX .. "/go-1.26.5/pass.jsonl"), 0, nil, { truncated = true }).status == "error",
    "go: truncated output is error")

  local argv = go.argv({ name = "g" }, { vars = {} })
  ok(argv and table.concat(argv, " ") == "go test -json -count=1 ./...", "go argv: forced flags, ./... by default")
  argv = go.argv({ name = "g", args = { "-run", "TestAdd", "./calc" } }, { vars = {} })
  ok(argv and table.concat(argv, " ") == "go test -json -count=1 -run TestAdd ./calc", "go argv: args after the forced flags")
  local none, err = go.argv({ name = "g", args = { "-count=3" } }, { vars = {} })
  ok(none == nil and err:find("-count=3", 1, true), "go argv: -count refused")
  none, err = go.argv({ name = "g", argv = { "go", "test", "-failfast" } }, { vars = {} })
  ok(none == nil and err:find("failfast", 1, true), "go argv: -failfast in cmd refused")
  none, err = go.argv({ name = "g", argv = { "go", "vet" } }, { vars = {} })
  ok(none == nil and err:find("go test", 1, true), "go argv: cmd must be go test")
  local _, _, note = go.argv({ name = "g" }, { vars = {}, env = { GOFLAGS = "-count=5" } })
  ok(note and note.trust == "exit_only" and note.reasons[1]:find("GOFLAGS", 1, true), "go argv: GOFLAGS lowers trust")
end

-- ---- nextest --------------------------------------------------------------------------

do
  local nx = adapters.get("nextest")
  local mixed = nx.parse(read(FIX .. "/nextest-0.9.154/mixed.xml"), 100)
  ok(mixed.status == "ok" and mixed.trust == "parsed", "nextest mixed: parsed")
  local function st(id) local t = by_id(mixed, id); return t and t.status end
  ok(#mixed.tests == 6 and st("fixture::tests::adds") == "pass" and st("fixture::tests::broken") == "fail"
    and st("fixture::tests::table::zero") == "pass" and st("fixture::tests::sometimes") == "pass"
    and st("fixture::integration::round_trip") == "pass", "nextest mixed: records " .. shape(mixed))
  ok(st("fixture::tests::later") == "skip", "nextest mixed: an ignored test is a skip")
  ok((by_id(mixed, "fixture::tests::broken").ms or 0) > 0, "nextest: time in ms")
  local pass = nx.parse(read(FIX .. "/nextest-0.9.154/pass.xml"), 0)
  ok(pass.status == "ok" and pass.counts.pass == 2 and pass.counts.fail == 0, "nextest pass: all pass")
  ok(nx.parse(read(FIX .. "/nextest-0.9.154/zero.xml"), 4).status == "no_tests",
    "nextest: exit 4 is no_tests though the report lists an ignored test")
  ok(nx.parse('<testsuites name="nextest-run" tests="0"></testsuites>', 0).status == "no_tests",
    "nextest: an empty report is no_tests")
  ok(nx.parse(nil, 4).status == "no_tests", "nextest: exit 4 with no report is no_tests")
  local flaky = nx.parse(read(FIX .. "/nextest-0.9.154/flaky.xml"), 0)
  ok(flaky.status == "error" and flaky.reason:find("retry", 1, true), "nextest: a <flakyFailure> is error")
  local bf = nx.parse(nil, 101, { name = "unit" })
  ok(bf.status == "ok" and shape(bf) == "unit::(build)=error", "nextest: exit 101 is a build error record")
  local miss = nx.parse(nil, 96)
  ok(miss.status == "error" and miss.trust == "exit_only", "nextest: no report otherwise is error, exit_only")
  ok(nx.parse("<testsuites>", 100).status == "error", "nextest: malformed JUnit is error")

  local wrote = {}
  local ctx = { vars = {}, report = "/r/report/junit.xml", report_dir = "/r/report",
                write = function(name, text) wrote[name] = text; return "/r/report/" .. name end }
  local argv = nx.argv({ name = "u", args = { "-E", "test(adds)" } }, ctx)
  ok(argv and table.concat(argv, " ") == "cargo nextest run --config-file /r/report/nextest.toml --profile default "
    .. "--retries 0 --no-fail-fast -E test(adds)", "nextest argv: " .. table.concat(argv or {}, " "))
  local cfg = wrote["nextest.toml"] or ""
  ok(cfg:find('dir = "/r/report/nextest"', 1, true) and cfg:find("retries = 0", 1, true)
    and cfg:find('path = "junit.xml"', 1, true), "nextest: the config puts the store under report/, retries off")
  ok(cfg:find('report-skipped = "ignored"', 1, true), "nextest: the config asks for ignored tests in the report")
  ok(nx.report_file == "nextest/default/junit.xml", "nextest: reads report/nextest/default/junit.xml")
  for _, bad in ipairs({ "--retries=2", "--profile=ci", "-Pci", "--config-file=x.toml", "--archive-file=a.tar.zst" }) do
    local none, err = nx.argv({ name = "u", args = { bad } }, ctx)
    ok(none == nil and err and err:find("refused", 1, true), "nextest argv: " .. bad .. " refused")
  end
  local _, _, note = nx.argv({ name = "u" }, { vars = {}, report_dir = "/r", write = ctx.write,
                                               env = { NEXTEST_PROFILE = "ci" } })
  ok(note and note.trust == "exit_only", "nextest argv: NEXTEST_PROFILE lowers trust")
end

-- ---- cargo (plain cargo test) ------------------------------------------------------------

do
  local cargo = adapters.get("cargo")
  ok(cargo.trust == "exit_only" and cargo.report == nil, "cargo: exit_only, reads no report")
  ok(shape(cargo.parse(nil, 0, { name = "rust" })) == "rust=pass", "cargo: exit 0 -> one pass")
  ok(shape(cargo.parse(nil, 101, { name = "rust" })) == "rust=fail", "cargo: exit 101 -> fail")
  ok(shape(cargo.parse(nil, 77, { name = "rust" })) == "rust=skip", "cargo: exit 77 -> skip")
  local argv = cargo.argv({ name = "rust", args = { "--workspace" } }, { vars = {} })
  ok(argv and table.concat(argv, " ") == "cargo test --workspace", "cargo argv: cargo test + args")
end

-- ---- vitest and jest -----------------------------------------------------------------------

do
  local vt = adapters.get("vitest")
  local mixed = vt.parse(read(FIX .. "/vitest-3.2.7/mixed.xml"), 1)
  ok(mixed.status == "ok" and shape(mixed) == "src/math.test.js::math > adds=pass,src/math.test.js::math > subtracts=fail,"
    .. "src/math.test.js::math > later=skip,src/math.test.js::top level=pass", "vitest mixed: " .. shape(mixed))
  -- recorded: Vitest exits 1 when nothing matches, and still writes the report
  ok(vt.parse(read(FIX .. "/vitest-3.2.7/zero.xml"), 1).status == "no_tests", "vitest: an empty report is no_tests")
  local none = vt.parse(nil, 1)
  ok(none.status == "error" and none.trust == "exit_only", "vitest: no report is error")
  local argv = vt.argv({ name = "v", args = { "src/" } }, { vars = {}, report = "/r/junit.xml" })
  ok(argv and table.concat(argv, " ") == "npx vitest run --reporter=junit --outputFile=/r/junit.xml --retry=0 src/",
    "vitest argv: " .. table.concat(argv or {}, " "))
  for _, bad in ipairs({ "--retry=3", "--reporter=dot", "--watch", "--changed=HEAD", "--outputFile.junit=x" }) do
    local n, err = vt.argv({ name = "v", args = { bad } }, { vars = {}, report = "/r/junit.xml" })
    ok(n == nil and err and err:find("refused", 1, true), "vitest argv: " .. bad .. " refused")
  end

  local jest = adapters.get("jest")
  -- recorded: a test outside a describe is " top level" in the report; its id
  -- is "top level", as written
  mixed = jest.parse(read(FIX .. "/jest-30.5.2-junit-16.0.0/mixed.xml"), 1)
  ok(mixed.status == "ok" and shape(mixed) == "math adds=pass,math subtracts=fail,math later=skip,top level=pass",
    "jest mixed: " .. shape(mixed))
  ok(jest.parse(read(FIX .. "/jest-30.5.2-junit-16.0.0/zero.xml"), 1).status == "no_tests",
    "jest: an empty report is no_tests")
  local nj = jest.parse(nil, 1)
  ok(nj.status == "error" and nj.reason:find("jest-junit", 1, true), "jest: no report names jest-junit")
  argv = jest.argv({ name = "j" }, { vars = {} })
  ok(argv and table.concat(argv, " ") == "npx jest --ci --reporters=default --reporters=jest-junit",
    "jest argv: " .. table.concat(argv or {}, " "))
  ok(jest.env.JEST_JUNIT_OUTPUT_FILE == "${TEST_REPORT}", "jest: the report path comes through the env")
  -- --reporters takes a list: a path after it would be loaded as a reporter,
  -- so the suite's args come first
  argv = jest.argv({ name = "j", args = { "src/" } }, { vars = {} })
  ok(argv and table.concat(argv, " ") == "npx jest src/ --ci --reporters=default --reporters=jest-junit",
    "jest argv: args before the reporters: " .. table.concat(argv or {}, " "))
  for _, bad in ipairs({ "-u", "--updateSnapshot", "--onlyFailures", "--watch", "--reporters=dot" }) do
    local n, err = jest.argv({ name = "j", args = { bad } }, { vars = {} })
    ok(n == nil and err and err:find("refused", 1, true), "jest argv: " .. bad .. " refused")
  end
end

-- ---- busted ------------------------------------------------------------------------------

do
  local b = adapters.get("busted")
  local mixed = b.parse(read(FIX .. "/busted-2.3.0/mixed.log"), 1)
  ok(mixed.status == "ok" and mixed.trust == "parsed", "busted mixed: parsed despite printed noise")
  ok(shape(mixed) == "math adds=pass,math same name @spec/math_spec.lua:6=pass,math same name @spec/math_spec.lua:7=pass,"
    .. "math subtracts=fail,math divides=error,math later=skip", "busted mixed: " .. shape(mixed))
  ok(b.parse(read(FIX .. "/busted-2.3.0/pass.log"), 0).counts.pass == 1, "busted pass: all pass")
  ok(by_id(b.parse(read(FIX .. "/busted-2.3.0/pass.log"), 0), "math adds").ms == 6, "busted: duration in ms")
  ok(by_id(mixed, "math subtracts").message:find("Expected", 1, true), "busted: the failure message is kept")
  local le = b.parse(read(FIX .. "/busted-2.3.0/loaderror.log"), 1)
  ok(shape(le) == "bad/bad_spec.lua=error", "busted: a spec that does not load is an error record " .. shape(le))
  local gone = b.parse(read(FIX .. "/busted-2.3.0/missing.log"), 1)
  ok(gone.counts.error == 2 and gone.tests[1].id == "(load) Cannot find file or directory: nosuch",
    "busted: a missing path is named by its message " .. shape(gone))
  -- busted's own json handler cannot encode a pending() block; ours replaces it.
  ok(b.parse(read(FIX .. "/busted-2.3.0/builtin_json.log"), 1).status == "error",
    "busted: its own handler's encode failure is error, not a pass")
  ok(b.parse(read(FIX .. "/busted-2.3.0/zero.log"), 0).status == "no_tests", "busted: an empty report is no_tests")
  ok(b.parse("lua: busted not found\n", 127).status == "error", "busted: no json report is error")
  ok(b.parse(nil, 0).status == "error", "busted: no output is error")
  local wrote = {}
  local ctx = { vars = {}, write = function(name, text) wrote[name] = text; return "/r/report/" .. name end }
  local argv = b.argv({ name = "b", args = { "spec/" } }, ctx)
  ok(argv and table.concat(argv, " ") == "busted -o /r/report/busted_json.lua spec/",
    "busted argv: " .. table.concat(argv or {}, " "))
  ok(wrote["busted_json.lua"] == b.HANDLER and load(b.HANDLER), "busted argv: writes its output handler, which compiles")
  ok(b.argv({ name = "b" }, { vars = {} }) == nil, "busted argv: no report dir is refused")
  for _, bad in ipairs({ "-o", "-oTAP", "--output=TAP", "--repeat=3", "-r", "--run=ci" }) do
    local n, err = b.argv({ name = "b", args = { bad } }, ctx)
    ok(n == nil and err and err:find("refused", 1, true), "busted argv: " .. bad .. " refused")
  end
end

-- ---- through testrun.run -------------------------------------------------------------------

local caps = sys.caps()
if caps.shell_kind ~= "cmd" then
  local base = sys.tmpdir() .. "/bog_tradapt2_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
  assert(sys.mkdir_p(base .. "/proj"))
  local cwd = sys.cwd()
  -- Stand-ins: each copies a recorded report to where its tool would write it.
  local nextest_fx = cwd .. "/" .. FIX .. "/nextest-0.9.154/mixed.xml"
  local jest_fx = cwd .. "/" .. FIX .. "/jest-30.5.2-junit-16.0.0/mixed.xml"
  -- jest refuses -c (a config file), so its stand-in is a script, not sh -c.
  local fake_jest = base .. "/fake-jest"
  local fj = assert(io.open(fake_jest, "wb"))
  fj:write('#!/bin/sh\ncp "' .. jest_fx .. '" "$JEST_JUNIT_OUTPUT_FILE"\nexit 1\n')
  fj:close()
  assert(sys.chmod(fake_jest, 493))
  local src = string.format([[
suite "nx" { adapter = "nextest", cmd = { "sh", "-c",
  'd=$(dirname "$1")/nextest/default; mkdir -p "$d" && cp %s "$d/junit.xml"; exit 100' } }
suite "js" { adapter = "jest", cmd = { %q } }
suite "rust" { adapter = "cargo", cmd = { "true" } }
profile "strict" { require_trust = "parsed" }
]], nextest_fx, fake_jest)
  local m = assert(testrun.load_source(src, { root = base .. "/proj" }))
  local p = assert(testrun.plan(m, { profile = "strict" }))
  local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0 })
  local S = {}
  for _, s in ipairs(res.suites) do S[s.name] = s end
  ok(S.nx.status == "fail" and S.nx.trust == "parsed" and S.nx.counts and S.nx.counts.fail == 1,
    "run: nextest's report is read from the store dir its config named: " .. tostring(S.nx.status) .. " "
    .. tostring(S.nx.reason))
  ok(S.js.status == "fail" and S.js.counts and S.js.counts.pass == 2,
    "run: jest wrote to the expanded JEST_JUNIT_OUTPUT_FILE: " .. tostring(S.js.status) .. " " .. tostring(S.js.reason))
  ok(S.rust.status == "pass" and S.rust.trust == "exit_only", "run: plain cargo test is stamped exit_only")
  -- rustup finds its toolchains through $HOME, which is private to a step.
  assert(sys.mkdir_p(base .. "/realhome/.rustup"))
  local function rustup_seen(parent_env)
    parent_env.PATH = os.getenv("PATH")
    local manifest = assert(testrun.load_source([[suite "r" { adapter = "cargo", cmd = { "sh", "-c",
      'echo "rustup=$RUSTUP_HOME cargo=$CARGO_HOME"' } }]], { root = base .. "/proj" }))
    local rr = testrun.run(assert(testrun.plan(manifest, {})),
      { base = base .. "/runs", disk_floor = 0, parent_env = parent_env })
    return read(rr.suites[1].log):match("rustup=[^\n]*")
  end
  local seen = rustup_seen({ HOME = base .. "/realhome" })
  ok(seen == "rustup=" .. base .. "/realhome/.rustup cargo=", "run: a rust step is told where rustup lives: " .. tostring(seen))
  seen = rustup_seen({ HOME = base .. "/realhome", RUSTUP_HOME = "/opt/rustup" })
  ok(seen == "rustup=/opt/rustup cargo=", "run: the parent's own RUSTUP_HOME wins: " .. tostring(seen))
  seen = rustup_seen({ HOME = base .. "/nohome" })
  ok(seen == "rustup= cargo=", "run: no ~/.rustup, nothing set: " .. tostring(seen))
  local v = testrun.verdict(p, res, { literals = {}, sha = false })
  local rust
  for _, e in ipairs(v.suites) do if e.name == "rust" then rust = e end end
  ok(rust and rust.rule == "trust_floor" and rust.verdict == "inconclusive",
    "verdict: require_trust = parsed makes a cargo test pass inconclusive")
  sys.rmtree(base)
end

io.write(string.format("testrun_adapters_wave2: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
