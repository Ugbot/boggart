-- testrun/tool.lua -- the `test_run` agent tool (docs/testrun.md, "The test_run
-- tool").
--
--   test_run{ profile, suites, labels, mode, jobs, list }   run the manifest
--   test_run{ criterion = N }                              prove one criterion
--   test_run{ until_fail = { id, n } }                     hunt one flaky test
--   test_run{ quarantine = { test, ... } }                 propose, never approve
--   test_run{ init = true }                                write a draft manifest
--
-- The same runner `boggart test` and `boggart tracker prove` drive, so what the
-- model is told is the runner's verdict, not its own reading of a log. With
-- `criterion`, the result is recorded on the tracker with source=runner and
-- the verdict digest: the tool ran the tests itself, which is what a strict
-- close believes (the `tracker` tool, where the model only says a result,
-- records source=agent).
--
-- The tool runs the commands a checkout's boggart.tests.lua declares and no
-- others: the model picks a profile, suites or labels, never an argv. So it
-- has a permission class of its own (M.asks, read by perm.GATED_IF): it runs
-- without an ask, headless included, when the manifest it would run is one
-- a person let in -- tracked by git and unchanged from HEAD, inside the
-- workspace. A manifest the agent wrote or edited, one outside the
-- workspace, an inferred one (no manifest: the commands are a guess) and
-- init (it writes a file) ask as any exec tool does.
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

-- asks(input, st) -> true when this call needs a yes, false when the
-- manifest's own argv is all it can run (see the header). Called by perm in
-- smart mode; st.workspace, when set, is the workspace.
function M.asks(a, st)
  if type(a) ~= "table" then return true end
  if a.init then return true end
  -- remote runs nothing here: a registered backend tests the pushed commit
  if a.remote and (a.criterion == nil or a.criterion == "") then return false end
  local perm = require("perm")
  local ws = type(st) == "table" and st.workspace or nil
  local root
  if a.root ~= nil and a.root ~= "" then
    root = (tostring(a.root):gsub("/+$", ""))
    if perm.outside_workspace(root, ws) then return true end
    root = perm.target_of(root, ws) or root
  else
    local from = (type(ws) == "string" and ws ~= "") and ws or require("uv").cwd()
    root = require("testrun.cli").find_root(from)
    if not root or perm.outside_workspace(root, ws) then return true end
  end
  local MANIFEST = require("testrun.load").MANIFEST
  local lst = require("uv").fs_lstat(root .. "/" .. MANIFEST)
  -- a link's target could be any file the agent can write
  if not lst or lst.type ~= "file" then return true end
  local ship = require("ship")
  local _, tracked = ship.git_any(root, { "ls-files", "--error-unmatch", "--", MANIFEST })
  if tracked ~= 0 then return true end
  local out, code = ship.git_any(root, { "status", "--porcelain", "--", MANIFEST })
  return code ~= 0 or (out or "") ~= ""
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

  if a.until_fail ~= nil or a.quarantine ~= nil then return M.one_test(a, ctx) end

  if a.remote then
    if a.criterion ~= nil and a.criterion ~= "" then
      -- a criterion's result is recorded as the runner's; a remote verdict
      -- is a backend's word about a pushed commit, not this checkout's run
      return "Error: remote runs a profile on a remote backend; drop criterion"
    end
    return M.remote_text(M.remote(a, ctx))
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

-- until_fail and quarantine: both are about one test of this checkout.
function M.one_test(a, ctx)
  local want = a.until_fail or a.quarantine
  if a.until_fail and a.quarantine or type(want) ~= "table" then
    return "Error: until_fail is { id, n } and quarantine { test, owner, ticket, days, reason }, one of them at a time"
  end
  if a.remote or a.list or a.mode == "gate" or (a.criterion ~= nil and a.criterion ~= "") or list_of(a.suites) or list_of(a.labels) then
    return "Error: until_fail and quarantine name their own test; drop remote, list, mode, criterion, suites and labels"
  end
  local testrun = require("testrun")
  local m, err = testrun.load((root_of(a, ctx)))
  if not m then return "Error: manifest: " .. tostring(err) end
  if a.until_fail then
    local r, uerr = require("testrun.cli").until_fail(m, { id = want.id, n = want.n or 20 }, ctx.run_opts)
    if not r then return "Error: " .. uerr end
    return string.format("status: %s\n%s", r.status, testrun.until_fail_text(r))
  end
  local q = require("testrun.quarantine")
  local p, perr = testrun.plan(m, {})
  if not p then return "Error: " .. tostring(perr) end
  local okq, e, qerr = pcall(q.propose, p, { test = want.test, owner = want.owner, ticket = want.ticket, days = want.days,
                                             reason = want.reason, by = "agent" })
  if not okq then return "Error: the quarantine list cannot be written: " .. tostring(type(e) == "table" and e.code or e) end
  if not e then return "Error: " .. tostring(qerr) end
  return q.line(e) .. "\n" .. q.PENDING:format(e.id)
end

-- remote(args, ctx) -> verdict table from testrun.remote.call: status, exit,
-- reasons, and whatever the backend adds (run_id, digest, counts). With no
-- backend registered it is infra 'no remote backend'.
function M.remote(a, ctx)
  a, ctx = a or {}, ctx or {}
  local req = {
    profile = (a.profile ~= nil and a.profile ~= "") and tostring(a.profile) or nil,
    suites = list_of(a.suites), labels = list_of(a.labels),
    root = (root_of(a, ctx)), list = a.list and true or nil,
    mode = (a.mode ~= nil and a.mode ~= "") and tostring(a.mode) or nil,
    backend = (a.backend ~= nil and a.backend ~= "") and tostring(a.backend) or nil,
  }
  return require("testrun.remote").call(req, ctx.remote_opts)
end

-- The model's view of a remote verdict: the same first line as a local run,
-- then where it ran and why it is what it is.
function M.remote_text(v)
  if v.status == "planned" then
    return string.format("status: planned (remote %s, run %s): nothing was sent", tostring(v.backend), tostring(v.run_id))
  end
  local lines = { string.format("status: %s (exit %d)", v.status, v.exit) }
  local where = "remote" .. (v.backend and (" " .. tostring(v.backend)) or "")
  if v.run_id then where = where .. ", run " .. tostring(v.run_id) end
  if v.digest then where = where .. ", verdict " .. tostring(v.digest):sub(1, 16) end
  lines[#lines + 1] = where
  for i, r in ipairs(v.reasons or {}) do
    if i > 20 then lines[#lines + 1] = string.format("... and %d more", #v.reasons - 20) break end
    lines[#lines + 1] = "  " .. tostring(r)
  end
  return table.concat(lines, "\n")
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
      until_fail = { type = "object", description = "run one test up to n times and stop at the first failure, to find a flake",
        properties = { id = { type = "string", description = "<suite>::<test>" },
                       n = { type = "integer", description = "most runs (default 20, at most 1000)" } }, required = { "id" } },
      quarantine = { type = "object", description = "propose that a known-bad test runs without gating for a while; nothing changes until a person approves it",
        properties = { test = { type = "string", description = "<suite>::<test>" }, owner = { type = "string" }, ticket = { type = "string" },
                       days = { type = "integer", description = "1 to 90" }, reason = { type = "string" } },
        required = { "test", "owner", "ticket", "days", "reason" } },
      init = { type = "boolean", description = "write a draft boggart.tests.lua at root (default: the working directory) inferred from its files; runs nothing" },
      root = { type = "string", description = "project root (default: nearest boggart.tests.lua upward)" },
      remote = { type = "boolean", description = "run on a registered remote backend instead of this machine (it tests the pushed commit); infra when none is registered" },
      backend = { type = "string", description = "with remote: which registered backend (default: the most recent)" },
    },
  },
  -- It runs the manifest's commands: exec. Smart mode admits a committed
  -- manifest's argv without an ask (M.asks via perm.GATED_IF).
  effect = "exec",
  run = function(a) return M.run(a) end,
}

function M.register()
  if bog and bog.tools and bog.tools.register then bog.tools.register("test_run", M.tool) end
end

return M
