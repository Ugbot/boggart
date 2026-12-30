-- testrun/sched.lua -- run a plan hermetically (docs/testrun.md, "Running a plan").
--
--   local res = sched.run(plan, { jobs = 2, mode = "loop" })
--
-- 1. Disk floor first: less free space under the run base than opts.disk_floor
--    (default 2 GiB) is status "infra" and nothing runs or is created.
-- 2. Builds, one at a time, in declaration order.
-- 3. Suites, up to `jobs` at once, in declaration order as slots free up (a
--    seeded shuffle of it when the profile sets `shuffle`). A suite starts only
--    when every named lock in its `locks` is free (each lock is a semaphore of
--    one) and every build it needs passed; a suite whose build did not pass is
--    "not_run". A suite that fails or times out is run again, up to its
--    retries (the profile's `retries` over the suite's), each attempt in its
--    own dir; one that passes after failing is marked `flaky`.
-- 4. When the suite's adapter can select single tests, a plain fail is not
--    rerun whole: once every suite has ended, each failed test is run again
--    alone, one process at a time, with the same seed.
-- Each step gets <base>/<run_id>/<cell>/<suite> (builds: <cell>/+build/<name>)
-- holding home, tmp, xdg/*, out and report, an environment built from scratch
-- (testrun.env plus the test variables below), stdin /dev/null, its own process
-- group and a timeout from its size class. On timeout the group gets TERM, then
-- KILL after the grace (1 s in loop mode, 10 s in gate mode). Output goes to
-- <step>/test.log, capped. When a step ends, anything left in its group is
-- killed; then the stray sweep kills what left the group (setsid, a double
-- fork) but still carries the step's BOGGART_RUN_MARKER, works under its dir or
-- holds a file there open, and lists it in stray_killed (in gate mode the
-- step is then an error). Then home, tmp and xdg are removed; out, report and
-- the log stay.
--
-- Step statuses are raw execution facts: pass (exit 0), skip (77), fail (other
-- exit), timeout, error (could not start, no runnable command), infra (the
-- adapter's tool cannot do the job, e.g. ctest older than 3.21) and not_run.
-- A suite that ran to an exit code is then read by its adapter
-- (testrun.adapters): the step gets trust, per-test records and counts, and a
-- report the adapter cannot believe turns pass/fail into error, an empty one
-- into no_tests. Deciding what the rest means for the run is the verdict's
-- job, not this file's.
--
-- Under a coroutine the runner yields "proc" (lua/sched.lua keeps turning the
-- loop for it); off one it drives the uv loop itself.
local uv = require("uv")
local proc = require("proc")
local tenv = require("testrun.env")
local dsl = require("testrun.dsl")
local adapters = require("testrun.adapters")
local confine = require("testrun.confine")
local cgroup = require("testrun.cgroup")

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

-- The adapter registry (testrun/adapters/init.lua): name -> adapter.
M.adapters = adapters.registry

-- Seconds a probe (`ctest --version`) may take.
M.PROBE_TIMEOUT = 30

-- Names the run dir and the test contract own. A suite's `env` cannot set them.
M.RESERVED = {
  HOME = true, TMPDIR = true, TEST_TMPDIR = true, XDG_CONFIG_HOME = true, XDG_CACHE_HOME = true,
  XDG_DATA_HOME = true, XDG_STATE_HOME = true, USERPROFILE = true, TMP = true, TEMP = true,
  LOCALAPPDATA = true, TEST_REPORT = true, XML_OUTPUT_FILE = true, TEST_RANDOM_SEED = true, TEST_TIMEOUT = true, TEST_ENDS_NS = true,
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
  return require("testrun.plan").cell_name({ os = cell.os or caps.os or "host", arch = cell.arch, tier = cell.tier })
end
M.cell_name = cell_name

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

-- env_digest(env, step_dir) -> sha256 over the child's sorted NAME=value
-- lines, with the step's own dir written as <step> and the per-run names
-- (TEST_RANDOM_SEED, BOGGART_RUN_MARKER) left out, so two runs of the same
-- step in the same environment give the same digest. Values never leave the
-- process; only the digest does.
local DIGEST_SKIP = { TEST_RANDOM_SEED = true, BOGGART_RUN_MARKER = true }
function M.env_digest(env, step_dir)
  local names = {}
  for k in pairs(env or {}) do if not DIGEST_SKIP[k] then names[#names + 1] = k end end
  table.sort(names)
  local lines = {}
  for i, k in ipairs(names) do
    local v = tostring(env[k])
    if step_dir and step_dir ~= "" then
      local a, b = v:find(step_dir, 1, true)
      while a do
        v = v:sub(1, a - 1) .. "<step>" .. v:sub(b + 1)
        a, b = v:find(step_dir, a + 6, true)
      end
    end
    lines[i] = k .. "=" .. v
  end
  return require("hash_c").sha256(table.concat(lines, "\n"))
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

-- The argv for a step, or nil, reason. A suite's command comes from its
-- adapter, which forces machine output and may return a downgrade note
-- ({ trust, reasons }) as a third value; a build runs its cmd as written.
local function argv_for(kind, step, vars, report, env)
  if kind == "suite" then
    local ad = M.adapters[step.adapter]
    if ad then
      -- report_dir and write() let an adapter whose tool takes its report
      -- path from a config file (nextest) write that file next to the report.
      local report_dir = report:match("^(.*)[/\\][^/\\]+$") or "."
      local function write(name, text)
        local path = report_dir .. "/" .. name
        local f, ferr = io.open(path, "wb")
        if not f then return nil, tostring(ferr) end
        f:write(text)
        f:close()
        return path
      end
      local argv, err, note = ad.argv(step, { vars = vars, report = report, report_dir = report_dir, write = write,
                                              env = env })
      -- tracker prove names single tests (step.select_tests): an adapter that
      -- can filter runs just those, so proving one criterion does not run the
      -- whole suite. The filter goes before any "--", which hands the rest to
      -- the test binary. An adapter that cannot filter runs the suite whole;
      -- the judge reads only the named tests either way.
      local only = argv and step.select_tests
      local extra = only and #only > 0 and ad.select and ad.select(only, argv, step.known_tests)
      if extra then
        local at = #argv + 1
        for i, a in ipairs(argv) do if a == "--" then at = i; break end end
        for j, a in ipairs(extra) do table.insert(argv, at + j - 1, a) end
      end
      return argv, err, note
    end
    return nil, string.format("adapter '%s' is not available yet", tostring(step.adapter))
  end
  if step.argv then
    local argv = expand_all(step.argv, vars)
    for _, a in ipairs(expand_all(step.args, vars)) do argv[#argv + 1] = a end
    return argv
  end
  return nil, "build has no cmd"
end

-- Read a whole file, or nil when there is none. Larger than `cap` is an error.
local function slurp(path, cap)
  local kind, _, size = sys.stat(path)
  if kind ~= "file" then return nil end
  if size and size > cap then return nil, string.format("%s is %d bytes, over the %d byte limit", path, size, cap) end
  local f, err = io.open(path, "rb")
  if not f then return nil, tostring(err) end
  local s = f:read(cap + 1)
  f:close()
  if s and #s > cap then return nil, string.format("%s is over the %d byte limit", path, cap) end
  return s or ""
end

-- Run an adapter's probe once per run per (adapter, program, PATH, sandbox), with
-- the step's environment: a suite with a PATH of its own can find another program
-- of that name. That program can be the project's own, so it runs in the step's
-- sandbox. Returns true or nil, reason.
local function probe(ctx, ad, argv, env, box)
  if not ad.probe then return true end
  local key = ad.name .. "\0" .. tostring(argv[1]) .. "\0" .. tostring(env and env.PATH) .. "\0" .. tostring(box.name)
  local cached = ctx.probes[key]
  if cached == nil then
    local okp, why = ad.probe(argv, {
      run = function(pargv)
        return proc.run{ argv = box.wrap(pargv), cwd = ctx.plan.root, env = env, timeout_s = M.PROBE_TIMEOUT, grace_s = 1 }
      end,
    })
    cached = okp and true or (why or "probe failed")
    ctx.probes[key] = cached
  end
  if cached == true then return true end
  return nil, cached
end

-- The child environment of one step, as start_step builds it: the adapter's
-- and the step's names over testrun.env's base, the TEST_* contract, the run
-- marker. Shared with explain_env so `boggart test --explain-env` shows
-- exactly what a run would hand the child, not a second guess at it.
-- Returns env, the testrun.env report (with reserved names appended), vars,
-- the report path and the marker.
local function step_env(ctx, kind, step, run)
  local report = run.report .. "/junit.xml"
  local vars = {
    root = ctx.plan.root, ["run.home"] = run.home, ["run.tmp"] = run.tmp, ["run.out"] = run.out,
    ["cell.os"] = ctx.plan.cell and ctx.plan.cell.os, ["cell.tier"] = ctx.plan.cell and ctx.plan.cell.tier,
    ["cell.arch"] = ctx.plan.cell and ctx.plan.cell.arch,
    TEST_REPORT = report,
  }

  local set, reserved = {}, {}
  local ad = kind == "suite" and M.adapters[step.adapter] or nil
  -- Expanded like the suite's own env, so an adapter can point a tool at
  -- $TEST_REPORT through a variable (jest-junit's JEST_JUNIT_OUTPUT_FILE).
  for k, v in pairs(ad and ad.env or {}) do set[k] = dsl.expand(tostring(v), vars) end
  -- A tool that finds its own installation through $HOME (rustup) would not
  -- find it from the private one: name the real place when the parent does not.
  local function from_parent(k)
    if ctx.parent_env then return ctx.parent_env[k] end
    return os.getenv(k)
  end
  local real_home = from_parent("HOME") or from_parent("USERPROFILE")
  for k, sub in pairs(ad and ad.env_home or {}) do
    local dir = real_home and real_home ~= "" and (real_home .. "/" .. sub)
    if from_parent(k) == nil and dir and sys.stat(dir) == "dir" then set[k] = dir end
  end
  for k, v in pairs(step.env or {}) do
    if M.RESERVED[k] then reserved[#reserved + 1] = k else set[k] = dsl.expand(tostring(v), vars) end
  end
  set.TEST_REPORT, set.XML_OUTPUT_FILE = report, report
  set.TEST_RANDOM_SEED = tostring(ctx.seed)
  set.TEST_TIMEOUT = tostring(math.ceil(M.timeout_for(step, ctx.mult)))
  set.TEST_PREMATURE_EXIT_FILE = run.report .. "/premature_exit"
  set.TEST_UNDECLARED_OUTPUTS_DIR = run.out
  set.SOURCE_DATE_EPOCH = set.SOURCE_DATE_EPOCH or tostring(ctx.source_date_epoch)
  -- The step's own dir, not <run_id>/<cell>/<suite>: two runs at once in
  -- different bases can share a run id (a fixed one, two checkouts gating
  -- together), and the stray sweep of the first to finish then SIGKILLed the
  -- other's step. Run dirs are unique, so the marker is too (BTEST-33).
  local marker = run.dir
  set.BOGGART_RUN_MARKER = marker

  local allow = {}
  for _, n in ipairs(ad and ad.env_allow or {}) do allow[#allow + 1] = n end
  for _, n in ipairs(ctx.plan.project and ctx.plan.project.env_allow or {}) do allow[#allow + 1] = n end
  local env, report_env = tenv.build{ run = run, allow = allow, set = set, parent = ctx.parent_env }
  table.sort(reserved)
  for _, k in ipairs(reserved) do report_env.dropped[#report_env.dropped + 1] = { name = k, reason = "reserved" } end
  return env, report_env, vars, report, marker
end

local function start_step(ctx, kind, step, parent)
  local r = ctx.results[kind][step.name]
  -- A retry gets a dir of its own (<suite>+2, ...): the failed attempt's log
  -- and report are the evidence that the suite is flaky, so they stay. '+'
  -- cannot appear in a step name, so the dir cannot be another step's.
  local dname = r.dname or ((r.attempt or 1) > 1 and (step.name .. "+" .. r.attempt) or step.name)
  local run, derr = make_dirs(parent, dname)
  if not run then
    r.status, r.reason = "error", "run dir: " .. tostring(derr)
    return nil
  end
  r.dir, r.log = run.dir, run.dir .. "/test.log"
  local ad = kind == "suite" and M.adapters[step.adapter] or nil
  local env, report_env, vars, report, marker = step_env(ctx, kind, step, run)
  r.marker = marker
  r.env_dropped = report_env.dropped
  r.secret_ok = report_env.secret_ok
  r.env_digest = M.env_digest(env, run.dir)

  r.timeout_s = M.timeout_for(step, ctx.mult)
  local argv, aerr, note = argv_for(kind, step, vars, report, env)
  r.argv, r.trust = argv, step.trust
  if argv and note then
    r.argv_trust = note.trust
    r.trust = adapters.weakest(r.trust, note.trust)
    r.trust_reasons = note.reasons
  end
  r.run = run
  -- A step that never starts leaves no private dirs behind either.
  local function unstarted(status, reason)
    r.status, r.reason = status, reason
    if not ctx.keep_dirs then
      for _, p in ipairs({ run.home, run.tmp, run.dir .. "/xdg" }) do pcall(tenv.rmrun, p) end
    end
    r.run = nil
    return nil
  end
  if not argv then return unstarted("error", aerr) end
  local box, bwhy = confine.box(ctx, step, run, vars)
  if not box then return unstarted("error", "sandbox: " .. bwhy) end
  if ad then
    local okp, why = probe(ctx, ad, argv, env, box)
    if not okp then return unstarted("infra", ad.name .. ": " .. tostring(why)) end
  end
  r.started = now_ms()
  r.status = "running"
  r.sandbox, r.network_enforced, r.unheld, r.jailed = box.name, box.network, box.why, box.info
  -- pids is the cgroup's to hold, the rest proc.start's
  local limits, pids = nil, step.rlimits and step.rlimits.pids
  for k, v in pairs(step.rlimits or {}) do
    if k ~= "pids" then limits = limits or {}; limits[k] = v end
  end
  argv = box.wrap(argv)
  -- when its time is up, on the clock every process here shares: a program that
  -- was slow to start has less than TEST_TIMEOUT left. Not in the digest above.
  env.TEST_ENDS_NS = string.format("%d", uv.hrtime() + math.floor(r.timeout_s * 1e9))
  -- The shell that joins a group starts in any case, and its exit code for a program
  -- that is not there is one a test can have. Without the group the OS itself says so.
  local group = ctx.cgroups and tenv.program(argv[1], ctx.plan.root, env.PATH) and ctx.cgroups:step(pids) or nil
  r.pids_held = group and group.pids
  local h = proc.start{
    argv = group and group.wrap(argv) or argv, cwd = ctx.plan.root, env = env,
    timeout_s = r.timeout_s, grace_s = ctx.grace,
    out_path = r.log, out_cap = ctx.out_cap, rlimits = limits,
  }
  h.cgroup = group
  -- The OS says only "ENOENT". An adapter picks its own program (nextest runs
  -- cargo), so without the names nobody can tell what to install.
  if h.spawn_error then
    h.spawn_error = string.format("%s: %s: %s", step.adapter or step.name, tostring(argv[1]), h.spawn_error)
  end
  r.pgid = h.pid
  if ctx.on_start then pcall(ctx.on_start, h) end
  return h
end

-- sweep(marker, dir, pgid, stdio) -> { {pid, name, via, in_group}... }: this user's
-- processes that still belong to a step after its main process exited
-- (sys.marked_procs says how each was found). Called before the group kill so
-- a leftover in the group is named too; one outside it (setsid, a double
-- fork) is killed here, since the group kill cannot reach it.
function M.sweep(marker, dir, pgid, stdio)
  if not (sys.marked_procs and marker) then return {} end
  local found = {}
  -- our ends of the step's stdout/stderr: on macOS a platform binary hides its
  -- environment, and a backgrounded child still holds the other end
  local fds = {}
  for _, hnd in ipairs(stdio or {}) do
    local okf, fd = pcall(uv.fileno, hnd)
    if okf and type(fd) == "number" then fds[#fds + 1] = fd end
  end
  for _, p in ipairs(sys.marked_procs(marker, dir, table.unpack(fds)) or {}) do
    local in_group = pgid ~= nil and p.pgid == pgid
    if not in_group then pcall(uv.kill, p.pid, caps.SIGKILL) end
    found[#found + 1] = { pid = p.pid, name = p.name, via = p.via, in_group = in_group }
  end
  table.sort(found, function(a, b) return a.pid < b.pid end)
  return found
end

-- A step under rlimits that they ended or kept from starting: why, or nil. Not
-- a test's failure: the suite did not finish.
local function limit_reason(step, code)
  local l = step.rlimits
  if not l or type(code) ~= "number" then return nil end
  if l.cpu and code == 128 + (caps.SIGXCPU or 0) then return string.format("killed by SIGXCPU: over its cpu limit of %d s", l.cpu) end
  if l.cpu and code == 128 + caps.SIGKILL then return string.format("killed under a cpu limit of %d s", l.cpu) end
  if l.fsize and code == 128 + (caps.SIGXFSZ or 0) then
    return string.format("killed by SIGXFSZ: wrote a file past its fsize limit of %d bytes", l.fsize)
  end
  if code == 125 or code == 127 then return "did not start under its rlimits (exit " .. code .. "): see its log" end
end

local function finish_step(ctx, kind, step, h)
  local r = ctx.results[kind][step.name]
  -- Escaped processes are found before anything is killed or removed: their
  -- cwd and open files are part of how they are found.
  local strays = (caps.process_groups and not ctx.no_sweep) and M.sweep(r.marker, r.run.dir, h.pid, { h.stdout, h.stderr }) or {}
  local over
  if h.cgroup then
    local seen, left = {}, nil
    for _, p in ipairs(strays) do seen[p.pid] = true end
    left, over = h.cgroup:close(h.pid)
    for _, p in ipairs(left) do if not seen[p.pid] then strays[#strays + 1] = p end end
  end
  -- A process still in the group (a daemon, a backgrounded child) dies with
  -- the step. Before the handle closes, so its pipes reach EOF.
  if h.pid and caps.process_groups and sys.kill_tree(h.pid, 0) then
    pcall(sys.kill_tree, h.pid, caps.SIGKILL)
    r.group_killed = true
  end
  h:_cleanup()
  local res = h:result()
  r.took = now_ms() - r.started
  r.ms, r.started = math.floor(r.took + 0.5), nil
  r.code, r.timed_out = res.code, res.timed_out
  r.out_bytes, r.out_truncated = res.out_bytes, res.truncated
  if h.spawn_error then
    r.status, r.reason = "error", h.spawn_error
  elseif res.timed_out then
    r.status, r.reason = "timeout", string.format("timed out after %g s", r.timeout_s)
  elseif r.sandbox and confine.unstarted(res.code, r.log) then
    r.status, r.reason = "error", confine.unstarted(res.code, r.log)
  elseif h.cgroup and cgroup.unstarted(res.code, r.log) then
    r.status, r.reason = "error", cgroup.unstarted(res.code, r.log)
  elseif over then
    r.status, r.reason = "error", string.format("over its limit of %d processes and threads", step.rlimits.pids)
  elseif limit_reason(step, res.code) then
    r.status, r.reason = "error", limit_reason(step, res.code)
  elseif res.code == 0 then
    r.status = "pass"
  elseif res.code == 77 then
    r.status = "skip"
  else
    r.status = "fail"
  end
  if r.jailed and res.code ~= 0 then
    r.sandbox_said, r.sandbox_denied = require("jail").denial(r.jailed, { code = res.code, out = slurp(r.log, ctx.out_cap + 4096) })
  end
  r.jailed = nil
  r.premature_exit = sys.stat(r.run.report .. "/premature_exit") ~= nil
  if kind == "suite" then M.read_results(r, step, res) end
  -- A suite that leaves processes behind has not finished, whatever it
  -- exited with: in gate mode it does not count.
  if #strays > 0 then r.stray_killed = strays end
  if ctx.mode == "gate" and (#strays > 0 or r.group_killed) and r.status ~= "error" and r.status ~= "timeout" then
    local names = {}
    for _, p in ipairs(strays) do
      names[#names + 1] = string.format("%s (pid %d, by %s%s)", tostring(p.name or "?"), p.pid, p.via,
        p.in_group and ", in its group" or "")
    end
    if #names == 0 then names[1] = "its process group" end
    r.status = "error"
    r.reason = "left processes running after it exited, killed: " .. table.concat(names, ", ")
  end
  if not ctx.keep_dirs then
    for _, p in ipairs({ r.run.home, r.run.tmp, r.run.dir .. "/xdg" }) do
      local ok, err = tenv.rmrun(p)
      if not ok and sys.stat(p) then r.cleanup_error = (r.cleanup_error or "") .. p .. ": " .. tostring(err) .. "; " end
    end
  end
  r.run = nil
end

-- Let the suite's adapter read what the step left behind: its report (junit)
-- or its output (log), or just the exit code. Sets r.trust, r.tests, r.counts
-- and r.parse = { status, reason }; a report the adapter cannot believe makes
-- the step error, and one with nothing in it no_tests.
function M.read_results(r, step, res)
  local ad = M.adapters[step.adapter]
  if not ad then return end
  if not (r.status == "pass" or r.status == "fail" or (r.status == "skip" and not ad.report)) then return end
  local text, rerr
  if ad.report == "junit" then
    -- report_file: where under report/ the tool writes it (nextest writes
    -- under its store dir); $TEST_REPORT itself by default.
    text, rerr = slurp(r.run.report .. "/" .. (ad.report_file or "junit.xml"), require("testrun.junit").MAX_BYTES)
  elseif ad.report == "log" then
    text, rerr = slurp(r.log, (r.out_bytes or 0) + M.OUT_CAP + 4096)
  end
  local parsed
  if rerr then
    parsed = { status = "error", reason = "report: " .. rerr, trust = "exit_only", tests = {},
               counts = { pass = 0, fail = 0, skip = 0, error = 0 } }
  else
    local okp, p = pcall(ad.parse, text, r.code, step, { truncated = res and res.truncated })
    if not okp then
      p = { status = "error", reason = ad.name .. " parser: " .. tostring(p), trust = "exit_only", tests = {},
            counts = { pass = 0, fail = 0, skip = 0, error = 0 } }
    end
    parsed = p
  end
  r.trust = adapters.weakest(adapters.weakest(parsed.trust, step.trust), r.argv_trust)
  r.tests, r.counts = parsed.tests, parsed.counts
  r.parse = { status = parsed.status, reason = parsed.reason }
  if parsed.status == "error" then
    r.status, r.reason = "error", parsed.reason
  elseif parsed.status == "no_tests" then
    r.status, r.reason = "no_tests", parsed.reason
  end
end

-- ---- the loop -------------------------------------------------------------------

-- Wait for any child to make progress: yield to the scheduler, or turn the loop.
-- The tick timer guarantees a wake-up even when nothing else fires (a drain
-- window, a lock waiting on a sibling).
local function wait_any(ctx)
  if coroutine.isyieldable() then
    coroutine.yield("proc", ctx.tick)
  else
    require("proc").turn()
  end
end

-- retries_for(plan, step) -> how many times a failed suite is run again: the
-- profile's `retries` when it sets one (a gate profile can say 0 for every
-- suite), else the suite's own, else 0.
function M.retries_for(plan, step)
  local p = plan and plan.profile
  local n = p and tonumber(p.retries) or tonumber(step.retries) or 0
  return math.max(0, math.floor(n))
end

-- Would this attempt's result be a failure worth another try? Only a plain
-- fail or a timeout: an error, skip or no_tests is not cured by running the
-- same thing again, and a suite that expects to fail has not failed.
local function retryable(r, step)
  if step.expect == "fail" then return false end
  return r.status == "fail" or r.status == "timeout"
end

-- More failed tests than this in one suite is a break, not a flake, and a
-- process each would take long: such a suite is rerun whole.
M.RERUN_TESTS = 20

-- The ids of a step's failed and errored tests, in order.
function M.failed_ids(r)
  local ids = {}
  for _, t in ipairs(r.tests or {}) do
    if t.status == "fail" or t.status == "error" then ids[#ids + 1] = t.id end
  end
  return ids
end

-- Can each failed test of this result be run again alone? Asked of the
-- adapter per test, against the suite's own words: one that filters for itself
-- (ctest -R) gives nil, and so does an id the filter cannot name.
local function rerun_ids(r, step)
  local ad = M.adapters[step.adapter]
  if r.status ~= "fail" or not (ad and ad.select) then return nil end
  local ids = M.failed_ids(r)
  if #ids == 0 or #ids > M.RERUN_TESTS then return nil end
  local own = {}
  for _, l in ipairs({ step.argv or {}, step.args or {} }) do
    for _, a in ipairs(l) do own[#own + 1] = a end
  end
  for _, id in ipairs(ids) do
    if not ad.select({ id }, own) then return nil end
  end
  return ids
end

-- Give `t` the status flaky: it failed and then passed with nothing changed,
-- so it is not counted with the passes (nor, any more, with the failures).
local function mark_flaky(r, t)
  r.counts[t.status] = (r.counts[t.status] or 1) - 1
  r.counts.flaky = (r.counts.flaky or 0) + 1
  t.status, t.not_run = "flaky", nil
end

-- A suite rerun whole passed: the tests its earlier attempts saw fail are the
-- flaky ones. When no attempt could name one (a timeout, no report), every
-- test is: which of them failed is not known.
local function mark_suite_flaky(r)
  r.flaky, r.flaky_level = true, "suite"
  local bad = {}
  for _, a in ipairs(r.attempts or {}) do
    if #(a.failed or {}) == 0 then bad = nil break end
    for _, id in ipairs(a.failed) do bad[id] = true end
  end
  for _, t in ipairs(r.tests or {}) do
    if t.status == "pass" and (not bad or bad[t.id]) then mark_flaky(r, t) end
  end
end

-- Keep what an attempt showed in r.attempts and clear r for the next one.
local KEEP = { name = true, kind = true, size = true, adapter = true, attempts = true, attempt = true }
local function archive_attempt(r)
  r.attempts = r.attempts or {}
  r.attempts[#r.attempts + 1] = {
    attempt = r.attempt or 1, status = r.status, reason = r.reason, code = r.code, timed_out = r.timed_out,
    ms = r.ms, dir = r.dir, log = r.log, counts = r.counts, failed = M.failed_ids(r),
  }
  for k in pairs(r) do if not KEEP[k] then r[k] = nil end end
  r.status = "not_run"
  r.attempt = (r.attempt or 1) + 1
end

-- A seeded Fisher-Yates over a copy of `list`, so a shuffled order is the
-- same for the same seed (a failure that depends on order can be replayed
-- with --seed) and math.random's own state is left alone.
function M.shuffled(list, seed)
  local out = {}
  for i, v in ipairs(list) do out[i] = v end
  local x = math.floor(tonumber(seed) or 1) % 2147483647
  if x <= 0 then x = x + 2147483646 end
  for i = #out, 2, -1 do
    x = (x * 48271) % 2147483647          -- Park-Miller minimal standard
    local j = x % i + 1
    out[i], out[j] = out[j], out[i]
  end
  return out
end

-- Most tests of one suite told one by one; suite_end has the counts of all.
M.TELL_TESTS = 2000

-- What a step did, to whoever follows the run. The same names and numbers the
-- verdict has, and no message: a test's own text is redacted there, not here.
local function tell(ctx, what, d)
  if not ctx.on_event or ctx.rerun then return end
  d.run_id = ctx.run_id
  ctx.on_event(what, d)
end
-- A copy of the counts: a handler is any Lua in this process, and the verdict
-- is made from r.
local function tell_end(ctx, r, tests)
  local counts = {}
  for k, n in pairs(r.counts or {}) do counts[k] = n end
  for i = 1, tests and math.min(#(r.tests or {}), M.TELL_TESTS) or 0 do
    local t = r.tests[i]
    tell(ctx, "test_end", { suite = r.name, test = tostring(t.id):gsub("%c", " "):sub(1, 200), status = t.status, ms = t.ms })
  end
  tell(ctx, "suite_end", { suite = r.name, kind = r.kind, status = r.status, attempt = r.attempt or 1, ms = r.ms or 0,
                           flaky = r.flaky or false, counts = counts, trust = r.trust })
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
        tell_end(ctx, r)
      elseif locks_free(s) then
        table.remove(pending, i)
        tell(ctx, "suite_start", { suite = s.name, kind = kind, attempt = ctx.results[kind][s.name].attempt or 1 })
        local h = start_step(ctx, kind, s, parent)
        if h then
          for _, l in ipairs(s.locks or {}) do held[l] = true end
          running[#running + 1] = { step = s, h = h, seen = 0 }
          ctx.live[h] = true
        else
          tell_end(ctx, ctx.results[kind][s.name])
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
        -- For the watchdog: a suite that prints is not a stalled wait, however
        -- long it runs; one silent for the whole of its limit is.
        if (e.h.nbytes or 0) > e.seen then
          e.seen = e.h.nbytes
          require("sched").progress()
        end
        if e.h:poll() == "done" then
          ctx.live[e.h] = nil
          finish_step(ctx, kind, e.step, e.h)
          require("sched").progress()
          for _, l in ipairs(e.step.locks or {}) do held[l] = nil end
          table.remove(running, j)
          local r = ctx.results[kind][e.step.name]
          -- Failed, then passed with nothing changed: a flake, which the
          -- verdict judges by the profile's `flaky`, never a plain pass.
          if r.attempts and r.status == "pass" then mark_suite_flaky(r) end
          tell_end(ctx, r, true)
          if kind == "suite" then
            if ctx.rerun then
              -- one test of a failed suite, run alone: rerun_tests counts
            elseif retryable(r, e.step) and (r.attempt or 1) <= M.retries_for(ctx.plan, e.step) then
              -- Only the failed tests, once everything else has ended; or,
              -- when the adapter cannot select them, the suite again.
              local ids = not r.attempts and rerun_ids(r, e.step)
              if ids then
                r.rerun = ids
              else
                archive_attempt(r)
                -- Next in line, so a retry runs while its failure is fresh.
                table.insert(pending, 1, e.step)
              end
            end
          end
        else
          j = j + 1
        end
      end
    end
  end
end

-- Run each test in r.rerun again, alone and one at a time, up to the suite's
-- retries, stopping at the first pass. The seed, the environment and the
-- command are the suite's; only the adapter's filter is added. A rerun counts
-- as a pass only when its process exited 0 and its report has this test
-- passing. r.reruns keeps what each one did.
local function rerun_tests(ctx, step, parent)
  local r = ctx.results.suite[step.name]
  local ids = r.rerun
  r.rerun, r.reruns = nil, {}
  local by_id, left, n = {}, #ids, 0
  local known = {}
  for i, t in ipairs(r.tests) do by_id[t.id] = t; known[i] = t.id end
  for try = 2, M.retries_for(ctx.plan, step) + 1 do
    if left == 0 then break end
    r.attempt = try
    for i, id in ipairs(ids) do
      if by_id[id].status ~= "flaky" then
        n = n + 1
        local one = {}
        for k, v in pairs(step) do one[k] = v end
        one.select_tests, one.known_tests = { id }, known
        local rr = blank_result("suite", one)
        rr.dname = string.format("%s+%d.%d", step.name, try, i)
        local sub = setmetatable({ rerun = true, results = { suite = { [step.name] = rr } } }, { __index = ctx })
        run_steps(sub, "suite", { one }, parent, 1, function() return true end)
        local ran, passed = {}, false
        for _, t in ipairs(rr.tests or {}) do
          if t.status ~= "skip" then ran[#ran + 1] = t.id end
          if t.id == id and t.status == "pass" and rr.status == "pass" then passed = true end
        end
        r.reruns[n] = { test = id, attempt = try, status = passed and "pass" or rr.status == "pass" and "error" or rr.status,
                        reason = rr.reason, code = rr.code, ms = rr.ms, dir = rr.dir, log = rr.log, ran = ran }
        if passed then
          mark_flaky(r, by_id[id])
          left = left - 1
        end
      end
    end
  end
  if left == 0 and (r.counts.fail or 0) + (r.counts.error or 0) == 0 then
    -- Every failure passed when run alone: a flake, judged like one.
    r.status, r.reason, r.flaky, r.flaky_level = "pass", nil, true, "test"
  end
  tell_end(ctx, r)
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
--   opts.cached      suite -> its result in an earlier run (testrun.cache): not
--                    started, nor a build that only such suites need
--   opts.uncached    suite -> why its result could not be reused
--   opts.on_event    function(what, data) told as the run goes (docs/testrun.md,
--                    "Following a run"): plan, suite_start, test_end, suite_end
--   opts.on_start    function(handle) told of each step's process
--   opts.workspace   where the caller's own sandbox lets it write (default: where
--                    its bash starts), and opts.own, one more folder, made for the run
-- result = { schema, run_id, dir, cell, mode, jobs, seed, disk_floor, status
--            ("ok" | "infra"), reason, builds = {...}, suites = {...}, ms },
--            refused: the reason when a sandbox could not be applied
-- Each step: name, kind, status, reason, dir, log, argv, trust, timeout_s, code,
-- tests, counts, parse (suites whose adapter read a result), trust_reasons
-- (why the adapter lowered the suite's trust: an argument or variable it
-- cannot vouch for),
-- timed_out, pgid, group_killed, stray_killed, ms, out_bytes, out_truncated,
-- env_dropped, premature_exit, marker, cleanup_error, sandbox_said (what the
-- caller's own sandbox may have refused it) and sandbox_denied; after a retry, `attempt` (this one's
-- number), `attempts` (the earlier ones: status, reason, code, ms, dir, log,
-- counts, failed) and `flaky`, with flaky_level "suite" (rerun whole) or "test"
-- (each failed test rerun alone; `reruns` says what each did: test, attempt,
-- status, reason, code, ms, dir, log, ran). res.order lists the suites in the order they started
-- when the profile shuffled them.
function M.run(plan, opts)
  opts = opts or {}
  assert(type(plan) == "table" and plan.suites and plan.builds, "testrun.run: not a plan")
  local t0 = now_ms()
  local started = os.time()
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
    keep_dirs = opts.keep_dirs, parent_env = opts.parent_env, on_event = opts.on_event, on_start = opts.on_start, own = opts.own,
    results = { build = {}, suite = {} }, live = {}, probes = {},
  }
  local res = {
    schema = M.SCHEMA, run_id = ctx.run_id, cell = ctx.cell, mode = mode,
    jobs = math.max(1, math.floor(tonumber(opts.jobs) or 1)), seed = ctx.seed,
    disk_floor = opts.disk_floor or M.DISK_FLOOR, status = "ok", builds = {}, suites = {},
    started = started,
  }
  for _, b in ipairs(plan.builds) do
    ctx.results.build[b.name] = blank_result("build", b); res.builds[#res.builds + 1] = ctx.results.build[b.name]
  end
  for _, s in ipairs(plan.suites) do
    ctx.results.suite[s.name] = blank_result("suite", s); res.suites[#res.suites + 1] = ctx.results.suite[s.name]
  end
  local suites, builds = {}, {}
  do
    local needed, spared = {}, {}
    for _, s in ipairs(plan.suites) do
      local hit = opts.cached and opts.cached[s.name]
      if hit then for k, v in pairs(hit) do ctx.results.suite[s.name][k] = v end else suites[#suites + 1] = s end
      ctx.results.suite[s.name].uncached = opts.uncached and opts.uncached[s.name]
      for _, n in ipairs(s.needs or {}) do
        if hit then spared[n] = hit.cached_from else needed[n] = true end
      end
    end
    for _, b in ipairs(plan.builds) do
      if spared[b.name] and not needed[b.name] then
        local r = ctx.results.build[b.name]
        r.status, r.cached_from = "pass", spared[b.name]
      else builds[#builds + 1] = b end
    end
  end
  tell(ctx, "plan", { project = plan.project and plan.project.name, profile = plan.profile and plan.profile.name, mode = mode,
                      cell = ctx.cell, plan_digest = plan.plan_digest, builds = #plan.builds, suites = #plan.suites })
  local function infra(reason)
    res.status, res.reason = "infra", reason
    res.ms = math.floor(now_ms() - t0 + 0.5)
    return res
  end
  if not base then return infra("no run base: pass opts.base or open a store") end
  res.dir, ctx.base = base .. "/" .. ctx.run_id, base

  -- 1. disk floor, before anything is created
  local where = existing(base)
  local free, ferr = sys.diskfree(where)
  if not free then return infra("disk: cannot read free space under " .. where .. ": " .. tostring(ferr)) end
  res.disk_free = free
  if free < res.disk_floor then
    return infra(string.format("disk: %.0f bytes free under %s, below the floor of %.0f bytes",
      free, where, res.disk_floor))
  end

  ctx.sandbox = confine.ready(plan, opts.workspace)
  if ctx.sandbox and ctx.sandbox.infra then
    res.refused = ctx.sandbox.infra
    return infra(res.refused)
  end

  local cell_dir = res.dir .. "/" .. ctx.cell
  local okd, derr = sys.mkdir_p(cell_dir .. "/+build")
  if not okd and sys.stat(cell_dir) ~= "dir" then return infra("cannot create " .. cell_dir .. ": " .. tostring(derr)) end
  if sys.chmod then
    pcall(sys.chmod, base, 448)
    pcall(sys.chmod, res.dir, 448)
  end

  local limited = false
  for _, list in ipairs({ builds, suites }) do
    for _, s in ipairs(list) do limited = limited or (s.rlimits and s.rlimits.pids ~= nil) end
  end
  ctx.cgroups = cgroup.open(limited)
  ctx.tick = uv.new_timer()
  uv.timer_start(ctx.tick, 50, 50, function() end)
  local ok, err = pcall(function()
    -- 2. builds, one at a time
    for _, s in ipairs(res.suites) do if s.cached_from then tell_end(ctx, s, true) end end
    run_steps(ctx, "build", builds, cell_dir .. "/+build", 1, function() return true end)
    -- 3. suites, in a seeded order when the profile asks for shuffle, so a
    -- suite that only passes after another one has run shows up.
    local order = suites
    if plan.profile and plan.profile.shuffle then
      order = M.shuffled(suites, ctx.seed)
      res.order = {}
      for i, s in ipairs(order) do res.order[i] = s.name end
    end
    run_steps(ctx, "suite", order, cell_dir, res.jobs, function(s)
      for _, n in ipairs(s.needs or {}) do
        local b = ctx.results.build[n]
        if not b or b.status ~= "pass" then
          return false, string.format("build '%s' did not pass (%s)", n, b and b.status or "not in the plan")
        end
      end
      return true
    end)
    -- 4. failed tests again, alone
    for _, s in ipairs(order) do
      if ctx.results.suite[s.name].rerun then rerun_tests(ctx, s, cell_dir) end
    end
  end)
  -- A runner error leaves no child behind.
  for h in pairs(ctx.live) do
    if h.pid then pcall(sys.kill_tree, h.pid, caps.SIGKILL) end
    h:kill("sigkill")
    h:_cleanup()
    if h.cgroup then h.cgroup:close() end
  end
  if ctx.cgroups then ctx.cgroups:close() end
  pcall(uv.close, ctx.tick)
  if not ok then return infra("runner: " .. tostring(err)) end
  res.ms = math.floor(now_ms() - t0 + 0.5)
  return res
end

-- explain_env(plan, opts) -> { steps = { {kind, name, names, dropped, secret_ok} } }
-- The environment each step of the plan would get, built by the same code
-- start_step uses, with the run dirs written as "<run>/..." and nothing
-- created or started. Only names leave this function: a step's values can
-- hold whatever the parent had, and the caller prints this to a terminal.
function M.explain_env(plan, opts)
  opts = opts or {}
  local ctx = {
    plan = plan, run_id = "<run_id>", cell = opts.cell or cell_name(plan.cell), seed = 0,
    mult = multiplier(plan, opts),
    source_date_epoch = opts.source_date_epoch or M.SOURCE_DATE_EPOCH, parent_env = opts.parent_env,
  }
  local function fake_run(kind, name)
    local d = "<run>/" .. (kind == "build" and "+build/" or "") .. path_name(name)
    return {
      dir = d, home = d .. "/home", tmp = d .. "/tmp", out = d .. "/out", report = d .. "/report",
      xdg = { config = d .. "/xdg/config", cache = d .. "/xdg/cache", data = d .. "/xdg/data",
              state = d .. "/xdg/state" },
    }
  end
  local out = { steps = {} }
  local function one(kind, step)
    local env, rep = step_env(ctx, kind, step, fake_run(kind, step.name))
    local names = {}
    for k in pairs(env) do names[#names + 1] = k end
    table.sort(names)
    local dropped = {}
    for _, d in ipairs(rep.dropped or {}) do dropped[#dropped + 1] = { name = d.name, reason = d.reason } end
    table.sort(dropped, function(a, b) return tostring(a.name) < tostring(b.name) end)
    local ok_names = {}
    for k, why in pairs(rep.secret_ok or {}) do ok_names[#ok_names + 1] = { name = k, reason = why } end
    table.sort(ok_names, function(a, b) return a.name < b.name end)
    out.steps[#out.steps + 1] = { kind = kind, name = step.name, names = names, dropped = dropped,
                                  secret_ok = ok_names, digest = M.env_digest(env, env.BOGGART_RUN_MARKER) }
  end
  for _, b in ipairs(plan.builds) do one("build", b) end
  for _, s in ipairs(plan.suites) do one("suite", s) end
  return out
end

return M
