-- worker.lua -- real OS worker threads (src/lworker.c).
--
-- Each worker is a genuine thread with its own uv_loop_t and its own
-- boggart-shaped lua_State (counting allocator, boggart_open_libs, boot in
-- "worker" mode). Nothing Lua crosses the boundary: source crosses as text,
-- data as strings and numbers over two semaphore-guarded SPSC rings in the
-- jwriter.c idiom. These tests are the check that the handoff, the lifetime
-- (spawn/stop/join with no leak) and the deny list are right.
--
-- Discipline: no test here may create a non-terminating worker. A worker that
-- spins is unreclaimable by design (stop is cooperative), so every worker
-- source either terminates on its own or exits on stop/recv-timeout.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- ---- single worker: spawn, exchange messages both ways, join cleanly ----
local h = worker.spawn([[
  local sum = 0
  while true do
    local v = worker.recv(5000)
    if v == nil then break end
    if v == "done" then worker.post(sum); break end
    sum = sum + v
  end
  return "bye"
]])
ok(h ~= nil, "spawn returned a handle")
eq(worker.status(h), "running", "worker reports running")
for i = 1, 10 do ok(worker.post(h, i) == true, i == 1 and "post accepts a number" or true) end
worker.post(h, "done")
eq(worker.recv(h, 10000), 55, "worker computed on its own thread and posted back")
local jok, res = worker.join(h)
eq(jok, true, "join reports the source completed")
eq(res, "bye", "join returns the source's return value")
eq(worker.status(h), "joined", "status is joined after join")

-- ---- the worker really is a boggart, on its own loop, with its own memory --
local h2 = worker.spawn([[
  -- bog exists and boot ran in worker mode; uv is this state's OWN loop.
  local uv = require("uv")
  local ticked = false
  local t = uv.new_timer()
  t:start(1, 0, function() ticked = true; t:close() end)
  uv.run()
  local live, peak = sys.membytes()      -- per-worker counter, not the global
  local fine = bog ~= nil and bog.mode == "worker" and json ~= nil
    and ticked and live > 0 and peak >= live
  return fine and "boggart-ok" or "not-a-boggart"
]])
local ok2, res2 = worker.join(h2)
eq(ok2, true, "boggart-shaped worker ran")
eq(res2, "boggart-ok", "worker has bog, json, its own uv loop and its own membytes")

-- ---- opts.arg crosses as a value; tables cross as json text ----
local h3 = worker.spawn([[ return worker.arg * 2 ]], { arg = 21 })
local ok3, res3 = worker.join(h3)
eq(ok3, true, "arg worker ran")
eq(res3, 42, "opts.arg arrived as a number")

local h4 = worker.spawn([[
  local t = json.decode(worker.arg)     -- tables are serialized, never shared
  t.n = t.n + 1
  return json.encode(t)
]], { arg = json.encode({ n = 41, tag = "x" }) })
local ok4, res4 = worker.join(h4)
eq(ok4, true, "json worker ran")
local t4 = json.decode(res4)
eq(t4.n, 42, "table crossed the boundary as json and came back changed")
eq(t4.tag, "x", "the rest of the table survived the round trip")

-- ---- a Lua value cannot cross: post rejects tables with an explanation ----
local h5 = worker.spawn([[ return worker.recv(2000) or "nothing" ]])
local pok, perr = pcall(worker.post, h5, { a = 1 })
ok(not pok, "posting a table is an error, not a silent serialization")
ok(tostring(perr):find("json"), "the error says how to do it instead")
worker.post(h5, "real")
local ok5, res5 = worker.join(h5)
eq(res5, "real", "the worker still got the legitimate message")

-- ---- errors carry a traceback back across the boundary ----
local h6 = worker.spawn([[ error("kaboom in the worker") ]])
eq(select(2, worker.recv(h6, 10000)), "exit", "recv reports exit on a dead worker")
eq(worker.status(h6), "error", "status is error before join")
local ok6, res6 = worker.join(h6)
eq(ok6, false, "join reports failure")
ok(tostring(res6):find("kaboom in the worker"), "the error message crossed")
ok(tostring(res6):find("traceback"), "with a traceback")

