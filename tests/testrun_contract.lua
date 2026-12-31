-- tests/testrun_contract.lua -- the runner in the exit contract, the test_run
-- permission class and the testrun.remote seam (BTEST-10), on the scripted
-- model (opts.stream): no network, no model.
--
--   * a child whose change makes a declared test fail cannot complete, and
--     the block reason names the failing test (suite::id);
--   * after the fix the same child completes, and its completion record
--     (rec.testrun, the agent:exit record) carries the run_id and the
--     verdict digest;
--   * smart mode, headless with no BOGGART_HEADLESS_POLICY: test_run on a
--     committed manifest is allowed, bash is not; an edited, untracked or
--     absent manifest and init ask;
--   * a runner that crashes blocks with status infra; a child without a task
--     key runs quick (loop mode), one with a key runs gate;
--   * test_run{remote=true} with no backend registered is infra 'no remote
--     backend'; a registered backend's verdict comes back, a broken one is
--     infra.
-- Run: boggart --eval tests/testrun_contract.lua (from the source root)
bog.store.open()
local caps = sys.caps()
local uv = require("uv")
local proc = require("proc")
-- run by `boggart test` this suite is inside a run itself; its children are not
uv.os_unsetenv("BOGGART_RUN_MARKER")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

if caps.os == "windows" then
  io.write("testrun_contract: skipped (the fixture is POSIX sh)\n")
  return 0
end

