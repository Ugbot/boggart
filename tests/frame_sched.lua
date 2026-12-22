-- frame_sched.lua -- frame scheduling on uv_check (src/lframe.c, BSWARM-96).
--
-- Any number of frame requests in one loop iteration become one render, run
-- after that iteration's callbacks; with nothing requested no frame handle is
-- active, so an idle loop is not woken for frames.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local uv = require("uv")
local frame = require("frame")

-- ---- many requests in one iteration: one render, after the callbacks ----
local renders, seen = 0, {}
local state = 0
local f = frame.new(function() renders = renders + 1; seen[#seen + 1] = state end)
local t = uv.new_timer()
t:start(1, 0, function()
  for i = 1, 50 do state = i; f:request() end
end)
uv.run("default") -- returns once nothing is active: the frame handles stopped too
eq(renders, 1, "fifty requests in one callback painted once")
eq(seen[1], 50, "the paint saw the state after every callback had run")
eq(f:stats().requests, 50, "every request was counted")
eq(f:stats().active, false, "after painting, no frame handle is active")
t:close()

-- ---- requests in separate iterations: one render each ----
renders = 0
local n = 0
t = uv.new_timer()
t:start(1, 2, function()
  n = n + 1
  f:request(); f:request()
  if n == 3 then t:stop() end
end)
uv.run("default")
eq(renders, 3, "three iterations with requests painted three times")
t:close()

-- ---- a request made outside any callback paints on the next turn ----
renders = 0
f:request()
uv.run("once") -- must not block waiting for some unrelated event
eq(renders, 1, "a request between turns paints in the next uv.run('once')")

-- ---- idle: no requests, no frame wakeups ----
local checks0 = f:stats().checks
local ticks = 0
t = uv.new_timer()
t:start(5, 5, function() ticks = ticks + 1; if ticks == 20 then t:stop() end end)
uv.run("default")
t:close()
eq(f:stats().checks, checks0, "a clean scheduler ran no check callbacks over 20 loop wakeups")
eq(renders, 1, "and painted nothing")
-- nothing of ours keeps the loop alive: run('nowait') has no work to do
eq(uv.run("nowait"), false, "an idle frame scheduler holds no active handle")

-- ---- min_ms throttles without spinning ----
local g_times = {}
local g = frame.new(function() g_times[#g_times + 1] = uv.now() end, 40)
g:request(); uv.run("once")
g:request()
local before = g:stats().checks
uv.run("default") -- the throttle timer is the only thing alive; it wakes once
eq(#g_times, 2, "the throttled second request still painted")
ok(g_times[2] - g_times[1] >= 38, "but not before min_ms had passed (" .. (g_times[2] - g_times[1]) .. " ms)")
ok(g:stats().checks - before <= 3, "waiting out the interval did not spin the loop ("
  .. (g:stats().checks - before) .. " checks)")
g:close()

-- ---- a failing render is reported, not raised through the loop ----
local h = frame.new(function() error("paint broke") end)
h:request()
local rok = pcall(uv.run, "once")
eq(rok, true, "a render error does not unwind the loop's caller")
eq(h:stats().renders, 1, "the render ran")
h:close()
local cok = pcall(h.request, h)
eq(cok, false, "a closed scheduler refuses requests")

f:close()
io.write(string.format("frame_sched: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
