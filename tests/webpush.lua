-- webpush.lua -- Web Push from a live serve (lua/webpush.lua) against a
-- stand-in push service in this process. The browser's side of the encryption
-- is the C test's (BOGGART_WEBPUSH_TOOL, tests/c/webpush.c), so a message is
-- read by code other than what wrote it.
--
--   * nothing before a browser subscribes: no key, no file, no request
--   * who may subscribe, what address, how many; what a list shows
--   * the message: headers, VAPID token, one length, a count and no content
--   * one per unanswered ask; none once it is answered, 404/410, 429, 5xx, 302
--   * a revoked token, another token, a serve with a new token
--   * an address that is private at connect time is refused
local uv, json = require("uv"), require("json")
local tool = os.getenv("BOGGART_WEBPUSH_TOOL")
if not tool or package.config:sub(1, 1) == "\\" or not require("webpush_c").available then
  io.write("webpush: skipped (needs BOGGART_WEBPUSH_TOOL and a build with Web Push)\n")
  os.exit(77)
end
local control, webpush, perm = require("control"), require("webpush"), require("perm")
local approvals, tokens = require("approvals"), require("servetokens")

local fails = 0
local function ck(cond, what) if not cond then fails = fails + 1; io.write("  FAIL: ", what, "\n") end; return cond end
local function eq(a, b, what) return ck(a == b, what .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")") end
local function await(check, what, secs)
  local till = uv.hrtime() + (secs or 30) * 1e9
  repeat
    uv.run("nowait")
    if check() then return true end
    uv.sleep(2)
  until uv.hrtime() > till
  return ck(false, "timed out: " .. what)
end
-- time passes with the loop running: for "and then nothing more happens"
local function settle(ms) local till = uv.hrtime() + ms * 1e6; repeat uv.run("nowait"); uv.sleep(2) until uv.hrtime() > till end

