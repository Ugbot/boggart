-- testrun/export.lua -- `boggart test export ctest`: the plan as a CTestTestfile.cmake,
-- for a machine that has ctest and no Boggart (docs/testrun.md, "Exporting to ctest").
--
--   local text, why = export.ctest(plan)
--   local path, why = export.write(plan, dir)
--
-- A build becomes a test that the suites needing it have as a fixture. What ctest has no
-- word for is named at the head of the file.
local dsl = require("testrun.dsl")

local M = { MARK = "# Written by `boggart test export ctest`" }

-- A quoted CMake argument; ${root} stays a variable, set at the head of the file.
local function quoted(s)
  s = tostring(s):gsub('[\\"$@]', "\\%0")
  return '"' .. s:gsub("\\%${root}", "${root}") .. '"'
end

-- A quoted CMake list.
local function list(items)
  local out = {}
  for i, x in ipairs(items or {}) do out[i] = tostring(x):gsub(";", "\\;") end
  return quoted(table.concat(out, ";"))
end

function M.ctest(plan)
  local cell = plan.cell or {}
  local vars = { ["cell.os"] = cell.os, ["cell.arch"] = cell.arch, ["cell.tier"] = cell.tier }
  local mult = (plan.settings and plan.settings.timeout_mult or 1) * (plan.profile and plan.profile.timeout_mult or 1)
  local lines = {
    M.MARK .. " from boggart.tests.lua. Do not edit it.",
    "# Not carried over: the private home and environment, retries, min_tests and the other",
    "# rules of the verdict, network, the sandbox and resource limits.",
    "set(root " .. quoted(plan.root) .. ")",
  }
  local function add(kind, st, name, props)
    local what = string.format("%s '%s'", kind, st.name)
    if not st.argv then return nil, what .. " has no cmd: the adapter " .. tostring(st.adapter) .. " makes it" end
    local argv, env, names = {}, {}, {}
    for _, l in ipairs({ st.argv, st.args or {} }) do
      for _, a in ipairs(l) do argv[#argv + 1] = dsl.expand(a, vars) end
    end
    for k in pairs(st.env or {}) do names[#names + 1] = k end
    table.sort(names)
    for i, k in ipairs(names) do env[i] = k .. "=" .. dsl.expand(st.env[k], vars) end
    for _, l in ipairs({ argv, env }) do
      for _, a in ipairs(l) do
        local token = a:match("%${run%.%a+}") or a:match("%${cell%.%a+}") or a:match("%$TEST_REPORT%f[^%w_]")
        if token then return nil, what .. " uses " .. token .. ", which only a run by Boggart has" end
      end
    end
    for i, a in ipairs(argv) do argv[i] = quoted(a) end
    lines[#lines + 1] = string.format("add_test(%s %s)", quoted(name), table.concat(argv, " "))
    lines[#lines + 1] = string.format("set_tests_properties(%s PROPERTIES WORKING_DIRECTORY %s TIMEOUT %d ENVIRONMENT %s %s)",
      quoted(name), quoted("${root}"), math.ceil(require("testrun.sched").timeout_for(st, mult)), list(env), table.concat(props, " "))
    return true
  end
  for _, b in ipairs(plan.builds) do
    local ok, why = add("build", b, "build:" .. b.name, { "FIXTURES_SETUP " .. quoted(b.name), 'LABELS "build"' })
    if not ok then return nil, why end
  end
  for _, s in ipairs(plan.suites) do
    local props = { "FIXTURES_REQUIRED " .. list(s.needs), "LABELS " .. list(s.labels), "RESOURCE_LOCK " .. list(s.locks) }
    if s.expect == "fail" then props[#props + 1] = "WILL_FAIL TRUE"
    else
      props[#props + 1] = "SKIP_RETURN_CODE 77"
      -- a TAP program may say it failed and still exit 0; `# TODO` and `# SKIP` are no failure
      if s.adapter == "tap" then props[#props + 1] = 'FAIL_REGULAR_EXPRESSION "(^|\\n)not ok[^#\\n]*(\\n|$|# *[^ tTsS])"' end
    end
    local ok, why = add("suite", s, s.name, props)
    if not ok then return nil, why end
  end
  return table.concat(lines, "\n") .. "\n"
end

-- Never over a file somebody else wrote, cmake included.
function M.write(plan, dir)
  local text, why = M.ctest(plan)
  if not text then return nil, why end
  local path = dir .. "/CTestTestfile.cmake"
  if require("uv").fs_lstat(path) then
    local f = io.open(path, "rb")
    local head = f and f:read(#M.MARK)
    if f then f:close() end
    if head ~= M.MARK then return nil, path .. " is there and this command did not write it" end
  end
  local ok, err = require("util").write_file(path, text)
  if not ok then return nil, tostring(err) end
  return path
end

return M
