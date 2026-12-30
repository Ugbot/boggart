-- slack.lua -- boggart in a Slack workspace (BTEAM-33).
--
-- A Slack app sends its Events API deliveries to POST /hooks/slack on a
-- `boggart serve`. This module is that hook's handler and the way back out:
--
--   * identity. The bot is a principal like any other: the one bound to
--     its Slack user on the `slack` surface (principals.bind("slack",
--     "<team>:<bot user>", "agent:<name>")). An unbound bot is bound to
--     agent:boggart on first contact, so the bindings table always answers
--     "who is the bot here". People are the same table: a Slack user acts
--     as the principal bound to "<team>:<user>"; an unbound user is told
--     how to get bound and nothing runs. Anyone in a workspace can type at
--     a bot, so an unknown sender is refused rather than run as the owner.
--   * summoning. A mention (app_mention) starts work in that Slack thread:
--     the thread gets its own session, owned by the bot's principal, and
--     the text is queued as a prompt there through the serve's one door
--     (control.enqueue_prompt). Replies in a thread the bot was summoned
--     into keep the conversation going without another mention.
--   * progress. The thread hears when the turn starts, a line per tool call
--     (at most TOOL_POSTS a turn), and the answer (or the failure) when it
--     ends; a handoff that points at the thread's session is posted there too.
--   * approvals. A Slack turn parks its gated calls (the serve's park path,
--     as a /threads turn does) and asks in the thread. "approve [id]" and
--     "reject [id] [reason]" answer it, and only from the person whose
--     message started the turn: the ask is theirs, as a terminal's is the
--     person at it. An unanswered ask expires on the serve's park deadline.
--     The ask also carries Approve / Reject buttons; a click comes back to
--     the same hook as an interactivity delivery (block_actions) and is
--     answered under the same rule. Once answered, anywhere, the buttons
--     are taken off the message so a late click has nothing to press.
--   * handoff accept. In a thread, "accept [id] [note]" and "decline [id]
--     <reason>" answer a handoff (lua/handoff.lua) as the sender's
--     principal, so only the addressee can take it, as everywhere else.
--
-- Deliveries are verified with Slack's signing secret (v0 HMAC-SHA256 over
-- "v0:<timestamp>:<body>", a timestamp at most five minutes old) before any
-- of this runs; a hook without a secret configured refuses every delivery.
-- The secret and the bot token are read from files (or the environment),
-- never taken from a request:
--   $BOGGART_HOME/serve/slack/signing_secret   or BOGGART_SLACK_SIGNING_SECRET
--   $BOGGART_HOME/serve/slack/bot_token        or BOGGART_SLACK_BOT_TOKEN
local json = require("json")
local M = {}

M.SURFACE = "slack"
M.HOOK = "slack"
M.DEFAULT_BOT = "agent:boggart"
M.MAX_SKEW_S = 300
M.MAX_POST = 3500           -- characters of an answer posted back
M.API = "https://slack.com/api/"
M.now = os.time
M.seen_max = 512            -- event ids remembered, against Slack's retries
M.TOOL_POSTS = 15           -- tool lines posted per turn; past it, one "more" line
M.TOOL_BRIEF = 120          -- characters of a tool's argument shown

-- transport(method, args) -> response table | nil, why. Replaceable: tests
-- (and an embedder with its own client) swap it; the default posts to the
-- Web API with the bot token.
M.transport = nil

local function P() return require("principals") end

local function read_secret(path)
  local f = path and io.open(path, "r")
  if not f then return nil end
  local t = f:read("a"); f:close()
  t = t and t:match("^%s*(.-)%s*$")
  return t ~= "" and t or nil
end

local function setting(file, env)
  if M.secrets and M.secrets[file] then return M.secrets[file] end
  local s = bog and bog.userdir and read_secret(bog.userdir .. "/serve/slack/" .. file)
  if s then return s end
  s = os.getenv(env)
  return s ~= nil and s ~= "" and s or nil
