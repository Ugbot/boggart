-- telegram.lua -- boggart as a Telegram bot (BTEAM-85). What it does there is
-- lua/chatsurface.lua; this is Telegram's side of it: the Bot API's webhook,
-- delivered to POST /hooks/telegram on a `boggart serve`, and the calls back.
--
-- Telegram has no threads outside a group with topics, so a conversation is a
-- chat, or a topic of one. In a private chat everything said is for the bot. In a
-- group it is when it names the bot (@name), is a command for it (/ask@name), or
-- replies to something the bot said. /new starts a session afresh.
--
-- setWebhook gives Telegram a secret that comes back in a header of every
-- delivery; without one configured every delivery is refused. The secret proves
-- who sent the delivery, not what is in it, so the serve is reached over https.
--   $BOGGART_HOME/serve/telegram/bot_token        or BOGGART_TELEGRAM_BOT_TOKEN
--   $BOGGART_HOME/serve/telegram/webhook_secret   or BOGGART_TELEGRAM_WEBHOOK_SECRET
-- A user is bound by their Telegram user id.
local json = require("json")
local chat = require("chatsurface")
local S

local function int(v) return math.tointeger(tonumber(v)) end

local function request(method, args)
  local token = S.setting("bot_token")
  if not token then return nil, "no Telegram bot token is configured" end
  return { url = S.API .. token .. "/" .. method, headers = { "Content-Type: application/json" },
           body = json.encode(args) }
end

local function answer(status, body)
  local okj, r = pcall(json.decode, body)
  if not okj or type(r) ~= "table" then return nil, "Telegram answered " .. tostring(status) end
  if r.ok == true then return r.result end
  return nil, tostring(r.description or status), type(r.parameters) == "table" and tonumber(r.parameters.retry_after) or nil
end

S = chat.new{ name = "telegram", title = "Telegram", where = "chat", buttons = true,
              request = request, answer = answer }
S.API = "https://api.telegram.org/bot"

-- verify(req) -> true | false, why
function S.verify(req)
  local secret = S.setting("webhook_secret")
  if not secret then return false, "no Telegram webhook secret is configured" end
  local got = req.headers and req.headers["x-telegram-bot-api-secret-token"]
  if type(got) ~= "string" or not require("hash_c").equal(got, secret) then return false, "bad secret token" end
  return true
end

-- connect(base) -> true | nil, why: have Telegram deliver to the serve at `base`.
-- Makes the webhook secret when there is none.
function S.connect(base)
  if type(base) ~= "string" or not base:match("^https://[^%s/]+") then
    return nil, "Telegram delivers to an https address only"
  end
  local secret = S.setting("webhook_secret")
  if not secret then
    local uv, dir = require("uv"), bog.userdir .. "/serve/telegram"
    secret = serve.token(24)
    sys.mkdir_p(dir)
    local fd, why = uv.fs_open(dir .. "/webhook_secret", "wx", 384)   -- 0600
    if not fd then return nil, why end
    uv.fs_write(fd, secret, -1); uv.fs_close(fd)
  end
  if #secret > 256 or secret:find("[^%w_%-]") then
    return nil, "the webhook secret may hold letters, digits, _ and - only, at most 256 of them"
  end
  local spec, why = request("setWebhook", { url = base:gsub("/+$", "") .. "/hooks/telegram",
    secret_token = secret, allowed_updates = { "message", "callback_query" } })
  if not spec then return nil, why end
  spec.method, spec.timeout = "POST", 20
  local ok, status, body = pcall(http.request, spec)
  if not ok or not status then return nil, "cannot reach Telegram" end
  return answer(status, body)
end

-- ---- the way out ------------------------------------------------------------------------

-- topic and reply (the message being answered, so a group sees which) may be nil
local function place(id, topic, reply)
  local key = string.format("%d", id) .. (topic and string.format(":%d", topic) or "")
  return { id = key, saved = key, chat_id = id, topic = topic, reply = reply }
end
function S.place(saved)
  local id, topic = saved:match("^(%-?%d+):?(%d*)$")
  return id and place(int(id), int(topic)) or nil
end

