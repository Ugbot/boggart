-- tests/exec_jail.lua -- the bash tool and generated code's sys.exec run in the
-- OS jail (lua/jail.lua over src/ljail.c, BSWARM-34).
--
--   * workspace-write: a write inside the workspace lands; `echo x > ../escape`
--     is a tool error naming the sandbox and leaves no file -- for bash and for
--     sys.exec in a generated tool alike
--   * off: the same escape works, as it always did
--   * trusted internals (proc.run, the global sys.exec, git probes) are never
--     wrapped, whatever the mode
--   * a bad setting is refused before anything runs; the defaults follow the
--     run mode
--
-- Skips (77) where this build has no jail backend, or the OS refuses to apply
-- one here.
local jail = require("jail")
local tools = require("tools")
local invoke = require("invoke")

-- The permission gate is not what is under test: every call runs as an
-- auto-mode session would, so only the jail stands between it and the disk.
local auto = invoke.context({ state = { mode = "auto", guards = false }, approve = function() return true end })
local raw_run = tools.run
-- Run on a coroutine, as the scheduler runs a turn: generated code's sys.exec
-- yields "proc" while its child runs, which off a coroutine is an error.
local function run(name, args)
  local out
  local co = coroutine.create(function()
    invoke.with_context(auto, function() out = raw_run(name, args) end)
  end)
  local ok, what, h = coroutine.resume(co)
  while ok and coroutine.status(co) ~= "dead" do
    if what == "proc" and type(h) == "table" and h.poll then h:poll() end
    ok, what, h = coroutine.resume(co)
  end
  if not ok then error(what) end
  return out
end

local fails, passes = 0, 0
local function ck(ok, msg)
  if ok then passes = passes + 1 else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 300)) end

