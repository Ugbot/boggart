-- api_import_http: imported API credentials and bodies as they reach a server
-- (BBONE-113), against an echo server (tests/fixtures/http/echo_server.py):
--
--   * basic auth: the stored "user:password" goes out as Authorization: Basic,
--     a bare key as "key:" (an empty password)
--   * query auth: C appends NAME=<encoded secret> to the URL, after the
--     operation's own query, and sends no Authorization header
--   * neither credential value is ever in the Lua request table
--   * a query credential that does not exist fails before sending; the
--     streaming http.begin refuses auth_query rather than drop it
--   * a multipart body arrives with its file and text parts
--
-- Exits 1 without python3, like the other socket suites.
local json = require("json")
bog.userdir = os.tmpname() .. "_boggart_api_http"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local imp = require("apiimport")
local b64 = require("b64")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local cwd = io.popen("pwd"):read("l")
local srv = io.popen(string.format("python3 %q", cwd .. "/tests/fixtures/http/echo_server.py"), "r")
local port = tonumber(srv:read("l"))
if not port then io.write("  FAIL: the echo server did not start (python3 on PATH?)\n"); os.exit(1) end
local base = "http://127.0.0.1:" .. port

assert(auth.set_secret("APIH_BASIC", "alice:s3cret"))
assert(auth.set_secret("APIH_BARE", "sk_live_only"))
assert(auth.set_secret("APIH_QKEY", "k/ey&=1 x"))

local doc = { openapi = "3.0.0", servers = { { url = base } }, paths = {
  ["/things"] = { get = { operationId = "things",
    parameters = { { name = "n", ["in"] = "query", schema = { type = "integer" } } },
    responses = { ["200"] = { description = "ok" } } } },
  ["/upload"] = { post = { operationId = "upload",
    requestBody = { content = { ["multipart/form-data"] = { schema = { type = "object", properties = {
      note = { type = "string" }, file = { type = "string", format = "binary" } } } } } },
    responses = { ["200"] = { description = "ok" } } } },
} }
local ops = {}
for _, o in ipairs(assert(imp.normalize(doc)).ops) do ops[o.operation_id] = o end

-- what Lua handed to http.request, to check no credential value is in it
local seen = {}
local real = imp.request
imp.request = function(req)
  seen[#seen + 1] = json.encode({ url = req.url, headers = req.headers, body = req.body })
  return real(req)
end
-- the document's server is the provider's base URL, as apiproviders.register sets it
local function call(op, cfg, args)
  cfg.base_url = base
  return imp.call(op, cfg, args)
end
local function echo(r)
  local ok, v = pcall(json.decode, r)
  return ok and type(v) == "table" and v or { raw = r }
end

local function body()
  -- basic
  local e = echo(call(ops.things, {}, { n = 1 }))
  ck(e.headers and e.headers.authorization == nil, "no auth configured: no Authorization header")
  e = echo(call(ops.things, { auth = { type = "basic", secret = "APIH_BASIC" } }, {}))
  eq(e.headers and e.headers.authorization, "Basic " .. b64.encode("alice:s3cret"), "basic: user:password")
  e = echo(call(ops.things, { auth = { type = "basic", secret = "APIH_BARE" } }, {}))
  eq(e.headers and e.headers.authorization, "Basic " .. b64.encode("sk_live_only:"),
    "basic: a bare key is the user name with an empty password")

  -- query
  e = echo(call(ops.things, { auth = { type = "query", name = "api_key", secret = "APIH_QKEY" } }, { n = 2 }))
  eq(e.path, "/things?n=2&api_key=k%2Fey%26%3D1%20x", "query: the secret is appended, percent-encoded, after the query")
  ck(e.headers and e.headers.authorization == nil, "query: no Authorization header as well")
  e = echo(call(ops.things, { auth = { type = "query", name = "key", secret = "APIH_QKEY" } }, {}))
  eq(e.path, "/things?key=k%2Fey%26%3D1%20x", "query: '?' when the URL has no query yet")
  for _, s in ipairs(seen) do
    ck(not s:find("s3cret", 1, true) and not s:find("k/ey", 1, true) and not s:find("sk_live_only", 1, true),
      "no credential value was in the Lua request table")
  end

  -- a missing query credential refuses in C, before anything is sent
  local st, why = http.request({ url = base .. "/things", method = "GET", timeout = 5,
    auth_query = "api_key", auth_secret = "APIH_NOT_STORED" })
  ck(st == nil and tostring(why):find("no credential", 1, true), "a missing query credential is an error: " .. tostring(why))
  st, why = http.request({ url = base .. "/things", method = "GET", timeout = 5,
    auth_query = "a&b", auth_secret = "APIH_QKEY" })
  ck(st == nil and tostring(why):find("bad parameter name", 1, true), "a query name that would add a parameter is refused")
  local okb, berr = pcall(http.begin, { url = base .. "/things", auth_query = "api_key", auth_secret = "APIH_QKEY" })
  ck(not okb and tostring(berr):find("auth_query", 1, true), "http.begin refuses auth_query: " .. tostring(berr))

  -- multipart
  e = echo(call(ops.upload, {}, { body = { note = "hi", file = { filename = "a.txt",
    content_type = "text/plain", content = "hello" } } }))
  local ct = e.headers and e.headers["content-type"] or ""
  local bnd = ct:match("^multipart/form%-data; boundary=(%S+)$")
  ck(bnd ~= nil, "multipart content type with a boundary: " .. ct)
  ck(bnd and e.body:find("--" .. bnd .. "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n"
    .. "Content-Type: text/plain\r\n\r\nhello\r\n", 1, true), "the file part arrives: " .. tostring(e.body))
  ck(bnd and e.body:find("name=\"note\"\r\n\r\nhi\r\n--" .. bnd .. "--\r\n", 1, true), "the text part and the end arrive")
end

local ok, err = pcall(body)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
pcall(http.request, { url = base .. "/quit", method = "GET", timeout = 5 })
srv:close()
io.write(string.format("api_import_http: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