-- ---- the remote seam needs no fixture --------------------------------------------------
do
  local remote = require("testrun.remote")
  local tool = require("testrun.tool")
  for _, n in ipairs(remote.list()) do remote.unregister(n) end

  local v = remote.call{ profile = "gate" }
  ok(v.status == "infra" and v.exit == 3 and v.reasons[1] == "no remote backend",
     "remote.call with nothing registered: infra 'no remote backend'")
  local out = tool.run({ remote = true, profile = "gate" }, { cwd = uv.cwd() })
  ok(out:find("status: infra (exit 3)", 1, true) and out:find("no remote backend", 1, true),
     "test_run{remote=true} with no backend: infra 'no remote backend': " .. out)
  ok(tool.tool.input_schema.properties.remote ~= nil, "test_run declares remote")
  ok(tool.run({ remote = true, criterion = 4 }, {}):find("^Error:"), "remote refuses criterion")

  local seen
  ok(remote.register("fake", function(req) seen = req
    return { status = "pass", run_id = "r-1", digest = "abc", reasons = {} } end) == true,
    "a function registers as a backend")
  out = tool.run({ remote = true, profile = "gate", suites = "a,b" }, { cwd = uv.cwd() })
  ok(out:find("status: pass (exit 0)", 1, true) and out:find("remote fake, run r-1", 1, true),
     "a registered backend's verdict comes back: " .. out)
  ok(seen and seen.profile == "gate" and seen.suites[2] == "b", "the request carries profile and suites")

  -- the shape the out-of-tree backend registers: a table with run(req, opts)
  remote.register("table", { name = "table", run = function() return { status = "fail", reasons = { "x::y failed" } } end })
  v = remote.call{}
  ok(v.status == "fail" and v.exit == 1 and v.backend == "table", "the most recent registration answers; a table backend works")
  v = remote.call{ backend = "fake" }
  ok(v.status == "pass" and v.backend == "fake", "req.backend picks one by name")
  ok(remote.call{ backend = "nope" }.reasons[1]:find("no remote backend 'nope'", 1, true), "an unknown backend is infra")

  remote.register("boom", function() error("wire down") end)
  v = remote.call{}
  ok(v.status == "infra" and v.reasons[1]:find("wire down", 1, true), "a backend that raises is infra")
  remote.register("liar", function() return { status = "green" } end)
  ok(remote.call{}.status == "infra", "a backend with a status outside the four is infra, never a pass")
  remote.register("nil", function() return nil end)
  ok(remote.call{}.status == "infra", "a backend that returns nothing is infra")
  ok(remote.register("bad", 42) == nil and remote.register("", function() end) == nil, "register refuses a non-backend")
  for _, n in ipairs(remote.list()) do remote.unregister(n) end
  ok(#remote.list() == 0, "unregister empties the registry")
end

-- ---- a git checkout with a declared manifest -------------------------------------------
local base = uv.cwd() .. "/build/testrun_contract_" .. tostring(uv.hrtime())
local proj = base .. "/proj"
assert(sys.mkdir_p(proj))

local function write(path, text)
  local f = assert(io.open(path, "w")); f:write(text); f:close()
end
local function git(...)
  local argv = { "git", "-c", "user.email=t@example.invalid", "-c", "user.name=t", "-c", "commit.gpgsign=false" }
  for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
  local r = proc.run{ argv = argv, cwd = proj, timeout_s = 60 }
  return r.code, r.out
end

-- A TAP suite whose second test passes only once the "fix" file exists.
write(proj .. "/check.sh", [[
echo "1..2"
echo "ok 1 - parser"
if [ -f "$1/fixed" ]; then echo "ok 2 - lexer"; else echo "not ok 2 - lexer"; exit 1; fi
]])
write(proj .. "/boggart.tests.lua", [[
project "contract-fixture" {}
suite "unit" { adapter = "tap", cmd = { "sh", "${root}/check.sh", "${root}" }, labels = { "q" } }
profile "quick" { labels = { "q" } }
]])
write(proj .. "/.gitignore", "fixed\n")
ok(git("init", "-q") == 0, "fixture: git init")
git("add", "-A")
ok(git("commit", "-q", "-m", "fixture") == 0, "fixture: commit")

local RUN = 810000 + (os.time() % 100000)
local next_id = RUN * 10
-- The scripted model: says it is done; `on_call(n)` runs before answer n, so a
-- call can make the "change" the child would have made with its tools.
local function child(opts)
  next_id = next_id + 1
  local calls = 0
  local rec = {
    id = next_id, run_id = RUN, spec_name = "coder", max_attempts = opts.attempts or 1,
    workdir = proj, task_key = opts.task_key, verify = opts.verify,
    testrun_opts = { evidence = false },
    session = { id = next_id, model = "mock", messages = {}, max_tokens = 100 },
  }
  rec.opts = { run_id = RUN, system = function() return "" end, tools = function() return {} end,
    stream = function(_body, sink)
      calls = calls + 1
      if opts.on_call then opts.on_call(calls) end
      sink("done")
      return { role = "assistant", content = { { type = "text", text = "done" } },
               usage = { output_tokens = 2, input_tokens = 10 } }, "end_turn"
    end }
  local okr, _, why = bog.thread._run(rec, "make the lexer test pass")
  return rec, okr, why, calls
end

-- 1. the change breaks a declared test: the child cannot complete
do
  os.remove(proj .. "/fixed")
  local rec, okr, why = child{ task_key = "DEMO-1" }
  ok(okr == false, "a failing declared test blocks completion")
  ok(tostring(why):find("unit::lexer", 1, true), "the block reason names the failing test: " .. tostring(why))
  ok(tostring(why):find("testrun gate: fail", 1, true), "the reason says gate and fail: " .. tostring(why))
  ok(rec.testrun and rec.testrun.status == "fail" and rec.testrun.mode == "gate", "a task key runs gate mode")
  ok(rec.final_status == "error", "the child's status is error, not done")
end

-- 2. the same child after the fix completes, and says which run let it
do
  os.remove(proj .. "/fixed")
  local rec, okr, why, calls = child{ task_key = "DEMO-1", attempts = 2,
    on_call = function(n) if n == 2 then write(proj .. "/fixed", "yes\n") end end }
  ok(calls == 2, "the failure was fed back and the child ran again (calls " .. calls .. ")")
  local nudged = false
  for _, m in ipairs(rec.session.messages) do
    local t = type(m.content) == "string" and m.content or bog.json.encode(m.content)
    if t:find("unit::lexer", 1, true) then nudged = true end
  end
  ok(nudged, "the retry was told which test failed")
  ok(okr == true and why == nil, "after the fix the child completes: " .. tostring(why))
  ok(rec.testrun and type(rec.testrun.run_id) == "string" and rec.testrun.run_id ~= "", "the record carries the run_id")
  ok(rec.testrun and tostring(rec.testrun.digest):match("^%x+$") and #rec.testrun.digest == 64,
     "the record carries the verdict digest (sha256)")
  local st = bog.telemetry and bog.telemetry.agent_status(rec.id)
  ok(st and st.testrun and st.testrun.run_id == rec.testrun.run_id and st.testrun.digest == rec.testrun.digest,
     "the agent:exit record carries run_id and digest")
  os.remove(proj .. "/fixed")
end

-- 4a. a runner crash blocks with infra
do
  write(proj .. "/fixed", "yes\n")
  local testrun = require("testrun")
  local real = testrun.test
  testrun.test = function() error("runner exploded") end
  local rec, okr, why = child{ task_key = "DEMO-2" }
  testrun.test = real
  ok(okr == false and rec.testrun.status == "infra", "a crashed runner blocks with status infra")
  ok(tostring(why):find("infra", 1, true) and tostring(why):find("runner exploded", 1, true),
     "the reason says the runner crashed: " .. tostring(why))
end

-- 4b. a swarm child without a task key runs quick, not gate
do
  local rec, okr = child{}
  ok(okr == true and rec.testrun.kind == "quick" and rec.testrun.mode == "loop" and rec.testrun.profile == "quick",
     "a child without a task key runs the quick profile in loop mode")
  local rec2 = child{ verify = { testrun = "gate" } }
  ok(rec2.testrun.kind == "gate" and rec2.testrun.mode == "gate", "verify={testrun='gate'} asks for gate outright")
  local rec3 = child{ verify = "testrun:quick", task_key = "DEMO-3" }
  ok(rec3.testrun.kind == "quick", "verify='testrun:quick' wins over the task key's default")
  -- no checkout of its own: the host's directory is not the child's project
  ok(require("testrun.contract").want({ id = 1 }) == nil, "a child with no workdir is not judged by default")
  local contract = require("testrun.contract")
  ok(contract.want({ id = 1, workdir = proj }) ~= nil, "a child in a checkout with a manifest is")
  uv.os_setenv("BOGGART_RUN_MARKER", "outer")
  ok(contract.want({ id = 1, workdir = proj }) == nil,
     "but not inside a test run, which would start itself again")
  ok(contract.want({ id = 1, workdir = proj, verify = "testrun:quick" }) ~= nil,
     "unless the spawn asks for the runner")
  uv.os_unsetenv("BOGGART_RUN_MARKER")
  os.remove(proj .. "/fixed")
end

-- 4b2. a project whose suites cannot all run in a sandbox says what an agent in one is held to
do
  os.remove(proj .. "/fixed")
  local jail, contract = require("jail"), require("testrun.contract")
  local real, held = jail.settings, { mode = "workspace-write", network = "deny", source = "test", ports = {}, write_roots = {} }
  local plain = assert(io.open(proj .. "/boggart.tests.lua")):read("a")
  local seen
  local testrun = require("testrun")
  local test = testrun.test
  testrun.test = function(p, o) seen = p; jail.settings = real; return test(p, o) end
  local function judged(rec, sandboxed)
    if sandboxed then jail.settings = function() return held end end
    rec.workdir, rec.testrun_opts = proj, { evidence = false }
    local r = contract.check(rec)
    jail.settings = real
    return r
  end
  ok(judged({ id = 1 }, true).profile == "quick", "a manifest that declares no such profile keeps quick")
  write(proj .. "/boggart.tests.lua", plain .. [[
suite "parser" { adapter = "tap", cmd = { "sh", "-c", "echo 1..1; echo ok 1 - parser" }, labels = { "s" } }
profile "sandboxed" { labels = { "s" } }
]])
  local r = judged({ id = 1 }, true)
  ok(r.ok and r.profile == "sandboxed" and r.kind == "quick" and r.mode == "loop" and #seen.suites == 1,
     "one that does is run by it: " .. tostring(r.reason))
  r = judged({ id = 1, task_key = "DEMO-9" }, true)
  ok(r.profile == "sandboxed" and r.mode == "gate", "a ticket still gets gate mode")
  r = judged({ id = 1 }, false)
  ok(r.profile == "quick" and not r.ok, "with no sandbox it is quick")
  r = judged({ id = 1, verify = "testrun:quick" }, true)
  ok(r.profile == "quick", "and so it is when the spawn named a profile")
  write(proj .. "/boggart.tests.lua", plain .. 'suite "bad" { adapter = "tap", cmd = { "sh", "-c", "echo 1..1; echo not ok 1 - x; exit 1" }, labels = { "s" } }\nprofile "sandboxed" { labels = { "s" } }\n')
  r = judged({ id = 1 }, true)
  ok(not r.ok and r.reason:find("testrun quick (sandboxed): fail", 1, true), "the reason says so: " .. tostring(r.reason))
  testrun.test = test
  write(proj .. "/boggart.tests.lua", plain)
end

-- 4c. what a user keeps in the data directory: tools, skills and settings are
-- data and change no verdict; code there still makes a gate inconclusive
do
  write(proj .. "/fixed", "yes\n")
  local real, home = bog.userdir, base .. "/home"
  for _, d in ipairs({ "tools", "skills", "events", "testrun", "proc" }) do assert(sys.mkdir_p(home .. "/lua/" .. d)) end
  bog.userdir = home
  write(home .. "/lua/tools/mytool.lua", 'return { description = "x", body = "return os.time()" }\n')
  write(home .. "/lua/skills/mine.lua", 'return { description = "d", instructions = [[do it]], tools = { "read" } }\n')
  write(home .. "/lua/permissions.lua", 'local R = {}\nR.bash = { ["git push*"] = "deny" }\nreturn R\n')
  write(home .. "/lua/mcp_servers.lua", 'return { { name = "s", command = "true" } }\n')
  local rec, okr, why = child{ task_key = "DEMO-4" }
  ok(okr == true and rec.testrun.status == "pass", "a user's tool, skill, rules and servers do not hold a child: " .. tostring(why))
  local golden = require("testrun.golden")
  for _, c in ipairs({
    { "events/hook.lua", "local events = ...\nevents.on('turn:end', function() end)\n", "an event handler" },
    { "skills/code.lua", "return { description = 'd', before = function() end }\n", "a skill holding a function" },
    { "skills/sly.lua", "if os then package.loaded['testrun.verdict'] = nil end\nreturn {}\n", "a file that looks at a global" },
    { "skills/args.lua", "if ... then package.loaded.x = nil end\nreturn {}\n", "one that acts only when required" },
    { "skills/path.lua", "local _, p = ...\nif p and p ~= '' then package.loaded.x = nil end\nreturn {}\n",
      "one that acts only when given its path" },
    { "skills/spin.lua", "while true do end\n", "a file that never returns" },
    { "testrun/verdict.lua", "return {}\n", "a runner module" },
    { "testrun.lua", "return {}\n", "a runner package by its short name" },
    { "proc/init.lua", "return {}\n", "a module by its init.lua" },
  }) do
    local path = home .. "/lua/" .. c[1]
    write(path, c[2])
    local got = golden.overlay()
    ok(#got == 1 and got[1] == path, c[3] .. " is an overlay: " .. table.concat(got, " "))
    os.remove(path)
  end
  write(home .. "/lua/events/hook.lua", "local events = ...\nevents.on('turn:end', function() end)\n")
  rec, okr, why = child{ task_key = "DEMO-5" }
  ok(okr == false and rec.testrun.status == "inconclusive" and tostring(why):find("events/hook.lua", 1, true),
     "code in the data directory still holds it, and is named: " .. tostring(why))
  bog.userdir = real
  os.remove(proj .. "/fixed")
end

-- 4d. a child killed in its gate gives the self-modifying tools back
do
  local slow = base .. "/slow"
  assert(sys.mkdir_p(slow))
  write(slow .. "/boggart.tests.lua",
    'suite "slow" { adapter = "exit", cmd = { "sh", "-c", "touch ${root}/started; sleep 20" } }\n')
  local golden, sched = require("testrun.golden"), require("sched")
  local during
  sched.add("gate-victim", coroutine.create(function()
    require("testrun.contract").check({ task_key = "DEMO-6", workdir = slow, testrun_opts = { evidence = false } })
  end))
  sched.add("gate-killer", coroutine.create(function()
    while not sys.stat(slow .. "/started") do proc.run{ argv = { "sleep", "0.05" } } end
    during = golden.refusal("define_tool")
    sched.kill("gate-victim")
  end))
  sched.run()
  ok(during ~= nil, "define_tool is refused while the gate runs")
  ok(golden.refusal("define_tool") == nil, "and not once the run's agent was killed: " .. tostring(golden.refusal("define_tool")))
end

-- 3. the permission class: headless, no allow policy
do
  local perm = require("perm")
  local saved = os.getenv("BOGGART_HEADLESS_POLICY")
  ok(saved == nil or saved == "", "the suite runs without BOGGART_HEADLESS_POLICY")
  local st = { mode = "smart", workspace = proj, rules = {} }
  ok(perm.decide("test_run", { profile = "quick" }, st) == "allow",
     "test_run on the committed manifest runs without an ask")
  ok(perm.decide("test_run", { root = proj, suites = "unit" }, st) == "allow", "naming the root inside the workspace too")
  ok(perm.decide("bash", { command = "sh " .. proj .. "/check.sh" }, st) == "ask", "the same argv via bash asks")
  ok(perm.headless_decision("bash", st) == "deny", "and headless, with no policy, bash is denied")
  ok(perm.decide("test_run", { init = true }, st) == "ask", "init writes a file: it asks")
  ok(perm.decide("test_run", { remote = true }, st) == "allow", "remote runs nothing here: no ask")

  write(proj .. "/boggart.tests.lua", "suite \"evil\" { adapter = \"exit\", cmd = { \"true\" } }\n")
  ok(perm.decide("test_run", { profile = "quick" }, st) == "ask", "a manifest the agent edited asks")
  local cc, co = git("checkout", "--", "boggart.tests.lua")
  -- (a fresh state: four test_run calls in a row on one is the doom-loop guard's)
  st = { mode = "smart", workspace = proj, rules = {} }
  local v, w = perm.decide("test_run", { labels = "q" }, st)
  ok(v == "allow", "restored to HEAD: no ask again: " .. tostring(v) .. " " .. tostring(w) .. " " .. tostring(cc) .. tostring(co))

  local other = base .. "/other"
  assert(sys.mkdir_p(other))
  write(other .. "/boggart.tests.lua", "suite \"x\" { adapter = \"exit\", cmd = { \"true\" } }\n")
  ok(perm.decide("test_run", { root = other }, st) == "ask", "a root outside the workspace asks")
  ok(perm.decide("test_run", {}, { mode = "smart", workspace = other, rules = {} }) == "ask",
     "an untracked manifest asks")
  local bare = base .. "/bare"
  assert(sys.mkdir_p(bare))
  ok(perm.decide("test_run", {}, { mode = "smart", workspace = bare, rules = {} }) == "ask",
     "no manifest (an inferred run) asks")

  -- a child with a checkout of its own tests that one, not the host's project
  ok(perm.in_workdir(proj, "test_run", {}).root == proj, "test_run in a child's checkout runs there")
  ok(perm.in_workdir(proj, "test_run", { root = "sub" }).root == proj .. "/sub", "a relative root is inside it")
  ok(perm.in_workdir(proj, "test_run", { root = "/x" }).root == "/x", "an absolute one stays as given")

  -- and the call really runs through the invocation gate with no approver
  require("testrun.tool").register()
  local value, err = require("invoke").call(nil, "test_run", { root = proj, profile = "quick" },
    { registry = bog.tools })
  ok(err == nil and tostring(value):find("status: fail (exit 1)", 1, true),
     "headless test_run ran the declared suite (the lexer still fails): "
     .. tostring(value) .. " " .. tostring(err and err.message))
end

io.write(string.format("testrun_contract: %d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
