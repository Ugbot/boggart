-- dingtalk.lua -- boggart as a DingTalk robot (BTEAM-85, lua/dingtalk.lua over
-- lua/chatsurface.lua). Deliveries are signed here as DingTalk signs them and
-- POSTed to a real serve's /hooks/dingtalk; what would be posted is recorded.
--   1. an unsigned, wrongly signed or old delivery is refused;
--   2. a message starts a turn in the conversation's session, as the person bound
--      to the corp and staff id; an unbound one starts nothing;
--   3. the answer goes to the address that came with the message, never to one
--      that is not DingTalk's, and not after it ran out;
--   4. asks are answered by typing, by who started the turn.
if package.config:sub(1, 1) == "\\" then return 0 end
local json, proc = require("json"), require("proc")
bog.userdir = os.tmpname() .. "_boggart_dingtalk"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:owner")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local D, P, perm = require("dingtalk"), require("principals"), require("perm")
local posts = {}
D.transport = function(_, args) posts[#posts + 1] = args; return true end
local function last() return posts[#posts] or { message = { text = {} } } end
local queued = {}
bog.events.on("serve:prompt", function(_, ev) queued[#queued + 1] = ev end, { desc = "test: capture" })
local C = require("control")
local server = assert(C.start{ host = "127.0.0.1", port = 0 })

-- The signature is openssl's, so the check is not of this code against itself.
local SECRET = "ding-app-secret"
local function sign(ts, secret)
  local res = proc.run("printf '%s\\n%s' " .. shq(ts) .. " " .. shq(secret) .. " | openssl dgst -sha256 -hmac " .. shq(secret)
    .. " -binary | openssl base64", 10)
  return (res.out or ""):gsub("%s", "")
end
local n = 0
local function deliver(body, o)
  o = o or {}
  n = n + 1
  body.msgId = body.msgId or "msg" .. n
  local ts = tostring(o.ts or os.time() * 1000)
  local path = bog.userdir .. "/body"
  local f = io.open(path, "w"); f:write(json.encode(body)); f:close()
  local res = proc.run("curl -sS --max-time 5 -X POST -H 'content-type: application/json' -H " .. shq("timestamp: " .. ts)
    .. (o.unsigned and "" or " -H " .. shq("sign: " .. sign(ts, o.secret or SECRET))) .. " --data-binary @" .. shq(path)
    .. " -w '\\n%{http_code}' " .. shq("http://127.0.0.1:" .. server:port() .. "/hooks/dingtalk"), 10)
  local text, c = (res.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(c), okj and dec or text
end
local HOOK = "https://oapi.dingtalk.com/robot/sendBySession?session=abc"
local function message(staff, text, more)
  local m = { msgtype = "text", text = { content = " " .. text .. " " }, conversationId = "cid1==", conversationType = "2",
    conversationTitle = "builds", senderId = "$:LWCP_v1:$" .. staff, senderStaffId = staff, senderCorpId = "corp",
    chatbotCorpId = "corp", chatbotUserId = "$:LWCP_v1:$bot", isInAtList = true, sessionWebhook = HOOK,
    sessionWebhookExpiredTime = (os.time() + 5400) * 1000 }
  for k, v in pairs(more or {}) do m[k] = v end
  return m
end

-- ---- 1. the signature ----------------------------------------------------------------------
eq((deliver(message("ana", "hi"))), 401, "with no app secret configured every delivery is refused")
D.secrets = { app_secret = SECRET }
eq((deliver(message("ana", "hi"), { unsigned = true })), 401, "an unsigned one is refused")
eq((deliver(message("ana", "hi"), { secret = "another" })), 401, "and one signed with another secret")
eq((deliver(message("ana", "hi"), { ts = (os.time() - 3600) * 1000 })), 401, "and an hour-old one")
eq(#queued + #posts, 0, "nothing ran")

-- ---- 2. a message ----------------------------------------------------------------------------
local c, b = deliver(message("ana", "hi"))
eq(c, 200, "a signed delivery needs no bearer"); eq(b.did, "refused: unbound user", "an unbound person starts nothing")
ck(last().message.text.content:find('principals.bind("dingtalk", "corp:ana"', 1, true), "and is told how to be bound")
P.bind("dingtalk", "corp:ana", "human:ana"); P.bind("dingtalk", "corp:bo", "human:bo")
deliver(message("ana", "read the log"))
eq(#queued, 1, "a bound one starts a turn")
eq(queued[1].text, "[from human:ana in DingTalk] read the log", "with who asked"); eq(queued[1].source, "dingtalk", "from here")
eq(P.of_session(queued[1].sid), "agent:boggart", "in a session of the bot's")
deliver(message("bo", "and the other", { msgId = "same" })); deliver(message("bo", "and the other", { msgId = "same" }))
eq(#queued, 2, "a redelivered message is acted on once"); eq(queued[2].sid, queued[1].sid, "in the conversation's session")
deliver(message("ana", "", { msgtype = "picture" }))
eq(#queued, 2, "a picture is no prompt")
deliver(message("ana", "/new")); deliver(message("ana", "afresh"))
eq(#queued, 3, "/new is none either"); ck(queued[3].sid ~= queued[1].sid, "and starts a new session")

-- ---- 3. the answer -----------------------------------------------------------------------------
local before = #posts
bog.events.emit("serve:running", { id = queued[1].id })
bog.events.emit("tool:before", { session = queued[1].sid, name = "bash", input = { command = "ls" } })
eq(#posts, before + 1, "the start is posted, and no line per tool call")
bog.events.emit("serve:done", { id = queued[1].id, ok = true, text = "All quiet." })
eq(last().message.text.content, "All quiet.", "the answer is posted")
eq(last().webhook, HOOK, "at the address that came with the message"); eq(last().message.at.atUserIds[1], "ana", "to who asked")
before = #posts
deliver(message("ana", "x", { conversationId = "cid2", sessionWebhook = "http://127.0.0.1:1/robot" }))
bog.events.emit("serve:done", { id = queued[4].id, ok = true, text = "secret" })
deliver(message("ana", "x", { conversationId = "cid3", sessionWebhook = "https://oapi.dingtalk.com.evil.example/robot" }))
bog.events.emit("serve:done", { id = queued[5].id, ok = true, text = "secret" })
eq(#posts, before, "an address that is not DingTalk's is not posted to")
local now = D.now
D.now = function() return os.time() + 5401 end
bog.events.emit("serve:done", { id = queued[2].id, ok = true, text = "late" })
eq(#posts, before, "nor one that has run out")
D.now = now

-- ---- 4. an ask -----------------------------------------------------------------------------------
deliver(message("ana", "clean up"))
local job = queued[6]
bog.events.emit("serve:running", { id = job.id })
local rec = { name = "bash", summary = "delete the build folder", input = { command = "make clean" }, session = job.sid }
local rid = perm.track(rec)
ck(last().message.text.content:find("reply `approve " .. rid, 1, true) and not last().message.text.content:find("button", 1, true),
  "a parked call is asked for, to be answered by typing: " .. tostring(last().message.text.content))
deliver(message("bo", "approve"))
eq(rec.decision, nil, "bo cannot answer ana's"); ck(last().message.text.content:find("only human:ana", 1, true), "and is told so")
deliver(message("ana", "reject " .. rid .. " keep it"))
eq(rec.decision, "reject", "ana can"); eq(#queued, 6, "and an answer is no prompt")
perm.settle(rec)

C.stop()
sys.rmtree(bog.userdir)
io.write(string.format("dingtalk: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
