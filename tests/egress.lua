-- egress.lua -- the outbound policy for fetches a model chose (lua/egress.lua):
-- private addresses refused by default, an allow list that lets one host
-- through, a per-session override, proxy variables ignored, and the optional
-- run header. Against a local test server; no outside network. Skipped
-- without python3.
local egress = require("egress")
local web = require("web")
local passed, failed = 0, 0
local function ok(c, what) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", what, "\n") end end
local function has(s, needle, what) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, what .. " -- got: " .. tostring(s):sub(1, 400)) end
local function lacks(s, needle, what) ok(type(s) == "string" and s:find(needle, 1, true) == nil, what .. " -- got: " .. tostring(s):sub(1, 400)) end

local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then io.write("egress: skipped (no python3)\n"); os.exit(77) end

local KEYS = { egress.ALLOW_PRIVATE_KEY, egress.ALLOW_HOSTS_KEY, egress.PROXY_KEY, egress.RUN_HEADER_KEY }
local saved = {}
for _, k in ipairs(KEYS) do saved[k] = bog.store.kv_get(k) or ""; bog.store.kv_set(k, "") end

local srv = io.popen("python3 tests/fixtures/http/web_server.py 2>/dev/null", "r")
local port = tonumber(srv:read("l"))
ok(port ~= nil, "test server started")
local base = "http://127.0.0.1:" .. tostring(port)

-- The tests pick the session; outside a bound turn the id would be whatever
-- session the test runner happens to have.
local sid = "sess-a"
local real_sid = egress.session_id
egress.session_id = function() return sid end

-- ---- defaults ---------------------------------------------------------------------
local s = assert(egress.settings())
ok(s.private == "deny", "private addresses refused by default")
ok(s.proxy == "ignore", "proxy env ignored by default")
ok(s.run_header == nil, "no run header by default")
ok(#s.allow_hosts == 0, "no allowed hosts by default")

local ro = assert(egress.request_opts("http", "example.org", nil, s))
ok(ro.spec.public_only == true and ro.spec.proxy == "", "a guarded request is public_only and direct")
ro = assert(egress.request_opts("http", "example.org", nil, { private = "allow", proxy = "ignore", allow_hosts = {} }))
ok(ro.spec.public_only == false and ro.spec.proxy == "", "private allowed: still no proxy env")
ro = assert(egress.request_opts("http", "example.org", nil, { private = "allow", proxy = "env", allow_hosts = {} }))
ok(ro.spec.proxy == nil, "proxy env: curl left to read the environment")

-- ---- allow list matching ------------------------------------------------------------
local pol = { allow_hosts = egress.split_hosts("localhost:8080, *.lan  10.0.0.5") }
ok(egress.host_allowed(pol, "localhost", 8080), "host:port matches that port")
ok(not egress.host_allowed(pol, "localhost", 8081), "host:port does not match another port")
ok(egress.host_allowed(pol, "10.0.0.5", 9999), "bare host matches any port")
ok(egress.host_allowed(pol, "box.lan", 80), "*.suffix matches a name under it")
ok(not egress.host_allowed(pol, "lan", 80), "*.suffix does not match the suffix alone")
ok(not egress.host_allowed(pol, "evil-lan", 80), "*.suffix needs the dot")

-- ---- web_fetch under the policy ---------------------------------------------------------
local out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "private address refused", "default: the local server is refused")
has(out, "/egress allow", "the refusal says how to allow it")

has(egress.command("allow 127.0.0.1:" .. port), "127.0.0.1:" .. port, "/egress allow saves the host")
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "Status: 200", "an allowed host is fetched while private stays denied")
out = web.fetch_tool.run{ url = "http://127.0.0.1:" .. (port == 1 and 2 or port - 1) .. "/page" }
has(out, "private address refused", "the same address on another port is still refused")
-- The allow list skips the guard for that host only: a NAME for the same
-- address is a different host and is still checked in C after DNS.
local real_literal = web.literal_private
web.literal_private = function() return false end
out = web.fetch_tool.run{ url = "http://localhost:" .. port .. "/page" }
web.literal_private = real_literal
has(out, "private address refused", "a name resolving to an allowed address is still refused")
has(egress.command("disallow 127.0.0.1:" .. port), "none", "/egress disallow removes it")
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "private address refused", "removed from the list: refused again")

