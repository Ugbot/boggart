-- supervisor.lua -- the control plane, over the fabric bus. Every surface (the
-- cTUI, the swarm dashboard, the studio) used to poke bog.sched.pause/kill
-- directly; now they route control through here, so:
--   * control is OBSERVABLE -- every action is a "ctl:*" event on the bus, so
--     /trace, a UI, or the journal sees who paused/killed what;
--   * control is UNIFIED -- one path, one place that knows how to reach both a
--     swarm coroutine (bog.sched) and (later) a pool worker;
--   * control is DECOUPLED and cross-thread -- a command is a byte record on a
--     work queue, so any thread (a worker, eventually a remote) can enqueue one
--     and the main thread executes it in order.
--
-- This is where the two new bus primitives earn their keep together:
--   push/pull  -- the ordered MPMC command channel (bus.push/pull QUEUE)
--   pub/sub    -- the cross-thread wake ("supervisor.wake") + the ctl:* stream
--
-- Verbs: kill, pause, resume, pause_fleet, kill_all, mining_cancel and steer
-- ride the queue; inspect is a direct read (it has to answer).
--
-- The rule the whole runtime lives by: only the main thread touches bog.sched /
-- bog.thread. A command from another thread is a byte record; it is executed
-- here, on the main thread, when the wake drains the queue.
local json = require("json")

local M = {}
local QUEUE = "supervisor.cmd"

