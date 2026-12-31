-- dingtalk.lua -- boggart as a DingTalk robot (BTEAM-85). What it does there is
-- lua/chatsurface.lua; this is DingTalk's side of it: the messages a robot is
-- sent, delivered to POST /hooks/dingtalk on a `boggart serve`, and the answers.
--
-- A conversation is a DingTalk one: a person's chat with the robot, or a group.
-- In a group the robot is only sent what mentions it. Answers go to the
-- sessionWebhook that comes with each message and works for a while after it
-- (sessionWebhookExpiredTime); once it has run out, the robot can say nothing in
-- that conversation until somebody speaks to it again. It is held in memory only:
-- whoever has it can post there. DingTalk's cards cannot send a press back this
-- way, so asks and handoffs are answered by typing.
--
-- A delivery is signed: `sign` is the base64 HMAC-SHA256 of "<timestamp>\n<app
-- secret>" under the app secret, `timestamp` in milliseconds. That proves who sent
-- it, not what is in it, so the serve is reached over https; the address answers go
-- to is held to DingTalk's own.
--   $BOGGART_HOME/serve/dingtalk/app_secret   or BOGGART_DINGTALK_APP_SECRET
-- A user is bound as "<corp id>:<staff id>", or by the sender id where DingTalk
-- gives no staff id (a person from outside the organisation).
local json = require("json")
local chat = require("chatsurface")
local S

S = chat.new{ name = "dingtalk", title = "DingTalk", where = "conversation", buttons = false,
  request = function(_, args)
    return { url = args.webhook, headers = { "Content-Type: application/json" }, body = json.encode(args.message) }
  end,
  answer = function(status, body)
    local okj, r = pcall(json.decode, body)
    if not okj or type(r) ~= "table" then return nil, "DingTalk answered " .. tostring(status) end
    if r.errcode == 0 then return true end
    -- 130101: more than 20 messages in a minute
    return nil, tostring(r.errmsg or r.errcode or status), r.errcode == 130101 and 60 or nil
  end,
}
-- Every line would be a message of its own, against 20 a minute.
S.TOOL_POSTS = 0
S.API = "https://oapi.dingtalk.com/"

-- verify(req) -> true | false, why
function S.verify(req)
  local secret = S.setting("app_secret")
  if not secret then return false, "no DingTalk app secret is configured" end
  local ts, sign = req.headers and req.headers.timestamp, req.headers and req.headers.sign
  if type(ts) ~= "string" or not ts:match("^%d+$") or type(sign) ~= "string" then return false, "unsigned" end
  if math.abs(S.now() - tonumber(ts) / 1000) > S.MAX_SKEW_S then return false, "stale timestamp" end
  local h = require("hash_c")
  local mac = h.hmac_sha256(secret, ts .. "\n" .. secret):gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)
  if not h.equal(sign, require("b64").encode(mac)) then return false, "bad signature" end
  return true
end

-- ---- the way out ------------------------------------------------------------------------

local webhooks = {}           -- conversation id -> { url, ends }

function S.place(saved) return { id = saved, saved = saved } end

function S.send(at, text, _, done)
  local w = webhooks[at.id]
  if w and w.ends <= S.now() then webhooks[at.id] = nil; w = nil end
  if not w then return done(nil, "DingTalk has given no address to answer at") end
  S.call("send", { webhook = w.url, message = { msgtype = "text", text = { content = text },
      at = at.staff and { atUserIds = { at.staff } } or nil } },
    function(r, why) done(r, why) end)
end

function S.settle() end       -- a robot's message cannot be changed

-- ---- deliveries ----------------------------------------------------------------------------

local function str(v) return type(v) == "string" and v ~= "" and v or nil end

function S.on_message(m)
  local id, corp = str(m.conversationId), str(m.senderCorpId) or str(m.chatbotCorpId) or ""
  local sender = str(m.senderStaffId) or str(m.senderId)
  if not id or not sender then return "ignored" end
  local url = str(m.sessionWebhook)
  if url and url:sub(1, #S.API) == S.API then
    webhooks[id] = { url = url, ends = (tonumber(m.sessionWebhookExpiredTime) or 0) / 1000 }
  end
  local text = m.msgtype == "text" and type(m.text) == "table" and str(m.text.content)
  if not text then return "ignored" end
  text = text:match("^%s*(.-)%s*$")
  local at = { id = id, saved = id, title = str(m.conversationTitle),
               staff = m.conversationType == "2" and str(m.senderStaffId) or nil }
  local who = corp .. ":" .. sender
  if text == "/new" and S.known(who) then
    S.forget(at)
    S.post(at, "What you say next starts a new session.")
    return "new"
  end
  local bot = str(m.chatbotUserId)
  return S.hear(at, who, bot and (str(m.chatbotCorpId) or "") .. ":" .. bot, text)
end

-- handle(req) -> status, body, headers, once the delivery is verified
function S.handle(req)
  local okj, body = pcall(json.decode, req.body or "")
  if not okj or type(body) ~= "table" then return S.reply(400, { error = "body must be a JSON object" }) end
  if S.remember(str(body.msgId)) then return S.reply(200, { ok = true, duplicate = true }) end
  return S.act(S.on_message, body)
end

return S
