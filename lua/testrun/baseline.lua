-- testrun/baseline.lua -- did the tests fail before the change?
-- (docs/testrun.md, "Baseline proof").
--
--   baseline.prune(root, base)                      -- at the start of every run
--   local b = baseline.get(plan, res, { base_sha = SHA, criteria = refs })
--   local proof = baseline.judge(b, tests)          -- f2p, p2p, reasons
--
-- A test that passes today proves a fix only if it did not pass before it. So
-- the suites holding a criterion's tests are run a second time in a git worktree
-- of the base commit, <run dir>/base, with this plan's builds and commands:
-- criterion tests must be red there (absent counts), and every other test that
-- was green there must be green now. The worktree goes when the run is over. A
-- runner that was killed leaves its worktree behind; the next run removes it.
local M = {}

M.GIT_TIMEOUT = 600
M.DIR = "base"

local function git(dir, args, timeout)
  local out, code = require("ship").run_git(dir, args, timeout or 30)
  if code ~= 0 then return nil, tostring(out or code):gsub("%s+$", "") end
  return (out:gsub("%s+$", ""))
end

local function real(p) return require("uv").fs_realpath(p) or p end

-- ---- the worktree ------------------------------------------------------------------

local function owner_file(run_dir) return run_dir .. "/base.owner" end

local function claim(run_dir)
  local pid = sys.pid()
  local f, err = io.open(owner_file(run_dir), "wb")
  if not f then return nil, tostring(err) end
  f:write(tostring(pid), " ", require("threadstore").pid_started(pid) or "", "\n")
  f:close()
  return true
end

-- Is the runner that made this worktree still running? The start time tells it
-- from a later process with its pid.
local function owned(run_dir)
  local f = io.open(owner_file(run_dir), "rb")
  if not f then return false end
  local pid, started = (f:read("a") or ""):match("^(%d+) ([^\n]*)")
  f:close()
  if not pid then return false end
  local now = require("threadstore").pid_started(math.tointeger(tonumber(pid)))
  return now ~= nil and (started == "" or now == started)
end

local function remove(root, dir)
  git(root, { "worktree", "remove", "--force", "--force", dir }, M.GIT_TIMEOUT)
  -- A build can leave directories git cannot delete.
  if sys.stat(dir) then require("testrun.env").rmrun(dir) end
  git(root, { "worktree", "prune" })
  return sys.stat(dir) == nil
end

