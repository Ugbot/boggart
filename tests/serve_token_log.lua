-- serve_token_log: `boggart serve` started by a service manager does not write
-- its access token into the log (BBONE-222). Whoever reads the log could then
-- drive the serve. The log names the token's file, which only its owner reads.
-- BOGGART_SERVE_PRINT_TOKEN=1 prints it for a script that asked.
--
-- The addresses printed for a browser are the pages that are mounted: none in a
-- build with none, and an extension's own where it mounted one. Each opens with
-- no token, and follows the same rule about carrying it.
local F = dofile("tests/serve_fixture.lua")("serve_token_log")
local ck, eq = F.ck, F.eq

-- an extension that mounts two pages, one of them with nothing to open
F.write(F.root .. "/pages.lua", string.format([[return { name = "pages", init = function(bog)
  bog.events.on("serve:starting", function(_, d)
    d.control.static("/app/ui", %q, { public = true, page = "console" })
    d.control.static("/empty", %q, { public = true, page = "empty" })
    d.control.static("/files", %q, { public = true })
  end)
end }]], F.root .. "/site", F.root .. "/none", F.root .. "/site"))
sys.mkdir_p(F.root .. "/site"); sys.mkdir_p(F.root .. "/none")
F.write(F.root .. "/site/index.html", "<h1>the page</h1>")

-- the serve's log once it is up, and the token from its file
local function up(print_token, extension)
  F.out = F.root .. "/serve-" .. print_token .. (extension and "-pages" or "") .. ".log"
  local p = io.popen(string.format(
    "(cd %q && exec %s %s BOGGART_SERVE_PRINT_TOKEN=%s %q serve --port 0 --model claude-test-local >%q 2>&1 </dev/null) & echo $!",
    F.root, F.env, extension and "BOGGART_EXTENSIONS=" .. F.q(extension) or "", print_token, F.bin, F.out), "r")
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
  ck(not log:find("console", 1, true), "no page is mounted, so no address is printed for one [" .. F.oneline(log) .. "]")
  eq(F.http("GET", "/threads"), 200, "the token in the file opens the serve")
  F.stop_serve()

  log = up("1")
  ck(log:find("\ntoken: " .. tostring(F.token) .. "\n", 1, true), "BOGGART_SERVE_PRINT_TOKEN=1 prints it")
  F.stop_serve()

  log = up("0", F.root .. "/pages.lua")
  local address = F.base .. "/app/ui/"
  ck(log:find("\nconsole: " .. address .. "\n", 1, true), "a mounted page is named [" .. F.oneline(log) .. "]")
  ck(not log:find("#token=", 1, true), "its address does not carry the token into a log")
  ck(not log:find("empty: ", 1, true) and not log:find("/files", 1, true), "a page with no index and a plain mount are not")
  eq(F.shout("curl -s -m 60 " .. F.q(address)), "<h1>the page</h1>", "the address opens with no token, as a browser asks for it")
  F.stop_serve()

  log = up("1", F.root .. "/pages.lua")
  ck(log:find("\nconsole: " .. F.base .. "/app/ui/#token=" .. tostring(F.token) .. "\n", 1, true),
    "where the token may be shown the address signs in [" .. F.oneline(log) .. "]")
end

F.finish(xpcall(body, debug.traceback))
