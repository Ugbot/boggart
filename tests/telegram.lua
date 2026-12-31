-- telegram.lua -- boggart as a Telegram bot (BTEAM-85, lua/telegram.lua over
-- lua/chatsurface.lua). Telegram is a stand-in (tests/fixtures/http/
-- telegram_server.py); deliveries are POSTed to a real serve's /hooks/telegram.
--   1. a delivery without Telegram's secret header is refused, and the secret is
--      in nothing the serve stores;
--   2. who the bot answers: everything in a private chat; in a group what names
--      it, commands it or replies to it; an unbound person starts nothing;
--   3. a chat keeps its session, a topic has its own, /new starts another;
--   4. a turn: "on it" gathers the tool lines, the answer comes back as a reply,
--      after waiting when Telegram says to;
--   5. approvals by button and by typing, only from who started the turn;
--   6. connect() gives Telegram the address and a secret.
if package.config:sub(1, 1) == "\\" then return 0 end
local json, proc, uv = require("json"), require("proc"), require("uv")
local dir = dofile("tests/scratch_guard.lua").dir("telegram")
bog.userdir = dir .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:owner")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function read(path) local f = io.open(path, "rb"); if not f then return "" end; local t = f:read("a"); f:close(); return t end

local log = dir .. "/calls"
local api = assert(io.popen("exec python3 " .. shq("tests/fixtures/http/telegram_server.py") .. " " .. shq(log) , "r"))
local port, pid = assert(api:read("l")):match("^(%d+) (%d+)$")