-- ---- settings, on any platform -----------------------------------------------
do
  local saved_mode = bog.mode
  jail.set(nil)
  bog.mode = "repl"
  local s = assert(jail.settings())
  ck(s.mode == "off", "an interactive run defaults to off (got " .. tostring(s.mode) .. ")")
  bog.mode = "oneshot"
  s = assert(jail.settings())
  ck(s.mode == (jail.backend() and "workspace-write" or "off"),
     "-p defaults to workspace-write where there is a backend, else off (got " .. s.mode .. ")")
  bog.mode = "extension"
  ck(assert(jail.settings()).mode == s.mode, "so does a mode an extension registered")
  -- Landlock holds ports, not addresses, so without ports it can only deny
  local want = jail.backend() == "landlock" and "deny" or "loopback"
  ck(s.network == want, "the default network policy is " .. want .. " (got " .. tostring(s.network) .. ")")
  bog.mode = saved_mode
  jail.set({ mode = "wide-open" })
  local bad, why = jail.settings()
  ck(bad == nil and tostring(why):find("sandbox", 1, true), "an unknown mode is refused, naming the sandbox")
  jail.set({ mode = "workspace-write", network = "sometimes" })
  bad, why = jail.settings()
  ck(bad == nil and tostring(why):find("network", 1, true), "an unknown network policy is refused")
  jail.set({ mode = "workspace-write", network = "deny" })
  local uv = require("uv")
  uv.os_setenv("BOGGART_SANDBOX_SOCKETS", "/run/a.sock:/run/b")
  s = assert(jail.settings())
  ck(table.concat(s.sockets, " ") == "/run/a.sock /run/b" and not s.no_sockets, "BOGGART_SANDBOX_SOCKETS names sockets")
  local prof = jail.profile(s, "/x")
  ck(prof.sockets and prof.sockets[2] == "/run/b", "and they are in the profile")
  uv.os_setenv("BOGGART_SANDBOX_SOCKETS", "none")
  s = assert(jail.settings())
  ck(#s.sockets == 0 and jail.profile(s, "/x").no_sockets == true, "none is no socket at all")
  local job = jail.policy({ mode = "read-only" }, "/x")
  ck(not jail.backend() or job.no_sockets == true, "for an MCP server or a Fleet agent too")
  uv.os_setenv("BOGGART_SANDBOX_SOCKETS", "run/a.sock")
  bad, why = jail.settings()
  ck(bad == nil and tostring(why):find("BOGGART_SANDBOX_SOCKETS", 1, true), "a relative one is refused, by name")
  uv.os_unsetenv("BOGGART_SANDBOX_SOCKETS")
  -- what makes a caller the owner of a serve is kept from every command
  local kept = bog.userdir
  bog.userdir = "/data/bog"
  uv.os_setenv("BOGGART_SERVE_TOKEN_FILE", "/etc/bog.token")
  s = assert(jail.settings())
  prof = jail.profile(s, "/x")
  local hid = table.concat(prof.hide or {}, " ")
  ck(hid:find("/data/bog/serve", 1, true) and hid:find("/etc/bog.token", 1, true), "the token files are hidden (" .. hid .. ")")
  ck(prof.env_drop and prof.env_drop[1] == "BOGGART_SERVE_TOKEN", "the token's variable is dropped")
  local P = require("perm")
  ck(P.is_credential("/data/bog/serve/7000.token") and P.is_credential("/etc/bog.token") and not P.is_credential("/data/bog/served"),
    "and a file tool asks before it reads one")
  uv.os_unsetenv("BOGGART_SERVE_TOKEN_FILE")
  bog.userdir = kept
  jail.set({ mode = "off" })
  local spec, info = jail.wrap("echo hi", "/x")
  ck(spec == "echo hi" and info == nil, "off: the spec comes back untouched")
  jail.set(nil)
end

-- which paths the jail always leaves writable, so a test can tell a meaningless
-- escape check from a failed one
ck(jail.in_temp("/tmp/x") and jail.in_temp("/private/tmp/a/b") and jail.in_temp("/private/var/folders/q/T/z"),
  "in_temp: /tmp and the per-user temp dirs are temp")
ck(not jail.in_temp("/tmpfoo/x") and not jail.in_temp("/home/u/work"), "in_temp: a look-alike or a home dir is not")

-- A platform with no jail (Windows today): a sandbox that is asked for is
-- refused on every path a model's command takes, and nothing runs bare. Shown
-- here whatever this machine has, by a jail module that says it has none.
do
  local real, mark = jail.backend, (os.getenv("BOGGART_HOME") or sys.cwd()) .. "/no-jail-" .. tostring(sys.pid())
  jail.backend = function() return nil end
  jail.set({ mode = "workspace-write" })
  local spec, why = jail.wrap("echo hi", sys.cwd())
  ck(spec == nil and tostring(why):find("no jail backend", 1, true), "no backend: an explicit mode is refused")
  local r = tostring(run("bash", { command = "echo ran > '" .. mark .. "'" }))
  ck(r:find("no jail backend", 1, true), "no backend: bash is refused [" .. r:sub(1, 160) .. "]")
  r = tostring(run("lua", { code = "return sys.exec(" .. string.format("%q", "echo ran > '" .. mark .. "'") .. ")" }))
  ck(r:find("no jail backend", 1, true), "no backend: a program's sys.exec is refused [" .. r:sub(1, 160) .. "]")
  ck(sys.stat(mark) == nil, "no backend: neither command ran")
  jail.set(nil)
  jail.backend = real
end

if not jail.backend() then
  io.write(string.format("exec_jail: %d passed, %d failed; the jailed runs skipped (no backend)\n", passes, fails))
  os.exit(fails == 0 and 77 or 1)
end

-- an escape into a temp dir is allowed by design, so the escape checks below
-- need a folder outside them, wherever this was built
local base, nowhere = dofile("tests/jail_fixture.lua")("exec_jail")
if not base then
  io.write(string.format("exec_jail: %d passed, %d failed; the jailed runs skipped (%s)\n", passes, fails, nowhere))
  os.exit(fails == 0 and 77 or 1)
end
local work = base .. "/work"
sys.mkdir_p(work)
local real_bash_dir = tools.bash_dir
tools.bash_dir = function() return work end

-- Can the OS apply one here at all?
jail.set({ mode = "workspace-write", network = "deny" })
local probe = run("bash", { command = "true" })
if tostring(probe):find("sandbox could not be applied", 1, true) then
  io.write("exec_jail: skipped (the OS refused to apply a sandbox here: ", oneline(probe), ")\n")
  tools.bash_dir = real_bash_dir
  sys.rmtree(base)
  os.exit(77)
end

-- ---- bash -------------------------------------------------------------------
local r = run("bash", { command = "echo in > inside.txt && echo done" })
ck(tostring(r):find("[exit=0]", 1, true) and sys.stat(work .. "/inside.txt") == "file",
   "workspace-write: bash writes inside the workspace [" .. oneline(r) .. "]")
r = run("bash", { command = "echo x > ../escape" })
ck(tostring(r):find("sandbox", 1, true) and tostring(r):find("Tool error", 1, true),
   "workspace-write: an escape is a tool error naming the sandbox [" .. oneline(r) .. "]")
ck(sys.stat(base .. "/escape") == nil, "workspace-write: the escaped file is absent")

-- the call's timeout still holds a jailed command
local t0 = os.time()
r = run("bash", { command = "sleep 20", timeout_sec = 1 })
ck(tostring(r):find("TIMED OUT", 1, true) and os.time() - t0 < 10,
   "a jailed command still times out [" .. oneline(r) .. "]")

-- read-only: not even the workspace
jail.set({ mode = "read-only", network = "deny" })
r = run("bash", { command = "echo x > ro.txt" })
ck(tostring(r):find("sandbox (read-only", 1, true) and sys.stat(work .. "/ro.txt") == nil,
   "read-only: a write in the workspace is refused [" .. oneline(r) .. "]")
r = run("bash", { command = "cat inside.txt" })
ck(tostring(r):find("in", 1, true) and tostring(r):find("[exit=0]", 1, true), "read-only: reads still work")

-- ---- sys.exec in a generated tool --------------------------------------------
jail.set({ mode = "workspace-write", network = "deny" })
local def = tools.registry.define_tool.run({ name = "jail_exec_probe", description = "probe",
  scope = "session", input_schema = { type = "object", properties = { command = { type = "string" } } },
  lua = "local r = sys.exec(args.command) return tostring(r.code) .. '|' .. tostring(r.out)" })
ck(tostring(def):find("Defined tool", 1, true), "the probe tool is defined [" .. oneline(def) .. "]")
-- generated code's sys.exec runs where the process is, so name the paths
r = run("jail_exec_probe", { command = "echo in > " .. work .. "/gen-inside.txt" })
ck(tostring(r):match("^0|") and sys.stat(work .. "/gen-inside.txt") == "file",
   "sys.exec: a write inside the workspace lands [" .. oneline(r) .. "]")
r = run("jail_exec_probe", { command = "echo x > " .. base .. "/gen-escape" })
ck(not tostring(r):match("^0|") and tostring(r):find("sandbox", 1, true),
   "sys.exec: an escape fails and names the sandbox [" .. oneline(r) .. "]")
ck(sys.stat(base .. "/gen-escape") == nil, "sys.exec: the escaped file is absent")

-- ---- trusted internals are never wrapped -------------------------------------
local wraps = 0
local real_wrap = jail.wrap
jail.wrap = function(...) wraps = wraps + 1; return real_wrap(...) end
local pr = require("proc").run("echo x > " .. base .. "/trusted.txt")
ck(pr.code == 0 and sys.stat(base .. "/trusted.txt") == "file", "proc.run is not jailed")
local se = sys.exec("git rev-parse --is-inside-work-tree")
ck(se ~= nil, "the global sys.exec runs")
pcall(tools.project_root)
ck(wraps == 0, "proc.run, sys.exec and git probes never reach jail.wrap (got " .. wraps .. ")")
jail.wrap = real_wrap

-- ---- off: the escape works, as before ----------------------------------------
jail.set({ mode = "off" })
r = run("bash", { command = "echo x > ../escape-off" })
ck(tostring(r):find("[exit=0]", 1, true) and sys.stat(base .. "/escape-off") == "file",
   "off: bash writes where it likes [" .. oneline(r) .. "]")

jail.set(nil)
tools.bash_dir = real_bash_dir
sys.rmtree(base)
io.write(string.format("exec_jail: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
