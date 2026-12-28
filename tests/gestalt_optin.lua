-- gestalt_optin.lua -- the Gestalt client is off unless GESTALT_URL is set
-- (lua/gestalt.lua). Unset: no http.request, no log line, no gestalt_* tools.
-- Set: the client probes exactly that URL and nothing else. http.request,
-- os.getenv and bog.log are stubbed, so nothing touches a network.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local real_getenv, real_request, real_log = os.getenv, http.request, bog.log
local env = {}
os.getenv = function(k) -- luacheck: ignore
  if env[k] ~= nil then return env[k] end
  if k == "GESTALT_URL" or k == "GESTALT_API_KEY" then return nil end
  return real_getenv(k)
end

local requests, logs = {}, {}
http.request = function(req)
  requests[#requests + 1] = req.url
  return 200, '{"ok":true,"data":{"rows":[[1]]}}'
end
bog.log = function(msg) logs[#logs + 1] = tostring(msg) end

package.loaded["gestalt"] = nil
local g = require("gestalt")

local function gestalt_tools()
  local n = 0
  for name in pairs(bog.tools.registry) do
    if name:match("^gestalt_") then n = n + 1 end
  end
  return n
end
local function gestalt_logs()
  local n = 0
  for _, l in ipairs(logs) do if l:match("^gestalt:") then n = n + 1 end end
  return n
end

-- ---- unset: completely dormant ----------------------------------------------
ok(g.base() == nil, "no default URL when GESTALT_URL is unset")
ok(g.configured() == false, "not configured when unset")
ok(g.available() == false, "unavailable when unset")
local d, err = g.query("SELECT 1")
ok(d == nil and tostring(err):match("not configured"), "calls refuse with a reason when unset")
ok(g.register() == false, "register declines when unset")
ok(#requests == 0, "unset: zero http.request (got " .. #requests .. ")")
ok(gestalt_logs() == 0, "unset: no 'gestalt:' log line")
ok(gestalt_tools() == 0, "unset: no gestalt_* tools registered")

-- the skill's guard short-circuits on config before any probe
local skill = dofile("lua/skills/gestalt.lua")
local r = skill.before()
ok(type(r) == "table" and tostring(r.done):match("GESTALT_URL"), "skill names GESTALT_URL when unset")
ok(#requests == 0, "skill guard sends nothing when unset")

-- empty string counts as unset
env.GESTALT_URL = ""
ok(g.base() == nil and #requests == 0, "empty GESTALT_URL is unset")

-- ---- set: probes exactly that URL -------------------------------------------
env.GESTALT_URL = "http://gestalt.fixture.invalid:9999/"
ok(g.base() == "http://gestalt.fixture.invalid:9999", "base strips the trailing slash")
ok(g.register() == true, "register succeeds when set and answering")
ok(#requests == 1, "set: exactly one probe (got " .. #requests .. ")")
ok(requests[1] == "http://gestalt.fixture.invalid:9999/api/v1/compute", "probe goes to GESTALT_URL only")
ok(gestalt_logs() == 0, "set: connecting logs nothing unless asked")
env.BOGGART_TRACE = "1"
ok(g.register() == true and gestalt_logs() == 1, "BOGGART_TRACE: one connected log line")
env.BOGGART_TRACE = nil
ok(gestalt_tools() == 4, "set: four gestalt_* tools registered")
for _, u in ipairs(requests) do
  ok(u:find("gestalt.fixture.invalid", 1, true) == 1 + #"http://", "no request leaves GESTALT_URL: " .. u)
end

os.getenv, http.request, bog.log = real_getenv, real_request, real_log -- luacheck: ignore
for _, n in ipairs({ "gestalt_schema", "gestalt_query", "gestalt_graph", "gestalt_lineage" }) do
  bog.tools.registry[n] = nil
end

io.write(string.format("gestalt_optin: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