-- ---- stop wakes a blocked recv; the worker exits cooperatively ----
local h7 = worker.spawn([[
  local v, why = worker.recv()          -- no timeout: blocks until stop
  return why or "got " .. tostring(v)
]])
eq(worker.status(h7), "running", "blocked worker is running")
worker.stop(h7)
local ok7, res7 = worker.join(h7)
eq(ok7, true, "stopped worker exited by itself")
eq(res7, "stop", "recv returned nil,'stop'")

-- ---- the deny list: main-thread-owned capabilities error with a sentence ----
-- http is NOT here: curl's multi is per-loop now (lhttp.c keys a CURLM off each
-- state's luv loop), so a worker's http rides its OWN loop -- see below.
local h8 = worker.spawn([[
  local errs = {}
  for name, fn in pairs({
    swarm = function() return swarm.send(1, 2, "x") end,
    mcp   = function() return mcp.connect("nope") end,
    spawn = function() return worker.spawn("return 1") end,
    auth  = function() return auth.set("api_key", "k") end,
  }) do
    local okc, e = pcall(fn)
    if not okc and tostring(e):find("main thread") then errs[#errs + 1] = name end
  end
  table.sort(errs)
  return table.concat(errs, ",")
]])
local ok8, res8 = worker.join(h8)
eq(ok8, true, "deny-list worker ran")
eq(res8, "auth,mcp,spawn,swarm", "swarm/mcp/nested-spawn/auth.set all denied")

-- ---- http IS available in a worker: N threads, N loops, N curl multis --------
-- http.pump(0) with no request in flight drives the worker's own loop and
-- reports 0 running -- proving http is callable (not denied) and bound to the
-- worker's loop, not the main thread's. (A live request needs the network; the
-- point here is the capability and its per-loop ownership.)
local h8b = worker.spawn([[
  local running = http.pump(0)
  return string.format("%s,%d", type(http.begin), running)
]])
local ok8b, res8b = worker.join(h8b)
eq(ok8b, true, "worker-http worker ran")
eq(res8b, "function,0", "http.begin/pump work in a worker on its own loop")

-- ---- a worker may open its OWN db connection (THREADSAFE=2 discipline) ----
local h9 = worker.spawn([[
  local d = db.open(worker.arg)
  d:exec("DROP TABLE IF EXISTS wk")     -- the suite HOME persists across runs
  d:exec("CREATE TABLE wk(x INTEGER)")
  d:exec("INSERT INTO wk VALUES(7)")
  local r = d:query("SELECT SUM(x) AS s FROM wk")
  d:close()
  return r[1].s or r[1][1]
]], { arg = bog.userdir .. "/worker_test.db" })
local ok9, res9 = worker.join(h9)
eq(ok9, true, "worker opened its own SQLite connection")
eq(res9, 7, "and used it")

-- ---- on_message: worker posts land as events on the MAIN loop ----
local uv = require("uv")
local got = {}
local h10 = worker.spawn([[
  worker.onmessage(function(v)
    if v == "quit" then worker.post("bye") else worker.post(v * 10) end
  end)
  -- source returns; the worker sits in its uv loop dispatching until stop
]], { on_message = function(v) got[#got + 1] = v end })
worker.post(h10, 1)
worker.post(h10, 2)
worker.post(h10, 3)
local deadline = uv.new_timer()
local poll = uv.new_timer()
deadline:start(30000, 0, function() uv.stop() end)   -- a cap; the poll stops it
poll:start(5, 5, function() if #got >= 3 then uv.stop() end end)
uv.run()
deadline:close(); poll:close()
uv.run("nowait")
eq(#got, 3, "three messages arrived via the main loop")
eq(got[1] + got[2] + got[3], 60, "each transformed on the worker thread")
worker.stop(h10)
local ok10 = worker.join(h10)
eq(ok10, true, "onmessage worker stopped and joined")

-- ---- on_message from a coroutine: deliveries run on the MAIN thread ----
-- A scheduler actor (a spawned child's turn) spawns its worker from inside a
-- coroutine. That coroutine is suspended whenever the loop delivers and may
-- finish and be collected while the worker still posts, so delivery must not
-- call into it. Before the fix the callback ran on the spawning coroutine's
-- state: coroutine.running() there named the coroutine, not main.
local on_main, delivered = {}, 0
local co = coroutine.create(function()
  local hc = worker.spawn([[
    worker.onmessage(function(v) worker.post(v + 1) end)
  ]], { on_message = function(v)
    local _, ismain = coroutine.running()
    on_main[#on_main + 1] = ismain
    delivered = delivered + v
  end })
  coroutine.yield(hc)          -- suspended while the loop delivers
  return hc
end)
local _, hco = coroutine.resume(co)
worker.post(hco, 1)
local dl2, poll2 = uv.new_timer(), uv.new_timer()
dl2:start(5000, 0, function() uv.stop() end)
poll2:start(5, 5, function() if #on_main >= 1 then uv.stop() end end)
uv.run()
-- Finish the spawning coroutine and drop it, then deliver again: the
-- callback must still land, on main, with nothing of the coroutine left.
coroutine.resume(co)
co = nil
collectgarbage("collect"); collectgarbage("collect")
worker.post(hco, 10)
poll2:start(5, 5, function() if #on_main >= 2 then uv.stop() end end)
dl2:start(5000, 0, function() uv.stop() end)
uv.run()
dl2:close(); poll2:close()
uv.run("nowait")
eq(#on_main, 2, "both posts delivered to the coroutine-spawned worker's callback")
eq(on_main[1], true, "delivery ran on the main thread while the spawner was suspended")
eq(on_main[2], true, "delivery ran on the main thread after the spawner finished")
eq(delivered, 13, "each message was handled once")
worker.stop(hco)
eq((worker.join(hco)), true, "coroutine-spawned worker stopped and joined")

-- ---- many workers: 50 threads, real parallel compute, all joined ----
local t0 = uv.hrtime()
local hs = {}
for i = 1, 50 do
  hs[i] = worker.spawn([[
    local n, acc = worker.arg, 0
    for k = 1, 200000 do acc = (acc + n * k) % 1000003 end
    return n * 1000000 + (acc % 7)      -- n encoded so each result is distinct
  ]], { arg = i })
end
local all, distinct = true, {}
for i = 1, 50 do
  local okn, r = worker.join(hs[i])
  if not okn or math.floor(r / 1000000) ~= i then all = false end
  distinct[r] = true
end
local n_distinct = 0
for _ in pairs(distinct) do n_distinct = n_distinct + 1 end
local ms = (uv.hrtime() - t0) / 1e6
ok(all, "all 50 workers computed the right thing")
eq(n_distinct, 50, "50 distinct results")
io.write(string.format("  (50 workers spawned, computed and joined in %.0f ms)\n", ms))

-- ---- churn: spawn-and-join 100 workers; main-state memory must not climb ----
-- ---- safepoint kill: a pure-Lua spin IS preemptible (Phase 2 keystone) -----
-- The exact case lworker.c's v1 comment called out: a worker that never calls
-- recv()/stopped(). Before this, join() on it would hang forever; now kill()
-- unwinds it at the next Lua safepoint. If the hook regressed, this test hangs
-- (and ctest times it out) rather than passing wrongly -- that is the assertion.
do
  local w = worker.spawn([[ local x = 0; while true do x = x + 1 end; return x ]])
  worker.kill(w)                       -- out-of-band, from the main thread
  local okc, res = worker.join(w)      -- returns because the safepoint fired
  ok(okc == false, "killed spin: join reports the source did not complete")
  ok(type(res) == "string" and res:find("killed", 1, true) ~= nil,
     "killed spin: the result is the safepoint-kill error (got: " .. tostring(res):sub(1, 40) .. ")")
  ok(worker.status(w) == "joined", "killed spin: the worker is joined, not wedged")
end

-- A kill stays raised until the source has unwound. The raise is a Lua error,
-- and a pcall around a pure-Lua loop (a tool wrapper, a retry loop) catches
-- it; if the hook raised only once, the loop went on and join() waited out the
-- whole spin. Here the spin would take about 20 s; a kill must end it at once.
do
  local w = worker.spawn([[
    local t0 = os.clock()
    while os.clock() - t0 < 20 do
      pcall(function() local x = 0; while x < 2e7 do x = x + 1 end end)
    end
    return "survived"
  ]])
  local uv = require("uv")
  local t0 = uv.hrtime()
  worker.kill(w)
  local okc, res = worker.join(w)
  local ms = (uv.hrtime() - t0) / 1e6
  ok(okc == false and res ~= "survived", "a pcall around the spin does not swallow the kill (got: "
    .. tostring(res):sub(1, 40) .. ")")
  ok(ms < 5000, string.format("the kill's join returns at once, not after the spin (%.0f ms)", ms))
end

-- A worker asleep in the loop runs a handful of instructions per wake, far
-- short of the count hook. The kill's wakeup returned uv.run and the source
-- went back to sleep, so a cancelled turn held the main loop in join() until
-- the model server closed the connection. On the main thread's coroutine too.
for _, wrap in ipairs({ "", "coroutine.wrap" }) do
  local w = worker.spawn(string.format([[
    local uv = require("uv")
    local body = function()
      local over = false
      local t = uv.new_timer()
      t:start(20000, 0, function() over = true end)
      worker.post("asleep")
      while not over do uv.run("once") end
      return "slept it out"
    end
    return (%s(body))()
  ]], wrap))
  ok(worker.recv(w, 30000) == "asleep", "the sleeping worker started" .. wrap)
  local uv = require("uv")
  uv.sleep(100)
  local t0 = uv.hrtime()
  worker.kill(w)
  local okc, res = worker.join(w)
  local ms = (uv.hrtime() - t0) / 1e6
  ok(okc == false and tostring(res):find("killed", 1, true) ~= nil, "a kill reaches a source asleep in uv.run " .. wrap
    .. " (got: " .. tostring(res):sub(1, 60) .. ")")
  ok(ms < 5000, string.format("and its join returns at once (%.0f ms) %s", ms, wrap))
end

-- A worker that finishes on its own is unaffected by a late kill().
do
  local w = worker.spawn([[ return 21 * 2 ]])
  local okc, res = worker.join(w)
  ok(okc == true and res == 42, "kill is opt-in: a normal worker still returns its result")
  worker.kill(w)                       -- kill after join is a harmless no-op
  ok(worker.status(w) == "joined", "kill after join does not disturb a joined worker")
end

-- kill() is denied inside a worker (like stop/spawn/join): one level only.
do
  local w = worker.spawn([[ return type(worker.kill) == "function" and pcall(worker.kill) and "ran" or "denied" ]])
  local _, res = worker.join(w)
  ok(res == "denied", "worker.kill is denied inside a worker")
end

-- ---- pause / resume: the safepoint parks the worker (Phase 2 control) -------
-- Proven, not timed: the worker beats while running; a pause must stop the beats
-- (no progress = no posts), and a resume must restart them. kill after a pause
-- must still terminate -- the teardown-can't-deadlock-on-pause guarantee.
do
  local w = worker.spawn([[
    local i = 0
    while true do i = i + 1; if i % 500000 == 0 then worker.post("beat") end end
  ]])
  ok(worker.recv(w, 30000) == "beat", "pause: the worker is beating before the pause")
  worker.pause(w)
  -- The pause lands at the worker's next safepoint, which on a loaded machine
  -- can be well after a quiet gap in the beats. Wait until the worker says it
  -- is parked, then drain what it posted before: nothing can follow.
  local t = os.time()
  while worker.status(w) ~= "paused" and os.time() - t < 30 do worker.recv(w, 5) end
  ok(worker.status(w) == "paused", "pause: the worker reports itself parked")
  while worker.recv(w, 0) == "beat" do end
  -- parked now: no NEW beat should arrive in the window
  local v = worker.recv(w, 400)
  ok(v == nil, "pause: no beats arrive while parked (got " .. tostring(v) .. ")")
  worker.resume(w)
  ok(worker.recv(w, 30000) == "beat", "resume: beats flow again after resume")
  worker.kill(w)
  local okc = worker.join(w)
  ok(okc == false, "kill after a pause still terminates (no teardown deadlock)")
end

-- pause/resume around a worker that finishes on its own is harmless.
do
  local w = worker.spawn([[ local n = 0; for i = 1, 1000 do n = n + i end; return n ]])
  worker.pause(w); worker.resume(w)
  local okc, res = worker.join(w)
  ok(okc and res == 500500, "pause+resume around a fast worker leaves its result intact")
end

do
  local w = worker.spawn([[ return (pcall(worker.pause) and "ran") or "denied" ]])
  local _, res = worker.join(w)
  ok(res == "denied", "worker.pause is denied inside a worker")
end

-- ---- lifecycle events on the fabric bus (observe the pool) -----------------
-- spawn/exit/kill are emitted from the main-side worker code, so they dispatch
-- synchronously to a bus subscriber on this state -- no loop pump needed.
do
  local seen = {}
  local id = bus.subscribe("worker:*", function(t, _) seen[#seen + 1] = t end)
  local function saw(x) for _, t in ipairs(seen) do if t == x then return true end end return false end

  local w = worker.spawn([[ return 1 ]])
  ok(saw("worker:spawned"), "lifecycle: worker:spawned reaches the bus at spawn")
  worker.join(w)
  ok(saw("worker:exited"), "lifecycle: worker:exited reaches the bus at join")

  seen = {}
  local k = worker.spawn([[ while true do end ]])
  worker.kill(k)
  ok(saw("worker:killed"), "lifecycle: worker:killed reaches the bus at kill")
  worker.join(k)
  bus.unsubscribe(id)
end

-- ---- workers.map: a real parallel-for over the OS-thread pool (Phase 3) -----
-- Genuine parallelism (N threads), built on the fabric's work queues: items in,
-- results out, no loop to pump. Deterministic, pure compute, no model.
do
  local W = require("workers")
  local results, errors, done = W.map(
    "return function(x) return x * x end",
    { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, { slots = 3 })   -- pool smaller than items -> reuse
  ok(done == 10, "map: every item was processed (got " .. tostring(done) .. ")")
  local allok = true
  for i = 1, 10 do if results[i] ~= i * i then allok = false end end
  ok(allok, "map: each item's result lands at its own index (squares)")
  ok(next(errors) == nil, "map: a clean run reports no errors")

  -- string transform + per-item error isolation
  local r2, e2, d2 = W.map(
    [[return function(s) if s == "bad" then error("nope") end return s:upper() end]],
    { "a", "bad", "c" }, { slots = 2 })
  ok(d2 == 3, "map: all three string items accounted for")
  ok(r2[1] == "A" and r2[3] == "C", "map: string results round-trip as JSON")
  ok(e2[2] ~= nil and tostring(e2[2]):find("nope", 1, true), "map: a failing item's error is captured, the others still succeed")
  ok(r2[2] == nil, "map: the failed item has no result")
end

-- map driven from inside a scheduler coroutine parks (does not block the loop).
do
  local uv = require("uv")
  bog.sched = bog.sched or require("sched")
  bog.sched.actors, bog.sched.by_id = {}, {}
  local W = require("workers")
  local out
  local co = coroutine.create(function()
    out = W.map("return function(x) return x + 100 end", { 1, 2, 3, 4 }, { slots = 2 })
  end)
  bog.sched.add(-9931, co)
  local t = os.time()
  while bog.sched.count and bog.sched.count() > 0 do
    bog.sched.resume_ready()
    if bog.sched.count() == 0 then break end
    if os.time() - t > 15 then break end
    uv.run("once")
  end
  ok(out and out[1] == 101 and out[2] == 102 and out[3] == 103 and out[4] == 104,
     "map (scheduler-aware): results collected via yield+timer, loop not blocked")
end

-- ---- http.shutdown: a worker that did http can drain and exit --------------
-- The keep-alive-socket-pins-the-loop fix (src/lhttp.c + lworker teardown). The
-- hang it fixes only reproduces against a live server (a completed model turn's
-- kept-alive connection) -- verified live -- so here we guard the API surface:
-- http.shutdown is exposed, a no-op without http, and a worker calling it joins.
do
  ok(type(http) == "table" and type(http.shutdown) == "function", "http.shutdown is exposed")
  local w = worker.spawn([[ http.shutdown(); return "ok" ]])
  local okc, res = worker.join(w)
  ok(okc and res == "ok", "http.shutdown() is a safe no-op in a worker; the worker joins cleanly")
end

-- Worker states use their own allocator counters, so a leak of worker states
-- or rings would show in RSS, not here; membytes guards the main state and
-- the handle bookkeeping. The churn itself is the assertion that 100 full
-- lifecycles (state + loop + thread) come and go without wedging.
collectgarbage("collect"); collectgarbage("collect")
local live0 = sys.membytes()
for i = 1, 100 do
  local w = worker.spawn([[ return worker.arg + 1 ]], { arg = i })
  local okc, r = worker.join(w)
  if not okc or r ~= i + 1 then ok(false, "churn iteration " .. i) end
end
collectgarbage("collect"); collectgarbage("collect")
local live1 = sys.membytes()
ok(live1 < live0 + 256 * 1024,
  string.format("main state stable across 100 spawn/join cycles (%d -> %d bytes)", live0, live1))

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
