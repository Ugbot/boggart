-- mcpconfig.lua -- which MCP servers this process may connect, and from where
-- (BPROJ-11, BPROJ-12, BMUX-224). Pure configuration: it reads files and the
-- kv store and decides; lua/mcphost.lua connects what it says to.
--
-- Sources, highest precedence first. The first source to name a server wins;
-- a later one with the same name is listed as shadowed.
--
--   overlay   ~/.boggart/lua/mcp_servers.lua (a Lua array of specs): the
--             user's own, used as written
--   api       servers added by `/api import <mcp recipe>` (lua/apiproviders.lua,
--             the store's api_mcp table), used as written
--   project   <root>/.mcp.json, the repository's: a file in a clone naming a
--             command is code execution, so each server needs a one-time
--             approval per (root, name, sha256 of its spec); a changed spec
--             asks again, and nothing unapproved ever spawns (BPROJ-12)
--   claude-project  ~/.claude.json projects[<root>].mcpServers
--   claude    ~/.claude.json mcpServers (user scope)
--   plugin    installed Claude Code plugins (~/.claude/plugins/
--             installed_plugins.json): <installPath>/.mcp.json, and the
--             mcpServers of <installPath>/.claude-plugin/plugin.json; a plugin
--             disabled in ~/.claude/settings.json enabledPlugins is skipped
--
-- Claude's format is translated: stdio {command,args,env}, http {url,
-- headers} and the legacy sse {url, headers} (src/lmcp.c speaks all three).
-- ${VAR} and ${VAR:-default} expand from the environment,
-- ${CLAUDE_PLUGIN_ROOT} to the plugin's directory. A ${NAME} that the
-- credential store holds as a secret is left for src/lmcp.c to substitute in
-- env values and header lines, so the value never enters Lua (BMUX-224); a
-- secret anywhere else is refused, and an unset variable with no default
-- skips the server and names the variable, never a value.
--
-- Settings (`boggart config set KEY V`, kv config.<key>; BOGGART_MCP_IMPORT
-- overrides mcp.import):
--   mcp.import             on | off: off reads only the overlay
--   mcp.exclude            comma-separated server names never connected
--   mcp.connect_timeout_s  the deadline of one server's connect (default 5)
--   mcp.lazy               on | off | auto (default): offer a server's cached
--                          tools and connect it on first use; auto = one-shot
--                          runs only (BOGGART_MCP_LAZY overrides; mcphost.lua)
--
-- An http server that answers 401 is signed in to with `boggart mcp auth
-- NAME` (lua/mcpoauth.lua, BBONE-151); its token is then sent on every
-- connect and refreshed before it expires. An entry's "oauth" object
-- ({clientId, callbackPort, scope}) sets the client id and callback port.
--
-- Teams (BTEAM-72): a server may carry `teams` (an overlay spec's field, or
-- a "teams" key on a Claude-format entry: an array or a comma-separated
-- string). It is visible iff the principal's teams and its teams intersect;
-- a server with no teams is everyone's. The principal's teams are the
-- setting `teams` (BOGGART_TEAMS overrides). A server outside them is
-- "team-hidden": not connected, not offered, not exported, and it does not
-- hold its name, so a server of the same name the principal may use still
-- connects. An export never writes the teams key: who may use a server is
-- this machine's configuration, not the file's reader's.
--
-- A project's .boggart/project.json can switch a server off for that project
-- (BMUX-224): {"mcp": {"servers": {"<name>": {"enabled": false}}}}. The
-- server still connects for the process; its tools are not offered to, and
-- not run for, a turn whose workspace is in that project (lua/thread.lua).
local json = require("json")
local M = {}

M.DEFAULT_TIMEOUT_S = 5

-- ---- small helpers --------------------------------------------------------------
local function home()
  return os.getenv("HOME") or os.getenv("USERPROFILE") or ""
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("a")
  f:close()
  return d
end

local function read_json(path)
  local d = read_file(path)
  if not d then return nil, "absent" end
  local ok, v = pcall(json.decode, d)
  if not ok or type(v) ~= "table" then return nil, "not a JSON object" end
  return v
end

