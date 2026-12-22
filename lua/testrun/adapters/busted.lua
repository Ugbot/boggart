-- testrun/adapters/busted.lua -- busted (Lua), read from its JSON output.
--
--   busted -o json <args>
--
-- Fixtures: tests/fixtures/testrun/busted-2/, written to the shape busted
-- 2's json output handler prints (not recorded from a run; see the README
-- there).
--
-- The json handler prints one object when the run ends, { successes,
-- failures, errors, pendings, duration }, on stdout, which the step's log
-- holds along with anything the tests printed. The last line that decodes to
-- such an object is the report; no such line is an error.
--
-- Per element: successes -> pass, failures -> fail, errors -> error,
-- pendings -> skip. The id is the full name ("describe it"); a name seen
-- twice gets its source line appended (two tests may share a name). An error
-- with no test around it (a spec file that does not load) is an error record
-- named after its file.
local common = require("testrun.adapters.common")
local json = require("json")

local M = { name = "busted", trust = "parsed", report = "log", env_allow = { "LUA_PATH", "LUA_CPATH",
  "LUA_PATH_5_4", "LUA_CPATH_5_4", "LUA_INIT" } }

M.REFUSED = {
  ["-o*"] = "testrun selects the json output handler",
  ["--output="] = "testrun selects the json output handler",
  ["--repeat="] = "repeats tests; the runner owns retries",
  ["--run="] = "a .busted task can set options testrun cannot see",
  ["-r*"] = "a .busted task can set options testrun cannot see",
  ["--config-file="] = "a config file can set options testrun cannot see",
  ["-f*"] = "a config file can set options testrun cannot see",
  ["--no-keep-going"] = "stops at the first file error, so the rest is never reported",
  ["@*"] = "a response file hides arguments from testrun",
}

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("busted", suite, ctx.vars, { "busted" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local okargs, aerr = common.check_cmd_and_args(argv, args, function(list, where)
    return common.refuse_args("busted", list, M.REFUSED, where)
  end)
  if not okargs then return nil, aerr end
  argv[#argv + 1] = "-o"
  argv[#argv + 1] = "json"
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return argv
end

local KINDS = { { "successes", "pass" }, { "failures", "fail" }, { "errors", "error" }, { "pendings", "skip" } }

local function is_report(t)
  return type(t) == "table" and type(t.successes) == "table" and type(t.failures) == "table"
    and type(t.errors) == "table" and type(t.pendings) == "table"
end

-- The last line of the log that decodes to the json handler's object.
function M.find_report(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  for i = #lines, 1, -1 do
    local l = lines[i]:gsub("\r$", "")
    if l:sub(1, 1) == "{" then
      local okj, t = pcall(json.decode, l)
      if okj and is_report(t) then return t end
    end
  end
  return nil
end

local function where(e)
  local tr = type(e) == "table" and (e.trace or (type(e.element) == "table" and e.element.trace)) or nil
  if type(tr) ~= "table" then return nil end
  local src = tr.short_src or tr.source
  if type(src) ~= "string" then return nil end
  return src .. (tonumber(tr.currentline) and (":" .. math.floor(tr.currentline)) or "")
end

function M.parse(report, code, _, info)
  local res = common.result(M.trust)
  if report == nil then return common.fail(res, "error", "busted: no output") end
  if info and info.truncated then return common.fail(res, "error", "busted: output was truncated") end
  local t = M.find_report(report)
  if not t then
    return common.fail(res, "error", string.format("busted: no json report in the output (exit %s)", tostring(code)))
  end
  local recs = {}
  for _, k in ipairs(KINDS) do
    for _, e in ipairs(t[k[1]]) do
      local name = type(e) == "table" and type(e.name) == "string" and e.name ~= "" and e.name or nil
      local ms
      if type(e) == "table" and type(e.element) == "table" and type(e.element.duration) == "number" then
        ms = math.floor(e.element.duration * 1000 + 0.5)
      end
      recs[#recs + 1] = { id = name or ("(load) " .. tostring(where(e) or "?")), status = k[2], ms = ms,
                          where = where(e),
                          message = type(e) == "table" and type(e.message) == "string" and e.message or nil }
    end
  end
  local seen = {}
  for _, r in ipairs(recs) do seen[r.id] = (seen[r.id] or 0) + 1 end
  for _, r in ipairs(recs) do
    if seen[r.id] > 1 and r.where then r.id = r.id .. " @" .. r.where end
    r.where = nil
    common.add(res, r)
  end
  if #res.tests == 0 then return common.fail(res, "no_tests", "busted: the report has no tests") end
  return common.check_unique(res, "busted")
end

return M
