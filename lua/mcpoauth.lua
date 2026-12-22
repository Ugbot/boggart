-- mcpoauth.lua -- OAuth 2.1 for upstream HTTP MCP servers (BBONE-151).
--
-- An HTTP MCP server that answers 401 wants a bearer token from its
-- authorization server. This module gets one, keeps it, and keeps it fresh:
--
--   discover   RFC 9728 protected-resource metadata (path-inserted, then the
--              root), then RFC 8414 / OpenID authorization-server metadata.
--              A server with neither gets the 2025-03-26 MCP defaults
--              (/authorize, /token, /register on the server's origin).
--   client     a configured client id ({"oauth": {"clientId": ...}} in the
--              server's entry, or --client-id), else RFC 7591 dynamic
--              registration as a public client
--   sign-in    authorization code + PKCE (S256) through a loopback redirect
--              (RFC 8252: 127.0.0.1, an ephemeral port unless callbackPort is
--              set), or the device grant (RFC 8628) where no browser can reach
--              this machine. `resource` (RFC 8707) names the server so the
--              token is minted for it and no other.
--   refresh    before a connect when the token is within SKEW_S of expiry,
--              and once after a 401. A refresh is CLAIMED first (a directory
--              made with mkdir, which is atomic): two boggart processes
--              refreshing one rotating refresh token at once would leave one
--              of them holding a token the server has already retired. A
--              process that finds the claim held waits for the holder and uses
--              what it stored; a claim older than CLAIM_STALE_S belongs to a
--              process that died and is taken over.
--
-- Where things live. The access token, the refresh token and any client
-- secret are sealed secrets in the credential store (src/lauth.c), named
-- MCPOAUTH_<KEY>_AT / _RT / _CS where KEY is a hash of the server URL: a token
-- is bound to the URL it was issued for, so renaming a server keeps it and
-- pointing a name at another host does not send it there. They never enter
-- the Lua state: http.request's `seal` stores a token endpoint's answer in C
-- and hands Lua "[sealed]"; `secret_body` puts the refresh token into the
-- refresh request in C; src/lmcp.c puts the access token into the
-- Authorization header from the ${NAME} reference. What Lua sees and
-- mcp-oauth.json (0600, beside the auth file) keeps is the rest: endpoints,
-- client id, scope, expiry. None of it is secret, and none of it is enough to
-- act as the user.
--
-- The authorization code, the PKCE verifier and a device code do pass through
-- Lua: each is single-use, short-lived and useless without the others, and is
-- never logged or put in an error.
local json = require("json")
local M = {}

M.TIMEOUT = 15            -- one HTTP exchange with the authorization server
M.SKEW_S = 60             -- refresh this long before the token expires
M.CLAIM_STALE_S = 60      -- a refresh claim older than this is abandoned
M.CLAIM_WAIT_S = 20       -- how long to wait for another process's refresh
M.LOGIN_TIMEOUT_S = 300   -- how long a sign-in waits for the browser or device
M.CLIENT_NAME = "boggart"
M.PROTOCOL_VERSION = "2025-06-18"

local function uv() return require("uv") end
local function now() return os.time() end

-- ---- small helpers ---------------------------------------------------------------
local function urlenc(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function urldec(s)
  return (tostring(s):gsub("+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end
local function parse_query(q)
  local t = {}
  for pair in tostring(q or ""):gmatch("[^&]+") do
    local k, v = pair:match("^([^=]*)=?(.*)$")
    if k and k ~= "" then t[urldec(k)] = urldec(v) end
  end
  return t
end
local function form(pairs_)
  local out = {}
  for _, kv in ipairs(pairs_) do
    if kv[2] ~= nil then out[#out + 1] = urlenc(kv[1]) .. "=" .. urlenc(kv[2]) end
  end
  return table.concat(out, "&")
end
M.urlenc, M.parse_query = urlenc, parse_query

local function b64url(bytes)
  return (require("b64").encode(bytes):gsub("+", "-"):gsub("/", "_"):gsub("=+$", ""))
end
local function sha256_bin(s)
  local hex = require("hash_c").sha256(s)
  return (hex:gsub("..", function(x) return string.char(tonumber(x, 16)) end))
end
local function random_b64url(n)
  local bytes = assert(uv().random(n))
  return b64url(bytes)
end

-- PKCE (RFC 7636): verifier is 43 chars of base64url (32 random bytes), the
-- challenge its S256 hash.
function M.challenge(verifier) return b64url(sha256_bin(verifier)) end
function M.pkce()
  local verifier = random_b64url(32)
  return verifier, M.challenge(verifier)
end
M.b64url = b64url

-- split(url) -> origin, path (no query, fragment or trailing slash)
local function split(url)
  local origin, path = tostring(url):match("^(https?://[^/?#]+)([^?#]*)")
  if not origin then return nil end
  origin = origin:lower()
  path = path:gsub("/+$", "")
  return origin, path
end

-- The canonical form of a server URL: what a token is bound to, and what is
-- sent as `resource`.
function M.canonical(url)
  local o, p = split(url)
  if not o then return nil end
  return o .. p
end

function M.key(url)
  local c = M.canonical(url)
  if not c then return nil end
  return require("hash_c").sha256(c):sub(1, 16):upper()
end

function M.secret_names(url)
  local k = M.key(url)
  if not k then return nil end
  return { at = "MCPOAUTH_" .. k .. "_AT", rt = "MCPOAUTH_" .. k .. "_RT", cs = "MCPOAUTH_" .. k .. "_CS" }
end

local function has_secret(name)
  local a = rawget(_G, "auth")
  if not (a and a.has_secret) then return false end
  local ok, v = pcall(a.has_secret, name)
  return ok and v == true
end
local function clear_secret(name)
  local a = rawget(_G, "auth")
  if a and a.set_secret then pcall(a.set_secret, name, "") end
end

-- A token is sent only over https, except to this machine: an authorization
-- server on plain http elsewhere would put every token on the wire in clear.
local function endpoint_ok(u)
  if type(u) ~= "string" then return false end
  if u:match("^https://") then return true end
  local host = u:match("^http://([^/:?#]+)")
  return host == "127.0.0.1" or host == "localhost" or host == "[::1]"
end
M.endpoint_ok = endpoint_ok

-- ---- the record beside the auth file -----------------------------------------------
local function dir()
  local a = rawget(_G, "auth")
  local p = a and a.path and a.path() or nil
  return (p and p:match("^(.*)/[^/]*$")) or "."
end
function M.meta_path() return dir() .. "/mcp-oauth.json" end

function M.read_all()
  local f = io.open(M.meta_path(), "r")
  if not f then return {} end
  local s = f:read("a"); f:close()
  local ok, t = pcall(json.decode, s or "")
  return ok and type(t) == "table" and t or {}
end

-- Written to a temporary file and renamed over, so a reader in another
-- process never sees half a file.
local function write_all(t)
  local path = M.meta_path()
  local tmp = path .. ".tmp" .. tostring(sys and sys.pid and sys.pid() or math.random(1, 1e9))
  local f, e = io.open(tmp, "w")
  if not f then return nil, e end
  f:write(json.encode(t), "\n"); f:close()
  os.execute("chmod 600 '" .. tmp:gsub("'", "'\\''") .. "' 2>/dev/null")
  local ok, re = os.rename(tmp, path)
  if not ok then os.remove(tmp); return nil, re end
  return true
end

function M.record(url)
  local k = M.key(url)
  return k and M.read_all()[k] or nil
end

local function put_record(url, rec)
  local all = M.read_all()
  all[M.key(url)] = rec
  return write_all(all)
end

-- ---- HTTP -------------------------------------------------------------------------
local function get_json(url)
  if not (http and http.request) then return nil end
  local ok, status, body = pcall(http.request, { url = url, method = "GET", timeout = M.TIMEOUT,
    headers = { "Accept: application/json", "MCP-Protocol-Version: " .. M.PROTOCOL_VERSION } })
  if not ok or status ~= 200 then return nil end
  local okj, t = pcall(json.decode, body or "")
  return okj and type(t) == "table" and t or nil
end

-- The reason an authorization server gave, from an error answer. Only the
-- RFC 6749 fields are read; a body is never echoed whole.
local function oauth_error(status, body)
  local okj, t = pcall(json.decode, body or "")
  if okj and type(t) == "table" and type(t.error) == "string" then
    local d = type(t.error_description) == "string" and (": " .. t.error_description:sub(1, 200)) or ""
    return t.error .. d, t.error
  end
  return "HTTP " .. tostring(status), nil
end

-- ---- discovery --------------------------------------------------------------------
-- discover(url) -> meta | nil, why. meta = { resource, issuer,
-- authorization_endpoint, token_endpoint, device_authorization_endpoint,
-- registration_endpoint, scopes_supported }
function M.discover(url)
  local origin, path = split(url)
  if not origin then return nil, "not an http(s) url" end
  local prm = (path ~= "" and get_json(origin .. "/.well-known/oauth-protected-resource" .. path))
    or get_json(origin .. "/.well-known/oauth-protected-resource")
  local issuer = origin
  local resource = M.canonical(url)
  local scopes
  if prm then
    if type(prm.authorization_servers) == "table" and type(prm.authorization_servers[1]) == "string" then
      issuer = prm.authorization_servers[1]
    end
    if type(prm.resource) == "string" and prm.resource ~= "" then resource = prm.resource end
    if type(prm.scopes_supported) == "table" then scopes = prm.scopes_supported end
  end
  local io_, ip = split(issuer)
  if not io_ then return nil, "the authorization server is not an http(s) url" end
  local as
  local tries = {}
  if ip ~= "" then
    tries[#tries + 1] = io_ .. "/.well-known/oauth-authorization-server" .. ip
    tries[#tries + 1] = io_ .. "/.well-known/openid-configuration" .. ip
    tries[#tries + 1] = io_ .. ip .. "/.well-known/openid-configuration"
  else
    tries[#tries + 1] = io_ .. "/.well-known/oauth-authorization-server"
    tries[#tries + 1] = io_ .. "/.well-known/openid-configuration"
  end
  for _, u in ipairs(tries) do
    as = get_json(u)
    if as then break end
  end
  local meta = { resource = resource, issuer = issuer }
  if as then
    meta.issuer = type(as.issuer) == "string" and as.issuer or issuer
    meta.authorization_endpoint = as.authorization_endpoint
    meta.token_endpoint = as.token_endpoint
    meta.device_authorization_endpoint = as.device_authorization_endpoint
    meta.registration_endpoint = as.registration_endpoint
    meta.scopes_supported = scopes or as.scopes_supported
    -- PKCE S256 is mandatory for MCP; a server that lists methods without it
    -- is one this client cannot sign in to safely
    if type(as.code_challenge_methods_supported) == "table" then
      local s256 = false
      for _, m in ipairs(as.code_challenge_methods_supported) do if m == "S256" then s256 = true end end
      meta.no_s256 = not s256
    end
  elseif not prm then
    -- the 2025-03-26 MCP defaults, for a server older than the metadata
    meta.authorization_endpoint = origin .. "/authorize"
    meta.token_endpoint = origin .. "/token"
    meta.registration_endpoint = origin .. "/register"
    meta.legacy = true
  else
    return nil, "no authorization server metadata at " .. issuer
  end
  if not endpoint_ok(meta.token_endpoint) then
    return nil, "the token endpoint is missing or not https"
  end
  for _, f in ipairs({ "authorization_endpoint", "device_authorization_endpoint", "registration_endpoint" }) do
    if meta[f] ~= nil and not endpoint_ok(meta[f]) then meta[f] = nil end
  end
  return meta
end

-- ---- client registration (RFC 7591) -------------------------------------------------
-- register(meta, names, redirect_uri|nil, device) -> client | nil, why.
-- client = { client_id, secret = bool, auth_method }
function M.register(meta, names, redirect_uri, device)
  if not meta.registration_endpoint then
    return nil, "the server does not offer client registration; pass --client-id"
  end
  local grants = { "refresh_token" }
  table.insert(grants, 1, device and "urn:ietf:params:oauth:grant-type:device_code" or "authorization_code")
  local body = { client_name = M.CLIENT_NAME, grant_types = grants,
    token_endpoint_auth_method = "none", response_types = device and {} or { "code" } }
  if redirect_uri then body.redirect_uris = { redirect_uri } end
  if type(meta.scopes_supported) == "table" and #meta.scopes_supported > 0 then
    body.scope = table.concat(meta.scopes_supported, " ")
  end
  local ok, status, resp = pcall(http.request, { url = meta.registration_endpoint, method = "POST",
    timeout = M.TIMEOUT, body = json.encode(body),
    headers = { "Content-Type: application/json", "Accept: application/json" },
    seal = { client_secret = names.cs } })
  if not ok then return nil, "client registration failed" end
  if status == nil then return nil, "cannot reach " .. meta.registration_endpoint .. ": " .. tostring(resp) end
  if status ~= 200 and status ~= 201 then
    return nil, "client registration refused: " .. (oauth_error(status, resp))
  end
  local okj, t = pcall(json.decode, resp or "")
  if not (okj and type(t) == "table" and type(t.client_id) == "string" and t.client_id ~= "") then
    return nil, "client registration answered no client_id"
  end
  local secret = t.client_secret == "[sealed]"
  return { client_id = t.client_id, secret = secret,
    auth_method = secret and (t.token_endpoint_auth_method or "client_secret_post") or "none" }
end

-- ---- the token endpoint ------------------------------------------------------------------
-- token_request(rec, names, fields, refresh) -> answer | nil, why, code.
-- fields are { {k, v}, ... } sent as written; the refresh token and client
-- secret go in as ${NAME} references that C fills in (secret_body).
local function token_request(rec, names, fields, use_refresh)
  local body = form(fields)
  if use_refresh then body = body .. "&refresh_token=${" .. names.rt .. "}" end
  if rec.client_secret and rec.auth_method == "client_secret_post" then
    body = body .. "&client_secret=${" .. names.cs .. "}"
  end
  local ok, status, resp = pcall(http.request, { url = rec.token_endpoint, method = "POST",
    timeout = M.TIMEOUT, body = body, secret_body = true,
    headers = { "Content-Type: application/x-www-form-urlencoded", "Accept: application/json" },
    seal = { access_token = names.at, refresh_token = names.rt } })
  if not ok then return nil, "the token request failed" end
  if status == nil then return nil, "cannot reach the token endpoint: " .. tostring(resp) end
  if status < 200 or status >= 300 then
    local why, code = oauth_error(status, resp)
    return nil, why, code
  end
  local okj, t = pcall(json.decode, resp or "")
  if not (okj and type(t) == "table") then return nil, "the token endpoint answered no JSON" end
  if t.access_token ~= "[sealed]" then return nil, "the token endpoint answered no access_token" end
  if type(t.token_type) == "string" and t.token_type:lower() ~= "bearer" then
    return nil, "the token endpoint answered a " .. t.token_type .. " token, not a bearer token"
  end
  return t
end

local function settle(rec, answer)
  local t = now()
  rec.obtained_at = t
  rec.expires_at = tonumber(answer.expires_in) and (t + math.floor(tonumber(answer.expires_in))) or nil
  if type(answer.scope) == "string" then rec.scope = answer.scope end
  if answer.refresh_token == "[sealed]" then rec.refresh = true end
  return rec
end

-- ---- sign-in -----------------------------------------------------------------------------
-- The browser: BOGGART_BROWSER (a command the URL is appended to), else the
-- platform's opener. Run in the background: the loopback listener has to be
-- serviced while the browser talks to it.
function M.open_browser(url)
  local cmd = os.getenv("BOGGART_BROWSER")
  if not cmd or cmd == "" then
    if package.config:sub(1, 1) == "\\" then cmd = "start \"\""
    elseif (io.popen("uname -s 2>/dev/null"):read("l") or "") == "Darwin" then cmd = "open"
    else cmd = "xdg-open" end
  end
  if cmd == "none" then return false end
  os.execute(cmd .. " '" .. url:gsub("'", "'\\''") .. "' >/dev/null 2>&1 &")
  return true
end

local PAGE_OK = "<!doctype html><title>boggart</title><p>Signed in. You can close this tab and return to the terminal.</p>"
local PAGE_FAIL = "<!doctype html><title>boggart</title><p>Sign-in failed. Return to the terminal for details.</p>"

-- listen(port) -> server, port, wait(timeout) -> query table | nil, why
local function listen(port, state)
  local U = uv()
  local server = U.new_tcp()
  local okb, be = server:bind("127.0.0.1", port or 0)
  if not okb then server:close(); return nil, "cannot listen on 127.0.0.1:" .. tostring(port or 0) .. ": " .. tostring(be) end
  local result
  server:listen(16, function(err)
    if err then return end
    local c = U.new_tcp()
    if not server:accept(c) then c:close(); return end
    local buf = ""
    c:read_start(function(e, chunk)
      if e or not chunk then c:close(); return end
      buf = buf .. chunk
      if #buf > 16384 then c:close(); return end
      if not buf:find("\r\n\r\n", 1, true) then return end
      c:read_stop()
      local target = buf:match("^GET (%S+) HTTP/")
      local q = target and target:match("^/callback%?(.*)$")
      local code, page = "404 Not Found", "not found"
      if q then
        local t = parse_query(q)
        -- a request without our state is not the redirect we are waiting
        -- for (a stale tab, a probe): answer it and keep waiting
        if t.state == state then
          result = t
          if t.error then code, page = "400 Bad Request", PAGE_FAIL else code, page = "200 OK", PAGE_OK end
        else
          code, page = "400 Bad Request", PAGE_FAIL
        end
      end
      c:write("HTTP/1.1 " .. code .. "\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: "
        .. #page .. "\r\nConnection: close\r\n\r\n" .. page, function() c:close() end)
    end)
  end)
  local addr = server:getsockname()
  local function wait(timeout_s)
    local timer = U.new_timer()
    timer:start(100, 100, function() end)   -- so run("once") returns to check the clock
    local deadline = U.hrtime() + timeout_s * 1e9
    while not result and U.hrtime() < deadline do U.run("once") end
    -- one more turn so the browser gets its page before the socket closes
    local flush = U.hrtime() + 2e8
    while U.hrtime() < flush do U.run("once") end
    timer:stop(); timer:close()
    server:close()
    U.run("nowait")
    if not result then return nil, "no answer from the browser within " .. timeout_s .. " s" end
    return result
  end
  return server, addr and addr.port, wait
end

local function say(opts, s)
  if opts.say then opts.say(s) else io.stderr:write(s, "\n"); io.stderr:flush() end
end

local function base_record(name, url, meta, client)
  return { server = name, url = M.canonical(url), resource = meta.resource, issuer = meta.issuer,
    authorization_endpoint = meta.authorization_endpoint, token_endpoint = meta.token_endpoint,
    device_authorization_endpoint = meta.device_authorization_endpoint,
    client_id = client.client_id, client_secret = client.secret or nil,
    auth_method = client.auth_method or "none", registered = client.registered or nil }
end

local function scope_for(opts, meta)
  if opts.scope and opts.scope ~= "" then return opts.scope end
  if type(meta.scopes_supported) == "table" and #meta.scopes_supported > 0 then
    return table.concat(meta.scopes_supported, " ")
  end
  return nil
end

-- login(name, url, opts) -> record | nil, why.
-- opts: device, client_id, scope, callback_port, timeout_s, say(fn), open(fn)
function M.login(name, url, opts)
  opts = opts or {}
  if not (http and http.request) then return nil, "http is unavailable" end
  local names = M.secret_names(url)
  if not names then return nil, "not an http(s) url" end
  local meta, why = M.discover(url)
  if not meta then return nil, why end
  local scope = scope_for(opts, meta)
  local timeout = opts.timeout_s or M.LOGIN_TIMEOUT_S

  if opts.device then
    if not meta.device_authorization_endpoint then
      return nil, "the authorization server offers no device sign-in; try without --device"
    end
    local client = opts.client_id and { client_id = opts.client_id, auth_method = "none" }
    if not client then
      local c, rerr = M.register(meta, names, nil, true)
      if not c then return nil, rerr end
      client = c; client.registered = true
    end
    local rec = base_record(name, url, meta, client)
    local ok, status, resp = pcall(http.request, { url = meta.device_authorization_endpoint, method = "POST",
      timeout = M.TIMEOUT, headers = { "Content-Type: application/x-www-form-urlencoded", "Accept: application/json" },
      body = form({ { "client_id", client.client_id }, { "scope", scope }, { "resource", meta.resource } }) })
    if not ok or status ~= 200 then
      return nil, "device sign-in refused: " .. (ok and oauth_error(status, resp) or "the request failed")
    end
    local okj, d = pcall(json.decode, resp or "")
    if not (okj and type(d) == "table" and type(d.device_code) == "string" and type(d.user_code) == "string") then
      return nil, "the device endpoint answered no device_code"
    end
    local uri = d.verification_uri_complete or d.verification_uri or d.verification_url
    say(opts, string.format("To sign in to %s, open %s and enter the code %s", name, tostring(uri), d.user_code))
    local interval = math.max(1, tonumber(d.interval) or 5)
    local deadline = now() + math.min(timeout, tonumber(d.expires_in) or timeout)
    local device_code = d.device_code
    d = nil
    while true do
      if now() > deadline then return nil, "the device code expired before sign-in finished" end
      uv().sleep(interval * 1000)
      local answer, terr, code = token_request(rec, names, {
        { "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
        { "device_code", device_code }, { "client_id", client.client_id }, { "resource", meta.resource } })
      if answer then
        device_code = nil
        settle(rec, answer)
        local okp, perr = put_record(url, rec)
        if not okp then return nil, "signed in, but cannot write " .. M.meta_path() .. ": " .. tostring(perr) end
        return rec
      end
      if code == "slow_down" then interval = interval + 5
      elseif code ~= "authorization_pending" then
        return nil, "device sign-in failed: " .. tostring(terr)
      end
    end
  end

  if not meta.authorization_endpoint then return nil, "the authorization server has no authorization endpoint" end
  if meta.no_s256 then return nil, "the authorization server does not support PKCE S256" end
  local state = random_b64url(16)
  local server, port, wait = listen(opts.callback_port, state)
  if not server then return nil, port end
  local redirect = "http://127.0.0.1:" .. tostring(port) .. "/callback"
  local client = opts.client_id and { client_id = opts.client_id, auth_method = "none" }
  if not client then
    local c, rerr = M.register(meta, names, redirect, false)
    if not c then server:close(); uv().run("nowait"); return nil, rerr end
    client = c; client.registered = true
  end
  local rec = base_record(name, url, meta, client)
  local verifier, challenge = M.pkce()
  local sep = meta.authorization_endpoint:find("?", 1, true) and "&" or "?"
  local authorize = meta.authorization_endpoint .. sep .. form({
    { "response_type", "code" }, { "client_id", client.client_id }, { "redirect_uri", redirect },
    { "code_challenge", challenge }, { "code_challenge_method", "S256" }, { "state", state },
    { "scope", scope }, { "resource", meta.resource } })
  say(opts, "To sign in to " .. name .. ", open this URL in a browser (trying to open it for you):\n  " .. authorize)
  ;(opts.open or M.open_browser)(authorize)
  local q, werr = wait(timeout)
  if not q then return nil, werr end
  if q.error then
    return nil, "the authorization server refused: " .. tostring(q.error)
      .. (q.error_description and (": " .. q.error_description:sub(1, 200)) or "")
  end
  if type(q.code) ~= "string" or q.code == "" then return nil, "the redirect carried no code" end
  local answer, terr = token_request(rec, names, {
    { "grant_type", "authorization_code" }, { "code", q.code }, { "redirect_uri", redirect },
    { "client_id", client.client_id }, { "code_verifier", verifier }, { "resource", meta.resource } })
  q, verifier = nil, nil
  if not answer then return nil, "the code exchange failed: " .. tostring(terr) end
  settle(rec, answer)
  local okp, perr = put_record(url, rec)
  if not okp then return nil, "signed in, but cannot write " .. M.meta_path() .. ": " .. tostring(perr) end
  return rec
end

-- ---- refresh, under a claim -------------------------------------------------------------
local function lock_path(url) return dir() .. "/mcp-oauth-" .. M.key(url) .. ".lock" end

-- claim(path) -> true | false. mkdir either makes the directory or fails
-- because it exists, in one step, across processes.
local function claim(path)
  local U = uv()
  if U.fs_mkdir(path, 448) then return true end
  local st = U.fs_stat(path)
  if st and st.mtime and now() - st.mtime.sec > M.CLAIM_STALE_S then
    U.fs_rmdir(path)
    return U.fs_mkdir(path, 448) and true or false
  end
  return false
end
local function release(path) uv().fs_rmdir(path) end
M.lock_path = lock_path

local function fresh(rec)
  return rec and has_secret(M.secret_names(rec.url).at)
    and (not rec.expires_at or rec.expires_at - now() > M.SKEW_S)
end

-- refresh(url, force) -> record | nil, why. force refreshes even a token
-- that has not reached its expiry (the server answered 401 to it).
function M.refresh(url, force)
  local names = M.secret_names(url)
  if not names then return nil, "not an http(s) url" end
  local rec = M.record(url)
  if not rec then return nil, "not signed in" end
  if not has_secret(names.rt) then return nil, "no refresh token; sign in again" end
  local seen = rec.obtained_at
  local lock = lock_path(url)
  if not claim(lock) then
    -- another process is refreshing: its answer is ours too
    local U = uv()
    local deadline = now() + M.CLAIM_WAIT_S
    while now() < deadline and U.fs_stat(lock) do U.sleep(100) end
    local r2 = M.record(url)
    if r2 and r2.obtained_at ~= seen and fresh(r2) then return r2 end
    if not claim(lock) then return nil, "another process holds the refresh claim" end
  end
  local ok, res, why = pcall(function()
    -- re-read under the claim: the holder before us may have just finished
    local cur = M.record(url) or rec
    if cur.obtained_at ~= seen and fresh(cur) then return cur end
    if not force and fresh(cur) then return cur end
    local answer, terr, code = token_request(cur, names, {
      { "grant_type", "refresh_token" }, { "client_id", cur.client_id }, { "resource", cur.resource } }, true)
    if not answer then
      if code == "invalid_grant" then
        -- the refresh token is dead; keeping it would only fail again
        clear_secret(names.rt); clear_secret(names.at)
        cur.refresh = nil; cur.expires_at = 0
        put_record(url, cur)
        return nil, "the refresh token was refused (" .. tostring(terr) .. "); sign in again"
      end
      return nil, "refresh failed: " .. tostring(terr)
    end
    settle(cur, answer)
    cur.refreshed_at = cur.obtained_at
    local okp, perr = put_record(url, cur)
    if not okp then return nil, "refreshed, but cannot write " .. M.meta_path() .. ": " .. tostring(perr) end
    return cur
  end)
  release(lock)
  if not ok then return nil, tostring(res) end
  return res, why
end

-- ---- what mcphost uses ------------------------------------------------------------------
-- Is there a token for this url at all (fresh or not)?
function M.has_token(url)
  local names = M.secret_names(url)
  return names ~= nil and (has_secret(names.at) or has_secret(names.rt)) and M.record(url) ~= nil
end

function M.can_refresh(url)
  local names = M.secret_names(url)
  return names ~= nil and has_secret(names.rt) and M.record(url) ~= nil
end

-- ensure_fresh(url) -> true | nil, why: refresh a token about to expire.
function M.ensure_fresh(url)
  local rec = M.record(url)
  if not rec then return nil, "not signed in" end
  if fresh(rec) then return true end
  if not M.can_refresh(url) then return nil, "the token has expired; sign in again" end
  local r, why = M.refresh(url, false)
  if not r then return nil, why end
  return true
end

-- The header line that carries the token: a ${NAME} reference src/lmcp.c
-- fills in, so the value never passes through here.
function M.header(url)
  local names = M.secret_names(url)
  if not (names and has_secret(names.at)) then return nil end
  return "Authorization: Bearer ${" .. names.at .. "}"
end

local function ago(s)
  s = math.abs(s)
  if s < 120 then return s .. "s" end
  if s < 7200 then return math.floor(s / 60) .. "m" end
  if s < 172800 then return math.floor(s / 3600) .. "h" end
  return math.floor(s / 86400) .. "d"
end

-- status(url) -> one line for `mcp servers` and doctor; never a value.
function M.status(url)
  local rec = M.record(url)
  local names = M.secret_names(url)
  if not (rec and names) then return "none" end
  local at, rt = has_secret(names.at), has_secret(names.rt)
  if not at and not rt then return "signed out" end
  local exp = rec.expires_at
  local line
  if not at then line = "expired"
  elseif not exp then line = "signed in"
  elseif exp > now() then line = "signed in, expires in " .. ago(exp - now())
  else line = "expired " .. ago(now() - exp) .. " ago" end
  if rt then line = line .. ", refreshable" end
  return line
end

-- summary() -> "N servers signed in" for doctor.
function M.summary()
  local n = 0
  for _, rec in pairs(M.read_all()) do
    if type(rec) == "table" and rec.url then
      local names = M.secret_names(rec.url)
      if names and (has_secret(names.at) or has_secret(names.rt)) then n = n + 1 end
    end
  end
  if n == 0 then return "none" end
  return n .. (n == 1 and " server" or " servers") .. " signed in"
end

-- logout(url): forget the tokens, the client secret and the record.
function M.logout(url)
  local names = M.secret_names(url)
  if not names then return nil, "not an http(s) url" end
  clear_secret(names.at); clear_secret(names.rt); clear_secret(names.cs)
  local all = M.read_all()
  local had = all[M.key(url)] ~= nil
  all[M.key(url)] = nil
  local ok, e = write_all(all)
  if not ok then return nil, e end
  return had
end

return M
