-- testrun/adapters/pytest.lua -- pytest, read from its JUnit report.
--
--   python3 -m pytest -p no:cacheprovider -p no:rerunfailures -p no:flaky
--                     --junitxml=$TEST_REPORT <args>
--
-- The -p no: flags come after any addopts in pytest.ini or pyproject, so a
-- project that loads a rerun plugin there still gets one attempt per test;
-- a report that shows a test twice, or <rerunFailure>/<flakyFailure> entries,
-- is an error. -p no:cacheprovider keeps .pytest_cache out of the tree and
-- stops --lf/--ff state carrying between runs.
--
-- Exit codes (pytest.ExitCode): 0 ok, 1 tests failed, 2 interrupted,
-- 3 internal error, 4 usage error, 5 no tests collected. 2-4 are errors whatever
-- the report says; 5 is no_tests.
--
-- Per test: <failure> -> fail; <error> (setup/teardown/collection) -> error;
-- <skipped> -> skip (xfail is a skip with xfail=true); otherwise pass.
-- The id is classname::name (test_mod::test_x, pkg.test_mod.TestC::test_y).
local common = require("testrun.adapters.common")
local junit = require("testrun.junit")

local M = {
  name = "pytest", trust = "parsed", report = "junit",
  env_allow = { "VIRTUAL_ENV", "CONDA_PREFIX", "PYENV_ROOT", "PYENV_VERSION" },
  env = { PYTHONDONTWRITEBYTECODE = "1" },
}

M.FORCED = { "-p", "no:cacheprovider", "-p", "no:rerunfailures", "-p", "no:flaky" }

M.REFUSED = {
  ["--junitxml="] = "testrun writes the JUnit report to $TEST_REPORT",
  ["--junit-xml="] = "testrun writes the JUnit report to $TEST_REPORT",
  ["--reruns="] = "reruns hide flaky tests; the runner owns retries",
  ["--reruns-delay="] = "reruns hide flaky tests; the runner owns retries",
  ["--only-rerun="] = "reruns hide flaky tests; the runner owns retries",
  ["--force-flaky"] = "reruns hide flaky tests; the runner owns retries",
  ["--max-runs="] = "reruns hide flaky tests; the runner owns retries",
  ["--lf"] = "a run must select its tests, not the last run's failures",
  ["--last-failed"] = "a run must select its tests, not the last run's failures",
  ["--ff"] = "a run must select its tests, not the last run's failures",
  ["--failed-first"] = "a run must select its tests, not the last run's failures",
  ["--nf"] = "a run must select its tests, not the cache's",
  ["--new-first"] = "a run must select its tests, not the cache's",
  ["--sw"] = "stepwise depends on the last run",
  ["--stepwise"] = "stepwise depends on the last run",
  ["--sw-skip"] = "stepwise depends on the last run",
  ["--stepwise-skip"] = "stepwise depends on the last run",
  ["--cache-clear"] = "the cache provider is off",
  ["-prerunfailures"] = "testrun disables rerun plugins",
  ["-pflaky"] = "testrun disables rerun plugins",
  ["-pcacheprovider"] = "the cache provider is off",
  ["@*"] = "a response file hides arguments from testrun",
}

-- Variables that add pytest arguments or plugins outside the command line.
-- testrun cannot vouch for them, so a step whose environment sets one is
-- stamped exit_only with the variable named.
M.ENV_ARGS = { "PYTEST_ADDOPTS", "PYTEST_PLUGINS" }

-- Plugins testrun turns off: `-p <name>` in args may not turn them back on.
M.BLOCKED_PLUGINS = { rerunfailures = true, flaky = true, cacheprovider = true, pytest_rerunfailures = true }

