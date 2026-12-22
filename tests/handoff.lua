-- handoff.lua -- handing work from one principal to another (BTEAM-20).
--   1. create: a handoff from ana to bo is in bo's inbox and not ana's; one to
--      anyone is in everyone's inbox but its sender's;
--   2. answer: only the addressee accepts or declines, a decline needs a
--      reason, the sender cannot take their own, and of two answers one lands;
--   3. TTL: an unanswered handoff expires, leaves the inbox and cannot be
--      taken; a deadline that passed while the store was closed is applied
--      when it reopens;
--   4. surfaces: the prompt frame lists the inbox (nothing when it is empty),
--      the handoff tool and /handoff work, a thread's open handoffs are a
--      sidebar badge;
--   5. over HTTP: POST /handoffs, the caller's inbox in GET /sessions and
--      GET /handoffs?inbox=1 by the principal bound to its token, and accept
--      and decline with 403/409 for the wrong caller or a second answer.
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")
local proc = require("proc")
bog.userdir = os.tmpname() .. "_boggart_handoff"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local H = require("handoff")
local P = require("principals")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function reopen() bog.db:close(); bog.db = nil; bog.store.open() end
local function ids(rows) local out = {}; for _, r in ipairs(rows) do out[r.id] = true end; return out end
local function as(who) bog.store.kv_set(P.SETTING, who) end

-- ---- 1. create and the inbox ----------------------------------------------------------
as("human:ana")
local h, why = H.create{ to = "bo", title = "finish the parser", body = "lexer done; grammar left",
  thread_id = "t_parser", refs = { branch = "parser" } }
ck(h, "ana hands off to bo: " .. tostring(why))
h = h or {}
ck(tostring(h.id):match("^ho_%x+$"), "it has an id: " .. tostring(h.id))
eq(h.from_principal, "human:ana", "from whoever is acting")
eq(h.to_principal, "human:bo", "to a bare name, as a human")
eq(h.state, "open", "open")
eq(h.refs and h.refs.branch, "parser", "with its refs")
ck(h.expires_at - h.created == H.DEFAULT_TTL_S, "the default TTL")
local any = assert(H.create{ title = "triage the flaky test" })
eq(any.to_principal, nil, "a handoff to anyone")
ck(not ids(H.inbox())[h.id], "the sender's inbox does not hold what they handed off")
ck(not ids(H.inbox())[any.id], "nor their own handoff to anyone")
ck(ids(H.inbox("human:bo"))[h.id] and ids(H.inbox("human:bo"))[any.id], "bo's inbox holds both")
eq(H.inbox("human:bo")[1].id, h.id, "the one addressed to bo first")
ck(not ids(H.inbox("human:cy"))[h.id] and ids(H.inbox("human:cy"))[any.id], "cy sees only the one to anyone")
local bad
bad, why = H.create{ to = "bo", title = "  " }
ck(not bad and tostring(why):find("title"), "a title is required")
bad, why = H.create{ to = "ana", title = "x" }
ck(not bad and tostring(why):find("yourself"), "not to yourself")
bad, why = H.create{ to = "bo", title = "x", ttl_s = -1 }
ck(not bad and tostring(why):find("ttl"), "a bad TTL is refused")

