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
--   * --logout forgets the tokens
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

  -- logout
  out, code = boggart("mcp auth remote --logout")
  ck(code == 0 and out:find("signed out", 1, true), "--logout signs out [" .. oneline(out) .. "]")
  out = boggart("mcp secret list")
  ck(not out:find("MCPOAUTH_", 1, true), "--logout leaves no token in the store [" .. oneline(out) .. "]")
  out, state = probe()
  ck(state == "down", "after --logout the server is down again")
end

local ok, err = pcall(body)
ck(ok, "the suite ran: " .. tostring(err))
pcall(http.request, { url = base .. "/quit", method = "GET", timeout = 5 })
srv:close()
os.execute("rm -rf " .. q(root))
if fails > 0 then io.write("mcp_oauth: ", fails, " failure(s)\n"); os.exit(1) end
io.write("mcp_oauth: ok\n")
