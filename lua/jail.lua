-- jail.lua -- run the commands the model asks for inside an OS sandbox.
--
-- The permission layer (lua/perm.lua) decides whether a bash command may run
-- by reading its text; it cannot see what the program does once it starts.
-- The jail is the other half: the bash tool and the generated-tool sys.exec
-- are run through `boggart jail` (src/ljail.c), which applies an OS sandbox
-- to the command and everything it starts, so a write outside the workspace
-- or a connection to the network fails in the kernel whatever the text said.
--
-- Only those two runners are wrapped. proc.run is also how trusted internals
-- (git probes, the test runner, MCP stdio) start programs, and those must keep
-- the agent's full reach, so the wrap is applied by the caller, never inside
-- proc.
--
-- Settings, highest first:
--   jail.set{...}            a front end's choice for this process
--   --sandbox / --sandbox-network on the command line (boggart.sandbox ...)
--   BOGGART_SANDBOX / BOGGART_SANDBOX_NETWORK / BOGGART_SANDBOX_WRITE
--   the default: workspace-write + loopback for unattended runs (serve, -p,
--   --headless) where this build has a jail backend; off otherwise, so an
--   interactive session behaves as it always did.
--
-- Modes: off; workspace-write (the workspace, its git metadata and the temp
-- dirs are writable, nothing else); read-only (nothing is). An explicit mode
-- other than off on a platform without a backend is refused, never silently
-- run unsandboxed. The backend question is sys.caps().jail, so this file has
-- no OS branches: Linux (Landlock) arrives by the C side answering it.
local M = {}

M.MODES = { off = true, ["workspace-write"] = true, ["read-only"] = true }
M.NETWORKS = { allow = true, loopback = true, deny = true }
-- unattended run modes, where nobody is watching each command
M.UNATTENDED = { serve = true, oneshot = true, headless = true }

M.override = nil -- set by M.set

function M.backend()
  local ok, caps = pcall(sys.caps)
  return ok and type(caps) == "table" and caps.jail or nil
end

-- set{ mode=, network=, write_roots= } for the rest of this process; nil clears.
function M.set(t) M.override = t end

local function split_paths(s)
  local out = {}
  for p in tostring(s or ""):gmatch("[^:]+") do out[#out + 1] = p end
  return out
end

-- settings() -> { mode=, network=, write_roots=, source= } | nil, why
function M.settings()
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
  network = network or "loopback"
  if not M.NETWORKS[network] then
    return nil, string.format("sandbox: unknown network policy %q (allow, loopback or deny)", tostring(network))
  end
  local roots = {}
  for _, r in ipairs(o.write_roots or {}) do roots[#roots + 1] = r end
  for _, r in ipairs(split_paths(os.getenv("BOGGART_SANDBOX_WRITE"))) do roots[#roots + 1] = r end
  return { mode = mode, network = network, write_roots = roots, source = source }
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
    for _, sub in ipairs({ "objects", "refs", "logs", "packed-refs", "packed-refs.lock" }) do
      out[#out + 1] = common .. "/" .. sub
    end
  end
  return out
end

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
  return {
    write_roots = writes,
    tmp = s.mode == "workspace-write",
    read_deny = deny,
    network = s.network,
  }
end

local function exe()
  local uv = require("uv")
  return uv.exepath()
end

-- wrap(spec, root) -> spec', info | nil, why
--
-- spec is a proc.start spec: a command string or { cmd = ..., ... }. When the
-- jail is off it comes back as it was and info is nil. When it is on, the
-- command runs as `<boggart> jail --profile <json> -- <shell> <flag> <cmd>`
-- and info is { mode=, network=, root= } for the caller to explain a denial.
function M.wrap(spec, root)
  local s, why = M.settings()
  if not s then return nil, why end
  if s.mode == "off" then return spec, nil end
  if not M.backend() then
    return nil, string.format("sandbox: %s was asked for (%s) but this platform has no jail backend; "
      .. "nothing was run. Use --sandbox off to run commands unsandboxed.", s.mode, s.source)
  end
  local t = type(spec) == "table" and spec or { cmd = spec }
  if type(t.cmd) ~= "string" then return nil, "sandbox: only shell commands can be jailed" end
  local sh, flag = sys.shell()
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  out.cmd = nil
  out.argv = { exe(), "jail", "--profile", require("json").encode(M.profile(s, root)), "--", sh, flag, t.cmd }
  return out, { mode = s.mode, network = s.network, root = root }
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

-- What a Seatbelt (or Landlock) denial looks like to the program: EPERM.
function M.denied(out)
  return type(out) == "string" and out:find("Operation not permitted", 1, true) ~= nil
end

-- The line a tool result carries when the jail refused something, so the
-- model knows it was the sandbox and not the command, and does not retry it.
function M.explain(info)
  local where = info.mode == "read-only" and "nothing may be written"
    or ("writes are limited to " .. tostring(info.root or "the workspace") .. " and the temp dir")
  return string.format("sandbox (%s, network %s) refused an operation: %s; "
    .. "reads of credential files and network beyond the policy are refused too.",
    info.mode, info.network, where)
end

return M
