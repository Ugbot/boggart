-- testrun/adapters/jest.lua -- Jest, read from the jest-junit reporter.
--
--   npx jest <args> --ci --reporters=default --reporters=jest-junit
--   JEST_JUNIT_OUTPUT_FILE=$TEST_REPORT
--
-- Fixtures: tests/fixtures/testrun/jest-30.5.2-junit-16.0.0/, recorded from
-- Jest 30.5.2 with jest-junit 16.0.0.
--
-- The suite's args go first: --reporters takes a list, so a path after it is
-- read as one more reporter, and jest fails to load it before running a test.
--
-- Jest has no JUnit output of its own; the project must have jest-junit
-- installed (a missing reporter makes jest fail before running anything, and
-- no report is an error). --ci turns off snapshot writing, so a run cannot
-- pass by recording what it produced. The reporter's settings come from the
-- environment the adapter sets; a project's package.json "jest-junit" block
-- can still rename suites and cases, which changes ids but not results.
-- jest.retryTimes() inside a test file reruns failures and the report shows
-- only the last attempt; that is a known gap.
--
-- Per test: <failure> -> fail; <error> -> error; <skipped> -> skip; else
-- pass. jest-junit writes the same "<describe> <test>" as classname and
-- name; the id is that name, prefixed with the classname only when they
-- differ. A test outside any describe comes out as " <test>", with the
-- space the empty describe left; the id drops it, so a test_ref names the
-- test as written. With no tests jest exits 1 and still writes an empty
-- report: no_tests.
local common = require("testrun.adapters.common")
local vitest = require("testrun.adapters.vitest")

local M = {
  name = "jest", trust = "parsed", report = "junit", env_allow = { "NODE_PATH", "NVM_DIR" },
  env = {
    CI = "1",
    JEST_JUNIT_OUTPUT_FILE = "${TEST_REPORT}",
    JEST_JUNIT_REPORT_TEST_SUITE_ERRORS = "true",
  },
}

M.REFUSED = {
  ["--reporters="] = "testrun selects the reporters",
  ["--watch"] = "watch mode never ends",
  ["--watchAll"] = "watch mode never ends",
  ["--onlyFailures"] = "a run must select its tests, not the last run's failures",
  ["-f"] = "a run must select its tests, not the last run's failures",
  ["--onlyChanged"] = "a run must select its tests, not the working tree's changes",
  ["-o"] = "a run must select its tests, not the working tree's changes",
  ["--changedSince="] = "a run must select its tests, not the working tree's changes",
  ["--lastCommit"] = "a run must select its tests, not the last commit's",
  ["--updateSnapshot"] = "writes snapshots, so a run passes by recording what it produced",
  ["-u"] = "writes snapshots, so a run passes by recording what it produced",
  ["--ci=false"] = "testrun runs jest with --ci",
  ["--no-ci"] = "testrun runs jest with --ci",
  ["--config="] = "another config can set reporters testrun cannot see",
  ["-c"] = "another config can set reporters testrun cannot see",
  ["--shard="] = "runs part of the suite; shards are the runner's job",
  ["@*"] = "a response file hides arguments from testrun",
}

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("jest", suite, ctx.vars, { "npx", "jest" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local okargs, aerr = common.check_cmd_and_args(argv, args, function(list, where)
    return common.refuse_args("jest", list, M.REFUSED, where)
  end)
  if not okargs then return nil, aerr end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  for _, a in ipairs({ "--ci", "--reporters=default", "--reporters=jest-junit" }) do argv[#argv + 1] = a end
  return argv
end

function M.parse(report, code)
  local res = common.result(M.trust)
  if report == nil then
    res.trust = "exit_only"
    return common.fail(res, "error", string.format("jest wrote no report (exit %s; is jest-junit installed?)",
      tostring(code)))
  end
  return vitest.read_junit(res, report, "jest", function(c)
    local cls, name = c.classname:match("^%s*(.-)%s*$"), c.name:match("^%s*(.-)%s*$")
    if cls ~= "" and cls ~= name then return cls .. "::" .. name end
    return name
  end)
end

return M
