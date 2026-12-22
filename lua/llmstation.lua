-- llmstation.lua -- detect a local LLM Station install and expose its 70+
-- deterministic code-intelligence tools (TreeSitter AST, call graphs, LSP, BM25,
-- refactoring, ...) to boggart over MCP, registered as mcp__llm-station__*.
--
-- It fits boggart's grain: LLM Station already ships an MCP adapter
-- (`llm-station mcp --workspace <ws>`), and boggart already hosts MCP servers
-- (lua/mcphost.lua + src/lmcp.c). So the "wrapper" is thin -- find the binary,
-- hand it to the MCP host -- and entirely best-effort: if LLM Station is not
-- installed, this is dormant and boggart is unchanged. "Use it if the daemon is
-- there."
local M = {}

M.SERVER = "llm-station"

-- Locate the llm-station binary. An installed binary always beats a source
-- build: a source tree accumulates stale build dirs, and a build that predates
-- the current daemon protocol launches and then never answers a ZMQ ping.
-- Source builds are considered only when asked for (kv config.station.dev_builds,
-- or BOGGART_STATION_DEV_BUILDS), for people who develop llm-station. The
-- setting is "on"/"1" for a checkout named llm-station in the home dir, or
-- the checkout's path, since where a developer keeps it is theirs to say.
--
-- Order: an explicit override (env), PATH, the per-user install
-- (.local/opt/llm-station/current/bin and .local/bin under the home dir),
-- Homebrew / system bin dirs, then (dev builds only) the checkout's builds,
-- newest first.
-- -> path, source | nil, why. `source` is env|path|installed|system|dev_build.
-- `opts` injects the environment for tests: home, path_lookup(), system_dirs,
-- dev_builds (true, false or a checkout path), getenv.
M.DEV_BUILDS_KEY = "config.station.dev_builds"

-- The setting's value as the checkout to search: true (the default checkout),
-- a path, or nil when dev builds are off.
local function dev_value(v)
  if v == true or v == "1" or v == "on" then return true end
  if type(v) == "string" and (v:sub(1, 1) == "/" or v:sub(1, 1) == "~" or v:match("^%a:[/\\]")) then return v end
  return nil
end

local function dev_builds_enabled(getenv)
  local e = dev_value(getenv("BOGGART_STATION_DEV_BUILDS"))
  if e then return e end
  local store = type(bog) == "table" and bog.store
  if not (store and store.kv_get) then return nil end
  local ok, v = pcall(store.kv_get, M.DEV_BUILDS_KEY)
  return ok and dev_value(v) or nil
end

local function on_path()
  local ok, r = pcall(sys.exec, "command -v llm-station 2>/dev/null", 5)
  if ok and r and type(r.out) == "string" then
    local p = r.out:gsub("%s+$", "")
    if p ~= "" then return p end
  end
  return nil
end

local function is_file(p) return p and sys.stat(p) == "file" end

function M.locate(opts)
  opts = opts or {}
  local getenv = opts.getenv or os.getenv
  local override = getenv("BOGGART_LLM_STATION") or getenv("LLM_STATION_BIN")
  if override and override ~= "" then
    if is_file(override) then return override, "env" end
  end

  local p = (opts.path_lookup or on_path)()
  if is_file(p) then return p, "path" end

  local home = opts.home or sys.home()
  for _, c in ipairs({
    home .. "/.local/opt/llm-station/current/bin/llm-station",
    home .. "/.local/bin/llm-station",
  }) do
    if is_file(c) then return c, "installed" end
  end
  for _, d in ipairs(opts.system_dirs or { "/opt/homebrew/bin", "/usr/local/bin" }) do
    local c = d .. "/llm-station"
    if is_file(c) then return c, "system" end
  end

  local dev = opts.dev_builds
  if dev == nil then dev = dev_builds_enabled(getenv) else dev = dev_value(dev) end
  if dev then
    local src = dev == true and (home .. "/llm-station") or dev:gsub("^~", home):gsub("[/\\]+$", "")
    -- The NEWEST match wins, not the first: glob order is alphabetical, so
    -- "first" was an old build that no longer spoke the daemon protocol.
    local best, best_t = nil, -1
    for _, g in ipairs({
      src .. "/bin/llm-station",
      src .. "/build*/llm-station",
      src .. "/build*/bin/llm-station",
      src .. "/build*/*/llm-station",
    }) do
      for _, c in ipairs(gold.fs.glob(g)) do
        local kind, mtime = sys.stat(c)
        if kind == "file" and (mtime or 0) > best_t then best, best_t = c, mtime or 0 end
      end
    end
    if best then return best, "dev_build" end
  end
  return nil, "llm-station not installed"
