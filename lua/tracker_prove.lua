-- tracker_prove.lua -- prove a ticket's acceptance criteria by running their
-- tests: `boggart tracker prove <TASK>`.
--
--   local prove = require("tracker_prove")
--   local r, err = prove.run{ key = "BOG-12", root = ".", profile = "gate" }
--   local r, err = prove.run{ criterion = 42 }          -- one criterion
--
-- The results are recorded with source = runner and the sha256 of the
-- verdict.json they came from, which is what a strict close believes (an
-- agent saying "it passes" is not). Steps:
--   1. the criteria with a test_ref (one, with opts.criterion);
--   2. the project's boggart.tests.lua under opts.root, planned for
--      opts.profile; when every test_ref is written <suite>::<test> and names
--      a declared suite, only those suites run, each narrowed to the named
--      tests where its adapter can filter (ctest -R, pytest -k, go -run,
--      nextest -E; the others run whole);
--   3. testrun.test runs the plan and writes the verdict;
--   4. each criterion is matched against the tests the verdict collected (by
--      tracker_file.ref_matches): a failed or errored test fails it; a pass
--      needs a passing match from a suite the verdict believed (pass or fail);
--      a ref matching nothing, only skips, or a suite judged inconclusive or
--      infra is inconclusive and nothing is recorded.
local tc = require("tracker_core")
local tf = require("tracker_file")

local M = {}

-- The criteria to prove, or nil, err.
local function criteria_of(opts)
  if opts.criterion then
    local id = math.tointeger(tonumber(opts.criterion))
    local c = id and bog.db:query([[SELECT c.*, t.key AS task_key FROM trk_criteria c
                                     JOIN trk_tasks t ON t.id = c.task_id WHERE c.id = ?]], { id })[1]
    if not c then return nil, "no such criterion #" .. tostring(opts.criterion) end
    if (c.test_ref or "") == "" then return nil, string.format("criterion #%d has no test_ref to run", id) end
    return { c }, c.task_key
  end
  local t = tc.task_row(opts.key)
  if not t then return nil, "no such task '" .. tostring(opts.key) .. "'" end
  local rows = bog.db:query("SELECT * FROM trk_criteria WHERE task_id = ? AND test_ref <> '' ORDER BY id", { t.id }) or {}
  if #rows == 0 then return nil, "`" .. t.key .. "` has no criteria with a test_ref" end
  return rows, t.key
end

