-- service.lua -- `boggart service install|status|uninstall` (BMUX-218): run
-- `boggart serve` as a per-user background service, a launchd user agent on
-- macOS and a systemd user unit on Linux.
--
-- The unit runs `boggart serve --host H --port P` with a fixed home
-- (BOGGART_HOME) and a fixed token kept in a file (BOGGART_SERVE_TOKEN_FILE,
-- <home>/serve/service.token, 0600 in a 0700 directory), so a client can
-- reach the same listener with the same token across restarts and reboots.
-- The token itself is never written into the unit, the command line or the
-- output. The serve drains on SIGTERM (BSWARM-55); both units give it 40 s.
--
--   boggart service install [--port N] [--host ADDR] [--home DIR] [--name NAME]
--                           [--bin PATH] [--dry-run] [--no-load] [--platform macos|linux]
--   boggart service status  [--name NAME] [--json] [--platform ...]
--   boggart service uninstall [--name NAME] [--purge-token] [--dry-run] [--platform ...]
--
-- --dry-run prints the unit and changes nothing. --no-load writes the files
-- but does not ask launchctl/systemctl to start it. BOGGART_LAUNCHCTL and
-- BOGGART_SYSTEMCTL name other binaries (tests use stand-ins; nothing in the
-- test suite talks to the real service managers).
local json = require("json")
local uv = require("uv")
local M = {}

M.DEFAULT_PORT = 7733
M.DEFAULT_HOST = "127.0.0.1"
M.STOP_GRACE_S = 40

M.USAGE = [[
usage: boggart service <install|status|uninstall> [options]

  install     write and load a user service that runs `boggart serve`
              (a launchd agent on macOS, a systemd user unit on Linux)
                --port N        fixed port (default 7733)
                --host ADDR     bind address (default 127.0.0.1)
                --home DIR      fixed BOGGART_HOME (default: this one)
                --name NAME     a second service beside the default one
                --bin PATH      the boggart binary to run (default: this one)
                --dry-run       print the unit; change nothing
                --no-load       write the files; do not start it
  status      installed? loaded? answering on its port? (--json)
  uninstall   stop it and remove the unit (--purge-token also deletes the
              token file; --dry-run says what it would do)

  --platform macos|linux   pick the unit format (default: this system)

The token lives in <home>/serve/service.token (0600); clients read it from
there or from the serve's <port>.token beside it.
]]

-- ---- small helpers -------------------------------------------------------------
local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end

local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function exists(path) return sys.stat(path) ~= nil end

local function platform(o)
  if o.platform then return o.platform end
  local okn, u = pcall(uv.os_uname)
  local name = okn and type(u) == "table" and u.sysname or ""
  if name == "Darwin" then return "macos" end
  if name == "Linux" then return "linux" end
  return nil
end

local function user_home()
  local h = os.getenv("HOME")
  if not h or h == "" then return nil end
  return h
end

local function uid()
  local oku, id = pcall(uv.getuid)
  if oku and id then return id end
  local p = io.popen("id -u"); local s = p and p:read("l"); if p then p:close() end
  return tonumber(s) or 0
end

local function abs(p)
  if type(p) ~= "string" or p == "" then return nil end
  if p:sub(1, 1) == "/" then return p end
  return uv.cwd() .. "/" .. p
end

-- run a command -> exit code, output (stdout+stderr)
local function run(argv)
  local parts = {}
  for i, a in ipairs(argv) do parts[i] = shq(a) end
  local p = io.popen(table.concat(parts, " ") .. " 2>&1; echo \"::$?\"")
  if not p then return 127, "" end
  local s = p:read("a"); p:close()
  local body, code = s:match("^(.-)::(%d+)%s*$")
  return tonumber(code) or 1, body or s
end

local function launchctl() return os.getenv("BOGGART_LAUNCHCTL") or "launchctl" end
local function systemctl() return os.getenv("BOGGART_SYSTEMCTL") or "systemctl" end

