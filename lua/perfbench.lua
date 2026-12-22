-- perfbench.lua -- measure a benchmark command at a commit or in a checkout,
-- and decide "is this a regression?" in code. Shared by the perf skills
-- (perf_bisect, profile_change, worktree_bench): the loop and the stop
-- condition are arithmetic over numbers, so none of them needs a model turn
-- to decide which commit to try next or whether a number got worse.
--
-- Every command (git, the build, the benchmark) goes through verify_cmd.run:
-- admitted exactly as a `bash` tool call is, then run with a hermetic
-- environment. The skill's code is not a way around the permission gate.
local vcmd = require("verify_cmd")
local M = {}

M.TIMEOUT = 900   -- seconds one build or benchmark run may take

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
M.shq = shq

local function now_ms() return require("uv").hrtime() / 1e6 end

-- sh(dir, cmd) -> ok, output-without-header. The command runs in `dir`.
function M.sh(dir, cmd, timeout)
  local full = (dir and dir ~= "") and ("cd " .. shq(dir) .. " && " .. cmd) or cmd
  local okr, out = vcmd.run(full, timeout or M.TIMEOUT)
  out = tostring(out or "")
  local body = out:gsub("^%[exit=[^%]]*%][^\n]*\n?", "", 1)
  return okr, body, out
end

-- git(dir, args) -> ok, trimmed output
function M.git(dir, args)
  local okg, out = M.sh(dir, "git " .. args, 120)
  return okg, (out:gsub("%s+$", ""))
end

-- One number from one run. With a `metric` pattern, the first capture of it in
-- the output (a benchmark that prints its own figure); without, the run's wall
-- time in ms. -> value | nil, why
local function one(dir, cmd, metric, timeout)
  local t0 = now_ms()
  local okr, out, raw = M.sh(dir, cmd, timeout)
  local ms = now_ms() - t0
  if not okr then return nil, "`" .. cmd .. "` failed: " .. raw:sub(1, 400) end
  if metric then
    local v = tonumber(out:match(metric))
    if not v then return nil, "`" .. cmd .. "` printed no number matching " .. metric end
    return v
  end
  return ms
end

local function median(xs)
  table.sort(xs)
  local n = #xs
  if n % 2 == 1 then return xs[(n + 1) // 2] end
  return (xs[n // 2] + xs[n // 2 + 1]) / 2
end

-- measure(dir, o) -> { value, samples, unit } | nil, why
-- o: cmd (required), build (run once first), runs (default 3, the median is
-- the value), metric (a Lua pattern with one capture), timeout.
function M.measure(dir, o)
  if o.build and o.build ~= "" then
    local okb, _, raw = M.sh(dir, o.build, o.timeout)
    if not okb then return nil, "build failed: " .. raw:sub(1, 400) end
  end
  local runs = math.max(1, math.floor(tonumber(o.runs) or 3))
  local samples = {}
  for i = 1, runs do
    local v, why = one(dir, o.cmd, o.metric, o.timeout)
    if not v then return nil, why end
    samples[i] = v
  end
  local copy = {}
  for i, v in ipairs(samples) do copy[i] = v end
  return { value = median(copy), samples = samples, unit = o.metric and "metric" or "ms" }
end

-- delta_pct(base, v, higher_is_better) -> how much WORSE v is than base, in %.
-- Positive is worse whichever way the metric points.
function M.delta_pct(base, v, higher_is_better)
  if base == 0 then return (v == 0) and 0 or math.huge end
  local d = (v - base) / math.abs(base) * 100
  return higher_is_better and -d or d
end

function M.regressed(base, v, threshold, higher_is_better)
  return M.delta_pct(base, v, higher_is_better) > (tonumber(threshold) or 10)
end

-- ---- probe worktrees: a commit checked out beside the repo ------------------

-- The probes this process has made and not yet removed, by path. A skill's
-- finally sweeps the ones its invocation made, so a raise mid-bisect cannot
-- leave a checkout behind.
M.open_probes = {}

local seq = 0
function M.probe_add(repo, sha)
  seq = seq + 1
  local base = (sys.tmpdir and sys.tmpdir() or "/tmp") .. "/boggart-perf-probes"
  sys.mkdir_p(base)
  local path = string.format("%s/%d-%d-%s", base, os.time(), seq, tostring(sha):sub(1, 12))
  local okw, out = M.git(repo, "worktree add --detach " .. shq(path) .. " " .. shq(sha))
  if not okw then return nil, "cannot check out " .. tostring(sha) .. ": " .. out end
  M.open_probes[path] = repo
  return path
end

function M.probe_remove(path)
  local repo = M.open_probes[path]
  if not repo then return true end
  local okr, out = M.git(repo, "worktree remove --force " .. shq(path))
  if okr then M.open_probes[path] = nil; return true end
  return nil, out
end

-- Remove every probe still open under `repo` (all when nil). -> removed, errors
function M.sweep(repo)
  local n, errs = 0, {}
  for path, r in pairs(M.open_probes) do
    if repo == nil or r == repo then
      local okr, why = M.probe_remove(path)
      if okr then n = n + 1 else errs[#errs + 1] = path .. ": " .. tostring(why) end
    end
  end
  return n, errs
end

-- Probe worktrees git still lists for `repo` (what a verify checks).
function M.leftover_probes(repo)
  local okl, out = M.git(repo, "worktree list --porcelain")
  local left = {}
  if not okl then return left end
  for path in out:gmatch("worktree ([^\n]+)") do
    if path:find("/boggart%-perf%-probes/") then left[#left + 1] = path end
  end
  return left
end

-- measure_at(repo, sha, o) -> measurement | nil, why. Checks the commit out in
-- a probe worktree, builds and measures there, and removes it again.
function M.measure_at(repo, sha, o)
  local path, why = M.probe_add(repo, sha)
  if not path then return nil, why end
  local okm, m, mwhy = pcall(M.measure, path, o)
  local okr, rwhy = M.probe_remove(path)
  if not okm then return nil, tostring(m) end
  if not m then return nil, mwhy end
  if not okr then return nil, "probe not removed: " .. tostring(rwhy) end
  return m
end

-- The repo the skills act on: args.dir, else the process cwd.
function M.repo_of(args)
  local d = type(args) == "table" and type(args.dir) == "string" and args.dir ~= "" and args.dir or nil
  return d or (sys.cwd and sys.cwd()) or "."
end

-- The common options, normalized from a skill's args.
function M.opts(args, default_threshold)
  args = type(args) == "table" and args or {}
  return {
    cmd = args.cmd, build = args.build, runs = args.runs, metric = args.metric,
    timeout = tonumber(args.timeout_s), higher_is_better = args.higher_is_better == true,
    threshold = tonumber(args.threshold) or default_threshold,
  }
end

return M
