-- webpush.lua -- tell a browser whose page is closed that something waits for
-- an answer (Web Push: RFC 8030, 8291, 8292). docs/web-push.md is the contract.
--
-- A browser subscribes with its own push service (run by its vendor) and hands
-- this server the address that service gave it. When an ask in the inbox has
-- waited notifier.INBOX_AFTER seconds, a short encrypted message goes to that
-- address. It says how many wait and nothing about them, and the notification
-- it raises opens the inbox: there is no answer to give from it.
--
-- Off until a browser subscribes: before that no key is made, no watcher runs
-- and nothing is sent anywhere.
--
-- The address is a URL a client hands us and this process then posts to, so:
-- https on the default port and a DNS name only; the address curl connects to
-- must be public (src/lhttp.c, public_only, after DNS, no proxy); no redirect
-- is followed and nothing of the answer but its status is read or told.
local M = {
  MAX_PER_OWNER = 8, MAX_TOTAL = 64,     -- subscriptions
  MAX_ENDPOINT = 2048, MAX_LABEL = 80,   -- bytes
  KEEP_S = 90 * 86400,       -- one its browser has not renewed for this long goes
  MAX_SENDING = 4,           -- requests at once
  TRIES = 4, BACKOFF_S = 5, MAX_WAIT_S = 120,
  TIMEOUT_S = 10, CONNECT_S = 5,
  TTL_S = 300,               -- how long a push service may hold one for a browser that is away
  GAP_S = 20,                -- between two messages to one browser; the later one counts for both
  TEST_GAP_S = 5,            -- between two test messages of one owner
  JWT_S = 12 * 3600,         -- RFC 8292 allows 24 h
  SIZE = 128,                -- every message is padded to this, so its length says nothing
  KEY_NAME = "webpush.vapid",
  CONTACT = "https://github.com/Ugbot/boggart",
  -- Tests only: the one http origin a stand-in push service listens on. Never
  -- read from the environment or a file, so no installation can turn it on.
  test_origin = nil,
}
local json = require("json")

local state                  -- what a running serve holds; nil when none runs

local function respond(status, body) return status, json.encode(body), { content_type = "application/json" } end
local function refuse(status, code, why) return respond(status, { error = why, code = code }) end

-- ---- encoding -------------------------------------------------------------------
local function b64url(s)
  return (require("hash_c").b64encode(s):gsub("[+/=]", { ["+"] = "-", ["/"] = "_", ["="] = "" }))
