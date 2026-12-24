-- watchdog_liveness.lua -- BSWARM-70: the watchdog names a stalled wait and a
-- CPU spin, not only the think:output stall (lua/watchdog.lua, lua/sched.lua).
--
-- Each case runs real actors on the real scheduler with thresholds shrunk to
-- tens of milliseconds, and asserts on the agent:stalled / agent:spin events:
-- the report must name the agent and the wait kind, arrive within threshold
-- plus one sweep, and never fire for an agent that is making progress.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local uv = require("uv")
local sched = require("sched")
bog.sched = bog.sched or sched
local wd = require("watchdog")
local events = bog.events or require("events")

local INTERVAL = 20
wd.wait_ms = { latch = 100, worker = 100, io = 100, proc = 100 }
wd.spin_ms, wd.spin_kill_ms = 80, 250
wd.start(INTERVAL)

local seen = {}
events.on("agent:stalled", function(_, d) seen[#seen + 1] = { kind = "stall", id = d.id, wait = d.wait, ms = d.ms, at = sched.now_ms() } end)
events.on("agent:spin", function(_, d) seen[#seen + 1] = { kind = "spin", id = d.id, ms = d.ms, live = d.live, at = sched.now_ms() } end)
local function find(kind, id)
  for _, r in ipairs(seen) do if r.kind == kind and r.id == id then return r end end
end
local stopped = {}
events.on("swarm:actor_stopped", function(_, d) stopped[d.id] = d end)

-- Drive the scheduler until pred() or a wall-clock cap.
local function run_until(pred, cap_ms)
  local t0 = sched.now_ms()
  sched.run({ should_stop = function() return pred() or sched.now_ms() - t0 > cap_ms end })
end

-- A loaded machine can hold the whole process off the CPU for longer than any
-- bound here (263 ms, seen in a gate). A latency check therefore repeats its
-- case until one run is prompt: a watchdog that is always late still fails.
local TRIES = 20

-- 1. a latch nobody will ever signal
local r, took
for i = 1, TRIES do
  local id = "latch-agent-" .. i
  local t0 = sched.now_ms()
  sched.add(id, coroutine.create(function()
    local latch = { decision = nil }
    while latch.decision == nil do coroutine.yield("block", latch) end
  end))
  run_until(function() return find("stall", id) end, 10000)
  sched.kill(id)
  r = find("stall", id)
  took = r and r.at - t0
  if not r or r.wait ~= "latch" or took <= 100 + 4 * INTERVAL + 100 then break end
end
ok(r and r.wait == "latch", "a never-signalled latch is reported as a latch wait")
ok(took and took <= 100 + 4 * INTERVAL + 100, "reported within threshold + a sweep (took " .. tostring(took and math.floor(took)) .. " ms)")

-- reported once per wait, not every sweep
local n = #seen
sched.add("latch-two", coroutine.create(function()
  local latch = { decision = nil }
  while latch.decision == nil do coroutine.yield("block", latch) end
end))
run_until(function() return false end, 400)
local count = 0
for _, x in ipairs(seen) do if x.id == "latch-two" then count = count + 1 end end
ok(count == 1, "one report per stalled wait (got " .. count .. ")")
sched.kill("latch-two")

-- 2. an IO request that never answers, and one that streams for longer than
-- the threshold but calls sched.progress on each chunk
-- The io threshold is wider here: the stream's progress is wall-clock, and a
-- loaded machine can hold the whole process off the CPU for hundreds of ms
-- between two chunks. The stream still outlasts the threshold, so a stream
-- judged without its progress would be reported.
wd.wait_ms.io = 1000
local streaming_done = false
sched.add("silent-io", coroutine.create(function() while true do coroutine.yield("io", "req") end end))
sched.add("streaming-io", coroutine.create(function()
  local t = sched.now_ms()
  local last = t
  while sched.now_ms() - t < 1400 do
    if sched.now_ms() - last >= 25 then last = sched.now_ms(); sched.progress() end
    coroutine.yield("io", "stream")
  end
  streaming_done = true
end))
run_until(function() return streaming_done and find("stall", "silent-io") end, 15000)
r = find("stall", "silent-io")
ok(r and r.wait == "io", "a never-answered io wait is reported as io")
ok(streaming_done and not find("stall", "streaming-io"), "a stream that keeps making progress is not reported")
sched.kill("silent-io")
wd.wait_ms.io = 100

-- 3. a person's decision is not a stall
sched.add("asks-human", coroutine.create(function()
  local rec = { decision = nil, wait_kind = "decision" }
  while rec.decision == nil do coroutine.yield("block", rec) end
end))
run_until(function() return false end, 300)
ok(not find("stall", "asks-human"), "a wait on a person's decision is never reported")
sched.kill("asks-human")

-- 4. a parent parked on its working children is not the stall
sched.add("parent", coroutine.create(function()
  local latch, alive = { decision = nil }, 1
  sched.add("child", coroutine.create(function()
    local t = sched.now_ms()
    while sched.now_ms() - t < 300 do coroutine.yield() end
    alive = 0; latch.decision = true
  end))
  while alive > 0 do coroutine.yield("block", latch) end
end))
run_until(function() return not sched.alive("parent") end, 2000)
ok(not sched.alive("parent") and not find("stall", "parent"), "a parent waiting on a busy child is not reported")

-- ... nor is a parent whose latch is already answered but not yet resumed:
-- the child that answered it has exited, so no descendant covers it, and a
-- sweep can land in that gap. Driven by hand so the gap is certain.
local answered_latch = { decision = nil }
sched.add("answered", coroutine.create(function()
  while answered_latch.decision == nil do coroutine.yield("block", answered_latch) end
end))
sched.resume_ready()
local ans = sched.by_id["answered"]
ok(ans and ans.status == "blocked", "the answered-latch agent is parked on its latch")
answered_latch.decision = true
if ans then ans.wait_since = sched.now_ms() - 10 * wd.wait_ms.latch end
wd.check_waits()
ok(not find("stall", "answered"), "a latch that holds its decision is not reported before the resume")
sched.kill("answered")

-- 5. a CPU spin in Lua: reported from inside the spin, then unwound. The
-- report comes first and on its own: with the kill out of reach, an agent that
-- spins until it is reported gets to finish.
wd.spin_kill_ms = 60000; wd.arm_spin()
local rid
for i = 1, TRIES do
  rid = "reported-" .. i
  sched.add(rid, coroutine.create(function()
    local t = sched.now_ms()
    while not find("spin", rid) and sched.now_ms() - t < 10000 do end
  end))
  run_until(function() return not sched.alive(rid) end, 20000)
  r = find("spin", rid)
  if not (r and r.live) or r.ms < 250 then break end
end
ok(r and r.live == true and r.ms >= 80 and r.ms < 250,
  "spin reported soon past spin_ms, from inside the spin (" .. tostring(r and math.floor(r.ms)) .. " ms)")
ok(stopped[rid] and stopped[rid].reason ~= "crashed", "a report alone does not end the agent")
wd.spin_kill_ms = 250; wd.arm_spin()
local function spin_forever() local x = 0; while true do x = x + 1 end end
local bystander_ran = false
sched.add("spinner", coroutine.create(spin_forever))
sched.add("bystander", coroutine.create(function() coroutine.yield(); bystander_ran = true end))
run_until(function() return not sched.alive("spinner") and not sched.alive("bystander") end, 15000)
r = find("spin", "spinner")
ok(r and r.live == true, "a spinning agent is reported while it spins")
ok(stopped.spinner and stopped.spinner.reason == "crashed" and tostring(stopped.spinner.detail):find("spinning", 1, true),
  "past spin_kill_ms the spinner is unwound with a watchdog reason (" .. tostring(stopped.spinner and stopped.spinner.detail) .. ")")
ok(bystander_ran, "the other agent runs once the spinner is gone")

-- normal think: many short resumes never add up to a spin. spin_ms is wider
-- here for the same reason: one 5 ms resume preempted on a loaded machine
-- reads as a long one on the wall clock. 1.4 s of resumes still outlasts
-- it, so resumes that were summed would be reported.
wd.spin_ms = 1000; wd.arm_spin()
sched.add("thinker", coroutine.create(function()
  local t = sched.now_ms()
  while sched.now_ms() - t < 1400 do
    local u = sched.now_ms(); while sched.now_ms() - u < 5 do end
    coroutine.yield()
  end
end))
run_until(function() return not sched.alive("thinker") end, 15000)
ok(not find("spin", "thinker"), "short resumes are not reported as a spin")
wd.spin_ms = 80

-- a spin the watchdog did not kill is still reported once it returns
wd.spin_kill_ms = nil; wd.arm_spin()
sched.add("c-spinner", coroutine.create(function() uv.sleep(120) end))
run_until(function() return not sched.alive("c-spinner") end, 2000)
r = find("spin", "c-spinner")
ok(r and r.live == false and r.ms >= 80, "a block the probe cannot see (C) is reported after it returns")

wd.stop()
ok(sched.spin_ms == nil and sched.on_spin == nil, "stop disarms the spin probe")
io.write(string.format("watchdog_liveness: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
