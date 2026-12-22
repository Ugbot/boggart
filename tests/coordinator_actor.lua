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
lag_reset()
local evs = {}
local c = workers.coordinator("crunch it", {
  setup = SETUP:format(SPIN_MS, "false"), label = "coord-test",
  on_event = function(ev) evs[#evs + 1] = ev.kind end })
local text, msgs = c:wait(30)
local lag = max_lag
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
local text2 = c2:wait(30)
ok(text2 == "finished steer=blue", "a steer during the tool lands in the next request (" .. tostring(text2) .. ")")
local steered = false
for _, ev in ipairs(c2.events) do if ev.kind == "steered" then steered = true end end
ok(steered, "the actor reports the steer reached its inbox")

-- ---- a tool that never returns is killed, the main loop untouched -------------
lag_reset()
local saw_tool = false
local c3 = workers.coordinator("spin forever", {
  setup = SETUP:format(SPIN_MS, "true"),
  on_event = function(ev) if ev.kind == "tool" then saw_tool = true end end })
local t0 = now_ms()
while not saw_tool and now_ms() - t0 < 10000 do uv.run("once") end
ok(saw_tool, "the runaway tool started")
pump(200)
c3:kill()
local _, err3 = c3:wait(5)
ok(err3 ~= nil, "a killed turn reports an error (" .. tostring(err3) .. ")")
ok(max_lag < BUDGET_MS, string.format("main-loop lag %.1f ms while the actor spun", max_lag))

probe:stop(); probe:close()
io.write(string.format("coordinator_actor: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