end
-- the n bytes a browser's key must be, or nil
local function unb64url(s, n)
  if type(s) ~= "string" or #s > 2 * n then return nil end
  s = s:gsub("=+$", "")
  if s:find("[^%w_-]") then return nil end
  s = s:gsub("[-_]", { ["-"] = "+", ["_"] = "/" }) .. ("="):rep(-#s % 4)
  local out = require("hash_c").b64decode(s)
  return out and #out == n and out or nil
end
local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end

-- A label is shown in a list on somebody's screen: text, on one line.
local function clean_label(s)
  if type(s) ~= "string" then return nil end
  s = require("util").to_valid_utf8(s):gsub("%c", " "):gsub("\xC2[\x80-\x9F]", " ")
  if #s > M.MAX_LABEL then
    s = s:sub(1, (utf8.offset(s, 0, M.MAX_LABEL + 1) or 1) - 1)
  end
  s = s:match("^%s*(.-)%s*$")
  return s ~= "" and s or nil
end

-- endpoint(url) -> its origin | nil, why
function M.endpoint(url)
  if type(url) ~= "string" or url == "" then return nil, "a subscription needs its endpoint" end
  if #url > M.MAX_ENDPOINT then return nil, "the endpoint is too long" end
  if url:find("[^\33-\126]") then return nil, "the endpoint is not a URL" end
  if M.test_origin and url:sub(1, #M.test_origin + 1) == M.test_origin .. "/" then return M.test_origin end
  local host = url:match("^https://([^/?#]+)/[^#]*$")
  if not host then return nil, "the endpoint must be an https URL" end
  host = host:lower():gsub(":443$", "")
  if #host > 253 or host:find("..", 1, true) or not host:find("^%w[%w.-]*%.%a[%w-]*$") then
    return nil, "the endpoint must name a public host, on the default port"
  end
  return "https://" .. host
end

-- ---- who a subscription belongs to -------------------------------------------------
-- The scoped token that made it, or the listener's own token by a tag of it. A
-- generated token is new at every start, so what was subscribed with the old
-- one ends with it; a token kept in a file goes on.
local function own_tag()
  local tok = require("control").client_token()
  return "own:" .. (tok and require("hash_c").sha256("webpush:" .. tok):sub(1, 16) or "none")
end
local function owner_of(req) return req.token_id or own_tag() end

-- may(owner) -> may it still see the inbox? Asked again before every message.
-- What this cannot establish is a no.
function M.may(owner)
  local ok, yes = pcall(function()
    if owner:sub(1, 4) == "own:" then return owner == own_tag() end
    local T = require("servetokens")
    if not T.live(owner) then return false end
    local r = T.get(owner)
    if not r or r.scope ~= "read" and r.scope ~= "write" then return false end
    -- an agent's token opens the inbox too, but there is no browser behind it,
    -- and an address of its choosing would be a way out of its sandbox
    return require("principals").kind_of(r.principal or require("principals").resolve("token", owner)) ~= "agent"
  end)
  return ok and yes == true
end

-- ---- the file ------------------------------------------------------------------------
-- $BOGGART_HOME/serve/webpush.json, 0600 beside tokens.json and written under
-- the same lock. Not the SQLite store: the `sql` tool reads that, and an
-- endpoint with its keys is enough to send that browser a message.
local function path()
  local p = require("servetokens").path()
  return p and (p:gsub("tokens%.json$", "webpush.json")) or nil
end

local function valid(r)
  return type(r) == "table" and type(r.id) == "string" and type(r.owner) == "string" and type(r.at) == "string"
    and type(r.endpoint) == "string" and unb64url(r.p256dh, 65) and unb64url(r.auth, 16)
    and math.type(r.created) == "integer" and math.type(r.renewed) == "integer"
end

-- rows() -> every subscription. A missing or damaged file is none.
function M.rows()
  local p = path()
  local f = p and io.open(p, "r")
  if not f then return {} end
  local s = f:read("a"); f:close()
  local ok, t = pcall(json.decode, s)
  local out = {}
  for _, r in ipairs(ok and type(t) == "table" and type(t.subscriptions) == "table" and t.subscriptions or {}) do
    if valid(r) then out[#out + 1] = r end
  end
  return out
end

local function save(list)
  local p = path()
  local tmp = p .. ".tmp." .. serve.token(4)
  local f, why = io.open(tmp, "w")
  if not f then return nil, why end
  pcall(sys.chmod, tmp, 384)            -- 0600, before anything is in it
  local okw = f:write(json.encode({ subscriptions = #list > 0 and list or json.array }))
  local okc = f:close()
  if not (okw and okc) then os.remove(tmp); return nil, "could not write the subscriptions" end
  local ok, rerr = os.rename(tmp, p)
  if not ok then os.remove(tmp); return nil, rerr end
  return true
end

-- One whose token is gone or that nobody renewed. A row of another listener is
-- judged by its age alone: only that listener knows its own token.
local function dead(r)
  if r.renewed + M.KEEP_S < os.time() then return true end
  if r.owner:sub(1, 4) == "own:" then return state ~= nil and r.at == state.at and r.owner ~= own_tag() end
  return require("servetokens").get(r.owner) == nil
end

-- change(fn) -> fn(rows)'s results. fn edits the list it is given and answers
-- something true for it to be kept.
local function change(fn)
  return require("servetokens").locked(function()
    local list = {}
    for _, r in ipairs(M.rows()) do if not dead(r) then list[#list + 1] = r end end
    local res = table.pack(fn(list))
    if res[1] then
      local ok, why = save(list)
      if not ok then return nil, why, "store" end
      if state then                    -- what is remembered of the ones that went, goes
        local last, told = {}, {}
        for _, r in ipairs(list) do last[r.id], told[r.id] = state.last[r.id], state.told[r.id] end
        state.last, state.told = last, told
      end
    end
    return table.unpack(res, 1, res.n)
  end)
end

-- the subscriptions this listener sends to: a page belongs to an address, and
-- the inbox a click opens is the one at that address
local function mine(r) return state ~= nil and r.at == state.at end
local function find(id)
  for _, r in ipairs(M.rows()) do if r.id == id and mine(r) then return r end end
end

local function view(r)
  return { id = r.id, label = r.label, service = (r.endpoint:match("^%w+://([^/?#]+)")), created = r.created,
    renewed = r.renewed, last = state and state.last[r.id] or nil }
end

-- ---- the key this server is known by (RFC 8292) ----------------------------------------
-- key(make) -> the public key in base64url. Kept with the credentials
-- (src/lauth.c), which make it on first use; the private half stays there.
local signed = {}            -- origin -> { jwt, until }, for the key in signed_with
local signed_with
function M.key()
  if not require("webpush_c").available then return nil, "this build has no Web Push" end
  local hex, why = auth.signing_key(M.KEY_NAME)
  if not hex then return nil, why end
  local key = b64url(unhex(hex))
  if key ~= signed_with then signed, signed_with = {}, key end
  return key
end

local function contact()
  local c = os.getenv("BOGGART_PUSH_CONTACT") or ""
  return #c <= 200 and not c:find("[%c\"\\ ]") and (c:find("^mailto:.+@.") or c:find("^https://.")) and c or M.CONTACT
end

-- the Authorization header for a push service: who we are, for that service only
function M.authorization(origin)
  local now = os.time()
  local s = signed[origin]
  if not s or s.till < now + 600 then
    local key, why = M.key()
    if not key then return nil, why end
    local till = now + M.JWT_S
    local text = b64url(json.encode({ typ = "JWT", alg = "ES256" })) .. "."
      .. b64url(json.encode({ aud = origin, exp = till, sub = contact() }))
    local sig, serr = auth.sign(M.KEY_NAME, text)
    if not sig then return nil, serr end
    s = { jwt = text .. "." .. b64url(unhex(sig)), till = till }
    local n = 0
    for _ in pairs(signed) do n = n + 1 end
    if n >= M.MAX_TOTAL then signed = {} end
    signed[origin] = s
  end
  return "vapid t=" .. s.jwt .. ", k=" .. signed_with
end

-- ---- sending ------------------------------------------------------------------------------
-- One job per subscription and kind, so what can queue is bounded by the
-- subscriptions. An ask's job names no ask: what waits is looked up when it is
-- sent, and with nothing waiting any more nothing is.
--
-- job = { id =, kind = "ask"|"test", tries =, at = ms, req =, again =, done = fn(ok, why) }
local pump

local function now_ms() local uv = require("uv"); uv.update_time(); return uv.now() end

local function wake(ms)
  if not state then return end
  if not state.timer then
    state.timer = require("uv").new_timer()
    state.timer:unref()
  end
  state.timer:start(math.max(0, math.ceil(ms)), 0, function() pump() end)
end

local function enqueue(id, kind, done)
  local k = id .. ":" .. kind
  local j = state.jobs[k]
  if not j then
    local at = now_ms()
    if kind == "ask" and state.told[id] then at = math.max(at, state.told[id] + M.GAP_S * 1000) end
    state.jobs[k] = { id = id, kind = kind, tries = 0, at = at, done = done }
  elseif j.req then
    j.again = true
  end
  wake(0)
end

-- the message for an ask -> payload, ttl | nil when nothing waits
local function ask_message()
  local waiting = state.watch and state.watch:waiting() or {}
  if #waiting == 0 then return nil end
  local what, ttl, t = waiting[1].what, 0, os.time()
  for _, it in ipairs(waiting) do
    if it.what ~= what then what = nil end
    ttl = math.max(ttl, tonumber(it.deadline) and it.deadline - t or M.TTL_S)
  end
  return { v = 1, count = #waiting, what = what, open = "inbox" }, math.max(1, math.min(M.TTL_S, math.floor(ttl)))
end

-- begin(job) -> true | nil, why. A nil why drops the job without a word.
local function begin(j)
  local r = find(j.id)
  if not r then return nil end
  if dead(r) then change(function() return true end); return nil end   -- which drops it
  if not M.may(r.owner) then return nil end
  local origin, bad = M.endpoint(r.endpoint)
  if not origin then return nil, bad end
  local msg, ttl
  if j.kind == "test" then msg, ttl = { v = 1, test = true }, 60 else msg, ttl = ask_message() end
  if not msg then return nil end
  local body, why = require("webpush_c").seal(unb64url(r.p256dh, 65), unb64url(r.auth, 16), json.encode(msg), M.SIZE)
  if not body then return nil, why end
  local who, werr = M.authorization(origin)
  if not who then return nil, werr end
  local ok, req = pcall(http.begin, { url = r.endpoint, method = "POST", body = body,
    headers = { "Content-Type: application/octet-stream", "Content-Encoding: aes128gcm", "TTL: " .. ttl,
      "Urgency: high", "Topic: boggart-" .. (j.kind == "test" and "test" or "inbox"), "Authorization: " .. who },
    timeout = M.TIMEOUT_S, connect_timeout = M.CONNECT_S, max_bytes = 1024,
    public_only = origin ~= M.test_origin })
  if not ok or not req then return nil, "could not be reached" end
  j.req, j.tries = req, j.tries + 1
  if j.kind == "ask" then state.told[j.id] = now_ms() end
  return true
end

local function finish(k, j, ok, why)
  if j.req then pcall(j.req.close, j.req); j.req = nil end
  state.jobs[k] = nil
  if ok or why then state.last[j.id] = { at = os.time(), ok = ok == true, error = why } end
  if j.done then pcall(j.done, ok == true, why) end
  if j.again then enqueue(j.id, j.kind) end
end

-- forget(id): the push service says the browser is gone.
local function forget(id)
  change(function(list)
    for i, r in ipairs(list) do if r.id == id then table.remove(list, i); return true end end
  end)
end

-- The status of a finished request, and what it means for the job. Refused
-- addresses and failed connections read the same, or this would say which
-- private names and addresses exist.
local function settle(k, j)
  local st, code = j.req:status()
  if st == "running" then return end
  local info = j.req:info() or {}
  if st == "done" and code >= 200 and code < 300 then return finish(k, j, true) end
  if st == "done" and (code == 404 or code == 410) then
    forget(j.id)
    j.again = nil
    return finish(k, j, false, "the browser has unsubscribed")
  end
  local why = st == "done" and "the push service answered " .. math.tointeger(code) or "the push service could not be reached"
  local wait = M.BACKOFF_S * 2 ^ (j.tries - 1)
  if st == "done" and tonumber(info.retry_after) then wait = math.max(wait, tonumber(info.retry_after)) end
  local again = (st ~= "done" or code == 429 or code >= 500) and code ~= "private address refused"
  if j.kind == "test" or not again or j.tries >= M.TRIES or wait > M.MAX_WAIT_S then return finish(k, j, false, why) end
  pcall(j.req.close, j.req)
  j.req, j.again, j.at = nil, nil, now_ms() + wait * 1000
end

pump = function()
  if not state then return end
  local flying, next_at, sent = 0, nil, {}
  for k, j in pairs(state.jobs) do if j.req then sent[#sent + 1] = { k, j } end end
  for _, s in ipairs(sent) do
    if not pcall(settle, s[1], s[2]) then finish(s[1], s[2], false, "could not be sent") end
  end
  local ready, t = {}, now_ms()
  for k, j in pairs(state.jobs) do
    if j.req then flying = flying + 1
    elseif j.at <= t then ready[#ready + 1] = { k, j }
    elseif not next_at or j.at < next_at then next_at = j.at end
  end
  table.sort(ready, function(a, b) return a[2].at < b[2].at end)
  for _, r in ipairs(ready) do
    if flying >= M.MAX_SENDING then break end
    local ok, began, why = pcall(begin, r[2])
    if ok and began then flying = flying + 1
    else finish(r[1], r[2], false, not ok and "could not be sent" or why) end
  end
  if flying > 0 then wake(50) elseif next(state.jobs) then wake(next_at and next_at - t or 1) end
end

-- items() -> what the inbox holds, for the watcher: GET /approvals (Fleet
-- agents' own asks too) and the open questions. Only what a message needs.
function M.items()
  local out = {}
  for _, it in ipairs(require("approvals").list()) do
    out[#out + 1] = { id = it.id, what = "approval", deadline = tonumber(it.deadline) }
  end
  for _, q in ipairs(require("questions").list()) do
    out[#out + 1] = { id = q.id, what = "answer", deadline = tonumber(q.deadline) }
  end
  return out
end

-- The watcher starts with the first subscription.
local function watch()
  if state.watch then return end
  local any = false
  for _, r in ipairs(M.rows()) do any = any or mine(r) end
  if not any then return end
  state.watch = require("notifier").inbox { items = M.items, after = state.after, emit = function()
    if not state then return end
    for _, r in ipairs(M.rows()) do if mine(r) then enqueue(r.id, "ask") end end
  end }:observe(bog.events)
end

-- ---- routes ----------------------------------------------------------------------------------
local function body_of(req)
  local ok, t = pcall(json.decode, req.body and req.body ~= "" and req.body or "{}")
  return ok and type(t) == "table" and t or nil
end
local NOT_YOURS = "a browser subscribes with a person's token"

local function subscribe(req)
  local owner = owner_of(req)
  if not M.may(owner) then return refuse(403, "forbidden", NOT_YOURS) end
  local b = body_of(req)
  local keys = b and type(b.keys) == "table" and b.keys or {}
  local origin, why = M.endpoint(b and b.endpoint)
  if not origin then return refuse(400, "bad_request", why) end
  local key, secret = unb64url(keys.p256dh, 65), unb64url(keys.auth, 16)
  if not key or not secret then
    return refuse(400, "bad_request", "keys.p256dh and keys.auth must be the browser's, in base64url")
  end
  local sealed, serr = require("webpush_c").seal(key, secret, "")
  if not sealed then return refuse(400, "bad_request", serr) end
  local row, rwhy, code = change(function(list)
    local n, now = 0, os.time()
    for i = #list, 1, -1 do
      local r = list[i]
      if r.endpoint == b.endpoint then
        -- the same browser again: renewed, or now under another token
        if r.owner == owner and r.at == state.at then
          r.p256dh, r.auth, r.label, r.renewed = keys.p256dh, keys.auth, clean_label(b.label) or r.label, now
          return r
        end
        table.remove(list, i)
      elseif r.owner == owner then n = n + 1 end
    end
    if n >= M.MAX_PER_OWNER then return nil, "this token has " .. n .. " subscriptions already; remove one first", "limit" end
    if #list >= M.MAX_TOTAL then return nil, "this server has " .. #list .. " subscriptions already", "limit" end
    local r = { id = "push_" .. serve.token(6), owner = owner, at = state.at, endpoint = b.endpoint,
      p256dh = keys.p256dh, auth = keys.auth, label = clean_label(b.label), created = now, renewed = now }
    list[#list + 1] = r
    return r
  end)
  if not row then return refuse(code == "limit" and 409 or 503, code or "store", tostring(rwhy)) end
  watch()
  return respond(201, view(row))
end

local function send_test(req, id)
  local owner, r = owner_of(req), find(id)
  if not r or r.owner ~= owner then return refuse(404, "not_found", "no such subscription") end
  if not M.may(owner) then return refuse(403, "forbidden", NOT_YOURS) end
  local t = now_ms()
  for o, at in pairs(state.tested) do if at + M.TEST_GAP_S * 1000 <= t then state.tested[o] = nil end end
  if state.tested[owner] or state.jobs[id .. ":test"] then
    return refuse(429, "too_soon", "one test message every " .. M.TEST_GAP_S .. " seconds")
  end
  state.tested[owner] = t
  local reply = type(req.reply) == "userdata" and req.reply or nil
  enqueue(id, "test", function(ok, why)
    if not reply then return end
    if ok then reply:send(respond(200, { sent = true }))
    else reply:send(refuse(502, "push_failed", why or "the message was not sent")) end
  end)
  if reply then return "defer" end
  return respond(202, { accepted = true })
end

function M.install(C)
  local function running(fn)
    return function(...)
      if not state then return refuse(503, "not_serving", "Web Push needs a running serve") end
      return fn(...)
    end
  end
  -- POST: asking is what makes the key, so looking (GET) never does
  C.route("POST", "/push/key", running(function(req)
    if not M.may(owner_of(req)) then return refuse(403, "forbidden", NOT_YOURS) end
    local key, why = M.key()
    if not key then return refuse(503, "unavailable", tostring(why)) end
    return respond(200, { key = key })
  end), "the public key a browser subscribes with (applicationServerKey), made on first use")
  C.route("GET", "/push/subscriptions", running(function(req)
    local out, owner = {}, owner_of(req)
    for _, r in ipairs(M.rows()) do if r.owner == owner and mine(r) then out[#out + 1] = view(r) end end
    return respond(200, { subscriptions = #out > 0 and out or json.array })
  end), "the browsers this token subscribed: id, label, push service, how the last message went")
  C.route("POST", "/push/subscriptions", running(subscribe),
    "subscribe a browser: its PushSubscription {endpoint, keys: {p256dh, auth}} and label?; again to renew it")
  C.route("DELETE", "/push/subscriptions/([^/]+)", running(function(req, id)
    local owner = owner_of(req)
    local gone, why = change(function(list)
      for i, r in ipairs(list) do
        if r.id == id and r.owner == owner then table.remove(list, i); return true end
      end
      return false
    end)
    if gone == nil then return refuse(503, "store", tostring(why)) end
    if not gone then return refuse(404, "not_found", "no such subscription") end
    state.last[id] = nil
    return respond(200, { deleted = id })
  end), "unsubscribe a browser this token subscribed")
  C.route("POST", "/push/subscriptions/([^/]+)/test", running(send_test),
    "send that browser a test message; answers once the push service took or refused it")
end

-- ---- with the serve ----------------------------------------------------------------------------
-- start{at = this listener's address, after = seconds before an ask is announced}
function M.start(opts)
  M.stop()
  state = { at = opts.at, after = opts.after, jobs = {}, last = {}, told = {}, tested = {} }
  watch()
end

function M.stop()
  local s = state
  if not s then return end
  if s.watch then s.watch:close() end
  if s.timer then s.timer:stop(); s.timer:close() end
  state = nil
  for _, j in pairs(s.jobs) do
    if j.req then pcall(j.req.close, j.req) end
    if j.done then pcall(j.done, false, "the server is stopping") end
  end
end

function M._state() return state end      -- tests
return M