local T, P, perm = require("telegram"), require("principals"), require("perm")
T.API = "http://127.0.0.1:" .. port .. "/bot"
T.secrets = { bot_token = "77:TOKEN" }
local function calls(method)
  local out = {}
  for line in read(log):gmatch("[^\n]+") do
    local c = json.decode(line)
    if not method or c.path:match("[^/]+$") == method then c.args.at = c.at; c.args.path = c.path; out[#out + 1] = c.args end
  end
  return out
end
local function wait(fn, what)
  local by = uv.hrtime() + 15e9
  while not fn() do
    if uv.hrtime() > by then ck(false, "timed out: " .. what); return false end
    uv.sleep(5); uv.run("nowait")
  end
  return true
end
local function sent(n) wait(function() return #calls("sendMessage") >= n end, n .. " messages"); return calls("sendMessage")[n] or {} end

local queued = {}
bog.events.on("serve:prompt", function(_, ev) queued[#queued + 1] = ev end, { desc = "test: capture" })
local C = require("control")
local server = assert(C.start{ host = "127.0.0.1", port = 0 })
local base = "http://127.0.0.1:" .. server:port()

local SECRET = "a-telegram-webhook-secret"
local n = 0
local function deliver(update, secret)
  n = n + 1
  update.update_id = update.update_id or n
  local path = dir .. "/body"
  local f = io.open(path, "w"); f:write(json.encode(update)); f:close()
  local res = proc.run("curl -sS --max-time 10 -X POST -H 'content-type: application/json' -H "
    .. shq("X-Telegram-Bot-Api-Secret-Token: " .. (secret or SECRET)) .. " --data-binary @" .. shq(path)
    .. " -w '\\n%{http_code}' " .. shq(base .. "/hooks/telegram"), 15)
  local text, c = (res.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(c), okj and dec or text
end
local mid = 0
local function message(user, chat, text, more)
  mid = mid + 1
  local m = { message_id = mid, from = { id = user, is_bot = false }, text = text, date = os.time(),
              chat = chat > 0 and { id = chat, type = "private" } or { id = chat, type = "supergroup" } }
  for k, v in pairs(more or {}) do m[k] = v end
  return { message = m }
end
local ANA, BO, GROUP = 7001, 7002, -1001234567890

-- ---- 1. the secret ----------------------------------------------------------------------
eq((deliver(message(ANA, ANA, "hi"))), 401, "with no secret configured every delivery is refused")
T.secrets.webhook_secret = SECRET
eq((deliver(message(ANA, ANA, "hi"), "another")), 401, "another secret is refused")
eq((deliver(message(ANA, ANA, "hi"), "")), 401, "and none")
eq(#queued, 0, "nothing ran")

-- ---- 2. who is answered -------------------------------------------------------------------
local c, b = deliver(message(ANA, ANA, "hi"))
eq(c, 200, "a delivery with the secret needs no bearer")
ck(sent(1).text:find('principals.bind("telegram", "7001"', 1, true), "an unbound person is told how to be bound: " .. tostring(sent(1).text))
eq(sent(1).chat_id, ANA, "in their chat")
ck(sent(1).path:find("/bot77:TOKEN/sendMessage", 1, true), "at the bot's own address")
eq(#queued, 0, "and nothing is queued")
P.bind("telegram", "7001", "human:ana")
P.bind("telegram", "7002", "human:bo")

c, b = deliver(message(ANA, ANA, "summarise the notes"))
eq(#queued, 1, "a private message is for the bot")
eq(queued[1].source, "telegram", "from here"); eq(queued[1].approvals, "park", "its gated calls are asked for here")
eq(queued[1].text, "[from human:ana in Telegram] summarise the notes", "with who asked")
eq(P.resolve("telegram", "77"), "agent:boggart", "the bot is in the bindings table")
eq(P.of_session(queued[1].sid), "agent:boggart", "the session is the bot's")

deliver(message(ANA, GROUP, "lunch?"))
deliver(message(ANA, GROUP, "/ask@otherbot do it"))
deliver(message(ANA, GROUP, "/deploy now"))
deliver(message(ANA, GROUP, "@bogbots are nice"))
deliver(message(BO, GROUP, "well said", { reply_to_message = { message_id = 1, from = { id = ANA } } }))
deliver(message(77, GROUP, "@BogBot me", { from = { id = 77, is_bot = true } }))
eq(#queued, 1, "chatter, another bot's commands and bots are not for it")
deliver(message(ANA, GROUP, "Hey @BogBot, read the log"))
local asked = mid
eq(#queued, 2, "its name is"); eq(queued[2].text, "[from human:ana in Telegram] Hey , read the log", "the name taken out")
deliver(message(BO, GROUP, "/ask@BogBot what else?"))
eq(#queued, 3, "a command for it is"); eq(queued[3].text, "[from human:bo in Telegram] what else?", "without the command")
deliver(message(BO, GROUP, "go on", { reply_to_message = { message_id = 9, from = { id = 77, is_bot = true } } }))
eq(#queued, 4, "and a reply to it")
local again = message(ANA, ANA, "once"); again.update_id = 9000
deliver(again); c, b = deliver(again)
eq(#queued, 5, "a redelivered update is acted on once"); eq(b.duplicate, true, "and said to be one")

-- ---- 3. sessions ----------------------------------------------------------------------------
eq(queued[5].sid, queued[1].sid, "a chat keeps its session")
eq(queued[3].sid, queued[2].sid, "and so does a group")
ck(queued[2].sid ~= queued[1].sid, "one each")
deliver(message(ANA, GROUP, "@bogbot here", { is_topic_message = true, message_thread_id = 55 }))
ck(queued[6].sid ~= queued[2].sid, "a topic has its own")
local before = #calls("sendMessage")
deliver(message(ANA, ANA, "/new"))
ck(sent(before + 1).text:find("new session", 1, true), "/new is answered")
deliver(message(ANA, ANA, "hello again"))
ck(queued[7].sid ~= queued[1].sid, "and what is said next has a new session")
eq(#queued, 7, "/new is not a prompt")

-- ---- 4. a turn --------------------------------------------------------------------------------
local job = queued[2]
before = #calls("sendMessage")
bog.events.emit("serve:running", { id = job.id })
bog.events.emit("tool:before", { session = job.sid, name = "bash", input = { command = "cat log -H 'Authorization: Bearer sk-live-123'" } })
bog.events.emit("tool:before", { session = job.sid, name = "read", input = { file_path = "log" } })
eq(sent(before + 1).text, "on it", "the chat hears that the turn started")
eq(sent(before + 1).reply_parameters.message_id, asked, "as a reply to who asked")
wait(function() local e = calls("editMessageText"); return #e > 0 and e[#e].text:find("`read` log", 1, true) end, "the tool lines")
local edits = calls("editMessageText")
ck(edits[#edits].text:find("^on it\n`bash` cat log"), "tool calls are added to that message: " .. edits[#edits].text)
ck(not edits[#edits].text:find("sk-live-123", 1, true), "a token redacted")
eq(#calls("sendMessage"), before + 1, "and not posted one by one")
local long = "slowly " .. ("é"):rep(3000)
bog.events.emit("serve:done", { id = job.id, ok = true, text = long })
bog.events.emit("serve:done", { id = queued[3].id, ok = false, result = "no model" })
wait(function() return #calls("sendMessage") >= before + 4 end, "both answers")
local all = calls("sendMessage")
eq(all[before + 2].text, all[before + 3].text, "an answer Telegram would not take yet is sent again")
ck(all[before + 3].at - all[before + 2].at >= 0.95, "after the wait it asked for")
ck(utf8.len(all[before + 3].text) and #all[before + 3].text <= 3600, "a long one is cut between characters")
eq(all[before + 4].text, "failed: no model", "and the next one keeps its turn")

-- ---- 5. approvals -------------------------------------------------------------------------------
local function press(user, data, id)
  return deliver({ callback_query = { id = "q" .. n, from = { id = user, is_bot = false }, data = data,
    message = { message_id = id, date = 0, chat = { id = GROUP, type = "supergroup" } } } })
end
deliver(message(ANA, GROUP, "@bogbot clean up"))
job = queued[8]
before = #calls("sendMessage")
bog.events.emit("serve:running", { id = job.id })
local rec = { name = "bash", summary = "delete the build folder", input = { command = "make clean" }, session = job.sid }
local rid = perm.track(rec)
local ask = sent(before + 2)
ck(ask.text:find("approval needed", 1, true) and ask.text:find(rid, 1, true), "a parked call is asked for: " .. tostring(ask.text))
local row = ask.reply_markup.inline_keyboard[1]
eq(row[1].callback_data, "approve " .. rid, "with an Approve button"); eq(row[2].callback_data, "reject " .. rid, "and a Reject one")
ck(#row[2].callback_data <= 64, "inside Telegram's 64 bytes")
wait(function() for _, a in pairs(T._asks) do if a.message then return true end end end, "the ask's message id")
local shown; for _, a in pairs(T._asks) do shown = a.message end
c, b = press(BO, row[1].callback_data, shown)
eq(b.did, "approval approve", "bo's press is read")
eq(rec.decision, nil, "but the ask is ana's")
wait(function() return #calls("answerCallbackQuery") >= 1 end, "the press answered")
ck(calls("answerCallbackQuery")[1].text:find("only human:ana", 1, true), "and bo alone is told so")
press(7003, row[1].callback_data, shown)
eq(rec.decision, nil, "an unbound person's press decides nothing")
press(ANA, row[2].callback_data, shown)
eq(rec.decision, "reject", "ana's does")
wait(function() local e = calls("editMessageText"); return e[#e].text:find("^rejected") end, "the ask settled")
edits = calls("editMessageText")
eq(edits[#edits].message_id, shown, "the message it was on says how it ended")
eq(#edits[#edits].reply_markup.inline_keyboard, 0, "with no buttons left")
perm.settle(rec)
rec = { name = "write", summary = "a file", input = { file_path = "/etc/x" }, session = job.sid }
rid = perm.track(rec)
deliver(message(ANA, GROUP, "/approve"))
eq(rec.decision, "approve", "a typed answer decides the one that waits")
eq(#queued, 8, "and is no prompt")
perm.settle(rec)
c, b = deliver(message(ANA, GROUP, "/approve@otherbot " .. rid))
eq(b.did, "ignored", "an answer meant for another bot is not read")

-- ---- 6. connect ------------------------------------------------------------------------------------
eq(T.connect("http://plain.example"), nil, "Telegram takes an https address only")
T.secrets.webhook_secret = nil
local res = proc.run("BOGGART_HOME=" .. shq(dir .. "/other") .. " HOME=" .. shq(dir) .. " BOGGART_TELEGRAM_BOT_TOKEN=77:TOKEN "
  .. shq(uv.exepath()) .. " --eval " .. shq((function()
    local p = dir .. "/connect.lua"; local f = io.open(p, "w")
    f:write(string.format("local T=require('telegram');T.API=%q\nprint(T.connect('https://bog.example/'))", T.API)); f:close(); return p
  end)()), 30)
ck((res.out or ""):find("true", 1, true), "connect() is taken: " .. tostring(res.out) .. tostring(res.err))
local hook = calls("setWebhook")[1] or {}
eq(hook.url, "https://bog.example/hooks/telegram", "with this serve's hook")
local made = read(dir .. "/other/serve/telegram/webhook_secret")
ck(#made >= 32 and hook.secret_token == made, "and the secret it made and kept")
eq((uv.fs_stat(dir .. "/other/serve/telegram/webhook_secret") or { mode = 0 }).mode & 511, 384, "which only the owner reads")

C.stop()
bog.db:close(); bog.db = nil
for _, f in ipairs({ "boggart.db", "boggart.db-wal" }) do
  ck(not read(bog.userdir .. "/" .. f):find(SECRET, 1, true), "the secret is not in " .. f)
end
uv.kill(tonumber(pid), "sigterm"); api:close()
sys.rmtree(dir)
io.write(string.format("telegram: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
