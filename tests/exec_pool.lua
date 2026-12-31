-- exec_pool.lua -- code-mode programs run in pooled `boggart exec-worker`
-- children, not in the server (BBONE-120, lua/execpool.lua).
--
--   wire      frames round-trip Lua data; a broken or lying frame is refused
--   child     a program runs in another process, and its tool calls are
--             answered (and admitted) in this one
--   spin      a program spinning in the worker does not hold this process:
--             another run finishes meanwhile, and the deadline kills the
--             spinning worker (in-process, the spin held the loop)
--   floor     the code-mode floor and the run budgets hold for a pooled
--             program, enforced here (the worker's own budget is not trusted)
--   wait      time the program spends waiting on a tool call here is not
--             charged to its running-time deadline in the worker
--   crash     a worker that dies mid-run fails that run with a typed error;
--             the pool replaces it and the next run works
--   reuse     a worker that finished cleanly serves the next run
--   nested    tools.call('lua') from a pooled program runs pooled too
--   at once   two runs started together on an empty pool each get a worker
--   parent    a worker whose parent goes away (stdin EOF) exits
local json = require("json")
local uv = require("uv")
local S = require("mcpserve")
local tools = require("tools")
local wire = require("execwire")
local pool = require("execpool")
local mcpcode = require("mcpcode")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local function alive(pid)
  local okk = uv.kill(pid, 0)
  return okk == 0 or okk == true
end

-- wire ------------------------------------------------------------------------
do
  local v = { n = 3, 1, "two", { deep = { 1.5, false } }, ["k"] = json.null, e = json.array,
              bytes = "\0\255\n", big = math.maxinteger }
  local back = wire.decode(wire.encode(v))
  eq(back.n, 3, "wire: integer field")
  eq(math.type(back.big), "integer", "wire: integers stay integers")
  eq(back.big, math.maxinteger, "wire: maxinteger round-trips")
  eq(back[2], "two", "wire: array part")
  eq(back[3].deep[1], 1.5, "wire: float")
  eq(back[3].deep[2], false, "wire: false")
  eq(back.k, json.null, "wire: json.null crosses as itself")
  eq(back.e, json.array, "wire: json.array crosses as itself")
  eq(back.bytes, "\0\255\n", "wire: strings are bytes")
  ok(not pcall(wire.encode, { f = print }), "wire: a function is refused")
  local cyc = {}; cyc.self = cyc
  ok(not pcall(wire.encode, cyc), "wire: a cycle is refused")
  local f = wire.frame({ t = "x" })
  local msg, rest = wire.take(f .. "tail")
  eq(msg and msg.t, "x", "wire: take pops one frame")
  eq(rest, "tail", "wire: and leaves the rest")
  local partial, buf = wire.take(f:sub(1, 5))
  ok(partial == nil and buf == f:sub(1, 5), "wire: a partial frame waits for more")
  -- a table count larger than the frame could hold
  local liar = "T" .. string.pack("<I4", 1e9)
  local bad, why = wire.take(string.pack("<I4", #liar) .. liar)
  ok(bad == false and tostring(why):find("count", 1, true), "wire: a lying table count is refused: " .. tostring(why))
  local s = "s" .. string.pack("<I4", 100) .. "abc"
  bad = wire.take(string.pack("<I4", #s) .. s)
  eq(bad, false, "wire: a string running past its frame is refused")
  bad = wire.take(string.pack("<I4", wire.MAX_FRAME + 1))
  eq(bad, false, "wire: an oversized frame length is refused before it is read")
  local deep = "z"
  for _ = 1, wire.MAX_DEPTH + 2 do deep = "T" .. string.pack("<I4", 1) .. "i" .. string.pack("<j", 1) .. deep end
  bad = wire.take(string.pack("<I4", #deep) .. deep)
  eq(bad, false, "wire: nesting past the cap is refused")
end

-- Tools the programs below call. _where reports the pool as this process
-- sees it while a pooled program waits on the call.
local seen = {}
bog.tools.register("_where", { description = "where", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function()
    seen.pid = sys.pid and sys.pid() or nil
    seen.workers = pool.pids()
    return "here"
  end })
bog.tools.register("_sleep", { description = "sleeps ms", effect = "pure",
  input_schema = { type = "object", properties = { ms = { type = "integer" } } },
  run = function(a)
    local done = false
    local t = uv.new_timer()
    t:start(tonumber(a.ms) or 0, 0, function() done = true; t:close() end)
    while not done do coroutine.yield("io", t) end
    return "slept"
  end })
bog.tools.register("_kill_worker", { description = "kills the busy worker", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function()
    for _, w in ipairs(pool.pids()) do
      if w.state == "busy" then uv.kill(w.pid, "sigkill") end
    end
    -- give the exit time to land before answering
    local done = false
    local t = uv.new_timer()
    t:start(200, 0, function() done = true; t:close() end)
    while not done do coroutine.yield("io", t) end
    return "killed"
  end })

mcpcode.POOL = true
local ctx = S.context({ code_mode = true, config_allow = false })
local seq = 0
local function call(name, args)
  seq = seq + 1
  local r = json.decode(json.encode(S.dispatch({ jsonrpc = "2.0", id = seq, method = "tools/call",
    params = { name = name, arguments = args or {} } }, ctx)))
  return (r.result or {}).structuredContent or {}
end

-- child -----------------------------------------------------------------------
do
  local v = call("exec", { program = "return tools.call('_where', {})", intent = "where", wait_ms = 20000 })
  eq(v.status, "done", "child: the run is done: " .. json.encode(v.error or {}))
  eq(v.output, "here", "child: the tool call was answered here")
  local busy
  for _, w in ipairs(seen.workers or {}) do if w.state == "busy" then busy = w end end
  ok(busy ~= nil, "child: a worker was busy with the program while it waited")
  ok(busy and busy.pid ~= uv.os_getpid(), "child: and it is another process")
  ok(pool.stats().spawned >= 1, "child: the pool spawned a worker")
end

-- crossings other than tools.call come back here too ------------------------
do
  local v = call("exec", { program = [[
    local text = sys.read('CMakeLists.txt')
    local found = tools.search('read a file')
    local d = tools.describe('read')
    return json.encode({ has = text:find('project', 1, true) ~= nil, n = #found.results > 0,
                         d = d[1] and d[1].name }) ]], intent = "crossings", wait_ms = 20000 })
  eq(v.status, "done", "crossings: sys.read, tools.search and tools.describe run: " .. json.encode(v.error or {}))
  local okj, r = pcall(json.decode, v.output or "")
  r = okj and r or {}
  eq(r.has, true, "crossings: sys.read returned the file")
  eq(r.n, true, "crossings: tools.search found tools")
  eq(r.d, "read", "crossings: tools.describe described read")
end

-- spin ------------------------------------------------------------------------
do
  -- two workers ready, so neither run below waits for a boot
  pool.WARM = 2
  pool.refill()
  local t_boot = uv.hrtime()
  while pool.stats().idle < 2 and uv.hrtime() - t_boot < 30e9 do uv.run("once") end
  ok(pool.stats().idle >= 2, "spin: two workers are ready")
  -- A loop whose time goes inside C: each find is ~20 ms of native matching
  -- and a handful of VM instructions, so the count hook that checks the
  -- program's own budgets fires once every few minutes. In-process it held
  -- the loop that long; pooled, this process stops it at run_timeout_ms.
  local spin = call("exec", { program = [[
    local s = string.rep("a", 3000)
    while true do string.find(s, ".-b") end ]], intent = "spin", wait_ms = 0, run_timeout_ms = 1500 })
  eq(spin.status, "running", "spin: a spinning program comes back running")
  local spinner
  for _, w in ipairs(pool.pids()) do if w.state == "busy" then spinner = w.pid end end
  ok(spinner ~= nil, "spin: the program is in a busy worker")
  local quick = call("exec", { program = "return 6 * 7", intent = "quick", wait_ms = 10000 })
  eq(quick.status, "done", "spin: another run finishes while one spins")
  eq(quick.output, "42", "spin: with its output")
  local w = call("wait", { run_id = spin.run_id, wait_ms = 10000 })
  eq(w.status, "timeout", "spin: the spinner is stopped at its run_timeout_ms: " .. json.encode(w.error or {}))
  -- the kill lands on the loop's next turn
  local gone = false
  for _ = 1, 100 do
    uv.run("nowait")
    if spinner and not alive(spinner) then gone = true; break end
    uv.sleep(20)
  end
  ok(gone, "spin: the spinning worker was killed")
  pool.WARM = 1
end

-- floor -----------------------------------------------------------------------
do
  local v = call("exec", { program = "return tools.call('bash', { command = 'echo hi' })", intent = "shell" })
  eq(v.status, "failed", "floor: bash from a pooled program fails the run")
  ok(tostring(v.error and v.error.message):find("code mode", 1, true),
     "floor: refused by the code-mode floor: " .. json.encode(v.error or {}))
  v = call("exec", { program = "return sys.exec('echo hi')", intent = "sys.exec" })
  ok(v.status == "failed" and tostring(v.error and v.error.message):find("code mode", 1, true),
     "floor: sys.exec is refused here too: " .. json.encode(v.error or {}))
  -- the parent's call cap, lowered here only: the worker still has the
  -- default, so a refusal proves the parent counted
  local saved = tools.LIMITS.calls
  tools.LIMITS.calls = 2
  v = call("exec", { program = [[
    local n = 0
    for i = 1, 5 do
      local okc = pcall(tools.call, '_where', {})
      if okc then n = n + 1 end
    end
    return n ]], intent = "cap" })
  tools.LIMITS.calls = saved
  eq(v.status, "done", "floor: the capped program ran")
  eq(v.output, "2", "floor: the parent's call cap stopped the third call")
end

-- wait ------------------------------------------------------------------------
do
  -- a 200 ms running-time deadline; the program waits 600 ms on a tool here
  local saved = tools.LIMITS.wall_ms
  tools.LIMITS.wall_ms = 200
  local v = call("exec", { program = "tools.call('_sleep', { ms = 600 }) return 'woke'", intent = "wait",
                           wait_ms = 10000 })
  tools.LIMITS.wall_ms = saved
  eq(v.status, "done", "wait: time waiting on a tool is not running time: " .. json.encode(v.error or {}))
  eq(v.output, "woke", "wait: and the program went on")
end

-- crash -----------------------------------------------------------------------
do
  local v = call("exec", { program = "tools.call('_kill_worker', {}) return 'unreachable'", intent = "crash",
                           wait_ms = 10000 })
  eq(v.status, "failed", "crash: a run whose worker died fails")
  ok(tostring(v.error and v.error.message):find("worker", 1, true),
     "crash: and says the worker died: " .. json.encode(v.error or {}))
  eq(v.error and v.error.kind, "host_capability_error", "crash: as a host capability error")
  v = call("exec", { program = "return 'again'", intent = "after", wait_ms = 20000 })
  eq(v.status, "done", "crash: the next run works")
  eq(v.output, "again", "crash: on a fresh worker")
end

-- reuse -----------------------------------------------------------------------
do
  call("exec", { program = "return 1", intent = "warm", wait_ms = 20000 })
  local before = pool.stats().spawned
  for i = 1, 3 do
    local v = call("exec", { program = "return " .. i, intent = "reuse", wait_ms = 20000 })
    eq(v.output, tostring(i), "reuse: run " .. i)
  end
  ok(pool.stats().spawned - before <= 1, "reuse: three clean runs did not each start a worker ("
     .. (pool.stats().spawned - before) .. ")")
end

-- nested ----------------------------------------------------------------------
do
  local v = call("exec", { program = "return tools.call('lua', { code = \"return tools.call('_where', {})\" })",
                           intent = "nested", wait_ms = 20000 })
  eq(v.status, "done", "nested: a nested lua program runs: " .. json.encode(v.error or {}))
  eq(v.output, "here", "nested: its tool call was answered")
  local busy = 0
  for _, w in ipairs(seen.workers or {}) do if w.state == "busy" then busy = busy + 1 end end
  eq(busy, 2, "nested: the nested program had a worker of its own")
end

-- at once ----------------------------------------------------------------------
do
  pool.shutdown()
  local a = call("exec", { program = "return 'a'", intent = "a", wait_ms = 0 })
  local b = call("exec", { program = "return 'b'", intent = "b", wait_ms = 0 })
  for id, want in pairs({ [a.run_id] = "a", [b.run_id] = "b" }) do
    local v = call("wait", { run_id = id, wait_ms = 20000 })
    eq(v.output, want, "at once: run " .. want .. " on an empty pool: " .. json.encode(v.error or {}))
  end
end

-- parent ----------------------------------------------------------------------
do
  local stdin, stdout = uv.new_pipe(false), uv.new_pipe(false)
  local exited, code
  local proc = uv.spawn(uv.exepath(), { args = { "exec-worker" }, stdio = { stdin, stdout, 2 } },
    function(c) exited, code = true, c end)
  ok(proc ~= nil, "parent: a worker starts")
  local buf = ""
  stdout:read_start(function(_, d) if d then buf = buf .. d end end)
  local t0 = uv.hrtime()
  while not wire.take(buf) and uv.hrtime() - t0 < 20e9 do uv.run("once") end
  local hello = wire.take(buf)
  eq(type(hello) == "table" and hello.t, "ready", "parent: it says ready")
  stdin:close()
  t0 = uv.hrtime()
  while not exited and uv.hrtime() - t0 < 10e9 do uv.run("once") end
  ok(exited, "parent: with its stdin closed, the worker exits")
  eq(code, 0, "parent: cleanly")
  if not stdout:is_closing() then stdout:close() end
  if proc and not proc:is_closing() then proc:close() end
end

-- one that is still starting does not go on doing so without us
do
  pool.shutdown()
  pool.refill()
  local w = pool.pids()[1]
  eq(w and w.state, "booting", "shutdown: a worker is starting")
  local before = pool.stats().killed
  pool.shutdown()
  eq(pool.stats().killed, before + 1, "shutdown: it is killed, not left to notice")
  -- a client that said hello and left before it ran anything
  mcpcode.prewarm()
  eq(pool.stats().live, 1, "shutdown: a worker is ready for a first program")
  mcpcode.shutdown({})
  eq(pool.stats().live, 0, "shutdown: and goes when there was none")
end

mcpcode.shutdown(ctx)
eq(pool.stats().live, 0, "shutdown: no worker left")
mcpcode.POOL = nil

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