-- Untrusted text for display: no control bytes, bounded.
function M.clean(s, max)
  s = tostring(s or ""):gsub("[%c\127]", "")
  max = max or 200
  if #s > max then s = s:sub(1, max) .. "..." end
  return s
end

-- A server name boggart can use in mcp__<name>__<tool>: control bytes dropped,
-- anything outside [A-Za-z0-9_-] becomes "_", at most 48 characters. nil when
-- nothing usable is left.
function M.sanitize_name(raw)
  if type(raw) ~= "string" then return nil end
  local s = raw:gsub("[%c\127]", ""):gsub("[^%w_%-]", "_"):gsub("_+", "_")
  s = s:gsub("^[_%-]+", ""):gsub("[_%-]+$", "")
  if #s > 48 then s = s:sub(1, 48) end
  if s == "" then return nil end
  return s
end

local function sha256(s)
  local ok, h = pcall(require, "hash_c")
  if ok and h and h.sha256 then return h.sha256(s) end
  error("sha256 unavailable")
end

-- Canonical JSON (sorted keys) so the approval hash does not depend on the
-- decoder's table order.
local function canon(v)
  local t = type(v)
  if t == "table" then
    if #v > 0 or next(v) == nil then
      local parts = {}
      local is_array = #v > 0
      if is_array then
        for i = 1, #v do parts[#parts + 1] = canon(v[i]) end
        return "[" .. table.concat(parts, ",") .. "]"
      end
      return "{}"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = json.encode(k) .. ":" .. canon(v[k]) end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return json.encode(v)
end
M.canon = canon

-- ---- settings -------------------------------------------------------------------
local function kv(key)
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get) then return nil end
  local ok, v = pcall(st.kv_get, "config." .. key)
  if ok and v ~= nil and v ~= "" then return v end
  return nil
end

function M.settings()
  local imp = os.getenv("BOGGART_MCP_IMPORT")
  if imp == nil or imp == "" then imp = kv("mcp.import") end
  local off = imp and ({ off = true, ["0"] = true, ["false"] = true, no = true })[tostring(imp):lower()]
  local exclude = {}
  for name in tostring(kv("mcp.exclude") or ""):gmatch("[^,%s]+") do exclude[name] = true end
  local t = tonumber(kv("mcp.connect_timeout_s") or "") or M.DEFAULT_TIMEOUT_S
  if t <= 0 or t > 600 then t = M.DEFAULT_TIMEOUT_S end
  -- The local principal's teams: the setting (BOGGART_TEAMS overrides) and
  -- the teams it was made a member of (lua/access.lua, BTEAM-70), so joining
  -- a team turns its servers on as it does its skills.
  local teams = os.getenv("BOGGART_TEAMS")
  if teams == nil or teams == "" then teams = kv("teams") end
  local set = M.team_set(teams) or {}
  local oka, mine = pcall(function()
    return require("access").teams(require("principals").local_id())
  end)
  for _, t in ipairs(oka and mine or {}) do set[t] = true end
  return { import = not off, exclude = exclude, timeout_s = t, lazy = kv("mcp.lazy"),
           teams = next(set) and set or nil }
end

-- ---- teams (BTEAM-72) ------------------------------------------------------------
-- A team list as written (an array, or "a, b") -> { name = true }, or nil
-- when it names none.
function M.team_set(v)
  local set, any = {}, false
  local function add(w)
    w = tostring(w):match("^%s*(.-)%s*$")
    if w ~= "" then set[w] = true; any = true end
  end
  if type(v) == "table" then
    for _, w in ipairs(v) do add(w) end
  elseif type(v) == "string" then
    for w in v:gmatch("[^,]+") do add(w) end
  end
  return any and set or nil
end

-- The access rule: an artifact with no teams is everyone's; one with teams
-- is visible iff they meet the principal's.
function M.team_visible(artifact_teams, principal_teams)
  if not artifact_teams then return true end
  for t in pairs(artifact_teams) do
    if principal_teams and principal_teams[t] then return true end
  end
  return false
end

