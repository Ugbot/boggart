-- looplag.lua -- event-loop lag metrics (lua/looplag.lua, BOG-22): libuv idle
-- time, the lag probe, and blocks named by what held the loop.
local t = bog.test
local ok = t.ok
local uv = require("uv")
local ll = require("looplag")
local function spin(ms) local t = uv.hrtime(); while (uv.hrtime() - t) / 1e6 < ms do end end

t.describe("loop lag", function()
  t.before_each(function() ll._reset(); ok(ll.start(), "metrics start") end)
  -- a scheduled agent that holds the loop
  local function hold()
    local sched = require("sched")
    sched.add("blocker-7", coroutine.create(function() spin(120); return end))
    sched.run({ should_stop = function() return not sched.alive("blocker-7") end })
  end
  t.it("starts once", function()
    ok(ll.start(), "start is idempotent")
  end)
  t.it("names the agent that held the loop", function()
    hold()
    local b = ll.recent(5)
    local found
    for _, x in ipairs(b) do if x.what == "agent blocker-7" then found = x end end
    ok(found and found.ms >= 110, "a 120 ms agent step is recorded with the agent's name -- got " .. tostring(found and found.ms))
  end)
  t.it("names a slow site and leaves a fast one out", function()
    local before = #ll.recent(64)
    ll.time("fast thing", function() return 1 end)
    ok(#ll.recent(64) == before, "a fast run is not noted")
    local r = ll.time("slow paint", function(x) spin(60); return x * 2 end, 21)
    ok(r == 42, "time() returns the function's results")
    ok(ll.recent(1)[1].what == "slow paint", "a slow site is noted by name")
  end)
  t.it("is seen by the probe, with idle time and memory", function()
    local timer = uv.new_timer()
    -- a probe is due every 250 ms: whenever the hold begins, one is at least 200 ms late
    uv.timer_start(timer, 10, 0, function() spin(500) end)
    local done = false
    local t2 = uv.new_timer()
    uv.timer_start(t2, 1000, 0, function() done = true end)
    while not done do uv.run("once") end
    uv.close(timer); uv.close(t2)
    local s = ll.stats()
    ok(s.max_lag_ms >= 200, "the lag probe saw the 500 ms hold -- got " .. string.format("%.0f", s.max_lag_ms))
    ok(s.busy_pct >= 0 and s.busy_pct <= 100, "busy share is a percentage")
    ok(s.rss and s.rss > 0, "resident memory from libuv")
  end)
  t.it("is reported with the blockers and the memory", function()
    hold()
    local rep = ll.report()
    ok(rep:find("event loop:", 1, true) and rep:find("agent blocker-7", 1, true), "the report names the blockers")
    ok(rep:find("resident", 1, true) ~= nil, "and shows memory")
  end)
end)
return t.finish()
