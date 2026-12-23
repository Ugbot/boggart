-- tests/mcp_oauth.lua -- OAuth for upstream HTTP MCP servers (BBONE-151),
-- against a stand-in protected server (tests/fixtures/http/oauth_mcp_server.py)
-- imported from a private HOME's ~/.claude.json, driven through the CLI:
--
--   * PKCE: the S256 challenge of RFC 7636's own example verifier
--   * unsigned: the server is down with "requires authorization" and the
--     hint names `boggart mcp auth NAME`
--   * auth code: `mcp auth` discovers the server (RFC 9728 + 8414), registers
--     a client (RFC 7591), follows the browser through the loopback redirect,
--     and the server then connects with the token
--   * refresh: a revoked access token is refreshed after one 401; a token
--     near expiry is refreshed BEFORE connecting (no 401 at all); a stale
--     refresh claim left by a dead process is taken over and released;
--     a refused refresh token is forgotten and the hint says sign in again
--   * device: `mcp auth --device` prints the user code and polls through
--     authorization_pending
--   * secrets: no token, code or device code the server issued appears in any
--     output, doctor, the auth file, mcp-oauth.json or anything else under
--     either home; doctor says how many servers are signed in
--   * a live claim: two processes meet a revoked token at once; one refreshes
--     (slowly, holding its claim), the other waits on the live claim and
--     uses the token the first stored, so the rotating refresh token is
--     spent once
--   * WWW-Authenticate: with metadata only where the 401's resource_metadata
--     points, sign-in still finds the authorization server
--   * CIMD: with no registration endpoint and a server that takes client ID
--     metadata documents, the configured document URL is the client id; the
--     document hosted there is the one `mcp auth --client-metadata` printed,
--     --check passes it and names each fault of a wrong one, and there is no
--     default URL until one is published
--   * --logout revokes the tokens at the server (RFC 7009) and forgets them
--   * 6000-byte access and refresh tokens are stored, sent and refreshed
--   * serve's POST /mcp/servers/NAME/auth and .../logout over real HTTP: the
--     202 carries the URL (or the device code), the serve's loop finishes
--     the sign-in, logout revokes and the row reads down; no token in the log
--   * the async path seals: http.begin with seal and secret_body, run as a
--     scheduler would, stores the answer's tokens and hands Lua "[sealed]"
--
-- Exits 77 without BOGGART_TEST_BIN or a POSIX shell; 1 without python3.
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("mcp_oauth: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n"); os.exit(77)
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function run(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\""); local s = p:read("a"); p:close()
  local out, code = s:match("^(.-)::(%d+)%s*$")
  return out or s, tonumber(code)
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local O = require("mcpoauth")

-- RFC 7636 appendix B
ck(O.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
  "the S256 challenge matches RFC 7636's example")
