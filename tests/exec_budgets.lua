-- exec_budgets.lua -- the per-run budgets on tools.call from model-written Lua
-- (generated tool bodies and the `lua` tool), BBONE-121: a cap on calls in
-- flight at once (fan-out), a cap on calls in all, and byte budgets on what one
-- call and all calls together hand back into the program.
local tools = require("tools")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local function sandboxed(body) return tools.build_def("_budget", "budget probe", nil, body).run end
local function bounded(body, limits)
  local r = table.pack(tools.bounded_call(sandboxed(body), limits, {}))
  return table.unpack(r, 1, r.n)
end

-- A tool that parks mid-call, as one waiting on a process does: the program
-- gets control back with the call still in flight.
tools.register("_park", { description = "parks once", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function() coroutine.yield("parked"); return "woke" end })
tools.register("_bytes", { description = "returns n bytes", effect = "pure",
  input_schema = { type = "object", properties = { n = { type = "integer" } } },
  run = function(a) return string.rep("b", a.n) end })
local made = 0
tools.register("_count", { description = "counts calls", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function() made = made + 1; return "ok" end })

-- Start 40 parked calls at once, then let them all finish. Reports how many
-- were admitted, how many refused, and that every admitted one completed.
local FAN = [[
  local cos, parked, refused, woke = {}, 0, 0, 0
  for i = 1, 40 do
    local co = coroutine.create(function() return tools.call("_park", {}) end)
    local _, r = coroutine.resume(co)
    if coroutine.status(co) == "suspended" then parked = parked + 1; cos[#cos + 1] = co
    elseif tostring(r):find("fan-out cap", 1, true) then refused = refused + 1 end
  end
  for _, co in ipairs(cos) do
    local _, r = coroutine.resume(co)
    if r == "woke" then woke = woke + 1 end
  end
  -- every slot is free again: a further call goes through
  local after = tools.call("_count", {})
  return parked .. "/" .. refused .. "/" .. woke .. "/" .. after ]]

do
  ok(tools.LIMITS.fanout == 32, "default fan-out cap is 32")
  local okc, r = bounded(FAN)
  ok(okc and r == "32/8/32/ok", "fan-out is capped at 32 in flight, slots come back: " .. tostring(r))
  okc, r = bounded(FAN, { fanout = 4 })
  ok(okc and r == "4/36/4/ok", "a lower cap is honoured: " .. tostring(r))
end

-- The cap is the run's, not the coroutine's: nested coroutines share it.
do
  local okc, r = bounded([[
    local inner
    local outer = coroutine.create(function()
      inner = coroutine.create(function() return tools.call("_park", {}) end)
      coroutine.resume(inner)
      return tools.call("_park", {})
    end)
    coroutine.resume(outer)
    return tools.call("_count", {}) ]], { fanout = 2 })
  ok(okc and tostring(r):find("fan-out cap", 1, true), "nested coroutines charge the same run: " .. tostring(r))
end

-- A slot held by a parked call is released when the program abandons it: the
-- next run starts with a clean budget.
do
  local okc, r = bounded([[
    for i = 1, 3 do coroutine.resume(coroutine.create(function() return tools.call("_park", {}) end)) end
    return "left parked" ]], { fanout = 3 })
  ok(okc and r == "left parked", "a run may end with calls parked")
  okc, r = bounded([[ return tools.call("_count", {}) ]], { fanout = 3 })
  ok(okc and r == "ok", "the next run is not charged for them: " .. tostring(r))
end

-- Calls in all.
do
  made = 0
  local okc, r = bounded([[
    local last
    for i = 1, 20 do last = tools.call("_count", {}) end
    return last ]], { calls = 5 })
  ok(okc and tostring(r):find("tools.call cap", 1, true), "calls in all are capped: " .. tostring(r))
  ok(made == 5, "and the refused calls were never made: " .. made)
end

-- Bytes per crossing: an oversized result is refused, not handed in.
do
  local okc, r = bounded([[ return tools.call("_bytes", { n = 5000 }) ]], { crossing_bytes = 4096 })
  ok(okc and tostring(r):find("[result_too_large]", 1, true) and #r < 4096,
     "one result over the per-call byte budget is refused: " .. tostring(r):sub(1, 120))
  okc, r = bounded([[ return #tools.call("_bytes", { n = 4096 }) ]], { crossing_bytes = 4096 })
  ok(okc and r == 4096, "a result at the bound passes whole: " .. tostring(r))
end

-- Bytes in all: once spent, further calls are refused before they run.
do
  made = 0
  local okc, r = bounded([[
    local got = 0
    for i = 1, 10 do
      local s = tools.call("_bytes", { n = 3000 })
      if s:find("^Tool error") then return got .. "|" .. s .. "|" .. tools.call("_count", {}) end
      got = got + #s
    end
    return got ]], { total_bytes = 10000 })
  ok(okc and tostring(r):match("^9000|") and tostring(r):find("budget for tool results", 1, true),
     "results in all are capped at the run's budget: " .. tostring(r):sub(1, 160))
  ok(tostring(r):find("its whole budget", 1, true) and made == 0,
     "and once spent, later calls are refused without running: " .. tostring(r):sub(-120))
end

-- The `lua` tool runs under the same budgets.
do
  local saved = tools.LIMITS.fanout
  tools.LIMITS.fanout = 2
  local r = tools.run("lua", { code = [[
    local n = 0
    for i = 1, 5 do
      local co = coroutine.create(function() return tools.call("_park", {}) end)
      coroutine.resume(co)
      if coroutine.status(co) == "suspended" then n = n + 1 end
    end
    return n ]] })
  tools.LIMITS.fanout = saved
  ok(r == "2", "lua tool: fan-out capped: " .. tostring(r))
end

-- Trusted callers outside any run are untouched.
do
  local saved = tools.LIMITS.crossing_bytes
  tools.LIMITS.crossing_bytes = 10
  local r = tools.run("_bytes", { n = 100 })
  tools.LIMITS.crossing_bytes = saved
  ok(r == string.rep("b", 100), "host tools.run is not budgeted")
end

io.write(string.format("exec_budgets: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