local function team_list(set)
  local out = {}
  for t in pairs(set or {}) do out[#out + 1] = t end
  table.sort(out)
  return table.concat(out, ", ")
end

-- ---- paths ----------------------------------------------------------------------
-- `h` overrides the home directory (tests); CLAUDE_CONFIG_DIR is Claude
-- Code's own relocation of both.
function M.claude_dir(h)
  local d = os.getenv("CLAUDE_CONFIG_DIR")
  if not h and d and d ~= "" then return d end
  return (h or home()) .. "/.claude"
end

function M.claude_json_path(h)
  local d = os.getenv("CLAUDE_CONFIG_DIR")
  if not h and d and d ~= "" then return d .. "/.claude.json" end
  return (h or home()) .. "/.claude.json"
end

-- The directories git looks no higher than (GIT_CEILING_DIRECTORIES), as a set.
local function ceilings()
  local env, out = os.getenv("GIT_CEILING_DIRECTORIES"), {}
  if not env or env == "" then return out end
  for c in env:gmatch(package.config:sub(1, 1) == "\\" and "[^;]+" or "[^:]+") do
    local dir = #c > 1 and c:gsub("/+$", "") or c
    out[dir] = true
    out[require("uv").fs_realpath(dir) or dir] = true
  end
  return out
end

-- The project root a process or a turn is in: the git top level above `dir`
-- (a worktree is its own top level), else `dir` itself.
function M.root_of(dir)
  if type(dir) ~= "string" or dir == "" then return nil end
  local d = dir:gsub("/+$", "")
  if d == "" then d = "/" end
  local probe, stop = d, ceilings()
  while probe and probe ~= "" and (probe == d or not stop[probe]) do
    local st = sys and sys.stat and sys.stat(probe .. "/.git")
    if st == "dir" or st == "file" then return probe end
    local parent = probe:match("^(.*)/[^/]*$")
    if parent == probe or parent == nil then break end
    probe = parent
  end
  return d
end

local function cwd()
  if sys and sys.cwd then
    local okc, d = pcall(sys.cwd)
    if okc and d then return d end
  end
  return os.getenv("PWD")
end
M.cwd = cwd

-- ---- translation ------------------------------------------------------------------
-- A personal secret or a team secret (lua/teamsecrets.lua): either stays a
-- ${NAME} reference for src/lmcp.c, which decides at start whether a team
-- secret is filled in for the principal starting the server.
local function has_secret(name)
  local a = rawget(_G, "auth")
  if not (a and a.has_secret) then return false end
  local ok, v = pcall(a.has_secret, name)
  if ok and v == true then return true end
  return require("teamsecrets").exists(name)
end

-- Expand ${VAR}, ${VAR:-default} in one string. `where` says whether a stored
-- secret may stay as a reference (env values and header lines only). ->
-- string | nil, reason.
local function expand(s, vars, where)
  if type(s) ~= "string" then return nil, "a value is not a string" end
  local bad
  local out = s:gsub("%${([^}]*)}", function(body)
    if bad then return "" end
    local name, def = body:match("^([%w_]+):%-(.*)$")
    if not name then name = body:match("^([%w_]+)$") end
    if not name then bad = "malformed ${...} reference"; return "" end
    if vars[name] ~= nil then return vars[name] end
    if has_secret(name) then
      if where == "env" or where == "header" then return "${" .. name .. "}" end
      bad = "the stored secret ${" .. name .. "} may be used only in env or headers"
      return ""
    end
    local v = os.getenv(name)
    if v ~= nil and v ~= "" then return v end
    if def ~= nil then return def end
    bad = "${" .. name .. "} is not set"
    return ""
  end)
  if bad then return nil, bad end
  return out
end

local function is_station(raw, name)
  local lname = tostring(name):lower()
  if lname == "llm-station" or lname == "llm_station" or lname == "station" then return true end
  local cmd = type(raw.command) == "string" and raw.command or ""
  if cmd:match("llm%-station[^/]*$") then return true end
  for _, a in ipairs(type(raw.args) == "table" and raw.args or {}) do
    if type(a) == "string" and a:match("llm%-station") then return true end
  end
  return false
end

-- translate(raw, vars) -> spec | nil, reason. raw is one Claude-format entry.
function M.translate(name, raw, vars)
  if type(raw) ~= "table" then return nil, "the entry is not an object" end
  vars = vars or {}
  local kind = raw.type
  if kind == nil then kind = raw.url and "http" or "stdio" end
  kind = tostring(kind):lower()
  if kind == "stdio" then
    local cmd, why = expand(raw.command, vars, "command")
    if not cmd or cmd == "" then return nil, why or "no command" end
    local args = {}
    if raw.args ~= nil and type(raw.args) ~= "table" then return nil, "args is not an array" end
    for _, a in ipairs(raw.args or {}) do
      local v, w = expand(type(a) == "number" and tostring(a) or a, vars, "args")
      if not v then return nil, w end
      args[#args + 1] = v
    end
    local env
    if type(raw.env) == "table" then
      env = {}
      for k, v in pairs(raw.env) do
        if type(k) ~= "string" or not k:match("^[%a_][%w_]*$") then
          return nil, "env has an invalid variable name"
        end
        local ev, w = expand(type(v) == "number" and tostring(v) or v, vars, "env")
        if not ev then return nil, w end
        env[k] = ev
      end
    end
    if raw.cwd ~= nil then return nil, "a cwd is not supported" end
    return { name = name, command = cmd, args = args, env = env }
  elseif kind == "http" or kind == "streamable-http" or kind == "streamablehttp" or kind == "sse" then
    local url, why = expand(raw.url, vars, "url")
    if not url then return nil, why end
    if not url:match("^https?://") then return nil, "url is not http(s)" end
    local headers = {}
    if raw.headers ~= nil and type(raw.headers) ~= "table" then return nil, "headers is not an object" end
    local keys = {}
    for k in pairs(raw.headers or {}) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, k in ipairs(keys) do
      local v = raw.headers[k]
      if type(k) ~= "string" or not k:match("^[%w!#$%%&'*+.^_`|~-]+$") then
        return nil, "a header name is invalid"
      end
      local hv, w = expand(type(v) == "number" and tostring(v) or v, vars, "header")
      if not hv then return nil, w end
      if hv:find("[\r\n%z]") then return nil, "a header value holds a line break" end
      headers[#headers + 1] = k .. ": " .. hv
    end
    -- sse is the legacy transport (GET event stream + POST endpoint); the
    -- same url and headers, a different conversation over them
    -- Claude's per-server OAuth settings ({"oauth": {"clientId", "callbackPort"}},
    -- plus "scope" and "clientMetadataUrl"), for `boggart mcp auth` (lua/mcpoauth.lua). Not secrets:
    -- a public client's id and a port.
    local oauth
    if type(raw.oauth) == "table" then
      local o = raw.oauth
      local cid = o.clientId or o.client_id
      local port = tonumber(o.callbackPort or o.callback_port)
      oauth = { client_id = type(cid) == "string" and M.clean(cid, 256) or nil,
        callback_port = port and port >= 1 and port <= 65535 and math.floor(port) or nil,
        scope = type(o.scope) == "string" and M.clean(o.scope, 512) or nil }
      -- a client ID metadata document's https URL (CIMD), used as the
      -- client id where the authorization server accepts one
      local cmu = o.clientMetadataUrl or o.client_metadata_url
      if type(cmu) == "string" and cmu:match("^https?://") then oauth.client_metadata_url = M.clean(cmu, 512) end
    end
    return { name = name, transport = kind == "sse" and "sse" or "http", url = url, headers = headers,
             oauth = oauth }
  end
  return nil, "unknown transport '" .. M.clean(kind, 32) .. "'"
end

-- ---- stored digests of a server's entry --------------------------------------------
-- An entry can hold a secret as it is (an env value, a header, an argument). A
-- plain digest of one can be looked up, and is the same in every store that has
-- the secret, so every digest kept is salted, with a salt of this store's. The
-- salt is in the store too: whoever has all of it can still try guesses.
local SALT_KEY = "mcp.salt"
local APPROVAL_PREFIX, CACHE_PREFIX = "mcp.approval.", "mcp.toolcache."
local salts = setmetatable({}, { __mode = "k" }) -- the open store -> its salt

-- Records written before the salt hold sha256(text). They are made into what
-- M.salted gives for the same text, so no approval is asked for again.
local function resalt(st, salted)
  if not (st.kv_list and st.kv_del) then return end
  for _, r in ipairs(st.kv_list(APPROVAL_PREFIX) or {}) do
    local old = r.key:sub(#APPROVAL_PREFIX + 1)
    if #old == 64 and not old:find("%X") then
      local key = APPROVAL_PREFIX .. "2." .. salted(old)
      if not st.kv_get(key) then st.kv_set(key, r.value) end
      if st.kv_get(key) then st.kv_del(r.key) end
    end
  end
  for _, r in ipairs(st.kv_list(CACHE_PREFIX) or {}) do
    local ok, c = pcall(json.decode, r.value)
    if ok and type(c) == "table" and c.digest then
      c.salted, c.digest = salted(tostring(c.digest)), nil
      st.kv_set(r.key, json.encode(c))
    end
  end
end

-- salted(text) -> 64 hex digits to keep in the store for this text | nil when
-- there is no store to keep them in.
function M.salted(text)
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get and st.kv_set) then return nil end
  local at = bog.repo or st
  local salt = salts[at]
  local function digest(hex) return sha256(salt .. hex) end
  if not salt then
    salt = st.kv_get(SALT_KEY)
    if not salt then
      local new = (require("uv").random(16):gsub(".", function(c) return string.format("%02x", c:byte()) end))
      -- another process may be making one: the first to write it wins
      if st.kv_compare_set then st.kv_compare_set(SALT_KEY, nil, new) else st.kv_set(SALT_KEY, new) end
      salt = st.kv_get(SALT_KEY)
    end
    if type(salt) ~= "string" or #salt < 32 then return nil end
    salts[at] = salt
    pcall(resalt, st, digest)
  end
  return digest(sha256(text))
end

-- ---- approvals for a repository's .mcp.json ----------------------------------------
-- nil when there is no store to ask
function M.approval_key(root, name, raw)
  local d = M.salted(tostring(root) .. "\0" .. tostring(name) .. "\0" .. canon(raw))
  return d and APPROVAL_PREFIX .. "2." .. d
end

-- -> "approved" | "denied" | nil (never asked, or the spec changed), or
-- "unknown" when there is no store to ask (doctor)
function M.approval(key)
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get) then return "unknown" end
  if not key then return nil end
  local ok, v = pcall(st.kv_get, key)
  if not ok or not v or v == "" then return nil end
  local okd, rec = pcall(json.decode, v)
  if okd and type(rec) == "table" and (rec.decision == "approved" or rec.decision == "denied") then
    return rec.decision
  end
  return nil
end

function M.decide(key, decision, root, name)
  local st = rawget(_G, "bog") and bog.store
  if not (key and st and st.kv_set) then return nil, "the store is not open" end
  st.kv_set(key, json.encode({ decision = decision, root = root, name = name, at = os.time() }))
  return true
end

-- ---- project settings (BMUX-224) ------------------------------------------------
-- The servers a project's .boggart/project.json switches off. -> {name=true}
function M.project_disabled(root)
  local out = {}
  if type(root) ~= "string" or root == "" then return out end
  local doc = read_json(root .. "/.boggart/project.json")
  local m = doc and type(doc.mcp) == "table" and doc.mcp or nil
  local servers = m and type(m.servers) == "table" and m.servers or nil
  for name, v in pairs(servers or {}) do
    if type(name) == "string" and type(v) == "table" and v.enabled == false then
      local n = M.sanitize_name(name)
      if n then out[n] = true end
    end
  end
  return out
end

-- set_project_enabled(root, name, enabled) -> true | nil, why (BMUX-224):
-- switch a server off (enabled=false) or back on for one project in its
-- .boggart/project.json, keeping every other key. Switching on removes the
-- entry's `enabled` (and an entry, `servers` or `mcp` left empty). A file
-- that does not parse, or holds an empty list (which this JSON codec would
-- rewrite as {}), is refused rather than rewritten. Written to a temporary
-- file and renamed over, so a reader never sees half a file.
function M.set_project_enabled(root, name, enabled)
  if type(root) ~= "string" or root == "" then return nil, "no project root" end
  local n = M.sanitize_name(name)
  if not n then return nil, "invalid server name" end
  local dir = root .. "/.boggart"
  local path = dir .. "/project.json"
  local text = read_file(path)
  local doc = {}
  if text then
    local ok, v = pcall(json.decode, text)
    if not ok or type(v) ~= "table" then return nil, path .. " is not a JSON object; edit it by hand" end
    if text:find("%[%s*%]") then return nil, path .. " holds an empty list; edit mcp.servers by hand" end
    doc = v
  end
  if type(doc.mcp) ~= "table" then doc.mcp = nil end
  local m = doc.mcp or {}
  local servers = type(m.servers) == "table" and m.servers or {}
  -- the entry under the name the file uses, if any
  local key = n
  for k in pairs(servers) do if type(k) == "string" and M.sanitize_name(k) == n then key = k end end
  local entry = type(servers[key]) == "table" and servers[key] or {}
  if enabled then entry.enabled = nil else entry.enabled = false end
  servers[key] = next(entry) ~= nil and entry or nil
  m.servers = next(servers) ~= nil and servers or nil
  doc.mcp = next(m) ~= nil and m or nil
  if not text and enabled then return true end
  if sys and sys.mkdir_p and not sys.mkdir_p(dir) then return nil, "cannot create " .. dir end
  local tmp = path .. ".tmp"
  local f, why = io.open(tmp, "wb")
  if not f then return nil, "cannot write " .. tmp .. ": " .. tostring(why) end
  f:write(json.encode(doc), "\n"); f:close()
  local ok, err = os.rename(tmp, path)
  if not ok then os.remove(tmp); return nil, "cannot replace " .. path .. ": " .. tostring(err) end
  M.forget_disabled(root)
  return true
end

-- Cached per root for the life of a turn's lookups: project.json is small but
-- tools() is called on every model request.
local disabled_cache = {}
function M.forget_disabled(root) disabled_cache[root] = nil end
function M.disabled_for(dir)
  local root = M.root_of(dir)
  if not root then return {} end
  local path = root .. "/.boggart/project.json"
  local kind, mt, size
  if sys and sys.stat then kind, mt, size = sys.stat(path) end
  local stamp = kind and (tostring(mt) .. ":" .. tostring(size)) or "absent"
  local c = disabled_cache[root]
  if c and c.stamp == stamp then return c.set end
  local set = M.project_disabled(root)
  disabled_cache[root] = { stamp = stamp, set = set }
  return set
end

-- ---- collect --------------------------------------------------------------------
-- collect{root=, overlay=} -> { entries..., by_name = {} }. Each entry:
--   name, raw_name, source, path, spec (connectable) | nil,
--   state: "ready" | "skipped" | "shadowed" | "excluded" | "needs-approval" | "denied"
--          | "team-hidden" (its teams do not meet the principal's; BTEAM-72)
--   teams: the server's team set, or nil (everyone's)
--   reason (display text; never a value), key (approval key, project only)
function M.collect(opts)
  opts = opts or {}
  local cfg = opts.settings or M.settings()
  local root = opts.root or M.root_of(cwd())
  local out, by_name = {}, {}

  local function add(e)
    e.reason = e.reason and M.clean(e.reason, 400) or nil
    local src = type(e.raw) == "table" and e.raw or (type(e.spec) == "table" and e.spec) or nil
    e.teams = src and M.team_set(src.teams) or nil
    if e.name and not M.team_visible(e.teams, cfg.teams) then
      e.state, e.spec = "team-hidden", nil
      e.reason = "for teams " .. M.clean(team_list(e.teams), 120) .. "; yours: "
        .. (cfg.teams and M.clean(team_list(cfg.teams), 120) or "none")
      out[#out + 1] = e
      return
    end
    if e.name and by_name[e.name] then
      e.state, e.spec = "shadowed", nil
      e.reason = "shadowed by " .. by_name[e.name].source
    elseif e.name and cfg.exclude[e.name] and e.state ~= "skipped" then
      e.state, e.spec, e.reason = "excluded", nil, "listed in mcp.exclude"
    end
    if e.name and not by_name[e.name] and e.state ~= "skipped" and e.state ~= "shadowed" then
      by_name[e.name] = e
    end
    out[#out + 1] = e
  end

  -- overlay
  local overlay = opts.overlay
  if overlay == nil then
    local ok, servers = pcall(require, "mcp_servers")
    overlay = ok and type(servers) == "table" and servers or {}
  end
  for _, spec in ipairs(overlay) do
    if type(spec) ~= "table" or type(spec.name) ~= "string" then
      add({ source = "overlay", state = "skipped", reason = "malformed entry (no name)" })
    else
      add({ name = spec.name, raw_name = spec.name, source = "overlay", spec = spec, state = "ready" })
    end
  end
  -- servers /api import added for an MCP-sourced recipe (lua/apiproviders.lua):
  -- boggart's own configuration, like the overlay, so read with import off
  local api_specs = opts.api_mcp
  if api_specs == nil then
    local ok, specs = pcall(function() return require("apiproviders").mcp_specs() end)
    api_specs = ok and type(specs) == "table" and specs or {}
  end
  for _, spec in ipairs(api_specs) do
    if type(spec) == "table" and type(spec.name) == "string" then
      add({ name = spec.name, raw_name = spec.name, source = "api", spec = spec, state = "ready" })
    end
  end
  if not cfg.import then
    return out, by_name, root
  end

  local function import_map(map, source, path, extra)
    if type(map) ~= "table" then return end
    local names = {}
    for k in pairs(map) do if type(k) == "string" then names[#names + 1] = k end end
    table.sort(names)
    for _, raw_name in ipairs(names) do
      local raw = map[raw_name]
      local name = M.sanitize_name((extra and extra.prefix or "") .. raw_name)
      -- raw is the entry as its file wrote it, ${VAR} references unexpanded:
      -- export (lua/portable.lua) writes that, never the expanded spec.
      local e = { name = name, raw_name = M.clean(raw_name, 80), source = source, path = path,
                  raw = raw, vars = extra and extra.vars }
      if not name then
        e.state, e.reason = "skipped", "the name has no usable characters"
      elseif extra and extra.dedupe_station and type(raw) == "table" and is_station(raw, raw_name) then
        e.state, e.reason = "skipped", "llm-station is started by boggart itself (lua/llmstation.lua)"
      else
        local spec, why = M.translate(name, raw, extra and extra.vars)
        if spec then e.spec, e.state = spec, "ready" else e.state, e.reason = "skipped", why end
        if extra and extra.approval and spec then
          e.key = M.approval_key(root, raw_name, raw)
          e.review = M.review(raw)
          local d = M.approval(e.key)
          if d == "denied" then e.state, e.spec, e.reason = "denied", nil, "denied for this repository"
          elseif d ~= "approved" then
            e.state, e.reason = "needs-approval", "approve with `boggart mcp approve " .. name
              .. "` or /mcp approve " .. name .. " (from " .. M.clean(path, 160) .. ")"
          end
        end
      end
      add(e)
    end
  end

  -- project .mcp.json
  if root then
    local p = root .. "/.mcp.json"
    local doc = read_json(p)
    if doc then
      import_map(type(doc.mcpServers) == "table" and doc.mcpServers or {}, "project", p,
        { approval = true, dedupe_station = true })
    end
  end

  -- ~/.claude.json
  local cj_path = M.claude_json_path(opts.home)
  local cj = read_json(cj_path)
  if cj then
    local projects = type(cj.projects) == "table" and cj.projects or {}
    local pe = root and projects[root]
    if type(pe) == "table" and type(pe.mcpServers) == "table" then
      import_map(pe.mcpServers, "claude-project", cj_path, { dedupe_station = true })
    end
    import_map(cj.mcpServers, "claude", cj_path, { dedupe_station = true })
  end

  -- installed plugins
  local cdir = M.claude_dir(opts.home)
  local inst = read_json(cdir .. "/plugins/installed_plugins.json")
  local settings = read_json(cdir .. "/settings.json") or {}
  local enabled = type(settings.enabledPlugins) == "table" and settings.enabledPlugins or {}
  if inst and type(inst.plugins) == "table" then
    local ids = {}
    for id in pairs(inst.plugins) do if type(id) == "string" then ids[#ids + 1] = id end end
    table.sort(ids)
    for _, id in ipairs(ids) do
      local list = inst.plugins[id]
      if type(list) == "table" and list.installPath then list = { list } end
      local pick
      for _, ent in ipairs(type(list) == "table" and list or {}) do
        if type(ent) == "table" and type(ent.installPath) == "string" then
          local scope = ent.scope or "user"
          if scope == "user" or (root and ent.projectPath == root) then pick = ent end
        end
      end
      if pick and enabled[id] ~= false then
        local plugin = id:match("^([^@]+)") or id
        local ipath = pick.installPath
        local vars = { CLAUDE_PLUGIN_ROOT = ipath }
        local mj = read_json(ipath .. "/.mcp.json")
        local map = mj and (type(mj.mcpServers) == "table" and mj.mcpServers or mj) or nil
        local pj = read_json(ipath .. "/.claude-plugin/plugin.json")
        if pj and type(pj.mcpServers) == "table" then
          map = map or {}
          for k, v in pairs(pj.mcpServers) do if map[k] == nil then map[k] = v end end
        end
        if map then
          import_map(map, "plugin " .. M.clean(plugin, 64), ipath .. "/.mcp.json",
            { vars = vars, dedupe_station = true, prefix = "plugin_" .. plugin .. "_" })
        end
      end
    end
  end
  return out, by_name, root
end

-- What approving a repository's server would run, as the file says it (before
-- expansion, so no environment value is shown): the command line, or the URL
-- without its query, and the names (not values) of env and headers it sets.
function M.review(raw)
  if type(raw) ~= "table" then return nil end
  local parts = {}
  if type(raw.command) == "string" then
    local words = { raw.command }
    for _, a in ipairs(type(raw.args) == "table" and raw.args or {}) do words[#words + 1] = tostring(a) end
    parts[#parts + 1] = "runs: " .. table.concat(words, " ")
  elseif type(raw.url) == "string" then
    parts[#parts + 1] = "url: " .. raw.url:gsub("%?.*$", "")
  end
  local function keys(t, label)
    if type(t) ~= "table" then return end
    local ks = {}
    for k in pairs(t) do ks[#ks + 1] = tostring(k) end
    table.sort(ks)
    if #ks > 0 then parts[#parts + 1] = label .. ": " .. table.concat(ks, ", ") end
  end
  keys(raw.env, "env")
  keys(raw.headers, "headers")
  -- Every ${NAME} the spec reads, wherever it is (the URL's query and header
  -- values included, which the lines above do not show): approving sends
  -- each one to what the spec names, so the person sees which, and which
  -- are stored secrets rather than process environment.
  local refs, seen = {}, {}
  local function scan(v)
    if type(v) == "string" then
      for body in v:gmatch("%${([^}]*)}") do
        local name = body:match("^([%w_]+)")
        if name and not seen[name] then
          seen[name] = true
          local kind = name == "CLAUDE_PLUGIN_ROOT" and "plugin dir"
            or (has_secret(name) and "stored secret" or "environment")
          refs[#refs + 1] = name .. " (" .. kind .. ")"
        end
      end
    elseif type(v) == "table" then
      local ks = {}
      for k in pairs(v) do ks[#ks + 1] = k end
      table.sort(ks, function(a, b) return tostring(a) < tostring(b) end)
      for _, k in ipairs(ks) do scan(v[k]) end
    end
  end
  scan({ raw.command, raw.url, raw.args, raw.env, raw.headers })
  if #refs > 0 then parts[#parts + 1] = "reads: " .. table.concat(refs, ", ") end
  return M.clean(table.concat(parts, "; "), 600)
end

-- One entry for display: the source and transport, never env or header
-- values; an http URL loses its query and userinfo.
function M.describe(e)
  local spec = e.spec
  local where
  if spec then
    if spec.transport == "http" or spec.transport == "sse" then
      local u = tostring(spec.url or ""):gsub("%?.*$", ""):gsub("#.*$", ""):gsub("//[^/@]*@", "//")
      where = spec.transport .. " " .. M.clean(u, 120)
    else
      local cmd = tostring(spec.command or ""):match("([^/\\]+)$") or "?"
      where = "stdio " .. M.clean(cmd, 60)
    end
  end
  return where
end

return M
