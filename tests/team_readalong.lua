-- team_readalong.lua -- a shared session followed live (BTEAM-32): the hub's
-- GET /team/shares/:id/stream and the reader over it, lua/readalong.lua, both
-- on this process's loop, over TCP.
--   1. the link is accepted, the saved messages are replayed from the share's
--      cursor, then the turn arrives as it is written; other sessions' turns
--      do not;
--   2. a dropped connection continues from the last message, none twice and
--      none missed; ?cursor= and Last-Event-ID mean the same;
--   3. the token opens this stream and no other, and nothing else;
--   4. revocation: ending the share, or the follower's token alone, ends an
--      open stream, says why, and the reader does not come back;
--   5. bounds: streams per share, the text of one message, what a view keeps;
--      control bytes do not reach a screen;
--   6. a session that got shorter goes on, compacted or cut back.
if package.config:sub(1, 1) == "\\" then return 0 end
local json, uv, transport = require("json"), require("uv"), require("terminal.transport")
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_readalong"
bog.userdir = base
sys.mkdir_p(base)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local hub, T, S, RA = require("teamhub"), require("servetokens"), require("control"), require("readalong")
local server = assert(S.start{ host = "127.0.0.1", port = 0 })
local port = server:port()
local url = "http://127.0.0.1:" .. port

local function await(check, what)
  local at = uv.hrtime() + 30e9
  repeat
    uv.run("nowait")
    local v = check()
    if v then return v end
    uv.sleep(2)
  until uv.hrtime() > at
  return ck(false, "timed out: " .. what)
end
local function say(sid, msgs) bog.store.sess_save(sid, "parser work", "m", msgs) end
local function emit(name, sid, d) d = d or {}; d.session = sid; bog.events.emit(name, d) end
-- a plain request; open(path) a raw stream collecting its frames
local function get(token, path)
  local out
  transport.request({ tcp = { host = "127.0.0.1", port = port }, token = token, method = "GET", path = path },
    function(why, raw, status) out = { why = why, status = status, raw = raw } end)
  await(function() return out end, path)
  return out or {}
