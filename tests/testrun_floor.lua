-- tests/testrun_floor.lua -- the caller's own sandbox is the least a test run gets
-- (lua/testrun/confine.lua, docs/testrun.md "The caller's own sandbox").
--
-- An agent held to a read-only or a no-network thread could reach past it by writing
-- the command into a test and calling test_run, which starts it from this process.
--
--   * through the test_run tool, `boggart test` and an agent's exit contract: under a
--     read-only thread a suite and a build write only in their run dirs, under one with
--     no network they connect to nothing, and the text says whose limit it was;
--   * what the manifest asks for narrows that and widens nothing: `network = "localhost"`,
--     an output, a cache;
--   * the sandbox is applied once: macOS would refuse a second;
--   * an unwatched process's default holds, the agent's workspace is the one that counts
--     and not the project's root, and a retry, the baseline's checkout and a cached
--     result are under it too;
--   * one that cannot be applied, or that became stricter during the run: nothing runs;
--   * in the shell of an agent that is confined already the run goes ahead inside that,
--     and says it added none.
-- Skips (77) the real runs where this build has no jail backend or the OS applies none.
-- Run: boggart --eval tests/testrun_floor.lua (from the source root)
local uv, json, util, jail = require("uv"), require("json"), require("util"), require("jail")
local testrun, confine = require("testrun"), require("testrun.confine")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end return c end
local function show(s) return " [" .. tostring(s):gsub("\n", " | "):sub(1, 500) .. "]" end
local function has(s, t) return tostring(s):find(t, 1, true) ~= nil end
local function there(p) return sys.stat(p) ~= nil end

local base, why = dofile("tests/jail_fixture.lua")("testrun_floor")
local function done(code)
  jail.set(nil)
  if base then require("testrun.env").rmrun(base) end
  io.write(string.format("testrun_floor: %d passed, %d failed\n", passed, failed))
  os.exit(failed > 0 and 1 or code or 0)
end
if not base then io.write("testrun_floor: skipped (", why, ")\n"); os.exit(77) end

bog.userdir = base .. "/store"
assert(sys.mkdir_p(bog.userdir))
if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched, bog.thread = require("sched"), require("thread")
require("perm").state().mode = "auto"
local TM, TS = require("threadmode"), require("threadstore")
local tools, tool = require("tools"), require("testrun.tool")

local work = base .. "/work"
assert(sys.mkdir_p(work .. "/sub"))
tools.bash_dir = function() return work end
local run_opts = { disk_floor = 0, history = false, evidence = false }
local function manifest(src, at) assert(util.write_file((at or work) .. "/boggart.tests.lua", src)) end
local function limited(limit, fn)
  local row = assert(TS.create({ title = "floor", meta = { sandbox = limit } }))
  return TM.hold({ thread_id = row.id }, fn)
end
local function by_tool(limit, args)
  args = args or {}
  args.root = args.root or work
  return limited(limit, function() return tool.run(args, { run_opts = run_opts }) end)
end
local function by_cli(limit, args)
  return limited(limit, function() return require("testrun.cli").main(args or {}, { cwd = work, run_opts = run_opts }) end)
end

-- ---- 1. cannot be applied: refused, on any platform ----------------------------------------
do
  local real = jail.backend
  jail.backend = function() return nil end
  manifest('suite "s" { adapter = "exit", cmd = "echo x > ran" }')
  local out = by_tool({ mode = "read-only" })
  ok(has(out, "status: infra") and has(out, "no jail backend"), "no backend: test_run is infra and says why" .. show(out))
  local text, code = by_cli({ mode = "workspace-write", network = "deny" })
  ok(code == 3 and has(text, "no jail backend"), "so is boggart test" .. show(text))
  ok(not there(work .. "/ran"), "and nothing ran")
  jail.set({ mode = "sometimes" })
  out = tool.run({ root = work }, { run_opts = run_opts })
  ok(has(out, "status: infra") and has(out, "unknown mode") and not there(work .. "/ran"), "nor under a setting that means nothing" .. show(out))
  jail.set(nil)
  jail.backend = real
  out = tool.run({ root = work }, { run_opts = run_opts })
  ok(has(out, "status: pass") and has(out, "sandbox none") and there(work .. "/ran"), "with no sandbox it runs as it did" .. show(out))
  os.remove(work .. "/ran")
