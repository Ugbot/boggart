-- testrun/adapters -- how a suite's tool is run and how its report is read
-- (docs/testrun.md, "Adapters").
--
--   local adapters = require("testrun.adapters")
--   local a = adapters.get("ctest")
--   local argv, err = a.argv(suite, { vars = vars, report = path })
--   local res = a.parse(report_text, exit_code, suite)
--
-- An adapter is a table:
--   name       its name in a manifest (suite "x" { adapter = name })
--   trust      what a parsed result is worth: "parsed" (per-test records from a
--              machine report) or "exit_only" (the exit code and nothing else)
--   report     where parse() reads from: "junit" (the step's $TEST_REPORT),
--              "log" (the step's spooled output) or nil (nothing: exit code only)
--   report_file  for "junit": the report's path under the step's report/
--              dir when the tool does not write $TEST_REPORT itself
--              (nextest writes under its store dir); default junit.xml
--   needs_cmd  true when the suite must declare cmd (the plan checks it)
--   env_allow  parent variables the tool needs, added to the step's allow-list
--   env_home   { NAME = subdir }: a tool's installation dir under the real HOME,
--              set when the parent does not set NAME and the dir exists (the
--              step's own HOME is private)
--   env        variables set for the tool; the suite's own env overrides them
--   argv(suite, ctx) -> argv, nil, note | nil, err
--              the command, forcing machine output. ctx.vars are the token
--              values, ctx.report the absolute $TEST_REPORT path, ctx.env the
--              child environment, ctx.report_dir the dir holding it and
--              ctx.write(name, text) -> path writes a file there (a config
--              that names the report path). At trust=parsed the adapter owns the whole
--              command line: args (in cmd or args) that would undo a forced
--              flag, rerun tests or pull options from elsewhere (presets,
--              scripts, response files) are refused; anything else it cannot
--              vouch for comes back as note = { trust = "exit_only",
--              reasons = {...} }, which lowers the step's trust and lands in
--              its trust_reasons.
--   probe(argv, ctx) -> true | nil, reason   (optional)
--              checked once per run per tool before the first suite using it
--              starts; a refusal makes those suites infra (ctest version gate)
--   parse(report, code, suite, info) -> result
--              report is the text (nil when there is none), code the exit code,
--              info.truncated true when the step's output hit its cap
--
-- result = { status = "ok" | "no_tests" | "error", reason = string|nil,
--            trust = "parsed" | "exit_only",
--            tests = { { id, status = "pass"|"fail"|"skip"|"error", ms, message }... },
--            counts = { pass, fail, skip, error } }
-- "error" means the report cannot be believed (missing, malformed, reruns in
-- it, a tool error exit); "no_tests" means it ran and found nothing to run.
-- Neither is ever a pass. How the records and the exit code combine into the
-- run's verdict is the verdict's job, not an adapter's.
local M = {}

local common = require("testrun.adapters.common")

M.TRUST = common.TRUST
M.weakest = common.weakest

M.registry = {}

function M.register(a)
  assert(type(a) == "table" and type(a.name) == "string", "testrun.adapters.register: adapter needs a name")
  assert(type(a.argv) == "function" and type(a.parse) == "function",
    "testrun.adapters.register: adapter needs argv and parse")
  assert(M.TRUST[a.trust], "testrun.adapters.register: adapter needs a trust level")
  M.registry[a.name] = a
  return a
end

function M.get(name) return M.registry[name] end

function M.names()
  local t = {}
  for n in pairs(M.registry) do t[#t + 1] = n end
  table.sort(t)
  return t
end

for _, n in ipairs({ "exit", "ctest", "pytest", "tap", "go", "nextest", "cargo", "vitest", "jest", "busted", "boggart" }) do
  M.register(require("testrun.adapters." .. n))
end

return M
