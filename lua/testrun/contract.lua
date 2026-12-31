-- testrun/contract.lua -- the test runner's part of an agent's exit contract
-- (docs/testrun.md, "In the exit contract").
--
--   local c = require("testrun.contract")
--   local want = c.want(rec)          -- nil, or { kind, root } when the runner should judge rec
--   local r = c.check(rec)            -- { ok, status, reason, run_id, digest, profile, mode, failing }
--
-- A child that says it is done is not believed on its word when the project
-- declares its tests: the runner runs them and its verdict decides. Only pass
-- lets the child complete; fail, inconclusive and infra block it with the
-- runner's reasons, failing tests named, so the retry knows what to fix.
--
-- When it runs:
--   * rec.verify = { testrun = "gate" | "quick" | <profile> } (or the string
--     "testrun" / "testrun:<kind>") asks for it outright;
--   * otherwise it runs by default when the child's checkout (rec.testrun_root,
--     else rec.workdir) holds boggart.tests.lua: "gate" for a record with a
--     task key (it is closing tracked work), "quick" for any other child.
-- Where commands are sandboxed that default is the profile "sandboxed", if the
-- project declares one: a project whose suites start sandboxes of their own, or
-- open ports, has some that cannot pass inside one, whatever the child did.
-- A child with no checkout of its own is not judged by default: the process
-- directory is whatever the host was started in, and a manifest found there
-- would test the host's project, not the child's work.
-- Nor is a child spawned inside a test run (the run marks its processes with
-- BOGGART_RUN_MARKER): that run is already judging, and a suite that spawned a
-- child in the checkout would start the same run again, without end.
-- Nor one that works in a tree that is not its own (rec.workdir_shared), a helper
-- in its parent's or a reviewer in the worker's: what is there is not all this
-- child's, and a reviewer could not put it right.
-- Nor one whose host says it judges the work itself (rec.host_judges, set by
-- lua/goaltasks.lua): the manifest is the child's to edit, and that child may
-- have been refused every command.
local M = {}

-- The kind a verify value asks for, or nil when it is not a runner request.
local function asked(verify)
  if type(verify) == "table" and verify.testrun ~= nil then
    local k = verify.testrun
    if k == true then return "gate" end
    return tostring(k)
  end
  if type(verify) == "string" then
    if verify == "testrun" then return "gate" end
    local k = verify:match("^testrun:([%w_%-]+)$")
    if k then return k end
  end
  return nil
end
M.asked = asked

local function has_manifest(root)
  return root ~= nil and sys.stat(root .. "/" .. require("testrun.load").MANIFEST) ~= nil
end

local function root_of(rec)
  local r = rec.testrun_root or rec.workdir or (rec.foreign and rec.foreign.cwd)
  if type(r) == "string" and r ~= "" then return (r:gsub("/+$", "")) end
  return nil
end

-- want(rec) -> { kind, root, explicit, task } | nil
function M.want(rec)
  if type(rec) ~= "table" then return nil end
  local kind = asked(rec.verify)
  local root = root_of(rec)
  local task = (type(rec.task_key) == "string" and rec.task_key ~= "") and rec.task_key or nil
  if kind then
    -- Asked for outright: with no checkout named, the nearest manifest up
    -- from the process directory, as `boggart test` would find it.
    root = root or require("testrun.cli").find_root(require("uv").cwd())
    return { kind = kind, root = root, explicit = true, task = task }
  end
  if os.getenv("BOGGART_RUN_MARKER") or rec.host_judges or rec.workdir_shared or not has_manifest(root) then return nil end
  return { kind = task and "gate" or "quick", root = root, task = task }
end

