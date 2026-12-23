-- worker_actor.lua -- actor lifecycle and the jobs pool on lworker threads
-- (BSWARM-95; src/lworker.c worker.tick/onstop, lua/workers.lua actor/jobs).
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local uv = require("uv")
local W = bog.worker

local function live_workers()
  local running = W.count()
  return running
end

-- ---- an actor starts, ticks at its rate, and stops cleanly ----
local base_running = live_workers()
local a = W.actor([[
  return {
    init = function(arg) worker.post("init:" .. tostring(arg)) end,
    tick = function(n) worker.post(n) end,
    message = function(m) worker.post("echo:" .. m) end,
    stop = function(ticks) worker.post("stopped:" .. ticks) end,
  }
]], { rate_ms = 20, arg = "hello" })
eq(a:recv(5000), "init:hello", "init ran first, with the arg")
local t0 = uv.hrtime()
eq(a:recv(5000), 1, "first tick")
-- collect tick numbers until there are eight; at 20 ms that is 160 ms, but a
-- loaded machine gave 6 in 300 (BTEST-40), so the time only bounds a hang
-- unless performance bounds are asked for
local last = 1
local perf = os.getenv("BOGGART_PERF_BOUNDS") == "1"
while (perf or last < 8) and (uv.hrtime() - t0) < (perf and 300e6 or 60e9) do
  local v = a:recv(50)
  if type(v) == "number" then last = v end
end
local elapsed_ms = (uv.hrtime() - t0) / 1e6
ok(last >= 8, "ticked repeatedly at 20 ms (" .. last .. " ticks)")
ok(last <= math.ceil(elapsed_ms / 20) + 2, "did not tick faster than its rate (" .. last .. " in " .. math.floor(elapsed_ms) .. " ms)")
a:post("ping")
local echoed = false
for _ = 1, 100 do
  local v = a:recv(50)
  if v == "echo:ping" then echoed = true; break end
end
ok(echoed, "message handler runs alongside the tick")
local sok, res = a:stop()
eq(sok, true, "stop() joins cleanly")
eq(res, "actor", "the definition source's result")
eq(a:status(), "joined", "status is joined")
-- the stop hook's post was queued before exit; drain whatever is left
local stopped_msg
while true do
  local v = a:recv(0)
  if v == nil then break end
  if type(v) == "string" and v:match("^stopped:") then stopped_msg = v end
end
ok(stopped_msg ~= nil, "stop(ticks) ran on the worker after the last tick")
eq(live_workers(), base_running, "no worker left running after stop")

-- ---- a tick that raises ends the actor with the error ----
local bad = W.actor([[ return { tick = function(n) if n == 3 then error("tick 3 broke") end end } ]],
  { rate_ms = 5 })
local deadline = uv.hrtime() + 5e9
while bad:status() == "running" and uv.hrtime() < deadline do uv.sleep(5) end
local bok, berr = bad:stop()
eq(bok, false, "a failing tick ends the actor")
ok(tostring(berr):find("tick 3 broke", 1, true) ~= nil, "with the tick's error")

-- ---- an actor with only a stop hook still lives until stopped ----
local idle = W.actor([[ return { stop = function() worker.post("bye") end } ]], { rate_ms = 10 })
uv.sleep(30)
eq(idle:status(), "running", "a handler-less actor stays up")
idle:stop()
eq(idle:recv(0), "bye", "and its stop hook runs")

-- ---- jobs: submitted work runs on the pool and reports completion ----
local pool = W.jobs({ slots = 3, label = "test jobs" })
local sq = [[ return function(x) return x * x end ]]
local jobs = {}
for i = 1, 12 do jobs[i] = pool:submit(sq, i) end
eq(pool:wait_all(10), true, "every job completed")
for i = 1, 12 do
  local jok, v = jobs[i]:result()
  if not (jok and v == i * i) then ok(false, "job " .. i .. " result") end
end
ok(true, "all twelve squares came back to the submitter")
local st = pool:stats()
eq(st.submitted, 12, "stats: submitted")
eq(st.completed, 12, "stats: completed")
eq(st.pending, 0, "stats: nothing pending")

-- a job that raises reports the error; the pool carries on
local boom = pool:submit([[ return function() error("job failed", 0) end ]])
local bj, be = pool:wait(boom, 10)
eq(bj, false, "a raising job reports failure")
eq(be, "job failed", "with its error")
local tbl = pool:submit([[ return function(t) return { sum = t.a + t.b, tag = t.tag } end ]],
  { a = 2, b = 3, tag = "x" })
local tj, tv = pool:wait(tbl, 10)
eq(tj, true, "tables cross as arguments and results")
eq(type(tv) == "table" and tv.sum, 5, "the table result")
local bad_src = pool:submit([[ return 42 ]])
local sj, se = pool:wait(bad_src, 10)
eq(sj, false, "a source that returns no function fails cleanly")
ok(tostring(se):find("must return a function", 1, true) ~= nil, "and says why")

-- jobs run in parallel: three 150 ms sleeps on three slots take well under 450 ms
local t1 = uv.hrtime()
local sl = {}
for i = 1, 3 do sl[i] = pool:submit([[ return function() require("uv").sleep(150); return true end ]]) end
pool:wait_all(10)
local par_ms = (uv.hrtime() - t1) / 1e6
ok(par_ms < 400, "three slots ran three jobs at once (" .. math.floor(par_ms) .. " ms)")

-- from a scheduler actor, waiting yields instead of blocking the loop
local sched = require("sched")
local ticks, got = 0, nil
local tm = uv.new_timer()
tm:start(5, 5, function() ticks = ticks + 1 end)
sched.drive(function()
  local j = pool:submit([[ return function() require("uv").sleep(100); return "late" end ]])
  local _, v = require("work").await(j)
  got = v
end)
tm:stop(); tm:close()
eq(got, "late", "work.await(job) on an actor returns the job's result")
ok(ticks >= 5, "the loop kept running while the actor waited (" .. ticks .. " timer ticks)")

pool:close()
eq(live_workers(), base_running, "close() stops every pool worker")

io.write(string.format("worker_actor: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