-- argv(suite, ctx) -> argv, nil, note | nil, err (note: see ctest.argv).
function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("pytest", suite, ctx.vars, { "python3", "-m", "pytest" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local okargs, aerr = common.check_cmd_and_args(argv, args, function(list, where)
    local okr, rerr = common.refuse_args("pytest", list, M.REFUSED, where)
    if not okr then return nil, rerr end
    for i, a in ipairs(list) do
      if a == "-p" and M.BLOCKED_PLUGINS[list[i + 1] or ""] then
        local label, n = common.arg_label(where, i)
        return nil, string.format("pytest: %s %d '-p %s' is refused: testrun disables that plugin", label, n, list[i + 1])
      end
    end
    return true
  end)
  if not okargs then return nil, aerr end
  if not ctx.report then return nil, "pytest: no report path" end
  for _, a in ipairs(M.FORCED) do argv[#argv + 1] = a end
  argv[#argv + 1] = "--junitxml=" .. ctx.report
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local note
  for _, k in ipairs(M.ENV_ARGS) do
    if ctx.env and ctx.env[k] ~= nil then
      note = common.downgrade(note, "exit_only",
        string.format("pytest: the environment sets %s, which adds arguments testrun cannot see", k))
    end
  end
  return argv, nil, note
end

local BAD_EXIT = { [2] = "pytest was interrupted (exit 2)", [3] = "pytest internal error (exit 3)",
                   [4] = "pytest usage error (exit 4)" }

function M.parse(report, code)
  local res = common.result(M.trust)
  if BAD_EXIT[code] then return common.fail(res, "error", BAD_EXIT[code]) end
  if report == nil then
    res.trust = "exit_only"
    return common.fail(res, "error", string.format("pytest wrote no report (exit %s)", tostring(code)))
  end
  local cases, err = junit.read(report)
  if not cases then return common.fail(res, "error", err) end
  for _, c in ipairs(cases) do
    if c.reruns > 0 then
      return common.fail(res, "error",
        string.format("pytest: test '%s::%s' has rerun entries in the report", c.classname, c.name))
    end
    local st = "pass"
    if c.error then st = "error"
    elseif c.failure then st = "fail"
    elseif c.skipped then st = "skip" end
    local id = c.classname ~= "" and (c.classname .. "::" .. c.name) or c.name
    common.add(res, { id = id, status = st, ms = junit.ms(c.time),
                      xfail = c.skip_type == "pytest.xfail" or nil })
  end
  if #cases == 0 then
    return common.fail(res, "no_tests", code == 5 and "pytest collected no tests (exit 5)" or "pytest report has no tests")
  end
  if code == 5 then return common.fail(res, "error", "pytest exit 5 (no tests collected) with testcases in the report") end
  return common.check_unique(res, "pytest")
end

-- select(ids, argv) -> args | nil: a -k expression naming each test's
-- function (ids are file::[Class::]test). -k matches by substring, so it can
-- run a few more tests than named, never fewer; the judge reads the ones the
-- ref names. nil when the suite has its own -k or a name is not an identifier.
-- known (optional) lists every id of the suite: those the one name in `ids`
-- would also pick, by their own name or their module's, are named out, so a
-- failed test is rerun alone.
M.MAX_EXCLUDED = 50
function M.select(ids, argv, known)
  if #ids == 0 or common.selects(argv, { "-k" }) then return nil end
  local names = {}
  for i, id in ipairs(ids) do
    names[i] = common.leaf(id)
    if not names[i]:match("^[%a_][%w_]*$") then return nil end
  end
  local expr = table.concat(names, " or ")
  if #names == 1 then
    local name, out, seen = names[1], {}, {}
    for _, id in ipairs(known or {}) do
      local other = common.leaf(id)
      -- An exclusion that is part of this test's own id would drop it too.
      if id ~= ids[1] and not seen[other] and other:match("^[%a_][%w_]*$") and id:lower():find(name:lower(), 1, true)
          and not ids[1]:lower():find(other:lower(), 1, true) and #out < M.MAX_EXCLUDED then
        seen[other] = true
        out[#out + 1] = " and not " .. other
      end
    end
    expr = expr .. table.concat(out)
  end
  return { "-k", expr }
end

return M
