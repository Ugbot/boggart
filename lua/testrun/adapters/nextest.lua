-- testrun/adapters/nextest.lua -- cargo-nextest, read from its JUnit report.
--
--   cargo nextest run --config-file <report>/nextest.toml --profile default
--                     --retries 0 --no-fail-fast <args>
--
-- Versions recorded: cargo-nextest 0.9.154 (tests/fixtures/testrun/
-- nextest-0.9.154/).
--
-- nextest takes its JUnit path from a config file, not the command line, so
-- argv() writes one into the step's report dir: profile "default" with
-- retries = 0 and a JUnit report, and the store dir under report/, which puts
-- the report at report/nextest/default/junit.xml. --config-file replaces the
-- project's .config/nextest.toml, so a project's retries, overrides and test
-- groups cannot rerun a flake behind the runner's back (they do not apply
-- under testrun at all). --retries 0 also beats NEXTEST_RETRIES. The config
-- asks for #[ignore]d tests in the report (report-skipped = "ignored"), which
-- nextest leaves out by default; a test a filterset leaves out is not listed.
--
-- Per test: <failure> -> fail; <error> -> error; <skipped> -> skip; else
-- pass. <flakyFailure>/<rerunFailure> entries or a test listed twice mean it
-- ran more than once: error. The id is <binary id>::<test name>.
--
-- Exit codes (nextest's NextestExitCode): 0 ok, 100 tests failed, 4 no tests
-- ran (whatever the report lists as ignored), 101 the build failed (one error record, <suite>::(build), so the suite
-- fails rather than going inconclusive); anything else with no report is an
-- error (setup, filter or list failures).
local common = require("testrun.adapters.common")
local junit = require("testrun.junit")

local M = {
  name = "nextest", trust = "parsed", report = "junit", report_file = "nextest/default/junit.xml",
  env_allow = { "CARGO_HOME", "RUSTUP_HOME", "CARGO_TARGET_DIR", "RUSTUP_TOOLCHAIN", "RUSTFLAGS" },
  -- The toolchains only. CARGO_HOME can hold a registry token, so it passes
  -- through when the parent sets it and is never pointed at ~/.cargo here.
  env_home = { RUSTUP_HOME = ".rustup" },
}

M.REFUSED = {
  ["--config-file="] = "testrun writes nextest's config (retries off, the JUnit path)",
  ["--tool-config-file="] = "tool config can add retries and profiles testrun cannot see",
  ["--profile="] = "testrun selects the profile it wrote",
  ["-P*"] = "testrun selects the profile it wrote",
  ["--retries="] = "retries hide flaky tests; the runner owns retries",
  ["--archive-file="] = "runs tests from an archive, not this tree",
  ["--binaries-metadata="] = "runs prebuilt binaries, not this tree",
  ["--cargo-metadata="] = "runs prebuilt binaries, not this tree",
  ["--workspace-remap="] = "runs prebuilt binaries, not this tree",
  ["--target-dir-remap="] = "runs prebuilt binaries, not this tree",
  ["@*"] = "a response file hides arguments from testrun",
}

-- Variables nextest reads as option defaults.
M.ENV_ARGS = { "NEXTEST_PROFILE", "NEXTEST_TOOL_CONFIG_FILE", "NEXTEST_HIDE_PROGRESS_BAR" }

local function toml_str(s)
  return '"' .. tostring(s):gsub('[\\"]', function(c) return "\\" .. c end) .. '"'
end

function M.config(store_dir)
  return table.concat({
    "# Written by boggart testrun for one step; replaces .config/nextest.toml.",
    "[store]",
    "dir = " .. toml_str(store_dir),
    "",
    "[profile.default]",
    "retries = 0",
    "fail-fast = false",
    "",
    "[profile.default.junit]",
    'path = "junit.xml"',
    'report-skipped = "ignored"',
    "",
  }, "\n")
end

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("nextest", suite, ctx.vars, { "cargo", "nextest", "run" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local okargs, aerr = common.check_cmd_and_args(argv, args, function(list, where)
    return common.refuse_args("nextest", list, M.REFUSED, where)
  end)
  if not okargs then return nil, aerr end
  if not (ctx.write and ctx.report_dir) then return nil, "nextest: no report dir to write its config into" end
  local cfg, werr = ctx.write("nextest.toml", M.config(ctx.report_dir .. "/nextest"))
  if not cfg then return nil, "nextest: cannot write its config: " .. tostring(werr) end
  for _, a in ipairs({ "--config-file", cfg, "--profile", "default", "--retries", "0", "--no-fail-fast" }) do
    argv[#argv + 1] = a
  end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local note
  for _, k in ipairs(M.ENV_ARGS) do
    if ctx.env and ctx.env[k] ~= nil then
      note = common.downgrade(note, "exit_only",
        string.format("nextest: the environment sets %s, which changes options testrun cannot see", k))
    end
  end
  return argv, nil, note
end

M.EXIT = { ok = 0, no_tests = 4, failed = 100, build_failed = 101 }

-- probe(argv, ctx): is there a nextest at all? cargo answers a command it does
-- not have with 101, which is also nextest's code for a build that failed, so
-- a machine without cargo-nextest would read as a broken project. Any other
-- trouble is left for the run itself to report.
function M.probe(argv, ctx)
  local cmd = {}
  for i, a in ipairs(argv) do
    cmd[i] = a
    if a == "nextest" then
      cmd[i + 1] = "--version"
      local r = ctx.run(cmd)
      if r and r.code == M.EXIT.build_failed and tostring(r.out):find("no such %l*command") then
        return nil, string.format("`%s` has no nextest command: install cargo-nextest", tostring(argv[1]))
      end
      return true
    end
  end
  return true
end

function M.parse(report, code, suite)
  local res = common.result(M.trust)
  if report == nil then
    if code == M.EXIT.build_failed then
      common.add(res, { id = (suite and suite.name or "nextest") .. "::(build)", status = "error",
                        message = "cargo build failed (exit 101)" })
      return res
    end
    if code == M.EXIT.no_tests then return common.fail(res, "no_tests", "nextest ran no tests (exit 4)") end
    res.trust = "exit_only"
    return common.fail(res, "error", string.format("nextest wrote no report (exit %s)", tostring(code)))
  end
  local cases, err = junit.read(report)
  if not cases then return common.fail(res, "error", err) end
  for _, c in ipairs(cases) do
    if c.reruns > 0 then
      return common.fail(res, "error",
        string.format("nextest: test '%s::%s' has retry entries in the report", c.classname, c.name))
    end
    local st = "pass"
    if c.error then st = "error"
    elseif c.failure then st = "fail"
    elseif c.skipped then st = "skip" end
    common.add(res, { id = c.classname ~= "" and (c.classname .. "::" .. c.name) or c.name, status = st,
                      ms = junit.ms(c.time) })
  end
  if code == M.EXIT.no_tests then return common.fail(res, "no_tests", "nextest ran no tests (exit 4)") end
  if #cases == 0 then return common.fail(res, "no_tests", "nextest report has no tests") end
  return common.check_unique(res, "nextest")
end

-- select(ids, argv) -> args | nil: a filterset naming each test (ids are
-- <binary id>::<test path>). Where the binary id ends is not knowable from the
-- id alone, so each test is matched by its last path segment (test(~name)):
-- possibly a few more tests than named, never fewer. nil when the suite has
-- its own -E or a name is not an identifier.
function M.select(ids, argv)
  if #ids == 0 or common.selects(argv, { "-E", "--filterset", "--filter-expr" }) then return nil end
  local parts = {}
  for i, id in ipairs(ids) do
    local leaf = common.leaf(id)
    if not leaf:match("^[%a_][%w_]*$") then return nil end
    parts[i] = "test(~" .. leaf .. ")"
  end
  return { "-E", table.concat(parts, " | ") }
end

return M
