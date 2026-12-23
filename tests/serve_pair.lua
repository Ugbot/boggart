-- serve_pair.lua -- one-time pairing links and scoped, revocable serve tokens
-- (BMUX-217, lua/servetokens.lua) over the real daemon on TCP:
--
--   * `boggart serve pair --scope read` prints a one-time URL whose fragment
--     carries the code; POST /pair with the code as bearer answers a token
--     once, and the code is a 401 on its second use (#6257)
--   * the read token can GET /threads and gets 403 on POST /threads
--   * a pairing code itself opens nothing but POST /pair (403 elsewhere)
--   * a write token may POST but not change a permission mode (403)
--   * `boggart serve tokens rm <id>` makes that token's next request 401
--     while the other tokens keep working (#6258)
--   * the store holds hashes only: no secret appears in tokens.json, the serve
--     log or `serve tokens list`; the file is 0600
--   * an expired pairing code is refused (every wait has a deadline)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_pair")
local q = F.q

local function http_as(tok, method, path, body)
  local auth = tok and ("-H " .. q("Authorization: Bearer " .. tok)) or ""
  local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(body))) or ""
  local raw = F.sh(string.format("curl -s --max-time 10 -X %s %s %s -w '\\n%%{http_code}' %s",
    method, auth, data, q(F.base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end

local function serve_cmd(args)
  return F.shc(string.format("cd %q && %s %q serve %s </dev/null", F.root, F.env, F.bin, args))
end

local secrets = {}

local function body()
  F.start_model()
  -- a repository .mcp.json server beside the serve: approving it runs its
  -- command now and at every later start (BPROJ-12), so it is not a scoped call
  local mcpmark = F.root .. "/mcp_spawned"
  F.write(F.root .. "/.mcp.json", json.encode({ mcpServers = { mock = { command = "sh",
    args = { "-c", "touch " .. mcpmark .. "; exec python3 " .. F.cwd .. "/tests/mock_mcp.py" } } } }))
  if not F.start_serve() then return end

  -- pair: a one-time URL on this listener
  local out, code = serve_cmd("pair --scope read --label phone")
  F.eq(code, 0, "serve pair exits 0 [" .. F.oneline(out) .. "]")
  local url, pcode = out:match("(http://127%.0%.0%.1:%d+)/#pair=(%x+)")
  F.ck(url == F.base, "the pairing link names the running serve (" .. tostring(url) .. ")")
  F.ck(pcode and #pcode >= 32, "the link carries a code")
  if not pcode then return end
  secrets[#secrets + 1] = pcode

  -- the code opens nothing but its own redemption
  local s = http_as(pcode, "GET", "/threads")
  F.eq(s, 403, "a pairing code cannot GET /threads")

  local b
  s, b = http_as(pcode, "POST", "/pair", { label = "phone" })
  F.eq(s, 201, "POST /pair redeems the code [" .. F.oneline(json.encode(b)) .. "]")
  local rtok = type(b) == "table" and b.token
  F.eq(type(b) == "table" and b.scope, "read", "the token is read-scoped")
  local rid = type(b) == "table" and b.id
  if not rtok then return end
  secrets[#secrets + 1] = rtok

  s = http_as(pcode, "POST", "/pair", {})
  F.eq(s, 401, "the pairing code fails on second use")

  -- read scope: GET works, POST is 403
  s, b = http_as(rtok, "GET", "/threads")
  F.eq(s, 200, "the read token can GET /threads")
  s = http_as(rtok, "POST", "/threads", { repo = F.repo, title = "nope" })
  F.eq(s, 403, "the read token gets 403 on POST /threads")
  s = http_as(rtok, "POST", "/prompt", { text = "hi" })
  F.eq(s, 403, "the read token gets 403 on POST /prompt")
  s = http_as(rtok, "POST", "/pair", {})
  F.eq(s, 403, "a token cannot redeem as a pairing code")
  s = http_as("not-a-token", "GET", "/threads")
  F.eq(s, 401, "an unknown bearer is 401")

  -- a write token: may POST, may not change a permission mode
  out = serve_cmd("pair --scope write")
  local wcode = out:match("#pair=(%x+)")
  s, b = http_as(wcode, "POST", "/pair", {})
  local wtok, wid = type(b) == "table" and b.token, type(b) == "table" and b.id
  F.eq(s, 201, "a write pairing redeems")
  if wcode then secrets[#secrets + 1] = wcode end
  if wtok then secrets[#secrets + 1] = wtok end
  s = http_as(wtok, "POST", "/threads", { repo = F.repo, title = "w" })
  F.eq(s, 201, "the write token can open a thread")
  s = http_as(wtok, "POST", "/permissions", { mode = "auto" })
  F.eq(s, 403, "the write token cannot change the permission mode")
  s = http_as(wtok, "POST", "/approvals/ap_nope", { decision = "always" })
  F.eq(s, 403, "the write token cannot answer an approval 'always' (a lasting rule)")
  s = http_as(wtok, "POST", "/threads/th_nope/approvals/ap_nope", { decision = "always" })
  F.eq(s, 403, "nor through a thread's approval route")
  s = http_as(wtok, "POST", "/approvals/ap_nope", { decision = "allow" })
  F.ck(s ~= 403 and s ~= 401, "the write token may answer allow/deny (" .. tostring(s) .. ")")
  s = http_as(wtok, "POST", "/mcp/servers/mock/approve", {})
  F.eq(s, 403, "the write token cannot approve a repository's MCP server (a lasting widening)")
  F.ck(sys.stat(mcpmark) == nil, "...and the server's command did not run")
  s = http_as(wtok, "POST", "/mcp/servers/mock/deny", {})
  F.ck(s ~= 403 and s ~= 401, "the write token may deny it, which only narrows (" .. tostring(s) .. ")")
  s, b = http_as(F.token, "POST", "/mcp/servers/mock/approve", {})
  F.eq(s, 200, "the serve's own token approves it [" .. F.oneline(json.encode(b)) .. "]")
  F.ck(type(b) == "table" and b.state == "connected" and sys.stat(mcpmark) ~= nil,
    "...which connects it and runs its command")

  -- `serve pair|tokens` is a command, not a session: it connects none of the
  -- user's MCP servers (nor station or gestalt), whose start-up lines would
  -- also land in its output. An mcp_servers overlay written now, after the
  -- serve started, leaves a marker if anything loads it.
  local marker = F.root .. "/bh/mcp_servers_loaded"
  sys.mkdir_p(F.root .. "/bh/lua")
  local fh = io.open(F.root .. "/bh/lua/mcp_servers.lua", "w")
  fh:write(string.format("local f = io.open(%q, 'w'); if f then f:close() end\n", marker),
    "io.stderr:write('mcp_servers overlay loaded\\n')\nreturn {}\n")
  fh:close()

  -- list: ids and scopes, never a secret
  out, code = serve_cmd("tokens list --json")
  F.eq(code, 0, "serve tokens list exits 0")
  local mf = io.open(marker, "r"); if mf then mf:close() end
  F.ck(mf == nil, "serve tokens list loads no MCP servers")
  local okl, lst = pcall(json.decode, out)
  local n = okl and type(lst) == "table" and type(lst.tokens) == "table" and #lst.tokens or 0
  F.eq(n, 2, "two tokens listed (the redeemed codes are gone)")

  -- revoke the read token: its next request is 401, the write token still works
  out, code = serve_cmd("tokens rm " .. tostring(rid))
  F.eq(code, 0, "serve tokens rm exits 0 [" .. F.oneline(out) .. "]")
  s = http_as(rtok, "GET", "/threads")
  F.eq(s, 401, "the revoked token's next request is 401")
  s = http_as(wtok, "GET", "/threads")
  F.eq(s, 200, "another token keeps working")
  s = F.http("GET", "/threads")
  F.eq(s, 200, "the listener's own token keeps working")
  out, code = serve_cmd("tokens rm " .. tostring(rid))
  F.eq(code, 1, "removing it again is an error")

  -- a pairing code past its deadline is refused
  out = serve_cmd("pair --scope read --ttl 1")
  local ecode = out:match("#pair=(%x+)")
  if ecode then secrets[#secrets + 1] = ecode end
  F.sleep(2.2)
  s = http_as(ecode, "POST", "/pair", {})
  F.eq(s, 401, "an expired pairing code is refused")

  -- hashes only, and nowhere a secret
  local store = F.read(F.root .. "/bh/serve/tokens.json") or ""
  F.ck(store:find('"hash"', 1, true) ~= nil, "the store holds hashes")
  local perms = F.sh("stat -c %a " .. q(F.root .. "/bh/serve/tokens.json") .. " 2>/dev/null || stat -f %Lp "
    .. q(F.root .. "/bh/serve/tokens.json"))
  F.eq(perms:gsub("%s+", ""), "600", "tokens.json is 0600")
  local listing = serve_cmd("tokens list")
  for i, sec in ipairs(secrets) do
    F.ck(not store:find(sec, 1, true), "secret " .. i .. " is not in tokens.json")
    F.ck(not (F.read(F.out) or ""):find(sec, 1, true), "secret " .. i .. " is not in the serve log")
    F.ck(not listing:find(sec, 1, true), "secret " .. i .. " is not in the listing")
  end
  -- ...nor anywhere else under BOGGART_HOME: the durable store (boggart.db and
  -- its -wal, where every recorded invocation lands), sessions, logs. A route
  -- answers through a recorded invocation; the token it mints must not be in
  -- that record.
  local db = F.root .. "/bh/boggart.db"
  F.ck(F.sh("ls " .. q(db) .. " 2>/dev/null"):find("boggart.db", 1, true) ~= nil,
    "the serve keeps a durable store (boggart.db) to check")
  for i, sec in ipairs(secrets) do
    local hits = F.sh("grep -rlaF -D skip -- " .. q(sec) .. " " .. q(F.root .. "/bh") .. " 2>/dev/null")
    F.eq(hits:gsub("%s+$", ""), "", "secret " .. i .. " is in no file under BOGGART_HOME (boggart.db, -wal)")
  end

  -- a usage error is exit 2
  out, code = serve_cmd("pair --scope admin")
  F.eq(code, 2, "an unknown scope is a usage error")
end

F.finish(xpcall(body, debug.traceback))
