-- workers.lua -- the friendly face of the C worker registry.
--
-- Tracking lives in C (src/lworker.c): worker.list()/count() walk the same
-- g_workers list the atexit handler uses, so they see every worker regardless
-- of who spawned it -- a worker started from another module, or from C, shows
-- up too. A Lua-side registry could only ever have seen what was spawned
-- through it, which is why the owner was right that this belongs in C.
--
-- This module adds only what the C layer has no reason to carry: a spawn that
-- defaults a label, and list()/count() re-exposed so callers use one table
-- (bog.worker) and never reach past it to the raw module.
local raw = require("worker")  -- the C module

local M = { raw = raw }

-- spawn(source, opts). opts.label and opts.kind are for display and are read by
-- C; on_message strings become the worker's `last` line automatically, so a
-- worker that reports its progress ("reading src/", "3 of 12") is legible in
-- the list with no extra wiring.
--
-- A worker spawned while an agent is running inherits that agent's pack pin
-- (lua/extensions/loader.lua handover/inherit): its skills, pinned tools and
-- any agent it starts resolve at the revisions the agent started on, however
-- the active set changes meanwhile. opts.pin = false hands nothing over; a
-- pin table hands that pin instead.
function M.spawn(source, opts)
  return raw.spawn(M.with_handover(source, opts and opts.pin), opts or {})
end

-- with_handover(source[, pin]) -> source with a prologue that inherits the pin.
-- The prologue shares the first line with the source, so line numbers in a
-- worker's errors still match the source the caller wrote. A hand-over the
-- worker cannot adopt is an error there, never a silent "no pin" (which would
-- mean whatever is active).
function M.with_handover(source, pin)
  if pin == false or type(source) ~= "string" then return source end
  local ext = package.loaded["extensions.loader"]
  local text
  if type(pin) == "table" and ext then text = ext.share(pin)
  elseif ext then text = ext.handover() end
  if not text then return source end
  return ("assert(require('extensions.loader').inherit(%q)) "):format(text) .. source
end

-- Every live (and recently finished) worker, newest first: the roster a UI or
-- `boggart doctor` draws. The C list is registry order; a stable sort by id
-- keeps rows from jumping as workers come and go.
function M.list()
  local out = raw.list()
  table.sort(out, function(a, b) return a.id > b.id end)
  return out
end

-- running, total -- the status-bar summary.
function M.count() return raw.count() end

-- Pass-throughs, so bog.worker is the whole surface. stop is cooperative; kill
-- preempts a runaway at the next Lua safepoint; pause/resume park it there.
function M.post(h, msg) return raw.post(h, msg) end
function M.recv(h, timeout) return raw.recv(h, timeout) end
function M.stop(h) return raw.stop(h) end
function M.kill(h) return raw.kill(h) end
function M.pause(h) return raw.pause(h) end
function M.resume(h) return raw.resume(h) end
function M.join(h) return raw.join(h) end
function M.status(h) return raw.status(h) end

-- How many workers to run in parallel by default: a local server's slot count if
-- we know it, else a small fixed pool. (Remote models have no such cap.)
function M.default_slots()
  local s = bog.api and bog.api.local_slots and bog.api.local_slots()
  if s and s > 0 then return s end
  return 4
end

-- ask_here(name, data, session, false_denies) -> { deny =, reason = }
-- A worker thread's gate question (tool:authorize, model:request) put to this
-- thread's handlers, fail-closed, under the id of the session that owns the
-- worker, so a per-session rule counts the work it belongs to.
local function ask_here(name, data, session, false_denies)
  local events = require("events")
  if not events.any(name) then return {} end
  if session ~= nil then data.session = session end
  local ok, veto = pcall(events.ask, name, data, { fail_closed = true, false_denies = false_denies })
  if not ok then return { deny = true, reason = "a " .. name .. " hook failed: " .. tostring(veto) } end
  if veto == "deny" or (type(veto) == "table" and veto.deny) then
    local why = type(veto) == "table" and veto.reason or nil
    return { deny = true, reason = why ~= nil and tostring(why) or nil }
  end
  return {}
end

-- pool_gate(send, base, slot) -> Lua source, on one line, that puts each tool
-- call made on a pool's worker to this thread's tool:authorize handlers. `send`
-- is source of the worker's way back (a function of one string), base the
-- pool's queue prefix, slot the worker's place in the pool. answer_gate
-- replies to one question. A stop, or a question that cannot be sent, refuses.
local POOL_GATE = ([=[
require("events").on("tool:authorize", (function()
  local json, send, back, n = require("json"), %s, %q, 0
  return function(_, data)
    n = n + 1
    send(json.encode({ gate = n, slot = %d, back = back, data = data }))
    while true do
      local m, why = worker.recv(50)
      if why == "stop" then return { deny = true, reason = "stopped before the main thread answered" } end
      for _, a in ipairs({ type(m) == "string" and m or "null", bus.pull(back) or "null" }) do
        local ok, r = pcall(json.decode, a)
        if ok and type(r) == "table" and r.gate == n then
          return r.deny and { deny = true, reason = r.reason } or nil
        end
      end
    end
  end
end)(), { desc = "pool: tool:authorize decided on the main thread" })
]=]):gsub("\n%s*", " ")
local function pool_gate(send, base, slot)
  return POOL_GATE:format(send, base .. ".ans." .. slot, slot)
end
local function answer_gate(pool, q, session)
  local r = ask_here("tool:authorize", type(q.data) == "table" and q.data or {}, session)
  r.gate = q.gate
  local a = require("json").encode(r)
  -- a jobs worker's own ring can be full of wake-ups: the answer goes round it
  local _, why = raw.post(pool[q.slot], a)
  if why == "full" then bus.push(q.back, a) end
end

-- map(fn_source, items[, opts]) -> results, errors, done
--
-- A real parallel-for over the OS-thread pool: `fn_source` is a Lua source
-- string that RETURNS a function; that function is applied to every item on a
-- pool of `slots` worker threads, and the results come back keyed by the item's
-- position. This is genuine parallelism (N threads, N cores), not the swarm's
-- cooperative one-loop concurrency.
--
-- It is built entirely on the fabric's work queues: items go onto an inbound
-- queue, each worker pulls-computes-pushes to an outbound queue, and this side
-- drains the outbound queue. push/pull are thread-safe FIFOs, so there is no
-- cross-thread callback and no uv loop to pump -- the workers run on their own
-- threads and this side just collects.
--
-- Items and results cross the thread boundary as JSON, so both must be
-- serializable (strings/numbers/plain tables; no functions or userdata). A tool
-- an item calls is put to this thread's tool:authorize handlers on the way
-- (pool_gate), over the same kind of queue.
--
-- Driven from inside a turn (a scheduler coroutine) it PARKS on a latch and lets
-- a uv timer collect the results, so it never stalls the scheduler. Called off
-- the scheduler (a plain script, a REPL one-shot) it blocks the calling thread
-- until every item is done, polling with a 1ms sleep. Either way it returns only
-- when the whole batch is in (or opts.timeout seconds elapse).
function M.map(fn_source, items, opts)
  opts = opts or {}
  assert(type(fn_source) == "string", "workers.map: fn_source must be a Lua source string")
  local n = items and #items or 0
  if n == 0 then return {}, {}, 0 end
  local json = require("json")
  local uv = require("uv")

  local slots = math.max(1, math.min(opts.slots or M.default_slots(), n))
  M._seq = (M._seq or 0) + 1
  local base = "workers.map." .. M._seq
  local inq, outq, askq = base .. ".in", base .. ".out", base .. ".ask"
  local session = require("events").session_id()

  for i, v in ipairs(items) do bus.push(inq, json.encode({ i = i, v = v })) end

  -- Each worker: pull an item, apply f, push the result; stop when the inbound
  -- queue is empty (all items are enqueued before any worker starts, so an empty
  -- pull means "done", never "not yet").
  local wsrc = ([=[
local json = require("json")
local f = (function() %s end)()
while true do
  local m = bus.pull(%q)
  if not m then return "ok" end
  local item = json.decode(m)
  local ok, r = pcall(f, item.v)
  bus.push(%q, json.encode({ i = item.i, ok = ok, r = ok and r or tostring(r) }))
end
]=]):format(fn_source, inq, outq)

  local pool = {}
  local send = string.format("function(m) bus.push(%q, m) end", askq)
  for i = 1, slots do
    pool[i] = raw.spawn(M.with_handover(pool_gate(send, base, i) .. wsrc, opts.pin), { kind = "map", label = "map worker" })
  end

  local results, errors, got = {}, {}, 0
  local deadline = os.time() + (opts.timeout or 30)
  local function collect_one()
    for _ = 1, slots do   -- a worker has at most one question out
      local q = bus.pull(askq)
      if not q then break end
      answer_gate(pool, json.decode(q), session)
    end
    local m = bus.pull(outq)
    if not m then return false end
    local r = json.decode(m)
    if r.ok then results[r.i] = r.r else errors[r.i] = r.r end
    got = got + 1
    return true
  end

  if coroutine.isyieldable() and bog.sched then
    -- Scheduler-aware: a uv timer drains the outbound queue while this actor
    -- parks on a latch, so a map from inside a turn yields the scheduler instead
    -- of blocking it. The timer wakes us (sets .decision) once the batch is in.
    -- labelled so a watchdog report says "worker", not a bare latch
    local latch = { decision = nil, wait_kind = "worker" }
    local me = bog.sched.current and bog.sched.current()
    local timer = uv.new_timer()
    timer:start(1, 2, function()
      local before = got
      while collect_one() do end
      -- each result is progress: a long batch that keeps delivering is not a
      -- stalled wait to the watchdog, a silent one is
      if got > before and me ~= nil and bog.sched.progress then bog.sched.progress(me) end
      if got >= n or os.time() > deadline then
        timer:stop(); timer:close(); latch.decision = true
      end
    end)
    while not latch.decision do coroutine.yield("block", latch) end
  else
    while got < n do
      if not collect_one() then
        if os.time() > deadline then break end
        uv.sleep(1)
      end
    end
  end

  -- Timed out with items outstanding: a worker still computing may never
  -- finish (a spin, a wedged item), and join() would wait for it forever,
  -- turning a bounded map into a hung turn. Kill lands at the worker's next
  -- safepoint, so join() then returns; a worker that already finished
  -- ignores it.
  if got < n then for _, h in ipairs(pool) do raw.kill(h) end end
  for _, h in ipairs(pool) do raw.join(h) end
  while bus.pull(askq) do end -- a question from a worker killed while it waited
  return results, errors, got
end