-- The PATH a unit gets: the installing shell's, since that is where git, gh and
-- the agents' tools were found, but only its absolute directories, each once. A
-- relative or empty entry would mean the service's own working directory.
local function unit_path(path)
  local out, seen = {}, {}
  for d in tostring(path or ""):gmatch("[^:]+") do
    if d:sub(1, 1) == "/" and not seen[d] then seen[d] = true; out[#out + 1] = d end
  end
  return #out > 0 and table.concat(out, ":") or "/usr/bin:/bin:/usr/sbin:/sbin"
end

-- ---- the service's description ---------------------------------------------------
-- spec(o) -> {platform, name, label, unit_path, bin, host, port, home, token_file, log, path_env} | nil, why
function M.spec(o)
  local plat = platform(o)
  if plat ~= "macos" and plat ~= "linux" then
    return nil, "service: only macOS (launchd) and Linux (systemd) are supported; --platform macos|linux"
  end
  local name = o.name
  if name ~= nil and (type(name) ~= "string" or not name:match("^[%w][%w%-]*$") or #name > 40) then
    return nil, "service: --name must be letters, digits and dashes"
  end
  local home = user_home()
  if not home then return nil, "service: HOME is not set" end
  local port = math.tointeger(tonumber(o.port or M.DEFAULT_PORT))
  if not port or port < 1 or port > 65535 then return nil, "service: --port must be 1..65535" end
  local host = o.host or M.DEFAULT_HOST
  if not host:match("^[%w%.:%-]+$") then return nil, "service: --host must be an address" end
  local bhome = abs(o.home or bog.userdir)
  if not bhome then return nil, "service: no BOGGART_HOME; pass --home DIR" end
  local bin = abs(o.bin) or (uv.exepath and uv.exepath())
  if not bin then return nil, "service: cannot tell where the boggart binary is; pass --bin PATH" end
  for _, v in ipairs({ bhome, bin, os.getenv("PATH") or "" }) do
    if v:find("[%c]") then return nil, "service: paths with control characters cannot go in a unit" end
  end
  local s = { platform = plat, name = name, host = host, port = port, home = bhome, bin = bin,
    token_file = bhome .. "/serve/service" .. (name and ("-" .. name) or "") .. ".token",
    path_env = unit_path(os.getenv("PATH")) }
  if plat == "macos" then
    s.label = "boggart.serve" .. (name and ("." .. name) or "")
    s.unit_path = home .. "/Library/LaunchAgents/" .. s.label .. ".plist"
    s.log = bhome .. "/logs/serve" .. (name and ("-" .. name) or "") .. ".log"   -- systemd keeps the journal
  else
    s.label = "boggart-serve" .. (name and ("-" .. name) or "") .. ".service"
    local cfg = os.getenv("XDG_CONFIG_HOME")
    if not cfg or cfg:sub(1, 1) ~= "/" then cfg = home .. "/.config" end
    s.unit_path = cfg .. "/systemd/user/" .. s.label
  end
  return s
end

-- the facts status needs, kept in the unit as a comment. An XML comment may
-- not hold "--", so the second dash of a pair is its JSON escape: the decoder
-- gives the same path back.
local function marker(s)
  return (json.encode({ host = s.host, port = s.port, home = s.home, token_file = s.token_file, log = s.log })
    :gsub("%-%-", "-\\u002d"))
end

local function xml(v)
  return (tostring(v):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local function plist(s)
  local args = { s.bin, "serve", "--host", s.host, "--port", tostring(s.port) }
  local a = {}
  for i, v in ipairs(args) do a[i] = "    <string>" .. xml(v) .. "</string>" end
  local env = { { "BOGGART_HOME", s.home }, { "BOGGART_SERVE_TOKEN_FILE", s.token_file },
    { "BOGGART_SERVE_RESUME_ON_START", "1" }, { "PATH", s.path_env } }
  local e = {}
  for _, kv in ipairs(env) do
    e[#e + 1] = "    <key>" .. xml(kv[1]) .. "</key>\n    <string>" .. xml(kv[2]) .. "</string>"
  end
  return table.concat({
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    "<!-- boggart-service " .. xml(marker(s)) .. " -->",
    '<plist version="1.0">',
    "<dict>",
    "  <key>Label</key>",
    "  <string>" .. xml(s.label) .. "</string>",
    "  <key>ProgramArguments</key>",
    "  <array>",
    table.concat(a, "\n"),
    "  </array>",
    "  <key>EnvironmentVariables</key>",
    "  <dict>",
    table.concat(e, "\n"),
    "  </dict>",
    "  <key>WorkingDirectory</key>",
    "  <string>" .. xml(s.home) .. "</string>",
    "  <key>RunAtLoad</key>",
    "  <true/>",
    "  <key>KeepAlive</key>",
    "  <dict>",
    "    <key>SuccessfulExit</key>",
    "    <false/>",
    "  </dict>",
    "  <key>ProcessType</key>",
    "  <string>Background</string>",
    "  <key>ExitTimeOut</key>",
    "  <integer>" .. M.STOP_GRACE_S .. "</integer>",
    "  <key>Umask</key>",
    "  <integer>63</integer>",
    "  <key>StandardOutPath</key>",
    "  <string>" .. xml(s.log) .. "</string>",
    "  <key>StandardErrorPath</key>",
    "  <string>" .. xml(s.log) .. "</string>",
    "</dict>",
    "</plist>",
    "",
  }, "\n")
end

-- systemd quoting: one double-quoted word, \ and " escaped, % doubled
local function sdq(v) return '"' .. tostring(v):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("%%", "%%%%") .. '"' end

-- the same for an argument in a command line, where systemd also expands $VAR.
-- Not for the program itself: that path is taken without expansion, so a
-- doubled $ would name another file.
local function xdq(v) return (sdq(v):gsub("%$", "$$")) end

local function unitfile(s)
  return table.concat({
    "# boggart-service " .. marker(s),
    "[Unit]",
    "Description=Boggart serve on " .. s.host .. ":" .. s.port,
    "After=network.target",
    "",
    "[Service]",
    "Type=simple",
    "ExecStart=" .. table.concat({ sdq(s.bin), "serve", "--host", xdq(s.host), "--port", tostring(s.port) }, " "),
    "Environment=" .. sdq("BOGGART_HOME=" .. s.home),
    "Environment=" .. sdq("BOGGART_SERVE_TOKEN_FILE=" .. s.token_file),
    -- a restart continues the threads its drain cut off (BSWARM-55)
    "Environment=" .. sdq("BOGGART_SERVE_RESUME_ON_START=1"),
    "Environment=" .. sdq("PATH=" .. s.path_env),
    -- WorkingDirectory takes the path as is (no quoting); % is still a specifier
    "WorkingDirectory=" .. s.home:gsub("%%", "%%%%"),
    "Restart=on-failure",
    "RestartSec=5",
    "KillSignal=SIGTERM",
    "TimeoutStopSec=" .. M.STOP_GRACE_S,
    "UMask=0077",
    "",
    "[Install]",
    "WantedBy=default.target",
    "",
  }, "\n")
end

function M.render(s) return s.platform == "macos" and plist(s) or unitfile(s) end

-- ---- the token -------------------------------------------------------------------
local function new_token()
  if serve and serve.token then return serve.token(24) end
  local f = io.open("/dev/urandom", "rb")
  if not f then return nil end
  local b = f:read(24); f:close()
  return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function ensure_dir(d)
  pcall(sys.mkdir_p, d)
  pcall(sys.chmod, d, 448)               -- 0700
  return sys.stat(d) == "dir"
end

local function ensure_token(path)
  local cur = read(path)
  if cur and cur:match("%S") then pcall(sys.chmod, path, 384); return true, false end
  local tok = new_token()
  if not tok then return nil, "no entropy source for a token" end
  local tmp = path .. ".tmp"
  os.remove(tmp)
  local f = io.open(tmp, "w")
  if not f then return nil, "cannot write " .. tmp end
  pcall(sys.chmod, tmp, 384)             -- 0600 before the token is written
  f:write(tok, "\n"); f:close()
  local okr, why = os.rename(tmp, path)
  if not okr then return nil, tostring(why) end
  return true, true
end

-- ---- service manager calls ---------------------------------------------------------
local function load(s)
  if s.platform == "macos" then
    local dom = "gui/" .. uid()
    run({ launchctl(), "bootout", dom .. "/" .. s.label })   -- a reinstall replaces it
    local code, out = run({ launchctl(), "bootstrap", dom, s.unit_path })
    if code ~= 0 then return nil, "launchctl bootstrap: " .. out:gsub("%s+$", "") end
    return true
  end
  local c1, o1 = run({ systemctl(), "--user", "daemon-reload" })
  if c1 ~= 0 then return nil, "systemctl --user daemon-reload: " .. o1:gsub("%s+$", "") end
  -- not `enable --now`: it exits 0 when the unit could not start, and leaves a
  -- serve that is already running as it was, on its old port
  for _, verb in ipairs({ "enable", "restart" }) do
    local c, o = run({ systemctl(), "--user", verb, s.label })
    if c ~= 0 then return nil, "systemctl --user " .. verb .. ": " .. o:gsub("%s+$", "") end
  end
  return true
end

local function unload(s)
  if s.platform == "macos" then
    local code, out = run({ launchctl(), "bootout", "gui/" .. uid() .. "/" .. s.label })
    return code == 0, out
  end
  local code, out = run({ systemctl(), "--user", "disable", "--now", s.label })
  run({ systemctl(), "--user", "daemon-reload" })
  return code == 0, out
end

local function loaded(s)
  if s.platform == "macos" then
    local code = run({ launchctl(), "print", "gui/" .. uid() .. "/" .. s.label })
    return code == 0
  end
  local code, out = run({ systemctl(), "--user", "is-active", s.label })
  return code == 0 and out:match("^%s*active") ~= nil
end

-- does a serve answer GET /health on host:port with the token? -> bool, status
local function answering(host, port, token)
  local tc = require("threadcli")
  local status
  local sched = bog.sched or require("sched")
  bog.sched = sched
  local id = "service:health:" .. tostring(uv.hrtime())
  sched.add(id, coroutine.create(function()
    local conn = tc.new_conn({ tcp = { host = host == "0.0.0.0" and "127.0.0.1" or host, port = port }, token = token })
    status = conn:call("GET", "/health", nil, 2000)
  end))
  sched.run({ should_stop = function() return sched.by_id[id] == nil end })
  return status == 200, status
end

-- ---- commands ----------------------------------------------------------------------
function M.install(o)
  local s, why = M.spec(o)
  if not s then return why, 2 end
  if s.platform == "linux" and s.bin:find("[\"'\\]") then
    return "service: systemd runs no program whose path has a quote or a backslash (" .. s.bin .. "); pass another with --bin", 2
  end
  local text = M.render(s)
  if o["dry-run"] then
    local note = string.format("# dry run: would write %s, keep the token in %s (0600) and %s",
      s.unit_path, s.token_file, o["no-load"] and "not load it" or
      (s.platform == "macos" and "load it with launchctl bootstrap gui/" .. uid()
        or "enable and start it with systemctl --user enable, restart " .. s.label))
    io.stderr:write(note, "\n")
    return text:gsub("\n$", ""), 0
  end
  if not ensure_dir(s.home) or not ensure_dir(s.home .. "/serve") or not ensure_dir(s.home .. "/logs") then
    return "service: cannot create " .. s.home .. " (0700)", 1
  end
  local okt, terr = ensure_token(s.token_file)
  if not okt then return "service: token: " .. tostring(terr), 1 end
  local dir = s.unit_path:match("^(.*)/[^/]+$")
  pcall(sys.mkdir_p, dir)
  local f = io.open(s.unit_path, "w")
  if not f then return "service: cannot write " .. s.unit_path, 1 end
  f:write(text); f:close()
  pcall(sys.chmod, s.unit_path, 420)     -- 0644: it holds no secret
  local lines = { "installed " .. s.label .. " at " .. s.unit_path,
    "  serve: http://" .. s.host .. ":" .. s.port .. " (BOGGART_HOME=" .. s.home .. ")",
    "  token: " .. s.token_file, "  log:   " .. (s.log or "journalctl --user -u " .. s.label) }
  if not o["no-load"] then
    local okl, lerr = load(s)
    if not okl then
      lines[#lines + 1] = "  not started: " .. tostring(lerr)
      return table.concat(lines, "\n"), 1
    end
    lines[#lines + 1] = "  started (" .. (s.platform == "macos" and "launchd" or "systemd --user") .. ")"
  else
    lines[#lines + 1] = "  not started (--no-load)"
  end
  lines[#lines + 1] = string.format("  connect: boggart thread --url http://%s:%d --token \"$(cat %s)\" list",
    s.host == "0.0.0.0" and "127.0.0.1" or s.host, s.port, s.token_file)
  return table.concat(lines, "\n"), 0
end

-- what the unit says about itself
local function installed_facts(s)
  local text = read(s.unit_path)
  if not text then return nil end
  local raw = text:match("boggart%-service (%b{})")
  if raw then raw = raw:gsub("&quot;", '"'):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&") end
  local okj, f = pcall(json.decode, raw or "")
  return okj and type(f) == "table" and f or {}
end

function M.status(o)
  local s, why = M.spec(o)
  if not s then return why, 2 end
  local f = installed_facts(s)
  local st = { label = s.label, unit = s.unit_path, platform = s.platform, installed = f ~= nil,
    loaded = false, running = false }
  if f then
    st.host, st.port, st.home, st.token_file, st.log = f.host, f.port, f.home, f.token_file, f.log
    st.loaded = loaded(s)
    local tok = type(f.token_file) == "string" and read(f.token_file)
    tok = tok and tok:match("^%s*(%S+)")
    if tok and f.port then
      local okh, code = answering(f.host or "127.0.0.1", math.tointeger(f.port), tok)
      st.running = okh
      st.health = code
    end
  end
  if o.json then return json.encode(st), 0 end
  if not f then return s.label .. ": not installed (" .. s.unit_path .. ")", 0 end
  return table.concat({
    s.label .. ": installed at " .. s.unit_path,
    "  loaded:  " .. (st.loaded and "yes" or "no"),
    "  running: " .. (st.running and ("yes, answering on http://" .. tostring(st.host) .. ":" .. tostring(st.port))
      or "no answer on http://" .. tostring(st.host) .. ":" .. tostring(st.port)),
    "  home:    " .. tostring(st.home),
    "  token:   " .. tostring(st.token_file),
  }, "\n"), 0
end

function M.uninstall(o)
  local s, why = M.spec(o)
  if not s then return why, 2 end
  local f = installed_facts(s)
  if not f then return s.label .. ": not installed (" .. s.unit_path .. ")", 0 end
  if o["dry-run"] then
    return string.format("dry run: would stop %s, remove %s%s", s.label, s.unit_path,
      o["purge-token"] and (" and " .. tostring(f.token_file)) or ""), 0
  end
  local lines = {}
  local oku, uout = unload(s)
  lines[#lines + 1] = oku and ("stopped " .. s.label)
    or ("not loaded (or already stopped): " .. tostring(uout):gsub("%s+$", ""))
  local okr, rerr = os.remove(s.unit_path)
  if not okr then return "service: cannot remove " .. s.unit_path .. ": " .. tostring(rerr), 1 end
  lines[#lines + 1] = "removed " .. s.unit_path
  if o["purge-token"] and type(f.token_file) == "string" and f.token_file:match("/serve/service[%w%-]*%.token$") then
    os.remove(f.token_file)
    lines[#lines + 1] = "removed " .. f.token_file
  elseif type(f.token_file) == "string" then
    lines[#lines + 1] = "kept " .. f.token_file .. " (--purge-token removes it)"
  end
  return table.concat(lines, "\n"), 0
end

local VALUE = { port = true, host = true, home = true, name = true, bin = true, platform = true }
local FLAG = { ["dry-run"] = true, ["no-load"] = true, json = true, ["purge-token"] = true, help = true }

function M.parse(args)
  local o, pos = {}, {}
  local i = 1
  while i <= #args do
    local a = args[i]
    local name, inline = a:match("^%-%-([%w%-]+)=(.*)$")
    if not name then name = a:match("^%-%-([%w%-]+)$") end
    if a == "-h" then name = "help" end
    if name and VALUE[name] then
      local v = inline
      if v == nil then i = i + 1; v = args[i] end
      if v == nil then return nil, "--" .. name .. " needs a value" end
      o[name] = v
    elseif name and FLAG[name] then
      if inline ~= nil then return nil, "--" .. name .. " takes no value" end
      o[name] = true
    elseif a:sub(1, 1) == "-" then
      return nil, "unknown option " .. a
    else
      pos[#pos + 1] = a
    end
    i = i + 1
  end
  if o.platform and o.platform ~= "macos" and o.platform ~= "linux" then
    return nil, "--platform must be macos or linux"
  end
  return o, pos
end

-- cli(args) -> text, exit code (0 ok, 1 failed, 2 usage)
function M.cli(args)
  local o, pos = M.parse(args or {})
  if not o then return "service: " .. tostring(pos) .. "\n" .. M.USAGE, 2 end
  local verb = pos[1]
  if o.help or verb == "help" then return M.USAGE, 0 end
  if verb == "install" then return M.install(o)
  elseif verb == "status" then return M.status(o)
  elseif verb == "uninstall" or verb == "remove" then return M.uninstall(o) end
  return "service: " .. (verb and ("unknown command " .. verb) or "a command is required") .. "\n" .. M.USAGE, 2
end

return M
