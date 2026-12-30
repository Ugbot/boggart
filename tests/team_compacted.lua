-- team_compacted.lua -- following a shared session across a compaction
-- (lua/teamhub.lua: a share's cursors are message numbers, and a message keeps
-- its number when a summary takes the place of those before it).
--
-- A cursor was an index into the transcript. A compaction makes the transcript
-- shorter, so a follower who had read 40 messages of a session that now has 6
-- was told nothing until it had 41 again.
--   1. a follower who has read everything gets the next message, once
--   2. one who was behind gets the summary and the messages kept after it
--   3. a share made "from now" goes on too, and shows neither the summary nor
--      a kept message: both are from before it
--   4. two compactions with nobody looking; a hub started again in between
--   5. a session cut back (a revert) goes on; what is put back after a cut, or
--      by a process that still had the longer transcript, is not new
--   6. a share from before the numbers were kept goes on
if package.config:sub(1, 1) == "\\" then return 0 end
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_compacted"
bog.userdir = base
sys.mkdir_p(base)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local hub = require("teamhub")

-- a session of steps, each a call with its result, as an agent's turn is
local steps = 0
local function session(n)
  local s = { id = bog.store.sess_create("long work", "m"), model = "mock",
    messages = { { role = "user", content = "the task SECRET-0" } } }
  function s.step(k, what)
    for _ = 1, k do
      steps = steps + 1
      local id = "call_" .. steps
      s.messages[#s.messages + 1] = { role = "assistant", content = {
        { type = "text", text = what .. " " .. steps }, { type = "tool_use", id = id, name = "bash", input = {} } } }
      s.messages[#s.messages + 1] = { role = "user", content = {
        { type = "tool_result", tool_use_id = id, content = ("line\n"):rep(2000) } } }
    end
    bog.store.sess_save(s.id, "long work", "m", s.messages)
  end
  local nth = 0
  function s.compact()
    nth = nth + 1
    local was = #s.messages
    assert(bog.api.compact(s, { system = function() return "" end, stream = function()
      return { role = "assistant", content = { { type = "text", text = "SUMMARY " .. nth } } }, "end_turn"
    end }))
    ck(#s.messages < was and #s.messages > 2, "a compaction keeps the newest messages (" .. was .. " to " .. #s.messages .. ")")
    bog.store.sess_save(s.id, "long work", "m", s.messages)
  end
  s.step(n, "SECRET")
  return s
end
-- what a follower at `cursor` is given: its texts in one string, the numbers, the next cursor
local function read(share, cursor)
  local texts, seqs = {}, {}
  for _ = 1, 50 do
    local res = assert(hub.events(share.share, cursor, 7))
    for _, e in ipairs(res.events) do texts[#texts + 1] = e.text; seqs[#seqs + 1] = e.seq end
    ck(res.cursor >= cursor or #res.events == 0, "a cursor does not go back past what was given")
    cursor = res.cursor
    if not res.more then break end
  end
  return table.concat(texts, "|"), seqs, cursor
end
local function rising(seqs)
  for i = 2, #seqs do if seqs[i] <= seqs[i - 1] then return false end end
  return true
end

-- ---- 1. and 2. from the start
local s = session(30)
local all = assert(hub.share{ session_id = s.id })
local text, seqs, at = read(all, 0)
eq(#seqs, 61, "the whole session is read")
eq(at, 61, "to its end")
s.compact()
local kept = #s.messages - 1
text, seqs, at = read(all, at)
eq(#seqs, 0, "a compaction alone is nothing new to who had read it all")
eq(hub.changed(all.share, at), false, "and a held request is not answered for it")
s.step(1, "new")
eq(hub.changed(all.share, at), true, "a message after it is")
text, seqs, at = read(all, at)
ck(#seqs == 2 and text:find("^new"), "it is given, and nothing before it again (" .. text:sub(1, 80) .. ")")
eq(at, 63, "with the next numbers")
text, seqs = read(all, 5)
eq(#seqs, kept + 3, "one who was behind gets what is left")
ck(text:find("SUMMARY 1", 1, true), "the summary first")
ck(rising(seqs), "in rising numbers")
eq(seqs[#seqs], 63, "that end where the others do")

-- ---- 3. and 4. from now
s = session(30)
local now = assert(hub.share{ session_id = s.id, from_now = true })
eq(now.cursor, 61, "a share from now starts at the end")
s.compact()
text, seqs, at = read(now, now.cursor)
eq(#seqs, 0, "a compaction shows it nothing")
text, seqs = read(now, 0)
eq(#seqs, 0, "from any cursor")
s.step(2, "new")
text, seqs, at = read(now, at)
ck(#seqs == 4 and text:find("^new"), "what is said next is given (" .. text:sub(1, 80) .. ")")
s.step(30, "new"); s.compact()
s.step(30, "newer"); s.compact()
package.loaded.teamhub = nil
hub = require("teamhub")
s.step(1, "last")
text, seqs, at = read(now, at)
ck(text:find("last", 1, true), "after two more, and a hub started again, it goes on")
ck(#seqs > 2 and rising(seqs), "with every message that is left (" .. #seqs .. ")")
ck(not text:find("SUMMARY", 1, true) and not text:find("SECRET", 1, true), "and nothing from before the share")
text = read(now, 0)
ck(not text:find("SUMMARY", 1, true) and not text:find("SECRET", 1, true), "nor when asked from the start")
text, seqs = read(now, at)
eq(#seqs, 0, "and then it is read")

-- ---- 5. cut back
s = session(30)
all = assert(hub.share{ session_id = s.id })
now = assert(hub.share{ session_id = s.id, from_now = true })
local _, _, at_all = read(all, 0)
local _, _, at_now = read(now, 0)
for i = #s.messages, 12, -1 do s.messages[i] = nil end
bog.store.sess_save(s.id, "long work", "m", s.messages)
eq(hub.changed(all.share, at_all), true, "a session cut back is told to who had read past it")
text, seqs, at_all = read(all, at_all)
eq(#seqs, 0, "with no message twice")
eq(hub.changed(all.share, at_all), false, "once")
text, seqs, at_now = read(now, at_now)
eq(#seqs, 0, "and shows a share from now nothing old")
s.step(1, "again")
text, seqs = read(all, at_all)
ck(#seqs == 2 and text:find("^again"), "the next message is given (" .. text:sub(1, 80) .. ")")
eq(select(2, read(now, at_now))[1], nil, "a share from now waits: that is still before its point")
eq(hub.changed(now.share, at_now), false, "and its held requests wait")
local function put(msgs) bog.store.sess_save(s.id, "long work", "m", msgs) end
local function first(n) return table.move(s.messages, 1, n, 1, {}) end
s = session(30)
now = assert(hub.share{ session_id = s.id, from_now = true })
local whole = first(#s.messages)
for _, cut in ipairs({ 0, 1, 12, 60 }) do
  put(first(cut)); read(now, 0)
  put(whole)
  eq(#select(2, read(now, 0)), 0, "cut back to " .. cut .. " and put back, it shows nothing old")
end
s.compact(); read(now, 0)
put(whole)
eq(#select(2, read(now, 0)), 0, "nor when the transcript from before a compaction is saved again")
for _, cut in ipairs({ 0, 1 }) do
  put(first(#s.messages)); read(now, 0)
  put(first(cut)); read(now, 0)
  put(whole)
  eq(#select(2, read(now, 0)), 0, "nor when it was cut to " .. cut .. " between")
end
whole[#whole + 1] = { role = "assistant", content = "after" }
put(whole)
text, seqs = read(now, 61)
eq(text .. #seqs, "after1", "and it goes on from there")
-- nothing but a summary
put({ { role = "user", content = "[Earlier conversation compacted. SUMMARY" } })
text, seqs, at_now = read(now, 62)
eq(#seqs, 0, "a summary alone is passed over")
eq(hub.changed(now.share, at_now), false, "and not told of again")

-- ---- 6. made by a version without the numbers
s = session(30)
all = assert(hub.share{ session_id = s.id })
now = assert(hub.share{ session_id = s.id, from_now = true })
s.compact()
pcall(bog.db.run, bog.db, "UPDATE team_shares SET base=0, marks='' WHERE session_id=?", { s.id })
text, seqs, at_all = read(all, 61)
eq(#seqs, 0, "an older share is read to its end")
text, seqs, at_now = read(now, 61)
ck(#seqs == 0, "and shows nothing from before it")
s.step(1, "new")
text, seqs = read(all, at_all)
ck(#seqs == 2 and text:find("^new"), "then goes on")
eq(at_now, 61, "the other keeps its place")

for _, r in ipairs(hub.shares()) do
  ck(r.marks == nil and r.base == nil, "how a share counts is not listed with it")
  break
end
if fails > 0 then io.write("FAIL team_compacted: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("team_compacted: " .. count .. " checks passed")
