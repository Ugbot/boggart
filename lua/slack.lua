-- slack.lua -- boggart in a Slack workspace (BTEAM-33). What it does there is
-- lua/chatsurface.lua; this is Slack's side of it.
--
-- A Slack app sends its Events API deliveries to POST /hooks/slack on a
-- `boggart serve`. A mention (app_mention) starts work in that Slack thread,
-- which gets a session of its own; replies in a thread the bot was summoned into
-- keep the conversation going without another mention. An ask carries Approve and
-- Reject buttons, and a click comes back to the same hook as an interactivity
-- delivery (block_actions).
--
-- Deliveries are verified with Slack's signing secret (v0 HMAC-SHA256 over
-- "v0:<timestamp>:<body>", a timestamp at most five minutes old) before any of
-- this runs; a hook without a secret configured refuses every delivery.
--   $BOGGART_HOME/serve/slack/signing_secret   or BOGGART_SLACK_SIGNING_SECRET
--   $BOGGART_HOME/serve/slack/bot_token        or BOGGART_SLACK_BOT_TOKEN
-- A user is bound as "<team id>:<user id>".
local json = require("json")
local chat = require("chatsurface")
local S

S = chat.new{ name = "slack", title = "Slack", where = "thread", buttons = true,
  request = function(method, args)
    local token = S.setting("bot_token")
    if not token then return nil, "no Slack bot token is configured" end
    return { url = S.API .. method, body = json.encode(args),
      headers = { "Authorization: Bearer " .. token, "Content-Type: application/json; charset=utf-8" } }
  end,
  answer = function(status, body)
    local okj, r = pcall(json.decode, body)
    if not okj or type(r) ~= "table" then return nil, "Slack answered " .. tostring(status) end
    if r.ok ~= true then return nil, tostring(r.error or status) end
    return r
  end,
}
S.API = "https://slack.com/api/"

-- verify(req) -> true | false, why
function S.verify(req)
  local secret = S.setting("signing_secret")
  if not secret then return false, "no Slack signing secret is configured" end
  local ts = tonumber(req.headers and req.headers["x-slack-request-timestamp"])
  local sig = req.headers and req.headers["x-slack-signature"]
  if not ts or type(sig) ~= "string" then return false, "unsigned" end
  -- a replayed delivery carries an old timestamp; the signature covers it
  if math.abs(S.now() - ts) > S.MAX_SKEW_S then return false, "stale timestamp" end
  local hex = sig:match("^v0=(%x+)$")
  if not hex or #hex ~= 64 then return false, "bad signature" end
  local h = require("hash_c")
  local want = h.hmac_sha256(secret, "v0:" .. tostring(math.tointeger(ts) or ts) .. ":" .. (req.body or ""))
  if not h.equal(hex:lower(), want) then return false, "bad signature" end
  return true
end

-- ---- the way out ------------------------------------------------------------------------

local function place(team, channel, ts)
  return { id = team .. ":" .. channel .. ":" .. ts, saved = channel .. ":" .. ts, title = channel .. " " .. ts,
           channel = channel, thread_ts = ts }
end
function S.place(saved)
  local channel, ts = saved:match("^([^:]+):(.+)$")
  return channel and place("", channel, ts) or nil
end

-- A section's text is capped by Slack at 3000 characters.
local function section(text) return { type = "section", text = { type = "mrkdwn", text = chat.cut(text, 2900) } } end

-- Slack shows the blocks when there are any; text is the notification and the
-- fallback for clients that cannot draw them.
function S.send(at, text, buttons, done)
  local blocks
  if buttons then
    local els = {}
    for _, b in ipairs(buttons) do
      els[#els + 1] = { type = "button", text = { type = "plain_text", text = b.label }, style = b.style,
                        action_id = "boggart_" .. b.verb, value = b.id }
    end
    blocks = { section(text), { type = "actions", elements = els } }
  end
  S.call("chat.postMessage", { channel = at.channel, thread_ts = at.thread_ts, text = text, blocks = blocks },
    function(r, why) done(type(r) == "table" and r.ts or nil, why) end)
