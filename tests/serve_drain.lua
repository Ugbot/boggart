-- serve_drain.lua -- a graceful serve drain on SIGTERM (BSWARM-55) over the
-- real daemon (TCP, stand-in model, process mode auto):
--
--   A. a thread's turn is running a bash child (it counts its runs, then
--      sleeps); SIGTERM with BOGGART_SERVE_DRAIN_GRACE=3. While it drains,
--      POST /prompt and POST /threads/<id>/prompt answer 503 "draining" and
--      GET still answers (#6178). The serve exits within 25 s, the child is
--      gone, the turn is stored "interrupted" with reason "shutdown" and the
--      transcript answers the call "outcome unknown" (#6177). A restart with
--      BOGGART_SERVE_RESUME_ON_START=1 continues that thread under the same
--      id, without running the call again (#6178).
--   B. a thread in mode smart parks an approval for a write; SIGTERM exits
--      within 25 s, the thread is interrupted (shutdown), and after a restart
--      the approval is listed again and the thread is not resumed past it
--      (#6177); approving it runs the write once and resumes the turn.
--   D. (BSWARM-63) a thread's turn is running with a follow-up queued on it,
--      and a second thread's prompt waits behind it as a job that never
--      started. After SIGTERM the follow-up and the unstarted prompt are kept
--      on their threads (meta.queued, interrupted.unstarted; without
--      resume on start the next prompt sent goes behind them); a restart with
--      resume_on_start continues the first thread and then runs its
--      follow-up, and runs the second thread's prompt as its turn.
--   F. a code-mode run (POST /mcp/code) is going when SIGTERM comes: it is
--      stopped with the serve, which does not wait for its deadline (BBONE-175).
--   C. a second signal during the drain exits at once and still kills the
--      turn's bash child (it would outlive the serve otherwise).
--
-- Under a parallel ctest every step waits on the condition its check needs
-- (the serve has logged that it is draining, the resume line is written),
-- not on a fixed sleep, and the grace periods leave room for slow curls
-- (BTEST-34).
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_drain")
local q = F.q
-- the bash child's marker is unique per run: pgrep/pkill on a fixed one see
-- (and kill) the children of other serve_drain runs on the same machine
local RUN = math.floor(require("uv").hrtime() / 1000) % 1000000
local SLEEP, SLEEP_C, SLEEP_D = string.format("45.1%06d", RUN), string.format("45.2%06d", RUN), string.format("45.3%06d", RUN)
local SLEEP_E = string.format("45.4%06d", RUN)

local function alive(pid) return pid and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) end

-- how many times this serve has logged a drain: the signal handler writes it
-- before anything else, so it is the point the serve has seen the signal (a
-- loaded machine can take well over the old fixed 0.3-0.4 s to get there)
local function drains() return select(2, (F.read(F.out) or ""):gsub("boggart serve: draining", "")) end

-- SIGTERM, then the seconds until the process is gone (nil past 40 s)
local function term_and_time()
  local pid = F.pid
  local t0 = require("uv").hrtime()
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 400 and alive(pid) do F.sleep(0.1); waited = waited + 1 end
  local secs = (require("uv").hrtime() - t0) / 1e9
  if alive(pid) then os.execute(string.format("kill -KILL %d 2>/dev/null", pid)); F.pid = nil; return nil end
  F.pid = nil
  return secs
end

local function restart(extra)
  os.rename(F.out, F.out .. "." .. tostring(os.time()) .. math.random(1000))
  local env = F.env
  if extra then F.env = F.env .. " " .. extra end
  local okc = F.start_serve()
  F.env = env
  return okc
end

local function stored(tid)
  local out = F.eval(string.format([[
local r = require("threadstore").get(%q)
io.write("ROW", require("json").encode(r and r.meta or {}), "\n")]], tid))
  local j = out:match("ROW(%b{})")
  local okj, meta = pcall(json.decode, j or "")
  return okj and meta or {}
end

local function body()
  local count = F.root .. "/count.txt"
  local wfile = "drained.txt"
  F.start_model({ routes = {
    { match = "slow A", replies = {
      { tool_use = { id = "toolu_a", name = "bash", input = { command = "echo run >> " .. count .. "; sleep " .. SLEEP } } },
      { text = "A continued after the drain" } } },
    { match = "write B", replies = {
      { tool_use = { id = "toolu_b", name = "write", input = { path = wfile, content = "approved\n" } } },
      { text = "B continued after the approval" } } },
    { match = "slow D", replies = {
      { tool_use = { id = "toolu_d", name = "bash", input = { command = "echo d >> " .. count .. ".d; sleep " .. SLEEP_D } } },
      { text = "D continued" }, { text = "D followed" } } },
    { match = "queued D2", replies = { { text = "D2 ran" } } },
    { match = "slow E", replies = {
      { tool_use = { id = "toolu_e", name = "bash", input = { command = "echo e >> " .. count .. ".e; sleep " .. SLEEP_E } } },
      { text = "E" } } },
    { match = "slow C", replies = {
      { tool_use = { id = "toolu_c", name = "bash", input = { command = "echo c >> " .. count .. ".c; sleep " .. SLEEP_C } } },
      { text = "C" } } },
  }, default = { { text = "done" } } })
  -- the grace is the window A's 503 checks run in: three curls must fit in it
  -- on a loaded machine, and the serve leaves once it ends
  F.env = F.env .. " BOGGART_PERM_MODE=auto BOGGART_SERVE_DRAIN_GRACE=6 BOGGART_SERVE_PARK_TIMEOUT=600"
  if not F.start_serve() then return end

  -- A: a running bash child
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "A" })
  F.eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread and b.thread.id
  if not A then return end
  F.eq((F.http("POST", "/threads/" .. A .. "/prompt", { text = "slow A" })), 202, "prompt A")
  F.ck(F.wait_for(function() return (F.read(count) or ""):find("run") end, 600), "A's bash child started")
  local pid = F.pid
  local t0 = require("uv").hrtime()
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  F.ck(F.wait_for(function() return drains() >= 1 end, 300), "the serve logged that it is draining")
  s, b = F.http("POST", "/prompt", { text = "late" })
  F.eq(s, 503, "POST /prompt while draining -> 503")
  F.eq(type(b) == "table" and b.error, "draining", "the error says draining")
  s = F.http("POST", "/threads/" .. A .. "/prompt", { text = "late too" })
  F.eq(s, 503, "a thread prompt while draining -> 503")
  s = F.http("GET", "/threads")
  F.eq(s, 200, "GET still answers while draining")
  local waited = 0
  while waited < 400 and alive(pid) do F.sleep(0.1); waited = waited + 1 end
  local secs = (require("uv").hrtime() - t0) / 1e9
  F.ck(not alive(pid), "the serve exited")
  if alive(pid) then os.execute(string.format("kill -KILL %d", pid)) end
  F.pid = nil
  F.ck(secs < 25, string.format("it exited within 25 s (%.1f s)", secs))
  local left = F.sh("pgrep -f '[s]leep " .. SLEEP .. "' 2>/dev/null")
  F.ck(not left:find("%d"), "the turn's child process is gone [" .. F.oneline(left) .. "]")
  F.sh("pkill -f 'sleep " .. SLEEP .. "' 2>/dev/null")
  local meta = stored(A)
  F.eq(type(meta.interrupted) == "table" and meta.interrupted.reason, "shutdown", "A is marked interrupted, reason shutdown")
  local rt = type(meta.recent_turns) == "table" and meta.recent_turns[#meta.recent_turns] or {}
  F.eq(rt.state, "interrupted", "A's turn is stored interrupted")
  F.eq(rt.reason, "shutdown", "with reason shutdown")

  -- resume_on_start: same thread id, continued, the call not run again
  local nreq = select(2, (F.read(F.reqlog) or ""):gsub("\n", ""))
  if not restart("BOGGART_SERVE_RESUME_ON_START=1") then return end
  -- the resume line comes after the "serving on"/token lines start_serve waits for
  F.ck(F.wait_for(function() return (F.read(F.out) or ""):find("resumed on start: " .. A, 1, true) end, 300),
    "the serve resumed A on start")
  local fin = F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. A)
    local t2 = type(b2) == "table" and (b2.thread or b2) or {}
    return s2 == 200 and t2.active_turn == json.null and t2.interrupted == json.null and t2
  end, 600)
  F.ck(fin, "A's continuation ran to the end under the same id")
  local lines = {}
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do lines[#lines + 1] = l end
  F.ck(#lines > nreq, "the continuation asked the model")
  local last = lines[#lines] or ""
  F.ck(last:find("outcome unknown", 1, true) and last:find("toolu_a", 1, true),
    "A's cut-off call reached the model as 'outcome unknown'")
  F.eq(select(2, (F.read(count) or ""):gsub("run", "")), 1, "A's call was not run again")

  -- B: a parked approval survives the drain
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "B", mode = "smart" })
  F.eq(s, 201, "open B in mode smart")
  local B = type(b) == "table" and b.thread and b.thread.id
  if not B then return end
  F.eq((F.http("POST", "/threads/" .. B .. "/prompt", { text = "write B" })), 202, "prompt B")
  local item = F.wait_for(function()
    local s2, b2 = F.http("GET", "/approvals")
    for _, it in ipairs(type(b2) == "table" and b2.approvals or b2.items or {}) do
      if it.thread_id == B then return it end
    end
  end, 600)
  F.ck(item, "B parked an approval")
  secs = term_and_time()
  F.ck(secs and secs < 25, string.format("with a parked approval it exited within 25 s (%s)", tostring(secs)))
  meta = stored(B)
  F.eq(type(meta.interrupted) == "table" and meta.interrupted.reason, "shutdown", "B is marked interrupted, reason shutdown")
  if not restart("BOGGART_SERVE_RESUME_ON_START=1") then return end
  local again = F.wait_for(function()
    local s2, b2 = F.http("GET", "/approvals")
    for _, it in ipairs(type(b2) == "table" and (b2.approvals or b2.items) or {}) do
      if it.thread_id == B then return it end
    end
  end, 300)
  F.ck(again, "the approval is listed after the restart")
  s, b = F.http("GET", "/threads/" .. B)
  local tb = type(b) == "table" and (b.thread or b) or {}
  F.ck(type(tb.interrupted) == "table" and tb.active_turn == json.null,
    "B is not resumed past its approval [" .. F.oneline(json.encode(tb.interrupted)) .. "]")
  if again then
    s, b = F.http("POST", "/approvals/" .. again.id, { decision = "allow" })
    F.ck(s == 200 or s == 202, "approve it (" .. tostring(s) .. " " .. F.oneline(json.encode(b)) .. ")")
    local wt = tb.cwd and (tb.cwd .. "/" .. wfile)
    F.ck(F.wait_for(function() return wt and F.read(wt) == "approved\n" end, 600), "the approved write ran")
    local resumed = F.wait_for(function()
      local hit
      for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
        if l:find("toolu_b", 1, true) and l:find('"tool_result"', 1, true) then hit = l end
      end
      return hit
    end, 600)
    F.ck(resumed and not resumed:find("parked for approval", 1, true),
      "B's turn resumed with the write's real result")
  end

  -- D: a queued follow-up and an unstarted turn survive the drain (BSWARM-63)
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "D" })
  local D = type(b) == "table" and b.thread and b.thread.id
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "D2" })
  local D2 = type(b) == "table" and b.thread and b.thread.id
  F.ck(D and D2, "open D and D2")
  if not (D and D2) then return end
  F.eq((F.http("POST", "/threads/" .. D .. "/prompt", { text = "slow D" })), 202, "prompt D")
  F.ck(F.wait_for(function() return (F.read(count .. ".d") or ""):find("d") end, 600), "D's bash child started")
  s, b = F.http("POST", "/threads/" .. D .. "/prompt", { text = "follow D after the restart", delivery = "queue" })
  F.eq(s, 202, "queue a follow-up on D")
  F.eq((F.http("POST", "/threads/" .. D2 .. "/prompt", { text = "queued D2 behind D" })), 202, "prompt D2 (queued behind D)")
  secs = term_and_time()
  F.ck(secs and secs < 25, string.format("D's serve drained within 25 s (%s)", tostring(secs)))
  F.sh("pkill -f 'sleep " .. SLEEP_D .. "' 2>/dev/null")
  meta = stored(D)
  F.ck(type(meta.queued) == "table" and meta.queued[1] and meta.queued[1].text == "follow D after the restart",
    "D's follow-up is kept on its row [" .. F.oneline(json.encode(meta.queued)) .. "]")
  local m2 = stored(D2)
  F.ck(type(m2.interrupted) == "table" and m2.interrupted.unstarted == true,
    "D2 is marked interrupted, unstarted [" .. F.oneline(json.encode(m2.interrupted)) .. "]")
  F.ck(type(m2.queued) == "table" and m2.queued[1] and m2.queued[1].text == "queued D2 behind D",
    "D2's prompt is kept first in its queue")
  -- this serve also runs C, whose second signal must be told apart from the
  -- grace running out: a 10 s grace (the most a 20 s deadline allows) leaves
  -- a wide margin for a loaded machine
  if not restart("BOGGART_SERVE_RESUME_ON_START=1 BOGGART_SERVE_DRAIN_GRACE=10") then return end
  local function settled(id)
    return F.wait_for(function()
      local s2, b2 = F.http("GET", "/threads/" .. id)
      local t2 = type(b2) == "table" and (b2.thread or b2) or {}
      return s2 == 200 and t2.active_turn == json.null and t2.interrupted == json.null and (t2.queued or 0) == 0 and t2
    end, 900)
  end
  F.ck(settled(D), "D continued and its queue emptied")
  F.ck(settled(D2), "D2's turn ran")
  local saw_follow, saw_d2
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    if l:find("follow D after the restart", 1, true) then saw_follow = true end
    if l:find("queued D2 behind D", 1, true) then saw_d2 = true end
  end
  F.ck(saw_follow, "D's follow-up reached the model after the restart")
  F.ck(saw_d2, "D2's prompt reached the model after the restart")
  local hist = select(2, F.http("GET", "/threads/" .. D2 .. "/history?limit=50"))
  local htxt = json.encode(hist)
  F.ck(not htxt:find("continued after an interruption", 1, true), "D2's transcript has no continuation turn")
  F.eq(stored(D).queued, nil, "D's stored queue is cleared")

  -- E: no resume on start, and the person sends a new prompt instead of
  -- resuming: the stored one, which never ran, still goes first (BSWARM-64)
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "E" })
  local E = type(b) == "table" and b.thread and b.thread.id
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "E2" })
  local E2 = type(b) == "table" and b.thread and b.thread.id
  F.ck(E and E2, "open E and E2")
  if not (E and E2) then return end
  F.eq((F.http("POST", "/threads/" .. E .. "/prompt", { text = "slow E" })), 202, "prompt E")
  F.ck(F.wait_for(function() return (F.read(count .. ".e") or ""):find("e") end, 600), "E's bash child started")
  F.eq((F.http("POST", "/threads/" .. E2 .. "/prompt", { text = "older E2 prompt" })), 202, "prompt E2 (queued behind E)")
  F.ck(term_and_time(), "E's serve drained")
  F.sh("pkill -f 'sleep " .. SLEEP_E .. "' 2>/dev/null")
  if not restart("BOGGART_SERVE_DRAIN_GRACE=10") then return end
  s, b = F.http("POST", "/threads/" .. E2 .. "/prompt", { text = "newer E2 prompt" })
  F.eq(s, 202, "a new prompt for E2 is accepted [" .. F.oneline(json.encode(b)) .. "]")
  b = type(b) == "table" and b or {}
  F.eq(b.delivery, "queue", "... and queued behind the stored one")
  F.eq(type(b.item) == "table" and b.item.text, "newer E2 prompt", "... as the item it reports")
  F.ck(type(b.running) == "table" and type(b.running.id) == "string" and b.id == nil and b.turn == nil,
    "... with the stored prompt's turn as `running`, not as its own")
  F.ck(settled(E2), "both of E2's prompts ran")
  local first
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    if not first and l:find("newer E2 prompt", 1, true) then first = l:find("older E2 prompt", 1, true) and "older" or "newer" end
  end
  F.eq(first, "older", "the stored prompt reached the model before the newer one")

  -- F: a code-mode run nobody cancels does not keep the process up
  local r
  s, r = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "exec",
    arguments = { program = "local i = 0; while true do i = i + 1; tools.search('q' .. i) end", intent = "spin",
      wait_ms = 0, run_timeout_ms = 300000 } } })
  r = type(r) == "table" and type(r.result) == "table" and r.result.structuredContent or {}
  F.eq(r.status, "running", "a code-mode run is going")
  secs = term_and_time()
  F.ck(secs and secs < 25, "the serve went with the run still going [" .. tostring(secs) .. " s]")
  if not restart("BOGGART_SERVE_DRAIN_GRACE=10") then return end

  -- C: a second signal while draining exits at once, children killed
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "C" })
  local C = type(b) == "table" and b.thread and b.thread.id
  F.ck(C, "open C")
  if not C then return end
  F.eq((F.http("POST", "/threads/" .. C .. "/prompt", { text = "slow C" })), 202, "prompt C")
  F.ck(F.wait_for(function() return (F.read(count .. ".c") or ""):find("c") end, 600), "C's bash child started")
  pid = F.pid
  t0 = require("uv").hrtime()
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  -- the second signal only means "now" once the first has started the drain;
  -- sent earlier, the two can arrive as one and the serve just drains
  F.ck(F.wait_for(function() return drains() >= 1 end, 300), "C's serve logged that it is draining")
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  waited = 0
  while waited < 400 and alive(pid) do F.sleep(0.05); waited = waited + 1 end
  secs = (require("uv").hrtime() - t0) / 1e9
  F.ck(not alive(pid), "the second signal ended the serve")
  if alive(pid) then os.execute(string.format("kill -KILL %d", pid)) end
  F.pid = nil
  F.ck(secs < 8, string.format("before the 10 s grace ran out (%.1f s from the first signal)", secs))
  left = F.sh("pgrep -f '[s]leep " .. SLEEP_C .. "' 2>/dev/null")
  F.ck(not left:find("%d"), "C's child process is gone after a second signal [" .. F.oneline(left) .. "]")
  F.sh("pkill -f 'sleep " .. SLEEP_C .. "' 2>/dev/null")
end

F.finish(xpcall(body, debug.traceback))
