-- egress.lua -- the outbound network policy for HTTP requests a model chose.
--
-- A model that can name a URL can aim the agent at whatever the agent's
-- machine can reach: the loopback admin port of a local service, a cloud
-- metadata address, a box on the LAN. Those are reachable because boggart runs
-- inside the user's network, not because the user meant the model to reach
-- them. So agent-initiated fetches (web_fetch today; any tool that takes a URL
-- from the model should go through request_opts) get a policy:
--
--   private      deny (default) | allow
--                deny refuses loopback, private, link-local and other
--                non-public addresses. The URL text is checked here for a
--                clear message; the real check is in C (src/lhttp.c,
--                public_only) on the address curl connects to after DNS.
--   allow_hosts  hosts that may be reached even when private is deny:
--                "host", "host:port" or "*.suffix". For the one dev server a
--                session needs, without opening the whole LAN.
--   proxy        ignore (default) | env
--                ignore connects direct whatever http_proxy & co say, so an
--                inherited proxy variable neither reroutes the request nor sees
--                it. env lets curl use them (a network that only has a proxy).
--                A request checked by public_only never uses a proxy: through
--                a proxy the address check would be checking the proxy.
--   run_header   off (default) | a header name, e.g. X-Boggart-Run
--                sends the session id under that name, so a gateway or the
--                user's own server can tie a request to the run that made it.
--                Off by default because it hands an identifier to every site.
--
-- Endpoints the USER configured (model providers, the web_search provider,
-- MCP servers) are not model-chosen and do not go through this policy.
-- Commands run by the bash tool are held by the OS jail's network rule
-- instead (lua/jail.lua, --sandbox-network).
--
-- Each field is resolved on its own, highest first:
--   set_session(id, {...})   one session's choice (a front end, /egress session)
--   set{...}                 this process's choice (a front end)
--   BOGGART_NET_PRIVATE / BOGGART_NET_ALLOW_HOSTS / BOGGART_NET_PROXY /
--   BOGGART_NET_RUN_HEADER
--   the saved defaults (/egress, /websearch private): config.web.allow_private,
--   config.net.allow_hosts, config.net.proxy, config.net.run_header
--   the defaults above
local M = {}

M.PRIVATE = { deny = true, allow = true }
M.PROXY = { ignore = true, env = true }
M.ALLOW_PRIVATE_KEY = "config.web.allow_private"  -- kept from before /egress existed
M.ALLOW_HOSTS_KEY = "config.net.allow_hosts"
M.PROXY_KEY = "config.net.proxy"
M.RUN_HEADER_KEY = "config.net.run_header"

M.override = nil          -- set by M.set
M.sessions = {}           -- session id -> partial policy, set by M.set_session

local function kv_get(k)
  local ok, v = pcall(function() return bog.store and bog.store.kv_get and bog.store.kv_get(k) end)
  return ok and v or nil
end
local function kv_set(k, v)
  if rawget(_G, "bog") and bog.store and bog.store.kv_set then bog.store.kv_set(k, v) end
end
local function blank(v) return v == nil or v == "" end

-- set{ private=, allow_hosts=, proxy=, run_header= } for this process; nil clears.
function M.set(t) M.override = t end

-- set_session(id, {...}) for one session; nil clears it.
function M.set_session(id, t)
  if id == nil then return end
  M.sessions[tostring(id)] = t
end

function M.session_id()
  local ok, ev = pcall(require, "events")
  local id = ok and ev.session_id and ev.session_id() or nil
  return id ~= nil and tostring(id) or nil
end

