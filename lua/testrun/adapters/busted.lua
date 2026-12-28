-- testrun/adapters/busted.lua -- busted (Lua), read from its JSON output.
--
--   busted -o <report>/busted_json.lua <args>
--
-- Versions recorded: busted 2.3.0 on Lua 5.5 (tests/fixtures/testrun/
-- busted-2.3.0/).
--
-- busted_json.lua is an output handler argv() writes (M.HANDLER), not busted's
-- own "json": that one encodes whole test elements, and busted 2.3.0 cannot
-- encode the element of a pending() block (it holds a function), so one such
-- block loses the entire report. Ours prints the same object with plain fields
-- only: { successes, failures, errors, pendings, duration }, one line on stdout
-- when the run ends, which the step's log holds along with anything the tests
-- printed. The last line that decodes to such an object is the report; no such
-- line is an error.
--
-- Per element: successes -> pass, failures -> fail, errors -> error,
-- pendings -> skip. The id is the full name ("describe it"); a name seen
-- twice gets its source line appended (two tests may share a name). An error
-- with no test around it is an error record: a spec file that does not load is
-- named by its path, anything else "(load) " and its source line or message.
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

-- The output handler, run by busted's own Lua (5.1 to 5.5, LuaJIT).
M.HANDLER = [=[
-- Written by boggart testrun for one step: busted's results as one JSON line.
local json = require("dkjson")
return function()
  local busted = require("busted")
  local handler = require("busted.outputHandlers.base")()
  local function str(v) if v ~= nil then return tostring(v) end end
  local function trace(t)
    if type(t) ~= "table" or not (t.short_src or t.source) then return nil end
    return { short_src = str(t.short_src or t.source), currentline = tonumber(t.currentline) }
  end
  local function plain(list)
    local out = {}
    for i, e in ipairs(list) do
      local el = type(e.element) == "table" and e.element or {}
      out[i] = { name = str(e.name), message = str(e.message), trace = trace(e.trace) or trace(el.trace),
                 element = { name = str(el.name), descriptor = str(el.descriptor), duration = tonumber(el.duration) } }
    end
    return out
  end
  busted.subscribe({ "suite", "end" }, function()
    io.write("\n", json.encode({ successes = plain(handler.successes), failures = plain(handler.failures),
      errors = plain(handler.errors), pendings = plain(handler.pendings),
      duration = handler.getDuration() }), "\n")
    io.flush()
    return nil, true
  end)
  return handler
end
]=]

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("busted", suite, ctx.vars, { "busted" })
  if not argv then return nil, err end
  local args = common.expand_all(suite.args, ctx.vars)
  local okargs, aerr = common.check_cmd_and_args(argv, args, function(list, where)
    return common.refuse_args("busted", list, M.REFUSED, where)
  end)
  if not okargs then return nil, aerr end
  if not ctx.write then return nil, "busted: no report dir to write its output handler into" end
  local handler, werr = ctx.write("busted_json.lua", M.HANDLER)
  if not handler then return nil, "busted: cannot write its output handler: " .. tostring(werr) end
  argv[#argv + 1] = "-o"
  argv[#argv + 1] = handler
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return argv
end

local KINDS = { { "successes", "pass" }, { "failures", "fail" }, { "errors", "error" }, { "pendings", "skip" } }

local function is_report(t)
  return type(t) == "table" and type(t.successes) == "table" and type(t.failures) == "table"
    and type(t.errors) == "table" and type(t.pendings) == "table"
end

-- The last line of the log that decodes to the handler's object.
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
      local msg = type(e) == "table" and type(e.message) == "string" and e.message or nil
      recs[#recs + 1] = { id = name or ("(load) " .. (where(e) or (msg and msg:match("^[^\n]+")) or "?")),
                          status = k[2], ms = ms, where = where(e), message = msg }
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