end
local function open(token, path)
  local s = { frames = {} }
  s.op = transport.request({ tcp = { host = "127.0.0.1", port = port }, token = token, method = "GET", path = path, stream = true,
    on_event = function(name, raw) s.frames[#s.frames + 1] = { name = name, d = json.decode(raw) } end },
    function(why, _, status) s.closed, s.status = why or true, status end)
  function s:has(name, pred)
    for _, f in ipairs(self.frames) do if f.name == name and (not pred or pred(f.d)) then return f end end
  end
  function s:seqs()
    local o = {}
    for _, f in ipairs(self.frames) do if f.name == "message" then o[#o + 1] = f.d.seq end end
    return table.concat(o, ",")
  end
  return s
end
local function screen(r, w)
  local o = {}
  for _, l in ipairs(r:rows(w or 80)) do o[#o + 1] = l.text end
  return table.concat(o, "\n")
end
local function said(r)
  local o = {}
  for _, e in ipairs(r.entries) do o[#o + 1] = e.seq or e.role end
  return table.concat(o, ",")
end

-- ---- 1. replay, then live
local sid = bog.store.sess_create("parser work", "m")
local other = bog.store.sess_create("private", "m")
local msgs = { { role = "user", content = "fix the parser" },
  { role = "assistant", content = { { type = "text", text = "looking at the \27[31mlexer\0" } } } }
say(sid, msgs)
local share = assert(hub.share{ session_id = sid, url = url })
local r = RA.new{}
r:open(share.url)
eq(r.status, "connecting", "opening does not wait")
await(function() return r.status == "live" end, "the reader catches up: " .. tostring(r.error))
eq(said(r), "1,2", "what was saved is replayed")
ck(screen(r):find("looking at the [31mlexer", 1, true), "as text: " .. screen(r))
ck(not screen(r):find("[%z\27]"), "with no control bytes")
eq(r.title, "parser work", "it names the session")
emit("turn:start", sid, { preview = "now the grammar" })
emit("turn:text", other, { text = "a secret of another session" })
emit("turn:text", sid, { text = "The gram" })
emit("turn:text", sid, { text = "mar needs\27]0;x\7 work" })
await(function() return r.live == "The grammar needs]0;x work" end, "the turn arrives as it is written: " .. r.live)
ck(screen(r):find("The grammar needs", 1, true), "and is shown before it is saved")
ck(not screen(r):find("secret", 1, true), "another session's turn is not")
emit("tool:before", sid, { name = "bash", input = { command = "cat ~/.netrc" } })
await(function() return r.tool == "bash" end, "a tool call is named")
msgs[3] = { role = "user", content = "now the grammar" }
msgs[4] = { role = "assistant", content = "The grammar needs work, done." }
say(sid, msgs)
emit("turn:end", sid, {})
await(function() return r.cursor == 4 and r.turn == false end, "the saved messages follow")
eq(r.live, "", "and take the place of the preview")
eq(select(2, screen(r):gsub("The grammar needs", "")), 1, "said once")

-- ---- 2. reconnect
RA.RETRY_S = 0.05
local seen = {}
r.on_change = function(x) seen[x.status] = true end
server:close_streams()
await(function() return seen.waiting end, "a dropped stream is noticed")
msgs[5] = { role = "user", content = "while away" }
say(sid, msgs)
await(function() return r.status == "live" and r.cursor == 5 end, "and made again")
eq(said(r), "1,2,3,4,5", "with nothing missed or repeated")
local follower = hub.state().follows[share.share]
ck(follower and follower.token, "the share is kept, for the next time")
local path = "/team/shares/" .. share.share .. "/stream"
local s = open(follower.token, path .. "?cursor=3")
await(function() return s:has("live") end, "a stream from a cursor")
eq(s.frames[1].name, "share", "starts by saying what it is")
eq(s:seqs(), "4,5", "and replays from there only")
s.op:cancel()
local again = RA.new{}
again:open(share.url)
await(function() return again.status == "error" end, "the link works once")
ck(tostring(again.error):find("used", 1, true), "and says so: " .. tostring(again.error))
again:open(share.share)
await(function() return again.status == "live" end, "the share itself opens again")
eq(said(again), "1,2,3,4,5", "from its start")
again:close()

-- ---- 3. what the token reaches
local late = assert(hub.share{ session_id = sid, from_now = true, url = url })
eq(get(follower.token, "/team/shares/" .. late.share .. "/stream").status, 403, "not another share's stream")
eq(get(follower.token, "/events").status, 403, "nor the serve's own")
eq(get(share.code, path).status, 401, "a used link opens nothing")
eq(get("wrong", path).status, 401, "nor a wrong token")
local reader = T.mint("read", "a reader")
eq(get(reader, path).status, 403, "nor another kind of key")
eq(get(follower.token, "/team/shares/sh_none/stream").status, 403, "nor a share that is not")
local l = open(nil, "/team/shares/" .. late.share .. "/stream")
await(function() return l.closed or l:has("live") end, "no token at all")
if l.closed then eq(l.status, 401, "is refused") end
local lf = hub.follow(late.invite_id)
l = open(lf.token, "/team/shares/" .. late.share .. "/stream?cursor=0")
await(function() return l:has("live") end, "a share from now")
eq(l:seqs(), "", "never replays what came before it")
l.op:cancel()

-- ---- 5. bounds (before the share ends)
local open_streams = {}
hub.STREAMS_PER_SHARE = 3
await(function() return hub.stream_count() == 1 end, "closed streams are let go")
for i = 1, 2 do open_streams[i] = open(follower.token, path .. "?cursor=5") end
await(function() return open_streams[1]:has("live") and open_streams[2]:has("live") end, "up to the limit")
eq(get(follower.token, path).status, 503, "past it a stream is refused")
hub.STREAMS_PER_SHARE = 16
hub.STREAM_TEXT_MAX = 100
msgs[6] = { role = "assistant", content = string.rep("a", 99) .. "\195\169" .. string.rep("b", 500) }
say(sid, msgs)
local cut = await(function() return open_streams[1]:has("message") end, "a long message")
ck(cut and cut.d.truncated and cut.d.text == string.rep("a", 99), "is cut at a character, and says so")
await(function() return r.cursor == 6 end, "the reader has it")
ck(screen(r):find("[cut]", 1, true), "and shows that it was cut")
hub.STREAM_TEXT_MAX = 256 * 1024
RA.ENTRIES_MAX = 3
msgs[7] = { role = "user", content = "seven" }
say(sid, msgs)
await(function() return r.cursor == 7 end, "one more")
eq(said(r), "5,6,7", "a view keeps the newest")
ck(screen(r):find("4 earlier messages not kept", 1, true), "and says how many it let go")
RA.ENTRIES_MAX = 2000
for _, w in ipairs({ 8, 20 }) do
  for _, row in ipairs(r:rows(w)) do if row.kind == "text" then ck(sys.cell_take(row.text, w) == row.text, "a row fits " .. w .. " cells") end end
end

-- ---- 6. shorter
-- a compaction and what is said right after it can be one look for the hub
local n = #r.entries
say(sid, { { role = "user", content = "[Earlier conversation compacted. Durable summary follows.]\nthe parser" },
  msgs[6], msgs[7], { role = "assistant", content = "eight" }, { role = "user", content = "nine" } })
await(function() return r.cursor == 9 end, "a compacted session goes on")
eq(said(r):sub(-8), "note,8,9", "with what is new, and a note")
eq(#r.entries, n + 3, "and nothing twice")
say(sid, { { role = "user", content = "summary" } })
await(function() return r.cursor < 9 end, "a session that was cut back resets the cursor")
say(sid, { { role = "user", content = "summary" }, { role = "assistant", content = "and on" } })
await(function() return screen(r):find("and on", 1, true) end, "and goes on")

-- ---- 4. revocation
hub.TOKEN_CHECK_MS = 50
local mate = assert(hub.share{ session_id = sid, url = url })
local mf = hub.follow(mate.invite_id)
local m = open(mf.token, "/team/shares/" .. mate.share .. "/stream")
await(function() return m:has("live") end, "a second follower")
T.remove_where(function(rec) return rec.id == mf.id end)
await(function() return m.closed end, "its token revoked, its stream closes")
ck(m:has("end", function(d) return d.reason:find("token", 1, true) end), "saying why")
eq(r.status, "live", "the other reader is not touched")
hub.revoke(share.share)
emit("turn:text", sid, { text = "after the end" })
await(function() return r.status == "ended" end, "the share ended, the reader is told")
ck(tostring(r.error):find("revoked", 1, true), "why: " .. tostring(r.error))
ck(not screen(r):find("after the end", 1, true), "and nothing said after it is shown")
ck(open_streams[1].closed or await(function() return open_streams[1].closed end, "every follower's stream closes"), "all of them")
await(function() return hub.stream_count() == 0 end, "none is left open")
eq(r.timer, nil, "the reader does not try again")
r:open(share.share)
await(function() return r.status == "ended" end, "opened again, it is refused")
-- the share runs out while a follower reads
local short = assert(hub.share{ session_id = sid, url = url })
r:open(short.url)
await(function() return r.status == "live" end, "a share with an end")
bog.db:run("UPDATE team_shares SET expires_at=? WHERE id=?", { os.time() - 1, short.share })
await(function() return r.status == "ended" end, "ends its stream when it expires")
r:open("nonsense")
eq(r.status, "error", "what is not a link is refused at once")
r:close()
S.stop()
if fails > 0 then io.write("FAIL team_readalong: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
if bog.db then bog.db:close(); bog.db = nil end
sys.rmtree(base)
print("team_readalong: " .. count .. " checks passed")
