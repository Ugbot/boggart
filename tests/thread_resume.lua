-- thread_resume.lua -- resume an interrupted thread, repairing its dangling
-- tool calls by case (BSWARM-41).
--
-- In a store of its own (a separate --eval with the serve's BOGGART_HOME):
--   * api.repair_interrupted answers a running write/bash call "outcome
--     unknown", a running read and a call that never started "not executed",
--     and a call parked as an approval "parked for approval <id>"; nothing is
--     run (#6125)
--   * sessionlog.for_resume: a corrupt entry log falls back to the blob with
--     one logged line; a log ahead of the blob is used; no log is the blob
--     (#6126)
-- Over the real daemon (TCP, stand-in model, BOGGART_PERM_MODE=auto):
--   * a thread's turn runs a bash call that counts its runs and sleeps; the
--     serve is killed -9 mid-call (#6127)
--   * the restarted serve shows the thread interrupted (reason crash) and
--     lists it first in GET /threads/interrupted
--   * POST /threads/<id>/resume continues the turn: the next model request
--     carries the "outcome unknown" result for that call, the call is not run
--     again (its count stays 1), the turn ends done and the thread's event
--     stream has the resumed turn's turn:text
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_resume")
local q = F.q

local UNIT = [==[
local json = require("json")
local fails = 0
local function ck(c, m) if not c then fails = fails + 1; io.write("UNIT FAIL: ", m, "\n") end end
local api = bog.api
local S = { id = 1, messages = {
  { role = "user", content = "go" },
  { role = "assistant", content = {
    { type = "tool_use", id = "t1", name = "bash", input = { command = "echo hi" } },
    { type = "tool_use", id = "t2", name = "read", input = { path = "a.txt" } },
    { type = "tool_use", id = "t3", name = "write", input = { path = "b.txt", content = "x" } },
  } },
  { role = "user", content = { { type = "tool_result", tool_use_id = "t1", content = "", pending = true } } },
} }
local ran = 0
local real_run = bog.tools.run
bog.tools.run = function(...) ran = ran + 1; return real_run(...) end
local changed, counts = api.repair_interrupted(S, {
  waitpoint = function(name) if name == "write" then return "req_9" end end })
ck(changed, "repair changed the transcript")
local res = {}
for _, b in ipairs(S.messages[3].content) do
  if b.type == "tool_result" then res[b.tool_use_id] = b end
end
ck(res.t1 and res.t1.content:find("outcome unknown", 1, true) and res.t1.is_error and not res.t1.pending,
  "a running bash call is 'outcome unknown'")
ck(res.t2 and res.t2.content == "[interrupted] not executed", "a call that never started is 'not executed'")
ck(res.t3 and res.t3.content:find("parked for approval req_9", 1, true), "a parked call is left for its approval")
ck(counts.unknown == 1 and counts.not_run == 1 and counts.parked == 1, "counts " .. json.encode(counts))
ck(ran == 0, "nothing was run")
ck(not api.incomplete_turn(S), "the turn is complete again")
ck(not api.repair_interrupted(S), "a second repair changes nothing")

-- a running read is "not executed": it had no effect
local R = { id = 2, messages = {
  { role = "user", content = "go" },
  { role = "assistant", content = { { type = "tool_use", id = "r1", name = "read", input = { path = "a" } } } },
  { role = "user", content = { { type = "tool_result", tool_use_id = "r1", content = "", pending = true } } },
} }
api.repair_interrupted(R)
ck(R.messages[3].content[1].content == "[interrupted] not executed", "a running read is 'not executed'")

-- the session log: corrupt -> the blob, with one logged line
local store, slog = bog.store, require("sessionlog")
local sid = store.sess_create("resume fixture", "fixture")
local blob = { { role = "user", content = "a" }, { role = "assistant", content = "b" } }
store.sess_save(sid, "resume fixture", "fixture", blob)
local m, src = slog.for_resume(sid, blob)
ck(src == "blob" and #m == 2, "no log: the blob")
assert(slog.append_all(sid, sid, { blob[1], blob[2], { role = "user", content = "c" } }))
m, src = slog.for_resume(sid, blob)
ck(src == "log" and #m == 3, "a log ahead of the blob is used (" .. tostring(src) .. ")")
store.record_append("entry", { run_id = sid, agent_id = sid, payload = { content = "no role" } })
local logged = {}
local real_log = bog.log
bog.log = function(s) logged[#logged + 1] = s end
local why
m, src, why = slog.for_resume(sid, blob)
bog.log = real_log
ck(src == "blob" and #m == 2, "a corrupt log falls back to the blob")
ck(#logged == 1 and logged[1]:find("session log is corrupt", 1, true), "with one logged line: " .. tostring(logged[1]))
ck(why == logged[1], "the line is returned too")
-- and bog.resume_session follows it
ck(bog.resume_session(sid) and #bog.session.messages == 2, "resume_session resumes the blob")
-- /resume lists an interrupted session first
local cutoff = store.sess_create("cut off", "fixture")
store.sess_save(cutoff, "cut off", "fixture", { { role = "user", content = "x" },
  { role = "assistant", content = { { type = "tool_use", id = "u1", name = "bash", input = {} } } },
  { role = "user", content = { { type = "tool_result", tool_use_id = "u1", content = "", pending = true } } } })
local later = store.sess_create("newer, fine", "fixture")
store.sess_save(later, "newer, fine", "fixture", { { role = "user", content = "y" } })
local items = require("complete").session_items()
ck(items[1] and items[1].text == tostring(cutoff) and items[1].display:find("[interrupted]", 1, true),
  "/resume lists the interrupted session first: " .. tostring(items[1] and items[1].display))
io.write(fails == 0 and "UNIT OK\n" or ("UNIT FAILS " .. fails .. "\n"))
]==]

local function body()
  -- unit half, in the serve's (not yet started) store
  local out, code = F.eval(UNIT)
  F.ck(code == 0 and out:find("UNIT OK", 1, true), "unit checks [" .. F.oneline(out) .. "]")

  local count = F.root .. "/count.txt"
  F.start_model({
    { tool_use = { id = "toolu_slow", name = "bash",
      input = { command = "echo run >> " .. count .. "; sleep 45.0717" } } },
    { text = "resumed after the interruption" },
  })
  F.env = F.env .. " BOGGART_PERM_MODE=auto"
  if not F.start_serve() then return end

  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "crashy" })
  F.eq(s, 201, "open a thread")
  local tid = type(b) == "table" and b.thread and b.thread.id
  if not tid then return end
  s = F.http("POST", "/threads/" .. tid .. "/prompt", { text = "run the slow thing" })
  F.eq(s, 202, "prompt accepted")
  local started = F.wait_for(function() return (F.read(count) or ""):find("run") end, 600)
  F.ck(started, "the bash call started")
  F.sleep(0.5)
  -- crash: kill -9 the serve; the call's own process group is cleaned up here
  os.execute(string.format("kill -KILL %d 2>/dev/null", F.pid))
  F.sleep(0.5)
  F.pid = nil
  F.sh("pkill -f " .. q("echo run >> " .. count) .. " 2>/dev/null; pkill -f 'sleep 45.0717' 2>/dev/null")

  os.rename(F.out, F.out .. ".crashed")   -- start_serve reads the URL from a fresh log
  if not F.start_serve() then return end
  s, b = F.http("GET", "/threads/" .. tid)
  F.eq(s, 200, "the thread is there after the crash")
  local th = type(b) == "table" and (b.thread or b) or {}
  F.eq(type(th.interrupted) == "table" and th.interrupted.reason, "crash",
    "the thread is interrupted, reason crash [" .. F.oneline(json.encode(th.interrupted)) .. "]")
  s, b = F.http("GET", "/threads/interrupted")
  F.eq(s, 200, "GET /threads/interrupted")
  F.eq(type(b) == "table" and b.threads and b.threads[1] and b.threads[1].id, tid, "it is listed first")

  local before = #(F.read(F.reqlog) or ""):gsub("[^\n]", "")
  s, b = F.http("POST", "/threads/" .. tid .. "/resume", {})
  F.eq(s, 200, "POST /threads/<id>/resume [" .. F.oneline(json.encode(b)) .. "]")
  F.eq(type(b) == "table" and b.continued, true, "the interrupted turn is continued")
  local done = F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. tid)
    local t2 = type(b2) == "table" and (b2.thread or b2) or {}
    return s2 == 200 and t2.active_turn == json.null and t2.interrupted == json.null and t2
  end, 600)
  F.ck(done, "the resumed turn ended and the mark is gone")
  local log = F.read(F.reqlog) or ""
  local lines = {}
  for l in log:gmatch("[^\n]+") do lines[#lines + 1] = l end
  F.ck(#lines > before, "the resume sent a request")
  local last = lines[#lines] or ""
  F.ck(last:find("outcome unknown", 1, true) and last:find("toolu_slow", 1, true),
    "the next request carries 'outcome unknown' for the cut-off call")
  local runs = select(2, (F.read(count) or ""):gsub("run", ""))
  F.eq(runs, 1, "the cut-off call was not run again")
  local sse = F.sh(string.format("curl -s --max-time 3 -H %s %s", q("Authorization: Bearer " .. F.token),
    q(F.base .. "/threads/" .. tid .. "/events?since=0")))
  F.ck(sse:find("turn:text", 1, true) and sse:find("resumed after the interruption", 1, true),
    "the thread's stream has the resumed turn's text")
end

F.finish(xpcall(body, debug.traceback))