end

-- Compatibility shape: path or nil, plus where it came from.
function M.binary(opts)
  local p, src = M.locate(opts)
  if p then return p, src end
  return nil
end

-- ---- who owns the daemon --------------------------------------------------
-- A workspace daemon may be ours (started by /station start or autostart) or
-- someone else's (another editor or agent session spawned it). Boggart must
-- never stop or restart a daemon it did not start: other clients are using
-- it. Ownership is recorded as the listener pid seen right after our launch,
-- kept in kv so it survives a boggart restart; a pid that no longer matches
-- means the daemon was replaced by someone else.
M.OWNER_KEY_PREFIX = "station.owned_pid."

local function kv(op, k, v)
  local store = type(bog) == "table" and bog.store
  local f = store and store[op]
  if not f then return nil end
  local ok, r = pcall(f, k, v)
  return ok and r or nil
end

-- The kv key must match however the workspace was named ("." vs its path),
-- as llm-station's own registry does (realpath).
local function canon(ws)
  ws = ws or (sys.cwd and sys.cwd()) or "."
  local q = "'" .. tostring(ws):gsub("'", "'\\''") .. "'"
  local ok, r = pcall(sys.exec, "cd " .. q .. " && pwd -P", 5)
  local p = ok and r and type(r.out) == "string" and r.out:gsub("%s+$", "") or ""
  return p ~= "" and p or ws
end

-- The pid listening on a TCP port, or nil. lsof is the portable-enough probe
-- on macOS and Linux; its absence just means "unknown owner".
function M.listener_pid(port)
  local ok, r = pcall(sys.exec, "lsof -nP -t -iTCP:" .. tonumber(port)
    .. " -sTCP:LISTEN 2>/dev/null", 5)
  if not (ok and r and type(r.out) == "string") then return nil end
  return tonumber(r.out:match("(%d+)"))
end

function M.cmdline(pid)
  local ok, r = pcall(sys.exec, "ps -o command= -p " .. tonumber(pid) .. " 2>/dev/null", 5)
  if not (ok and r and type(r.out) == "string") then return nil end
  local c = r.out:gsub("%s+$", "")
  return c ~= "" and c or nil
end

-- The daemon's port for a workspace, from llm-station's own registry.
function M.port(workspace)
  local st = rawget(_G, "station")
  if not (st and st.endpoint) then return nil, "station discovery not built" end
  local ok, ep, port = pcall(st.endpoint, workspace or ".")
  if not ok or not ep then return nil, ok and port or tostring(ep) end
  return port
end

-- -> { port, pid, cmdline, owner = "boggart"|"external"|"none" } | nil, why.
-- "none" means registered but nothing is listening.
function M.daemon(workspace)
  local port, why = M.port(workspace)
  if not port then return nil, why end
  local pid = M.listener_pid(port)
  if not pid then return { port = port, owner = "none" } end
  local mine = tonumber(kv("kv_get", M.OWNER_KEY_PREFIX .. canon(workspace)))
  return { port = port, pid = pid, cmdline = M.cmdline(pid),
           owner = (mine == pid) and "boggart" or "external" }
end

-- Record the daemon now listening for `workspace` as boggart's own.
function M.claim(workspace)
  local port = M.port(workspace)
  local pid = port and M.listener_pid(port)
  if not pid then return nil end
  kv("kv_set", M.OWNER_KEY_PREFIX .. canon(workspace), tostring(pid))
  return pid
end

-- Forget ownership (after we stop it).
function M.release(workspace)
  kv("kv_set", M.OWNER_KEY_PREFIX .. canon(workspace), "")
end

