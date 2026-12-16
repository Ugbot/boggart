-- serveloop.lua -- the serve job loop: queued prompts (and workflow
-- occasions) run one at a time, in arrival order, as a scheduler actor.
--
-- Moved out of lua/boot.lua so that `boggart serve` and the in-process
-- `boggart thread` CLI (lua/threadcli.lua) run turns through the same code:
-- the same queue, the same parked-ask bounds, the same cancel and stop
-- handling, the same serve:running / serve:done events the /threads API
-- (lua/threadapi.lua) keeps its turn table from. Nothing here changes what a
-- serve job does; boot.lua used to hold this body inline.
--
-- Inbound prompts run one at a time, in arrival order. A queue rather than a
-- coroutine per request because a turn spawns a fleet, and two fleets racing
-- for one terminal-less process is not throughput, it is a mess. The fan-out
-- INSIDE a turn is untouched -- this only serialises the door.
--
-- The loop is a scheduler ACTOR, not a uv callback. That distinction is the
-- whole reason this works: a turn yields (on HTTP, on a subprocess), and
-- yielding is only legal inside a coroutine the scheduler drives -- calling
-- run_one_turn from a timer callback would re-enter uv.run and take the
-- process down on its first job. As an actor it yields like every other
-- agent, and because it never returns until stopped, sched.run keeps the loop
-- turning, so the C listener keeps accepting while a turn is in flight.
local M = {}

local function seconds(name, default)
  local v = tonumber(os.getenv(name) or "")
  if v and v > 0 then return v end
  return default
end

