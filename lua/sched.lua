-- sched.lua -- the cooperative scheduler (the only non-C scheduling code).
-- Drives agent coroutines: resume them, inspect why they yielded, pump async
-- HTTP, and deliver mail (via the C swarm bus) until the actor set drains.
--
-- Yield protocol (from lua/thread.lua + lua/api.lua stream_async / await):
--   coroutine.yield("recv")       -- blocked until this agent has mail
--   coroutine.yield("io", req)    -- blocked until an http request progresses
--   coroutine.yield("proc", h)    -- blocked until a child process progresses
--   (return)                      -- the agent finished
local uv = require("uv")
local looplag = require("looplag")
local memtag = require("memtag")
local events = require("events")

local M = {}

M.actors = {}        -- array of { id, co, status, req, paused }
M.by_id = {}
M.idle = 0           -- consecutive iterations in which nothing progressed
local current_id = nil

function M.current() return current_id end
function M.alive(id) return M.by_id[id] ~= nil end
function M.count() return #M.actors end
function M.count_foreground()
  local n = 0
  for _, a in ipairs(M.actors) do if not a.background then n = n + 1 end end
  return n
end

-- The actor lifecycle events are emitted here rather than in thread.lua
-- because this is where the lifecycle actually is: every actor arrives through
-- add() (the coordinator included, which thread.spawn never sees) and every
-- way of leaving -- finished, crashed, killed -- goes through remove(). The
-- payload is just the id, which is also the thread/session row id, so a
-- handler that wants the agent's name or transcript can ask bog.store for it.
-- opts.background: an actor that is not part of any foreground turn (a task
-- served for a remote controller). It runs like any other; front ends that
-- wait for "the turn's actors" count with M.count_foreground().
function M.add(id, co, opts)
  -- parent: the actor that was running when this one was added (nil from
  -- outside any actor), so a cancel can find everything a turn started
  local a = { id = id, co = co, status = "runnable", req = nil,
              background = opts and opts.background or nil, parent = current_id }
  M.actors[#M.actors + 1] = a
  M.by_id[id] = a
  events.emit("swarm:actor_started", { id = id })
  return a
end

local function remove(a, reason, detail)
  M.by_id[a.id] = nil
  for i, x in ipairs(M.actors) do
    if x == a then table.remove(M.actors, i); break end
  end
  -- Every exit path runs through here, so this is the one place an agent's
  -- file claims are guaranteed to be let go -- finished, crashed or killed
  -- alike. Without it a crashed agent would hold a file forever and its peers
  -- would route around a claim nobody is honouring.
  if bog and bog.claims and not a.guest then pcall(bog.claims.release_all, a.id) end
  -- `detail` carries the crash reason (a boggart_error message or a raw error),
  -- so a UI can say WHY an agent died -- otherwise a fan-out that collapses on,
  -- say, a bad API key just looks like "0 agents" with no explanation.
  events.emit("swarm:actor_stopped", { id = a.id, reason = reason or "done", detail = detail })
end

-- ---- liveness bookkeeping (read by lua/watchdog.lua) -------------------------
-- A parked actor is only "stalled" if it stays in the SAME wait without news,
-- so each actor carries when its current wait began (wait_since) and when it
-- last reported progress (progress_at). An io actor is resumed on every sweep
-- whether or not bytes arrived, so a resume alone is not progress; the code
-- that actually consumes data says so through M.progress().
local function now_ms() return uv.hrtime() / 1e6 end
M.now_ms = now_ms

-- What a parked actor is waiting on, as a word a report can name. A block
-- record may label itself (wait_kind = "worker", "decision", ...); an
-- unlabelled one is a plain latch.
local function wait_label(status, arg)
  if status == "blocked" then
    return (type(arg) == "table" and type(arg.wait_kind) == "string") and arg.wait_kind or "latch"
  end
  return status
end

function M.wait_of(a)
  if a.status == "recv" or a.status == "io" or a.status == "proc" or a.status == "blocked" then
    local quiet = math.max(a.wait_since or 0, a.progress_at or 0)
    return a.wait_label, now_ms() - quiet
  end
  return nil
end

-- The running actor (or `id`) made progress: data arrived on its stream, a
-- chunk of output came back. Resets the stall clock without ending the wait.
function M.progress(id)
  local a = M.by_id[id or current_id]
  if a then a.progress_at = now_ms(); a.stall_reported = nil end
end

-- Kill hooks: called with the id of every actor dropped by M.kill, before it
-- goes. A killed coroutine is never unwound (see M.kill), so anything holding
-- an external resource on its behalf -- an in-flight capability call that has
-- a cancel callback -- learns about the kill here or never.
local kill_hooks = {}
function M.on_kill(fn) kill_hooks[#kill_hooks + 1] = fn; return fn end

-- Pause hooks: called with (id, paused) on every M.pause of a live actor. Not
-- resuming a coroutine stops only the work it does itself; an actor whose
-- turn runs on another thread (a spawned child on a worker actor) has to be
-- told, or it keeps running while it shows as paused.
local pause_hooks = {}
function M.on_pause(fn) pause_hooks[#pause_hooks + 1] = fn; return fn end

-- Spin probe. Every agent shares this loop, so an agent spinning in Lua holds
-- everyone, timers included: the watchdog's timer cannot fire to notice. The
-- probe is a count hook on the resumed coroutine that looks at the clock every
-- SPIN_COUNT instructions. Past spin_ms it reports once (on_spin); past
-- spin_kill_ms it raises a cancellation error, which unwinds the agent the
-- same way a crash would. Both are off (nil) until the watchdog arms them.
M.spin_ms, M.spin_kill_ms, M.on_spin = nil, nil, nil
local SPIN_COUNT = 100000
-- The probe reads the resume in progress from here, not from its closure: a
-- coroutine created during a resume inherits the hook (lua_newthread copies
-- it) and may next run in a later resume, or outside the scheduler entirely.
local probing -- { a = actor, t0 = ms } while a probed resume runs
local function spin_hook()
  local p = probing
  if not p then return end
  local a, held = p.a, now_ms() - p.t0
  if M.spin_ms and held >= M.spin_ms and not a.spin_reported then
    a.spin_reported = held
    if M.on_spin then pcall(M.on_spin, a.id, held, true) end
  end
  if M.spin_kill_ms and held >= M.spin_kill_ms then
    probing = nil -- one kill per resume, even if the error is caught
    -- a table error: sched reports it as a diagnosed condition, not a
    -- crash, and `cancelled` tells in-flight work why it is unwinding
    error({ boggart_error = true, cancelled = true, reason = "spin",
            message = string.format("watchdog: killed agent %s spinning for %.0f ms",
              tostring(a.id), held) }, 0)
  end
end

local function resume(a)
  current_id = a.id
  -- The acting agent's identity, for anything that asks "who am I" without a
  -- handle on the scheduler -- claims and the blackboard, so a file one agent
  -- edits is attributed to that agent and not to whatever session id happened
  -- to be lying around. Set around the resume only; nil between actors so
  -- work outside a turn has no false owner.
  if bog then bog.current_agent = a.id end
  -- Time each resume: a run that holds the shared loop for long is recorded
  -- with the agent that did it (lua/looplag.lua, /perf).
  local t0 = uv.hrtime()
  -- Only install the probe on a coroutine nobody else is hooking (a budget or
  -- sandbox hook owns its coroutine), and only take it off if it is still ours.
  local probe = (M.spin_ms or M.spin_kill_ms) and true or false
  local outer = probing -- a nested sched.run inside a resume restores it
  if probe then
    a.spin_reported = nil
    probing = { a = a, t0 = t0 / 1e6 }
    local h = debug.gethook(a.co)
    if h == nil then debug.sethook(a.co, spin_hook, "", SPIN_COUNT) end
  end
  -- What an agent allocates is charged to "agents" in /perf's per-subsystem
  -- memory (lua/memtag.lua; a no-op unless BOGGART_MEMTAGS is set).
  local prev_tag = memtag.enter("agents")
  local ok, kind, arg = coroutine.resume(a.co)
  memtag.restore(prev_tag)
  if probe then
    probing = outer
    if coroutine.status(a.co) ~= "dead" and debug.gethook(a.co) == spin_hook then
      debug.sethook(a.co)
    end
  end
  local held = (uv.hrtime() - t0) / 1e6
  if held >= looplag.THRESHOLD_MS then looplag.note("agent " .. tostring(a.id), held) end
  -- A spin the hook could not see (inside C, or no probe installed) is still
  -- reported once it returns, so the agent that held the loop is named.
  if M.spin_ms and held >= M.spin_ms and not a.spin_reported and M.on_spin then
    a.spin_reported = held
    pcall(M.on_spin, a.id, held, false)
  end
  current_id = nil
  if bog then bog.current_agent = nil end
  if not ok then
    local err = kind -- on failure the second return value is the error
    local detail
    if type(err) == "table" and err.boggart_error then
      -- A diagnosed condition rather than a crash. Say so in those terms, and
      -- if it is fatal (no credentials, unreachable endpoint) stop the whole
      -- run: every other agent is about to fail identically, and N copies of
      -- the same explanation helps nobody.
      detail = err.message
      bog.log(string.format("agent %s: %s", tostring(a.id), err.message))
      if err.fatal and not M.fatal then
        M.fatal = err
        for _, other in ipairs(M.actors) do other.status = "stopping" end
      end
    else
      detail = tostring(err)
      bog.log(string.format("agent %s crashed: %s", tostring(a.id), tostring(err)))
    end
    remove(a, "crashed", detail)
    return
  end
  if coroutine.status(a.co) == "dead" then
    remove(a)
    return
  end
  -- "block" parks an actor on a pending decision record (an approval, a chooser)
  -- until that record's .decision is filled in. The record itself is the wake
  -- condition -- the scheduler owns the wait, so a surface no longer has to peek
  -- at UI state every frame and re-park the actor by hand. a.wait is cleared on
  -- any other yield so a resumed actor never carries a stale condition.
  if kind == "recv" then a.status, a.req, a.wait = "recv", nil, nil
  elseif kind == "io" then a.status, a.req, a.wait = "io", arg, nil
  elseif kind == "proc" then a.status, a.req, a.wait = "proc", arg, nil
  elseif kind == "block" then a.status, a.req, a.wait = "blocked", nil, arg
  else a.status, a.req, a.wait = "runnable", nil, nil end
  -- Same wait as before (an io actor re-parking on the same request) keeps
  -- its clock; a new wait starts a fresh one.
  if a.status == "runnable" then
    a.wait_since, a.wait_obj, a.wait_label, a.wait_status, a.stall_reported = nil, nil, nil, nil, nil
  elseif a.wait_label == nil or a.status ~= a.wait_status or arg ~= a.wait_obj then
    a.wait_status, a.wait_obj = a.status, arg
    a.wait_label = wait_label(a.status, arg)
    a.wait_since, a.stall_reported = now_ms(), nil
  end
end

-- Stop resuming one actor without discarding it. Its coroutine keeps whatever
-- it was in the middle of; anything already in flight for it (an HTTP request,
-- a child process) still completes, because those engines are shared and are
-- pumped for everybody. So "paused" means exactly "the scheduler will not
-- resume this one", and nothing stronger.
function M.pause(id, on)
  local a = M.by_id[id]
  if not a then return false end
  a.paused = (on ~= false) or nil
  for _, fn in ipairs(pause_hooks) do pcall(fn, id, a.paused == true) end
  return true
end

-- Resume an actor parked on "recv" though it has no mail: another reader of its
-- mailbox took what it waits for and stashed it (tools_swarm.keep). Any other
-- wait is left alone.
function M.wake(id)
  local a = M.by_id[id]
  if a and a.status == "recv" then a.status = "runnable" end
end

-- Drop an actor. Its coroutine is never resumed again and is collected with
-- the rest of its frame; there is no way to unwind a suspended coroutine in
-- Lua, so this is as close to "kill" as the language gets. Persisted state
-- (the thread row's status) is the caller's business -- the scheduler has no
-- opinion about what a killed agent should look like in the store.
function M.kill(id)
  local a = M.by_id[id]
  if not a then return false end
  for _, fn in ipairs(kill_hooks) do pcall(fn, id) end
  remove(a, "killed")
  return true
end

-- Every live actor started, directly or through its children, by `id`.
function M.descendants(id)
  local out, seen, frontier = {}, { [id] = true }, { id }
  while #frontier > 0 do
    local nxt = {}
    for _, a in ipairs(M.actors) do
      if a.parent ~= nil and seen[a.parent] and not seen[a.id] then
        seen[a.id] = true
        out[#out + 1] = a.id
        nxt[#nxt + 1] = a.id
      end
    end
    frontier = nxt
  end
  return out
end

-- Resume every actor that can move *right now*: a runnable one, a recv-blocked
-- one that has mail waiting, and every io/proc actor (each drains whatever the
-- loop has already buffered for it, then re-parks if there is no more). This
-- touches only coroutines -- it never runs the uv loop. Advancing the loop
-- (draining ready IO, or sleeping until the next event) is the driver's job,
-- because only the driver knows whether it is allowed to block. Returns whether
-- any actor ran.
local function resume_sweep()
  local snap = {}
  for _, a in ipairs(M.actors) do snap[#snap + 1] = a end
  local did = false
  for _, a in ipairs(snap) do
    if M.by_id[a.id] and not a.paused then
      if a.status == "runnable" or a.status == "io" or a.status == "proc" then
        resume(a); did = true
      elseif a.status == "recv" and swarm.pending(a.id) > 0 then
        a.status = "runnable"; resume(a); did = true
      elseif a.status == "blocked" and a.wait and a.wait.decision ~= nil then
        a.status = "runnable"; resume(a); did = true
      end
    end
  end
  return did
end

-- What is the actor set waiting on, after a sweep? runnable => someone can run
-- without any new IO (a fresh coroutine, or recv with mail already queued);
-- in_flight => someone is parked on a live uv handle (an http socket, a child, an
-- MCP pipe) that will fire a callback when it progresses.
local function classify()
  local runnable, in_flight, paused = false, false, false
  for _, a in ipairs(M.actors) do
    if a.paused then paused = true
    elseif a.status == "io" or a.status == "proc" then in_flight = true
    elseif a.status == "runnable" then runnable = true
    elseif a.status == "recv" and swarm.pending(a.id) > 0 then runnable = true
    elseif a.status == "blocked" then
      -- A decision just landed -> runnable (the sweep will resume it); still
      -- waiting -> treat like paused: keep the run alive and sleep until an
      -- event (the approving keypress) wakes the loop, never wedge-and-stop.
      if a.wait and a.wait.decision ~= nil then runnable = true else paused = true end
    end
  end
  return runnable, in_flight, paused
end
M.classify = classify

-- One scheduler iteration. The whole point is the *order*: resume first, decide
-- to sleep second. Draining a just-completed request before we ever consider
-- blocking is what stops us from sleeping forever on a socket that already
-- closed. Then:
--   * someone still runnable  -> drain ready IO without sleeping and come back
--     (so a CPU-bound actor never starves an io peer of loop time);
--   * nobody runnable, IO in flight -> sleep in ONE unbounded uv.run("once"):
--     it returns the instant any handle fires, so a stream flows at full socket
--     speed with zero CPU while idle -- no fixed quantum, no polling;
--   * nobody runnable, nothing in flight -> the set is wedged on mail that will
--     never come; count it and bail.
-- block=false is for a caller that owns its own loop/frame (the studio's SDL
-- clock, the cTUI's uv.run): never sleep here, just drain what is ready.
--
-- All IO -- http (curl-on-uv), subprocesses, MCP, timers -- lives on the one
-- loop, so "advance IO" is simply running that loop; there is no separate pump.
function M.step(block)
  if #M.actors == 0 then return false end

  if not block then
    -- The caller will block elsewhere. Drain whatever the loop has ready, then
    -- resume, so this frame's arrivals reach their actors this frame.
    uv.run("nowait")
    if resume_sweep() then M.idle = 0 end
    return not M.fatal and #M.actors > 0
  end

  resume_sweep()
  if #M.actors == 0 or M.fatal then return false end

  local runnable, in_flight, paused = classify()
  if runnable then
    uv.run("nowait")   -- someone can run; service IO without sleeping, loop again
    M.idle = 0
  elseif in_flight then
    uv.run("once")     -- nothing runnable; sleep until a uv handle wakes us
    M.idle = 0
  elseif paused then
    -- Everything runnable is paused. Do NOT busy-return true (the caller would
    -- spin at 100% CPU): sleep until a uv handle -- a resume/abort keypress on
    -- the loop, or an in-flight socket -- wakes us. The paused actors are still
    -- here, so the run does not end; it just idles cheaply until resumed.
    uv.run("once")
    M.idle = 0
  else
    M.idle = M.idle + 1
    if M.idle > 3 then
      bog.log("scheduler idle with " .. #M.actors .. " blocked agent(s); stopping")
      return false
    end
  end

  return not M.fatal and #M.actors > 0
end

-- Run until every actor has finished (one-shot / per-turn drain), or should_stop.
-- The blocking drive: step(true) sleeps in the unified loop until IO. Right for
-- any caller that owns no frame -- the CLI one-shot, --headless, the between-turns
-- REPL, swarm mode. A caller that must also paint or read keys drives its own
-- loop instead (see lua/tui.lua): same resume_sweep, its own uv.run.
function M.run(opts)
  opts = opts or {}
  M.fatal, M.idle = nil, 0
  while #M.actors > 0 do
    if opts.should_stop and opts.should_stop() then break end
    if M.fatal then break end
    if not M.step(true) then break end
  end
end

-- Resume all ready actors without touching the loop -- the primitive a caller
-- that owns the loop (the cTUI) uses between its own uv.run and its paint.
function M.resume_ready() return resume_sweep() end

-- Run a function that may yield the IO/proc protocol, even if the caller is
-- not already a scheduler actor. Compact, /until, and MCP connect all yield
-- "io"; calling them on the main thread is a "yield across C-call" abort.
-- Already inside a coroutine (a studio thread, a turn) we just call through
-- so the outer driver keeps pumping. Otherwise we become a one-shot actor
-- and drain until it finishes.
--
-- id: run it as this agent. For a worker state, whose turn belongs to an agent
-- of the main thread: what the agent claims or records there is under its own
-- name, and its claims are let go when it stops on main, not with this turn.
function M.drive(fn, id)
  if coroutine.isyieldable() then return fn() end
  local guest = id ~= nil
  id = id or "drive:" .. tostring({})
  local pack
  local co = coroutine.create(function()
    pack = table.pack(pcall(fn))
  end)
  M.add(id, co).guest = guest or nil
  M.run({ should_stop = function() return M.by_id[id] == nil end })
  if not pack then error("sched.drive: actor vanished before returning") end
  if not pack[1] then error(pack[2]) end
  return table.unpack(pack, 2, pack.n)
end

return M