-- ---- per-session policy -------------------------------------------------------------------
has(egress.command("session private allow"), "sess-a", "/egress session private allow")
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "Status: 200", "session a may reach private addresses")
sid = "sess-b"
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "private address refused", "session b still may not")
egress.set{ private = "allow" }
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "Status: 200", "a process-wide set applies to every session")
egress.set_session("sess-b", { private = "deny" })
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "private address refused", "a session's own deny wins over the process setting")
egress.set(nil)
egress.set_session("sess-b", nil)
sid = "sess-a"
has(egress.command("session clear"), "saved egress policy", "/egress session clear")
out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "private address refused", "cleared: session a is back to the default")

-- The old /websearch switch is the saved private setting.
web.command("private on")
ok(assert(egress.settings()).private == "allow", "/websearch private on is the saved private policy")
web.command("private off")
ok(assert(egress.settings()).private == "deny", "/websearch private off")

-- ---- the run header ---------------------------------------------------------------------------
egress.set{ private = "allow" }
out = web.fetch_tool.run{ url = base .. "/echo" }
lacks(out:lower(), "x-boggart-run", "no run header unless asked for")
has(egress.command("header X-Boggart-Run"), "X-Boggart-Run", "/egress header sets the name")
out = web.fetch_tool.run{ url = base .. "/echo" }
has(out, "X-Boggart-Run: sess-a", "the run header carries the session id")
has(egress.command("header X-Bad: injected"), "not a header name", "a header line is refused as a name")
bog.store.kv_set(egress.RUN_HEADER_KEY, "X-Bad: injected")
local okp, perr = egress.settings()
ok(okp == nil and tostring(perr):find("not a header name", 1, true), "a saved header line is refused, not sent")
out = web.fetch_tool.run{ url = base .. "/echo" }
has(out, "not a header name", "and the fetch fails closed")
has(egress.command("header off"), "off", "/egress header off")
egress.set(nil)

-- ---- proxy variables -----------------------------------------------------------------------------
-- In C: proxy = "" connects direct, an explicit dead proxy fails.
local function raw(spec)
  local req = http.begin(spec)
  while true do
    http.pump(50)
    req:take()
    local st, extra = req:status()
    if st ~= "running" then req:close(); return st, extra end
  end
end
local st, extra = raw{ url = base .. "/page", proxy = "", timeout = 10 }
ok(st == "done" and extra == 200, "proxy = '' connects direct: " .. tostring(extra))
st = raw{ url = base .. "/page", proxy = "http://127.0.0.1:9", timeout = 10 }
ok(st == "error", "proxy = <url> goes through that proxy")

-- In a child process whose environment names a dead proxy: the default policy
-- fetches direct; proxy env lets curl take the variable, and the fetch fails.
local home = os.tmpname()
os.remove(home)
local script = os.tmpname() .. ".lua"
local f = assert(io.open(script, "w"))
f:write(string.format([[
local r, err = require("web").get(%q)
print(r and ("STATUS " .. r.status) or ("ERR " .. tostring(err)))
]], base .. "/page"))
f:close()
local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local exe = assert(require("uv").exepath())
local function child(extra_env)
  local r = sys.exec("mkdir -p " .. q(home) .. " && env BOGGART_HOME=" .. q(home)
    .. " BOGGART_NET_PRIVATE=allow http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9"
    .. " ALL_PROXY=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9 NO_PROXY= no_proxy= "
    .. extra_env .. " " .. q(exe) .. " --eval " .. q(script) .. " 2>&1", 30)
  return (r.out or "") .. (r.err or "")
end
has(child(""), "STATUS 200", "proxy variables ignored by default")
lacks(child("BOGGART_NET_PROXY=env"), "STATUS 200", "BOGGART_NET_PROXY=env routes through the (dead) proxy")
os.remove(script)

-- ---- done -----------------------------------------------------------------------------------------
egress.session_id = real_sid
pcall(http.request, { url = base .. "/quit", timeout = 5 })
srv:close()
for _, k in ipairs(KEYS) do bog.store.kv_set(k, saved[k]) end

io.write(string.format("egress: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
