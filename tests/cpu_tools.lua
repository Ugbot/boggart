-- cpu_tools.lua -- a tool that says it is CPU-bound (`cpu = true`) computes in a
-- bounded pool of workers, not on the thread every agent shares (BSWARM-104,
-- lua/tools.lua run_cpu, lua/execpool.lua).
--
--   contract  define_tool, the tool file, a reload, an export, a skill's
--             `provides` keep the flag; a tool without it keeps the file it had
--   same      a flagged tool answers what the unflagged one does: values, bytes,
--             errors, budgets, calls it makes, calls it may not make, a note
--   loop      the loop turns while bodies compute; no more compute at once than
--             there are slots, and the rest wait their turn
--   nested    a CPU-bound tool that calls another does not wait for itself
--   stop      a killed agent's body stops, and what it held or waited for is
--             free; one stuck inside C is stopped from here
--   in place  with no coroutine to wait in, or with the pool turned off
-- Run: boggart --eval tests/cpu_tools.lua
local uv = require("uv")
local json = require("json")
local sched = require("sched")
local pool = require("execpool")
local tools = bog.tools

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
  return cond
end
local function eq(a, b, name) return ok(a == b, name .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

local seq = 0
local function actor(fn)
  seq = seq + 1
  local id = "cpu:" .. seq
  sched.add(id, coroutine.create(fn))
  return id
end
-- turn the scheduler until pred() holds or a minute has gone
local function drive(pred)
  local t0 = uv.hrtime()
  local tick = uv.new_timer()
  tick:start(20, 20, function() end)
  while not pred() and uv.hrtime() - t0 < 60e9 do
    if not sched.step(true) then uv.run("once") end
  end
  tick:stop(); tick:close()
  return pred()
end
local function call(name, args)
  local r, done
  actor(function() r = table.pack(tools.run(name, args or {})); done = true end)
  drive(function() return done end)
  return r and r[1]
end
local function tool(name, body, cpu)
  local d = tools.register_body(name, name, nil, body, "session")
  d.cpu = cpu
  return d
end
local function alive(pid) local r = uv.kill(pid, 0); return r == 0 or r == true end
local function busy_pid()
  for _, w in ipairs(pool.pids()) do if w.state == "busy" then return w.pid end end
end

-- contract --------------------------------------------------------------------
do
  local T = tools.registry.define_tool.run
  local said = T{ name = "_cpu_kept", description = "sums", lua = "return tostring(1 + 1)", scope = "global", cpu = true }
  ok(said:find("^Defined tool"), "contract: define_tool takes cpu: " .. said)
  T{ name = "_cpu_not", description = "sums", lua = "return tostring(1 + 1)", scope = "global" }
  local dir = tools.tools_dir("global")
  local file = require("util").read_file(dir .. "/_cpu_kept.lua") or ""
  ok(file:find("\n  cpu = true,\n}", 1, true), "contract: the tool file says so")
  ok(not (require("util").read_file(dir .. "/_cpu_not.lua") or "cpu"):find("cpu =", 1, true),
    "contract: a tool without it has the file, and the revision, it always had")
  local rev = tools.registry._cpu_kept.revision
  tools.registry._cpu_kept, tools.registry._cpu_not = nil, nil
  tools.reload_tools()
  local d = tools.registry._cpu_kept or {}
  eq(d.cpu, true, "contract: a reload keeps it"); eq(d.revision, rev, "contract: at the same revision")
  eq((tools.registry._cpu_not or {}).cpu, nil, "contract: and does not invent it")
  eq(require("toolrevisions").export_text("_cpu_kept", d), file, "contract: an export is the same file")
  local before = pool.stats().spawned
  eq(call("_cpu_kept"), "2", "contract: it runs"); ok(pool.stats().spawned > before, "contract: on a worker")

  local from = call("lua", { code = [[local r = tools.save{ name = "_cpu_saved", description = "x", scope = "session", cpu = true,
    fn = function(args) return "saved" end } return r.ok and "ok" or r.error]] })
  eq(from, "ok", "contract: tools.save takes it"); eq((tools.registry._cpu_saved or {}).cpu, true, "contract: and keeps it")

  local S = require("skills")
  ok(S.validate{ description = "x", instructions = "x", provides = { t = { body = "return 'x'", cpu = 1 } } } ~= nil,
    "contract: a skill's cpu is true or false")
  assert(S.save("cpuskill", { description = "x", instructions = "x", provides = { sum = { description = "x", body = "return 'x'", cpu = true } } }))
  tools.materialize_skill("cpuskill")
  eq((tools.registry.skill__cpuskill__sum or {}).cpu, true, "contract: a skill's tool keeps it")
end

-- same --------------------------------------------------------------------------
do
  bog.tools.register("_bytes", { description = "bytes", effect = "pure", input_schema = { type = "object", properties = {} },
    run = function(a) return "\0\255" .. tostring(a.n) .. math.type(a.n) end })
  local notes = {}
  local h = bog.events.on("notify", function(_, d) notes[#notes + 1] = d.level .. ":" .. d.msg end)
  local refused = os.tmpname()
  for what, body in pairs({
    ["a string"] = "return 'a' .. args.n",
    ["an integer and a float"] = "return math.type(args.n) .. math.type(args.f) .. tostring(args.f)",
    ["bytes that are no text"] = "return '\\0\\255\\n' .. #args.b .. args.b:byte(2)",
    ["a table"] = "return { 1, 2.5, x = { json.null, false } }",
    ["no result"] = "local x = 1",
    ["an error"] = "local t\n  return t.x",
    ["a failure it reports"] = "return 'Tool error: [not_found] nothing there'",
    ["a function, which is no result"] = "return print",
    ["the instruction budget"] = "while true do end",
    ["the memory budget"] = "local t = {} for i = 1, 1e9 do t[i] = ('x'):rep(1e6) .. i end",
    ["a tool it calls"] = "return tools.call('_bytes', { n = 3 }) .. tools.call('_bytes', { n = 1.5 })",
    ["a tool there is not"] = "return tools.call('_nope', {})",
    ["a file it reads"] = "return tostring(#sys.read('CMakeLists.txt'))",
    ["a write nobody allowed"] = "return tostring(pcall(sys.write, " .. string.format("%q", refused) .. ", 'x'))",
    ["something it tells a person"] = "events.notify('halfway', 'warn') return 'told'",
  }) do
    local args = { n = 7, f = 2.0, b = "\1\200" }
    tool("_same", body, nil); notes = {}
    local plain = call("_same", args)
    local said = table.concat(notes, "|")
    tool("_same", body, true); notes = {}
    local before = pool.stats().spawned + pool.stats().idle
    local flagged = call("_same", args)
    ok(before > 0, "same: the pool was used")
    local function text(v) return (json.encode({ v }):gsub("0x%x+", "")) end -- a table prints its address
    eq(text(flagged), text(plain), "same: " .. what)
    eq(type(flagged), type(plain), "same: " .. what .. ", by type")
    eq(table.concat(notes, "|"), said, "same: " .. what .. ", what a person is told")
  end
  bog.events.off(h)
  ok((require("util").read_file(refused) or "") == "", "same: nothing was written")
end

-- loop --------------------------------------------------------------------------
do
  pool.CPU_WORKERS = 2
  local N, MS = 6, 300
  tool("_burn", "local t0, x = os.clock(), 0 while os.clock() - t0 < " .. MS / 1000
    .. " do for i = 1, 1000 do x = x + i % 7 end end return 'burnt ' .. args.i", true)
  local got, n, lag, most, queued = {}, 0, 0, 0, 0
  local last = uv.hrtime()
  local probe = uv.new_timer()
  probe:start(5, 5, function()
    local now = uv.hrtime()
    lag, last = math.max(lag, (now - last) / 1e6 - 5), now
    local s, b = pool.stats().cpu, 0
    for _, w in ipairs(pool.pids()) do if w.state == "busy" then b = b + 1 end end
    most, queued = math.max(most, s.busy, b), math.max(queued, s.waiting)
  end)
  for i = 1, N do actor(function() got[i] = tools.run("_burn", { i = i }); n = n + 1 end) end
  drive(function() return n == N end)
  probe:stop(); probe:close()
  for i = 1, N do eq(got[i], "burnt " .. i, "loop: call " .. i) end
  -- in place, each of the six is a 300 ms stall and they add up to 1800
  ok(lag < MS / 2, string.format("loop: it turned while they computed (latest by %.0f ms)", lag))
  eq(most, 2, "loop: two at once, as configured"); eq(queued, N - 2, "loop: the rest waited")
  pool.CPU_WORKERS = 1000
  local cores = uv.available_parallelism()
  eq(pool.stats().cpu.slots, math.max(1, math.min(cores - 1, pool.MAX_WORKERS)), "loop: never every core")
  pool.CPU_WORKERS = 0
  eq(pool.stats().cpu.slots, 1, "loop: and never none")
end

-- nested -----------------------------------------------------------------------
do
  pool.CPU_WORKERS = 1
  tool("_inner", "return 'in'", true)
  tool("_outer", "return tools.call('_inner', {}) .. tools.call('_inner', {}) .. 'out'", true)
  eq(call("_outer"), "ininout", "nested: with one slot, the inner call gets it")
  eq(pool.stats().cpu.busy, 0, "nested: and it is free again")
end

-- stop --------------------------------------------------------------------------
do
  pool.CPU_WORKERS = 1
  tool("_spin", "while true do for i = 1, 1e5 do end tools.call('_seen', {}) end", true)
  local seen = 0
  tools.register("_seen", { description = "seen", effect = "pure", input_schema = { type = "object", properties = {} },
    run = function() seen = seen + 1; return "ok" end })
  local second
  local a = actor(function() tools.run("_spin", {}) end)
  drive(function() return seen > 0 and pool.stats().cpu.busy == 1 end)
  local pid = busy_pid()
  local b = actor(function() second = tools.run("_inner", {}) end)
  drive(function() return pool.stats().cpu.waiting == 1 end)
  ok(sched.kill(b), "stop: an agent waiting for a slot is killed")
  eq(pool.stats().cpu.waiting, 0, "stop: and waits no more")
  ok(sched.kill(a), "stop: the agent whose body computes is killed")
  eq(pool.stats().cpu.busy, 0, "stop: its slot is free")
  ok(pid and drive(function() return not alive(pid) end), "stop: its worker is gone")
  eq(second, nil, "stop: the one that waited never ran")
  eq(call("_inner"), "in", "stop: the next call works")

  -- native matching between two looks at the budget: only this side can stop it
  tool("_stuck", [[local s = string.rep("a", 3000) while true do string.find(s, ".-b") end]], true)
  local wall, grace = tools.LIMITS.wall_ms, tools.CPU_GRACE_MS
  tools.LIMITS.wall_ms, tools.CPU_GRACE_MS = 300, 200
  local r = call("_stuck")
  tools.LIMITS.wall_ms, tools.CPU_GRACE_MS = wall, grace
  ok(tostring(r):find("^Tool error: %[timeout%]"), "stop: a body stuck inside C is timed out: " .. tostring(r))
  eq(pool.stats().cpu.busy, 0, "stop: with its slot free"); eq(call("_inner"), "in", "stop: and the next call works")

  -- a coroutine that waits for a worker and is dropped (an event handler that
  -- yields) holds its slot only until it is collected
  do
    local co = coroutine.create(function() tools.run("_spin", {}) end)
    coroutine.resume(co)
  end
  eq(pool.stats().cpu.busy, 1, "stop: a dropped caller holds a slot")
  do -- and one that waits for a slot, only its place in the queue
    local co = coroutine.create(function() tools.run("_inner", {}) end)
    coroutine.resume(co)
  end
  eq(pool.stats().cpu.waiting, 1, "stop: another waits for it")
  collectgarbage(); collectgarbage()
  eq(pool.stats().cpu.busy, 0, "stop: and gives it back"); eq(pool.stats().cpu.waiting, 0, "stop: with nobody waiting")
  eq(call("_inner"), "in", "stop: and the next call works after that")
end

-- in place ---------------------------------------------------------------------
do
  pool.shutdown()
  local before = pool.stats().spawned
  eq(tools.run("_inner", {}), "in", "in place: a caller that cannot wait")
  local real = pool.enabled
  pool.enabled = function() return false end
  eq(call("_inner"), "in", "in place: the pool turned off")
  pool.enabled = real
  eq(pool.stats().spawned, before, "in place: no worker was started")
end

pool.shutdown()
io.write(string.format("cpu_tools: %d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