-- The failing tests, as suite::id, then any failing suite that named none.
local MAX_IDS = 10
local function failing_of(v)
  local ids, seen = {}, {}
  -- a quarantined test's failure is not what holds the run back
  for _, q in ipairs(v.quarantined or {}) do seen[q.suite .. "::" .. q.test] = true end
  for _, t in ipairs(v.tests or {}) do
    if t.status == "fail" or t.status == "error" or t.status == "timeout" then
      local id = tostring(t.suite) .. "::" .. tostring(t.id)
      if not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
  end
  for _, s in ipairs(v.suites or {}) do
    if s.verdict ~= "pass" and not seen[s.name] then
      local named = false
      for _, id in ipairs(ids) do if id:sub(1, #s.name + 2) == s.name .. "::" then named = true break end end
      if not named then seen[s.name] = true; ids[#ids + 1] = tostring(s.name) end
    end
  end
  return ids
end

local function reason_of(kind, status, failing, reasons)
  local parts = { string.format("testrun %s: %s", kind, status) }
  if #failing > 0 then
    local shown = {}
    for i = 1, math.min(#failing, MAX_IDS) do shown[i] = failing[i] end
    local more = #failing > MAX_IDS and string.format(" (and %d more)", #failing - MAX_IDS) or ""
    parts[#parts + 1] = "failing: " .. table.concat(shown, ", ") .. more
  end
  for i = 1, math.min(#(reasons or {}), 3) do parts[#parts + 1] = tostring(reasons[i]) end
  return table.concat(parts, "; ")
end

-- The plan w is judged by, and its profile's name.
local function plan_of(testrun, m, w)
  if not w.explicit then
    local held = require("jail").settings()
    if held and held.mode ~= "off" then
      local p, profile = testrun.plan_for(m, "sandboxed")
      if p or not tostring(profile):find("no profile", 1, true) then return p, profile end
    end
  end
  return testrun.plan_for(m, w.kind)
end

-- run(want, opts) -> verdict, info | raises
local function run(w, opts, agent)
  local testrun = require("testrun")
  if not w.root then error("no " .. testrun.MANIFEST .. " here or in any parent directory", 0) end
  local m, lerr, lkind = testrun.load(w.root)
  if not m then return nil, string.format("manifest (%s): %s", tostring(lkind), tostring(lerr)) end
  local mode = (w.kind == "gate") and "gate" or "loop"
  local p, profile = plan_of(testrun, m, w)
  if not p then return nil, tostring(profile) end
  local ro = { mode = mode, agent = agent, cache = false }
  -- Closing a task: its criteria's tests must have failed where the work began
  -- (testrun.baseline), and a judge, not the child, looks at a weakened test.
  if mode == "gate" and w.task then
    ro.judge = true
    local start = require("testrun.protect").recorded(w.root)
    local refs, done = {}, {}
    if start and start.task == w.task and start.sha then
      for _, ref in ipairs(start.proven) do done[ref] = true end
      for _, ref in ipairs(require("tracker_core").test_refs(w.task)) do
        if not done[ref] then refs[#refs + 1] = ref end
      end
    end
    if #refs > 0 then ro.base_sha, ro.criteria = start.sha, refs end
  end
  for k, v in pairs(opts or {}) do ro[k] = v end
  local v, info = testrun.test(p, ro)
  return v, info, profile, mode
end

-- check(rec[, w]) -> result
-- result = { ok, status, reason, run_id, digest, kind, profile, mode, failing }
-- Never raises: a runner that crashes is status infra, and blocks.
function M.check(rec, w)
  w = w or M.want(rec)
  if not w then return nil end
  local ok, v, info, profile, mode = pcall(run, w, rec.testrun_opts,
    { run_id = rec.run_id or rec.id, agent_id = rec.id, parent_id = rec.parent_id })
  if not ok then
    return { ok = false, status = "infra", kind = w.kind, failing = {},
             reason = string.format("testrun %s: infra; the runner crashed: %s", w.kind, tostring(v)) }
  end
  if not v then
    -- No manifest to run, or one that does not load or plan: nothing was
    -- proven either way.
    return { ok = false, status = "inconclusive", kind = w.kind, failing = {},
             reason = string.format("testrun %s: inconclusive; %s", w.kind, tostring(info)) }
  end
  local failing = (v.status == "pass") and {} or failing_of(v)
  local r = { ok = v.status == "pass", status = v.status, kind = w.kind, profile = profile, mode = mode,
              run_id = v.run_id, digest = require("testrun").digest(v, info), failing = failing }
  if not r.ok then
    r.reason = reason_of(profile == "sandboxed" and w.kind .. " (sandboxed)" or w.kind, v.status, failing, v.reasons) .. (v.sandbox_said and "; " .. v.sandbox_said or "")
  end
  return r
end

return M
