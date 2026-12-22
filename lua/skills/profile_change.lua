-- skill: profile_change -- did this change make the benchmark worse? Ported
-- from the ai-grind profile-change procedure. The baseline is the base commit
-- checked out in its own worktree; the change is the working tree as it
-- stands. Both are built and measured the same way, and "regressed" is a
-- comparison in code, so the gate cannot be argued past.
local pb = require("perfbench")

local function compare(args)
  args = type(args) == "table" and args or {}
  local repo = pb.repo_of(args)
  local o = pb.opts(args, 5)
  if type(o.cmd) ~= "string" or o.cmd == "" then error("profile_change needs `cmd`, the benchmark to run", 0) end
  local base_ref = type(args.base) == "string" and args.base ~= "" and args.base or "HEAD"
  local okb, base = pb.git(repo, "rev-parse --verify " .. pb.shq(base_ref .. "^{commit}"))
  if not okb then error("not a commit: " .. base_ref, 0) end
  local before, bwhy = pb.measure_at(repo, base, o)
  if not before then error("baseline " .. base:sub(1, 12) .. ": " .. tostring(bwhy), 0) end
  local after, awhy = pb.measure(repo, o)
  if not after then error("working tree: " .. tostring(awhy), 0) end
  local d = pb.delta_pct(before.value, after.value, o.higher_is_better)
  return { repo = repo, base = base, base_ref = base_ref, threshold = o.threshold,
    unit = o.metric and "metric" or "ms", before = before, after = after,
    delta_pct = d, regressed = d > o.threshold }
end

local function render(r)
  return string.format("%s against %s (%s): before %.3f, after %.3f, %+.1f%% (threshold %g%%)%s",
    r.regressed and "REGRESSION" or "No regression", r.base:sub(1, 12), r.unit,
    r.before.value, r.after.value, r.delta_pct, r.threshold,
    r.regressed and ". Find the cause before you call this change done." or ".")
end

return {
  description = "Measure a code change against its base commit with a benchmark and flag a "
    .. "regression over a threshold (default 5%). Use after a change and before calling it "
    .. "done or opening a PR, when speed matters.",
  invocation = "model",
  fallback = { "core" },
  tools = { "bash", "read", "git_diff" },
  keywords = { "perf", "performance", "profile", "benchmark", "regression", "change", "speed" },

  -- Pure reads: what changed against the base and which build exists.
  before = function(ctx)
    local repo = pb.repo_of(ctx and ctx.args)
    local okd, stat = pb.git(repo, "diff --stat HEAD")
    return { set = { change_stat = okd and stat or nil,
      build_cmd = require("verify_cmd").detect_build(repo) } }
  end,

  instructions = function(ctx)
    local stat = ctx and ctx.change_stat
    local build = ctx and ctx.build_cmd
    return [[
# Profile a change

]] .. ((stat and stat ~= "") and ("Uncommitted change against HEAD:\n" .. stat .. "\n\n")
      or "") .. [[Call `skill__profile_change__compare` with `cmd` (the benchmark) and `base`
(default HEAD; use the branch point, e.g. `main`, for a committed branch). It
builds and measures the base in its own worktree and the working tree in
place]] .. (build and (" (pass `build`, e.g. `" .. build .. "`)") or "") .. [[, then
compares the medians. When the benchmark prints its own figure, pass `metric`
(a Lua pattern with one capture); otherwise wall time is compared.

A regression over the threshold fails this skill. Find what in the diff costs
the time and fix it, or say plainly that the change is slower and why that is
accepted.
]]
  end,

  run = function(args) return compare(args) end,

  provides = {
    compare = {
      description = "Benchmark the working tree against a base commit (default HEAD) and say "
        .. "whether it is more than `threshold` percent worse.",
      input_schema = {
        type = "object",
        properties = {
          cmd = { type = "string", description = "the benchmark command" },
          base = { type = "string", description = "the commit to compare against (default HEAD)" },
          build = { type = "string", description = "build command run in each checkout first" },
          threshold = { type = "number", description = "percent worse that counts as a regression (default 5)" },
          runs = { type = "integer", description = "runs per side; the median counts (default 3)" },
          metric = { type = "string", description = "Lua pattern capturing the number the benchmark prints" },
          higher_is_better = { type = "boolean", description = "the metric is a throughput" },
          dir = { type = "string", description = "the repository (default: the working directory)" },
        },
        required = { "cmd" },
      },
      run = function(a)
        local okc, r = pcall(compare, a)
        pb.sweep(pb.repo_of(a))
        if not okc then return "Tool error: [validation_error] " .. tostring(r) end
        -- a child spawned to run this skill is gated on this result too
        local uctx = require("skills").unit_ctx("profile_change")
        if uctx then uctx.profile = r end
        return render(r)
      end,
    },
  },

  -- The gate: a measured regression fails the invocation, with the numbers.
  -- A unit run by a model (a spawned child) reads the result its compare
  -- tool left in ctx; a child that never measured is not let through.
  verify = function(res, ctx)
    local r = type(res) == "table" and res or (ctx and ctx.profile)
    if not r then return "no measurement was taken: run skill__profile_change__compare" end
    if r.regressed then return render(r) end
    return true
  end,

  finally = function(ctx) pb.sweep(pb.repo_of(ctx and ctx.args)) end,
}