-- "a, b c" or { "a", "b" } -> { "a", "b" }  (lower-cased)
function M.split_hosts(v)
  local out = {}
  if type(v) == "table" then
    for _, h in ipairs(v) do if type(h) == "string" and h ~= "" then out[#out + 1] = h:lower() end end
  elseif type(v) == "string" then
    for h in v:gmatch("[^%s,]+") do out[#out + 1] = h:lower() end
  end
  return out
end

local function saved_private()
  local v = kv_get(M.ALLOW_PRIVATE_KEY)
  if v == "on" or v == "true" or v == "1" or v == "allow" then return "allow" end
  if v == "off" or v == "false" or v == "0" or v == "deny" then return "deny" end
  return nil
end

-- settings(session_id?) -> { private=, allow_hosts=, proxy=, run_header=, source= } | nil, why
-- source names where `private` came from, for /egress status.
function M.settings(sid)
  sid = sid or M.session_id()
  local layers = {
    { name = "session", t = sid and M.sessions[sid] or nil },
    { name = "set", t = M.override },
    { name = "env", t = { private = os.getenv("BOGGART_NET_PRIVATE"),
                          allow_hosts = os.getenv("BOGGART_NET_ALLOW_HOSTS"),
                          proxy = os.getenv("BOGGART_NET_PROXY"),
                          run_header = os.getenv("BOGGART_NET_RUN_HEADER") } },
    { name = "saved", t = { private = saved_private(), allow_hosts = kv_get(M.ALLOW_HOSTS_KEY),
                            proxy = kv_get(M.PROXY_KEY), run_header = kv_get(M.RUN_HEADER_KEY) } },
  }
  local out = { source = "default" }
  for _, field in ipairs({ "private", "allow_hosts", "proxy", "run_header" }) do
    for _, l in ipairs(layers) do
      local v = l.t and l.t[field]
      if v ~= nil and not (type(v) == "string" and v == "" and field ~= "run_header") then
        out[field] = v
        if field == "private" then out.source = l.name end
        break
      end
    end
  end
  out.private = out.private or "deny"
  out.proxy = out.proxy or "ignore"
  out.allow_hosts = M.split_hosts(out.allow_hosts)
  if blank(out.run_header) or out.run_header == "off" then out.run_header = nil end
  if not M.PRIVATE[out.private] then
    return nil, string.format("egress: unknown private policy %q (deny or allow)", tostring(out.private))
  end
  if not M.PROXY[out.proxy] then
    return nil, string.format("egress: unknown proxy policy %q (ignore or env)", tostring(out.proxy))
  end
  -- a header name only: a value with ":" or a newline would inject its own header
  if out.run_header and not tostring(out.run_header):match("^[%w-]+$") then
    return nil, string.format("egress: run_header %q is not a header name", tostring(out.run_header))
  end
  return out
end

-- host_allowed(policy, host, port?) -> true when allow_hosts lets this host
-- past a private deny. "host" matches any port, "host:port" only that port,
-- "*.suffix" any name under suffix (not suffix itself).
function M.host_allowed(p, host, port)
  host = tostring(host or ""):lower()
  for _, h in ipairs(p.allow_hosts or {}) do
    local hh, hp = h:match("^%[([^%]]+)%]:?(%d*)$")
    if not hh then hh, hp = h:match("^([^:]+):(%d+)$") end
    if not hh then hh, hp = h, "" end
    local port_ok = hp == "" or tonumber(hp) == port
    if port_ok then
      if hh == host then return true end
      if hh:sub(1, 2) == "*." and #host > #hh - 1 and host:sub(-(#hh - 1)) == hh:sub(2) then return true end
    end
  end
  return false
end

local function default_port(scheme) return scheme == "https" and 443 or 80 end

-- request_opts(scheme, host, port?, policy?) -> {
--   check_private = bool  (refuse non-public addresses: Lua text check + C)
--   spec = { public_only=, proxy= }  merged into the http.begin spec
--   headers = { ... }      extra header lines
-- } | nil, why
function M.request_opts(scheme, host, port, p)
  local why
  if not p then p, why = M.settings() end
  if not p then return nil, why end
  local guarded = p.private == "deny" and not M.host_allowed(p, host, port or default_port(scheme))
  local spec = { public_only = guarded }
  -- public_only already connects direct; say so anyway so the spec reads true
  if guarded or p.proxy == "ignore" then spec.proxy = "" end
  local headers = {}
  if p.run_header then
    local id = M.session_id()
    if id then headers[#headers + 1] = p.run_header .. ": " .. id end
  end
  return { check_private = guarded, spec = spec, headers = headers }
end

function M.refusal(host)
  return "private address refused: " .. tostring(host)
    .. " (allow it with /egress allow <host>, or every local and LAN host with /egress private allow)"
end

-- ---- /egress ---------------------------------------------------------------------
M.USAGE = "/egress status | private allow|deny | allow <host[:port]|*.suffix> | disallow <host> "
  .. "| proxy ignore|env | header <Name>|off | session private allow|deny | session allow <host> "
  .. "| session clear"

function M.describe(sid)
  local p, err = M.settings(sid)
  if not p then return err end
  local lines = {
    "agent fetches (web_fetch) egress policy" .. (sid and (" for session " .. sid) or "") .. ":",
    "  private addresses: " .. (p.private == "deny" and "refused" or "allowed") .. "  (from " .. p.source .. ")",
    "  allowed hosts: " .. (#p.allow_hosts > 0 and table.concat(p.allow_hosts, ", ") or "none"),
    "  proxy env: " .. (p.proxy == "ignore" and "ignored (direct connections)" or "used"),
    "  run header: " .. (p.run_header and (p.run_header .. ": <session id>") or "off"),
  }
  return table.concat(lines, "\n")
end

local function set_session_field(sid, field, v)
  local t = M.sessions[sid] or {}
  t[field] = v
  M.sessions[sid] = t
end

function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local sub, arg = rest:match("^(%S*)%s*(.*)$")
  local sid = M.session_id()
  if sub == "" or sub == "status" then
    return M.describe(sid) .. "\n" .. M.USAGE
  elseif sub == "private" then
    if not M.PRIVATE[arg] then return "usage: /egress private allow|deny" end
    kv_set(M.ALLOW_PRIVATE_KEY, arg == "allow" and "on" or "off")
    return "agent fetches to private addresses: " .. (arg == "allow" and "allowed" or "refused")
  elseif sub == "allow" or sub == "disallow" then
    if arg == "" then return "usage: /egress " .. sub .. " <host[:port]|*.suffix>" end
    local hosts = M.split_hosts(kv_get(M.ALLOW_HOSTS_KEY))
    local want, keep = arg:lower(), {}
    for _, h in ipairs(hosts) do if h ~= want then keep[#keep + 1] = h end end
    if sub == "allow" then keep[#keep + 1] = want end
    kv_set(M.ALLOW_HOSTS_KEY, table.concat(keep, " "))
    return "allowed hosts: " .. (#keep > 0 and table.concat(keep, ", ") or "none")
  elseif sub == "proxy" then
    if not M.PROXY[arg] then return "usage: /egress proxy ignore|env" end
    kv_set(M.PROXY_KEY, arg)
    return "proxy env for agent fetches: " .. (arg == "ignore" and "ignored" or "used")
  elseif sub == "header" then
    if arg == "" then return "usage: /egress header <Header-Name>|off" end
    if arg ~= "off" and not arg:match("^[%w-]+$") then return "not a header name: " .. arg end
    kv_set(M.RUN_HEADER_KEY, arg == "off" and "" or arg)
    return "run header: " .. (arg == "off" and "off" or (arg .. ": <session id>"))
  elseif sub == "session" then
    if not sid then return "no active session" end
    local what, v = arg:match("^(%S*)%s*(.-)$")
    if what == "clear" then
      M.set_session(sid, nil)
      return "session " .. sid .. " follows the saved egress policy again"
    elseif what == "private" and M.PRIVATE[v] then
      set_session_field(sid, "private", v)
      return "session " .. sid .. ": private addresses " .. (v == "allow" and "allowed" or "refused")
    elseif what == "allow" and v ~= "" then
      -- start from what the session has now, so this widens it by one host
      -- rather than replacing the saved list
      local cur = M.settings(sid)
      local hosts = cur and cur.allow_hosts or {}
      hosts[#hosts + 1] = v:lower()
      set_session_field(sid, "allow_hosts", hosts)
      return "session " .. sid .. ": allowed hosts " .. table.concat(hosts, ", ")
    end
    return "usage: /egress session private allow|deny | session allow <host> | session clear"
  end
  return "usage: " .. M.USAGE
end

return M