end
function M.signing_secret() return setting("signing_secret", "BOGGART_SLACK_SIGNING_SECRET") end
function M.bot_token() return setting("bot_token", "BOGGART_SLACK_BOT_TOKEN") end

-- ---- verification -------------------------------------------------------------------

local function header(req, k) return req.headers and req.headers[k] end

-- verify(req) -> true | false, why
function M.verify(req)
  local secret = M.signing_secret()
  if not secret then return false, "no Slack signing secret is configured" end
  local ts = tonumber(header(req, "x-slack-request-timestamp"))
  local sig = header(req, "x-slack-signature")
  if not ts or type(sig) ~= "string" then return false, "unsigned" end
  -- a replayed delivery carries an old timestamp; the signature covers it
  if math.abs(M.now() - ts) > M.MAX_SKEW_S then return false, "stale timestamp" end
  local hex = sig:match("^v0=(%x+)$")
  if not hex or #hex ~= 64 then return false, "bad signature" end
  local h = require("hash_c")
  local want = h.hmac_sha256(secret, "v0:" .. tostring(math.tointeger(ts) or ts) .. ":" .. (req.body or ""))
  if not h.equal(hex:lower(), want) then return false, "bad signature" end
  return true
end

-- ---- the way out ------------------------------------------------------------------------

local function default_transport(method, args)
  local token = M.bot_token()
  if not token then return nil, "no Slack bot token is configured" end
  if not (http and http.request) then return nil, "http is unavailable" end
  local ok, status, body = pcall(http.request, { url = M.API .. method, method = "POST", timeout = 20,
    headers = { "Authorization: Bearer " .. token, "Content-Type: application/json; charset=utf-8" },
    body = json.encode(args) })
  if not ok or status == nil then return nil, "cannot reach Slack" end
  local okj, r = pcall(json.decode, body or "")
  if not okj or type(r) ~= "table" then return nil, "Slack answered " .. tostring(status) end
  if r.ok ~= true then return nil, tostring(r.error or status) end
  return r
end

function M.call(method, args)
  return (M.transport or default_transport)(method, args)
end

-- post(channel, thread_ts, text[, blocks]) -> response | nil, why. Slack
-- shows the blocks when there are any; text is the notification and the
-- fallback for clients that cannot draw them.
function M.post(channel, thread_ts, text, blocks)
  text = tostring(text or "")
  if #text > M.MAX_POST then text = text:sub(1, M.MAX_POST) .. "\n... (cut; the rest is in the session)" end
  return M.call("chat.postMessage", { channel = channel, thread_ts = thread_ts, text = text, blocks = blocks })
end

-- A section of text and a row of buttons. A section's text is capped by
-- Slack at 3000 characters.
local function button_blocks(text, buttons)
  local els = {}
  for _, b in ipairs(buttons) do
    els[#els + 1] = { type = "button", text = { type = "plain_text", text = b.label }, style = b.style,
                      action_id = b.action, value = b.value }
  end
  return {
    { type = "section", text = { type = "mrkdwn", text = text:sub(1, 2900) } },
    { type = "actions", elements = els },
  }
end

-- settle_message(channel, ts, text): replace a message that carried buttons
-- with one that says how it ended, so nothing is left to click.
function M.settle_message(channel, ts, text)
  if not (channel and ts) then return nil end
  return M.call("chat.update", { channel = channel, ts = ts, text = text,
    blocks = { { type = "section", text = { type = "mrkdwn", text = tostring(text):sub(1, 2900) } } } })
end

-- ---- state: Slack threads <-> sessions, queued jobs ---------------------------------------
-- A thread's session is kept in kv so a summons after a restart continues
-- the same conversation. Jobs in flight are this process's only.

local jobs = {}             -- job id -> { channel, thread_ts, user, sid, seq, running, tools }
local asks = {}             -- request id -> { channel, thread_ts, user, tool }
local seen, seen_order = {}, {}
local job_seq = 0
M._jobs = jobs
M._asks = asks