-- The suites to run: every ref's <suite>:: prefix, when all of them name a
-- declared suite; else nil (run the whole plan).
function M.suites_for(refs, declared)
  local want, list = {}, {}
  for _, ref in ipairs(refs) do
    local suite = ref:match("^(.-)::")
    if not suite or not declared[suite] then return nil end
    if not want[suite] then want[suite] = true; list[#list + 1] = suite end
  end
  table.sort(list)
  return list
end

-- The tests to narrow each suite to: { [suite] = { test id, ... } } from refs
-- written <suite>::<test id>. A ref naming a suite with no test id means the
-- whole suite, so that suite is left out (it runs whole).
function M.tests_for(refs)
  local ids, whole = {}, {}
  for _, ref in ipairs(refs) do
    local suite, id = ref:match("^(.-)::(.*)$")
    if suite then
      if id == "" then whole[suite] = true
      else
        ids[suite] = ids[suite] or {}
        local seen = false
        for _, x in ipairs(ids[suite]) do if x == id then seen = true; break end end
        if not seen then table.insert(ids[suite], id) end
      end
    end
  end
  for suite in pairs(whole) do ids[suite] = nil end
  return ids
end

-- The ways a verdict test can be named by a test_ref: <suite>::<id>, and the
-- id itself split at its last '::' (pytest's file::test, ctest's name).
local function cases_of(t)
  local out = { { classname = t.suite, name = t.id, file = "" } }
  local pre, name = tostring(t.id):match("^(.*)::([^:]+)$")
  if pre then out[2] = { classname = pre, name = name, file = pre } end
  return out
end

-- matches(ref, t) -> true when a test_ref names this verdict test.
function M.matches(ref, t)
  for _, c in ipairs(cases_of(t)) do if tf.ref_matches(ref, c) then return true end end
  return false
end

-- judge(ref, v) -> "pass" | "fail" | "inconclusive", reason
function M.judge(ref, v)
  local believed = {}
  for _, s in ipairs(v.suites or {}) do
    believed[s.name] = (s.verdict == "pass" or s.verdict == "fail") and true or (s.verdict .. " (" .. s.rule .. ")")
  end
  local any, passes, why = false, 0, nil
  for _, t in ipairs(v.tests or {}) do
    if M.matches(ref, t) then
      any = true
      if t.status == "fail" or t.status == "error" then
        return "fail", string.format("%s::%s %s", t.suite, t.id, t.status)
      end
      if believed[t.suite] ~= true then
        why = string.format("suite '%s' was %s", t.suite, tostring(believed[t.suite] or "not in the verdict"))
      elseif t.status == "flaky" then
        why = string.format("%s::%s is flaky: it failed, then passed when run again", t.suite, t.id)
      elseif t.status == "pass" then
        passes = passes + 1
      end
    end
  end
  if not any then return "inconclusive", "no collected test matches the test_ref" end
  if why then return "inconclusive", why end
  if passes == 0 then return "inconclusive", "every matching test was skipped" end
  return "pass", string.format("%d matching test(s) passed", passes)
end

-- run(opts) -> result | nil, err
--   opts.key | opts.criterion   what to prove
--   opts.root      project root holding boggart.tests.lua (default ".")
--   opts.profile   the manifest's profile
--   opts.run       extra testrun.test options (base, jobs, mode, evidence, ...)
-- result = { key, status ("pass"|"fail"|"inconclusive"), exit_code (0/1/2),
--            run_id, verdict_status, digest, verdict_path, junit_path,
--            criteria = { {id, text, test_ref, outcome, reason, recorded} } }
function M.run(opts)
  opts = opts or {}
  local okd, derr = tc.ensure_schema()
  if not okd then return nil, tostring(derr) end
  local crits, key = criteria_of(opts)
  if not crits then return nil, key end

  local testrun = require("testrun")
  local root = opts.root or "."
  local m, lerr = testrun.load(root)
  if not m then return nil, "manifest: " .. tostring(lerr) end
  local all, perr = testrun.plan(m, { profile = opts.profile })
  if not all then return nil, tostring(perr) end
  local declared, refs = {}, {}
  for _, s in ipairs(all.suites) do declared[s.name] = true end
  for i, c in ipairs(crits) do refs[i] = c.test_ref end
  local p = all
  local only = M.suites_for(refs, declared)
  if only then
    p, perr = testrun.plan(m, { profile = opts.profile, suites = only, tests = M.tests_for(refs) })
    if not p then return nil, tostring(perr) end
  end

  local ro = { cache = false }               -- proof is a run, not the memory of one
  for k, v in pairs(opts.run or {}) do ro[k] = v end
  local v, info = testrun.test(p, ro)
  local digest = testrun.digest(v, info)
  local path = info.paths and info.paths.verdict

  local out = { key = key, run_id = v.run_id, verdict_status = v.status, digest = digest, verdict_path = path,
                junit_path = info.paths and info.paths.junit, criteria = {} }
  local any_fail, any_inc = false, false
  for _, c in ipairs(crits) do
    local outcome, reason = M.judge(c.test_ref, v)
    local rec = { id = math.tointeger(c.id), text = c.text, test_ref = c.test_ref, outcome = outcome, reason = reason }
    if outcome == "pass" or outcome == "fail" then
      local okr, rerr = tc.record_result(c.id, outcome, "runner", digest)
      rec.recorded = okr == true
      if not okr then rec.reason = reason .. "; not recorded: " .. tostring(rerr) end
    end
    if outcome == "fail" then any_fail = true elseif outcome == "inconclusive" then any_inc = true end
    out.criteria[#out.criteria + 1] = rec
  end
  out.status = any_fail and "fail" or any_inc and "inconclusive" or "pass"
  out.exit_code = any_fail and 1 or any_inc and 2 or 0
  return out
end

-- The result as text for a terminal.
function M.text(r)
  local lines = { string.format("prove %s: %s (run %s, verdict %s)", tostring(r.key), r.status, tostring(r.run_id),
    tostring(r.verdict_status)) }
  for _, c in ipairs(r.criteria) do
    lines[#lines + 1] = string.format("- #%d %s  (%s): %s%s, %s", c.id, c.text, c.test_ref, c.outcome,
      c.recorded and " recorded" or "", tostring(c.reason))
  end
  if r.verdict_path then lines[#lines + 1] = "verdict: " .. r.verdict_path end
  return table.concat(lines, "\n")
end

return M
