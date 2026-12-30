-- control_static.lua -- static mounts on the control plane (BBONE-67).
--
-- control.static(prefix, dir, {public, index}) publishes a directory. A public
-- mount is the single hole in the token rule, so the tests that matter are the
-- ones around its edges: a tokenless request reaches the mount's files and
-- nothing else, cannot leave the directory by ".." or a symlink, cannot POST,
-- and with no public mount every tokenless request is still a 401.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, name .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")")
end

local json = require "json"
local proc = require "proc"
local uv = require "uv"
local S = require "control"
require("perm").state().headless = "allow"

-- a site, a secret beside it, and a symlink inside the site pointing at it
local root = os.tmpname() .. "_control_static"
sys.rmtree(root)
sys.mkdir_p(root .. "/site/sub")
sys.mkdir_p(root .. "/private")
local function put(path, text) local f = assert(io.open(path, "w")); f:write(text); f:close() end
put(root .. "/site/index.html", "<h1>home</h1>")
put(root .. "/site/app.js", "console.log(1)")
put(root .. "/site/sub/index.html", "<p>sub</p>")
put(root .. "/private/secret.txt", "SECRET")
put(root .. "/site-other.txt", "SIBLING")
uv.fs_symlink(root .. "/private/secret.txt", root .. "/site/leak.txt")
uv.fs_symlink(root .. "/private", root .. "/site/leakdir")

local server, url = S.start{ host = "127.0.0.1", port = 0 }
if not server then io.write("control_static: server did not start\n"); os.exit(1) end
local auth = "-H 'Authorization: Bearer " .. S.client_token() .. "'"

-- -> status, body, headers text
local function req(method, path, extra)
  local hdr = root .. "/headers.txt"
  local r = proc.run(string.format(
    "curl -sS --max-time 5 --path-as-is -X %s -D '%s' -o - %s '%s%s'",
    method, hdr, extra or "", url, path), 10)
  local f = io.open(hdr, "r"); local h = f and f:read("a") or ""; if f then f:close() end
  return tonumber(h:match("^HTTP/1%.1 (%d+)")), r.out or "", h
end

-- ---- no mounts: the token rule is whole -----------------------------------
eq(req("GET", "/health"), 401, "no mounts: a tokenless request is 401")
eq(req("GET", "/ui/index.html"), 401, "no mounts: a tokenless request for a would-be mount is 401")

-- ---- a public mount --------------------------------------------------------
S.static("/ui", root .. "/site", { public = true })
local st, body, h = req("GET", "/ui/")
eq(st, 200, "public mount: index without a token")
eq(body, "<h1>home</h1>", "the index's bytes")
ok(h:lower():find("content%-type: text/html") ~= nil, "index is text/html")
ok(h:lower():find("cache%-control: no%-store") ~= nil, "index is no-store")
st, body, h = req("GET", "/ui/app.js")
eq(st, 200, "an asset without a token")
ok(h:lower():find("content%-type: text/javascript") ~= nil, "js content type")
ok(not h:lower():find("cache%-control"), "an asset is cacheable")
st, body, h = req("GET", "/ui")
eq(st, 301, "the bare prefix redirects")
ok(h:find("Location: /ui/") ~= nil, "to the prefix with a slash")
st = req("GET", "/ui/sub")
eq(st, 301, "a directory without a slash redirects")
eq(req("GET", "/ui/sub/"), 200, "a subdirectory's index")
st, body = req("HEAD", "/ui/app.js", "-I")
eq(st, 200, "HEAD is served")

-- ---- escapes ---------------------------------------------------------------
eq(req("GET", "/ui/../private/secret.txt"), 404, "../ cannot leave the mount")
eq(req("GET", "/ui/%2e%2e/private/secret.txt"), 404, "encoded ../ cannot leave the mount")
eq(req("GET", "/ui/%2e%2e%2fsite-other.txt"), 404, "encoded slash and .. cannot leave the mount")
eq(req("GET", "/ui/leak.txt"), 404, "a symlink to a file outside is 404")
eq(req("GET", "/ui/leakdir/secret.txt"), 404, "a symlinked directory outside is 404")
eq(req("GET", "/ui/missing.html"), 404, "a missing file is 404")

-- ---- only reads, and only the mount ---------------------------------------
eq(req("POST", "/ui/index.html", "-d x"), 401, "POST to a public mount without a token is refused")
eq(req("POST", "/ui/index.html", auth .. " -d x"), 405, "POST with the token is not served either")
eq(req("GET", "/uix"), 401, "a sibling of the prefix is not public")
eq(req("GET", "/health"), 401, "a route is still 401 without a token")
eq(req("GET", "/routes"), 401, "/routes is still 401 without a token")

-- ---- a private mount -------------------------------------------------------
S.static("/docs", root .. "/site")
eq(req("GET", "/docs/app.js"), 401, "non-public mount without a token is 401")
eq(req("GET", "/docs/app.js", auth), 200, "non-public mount with the token")

-- ---- /routes lists mounts --------------------------------------------------
local _, rbody = req("GET", "/routes", auth)
local okj, routes = pcall(json.decode, rbody)
local seen = {}
for _, m in ipairs(okj and routes.mounts or {}) do seen[m.prefix] = m.public end
ok(seen["/ui"] == true and seen["/docs"] == false, "/routes lists mounts and whether they are public")
ok(not rbody:find(root, 1, true), "/routes does not reveal the mount's directory")

-- ---- removal closes the hole ----------------------------------------------
S.unstatic("/ui")
eq(req("GET", "/ui/"), 401, "an unmounted prefix is 401 again")

-- ---- prefixes the API refuses ---------------------------------------------
ok(not pcall(S.static, "/", root .. "/site", { public = true }), "/ cannot be mounted")
ok(not pcall(S.static, "/a/../b", root .. "/site"), "a prefix with .. is refused")
ok(not pcall(S.static, "/x/", root .. "/site"), "a trailing slash is refused")
ok(not pcall(S.static, "/y", root .. "/nope"), "a missing directory is refused")

-- ---- pages: a mount a person opens in a browser ----------------------------
eq(#S.pages(), 0, "a mount is not a page unless it says so")
ok(not pcall(S.static, "/p", root .. "/site", { page = "app" }), "a page that needs a token is refused")
ok(not pcall(S.static, "/p", root .. "/site", { public = true, index = false, page = "app" }), "a page with no index is refused")
ok(not pcall(S.static, "/p", root .. "/site", { public = true, page = "a\nb" }), "a name that would break the line is refused")
S.static("/p", root .. "/site", { public = true, page = "app" })
S.static("/q", root .. "/private", { public = true, page = "gone" })
local pages = S.pages()
eq(#pages, 1, "a page is listed while its index is there")
eq(pages[1] and pages[1].name .. " " .. pages[1].url, "app " .. url .. "/p/", "with its name and address")
eq(S.pages(true)[1].url, url .. "/p/#token=" .. S.client_token(), "and the token in the fragment when asked")
S.unstatic("/p"); S.unstatic("/q")
eq(#S.pages(), 0, "unmounted, it is gone")

S.unstatic("/docs")
S.stop()
sys.rmtree(root)
io.write(string.format("control_static: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
