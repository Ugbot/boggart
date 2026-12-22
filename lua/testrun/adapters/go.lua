-- testrun/adapters/go.lua -- `go test`, read from its -json event stream.
--
--   go test -json -count=1 <args>            (args default: ./...)
--
-- Recorded against go 1.26.5 (tests/fixtures/testrun/go-1.26.5/).
--
-- -json makes go print one test2json event per line on stdout; the step's
-- log holds them (stderr is merged in, and a line that is not an event is
-- ignored). -count=1 turns the test cache off: a cached result is a result
-- from some earlier tree, not this one.
--
-- Per test (Package + Test, subtests as Parent/sub): the last of pass, fail,
-- skip -> pass, fail, skip. A test with a run event and no outcome (the
-- binary died under it) is an error. A package that failed with no failed
-- test of its own is one error record: <pkg>::(build) when the test binary
-- did not compile (FailedBuild), else <pkg>::(package) (TestMain exited,
-- a panic outside a test). A package with no test files is not a test.
-- The id is <package>::<test>.
local common = require("testrun.adapters.common")
local json = require("json")

local M = {
  name = "go", trust = "parsed", report = "log",
  env_allow = { "GOPATH", "GOROOT", "GOCACHE", "GOMODCACHE", "GOPROXY", "GOPRIVATE", "GONOSUMDB", "GONOPROXY",
                "GOTOOLCHAIN", "CGO_ENABLED", "CC", "CXX" },
}

M.FORCED = { "-json", "-count=1" }

M.REFUSED = {
  ["-json="] = "testrun reads go test's -json stream",
  ["-count="] = "a count other than 1 repeats tests or reuses cached results; the runner owns retries",
  ["-test.count="] = "a count other than 1 repeats tests; the runner owns retries",
  ["-failfast"] = "stops at the first failure, so the rest is never reported",
  ["-exec="] = "a wrapper program decides what runs",
  ["-toolexec="] = "a wrapper program decides what runs",
  ["-o="] = "builds the test binary instead of running it",
  ["-c"] = "builds the test binary instead of running it",
  ["-list="] = "lists tests instead of running them",
  ["-args"] = "passes the rest to the test binary, past what testrun can check",
  ["@*"] = "a response file hides arguments from testrun",
}

-- GOFLAGS adds flags to every go command, past the command line testrun owns.
M.ENV_ARGS = { "GOFLAGS" }

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("go", suite, ctx.vars, { "go", "test" })
  if not argv then return nil, err end
  if common.program_name(argv) ~= "go" or argv[2] ~= "test" then
    return nil, "go: cmd must be go test (the flags are forced after 'test')"
  end
  local args = common.expand_all(suite.args, ctx.vars)
  local flags = {}
  for i = 3, #argv do flags[#flags + 1] = argv[i] end
  local okr, rerr = common.refuse_args("go", flags, M.REFUSED, "cmd")
  if not okr then return nil, rerr end
  okr, rerr = common.refuse_args("go", args, M.REFUSED, "args")
  if not okr then return nil, rerr end
  local out = { argv[1], "test" }
  for _, a in ipairs(M.FORCED) do out[#out + 1] = a end
  for _, a in ipairs(flags) do out[#out + 1] = a end
  local any_pkg = #flags > 0
  for _, a in ipairs(args) do
    out[#out + 1] = a
    if a:sub(1, 1) ~= "-" then any_pkg = true end
  end
  if not any_pkg then out[#out + 1] = "./..." end
  local note
  for _, k in ipairs(M.ENV_ARGS) do
    if ctx.env and ctx.env[k] ~= nil then
      note = common.downgrade(note, "exit_only",
        string.format("go: the environment sets %s, which adds flags testrun cannot see", k))
    end
  end
  return out, nil, note
end

local OUTCOME = { pass = "pass", fail = "fail", skip = "skip" }

function M.parse(report, code, _, info)
  local res = common.result(M.trust)
  if report == nil then return common.fail(res, "error", "go: no output") end
  if info and info.truncated then return common.fail(res, "error", "go: output was truncated, the stream is incomplete") end
  local tests, order, pkgs, porder = {}, {}, {}, {}
  local events = 0
  for line in (report .. "\n"):gmatch("([^\n]*)\n") do
    if line:sub(1, 1) == "{" then
      local okj, e = pcall(json.decode, line)
      if okj and type(e) == "table" and type(e.Action) == "string" and type(e.Package) == "string" then
        events = events + 1
        if type(e.Test) == "string" then
          local id = e.Package .. "::" .. e.Test
          local t = tests[id]
          if not t then
            t = { id = id, pkg = e.Package }
            tests[id] = t
            order[#order + 1] = t
          end
          if OUTCOME[e.Action] then
            if t.status then t.repeated = true end
            t.status, t.elapsed = OUTCOME[e.Action], tonumber(e.Elapsed)
          end
        else
          local p = pkgs[e.Package]
          if not p then
            p = { name = e.Package }
            pkgs[e.Package] = p
            porder[#porder + 1] = p
          end
          if OUTCOME[e.Action] then p.status = e.Action end
          if type(e.FailedBuild) == "string" then p.failed_build = e.FailedBuild end
        end
      end
    end
  end
  if events == 0 then
    return common.fail(res, "error", string.format("go: no test2json events in the output (exit %s)", tostring(code)))
  end
  local failed_in = {}
  for _, t in ipairs(order) do
    if t.repeated then
      return common.fail(res, "error", string.format("go: test '%s' ran more than once (rerun?)", t.id))
    end
    local st = t.status or "error"
    common.add(res, { id = t.id, status = st, ms = t.elapsed and math.floor(t.elapsed * 1000 + 0.5) or nil,
                      message = not t.status and "the test started and never finished" or nil })
    if st == "fail" or st == "error" then failed_in[t.pkg] = true end
  end
  for _, p in ipairs(porder) do
    if p.status == "fail" and not failed_in[p.name] then
      if p.failed_build then
        common.add(res, { id = p.name .. "::(build)", status = "error", message = "build failed: " .. p.failed_build })
      else
        common.add(res, { id = p.name .. "::(package)", status = "error",
                          message = "the package failed outside any test" })
      end
    elseif p.status == nil and not failed_in[p.name] and code ~= 0 then
      common.add(res, { id = p.name .. "::(package)", status = "error", message = "the package never finished" })
    end
  end
  if #res.tests == 0 then return common.fail(res, "no_tests", "go: no tests ran (no test files, or -run matched none)") end
  return res
end

-- select(ids, argv) -> args | nil: a -run anchored on each top-level test
-- (ids are <package>::Test[/sub]; a subtest runs under its parent, so the
-- parent is what is selected). nil when the suite has its own -run.
function M.select(ids, argv)
  if #ids == 0 or common.selects(argv, { "-run", "-test.run" }) then return nil end
  local names = {}
  for i, id in ipairs(ids) do
    local top = (tostring(id):match("([^:]+)$") or ""):match("^[^/]+") or ""
    if not top:match("^[%a_][%w_]*$") then return nil end
    names[i] = top
  end
  return { "-run", "^(" .. table.concat(names, "|") .. ")$" }
end

return M
