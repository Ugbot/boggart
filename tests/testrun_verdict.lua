-- tests/testrun_verdict.lua -- verdict rules, verdict.json schema 1, JUnit/JSONL,
-- evidence and the bounded summary (BTEST-7).
--
--   * table-driven: every rule in testrun.verdict.RULES has a fixture step and
--     the suite status and verdict it must give;
--   * run level: infra, a required sandbox, an empty selection (inconclusive,
--     exit code 2, also as a process exit code), fail over infra over
--     inconclusive;
--   * end to end (real processes, POSIX): verdict.json, merged.junit.xml and
--     testlog.jsonl in the run dir; every verdict.json validates against the
--     schema table in docs/testrun.md (and testrun.validate), with
--     sandbox = "none";
--   * 500 failing tests give a summary of at most 40 lines;
--   * a secret-looking value a test prints is redacted in verdict.json and in
--     the evidence row.
-- Run: boggart --eval tests/testrun_verdict.lua (from the source root)
local caps = sys.caps()
local uv = require("uv")
local json = require("json")
local testrun = require("testrun")
local verdict = require("testrun.verdict")
local redact = require("testrun.redact")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- ---- 1. table-driven rules --------------------------------------------------------
local exit_s = { adapter = "exit" }
local tap_s = { adapter = "tap" }
local ctest_s = { adapter = "ctest" }