function S.send(at, text, buttons, done)
  local row
  if buttons then
    row = {}
    for _, b in ipairs(buttons) do row[#row + 1] = { text = b.label, callback_data = b.verb .. " " .. b.id } end
  end
  S.call("sendMessage", { chat_id = at.chat_id, message_thread_id = at.topic, text = text,
      link_preview_options = { is_disabled = true },
      reply_parameters = at.reply and { message_id = at.reply, allow_sending_without_reply = true } or nil,
      reply_markup = row and { inline_keyboard = { row } } or nil },
    function(r, why) done(type(r) == "table" and int(r.message_id) or nil, why) end)
end

function S.settle(at, id, text)
  S.call("editMessageText", { chat_id = at.chat_id, message_id = id, text = tostring(text),
    reply_markup = { inline_keyboard = json.array } })
end

-- A group takes 20 messages a minute from a bot, so a turn's tool lines are added
-- to its "on it" message, one edit under way at a time.
local function edit(j)
  j.editing, j.stale = true, false
  S.call("editMessageText", { chat_id = j.place.chat_id, message_id = j.started, text = chat.cut(j.lines, S.MAX_POST) },
    function()
      j.editing = false
      if j.stale then edit(j) end
    end)
end
function S.on_started(j) if j.stale then edit(j) end end
function S.said(j, line)
  j.lines = (j.lines or "on it") .. "\n" .. line
  if j.started and not j.editing then edit(j) else j.stale = true end
end

-- ---- deliveries ----------------------------------------------------------------------------

-- with_me(fn): fn{ id=, username= }, who the bot is. Asked once.
local function with_me(fn)
  if S.me then return fn(S.me) end
  S.call("getMe", {}, function(r)
    if type(r) == "table" and int(r.id) then S.me = { id = int(r.id), username = tostring(r.username or ""):lower() } end
    fn(S.me or { id = int(tostring(S.setting("bot_token")):match("^(%d+):")), username = "" })
  end)
end

local HELLO = "Say what you want done and it is started here. /new starts a conversation afresh."
local ANSWERS = { approve = true, reject = true, deny = true, accept = true, decline = true }

-- for_bot(m, me, at) -> what was said to the bot, the command it was said with; nil
-- when it was not said to the bot
local function for_bot(m, me, at)
  local text = m.text
  local private = m.chat.type == "private"
  local reply = type(m.reply_to_message) == "table" and type(m.reply_to_message.from) == "table"
    and me.id ~= nil and int(m.reply_to_message.from.id) == me.id
  local cmd, to, rest = text:match("^/([%w_]+)(@?[%w_]*)%s*(.-)%s*$")
  if cmd then
    cmd = cmd:lower()
    if to ~= "" and to:sub(2):lower() ~= me.username then return nil end
    -- a bare command in a group may be another bot's
    if to == "" and not (private or reply or (ANSWERS[cmd] or cmd == "new") and S.session_at(at.id)) then return nil end
    if cmd == "ask" then return rest, cmd end
    if ANSWERS[cmd] or cmd == "new" or cmd == "start" or cmd == "help" then return cmd .. " " .. rest, cmd end
    return "/" .. cmd .. " " .. rest
  end
  local named
  if me.username ~= "" then
    local low, from, parts = text:lower(), 1, {}
    local pat = "@" .. me.username .. "%f[^%w_]"
    while true do
      local a, b = low:find(pat, from)
      if not a then break end
      named = true
      parts[#parts + 1] = text:sub(from, a - 1); from = b + 1
    end
    text = table.concat(parts) .. text:sub(from)
  end
  if not (private or reply or named) then return nil end
  return text:match("^%s*(.-)%s*$")
end

function S.on_message(m, me)
  if type(m.from) ~= "table" or m.from.is_bot or type(m.chat) ~= "table" or type(m.text) ~= "string" then
    return "ignored"
  end
  local id, user = int(m.chat.id), int(m.from.id)
  if not id or not user then return "ignored" end
  local at = place(id, m.is_topic_message and int(m.message_thread_id) or nil,
    m.chat.type ~= "private" and int(m.message_id) or nil)
  local text, cmd = for_bot(m, me, at)
  if not text then return "ignored" end
  user = string.format("%d", user)
  if (cmd == "new" or cmd == "start" or cmd == "help") and S.known(user) then
    if cmd == "new" then S.forget(at) end
    S.post(at, cmd == "new" and "What you say next starts a new session." or HELLO)
    return cmd
  end
  return S.hear(at, user, me.id and string.format("%d", me.id), text)
end

-- on_press(q) -> what was done: a button. The presser alone is told how it went;
-- the chat sees the message the button was on.
function S.on_press(q)
  local m = type(q.message) == "table" and q.message or {}
  local id, user = type(m.chat) == "table" and int(m.chat.id), type(q.from) == "table" and int(q.from.id)
  local verb, what = tostring(q.data or ""):match("^(%a+) (%S+)$")
  if not id or not user or not (verb == "approve" or verb == "reject" or verb == "accept") then return "ignored" end
  local did, say = S.press(place(id, m.is_topic_message and int(m.message_thread_id) or nil),
    string.format("%d", user), verb, what, int(m.message_id))
  S.call("answerCallbackQuery", { callback_query_id = q.id, text = chat.cut(tostring(say), 190) })
  return did
end

-- handle(req) -> status, body, headers, once the delivery is verified
function S.handle(req)
  local okj, body = pcall(json.decode, req.body or "")
  if not okj or type(body) ~= "table" then return S.reply(400, { error = "body must be a JSON object" }) end
  if S.remember(body.update_id) then return S.reply(200, { ok = true, duplicate = true }) end
  return S.act(function()
    if type(body.callback_query) == "table" then return S.on_press(body.callback_query) end
    if type(body.message) ~= "table" then return "ignored" end
    local did = "taken"
    with_me(function(me) did = S.on_message(body.message, me) end)
    return did
  end)
end

return S
