-- liveness_bench.lua -- the actors-and-bus Phase 5 "prove it" bench (BSWARM-71).
--
-- Three ways a run used to hang with no signal, each reproduced on the real
-- scheduler with no network and no model:
--
--   spin           an agent spinning in Lua on the shared loop
--   never-answered an agent whose provider call parks on io that never answers
--   stalled-worker a parallel map whose worker thread spins forever
--
-- For each, the bench asserts that the bus says where it stalled (agent:spin /
-- agent:stalled naming the agent and wait kind, worker:killed), that the run
-- recovers (the agent is unwound or killed, the map returns, the in-flight
-- call's cancel callback runs), and that the loop stayed responsive: a 10 ms
-- probe timer's worst lateness must stay inside the scenario's budget. The
-- budgets are the ones docs/actors-and-bus.md (Phase 5) documents.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end
local uv = require("uv")
local sched = require("sched")
bog.sched = bog.sched or sched
local wd = require("watchdog")
local events = bog.events or require("events")
local cap, invoke = require("capability"), require("invoke")
local workers = require("workers")

local INTERVAL = 20
local SPIN_KILL_MS = 200
-- Loop-lag budgets (ms). A spin holds the loop until the probe unwinds it, so
-- its budget is the kill threshold plus slack; nothing else may hold it long.
local BUDGET = { spin = SPIN_KILL_MS + 150, never_answered = 100, stalled_worker = 100 }

wd.wait_ms = { latch = 150, worker = 200, io = 150, proc = 150 }
wd.spin_ms, wd.spin_kill_ms = 50, SPIN_KILL_MS
wd.start(INTERVAL)

local bus_log = {}
for _, name in ipairs({ "agent:stalled", "agent:spin", "swarm:actor_stopped" }) do
  events.on(name, function(n, d) bus_log[#bus_log + 1] = { name = n, data = d or {}, at = sched.now_ms() } end)
end
-- worker lifecycle is published on the fabric bus, not the Lua event table
local worker_sub = bus.subscribe("worker:*", function(t) bus_log[#bus_log + 1] = { name = t, data = {}, at = sched.now_ms() } end)
local function saw(name, pred)
  for _, e in ipairs(bus_log) do if e.name == name and (not pred or pred(e.data)) then return e end end
end

-- Loop-lag probe: how late a 10 ms timer fires, worst case, per scenario.
local PROBE = 10
local probe = uv.new_timer()
local last, max_lag = nil, 0
probe:start(PROBE, PROBE, function()
  local t = sched.now_ms()
  if last then max_lag = math.max(max_lag, t - last - PROBE) end
  last = t
end)
-- start the clock at the reset, so a spin that begins before the probe's next
-- fire still shows up as that fire's lateness
local function lag_reset() last, max_lag = sched.now_ms(), 0 end

local function run_until(pred, cap_ms)
  local t0 = sched.now_ms()
  sched.run({ should_stop = function() return pred() or sched.now_ms() - t0 > cap_ms end })
end

-- The functional checks (detected, recovered) must hold on every attempt.
-- The timing checks (loop lag, report latency) are wall-clock: a loaded
-- machine (ctest -j8 beside other work) can deschedule this process for
-- hundreds of ms in any window, which is the machine, not the scheduler
-- (BTEST-33). A real hold happens on every run, so a timing miss reruns the
-- three scenarios, up to ATTEMPTS times, and the timing checks pass if one
-- whole attempt is inside every budget.
local ATTEMPTS = 3
local function attempt(k)
  local misses = {}
  local function timed(cond, name) if not cond then misses[#misses + 1] = name end end
  local function report(name, detected, recovered)
    local lag = max_lag
    timed(lag <= BUDGET[name], string.format("%s: loop lag %.0f ms within budget %d ms", name, lag, BUDGET[name]))
    io.write(string.format("liveness-bench: %-15s detected=%s recovered=%s lag=%.0fms budget=%dms (attempt %d)\n",
      name, tostring(detected and true or false), tostring(recovered and true or false), lag, BUDGET[name], k))
  end
  local function id(name) return name .. "-" .. k end

  -- ---- spin -----------------------------------------------------------------
  lag_reset()
  sched.spin_kill_ms = SPIN_KILL_MS
  local bystander_ran = false
  sched.add(id("bench-spinner"), coroutine.create(function() local x = 0; while true do x = x + 1 end end))
  sched.add(id("bench-bystander"), coroutine.create(function()
    for _ = 1, 3 do coroutine.yield() end
    bystander_ran = true
  end))
  run_until(function() return not sched.alive(id("bench-spinner")) and not sched.alive(id("bench-bystander")) end, 3000)
  -- let the probe observe the loop after the spin, so the lag it caused counts
  run_until(function() return false end, 3 * PROBE)
  local spin = saw("agent:spin", function(d) return d.id == id("bench-spinner") end)
  local unwound = saw("swarm:actor_stopped", function(d)
    return d.id == id("bench-spinner") and d.reason == "crashed" and tostring(d.detail):find("spinning", 1, true) ~= nil
  end)
  ok(spin and spin.data.live, "spin: reported from inside the spin, naming the agent")
  ok(unwound, "spin: the safepoint kill unwound the spinner")
  ok(bystander_ran, "spin: the other agent ran to completion")
  report("spin", spin, unwound and bystander_ran)
  -- The kill is of this scenario only. It goes by the clock, so a busy machine
  -- that stops this process for 200 ms made a spinner of the agent that waits.
  sched.spin_kill_ms = nil

  -- ---- never-answered wait --------------------------------------------------
  -- A provider call that parks on io forever. The recovery policy under test:
  -- a stalled agent is killed, and killing it cancels its in-flight call.
  lag_reset()
  local cancelled = {}
  assert(cap.register({ id = id("bench.provider"), version = "1", effect = "read",
    cancel = function(args, execution) cancelled[#cancelled + 1] = execution.reason end },
    function() while true do coroutine.yield("io", "never") end end))
  local ctx = invoke.context{ state = { mode = "auto", guards = false } }
  local policy = events.on("agent:stalled", function(_, d)
    if d.id == id("bench-waiter") then sched.kill(d.id) end
  end)
  local w0 = sched.now_ms()
  sched.add(id("bench-waiter"), coroutine.create(function() return cap.call(ctx, id("bench.provider"), "1", {}) end))
  run_until(function() return not sched.alive(id("bench-waiter")) end, 3000)
  events.off(policy)
  local stalled = saw("agent:stalled", function(d) return d.id == id("bench-waiter") end)
  ok(stalled and stalled.data.wait == "io", "never-answered: the stall names the agent and the io wait")
  timed(stalled and stalled.at - w0 <= 150 + 4 * INTERVAL + 100,
    "never-answered: reported within threshold + a sweep (took " .. tostring(stalled and math.floor(stalled.at - w0)) .. " ms)")
  local killed = saw("swarm:actor_stopped", function(d) return d.id == id("bench-waiter") and d.reason == "killed" end)
  ok(killed, "never-answered: the stalled agent was killed")
  ok(#cancelled == 1 and cancelled[1] == "killed", "never-answered: the in-flight call's cancel ran exactly once")
  report("never_answered", stalled, killed and #cancelled == 1)

  -- ---- stalled worker -------------------------------------------------------
  -- One item of a parallel map spins forever on its worker thread. The waiting
  -- agent is reported stalled on a worker wait; the map's timeout kills the
  -- spinning worker (it would otherwise hang the join forever) and returns.
  -- The timeout is the time the other two items get to finish, worker start
  -- included, so it allows for a loaded machine.
  lag_reset()
  local map_out
  sched.add(id("bench-mapper"), coroutine.create(function()
    local res, errs, got = workers.map(
      "return function(v) if v == 2 then while true do end end return v * 10 end",
      { 1, 2, 3 }, { slots = 3, timeout = 5 })
    map_out = { res = res, errs = errs, got = got }
  end))
  run_until(function() return not sched.alive(id("bench-mapper")) end, 20000)
  local wstall = saw("agent:stalled", function(d) return d.id == id("bench-mapper") end)
  ok(wstall and wstall.data.wait == "worker", "stalled-worker: the stall names the agent and the worker wait")
  ok(map_out and map_out.got == 2 and map_out.res[1] == 10 and map_out.res[3] == 30 and map_out.res[2] == nil,
    "stalled-worker: the map returned the finished items (got " .. tostring(map_out and map_out.got) .. ")")
  local wkill = saw("worker:killed")
  ok(wkill, "stalled-worker: the spinning worker was killed, and the bus shows it")
  report("stalled_worker", wstall, map_out and wkill)
  return misses
end

local misses
for k = 1, ATTEMPTS do
  misses = attempt(k)
  if #misses == 0 then break end
  for _, m in ipairs(misses) do io.write("  timing miss (attempt ", k, "): ", m, "\n") end
end
for _, m in ipairs(misses) do ok(false, m) end
if #misses == 0 then passed = passed + 1 end

bus.unsubscribe(worker_sub)
probe:stop(); probe:close()
wd.stop()
io.write(string.format("liveness_bench: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
