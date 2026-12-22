-- testrun/adapters/vitest.lua -- Vitest, read from its JUnit reporter.
--
--   npx vitest run --reporter=junit --outputFile=$TEST_REPORT --retry=0 <args>
--
-- Fixtures: tests/fixtures/testrun/vitest-3/, written to the JUnit shape
-- Vitest 3's junit reporter documents (not recorded from a run; see the
-- README there).
--
-- `run` turns watch mode off. --retry=0 on the command line beats a
-- test.retry in the project's config, which would rerun a failing test and
-- report only the last attempt. A test's own { retry: N } option is not
-- reachable from the command line and does not show in the report; that is a
-- known gap, like a silent pytest rerun plugin.
--
-- Per test: <failure> -> fail; <error> -> error; <skipped> -> skip (skip,
-- todo); else pass. The id is <file>::<describe > test>. Vitest exits 1 when
-- it finds no test files; with no report that is an error, an empty report
-- is no_tests.
local common = require("testrun.adapters.common")
local junit = require("testrun.junit")

local M = { name = "vitest", trust = "parsed", report = "junit", env_allow = { "NODE_PATH", "NVM_DIR" },
            env = { CI = "1" } }

M.RETRY = "retries hide flaky tests; the runner owns retries"
M.REFUSED = {
  ["--reporter="] = "testrun selects the junit reporter",
  ["--outputFile="] = "testrun writes the report to $TEST_REPORT",
  ["--outputFile.*"] = "testrun writes the report to $TEST_REPORT",
  ["--retry="] = M.RETRY,
  ["--watch"] = "watch mode never ends",
  ["-w"] = "watch mode never ends",
  ["--changed="] = "a run must select its tests, not the working tree's changes",
  ["--config="] = "another config can set reporters and retries testrun cannot see",
  ["-c"] = "another config can set reporters and retries testrun cannot see",
  ["--workspace="] = "another config can set reporters and retries testrun cannot see",
  ["--project="] = "another config can set reporters and retries testrun cannot see",
  ["--shard="] = "runs part of the suite; shards are the runner's job",
  ["@*"] = "a response file hides arguments from testrun",
}

-- Shared by vitest and jest: JUnit testcases -> records.
function M.read_junit(res, report, tool, id_of)
  local cases, err = junit.read(report)
  if not cases then return common.fail(res, "error", err) end
  for _, c in ipairs(cases) do
    if c.reruns > 0 then
      return common.fail(res, "error", string.format("%s: test '%s' has rerun entries in the report", tool, c.name))
    end
    local st = "pass"
    if c.error then st = "error"
    elseif c.failure then st = "fail"
    elseif c.skipped then st = "skip" end
    common.add(res, { id = id_of(c), status = st, ms = junit.ms(c.time) })
  end
  if #cases == 0 then return common.fail(res, "no_tests", tool .. " report has no tests") end
  return common.check_unique(res, tool)
end

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("vitest", suite, ctx.vars, { "npx", "vitest", "run" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local okargs, aerr = common.check_cmd_and_args(argv, args, function(list, where)
    return common.refuse_args("vitest", list, M.REFUSED, where)
  end)
  if not okargs then return nil, aerr end
  if not ctx.report then return nil, "vitest: no report path" end
  for _, a in ipairs({ "--reporter=junit", "--outputFile=" .. ctx.report, "--retry=0" }) do argv[#argv + 1] = a end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return argv
end

function M.parse(report, code)
  local res = common.result(M.trust)
  if report == nil then
    res.trust = "exit_only"
    return common.fail(res, "error", string.format("vitest wrote no report (exit %s)", tostring(code)))
  end
  return M.read_junit(res, report, "vitest", function(c)
    return c.classname ~= "" and (c.classname .. "::" .. c.name) or c.name
  end)
end

return M
