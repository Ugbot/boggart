-- sys_watch.lua -- file watchers on the loop (BSWARM-51, lua/watch.lua): a
-- write calls fn within 500 ms, a save by rename is seen too, a sibling file
-- is not, nothing is called after close, and a watcher does not keep the loop
-- alive on its own.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local uv = require("uv")

ok(type(sys.watch) == "function", "sys.watch exists")
if type(sys.watch) ~= "function" then
  io.write(string.format("sys_watch: %d passed, %d failed\n", passed, failed)); os.exit(1)
end
local watch = require("watch")

local dir = os.getenv("HOME") .. "/swatch-" .. tostring(os.time())
sys.mkdir_p(dir)
local target = dir .. "/presets.json"
local function w(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
w(target, "{}")

-- Turn the loop until pred() or ms pass; a referenced timer keeps it alive,
-- as the scheduler's own handles would.
local function wait_for(pred, ms)
  local t0 = uv.hrtime()
  local t = uv.new_timer()
  uv.timer_start(t, 5, 5, function() end)
  while not pred() and (uv.hrtime() - t0) / 1e6 < ms do uv.run("once") end
  uv.timer_stop(t); uv.close(t)
  return (uv.hrtime() - t0) / 1e6
end
-- Turn the loop until fn has not been called for quiet_ms. wait_for(calls > 0)
-- returns on the first call, and a loaded machine can deliver the rest of
-- that change later (a split debounce, a late kernel event); a check that
-- resets calls next must not count them as its own (BTEST-33).
local calls = 0
local function settle(quiet_ms)
  local seen, since = calls, uv.hrtime()
  wait_for(function()
    if calls ~= seen then seen, since = calls, uv.hrtime() end
    return (uv.hrtime() - since) / 1e6 >= quiet_ms
  end, 5000)
end

-- The kernel may deliver an event seconds late on a loaded machine (FSEvents
-- did: 1.9 s, BTEST-40). A bare libuv watcher on the same directory records
-- when it arrived, so the latency check times only what sys.watch adds.
local HANG_MS = 15000
local raw_at
local raw = uv.new_fs_event()
uv.fs_event_start(raw, dir, {}, function(e, fname)
  if not e and not raw_at and fname and fname:match("([^/\\]+)$") == "presets.json" then raw_at = uv.hrtime() end
end)
uv.unref(raw)

local last
local wt, err = sys.watch(target, function(p, ev) calls = calls + 1; last = { p = p, ev = ev, at = uv.hrtime() } end)
ok(wt ~= nil, "a watcher opens -- " .. tostring(err))
ok(watch.count() == 1, "one watcher open")
-- some kernels deliver the event for the creation above late; let it pass
settle(150)

-- fseventsd can lose a change outright, and then sys.watch's own stat finds it,
-- so one change is enough for fn to be called. How fast an event is passed on
-- can only be timed when there is one: change(i) is made again, a bounded number
-- of times, until the bare watcher has heard it too.
local function reported(change, need_event)
  for i = 1, need_event and 20 or 1 do
    calls, last, raw_at = 0, nil, nil
    change(i)
    wait_for(function() return calls > 0 end, HANG_MS)
    if calls == 0 or not need_event then return end
    wait_for(function() return raw_at end, 1000)
    if raw_at then return end
    settle(200)
  end
end

-- an in-place write
reported(function(i) w(target, '{"a":' .. i .. '}') end, true)
ok(calls >= 1, "a write calls fn")
local ms = last and raw_at and (last.at - raw_at) / 1e6
if ms then
  ok(ms <= 500, string.format("within 500 ms of the kernel's event (%.0f ms)", ms))
else
  io.write("note: the kernel reported none of 20 writes; the latency was not measured\n")
end
ok(last and last.p == target, "fn gets the watched path")
ok(last and type(last.ev) == "table", "and the merged events")

-- a burst of writes is debounced, not one call per kernel event
settle(200)
reported(function() for i = 1, 5 do w(target, '{"b":' .. i .. '}') end end)
settle(300)
-- (fewer calls than writes; a slow machine may split the burst in two)
ok(calls >= 1 and calls < 5, "a burst of five writes is coalesced -- got " .. calls)

-- a save by rename (temp file, then rename over): the inode changes
settle(200)
reported(function(i)
  w(target .. ".tmp", '{"c":' .. i .. '}')
  os.rename(target .. ".tmp", target)
end)
ok(calls >= 1, "a save by rename calls fn")
-- and the watch survives it
settle(200)
reported(function(i) w(target, '{"d":' .. i .. '}') end)
ok(calls >= 1, "a write after the rename still calls fn")
uv.close(raw)

-- a sibling in the same directory does not. The events are handed over here
-- rather than waited for: the kernel may lose the sibling's, and silence would
-- then prove nothing.
local quiet = dir .. "/quiet"
sys.mkdir_p(quiet)
local start, deliver = uv.fs_event_start, nil
uv.fs_event_start = function(_, _, _, cb) deliver = cb; return 0 end
local qcalls = 0
local qw = assert(sys.watch(quiet .. "/never.json", function() qcalls = qcalls + 1 end))
uv.fs_event_start = start
deliver(nil, "other.txt", { change = true })
wait_for(function() return false end, 300)
ok(qcalls == 0, "a sibling file's change does not call fn -- got " .. qcalls)
deliver(nil, "never.json", { rename = true })
wait_for(function() return qcalls > 0 end, HANG_MS)
ok(qcalls == 1, "the watched name does -- got " .. qcalls)
qw:close()

-- with no event at all, the stat finds a write, a removal and a new file, each
-- once, and says nothing while the file is left alone
local lost = quiet .. "/lost.json"
w(lost, "1")
uv.fs_event_start = function() return 0 end
local lcalls = 0
local lw = assert(sys.watch(lost, function() lcalls = lcalls + 1 end, { poll_ms = 20 }))
uv.fs_event_start = start
wait_for(function() return false end, 200)
ok(lcalls == 0, "an untouched file is not reported -- got " .. lcalls)
for i, step in ipairs({ { "write", function() w(lost, "two") end }, { "removal", function() os.remove(lost) end },
                        { "new file", function() w(lost, "3") end } }) do
  step[2]()
  wait_for(function() return lcalls >= i end, HANG_MS)
  ok(lcalls >= i, "a " .. step[1] .. " no event announced is found -- got " .. lcalls)
end
lw:close()

-- an error in fn is logged, not raised into the loop
local bad = assert(sys.watch(target, function() error("boom") end))
w(target, '{"e":1}')
wait_for(function() return false end, 300)
ok(true, "an error in fn did not escape uv.run")
bad:close()

-- close: no more calls, nothing left open
settle(200)
wt:close()
wt:close()   -- idempotent
ok(watch.count() == 0, "closed watchers are gone")
calls = 0
w(target, '{"f":1}')
wait_for(function() return false end, 300)
ok(calls == 0, "after close fn is not called")

-- an unref'd watcher does not hold the loop: uv.run with nothing else returns
-- A watcher that held the loop would keep uv.run from ever returning; an
-- unreferenced stop timer bounds that without keeping the loop up itself,
-- so the check does not depend on how fast a loaded machine gets there.
local w2 = assert(sys.watch(target, function() end))
local held = false
local guard = uv.new_timer()
uv.timer_start(guard, 5000, 0, function() held = true; uv.stop() end)
uv.unref(guard)
uv.run("default")
uv.timer_stop(guard); uv.close(guard)
ok(not held, "a watcher alone does not keep uv.run running")
w2:close()

local nw, nerr = sys.watch(dir .. "/no/such/dir/file", function() end)
ok(nw == nil and tostring(nerr):find("no such directory", 1, true), "a missing directory is nil, err")

-- drain the closes
wait_for(function() return false end, 20)
sys.rmtree(dir)
io.write(string.format("sys_watch: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