-- Lines for doctor and /station: { {label, value}, ... }.
function M.report(workspace, opts)
  local rows = {}
  local bin, src = M.locate(opts)
  rows[#rows + 1] = { "binary", bin and (bin .. "  (" .. src .. ")") or "llm-station not installed" }
  local d, why = M.daemon(workspace)
  if not d then
    rows[#rows + 1] = { "daemon", tostring(why) }
  elseif d.owner == "none" then
    rows[#rows + 1] = { "daemon", "not running (port " .. d.port .. ")" }
  else
    rows[#rows + 1] = { "daemon", string.format("%s, pid %d, port %d%s",
      d.owner == "boggart" and "Boggart-owned" or "external", d.pid, d.port,
      d.cmdline and ("  " .. d.cmdline) or "") }
  end
  return rows, bin, src, d
end

function M.available() return M.binary() ~= nil end


-- Try to LAUNCH the LLM Station daemon (detached), so it is up for boggart and
-- any other client. Best-effort: the MCP adapter also runs standalone, so this
-- is an optimisation (a persistent, shared daemon), not a requirement. Returns
-- true if the launch command was issued.
function M.launch(workspace)
  local bin = M.binary()
  if not bin then return false, "llm-station binary not found" end
  workspace = workspace or (sys.cwd and sys.cwd()) or "."
  -- Spawned DETACHED (its own session) and unref'd, never through sys.exec:
  -- sys.exec runs the command in a process group it tears down on return, so
  -- `start ... &` launched the daemon and then killed it a moment later -- the
  -- launch "succeeded" and nothing was ever listening. `start` daemonizes and
  -- exits; the daemon it forks inherits the new session and outlives us.
  local ok, uv = pcall(require, "uv")
  if not ok then return false end
  local handle = uv.spawn(bin, {
    args = { "start", "--workspace", workspace },
    detached = true,
    stdio = { nil, nil, nil },
  }, function() end)
  if not handle then return false end
  uv.unref(handle)
  return true
end

-- Connect LLM Station's MCP adapter and register its tools. `workspace` defaults
-- to the current project. Returns the tool-name list, or nil + reason. The MCP
-- host has its own connect timeout, so a binary present but a daemon that will
-- not answer fails cleanly rather than hanging.
function M.attach(workspace)
  if not bog.mcphost then return nil, "MCP host unavailable" end
  local bin = M.binary()
  if not bin then return nil, "llm-station binary not found" end
  workspace = workspace or (sys.cwd and sys.cwd()) or "."
  return bog.mcphost.add{
    name = M.SERVER,
    command = bin,
    args = { "mcp", "--workspace", workspace },
  }
end

-- Best-effort auto-detect at startup: attach quietly when installed, log the
-- outcome, and never raise. No-op (returns false) when LLM Station is absent.
-- If the first attach fails, TRY TO LAUNCH the daemon and attach once more, so
-- boggart brings LLM Station up itself rather than only using an already-running
-- one.
function M.autostart()
  -- Transport rule (docs/station-zmq.md): when the ZMQ client is built and a
  -- daemon answers, station traffic goes over ZMQ and the MCP mount is not
  -- connected. Missing ZMQ degrades to native tools. MCP is selected only
  -- explicitly (BOGGART_STATION_FORCE_MCP=1).
  local okz, stn = pcall(require, "stationlink")
  if os.getenv("BOGGART_STATION_FORCE_MCP") ~= "1" and okz and stn and stn.active and stn.active() then
    bog.log("llm-station: native ZMQ transport active; MCP mount not connected")
    return true
  end
  if os.getenv("BOGGART_STATION_FORCE_MCP") ~= "1" then return false end
  if not M.available() then return false end
  if bog.mcphost and bog.mcphost.conns[M.SERVER] then return true end

  local names, err = M.attach()
  if not names then
    -- couldn't connect: try to start the daemon, give it a moment, retry once
    if M.launch() then
      -- A hard sleep freezes the studio frame loop. Yield a uv timer so
      -- both the swarm scheduler (which treats a bare `1` as "runnable")
      -- and a studio thread keep pumping.
      require("proc").sleep(1)
      names, err = M.attach()
    end
  end

  if names then
    bog.log(string.format("llm-station: connected (%d tools) as mcp__%s__*",
      #names, M.SERVER))
    return true
  end
  bog.log("llm-station: detected but could not connect: " .. tostring(err))
  return false
end

return M
