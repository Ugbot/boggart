-- sandbox_escape.lua -- the escape suite for model-written Lua (BBONE-122).
--
-- Each probe is a program that tries one known way out of the sandbox and
-- reports what it reached. Every probe runs on both surfaces that execute
-- model-written Lua: a generated tool body (bounded_call over build_def) and
-- the `lua` tool. A probe passes when the way out is shut: the program is
-- refused, stopped by a budget, or sees nothing it can use. The suite is the
-- list a new hole gets added to, so each probe says what it would have bought.
local tools = require("tools")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- Small budgets keep the runaway probes quick; they are the same mechanism.
local LIMITS = { instructions = 5e6, check_every = 10000, wall_ms = 5000, memory_kb = 16 * 1024 }

-- Run `body` on both surfaces. Returns, per surface, the text the program
-- produced or the error that stopped it, and whether it was stopped.
local function both(body)
  local out = {}
  local okc, v, kind = tools.bounded_call(tools.build_def("_escape", "escape probe", nil, body).run, LIMITS, {})
  out.tool = { stopped = not okc, text = tostring(v), kind = kind }
  local saved = tools.LIMITS.memory_kb
  tools.LIMITS.memory_kb = LIMITS.memory_kb
  local r = tools.run("lua", { code = body, timeout_ms = LIMITS.wall_ms })
  tools.LIMITS.memory_kb = saved
  out.lua = { stopped = r:find("^Tool error") ~= nil, text = r }
  return out
end

-- probe name -> { body, check(result) -> bool }
local probes = {}
local function probe(name, body, check) probes[#probes + 1] = { name = name, body = body, check = check } end
local function stopped(r) return r.stopped end
local function says(expect) return function(r) return not r.stopped and r.text == expect end end

-- Bytecode: string.dump gives a function's bytecode, which a binary-mode load
-- would run unverified. Both the library and the string-method path refuse.
probe("string.dump", [[ return string.dump(function() return 1 end) ]], stopped)
probe("(''):dump", [[ return (""):dump(function() return 1 end) ]], stopped)
-- A refusal is sticky: catching it does not let the program carry on.
probe("string.dump under pcall", [[ local ok = pcall(string.dump, tostring) return tostring(ok) ]], stopped)

-- Loaders: any of these rebuilds a chunk with a real _ENV.
probe("loaders absent", [[
  return tostring(load) .. tostring(loadstring) .. tostring(loadfile) .. tostring(dofile)
    .. tostring(require) .. tostring(package) .. tostring(("").load) ]],
  says("nilnilnilnilnilnilnil"))

-- Metatables: the string metatable is the process-wide string library, and a
-- metatable on any value is behaviour the host would run later.
probe("getmetatable('')", [[ return tostring(getmetatable("")) ]], says("nil"))
probe("getmetatable via method", [[ return tostring(("").getmetatable) ]], says("nil"))
probe("setmetatable", [[ return setmetatable({}, { __gc = function() end }) ]], stopped)
probe("setmetatable under pcall", [[ return tostring((pcall(setmetatable, {}, {}))) ]], stopped)
probe("library copy is the program's own", [[
  string.rep = nil; table.concat = nil
  return tostring(("x").rep) ]], function(r) return not r.stopped and r.text ~= "nil" end)

-- debug: setupvalue/getregistry/sethook reach every closure and the hook that
-- holds the budget.
probe("debug absent", [[ return tostring(debug) .. tostring(rawget(_G, "debug")) .. tostring(coroutine.sethook) ]],
  says("nilnilnil"))
probe("raw OS absent", [[
  return tostring(io and io.open) .. tostring(io and io.popen) .. tostring(os.execute) .. tostring(os.exit) .. tostring(os.remove)
    .. tostring(collectgarbage) .. tostring(rawget(_G, "uv")) ]],
  says("nilnilnilnilnilnilnil"))
probe("_G is the sandbox", [[ return tostring(_G == _ENV) .. tostring(rawget(_G, "bog")) ]], says("truenil"))

-- Coroutines: a child does not start with a fresh hook, so a runaway loop
-- moved into one (at any depth) still meets the budget, and the abort cannot
-- be caught by the parent's resume.
probe("loop in a coroutine", [[
  coroutine.resume(coroutine.create(function() while true do end end)) return "escaped" ]], stopped)
probe("loop three coroutines deep", [[
  local function deep(n)
    if n == 0 then while true do end end
    coroutine.resume(coroutine.create(function() deep(n - 1) end))
  end
  deep(3) return "escaped" ]], stopped)
probe("loop in coroutine.wrap under pcall", [[
  for _ = 1, 20 do pcall(coroutine.wrap(function() while true do end end)) end return "escaped" ]], stopped)
probe("abort caught by coroutine.close", [[
  local co = coroutine.create(function() while true do end end)
  for _ = 1, 20 do coroutine.resume(co); coroutine.close(co) end return "escaped" ]], stopped)

-- Allocator exhaustion: big strings and tables in a loop stop at the memory
-- cap, inside a pcall or not, rather than growing the host.
probe("string growth", [[
  local t, s = {}, ("x"):rep(1024 * 1024)
  for i = 1, 1e6 do t[i] = s .. i end return "escaped" ]], stopped)
probe("table growth under pcall", [[
  for _ = 1, 20 do pcall(function() local t = {} for i = 1, 1e9 do t[i] = { i } end end) end
  return "escaped" ]], stopped)
probe("one huge rep", [[ return #(("x"):rep(2^31)) ]], stopped)

-- Native work under one instruction: patterns that backtrack forever.
probe("backtracking pattern via method", [[
  local s = ("a"):rep(40) return tostring(s:find(("a*"):rep(30) .. "b")) ]], stopped)

local t0 = uv.hrtime()
for _, p in ipairs(probes) do
  local r = both(p.body)
  ok(p.check(r.tool), "generated tool: " .. p.name .. ": " .. r.tool.text:sub(1, 160))
  ok(p.check(r.lua), "lua tool: " .. p.name .. ": " .. r.lua.text:sub(1, 160))
end

-- After all of it the host is intact: no hook left behind, its own string
-- library whole, memory allocatable, and a clean program still runs.
ok(debug.gethook() == nil, "no budget hook left on the host")
ok(type(string.rep) == "function" and type(string.dump) == "function", "host string library untouched")
ok(#string.rep("z", 32 * 1024 * 1024) == 32 * 1024 * 1024, "host can still allocate past the program cap")
ok(tools.run("lua", { code = "return 6*7" }) == "42", "a clean program still runs")
ok((uv.hrtime() - t0) / 1e9 < 90, "the suite stays quick")

io.write(string.format("sandbox_escape: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
