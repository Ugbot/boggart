-- perf_skills.lua -- the perf skills (BCALL-5): perf_bisect, profile_change
-- and worktree_bench, each run as a unit (skills.as_callable) on a scratch
-- repository, so their before/run/verify/finally all execute as code.
--
-- The benchmark is `sh bench.sh`, which prints "METRIC <n>" where n is the
-- number in cost.txt; the skills read it with metric = "METRIC (%d+)". So the
-- history is a known staircase and no assertion depends on timing. Commands
-- go through the bash tool's admission like any skill command; the headless
-- policy lets them through here.
-- Run: boggart --eval tests/perf_skills.lua
local proc = require("proc")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")
bog.userdir = os.tmpname() .. "_boggart_perf_skills"
sys.mkdir_p(bog.userdir)
local skills = require("skills")
local pb = require("perfbench")

local root = bog.userdir .. "/work"
local repo = root .. "/repo"
sys.mkdir_p(repo)
local function sh(cmd, dir)
  local r = proc.run({ cmd = cmd, cwd = dir or repo, timeout_s = 60 })
  if r.code ~= 0 then io.write("setup command failed: ", cmd, "\n", tostring(r.out), "\n") end
  return (r.out or ""):gsub("%s+$", "")
end
local function write(path, text) local f = assert(io.open(path, "w")); f:write(text); f:close() end
local GIT = "git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "

sh("git init -q -b main .")
write(repo .. "/bench.sh", "printf 'METRIC %s\\n' \"$(cat cost.txt)\"\n")
local costs = { 100, 100, 101, 150, 150, 152 }
local shas = {}
for i, c in ipairs(costs) do
  write(repo .. "/cost.txt", tostring(c) .. "\n")
  write(repo .. "/step.txt", tostring(i) .. "\n")
  sh("git add -A && " .. GIT .. "commit -q -m 'step " .. i .. "'")
  shas[i] = sh("git rev-parse HEAD")
end
local base = { dir = repo, cmd = "sh bench.sh", metric = "METRIC (%d+)", runs = 1 }
local function args(extra)
  local t = {}
  for k, v in pairs(base) do t[k] = v end
  for k, v in pairs(extra or {}) do t[k] = v end
  return t
end

-- ===== perf_bisect ===========================================================
do
  local node = skills.as_callable("perf_bisect")
  ok(node ~= nil, "perf_bisect loads as a Callable")
  local r = node:result(args({ good = shas[1] }))
  eq(r.status, "success", "bisect succeeds: " .. tostring(r.error))
  local v = r.value or {}
  eq(v.status, "found", "a regression is found")
  eq(v.first_bad, shas[4], "the first bad commit is the one that raised the cost")
  eq(v.parent, shas[3], "its parent is the last good commit")
  ok(r.verification and r.verification.ok, "the verify contract passed")
  ok(#(v.probes or {}) <= 5, "binary search: at most 5 probes for 5 commits (" .. #(v.probes or {}) .. ")")
  eq(#pb.leftover_probes(repo), 0, "no probe worktree is left checked out")

  local none = node:result(args({ good = shas[4] }))
  eq(none.status, "success", "bisect over a flat range succeeds")
  eq((none.value or {}).status, "no_regression", "and reports no regression")

  local bad = node:result(args({ good = shas[1], cmd = "sh missing.sh" }))
  eq(bad.status, "failed", "a benchmark that will not run fails the invocation")
  eq(#pb.leftover_probes(repo), 0, "and its finally removed the probe")

  local text = bog.tools.registry["skill__perf_bisect__bisect"]
  ok(text ~= nil, "the bisect tool is registered for the model")
  local out = text and text.run(args({ good = shas[1] })) or ""
  ok(out:find("First bad commit: " .. shas[4], 1, true), "the tool renders the answer: " .. out:sub(1, 200))

  -- the verify contract holds the answer to its evidence
  local sk = skills.load("perf_bisect")
  local forged = { status = "found", first_bad = shas[5], parent = shas[4],
    probes = { { sha = shas[5], regressed = true }, { sha = shas[4], regressed = true } } }
  ok(sk.verify(forged, { args = { dir = repo } }) ~= true,
    "verify rejects a first bad commit whose parent was also measured as regressed")
end

-- ===== profile_change ========================================================
do
  local node = skills.as_callable("profile_change")
  write(repo .. "/cost.txt", "153\n")      -- within 5% of HEAD's 152
  local r = node:result(args())
  eq(r.status, "success", "a change within the threshold passes: " .. tostring(r.error))
  ok(r.value and not r.value.regressed, "and is not flagged")
  write(repo .. "/cost.txt", "200\n")
  local r2 = node:result(args())
  eq(r2.status, "failed", "a change over the threshold fails the gate")
  ok(tostring(r2.error):find("REGRESSION", 1, true), "and says REGRESSION: " .. tostring(r2.error))
  ok(r2.verification and r2.verification.ok == false, "the failure is the verify contract's")
  local r3 = node:result(args({ base = shas[1] }))
  ok(r3.value and r3.value.base == shas[1], "a base ref is honoured")
  eq(#pb.leftover_probes(repo), 0, "no baseline worktree is left checked out")
  sh("git checkout -q -- cost.txt")
  ok(skills.load("profile_change").verify("prose", {}) ~= true,
    "a model-run unit that never measured does not pass")
end

-- ===== worktree_bench ========================================================
do
  local fast, slow = root .. "/fast", root .. "/slow"
  sh("git worktree add -q -b fast " .. fast .. " " .. shas[2])
  sh("git worktree add -q -b slow " .. slow .. " " .. shas[6])
  write(slow .. "/cost.txt", "400\n")
  local node = skills.as_callable("worktree_bench")
  local r = node:result(args())
  eq(r.status, "failed", "a slow branch fails the bench")
  ok(tostring(r.error):find("slow is", 1, true), "naming it: " .. tostring(r.error))
  local rows = (r.value or {}).rows or {}
  local slow_row
  for _, row in ipairs(rows) do if row.branch == "slow" then slow_row = row end end
  ok(slow_row and slow_row.regressed, "the failed outcome still holds the table, slow flagged")
  local r2 = node:result(args({ branches = { "fast" } }))
  eq(r2.status, "success", "only the fast branch: passes: " .. tostring(r2.error))
  rows = (r2.value or {}).rows or {}
  eq(#rows, 2, "the reference and the one branch asked for")
  ok(rows[1] and rows[1].reference and rows[1].branch == "main", "main is the reference")
  ok(rows[2] and rows[2].branch == "fast" and rows[2].delta_pct < 0, "fast is faster than main")
  local text = bog.tools.registry["skill__worktree_bench__bench"].run(args())
  ok(text:find("| slow |", 1, true) and text:find("REGRESSION", 1, true), "the tool renders the table")
  local before = node:get("worktree_bench").before({ args = { dir = repo } })
  ok(before and before.set and before.set.worktree_list:find("slow at", 1, true),
    "before lists the worktrees for the model")
  sh("git worktree remove --force " .. fast)
  sh("git worktree remove --force " .. slow)
end

-- every perf skill passes the skill linter and validator
for _, n in ipairs({ "perf_bisect", "profile_change", "worktree_bench" }) do
  local l = skills.lint(n)
  ok(l.ok, n .. " lints clean: " .. table.concat(l.issues or {}, "; "))
  eq(skills.validate(skills.load(n)), nil, n .. " validates")
end

sys.rmtree(bog.userdir)
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