end

function S.settle(at, ts, text)
  S.call("chat.update", { channel = at.channel, ts = ts, text = text, blocks = { section(tostring(text)) } })
end

-- ---- deliveries ----------------------------------------------------------------------------

function S.session_of(team, channel, ts) return S.session_at(place(team, channel, ts).id) end
function S.bot_principal(team, user) return S.bot(user and team .. ":" .. user) end

local function strip_mentions(text)
  return (tostring(text or ""):gsub("<@[%w]+>", ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- on_event(team, event, bot_user) -> what was done
function S.on_event(team, ev, bot_user)
  if type(ev) ~= "table" then return "ignored" end
  -- the bot's own posts come back as events: never answer yourself
  if ev.bot_id or (bot_user and ev.user == bot_user) or ev.subtype then return "ignored" end
  local channel, user, root = ev.channel, ev.user, ev.thread_ts or ev.ts
  if type(channel) ~= "string" or type(user) ~= "string" or type(root) ~= "string" then return "ignored" end
  local at = place(team, channel, root)
  if ev.type ~= "app_mention" and not (ev.type == "message" and ev.thread_ts and S.session_at(at.id)) then
    return "ignored"    -- chatter the bot was not asked into
  end
  return S.hear(at, team .. ":" .. user, bot_user and team .. ":" .. bot_user, strip_mentions(ev.text))
end

local function form_decode(s)
  return (s:gsub("%+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- The interactivity payload is a form body, payload=<url-encoded JSON>.
local function form_payload(raw)
  for pair in raw:gmatch("[^&]+") do
    local k, v = pair:match("^([^=]*)=(.*)$")
    if k == "payload" then
      local okj, t = pcall(json.decode, form_decode(v))
      return okj and type(t) == "table" and t or nil
    end
  end
end

local ACTIONS = { boggart_approve = "approve", boggart_reject = "reject", boggart_accept = "accept" }

-- on_action(payload) -> what was done: a button click
function S.on_action(p)
  if type(p) ~= "table" or p.type ~= "block_actions" or type(p.actions) ~= "table" then return "ignored" end
  local act = p.actions[1]
  local verb = type(act) == "table" and ACTIONS[act.action_id]
  if not verb or type(act.value) ~= "string" then return "ignored" end
  local team = type(p.team) == "table" and type(p.team.id) == "string" and p.team.id or "T"
  local user = type(p.user) == "table" and p.user.id
  local box = type(p.container) == "table" and p.container or {}
  local channel = (type(p.channel) == "table" and p.channel.id) or box.channel_id
  local msg = type(p.message) == "table" and p.message or {}
  local root = box.thread_ts or msg.thread_ts or msg.ts
  if type(user) ~= "string" or type(channel) ~= "string" or type(root) ~= "string" then return "ignored" end
  local at = place(team, channel, root)
  local did, say = S.press(at, team .. ":" .. user, verb, act.value, msg.ts)
  S.post(at, say)
  return did
end

-- handle(req) -> status, body, headers: the whole of POST /hooks/slack once
-- the delivery is verified. The app's Events API and its interactivity
-- request URL can both point here: a form body is a button click.
function S.handle(req)
  local raw = req.body or ""
  local action = raw:match("^payload=") and form_payload(raw)
  if action then return S.act(S.on_action, action) end
  local okj, body = pcall(json.decode, raw)
  if not okj or type(body) ~= "table" then return S.reply(400, { error = "body must be a JSON object" }) end
  if body.type == "url_verification" then return S.reply(200, { challenge = body.challenge }) end
  if body.type ~= "event_callback" then return S.reply(200, { ok = true, ignored = body.type }) end
  -- Slack redelivers anything not answered within three seconds
  if S.remember(body.event_id) then return S.reply(200, { ok = true, duplicate = true }) end
  local bot_user
  if type(body.authorizations) == "table" and type(body.authorizations[1]) == "table" then
    bot_user = body.authorizations[1].user_id
  end
  return S.act(S.on_event, type(body.team_id) == "string" and body.team_id or "T", body.event, bot_user)
end

return S
