-- testrun/adapters/boggart.lua -- Lua test files run by `boggart --eval`.
--
--   suite "unit" { adapter = "boggart", files = "tests/*_test.lua", args = { "#quick" } }
--
-- `files` are globs from the root; each file is a process with a home of its own
-- (testkit.run_files). A file written with bog.test (lua/testkit.lua) gives its cases; any
-- other is one test with its exit code, and then the suite's trust is exit_only. `cmd` names
-- another boggart than the one running; `args` are tags, and cases with any of them run.
local common = require("testrun.adapters.common")
local junit = require("testrun.junit")

local M = { name = "boggart", trust = "parsed", report = "junit", env_allow = {} }

function M.argv(suite, ctx)
  ctx = ctx or {}
  local argv, err = common.base_argv("boggart", suite, ctx.vars, { require("uv").exepath() })
  if not argv then return nil, err end
  if #argv ~= 1 then return nil, "boggart: cmd is the program alone; the files go in `files`" end
  local tags = common.expand_all(suite.args, ctx.vars)
  for i, a in ipairs(tags) do
    tags[i] = a:match("^#([%w_%-]+)$")
    if not tags[i] then return nil, string.format("boggart: argument %d '%s' is not a #tag", i, a) end
  end
  local globs = common.expand_all(type(suite.files) == "string" and { suite.files } or suite.files, ctx.vars)
  if #globs == 0 then return nil, "boggart: the suite names no files" end
  local root, protect = ctx.vars and ctx.vars.root or ".", require("testrun.protect")
  local found, cut = protect.collect(root, globs)
  if cut then return nil, "boggart: too many files" end
  local files = {}
  for _, g in ipairs(globs) do
    local any = false
    for rel in pairs(found) do
      if protect.match(rel, { g }) then any, files[rel] = true, true end
    end
    if not any then return nil, "boggart: no file is called " .. g end
  end
  local list = {}
  for rel in pairs(files) do list[#list + 1] = rel end
  table.sort(list)
  for i, rel in ipairs(list) do list[i] = string.format("%q", rel) end
  for i, tag in ipairs(tags) do tags[i] = string.format("%q", tag) end
  if not ctx.write then return nil, "boggart: no report dir to write its file list into" end
  local path, werr = ctx.write("boggart_files.lua", string.format("return require(\"testkit\").run_files({ %s }, { %s })\n",
    table.concat(list, ", "), table.concat(tags, ", ")))
  if not path then return nil, "boggart: cannot write its file list: " .. tostring(werr) end
  argv[2], argv[3] = "--eval", path
  return argv
end

function M.parse(report, code)
  local res = common.result(M.trust)
  if report == nil then
    res.trust = "exit_only"
    return common.fail(res, "error", string.format("boggart wrote no report (exit %s)", tostring(code)))
  end
  local cases, err = junit.read(report)
  if not cases then return common.fail(res, "error", err) end
  for _, c in ipairs(cases) do
    if c.name == "(exit code)" then res.trust = "exit_only" end
    common.add(res, { id = c.classname .. "::" .. c.name, ms = junit.ms(c.time), message = c.message,
                      status = c.error and "error" or c.failure and "fail" or c.skipped and "skip" or "pass" })
  end
  if #cases == 0 then return common.fail(res, "no_tests", "boggart: no case was selected") end
  return common.check_unique(res, "boggart")
end

return M