-- ---- the stand-in push service ---------------------------------------------------
-- got: every request, { path, headers, body }. answer(n, req) -> status, headers.
local got, answer, conns = {}, function() return 201 end, 0
local svc = uv.new_tcp()
svc:bind("127.0.0.1", 0)
svc:listen(16, function()
  local c = uv.new_tcp()
  svc:accept(c)
  conns = conns + 1
  local buf = ""
  c:read_start(function(err, chunk)
    if err or not chunk then if not c:is_closing() then c:close() end; return end
    buf = buf .. chunk
    while true do
      local head, rest = buf:match("^(.-\r\n)\r\n(.*)$")
      if not head then return end
      local r = { headers = {} }
      r.method, r.path = head:match("^(%S+) (%S+)")
      for k, v in head:gmatch("([%w-]+): *([^\r\n]*)\r\n") do r.headers[k:lower()] = v end
      local n = tonumber(r.headers["content-length"]) or 0
      if #rest < n then return end
      r.body, buf = rest:sub(1, n), rest:sub(n + 1)
      got[#got + 1] = r
      local status, extra = answer(#got, r)
      if status then
        c:write("HTTP/1.1 " .. status .. " x\r\n" .. (extra or "") .. "content-length: 2\r\n\r\nno")
      end
    end
  end)
end)
local origin = "http://127.0.0.1:" .. svc:getsockname().port

-- ---- browsers ----------------------------------------------------------------------
local function run(cmd) local p = io.popen(cmd); local s = p:read("a"); p:close(); return s end
local function bytes(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end
local function hex(s) return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end)) end
local function b64url(s) return (require("b64").encode(s):gsub("[+/=]", { ["+"] = "-", ["/"] = "_", ["="] = "" })) end
local function unb64url(s) s = s:gsub("[-_]", { ["-"] = "+", ["_"] = "/" }); return require("b64").decode(s .. ("="):rep(-#s % 4)) end
local function browser(name)
  local priv, pub, secret = run("'" .. tool .. "' keys"):match("(%x+)\n(%x+)\n(%x+)")
  return { priv = priv, secret = secret, sub = { endpoint = origin .. "/send/" .. name, expirationTime = json.null,
    keys = { p256dh = b64url(bytes(pub)), auth = b64url(bytes(secret)) } } }
end
local dir = dofile("tests/scratch_guard.lua").dir("webpush")
local function open(b, r)
  local f = assert(io.open(dir .. "/msg", "w")); f:write(hex(r.body), "\n"); f:close()
  local text = run(("'%s' open %s %s < '%s/msg'"):format(tool, b.priv, b.secret, dir))
  local ok, t = pcall(json.decode, text)
  return ok and t or nil, text
end

-- ---- the serve -------------------------------------------------------------------------
local TOKEN = "own-token-of-this-serve"
local port = 0
local function start(token)
  local srv = assert(control.start { host = "127.0.0.1", port = port, token = token or TOKEN, notify_sink = function() end,
    notify_inbox_after = 0.2, panes = false })
  port = srv:port()
end
local function call(token, method, path, body)
  local req = http.begin { url = "http://127.0.0.1:" .. port .. path, method = method, timeout = 40,
    headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" }, body = body and json.encode(body) or nil }
  local parts, st, code = {}, nil, nil
  await(function() parts[#parts + 1] = req:take(); st, code = req:status(); return st ~= "running" end, method .. " " .. path, 45)
  req:close()
  local text = table.concat(parts)
  local ok, t = pcall(json.decode, text)
  return code, ok and t or {}, text
end
local function ask(cmd)
  local rec = perm.request("bash", { command = cmd }); rec.serve_job = 1
  return perm.track(rec)
end
-- a store of its own, so a second run in the same home starts from nothing;
-- the key stays in the credential store, so its making is counted instead
tokens.set_dir(dir .. "/serve")
local made, make = 0, auth.signing_key
auth.signing_key = function(...) made = made + 1; return make(...) end
local file = tokens.path():gsub("tokens%.json$", "webpush.json")
local function listed(token) local _, t = call(token, "GET", "/push/subscriptions"); return t.subscriptions or {} end

local function body()
  webpush.test_origin, webpush.TEST_GAP_S, webpush.BACKOFF_S = origin, 0, 0.05
  webpush.GAP_S = 0
  start()

  -- off until a browser subscribes
  eq(#listed(TOKEN), 0, "nobody is subscribed")
  local early = ask("make early")
  settle(500)
  ck(made == 0 and not sys.stat(file) and conns == 0 and not webpush._state().watch,
    "with nobody subscribed there is no key, no file, no watcher and no request")
  approvals.decide(early, "deny")

  -- the key: made on the first POST, the same afterwards
  local code, t = call(TOKEN, "POST", "/push/key")
  local key = t.key
  ck(code == 200 and type(key) == "string" and #key == 87 and #unb64url(key) == 65, "an uncompressed P-256 key in base64url")
  eq(select(2, call(TOKEN, "POST", "/push/key")).key, key, "asking again answers the same key")

  -- what is refused
  local a = browser("a")
  local function try(change)
    local s = json.decode(json.encode(a.sub)); change(s)
    return (call(TOKEN, "POST", "/push/subscriptions", s))
  end
  for _, url in ipairs({ "http://push.example.com/x", "https://127.0.0.1/x", "https://[::1]/x", "https://localhost/x",
      "https://2130706433/x", "https://0x7f.1/x", "https://push.example.com:8443/x", "https://me@push.example.com/x",
      "https://push.example.com\\@127.0.0.1/x", "https://push.example.com", "https://push..example.com/x",
      "https://push.example.com/a b", "https://push.example.com/x#y", "file:///etc/passwd", "", origin .. "0/x",
      "https://push.example.com/" .. ("x"):rep(webpush.MAX_ENDPOINT) }) do
    eq(try(function(s) s.endpoint = url end), 400, "refused: " .. url:sub(1, 60))
  end
  eq(try(function(s) s.endpoint = nil end), 400, "refused: no endpoint")
  eq(try(function(s) s.keys = nil end), 400, "refused: no keys")
  eq(try(function(s) s.keys.auth = s.keys.auth:sub(1, 10) end), 400, "refused: a short auth secret")
  eq(try(function(s) s.keys.p256dh = b64url("\4" .. ("\1"):rep(64)) end), 400, "refused: a key off the curve")
  eq(try(function(s) s.keys.p256dh = ("A"):rep(200000) end), 400, "refused: a very long key")
  ck(not sys.stat(file), "nothing refused is kept")

  -- subscribed: the answer and the list say which service, never the address or the keys
  a.sub.label = "Ana\27[31ms\nphone" .. ("\u{e9}"):rep(60)
  local text
  code, t, text = call(TOKEN, "POST", "/push/subscriptions", a.sub)
  local id = t.id
  eq(code, 201, "a browser subscribes [" .. text .. "]")
  ck(id and t.service == origin:sub(8) and t.label:find("^Ana %[31ms phone") and #t.label <= 80 and utf8.len(t.label), "the label is one line of text, cut at a character")
  local _, _, list = call(TOKEN, "GET", "/push/subscriptions")
  ck(not (text .. list):find("/send/", 1, true) and not list:find(a.sub.keys.auth, 1, true), "no answer carries the address or the keys")
  eq((uv.fs_stat(file) or { mode = 0 }).mode & 511, 384, "the file is 0600")
  eq(select(2, call(TOKEN, "POST", "/push/subscriptions", a.sub)).id, id, "subscribing again renews it")
  eq(#listed(TOKEN), 1, "and adds no second one")

  -- a test message: what the push service sees, and what the browser reads
  eq(call(TOKEN, "POST", "/push/subscriptions/" .. id .. "/test"), 200, "a test message is sent")
  local r = got[#got]
  local h = r and r.headers or {}
  ck(#got == 1 and r.method == "POST" and r.path == "/send/a", "one POST to the endpoint")
  ck(h["content-encoding"] == "aes128gcm" and tonumber(h.ttl) <= 60 and h.urgency == "high" and h.topic == "boggart-test"
    and not h.authorization:find(TOKEN, 1, true), "RFC 8030 and 8188 headers")
  local jwt, k = h.authorization:match("^vapid t=([%w_.-]+), k=([%w_-]+)$")
  eq(k, key, "signed as the key the browser subscribed with")
  local signed, sig = jwt:match("^(.*)%.(.-)$")
  local claims = json.decode(unb64url(signed:match("%.(.*)$")))
  ck(auth.verify(hex(unb64url(k)), signed, hex(unb64url(sig))), "the VAPID token is signed with ES256")
  ck(claims.aud == origin and claims.exp > os.time() and claims.exp <= os.time() + 86400 and claims.sub:find("^https://"), "for this service, for less than a day")
  local msg = open(a, r)
  ck(msg and msg.test == true and msg.v == 1, "the browser's key opens it")
  local size = #r.body
  ck(listed(TOKEN)[1].last.ok == true, "the list says it went")

  -- an ask: once, after its wait, with a count and nothing about it
  local SECRET = "deploy --password hunter2 /srv/private/thing"
  got = {}
  local one = ask(SECRET)
  await(function() return #got > 0 end, "the unanswered ask is pushed")
  settle(400)
  eq(#got, 1, "one message for one ask")
  local m, plain = open(a, got[1])
  ck(m and m.count == 1 and m.what == "approval" and m.open == "inbox", "it says one approval waits [" .. plain .. "]")
  local n = 0
  for name in pairs(m or {}) do n = n + 1; ck(({ v = 1, count = 1, what = 1, open = 1 })[name], "no other field: " .. name) end
  ck(not plain:find("deploy", 1, true) and not plain:find("bash", 1, true) and not plain:find(one, 1, true), "neither the command, the tool nor the id")
  eq(#got[1].body, size, "every message has the same length")
  eq(got[1].headers.topic, "boggart-inbox", "a later one replaces it")
  local two = ask("ls")
  await(function() return #got == 2 end, "a second ask")
  ck((open(a, got[2]) or {}).count == 2, "counts both")
  -- one ask after another does not make a stream of notices
  webpush.GAP_S = 4
  local three = ask("one"); settle(400); local four = ask("two"); settle(400)
  eq(#got, 2, "nothing more for a while")
  await(function() return #got == 3 end, "then one message")
  settle(300)
  ck(#got == 3 and (open(a, got[3]) or {}).count == 4, "for all of them")
  webpush.GAP_S = 0
  for _, x in ipairs({ one, two, three, four }) do approvals.decide(x, "deny") end

  -- a Fleet agent's own ask is in the inbox too
  got = {}
  local reg = control.fleet.registry
  local robot = reg:register { provider = "claude", name = "Robot" }
  reg:update(robot.id, robot.generation, { state = "waiting_for_approval", attention = true, reported_at = "f1",
    request = { id = "r1", summary = "rm -rf build" } })
  await(function() return #got == 1 end, "a Fleet agent's ask is pushed")
  reg:update(robot.id, robot.generation, { state = "running", request = false })
  await(function() return #webpush.items() == 0 end, "and is gone once answered")

  -- answered in time, or while a retry waits: nothing
  got = {}
  approvals.decide(ask("quick"), "deny")
  settle(500)
  eq(#got, 0, "an ask answered in time is not pushed")
  answer = function() return 429, "retry-after: 1\r\n" end
  one = ask("slow")
  await(function() return #got == 1 end, "the first try")
  settle(300)
  eq(#got, 1, "429: not again before Retry-After")
  approvals.decide(one, "deny")
  settle(1200)
  eq(#got, 1, "answered while the retry waited: not sent again")
  ck(next(webpush._state().jobs) == nil, "and the job is gone")

  -- 5xx: again, a bounded number of times; the last word is told
  got = {}
  answer = function(i) return i < 3 and 503 or 201 end
  one = ask("again")
  await(function() return #got == 3 end, "a failing push service is tried again")
  settle(300); eq(#got, 3, "until it takes the message")
  approvals.decide(one, "deny")
  got = {}
  answer = function() return 500 end
  one = ask("never")
  await(function() return #got == webpush.TRIES end, "bounded tries")
  settle(700)
  eq(#got, webpush.TRIES, "and no more than that")
  eq(listed(TOKEN)[1].last.error, "the push service answered 500", "the list says why")
  approvals.decide(one, "deny")

  -- a redirect is not followed; 403 is not retried
  got = {}
  answer = function(_, q) if q.path == "/inside" then return 200 end; return 307, "location: " .. origin .. "/inside\r\n" end
  code, t = call(TOKEN, "POST", "/push/subscriptions/" .. id .. "/test")
  settle(200)
  ck(code == 502 and #got == 1 and t.error == "the push service answered 307", "a redirect is not followed")

  webpush.TEST_GAP_S = 60
  eq(call(TOKEN, "POST", "/push/subscriptions/" .. id .. "/test"), 429, "not one test message after another")
  webpush.TEST_GAP_S = 0

  -- a private address behind a public-looking name (curl answers *.localhost itself)
  got = {}
  local inside = browser("x")
  inside.sub.endpoint = "https://push.localhost/x"
  t = select(2, call(TOKEN, "POST", "/push/subscriptions", inside.sub))
  local began, spec = http.begin, nil
  http.begin = function(s) if s.url:find("push.localhost", 1, true) then spec = s end; return began(s) end
  local why
  code, why = call(TOKEN, "POST", "/push/subscriptions/" .. t.id .. "/test")
  http.begin = began
  ck(spec and spec.public_only == true and not spec.follow and spec.timeout <= 15, "sent with the address guard, no redirects and a deadline")
  ck(code == 502 and why.error == "the push service could not be reached", "a name that is loopback is refused, and says no more than that")
  eq(call(TOKEN, "DELETE", "/push/subscriptions/" .. t.id), 200, "unsubscribed")

  -- other tokens: each its own, none another's
  answer = function() return 201 end
  local wtok, wrec = tokens.mint("write", "phone")
  local rtok = tokens.mint("read", "viewer")
  local b = browser("b")
  eq(call(rtok, "POST", "/push/subscriptions", b.sub), 403, "a read token cannot subscribe")
  eq(#listed(wtok), 0, "a token does not see another's subscriptions")
  eq(call(wtok, "POST", "/push/subscriptions/" .. id .. "/test"), 404, "nor sends to them")
  eq(call(wtok, "DELETE", "/push/subscriptions/" .. id), 404, "nor removes them")
  code, t = call(wtok, "POST", "/push/subscriptions", b.sub)
  eq(code, 201, "a write token subscribes its own browser")
  local bid = t.id
  local atok, arec = tokens.mint("write", "robot")
  require("principals").bind("token", arec.id, "agent:webpush-robot")
  eq(call(atok, "POST", "/push/key"), 403, "an agent's token gets no key")
  eq(call(atok, "POST", "/push/subscriptions", browser("c").sub), 403, "and cannot subscribe an address")

  got = {}
  one = ask("both")
  await(function() return #got == 2 end, "both browsers are told")
  approvals.decide(one, "deny")
  local P = require("principals")
  P.bind("token", wrec.id, "human:webpush-visitor")
  ck(P.suspend("human:webpush-visitor"), "its person is suspended")
  got = {}
  one = ask("suspended")
  await(function() return #got > 0 end, "the other browser is told")
  settle(400)
  ck(#got == 1 and got[1].path == "/send/a" and #webpush.rows() == 2, "a suspended person's browser is not, and is kept")
  approvals.decide(one, "deny"); P.resume("human:webpush-visitor")
  tokens.remove_where(function(x) return x.id == wrec.id end)
  got = {}
  one = ask("revoked")
  await(function() return #got > 0 end, "the other browser is told")
  settle(400)
  ck(#got == 1 and got[1].path == "/send/a", "a revoked token's browser is not")
  approvals.decide(one, "deny")
  local left = false
  for _, x in ipairs(webpush.rows()) do left = left or x.id == bid end
  ck(not left, "and its subscription is gone")

  -- how many
  local max = webpush.MAX_PER_OWNER
  for i = 2, max do call(TOKEN, "POST", "/push/subscriptions", (function() local s = browser("n" .. i).sub; return s end)()) end
  eq(#listed(TOKEN), max, "up to the limit")
  eq(call(TOKEN, "POST", "/push/subscriptions", browser("over").sub), 409, "one more is refused")
  webpush.MAX_TOTAL = max
  local t2 = tokens.mint("write", "tablet")
  eq(call(t2, "POST", "/push/subscriptions", browser("t").sub), 409, "and the server has its own limit")
  webpush.MAX_TOTAL = 64

  -- a push service that says nothing holds up a few requests, not all of them
  got = {}
  answer = function() return nil end
  webpush.TIMEOUT_S = 1
  one = ask("silence")
  await(function() return #got == webpush.MAX_SENDING end, "a silent push service")
  settle(300)
  eq(#got, webpush.MAX_SENDING, "a few requests at once")
  approvals.decide(one, "deny")
  await(function() return next(webpush._state().jobs) == nil end, "each ends at its deadline")
  eq(#got, webpush.MAX_SENDING, "and the rest are not sent once the ask is answered")
  webpush.TIMEOUT_S = 10

  -- gone at the push service: removed here
  got = {}
  answer = function(_, q) return q.path == "/send/a" and 410 or 201 end
  one = ask("gone")
  await(function() return #got == max end, "every browser is told")
  await(function() return #webpush.rows() == max - 1 end, "410 removes the subscription")
  approvals.decide(one, "deny")
  for _, x in ipairs(listed(TOKEN)) do ck(x.id ~= id, "the right one") end

  -- the serve restarts: with its token the browsers are still told, with a new one not
  answer = function() return 201 end
  control.stop(); got = {}
  start()
  one = ask("after a restart")
  await(function() return #got == max - 1 end, "subscriptions outlive a restart")
  approvals.decide(one, "deny")
  control.stop(); got = {}
  start("another-token-altogether")
  one = ask("new token")
  settle(600)
  eq(#got, 0, "what the old token subscribed ends with it")
  eq(call("another-token-altogether", "POST", "/push/subscriptions", browser("z").sub), 201, "the new token subscribes")
  eq(#webpush.rows(), 1, "which clears the old ones away")
  approvals.decide(one, "deny")
end

local ok, err = xpcall(body, debug.traceback)
control.stop(); svc:close(); uv.run("nowait")
pcall(sys.rmtree, dir)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
if fails > 0 then io.write("webpush: ", fails, " failed\n"); os.exit(1) end
io.write("webpush: ok\n")
os.exit(0)