local CASES = {
  { rule = "not_run", spec = tap_s, step = { status = "not_run", reason = "build 'b' did not pass (fail)" },
    status = "not_run", verdict = "inconclusive" },
  { rule = "infra", spec = ctest_s, step = { status = "infra", reason = "ctest 3.16.0 is older than 3.21" },
    status = "infra", verdict = "infra" },
  { rule = "timeout", spec = tap_s, step = { status = "timeout", timed_out = true, reason = "timed out after 60 s" },
    status = "timeout", verdict = "fail" },
  { rule = "hard_error", spec = exit_s, step = { status = "fail", code = 99, counts = { fail = 1 } },
    status = "error", verdict = "inconclusive" },
  { rule = "premature_exit", spec = tap_s,
    step = { status = "pass", code = 0, premature_exit = true, counts = { pass = 3 }, trust = "parsed" },
    status = "error", verdict = "inconclusive" },
  { rule = "step_error", spec = ctest_s, step = { status = "error", code = 8, reason = "ctest wrote no report (exit 8)" },
    status = "error", verdict = "inconclusive" },
  { rule = "skip", spec = exit_s, step = { status = "skip", code = 77, counts = { skip = 1 } },
    status = "skip", verdict = "inconclusive" },
  { rule = "no_tests", spec = ctest_s, step = { status = "no_tests", code = 8, reason = "ctest found no tests" },
    status = "no_tests", verdict = "inconclusive" },
  { rule = "no_tests", label = "no_tests under no_tests = fail", spec = ctest_s, policy = { no_tests = "fail" },
    step = { status = "no_tests", code = 8 }, status = "no_tests", verdict = "fail" },
  { rule = "not_run_tests", spec = ctest_s,
    step = { status = "fail", code = 8, counts = { pass = 1, error = 1 }, trust = "parsed",
             tests = { { id = "a", status = "pass" },
                       { id = "b", status = "error", not_run = true, message = "Not Run: Required files missing" } } },
    status = "error", verdict = "inconclusive" },
  { rule = "exit0_failed", spec = tap_s, step = { status = "pass", code = 0, counts = { pass = 2, fail = 1 } },
    status = "error", verdict = "inconclusive" },
  { rule = "exit_nonzero_passed", spec = tap_s, step = { status = "fail", code = 1, counts = { pass = 3 } },
    status = "error", verdict = "inconclusive" },
  { rule = "below_min_tests", spec = { adapter = "tap", min_tests = 5 },
    step = { status = "pass", code = 0, counts = { pass = 3 } }, status = "no_tests", verdict = "inconclusive" },
  { rule = "below_min_tests", label = "every test skipped", spec = ctest_s,
    step = { status = "pass", code = 0, counts = { skip = 4 } }, status = "no_tests", verdict = "inconclusive" },
  { rule = "pass", spec = tap_s, step = { status = "pass", code = 0, counts = { pass = 3, skip = 1 }, trust = "parsed" },
    status = "pass", verdict = "pass" },
  { rule = "pass", label = "exit adapter pass", spec = exit_s,
    step = { status = "pass", code = 0, counts = { pass = 1 }, trust = "exit_only" }, status = "pass", verdict = "pass" },
  { rule = "fail", spec = tap_s, step = { status = "fail", code = 1, counts = { pass = 2, fail = 1 } },
    status = "fail", verdict = "fail" },
  { rule = "fail", label = "pytest error records are a failure", spec = { adapter = "pytest" },
    step = { status = "fail", code = 1, counts = { pass = 2, error = 1 } }, status = "fail", verdict = "fail" },
  { rule = "expect_fail_passed", spec = { adapter = "exit", expect = "fail" },
    step = { status = "pass", code = 0, counts = { pass = 1 } }, status = "fail", verdict = "fail" },
  { rule = "expect_fail_failed", spec = { adapter = "exit", expect = "fail" },
    step = { status = "fail", code = 2, counts = { fail = 1 } }, status = "pass", verdict = "pass" },
  { rule = "trust_floor", spec = exit_s, policy = { require_trust = "parsed" },
    step = { status = "pass", code = 0, counts = { pass = 1 }, trust = "exit_only" }, status = "pass",
    verdict = "inconclusive" },
  { rule = "ratchet", spec = tap_s, policy = { last_green = 5 },
    step = { status = "pass", code = 0, counts = { pass = 3 }, trust = "parsed" }, status = "pass",
    verdict = "inconclusive" },
  { rule = "quarantined", spec = tap_s, policy = { quarantine = { b = {} } },
    step = { status = "fail", code = 1, trust = "parsed", counts = { pass = 1, fail = 1 },
             tests = { { id = "a", status = "pass" }, { id = "b", status = "fail" } } },
    status = "fail", verdict = "pass" },
  { rule = "fail", label = "another test in quarantine", spec = tap_s, policy = { quarantine = { a = {} } },
    step = { status = "fail", code = 1, trust = "parsed", counts = { pass = 1, fail = 1 },
             tests = { { id = "a", status = "pass" }, { id = "b", status = "fail" } } },
    status = "fail", verdict = "fail" },
  { rule = "ratchet", label = "ratchet beside a quarantine", spec = tap_s, policy = { quarantine = { b = {} }, last_green = 3 },
    step = { status = "fail", code = 1, trust = "parsed", counts = { pass = 1, fail = 1 },
             tests = { { id = "a", status = "pass" }, { id = "b", status = "fail" } } },
    status = "fail", verdict = "inconclusive" },
  { rule = "expect_fail_failed", label = "a guard suite has no quarantine", spec = { adapter = "tap", expect = "fail" },
    policy = { quarantine = { b = {} } },
    step = { status = "fail", code = 1, trust = "parsed", counts = { pass = 1, fail = 1 },
             tests = { { id = "a", status = "pass" }, { id = "b", status = "fail" } } },
    status = "pass", verdict = "pass" },
  { rule = "flaky", spec = tap_s,
    step = { status = "pass", code = 0, counts = { pass = 3 }, trust = "parsed", flaky = true,
             attempts = { { attempt = 1, status = "fail", code = 1 } } },
    status = "pass", verdict = "inconclusive" },
  { rule = "flaky", label = "flaky under flaky = fail", spec = tap_s, policy = { flaky = "fail" },
    step = { status = "pass", code = 0, counts = { pass = 3 }, trust = "parsed", flaky = true,
             attempts = { { attempt = 1, status = "fail", code = 1 } } },
    status = "pass", verdict = "fail" },
}

