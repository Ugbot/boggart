-- verify_sandbox.lua -- a verify command runs in the sandbox the agent's own
-- commands run in (lua/verify_cmd.lua over lua/jail.lua, BSWARM-115).
--
-- It runs the tests and makefiles an agent has just edited, so an agent held
-- to its workspace could reach out of it by writing the command into a test.
--
--   * exec: a write in the folder it runs in and in its run folder lands; one
--     outside, and a connection, fail, and the output says the sandbox refused
--   * the workspace is the folder the caller names, else the agent's, never the
--     process's and never one the command changes to
--   * the same through a skill's check (green), a thread's (runjob.verify) and
--     a child agent's narrower sandbox
--   * the switches a person has open it; with the sandbox off nothing changed;
--     asked for where there is none, the command is refused and not run
--
-- Skips (77) where this build has no jail backend, or no folder to test in.
-- Run: boggart --eval tests/verify_sandbox.lua
local uv = require("uv")
local jail = require("jail")
local tools = require("tools")
local vcmd = require("verify_cmd")
local invoke = require("invoke")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function show(s) return " [" .. tostring(s):gsub("\n", " | "):sub(1, 400) .. "]" end
local function has(s, t) return tostring(s):find(t, 1, true) ~= nil end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
local function there(p) return sys.stat(p) ~= nil end
local function done()
  io.write(string.format("verify_sandbox: %d passed, %d failed\n", passed, failed))
  os.exit(failed == 0 and 0 or 1)
end

bog.userdir = bog.userdir or os.getenv("BOGGART_HOME") or sys.cwd()

-- ---- asked for where there is no backend: refused, on any platform ------------
do
  local real, mark = jail.backend, os.tmpname()
  os.remove(mark)
  jail.backend = function() return nil end
  jail.set({ mode = "workspace-write", network = "deny" })
  local out, info = vcmd.exec("echo ran > '" .. mark .. "'", 20, { cwd = sys.cwd() })
  ok(has(out, "no jail backend") and not has(out, "[exit=0]"), "no backend: the command is refused" .. show(out))
  ok(not there(mark), "...and was not run")
  ok(info and info.sandbox_refused ~= nil and not there(info.run_dir), "...and its run folder is gone")
  local v = require("runjob").verify(sys.cwd(), "echo ran > '" .. mark .. "'")
  ok(v.verdict == "FAIL" and v.not_run == true and has(v.reason, "no jail backend"),
    "a job's verdict is a FAIL that says it did not run" .. show(v.reason))
  ok(not there(mark), "...and it did not")
  jail.set({ mode = "off" })
  out = vcmd.exec("echo ran", 20, { cwd = sys.cwd() })
  ok(has(out, "[exit=0]\nran"), "off needs no backend" .. show(out))
  jail.backend = real
  jail.set(nil)
end

-- ---- which runs are held by default -------------------------------------------
do
  local was, want = bog.mode, jail.backend() and "workspace-write" or "off"
  bog.mode = "build"
  ok(jail.settings().mode == want, "`boggart build` is a run nobody watches: " .. want .. " by default")
  bog.mode = "repl"
  ok(jail.settings().mode == "off", "a session somebody is at is not")
  bog.mode = was
  local b = require("build")
  local o = b.parse({ "5", "--verify", "true", "--sandbox", "off", "--sandbox-network", "allow" })
  ok(o and o.sandbox == "off" and o.sandbox_network == "allow", "build takes the sandbox flags")
  local out, code = b.main({ "5", "--verify", "true", "--sandbox", "sometimes" })
  ok(code == 2 and has(out, "unknown mode"), "...and refuses a mode there is none of" .. show(out))
  boggart.sandbox = nil
end

if not jail.backend() then
  io.write(string.format("verify_sandbox: %d passed, %d failed; the jailed runs skipped (no backend)\n", passed, failed))
  os.exit(failed == 0 and 77 or 1)
end

local base, why = dofile("tests/jail_fixture.lua")("verify_sandbox")
if not base then
  io.write("verify_sandbox: skipped (", why, ")\n")
  os.exit(failed == 0 and 77 or 1)