-- agents(prompts, opts) -> texts, errors, done
--
-- Sub-agents on the OS-thread pool: each prompt runs a full, fresh model turn on
-- its own worker thread, and the assistant text comes back. Each worker stands
-- up its own scheduler (sched.drive) and drives run_on over its OWN per-loop
-- curl_multi (lworker builds one per worker precisely so a worker can run a
-- model turn), so N turns run on N threads. The worker tears its http down on
-- exit (src/lhttp.c boggart_http_shutdown, wired into lworker teardown), so it
-- drains and joins cleanly rather than hanging on a keep-alive socket.
--
-- Note the trade-off: the one-loop scheduler already multiplexes many turns'
-- HTTP concurrently, so this mainly helps when the sub-agents also do CPU-bound
-- work; for pure model calls the swarm's cooperative fan-out is just as parallel.
--
-- opts.model (default: resolved per-worker via auth), opts.effort (a run
-- option run_on honours; `none` sends no effort), opts.max_tokens, opts.slots,
-- opts.timeout. Prompts and texts cross as strings; a per-turn error comes back
-- in errors[i].
function M.agents(prompts, opts)
  opts = opts or {}
  assert(type(prompts) == "table", "workers.agents: prompts must be a list of strings")
  -- No max_tokens unless asked: the worker's run_on resolves the reply limit
  -- for its model (api.reply_limit) like any other session.
  local maxt = tonumber(opts.max_tokens) and math.floor(tonumber(opts.max_tokens))
  local fields = { "messages = {}" }
  if opts.model then fields[#fields + 1] = string.format("model = %q", opts.model) end
  if maxt then fields[#fields + 1] = string.format("max_tokens = %d", maxt) end
  local sess_lit = "{ " .. table.concat(fields, ", ") .. " }"
  local run_opts = (opts.effort and opts.effort ~= "")
    and string.format("{ effort = %q }", opts.effort) or "{}"
  local src = string.format([[
return function(prompt)
  -- a worker opens its OWN store connection (one per thread); run_on reads
  -- model/context config through bog.repo.
  if bog.store and bog.store.open and not bog.db then pcall(bog.store.open) end
  local sched = require("sched")
  local out = {}
  local ok, err = pcall(function()
    sched.drive(function()
      bog.api.run_on(%s, prompt, function(t) out[#out + 1] = t end, %s)
    end)
  end)
  -- Re-raise a failed turn so map() routes it to errors[i]; a success returns
  -- the text into results[i]. (map wraps the call in its own pcall.)
  if not ok then error(tostring(err), 0) end
  return table.concat(out)
end
]], sess_lit, run_opts)
  return M.map(src, prompts, opts)
end

-- ---- actors: init / tick / stop on a worker thread (BSWARM-95) ------------
--
-- actor(def_source, opts) -> actor
--
-- venus_actor's lifecycle on an OS worker thread. `def_source` is Lua source
-- that RETURNS a table of handlers, compiled on the worker (nothing Lua crosses
-- threads):
--   init(arg)       once, before the first tick; arg = opts.arg (string/number)
--   tick(n)         every opts.rate_ms milliseconds (default 100), n = 1, 2, ...
--   message(msg)    each actor:post(msg)
--   stop(ticks)     once, after the last tick, on the worker thread
-- Any handler may worker.post(msg) back; those arrive at opts.on_message(msg)
-- on this loop, or at actor:recv(). A tick that raises ends the actor, and
-- actor:stop() returns false plus that error.
--
-- actor:stop() is cooperative: the current tick finishes, stop(ticks) runs,
-- the thread joins and every handle it owned is closed.
local Actor = {}
Actor.__index = Actor

function M.actor(def_source, opts)
  opts = opts or {}
  assert(type(def_source) == "string", "workers.actor: def_source must be a Lua source string")
  local rate = math.max(1, math.floor(tonumber(opts.rate_ms) or 100))
  local src = ([=[
local def = (function() %s end)()
assert(type(def) == "table", "actor definition must return a table of handlers")
if def.init then def.init(worker.arg) end
if def.message then worker.onmessage(def.message) end
if def.stop then worker.onstop(def.stop) end
if def.tick then worker.tick(%d, def.tick)
elseif not def.message then
  -- no tick and no message handler: still an actor that lives until stopped
  worker.tick(%d, function() end)
end
return "actor"
]=]):format(def_source, rate, rate)
  local h = raw.spawn(src, { arg = opts.arg, on_message = opts.on_message,
                             label = opts.label or "actor", kind = "actor" })
  return setmetatable({ h = h, rate_ms = rate }, Actor)
end

function Actor:post(msg) return raw.post(self.h, msg) end
function Actor:recv(timeout_ms) return raw.recv(self.h, timeout_ms) end
function Actor:status() return raw.status(self.h) end
function Actor:kill() raw.kill(self.h); return raw.join(self.h) end
function Actor:stop()
  raw.stop(self.h)
  return raw.join(self.h)
end

-- ---- jobs: a persistent pool that runs submitted functions (BSWARM-95) ----
--
-- jobs(opts) -> pool                     opts.slots (default_slots()), opts.label
--   pool:submit(fn_source, arg) -> job   fn_source RETURNS a function; it is
--                                        called with arg on some worker thread
--   job:done() -> bool                   job:result() -> ok, value | false, err
--   pool:wait(job[, timeout_s]) -> ok, value   | nil, "timeout"
--   pool:wait_all([timeout_s])  -> true        | nil, "timeout"
--   pool:stats() -> { slots, submitted, completed, pending }
--   pool:close()                         stop and join every worker
--
-- venus's job_submit/job_wait_all on lworker threads, where map() is a one-shot
-- parallel-for. Jobs go onto one shared fabric queue, so an idle worker takes
-- the next job whichever worker was woken; each submit wakes one worker in turn
-- and a woken worker drains the queue, so no job waits behind a busy worker
-- while another sleeps. Completions come back as worker posts, delivered on
-- this loop by the pool's on_message async -- the same async wakes a scheduler
-- sleeping in uv.run, so on an actor `work.await(job)` and pool:wait() yield
-- "io" instead of blocking the loop. Off an actor they pump the loop.
--
-- Args and results cross as JSON: strings, numbers, booleans and plain tables.
local Pool = {}
Pool.__index = Pool
local Job = {}
Job.__index = Job

function Job:done() return self.pool.results[self.id] ~= nil end
function Job:result()
  local r = self.pool.results[self.id]
  if r == nil then return nil, "pending" end
  if r.ok then return true, r.r end
  return false, r.r
end

function M.jobs(opts)
  opts = opts or {}
  local json = require("json")
  local slots = math.max(1, math.floor(tonumber(opts.slots) or M.default_slots()))
  M._seq = (M._seq or 0) + 1
  local seq = M._seq
  local inq = "workers.jobs." .. seq .. ".in"
  local pool = setmetatable({ inq = inq, slots = slots, workers = {}, results = {},
                              next_id = 0, submitted = 0, completed = 0, rr = 0 }, Pool)
  local wsrc = ([=[
local json = require("json")
local cache = {}
local function compile(src)
  local f = cache[src]
  if f then return f end
  local chunk, err = load(src, "=job")
  if not chunk then error(err, 0) end
  f = chunk()
  if type(f) ~= "function" then error("job source must return a function", 0) end
  cache[src] = f
  return f
end
while true do
  local v = worker.recv()
  if v == nil then return "stopped" end -- stop() wakes a blocked recv
  while true do
    local m = bus.pull(%q)
    if not m then break end
    local j = json.decode(m)
    local ok, r = pcall(function() return compile(j.src)(j.arg) end)
    worker.post(json.encode({ id = j.id, ok = ok, r = ok and r or tostring(r) }))
  end
end
]=]):format(inq)
  local session = require("events").session_id()
  local function on_message(m)
    local ok, r = pcall(json.decode, m)
    if ok and type(r) == "table" and r.gate then
      if not pool.closed then answer_gate(pool.workers, r, session) end
    elseif ok and type(r) == "table" and r.id and pool.results[r.id] == nil then
      pool.results[r.id] = { ok = r.ok, r = r.r }
      pool.completed = pool.completed + 1
    end
  end
  for i = 1, slots do
    pool.workers[i] = raw.spawn(pool_gate("worker.post", "workers.jobs." .. seq, i) .. wsrc,
      { on_message = on_message, kind = "jobs", label = (opts.label or "jobs") .. " " .. i })
  end
  return pool
end

function Pool:submit(fn_source, arg)
  assert(not self.closed, "jobs: pool is closed")
  assert(type(fn_source) == "string", "jobs.submit: fn_source must be a Lua source string")
  self.next_id = self.next_id + 1
  local id = self.next_id
  bus.push(self.inq, require("json").encode({ id = id, src = fn_source, arg = arg }))
  self.submitted = self.submitted + 1
  self.rr = self.rr % #self.workers + 1
  raw.post(self.workers[self.rr], 1)
  return setmetatable({ id = id, pool = self }, Job)
end

-- Wait until pred() holds: yield "io" on a scheduler actor (the completion
-- async wakes the loop the scheduler sleeps in), else pump this loop.
-- drive: also resume ready scheduler actors while pumping. An actor
-- coordinator's swarm tools run as scheduler actors on this thread (spawn's
-- children, await's mailbox wait); a caller that is not itself on the
-- scheduler is then the only thing that would ever resume them.
local function wait_until(pred, timeout_s, drive)
  local uv = require("uv")
  local deadline = timeout_s and (uv.hrtime() + timeout_s * 1e9) or nil
  local work = require("work")
  local yield = work.offloop_ok()
  local timer
  while not pred() do
    if deadline and uv.hrtime() >= deadline then
      if timer then timer:close() end
      return false
    end
    if yield then
      -- bound the sleep, so a timeout is noticed with no completion to wake us
      if deadline and not timer then
        timer = uv.new_timer()
        timer:start(math.max(1, math.floor((deadline - uv.hrtime()) / 1e6)), 0, function() end)
      end
      coroutine.yield("io", nil)
    else
      if deadline and not timer then
        timer = uv.new_timer()
        timer:start(math.max(1, math.floor((deadline - uv.hrtime()) / 1e6)), 0, function() end)
      end
      if drive then
        local sched = require("sched")
        sched.resume_ready()
        if pred() then break end
        -- someone still runnable (fresh mail, a plain yield): drain IO without
        -- sleeping, or a ready actor would wait for an unrelated wakeup
        if sched.count() > 0 and sched.classify() then uv.run("nowait") else require("proc").turn() end
      else
        require("proc").turn()
      end
    end
  end
  if timer then timer:close() end
  return true
end

M.wait_until = wait_until

function Pool:wait(job, timeout_s)
  if not wait_until(function() return job:done() end, timeout_s) then return nil, "timeout" end
  return job:result()
end

function Pool:wait_all(timeout_s)
  if not wait_until(function() return self.completed >= self.submitted end, timeout_s) then
    return nil, "timeout"
  end
  return true
end

function Pool:stats()
  return { slots = self.slots, submitted = self.submitted, completed = self.completed,
           pending = self.submitted - self.completed }
end

function Pool:close()
  if self.closed then return end
  self.closed = true
  for _, h in ipairs(self.workers) do raw.stop(h) end
  for _, h in ipairs(self.workers) do raw.join(h) end
  while bus.pull(self.inq) do end -- jobs nobody took
end

-- ---- the coordinator on an actor (Phase 4, BSWARM-83) ----------------------
--
-- coordinator(prompt, opts) -> handle
--
-- One agent turn -- the model round trips AND every tool it calls -- run on
-- its own worker thread, so the main thread only receives events. This is
-- the agent-free-main shape from docs/actors-and-bus.md: a tool that spins
-- the CPU for seconds, or a turn that wedges, costs the main loop nothing,
-- and the worker's safepoint kill reaches it even mid-spin. (agents() runs
-- turns on threads too, but as a batch that returns only text: no events,
-- no steering, no transcript.)
--
-- opts:
--   messages    transcript to continue (plain tables; crosses as JSON)
--   model, effort, max_rounds   as run_on takes them
--   setup       Lua SOURCE run on the worker before the turn; it may register
--               tools, and may RETURN a table merged into run_on's opts (a
--               scripted `stream` for a hermetic test). Source, not a
--               function: nothing Lua crosses a thread.
--   on_event(ev) called on this loop for each event:
--               {kind="text", text=}  a streamed delta
--               {kind="tool", name=}  a tool call starting
--               {kind="steered"}      a steer reached the session inbox
--               {kind="done", text=, messages=}  the turn finished
--               {kind="error", error=}           the turn raised
--   label       for the worker roster
--   id          the agent id the control plane knows it by (default
--               "coordinator-N"); supervisor.steer/inspect/kill/pause/resume
--               address the actor by it, as they do a swarm agent
--   main_tools  names of tools the actor calls back to THIS thread to run:
--               the swarm tools (spawn, await, send, ...) and MCP tools live
--               only here. Default: every tool this thread has registered
--               that a worker does not run (runs_here); {} for none. The
--               actor's own gate (perm.wrap_run) decides each call first,
--               unless main_run admits them; this side runs only names on the
--               list. They run as one scheduler actor whose id
--               is the coordinator's mailbox (a thread row, made on the
--               first call), so spawn parents its children there and await
--               receives their results. They need a driver: handle:wait, or
--               a scheduler this thread is already running.
--   thread_row  false: run main tools under a synthetic (negative) mailbox
--               instead of a new thread row.
--   inline      true: do not start a scheduler actor per main-tool call;
--               queue it for the owner to run with handle:serve_pending()
--               inside a scheduler actor of its own. A spawned child on an
--               actor does this from its parked scheduler actor, so a spawn
--               from the child parents the grandchild under the child's own
--               id and await receives on the child's own mailbox.
--   main_run    fn(name, input) that runs a main-thread tool (default
--               bog.tools.run): a child passes its main-side run_tool, so
--               its pack pin and MCP project filters apply as on main. It
--               admits what it runs, so the actor does not.
--   here        names of the built-ins the actor runs itself; any other name
--               neither here nor in main_tools is taken out of its registry.
--               Default: all it has
--   agent       { id, run_id, parent_id, workdir, skill_pin }: whose turn it
--               is, for what the actor records, claims and remembers
--   system      the system prompt: text or system blocks (built on this thread)
--   offer       the tool schemas to offer the model, exactly as this thread
--               would ({name, description, input_schema} each); default the
--               allow-set read from the actor's registry
--   live_transcript  true: each run_on checkpoint on the actor posts
--               { kind = "transcript", from =, tail =, save = true } to
--               on_event, and each model call posts one without save (the
--               prompt so far), so the owner's copy follows the turn
--   checkpoint_fn  with live_transcript: fn() run here at each of the
--               actor's checkpoints, which waits for it (from serve_pending
--               when inline). If it raises, the actor's turn stops there and
--               handle.stop_err holds what it raised.
--   relay       event names the actor posts back for on_event as
--               { kind = "event", name =, data = } (session_turn re-emits them)
--   tool_input  true: each { kind = "tool" } event carries the call's input
--   think       true: the model's reasoning comes back as { kind = "think", text = }
--   on_compact  true: a compaction comes back as { kind = "compact", summary = }
--   on_log      fn(text): a notice the turn logs (a retried request);
--               default bog.log
--   allow       list of tool names: the only ones offered and run
--   perm        plain permission state the actor's gate decides with
--   perm_chain  a whole chain of them ({state=, allow=, ask=}, invoke.portable),
--               rebuilt on the actor as one chain of contexts, so the
--               strictest verdict wins as on main; policy scopes ride in a
--               state's policy_scopes
--   approve     fn(name, input, why) -> approved, reason, by: the agent's
--               interactive approver (invoke.approver). A chain link marked
--               ask sends each ask the actor's gate raises back here as a
--               message; this runs it (in a scheduler coroutine, or from
--               serve_pending when inline, so it may park on an approval
--               bar) and posts the answer back. Without it an ask is refused.
--               An ask with no approver on the actor goes to this thread's
--               approval providers (perm.add_provider) as they stand when
--               the ask is made, then to the headless policy, the order
--               invoke.call keeps on main.
--   main_gate   true: the actor runs no gate of its own; every tool call
--               (main_tools must name them all) comes back to main_run,
--               which admits and runs it under the agent's full context.
--               For a chain with no plain form (invoke.main_gated).
--   workdir     a worktree child's directory: each tool's paths are made
--               absolute under it (perm.in_workdir) before the gate judges
--               them, and bash starts there, as the child's main-side
--               run_tool and tools.bash_dir do on main. The worktrees this
--               thread has registered under their parents' workspaces
--               (perm.child_roots, threadkids.claim_root) go along, so the
--               actor's guards judge the child's tree as main's would
--   session     plain session fields run_on enforces (token_budget,
--               deadline_at, effort, max_tokens, ...)
--   inbox       steers already queued for the first request
--   run_id, parent_id   telemetry lineage, as agent_opts sets them
--   A nil prompt continues opts.messages with no new user turn. The done
--   event carries run_on's stop reason as ev.stop.
--
-- handle:steer(text)   queue guidance; the actor folds it into its next model
--                      request (the same sess.inbox supervisor.steer uses).
--                      What no request took goes to opts.on_unread(list) when
--                      the handle closes (unread_to(sess): back into its inbox)
-- handle:wait([timeout_s]) -> text, messages | nil, err
--                      yields on a scheduler actor, pumps this loop otherwise
-- handle:kill()        preempt at the next safepoint and join
-- handle:pause() / handle:resume() / handle:status() / handle:close()
local Coord = {}
Coord.__index = Coord

