-- tests/testrun_baseline.lua -- a criterion's test must have failed before the
-- change (BTEST-21, lua/testrun/baseline.lua).
--
--   * a test that already passes at base_sha: inconclusive, "test does not prove the fix";
--   * red (or absent) at base and green now, the rest still green: pass, red_at_base;
--   * a test green at base that is gone now: inconclusive;
--   * a base that does not build proves nothing: inconclusive, and is not cached;
--   * a second run on the same base reuses the result: no base step in testlog.jsonl;
--   * no runner worktree is left, neither by a run nor, once the next one starts, by a
--     runner killed with SIGKILL half way; a live runner's is not touched;
--   * a child with a task key is held to it from the commit its work began at.
-- Run: boggart --eval tests/testrun_baseline.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_baseline: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local proc, testrun, json, uv = require("proc"), require("testrun"), require("json"), require("uv")
local BASE_DIR = os.getenv("TRB_BASE")
uv.os_unsetenv("BOGGART_RUN_MARKER")          -- set by `boggart test`: an agent under it is not gated

-- The runner that is killed: this file again, told what to run.
if os.getenv("TRB_ROOT") then
  local p = assert(testrun.plan(assert(testrun.load(os.getenv("TRB_ROOT")))))
  testrun.test(p, { base = BASE_DIR, disk_floor = 0, history = false, mode = "gate",
                    base_sha = os.getenv("TRB_SHA"), criteria = { "unit::fix" } })
  os.exit(0)
end

require("judge").set_backend("off")           -- no model is asked here
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trbase_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
local function write(path, s)
  assert(sys.mkdir_p((path:match("^(.*)/"))))
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end
local function sh(dir, cmd)
  local r = proc.run{ argv = { "sh", "-c", cmd }, cwd = dir, timeout_s = 60 }
  assert(r.code == 0, cmd .. ": " .. tostring(r.out))
  return (r.out:gsub("%s+$", ""))
end
local COMMIT = "git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm x"
-- A TAP suite: "keep" passes whenever keep is there, "fix" once `fixed` says yes.
local CHECK = [[
[ -f "$1/slow" ] && sleep 60
if [ -f "$1/dropped" ]; then echo "1..1"; else echo "1..2"; echo "ok 2 - keep"; fi
if grep -q yes "$1/fixed"; then echo "ok 1 - fix"; else echo "not ok 1 - fix"; exit 1; fi
]]
local MANIFEST = [[
project "p" {}
build "lib" { cmd = { "sh", "${root}/build.sh" } }
suite "unit" { adapter = "tap", needs = { "lib" }, cmd = { "sh", "${root}/check.sh", "${root}" } }
suite "other" { adapter = "exit", cmd = { "true" } }
]]
-- project(name, files) -> root, sha of its first commit
local function project(name, files)
  local root = base .. "/" .. name
  write(root .. "/boggart.tests.lua", MANIFEST)
  write(root .. "/check.sh", CHECK)
  write(root .. "/build.sh", "exit 0\n")
  write(root .. "/fixed", "no\n")
  for path, s in pairs(files or {}) do write(root .. "/" .. path, s) end
  sh(root, "git init -q && " .. COMMIT)
  return root, sh(root, "git rev-parse HEAD")