local function kv_get(k) local st = bog and bog.store; return st and st.kv_get and st.kv_get(k) or nil end
local function kv_set(k, v) local st = bog and bog.store; if st and st.kv_set then st.kv_set(k, v) end end

local function thread_key(team, channel, ts) return "slack.thread." .. team .. ":" .. channel .. ":" .. ts end

function M.session_of(team, channel, ts)
  return math.tointeger(tonumber(kv_get(thread_key(team, channel, ts))))
end

-- The Slack thread a session belongs to, for posting what happens in it.
function M.thread_of_session(sid)
  local v = kv_get("slack.session." .. tostring(sid))
  if type(v) ~= "string" then return nil end
  local channel, ts = v:match("^([^:]+):(.+)$")
  return channel and { channel = channel, thread_ts = ts } or nil
end

local function open_session(team, channel, ts, bot)
  local sid = M.session_of(team, channel, ts)
  if sid and bog.db and bog.db:query("SELECT id FROM sessions WHERE id=?", { sid })[1] then return sid end
  local okc, nsid = pcall(bog.store.sess_create, "slack: " .. channel .. " " .. ts)
  if not okc or not nsid then return nil, tostring(nsid) end
  -- the bot does the work, so the session is the bot's (attribution)
  pcall(function() bog.db:run("UPDATE sessions SET principal=? WHERE id=?", { bot, nsid }) end)
  kv_set(thread_key(team, channel, ts), tostring(nsid))
  kv_set("slack.session." .. tostring(nsid), channel .. ":" .. ts)
  return nsid
end

