-- tests/exec_jail_cwd.lua -- where a bash call starts is not what its jail
-- lets it write.
--
-- The jail's writable root is the agent's own workspace (tools.bash_dir),
-- whatever `cwd` the model passes:
--   * a cwd outside it cannot be written to, however the call was allowed
--   * a cwd in a subdirectory leaves the rest of the workspace, and the
--     repository's git metadata, writable
--   * git in a linked worktree can take the locks a rebase or a branch delete
--     needs
-- and a connection the jail's network policy may have stopped says so.
--
-- The temp dirs are writable in workspace-write, and a build tree may sit in
-- one, so the profile's temp allowance is switched off here.
-- Skips (77) where there is no jail backend or the OS will not apply one.
local jail = require("jail")
local tools = require("tools")
local invoke = require("invoke")
if not jail.backend() then
  io.write("exec_jail_cwd: skipped (no jail backend)\n")
  os.exit(77)
end

local fails, passes = 0, 0
local function ck(ok, msg)
  if ok then passes = passes + 1 else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 400)) end
local function has(s, part) return tostring(s):find(part, 1, true) ~= nil end

local uv = require("uv")
local base = (os.getenv("BOGGART_HOME") or sys.cwd() .. "/build/testtmp") .. "/exec-jail-cwd-" .. tostring(sys.pid())
sys.rmtree(base)
sys.mkdir_p(base .. "/ws/sub")
sys.mkdir_p(base .. "/outside")
base = uv.fs_realpath(base)
local ws, outside = base .. "/ws", base .. "/outside"
local function sh(cmd)
  local r = require("proc").run({ cmd = cmd, timeout_s = 60 })
  return r.out or "", r.code
end

local real_profile = jail.profile
jail.profile = function(...)
  local p = real_profile(...)
  p.tmp = false
  return p
end
local real_bash_dir = tools.bash_dir
local here = ws
tools.bash_dir = function() return here end
local function finish()
  jail.profile, tools.bash_dir = real_profile, real_bash_dir
  jail.set(nil)
  sys.rmtree(base)
end

local function run_as(state, args)
  local ctx = invoke.context({ state = state, approve = function() return true end })
  local out
  invoke.with_context(ctx, function() out = tools.run("bash", args) end)
  return out
end
-- the permission layer waived, so only the jail is left to refuse
local function bash(args)
  return run_as({ mode = "auto", approve_all = true, guards = false, tool_policy = {} }, args)
end

jail.set({ mode = "workspace-write", network = "deny" })
local probe = bash({ command = "true" })
if not has(probe, "[exit=0]") then
  io.write("exec_jail_cwd: skipped (the OS refused to apply a sandbox here: ", oneline(probe), ")\n")
  finish()
  os.exit(77)
end

-- ---- a cwd outside the workspace -----------------------------------------------
local r = bash({ command = "echo x > " .. outside .. "/abs" })
ck(sys.stat(outside .. "/abs") == nil, "control: an outside path is refused [" .. oneline(r) .. "]")
r = bash({ command = "pwd", cwd = outside })
ck(has(r, outside), "the command starts in the cwd it was given [" .. oneline(r) .. "]")
r = bash({ command = "echo x > escape", cwd = outside })
ck(sys.stat(outside .. "/escape") == nil and has(r, "sandbox (workspace-write"),
  "cwd does not make a directory writable [" .. oneline(r) .. "]")
r = bash({ command = "echo x > rel", cwd = "../outside" })
ck(sys.stat(outside .. "/rel") == nil, "nor does a relative one [" .. oneline(r) .. "]")
r = bash({ command = "echo x > " .. outside .. "/root", cwd = "/" })
ck(sys.stat(outside .. "/root") == nil, "nor does / [" .. oneline(r) .. "]")
sh("ln -s '" .. outside .. "' '" .. ws .. "/link'")
r = bash({ command = "echo x > linked", cwd = "link" })
ck(sys.stat(outside .. "/linked") == nil, "nor does a link in the workspace [" .. oneline(r) .. "]")
r = run_as({ mode = "smart", headless = "allow", tool_policy = {} }, { command = "echo x > headless", cwd = outside })
ck(sys.stat(outside .. "/headless") == nil, "nor does the headless policy [" .. oneline(r) .. "]")
local _, info = jail.wrap({ cmd = "true" }, ws)
ck(info.root == ws, "the refusal names the workspace")

