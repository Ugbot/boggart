-- serve_token_log: `boggart serve` started by a service manager does not write
-- its access token into the log (BBONE-222). Whoever reads the log could then
-- drive the serve. The log names the token's file, which only its owner reads,
-- and the console link carries no token. BOGGART_SERVE_PRINT_TOKEN=1 prints it
-- for a script that asked.
local F = dofile("tests/serve_fixture.lua")("serve_token_log")
local ck, eq = F.ck, F.eq

-- the serve's log once it is up, and the token from its file
local function up(print_token)
  F.out = F.root .. "/serve-" .. print_token .. ".log"
  local p = io.popen(string.format(
    "(cd %q && exec %s BOGGART_SERVE_PRINT_TOKEN=%s %q serve --port 0 --model claude-test-local >%q 2>&1 </dev/null) & echo $!",
    F.root, F.env, print_token, F.bin, F.out), "r")
  F.pid = tonumber(p:read("l")); p:close()
  F.write(F.pidfile, tostring(F.pid or ""))
  local log = F.wait_for(function()
    local s = F.read(F.out) or ""
    return s:find("\nroutes: ", 1, true) and s
  end) or ""
  F.base = log:match("serving on (http://127%.0%.0%.1:%d+)")
  local file = log:match("\ntoken file: ([^\n]+)")
  F.token = file and (F.read(file) or ""):match("%x+")
  ck(F.token and #F.token >= 32, "the log names a token file that holds the token [" .. F.oneline(log) .. "]")
  return log
end

local function body()
  local log = up("0")
  ck(not log:find(F.token or "?", 1, true), "the token is not in the log")
  ck(not log:find("#token=", 1, true), "nor in the console link")
  ck(log:find("console: " .. tostring(F.base) .. "/console/\n", 1, true), "the console link is still there")
  eq(F.http("GET", "/threads"), 200, "the token in the file opens the serve")
  F.stop_serve()

  log = up("1")
  ck(log:find("\ntoken: " .. tostring(F.token) .. "\n", 1, true), "BOGGART_SERVE_PRINT_TOKEN=1 prints it")
  ck(log:find("/console/#token=" .. tostring(F.token), 1, true), "and the link that signs in")
end

F.finish(xpcall(body, debug.traceback))
