-- coordinator_actor.lua -- the coordinator's turn on a worker actor
-- (actors-and-bus Phase 4, first slice; BSWARM-83).
--
-- A turn whose tool burns the CPU for ~600 ms is run with workers.coordinator:
-- the model round trips (a scripted stream, so no network) and the tool run
-- on the actor's own thread, and the main loop only receives events. A 10 ms
-- probe timer on the main loop measures the worst lateness while that happens
-- and must stay inside the 100 ms budget the liveness bench uses for waits.
-- The same tool run on the main loop is measured first, so the probe is shown
-- to see a spin when there is one.
--
-- Then: a steer sent while the tool runs reaches the actor's next request, and
-- a tool that never returns is killed at the safepoint with the main loop
-- still responsive.
local uv = require("uv")
local workers = require("workers")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

local SPIN_MS, BUDGET_MS = 600, 100

-- Loop-lag probe: how late a 10 ms timer fires, worst case.
local PROBE = 10
local probe = uv.new_timer()
local last, max_lag = nil, 0
local function now_ms() return uv.hrtime() / 1e6 end
probe:start(PROBE, PROBE, function()
  local t = now_ms()
  if last then max_lag = math.max(max_lag, t - last - PROBE) end
  last = t
end)
local function lag_reset() last, max_lag = now_ms(), 0 end
-- The probe reads wall time, so a main thread the OS deschedules on a loaded
-- machine (ctest -j8) shows lag the actor never caused. A lag check therefore
-- takes the best of up to three runs of its section: the regression it guards
-- (the tool on the main loop, or the main loop blocked on the actor) shows in
-- every run, a descheduling rarely in three. run() returns its lag.
local function best_lag(run)
  local best
  for _ = 1, 3 do
    local lag = run()
    best = math.min(best or lag, lag)
    if best < BUDGET_MS then break end
  end
  return best
end
local function pump(ms)
  local t0 = now_ms()
  while now_ms() - t0 < ms do uv.run("once") end
end

-- Runs on the worker: a CPU-heavy tool and a scripted model. Round 1 calls the
-- tool; round 2 answers with the tool's result and any steer it was given.
local SETUP = [=[
local spin_ms = %d
bog.tools.register("crunch", { description = "burn the CPU", effect = "read",
  input_schema = { type = "object" },
  run = function(a)
    if a.forever then while true do end end
    local t0, n = os.clock(), 0
    while (os.clock() - t0) * 1000 < spin_ms do n = n + 1 end
    return string.format("crunched %%d ms", spin_ms)
  end })
local json = require("json")
local round = 0
return {
  system = function() return "" end,
  tools = function() return {} end,
  stream = function(body, sink)
    round = round + 1
    if round == 1 then
      return { role = "assistant", content = { { type = "tool_use", id = "t1", name = "crunch",
        input = { forever = %s } } } }, "tool_use"
    end
    local seen = json.encode(body.messages)
    local steer = seen:match("STEER%%-(%%w+)")
    local text = "finished" .. (steer and (" steer=" .. steer) or "")
    sink(text)
    return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
  end,
}
]=]

-- ---- control: the same spin on the main loop is visible to the probe ----------
lag_reset()
local t = uv.new_timer()
t:start(1, 0, function()
  local t0 = os.clock()
  while (os.clock() - t0) * 1000 < SPIN_MS do end
end)
pump(SPIN_MS + 100)
t:close()
ok(max_lag > SPIN_MS / 2, string.format("probe sees a main-loop spin (lag %.0f ms)", max_lag))

