-- testrun/tool.lua -- the `test_run` agent tool (docs/testrun.md, "The test_run
-- tool").
--
--   test_run{ profile, suites, labels, mode, jobs, list }   run the manifest
--   test_run{ criterion = N }                              prove one criterion
--   test_run{ init = true }                                write a draft manifest
--
-- The same runner `boggart test` and `boggart tracker prove` drive, so what the
-- model is told is the runner's verdict, not its own reading of a log. With
-- `criterion`, the result is recorded on the tracker with source=runner and
-- the verdict digest: the tool ran the tests itself, which is what a strict
-- close believes (the `tracker` tool, where the model only says a result,
-- records source=agent).
--
-- The tool runs the commands a checkout's boggart.tests.lua declares, so it is
-- an exec tool and asks like bash does. A permission class that admits just
-- the manifest's argv without an ask is a separate piece of work.
local M = {}

-- "a,b" or { "a", "b" } -> { "a", "b" } | nil
local function list_of(v)
  if v == nil or v == "" then return nil end
  local out = {}
  if type(v) == "table" then
    for _, x in ipairs(v) do if tostring(x) ~= "" then out[#out + 1] = tostring(x) end end
  else
    for x in tostring(v):gmatch("[^,%s]+") do out[#out + 1] = x end
  end
  return #out > 0 and out or nil
end

-- The project root: the one asked for, else the nearest manifest at or above
-- the working directory, else the working directory.
local function root_of(a, ctx)
  if a.root and a.root ~= "" then return (tostring(a.root):gsub("/+$", "")) end
  local cwd = ctx.cwd or require("uv").cwd()
  return require("testrun.cli").find_root(cwd) or cwd, cwd
end

-- run(args, ctx) -> text
--   ctx.cwd        where to look for the manifest (default the process cwd)
--   ctx.run_opts   extra testrun.test opts (tests: base, evidence)
function M.run(a, ctx)
  a, ctx = a or {}, ctx or {}
  if a.mode ~= nil and a.mode ~= "" and a.mode ~= "loop" and a.mode ~= "gate" then
    return "Error: mode is loop or gate, not '" .. tostring(a.mode) .. "'"
  end

  if a.init then
    if (a.criterion ~= nil and a.criterion ~= "") or list_of(a.suites) or list_of(a.labels) or a.list then
      -- init runs nothing; a selection beside it would read as if it had.
      return "Error: init writes a manifest and runs nothing; drop criterion, suites, labels and list"
    end
    -- The working directory, not the nearest manifest upward: init is for a
    -- project that has none, and a parent's manifest is not this project's.
    local root = (a.root and a.root ~= "") and (tostring(a.root):gsub("/+$", "")) or ctx.cwd or require("uv").cwd()
    local path, err = require("testrun").init(root)
    if not path then return "Error: " .. tostring(err) end
    local f = io.open(path, "rb")
    local text = f and f:read("a") or ""
    if f then f:close() end
    -- The draft goes back to the model so it can review it in the same turn:
    -- an inferred guess is weaker than a declaration until someone checks it.
    return "wrote " .. path .. ": a draft inferred from what is at the root; review it, then commit it\n" .. text
  end

  if a.criterion ~= nil and a.criterion ~= "" then
    local id = math.tointeger(tonumber(a.criterion))
    if not id then return "Error: criterion is a criterion id (a whole number), not '" .. tostring(a.criterion) .. "'" end
    if list_of(a.suites) or list_of(a.labels) or a.list then
      -- The criterion's test_ref chooses what runs; a narrower selection could
      -- leave its test out and read as "matches nothing".
      return "Error: criterion picks its own tests; drop suites, labels and list"
    end
    local ro = { mode = (a.mode ~= nil and a.mode ~= "") and a.mode or nil, jobs = tonumber(a.jobs) }
    for k, v in pairs(ctx.run_opts or {}) do ro[k] = v end
    local r, err = require("tracker_prove").run{ criterion = id, root = root_of(a, ctx), profile = a.profile, run = ro }
    if not r then return "Error: " .. tostring(err) end
    return string.format("status: %s (exit %d)\n%s", r.status, r.exit_code, require("tracker_prove").text(r))
  end

  local argv = {}
  local function add(...) for _, x in ipairs{ ... } do argv[#argv + 1] = tostring(x) end end
  local root, cwd = root_of(a, ctx)
  if a.root and a.root ~= "" or cwd == nil then add("--root", root) end
  if a.profile and a.profile ~= "" then add("--profile", a.profile) end
  for _, s in ipairs(list_of(a.suites) or {}) do add("--suite", s) end
  for _, l in ipairs(list_of(a.labels) or {}) do add("--label", l) end
  if a.mode and a.mode ~= "" then add("--mode", a.mode) end
  if a.jobs then add("--jobs", a.jobs) end
  if a.list then add("--list") end
  local text, code = require("testrun.cli").main(argv, { cwd = cwd or root, run_opts = ctx.run_opts })
  if a.list then return text end
  local status = ({ [0] = "pass", "fail", "inconclusive", "infra" })[code] or "inconclusive"
  return string.format("status: %s (exit %d)\n%s", status, code, text)
end

M.tool = {
  description = "Run this project's declared builds and test suites (boggart.tests.lua) through Boggart's "
    .. "test runner and get its verdict: pass, fail, inconclusive or infra, with the failing tests named. "
    .. "Prefer this to running tests through bash: the verdict is the runner's, and only it can prove a "
    .. "tracker criterion. `criterion` runs that acceptance criterion's test_ref and records the result "
    .. "on the tracker as the runner's. `list` shows the plan and runs nothing. "
    .. "`init` writes a draft boggart.tests.lua inferred from the project's files (never over an existing one).",
  input_schema = {
    type = "object",
    properties = {
      profile = { type = "string", description = "the manifest's profile (e.g. quick, gate)" },
      suites = { type = "string", description = "comma-separated suite names to run (default: the profile's)" },
      labels = { type = "string", description = "comma-separated labels; only suites carrying one run" },
      mode = { type = "string", description = "loop (default) | gate" },
      jobs = { type = "integer", description = "suites at once (default 1)" },
      list = { type = "boolean", description = "print the plan and run nothing" },
      criterion = { type = "integer", description = "tracker criterion id: run its test_ref and record the result" },
      init = { type = "boolean", description = "write a draft boggart.tests.lua at root (default: the working directory) inferred from its files; runs nothing" },
      root = { type = "string", description = "project root (default: nearest boggart.tests.lua upward)" },
    },
  },
  -- It runs the manifest's commands: exec, asked like bash.
  effect = "exec",
  run = function(a) return M.run(a) end,
}

function M.register()
  if bog and bog.tools and bog.tools.register then bog.tools.register("test_run", M.tool) end
end

return M
