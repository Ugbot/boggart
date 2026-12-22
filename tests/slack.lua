-- slack.lua -- boggart in a Slack workspace (BTEAM-33, lua/slack.lua). Slack
-- itself is mocked: deliveries are signed here with a test signing secret
-- and POSTed to a real serve's /hooks/slack with no bearer, and the Web API
-- is a transport that records what would have been posted.
--   1. verification: a good v0 signature is let in without a bearer; a bad
--      one, a stale timestamp or no secret configured is refused, before
--      anything runs; the url_verification challenge is answered;
--   2. identity: the bot is the principal bound to its Slack user (agent:
--      boggart bound on first contact); an unbound person is refused and
--      told how to get bound, and nothing is queued;
--   3. summoning: a mention queues a prompt in a session of its own, owned
--      by the bot, carrying who asked; a reply in that thread continues the
--      same session without a mention; chatter elsewhere, the bot's own
--      posts and a redelivered event do nothing;
--   4. progress: the turn starting and its answer are posted in the thread;
--      a failed turn says so;
--   5. handoff: one offered on the thread's session is posted there;
--      "accept" from someone else is refused; from the addressee it is
--      accepted as their principal.
--   6. tool progress and approvals: a running Slack turn posts a line per
--      tool call (secrets redacted, capped per turn), nothing for other
--      sessions; its gated calls are parked and asked in the thread, and
--      only the person who started the turn can approve or reject them; an
--      ask answered elsewhere is closed in the thread.
--   7. buttons: the ask carries Approve / Reject buttons and a handoff an
--      Accept button; a signed interactivity delivery (form body,
--      payload=<json>) answers under the same rules as typing (only the
--      turn starter approves, only the addressee accepts, an unbound
--      clicker is refused, an unsigned click is refused), and an answered
--      ask's buttons are taken off its message with chat.update.
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")
local proc = require("proc")
bog.userdir = os.tmpname() .. "_boggart_slack"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:owner")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local SL = require("slack")
local P = require("principals")
local H = require("handoff")
local hash = require("hash_c")

