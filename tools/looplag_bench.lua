-- tools/looplag_bench.lua -- how badly N agents stall the one Lua thread
-- (BSWARM-52). Run: boggart --eval tools/looplag_bench.lua [turns]
--
-- Every agent is a scheduler coroutine on the main loop. This drives N mock
-- children through the real scheduler (lua/sched.lua) and measures loop lag
-- with a 5 ms probe timer: how late the loop was to service it. Each child
-- runs `turns` mock turns; a turn is a 20 ms "model" wait (a uv timer, yielded
-- as "io" exactly like a streaming request) plus a JSON encode/decode of a
-- growing transcript, which is the per-turn CPU an agent really spends on the
-- loop. Four tool modes:
--   none   -- no tool call
--   inline -- one 200 ms pure-Lua CPU tool per child, on the loop (today)
--   worker -- the same tool on a worker thread (lworker.c), polled from the
--             child, i.e. what spawn-on-workers would buy
--   cpu    -- the same tool as a saved tool marked `cpu = true` (BSWARM-104),
--             called as an agent calls it: it runs on the bounded worker pool
-- Prints one row per (children, mode): p50 / p99 / max lag and wall time.
local uv = require("uv")
local json = require("json")
local sched = require("sched")

local TURNS = tonumber((boggart.args or {})[1]) or 4
local PROBE_MS = 5

local function burn(ms)
  local t0 = uv.hrtime()
  local x = 0
  while (uv.hrtime() - t0) < ms * 1e6 do
    for i = 1, 1000 do x = x + i % 7 end
  end
  return x
end

local function io_wait(ms)
  local req = { done = false }
  local t = uv.new_timer()
  t:start(ms, 0, function() req.done = true; t:close() end)
  while not req.done do coroutine.yield("io", req) end
end

local WORKER_TOOL = [[
  local uv = require("uv")
  local t0 = uv.hrtime(); local x = 0
  while (uv.hrtime() - t0) < 200e6 do for i = 1, 1000 do x = x + i % 7 end end
  return tostring(x)
]]

-- os.clock is what a tool's sandbox has; the worker computes and nothing else
local flagged = bog.tools.register_body("_bench_burn", "burns 200 ms of CPU", nil, [[
  local t0, x = os.clock(), 0
  while os.clock() - t0 < 0.2 do for i = 1, 1000 do x = x + i % 7 end end
  return tostring(x)
]], "session")
flagged.cpu = true

local function tool(mode)
  if mode == "inline" then burn(200)
  elseif mode == "cpu" then
    local r = bog.tools.run("_bench_burn", {})
    assert(tonumber(r), r)
  elseif mode == "worker" then
    local h = worker.spawn(WORKER_TOOL)
    while worker.status(h) == "running" or worker.status(h) == "starting" do
      io_wait(5)
    end
    worker.join(h)
  end
end

local function child(mode)
  return coroutine.create(function()
    local transcript = {}
    for turn = 1, TURNS do
      io_wait(20)
      transcript[#transcript + 1] = { role = "assistant", content = string.rep("tok ", 400) }
      json.decode(json.encode(transcript))
      if turn == 2 then tool(mode) end
    end
  end)
end

local function pct(sorted, p)
  if #sorted == 0 then return 0 end
  return sorted[math.max(1, math.ceil(#sorted * p))]
end

local function run(n, mode)
  local lags = {}
  local last = uv.hrtime()
  local probe = uv.new_timer()
  probe:start(PROBE_MS, PROBE_MS, function()
    local now = uv.hrtime()
    lags[#lags + 1] = math.max(0, (now - last) / 1e6 - PROBE_MS)
    last = now
  end)
  local t0 = uv.hrtime()
  for i = 1, n do sched.add("bench:" .. mode .. ":" .. n .. ":" .. i, child(mode)) end
  sched.run()
  local wall = (uv.hrtime() - t0) / 1e6
  probe:stop(); probe:close()
  table.sort(lags)
  return pct(lags, 0.5), pct(lags, 0.99), lags[#lags] or 0, wall, #lags
end

io.write(string.format("turns/child=%d probe=%dms\n", TURNS, PROBE_MS))
io.write(string.format("%-8s %-7s %9s %9s %9s %10s %7s\n",
  "children", "tool", "p50_ms", "p99_ms", "max_ms", "wall_ms", "probes"))
local cpu = require("execpool").stats().cpu
io.write(string.format("cpu pool: %d slots\n", cpu.slots))
for _, n in ipairs({ 1, 8, 32 }) do
  for _, mode in ipairs({ "none", "inline", "worker", "cpu" }) do
    local p50, p99, mx, wall, np = run(n, mode)
    io.write(string.format("%-8d %-7s %9.1f %9.1f %9.1f %10.0f %7d\n", n, mode, p50, p99, mx, wall, np))
    io.flush()
  end
end
return 0