-- prune(root, base) -> how many worktrees went. Removes the baseline worktrees
-- under this run base whose runner is gone, first killing what that runner left
-- running in them. Another run's, still going, is not touched.
function M.prune(root, base)
  if type(root) ~= "string" or type(base) ~= "string" or not sys.stat(base) then return 0 end
  local list = git(root, { "worktree", "list", "--porcelain" })
  if not list then return 0 end
  local under, n = real(base) .. "/", 0
  for path in (list .. "\n"):gmatch("worktree ([^\n]+)\n") do
    -- real(): the directory itself may be gone, its run dir too
    local run_dir = path:match("^(.*)/" .. M.DIR .. "$")
    local rr = run_dir and real(run_dir)
    if rr and rr:sub(1, #under) == under and not rr:sub(#under + 1):find("/", 1, true) and not owned(rr) then
      if sys.caps().process_groups then require("testrun.sched").sweep(rr, rr) end
      if remove(root, path) then n = n + 1 end
    end
  end
  return n
end

local function checkout(root, sha, run_dir)
  local ok, err = claim(run_dir)
  if not ok then return nil, "cannot write in the run dir: " .. err end
  local dir = real(run_dir) .. "/" .. M.DIR
  -- the repository's hooks are not part of the proof
  local out, gerr = git(root, { "-c", "core.hooksPath=/dev/null", "worktree", "add", "--detach", "--force", dir, sha },
    M.GIT_TIMEOUT)
  if not out then return nil, "git worktree add: " .. gerr:sub(-300), dir end
  return dir
end

-- ---- which tests --------------------------------------------------------------------

local function matches(ref, t) return require("tracker_prove").matches(ref, t) end

local function touched(plan, res, refs)
  local want = {}
  for _, s in ipairs(res.suites or {}) do
    for _, t in ipairs(s.tests or {}) do
      for _, ref in ipairs(refs) do
        if matches(ref, { suite = s.name, id = tostring(t.id) }) then want[s.name] = true end
      end
    end
  end
  local suites, needed = {}, {}
  for _, s in ipairs(plan.suites) do
    if want[s.name] then
      suites[#suites + 1] = s
      for _, b in ipairs(s.needs or {}) do needed[b] = true end
    end
  end
  local builds = {}
  for _, b in ipairs(plan.builds) do if needed[b.name] then builds[#builds + 1] = b end end
  return suites, builds
end

-- ---- the cache ------------------------------------------------------------------------

-- What the baseline's result depends on: the commit, what is run there and the
-- parent's variables a step may see. Not the root or the seed, which differ
-- between runs that would find the same.
local function action_key(plan, suites, builds, sha, prefix, cell)
  local env = { "PATH=" .. (os.getenv("PATH") or "") }
  for _, n in ipairs(plan.project and plan.project.env_allow or {}) do env[#env + 1] = n .. "=" .. (os.getenv(n) or "") end
  return require("hash_c").sha256(require("testrun.plan").encode({
    version = 1, sha = sha, prefix = prefix, cell = cell, suites = suites, builds = builds, env = env,
    settings = plan.settings, project = plan.project }))
end

local function store() return (bog and bog.db) and require("runstore").tests or nil end

-- ---- the run ---------------------------------------------------------------------------

-- get(plan, res, opts) -> { sha, key, cached, error, builds, suites = { {name,
-- status, new, tests = { {id, status} }} } }
--   opts.base_sha   the commit to compare with
--   opts.criteria   the test_refs of the criteria
-- The rest are testrun.run's. `error` says why there is no baseline to believe:
-- a base that does not build, or a suite whose result cannot be read there,
-- shows nothing about its tests.
function M.get(plan, res, opts)
  local json = require("json")
  local refs = opts.criteria
  local root = plan.root
  local out = { cached = false, builds = {}, suites = {} }
  local asked = tostring(opts.base_sha)
  if asked:sub(1, 1) == "-" then out.error = "'" .. asked .. "' is not a commit" return out end
  local sha, gerr = git(root, { "rev-parse", "--verify", "--quiet", asked .. "^{commit}" })
  if not sha then
    out.error = "no commit " .. asked .. " in this repository" .. (gerr ~= "" and ": " .. gerr or "")
    return out
  end
  out.sha = sha
  local prefix = git(root, { "rev-parse", "--show-prefix" }) or ""
  local suites, builds = touched(plan, res, refs)
  if #suites == 0 then return out end       -- judge() names the refs nothing matched
  out.key = action_key(plan, suites, builds, sha, prefix, res.cell)

  local st = store()
  if st then
    local okc, body = pcall(st.baseline, out.key)
    local okj, hit = pcall(json.decode, okc and body or "")
    if okj and type(hit) == "table" and type(hit.suites) == "table" then
      out.cached, out.suites = true, hit.suites
      for _, s in ipairs(out.suites) do if s.tests == nil or s.tests == json.array then s.tests = {} end end
      return out
    end
  end

  local dir, cerr, half = checkout(root, sha, res.dir)
  local ok, err = pcall(function()
    if not dir then out.error = cerr return end
    local at = (dir .. "/" .. prefix):gsub("/+$", "")
    -- A suite the base does not declare is new, and so are its tests.
    local declared
    local bm = require("testrun.load").file(at)
    if bm then
      declared = {}
      for _, d in ipairs(bm.decls) do if d.kind == "suite" then declared[d.name] = true end end
    elseif sys.stat(at .. "/" .. require("testrun.load").MANIFEST) == nil then
      declared = nil                        -- no manifest then: every suite is tried
    end
    local p = {}
    for k, v in pairs(plan) do p[k] = v end
    p.root, p.builds, p.suites = at, builds, {}
    for _, s in ipairs(suites) do
      if declared and not declared[s.name] then
        out.suites[#out.suites + 1] = { name = s.name, status = "not_run", new = true, tests = {} }
      else
        p.suites[#p.suites + 1] = s
      end
    end
    if #p.suites == 0 then return end
    if sys.stat(at) ~= "dir" then out.error = "the project is not in " .. sha:sub(1, 12) return end
    local ro = {}
    for k, v in pairs(opts) do ro[k] = v end
    ro.base, ro.run_id, ro.seed, ro.cell, ro.own = res.dir, "baseline", res.seed, res.cell, dir
    local r = require("testrun.sched").run(p, ro)
    if r.status ~= "ok" then out.error = tostring(r.reason) return end
    for _, b in ipairs(r.builds) do
      out.builds[#out.builds + 1] = { name = b.name, status = b.status, code = b.code, ms = b.ms }
      if b.status ~= "pass" then
        out.error = string.format("build '%s' at %s: %s (its log: %s)", b.name, sha:sub(1, 12), b.status, tostring(b.log))
      end
    end
    for _, s in ipairs(r.suites) do
      local e = { name = s.name, status = s.status, code = s.code, ms = s.ms, tests = {} }
      for i, t in ipairs(s.tests or {}) do e.tests[i] = { id = tostring(t.id), status = t.status } end
      out.suites[#out.suites + 1] = e
      if not out.error and s.status ~= "pass" and s.status ~= "fail" and s.status ~= "no_tests" then
        out.error = string.format("suite '%s' at %s: %s%s", s.name, sha:sub(1, 12), s.status,
          s.reason and (": " .. tostring(s.reason)) or "")
      end
    end
  end)
  if not remove(root, dir or half or real(res.dir) .. "/" .. M.DIR) then
    out.error = out.error or "its worktree could not be removed: " .. tostring(dir or half)
  end
  os.remove(owner_file(res.dir))
  if not ok then out.error = "runner: " .. tostring(err) end
  if st and not out.error then
    local list = {}
    for i, s in ipairs(out.suites) do
      list[i] = { name = s.name, status = s.status, new = s.new, tests = #s.tests > 0 and s.tests or json.array }
    end
    pcall(st.set_baseline, out.key, json.encode({ suites = list }))
  end
  return out
end

-- ---- what it shows ------------------------------------------------------------------------

-- judge(b, refs, tests, quarantined) -> { f2p, p2p, reasons }
--   tests         the verdict's tests ({ suite, id, status })
--   quarantined   the verdict's list of that name: such a test may have gone red
-- f2p has a row per test a criterion names ({ ref, suite, id, base, head,
-- red_at_base }), p2p one per other test that passed at base ({ suite, id, base,
-- head }). `base` is "absent" for a test that was not there, `head` for one that is
-- gone. A flaky test did pass at the base, so it is not red there. Every reason
-- makes the run inconclusive.
function M.judge(b, refs, tests, quarantined)
  local out = { f2p = {}, p2p = {}, reasons = {} }
  local function reason(s) out.reasons[#out.reasons + 1] = "baseline: " .. s end
  if b.error then reason(b.error) return out end
  local short = tostring(b.sha):sub(1, 12)
  local at, now = {}, {}
  local function key(s, id) return s .. "\0" .. id end
  for _, s in ipairs(b.suites) do
    for _, t in ipairs(s.tests) do at[key(s.name, t.id)] = t.status end
  end
  local criterion, excused = {}, {}
  for _, q in ipairs(quarantined or {}) do excused[key(q.suite, q.test)] = true end
  for _, t in ipairs(tests) do now[key(t.suite, t.id)] = t.status end
  for _, ref in ipairs(refs) do
    local hit, red, ran = false, false, false
    for _, t in ipairs(tests) do
      if matches(ref, t) then
        local was = at[key(t.suite, t.id)] or "absent"
        local r = was ~= "pass" and was ~= "flaky" and was ~= "skip"
        hit, red, ran = true, red or r, ran or t.status == "pass"
        criterion[key(t.suite, t.id)] = true
        out.f2p[#out.f2p + 1] = { ref = ref, suite = t.suite, id = t.id, base = was, head = t.status, red_at_base = r }
      end
    end
    if not hit then
      reason(string.format("no collected test matches the criterion's '%s'", ref))
    elseif not ran then
      reason(string.format("no test of the criterion's '%s' passed", ref))
    elseif not red then
      reason(string.format("test does not prove the fix: '%s' already passes at %s", ref, short))
    end
  end
  for _, s in ipairs(b.suites) do
    for _, t in ipairs(s.tests) do
      local k = key(s.name, t.id)
      if t.status == "pass" and not criterion[k] then
        local head = now[k] or "absent"
        out.p2p[#out.p2p + 1] = { suite = s.name, id = t.id, base = "pass", head = head }
        if head ~= "pass" and not excused[k] then
          reason(string.format("%s::%s passed at %s and is %s now", s.name, t.id, short, head))
        end
      end
    end
  end
  return out
end

return M