-- Live actor coordinators by agent id. The supervisor looks here when an id is
-- not a swarm agent, so one control plane reaches both kinds. Main thread only,
-- like the handles in it. An entry stays until close()/kill(), so a finished
-- turn still inspects as "done" until its owner lets it go.
M.coordinators = {}
local coord_n = 0

-- The plain part of this thread's permission state (the floor every chain is
-- decided against), for the actor to stand on. If any key holds code there is
-- no plain form, and the actor keeps its own fresh (non-interactive) state.
local FLOOR_KEYS = { "mode", "approve_all", "tool_policy", "rules", "guards", "headless", "workspace" }
local function plain_copy(v, depth)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then return v end
  if t ~= "table" or depth > 8 then return nil end
  local out = {}
  for k, x in pairs(v) do
    if type(k) == "string" or math.type(k) == "integer" then
      local c = plain_copy(x, depth + 1)
      if c == nil and x ~= nil then return nil end   -- part of it is code: not portable
      out[k] = c
    end
  end
  return out
end
local function perm_floor()
  local P = package.loaded.perm
  if not (P and P.state) then return nil end
  local st, out = P.state(), {}
  for _, k in ipairs(FLOOR_KEYS) do
    local c = plain_copy(st[k], 0)
    if c == nil and st[k] ~= nil then return nil end
    out[k] = c
  end
  return out
end

-- Whether this thread has approval providers (perm.add_provider) for an
-- actor's ask to reach. Read per ask, not when the coordinator starts: a
-- reviewer that registers while a long turn runs takes that turn's next ask,
-- as it would on main, and one removed meanwhile is no longer asked.
local function providers_live()
  local P = package.loaded.perm
  return P and type(P.providers) == "table" and next(P.providers) ~= nil
end