end

local name, nwhy = confine.available()
if not name then
  io.write("testrun_floor: the jailed runs skipped: ", tostring(nwhy), "\n")
  done(77)
end

local srv = uv.new_tcp()
assert(uv.tcp_bind(srv, "127.0.0.1", 0))
assert(uv.listen(srv, 16, function() local c = uv.new_tcp(); uv.accept(srv, c); uv.close(c) end))
local CONNECT = "bash -c 'exec 3<>/dev/tcp/127.0.0.1/" .. uv.tcp_getsockname(srv).port .. "'"

local function body()
  -- ---- 2. a read-only thread ------------------------------------------------------------------
  manifest([[
    build "b" { cmd = "echo x > built", outputs = { "built" } }
    suite "s" { adapter = "exit", cmd = "echo x > \"$TMPDIR/mine\" && echo x > \"$HOME/mine\" && echo x > made" }]])
  for how, run in pairs({ ["test_run"] = by_tool, ["boggart test"] = by_cli }) do
    local out = run({ mode = "read-only" })
    ok(has(out, "FAIL") and has(out, "suite 's': fail") and has(out, "build 'b': fail"), how .. ": read-only fails what writes" .. show(out))
    ok(not there(work .. "/made") and not there(work .. "/built"), how .. ": and nothing was written")
    ok(has(out, "sandbox (read-only") and has(out, "boggart thread mode"), how .. ": it says whose limit that is" .. show(out))
  end
  manifest([[suite "s" { adapter = "exit", cmd = "echo x > \"$TMPDIR/mine\" && echo x > \"$HOME/mine\" && cat boggart.tests.lua > \"$TEST_UNDECLARED_OUTPUTS_DIR/copy\"" }]])
  local out = by_tool({ mode = "read-only" })
  ok(has(out, "status: pass") and has(out, "sandbox " .. name), "a suite that writes only in its run dir passes, once confined" .. show(out))

  -- ---- 3. a thread with no network --------------------------------------------------------------
  local connects = 'suite "s" { adapter = "exit", network = %q, cmd = [[' .. CONNECT .. ' && echo x > connected]] }'
  for _, net in ipairs({ "any", "localhost" }) do
    manifest(connects:format(net))
    for how, run in pairs({ ["test_run"] = by_tool, ["boggart test"] = by_cli }) do
      out = run({ mode = "workspace-write", network = "deny" })
      ok(has(out, "suite 's': fail") and not there(work .. "/connected"), how .. ": network = " .. net .. " reaches nothing" .. show(out))
    end
  end
  manifest(connects:format("any"))
  out = by_tool({ mode = "workspace-write", network = "deny" })
  ok(has(out, "sandbox (workspace-write, network deny)"), "and the text says the sandbox may be why" .. show(out))
  jail.set({ network = "allow" })               -- the process's own: none on Linux, and no thread widens it
  out = by_tool({ mode = "workspace-write", network = "allow" })
  jail.set(nil)
  ok(has(out, "status: pass") and there(work .. "/connected"), "a thread with a network connects and writes in its workspace" .. show(out))
  os.remove(work .. "/connected")

  -- ---- 4. the workspace, and what the manifest names ------------------------------------------------
  manifest('suite "s" { adapter = "exit", cmd = "echo x > ' .. base .. '/escape" }')
  out = by_tool({ mode = "workspace-write" })
  ok(has(out, "suite 's': fail") and not there(base .. "/escape"), "outside the workspace is refused" .. show(out))
  assert(sys.mkdir_p(base .. "/other"))
  manifest('suite "s" { adapter = "exit", cmd = "echo x > made" }', base .. "/other")
  out = by_tool({ mode = "workspace-write" }, { root = base .. "/other" })
  ok(has(out, "suite 's': fail") and not there(base .. "/other/made"), "another project's root does not become the workspace" .. show(out))
  local declares = [[
    project "p" { caches = { "]] .. base .. [[/cache" } }
    build "b" { cmd = "mkdir -p out && echo x > out/lib", outputs = { "out/" } }
    suite "cache" { adapter = "exit", needs = { "b" }, cmd = "echo x > ]] .. base .. [[/cache/f" }
    suite "out" { adapter = "exit", needs = { "b" }, cmd = "echo x > out/log" }
    suite "source" { adapter = "exit", needs = { "b" }, cmd = "echo x > sub/made" }
    profile "p" { sandbox = "required" }]]
  assert(sys.mkdir_p(base .. "/cache"))
  manifest(declares)
  out = by_tool({ mode = "workspace-write" }, { profile = "p" })
  ok(there(work .. "/out/log") and not has(out, "suite 'out'"), "an output in the workspace is writable" .. show(out))
  ok(has(out, "suite 'cache': fail") and not there(base .. "/cache/f"), "a cache outside it is not" .. show(out))
  ok(has(out, "suite 'source': fail") and not there(work .. "/sub/made"), "and what the manifest leaves out stays out")
  uv.os_setenv("BOGGART_SANDBOX_WRITE", base .. "/cache")
  out = by_tool({ mode = "workspace-write" }, { profile = "p" })
  ok(there(base .. "/cache/f"), "until a person opens it" .. show(out))
  uv.os_unsetenv("BOGGART_SANDBOX_WRITE")
  require("testrun.env").rmrun(work .. "/out")
  out = by_tool({ mode = "read-only" }, { profile = "p" })
  ok(has(out, "build 'b': fail") and not there(work .. "/out"), "a read-only thread's build has no outputs" .. show(out))

  -- ---- 5. the process's own, an agent's, and an exit contract ----------------------------------------
  manifest('suite "s" { adapter = "exit", cmd = "echo x > made && echo x > ' .. base .. '/escape" }')
  local mode = bog.mode
  bog.mode = "serve"
  out = tool.run({ root = work }, { run_opts = run_opts })
  bog.mode = mode
  ok(has(out, "sandbox (workspace-write") and there(work .. "/made") and not there(base .. "/escape"),
    "in an unwatched process the default holds" .. show(out))
  os.remove(work .. "/made")
  local sched, live, id = bog.sched, bog.thread.live_recs, "agent:floor"
  local cur = sched.current
  live[id] = { id = id, sandbox = "read-only", workdir = work, verify = { testrun = "quick" }, testrun_opts = run_opts }
  sched.current = function() return id end
  local r = require("testrun.contract").check(live[id])
  sched.current = cur
  ok(r and not r.ok and r.status == "fail" and not there(work .. "/made"), "a read-only agent's exit contract writes nothing" .. show(r and r.reason))
  ok(r and has(r.reason, "sandbox (read-only") and has(r.reason, "This is the limit this agent was started with"), "and tells it why" .. show(r and r.reason))
  live[id] = nil

  -- ---- 6. stricter while it runs ------------------------------------------------------------------------
  manifest([[suite "a" { adapter = "exit", cmd = "echo x > first" }
    suite "b" { adapter = "exit", cmd = "echo x > second" }]])
  local row = assert(TS.create({ title = "narrowed" }))
  local plan = assert(testrun.plan(assert(testrun.load(work)), {}))
  local opts = { on_event = function(what, d)
    if what == "suite_end" and d.suite == "a" then assert(TM.set_sandbox(row.id, { mode = "read-only" })) end
  end }
  for k, v in pairs(run_opts) do opts[k] = v end
  local v = TM.hold({ thread_id = row.id }, function() return testrun.test(plan, opts) end)
  ok(there(work .. "/first") and not there(work .. "/second") and v.status == "inconclusive" and has(json.encode(v.reasons), "became stricter"),
    "a thread made read-only during a run: the next suite does not start" .. show(json.encode(v.reasons)))
  os.remove(work .. "/first")

  -- ---- 7. a cached result, a retry and the baseline ---------------------------------------------------------
  assert(util.write_file(work .. "/in.txt", "1\n"))
  manifest('suite "s" { adapter = "exit", inputs = { "in.txt" }, cmd = { "sh", "-c", "echo x > made" } }')
  local keep = { disk_floor = 0, evidence = false }
  local function again(limit)
    return limited(limit, function() return (testrun.test(assert(testrun.plan(assert(testrun.load(work)), {})), keep)) end)
  end
  ok(again({ mode = "workspace-write" }).status == "pass" and again({ mode = "workspace-write" }).suites[1].cached == true, "a pass is kept for the same sandbox")
  v = again({ mode = "read-only" })
  ok(v.status == "fail" and v.suites[1].cached == false, "and is not a pass under a stricter one: " .. v.status)
  os.remove(work .. "/made")
  manifest('suite "s" { adapter = "exit", retries = 1, cmd = "echo x > made" }')
  v = again({ mode = "read-only" })
  ok(v.status == "fail" and v.suites[1].attempts == 2 and not there(work .. "/made"), "a retry is held too")

  local repo = base .. "/repo"
  assert(sys.mkdir_p(repo))
  manifest('build "b" { cmd = "echo x > built" }\nsuite "s" { adapter = "exit", needs = { "b" }, cmd = "grep -q new src" }', repo)
  local function git(...) return require("testrun.verdict").git(repo, { "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", ... }) end
  assert(util.write_file(repo .. "/src", "old\n"))
  git("init", "-q"); git("add", "-A"); git("commit", "-q", "-m", "one")
  local sha = tostring(git("rev-parse", "HEAD")):match("%x+")
  assert(util.write_file(repo .. "/src", "new\n"))
  tools.bash_dir = function() return repo end
  local bo = { base_sha = sha, criteria = { "s::s" } }
  for k, x in pairs(run_opts) do bo[k] = x end
  v = limited({ mode = "workspace-write", network = "deny" }, function()
    return (testrun.test(assert(testrun.plan(assert(testrun.load(repo)), {})), bo))
  end)
  tools.bash_dir = function() return work end
  ok(v.status == "pass" and #v.f2p == 1 and v.f2p[1].base == "fail", "the baseline builds in the checkout made for it" .. show(json.encode(v.reasons)))

  -- ---- 8. credentials, as the caller's bash has them -------------------------------------------------------------
  if name == "seatbelt" then
    assert(util.write_file(work .. "/.env", "KEY=not-a-real-one\n"))
    manifest('suite "s" { adapter = "exit", cmd = "cat .env" }')
    ok(has(by_tool({ mode = "workspace-write" }), "suite 's': fail"), "a credential file bash cannot read is not readable in a suite")
    os.remove(work .. "/.env")
  end

  -- ---- 9. in a confined agent's own shell --------------------------------------------------------------------------
  manifest('suite "s" { adapter = "exit", cmd = "echo x > made" }\nsuite "out" { adapter = "exit", cmd = "echo x > ' .. base .. '/escape" }')
  local prof = assert(jail.policy({ mode = "workspace-write", network = "deny" }, work))
  for _, mark in ipairs({ "BOGGART_AGENT_SHELL=1", "BOGGART_AGENT_SHELL=1 BOGGART_SANDBOX=workspace-write BOGGART_SANDBOX_NETWORK=deny" }) do
    local home = uv.fs_realpath(dofile("tests/scratch_guard.lua").dir("floor"))
    local res = require("proc").run({ cwd = work, timeout_s = 60, argv = jail.argv(prof, { "/bin/sh", "-c",
      "BOGGART_HOME=" .. home .. " " .. mark .. " '" .. uv.exepath() .. "' test --no-cache" }) })
    require("testrun.env").rmrun(home)
    ok(there(work .. "/made") and has(res.out, "suite 'out': fail") and not there(base .. "/escape"),
      "`boggart test` there runs inside the agent's sandbox (" .. mark .. ")" .. show(res.out))
    if name == "seatbelt" then ok(has(res.out, "sandbox none"), "and claims none of its own" .. show(res.out)) end
    os.remove(work .. "/made")
  end
  -- the same setting where no agent's shell says a sandbox is around it
  local home = uv.fs_realpath(dofile("tests/scratch_guard.lua").dir("floor"))
  local res = require("proc").run({ cwd = work, timeout_s = 60, argv = jail.argv(prof, { "/bin/sh", "-c",
    "unset BOGGART_AGENT_SHELL BOGGART_AGENT_ID; BOGGART_HOME=" .. home .. " BOGGART_SANDBOX=workspace-write '" .. uv.exepath() .. "' test --no-cache" }) })
  require("testrun.env").rmrun(home)
  if name == "seatbelt" then
    ok(res.code == 3 and has(res.out, "could not be applied") and not there(work .. "/made"),
      "without that mark a sandbox that cannot be applied is infra" .. show(res.out))
  end
  os.remove(work .. "/made")
end

local okb, err = xpcall(body, debug.traceback)
srv:close()
if not okb then failed = failed + 1; io.write("FAIL: raised: ", tostring(err), "\n") end
done()