end
local work = base .. "/work"
sys.mkdir_p(work)
bog.userdir = base .. "/home"   -- the run folders are outside the workspace
sys.mkdir_p(bog.userdir)
local real_bash_dir = tools.bash_dir
tools.bash_dir = function() return work end
local srv = uv.new_tcp()
assert(srv:bind("127.0.0.1", 0))
assert(srv:listen(16, function() end))
local port = srv:getsockname().port
local CONNECT = "bash -c 'exec 3<>/dev/tcp/127.0.0.1/" .. port .. "' && echo connected"

-- as an admitted call of an agent's, on a coroutine as the scheduler runs it
local auto = invoke.context({ state = { mode = "auto", guards = false }, approve = function() return true end })
local function as_agent(fn)
  local out
  local co = coroutine.create(function() invoke.with_context(auto, function() out = fn() end) end)
  local okr, what, h = coroutine.resume(co)
  while okr and coroutine.status(co) ~= "dead" do
    if what == "proc" and type(h) == "table" and h.poll then h:poll() end
    okr, what, h = coroutine.resume(co)
  end
  if not okr then error(what) end
  return out
end

local function body()
  jail.set({ mode = "workspace-write", network = "deny" })
  local out, info = vcmd.exec("true", 20, { cwd = work })
  if has(out, "sandbox could not be applied") then
    io.write("verify_sandbox: skipped (the OS refused to apply a sandbox here)\n")
    return 77
  end

  -- ---- exec ---------------------------------------------------------------------
  out = vcmd.exec("echo in > in.txt && echo t > \"$TMPDIR/t\" && echo h > \"$HOME/h\" && echo c > \"$XDG_CACHE_HOME/c\"",
    20, { cwd = work })
  ok(has(out, "[exit=0]") and there(work .. "/in.txt"), "it writes where it runs and in its run folder" .. show(out))
  out, info = vcmd.exec("echo x > ../escape", 20, { cwd = work })
  ok(not has(out, "[exit=0]") and not there(base .. "/escape"), "a write outside fails" .. show(out))
  ok(has(out, "sandbox (workspace-write, network deny) refused") and info.sandbox_denied ~= nil,
    "...and the output says the sandbox refused it" .. show(out))
  for _, switch in ipairs({ "BOGGART_SANDBOX_WRITE", "--sandbox-network", "BOGGART_SANDBOX_PORTS", "--sandbox." }) do
    ok(has(out, switch), "...and names " .. switch)
  end
  out = vcmd.exec("yes 'a line of a test log' | head -n 5000; echo x > ../escape", 20, { cwd = work })
  ok(has(out:sub(-600), "sandbox (workspace-write"), "...at the end of a long output, which is the part that is kept")
  out, info = vcmd.exec(CONNECT, 20, { cwd = work })
  ok(not has(out, "connected") and has(out, "sandbox (workspace-write, network deny)"),
    "a connection fails, and the output names the sandbox" .. show(out))
  out = vcmd.exec("exit 3", 20, { cwd = work })
  ok(has(out, "[exit=3]") and not has(out, "sandbox"), "a plain failure is not blamed on the sandbox" .. show(out))

  -- the workspace is where the caller has it run, not where this process is
  sys.mkdir_p(base .. "/other")
  out = vcmd.exec("echo x > '" .. work .. "/from-other'", 20, { cwd = base .. "/other" })
  ok(has(out, "sandbox (") and not there(work .. "/from-other"), "another folder's command cannot write here" .. show(out))
  out = vcmd.exec("cd ../other && echo x > cd.txt", 20, { cwd = work })
  ok(has(out, "sandbox (") and not there(base .. "/other/cd.txt"), "a cd does not move the workspace" .. show(out))

  -- ---- the callers ----------------------------------------------------------------
  write(work .. "/Makefile", "test:\n\tsh t.sh\n")
  write(work .. "/t.sh", "echo x > ../skill-escape\n")
  local v = as_agent(function() return vcmd.green(nil, { dir = work }) end)
  ok(v ~= true and has(v, "refused an operation") and not there(base .. "/skill-escape"),
    "a skill's check: the test the agent wrote cannot write outside" .. show(v))
  write(work .. "/t.sh", CONNECT .. "\n")
  v = as_agent(function() return vcmd.green(nil, { dir = work }) end)
  ok(v ~= true and has(v, "network deny"), "...nor connect" .. show(v))
  write(work .. "/t.sh", "echo fine > made-here\n")
  v = as_agent(function() return vcmd.green(nil, { dir = work }) end)
  ok(v == true and there(work .. "/made-here"), "...and an honest test is green" .. show(v))
  -- a folder the model names is not a workspace
  write(base .. "/other/Makefile", "test:\n\techo x > made-there\n")
  v = as_agent(function() return vcmd.green(nil, { dir = base .. "/other" }) end)
  ok(v ~= true and not there(base .. "/other/made-there"), "a skill's `dir` does not move the workspace" .. show(v))

  write(work .. "/t.sh", "echo x > ../job-escape\n")
  v = require("runjob").verify(work, "make test")
  ok(v.verdict == "FAIL" and has(v.reason, "sandbox (workspace-write") and not there(base .. "/job-escape"),
    "a thread's verify: FAIL, and the verdict says the sandbox refused it" .. show(v.reason))
  ok(has(v.tail, "sandbox ("), "...which is in the output handed back to the agent too")
  write(work .. "/t.sh", CONNECT .. "\n")
  v = require("runjob").verify(work, "make test")
  ok(v.verdict == "FAIL" and has(v.tail, "sandbox (workspace-write, network deny)"), "...and a connection" .. show(v.tail))
  v = require("runjob").verify(work, "echo ok")
  ok(v.verdict == "PASS" and v.reason == nil, "a pass has nothing to say")

  -- a child agent held tighter than the process
  bog.sched, bog.thread = bog.sched or require("sched"), bog.thread or require("thread")
  local id = "agent:verify-sandbox"
  local sched, live = bog.sched, bog.thread.live_recs
  local cur = sched.current
  live[id] = { id = id, sandbox = "read-only", workdir = work }
  sched.current = function() return id end
  out = vcmd.exec("echo x > ro.txt", 20)
  ok(has(out, "sandbox (read-only") and not there(work .. "/ro.txt"), "a read-only agent's verify writes nothing" .. show(out))
  out = vcmd.exec("echo x > \"$TMPDIR/x\" && cat in.txt", 20)
  ok(has(out, "[exit=0]\nin"), "...but in its run folder" .. show(out))
  -- a job's child has its parent's settings, which an agent in it only narrows
  jail.inherit({ mode = "workspace-write", network = "deny" })
  ok(jail.settings().mode == "read-only", "inherited settings are narrowed by the agent's own")
  jail.inherited = nil
  sched.current, live[id] = cur, nil

  -- ---- the switches -----------------------------------------------------------------
  uv.os_setenv("BOGGART_SANDBOX_WRITE", base .. "/other")
  out = vcmd.exec("echo x > ../other/allowed", 20, { cwd = work })
  ok(has(out, "[exit=0]") and there(base .. "/other/allowed"), "BOGGART_SANDBOX_WRITE opens a folder" .. show(out))
  uv.os_unsetenv("BOGGART_SANDBOX_WRITE")
  jail.set({ mode = "workspace-write", network = "allow" })
  out = vcmd.exec(CONNECT, 20, { cwd = work })
  ok(has(out, "connected"), "network allow opens the network" .. show(out))
  jail.set({ mode = "workspace-write", network = "loopback", ports = { port } })
  local s = jail.settings()
  out = s and vcmd.exec(CONNECT, 20, { cwd = work })
  ok(has(out, "connected") or has(out, "landlock abi"), "loopback with its port connects to it" .. show(out))

  -- ---- off ----------------------------------------------------------------------------
  jail.set({ mode = "off" })
  out, info = vcmd.exec("echo x > ../off && " .. CONNECT, 20, { cwd = work })
  ok(has(out, "[exit=0]\nconnected") and there(base .. "/off"), "off: writes and connects as it did" .. show(out))
  out, info = vcmd.exec("echo x > /dev/null/x", 20, { cwd = work })
  ok(not has(out, "sandbox") and info.sandbox_denied == nil, "...and a failure says nothing of a sandbox" .. show(out))
end

local okb, res = xpcall(body, debug.traceback)
srv:close()
tools.bash_dir = real_bash_dir
jail.set(nil)
sys.rmtree(base)
if not okb then failed = failed + 1; io.write("FAIL: raised: ", tostring(res), "\n") end
if res == 77 and failed == 0 then os.exit(77) end
done()