-- ---- the turn on an actor ----------------------------------------------------
local evs, text, msgs
local lag = best_lag(function()
  lag_reset()
  evs = {}
  local c = workers.coordinator("crunch it", {
    setup = SETUP:format(SPIN_MS, "false"), label = "coord-test",
    on_event = function(ev) evs[#evs + 1] = ev.kind end })
  text, msgs = c:wait(60)
  return max_lag
end)
ok(text == "finished", "the turn finished on the actor (" .. tostring(text) .. ")")
ok(lag < BUDGET_MS, string.format("main-loop lag %.1f ms < %d ms while the actor crunched %d ms",
  lag, BUDGET_MS, SPIN_MS))
io.write(string.format("coordinator_actor: main-loop lag %.1f ms with a %d ms CPU-bound tool on the actor\n",
  lag, SPIN_MS))
local kinds = table.concat(evs, ",")
ok(kinds:find("tool", 1, true) and kinds:find("text", 1, true) and kinds:find("done", 1, true),
  "events stream back: " .. kinds)
local result
for _, m in ipairs(msgs or {}) do
  for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
    if b.type == "tool_result" then
      result = type(b.content) == "string" and b.content or require("json").encode(b.content)
    end
  end
end
ok(result and result:find("crunched", 1, true), "the transcript comes back with the tool result")

-- ---- steering reaches the actor's next request -------------------------------
local c2
c2 = workers.coordinator("crunch and listen", {
  setup = SETUP:format(SPIN_MS, "false"),
  on_event = function(ev) if ev.kind == "tool" then c2:steer("note STEER-blue please") end end })
local text2 = c2:wait(60)
ok(text2 == "finished steer=blue", "a steer during the tool lands in the next request (" .. tostring(text2) .. ")")
local steered = false
for _, ev in ipairs(c2.events) do if ev.kind == "steered" then steered = true end end
ok(steered, "the actor reports the steer reached its inbox")

-- ---- what no request took comes back --------------------------------------------
local LATE = [=[
local json, uv = require("json"), require("uv")
return {
  system = function() return "" end, tools = function() return {} end,
  stream = function(body, sink)
    local word = json.encode(body.messages):find("LATE-word", 1, true)
    local text = word and "then word" or "first"
    sink(text)
    -- the reply is out, and the turn goes on until the other side has steered
    while not word and not uv.fs_stat(%q) do require("proc").sleep(0.005) end
    return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
  end,
}
]=]
local flag = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/bog_late_" .. tostring(uv.hrtime())
local function late(opts)
  os.remove(flag)
  local left, c
  c = workers.coordinator("answer", { setup = LATE:format(flag), inbox = opts.inbox,
    on_unread = function(l) assert(not left, "handed back once"); left = l end,
    on_event = function(ev)
      if ev.kind ~= "text" then return end
      c:steer("LATE-one"); c:steer("LATE-two")
      if opts.kill then return end
      io.open(flag, "w"):close()
    end })
  if opts.kill then
    while c.steers < 2 do uv.run("once") end
    c:kill()
  else c:wait(60) end
  os.remove(flag)
  return table.concat(left or {}, ","), c.text
end
local left, first = late{ inbox = { "LATE-early" } }
ok(first == "first" and left == "LATE-one,LATE-two", "steers after the last request are handed back, the one it had is not: " .. left)
ok(late{ kill = true } == "LATE-one,LATE-two", "and so are those of a turn that was killed")

-- ---- a tool that never returns is killed, the main loop untouched -------------
local saw_tool, err3
local lag3 = best_lag(function()
  lag_reset()
  saw_tool = false
  local c3 = workers.coordinator("spin forever", {
    setup = SETUP:format(SPIN_MS, "true"),
    on_event = function(ev) if ev.kind == "tool" then saw_tool = true end end })
  local t0 = now_ms()
  while not saw_tool and now_ms() - t0 < 30000 do uv.run("once") end
  pump(200)
  c3:kill()
  local _
  _, err3 = c3:wait(5)
  return max_lag
end)
ok(saw_tool, "the runaway tool started")
ok(err3 ~= nil, "a killed turn reports an error (" .. tostring(err3) .. ")")
ok(lag3 < BUDGET_MS, string.format("main-loop lag %.1f ms while the actor spun", lag3))

-- ---- the control plane addresses actor coordinators by agent id ---------------
-- supervisor.steer/inspect/pause/resume/kill take an agent id; for a
-- coordinator on an actor they go through its handle, as for a swarm agent.
local supervisor = require("supervisor")
local mid, steer_ok, steer_err
local c4
c4 = workers.coordinator("crunch under supervision", {
  id = "coord-sup", setup = SETUP:format(SPIN_MS, "false"),
  on_event = function(ev)
    if ev.kind == "tool" and not mid then
      mid = supervisor.inspect("coord-sup")
      steer_ok, steer_err = supervisor.steer("coord-sup", "note STEER-red please")
    end
  end })
ok(workers.coordinators["coord-sup"] == c4, "the coordinator is registered under its agent id")
local t4 = now_ms()
while not c4.finished and now_ms() - t4 < 60000 do uv.run("once") end
local text4 = c4.text
ok(mid and mid.actor == true and mid.id == "coord-sup", "supervisor.inspect answers for an actor coordinator")
ok(mid and mid.status == "running" and mid.step.tool == "crunch" and mid.step.tool_rounds == 1,
  "inspect shows the tool in flight (" .. require("json").encode(mid or {}) .. ")")
ok(steer_ok == true, "supervisor.steer reaches the actor (" .. tostring(steer_err) .. ")")
ok(text4 == "finished steer=red", "the supervisor's steer lands in the next request (" .. tostring(text4) .. ")")
local after = supervisor.inspect("coord-sup")
ok(after and after.status == "done" and after.queue.steer == 0 and after.messages > 0,
  "after the turn inspect reports done, the steer consumed, the transcript size")
local n, why = supervisor.steer("coord-sup", "too late")
ok(n == nil and tostring(why):find("finished", 1, true), "steering a finished turn says so")
c4:close()
ok(workers.coordinators["coord-sup"] == nil, "close() unregisters the id")
ok(supervisor.inspect("coord-sup") == nil, "and the id no longer inspects")

-- pause, resume and kill by id, on a tool that never returns. The waits end
-- on their match; their caps only bound a hang.
local spinning, paused, resumed, unregistered
local lag5 = best_lag(function()
  lag_reset()
  spinning = false
  workers.coordinator("spin under supervision", {
    id = "coord-spin", setup = SETUP:format(SPIN_MS, "true"),
    on_event = function(ev) if ev.kind == "tool" then spinning = true end end })
  local t5 = now_ms()
  while not spinning and now_ms() - t5 < 30000 do uv.run("once") end
  supervisor.pause("coord-spin")
  local t6 = now_ms()
  repeat
    uv.run("once")
    paused = supervisor.inspect("coord-spin")
  until (paused and paused.status == "paused") or now_ms() - t6 > 30000
  supervisor.resume("coord-spin")
  -- the worker clears its paused flag itself, when it leaves the safepoint
  local t7 = now_ms()
  repeat
    uv.run("once")
    resumed = supervisor.inspect("coord-spin")
  until (resumed and resumed.status == "running") or now_ms() - t7 > 30000
  supervisor.kill("coord-spin")
  unregistered = workers.coordinators["coord-spin"] == nil
  return max_lag
end)
ok(spinning, "the runaway tool started under supervision")
ok(paused and paused.status == "paused" and paused.paused == true, "supervisor.pause parks the actor at a safepoint")
ok(resumed and resumed.status == "running", "supervisor.resume lets it run again")
ok(unregistered, "supervisor.kill kills and unregisters the actor")
ok(lag5 < BUDGET_MS, string.format("main-loop lag %.1f ms through pause/resume/kill", lag5))

probe:stop(); probe:close()
io.write(string.format("coordinator_actor: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