-- ---- 2. answering ------------------------------------------------------------------------
local r, code
r, why, code = H.accept(h.id, "human:cy")
ck(not r and code == "forbidden", "cy cannot take bo's handoff: " .. tostring(why))
r, why, code = H.accept(any.id)
ck(not r and code == "forbidden", "ana cannot take her own: " .. tostring(why))
r, why = H.decline(h.id, "human:bo")
ck(not r and tostring(why):find("reason"), "a decline needs a reason")
r = H.accept(h.id, "human:bo", "on it")
eq(r and r.state, "accepted", "bo accepts")
eq(r and r.decided_by, "human:bo", "and is recorded as the one who did")
eq(r and r.reason, "on it", "with the note")
r, why, code = H.accept(h.id, "human:bo")
ck(not r and code == "stale", "a second answer is stale: " .. tostring(why))
ck(not ids(H.inbox("human:bo"))[h.id], "an accepted handoff leaves the inbox")
r = H.decline(any.id, "human:cy", "not my area")
eq(r and r.state, "declined", "cy declines the one to anyone")
eq(#H.list({ state = "all" }), 2, "both stay listed under state=all")
r, why, code = H.accept("ho_nope", "human:bo")
ck(not r and code == "not_found", "an unknown id: " .. tostring(why))

-- ---- 3. TTL ---------------------------------------------------------------------------------
local soon = assert(H.create{ to = "bo", title = "review before lunch", ttl_s = 60 })
H.now = function() return os.time() + 120 end
ck(not ids(H.inbox("human:bo"))[soon.id], "an expired handoff leaves the inbox")
eq(H.get(soon.id).state, "expired", "and is expired")
r, why, code = H.accept(soon.id, "human:bo")
ck(not r and code == "stale", "and cannot be taken")
H.now = os.time
local later = assert(H.create{ to = "bo", title = "overnight", ttl_s = 60 })
bog.db:run("UPDATE handoffs SET expires_at=? WHERE id=?", { os.time() - 1, later.id })
reopen()
eq(H.get(later.id).state, "expired", "a deadline passed while closed is applied on reopen")

-- ---- 4. surfaces ------------------------------------------------------------------------------
as("human:bo")
eq(H.frame(), nil, "an empty inbox adds nothing to the prompt")
local t1 = assert(H.create{ from = "human:ana", to = "bo", title = "ship the docs", thread_id = "t_docs" })
local frame = H.frame() or ""
ck(frame:find("# Handoffs waiting for you", 1, true) and frame:find(t1.id, 1, true),
  "the frame lists bo's inbox:\n" .. frame)
local pf = bog.prompt.project_frame() or ""
ck(pf:find(t1.id, 1, true), "and reaches the turn's prompt frame")
eq(H.open_for_thread("t_docs"), 1, "one open handoff points at the thread")
local View = require("bmux.threadview")
local rows = View.rows({ { id = "t_docs", title = "docs", state = "idle", handoffs = 1 } })
local badged = false
for _, b in ipairs(rows[1].badges) do if b == "h1" then badged = true end end
ck(badged, "the sidebar badges it")

local tool = bog.tools.registry.handoff
ck(tool, "the handoff tool is registered")
ck(tool.run({ action = "inbox" }):find(t1.id, 1, true), "the tool lists the inbox")
ck(tool.run({ action = "decline", id = t1.id }):find("reason"), "the tool asks for a reason")
local out = json.decode(tool.run({ action = "accept", id = t1.id }))
eq(out.state, "accepted", "the tool accepts")
out = json.decode(tool.run({ action = "create", to = "agent:writer", title = "draft release notes" }))
eq(out.to_principal, "agent:writer", "the tool hands off to an agent")
ck(H.command("to human:ana check the numbers"):find("^handed off ho_"), "/handoff to")
as("human:ana")
local mine = H.inbox()[1]
eq(mine and mine.title, "check the numbers", "it is in ana's inbox")
ck(H.command("accept " .. mine.id):find("^accepted"), "/handoff accept")
ck(H.command("decline ho_x"):find("usage"), "/handoff decline without a reason is a usage error")

-- ---- 5. over HTTP -------------------------------------------------------------------------------
local S = require("control")
local server = assert(S.start{ host = "127.0.0.1", port = 0 })
local base = "http://127.0.0.1:" .. server:port()
local owner = "-H 'Authorization: Bearer " .. S.client_token() .. "'"
local secret, rec = require("servetokens").mint("write", "bo's laptop")
P.bind("token", rec.id, "human:bo")
local bo = "-H 'Authorization: Bearer " .. secret .. "'"
local function http(auth, method, path, body)
  local data = body and (" -H 'content-type: application/json' --data-binary '" .. json.encode(body) .. "'") or ""
  local res = proc.run("curl -sS --max-time 5 " .. auth .. " -X " .. method .. data
    .. " -w '\\n%{http_code}' '" .. base .. path .. "'", 10)
  local text, c = (res.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(c), okj and dec or text
end
local c, b = http(owner, "POST", "/handoffs", { to = "human:bo", title = "rotate the keys", thread_id = "t_keys" })
eq(c, 201, "POST /handoffs")
local hid = type(b) == "table" and b.id or "?"
eq(type(b) == "table" and b.from_principal, "human:ana", "from the serve's owner")
c, b = http(bo, "GET", "/sessions")
eq(c, 200, "GET /sessions")
ck(type(b) == "table" and ids(b.handoffs or {})[hid], "bo's token sees the handoff in its /sessions")
c, b = http(owner, "GET", "/handoffs?inbox=1")
ck(c == 200 and type(b) == "table" and not ids(b.handoffs or {})[hid], "the owner's inbox does not hold it")
c, b = http(bo, "GET", "/handoffs?thread=t_keys")
ck(c == 200 and type(b) == "table" and ids(b.handoffs or {})[hid], "listed by thread")
c = http("", "POST", "/handoffs/" .. hid .. "/accept", {})
eq(c, 401, "an unauthenticated accept is refused")
c = http(owner, "POST", "/handoffs/" .. hid .. "/accept", {})
eq(c, 403, "the owner cannot accept bo's handoff")
c = http(bo, "POST", "/handoffs/" .. hid .. "/decline", {})
eq(c, 400, "a decline without a reason")
c, b = http(bo, "POST", "/handoffs/" .. hid .. "/decline", { reason = "wrong team" })
eq(c, 200, "bo declines")
eq(type(b) == "table" and b.decided_by, "human:bo", "as bo")
c = http(bo, "POST", "/handoffs/" .. hid .. "/accept", {})
eq(c, 409, "then it is answered")
c = http(bo, "POST", "/handoffs/ho_missing/accept", {})
eq(c, 404, "an unknown handoff")
S.stop()

if fails > 0 then io.write("FAIL handoff: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("handoff: " .. count .. " checks passed")