local covered = {}
for _, c in ipairs(CASES) do
  local j = verdict.judge(c.spec, c.step, c.policy)
  local name = c.label or c.rule
  ok(j.rule == c.rule, name .. ": rule " .. tostring(j.rule))
  ok(j.status == c.status, name .. ": status " .. tostring(j.status) .. " want " .. c.status)
  ok(j.verdict == c.verdict, name .. ": verdict " .. tostring(j.verdict) .. " want " .. c.verdict)
  ok(#j.reasons >= 1 and type(j.reasons[#j.reasons]) == "string", name .. ": has a reason")
  covered[c.rule] = true
end
for _, r in ipairs(verdict.RULES) do ok(covered[r.id], "rule '" .. r.id .. "' has a fixture") end
ok(verdict.EXIT.pass == 0 and verdict.EXIT.fail == 1 and verdict.EXIT.inconclusive == 2 and verdict.EXIT.infra == 3,
  "exit codes 0 pass, 1 fail, 2 inconclusive, 3 infra")

-- Builds: fail and timeout fail, could-not-start is inconclusive.
ok(verdict.judge_build({ status = "pass" }).verdict == "pass", "build pass")
ok(verdict.judge_build({ status = "fail", code = 2 }).verdict == "fail", "build fail is fail")
ok(verdict.judge_build({ status = "timeout" }).verdict == "fail", "build timeout is fail")
ok(verdict.judge_build({ status = "error", reason = "exec failed" }).verdict == "inconclusive", "build error")

-- ---- 2. run level (synthetic results) ----------------------------------------------
local function plan_with(suites, profile)
  local p = { schema = 1, root = "/proj", project = { name = "demo" }, cell = { os = "linux" }, host = { os = "linux" },
              builds = {}, suites = suites, profile = profile, manifest_digest = string.rep("a", 64),
              plan_digest = string.rep("b", 64), manifest_source = "inline" }
  return p
end
local function res_with(suites, extra)
  local r = { schema = 1, run_id = "tr-fixture", cell = "linux", mode = "loop", seed = 7, status = "ok",
              builds = {}, suites = suites, ms = 12, started = 1797400000 }
  for k, v in pairs(extra or {}) do r[k] = v end
  return r
end
local V = { literals = {}, sha = false }
local function mk(specs, steps, extra, profile)
  return testrun.verdict(plan_with(specs, profile), res_with(steps, extra), V)
end
do
  local v = mk({}, {})
  ok(v.status == "inconclusive" and v.exit_code == 2, "empty selection is inconclusive, exit 2")
  ok(tostring(v.reasons[1]):find("empty selection", 1, true), "empty selection names itself")
  ok(testrun.validate(v), "empty-selection verdict validates")

  v = mk({ { name = "a", adapter = "exit" } }, { { name = "a", status = "not_run" } },
    { status = "infra", reason = "disk: below the floor" })
  ok(v.status == "infra" and v.exit_code == 3, "run infra is infra, exit 3")

  v = mk({ { name = "a", adapter = "exit" } }, { { name = "a", status = "pass", code = 0, counts = { pass = 1 } } },
    nil, { name = "gate", sandbox = "required" })
  ok(v.status == "infra", "sandbox = required with no sandbox is infra")

  local specs = { { name = "f", adapter = "exit" }, { name = "i", adapter = "ctest" }, { name = "n", adapter = "exit" } }
  v = mk(specs, { { name = "f", status = "fail", code = 1, counts = { fail = 1 } },
                  { name = "i", status = "infra", reason = "old ctest" },
                  { name = "n", status = "skip", code = 77 } })
  ok(v.status == "fail" and v.exit_code == 1, "fail beats infra and inconclusive")
  v = mk(specs, { { name = "f", status = "pass", code = 0, counts = { pass = 1 } },
                  { name = "i", status = "infra", reason = "old ctest" },
                  { name = "n", status = "skip", code = 77 } })
  ok(v.status == "infra", "infra beats inconclusive")
  v = mk(specs, { { name = "f", status = "pass", code = 0, counts = { pass = 1 } },
                  { name = "i", status = "pass", code = 0, counts = { pass = 2 }, trust = "parsed" },
                  { name = "n", status = "skip", code = 77 } })
  ok(v.status == "inconclusive", "a skipped suite keeps the run from passing")
  ok(v.counts.suites.pass == 2 and v.counts.suites.inconclusive == 1, "suite counts by verdict")
  ok(v.sandbox == "none" and v.network_enforced == false, "sandbox none, network not enforced")

  -- a build that failed fails the run; its suites are not_run
  local p = plan_with({ { name = "s", adapter = "exit", needs = { "b" } } })
  p.builds = { { name = "b", argv = { "make" } } }
  local r = res_with({ { name = "s", status = "not_run", reason = "build 'b' did not pass (fail)" } })
  r.builds = { { name = "b", kind = "build", status = "fail", code = 2 } }
  v = testrun.verdict(p, r, V)
  ok(v.status == "fail", "a failed build fails the run")
  ok(testrun.validate(v), "build-fail verdict validates")
end

-- ---- 3. the schema table in docs/testrun.md ---------------------------------------
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end
local doc = read("docs/testrun.md")
ok(doc ~= nil, "docs/testrun.md is readable from the source root")
local DOC_FIELDS = {}
do
  local body = doc and doc:match("<!%-%- verdict%-schema%-1 %-%->(.-)<!%-%- /verdict%-schema%-1 %-%->")
  ok(body ~= nil, "docs/testrun.md has the verdict-schema-1 table")
  for name, ty in (body or ""):gmatch("\n| `([%w_]+)` | `([^`]+)` |") do
    DOC_FIELDS[#DOC_FIELDS + 1] = { name, (ty:gsub("\\|", "|")) }   -- Markdown tables escape | as \|
  end
  ok(#DOC_FIELDS == #verdict.FIELDS, string.format("doc lists %d fields, code %d", #DOC_FIELDS, #verdict.FIELDS))
  for i, f in ipairs(verdict.FIELDS) do
    local d = DOC_FIELDS[i] or {}
    ok(d[1] == f[1] and d[2] == f[2], string.format("doc field %d is `%s` `%s` (code: %s %s)", i,
      tostring(d[1]), tostring(d[2]), f[1], f[2]))
  end
end

-- Validate a decoded verdict.json against the doc's table, independently of
-- verdict.validate.
local function doc_valid(v)
  local errs = {}
  local function is_null(x) return x == nil or x == json.null end
  for _, f in ipairs(DOC_FIELDS) do
    local x, good = v[f[1]], false
    for alt in f[2]:gmatch("[^|]+") do
      if alt == "null" then good = good or is_null(x)
      elseif alt:sub(1, 5) == "enum:" then
        for e in alt:sub(6):gmatch("[^,]+") do good = good or x == e end
      elseif alt == "string" then good = good or type(x) == "string"
      elseif alt == "integer" then good = good or math.type(x) == "integer"
      elseif alt == "boolean" then good = good or type(x) == "boolean"
      elseif alt == "array" then good = good or (type(x) == "table" and not is_null(x) and #x == (function()
        local n = 0; for _ in pairs(x) do n = n + 1 end; return n end)())
      elseif alt == "object" then good = good or (type(x) == "table" and not is_null(x)) end
    end
    if not good then errs[#errs + 1] = f[1] end
  end
  return #errs == 0, table.concat(errs, ",")
end

-- ---- 4. redaction unit -------------------------------------------------------------
do
  local lits = redact.literals({ FAKE_SERVICE_TOKEN = "fake-literal-secret-77", PATH = "/usr/bin", SHORT_KEY = "abc" })
  ok(#lits == 1 and lits[1] == "fake-literal-secret-77", "literals come from secret-named variables only")
  local s = redact.text("a fake-literal-secret-77 b sk-ant-api03-FAKEFAKEFAKEFAKE1234 c API_TOKEN=hunter2hunter2 "
    .. "d Authorization: Bearer abc.def e AKIAFAKEFAKEFAKEFAKE f ok=1", lits)
  ok(not s:find("fake-literal-secret-77", 1, true), "literal redacted")
  ok(not s:find("sk-ant-api03", 1, true), "provider key shape redacted")
  ok(not s:find("hunter2hunter2", 1, true), "NAME=value with a secret name redacted")
  ok(not s:find("abc.def", 1, true), "bearer token redacted")
  ok(not s:find("AKIAFAKE", 1, true), "cloud key id redacted")
  ok(s:find("ok=1", 1, true) ~= nil, "harmless text kept")
end

-- ---- 5. end to end -----------------------------------------------------------------
if caps.shell_kind == "cmd" then
  io.write("testrun_verdict: end-to-end cases skipped (POSIX-only)\n")
else
  local base = sys.tmpdir() .. "/bog_trverd_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
  assert(sys.mkdir_p(base))
  local runs, proj = base .. "/runs", base .. "/proj"
  assert(sys.mkdir_p(proj))
  assert(uv.os_setenv("FAKE_SERVICE_TOKEN", "fake-literal-secret-77"))

  local evidence = require("evidence")
  local edb = assert(require("db").open(base .. "/evidence.db"))
  assert(evidence.configure({ db = edb }))

  local MANIFEST = [==[
project "demo" {}
suite "ok"    { adapter = "tap", cmd = { "sh", "-c", "printf '1..2\nok 1 alpha\nok 2 beta\n'" }, labels = { "good" } }
suite "guard" { adapter = "exit", cmd = { "sh", "-c", "exit 3" }, expect = "fail", labels = { "good" } }
suite "leaky" { adapter = "exit", labels = { "bad" }, cmd = { "sh", "-c",
  "echo key sk-ant-api03-FAKEFAKEFAKEFAKE1234; echo API_TOKEN=hunter2hunter2; echo lit fake-literal-secret-77; exit 1" } }
suite "many"  { adapter = "tap", labels = { "many" }, cmd = { "sh", "-c",
  "echo 1..500; i=1; while [ $i -le 500 ]; do echo \"not ok $i case_$i\"; i=$((i+1)); done; exit 1" } }
profile "good" { labels = { "good" } }
profile "bad"  { labels = { "bad" } }
profile "many" { labels = { "many" } }
profile "none" { labels = { "nothing-has-this" } }
]==]
  local mf = assert(io.open(proj .. "/" .. testrun.MANIFEST, "w"))
  mf:write(MANIFEST)
  mf:close()
  local m = assert(testrun.load(proj))

  local function run_profile(name)
    local p = assert(testrun.plan(m, { profile = name }))
    return testrun.test(p, { base = runs, disk_floor = 0, evidence = true, seed = 42 })
  end
  local function check_files(v, info, label)
    ok(info.paths ~= nil, label .. ": files written (" .. tostring(info.write_error) .. ")")
    if not info.paths then return end
    local raw = read(info.paths.verdict)
    local dv = raw and json.decode(raw)
    ok(type(dv) == "table", label .. ": verdict.json decodes")
    if type(dv) ~= "table" then return end
    local good, errs = testrun.validate(dv)
    ok(good, label .. ": verdict.json passes testrun.validate " .. (errs and table.concat(errs, "; ") or ""))
    local dgood, derrs = doc_valid(dv)
    ok(dgood, label .. ": verdict.json matches the schema table in docs/testrun.md: " .. tostring(derrs))
    ok(dv.sandbox == "none", label .. ": sandbox none")
    ok(dv.status == v.status and dv.exit_code == v.exit_code, label .. ": file matches the returned verdict")
    ok(dv.manifest_source == "file", label .. ": manifest_source file")
    -- JSONL
    local lines = {}
    for l in (read(info.paths.jsonl) or ""):gmatch("[^\n]+") do lines[#lines + 1] = json.decode(l) end
    ok(#lines >= 2 and lines[1].event == "run" and lines[#lines].event == "verdict"
      and lines[#lines].status == v.status, label .. ": testlog.jsonl opens with run, closes with the verdict")
    -- JUnit
    local x = read(info.paths.junit) or ""
    local cases, jerr = require("testrun.junit").read(x)
    ok(cases ~= nil, label .. ": merged.junit.xml is well formed (" .. tostring(jerr) .. ")")
    return dv, cases, raw
  end

  -- good: pass, exit 0
  local v, info = run_profile("good")
  ok(v.status == "pass" and v.exit_code == 0, "good profile passes: " .. table.concat(v.reasons == json.array and {} or v.reasons, "; "))
  local _, cases = check_files(v, info, "good")
  ok(cases and #cases == 3, "merged junit holds the 3 tests (2 tap + 1 exit)")
  ok(info.evidence_id ~= nil, "evidence row appended: " .. tostring(info.evidence_error))
  ok(type(v.env_digest) == "string" and #v.env_digest == 64, "env_digest is a sha256")
  for _, s in ipairs(v.suites) do
    if s.name == "guard" then ok(s.verdict == "pass" and s.rule == "expect_fail_failed", "guard passes by failing") end
  end
  -- same step, same environment: same env digest across runs
  local v2 = run_profile("good")
  ok(v2.env_digest == v.env_digest, "env_digest is stable across runs")
  ok(v2.run_id ~= v.run_id, "each run has its own id")

  -- bad: fail, secrets redacted in verdict.json and in the evidence row
  v, info = run_profile("bad")
  ok(v.status == "fail" and v.exit_code == 1, "bad profile fails")
  local _, _, raw = check_files(v, info, "bad")
  local SECRETS = { "sk-ant-api03-FAKE", "hunter2hunter2", "fake-literal-secret-77" }
  for _, sec in ipairs(SECRETS) do
    ok(raw and not raw:find(sec, 1, true), "verdict.json does not hold " .. sec)
  end
  ok(raw and raw:find("[REDACTED]", 1, true), "verdict.json holds the redaction mark")
  local leaky
  for _, s in ipairs(v.suites) do if s.name == "leaky" then leaky = s end end
  ok(leaky and type(leaky.tail) == "string" and leaky.tail:find("lit [REDACTED]", 1, true),
    "the failing suite's log tail is kept, redacted")
  local log = leaky and read(leaky.log) or ""
  ok(log:find("hunter2hunter2", 1, true), "the step's own test.log is left as written")
  ok(info.evidence_id ~= nil, "bad run evidence row appended: " .. tostring(info.evidence_error))
  local events = evidence.read_run(v.run_id) or {}
  ok(#events == 1 and events[1].kind == "testrun.verdict", "one testrun.verdict evidence row for the run")
  local rows = edb:query("SELECT body FROM evidence_events WHERE run_id=?", { v.run_id })
  local body = rows and rows[1] and rows[1].body or ""
  ok(#body > 0, "evidence row body read back")
  for _, sec in ipairs(SECRETS) do
    ok(not body:find(sec, 1, true), "evidence row does not hold " .. sec)
  end
  ok(body:find("REDACTED", 1, true) ~= nil, "evidence row holds the redaction mark")
  ok(not info.summary:find("hunter2hunter2", 1, true), "summary is redacted too")

  -- many: 500 failing tests, summary <= 40 lines
  v, info = run_profile("many")
  ok(v.status == "fail", "500 failing tests fail the run")
  ok(v.counts.tests.fail == 500, "all 500 failures counted: " .. tostring(v.counts.tests.fail))
  check_files(v, info, "many")
  local n = 0
  for _ in (info.summary .. "\n"):gmatch("([^\n]*)\n") do n = n + 1 end
  ok(n <= 40, "summary is " .. n .. " lines (<= 40)")
  ok(info.summary:find("more failing tests", 1, true), "summary counts what it left out")
  ok(info.summary:find("verdict.json", 1, true), "summary points at verdict.json")
  local longest = 0
  for l in info.summary:gmatch("[^\n]+") do longest = math.max(longest, #l) end
  ok(longest <= 200, "summary lines are at most 200 bytes")

  -- none: empty selection, inconclusive, exit code 2
  v, info = run_profile("none")
  ok(v.status == "inconclusive" and v.exit_code == 2, "empty selection: inconclusive, exit 2")
  check_files(v, info, "empty")

  -- ... and as a process exit code
  local script = base .. "/empty_exit.lua"
  local sf = assert(io.open(script, "w"))
  sf:write(string.format([[
local testrun = require("testrun")
local m = assert(testrun.load(%q))
local p = assert(testrun.plan(m, { profile = "none" }))
local v = testrun.test(p, { base = %q, disk_floor = 0, evidence = false })
os.exit(v.exit_code)
]], proj, runs))
  sf:close()
  local proc = require("proc")
  local home = base .. "/home"
  sys.mkdir_p(home)
  local r = proc.run({ argv = { uv.exepath(), "--eval", script }, timeout_s = 60,
                       env = { PATH = os.getenv("PATH") or "/usr/bin:/bin", HOME = home, BOGGART_HOME = home } })
  ok(r.code == 2, "a process exiting with the verdict's code exits 2 on an empty selection (got " .. tostring(r.code) .. ")")

  -- the disk floor: infra, exit 3, nothing created, no files written
  local p = assert(testrun.plan(m, { profile = "good" }))
  v, info = testrun.test(p, { base = runs, disk_floor = 2 ^ 62, evidence = false })
  ok(v.status == "infra" and v.exit_code == 3, "disk floor: infra, exit 3")
  ok(info.paths == nil and sys.stat(info.res.dir) == nil, "disk floor: no run dir, no files")
  ok(testrun.validate(v), "disk-floor verdict validates")

  uv.os_unsetenv("FAKE_SERVICE_TOKEN")
  pcall(sys.rmtree, base)
end

io.write(string.format("testrun_verdict: %d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