-- start(opts) -> handle. opts.control: the control module (required).
-- opts.triggers: the triggers module, for workflow occasions (serve mode);
-- without it serve:workflow occasions are not taken. opts.actor: the actor id
-- (default "serve"). handle:stop() ends the loop the way SIGTERM and POST
-- /shutdown do: a parked or running turn is cancelled, not waited on.
-- handle.queue is the pending job list; handle:done() says the actor ended.
function M.start(opts)
  opts = opts or {}
  local control = assert(opts.control, "serveloop.start needs the control module")
  local queue = {}
  local h = { queue = queue, stopping = false, ended = false }
  local subs = {}
  subs[#subs + 1] = bog.events.on("serve:prompt", function(_, ev)
    queue[#queue + 1] = ev
  end, { desc = "serve: queue inbound prompts", source = "serveloop.lua" })
  if opts.triggers then
    subs[#subs + 1] = bog.events.on("serve:workflow", function(_, ev)
      queue[#queue + 1] = { workflow_job = ev, id = ev.occurrence, source = ev.source }
    end, { desc = "serve: queue workflow occasions", source = "serveloop.lua" })
  end
  subs[#subs + 1] = bog.events.on("serve:shutdown", function() h.stopping = true end,
    { desc = "serve: stop the service", source = "serveloop.lua" })
  function h:stop() self.stopping = true end
  function h:done() return self.ended end

  local triggers = opts.triggers
  local proc = require "proc"
  -- A parked ask is bounded (BMUX-144 review): the queue is serial, so a turn
  -- waiting on an approval nobody gives would hold every other thread's turns,
  -- webhooks and workflow jobs behind it for ever. An ask expires (counts as a
  -- reject, permission:resolved says decision "expired") after
  -- BOGGART_SERVE_PARK_TIMEOUT seconds (default 600), or after
  -- BOGGART_SERVE_PARK_CONTENDED seconds (default 60) once other work is
  -- waiting in the queue; both measured from when the ask was made.
  local park_timeout = seconds("BOGGART_SERVE_PARK_TIMEOUT", 600)
  local park_contended = math.min(park_timeout, seconds("BOGGART_SERVE_PARK_CONTENDED", 60))
  local perm = require "perm"
  local co = coroutine.create(function()
    while not h.stopping do
      local job = table.remove(queue, 1)
      if job and control.cancel_requested(job.id) then
        -- cancelled while it waited: never started, still answered
        control.forget_job(job.id)
        bog.events.emit("serve:done", { id = job.id, ok = false, cancelled = true,
                                        text = "", result = "cancelled before it started" })
      elseif job then
        bog.events.emit("serve:running", { id = job.id, text = job.text,
                                           source = job.source, thread_id = job.thread_id })
        control.running_job = job.id
        -- api.run_on, not run_one_turn: the REPL's driver stands up and drains
        -- the scheduler itself, and doing that from inside an actor re-enters
        -- the very coroutine being resumed. Here the scheduler is already
        -- running, so the turn is just a call that yields -- the same thing
        -- swarmmode's coordinator does. It runs as its own actor so that a
        -- cancel (POST /cancel, POST /threads/<id>/cancel) can drop it; this
        -- loop waits for it and keeps the queue serial.
        --
        -- No terminal is attached. A job from the /threads API parks gated
        -- calls as approval asks a client answers over HTTP (perm.pending,
        -- POST /threads/<id>/approvals/<rid>); every other job resolves them
        -- through perm.headless_decision: one governed, auditable point rather
        -- than an unattended bypass. Set BOGGART_HEADLESS_POLICY=deny to
        -- withhold them from inbound work entirely.
        local out = {}
        local turn = { done = false }
        local S
        local turn_actor = "serve:turn:" .. tostring(job.id)
        bog.sched.add(turn_actor, coroutine.create(function()
          turn.okr, turn.res = bog.try(function()
            if job.workflow_job then
              local handle, why = assert(triggers and triggers.workflows, "this process runs no workflows"):execute(job.workflow_job)
              if not handle then error(why) end
              return handle:snapshot()
            end
            -- Keep the turn the way the REPL keeps one (BMUX-136): titled from
            -- the first prompt, checkpointed as it runs, saved again below
            -- whatever happens. Without this the row stayed empty and the next
            -- start pruned it, so every HTTP, trigger and console turn was lost.
            --
            -- A job that names its thread or session runs in it: threadops
            -- binds that session, and its thread's worktree when it has one,
            -- before the turn starts, and refuses other binds until end_turn.
            local okb, bcode, bwhy = require("threadops").begin_turn(job.sid, { thread = job.thread_id })
            if not okb then error(tostring(bcode) .. ": " .. tostring(bwhy), 0) end
            S = bog.active_session()
            bog.title_session(S, job.text)
            local hooks = {}
            if job.approvals == "park" then
              -- parked: perm.track announces permission:ask; the decision
              -- arrives through perm.resolve, or the park deadline below
              hooks.on_ask = function(rec) rec.serve_job = job.id end
            end
            local opts = perm.turn_opts({}, hooks)
            if opts.checkpoint == nil then
              opts.checkpoint = function() pcall(bog.save_session) end
            end
            return require("trigger_authority").execute(job,function()
              return bog.api.run_on(S, job.text,
                function(chunk) out[#out + 1] = chunk end, opts)
            end)
          end)
          turn.done = true
        end))
        local cancelled = false
        -- Which parked asks are this turn's: the queue is serial, so every ask
        -- made since the turn started (its sub-agents' too) belongs to it.
        local turn_t0 = perm.clock()
        local function owned(rec)
          if rec.decision ~= nil then return false end
          if rec.serve_job ~= nil then return rec.serve_job == job.id end
          if S and rec.session ~= nil and tostring(rec.session) == tostring(S.id) then return true end
          return (rec.asked_at or 0) >= turn_t0
        end
        while not turn.done do
          if h.stopping or control.cancel_requested(job.id) then
            -- a cancel, or the daemon stopping (SIGTERM, POST /shutdown):
            -- a turn parked on an ask must not keep the process alive
            cancelled = true
            pcall(bog.sched.kill, turn_actor)
            break
          end
          local now, contended = perm.clock(), #queue > 0
          local limit = contended and park_contended or park_timeout
          for rid, rec in pairs(perm.pending) do
            if owned(rec) and now - (rec.asked_at or now) >= limit then
              local reason = contended and "timeout: other work is queued" or "timeout"
              if perm.expire(rec, reason) then
                bog.events.emit("serve:ask_expired", { id = job.id, thread_id = job.thread_id,
                  request_id = rid, reason = reason, waited_s = math.floor(now - (rec.asked_at or now)) })
                if job.thread_id then
                  bog.events.emit("thread:approval_expired", { thread_id = job.thread_id,
                    request_id = rid, reason = reason })
                end
              end
            end
          end
          proc.sleep(0.05)
        end
        control.forget_job(job.id)
        control.running_job = nil
        if cancelled then
          -- Asks the dropped turn parked can never be answered now.
          for _, rec in pairs(perm.pending) do
            if owned(rec) then
              rec.decision, rec.reason = "reject", h.stopping and "stopping" or "cancelled"
              pcall(perm.settle, rec)
            end
          end
          if S then pcall(bog.api.repair_history, S) end
        end
        -- Success, error or cancel: whatever the transcript holds now (at
        -- least the user's message) is stored before anyone is told the turn
        -- is done.
        if not job.workflow_job then
          pcall(bog.save_session)
          pcall(require("threadops").end_turn)
        end
        local okr, res = turn.okr, turn.res
        if cancelled then okr, res = false, "cancelled" end
        bog.events.emit("serve:done", { id = job.id, ok = okr == true, cancelled = cancelled or nil,
                                        thread_id = job.thread_id,
                                        text = table.concat(out),
                                        result = okr and res or tostring(res) })
      else
        proc.sleep(0.1)   -- yields a uv timer: the loop turns, the port answers
      end
    end
    -- Stopping: a thread push still talking to its remote dies with the
    -- daemon instead of outliving it in its own process group.
    pcall(require("threadops").shutdown)
    for _, s in ipairs(subs) do pcall(bog.events.off, s) end
    h.ended = true
  end)
  bog.sched.add(opts.actor or "serve", co)
  return h
end

return M