-- The built-in tools an agent's turn on a worker runs there. They work on
-- files, processes, git, the web and the store and keep nothing in the Lua
-- state, so it does not matter which state runs them, and they are most of a
-- turn's CPU time. Every other tool runs on the main thread: one that is
-- registered late (tracker, test_run, an extension's, an MCP server's), one
-- that replaced a built-in, one whose code needs the restricted allocator, and
-- one that reads or changes what the main thread holds (define_tool, on_event,
-- goap's actions). So a tool that is missing here is slower, never absent.
-- "files": on main as well while something there stands in for the disk.
M.HERE = {
  read = "files", list = "files", write = "files", edit = "files", multi_edit = "files",
  apply_patch = "files", code_search = "files", symbol_search = "files", find_references = "files",
  code_index = true, bash = true, checkpoint = true, restore = true, git_diff = true, history = true,
  remember = true, recall = true, forget = true, sql = true, web_fetch = true,
}

-- runs_here(name) -> may a worker state run this tool for an agent of this one?
function M.runs_here(name)
  local T, kind = bog.tools, M.HERE[name]
  local d = T.registry[name]
  if not kind or d == nil or d ~= T.builtin[name] then return false end
  return kind ~= "files" or not (T.read_source or T.write_sink) and require("toolfs").is_local()
end

-- The default main_tools: what a worker state cannot run itself.
local function default_main_tools()
  local names = {}
  for name in pairs(bog and bog.tools and bog.tools.registry or {}) do
    if not M.runs_here(name) then names[#names + 1] = name end
  end
  return names
end

-- The plain-data half of each main tool's descriptor, for the actor to offer
-- the model when its own registry has no such tool (an MCP tool).
local function main_tool_specs(list)
  local reg = bog and bog.tools and bog.tools.registry or {}
  local specs, allowed = {}, {}
  for _, name in ipairs(list) do
    local d = reg[name]
    if d then
      allowed[name] = true
      -- defer decided here, where the tool's backing is configured: the
      -- actor's tool_search reads it to keep the tool out of the deferred set
      local defer = d.defer
      if type(defer) == "function" then
        local ok, v = pcall(defer)
        if ok then defer = v else defer = nil end
      end
      if type(defer) ~= "boolean" then defer = nil end
      specs[name] = { description = d.description, input_schema = d.input_schema, effect = d.effect,
        defer = defer }
    end
  end
  return specs, allowed
end

local COORD_SRC = [==[
local json = require("json")
local cfg = json.decode(worker.arg)
-- one store connection per thread: the main state's bog.db cannot cross
if bog.store and bog.store.open and not bog.db then pcall(bog.store.open) end
require("principals").act_as(cfg.principal)
bog.project = cfg.project -- what this turn remembers, recalls and records is the project's its owner is in
pcall(function() require("embedsource").attach() end)
local sess = { messages = cfg.messages or {}, inbox = cfg.inbox or {} }
-- a spawned child's session limits (token_budget, deadline_at, effort, ...):
-- run_on enforces them off the session, so they ride along as plain data
for k, v in pairs(cfg.session or {}) do
  if sess[k] == nil then sess[k] = v end
end
if cfg.model then sess.model = cfg.model end
-- Images main claimed for this session (images.claim): the put that made
-- them claimable happened on main, so this state could not claim them itself.
local function grant(list)
  if type(list) ~= "table" or not list[1] then return end
  local I = require("images")
  for _, sha in ipairs(list) do I.grant(sess, sha) end
end
grant(cfg.images)
-- The process's permission state is the floor of every chain (invoke.call
-- decides it as well as the agent's own states). This state's own would be a
-- fresh non-interactive "smart", stricter than the floor the same turn has
-- on main, so a write main allows would be refused here. It takes main's
-- instead: the same floor, never a wider one. process_local keeps it from
-- being persisted as the user's mode.
if bog.perm and type(cfg.floor) == "table" then
  bog.perm.ignored_noted = true -- no saved mode is ignored here: the owner's applies
  local g = bog.perm.state()
  for k, v in pairs(cfg.floor) do g[k] = v end
  g.hydrated, g.process_local = true, true
end
-- the rules its owner loaded, not what the file says by now (perm.load_rules)
if bog.perm and type(cfg.user_rules) == "table" then
  bog.user_rules, bog.perm.rules = cfg.user_rules, cfg.user_rules
end
-- bash and sys.exec here run under the sandbox the owner is under
require("jail").inherit(cfg.sandbox)
-- cfg.agent: whose turn this is, for what looks that up by the running agent
-- (telemetry, claims, the skill versions a worker of its own would inherit).
if type(cfg.agent) == "table" then
  bog.sched, bog.thread = require("sched"), require("thread")
  local rec = cfg.agent
  rec.session = sess
  bog.thread.live_recs[rec.id] = rec
end
local run_opts = {}
local function emit(ev) worker.post(json.encode(ev)) end
-- A notice this turn logs (a retried request) is the owner's to show: written
-- to the terminal from here it lands on top of a full-screen chat.
bog.log = function(msg) pcall(emit, { kind = "log", text = tostring(msg) }) end
-- this turn's OTLP spans leave through the main thread's exporter
require("otlp").join(cfg.otlp, function(s) emit({ kind = "span", span = s }) end)
-- What it was given to fold into a request, in all: less what still waits in
-- sess.inbox, that is what the model has been told (sess_state's `told`).
local given = #sess.inbox
local function take(msg)
  if type(msg) == "table" and type(msg.steer) == "string" then
    given = given + 1
    sess.inbox[#sess.inbox + 1] = msg.steer
    emit({ kind = "steered" })
  end
end
-- Tools the main thread owns (spawn/await and the rest of the swarm set, MCP
-- tools): this state has no `swarm` or `mcp` (lworker.c denies them), so
-- each is a stub that asks the main thread to run it and blocks for the
-- reply. Calls are strictly one at a time -- the turn waits on each -- which
-- is what lets the main side run them all as one scheduler actor whose id is
-- this coordinator's mailbox. Steers that arrive meanwhile are kept. The
-- wait is a Lua loop over a short recv, so a kill or pause still reaches it
-- at a safepoint.
local call_n = 0
local function ask_main(kind, fields)
  call_n = call_n + 1
  local cid = call_n
  local ev = { kind = kind, cid = cid }
  for k, v in pairs(fields) do ev[k] = v end
  emit(ev)
  while true do
    local m, why = worker.recv(50)
    if m == nil then
      if why == "stop" then
        -- the owner stopped or killed the turn while the call was out on
        -- main: its outcome is not this turn's to report, so the turn ends
        -- as a killed one would (effects.cut_off), recording nothing more
        error(require("effects").cut_off("coordinator stopped while " .. tostring(fields.name)
          .. " waited on the main thread"), 0)
      end
    else
      local ok, msg = pcall(json.decode, m)
      if ok and type(msg) == "table" and msg.reply == cid then grant(msg.images); return msg.result end
      if ok then take(msg) end
    end
  end
end
-- trace: the tool span open here, so what the main thread records for the call
-- nests under it.
local function call_main(name, input)
  return ask_main("call", { name = name, input = input, trace = require("otlp").context() })
end
local function stub(name, d)
  bog.tools.register(name, {
    description = d.description or name,
    input_schema = d.input_schema or { type = "object" },
    effect = d.effect,
    defer = d.defer,
    on_main = true, -- nothing runs in this state (invoke.lua's allocator check)
    run = function(input) return call_main(name, input) end,
  })
end
-- cfg.here: the tools this turn runs in this state. Any other the main thread
-- does not name either is gone there, so it is gone here. A table of this
-- turn's own: tools.lua's reads the project tools of the directory asked from,
-- and those are the main thread's.
do
  local reg, kept = bog.tools.registry, {}
  if type(cfg.here) == "table" then
    for _, name in ipairs(cfg.here) do kept[name] = bog.tools.builtin[name] or reg[name] end
  else
    for name, d in pairs(reg) do kept[name] = d end
  end
  bog.tools.registry = kept
end
for name, d in pairs(cfg.main_tools or {}) do stub(name, d) end
if cfg.setup then
  local chunk = assert(load(cfg.setup, "=coordinator.setup"))
  run_opts = chunk() or {}
end
if run_opts.effort == nil then run_opts.effort = cfg.effort end
if run_opts.max_rounds == nil then run_opts.max_rounds = cfg.max_rounds end
if run_opts.run_id == nil then run_opts.run_id = cfg.run_id end
if run_opts.parent_id == nil then run_opts.parent_id = cfg.parent_id end
-- A model handoff (threadmodel.view) as data: the same request view main
-- would apply, rebuilt here, so each request sends the summary in place of
-- the messages before the switch.
if run_opts.messages_view == nil and type(cfg.handoff) == "table" then
  run_opts.messages_view = require("threadmodel").view(cfg.handoff)
end
-- Specialist dispatch was decided on main before the turn came here (an
-- actor has no swarm to hand it to).
run_opts.no_dispatch = true
-- The system prompt is built on the main thread, where the agent's record
-- lives; only its text crosses.
if run_opts.system == nil and (type(cfg.system) == "string" or type(cfg.system) == "table") then
  run_opts.system = function() return cfg.system end
end
-- The exact tool list the main thread would offer this turn (its profile,
-- plan mode, chat mode), not this state's registry read again.
if run_opts.tools == nil and type(cfg.offer) == "table" then
  run_opts.tools = function() return cfg.offer end
end
-- cfg.live_offer: the owner builds the system prompt and the tool list for
-- every request, as run_on does on main, so a tool loaded mid-turn (load_tools,
-- a profile, a graph tool) and a prompt that changed are the ones sent.
if cfg.live_offer then
  local sys0, tools0 = run_opts.system, run_opts.tools
  run_opts.system = function()
    local r = ask_main("offer", { what = "system" })
    if type(r) == "table" and r.value ~= nil then return r.value end
    return sys0 and sys0() or nil
  end
  run_opts.tools = function()
    local r = ask_main("offer", { what = "tools" })
    if type(r) == "table" and type(r.value) == "table" then
      -- one that main got since this turn began: main runs it
      for _, t in ipairs(r.value) do
        if t.input_schema and not bog.tools.registry[t.name] then stub(t.name, t) end
      end
      return r.value
    end
    return tools0 and tools0() or {}
  end
end
-- The processes this turn's tools start (bash, a build) are in this
-- state's proc registry, out of reach of the main thread's. Each start and
-- exit is reported, so a kill of this actor, or a stopping process
-- (proc.kill_all), takes them down with it.
require("proc").on_live = function(pid, on)
  pcall(emit, { kind = "proc", pid = pid, on = on or nil })
end
-- cfg.model_gate: the owner's model:request hooks (a budget cap, a policy)
-- and credential providers decide each request this turn makes, as they
-- would on main. Registered
-- only on this state, which no other code shares; a hook that fails on main
-- refuses, fail-closed.
if cfg.model_gate then
  require("events").on("model:request", function(_, data)
    local r = ask_main("gate", { data = data })
    if type(r) == "table" and r.deny then return { deny = true, reason = r.reason } end
    return nil
  end, { desc = "coordinator: model:request decided on the main thread" })
  -- and the owner's credential providers choose each request's key: with
  -- auth.exclusive there, this state's environment or store is never read
  require("credentials").add(function(req)
    local r = ask_main("gate", { cred = req })
    if type(r) ~= "table" then return nil, "no answer from the main thread's credential providers" end
    if r.err then return nil, r.err end
    if type(r.key) == "string" then return { key = r.key } end
    if type(r.account) == "string" then return { secret = r.secret, account = r.account, slot = r.slot } end
    if type(r.secret) == "string" then return { secret = r.secret } end
    if r.none == true then return { none = true } end
    return nil
  end, "main thread")
end
-- The owner's tool:authorize handlers (an extension's policy) decide each call
-- this state admits, as they would on main (BSWARM-109). One that fails there,
-- or a call that cannot be sent, refuses. A main tool's stub is not asked
-- about here: main admits the call it runs, and asks its handlers then.
require("events").on("tool:authorize", function(_, data)
  local d = bog.tools.registry[data.name]
  if d and d.on_main then return nil end
  local r = ask_main("gate", { authorize = data })
  if type(r) ~= "table" then return { deny = true, reason = "no answer from the main thread's authorization handlers" } end
  if r.deny then return { deny = true, reason = r.reason } end
  return nil
end, { desc = "coordinator: tool:authorize decided on the main thread" })
-- Events the main thread's listeners need from this turn (turn:start/end,
-- model:usage, ...): posted back to be emitted there under the main session.
for _, name in ipairs(type(cfg.relay) == "table" and cfg.relay or {}) do
  require("events").on(name, function(_, data)
    pcall(function() emit({ kind = "event", name = name, data = data }) end)
  end, { desc = "coordinator: relay to the main thread" })
end
-- An allow-set narrows the actor to the tools its agent was given: only they
-- are offered, and the gate below refuses any other name the model sends.
local allow
if type(cfg.allow) == "table" then
  allow = {}
  for _, n in ipairs(cfg.allow) do allow[n] = true end
  if run_opts.tools == nil then
    run_opts.tools = function()
      local out = {}
      for _, n in ipairs(bog.tools.names()) do
        local d = bog.tools.allowed(allow, n) and bog.tools.registry[n]
        if d then
          out[#out + 1] = { name = n, description = d.description or "",
            input_schema = d.input_schema or { type = "object", properties = {} } }
        end
      end
      return out
    end
  end
end
-- A worktree child works in its own directory. On main its run_tool rewrites
-- paths and tools.agent_workdir finds its record; this state has neither, and
-- runs only this one turn, so its tools work in the worktree outright.
local workdir = type(cfg.workdir) == "string" and cfg.workdir ~= "" and cfg.workdir or nil
if workdir then
  local T = require("tools")
  T.agent_workdir = function() return workdir end
  if bog.perm and type(cfg.child_roots) == "table" then bog.perm.child_roots = cfg.child_roots end
end
local on_tool = run_opts.on_tool
run_opts.on_tool = function(name, input)
  -- cfg.tool_input: the owner runs its own on_tool hook with the input (a
  -- front end's tool marker), as run_on would call it on main
  emit({ kind = "tool", name = name, input = cfg.tool_input and input or nil })
  if on_tool then on_tool(name, input) end
end
-- The owner's reasoning sink and compaction notice are code on its thread:
-- what they would be called with goes back to it instead.
if cfg.think and run_opts.on_think == nil then
  run_opts.on_think = function(t)
    if t and t ~= "" then emit({ kind = "think", text = t }) end
  end
end
if cfg.on_compact and run_opts.on_compact == nil then
  run_opts.on_compact = function(summary)
    emit({ kind = "compact", summary = type(summary) == "string" and summary or nil })
  end
end
-- Steers are drained at the turn's own safepoints rather than by an
-- onmessage callback: the callback only runs when the worker's loop turns,
-- and a tool round followed by the next request need not turn it, so a steer
-- sent during a long tool would miss the request it was meant for. Draining
-- after every tool and before every request puts it in sess.inbox in time
-- for run_on to fold it in.
local function drain()
  while true do
    local m = worker.recv(0)
    if m == nil then return end
    local ok, msg = pcall(json.decode, m)
    if ok then take(msg) end
  end
end
-- cfg.perm: the agent's own permission state (mode, rules, workspace), so
-- the actor is gated as the agent would be on main, not by this thread's
-- default.
local run_tool = run_opts.run_tool
if not run_tool and cfg.main_gate then
  -- A chain only the main thread can decide (invoke.main_gated): no gate
  -- here would be right, a fresh one would be wrong both ways, so every call
  -- goes back and main admits and runs it under the agent's own context.
  run_tool = call_main
end
-- Asks no approver answers reach main's approval providers (perm.add_provider)
-- first, as they would on main: this state has none of its own. Main says
-- whether one took the ask; if none did, this state's headless policy
-- decides, as main's would. base: a profile agent's ask, which main gives
-- only to providers that take those. Always installed, so main's providers
-- are the ones registered when the ask is made; with none, main answers at
-- once without queueing the ask behind anything.
if bog.perm and bog.perm.add_provider then
  local answers = setmetatable({}, { __mode = "k" })
  bog.perm.add_provider("main-thread", {
    base = true,
    applies = function(rec)
      local r = ask_main("provider", { name = rec.name or rec.tool, input = rec.input,
        why = rec.why, base = rec.base == true, tool_use_id = rec.tool_use_id })
      if type(r) ~= "table" or r.none then return false end
      answers[rec] = r
      return true
    end,
    on_ask = function(rec)
      local r = answers[rec] or {}
      rec.approval = type(r.by) == "table" and r.by or nil
      return { decision = r.approved == true and "approve" or "reject",
        reason = type(r.reason) == "string" and r.reason or nil }
    end,
  })
end
if not run_tool and bog.perm and type(cfg.perm_chain) == "table" and cfg.perm_chain[1] then
  -- The agent's chain rebuilt as one chain of contexts, root first, decided
  -- in one admission as invoke.call decides it on main: every state, the
  -- strictest verdict, and at most one ask. (Gates nested one per link would
  -- re-decide the outer states inside the inner call and ask twice.)
  -- A chain whose agent has an interactive approver on main (link.ask,
  -- invoke.portable) sends each ask there as a message and waits for the
  -- answer; the approver runs as the agent, parking on the same approval bar.
  local invoke = require("invoke")
  local approve = function(name, input, why)
    local r = ask_main("approve", { name = name, input = input, why = why })
    if type(r) ~= "table" then return false, "no answer from the main thread" end
    return r.approved == true, type(r.reason) == "string" and r.reason or nil,
      type(r.by) == "table" and r.by or nil
  end
  local ctx
  for _, link in ipairs(cfg.perm_chain) do
    local set = type(link.allow) == "table" and next(link.allow) and link.allow or nil
    ctx = invoke.context({ state = link.state or {}, allow = set,
      approve = link.ask and approve or nil, base = link.base == true,
      owns_mode = link.owns_mode == true }, ctx)
  end
  run_tool = function(name, input)
    for _, link in ipairs(cfg.perm_chain) do
      local set = link.allow
      if type(set) == "table" and next(set) and not bog.tools.allowed(set, name) then
        return "Tool error: " .. tostring(name) .. " is not one of this agent's tools"
      end
    end
    return invoke.string(ctx, name, input)
  end
end
run_tool = run_tool
  or (bog.perm and bog.perm.wrap_run(bog.tools.run, cfg.perm or bog.perm.state()))
  or bog.tools.run
run_opts.run_tool = function(name, input)
  if allow and not bog.tools.allowed(allow, tostring(name)) then
    drain()
    return "Tool error: " .. tostring(name) .. " is not one of this agent's tools"
  end
  -- cfg.main_admits: a tool of the main thread's is admitted there, under the
  -- agent's whole context, and only there: decided here as well, an approver
  -- would be asked twice about one call. A name neither side has is main's to
  -- refuse.
  if cfg.main_admits then
    local d = bog.tools.registry[name]
    if not d or d.on_main then
      local res = call_main(name, input)
      drain()
      return res
    end
  end
  -- before the gate, so it judges the absolute path the tool will open
  if workdir and bog.perm and bog.perm.in_workdir then input = bog.perm.in_workdir(workdir, name, input) end
  local res = run_tool(name, input)
  drain()
  return res
end
-- What run_on keeps on the session besides its messages (tokens spent, turn
-- and tool-round counts, a context window learned from a served request, the
-- tools tool_search selected, which a fork inherits):
-- the owner's session is the one a status line, a cost report or the next
-- turn reads, so it goes back with the transcript.
local function sess_state()
  return { usage = sess.usage, _turns = sess._turns, _tools = sess._tools,
    context_limit = sess.context_limit, _compacted_n = sess._compacted_n,
    _tool_select = sess._tool_select, usd = require("limits").spent(sess), told = given - #(sess.inbox or {}) }
end
-- cfg.live_transcript: the owner keeps the transcript as the turn goes
-- (session_turn), so every checkpoint run_on makes posts what changed: the
-- messages from the first one that may have changed (the last one sent can
-- gain tool results) to the end.
local post_tail
if cfg.live_transcript then
  local sent, held, checkpoint = 0, nil, run_opts.checkpoint
  post_tail = function(save)
    -- a compaction puts a new list in place of the old one: all of it goes,
    -- or the owner would keep the old messages under the new last one
    if sess.messages ~= held then sent, held = 0, sess.messages end
    local from = math.max(1, math.min(sent, #sess.messages))
    local tail = {}
    for i = from, #sess.messages do tail[#tail + 1] = sess.messages[i] end
    emit({ kind = "transcript", from = from, tail = tail, save = save or nil, state = sess_state() })
    sent = #sess.messages
  end
  run_opts.checkpoint = function()
    if cfg.live_checkpoint then
      -- the owner's checkpoint runs on main before this turn goes on, as it
      -- would inside run_on there: one that raises (a parked approval ends
      -- the turn that way) stops this turn before its next request
      post_tail(false)
      local r = ask_main("checkpoint", { name = "checkpoint" })
      if type(r) == "table" and r.err ~= nil then error(r.err, 0) end
    else
      post_tail(true)
    end
    if checkpoint then checkpoint() end
  end
end
local stream = run_opts.stream or bog.api.stream_async
run_opts.stream = function(...)
  drain()
  -- run_on checkpoints only once the reply is in, so the prompt it just
  -- appended would reach the owner only then. A cancel during the reply
  -- kills this actor and the owner drops what it posts on the way out, so
  -- the prompt would be lost; on main it stays in the session. Post it now,
  -- unsaved, as main would hold it in memory.
  if post_tail then post_tail(false) end
  return stream(...)
end
drain()
local out = {}
local ok, err, stop = pcall(require("sched").drive, function()
  return bog.api.run_on(sess, cfg.prompt, function(t)
    if t and t ~= "" then out[#out + 1] = t; emit({ kind = "text", text = t }) end
  end, run_opts)
end, cfg.agent and cfg.agent.id)
if ok then
  -- stop is what the caller's exit contract reads (max_rounds, token_budget,
  -- deadline are failures there, not successes)
  emit({ kind = "done", text = table.concat(out), messages = sess.messages,
    stop = type(stop) == "string" and stop or nil, state = sess_state() })
else
  -- what the turn got to (at least the user's message), so an owner that
  -- keeps the transcript (session_turn) stores it as run_on would on main
  emit({ kind = "error", error = tostring(err), messages = sess.messages, state = sess_state() })
end
return ok and "done" or "error"
]==]

function M.coordinator(prompt, opts)
  opts = opts or {}
  -- nil continues opts.messages with no new user turn (a retry that rides
  -- an inbox nudge, as thread.attempts does)
  assert(type(prompt) == "string" or (prompt == nil and opts.messages),
    "workers.coordinator: prompt must be a string")
  assert(opts.setup == nil or type(opts.setup) == "string",
    "workers.coordinator: setup must be Lua source")
  local json = require("json")
  coord_n = coord_n + 1
  local id = opts.id or ("coordinator-" .. coord_n)
  assert(M.coordinators[id] == nil, "workers.coordinator: id " .. tostring(id) .. " is already live")
  -- step mirrors what supervisor.inspect reads off a swarm agent's session;
  -- the actor's session lives on another thread, so it is kept from events.
  local self = setmetatable({ id = id, events = {}, finished = false, steers = 0, steered = 0,
    said = {}, told = 0, on_unread = opts.on_unread, step = { turn = 1, tool_rounds = 0 } }, Coord)
  for i, t in ipairs(opts.inbox or {}) do self.said[i] = t end
  local specs
  specs, self.main_allowed = main_tool_specs(opts.main_tools or default_main_tools())
  self.thread_row = opts.thread_row ~= false
  self.inline, self.main_run, self.approve = opts.inline == true, opts.main_run, opts.approve
  self.image_sess = opts.image_session
  self.gate_session = opts.gate_session
  -- whose turn this is: its requests are judged, and its rows signed, as theirs
  local P = require("principals")
  self.principal = opts.gate_session ~= nil and P.of_session(opts.gate_session) or P.acting()
  -- offer: fn(what) -> the system prompt ("system") or tool list ("tools")
  -- for the next request, built here (live_offer). main_any: with main_gate,
  -- main_run admits every name, so one loaded mid-turn comes back here too.
  self.offer, self.main_any = opts.offer_fn, opts.main_any == true
  self.checkpoint = opts.checkpoint_fn
  if self.inline then self.calls = {} end
  local cfg = json.encode({ prompt = prompt, messages = opts.messages, model = opts.model,
    effort = opts.effort, max_rounds = opts.max_rounds, setup = opts.setup,
    main_tools = next(specs) and specs or nil,
    system = opts.system, allow = opts.allow, perm = opts.perm, perm_chain = opts.perm_chain,
    offer = opts.offer, relay = opts.relay, live_transcript = opts.live_transcript,
    live_checkpoint = (opts.live_transcript and opts.checkpoint_fn ~= nil) or nil,
    live_offer = opts.offer_fn ~= nil or nil,
    tool_input = opts.tool_input or nil, think = opts.think or nil, on_compact = opts.on_compact or nil,
    inbox = opts.inbox, workdir = opts.workdir, main_gate = opts.main_gate == true or nil,
    floor = perm_floor(), user_rules = plain_copy(require("perm").rules, 0), sandbox = require("jail").carry(),
    child_roots = opts.workdir and package.loaded.perm and package.loaded.perm.child_roots or nil,
    session = opts.session, run_id = opts.run_id, parent_id = opts.parent_id, principal = self.principal,
    here = opts.here, main_admits = opts.main_run ~= nil or nil, project = require("project").current(),
    agent = opts.agent,
    otlp = require("otlp").carry(),
    images = opts.images, handoff = opts.handoff, model_gate = opts.model_gate ~= false or nil })
  self.h = raw.spawn(COORD_SRC, {
    arg = cfg, kind = "coordinator", label = opts.label or id,
    on_message = function(m)
      -- Closed or killed: nothing more the actor says is the owner's. A kill
      -- joins the thread, and the join delivers what it posted on its way
      -- out (a transcript tail, a model reply it was reading); taken, that
      -- would be saved as the turn the cancel or drain had already ended.
      local ok, ev = pcall(json.decode, m)
      if not ok or type(ev) ~= "table" then return end
      -- a process the actor's tools started or saw exit: kept even once
      -- closed, so a kill can still stop what is left running
      if ev.kind == "proc" then
        if math.type(ev.pid) == "integer" then
          self.procs = self.procs or {}
          self.procs[ev.pid] = ev.on == true or nil
        end
        return
      end
      if self.closed then return end
      if ev.kind == "call" or ev.kind == "approve" or ev.kind == "provider" or ev.kind == "offer"
        or ev.kind == "gate" or ev.kind == "checkpoint" then
        return self:serve(ev)
      end
      if ev.kind == "span" then return require("otlp").accept(ev.span) end
      -- relayed events and transcript tails are the owner's to keep, not a
      -- log to hold for the life of the turn
      if ev.kind ~= "event" and ev.kind ~= "transcript" and ev.kind ~= "think" and ev.kind ~= "compact"
        and ev.kind ~= "log" then
        self.events[#self.events + 1] = ev
      end
      if ev.kind == "tool" then
        self.step.tool_rounds = self.step.tool_rounds + 1
        self.step.tool = ev.name
      elseif ev.kind == "steered" then
        -- the actor drains steers only after a tool returns or before a request
        self.steered, self.step.tool = self.steered + 1, nil
      elseif ev.kind == "text" then
        self.step.tool = nil
      end
      if type(ev.state) == "table" then
        self.state = ev.state
        if math.type(ev.state.told) == "integer" then self.told = ev.state.told end
      end
      if ev.kind == "done" then
        self.finished, self.text, self.messages, self.stop = true, ev.text, ev.messages, ev.stop
      elseif ev.kind == "error" then
        self.finished, self.err, self.messages = true, ev.error, ev.messages
      end
      if ev.kind == "done" or ev.kind == "error" then
        self.step.tool = nil
        self:release()
      end
      if ev.kind == "log" then (opts.on_log or bog.log)(tostring(ev.text))
      elseif opts.on_event then opts.on_event(ev) end
    end,
  })
  self.label = opts.label or id
  -- The delivery async is unref'd (lworker.c: deliveries must not hold the
  -- loop open), so a driver whose loop has nothing else referenced --
  -- sched.run with only io-parked actors, wait() with no timeout -- would see
  -- a dead loop, return from uv.run at once and never deliver an event. A
  -- referenced timer while the turn is live keeps the loop sleeping on it;
  -- the async still wakes it the moment an event lands.
  local uv = require("uv")
  self.keepalive = uv.new_timer()
  self.keepalive:start(1000, 1000, function() end)
  M.coordinators[id] = self
  return self
end

-- The mailbox the actor's main-thread tools run under: a thread row, so it
-- is an integer swarm id no agent already holds. A process with no store
-- gets a negative id (rows are positive), enough for spawn/await in memory.
local synthetic_mbox = 0
function Coord:mailbox()
  if self.mbox then return self.mbox end
  local ok, id = false, nil
  if self.thread_row then
    ok, id = pcall(function() return bog.store.thread_create{ title = self.label, status = "running" } end)
  end
  if ok and math.type(id) == "integer" then
    self.mbox = id
  else
    synthetic_mbox = synthetic_mbox - 1
    self.mbox = synthetic_mbox
  end
  return self.mbox
end

-- Run one main-thread tool call from the actor and post the result back. A
-- scheduler actor, not an inline call, because await yields "recv" until the
-- children's results arrive and spawn's children are actors too; inline, in
-- this on_message callback, neither could make progress.
local function reply(self, cid, res, imgs)
  if not self.closed then
    raw.post(self.h, require("json").encode({ reply = cid, result = res,
      images = imgs and imgs[1] and imgs or nil }))
  end
end

-- model:request and tool:authorize from the actor's turn: decided by this
-- thread's hooks (a budget, a policy), fail-closed as on main, under the owner's session id so
-- a per-session cap counts the turn it belongs to. Handlers may not yield,
-- so it is answered at once, from the delivery itself.
local function serve_gate(self, ev)
  if type(ev.cred) == "table" then
    -- the credential for one of the actor's requests: this thread's
    -- providers choose it (a broker, auth.exclusive), as they would here
    local C = require("credentials")
    if not C.active() then return reply(self, ev.cid, {}) end
    local req = ev.cred
    if self.gate_session ~= nil then req.session = self.gate_session end
    req.principal = self.principal
    local okr, cred, err = pcall(C.resolve, req)
    if not okr then return reply(self, ev.cid, { err = tostring(cred) }) end
    if err then return reply(self, ev.cid, { err = tostring(err) }) end
    if cred then
      return reply(self, ev.cid, { key = cred.key, secret = cred.secret, account = cred.account, slot = cred.slot,
        none = cred.none })
    end
    return reply(self, ev.cid, {})
  end
  -- a tool call the actor admits is asked as invoke.call asks it here (a
  -- handler's `false` is no opinion)
  if type(ev.authorize) == "table" then
    return reply(self, ev.cid, ask_here("tool:authorize", ev.authorize, self.gate_session))
  end
  return reply(self, ev.cid, ask_here("model:request",
    type(ev.data) == "table" and ev.data or {}, self.gate_session, true))
end

-- Run one call to completion in the CURRENT coroutine and post its result.
local function run_call(self, ev)
  local input = type(ev.input) == "table" and ev.input or {}
  if ev.kind == "approve" then
    -- An ask from the actor's gate, answered by the agent's own approver as
    -- on main. It may park (the TUI bar yields "approve" until a key), which
    -- is why it runs here, in a scheduler coroutine, and not in on_message.
    -- No approver, or one that raises, is a refusal: an ask fails closed.
    local yes, why, by = false, "no approver on the main thread for this agent"
    if self.approve then
      local ok, v, r, b = pcall(self.approve, ev.name, input, ev.why)
      if ok then yes, why, by = v == true, r, b else why = "approver failed: " .. tostring(v) end
    end
    return reply(self, ev.cid, { approved = yes, reason = type(why) == "string" and why or nil,
      by = type(by) == "table" and by or nil })
  end
  if ev.kind == "checkpoint" then
    -- the owner's checkpoint (live_checkpoint), the transcript it saves
    -- already in. What it raises stops the actor's turn, and the owner gets
    -- the error itself back (stop_err), not its text.
    local okc, e = pcall(self.checkpoint)
    if okc then return reply(self, ev.cid, {}) end
    if self.stop_err == nil then self.stop_err = e == nil and "checkpoint failed" or e end
    return reply(self, ev.cid, { err = tostring(e) })
  end
  if ev.kind == "offer" then
    local okf, v = pcall(self.offer, ev.what)
    if not okf then io.stderr:write("boggart: building the next request failed: ", tostring(v), "\n") end
    return reply(self, ev.cid, { value = okf and v or nil })
  end
  if ev.kind == "provider" then
    -- An ask the actor's gate had no approver for: this thread's approval
    -- providers see it as they would a call here (they may park, hence a
    -- scheduler coroutine). { none = true } when no provider took it, so the
    -- actor's headless policy decides, as main's would. A raise refuses.
    local P = require("perm")
    local okp, v, why, by = pcall(P.ask_providers, ev.name, input, ev.why, nil,
      { base = ev.base == true, tool_use_id = ev.tool_use_id })
    if not okp then
      return reply(self, ev.cid, { approved = false, reason = "approval provider failed: " .. tostring(v) })
    end
    if v == P.NO_PROVIDER then return reply(self, ev.cid, { none = true }) end
    return reply(self, ev.cid, { approved = v == true, reason = type(why) == "string" and why or nil,
      by = type(by) == "table" and by or nil })
  end
  -- whoever this thread has acting now, the call is the turn's
  local barred = require("principals").refused(self.principal)
  if barred then return reply(self, ev.cid, "Tool error: " .. barred) end
  local otlp = require("otlp")
  local prev = otlp.push(otlp.parse_traceparent(ev.trace) or otlp.current())
  local ok, res = pcall(self.main_run or bog.tools.run, ev.name, input)
  otlp.restore(prev)
  if not ok then res = "Tool error: " .. tostring(res) end
  if type(res) ~= "string" then res = require("json").encode(res) end
  -- an image the tool put (read of a png) is claimed for the owner's session
  -- here, where the put is, and granted to the actor's copy with the result
  local imgs = self.image_sess and require("images").claim(res, self.image_sess) or nil
  reply(self, ev.cid, res, imgs)
end

-- The same under the turn's own session, which is what the events of the call
-- (tool:before, an ask) name, as they would in run_on here.
local function run_as_owner(self, ev)
  if self.gate_session == nil then return run_call(self, ev) end
  local E = require("events")
  local prev = E.bind_session(self.gate_session)
  run_call(self, ev)
  E.bind_session(prev)
end

function Coord:serve(ev)
  if ev.kind == "gate" then return serve_gate(self, ev) end
  -- No provider on main right now: nothing could take the ask, and nothing
  -- may park, so the actor's headless policy decides without waiting for a
  -- scheduler sweep (or, inline, for the owner's serve_pending).
  if ev.kind == "provider" and not providers_live() then
    return reply(self, ev.cid, { none = true })
  end
  if ev.kind ~= "approve" and ev.kind ~= "provider"
    and not (ev.kind == "offer" and self.offer)
    and not (ev.kind == "checkpoint" and self.checkpoint)
    and not (self.main_any and type(ev.name) == "string")
    and not (type(ev.name) == "string" and self.main_allowed and self.main_allowed[ev.name]) then
    return reply(self, ev.cid, "Tool error: " .. tostring(ev.name) .. " is not a main-thread tool for this coordinator")
  end
  if self.inline then
    -- the owner runs it from its own scheduler actor (serve_pending)
    self.calls[#self.calls + 1] = ev
    return
  end
  local sched = require("sched")
  local mbox = self:mailbox()
  if sched.by_id[mbox] then
    return reply(self, ev.cid, "Tool error: a main-thread tool is already running for this coordinator")
  end
  sched.add(mbox, coroutine.create(function() run_as_owner(self, ev) end))
end

-- serve_pending() -> true if it ran a queued main-thread call (inline mode).
-- Runs in the caller's coroutine, which may yield inside the tool (await
-- yields "recv"), so call it from a scheduler actor.
function Coord:serve_pending()
  local ev = self.calls and table.remove(self.calls, 1)
  if not ev then return false end
  run_as_owner(self, ev)
  return true
end

-- Stop the main-thread tool still running for a killed or closed actor
-- (an await nobody will read).
local function stop_serving(self)
  local sched = package.loaded["sched"]
  if self.mbox and sched and sched.by_id[self.mbox] then sched.kill(self.mbox) end
end

function Coord:steer(text)
  assert(type(text) == "string" and text ~= "", "coordinator:steer needs text")
  local ok = raw.post(self.h, require("json").encode({ steer = text }))
  if ok then self.steers = self.steers + 1; self.said[#self.said + 1] = text end
  return ok
end

-- What was queued for the turn (opts.inbox, then every steer) and no request of
-- its took: it came after the last one, or the turn was stopped first. Handed to
-- opts.on_unread(list) once, when the handle closes.
local function hand_back(self)
  local left = table.move(self.said, self.told + 1, #self.said, 1, {})
  self.said, self.told = {}, 0
  if self.on_unread and left[1] then self.on_unread(left) end
end
-- unread_to(sess) -> an on_unread that puts them first in sess.inbox
local function unread_to(sess)
  return function(left) sess.inbox = table.move(sess.inbox or {}, 1, #(sess.inbox or {}), #left + 1, left) end
end
M.unread_to = unread_to

-- inspect() -> the record supervisor.inspect returns for a swarm agent:
-- { id, name, status, paused, queue = { mailbox, steer, total }, step,
--   messages, actor = true }. queue.steer counts steers posted that the actor
-- has not yet folded into its inbox; status is the worker's own (running,
-- paused, done, error, killed), "done"/"error" once the turn has reported.
function Coord:inspect()
  local status
  if self.finished then
    status = self.err == "killed" and "killed" or (self.err and "error" or "done")
  else
    status = raw.status(self.h)
    if status == "joined" then status = "stopped" end   -- closed before it reported
  end
  local pending = math.max(0, self.steers - self.steered)
  return {
    id = self.id, name = self.label, status = status, paused = status == "paused",
    queue = { mailbox = 0, steer = pending, total = pending },
    step = { turn = self.step.turn, tool_rounds = self.step.tool_rounds, tool = self.step.tool },
    messages = self.messages and #self.messages or 0,
    actor = true,
  }
end

function Coord:wait(timeout_s)
  if not wait_until(function() return self.finished end, timeout_s, true) then return nil, "timeout" end
  self:close()
  if self.err then return nil, self.err end
  return self.text, self.messages
end

function Coord:release()
  if self.keepalive then
    self.keepalive:stop(); self.keepalive:close(); self.keepalive = nil
  end
end

-- Signal the processes the actor's tools still have running, each with its
-- process group (sys.kill_tree). -> how many.
local function kill_procs(self, sig)
  local n = 0
  local caps = sys.caps()
  local signum = (sig == "sigterm") and caps.SIGTERM or caps.SIGKILL
  for pid in pairs(self.procs or {}) do
    if pcall(sys.kill_tree, pid, signum) then n = n + 1 end
    self.procs[pid] = nil
  end
  return n
end

function Coord:close()
  if self.closed then return end
  self.closed = true
  self:release()
  if M.coordinators[self.id] == self then M.coordinators[self.id] = nil end
  stop_serving(self)
  raw.stop(self.h)
  raw.join(self.h)
  -- closed mid-tool (a cancel): its processes go with it
  kill_procs(self)
  hand_back(self)
end

function Coord:kill()
  if self.closed then return end
  self.closed = true
  self:release()
  if M.coordinators[self.id] == self then M.coordinators[self.id] = nil end
  stop_serving(self)
  raw.kill(self.h)
  raw.join(self.h)
  -- a kill unwinds the turn, not the processes its tools started: those run
  -- in their own process groups and would outlive it
  kill_procs(self)
  if not self.finished then self.finished, self.err = true, "killed" end
  hand_back(self)
end

-- kill_actor_procs(sig) -> n: every process a live coordinator's turn has
-- running (proc.kill_all calls this, so a stopping process leaves none).
function M.kill_actor_procs(sig)
  local n = 0
  for _, c in pairs(M.coordinators) do n = n + kill_procs(c, sig) end
  return n
end

function Coord:pause() return raw.pause(self.h) end
function Coord:resume() return raw.resume(self.h) end
function Coord:status() return raw.status(self.h) end

-- check_exit() -> true once the turn has an outcome. An actor that dies
-- before it reports (an error while it boots or sets the turn up) posts no
-- done or error event, and an owner waiting for one would wait forever. Its
-- join hands over whatever it did post; if that was no outcome, its error is.
function Coord:check_exit()
  if self.finished or self.closed then return self.finished end
  local st = raw.status(self.h)
  if st == "done" or st == "error" or st == "killed" then
    local _, res = raw.join(self.h)
    if not self.finished then
      self.finished = true
      self.err = "the turn's actor ended without an outcome: " .. tostring(res or st)
      self.step.tool = nil
      self:release()
    end
  end
  return self.finished
end

-- ---- a main session's turn on an actor --------------------------------------

-- Events a front end listens for on the main thread that run_on emits during a
-- turn. turn:text is not relayed: it is rebuilt here from the text events the
-- coordinator already sends, so a hot stream is not posted twice.
M.RELAY_EVENTS = { "turn:start", "turn:end", "turn:error", "model:usage",
  "context:compacted", "tool:refused" }

-- What session_turn cannot carry to an actor. A caller with any of these runs
-- on main (session_turn returns nil, why): a streaming transport is code on
-- this thread that the actor would have to call for every token, and learned
-- routing keeps a live handle on the session. A request view crosses only as
-- a model handoff's data (threadmodel.spec_of): the actor builds the same
-- view from it. The front ends' hooks (on_tool, on_think, on_compact,
-- on_text, checkpoint, run_tool) do cross: the actor posts what they would be
-- called with, and they run here, in the turn's coroutine.
local MAIN_ONLY = { "stream", "learning", "context" }

local session_turns = {}
local session_kill_hooked = false

-- A copy of v with no code in it, for a message to an actor.
local function plain(v, depth)
  if type(v) ~= "table" then
    local t = type(v)
    return (t == "string" or t == "number" or t == "boolean") and v or nil
  end
  depth = (depth or 0) + 1
  if depth > 32 then return nil end
  local out = {}
  for k, x in pairs(v) do
    if type(k) == "string" or type(k) == "number" then out[k] = plain(x, depth) end
  end
  return out
end

M.plain = plain

-- What run_on reads off a session besides its messages (limits, telemetry,
-- compaction, accounting), for the copy an actor runs on. take_state brings
-- back what it changed. The id is the session's own, so the actor's run_on
-- records under it and does not create an empty row (ensure_session).
local SESSION_KEYS = { "id", "parent_id", "role", "task_shape", "token_budget", "deadline_at", "effort",
  "max_tokens", "context_limit", "max_rounds", "usage", "_turns", "_tools", "_compacted_n", "_tool_select",
  "compact_effort", "compact_ratio" }
function M.session_fields(S)
  local out = {}
  for _, k in ipairs(SESSION_KEYS) do out[k] = plain(S[k]) end
  -- a role bundle or a shape given as a table means nothing over there
  for _, k in ipairs({ "role", "task_shape" }) do if type(out[k]) ~= "string" then out[k] = nil end end
  -- the ledger does not cross: what is left of the budget goes over, and
  -- take_state charges what was spent there
  out.budget_usd, S._usd_there = require("limits").left(S), nil
  return out
end

-- lay_tail(msgs, from, tail) -> msgs: a live_transcript event laid over the
-- owner's copy, in place. A message that says the same keeps its table: the
-- session log (sessionlog.sync) tells a rewritten transcript by its tables, and
-- would store the whole conversation again for one that was not.
function M.lay_tail(msgs, from, tail)
  local json = require("json")
  local old = {}
  for i = #msgs, from, -1 do old[i], msgs[i] = msgs[i], nil end
  for k, m in ipairs(tail) do
    local was = old[from + k - 1]
    msgs[#msgs + 1] = (was ~= nil and json.encode(was) == json.encode(m)) and was or m
  end
  return msgs
end

-- The actor's session state (sess_state in COORD_SRC) onto the owner's.
local function take_state(S, st)
  if type(st) ~= "table" then return end
  for _, k in ipairs({ "usage", "_turns", "_tools", "context_limit", "_compacted_n", "_tool_select" }) do
    if st[k] ~= nil then S[k] = st[k] end
  end
  if tonumber(st.usd) then
    require("limits").charge(S, st.usd - (S._usd_there or 0))
    S._usd_there = st.usd
  end
end
M.take_state = take_state

-- session_turn(S, text, on_text, opts[, wopts]) -> true, msg, stop | nil, why
-- Runs one turn of a MAIN-thread session (the serve loop's, a front end's)
-- with its model loop on a worker actor, main-gated: every tool call comes
-- back here and runs through opts.run_tool (perm.turn_opts' gated runner, its
-- hooks, parked asks and thread mode), in the CALLING coroutine, so an ask
-- parks exactly as it would in run_on. Call it from a scheduler actor.
-- opts is what the caller would pass run_on: system/tools are evaluated here
-- for every request and their results cross; model must be a string; the
-- caller's on_text/on_tool/on_think/on_compact run here, in this coroutine,
-- as the actor reports them. api.run_on calls this itself for a main-thread
-- turn (api.actor_turns). The transcript and run_on's session state come back
-- into S and opts.checkpoint runs; turn events are re-emitted here under S.id.
-- A kill of the calling scheduler actor kills the turn's actor.
-- wopts.setup: Lua source for the actor (a test's scripted model).
-- Returns nil, why without running anything when the turn cannot cross.
function M.session_turn(S, text, on_text, opts, wopts)
  opts, wopts = opts or {}, wopts or {}
  for _, k in ipairs(MAIN_ONLY) do
    if opts[k] ~= nil then return nil, "opts." .. k .. " stays on the main thread" end
  end
  if S.learning ~= nil then return nil, "a learned-routing session stays on the main thread" end
  local handoff
  if opts.messages_view ~= nil then
    handoff = require("threadmodel").spec_of(opts.messages_view)
    if handoff == nil then return nil, "opts.messages_view is not a model handoff's view" end
  end
  -- Specialist dispatch (opt-in) hands a new turn to other agents from inside
  -- run_on; that fan-out is main's to run. api.run_on decides it before the
  -- turn gets here (opts.no_dispatch), so only a direct caller meets this.
  if text ~= nil and not opts.no_dispatch and bog.dispatch and bog.dispatch.enabled
    and bog.dispatch.depth == 0 then
    local okd, on = pcall(bog.dispatch.enabled)
    if okd and on then return nil, "specialist dispatch runs on the main thread" end
  end
  -- A transport replaced on this thread (a test's http stub) is one the
  -- actor's own http would not use.
  if bog.api.transport_patched and bog.api.transport_patched() then
    return nil, "the http transport is replaced on the main thread"
  end
  local model = opts.route or opts.model
  -- a spec or an inline route table (url, wire, model, headers) crosses as
  -- data; route.resolve reads either the same on the actor
  if type(model) == "table" then
    model = plain(model)
    if model == nil or next(model) == nil then return nil, "the model is not a plain spec" end
  elseif model ~= nil and type(model) ~= "string" then
    return nil, "the model is not a plain spec"
  end
  if model == nil then
    model = (type(S.route) == "string" and S.route) or (type(S.model) == "string" and S.model) or nil
  end
  if not coroutine.isyieldable() then return nil, "not on a scheduler actor" end
  local sched = require("sched")
  local owner = sched.current()
  if owner == nil then return nil, "not on a scheduler actor" end
  if bog.ensure_session then pcall(bog.ensure_session, S) end
  -- where the turn goes, for a status line, as run_on records it on main
  pcall(function() S.resolved_route = require("route").resolve(model) end)
  local events = require("events")
  -- The system prompt and the tool list, built here for every request as
  -- run_on builds them on main (a tool loaded mid-turn is offered from the
  -- next request on), bound to the session as run_on binds its own. A tool
  -- entry crosses whole but for code (a server tool's type and max_uses too).
  local function build(what)
    local prev = events.bind_session(S.id)
    local okb, v = pcall(function()
      if what == "system" then
        return opts.system and opts.system() or (bog.prompt and bog.prompt.system()) or nil
      end
      local out = {}
      for _, t in ipairs(opts.tools and opts.tools() or bog.tools.offered(S) or {}) do
        if type(t) == "table" and type(t.name) == "string" then out[#out + 1] = plain(t) end
      end
      return out
    end)
    events.bind_session(prev)
    if not okb then error(v, 0) end
    return v
  end
  local system, offer = build("system"), build("tools")
  local names = {}
  for _, t in ipairs(offer) do names[#names + 1] = t.name end
  if not session_kill_hooked and sched.on_kill then
    session_kill_hooked = true
    sched.on_kill(function(id)
      local c = session_turns[id]
      if c then session_turns[id] = nil; c:kill() end
    end)
    if sched.on_pause then
      sched.on_pause(function(id, on)
        local c = session_turns[id]
        if c and not c.closed then if on then c:pause() else c:resume() end end
      end)
    end
  end
  local run_tool = opts.run_tool
    or (bog.perm and bog.perm.wrap_run(bog.tools.run, bog.perm.state()))
    or bog.tools.run
  local inbox = S.inbox or {}
  S.inbox = {}
  local fields = M.session_fields(S)
  fields.token_budget = opts.token_budget or S.token_budget
  -- images the prompt names (an attachment) are claimed for S here, where
  -- they were put; the actor is granted them
  local I = require("images")
  local imgs = I.claim(text, S)
  for _, t in ipairs(inbox) do
    for _, sha in ipairs(I.claim(t, S)) do imgs[#imgs + 1] = sha end
  end
  -- Hooks a front end gave the turn run here, in this coroutine, in the order
  -- the actor reported them: sched.current() names the turn's own actor (the
  -- studio attributes text and tool lines by it), and a tool's marker lands
  -- before the call it marks, which arrives after it on the same channel.
  local think_ev = events.any("turn:thinking")
  local hooks = {}
  local function run_hooks()
    while hooks[1] do
      local h = table.remove(hooks, 1)
      local okh, herr = pcall(h)
      if not okh then io.stderr:write("boggart: turn hook failed: ", tostring(herr), "\n") end
    end
  end
  local c = M.coordinator(text, {
    tool_input = opts.on_tool ~= nil, think = (opts.on_think ~= nil or think_ev) or nil,
    on_compact = opts.on_compact ~= nil,
    images = imgs, image_session = S,
    label = "session " .. tostring(S.id),
    messages = S.messages or {}, setup = wopts.setup,
    model = model, effort = opts.effort, max_rounds = opts.max_rounds,
    handoff = handoff and plain(handoff) or nil, gate_session = S.id,
    -- what the model is offered is decided here, and main_run admits every
    -- call (main_any): no allow-set on the actor to fall out of step with it
    system = system, offer = offer, main_tools = names, offer_fn = build, main_any = true,
    -- the whole permission story stays here: no gate on the actor
    main_gate = true, main_run = run_tool, inline = true, thread_row = false,
    inbox = inbox, on_unread = M.unread_to(S), relay = M.RELAY_EVENTS, live_transcript = true,
    -- each checkpoint the actor's run_on makes runs the caller's here and
    -- waits for it, so one that raises stops the turn as it does on main
    checkpoint_fn = opts.checkpoint and function() return opts.checkpoint() end or nil,
    session = fields,
    run_id = opts.run_id, parent_id = opts.parent_id,
    -- in order with the text and tool lines around it
    on_log = function(t) hooks[#hooks + 1] = function() bog.log(t, owner) end end,
    on_event = function(ev)
      if ev.kind == "text" and ev.text then
        local t = ev.text
        hooks[#hooks + 1] = function()
          if on_text then on_text(t) end
          if events.any("turn:text") then events.emit("turn:text", { session = S.id, text = t }) end
        end
      elseif ev.kind == "tool" and opts.on_tool then
        local name, input = ev.name, type(ev.input) == "table" and ev.input or {}
        hooks[#hooks + 1] = function() opts.on_tool(name, input) end
      elseif ev.kind == "think" and type(ev.text) == "string" then
        local t = ev.text
        hooks[#hooks + 1] = function()
          if opts.on_think then opts.on_think(t) end
          if events.any("turn:thinking") then events.emit("turn:thinking", { session = S.id, text = t }) end
        end
      elseif ev.kind == "compact" and opts.on_compact then
        local summary = ev.summary
        hooks[#hooks + 1] = function() opts.on_compact(summary) end
      elseif ev.kind == "transcript" and type(ev.tail) == "table" and math.type(ev.from) == "integer" then
        -- the session follows the turn, so a cancel or a drain mid-turn
        -- repairs and stores what was really said, and the owner's own
        -- checkpoint persists it as run_on's would on main
        S.messages = M.lay_tail(S.messages or {}, ev.from, ev.tail)
        take_state(S, ev.state)
        if ev.save and opts.checkpoint then pcall(opts.checkpoint) end
      elseif ev.kind == "event" and type(ev.name) == "string" then
        local data = type(ev.data) == "table" and ev.data or {}
        data.session = S.id
        events.emit(ev.name, data)
      end
    end,
  })
  session_turns[owner] = c
  -- Tool calls and asks run here, in this coroutine, bound to the session
  -- as run_on binds its own, so their events say whose turn they are.
  local prev = events.bind_session(S.id)
  local ok, err = pcall(function()
    while not c.finished do
      while S.inbox and #S.inbox > 0 do c:steer(table.remove(S.inbox, 1)) end
      run_hooks()
      if not c:serve_pending() and not c:check_exit() then coroutine.yield("io", nil) end
    end
    -- what the actor said before it reported done
    run_hooks()
  end)
  events.bind_session(prev)
  session_turns[owner] = nil
  c:close()
  if not ok then error(err, 0) end
  take_state(S, c.state)
  -- the caller's checkpoint stopped the turn: its own error, as run_on
  -- raises it on main. S.messages stays as that checkpoint left it (it may
  -- have edited them, as a parked approval drops the call's refusal); the
  -- actor's copy is the transcript from before the checkpoint ran.
  if c.stop_err ~= nil then error(c.stop_err, 0) end
  -- a failed turn keeps what it got to as well, as run_on's does on main
  if type(c.messages) == "table" then S.messages = M.lay_tail(S.messages or {}, 1, c.messages) end
  if opts.checkpoint then pcall(opts.checkpoint) end
  if c.err then error(c.err, 0) end
  -- run_on's own result: the turn's last assistant message and stop reason
  local last
  for i = #(S.messages or {}), 1, -1 do
    if S.messages[i].role == "assistant" then last = S.messages[i]; break end
  end
  return true, last, c.stop
end

return M
