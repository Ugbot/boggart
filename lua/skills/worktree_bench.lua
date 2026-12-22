-- skill: worktree_bench -- build and benchmark every git worktree of a repo
-- and compare each against the main one. Ported from the ai-grind
-- worktree-bench procedure. The table is computed in code: which worktree is
-- the reference, each one's median, and which are over the threshold. The
-- model reads the table; it does not have to drive the loop.
local pb = require("perfbench")

-- The worktrees git lists for `repo`, in order: { path, head, branch }.
local function worktrees(repo)
  local okl, out = pb.git(repo, "worktree list --porcelain")
  if not okl then return nil, out end
  local list, cur = {}, nil
  for line in (out .. "\n"):gmatch("([^\n]*)\n") do
    local path = line:match("^worktree (.+)$")
    if path then cur = { path = path }; list[#list + 1] = cur
    elseif cur and line:match("^HEAD ") then cur.head = line:match("^HEAD (%x+)")
    elseif cur and line:match("^branch ") then cur.branch = line:match("^branch refs/heads/(.+)$") or line:match("^branch (.+)$")
    elseif cur and line == "detached" then cur.branch = nil
    elseif cur and line == "bare" then cur.bare = true end
  end
  local out_list = {}
  for _, w in ipairs(list) do
    -- a probe from the other perf skills is not a branch under review
    if not w.bare and not w.path:find("/boggart%-perf%-probes/") then out_list[#out_list + 1] = w end
  end
  return out_list
end

local function bench(args)
  args = type(args) == "table" and args or {}
  local repo = pb.repo_of(args)
  local o = pb.opts(args, 5)
  if type(o.cmd) ~= "string" or o.cmd == "" then error("worktree_bench needs `cmd`, the benchmark to run", 0) end
  local list, why = worktrees(repo)
  if not list then error("cannot list worktrees: " .. tostring(why), 0) end
  local want
  if type(args.branches) == "table" and #args.branches > 0 then
    want = {}
    for _, b in ipairs(args.branches) do want[b] = true end
  end
  -- the reference: the worktree on the named base branch (default main, then
  -- master), else the main worktree, which git always lists first
  local base_branch = type(args.base) == "string" and args.base ~= "" and args.base or nil
  local ref
  for _, w in ipairs(list) do
    if (base_branch and w.branch == base_branch)
       or (not base_branch and (w.branch == "main" or w.branch == "master")) then ref = w; break end
  end
  ref = ref or list[1]
  local rows = {}
  for _, w in ipairs(list) do
    if w == ref or not want or (w.branch and want[w.branch]) then
      local m, mwhy = pb.measure(w.path, o)
      rows[#rows + 1] = { path = w.path, branch = w.branch or "(detached)", head = w.head,
        reference = w == ref, value = m and m.value or nil, samples = m and m.samples or nil,
        error = (not m) and mwhy or nil }
    end
  end
  local refrow
  for _, r in ipairs(rows) do if r.reference then refrow = r end end
  for _, r in ipairs(rows) do
    if not r.reference and r.value and refrow and refrow.value then
      r.delta_pct = pb.delta_pct(refrow.value, r.value, o.higher_is_better)
      r.regressed = r.delta_pct > o.threshold
    end
  end
  return { repo = repo, threshold = o.threshold, unit = o.metric and "metric" or "ms", rows = rows }
end

local function render(r)
  local lines = { string.format("| Branch | %s (median) | vs reference |", r.unit), "|---|---|---|" }
  for _, row in ipairs(r.rows) do
    local cell = row.error and ("FAIL: " .. row.error:gsub("\n", " "):sub(1, 120))
      or string.format("%.3f", row.value)
    local vs = row.reference and "reference"
      or row.delta_pct and string.format("%+.1f%%%s", row.delta_pct, row.regressed and " REGRESSION" or "")
      or "-"
    lines[#lines + 1] = string.format("| %s | %s | %s |", row.branch, cell, vs)
  end
  lines[#lines + 1] = string.format("Threshold %g%%.", r.threshold)
  return table.concat(lines, "\n")
end

-- What fails the bench: a worktree that would not build or run, or one over
-- the threshold. -> nil when clean, else the reason
local function problems(r)
  local bad = {}
  for _, row in ipairs(r.rows or {}) do
    if row.error then bad[#bad + 1] = row.branch .. " did not run: " .. row.error:sub(1, 200)
    elseif row.regressed then
      bad[#bad + 1] = string.format("%s is %+.1f%% against the reference", row.branch, row.delta_pct)
    end
  end
  if #bad == 0 then return nil end
  return table.concat(bad, "; ")
end

return {
  description = "Build and benchmark every git worktree of a repository and compare each "
    .. "branch against main, as a table. Use when reviewing several branches before merging, "
    .. "or to check a branch has not slowed down against main.",
  invocation = "model",
  fallback = { "core" },
  tools = { "bash", "read", "worktree" },
  keywords = { "perf", "performance", "benchmark", "worktree", "branch", "compare", "regression" },

  -- Pure read: the worktrees there are, so the model starts with the list.
  before = function(ctx)
    local list = worktrees(pb.repo_of(ctx and ctx.args))
    if not list then return {} end
    local names = {}
    for _, w in ipairs(list) do names[#names + 1] = (w.branch or "(detached)") .. " at " .. w.path end
    return { set = { worktree_list = table.concat(names, "\n") } }
  end,

  instructions = function(ctx)
    local listed = ctx and ctx.worktree_list
    return [[
# Worktree bench

]] .. (listed and ("Worktrees now:\n" .. listed .. "\n\n") or "") .. [[Call `skill__worktree_bench__bench` with `cmd` (the benchmark) and, when
the branches need building first, `build`. It measures every worktree in
place (or only `branches`), takes the median of `runs`, and compares each one
against the worktree on `base` (default main). Pass `metric` (a Lua pattern
with one capture) when the benchmark prints its own figure.

Report the table as given. A row that failed to build or run, or one over the
threshold, fails this skill: name it and say what the user should look at.
]]
  end,

  run = function(args) return bench(args) end,

  provides = {
    bench = {
      description = "Benchmark every worktree (or the named branches) and compare each against "
        .. "the reference worktree (base, default main).",
      input_schema = {
        type = "object",
        properties = {
          cmd = { type = "string", description = "the benchmark command, run in each worktree" },
          build = { type = "string", description = "build command run in each worktree first" },
          branches = { type = "array", items = { type = "string" }, description = "only these branches (default: all)" },
          base = { type = "string", description = "the reference branch (default main, then master)" },
          threshold = { type = "number", description = "percent worse that counts as a regression (default 5)" },
          runs = { type = "integer", description = "runs per worktree; the median counts (default 3)" },
          metric = { type = "string", description = "Lua pattern capturing the number the benchmark prints" },
          higher_is_better = { type = "boolean", description = "the metric is a throughput" },
          dir = { type = "string", description = "any worktree of the repository (default: the working directory)" },
        },
        required = { "cmd" },
      },
      run = function(a)
        local okb, r = pcall(bench, a)
        if not okb then return "Tool error: [validation_error] " .. tostring(r) end
        local uctx = require("skills").unit_ctx("worktree_bench")
        if uctx then uctx.bench = r end
        return render(r)
      end,
    },
  },

  -- Every worktree measured, and none over the threshold.
  verify = function(res, ctx)
    local r = type(res) == "table" and res or (ctx and ctx.bench)
    if not r then return "no bench was run: call skill__worktree_bench__bench" end
    return problems(r) or true
  end,
}