local SECRET = "test-signing-secret"
local posts = {}
SL.transport = function(method, args)
  posts[#posts + 1] = { method = method, channel = args.channel, thread_ts = args.thread_ts, text = args.text,
                        ts = args.ts, blocks = args.blocks }
  return { ok = true, ts = "9" .. #posts }
end
local queued = {}
bog.events.on("serve:prompt", function(_, ev) queued[#queued + 1] = ev end, { desc = "test: capture" })
local function last_post() return posts[#posts] end

local C = require("control")
local server = assert(C.start{ host = "127.0.0.1", port = 0 })
local base = "http://127.0.0.1:" .. server:port()

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function deliver(body, opts)
  opts = opts or {}
  local raw = type(body) == "string" and body or json.encode(body)
  local ts = tostring(opts.ts or os.time())
  local sig = opts.sig or ("v0=" .. hash.hmac_sha256(opts.secret or SECRET, "v0:" .. ts .. ":" .. raw))
  local path = os.tmpname()
  local f = io.open(path, "w"); f:write(raw); f:close()
  local res = proc.run("curl -sS --max-time 5 -X POST -H " .. shq("content-type: " .. (opts.ctype or "application/json"))
    .. " -H " .. shq("X-Slack-Request-Timestamp: " .. ts) .. " -H " .. shq("X-Slack-Signature: " .. sig)
    .. " --data-binary @" .. shq(path) .. " -w '\\n%{http_code}' " .. shq(base .. "/hooks/slack"), 10)
  os.remove(path)
  local text, c = (res.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(c), okj and dec or text
end

local n = 0
local function event(ev, extra)
  n = n + 1
  local b = { type = "event_callback", team_id = "T1", event_id = "Ev" .. n, event = ev,
              authorizations = { { user_id = "UBOT", is_bot = true } } }
  for k, v in pairs(extra or {}) do b[k] = v end
  return b
end

-- ---- 1. verification ------------------------------------------------------------------
local c = deliver({ type = "url_verification", challenge = "abc" })
eq(c, 401, "with no signing secret configured every delivery is refused")
SL.secrets = { signing_secret = SECRET }
local b
c, b = deliver({ type = "url_verification", challenge = "abc" })
eq(c, 200, "a signed delivery needs no bearer")
eq(type(b) == "table" and b.challenge, "abc", "the url_verification challenge is answered")
c = deliver({ type = "url_verification", challenge = "abc" }, { secret = "wrong" })
eq(c, 401, "a delivery signed with another secret is refused")
c = deliver({ type = "url_verification", challenge = "abc" }, { ts = os.time() - 3600 })
eq(c, 401, "an hour-old timestamp is refused (replay)")
c = deliver({ type = "url_verification", challenge = "abc" }, { sig = "v0=" .. string.rep("0", 64) })
eq(c, 401, "a forged signature is refused")

-- ---- 2. identity ------------------------------------------------------------------------
c, b = deliver(event({ type = "app_mention", channel = "C1", user = "UANA", ts = "100.1", text = "<@UBOT> hi" }))
eq(c, 200, "a mention from an unbound user is answered")
ck(type(b) == "table" and tostring(b.did):find("unbound"), "but refused: " .. tostring(type(b) == "table" and b.did))
eq(#queued, 0, "and nothing is queued")
ck(last_post() and last_post().text:find("bind", 1, true) and last_post().thread_ts == "100.1",
   "the thread is told how to get bound")
eq(P.resolve("slack", "T1:UBOT"), nil, "no bot binding yet: nothing ran")

P.bind("slack", "T1:UANA", "human:ana")
P.bind("slack", "T1:UBO", "human:bo")

-- ---- 3. summoning -----------------------------------------------------------------------
c, b = deliver(event({ type = "app_mention", channel = "C1", user = "UANA", ts = "200.1",
                       text = "<@UBOT> summarise the release notes" }))
eq(c, 200, "a bound user's mention")
eq(#queued, 1, "queues one prompt")
local job = queued[1] or {}
eq(job.source, "slack", "from the slack surface")
eq(job.approvals, "park", "its gated calls are parked, to be asked in the thread")
ck(tostring(job.text):find("summarise the release notes", 1, true), "with the text, mention stripped")
ck(not tostring(job.text):find("<@UBOT>", 1, true), "no mention markup in the prompt")
ck(tostring(job.text):find("human:ana", 1, true), "saying who asked")
local sid = tonumber(job.sid)
ck(sid ~= nil, "in a session of its own")
eq(SL.session_of("T1", "C1", "200.1"), sid, "kept for the thread")
eq(P.resolve("slack", "T1:UBOT"), "agent:boggart", "the bot's identity is now in the bindings table")
eq(P.of_session(sid), "agent:boggart", "the session is the bot's")
-- a rebinding changes who the bot is in new threads
P.bind("slack", "T1:UBOT", "agent:scribe")
eq(SL.bot_principal("T1", "UBOT"), "agent:scribe", "the bot is whoever its binding says")

c = deliver(event({ type = "message", channel = "C1", user = "UBO", ts = "200.5", thread_ts = "200.1",
                    text = "and the changelog too" }))
eq(#queued, 2, "a reply in the summoned thread continues without a mention")
eq(tonumber(queued[2] and queued[2].sid), sid, "in the same session")
ck(tostring(queued[2] and queued[2].text):find("human:bo", 1, true), "as the one who replied")

deliver(event({ type = "message", channel = "C1", user = "UANA", ts = "300.1", text = "lunch?" }))
deliver(event({ type = "message", channel = "C2", user = "UANA", ts = "300.2", thread_ts = "299.0", text = "x" }))
eq(#queued, 2, "chatter the bot was not summoned into is ignored")
deliver(event({ type = "message", channel = "C1", user = "UBOT", ts = "200.6", thread_ts = "200.1", text = "on it" }))
deliver(event({ type = "message", channel = "C1", bot_id = "B1", ts = "200.7", thread_ts = "200.1", text = "x" }))
eq(#queued, 2, "the bot's own posts are not prompts")
local again = event({ type = "app_mention", channel = "C1", user = "UANA", ts = "400.1", text = "<@UBOT> once" })
deliver(again); deliver(again)
eq(#queued, 3, "a redelivered event is acted on once")

-- ---- 4. progress ------------------------------------------------------------------------
local before = #posts
bog.events.emit("serve:running", { id = job.id, text = job.text, source = "slack" })
eq(#posts, before + 1, "the turn starting is posted")
eq(last_post().thread_ts, "200.1", "in the thread")
eq(last_post().channel, "C1", "and channel")
bog.events.emit("serve:done", { id = job.id, ok = true, text = "Three changes: A, B and C." })
eq(last_post().text, "Three changes: A, B and C.", "the answer is posted when the turn ends")
bog.events.emit("serve:done", { id = queued[2].id, ok = false, result = "model unavailable" })
ck(last_post().text:find("failed: model unavailable", 1, true), "a failed turn says so")
local count_now = #posts
bog.events.emit("serve:done", { id = job.id, ok = true, text = "again" })
eq(#posts, count_now, "a job is answered once")

-- ---- 5. handoff ---------------------------------------------------------------------------
local row = assert(H.create({ to = "human:bo", from = "human:ana", title = "ship the notes", session_id = sid }))
ck(last_post().text:find("ship the notes", 1, true) and last_post().text:find("accept", 1, true),
   "a handoff on the thread's session is offered in the thread")
eq(last_post().thread_ts, "200.1", "in that thread")
c, b = deliver(event({ type = "message", channel = "C1", user = "UANA", ts = "200.9", thread_ts = "200.1", text = "accept" }))
ck(type(b) == "table" and tostring(b.did):find("handoff accept"), "ana's accept is read as a handoff answer")
ck(last_post().text:find("no open handoff", 1, true), "but it is not hers to take")
eq(H.get(row.id).state, "open", "still open")
local q_before = #queued
c, b = deliver(event({ type = "message", channel = "C1", user = "UBO", ts = "201.0", thread_ts = "200.1",
                       text = "accept on it now" }))
eq(H.get(row.id).state, "accepted", "bo accepts it in the thread")
eq(H.get(row.id).decided_by, "human:bo", "as bo's principal")
ck(last_post().text:find("^accepted"), "and the thread hears it")
eq(#queued, q_before, "an answer is not also a prompt")
local row2 = assert(H.create({ to = "human:bo", from = "human:ana", title = "second", session_id = sid }))
deliver(event({ type = "message", channel = "C1", user = "UBO", ts = "201.5", thread_ts = "200.1",
                text = "decline " .. row2.id .. " no time this week" }))
eq(H.get(row2.id).state, "declined", "a decline by id")
eq(H.get(row2.id).reason, "no time this week", "with its reason")

-- ---- 6. tool progress and approvals --------------------------------------------------------
local perm = require("perm")
local job3 = queued[3]
local sid3 = tonumber(job3.sid)
bog.events.emit("serve:running", { id = job3.id, text = job3.text, source = "slack" })
local p0 = #posts
bog.events.emit("tool:before", { session = sid3, name = "bash",
  input = { command = "curl -H 'Authorization: Bearer sk-live-123' https://x" } })
eq(#posts, p0 + 1, "a tool call of a running Slack turn is posted")
eq(last_post().thread_ts, "400.1", "in its thread")
ck(last_post().text:find("`bash` curl", 1, true), "naming the tool and its command: " .. tostring(last_post().text))
ck(not last_post().text:find("sk-live-123", 1, true), "with the token redacted")
bog.events.emit("tool:before", { session = 999999, name = "bash", input = { command = "ls" } })
eq(#posts, p0 + 1, "a tool call in some other session is not posted")
SL.TOOL_POSTS = 2
for i = 1, 4 do bog.events.emit("tool:before", { session = sid3, name = "read", input = { file_path = "f" .. i } }) end
eq(#posts, p0 + 3, "past TOOL_POSTS a turn, one 'more' line and then quiet")
ck(last_post().text:find("more tool calls", 1, true), "the 'more' line")

local rec = { name = "bash", summary = "delete the build directory", input = { command = "rm -rf build" },
              session = sid3, why = "writes outside the workspace" }
local rid = perm.track(rec)
ck(last_post().text:find("approval needed", 1, true) and last_post().text:find(rid, 1, true),
   "a parked call is asked in the thread: " .. tostring(last_post().text))
eq(last_post().thread_ts, "400.1", "the thread of the turn that asked")
c, b = deliver(event({ type = "message", channel = "C1", user = "UBO", ts = "400.5", thread_ts = "400.1", text = "approve" }))
ck(type(b) == "table" and tostring(b.did):find("approval approve"), "bo's approve is read as an answer")
ck(last_post().text:find("only human:ana", 1, true), "but the ask is ana's: " .. tostring(last_post().text))
eq(rec.decision, nil, "still waiting")
local qn = #queued
deliver(event({ type = "message", channel = "C1", user = "UANA", ts = "400.6", thread_ts = "400.1", text = "approve" }))
eq(rec.decision, "approve", "ana approves the one waiting call without naming it")
ck(last_post().text:find("^approved " .. rid:gsub("%p", "%%%0")), "and the thread hears it")
eq(#queued, qn, "an approval is not also a prompt")
perm.settle(rec)

local r2 = { name = "write", summary = "a", input = { file_path = "/etc/x" }, session = sid3 }
local r3 = { name = "write", summary = "b", input = { file_path = "/etc/y" }, session = sid3 }
local id2, id3 = perm.track(r2), perm.track(r3)
deliver(event({ type = "message", channel = "C1", user = "UANA", ts = "400.7", thread_ts = "400.1", text = "approve" }))
ck(last_post().text:find("more than one", 1, true), "two waiting calls: the answer must name one")
eq(r2.decision, nil, "neither is decided")
deliver(event({ type = "message", channel = "C1", user = "UANA", ts = "400.8", thread_ts = "400.1",
                text = "reject " .. id2 .. " not that file" }))
eq(r2.decision, "reject", "a reject by id")
eq(r3.decision, nil, "the other still waits")
perm.settle(r2)
assert(perm.resolve(id3, "approve"))
perm.settle(r3)
ck(last_post().text:find(id3 .. ": approve", 1, true), "an ask answered elsewhere is closed in the thread")
eq(SL._asks[id3], nil, "and forgotten")

-- ---- 7. buttons ----------------------------------------------------------------------------
local function buttons(post)
  local out = {}
  for _, blk in ipairs(post and post.blocks or {}) do
    if blk.type == "actions" then
      for _, e in ipairs(blk.elements or {}) do out[e.action_id] = e.value end
    end
  end
  return out
end
local function urlenc(s) return (s:gsub("[^%w%-_%.~]", function(ch) return string.format("%%%02X", ch:byte()) end)) end
local function click(user, action_id, value, msg_ts, opts)
  local payload = { type = "block_actions", team = { id = "T1" }, user = { id = user }, channel = { id = "C1" },
    container = { type = "message", channel_id = "C1", message_ts = msg_ts, thread_ts = "400.1" },
    message = { ts = msg_ts, thread_ts = "400.1" },
    actions = { { action_id = action_id, value = value, type = "button" } } }
  opts = opts or {}
  opts.ctype = "application/x-www-form-urlencoded"
  return deliver("payload=" .. urlenc(json.encode(payload)), opts)
end

local r4 = { name = "bash", summary = "push", input = { command = "git push" }, session = sid3 }
local id4 = perm.track(r4)
local ask_post = last_post()
local bt = buttons(ask_post)
eq(bt.boggart_approve, id4, "the ask carries an Approve button for its id")
eq(bt.boggart_reject, id4, "and a Reject button")
local ask_ts = "9" .. #posts      -- what the transport answered for that post
c = click("UANA", "boggart_approve", id4, ask_ts, { secret = "wrong" })
eq(c, 401, "an unsigned click is refused")
eq(r4.decision, nil, "and decides nothing")
c, b = click("UBO", "boggart_approve", id4, ask_ts)
eq(c, 200, "a signed click is let in")
ck(type(b) == "table" and tostring(b.did):find("approval approve"), "bo's click is read as an approval: "
   .. tostring(type(b) == "table" and b.did))
ck(last_post().text:find("only human:ana", 1, true), "but the ask is ana's")
eq(r4.decision, nil, "still waiting")
c, b = click("UZED", "boggart_approve", id4, ask_ts)
ck(type(b) == "table" and tostring(b.did):find("unbound"), "an unbound clicker is refused")
eq(r4.decision, nil, "still waiting after the unbound click")
local qn2 = #queued
c, b = click("UANA", "boggart_reject", id4, ask_ts)
eq(r4.decision, "reject", "ana's Reject click rejects it")
eq(#queued, qn2, "a click is not a prompt")
local upd
for i = #posts, 1, -1 do if posts[i].method == "chat.update" then upd = posts[i]; break end end
ck(upd and upd.ts == ask_ts and upd.channel == "C1", "the ask's message is updated")
ck(upd and next(buttons(upd)) == nil and tostring(upd.text):find("rejected", 1, true),
   "to say how it ended, with no buttons left")
ck(last_post().text:find("^rejected " .. id4:gsub("%p", "%%%0")), "and the thread hears it")
perm.settle(r4)
c, b = click("UANA", "boggart_approve", id4, ask_ts)
ck(last_post().text:find("no call", 1, true), "a late click on a settled ask decides nothing")

local row3 = assert(H.create({ to = "human:bo", from = "human:ana", title = "third", session_id = sid3 }))
local ho_post = last_post()
eq(buttons(ho_post).boggart_accept, row3.id, "a handoff offer carries an Accept button")
local ho_ts = "9" .. #posts
click("UANA", "boggart_accept", row3.id, ho_ts)
eq(H.get(row3.id).state, "open", "ana's click cannot take bo's handoff")
click("UBO", "boggart_accept", row3.id, ho_ts)
eq(H.get(row3.id).state, "accepted", "bo's click accepts it")
eq(H.get(row3.id).decided_by, "human:bo", "as bo's principal")
upd = posts[#posts - 1].method == "chat.update" and posts[#posts - 1] or posts[#posts]
ck(upd.method == "chat.update" and upd.ts == ho_ts and next(buttons(upd)) == nil,
   "the offer's button is taken off once accepted")

C.stop()
io.write(string.format("slack: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
