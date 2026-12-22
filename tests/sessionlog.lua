-- tests/sessionlog.lua -- the event-sourced session log is written on the turn
-- hot path (BSWARM-40).
--
--   * a 3-round turn through a scripted transport, checkpointing through
--     bog.save_session, leaves a log whose replay equals sess.messages (#6123)
--   * a checkpoint appends one entry per new message and none when nothing is
--     new; a tool-results message is held back until its results are final
--   * a rewritten transcript (compaction, a revert) resets the log rather than
--     leaving the stale history to win a resume
--   * a corrupt entry replays to nil + "corrupt entry" (#6123)
--   * an expired scope's sweep keeps an interrupted thread's entries (#6124)
-- Run: boggart --eval tests/sessionlog.lua
bog.store.open()
local slog = require("sessionlog")
local store = bog.store

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function entries(id)
  return bog.db:query("SELECT COUNT(*) AS n FROM records WHERE run_id=? AND kind='entry'", { id })[1].n
end

-- ---- 1. a 3-round turn: replay == sess.messages -----------------------------
local sess = bog.active_session()
sess.messages = {}
sess.id = nil
local calls = 0
local function mock(_body, sink)
  calls = calls + 1
  if calls <= 2 then
    return { role = "assistant", content = {
      { type = "tool_use", id = "tu" .. calls, name = "echo_tool", input = { n = calls } } } }, "tool_use"
  end
  if sink then sink("done") end
  return { role = "assistant", content = { { type = "text", text = "done" } } }, "end_turn"
end
local ran = 0
local _, stop = bog.api.run_on(sess, "do three rounds", nil, {
  stream = mock,
  system = function() return "" end, tools = function() return {} end,
  run_tool = function(name, input) ran = ran + 1; return name .. " ran " .. tostring(input.n) end,
  checkpoint = function() bog.save_session() end,
})
ck(stop == "end_turn" and calls == 3 and ran == 2, "the turn ran 3 rounds (stop=" .. tostring(stop)
  .. " calls=" .. calls .. " ran=" .. ran .. ")")
local sid = sess.id
ck(sid ~= nil, "the turn made a session row")
local replayed, why = slog.replay(sid)
ck(replayed ~= nil, "replay succeeds: " .. tostring(why))
ck(replayed and #replayed == #sess.messages, "replay has every message (" .. tostring(replayed and #replayed)
  .. " vs " .. #sess.messages .. ")")
ck(replayed and bog.json.encode(replayed) == bog.json.encode(sess.messages),
  "replay equals sess.messages")
ck(entries(sid) == #sess.messages, "one entry per message, none twice (" .. entries(sid) .. ")")
ck(slog.count(sid) == #sess.messages, "count matches")
for _, m in ipairs(replayed or {}) do
  if type(m.content) == "table" then
    for _, b in ipairs(m.content) do ck(not b.pending, "no pending block was logged") end
  end
end

-- ---- 2. N new messages -> N entries; 0 when none ----------------------------
local before = entries(sid)
ck(slog.sync(sid, sid, sess.messages) == 0 and entries(sid) == before, "nothing new: no entries")
sess.messages[#sess.messages + 1] = { role = "user", content = "another" }
sess.messages[#sess.messages + 1] = { role = "assistant", content = "reply" }
ck(slog.sync(sid, sid, sess.messages) == 2 and entries(sid) == before + 2, "two new messages: two entries")
-- a trailing tool-results message is still being written: held back
sess.messages[#sess.messages + 1] = { role = "assistant", content = {
  { type = "tool_use", id = "x1", name = "t", input = {} } } }
local results = { role = "user", content = { { type = "tool_result", tool_use_id = "x1", content = "", pending = true } } }
sess.messages[#sess.messages + 1] = results
ck(slog.sync(sid, sid, sess.messages) == 1, "the assistant message is logged, the pending results are not")
results.content[1].pending = nil; results.content[1].content = "ok"
ck(slog.sync(sid, sid, sess.messages) == 0, "the trailing results message waits for what follows it")
sess.messages[#sess.messages + 1] = { role = "assistant", content = "after tools" }
ck(slog.sync(sid, sid, sess.messages) == 2, "then it is logged, final, with the next message")
replayed = slog.replay(sid)
ck(replayed and replayed[#replayed - 1].content[1].content == "ok", "the logged result is the final one")

-- ---- 3. a rewritten transcript resets the log -------------------------------
local compacted = { { role = "user", content = "summary of earlier" }, { role = "assistant", content = "ok" } }
sess.messages = compacted
ck(slog.sync(sid, sid, sess.messages) == 2, "the rewritten transcript is logged after a reset")
replayed = slog.replay(sid)
ck(replayed and #replayed == 2 and replayed[1].content == "summary of earlier", "replay is the rewritten transcript")
ck(slog.count(sid) == 2, "count is since the reset")
local m, src = slog.for_resume(sid, compacted)
ck(src == "blob" and #m == 2, "the stale pre-compaction history does not win a resume")
-- a revert cuts the transcript back: the log must not keep the cut turns
sess.messages[#sess.messages + 1] = { role = "user", content = "turn 2" }
sess.messages[#sess.messages + 1] = { role = "assistant", content = "reply 2" }
slog.sync(sid, sid, sess.messages)
local cut = { sess.messages[1] }
slog.sync(sid, sid, cut)
m, src = slog.for_resume(sid, cut)
ck(src == "blob" and #m == 1, "a reverted turn does not come back on resume (" .. tostring(src) .. ", " .. #m .. ")")

-- ---- 4. a corrupt entry -> nil + "corrupt entry" ----------------------------
local bad = store.sess_create("corrupt fixture", "fixture")
assert(slog.append(bad, bad, "user", "fine"))
store.record_append("entry", { run_id = bad, agent_id = bad, payload = { content = "no role" } })
local r, err = slog.replay(bad)
ck(r == nil and tostring(err):find("corrupt entry", 1, true), "corrupt entry refused: " .. tostring(err))

-- ---- 5. retention keeps an interrupted thread's entries ---------------------
local retention = require("evidence_retention")
retention.external_index(false)
local scope = "sessionlog-retention-" .. tostring(os.time())
local tid = store.sess_create("cut off", "fixture", scope)
assert(slog.sync(tid, tid, { { role = "user", content = "keep me" }, { role = "assistant", content = "working" } }) == 2)
bog.db:run("UPDATE sessions SET status='interrupted' WHERE id=?", { tid })
retention.configure_scope(scope, { expires_at = 10 })
local swept = retention.sweep(20)
ck(swept.deleted_scopes == 0 and swept.deferred[1] == scope, "an expired scope with an interrupted thread is deferred")
ck(entries(tid) == 2 and slog.replay(tid) and #slog.replay(tid) == 2, "its entries survive the sweep")
bog.db:run("UPDATE sessions SET status='done' WHERE id=?", { tid })
swept = retention.sweep(30)
ck(swept.deleted_scopes == 1 and entries(tid) == 0, "once the thread is done the next sweep deletes the scope")

if fails == 0 then
  io.write("ok  sessionlog: written on the turn hot path, replay equals the transcript\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails)); os.exit(1)
end
