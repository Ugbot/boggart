-- control_integrations.lua -- /health and GET /integrations report what serve
-- is connected to (MCP servers, the station link, the tracker backend) without
-- leaking a single env, header, token, command or URL value (BPROJ-15).
--
-- The MCP host is a stub whose row carries a sentinel secret in every field a
-- real mcphost row could hold one; the sentinel must appear nowhere in either
-- response, while the safe fields must all be there.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local json = require "json"
local proc = require "proc"
local S = require "control"
local I = require "integrations"
require("perm").state().headless = "allow"

local SENTINEL = "sk-sentinel-" .. serve.token(8)
local real_host, real_station = bog.mcphost, bog.station
bog.mcphost = { servers = function()
  return {
    { name = "mock", source = "test", state = "connected", tools = 2, era = "modern",
      env = { API_TOKEN = SENTINEL }, headers = { Authorization = "Bearer " .. SENTINEL },
      where = "mock-server --token " .. SENTINEL, url = "https://x.invalid/?k=" .. SENTINEL },
    { name = "gone", source = "test", state = "down", reason = "connection refused",
      env = { API_TOKEN = SENTINEL } },
  }
end }
bog.station = { enabled = function() return true end, up = function() return false end,
  why = "no daemon" }

-- ---- the module ------------------------------------------------------------
local s = I.status()
eq(s.mcp.total, 2, "both MCP servers are listed")
eq(s.mcp.connected, 1, "one is connected")
eq(s.mcp.servers[1].tools, 2, "the connected server reports its tool count")
eq(s.mcp.servers[2].reason, "connection refused", "a down server says why")
eq(s.station.up, false, "the station link is reported down")
eq(s.tracker.backend, "native", "the tracker backend defaults to native")
eq(I.line(s), "mcp 1/2 \u{00B7} station down \u{00B7} tracker native", "the one-line summary")
ok(not json.encode(s):find(SENTINEL, 1, true), "the status table holds no secret")

-- ---- over the control plane ------------------------------------------------
local server = S.start{ host = "127.0.0.1", port = 0 }
ok(server ~= nil, "the control plane starts")
if not server then
  io.write(string.format("control_integrations: %d passed, %d failed\n", passed, failed + 1))
  os.exit(1)
end
local base = "http://127.0.0.1:" .. server:port()
local auth = "-H 'Authorization: Bearer " .. S.client_token() .. "'"
local function GET(path)
  local r = proc.run(string.format("curl -sS --max-time 5 %s '%s%s'", auth, base, path), 10)
  return r.out or ""
end

local raw_health = GET("/health")
local health = json.decode(raw_health)
ok(health and health.integrations, "/health carries integrations")
eq(health.integrations.mcp.connected, 1, "/health: connected MCP count")
eq(health.integrations.mcp.servers[1].name, "mock", "/health: the MCP server by name")
eq(health.integrations.tracker.backend, "native", "/health: tracker backend")
ok(not raw_health:find(SENTINEL, 1, true), "/health leaks no env/header/token value")

local raw = GET("/integrations")
local integ = json.decode(raw)
eq(integ.mcp.servers[1].tools, 2, "/integrations: the mock reports tools=2")
eq(integ.mcp.servers[1].source, "test", "/integrations: the source is kept")
eq(integ.station.up, false, "/integrations: station down")
eq(integ.line, "mcp 1/2 \u{00B7} station down \u{00B7} tracker native", "/integrations: the line")
ok(not raw:find(SENTINEL, 1, true), "/integrations leaks no env/header/token value")
ok(not raw:find("where", 1, true) and not raw:find("headers", 1, true),
  "/integrations has no command, URL or header fields at all")

S.stop()
bog.mcphost, bog.station = real_host, real_station
io.write(string.format("control_integrations: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