-- The live agent record behind an id: a spawned child (thread.live_recs) or the
-- interactive root (its session's agent). nil when no agent by that id runs.
local function agent_rec(id)
  local th = bog.thread
  if th and th.fork_parent then
    local ok, rec = pcall(th.fork_parent, id)
    if ok and rec then return rec end
  end
  return nil
end

-- steer: queue the text on the agent's session inbox. api.run_on folds the
-- inbox into the agent's next model request, so the guidance reaches its next
-- turn without interrupting the one in flight (the same path mid-turn user
-- steering takes). Returns true or nil, why.
local function steer(id, text)
  local rec = agent_rec(id)
  if not rec then return nil, "no running agent " .. tostring(id) end
  local sess = rec.session
  -- a foreign agent (an external CLI) has no session of ours to fold into
  if type(sess) ~= "table" then return nil, "agent " .. tostring(id) .. " cannot be steered (no session)" end
  sess.inbox = sess.inbox or {}
  sess.inbox[#sess.inbox + 1] = text
  return true
end

-- Results of commands executed on this thread, by sequence number, so a caller
-- on the main thread gets steer's verdict back; a command queued from another
-- thread simply runs later and its outcome is on the ctl:* stream.
local results, seq = {}, 0
-- Worker states load their own copy of this module with their own counter, so
-- a sequence number alone could match one of ours; the origin tells them apart.
local ORIGIN = string.format("%p:%d", M, math.floor(os.clock() * 1e6))

-- Execute one decoded command. MAIN THREAD ONLY (the pump guarantees it).
local function exec(c)
  local id = c.id
  local ok, why = true, nil
  if c.verb == "steer" then
    ok, why = steer(id, c.text)
    c.ok, c.error = ok == true, why
    c.text = nil -- the guidance itself stays off the ctl stream; its length does not
  elseif c.verb == "mining_cancel" then
    require("mining.jobs").cancel(id)
  elseif c.verb == "kill" then
    -- the operator kill: tells the parent first, so an await() unblocks
    if bog.thread and bog.thread.kill then bog.thread.kill(id)
    elseif bog.sched then bog.sched.kill(id) end
  elseif c.verb == "pause" then
    if bog.sched then bog.sched.pause(id, c.on) end
  elseif c.verb == "resume" then
    if bog.sched then bog.sched.pause(id, false) end
  elseif c.verb == "pause_fleet" then
    for _, a in ipairs((bog.sched and bog.sched.actors) or {}) do
      if a.id ~= c.except then bog.sched.pause(a.id, c.on) end
    end
  elseif c.verb == "kill_all" then
    for _, a in ipairs((bog.sched and bog.sched.actors) or {}) do bog.sched.kill(a.id) end
  end
  if c.seq and c.origin == ORIGIN then results[c.seq] = { ok, why } end
  -- Observability: every executed control action, on the bus.
  pcall(bus.publish, "ctl:" .. tostring(c.verb), json.encode(c))
end

-- Drain and execute every queued command, in order. Returns how many ran.
function M.pump()
  local n = 0
  while true do
    local m = bus.pull(QUEUE)
    if not m then break end
    local ok, c = pcall(json.decode, m)
    if ok and type(c) == "table" and c.verb then exec(c); n = n + 1 end
  end
  return n
end

-- install() -- called once from activate_agents. Subscribes the wake so a
-- command enqueued from any thread gets pumped on the main thread, and drains
-- anything queued before install. Idempotent.
function M.install()
  if M._installed then return end
  M._sub = bus.subscribe("supervisor.wake", function() M.pump() end)
  M._installed = true
  M.pump()
end

-- Enqueue a command and signal the pump. On the main thread the wake dispatches
-- synchronously, so the command executes before this returns; from a worker it
-- is a thread-safe push + a cross-thread wake the main loop drains. A command
-- table may carry non-serializable fields under keys starting with "_"; they
-- ride only the same-thread path (json drops them for a cross-thread record,
-- which is correct -- a handle is meaningless on another thread).
local function command(verb, fields)
  fields = fields or {}
  fields.verb = verb
  seq = seq + 1
  fields.seq, fields.origin = seq, ORIGIN
  bus.push(QUEUE, json.encode(fields))
  pcall(bus.publish, "supervisor.wake", "")
  -- If nobody is installed to pump (a bare mode), execute inline so control
  -- still works; the queue drains here instead of via the wake subscriber.
  if not M._installed then M.pump() end
  local r = results[fields.seq]
  if r then
    results[fields.seq] = nil
    if r[1] ~= true and r[2] then return nil, r[2] end
  end
  return true
end

-- The verbs surfaces call.
function M.mining_cancel(id)       return command("mining_cancel", { id = id }) end
function M.kill(id)               return command("kill", { id = id }) end
function M.pause(id, on)          return command("pause", { id = id, on = on ~= false }) end
function M.resume(id)             return command("resume", { id = id }) end
function M.pause_fleet(except, on) return command("pause_fleet", { except = except, on = on ~= false }) end
function M.kill_all()             return command("kill_all") end
-- steer(id, text) -> true | nil, why: guidance into the agent's next turn
function M.steer(id, text)
  if type(text) ~= "string" or text == "" then return nil, "steer needs text" end
  return command("steer", { id = id, text = text })
end

-- The step an agent is on: its turn and tool-round counters (the same live
-- counters the watchdog reads) and the tool it is running right now, if any --
-- a tool_result still marked pending is a tool that has started and not ended.
local function current_step(sess)
  local step = { turn = sess._turns or 0, tool_rounds = sess._tools or 0 }
  local msgs = sess.messages or {}
  for i = #msgs, math.max(1, #msgs - 1), -1 do
    local m = msgs[i]
    if m.role == "user" and type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.pending then
          local prev = msgs[i - 1]
          for _, u in ipairs((prev and type(prev.content) == "table" and prev.content) or {}) do
            if u.type == "tool_use" and u.id == b.tool_use_id then step.tool = u.name end
          end
        end
      end
    end
  end
  return step
end

-- inspect(id) -> { id, status, paused, queue = { mailbox, steer, total }, step,
-- name, messages } | nil, why. A read of live state, so it answers directly
-- instead of riding the command queue -- MAIN THREAD ONLY, like everything that
-- touches bog.sched. Status is the scheduler's view of why the actor is parked
-- (runnable, recv, io, proc, blocked) or "paused"; an agent with no actor
-- (the interactive root between turns) is "idle".
function M.inspect(id)
  local sched = bog.sched
  local actor = sched and sched.by_id and sched.by_id[id]
  local rec = agent_rec(id)
  if not actor and not rec then return nil, "no agent " .. tostring(id) end
  local sess = rec and type(rec.session) == "table" and rec.session or nil
  local mailbox = 0
  if rawget(_G, "swarm") and swarm.pending then
    local ok, n = pcall(swarm.pending, id)
    if ok and type(n) == "number" then mailbox = n end
  end
  local inbox = sess and sess.inbox and #sess.inbox or 0
  local status = actor and (actor.paused and "paused" or actor.status) or "idle"
  local out = {
    id = id,
    name = rec and (rec.spec_name or rec.name) or nil,
    status = status,
    paused = actor and actor.paused == true or false,
    queue = { mailbox = mailbox, steer = inbox, total = mailbox + inbox },
    step = sess and current_step(sess) or { turn = 0, tool_rounds = 0 },
    messages = sess and sess.messages and #sess.messages or 0,
  }
  pcall(bus.publish, "ctl:inspect", json.encode({ id = id, status = status }))
  return out
end
-- Pool-worker control is same-thread only: a worker handle is userdata (it does
-- not serialize and is meaningless on another thread), so unlike the id-based
-- verbs above these run inline against bog.worker rather than riding the command
-- queue -- still emitting an observable ctl:* event.
local function worker_ctl(verb, fn, handle)
  local w = rawget(_G, "worker")
  if w and fn then pcall(fn, handle) end
  pcall(bus.publish, "ctl:" .. verb, "{}")
  return true
end
function M.kill_worker(handle)
  local w = rawget(_G, "worker"); return worker_ctl("kill_worker", w and w.kill, handle)
end
function M.pause_worker(handle)
  local w = rawget(_G, "worker"); return worker_ctl("pause_worker", w and w.pause, handle)
end
function M.resume_worker(handle)
  local w = rawget(_G, "worker"); return worker_ctl("resume_worker", w and w.resume, handle)
end

return M
