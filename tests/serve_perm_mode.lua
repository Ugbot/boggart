-- tests/serve_perm_mode.lua -- serve does not take the persisted interactive
-- permission mode, and a mode change over the wire stays in the serve process
-- (BSWARM-29). The home's config.perm.mode is "auto" (what a TUI saved); serve
-- reports smart, BOGGART_PERM_MODE picks another, and POST /permissions
-- {mode=manual} changes serve's mode without touching the stored one.
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("serve_perm_mode: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n"); os.exit(77)
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function read_file(path) local f = io.open(path, "r"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local root = string.format("/tmp/gd-spm-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_PERM_MODE HOME=%q BOGGART_HOME=%q", root .. "/home", root .. "/bh")
write_file(root .. "/set.lua", "require('perm').set_mode('auto'); return 0\n")
write_file(root .. "/get.lua", "io.write('MODE=', tostring(bog.store.kv_get('config.perm.mode')), '\\n'); return 0\n")
local function stored() return (sh(env .. " " .. q(bin) .. " --eval " .. q(root .. "/get.lua")):match("MODE=(%S+)")) end
sh(env .. " " .. q(bin) .. " --eval " .. q(root .. "/set.lua"))
eq(stored(), "auto", "the home's persisted mode is auto")

local pid, base, token, out
local starts = 0
local function start(extra)
  starts = starts + 1
  out = root .. "/serve" .. starts .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %s %q serve --port 0 >>%q 2>&1 </dev/null) & echo $!",
    root, env, extra or "", bin, out), "r")
  pid = tonumber(p:read("l")); p:close()
  base, token = nil, nil
  for _ = 1, 200 do
    local log = read_file(out) or ""
    base = log:match("serving on (http://127%.0%.0%.1:%d+)")
    token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
    if base and token then break end
    os.execute("sleep 0.1")
  end
  return ck(base and token, "serve came up")
end
local function stop()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  for _ = 1, 80 do if not os.execute(string.format("kill -0 %d 2>/dev/null", pid)) then break end; os.execute("sleep 0.1") end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid)); pid = nil
end
local function http(method, path, body)
  local data = body and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(body))) or ""
  local raw = sh(string.format("curl -s --max-time 10 -X %s -H %s %s -w '\\n%%{http_code}' %s",
    method, q("Authorization: Bearer " .. token), data, q(base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end

local ok, err = xpcall(function()
  if not start() then return end
  local s, b = http("GET", "/permissions")
  eq(s, 200, "GET /permissions")
  eq(type(b) == "table" and b.mode, "smart", "serve in an 'auto' home reports smart")
  ck((read_file(out) or ""):find("persisted mode auto ignored", 1, true), "and says the persisted mode was ignored")
  s, b = http("POST", "/permissions", { mode = "manual" })
  eq(s, 200, "POST /permissions manual")
  s, b = http("GET", "/permissions")
  eq(type(b) == "table" and b.mode, "manual", "serve's own mode changed")
  s, b = http("POST", "/permissions", { mode = "manul", tool_policy = { bash = "allow" } })
  eq(s, 400, "an unknown mode is refused")
  ck(json.encode(b):find("auto|edits|smart|manual|chat", 1, true), "and the modes are named: " .. json.encode(b))
  s, b = http("GET", "/permissions")
  ck(b.mode == "manual" and b.tool_policy.bash == nil, "nothing of that request was taken")
  stop()
  eq(stored(), "auto", "the stored interactive mode did not change")
  if not start("BOGGART_PERM_MODE=chat") then return end
  s, b = http("GET", "/permissions")
  eq(type(b) == "table" and b.mode, "chat", "BOGGART_PERM_MODE picks serve's mode")
  stop()
end, debug.traceback)
stop()
if not ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
if fails == 0 then io.write("ok  serve_perm_mode\n"); os.exit(0) end
io.write(string.format("FAIL serve_perm_mode: %d check(s) failed (logs in %s)\n", fails, root)); os.exit(1)
