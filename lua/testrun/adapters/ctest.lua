-- testrun/adapters/ctest.lua -- CTest, read from its JUnit report.
--
--   ctest --no-tests=error --output-junit $TEST_REPORT <args>
--
-- --output-junit needs CMake 3.21; an older ctest makes the suite infra with
-- the version named (probe). With --no-tests=error an empty selection exits
-- non-zero, and a report with no testcases is no_tests either way.
--
-- Per test, from the testcase's status attribute (cmCTestTestHandler):
--   run      -> pass, or fail with a <failure> child
--   fail     -> fail
--   disabled -> skip (DISABLED property)
--   notrun   -> skip when ctest's reason is SKIP_RETURN_CODE or
--               SKIP_REGULAR_EXPRESSION_MATCHED; otherwise error ("Not Run":
--               missing required files, a failed fixture, no executable)
--   other    -> error
-- The reason is the message attribute ctest itself writes on <skipped>, not
-- anything the test printed.
local common = require("testrun.adapters.common")
local junit = require("testrun.junit")

local M = { name = "ctest", trust = "parsed", report = "junit", env_allow = {} }

M.MIN_VERSION = { 3, 21, 0 }

-- At trust=parsed testrun owns the whole ctest command line. ctest's JUnit
-- report shows one testcase per test whatever ran before it, so an option
-- that repeats or reruns tests (--repeat until-pass, a test preset whose
-- execution.repeat does the same, a dashboard script) turns a flake into a
-- clean pass the report cannot reveal. So every flag in the suite's cmd and
-- args is read against two lists:
--
--   REFUSED  options that undo a forced flag, rerun tests, or pull in options
--            from somewhere testrun cannot see (presets, scripts, response
--            files). The suite does not start; the step is an error naming
--            the argument.
--   ALLOWED  options testrun understands: selection, parallelism, timeouts,
--            verbosity. They do not change how often a test runs or what the
--            report says about it.
--
-- Anything else (an option testrun does not know, an attached form it does not
-- parse, a stray word) cannot be vouched for, so the suite still runs but its
-- trust drops to exit_only and the step's trust_reasons name the argument.
-- The same happens when the program is not ctest itself (a wrapper can do
-- anything) and when the child environment carries CTEST_* variables, which
-- ctest reads as option defaults.
M.REFUSED = {
  ["--output-junit"] = "testrun writes the JUnit report to $TEST_REPORT",
  ["--no-tests="] = "testrun sets --no-tests=error",
  ["--repeat="] = "reruns hide flaky tests; the runner owns retries",
  ["--repeat-until-fail="] = "reruns are the runner's job (until_fail)",
  ["--rerun-failed"] = "a run must select its tests, not the last run's failures",
  ["--preset="] = "a test preset can set execution.repeat and output options testrun cannot see",
  ["--test-preset="] = "a test preset can set execution.repeat and output options testrun cannot see",
  ["--list-presets"] = "lists presets instead of running tests",
  ["-S*"] = "a ctest script decides what runs and how often",
  ["-D*"] = "dashboard mode and script variables are outside testrun",
  ["-M*"] = "dashboard mode is outside testrun",
  ["-T*"] = "dashboard mode is outside testrun",
  ["--dashboard="] = "dashboard mode is outside testrun",
  ["-F"] = "failover resumes an earlier run",
  ["--build-and-test"] = "build-and-test runs a different program",
  ["--extra-submit"] = "dashboard mode is outside testrun",
  ["@*"] = "a response file hides arguments from testrun",
}

-- Options testrun understands, and their values: 1 = always one value (ctest
-- takes the next argument, or `--long=value`), "n" = an optional count (-j:
-- the next argument only when it is a number, or attached as -j4).
M.ALLOWED = {
  ["-R"] = 1, ["--tests-regex"] = 1, ["-E"] = 1, ["--exclude-regex"] = 1,
  ["-L"] = 1, ["--label-regex"] = 1, ["-LE"] = 1, ["--label-exclude"] = 1,
  ["-C"] = 1, ["--build-config"] = 1, ["--test-dir"] = 1,
  ["-I"] = 1, ["--tests-information"] = 1, ["--timeout"] = 1,
  ["--test-load"] = 1, ["--resource-spec-file"] = 1, ["--max-width"] = 1,
  ["-j"] = "n", ["--parallel"] = "n",
  ["-U"] = 0, ["--union"] = 0, ["--schedule-random"] = 0,
  ["-V"] = 0, ["--verbose"] = 0, ["-VV"] = 0, ["--extra-verbose"] = 0,
  ["-Q"] = 0, ["--quiet"] = 0, ["--progress"] = 0,
  ["--no-label-summary"] = 0, ["--no-subproject-summary"] = 0,
}

