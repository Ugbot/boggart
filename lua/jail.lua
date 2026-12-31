-- jail.lua -- run the commands the model asks for inside an OS sandbox.
--
-- The permission layer (lua/perm.lua) decides whether a bash command may run
-- by reading its text; it cannot see what the program does once it starts.
-- The jail is the other half: the bash tool and the generated-tool sys.exec
-- are run through `boggart jail` (src/ljail.c), which applies an OS sandbox
-- to the command and everything it starts, so a write outside the workspace
-- or a connection to the network fails in the kernel whatever the text said.
--
-- Those two runners are wrapped, and so is every step of a test run, a verify
-- command among them (lua/testrun/confine.lua): it runs the tests and makefiles
-- the agent has just edited. proc.run is also how trusted internals (git probes)
-- start programs, and those keep the process's full reach, so the wrap is
-- applied by the caller, never inside proc.
--
-- Settings, highest first:
--   jail.set{...}            a front end's choice for this process
--   --sandbox / --sandbox-network on the command line (boggart.sandbox ...)
--   BOGGART_SANDBOX / BOGGART_SANDBOX_NETWORK / BOGGART_SANDBOX_WRITE /
--   BOGGART_SANDBOX_SOCKETS
--   the default: workspace-write + loopback for unattended runs (serve, -p,
--   --headless, build, an extension's own mode) where this build has a jail backend; off otherwise, so
--   an interactive session behaves as it always did.
--
-- Modes: off; workspace-write (the workspace, its git metadata and the temp
-- dirs are writable, nothing else); read-only (nothing is). An explicit mode
-- other than off on a platform without a backend is refused, never silently
-- run unsandboxed. The backend question is sys.caps().jail ("seatbelt" or
-- "landlock"). The one place they differ for this file is loopback: Landlock
-- can only hold TCP to a list of ports (BOGGART_SANDBOX_PORTS, set{ports=}),
-- so on Linux the default network is deny unless ports are given, and an
-- explicit loopback without ports is refused before anything runs.
local M = {}

M.MODES = { off = true, ["workspace-write"] = true, ["read-only"] = true }
M.NETWORKS = { allow = true, loopback = true, deny = true }
-- unattended run modes, where nobody is watching each command. "extension" is a
-- mode an extension registered (lua/modes.lua): a worker, a daemon, a sync job
M.UNATTENDED = { serve = true, oneshot = true, headless = true, build = true, extension = true }

M.override = nil -- set by M.set

-- How strict each mode is. An agent's own sandbox (a spawned child's, a
-- thread's) only ever narrows the process's: the stricter of the two wins.
M.RANK = { off = 0, ["workspace-write"] = 1, ["read-only"] = 2 }
local function stricter(rank, a, b)
  if a == nil then return b end
  if b == nil then return a end
  return (rank[b] or 0) > (rank[a] or 0) and b or a
end
function M.stricter(a, b) return stricter(M.RANK, a, b) end

-- ---- limits: what some work is held to on top of the process's settings --------
-- A limit is { mode =, network = }; one left out is not limited. Limits only
-- ever add up to the strictest of them, so none can loosen another.
--   an agent's own   lua/thread.lua rec.sandbox (spawn{sandbox=}), and what the
--                    work that spawned it was held to
--   a thread's own   its row's meta.sandbox (lua/threadmode.lua)
-- Both are in the invocation context (lua/invoke.lua) of the agent's or the
-- thread's turns, so whatever a turn starts, spawns or leaves behind is under them.
M.NETWORK_RANK = { allow = 0, loopback = 1, deny = 2 }

-- limit(v) -> { mode=, network= } | nil. What cannot be read holds the work to
-- the strictest there is, never to nothing.
function M.limit(v)
  if v == nil then return nil end
  if type(v) == "string" then v = { mode = v } end
  if type(v) ~= "table" then return { mode = "read-only", network = "deny" } end
  local mode, network = v.mode, v.network
  if mode ~= nil and not M.MODES[mode] then mode = "read-only" end
  if network ~= nil and not M.NETWORKS[network] then network = "deny" end
  return { mode = mode, network = network }
end

-- narrow(a, b) -> the strictest of two limits, part by part; nil is none.
function M.narrow(a, b)
  a, b = M.limit(a), M.limit(b)
  if not (a and b) then return a or b end
  return { mode = stricter(M.RANK, a.mode, b.mode), network = stricter(M.NETWORK_RANK, a.network, b.network) }
end

-- The agent running now, or nil for the session's own agent and for code
-- outside any agent.
local function agent_rec()
  local B = rawget(_G, "bog")
  if type(B) ~= "table" or type(B.thread) ~= "table" or type(B.thread.live_recs) ~= "table" then return nil end
  local okc, id = pcall(function() return B.sched and B.sched.current() end)
  return okc and id and B.thread.live_recs[id] or nil
end

-- The thread whose conversation this whole process continues (`--resume` or
-- /resume of a thread's session outside the serve, threadmode.hold_session).
M.thread_id = nil

-- limits() -> the running agent's limit, the thread's; each may be nil.
local function limits()
  local rec = agent_rec()
  local thread, agent
  local okt = pcall(function()
    local invoke = package.loaded.invoke
    if invoke then thread, agent = invoke.sandbox(rec and rec.invocation_context or nil) end
    if M.thread_id then thread = M.narrow(thread, require("threadmode").sandbox_of(M.thread_id)) end
  end)
  if not okt then thread = { mode = "read-only", network = "deny" } end
  if rec then agent = M.narrow(agent, M.narrow(rec.sandbox, rec.sandbox_floor)) end
  return agent, thread
end

-- floor() -> the limit the work running now is under, or nil: what anything it
-- makes that outlives it (a child, a thread, an MCP server) has to be held to.
function M.floor()
  local agent, thread = limits()
  return M.narrow(M.narrow(agent, thread), M.inherited and M.inherited.limit)
end

function M.backend()
  local ok, caps = pcall(sys.caps)
  return ok and type(caps) == "table" and caps.jail or nil
end

-- set{ mode=, network=, write_roots=, ports= } for the rest of this process; nil clears.
function M.set(t) M.override = t end

local function split_paths(s)
  local out = {}
  for p in tostring(s or ""):gmatch("[^:]+") do out[#out + 1] = p end
  return out
end

-- A worker thread (lua/workers.lua) has its own module state and globals: no
-- jail.set, no command-line flags, no agent records, and a run mode of
-- "worker", which is not an unattended one. So it does not resolve anything:
-- its owner sends carry() when it starts the turn, and inherit() makes that
-- the worker's settings. A refusal is carried too, so a setting that cannot
-- be applied runs nothing there either. A job's child process (lua/runjob.lua),
-- whose run mode is "eval", gets its parent's the same way. limit is the part
-- of it that was not the process's own, for what is made over there (floor).
M.inherited = nil
-- own: one more limit, when what is started has its own (a job's thread).
function M.carry(own)
  local s, why = M.settings()
  if not s then return { refused = tostring(why) } end
  s = M.held(s, own, "thread")
  s.limit = M.narrow(M.floor(), own)
  s.guard = M.guard()
  return s
end
function M.inherit(t)
  if type(t) ~= "table" or (t.refused == nil and t.mode == nil) then
    t = { refused = "sandbox: this worker was started without its owner's sandbox settings" }
  end
  M.inherited = t
end

-- held(s, limit, source) -> s, narrowed by a limit. source names who narrowed
-- it ("thread", "agent") when it changed something.
function M.held(s, limit, source)
  limit = M.limit(limit)
  if not limit then return s end
  local mode = M.stricter(s.mode, limit.mode)
  local network = stricter(M.NETWORK_RANK, s.network, limit.network)
  if mode ~= s.mode or network ~= s.network then s.mode, s.network, s.source = mode, network, source end
  -- Landlock cannot state a loopback without its ports: deny is the nearest
  -- policy that is no wider
  if mode ~= "off" and network == "loopback" and #s.ports == 0 and M.backend() == "landlock" then s.network = "deny" end
  return s
end

-- settings() -> { mode=, network=, write_roots=, source= } | nil, why: what a
-- command started now runs under.
function M.settings()
  local s, why = M.process_settings()
  if not s then return nil, why end
  local agent, thread = limits()
  return M.held(M.held(s, thread, "thread"), agent, "agent")
end

-- effective(limit) -> { mode=, network=, source= } | { refused = why }: what
-- work under this limit would run under in this process, for a view.
function M.effective(limit)
  local s, why = M.process_settings()
  if not s then return { refused = why } end
  s = M.held(s, limit, "thread")
  if s.mode ~= "off" and not M.backend() then
    return { mode = s.mode, network = s.network, source = s.source,
      refused = "this platform has no sandbox: commands are refused" }
  end
  return { mode = s.mode, network = s.network, source = s.source }
end

-- at_least(got, want) -> true when got (what another process says its commands
-- run under) is as strict as the limit want.
function M.at_least(got, want)
  want = M.limit(want)
  if not want then return true end
  if type(got) ~= "table" then return false end
  local function holds(rank, g, w) return w == nil or (rank[g] or -1) >= rank[w] end
  return holds(M.RANK, got.mode, want.mode) and holds(M.NETWORK_RANK, got.network, want.network)
end

-- text(s) -> "workspace-write, network loopback" | "off" | "refused: ..."
function M.text(s)
  if type(s) ~= "table" then return "?" end
  if type(s.refused) == "string" then return "refused: " .. s.refused end
  if s.mode == "off" then return "off" end
  return tostring(s.mode) .. (type(s.network) == "string" and ", network " .. s.network or "")
end

-- process_settings() -> the same before any limit.
function M.process_settings()
  local h = M.inherited
  if h then
    if h.refused then return nil, h.refused end
    return { mode = h.mode, network = h.network, write_roots = h.write_roots or {},
      ports = h.ports or {}, sockets = h.sockets or {}, no_sockets = h.no_sockets, source = h.source }
  end
  local o = M.override or {}
  local B = rawget(_G, "boggart") or {}
  local mode, source = o.mode, "set"
  if mode == nil and B.sandbox ~= nil then mode, source = B.sandbox, "--sandbox" end
  if mode == nil and os.getenv("BOGGART_SANDBOX") then mode, source = os.getenv("BOGGART_SANDBOX"), "BOGGART_SANDBOX" end
  local network = o.network or B.sandbox_network or os.getenv("BOGGART_SANDBOX_NETWORK")
  if mode == nil then
    local run_mode = rawget(_G, "bog") and bog.mode or B.mode
    source = "default"
    mode = (M.UNATTENDED[run_mode] and M.backend()) and "workspace-write" or "off"
  end
  if not M.MODES[mode] then
    return nil, string.format("sandbox: unknown mode %q from %s (off, workspace-write or read-only)", tostring(mode), source)
  end
  local ports = {}
  for _, p in ipairs(o.ports or {}) do ports[#ports + 1] = math.tointeger(p) end
  for p in tostring(os.getenv("BOGGART_SANDBOX_PORTS") or ""):gmatch("[^,%s]+") do
    local n = math.tointeger(tonumber(p))
    if not n or n < 1 or n > 65535 then
      return nil, string.format("sandbox: BOGGART_SANDBOX_PORTS has %q, not a port number", p)
    end
    ports[#ports + 1] = n
  end
  local landlock = M.backend() == "landlock"
  if not network then
    -- Landlock holds TCP by port, not address: a loopback with no ports
    -- cannot be stated there, and deny is the nearest policy that is no wider.
    network = (landlock and #ports == 0) and "deny" or "loopback"
  end
  if not M.NETWORKS[network] then
    return nil, string.format("sandbox: unknown network policy %q (allow, loopback or deny)", tostring(network))
  end
  if landlock and network == "loopback" and #ports == 0 and mode ~= "off" then
    return nil, "sandbox: network loopback on Linux needs the TCP ports it may use "
      .. "(BOGGART_SANDBOX_PORTS=8080,5432); Landlock checks ports, not addresses"
  end
  local roots = {}
  for _, r in ipairs(o.write_roots or {}) do roots[#roots + 1] = r end
  for _, r in ipairs(split_paths(os.getenv("BOGGART_SANDBOX_WRITE"))) do roots[#roots + 1] = r end
  local sockets = {}
  for _, p in ipairs(o.sockets or {}) do sockets[#sockets + 1] = p end
  -- "none" is no Unix socket at all, which is what a kernel that cannot tell
  -- one from another by its path (Linux before 7.1) can hold
  local no_sockets = o.no_sockets or os.getenv("BOGGART_SANDBOX_SOCKETS") == "none" or nil
  for _, p in ipairs(no_sockets and {} or split_paths(os.getenv("BOGGART_SANDBOX_SOCKETS"))) do
    if p:sub(1, 1) ~= "/" then
      return nil, string.format("sandbox: BOGGART_SANDBOX_SOCKETS has %q, not an absolute path", p)
    end
    sockets[#sockets + 1] = p
  end
  return { mode = mode, network = network, write_roots = roots, ports = ports, sockets = sockets,
    no_sockets = no_sockets, source = source }
end

local function read_first_line(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local line = f:read("l")
  f:close()
  return line
end

local function join(base, p)
  if p:sub(1, 1) == "/" then return p end
  return (base:gsub("/+$", "")) .. "/" .. p
end

-- A linked worktree keeps its HEAD and index in <common>/worktrees/<name> and
-- its objects and refs in the main repository's .git, both outside the tree.
-- A commit needs to write them; the hooks and config beside them stay
-- read-only, since a hook written there would run outside the jail.
function M.git_roots(root)
  local line = read_first_line(join(root, ".git"))
  local gitdir = line and line:match("^gitdir:%s*(.-)%s*$")
  if not gitdir or gitdir == "" then return {} end
  gitdir = join(root, gitdir)
  local out = { gitdir }
  local common = read_first_line(gitdir .. "/commondir")
  if common and common ~= "" then
    common = join(gitdir, common)
    -- its text is "../..": resolved here, because a name that does not exist
    -- yet (a lock) reaches the sandbox as written, and a ".." never matches
    common = require("uv").fs_realpath(common) or common
    for _, sub in ipairs({ "objects", "refs", "logs", "packed-refs", "packed-refs.lock", "packed-refs.new" }) do
      out[#out + 1] = common .. "/" .. sub
    end
  end
  return out
end

-- guard() -> { hide =, ports = }: what makes a client the owner of a serve, and
-- so what no command is let near in any mode but off. A command that can read
-- the token, or reach a serve that asks for none, can answer its own approvals
-- and lift its own sandbox. hide is the folder a serve keeps its tokens in, a
-- token file kept elsewhere (this serve's, another machine's) and this serve's
-- own socket; ports is the TCP port this serve listens on.
function M.guard()
  if M.inherited then return M.inherited.guard or {} end
  local g = { hide = {}, ports = {} }
  local function hide(p) if type(p) == "string" and p:sub(1, 1) == "/" then g.hide[#g.hide + 1] = p end end
  local home = rawget(_G, "bog") and bog.userdir
  if home then hide(home .. "/serve") end
  local tf = os.getenv("BOGGART_SERVE_TOKEN_FILE")
  hide(tf and tf ~= "" and require("perm").normalise(tf, require("uv").cwd()) or nil)
  if home then
    local okm, list = pcall(function() return (require("machines").load()) end)
    for _, m in pairs(okm and list or {}) do hide(m.token_file) end
  end
  local control = package.loaded.control
  local at = type(control) == "table" and control.listening and control.listening()
  if at then hide(at.socket); g.ports[1] = at.port end
  return g
end
-- The environment of whatever is started: never the token a serve was given in
-- its own. A command the model runs has no use for the pane it is in either,
-- whose token gets it a program run by the server (lua/bmux/codetokens.lua).
M.ENV_DROP = { "BOGGART_SERVE_TOKEN" }
M.ENV_DROP_COMMAND = { "BOGGART_SERVE_TOKEN", "BOGGART_PANE_TOKEN", "BOGGART_AGENT_EVENT_TOKEN" }

-- profile(settings, root) -> the JSON-ready profile for src/ljail.c.
function M.profile(s, root)
  local writes = {}
  if s.mode == "workspace-write" then
    if type(root) == "string" and root ~= "" then
      writes[#writes + 1] = root
      for _, g in ipairs(M.git_roots(root)) do writes[#writes + 1] = g end
    end
    for _, r in ipairs(s.write_roots or {}) do writes[#writes + 1] = r end
  end
  local perm = package.loaded.perm or require("perm")
  local deny = {}
  for i, g in ipairs(perm.SECRETS or {}) do deny[i] = g end
  local prof = {
    write_roots = writes,
    tmp = s.mode == "workspace-write",
    read_deny = deny,
    network = s.network,
  }
  if s.network == "loopback" and s.ports and #s.ports > 0 then prof.ports = s.ports end
  local guard = M.guard()
  prof.hide, prof.deny_ports, prof.env_drop = guard.hide, guard.ports, M.ENV_DROP
  if s.sockets and #s.sockets > 0 then prof.sockets = s.sockets end
  prof.no_sockets = s.no_sockets
  return prof
end

local function exe()
  local uv = require("uv")
  return uv.exepath()
end

-- wrap(spec, root, also) -> spec', info | nil, why
--
-- spec is a proc.start spec: a command string or { cmd = ..., ... }. also lists
-- folders made for this one command, writable in every mode. When the
-- jail is off it comes back as it was and info is nil. When it is on, the
-- command runs as `<boggart> jail --profile <json> -- <shell> <flag> <cmd>`
-- and info is { mode=, network=, root= } for the caller to explain a denial.
function M.wrap(spec, root, also)
  local s, why = M.settings()
  if not s then return nil, why end
  if s.mode == "off" then return spec, nil end
  if not M.backend() then
    return nil, string.format("sandbox: %s was asked for (%s) but this platform has no jail backend; "
      .. "nothing was run. %s", s.mode, s.source,
      M.SWITCH[s.source] or "Use --sandbox off to run commands unsandboxed.")
  end
  local t = type(spec) == "table" and spec or { cmd = spec }
  if type(t.cmd) ~= "string" then return nil, "sandbox: only shell commands can be jailed" end
  local sh, flag = sys.shell()
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  out.cmd = nil
  local prof = M.profile(s, root)
  prof.env_drop = M.ENV_DROP_COMMAND
  -- the jail reads TMPDIR from the command's environment; one of its own there
  -- does not take away the temp dir every other command has
  if prof.tmp and t.env then prof.write_roots[#prof.write_roots + 1] = sys.tmpdir() end
  for _, d in ipairs(also or {}) do prof.write_roots[#prof.write_roots + 1] = d end
  out.argv = { exe(), "jail", "--profile", require("json").encode(prof), "--", sh, flag, t.cmd }
  return out, { mode = s.mode, network = s.network, root = root, source = s.source }
end

-- ---- a per-process policy (MCP servers, agents) -------------------------------
-- policy(sb, root) -> profile, info | nil (no jail) | nil, why
--
-- The bash tool follows the session's mode; a long-running child (an MCP stdio
-- server, a Fleet or spawned agent) can carry its own. sb is nil (the
-- process's settings: a server is shared by every thread), a mode string, or a
-- table of POLICY_KEYS:
--   mode         off | workspace-write (default) | read-only
--   network      allow | loopback | deny (default: the process's)
--   write_roots  absolute paths; when given they replace the workspace
--   tmp          bool; default true only for workspace-write without roots
--   ports        TCP ports loopback allows (required on Linux)
-- A key that is not one of these is refused: a misspelt policy must not run
-- as a weaker one. info is { mode, network, root, label = "mode/network" }.
M.POLICY_KEYS = { mode = true, network = true, write_roots = true, tmp = true, ports = true }

function M.policy(sb, root)
  local s, why = M.process_settings()
  if not s then return nil, why end
  if sb == nil then
    if s.mode == "off" then return nil end
    sb = { mode = s.mode }
  elseif type(sb) == "string" then
    sb = { mode = sb }
  elseif type(sb) ~= "table" then
    return nil, "sandbox: must be a mode (off, workspace-write, read-only) or a table"
  end
  for k in pairs(sb) do
    if not M.POLICY_KEYS[k] then
      return nil, string.format("sandbox: unknown key %q (mode, network, write_roots, tmp, ports)", tostring(k))
    end
  end
  local mode = sb.mode or "workspace-write"
  if not M.MODES[mode] then
    return nil, string.format("sandbox: unknown mode %q (off, workspace-write or read-only)", tostring(mode))
  end
  if mode == "off" then return nil end
  local network = sb.network or s.network
  if not M.NETWORKS[network] then
    return nil, string.format("sandbox: unknown network policy %q (allow, loopback or deny)", tostring(network))
  end
  if not M.backend() then
    return nil, string.format("sandbox: %s was asked for but this platform has no jail backend; nothing was run", mode)
  end
  local ports = {}
  for _, p in ipairs(sb.ports or s.ports or {}) do
    local n = math.tointeger(p)
    if not n or n < 1 or n > 65535 then return nil, "sandbox: ports must be numbers 1..65535" end
    ports[#ports + 1] = n
  end
  if network == "loopback" and #ports == 0 and M.backend() == "landlock" then
    return nil, "sandbox: network loopback on Linux needs the TCP ports it may use; Landlock checks ports, not addresses"
  end
  if sb.write_roots ~= nil and type(sb.write_roots) ~= "table" then
    return nil, "sandbox: write_roots must be a list of absolute paths"
  end
  local prof = M.profile({ mode = mode, network = network,
    write_roots = sb.write_roots == nil and s.write_roots or {}, ports = ports,
    sockets = s.sockets, no_sockets = s.no_sockets },
    sb.write_roots == nil and root or nil)
  if sb.write_roots ~= nil then
    for _, r in ipairs(sb.write_roots) do
      if type(r) ~= "string" or r:sub(1, 1) ~= "/" then
        return nil, string.format("sandbox: write root %q is not an absolute path", tostring(r))
      end
      prof.write_roots[#prof.write_roots + 1] = r
    end
    prof.tmp = false
  end
  if mode == "read-only" then prof.write_roots = {} end
  if type(sb.tmp) == "boolean" then prof.tmp = sb.tmp end
  return prof, { mode = mode, network = network, root = root, label = mode .. "/" .. network }
end

-- argv(profile, argv) -> the argv that runs argv inside profile.
function M.argv(prof, argv)
  local out = { exe(), "jail", "--profile", require("json").encode(prof), "--" }
  for _, a in ipairs(argv) do out[#out + 1] = tostring(a) end
  return out
end

-- in_temp(path) -> true when path is under a temp dir workspace-write always
-- leaves writable (TMPDIR, /tmp, macOS's per-user /var/folders dirs). A write
-- there is never refused, so a check that "outside the workspace" fails is
-- meaningless for such a path: the jail tests ask this to skip, not to fail,
-- when their build tree sits in a temp dir.
function M.in_temp(path)
  path = tostring(path or "")
  local function under(dir)
    dir = dir:gsub("/+$", "")
    return dir ~= "" and (path == dir or path:sub(1, #dir + 1) == dir .. "/")
  end
  local t = os.getenv("TMPDIR")
  if t and t ~= "" and (under(t) or under("/private" .. t)) then return true end
  for _, d in ipairs({ "/tmp", "/private/tmp", "/var/folders", "/private/var/folders" }) do
    if under(d) then return true end
  end
  return false
end

-- What a denial looks like to the program: EPERM from Seatbelt, EACCES from
-- Landlock and the Linux network filter.
function M.denied(out)
  if type(out) ~= "string" then return false end
  if out:find("Operation not permitted", 1, true) then return true end
  return M.backend() == "landlock" and out:find("Permission denied", 1, true) ~= nil
end

-- network_note(info, out) -> the line a failed command's result carries when
-- the network policy may be why, or nil. A refused connection does not say who
-- refused it, so this names a possible cause and is not a denial.
M.NETWORK_FAILURES = { "failed to connect", "couldn't connect", "could not connect", "connection refused",
  "could not resolve", "couldn't resolve", "temporary failure in name resolution",
  "name or service not known", "nodename nor servname", "network is unreachable", "enotfound",
  "econnrefused", "eai_again", "failed to lookup address", "no such host" }
function M.network_note(info, out)
  if not info or info.network == "allow" or type(out) ~= "string" then return nil end
  local low = out:lower()
  for _, s in ipairs(M.NETWORK_FAILURES) do
    if low:find(s, 1, true) then
      return string.format("sandbox (%s, network %s): %s, which may be why this could not connect; %s",
        info.mode, info.network, info.network == "deny" and "commands have no network"
          or "commands reach this machine only", M.SWITCH[info.source]
          or "the person running this can change it with --sandbox-network or BOGGART_SANDBOX_NETWORK.")
    end
  end
  return nil
end

-- How the person allows more when the limit is not the process's.
M.SWITCH = {
  thread = "This is the thread's own limit: a person can drop it with `boggart thread mode ID --sandbox process`.",
  agent = "This is the limit this agent was started with.",
}

-- The line a tool result carries when the jail refused something, so the
-- model knows it was the sandbox and not the command, and does not retry it.
function M.explain(info)
  local where = info.mode == "read-only" and "nothing may be written"
    or ("writes are limited to " .. tostring(info.root or "the workspace") .. " and the temp dir")
  local reads = M.backend() == "landlock" and "network beyond the policy is refused too."
    or "reads of credential files, network beyond the policy and Unix sockets outside the workspace are refused too."
  return string.format("sandbox (%s, network %s) refused an operation: %s; %s %s",
    info.mode, info.network, where, reads, M.SWITCH[info.source]
      or "The person running this can allow more with BOGGART_SANDBOX_WRITE=/folder, "
        .. "BOGGART_SANDBOX_SOCKETS=/socket, --sandbox-network (or BOGGART_SANDBOX_PORTS) or --sandbox.")
end

-- denial(info, r) -> the line above, true | the network note | nil: what the
-- jail has to say about a finished command, given its proc result.
function M.denial(info, r)
  if not info or r.code == 0 then return nil end
  if M.denied(r.out) then return M.explain(info), true end
  return M.network_note(info, r.out)
end

return M