end
local runs = base .. "/runs"
local function gate(root, sha, refs)
  local p = assert(testrun.plan(assert(testrun.load(root))))
  local v, info = testrun.test(p, { base = runs, disk_floor = 0, history = false, mode = "gate", base_sha = sha,
                                    criteria = refs or { "unit::fix" } })
  local okv, why = testrun.validate(v)
  ok(okv, "the verdict validates: " .. tostring(why))
  local log = {}
  if info.paths then
    for line in io.lines(info.paths.jsonl) do log[#log + 1] = json.decode(line) end
  end
  return v, log
end
local function said(v, what)
  for _, r in ipairs(v.reasons) do if r:find(what, 1, true) then return true end end
  return false
end
local function worktrees(root) return select(2, sh(root, "git worktree list --porcelain"):gsub("worktree ", "")) end
local function base_steps(log)
  local n = 0
  for _, e in ipairs(log) do if e.event == "step" and e.tree == "base" then n = n + 1 end end
  return n
end

-- ---- 1. already green at base ---------------------------------------------------------
do
  local root, sha = project("green", { fixed = "yes\n" })
  local v = gate(root, sha)
  ok(v.status == "inconclusive" and v.exit_code == 2 and said(v, "test does not prove the fix"),
    "green at base is inconclusive: " .. v.status .. " " .. json.encode(v.reasons))
  ok(v.f2p[1] and v.f2p[1].red_at_base == false, "f2p says it was not red")
  ok(worktrees(root) == 1, "no worktree is left")
end

-- ---- 2. a real fix, and the cache ---------------------------------------------------------
do
  local root, sha = project("fix")
  write(root .. "/fixed", "yes\n")
  local v, log = gate(root, sha)
  ok(v.status == "pass", "a fix passes: " .. v.status .. " " .. json.encode(v.reasons))
  ok(v.base_sha == sha and type(v.f2p) == "table" and #v.f2p == 1 and v.f2p[1].red_at_base == true
    and v.f2p[1].base == "fail" and v.f2p[1].head == "pass", "f2p.red_at_base: " .. json.encode(v.f2p))
  ok(type(v.p2p) == "table" and #v.p2p == 1 and v.p2p[1].id:find("keep", 1, true) ~= nil and v.p2p[1].head == "pass",
    "p2p holds the test that stayed green: " .. json.encode(v.p2p))
  ok(base_steps(log) == 2, "the base build and the touched suite ran, not the other: " .. base_steps(log))
  ok(worktrees(root) == 1 and sh(root, "git status --porcelain") == " M fixed", "nothing is left in the repository")
  v, log = gate(root, sha)
  ok(v.status == "pass" and v.baseline.cached == true and base_steps(log) == 0 and v.f2p[1].red_at_base == true,
    "the second run reuses the baseline")
  write(root .. "/boggart.tests.lua", (MANIFEST:gsub('build "lib" {', 'build "lib" { env = { A = "1" },')))
  v = gate(root, sha)
  ok(v.baseline.cached == false, "another command is another baseline")
  write(root .. "/boggart.tests.lua", MANIFEST)

  write(root .. "/dropped", "")
  v = gate(root, sha)
  ok(v.status == "inconclusive" and said(v, "keep passed at"), "a test green at base and gone now: " .. json.encode(v.reasons))
  v = gate(root, sha, { "unit::nothing" })
  ok(v.status == "inconclusive" and said(v, "no collected test matches"), "a criterion that names no test")
  v = gate(root, "--upload-pack=x")
  ok(v.status == "inconclusive" and said(v, "is not a commit"), "an option is not a commit")
  v = gate(root, "0123456789")
  ok(v.status == "inconclusive" and said(v, "no commit"), "a commit that is not there")
end

-- ---- 3. a new suite, and a base that does not build -------------------------------------------
do
  local root = base .. "/new"
  write(root .. "/boggart.tests.lua", 'suite "old" { adapter = "exit", cmd = { "true" } }\n')
  sh(root, "git init -q && " .. COMMIT)
  local sha = sh(root, "git rev-parse HEAD")
  write(root .. "/boggart.tests.lua", MANIFEST)
  write(root .. "/check.sh", CHECK)
  write(root .. "/build.sh", "exit 0\n")
  write(root .. "/fixed", "yes\n")
  local v = gate(root, sha)
  ok(v.status == "pass" and v.f2p[1].base == "absent" and v.f2p[1].red_at_base == true,
    "a test absent at base counts as red: " .. json.encode(v.reasons))

  root, sha = project("nobuild", { ["build.sh"] = "exit 1\n" })
  write(root .. "/build.sh", "exit 0\n")
  write(root .. "/fixed", "yes\n")
  for i = 1, 2 do
    v = gate(root, sha)
    ok(v.status == "inconclusive" and said(v, "build 'lib' at") and v.baseline.cached == false and v.f2p == json.null,
      "a base that does not build proves nothing, run " .. i .. ": " .. json.encode(v.reasons))
  end
end

-- ---- 4. killed half way ------------------------------------------------------------------------
do
  local root, sha = project("killed", { slow = "" })
  sh(root, "mv slow ../slow.moved")
  write(root .. "/fixed", "yes\n")
  local env = uv.os_environ()
  env.TRB_ROOT, env.TRB_SHA, env.TRB_BASE = root, sha, runs
  local h = proc.start{ argv = { uv.exepath(), "--eval", "tests/testrun_baseline.lua" }, env = env, timeout_s = 300 }
  local deadline = uv.hrtime() + 200e9
  local dir
  repeat
    uv.sleep(50)
    uv.run("nowait")
    dir = sh(root, "git worktree list --porcelain"):match("worktree ([^\n]*/base)\n")
  until (dir and sys.stat(dir .. "/check.sh")) or uv.hrtime() > deadline
  ok(dir ~= nil, "the killed runner had made its worktree")
  local n = require("testrun.baseline").prune(root, runs)
  ok(n == 0 and worktrees(root) == 2, "a runner that is alive keeps its worktree")
  uv.kill(h.pid, sys.caps().SIGKILL)
  h:wait()
  ok(worktrees(root) == 2, "SIGKILL leaves it")
  local p = assert(testrun.plan(assert(testrun.load(root))))
  testrun.test(p, { base = runs, disk_floor = 0, history = false })
  ok(worktrees(root) == 1 and sys.stat(dir) == nil, "the next run removes it")
end

-- ---- 5. a child with a task ----------------------------------------------------------------------
do
  local tc = require("tracker_core")
  local key = "TB" .. tostring(os.time() % 100000)
  tc.call{ noun = "project", action = "create", key = key, name = "p", backend = "native" }
  tc.call{ noun = "task", action = "create", project = key, title = "t", backend = "native" }
  local task = key .. "-1"
  tc.call{ noun = "criteria", action = "add", key = task, text = "c", test_ref = "unit::fix", backend = "native" }
  local function child(root)
    local rec = { id = 980000 + math.random(1, 9999), spec_name = "coder", max_attempts = 1, workdir = root, task_key = task,
      testrun_opts = { evidence = false, base = runs, history = false, disk_floor = 0 },
      session = { model = "mock", messages = {}, max_tokens = 100 } }
    rec.run_id, rec.session.id = rec.id, rec.id
    rec.opts = { run_id = rec.id, system = function() return "" end, tools = function() return {} end,
      stream = function(_, sink)
        write(root .. "/fixed", "yes\n")
        sink("done")
        return { role = "assistant", content = { { type = "text", text = "done" } },
                 usage = { output_tokens = 1, input_tokens = 1 } }, "end_turn"
      end }
    local okr, _, why = bog.thread._run(rec, "work")
    return okr, tostring(why)
  end
  local okr, why = child((project("child_green", { fixed = "yes\n" })))
  ok(okr == false and why:find("test does not prove the fix", 1, true) ~= nil, "a child whose test was green at its start: " .. why)
  okr, why = child((project("child_fix")))
  ok(okr == true, "a child that turned it green: " .. why)
  -- proven before the child began: nothing left to show for it
  local id = math.tointeger(bog.db:query("SELECT max(id) AS id FROM trk_criteria")[1].id)
  assert(tc.record_result(id, "pass", "runner", ""))
  okr, why = child((project("child_done", { fixed = "yes\n" })))
  ok(okr == true, "a criterion an earlier child proved is not asked for again: " .. why)
end

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_baseline: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