local function remember(id)
  if not id then return false end
  if seen[id] then return true end
  seen[id] = true
  seen_order[#seen_order + 1] = id
  if #seen_order > M.seen_max then seen[table.remove(seen_order, 1)] = nil end
  return false
end

-- ---- identity ---------------------------------------------------------------------------

-- bot_principal(team, bot_user) -> principal id: the binding's, made on
-- first contact so the table is where the answer lives from then on.
function M.bot_principal(team, bot_user)
  if not bot_user then return M.DEFAULT_BOT end
  local ext = team .. ":" .. bot_user
  local p = P().resolve(M.SURFACE, ext)
  if p then return p end
  local id = P().agent(M.DEFAULT_BOT) or M.DEFAULT_BOT
  P().bind(M.SURFACE, ext, id)
  return id
end

function M.user_principal(team, user)
  if not user then return nil end
  return P().resolve(M.SURFACE, team .. ":" .. user)
end

-- ---- what a message says ---------------------------------------------------------------

local function strip_mentions(text)
  return (tostring(text or ""):gsub("<@[%w]+>", ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- A handoff answer, or nil when the text is something else.
--   accept                  the one open handoff on this thread's session
--   accept <id> [note]      that handoff
--   decline [<id>] <reason>
local function handoff_command(text)
  local verb, rest = text:match("^(%a+)%s*(.-)%s*$")
  verb = verb and verb:lower()
  if verb ~= "accept" and verb ~= "decline" then return nil end
  local id, after = rest:match("^(ho_[%x]+)%s*(.-)$")
  return { verb = verb, id = id, text = id and after or rest }
end

-- An approval answer, or nil when the text is something else.
--   approve [<id>]            the one ask waiting in this thread, or that one
--   reject|deny [<id>] [reason]
local function approval_command(text)
  local verb, rest = text:match("^(%a+)%s*(.-)%s*$")
  verb = verb and verb:lower()
  if verb == "deny" then verb = "reject" end
  if verb ~= "approve" and verb ~= "reject" then return nil end
  local id, after = rest:match("^(perm:[%w%-]+)%s*(.-)$")
  return { verb = verb, id = id, text = id and after or rest }
end

local function answer_approval(cmd, who, channel, root)
  local id = cmd.id
  if not id then
    local here = {}
    for rid, a in pairs(asks) do
      if a.channel == channel and a.thread_ts == root then here[#here + 1] = rid end
    end
    if #here == 0 then return "nothing is waiting for approval in this thread" end
    if #here > 1 then
      table.sort(here)
      return "more than one call is waiting: name it (" .. table.concat(here, ", ") .. ")"
    end
    id = here[1]
  end
  local a = asks[id]
  if not a or a.channel ~= channel or a.thread_ts ~= root then return "no call " .. id .. " waits in this thread" end
  if a.user ~= who then return "only " .. tostring(a.user) .. ", who started this turn, can answer " .. id end
  -- forgotten before resolving: the permission:resolved it fires is this
  -- answer, not one from elsewhere to be announced again
  asks[id] = nil
  local ok, why = require("perm").resolve(id, cmd.verb)
  if not ok then M.settle_message(a.channel, a.msg_ts, id .. ": " .. tostring(why)); return "cannot: " .. tostring(why) end
  local said = string.format("%s %s (%s) by %s", cmd.verb == "approve" and "approved" or "rejected", id,
    tostring(a.tool), who)
  M.settle_message(a.channel, a.msg_ts, said)
  return said
end

local function answer_handoff(cmd, who, sid)
  local H = require("handoff")
  local id = cmd.id
  if not id then
    local open = {}
    for _, row in ipairs(H.inbox(who)) do
      if sid and tonumber(row.session_id) == sid then open[#open + 1] = row end
    end
    if #open == 0 then return "there is no open handoff for you on this thread" end
    if #open > 1 then return "more than one handoff is open here: name it (" .. open[1].id .. ", ...)" end
    id = open[1].id
  end
  local row, why
  if cmd.verb == "accept" then
    row, why = H.accept(id, who, cmd.text ~= "" and cmd.text or nil)
  else
    if cmd.text == "" then return "a decline needs a reason: decline " .. id .. " <reason>" end
    row, why = H.decline(id, who, cmd.text)
  end
  if not row then return "cannot: " .. tostring(why) end
  return string.format("%s %s: %s", row.state, row.id, row.title)
end

-- ---- events ----------------------------------------------------------------------------

-- enqueue(text, sid) -> job id. Replaceable in tests; a serve's is
-- control.enqueue_prompt, so a Slack prompt is the same job any other is.
function M.enqueue(text, sid)
  local control = package.loaded.control
  -- approvals = "park": a gated call waits for an answer in the thread
  -- instead of the serve's headless policy deciding it
  if control and control.enqueue_prompt then
    return control.enqueue_prompt(text, "slack", { sid = sid, approvals = "park" })
  end
  local id = "slack-" .. tostring(M.now()) .. "-" .. tostring(math.random(1e6))
  bog.events.emit("serve:prompt", { id = id, text = text, source = "slack", sid = tostring(sid), approvals = "park" })
  return id
end

-- on_event(team, event, bot_user) -> what was done (a short string), for
-- the delivery's answer and the tests.
function M.on_event(team, ev, bot_user)
  if type(ev) ~= "table" then return "ignored" end
  -- the bot's own posts come back as events: never answer yourself
  if ev.bot_id or (bot_user and ev.user == bot_user) or ev.subtype then return "ignored" end
  local channel, user = ev.channel, ev.user
  if type(channel) ~= "string" or type(user) ~= "string" then return "ignored" end
  local root = ev.thread_ts or ev.ts
  if type(root) ~= "string" then return "ignored" end
  local summoned = ev.type == "app_mention"
  local sid = M.session_of(team, channel, root)
  if not summoned and not (ev.type == "message" and ev.thread_ts and sid) then
    return "ignored"    -- chatter the bot was not asked into
  end
  local who = M.user_principal(team, user)
  if not who then
    M.post(channel, root, "I don't know who you are here yet. Someone who runs this boggart can bind you: "
      .. "principals.bind(\"slack\", \"" .. team .. ":" .. user .. "\", \"human:<you>\")")
    return "refused: unbound user"
  end
  local barred = P().refused(who)
  if barred then M.post(channel, root, "cannot: " .. barred); return "refused: " .. barred end
  local text = strip_mentions(ev.text)
  local acmd = approval_command(text)
  if acmd then
    M.post(channel, root, answer_approval(acmd, who, channel, root))
    return "approval " .. acmd.verb
  end
  local cmd = handoff_command(text)
  if cmd then
    M.post(channel, root, answer_handoff(cmd, who, sid))
    return "handoff " .. cmd.verb
  end
  if text == "" then return "ignored" end
  local bot = M.bot_principal(team, bot_user)
  barred = P().refused(bot)
  if barred then M.post(channel, root, "cannot start: " .. barred); return "refused: " .. barred end
  local nsid, why = open_session(team, channel, root, bot)
  if not nsid then
    M.post(channel, root, "cannot start: " .. tostring(why))
    return "error"
  end
  local id = M.enqueue("[from " .. who .. " in Slack] " .. text, nsid)
  job_seq = job_seq + 1
  jobs[id] = { channel = channel, thread_ts = root, user = who, sid = nsid, seq = job_seq }
  return "queued " .. tostring(id)
end

-- ---- interactivity: button clicks ----------------------------------------------------

local function form_decode(s)
  return (s:gsub("%+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- The interactivity payload is a form body, payload=<url-encoded JSON>.
local function form_payload(raw)
  if type(raw) ~= "string" then return nil end
  for pair in raw:gmatch("[^&]+") do
    local k, v = pair:match("^([^=]*)=(.*)$")
    if k == "payload" then
      local okj, t = pcall(json.decode, form_decode(v))
      return okj and type(t) == "table" and t or nil
    end
  end
end

local ACTIONS = { boggart_approve = "approve", boggart_reject = "reject", boggart_accept = "accept" }

-- on_action(payload) -> what was done. A click is answered as the clicker's
-- principal under the rules typing follows: the binding names them, an
-- approval is only the turn starter's, a handoff only its addressee's.
function M.on_action(p)
  if type(p) ~= "table" or p.type ~= "block_actions" or type(p.actions) ~= "table" then return "ignored" end
  local act = p.actions[1]
  local verb = type(act) == "table" and ACTIONS[act.action_id]
  if not verb or type(act.value) ~= "string" then return "ignored" end
  local team = type(p.team) == "table" and type(p.team.id) == "string" and p.team.id or "T"
  local user = type(p.user) == "table" and p.user.id
  local channel = (type(p.channel) == "table" and p.channel.id)
    or (type(p.container) == "table" and p.container.channel_id)
  local msg = type(p.message) == "table" and p.message or {}
  local root = (type(p.container) == "table" and p.container.thread_ts) or msg.thread_ts or msg.ts
  if type(user) ~= "string" or type(channel) ~= "string" or type(root) ~= "string" then return "ignored" end
  local who = M.user_principal(team, user)
  if not who then
    M.post(channel, root, "I don't know who you are here yet. Someone who runs this boggart can bind you: "
      .. "principals.bind(\"slack\", \"" .. team .. ":" .. user .. "\", \"human:<you>\")")
    return "refused: unbound user"
  end
  local barred = P().refused(who)
  if barred then M.post(channel, root, "cannot: " .. barred); return "refused: " .. barred end
  if verb == "accept" then
    local said = answer_handoff({ verb = "accept", id = act.value, text = "" }, who, M.session_of(team, channel, root))
    M.post(channel, root, said)
    -- only a taken handoff loses its button: a refused click leaves it for
    -- the addressee
    if said:match("^accepted ") then M.settle_message(channel, msg.ts, said) end
    return "handoff accept"
  end
  M.post(channel, root, answer_approval({ verb = verb, id = act.value, text = "" }, who, channel, root))
  return "approval " .. verb
end

-- handle(req) -> status, body, headers: the whole of POST /hooks/slack once
-- the delivery is verified. The app's Events API and its interactivity
-- request URL can both point here: a form body is a button click.
function M.handle(req)
  local action = type(req.body) == "string" and req.body:match("^payload=") and form_payload(req.body)
  if action then
    local okd, did = pcall(M.on_action, action)
    return 200, json.encode({ ok = okd, did = okd and did or tostring(did) }), { content_type = "application/json" }
  end
  local okj, body = pcall(json.decode, req.body or "")
  if not okj or type(body) ~= "table" then
    return 400, json.encode({ error = "body must be a JSON object" }), { content_type = "application/json" }
  end
  if body.type == "url_verification" then
    return 200, json.encode({ challenge = body.challenge }), { content_type = "application/json" }
  end
  if body.type ~= "event_callback" then
    return 200, json.encode({ ok = true, ignored = body.type }), { content_type = "application/json" }
  end
  -- Slack redelivers anything not answered within three seconds; an event
  -- is acted on once
  if remember(body.event_id) then
    return 200, json.encode({ ok = true, duplicate = true }), { content_type = "application/json" }
  end
  local bot_user
  if type(body.authorizations) == "table" and type(body.authorizations[1]) == "table" then
    bot_user = body.authorizations[1].user_id
  end
  local team = type(body.team_id) == "string" and body.team_id or "T"
  local okd, did = pcall(M.on_event, team, body.event, bot_user)
  return 200, json.encode({ ok = okd, did = okd and did or tostring(did) }), { content_type = "application/json" }
end

-- ---- progress: the serve's events back into the thread ---------------------------------

-- the running Slack job on a session, the newest when more than one
local function job_on(session)
  local sid = math.tointeger(tonumber(session))
  if not sid then return nil end
  local best
  for _, j in pairs(jobs) do
    if j.sid == sid and j.running and (not best or j.seq > best.seq) then best = j end
  end
  return best
end
M.job_on = job_on

-- brief(name, input) -> one line naming what a tool call works on
function M.brief(name, input)
  local arg
  if type(input) == "table" then
    for _, k in ipairs({ "command", "file_path", "path", "pattern", "query", "url", "description" }) do
      if type(input[k]) == "string" and input[k]:find("%S") then arg = input[k]; break end
    end
  end
  local line = "`" .. tostring(name):gsub("`", "'") .. "`"
  if arg then
    arg = arg:gsub("[%c]+", " ")
    -- a command line can carry a token: the same redaction the PR loop uses
    local okr, red = pcall(function() return require("threadpr").redact(arg) end)
    arg = okr and red or arg
    if #arg > M.TOOL_BRIEF then arg = arg:sub(1, M.TOOL_BRIEF) .. "..." end
    line = line .. " " .. arg:gsub("`", "'")
  end
  return line
end

local subs = {}
function M.subscribe()
  if #subs > 0 then return end
  subs[#subs + 1] = bog.events.on("serve:running", function(_, ev)
    local j = ev and jobs[ev.id]
    if j then j.running, j.tools = true, 0; M.post(j.channel, j.thread_ts, "on it") end
  end, { desc = "slack: say a summoned turn started", source = "slack.lua" })
  subs[#subs + 1] = bog.events.on("tool:before", function(_, ev)
    local j = ev and job_on(ev.session)
    if not j or os.getenv("BOGGART_SLACK_TOOL_PROGRESS") == "0" then return end
    j.tools = (j.tools or 0) + 1
    if j.tools <= M.TOOL_POSTS then
      M.post(j.channel, j.thread_ts, M.brief(ev.name, ev.input))
    elseif j.tools == M.TOOL_POSTS + 1 then
      M.post(j.channel, j.thread_ts, "(more tool calls; the rest are in the session)")
    end
  end, { desc = "slack: a line per tool call of a summoned turn", source = "slack.lua" })
  subs[#subs + 1] = bog.events.on("permission:ask", function(_, ev)
    local j = ev and type(ev.request_id) == "string" and job_on(ev.session)
    if not j then return end
    local a = { channel = j.channel, thread_ts = j.thread_ts, user = j.user, tool = ev.tool }
    asks[ev.request_id] = a
    local why = type(ev.why) == "string" and ev.why ~= "" and (" (" .. ev.why .. ")") or ""
    local text = string.format("approval needed: %s%s\n%s\n%s, press a button or reply `approve %s` or "
      .. "`reject %s <reason>`.", M.brief(ev.tool, ev.input), why,
      type(ev.summary) == "string" and ev.summary:sub(1, 500) or "", j.user, ev.request_id, ev.request_id)
    local r = M.post(j.channel, j.thread_ts, text, button_blocks(text, {
      { label = "Approve", style = "primary", action = "boggart_approve", value = ev.request_id },
      { label = "Reject", style = "danger", action = "boggart_reject", value = ev.request_id },
    }))
    -- the message's ts is what chat.update needs to take the buttons off
    a.msg_ts = type(r) == "table" and r.ts or nil
  end, { desc = "slack: ask a summoned turn's approval in its thread", source = "slack.lua" })
  subs[#subs + 1] = bog.events.on("permission:resolved", function(_, ev)
    local a = ev and asks[ev.request_id]
    if not a then return end
    asks[ev.request_id] = nil
    -- answered elsewhere (the inbox, a client) or expired: the thread hears it
    local said = string.format("%s: %s", tostring(ev.request_id), tostring(ev.decision))
    M.settle_message(a.channel, a.msg_ts, said)
    M.post(a.channel, a.thread_ts, said)
  end, { desc = "slack: close an approval asked in a thread", source = "slack.lua" })
  subs[#subs + 1] = bog.events.on("serve:done", function(_, ev)
    local j = ev and jobs[ev.id]
    if not j then return end
    jobs[ev.id] = nil
    for rid, a in pairs(asks) do
      if a.channel == j.channel and a.thread_ts == j.thread_ts and a.user == j.user then
        asks[rid] = nil
        M.settle_message(a.channel, a.msg_ts, rid .. ": the turn ended")
      end
    end
    local text
    if ev.cancelled then text = "cancelled"
    elseif ev.ok then
      text = (type(ev.text) == "string" and ev.text:match("%S")) and ev.text or tostring(ev.result or "done")
    else text = "failed: " .. tostring(ev.result) end
    M.post(j.channel, j.thread_ts, text)
  end, { desc = "slack: post a summoned turn's answer", source = "slack.lua" })
  subs[#subs + 1] = bog.events.on("handoff:new", function(_, ev)
    -- the event is a summary; the session it points at is on the row
    local okh, row = pcall(function() return ev and ev.id and require("handoff").get(ev.id) end)
    row = okh and row or nil
    local t = row and row.session_id and M.thread_of_session(row.session_id)
    if not t then return end
    local text = string.format("%s handed this to %s: %s\nPress Accept or reply `accept` to take it, "
      .. "or `decline <reason>`. (%s)", row.from_principal, row.to_principal or "anyone", row.title, row.id)
    M.post(t.channel, t.thread_ts, text, button_blocks(text, {
      { label = "Accept", style = "primary", action = "boggart_accept", value = row.id },
    }))
  end, { desc = "slack: offer a handoff in its thread", source = "slack.lua" })
end

function M.unsubscribe()
  for _, s in ipairs(subs) do pcall(bog.events.off, s) end
  subs = {}
end

-- install(C): claim /hooks/slack on a serve. The generic hook route asks
-- C.hook_handlers before its own GitHub-style signature check.
function M.install(C)
  C.hook_handlers = C.hook_handlers or {}
  C.hook_handlers[M.HOOK] = { verify = M.verify, handle = M.handle }
  M.subscribe()
end

return M
