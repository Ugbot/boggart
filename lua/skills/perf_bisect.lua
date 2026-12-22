-- skill: perf_bisect -- find the first commit where a benchmark got worse.
-- Ported from the ai-grind perf-bisect procedure. The bisect is a loop whose
-- stop condition is arithmetic (two adjacent commits, one under the threshold
-- and one over), so the whole search runs as code: each probe is a detached
-- worktree, built and measured, then removed. The model is needed only to say
-- what to measure, and to read the answer.
local pb = require("perfbench")

-- bisect(args, ctx) -> result table (status = "found" | "no_regression"), or
-- raises with the reason. Records every probe worktree in ctx so finally can
-- sweep any a raise left behind.
local function bisect(args, ctx)
  args = type(args) == "table" and args or {}
  local repo = pb.repo_of(args)
  local o = pb.opts(args, 10)
  if type(o.cmd) ~= "string" or o.cmd == "" then error("perf_bisect needs `cmd`, the benchmark to run", 0) end
  if type(args.good) ~= "string" or args.good == "" then
    error("perf_bisect needs `good`, a commit where the benchmark was fast", 0)
  end
  local okg, good = pb.git(repo, "rev-parse --verify " .. pb.shq(args.good .. "^{commit}"))
  if not okg then error("not a commit: " .. args.good, 0) end
  local okb, bad = pb.git(repo, "rev-parse --verify " .. pb.shq((args.bad or "HEAD") .. "^{commit}"))
  if not okb then error("not a commit: " .. tostring(args.bad or "HEAD"), 0) end
  local okl, list = pb.git(repo, "rev-list --ancestry-path --reverse " .. good .. ".." .. bad)
  local commits = {}
  if okl then for sha in list:gmatch("%x+") do commits[#commits + 1] = sha end end
  if #commits == 0 then error("no commits from " .. args.good .. " to " .. tostring(args.bad or "HEAD"), 0) end

  local probes, by_sha = {}, {}
  local function measure(sha)
    if by_sha[sha] then return by_sha[sha] end
    local m, why = pb.measure_at(repo, sha, o)
    if not m then error("at " .. sha:sub(1, 12) .. ": " .. tostring(why), 0) end
    local p = { sha = sha, value = m.value, samples = m.samples }
    probes[#probes + 1] = p
    by_sha[sha] = p
    if ctx then ctx.perf_probes = probes end
    return p
  end
  local g = measure(good)
  local function judge(p)
    p.delta_pct = pb.delta_pct(g.value, p.value, o.higher_is_better)
    p.regressed = p.delta_pct > o.threshold
    return p.regressed
  end
  g.delta_pct, g.regressed = 0, false
  local b = measure(bad)
  local res = { repo = repo, good = good, bad = bad, threshold = o.threshold,
    unit = o.metric and "metric" or "ms", probes = probes, commits = #commits }
  if not judge(b) then
    res.status = "no_regression"
    res.delta_pct = b.delta_pct
    return res
  end
  -- commits[0] is good (not regressed), commits[#commits] is bad (regressed);
  -- the invariant holds at lo and hi until they are adjacent.
  local lo, hi = 0, #commits
  while hi - lo > 1 do
    local mid = (lo + hi) // 2
    if judge(measure(commits[mid])) then hi = mid else lo = mid end
  end
  local first = commits[hi]
  local _, subject = pb.git(repo, "log -1 --format=%s " .. first)
  res.status = "found"
  res.first_bad = first
  res.subject = subject
  res.parent = lo == 0 and good or commits[lo]
  res.delta_pct = by_sha[first].delta_pct
  return res
end

local function render(r)
  local lines = {}
  if r.status == "no_regression" then
    lines[1] = string.format("No regression: %s is %+.1f%% against %s (threshold %g%%).",
      r.bad:sub(1, 12), r.delta_pct, r.good:sub(1, 12), r.threshold)
  else
    lines[1] = string.format("First bad commit: %s %s", r.first_bad, r.subject or "")
    lines[2] = string.format("  %+.1f%% against the good commit %s (threshold %g%%); its parent %s is under it.",
      r.delta_pct, r.good:sub(1, 12), r.threshold, r.parent:sub(1, 12))
  end
  lines[#lines + 1] = string.format("Probes (%s, median):", r.unit)
  for _, p in ipairs(r.probes) do
    lines[#lines + 1] = string.format("  %s  %.3f  %+.1f%%%s", p.sha:sub(1, 12), p.value,
      p.delta_pct or 0, p.regressed and "  REGRESSED" or "")
  end
  return table.concat(lines, "\n")
end

local schema = {
  type = "object",
  properties = {
    cmd = { type = "string", description = "the benchmark command, run in the checkout" },
    good = { type = "string", description = "a commit where the benchmark was fast" },
    bad = { type = "string", description = "a commit where it is slow (default HEAD)" },
    build = { type = "string", description = "build command run once per probe before the benchmark" },
    threshold = { type = "number", description = "percent worse than good that counts as regressed (default 10)" },
    runs = { type = "integer", description = "runs per probe; the median counts (default 3)" },
    metric = { type = "string", description = "Lua pattern capturing the number the benchmark prints; default: wall time in ms" },
    higher_is_better = { type = "boolean", description = "the metric is a throughput: lower is the regression" },
    dir = { type = "string", description = "the repository (default: the working directory)" },
  },
  required = { "cmd", "good" },
}

return {
  description = "Find the commit that made a benchmark slower: binary-search the commits "
    .. "between a known-fast one and a slow one, building and measuring each probe in its own "
    .. "worktree. Use when a benchmark regressed and you do not know which commit did it.",
  invocation = "model",
  fallback = { "core" },
  tools = { "bash", "read", "git_diff" },
  keywords = { "perf", "performance", "regression", "bisect", "benchmark", "slower", "commit" },

  -- Pure reads: where HEAD is and which build this repo has, so the model
  -- starts knowing what to pass.
  before = function(ctx)
    local repo = pb.repo_of(ctx and ctx.args)
    local okh, head = pb.git(repo, "rev-parse --short HEAD")
    return { set = { head = okh and head or nil, build_cmd = require("verify_cmd").detect_build(repo) } }
  end,

  instructions = function(ctx)
    local head = ctx and ctx.head or "HEAD"
    local build = ctx and ctx.build_cmd
    return [[
# Perf bisect

Call `skill__perf_bisect__bisect` once. It does the whole search in code: it
checks each probe commit out in its own worktree, ]] .. (build
      and ("builds it (pass `build`, e.g. `" .. build .. "`), ")
      or "builds it when you pass `build`, ") .. [[runs `cmd`
`runs` times, takes the median, and halves the range until two adjacent commits
straddle the threshold. HEAD is ]] .. head .. [[.

You supply: `cmd` (the benchmark), `good` (a commit known fast; ask the user or
read `git log` if you do not know one), `bad` (default HEAD), and when the
benchmark prints its own figure, `metric` (a Lua pattern with one capture, e.g.
`time=(%d+)`). Without `metric` the figure is the command's wall time.

Report the first bad commit, its subject, and the delta; then read that
commit's diff (`git_diff`) and say what in it plausibly costs the time.
]]
  end,

  -- The unit form: invoked as code with the same args, no model turn at all.
  run = function(args, ctx) return bisect(args, ctx) end,

  provides = {
    bisect = {
      description = "Binary-search good..bad for the first commit where `cmd` got worse by "
        .. "more than `threshold` percent. Builds and measures each probe in its own worktree.",
      input_schema = schema,
      run = function(a)
        local okb, r = pcall(bisect, a)
        pb.sweep(pb.repo_of(a))
        if not okb then return "Tool error: [validation_error] " .. tostring(r) end
        local uctx = require("skills").unit_ctx("perf_bisect")
        if uctx then uctx.bisect = r end
        return render(r)
      end,
    },
  },

  -- The answer is checked against its own evidence: the first bad commit was
  -- measured over the threshold and the commit before it under, and no probe
  -- worktree is left checked out.
  verify = function(res, ctx)
    local repo = pb.repo_of(ctx and ctx.args)
    local left = pb.leftover_probes(repo)
    if #left > 0 then return "probe worktrees left checked out: " .. table.concat(left, ", ") end
    -- a spawned child's answer is prose; its bisect tool left the result in ctx
    if type(res) ~= "table" then res = ctx and ctx.bisect end
    if not res then return "no bisect was run: call skill__perf_bisect__bisect" end
    if res.status == "no_regression" then return true end
    local by = {}
    for _, p in ipairs(res.probes or {}) do by[p.sha] = p end
    local b, p = by[res.first_bad], by[res.parent]
    if not (b and b.regressed) then return "the reported first bad commit was not measured as regressed" end
    if not (p and not p.regressed) then return "the commit before the reported one was not measured as good" end
    return true
  end,

  -- Probes are removed as they finish; this sweeps any a raise left behind.
  finally = function(ctx)
    pb.sweep(pb.repo_of(ctx and ctx.args))
  end,
}
