-- codemode_floor.lua -- the safety floor under model-written Lua (generated
-- tool bodies and the `lua` tool): a budget abort cannot be caught and
-- swallowed by the program it stops (BBONE-117), and every program runs under a
-- running-time deadline by default that a caller can shorten but not remove
-- (BBONE-118).
local tools = require("tools")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- A body compiled into the same sandbox generated tools get.
local function sandboxed(body) return tools.build_def("_floor", "floor probe", nil, body).run end
local SMALL = { instructions = 2e6, check_every = 10000 }

-- ---- BBONE-117: an abort survives every catch point ------------------------
-- Each body catches the abort a bounded number of times, then reports that it
-- escaped. Without the floor the catch works and the body returns "escaped".
local escapes = {
  pcall = [[
    for _ = 1, 50 do pcall(function() while true do end end) end
    return "escaped" ]],
  xpcall = [[
    for _ = 1, 50 do
      xpcall(function() while true do end end, function() return "handled" end)
    end
    return "escaped" ]],
  ["xpcall handler that loops"] = [[
    for _ = 1, 50 do
      xpcall(function() error("x") end, function() while true do end end)
    end
    return "escaped" ]],
  ["coroutine.resume"] = [[
    for _ = 1, 50 do
      coroutine.resume(coroutine.create(function() while true do end end))
    end
    return "escaped" ]],
  ["coroutine.wrap under pcall"] = [[
    for _ = 1, 50 do pcall(coroutine.wrap(function() while true do end end)) end
    return "escaped" ]],
  ["nested pcall"] = [[
    for _ = 1, 50 do pcall(pcall, function() while true do end end) end
    return "escaped" ]],
}
for name, body in pairs(escapes) do
  local okc, msg, kind = tools.bounded_call(sandboxed(body), SMALL, {})
  ok(not okc and kind == tools.ERR.timeout,
     name .. " cannot swallow the instruction budget: " .. tostring(okc) .. " " .. tostring(msg))
end

-- The `lua` tool has its own budget; the same catch must fail there.
do
  local r = tools.run("lua", { code = [[
    for _ = 1, 3 do pcall(function() while true do end end) end
    return "escaped" ]] })
  ok(r:find("budget", 1, true) and not r:find("escaped", 1, true),
     "lua tool: pcall cannot swallow the instruction budget: " .. r)
end

-- Ordinary errors are still catchable, with xpcall's handler still applied.
do
  local okc, a, b = tools.bounded_call(sandboxed([[
    local p1, e1 = pcall(error, "plain")
    local p2, e2 = xpcall(function() error("deep", 0) end, function(e) return "h:" .. e end)
    return tostring(p1) .. e1, tostring(p2) .. e2 ]]), SMALL, {})
  ok(okc and a == "falseplain" and b == "falseh:deep", "ordinary errors stay catchable: " .. tostring(a) .. " " .. tostring(b))
end

-- ---- BBONE-118: a default deadline ------------------------------------------
-- Native calls are a few instructions each, so a program can chain long ones
-- far past any sensible time while staying under the instruction cap.
local SLOW = [[
  local s = string.rep("x", 1024 * 1024)
  for _ = 1, 200000 do s:find("y", 1, true) end
  return "finished" ]]
do
  local saved = tools.LIMITS.wall_ms
  ok(type(saved) == "number" and saved > 0, "a default deadline is configured")
  tools.LIMITS.wall_ms = 100
  local t0 = uv.hrtime()
  local okc, msg, kind = tools.bounded_call(sandboxed(SLOW), { instructions = 1e12, check_every = 1000 }, {})
  local ms = (uv.hrtime() - t0) / 1e6
  ok(not okc and kind == tools.ERR.timeout and tostring(msg):find("deadline", 1, true),
     "generated body stops at the default deadline: " .. tostring(msg))
  ok(ms < 5000, "and promptly: " .. ms .. " ms")

  -- The pcall floor covers the deadline too.
  okc, msg, kind = tools.bounded_call(sandboxed("for _=1,50 do pcall(function() " .. SLOW .. " end) end return 'escaped'"),
    { instructions = 1e12, check_every = 1000 }, {})
  ok(not okc and kind == tools.ERR.timeout, "pcall cannot swallow the deadline: " .. tostring(msg))
  tools.LIMITS.wall_ms = saved
end

-- The lua tool: a requested timeout shortens the deadline, never lengthens it.
do
  local cap = tools.LIMITS.wall_ms
  ok(tools.deadline_ms(50) == 50, "a shorter request is honoured")
  ok(tools.deadline_ms(cap * 10) == cap, "a longer request is capped at the default")
  ok(tools.deadline_ms(0) == cap and tools.deadline_ms(-1) == cap and tools.deadline_ms("off") == cap
     and tools.deadline_ms(0/0) == cap and tools.deadline_ms(math.huge) == cap,
     "no argument removes the deadline")
  local r = tools.run("lua", { code = SLOW, timeout_ms = 100 })
  ok(r:find("[timeout]", 1, true) and r:find("deadline", 1, true), "lua tool honours timeout_ms: " .. r)
  local saved = tools.LIMITS.wall_ms
  tools.LIMITS.wall_ms = 100
  r = tools.run("lua", { code = SLOW, timeout_ms = 1e9 })
  ok(r:find("deadline", 1, true) ~= nil, "lua tool: timeout_ms cannot extend the default: " .. r)
  tools.LIMITS.wall_ms = saved
  -- 10 s, not 1: the run includes starting an exec worker, which a loaded
  -- machine can delay past a second; 6*7 itself takes microseconds.
  local quick = tools.run("lua", { code = "return 6*7", timeout_ms = 10000 })
  ok(quick == "42", "a quick program is unaffected: " .. quick)
end

-- Time spent yielded (waiting on host work) does not count against it. The
-- body runs ~20k additions against a 1 s deadline, the host holds it for 1.5 s:
-- only the yielded time can cross the deadline, and a preempted slice cannot
-- (a 50 ms deadline was crossed by descheduling alone under ctest -j8).
do
  local co = coroutine.create(function()
    return tools.bounded_call(sandboxed([[
      coroutine.yield("pause")
      local x = 0
      for i = 1, 20000 do x = x + i end
      return "done" ]]), { wall_ms = 1000, check_every = 1000 }, {})
  end)
  local r1, v1 = coroutine.resume(co)
  ok(r1 and v1 == "pause", "body yields out of the bounded call")
  uv.sleep(1500)  -- the host is busy elsewhere for 1.5 s
  local r2, okc, v2 = coroutine.resume(co)
  ok(r2 and okc == true and v2 == "done", "yielded time is not charged to the deadline: " .. tostring(v2))
end

io.write(string.format("codemode_floor: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