-- ---- a cwd inside it -----------------------------------------------------------
r = bash({ command = "echo x > ../beside && echo y > here", cwd = "sub" })
ck(sys.stat(ws .. "/beside") == "file" and sys.stat(ws .. "/sub/here") == "file",
  "from a subdirectory the whole workspace is writable [" .. oneline(r) .. "]")

if select(2, sh("git --version")) == 0 then
  local id = "git -c user.name=t -c user.email=t@example.invalid "
  local repo, wt = base .. "/repo", base .. "/wt"
  sys.mkdir_p(repo .. "/sub")
  local out, code = sh("cd '" .. repo .. "' && git init -q -b main && echo 1 > sub/a && git add . && "
    .. id .. "commit -qm one && git worktree add -q -b side '" .. wt .. "' && echo 2 > b && git add . && "
    .. id .. "commit -qm two && git branch gone && git tag old")
  ck(code == 0, "the fixture repository [" .. oneline(out) .. "]")
  for _, dir in ipairs({ repo, wt }) do
    here = dir
    r = bash({ command = "echo c > c && git add . && " .. id .. "commit -qm sub", cwd = "sub" })
    ck(has(r, "[exit=0]"), "a commit from a subdirectory of " .. dir:match("[^/]+$") .. " [" .. oneline(r) .. "]")
  end
  -- no packed-refs file yet: git creates it and its lock beside the refs
  ck(sys.stat(repo .. "/.git/packed-refs") == nil, "the fixture has no packed-refs")
  if jail.backend() == "seatbelt" then
    r = bash({ command = id .. "rebase main && git branch -d gone && git tag -d old" })
    ck(has(r, "[exit=0]") and not has(r, "not permitted"),
      "a rebase, a branch delete and a tag delete in a linked worktree [" .. oneline(r) .. "]")
    r = bash({ command = "git status && " .. id .. "merge main" })
    ck(has(r, "[exit=0]") and not has(r, "cherry-pick"), "nothing is left half done [" .. oneline(r) .. "]")
  end
  r = bash({ command = "echo x > '" .. repo .. "/.git/hooks/pre-commit'" })
  ck(sys.stat(repo .. "/.git/hooks/pre-commit") == nil, "the main repository's hooks stay read-only")
  r = bash({ command = "echo x >> '" .. repo .. "/.git/config'" })
  ck(has(r, "sandbox (workspace-write"), "and so does its config [" .. oneline(r) .. "]")
  here = ws
end

-- ---- the network ---------------------------------------------------------------
-- What the programs print, not real connections: nothing here leaves the host.
local NOTE = "--sandbox-network"
r = bash({ command = "echo 'curl: (7) Failed to connect to example.invalid port 443'; exit 7" })
ck(has(r, NOTE) and has(r, "network deny"), "a failed connection names the network policy [" .. oneline(r) .. "]")
r = bash({ command = "echo \"fatal: unable to access: Could not resolve host: example.invalid\"; exit 128" })
ck(has(r, NOTE), "so does a failed lookup [" .. oneline(r) .. "]")
r = bash({ command = "echo 'Failed to connect'" })
ck(not has(r, NOTE), "a command that succeeded is left alone")
r = bash({ command = "echo 'assertion failed'; exit 1" })
ck(not has(r, NOTE), "so is a failure that is not the network's")
jail.set({ mode = "workspace-write", network = "allow" })
r = bash({ command = "echo 'Failed to connect'; exit 7" })
ck(not has(r, NOTE), "and one where the policy allows the network")

finish()
io.write(string.format("exec_jail_cwd: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
