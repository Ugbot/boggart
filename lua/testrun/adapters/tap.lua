-- testrun/adapters/tap.lua -- a TAP stream (TAP 12/13) on the suite's output.
--
-- Runs the suite's cmd and reads its spooled output (test.log). test.log holds
-- stderr merged with stdout, so a TAP-shaped line on stderr counts as a record
-- (see docs/testrun.md). Minimal TAP 13:
--   TAP version 13            optional, first line
--   1..N [# SKIP reason]      the plan, exactly once, before the first or after
--                             the last test line; 1..0 means nothing to run
--   ok|not ok [n] [- desc] [# SKIP|TODO reason]
--   Bail out! [reason]        the run is an error
-- Indented lines (YAML diagnostics, subtests) and any other line are ignored.
--
-- Per test: ok -> pass; not ok -> fail; # SKIP -> skip; not ok # TODO -> skip
-- with todo=true (an expected failure); ok # TODO -> pass with todo=true.
-- The id is the description, or the number when there is none. The stream is
-- an error when the plan is missing or repeated, a number repeats or is
-- outside the plan, the count differs from the plan, or output was truncated.
local common = require("testrun.adapters.common")

local M = { name = "tap", trust = "parsed", report = "log", needs_cmd = true, env_allow = {} }

function M.argv(suite, ctx)
  if not suite.argv then return nil, "tap: the suite has no cmd" end
  local vars = ctx and ctx.vars or {}
  local argv = common.expand_all(suite.argv, vars)
  for _, a in ipairs(common.expand_all(suite.args, vars)) do argv[#argv + 1] = a end
  return argv
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

function M.parse(report, _, _, info)
  local res = common.result(M.trust)
  if report == nil then return common.fail(res, "error", "tap: no output") end
  if info and info.truncated then return common.fail(res, "error", "tap: output was truncated, the stream is incomplete") end
  local plan, plan_at, seen_tests, first_test_line, last_test_line = nil, nil, {}, nil, 0
  local next_n, lines = 1, 0
  for raw in (report .. "\n"):gmatch("([^\n]*)\n") do
    lines = lines + 1
    local line = raw:gsub("\r$", "")
    if line:match("^Bail out!") then
      return common.fail(res, "error", "tap: " .. trim(line))
    end
    local pn = line:match("^1%.%.(%d+)%s*$") or line:match("^1%.%.(%d+)%s*#")
    if pn then
      if plan then return common.fail(res, "error", string.format("tap: a second plan at line %d", lines)) end
      plan, plan_at = tonumber(pn), lines
    else
      local notok, rest = line:match("^(not ok)(.*)$")
      if not notok then rest = line:match("^ok(.*)$") end
      if rest and (rest == "" or rest:match("^%s")) then
        local n, after = rest:match("^%s+(%d+)(.*)$")
        if n then n = tonumber(n); rest = after else n = next_n end
        next_n = n + 1
        local desc, directive = rest, nil
        local hash = rest:find("#", 1, true)
        if hash then desc, directive = rest:sub(1, hash - 1), rest:sub(hash + 1) end
        desc = trim(desc):gsub("^%-%s*", "")
        local status = notok and "fail" or "pass"
        local rec = {}
        if directive then
          local d = trim(directive):upper()
          if d:sub(1, 4) == "SKIP" then status = "skip"
          elseif d:sub(1, 4) == "TODO" then
            rec.todo = true
            if notok then status = "skip" end
          end
        end
        if seen_tests[n] then return common.fail(res, "error", string.format("tap: test number %d repeats", n)) end
        seen_tests[n] = true
        rec.id, rec.status, rec.n = desc ~= "" and desc or tostring(n), status, n
        common.add(res, rec)
        first_test_line = first_test_line or lines
        last_test_line = lines
      end
    end
  end
  if not plan then return common.fail(res, "error", "tap: no plan (1..N)") end
  if first_test_line and plan_at > first_test_line and plan_at < last_test_line then
    return common.fail(res, "error", "tap: the plan is in the middle of the tests")
  end
  if plan == 0 then
    if #res.tests > 0 then return common.fail(res, "error", "tap: plan 1..0 but tests ran") end
    return common.fail(res, "no_tests", "tap: plan 1..0")
  end
  if #res.tests ~= plan then
    return common.fail(res, "error", string.format("tap: planned %d tests, saw %d", plan, #res.tests))
  end
  for n in pairs(seen_tests) do
    if n < 1 or n > plan then return common.fail(res, "error", string.format("tap: test number %d is outside 1..%d", n, plan)) end
  end
  -- Ids must be unique: a repeated description gets its number appended.
  local ids = {}
  for _, r in ipairs(res.tests) do ids[r.id] = (ids[r.id] or 0) + 1 end
  for _, r in ipairs(res.tests) do
    if ids[r.id] > 1 then r.id = r.id .. " #" .. r.n end
  end
  return res
end

return M