local v, c = O.pkce()
ck(#v == 43 and v:match("^[%w%-_]+$") and O.challenge(v) == c, "pkce() makes a 43-char verifier and its challenge")
ck(O.key("https://Example.com/mcp/") == O.key("https://example.com/mcp"), "the key ignores host case and a trailing slash")
ck(O.key("https://example.com/mcp") ~= O.key("https://example.org/mcp"), "another host is another key")
ck(not O.endpoint_ok("http://auth.example.com/token") and O.endpoint_ok("http://127.0.0.1:9/token")
  and O.endpoint_ok("https://auth.example.com/token"), "tokens go over https, or plain http only to this machine")
do
  local c = O.parse_challenge('Bearer error="invalid_token", resource_metadata="https://x.example/prm", scope=mcp')
  ck(c.resource_metadata == "https://x.example/prm" and c.scope == "mcp" and c.error == "invalid_token",
    "a WWW-Authenticate challenge's params are read, quoted or not")
  ck(next(O.parse_challenge('Basic realm="x"')) == nil, "a non-Bearer challenge gives nothing")
  local d = O.client_metadata_document("https://example.com/boggart.json")
  ck(d.client_id == "https://example.com/boggart.json" and d.token_endpoint_auth_method == "none"
    and d.redirect_uris[1] == "http://127.0.0.1/callback", "the CIMD document names itself and a portless loopback redirect")
  local U = "https://example.com/boggart.json"
  ck(O.check_client_metadata(d, U) == true, "the document boggart makes passes its own check")
  local function bad(change, url, want)
    local doc = O.client_metadata_document(U)
    for k, v in pairs(change) do doc[k] = v end
    local good, why = O.check_client_metadata(doc, url)
    why = table.concat(why or {}, "; ")
    ck(good == nil and why:find(want, 1, true), "refused: " .. want .. " [" .. why .. "]")
  end
  bad({}, "https://example.com/other.json", "not the document's own URL")
  bad({}, U .. "/", "not the document's own URL")
  bad({ redirect_uris = { "http://127.0.0.1:8080/callback" } }, U, "does not list http://127.0.0.1/callback")
  bad({ redirect_uris = { "http://127.0.0.1/callback", "https://evil.example/cb" } }, U, "not loopback http")
  bad({ redirect_uris = { "http://127.0.0.1/callback", "http://127.0.0.1@evil.example/callback" } }, U, "not loopback http")
  bad({ redirect_uris = "http://127.0.0.1/callback" }, U, "does not list http://127.0.0.1/callback")
  bad({ grant_types = { "authorization_code" } }, U, "grant_types does not list refresh_token")
  bad({ response_types = {} }, U, "response_types does not list code")
  bad({ token_endpoint_auth_method = "client_secret_post" }, U, "token_endpoint_auth_method is not none")
  bad({ client_secret = "x" }, U, "client_secret")
  ck(O.check_client_metadata("nope", U) == nil, "a document that is no object is refused")
  for _, x in ipairs({ "http://example.com/c.json", "https://example.com", "https://example.com/",
    "https://u:p@example.com/c.json", "https://example.com/c.json#x", "https://example.com?x=/c.json",
    "https://example.com/a/../c.json", "https://example.com/%2E%2e/c.json", "https:///c.json",
    "http://127.0.0.1:x@example.com/c.json", "https://example.com/a b" }) do
    ck(O.client_metadata_url_problem(x) ~= nil, "not a client id URL: " .. x)
    ck(O.client_metadata_url({ client_metadata_url = x }) == nil, "and never sent as one: " .. x)
  end
  ck(O.client_metadata_url({ client_metadata_url = U }) == U, "a configured document URL is used")
  ck(O.client_metadata_url_problem(U .. "?v=1") == nil, "a query is discouraged, not forbidden: it is taken")
  if not os.getenv("BOGGART_OAUTH_CLIENT_METADATA_URL") then
    ck(O.DEFAULT_CLIENT_METADATA_URL == false and O.client_metadata_url({}) == nil,
      "no default document is hosted, so none is assumed")
    O.DEFAULT_CLIENT_METADATA_URL = "https://example.com/default.json"
    ck(O.client_metadata_url({}) == "https://example.com/default.json", "a default, once set, is used")
    ck(O.client_metadata_url({ client_metadata_url = U }) == U, "and a configured URL wins over it")
    O.DEFAULT_CLIENT_METADATA_URL = false
  end
end

math.randomseed(os.time() + math.floor(os.clock() * 1e6))
local root = string.format("/tmp/mcpoauth-%d", math.random(1, 1e8))
local HOME, BH = root .. "/home", root .. "/bh"
sys.mkdir_p(HOME); sys.mkdir_p(BH)
os.execute(string.format("chmod 700 %q %q %q", root, HOME, BH))
local cwd = io.popen("pwd"):read("l")

local srv = io.popen(string.format("python3 %q", cwd .. "/tests/fixtures/http/oauth_mcp_server.py"), "r")
local port = tonumber(srv:read("l"))
if not ck(port ~= nil, "the stand-in server started (python3 on PATH?)") then os.exit(1) end
local base = "http://127.0.0.1:" .. port
local URL = base .. "/mcp"

local function get(path)
  local st, body = http.request({ url = base .. path, method = "GET", timeout = 10 })
  if st ~= 200 then return {} end
  return json.decode(body)
end

do
  local f = assert(io.open(HOME .. "/.claude.json", "w"))
  f:write(json.encode({ mcpServers = { remote = { type = "http", url = URL } } }))
  f:close()
end

local env = string.format("env -u ANTHROPIC_BASE_URL HOME=%q BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key "
  .. "BOGGART_BROWSER=%q", HOME, BH, "curl -s -L -o /dev/null")
local outputs = {}
local function boggart(args)
  local out, code = run("</dev/null " .. env .. " " .. q(bin) .. " " .. args)
  outputs[#outputs + 1] = out
  return out, code
end
local function probe()
  local out = boggart("mcp servers --probe")
  return out, out:match("remote%s+%S+%s+(%S+)"), out
end

local function body()
  -- not signed in
  local out, state = probe()
  ck(state == "down", "unsigned: the server is down (" .. tostring(state) .. ") [" .. oneline(out) .. "]")
  ck(out:find("requires authorization", 1, true), "unsigned: says it requires authorization [" .. oneline(out) .. "]")
  ck(out:find("boggart mcp auth remote", 1, true), "unsigned: names the command that signs in")
  out = boggart("mcp auth remote --status")
  ck(out:find("remote: none", 1, true), "status before sign-in is none [" .. oneline(out) .. "]")

  -- authorization code + PKCE through the loopback redirect
  local code
  out, code = boggart("mcp auth remote")
  ck(code == 0, "mcp auth exits 0 (" .. tostring(code) .. ") [" .. oneline(out) .. "]")
  ck(out:find("remote: signed in, expires in", 1, true) and out:find("refreshable", 1, true),
    "mcp auth reports signed in and refreshable [" .. oneline(out) .. "]")
  ck(out:find("code_challenge_method=S256", 1, true), "the authorize URL asks for S256")
  local st = get("/stats")
  ck(st.registrations == 1, "one client was registered (" .. tostring(st.registrations) .. ")")

  out, state = probe()
  ck(state == "connected", "signed in: the server connects (" .. tostring(state) .. ") [" .. oneline(out) .. "]")
  ck(out:find("oauth: signed in", 1, true), "mcp servers shows the oauth state")
  local s1 = get("/stats")
  ck(s1.refreshes == 0, "a fresh token is not refreshed (" .. tostring(s1.refreshes) .. ")")

  -- a revoked access token: one 401, one forced refresh, connected
  get("/control?revoke=access")
  local u0 = get("/stats").unauthorized
  out, state = probe()
  ck(state == "connected", "after a revoke the server reconnects via refresh [" .. oneline(out) .. "]")
  local s2 = get("/stats")
  ck(s2.refreshes == 1, "exactly one refresh after a 401 (" .. tostring(s2.refreshes) .. ")")
  ck(s2.unauthorized - u0 >= 1, "the revoked token did meet a 401 first")

  -- a token about to expire is refreshed before connecting: no 401
  get("/control?expires=30")
  get("/control?revoke=access")
  out, state = probe()   -- 401, forced refresh: the new token lives 30 s, inside the skew
  local u1 = get("/stats").unauthorized
  local r1 = get("/stats").refreshes
  out, state = probe()
  local s3 = get("/stats")
  ck(state == "connected", "a near-expiry token still connects [" .. oneline(out) .. "]")
  ck(s3.refreshes == r1 + 1, "a near-expiry token is refreshed (" .. tostring(r1) .. " -> " .. tostring(s3.refreshes) .. ")")
  ck(s3.unauthorized == u1, "the proactive refresh meant no 401 (" .. tostring(u1) .. " -> " .. tostring(s3.unauthorized) .. ")")

  -- a claim left by a process that died is taken over and released
  local lock = BH .. "/mcp-oauth-" .. O.key(URL) .. ".lock"
  sys.mkdir_p(lock)
  os.execute("touch -t 200001010000 " .. q(lock))
  out, state = probe()
  local s4 = get("/stats")
  ck(state == "connected" and s4.refreshes == s3.refreshes + 1,
    "a stale claim is taken over and the refresh happens [" .. oneline(out) .. "]")
  ck(sys.stat(lock) == nil, "the claim is released after the refresh")
  get("/control?expires=3600")
  get("/control?revoke=access")
  probe()

  -- a refused refresh token: forgotten, and the hint says sign in again
  get("/control?revoke=access")
  get("/control?revoke=refresh")
  out, state = probe()
  ck(state == "down" and out:find("boggart mcp auth remote", 1, true),
    "a dead refresh token leaves the server down with the sign-in hint [" .. oneline(out) .. "]")
  out = boggart("mcp auth remote --status")
  ck(out:find("signed out", 1, true) or out:find("expired", 1, true),
    "status after a refused refresh is not signed in [" .. oneline(out) .. "]")

  -- the device grant
  out, code = boggart("mcp auth remote --device")
  ck(code == 0, "mcp auth --device exits 0 (" .. tostring(code) .. ") [" .. oneline(out) .. "]")
  ck(out:find("WDJB-MJHT", 1, true) and out:find(base .. "/device", 1, true),
    "the device flow prints the code and where to enter it [" .. oneline(out) .. "]")
  out, state = probe()
  ck(state == "connected", "signed in by device: the server connects [" .. oneline(out) .. "]")

  -- doctor
  out = boggart("doctor")
  ck(out:find("mcp oauth%s+1 server signed in"), "doctor counts the signed-in server ["
    .. oneline(out:match("[^\n]*mcp oauth[^\n]*")) .. "]")

  -- no secret anywhere it must not be
  local issued = get("/stats").issued or {}
  ck(#issued >= 8, "the server issued tokens (" .. #issued .. ")")
  local blob = table.concat(outputs, "\n")
  local leaked = {}
  for _, tok in ipairs(issued) do
    if blob:find(tok, 1, true) then leaked[#leaked + 1] = tok:match("^[^-]+") .. " in output" end
  end
  local listf = root .. "/issued.txt"
  local f = assert(io.open(listf, "w")); f:write(table.concat(issued, "\n"), "\n"); f:close()
  local hits = io.popen("grep -rlF -f " .. q(listf) .. " " .. q(HOME) .. " " .. q(BH) .. " 2>/dev/null"):read("a")
  if hits ~= "" then leaked[#leaked + 1] = "files: " .. oneline(hits) end
  ck(#leaked == 0, "no issued token, code or device code leaks: " .. table.concat(leaked, ", "))
  local meta = io.open(BH .. "/mcp-oauth.json"):read("a")
  ck(meta:find('"client_id"', 1, true) and meta:find("/as/token", 1, true), "mcp-oauth.json keeps the endpoints and client id")
  local _, _, _, mode = sys.stat(BH .. "/mcp-oauth.json")
  ck(mode and (mode & 0x3F) == 0, string.format("mcp-oauth.json is private (mode %o)", mode or 0))

  -- a live claim: two processes, one refresh
  get("/control?revoke=access")
  get("/control?token_delay=3")
  local r0 = get("/stats").refreshes
  local pa = io.popen("</dev/null " .. env .. " " .. q(bin) .. " mcp servers --probe 2>&1")
  local pb = io.popen("</dev/null " .. env .. " " .. q(bin) .. " mcp servers --probe 2>&1")
  local oa, ob = pa:read("a"), pb:read("a")
  pa:close(); pb:close()
  outputs[#outputs + 1] = oa; outputs[#outputs + 1] = ob
  get("/control?token_delay=0")
  local sa, sb = oa:match("remote%s+%S+%s+(%S+)"), ob:match("remote%s+%S+%s+(%S+)")
  local s5 = get("/stats")
  ck(sa == "connected" and sb == "connected", "both processes connect while one refreshes ("
    .. tostring(sa) .. ", " .. tostring(sb) .. ") [" .. oneline(oa) .. " || " .. oneline(ob) .. "]")
  ck(s5.refreshes == r0 + 1, "the waiter used the holder's token: one refresh (" .. tostring(r0)
    .. " -> " .. tostring(s5.refreshes) .. ")")

  -- logout revokes
  local rv0 = #(get("/stats").revocations or {})
  out, code = boggart("mcp auth remote --logout")
  ck(code == 0 and out:find("signed out", 1, true), "--logout signs out [" .. oneline(out) .. "]")
  ck(out:find("revoked the refresh", 1, true), "--logout says it revoked the tokens [" .. oneline(out) .. "]")
  local rv = get("/stats").revocations or {}
  ck(#rv - rv0 >= 1 and rv[rv0 + 1] == "rt", "the refresh token was revoked at the server ("
    .. table.concat(rv, ",") .. ")")
  out = boggart("mcp secret list")
  ck(not out:find("MCPOAUTH_", 1, true), "--logout leaves no token in the store [" .. oneline(out) .. "]")
  out, state = probe()
  ck(state == "down", "after --logout the server is down again")

  -- metadata only where WWW-Authenticate points
  get("/control?hint_only=1")
  out, code = boggart("mcp auth remote")
  ck(code == 0 and out:find("remote: signed in", 1, true),
    "sign-in follows the 401's resource_metadata [" .. oneline(out) .. "]")
  local paths = get("/stats").prm_paths or {}
  ck(paths[#paths] == "/meta/prm", "the hinted metadata was the one read (" .. tostring(paths[#paths]) .. ")")
  out, state = probe()
  ck(state == "connected", "signed in through the hint: the server connects [" .. oneline(out) .. "]")
  boggart("mcp auth remote --logout")
  get("/control?hint_only=0")

  -- CIMD: no registration; the document URL is the client id
  do
    local f = assert(io.open(HOME .. "/.claude.json", "w"))
    f:write(json.encode({ mcpServers = { remote = { type = "http", url = URL,
      oauth = { clientMetadataUrl = base .. "/client.json" } } } }))
    f:close()
  end
  do
    local cu = base .. "/client.json"
    local doc, dc = boggart("mcp auth --client-metadata " .. cu)
    ck(dc == 0 and pcall(json.decode, doc), "--client-metadata prints JSON [" .. oneline(doc) .. "]")
    out, code = boggart("mcp auth --client-metadata " .. cu .. " --check")
    ck(code == 1 and out:find("HTTP 404", 1, true), "--check before it is hosted says so [" .. oneline(out) .. "]")
    local function host(b)
      http.request({ url = cu, method = "POST", timeout = 10, body = b, headers = { "Content-Type: application/json" } })
    end
    host((doc:gsub("client%.json", "elsewhere.json")))
    out, code = boggart("mcp auth --client-metadata " .. cu .. " --check")
    ck(code == 1 and out:find("not the document's own URL", 1, true),
      "--check refuses a document that names another URL [" .. oneline(out) .. "]")
    host(doc)
    out, code = boggart("mcp auth --client-metadata " .. cu .. " --check")
    ck(code == 0 and out:find(": ok", 1, true), "--check passes the document as printed [" .. oneline(out) .. "]")
    out, code = boggart("mcp auth --client-metadata " .. base .. "/moved.json --check")
    ck(code == 1 and out:find("HTTP 302", 1, true), "--check does not follow a redirect [" .. oneline(out) .. "]")
    out, code = boggart("mcp auth --client-metadata http://example.com/c.json")
    ck(code == 1 and out:find("not https", 1, true), "no document is made for a plain http URL [" .. oneline(out) .. "]")
  end
  get("/control?cimd=1&dcr=0")
  local reg0 = get("/stats").registrations
  out, code = boggart("mcp auth remote")
  ck(code == 0 and out:find("remote: signed in", 1, true), "sign-in with a client metadata document ["
    .. oneline(out) .. "]")
  local s6 = get("/stats")
  ck(s6.registrations == reg0, "CIMD registers no client")
  ck(s6.authorize_clients[#s6.authorize_clients] == base .. "/client.json", "the document URL is the client id")
  out, state = probe()
  ck(state == "connected", "signed in by CIMD: the server connects [" .. oneline(out) .. "]")
  out = boggart("mcp auth remote --logout")
  ck(out:find("signed out", 1, true), "CIMD sign-out [" .. oneline(out) .. "]")
  get("/control?cimd=0&dcr=1")

  -- tokens of several KiB (identity providers that issue fat JWTs): they
  -- are stored, sent as the bearer header, refreshed and sent again
  do
    local first = #(get("/stats").issued or {})
    get("/control?token_len=6000")
    out, code = boggart("mcp auth remote")
    ck(code == 0 and out:find("remote: signed in", 1, true), "sign-in with 6000-byte tokens ["
      .. oneline(out) .. "]")
    out, state = probe()
    ck(state == "connected", "a 6000-byte access token connects [" .. oneline(out) .. "]")
    get("/control?revoke=access")
    local r0 = get("/stats").refreshes
    out, state = probe()
    ck(state == "connected" and get("/stats").refreshes == r0 + 1,
      "a 6000-byte refresh token is spent and its successor connects [" .. oneline(out) .. "]")
    local issued = get("/stats").issued or {}
    local long, leaked = 0, 0
    local blob = table.concat(outputs, "\n")
    for i = first + 1, #issued do
      if #issued[i] >= 6000 then long = long + 1 end
      if blob:find(issued[i], 1, true) then leaked = leaked + 1 end
    end
    ck(long >= 4, "the server did issue long tokens (" .. long .. ")")
    ck(leaked == 0, "no long token reaches any output (" .. leaked .. ")")
    boggart("mcp auth remote --logout")
    get("/control?token_len=0")
  end

  -- serve's routes over real HTTP: POST /mcp/servers/NAME/auth answers 202
  -- with the URL at once, the serve's own loop finishes the sign-in and
  -- reconnects the server, and POST .../logout revokes and drops it
  do
    local log = root .. "/serve.log"
    local p = io.popen(string.format("(exec %s %q serve --port 0 >>%q 2>&1 </dev/null) & echo $!",
      env, bin, log), "r")
    local pid = tonumber(p:read("l")); p:close()
    local sbase, stok
    for _ = 1, 200 do
      local f = io.open(log, "r"); local s = f and f:read("a") or ""; if f then f:close() end
      sbase = s:match("serving on (http://127%.0%.0%.1:%d+)")
      stok = s:match("\ntoken: (%x+)") or s:match("^token: (%x+)")
      if sbase and stok then break end
      os.execute("sleep 0.1")
    end
    local function call(method, path, b)
      local data = b and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(b))) or ""
      local raw = run(string.format("curl -s --max-time 10 -X %s -H %s %s -w '\\n%%{http_code}' %s",
        method, q("Authorization: Bearer " .. tostring(stok)), data, q(tostring(sbase) .. path)))
      local text, c = raw:match("^(.*)\n(%d%d%d)$")
      outputs[#outputs + 1] = text
      local okj, dec = pcall(json.decode, text or "")
      return tonumber(c), okj and type(dec) == "table" and dec or {}
    end
    local function remote_state()
      local _, b = call("GET", "/mcp/servers")
      for _, row in ipairs(b.servers or {}) do if row.name == "remote" then return row.state end end
    end
    if ck(sbase and stok, "serve came up for the auth route") then
      local c, b = call("POST", "/mcp/servers/remote/auth", {})
      ck(c == 202 and b.state == "signing-in" and type(b.authorize_url) == "string"
        and b.authorize_url:find("code_challenge_method=S256", 1, true),
        "POST /mcp/servers/remote/auth answers 202 with the authorize URL (" .. tostring(c) .. ")")
      if type(b.authorize_url) == "string" then
        run("curl -s -L -o /dev/null --max-time 10 " .. q(b.authorize_url))
      end
      local st
      for _ = 1, 100 do st = remote_state(); if st == "connected" then break end; os.execute("sleep 0.1") end
      ck(st == "connected", "serve's loop finishes the sign-in and connects the server (" .. tostring(st) .. ")")
      -- the device grant through the route: the serve polls on its own and
      -- stores the pair the stand-in issues once the code is "entered"
      local n0 = #(get("/stats").issued or {})
      c, b = call("POST", "/mcp/servers/remote/auth", { device = true })
      ck(c == 202 and b.user_code == "WDJB-MJHT" and b.verification_uri == base .. "/device",
        "with {device: true} the route answers the code to enter (" .. tostring(c) .. ")")
      local n1 = n0
      for _ = 1, 100 do
        n1 = #(get("/stats").issued or {})
        if n1 >= n0 + 3 then break end   -- the device code, then the access and refresh tokens
        os.execute("sleep 0.1")
      end
      ck(n1 >= n0 + 3, "the serve's device sign-in was granted tokens (" .. (n1 - n0) .. " issued)")
      for _ = 1, 50 do st = remote_state(); if st == "connected" then break end; os.execute("sleep 0.1") end
      ck(st == "connected", "after the device sign-in the server is connected (" .. tostring(st) .. ")")
      local rv0 = #(get("/stats").revocations or {})
      c, b = call("POST", "/mcp/servers/remote/logout")
      ck(c == 200 and b.state == "signed-out" and b.was_signed_in == true,
        "POST /mcp/servers/remote/logout signs out (" .. tostring(c) .. ")")
      ck(#(get("/stats").revocations or {}) > rv0, "the serve logout revoked at the server")
      ck(remote_state() ~= "connected", "after the serve logout the server is not connected")
      c = call("POST", "/mcp/servers/nosuch/logout")
      ck(c == 404, "logout of an unknown server is a 404 (" .. tostring(c) .. ")")
    end
    if pid then os.execute(string.format("kill -TERM %d 2>/dev/null", pid)) end
    local s = io.open(log, "r"); local slog = s and s:read("a") or ""; if s then s:close() end
    local issued = get("/stats").issued or {}
    local leaked = 0
    for _, tok in ipairs(issued) do if slog:find(tok, 1, true) then leaked = leaked + 1 end end
    ck(leaked == 0, "no issued token reaches the serve log (" .. leaked .. ")")
  end

  -- in-app sign-in (the TUI's /mcp auth, serve's auth route): start_auth
  -- returns before the browser has answered, the loop finishes the sign-in,
  -- and the server is reconnected in a background actor
  do
    local script = root .. "/inapp.lua"
    local f = assert(io.open(script, "w"))
    f:write([==[
local json = require("json")
local result
local h, why = bog.mcphost.start_auth("remote", { on_done = function(n, e) result = { tools = n and #n, err = e } end })
if not h then io.write(json.encode({ start = tostring(why) }), "\n"); os.exit(0) end
local at_once = not h.done and type(h.authorize_url) == "string"
require("mcpoauth").open_browser(h.authorize_url)
local t0 = os.time()
require("sched").drive(function()
  while not result and os.time() - t0 < 30 do coroutine.yield("io") end
end)
io.write(json.encode({ at_once = at_once, result = result,
  state = bog.mcphost.conns.remote and "connected" or "down" }), "\n")
]==])
    f:close()
    local o3 = boggart("--eval " .. q(script))
    local okd, r = pcall(json.decode, o3:match("{[^\n]*}%s*$") or "")
    r = okd and type(r) == "table" and r or {}
    ck(r.at_once == true, "start_auth returns before the sign-in finishes [" .. oneline(o3) .. "]")
    ck(type(r.result) == "table" and r.result.tools == 1 and r.state == "connected",
      "the in-app sign-in finishes from the loop and reconnects the server [" .. oneline(o3) .. "]")
    boggart("mcp auth remote --logout")
  end

  -- the async (scheduler) path seals too: a field of the answer (here a
  -- registration's client_id, which the stand-in always sends) is stored
  -- and Lua sees "[sealed]". Run in a child boggart so the store it
  -- writes is the private home's, not this runner's.
  do
    local script = root .. "/seal.lua"
    local f = assert(io.open(script, "w"))
    f:write(string.format([==[
local json = require("json")
local O = require("mcpoauth")
local yielded = false
local ok, st, b = pcall(require("sched").drive, function()
  yielded = coroutine.isyieldable()
  return O.request({ url = %q, method = "POST", timeout = 10,
    headers = { "Content-Type: application/json" },
    body = json.encode({ client_name = "seal-test", redirect_uris = { "http://127.0.0.1/cb" } }),
    seal = { client_id = "MCPOAUTH_TESTSEAL_CS" } })
end)
io.write(json.encode({ ok = ok, status = st, body = b, yielded = yielded,
  stored = auth.has_secret("MCPOAUTH_TESTSEAL_CS") }), "\n")
]==], base .. "/as/register"))
    f:close()
    local o2 = boggart("--eval " .. q(script))
    local okd, r = pcall(json.decode, o2:match("{.*}") or "")
    r = okd and type(r) == "table" and r or {}
    ck(r.ok and r.status == 201 and r.yielded, "under the scheduler a sealed request runs async and completes [" .. oneline(o2) .. "]")
    local okb, t = pcall(json.decode, r.body or "")
    ck(okb and type(t) == "table" and t.client_id == "[sealed]", "the async answer is sealed [" .. oneline(o2) .. "]")
    ck(r.stored == true, "the sealed field was stored")
  end
end

local ok, err = pcall(body)
ck(ok, "the suite ran: " .. tostring(err))
pcall(http.request, { url = base .. "/quit", method = "GET", timeout = 5 })
srv:close()
os.execute("rm -rf " .. q(root))
if fails > 0 then io.write("mcp_oauth: ", fails, " failure(s)\n"); os.exit(1) end
io.write("mcp_oauth: ok\n")