-- Read one list (the cmd's flags or the suite's args). Returns true, or nil,
-- err for a refused argument; unknown arguments go into `note` (a downgrade).
function M.read_flags(list, where, note)
  local i = 1
  while i <= #list do
    local a = tostring(list[i])
    local why = common.refusal(a, M.REFUSED)
    if why then return nil, common.refused("ctest", where, i, a, why), note end
    local name, value = a:match("^(%-%-[%w%-]+)=(.*)$")
    local kind = M.ALLOWED[name or a]
    if name and (kind == 1 or (kind == "n" and value:match("^%d+$"))) then
      i = i + 1
    elseif not name and kind == 1 then
      local nxt = list[i + 1]
      if nxt == nil then
        local label, n = common.arg_label(where, i)
        return nil, string.format("ctest: %s %d '%s' needs a value and has none in %s, so it would take the "
          .. "next argument testrun adds", label, n, a, where), note
      end
      -- A value that looks like an option is read as an option too: ctest
      -- refuses it, and testrun does not let it slip past as a value.
      i = i + ((tostring(nxt):sub(1, 1) == "-") and 1 or 2)
    elseif not name and kind == "n" then
      i = i + ((tostring(list[i + 1] or ""):match("^%d+$")) and 2 or 1)
    elseif not name and kind == 0 then
      i = i + 1
    elseif a:match("^%-j%d+$") then
      i = i + 1
    else
      local label, n = common.arg_label(where, i)
      note = common.downgrade(note, "exit_only", string.format(
        "ctest: %s %d '%s' is not an option testrun understands, so it cannot vouch for one attempt per test",
        label, n, a))
      i = i + 1
    end
  end
  return true, nil, note
end

-- argv(suite, ctx) -> argv, nil, note | nil, err
-- note = { trust = "exit_only", reasons = {...} } when testrun cannot vouch
-- for the command (see above); ctx.env is the child environment.
function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("ctest", suite, ctx.vars, { "ctest" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local note
  local okc, cerr
  okc, cerr, note = M.read_flags(common.cmd_flags(argv), "cmd", note)
  if not okc then return nil, cerr end
  okc, cerr, note = M.read_flags(args, "args", note)
  if not okc then return nil, cerr end
  if not ctx.report then return nil, "ctest: no report path" end
  local prog = common.program_name(argv)
  if prog ~= "ctest" then
    note = common.downgrade(note, "exit_only", string.format(
      "ctest: the program is '%s', not ctest, so testrun cannot know what it runs", prog))
  end
  for _, k in ipairs(common.env_matching(ctx.env, "^CTEST_")) do
    note = common.downgrade(note, "exit_only", string.format(
      "ctest: the environment sets %s, which ctest reads as an option default", k))
  end
  argv[#argv + 1] = "--no-tests=error"
  argv[#argv + 1] = "--output-junit"
  argv[#argv + 1] = ctx.report
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return argv, nil, note
end

-- check_version(text of `ctest --version`) -> true | nil, reason
function M.check_version(text)
  local a, b, c = tostring(text or ""):match("ctest version (%d+)%.(%d+)%.?(%d*)")
  if not a then return nil, "cannot read a version from `ctest --version`" end
  local v = { tonumber(a), tonumber(b), tonumber(c) or 0 }
  local min = M.MIN_VERSION
  for i = 1, 3 do
    if v[i] > min[i] then return true end
    if v[i] < min[i] then
      return nil, string.format("ctest %d.%d.%d is older than %d.%d, which --output-junit needs",
        v[1], v[2], v[3], min[1], min[2])
    end
  end
  return true
end

-- probe(argv, ctx): run `<argv[1]> --version` with the step's environment.
-- ctx.run(argv) -> { code, out } is supplied by the scheduler.
function M.probe(argv, ctx)
  local r = ctx.run({ argv[1], "--version" })
  if not r or r.code ~= 0 then
    return nil, string.format("`%s --version` failed (exit %s)", tostring(argv[1]), tostring(r and r.code))
  end
  return M.check_version(r.out)
end

local SKIP_REASON = { "^SKIP_RETURN_CODE", "^SKIP_REGULAR_EXPRESSION_MATCHED" }

local function status_of(c)
  local st = c.status
  if st == "run" then
    if c.failure or c.error then return "fail" end
    if c.skipped then return "skip" end
    return "pass"
  elseif st == "fail" or st == "failed" then
    return "fail"
  elseif st == "disabled" then
    return "skip", "disabled"
  elseif st == "notrun" then
    local msg = c.skip_message or ""
    for _, p in ipairs(SKIP_REASON) do
      if msg:find(p) then return "skip", msg end
    end
    return "error", "Not Run: " .. (msg ~= "" and msg or "no reason given")
  end
  return "error", "unknown ctest status '" .. tostring(st) .. "'"
end

function M.parse(report, code)
  local res = common.result(M.trust)
  if report == nil then
    res.trust = "exit_only"
    return common.fail(res, "error", string.format("ctest wrote no report (exit %s)", tostring(code)))
  end
  local cases, err = junit.read(report)
  if not cases then return common.fail(res, "error", err) end
  for _, c in ipairs(cases) do
    local st, msg = status_of(c)
    -- not_run marks a test ctest did not run for a reason other than a skip
    -- (the verdict makes the suite an error, never a pass or a plain fail).
    common.add(res, { id = c.name, status = st, ms = junit.ms(c.time), message = msg,
                      not_run = (st == "error" and c.status == "notrun") or nil })
  end
  if #cases == 0 then return common.fail(res, "no_tests", "ctest found no tests") end
  return common.check_unique(res, "ctest")
end

-- select(ids, argv) -> args | nil: the -R that runs just these tests (ids are
-- ctest test names), or nil when the suite already picks its own with -R.
function M.select(ids, argv)
  if #ids == 0 or common.selects(argv, { "-R", "--tests-regex" }) then return nil end
  local alts = {}
  for i, id in ipairs(ids) do alts[i] = common.regex_quote(id) end
  return { "-R", "^(" .. table.concat(alts, "|") .. ")$" }
end

return M
