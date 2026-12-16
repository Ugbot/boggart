-- testrun/sched.lua -- run a plan hermetically (docs/testrun.md, "Running a plan").
--
--   local res = sched.run(plan, { jobs = 2, mode = "loop" })
--
-- 1. Disk floor first: less free space under the run base than opts.disk_floor
--    (default 2 GiB) is status "infra" and nothing runs or is created.
-- 2. Builds, one at a time, in declaration order.
-- 3. Suites, up to `jobs` at once, in declaration order as slots free up. A
--    suite starts only when every named lock in its `locks` is free (each lock
--    is a semaphore of one) and every build it needs passed; a suite whose build
--    did not pass is "not_run".
-- Each step gets <base>/<run_id>/<cell>/<suite> (builds: <cell>/+build/<name>)
-- holding home, tmp, xdg/*, out and report, an environment built from scratch
-- (testrun.env plus the test variables below), stdin /dev/null, its own process
-- group and a timeout from its size class. On timeout the group gets TERM, then
-- KILL after the grace (1 s in loop mode, 10 s in gate mode). Output goes to
-- <step>/test.log, capped. When a step ends, anything left in its group is
-- killed, and home, tmp and xdg are removed; out, report and the log stay.
--
-- Step statuses are raw execution facts: pass (exit 0), skip (77), fail (other
-- exit), timeout, error (could not start, no runnable command) and not_run.
-- Deciding what they mean for the run is the verdict's job, not this file's.
--
-- Under a coroutine the runner yields "proc" (lua/sched.lua keeps turning the
-- loop for it); off one it drives the uv loop itself.
local uv = require("uv")
local proc = require("proc")
local tenv = require("testrun.env")
local dsl = require("testrun.dsl")

local caps = sys.caps()

local M = {}

M.SCHEMA = 1

-- Size classes, seconds (the Bazel test sizes).
M.SIZES = { small = 60, medium = 300, large = 900, enormous = 3600 }
M.DEFAULT_SIZE = "medium"

-- TERM -> KILL grace per mode.
M.GRACE = { loop = 1, gate = 10 }

M.DISK_FLOOR = 2 * 1024 ^ 3
M.OUT_CAP = proc.MAX_OUTPUT

-- SOURCE_DATE_EPOCH when the caller gives none: 1980-01-01, the earliest date a
-- zip file can hold, which reproducible-build tools commonly use.
M.SOURCE_DATE_EPOCH = 315532800

-- Adapters that can produce a command for a suite with no `cmd`, and the extra
-- parent variables their tools need. "exit" runs the suite's cmd as written.
-- Parsing adapters (ctest, pytest, ...) register here.
M.adapters = {
  exit = { env_allow = {} },
}

-- Names the run dir and the test contract own. A suite's `env` cannot set them.
M.RESERVED = {
  HOME = true, TMPDIR = true, TEST_TMPDIR = true, XDG_CONFIG_HOME = true, XDG_CACHE_HOME = true,
  XDG_DATA_HOME = true, XDG_STATE_HOME = true, USERPROFILE = true, TMP = true, TEMP = true,
  LOCALAPPDATA = true, TEST_REPORT = true, XML_OUTPUT_FILE = true, TEST_RANDOM_SEED = true,
  TEST_PREMATURE_EXIT_FILE = true, TEST_UNDECLARED_OUTPUTS_DIR = true, BOGGART_RUN_MARKER = true,
  GIT_CONFIG_NOSYSTEM = true,
}

-- timeout_for(step, mult) -> seconds: timeout_s when declared, else the size
-- class (medium when none), times the multiplier.
function M.timeout_for(step, mult)
  local t = tonumber(step.timeout_s) or M.SIZES[step.size or M.DEFAULT_SIZE] or M.SIZES[M.DEFAULT_SIZE]
  return t * (mult or 1)
end

-- The product of every multiplier that applies: `when` settings, the profile
-- and the caller's.
local function multiplier(plan, opts)
  local m = 1
  local vs = { plan.settings and plan.settings.timeout_mult,
               plan.profile and plan.profile.timeout_mult, opts.timeout_mult }
  for i = 1, 3 do
    if tonumber(vs[i]) then m = m * tonumber(vs[i]) end
  end
  return m
end

local function cell_name(cell)
  cell = cell or {}
  local n = tostring(cell.os or caps.os or "host")
  if cell.tier then n = n .. "-" .. tostring(cell.tier) end
  return n
end

-- A step name as a path component. Names match [%w_][%w_.:-]*; ':' is not a
-- legal file name character on Windows, and '~' can never be part of a name, so
-- the mapping cannot collide.
local function path_name(name)
  return (tostring(name):gsub(":", "~"))
end

-- The nearest existing ancestor of `p`, for statfs.
local function existing(p)
  local cur = p
  for _ = 1, 64 do
    if sys.stat(cur) == "dir" then return cur end
    local up = cur:match("^(.*)[/\\][^/\\]+$")
    if not up or up == "" or up == cur then return "/" end
    cur = up
  end
  return cur
end

local function now_ms() return uv.hrtime() / 1e6 end

local function blank_result(kind, step)
  return { name = step.name, kind = kind, status = "not_run", size = step.size, adapter = step.adapter }
end

-- ---- one step ------------------------------------------------------------------

local function make_dirs(parent, name)
  local run, err = tenv.mkrun(parent, path_name(name))
  if not run then return nil, err end
  run.out, run.report = run.dir .. "/out", run.dir .. "/report"
  for _, p in ipairs({ run.out, run.report }) do
    local ok, merr = sys.mkdir_p(p)
    if not ok and sys.stat(p) ~= "dir" then return nil, "cannot create " .. p .. ": " .. tostring(merr) end
  end
  return run
end

local function expand_all(list, vars)
  local out = {}
  for i, s in ipairs(list or {}) do out[i] = dsl.expand(tostring(s), vars) end
  return out
end

-- The argv for a step, or nil, reason.
local function argv_for(kind, step, vars)
  if step.argv then
    local argv = expand_all(step.argv, vars)
    for _, a in ipairs(expand_all(step.args, vars)) do argv[#argv + 1] = a end
    return argv
  end
  if kind == "suite" then
    local ad = M.adapters[step.adapter]
    if ad and ad.argv then return ad.argv(step, vars) end
    return nil, string.format("adapter '%s' is not available yet and the suite has no cmd", tostring(step.adapter))
  end
  return nil, "build has no cmd"
end

local function start_step(ctx, kind, step, parent)
  local r = ctx.results[kind][step.name]
  local run, derr = make_dirs(parent, step.name)
  if not run then
    r.status, r.reason = "error", "run dir: " .. tostring(derr)
    return nil
  end
  r.dir, r.log = run.dir, run.dir .. "/test.log"
  local report = run.report .. "/junit.xml"
  local vars = {
    root = ctx.plan.root, ["run.home"] = run.home, ["run.tmp"] = run.tmp, ["run.out"] = run.out,
    ["cell.os"] = ctx.plan.cell and ctx.plan.cell.os, ["cell.tier"] = ctx.plan.cell and ctx.plan.cell.tier,
    TEST_REPORT = report,
  }

  local set, reserved = {}, {}
  for k, v in pairs(step.env or {}) do
    if M.RESERVED[k] then reserved[#reserved + 1] = k else set[k] = dsl.expand(tostring(v), vars) end
  end
  set.TEST_REPORT, set.XML_OUTPUT_FILE = report, report
  set.TEST_RANDOM_SEED = tostring(ctx.seed)
  set.TEST_PREMATURE_EXIT_FILE = run.report .. "/premature_exit"
  set.TEST_UNDECLARED_OUTPUTS_DIR = run.out
  set.SOURCE_DATE_EPOCH = set.SOURCE_DATE_EPOCH or tostring(ctx.source_date_epoch)
  r.marker = ctx.run_id .. "/" .. ctx.cell .. "/" .. (kind == "build" and "+build/" or "") .. path_name(step.name)
  set.BOGGART_RUN_MARKER = r.marker

  local allow = {}
  local ad = kind == "suite" and M.adapters[step.adapter] or nil
  for _, n in ipairs(ad and ad.env_allow or {}) do allow[#allow + 1] = n end
  for _, n in ipairs(ctx.plan.project and ctx.plan.project.env_allow or {}) do allow[#allow + 1] = n end
  local env, report_env = tenv.build{ run = run, allow = allow, set = set, parent = ctx.parent_env }
  r.env_dropped = report_env.dropped
  table.sort(reserved)
  for _, k in ipairs(reserved) do r.env_dropped[#r.env_dropped + 1] = { name = k, reason = "reserved" } end

  r.timeout_s = M.timeout_for(step, ctx.mult)
  local argv, aerr = argv_for(kind, step, vars)
  r.argv, r.trust = argv, step.trust
  r.run = run
  if not argv then
    r.status, r.reason = "error", aerr
    return nil
  end
  r.started = now_ms()
  r.status = "running"
  local h = proc.start{
    argv = argv, cwd = ctx.plan.root, env = env,
    timeout_s = r.timeout_s, grace_s = ctx.grace,
    out_path = r.log, out_cap = ctx.out_cap,
  }
  r.pgid = h.pid
  return h
end

local function finish_step(ctx, kind, step, h)
  local r = ctx.results[kind][step.name]
  -- A process still in the group (a daemon, a backgrounded child) dies with
  -- the step. Before the handle closes, so its pipes reach EOF.
  if h.pid and caps.process_groups and sys.kill_tree(h.pid, 0) then
    pcall(sys.kill_tree, h.pid, caps.SIGKILL)
    r.group_killed = true
  end
  h:_cleanup()
  local res = h:result()
  r.ms = math.floor(now_ms() - r.started + 0.5)
  r.started = nil
  r.code, r.timed_out = res.code, res.timed_out
  r.out_bytes, r.out_truncated = res.out_bytes, res.truncated
  if h.spawn_error then
    r.status, r.reason = "error", h.spawn_error
  elseif res.timed_out then
    r.status, r.reason = "timeout", string.format("timed out after %g s", r.timeout_s)
  elseif res.code == 0 then
    r.status = "pass"
  elseif res.code == 77 then
    r.status = "skip"
  else
    r.status = "fail"
  end
  r.premature_exit = sys.stat(r.run.report .. "/premature_exit") ~= nil
  if not ctx.keep_dirs then
    for _, p in ipairs({ r.run.home, r.run.tmp, r.run.dir .. "/xdg" }) do
      local ok, err = tenv.rmrun(p)
      if not ok and sys.stat(p) then r.cleanup_error = (r.cleanup_error or "") .. p .. ": " .. tostring(err) .. "; " end
    end
  end
  r.run = nil
end

-- ---- the loop -------------------------------------------------------------------

-- Wait for any child to make progress: yield to the scheduler, or turn the loop.
-- The tick timer guarantees a wake-up even when nothing else fires (a drain
-- window, a lock waiting on a sibling).
local function wait_any(ctx)
  if coroutine.isyieldable() then
    coroutine.yield("proc", ctx.tick)
  else
    uv.run("once")
  end
end

local function run_steps(ctx, kind, steps, parent, jobs, can_start)
  local pending = {}
  for _, s in ipairs(steps) do pending[#pending + 1] = s end
  local running, held = {}, {}

  local function locks_free(s)
    for _, l in ipairs(s.locks or {}) do if held[l] then return false end end
    return true
  end

  while #pending > 0 or #running > 0 do
    -- Start what can start, in declaration order.
    local i = 1
    while i <= #pending and #running < jobs do
      local s = pending[i]
      local go, why = can_start(s)
      if go == false then
        local r = ctx.results[kind][s.name]
        r.status, r.reason = "not_run", why
        table.remove(pending, i)
      elseif locks_free(s) then
        table.remove(pending, i)
        local h = start_step(ctx, kind, s, parent)
        if h then
          for _, l in ipairs(s.locks or {}) do held[l] = true end
          running[#running + 1] = { step = s, h = h }
          ctx.live[h] = true
        end
      else
        i = i + 1
      end
    end
    if #running == 0 then
      if #pending > 0 and not locks_free(pending[1]) then error("testrun: lock held with nothing running") end
    else
      wait_any(ctx)
      local j = 1
      while j <= #running do
        local e = running[j]
        if e.h:poll() == "done" then
          ctx.live[e.h] = nil
          finish_step(ctx, kind, e.step, e.h)
          for _, l in ipairs(e.step.locks or {}) do held[l] = nil end
          table.remove(running, j)
        else
          j = j + 1
        end
      end
    end
  end
end

-- run(plan, opts) -> result
--   opts.base        directory holding run dirs (default <store>/testrun)
--   opts.run_id      default testrun.env.run_id()
--   opts.cell        cell name for the path (default os[-tier] from the plan)
--   opts.mode        "loop" (default) or "gate": sets the TERM->KILL grace
--   opts.grace_s     override the grace
--   opts.jobs        suites at once (default 1)
--   opts.seed        TEST_RANDOM_SEED (default: random, recorded)
--   opts.timeout_mult  multiplies the size classes (with the plan's own)
--   opts.disk_floor  bytes that must be free under base (default 2 GiB)
--   opts.out_cap     bytes of output kept per step (default 16 MiB)
--   opts.source_date_epoch  SOURCE_DATE_EPOCH (default 315532800)
--   opts.keep_dirs   keep each step's home, tmp and xdg
--   opts.parent_env  name -> value read instead of the real environment
-- result = { schema, run_id, dir, cell, mode, jobs, seed, disk_floor, status
--            ("ok" | "infra"), reason, builds = {...}, suites = {...}, ms }
-- Each step: name, kind, status, reason, dir, log, argv, trust, timeout_s, code,
-- timed_out, pgid, group_killed, ms, out_bytes, out_truncated, env_dropped,
-- premature_exit, marker, cleanup_error.
function M.run(plan, opts)
  opts = opts or {}
  assert(type(plan) == "table" and plan.suites and plan.builds, "testrun.run: not a plan")
  local t0 = now_ms()
  local mode = opts.mode or "loop"
  local base = opts.base
  if not base then
    local root = bog and bog.userdir
    if type(root) == "string" and root ~= "" then base = root .. "/testrun" end
  end
  local ctx = {
    plan = plan, mode = mode, run_id = opts.run_id or tenv.run_id(),
    cell = opts.cell or cell_name(plan.cell),
    grace = tonumber(opts.grace_s) or M.GRACE[mode] or M.GRACE.loop,
    seed = opts.seed or math.random(1, 2 ^ 31 - 1),
    mult = multiplier(plan, opts),
    out_cap = opts.out_cap or M.OUT_CAP,
    source_date_epoch = opts.source_date_epoch or M.SOURCE_DATE_EPOCH,
    keep_dirs = opts.keep_dirs, parent_env = opts.parent_env,
    results = { build = {}, suite = {} }, live = {},
  }
  local res = {
    schema = M.SCHEMA, run_id = ctx.run_id, cell = ctx.cell, mode = mode,
    jobs = math.max(1, math.floor(tonumber(opts.jobs) or 1)), seed = ctx.seed,
    disk_floor = opts.disk_floor or M.DISK_FLOOR, status = "ok", builds = {}, suites = {},
  }
  for _, b in ipairs(plan.builds) do
    ctx.results.build[b.name] = blank_result("build", b); res.builds[#res.builds + 1] = ctx.results.build[b.name]
  end
  for _, s in ipairs(plan.suites) do
    ctx.results.suite[s.name] = blank_result("suite", s); res.suites[#res.suites + 1] = ctx.results.suite[s.name]
  end
  local function infra(reason)
    res.status, res.reason = "infra", reason
    res.ms = math.floor(now_ms() - t0 + 0.5)
    return res
  end
  if not base then return infra("no run base: pass opts.base or open a store") end
  res.dir = base .. "/" .. ctx.run_id

  -- 1. disk floor, before anything is created
  local where = existing(base)
  local free, ferr = sys.diskfree(where)
  if not free then return infra("disk: cannot read free space under " .. where .. ": " .. tostring(ferr)) end
  res.disk_free = free
  if free < res.disk_floor then
    return infra(string.format("disk: %.0f bytes free under %s, below the floor of %.0f bytes",
      free, where, res.disk_floor))
  end

  local cell_dir = res.dir .. "/" .. ctx.cell
  local okd, derr = sys.mkdir_p(cell_dir .. "/+build")
  if not okd and sys.stat(cell_dir) ~= "dir" then return infra("cannot create " .. cell_dir .. ": " .. tostring(derr)) end
  if sys.chmod then
    pcall(sys.chmod, base, 448)
    pcall(sys.chmod, res.dir, 448)
  end

  ctx.tick = uv.new_timer()
  uv.timer_start(ctx.tick, 50, 50, function() end)
  local ok, err = pcall(function()
    -- 2. builds, one at a time
    run_steps(ctx, "build", plan.builds, cell_dir .. "/+build", 1, function() return true end)
    -- 3. suites
    run_steps(ctx, "suite", plan.suites, cell_dir, res.jobs, function(s)
      for _, n in ipairs(s.needs or {}) do
        local b = ctx.results.build[n]
        if not b or b.status ~= "pass" then
          return false, string.format("build '%s' did not pass (%s)", n, b and b.status or "not in the plan")
        end
      end
      return true
    end)
  end)
  -- A runner error leaves no child behind.
  for h in pairs(ctx.live) do
    if h.pid then pcall(sys.kill_tree, h.pid, caps.SIGKILL) end
    h:kill("sigkill")
    h:_cleanup()
  end
  pcall(uv.close, ctx.tick)
  if not ok then return infra("runner: " .. tostring(err)) end
  res.ms = math.floor(now_ms() - t0 + 0.5)
  return res
end

return M
