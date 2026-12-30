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

-- A wait is always finite: a non-number, zero, negative, NaN or inf falls back
-- to the default or is clamped to SECONDS_MAX (a week), so a deadline can
-- always be computed and stored (json.encode refuses inf).
local SECONDS_MAX = 7 * 24 * 3600
local function seconds(name, default)
  local v = tonumber(os.getenv(name) or "")
  if v and v == v and v > 0 then return math.min(v, SECONDS_MAX) end
  return default
end
M.seconds = seconds

-- start(opts) -> handle. opts.control: the control module (required).
-- opts.triggers: the triggers module, for workflow occasions (serve mode);
-- without it serve:workflow occasions are not taken. opts.before_first_turn:
-- called once, in the first job's actor, before it. opts.actor: the actor id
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
  -- Now that jobs are heard: apply what was decided while no serve was up
  -- (approvals.lua queues those as replay jobs).
  pcall(function() require("approvals").recover() end)
  -- A turn that suspended itself on a waitpoint (wait_for) is re-entered when
  -- the token is answered or expires: now, for those settled while no serve
  -- was up, and whenever one settles from here on (BSWARM-42).
  local function reenter() pcall(function() require("waitpoint").reenter() end) end
  for _, ev in ipairs({ "waitpoint:resolved", "waitpoint:expired" }) do
    subs[#subs + 1] = bog.events.on(ev, reenter, { desc = "serve: re-enter a suspended turn", source = "serveloop.lua" })
  end
  reenter()
  -- serve.resume_on_start (BSWARM-55): threads a drain cut off are continued
  -- under the same thread ids, now that their jobs are heard.
  if opts.resume_on_start then
    local okr, res = pcall(function() return require("threadapi").resume_interrupted({ reason = "shutdown" }) end)
    h.resumed = okr and res or nil
    if okr and res and #res.queued > 0 then
      bog.events.emit("serve:resumed_on_start", { threads = res.queued })
    end
  end
  -- stop(reason): with "shutdown" (a drain, BSWARM-55) the running turn is
  -- marked interrupted for its thread, not cancelled.
  function h:stop(reason) self.stopping = true; self.stop_reason = reason end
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
      -- draining (BSWARM-55): no job starts; between jobs the loop ends
      if h.draining then h.stopping = true; break end
      local job = table.remove(queue, 1)
      if job and control.cancel_requested(job.id) then
        -- cancelled while it waited: never started, still answered
        control.forget_job(job.id)
        if job.replay then
          -- an approved waitpoint that never ran is pending again, not lost
          pcall(require("approvals").replayed, job.replay, false, "cancelled", "cancelled before it started")
        end
        if job.goal_id then pcall(require("goaltasks").cut, job.goal_id, "cancelled before it started") end
        bog.events.emit("serve:done", { id = job.id, ok = false, cancelled = true,
                                        text = "", result = "cancelled before it started" })
      elseif job then
        -- read before serve:running: the thread's interrupted mark goes when
        -- its next turn starts (threadapi)
        if not job.workflow_job and not job.replay then
          job.interrupted = job.interrupted or M.thread_interrupted(job.thread_id) or nil
        end
        bog.events.emit("serve:running", { id = job.id, text = job.text,
                                           source = job.source, thread_id = job.thread_id,
                                           goal_id = job.goal_id, session_id = M.job_session(job) })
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
          -- held to the thread's own sandbox, whatever the turn starts
          turn.okr, turn.res = require("threadmode").hold(job, function() return bog.try(function()
            local first = opts.before_first_turn
            if first then opts.before_first_turn = nil; first() end
            if job.replay then return M.replay(job) end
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
            -- a resume (BMUX-241) has no prompt: the transcript ends in the
            -- tool result of a call approved after a restart
            if not job.resume then bog.title_session(S, job.text) end
            -- @thread:<id> and #N in the prompt (BMUX-220): expanded here, in
            -- the turn's actor, so gh yields instead of holding the loop
            if not job.resume and not job.goal_id and type(job.text) == "string" and job.text:find("[@#]") then
              job.text = require("threadrefs").expand(job.text, job.thread_id)
            end
            -- continuing a turn a shutdown or crash cut off (BSWARM-41):
            -- every unanswered call is answered by case first, so the
            -- resume runs nothing again
            -- (a new prompt to such a thread gets the same answers)
            if job.interrupted then
              M.repair_interrupted(S, job.thread_id)
            end
            -- A thread with its own mode runs under it (BMUX-194, lua/threadmode.lua);
            -- any other job keeps the process state.
            local hooks = require("threadmode").hooks_for(job)
            if job.approvals == "park" or perm.headless_policy() == "inbox" then
              -- parked: perm.track writes the ask's waitpoint and announces
              -- permission:ask (and so approval:new in the inbox); the
              -- decision arrives through perm.resolve, or the park deadline
              -- below. BOGGART_HEADLESS_POLICY=inbox parks every job's asks
              -- this way, not only a thread turn's (BMUX-165).
              hooks.before_track = function(rec)
                rec.serve_job, rec.thread_id, rec.durable = job.id, job.thread_id, true
                rec.deadline = os.time() + math.ceil(park_timeout)
                -- an ask from a child thread is labelled with the child
                -- (BMUX-206): its name in the inbox, its own thread id
                local kid = require("threadkids").current()
                if kid then
                  rec.agent_id, rec.agent_name, rec.child_thread = kid.agent_id, kid.name, kid.thread_id
                end
              end
              hooks.on_ask = function() end
            end
            -- a goal run as tasks (BSWARM-11): the turn is the goal, and its
            -- agents ask through the same hooks
            if job.goal_id then
              return require("trigger_authority").execute(job, function()
                return require("goaltasks").turn(job, S, hooks, function(chunk) out[#out + 1] = chunk end)
              end)
            end
            local opts = perm.turn_opts({}, hooks)
            if opts.checkpoint == nil then
              opts.checkpoint = function() pcall(bog.save_session) end
            end
            -- the thread's own model, else the serve's, and a switch's
            -- handoff view (BMUX-204, lua/threadmodel.lua)
            require("threadmodel").turn_opts(job, S, opts)
            return require("trigger_authority").execute(job,function()
              return M.run_turn(S, (not job.resume) and job.text or nil,
                function(chunk) out[#out + 1] = chunk end, opts)
            end)
          end) end)
          turn.done = true
        end))
        local cancelled = false
        -- The turn's `choose` questions park for any client (BMUX-197).
        local Q = require "questions"
        Q.bind(job)
        -- Which parked asks are this turn's: the queue is serial, so every ask
        -- made since the turn started (its sub-agents' too) belongs to it.
        local turn_t0 = perm.clock()
        local function owned(rec)
          if rec.decision ~= nil then return false end
          if rec.serve_job ~= nil then return rec.serve_job == job.id end
          if S and rec.session ~= nil and tostring(rec.session) == tostring(S.id) then return true end
          return (rec.asked_at or 0) >= turn_t0
        end
        -- stopping: no actor started now would be run to its end
        local function settle_in_place()
          if h.stopping or h.draining then require("threadkids").detached = false end
        end
        while not turn.done do
          if h.stopping or control.cancel_requested(job.id) then
            settle_in_place()
            -- a cancel, or the daemon stopping (SIGTERM, POST /shutdown):
            -- a turn parked on an ask must not keep the process alive
            cancelled = true
            M.kill_turn(turn_actor)
            break
          end
          local waiting = 0
          for _, q in ipairs(queue) do
            if not control.cancel_requested(q.id) then waiting = waiting + 1 end
          end
          local now, contended = perm.clock(), waiting > 0
          local limit = contended and park_contended or park_timeout
          -- a question waits until its deadline, or the contended bound
          -- once other work is queued, like an approval ask
          for _, qrec in pairs(Q.pending) do
            local late = os.time() >= (qrec.deadline or 0)
              or (contended and now - (qrec.asked_at or now) >= park_contended)
            if qrec.job == job.id and qrec.decision == nil and late then
              Q.expire(qrec, contended and "timeout: other work is queued" or "timeout")
            end
          end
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
        -- The turn is over: a child it spawned and never awaited is stopped
        -- with it (BMUX-206). It could report to nobody, and it would go on
        -- writing while the next job binds another thread's checkout.
        settle_in_place()
        if not cancelled then M.stop_children(turn_actor, "the parent's turn ended") end
        -- a stopping serve leaves the goal as it stands, to be taken up again
        if job.goal_id then
          pcall(require("goaltasks").cut, job.goal_id, cancelled and not h.stopping and "cancelled" or nil)
        end
        control.forget_job(job.id)
        control.running_job = nil
        Q.unbind()
        Q.drop(job.id, h.stopping and "stopping" or "cancelled")
        if cancelled then
          -- Asks the dropped turn parked can never be answered now.
          -- Stopping is not an answer: a durable ask keeps its waitpoint and
          -- the next serve lists it again (BSWARM-43). A cancel is final.
          for _, rec in pairs(perm.pending) do
            if owned(rec) then
              rec.decision, rec.reason = "reject", h.stopping and "stopping" or "cancelled"
              if h.stopping then rec.keep_waitpoint = true end
              pcall(perm.settle, rec)
            end
          end
          -- Stopping (a drain): every call the turn left unanswered is
          -- answered by case now, while it is known which were running
          -- (BSWARM-41); a parked one keeps its waitpoint. A cancel heals
          -- the history as before.
          if S and h.stopping then pcall(M.repair_interrupted, S, job.thread_id)
          elseif S then pcall(bog.api.repair_history, S) end
        end
        -- Success, error or cancel: whatever the transcript holds now (at
        -- least the user's message) is stored before anyone is told the turn
        -- is done.
        if job.replay then
          pcall(require("threadops").end_turn)
          -- Cancelled while it ran: its outcome is unknown, so it is reported
          -- failed and never run again (a cut-off replay is not retried).
          local applied = (not cancelled) and turn.okr == true
          local resumed = applied and job.resume_after == true
            and require("threadapi").resume_thread(job.replay.thread_id) ~= nil
          pcall(require("approvals").replayed, job.replay, applied,
            cancelled and "cancelled while applying: outcome unknown" or turn.res,
            (not cancelled) and job.replay_not_started or nil, { resumed = resumed == true })
        elseif not job.workflow_job then
          -- a plan turn's last message is the thread's plan (BMUX-195)
          if not cancelled then pcall(require("threadmode").after_turn, job, turn.okr == true, S) end
          pcall(bog.save_session)
          pcall(require("threadops").end_turn)
        end
        local okr, res = turn.okr, turn.res
        if cancelled then okr, res = false, "cancelled" end
        -- steering that came after the turn's last request never reached the
        -- model: it is handed back (threadapi queues it next, BMUX-196)
        -- rather than riding silently into some later turn
        local steer_left
        if S and type(S.inbox) == "table" and #S.inbox > 0 then
          steer_left, S.inbox = S.inbox, {}
        end
        bog.events.emit("serve:done", { id = job.id, ok = okr == true, cancelled = cancelled or nil,
                                        interrupted = (cancelled and h.stopping and h.stop_reason) or nil,
                                        thread_id = job.thread_id, goal_id = job.goal_id, steer_left = steer_left,
                                        session_id = S and S.id or nil,
                                        text = table.concat(out),
                                        result = okr and res or tostring(res) })
      else
        proc.sleep(0.1)   -- yields a uv timer: the loop turns, the port answers
      end
    end
    -- Stopping with approved waitpoints still queued (behind another
    -- thread's parked turn, say): nothing of theirs ran, so each goes back
    -- to pending for the next serve, rather than staying "applying" under a
    -- dead owner and being failed as "outcome unknown" (BMUX-235).
    for i = #queue, 1, -1 do
      local job = queue[i]
      if job and job.replay then
        table.remove(queue, i)
        pcall(control.forget_job, job.id)
        pcall(require("approvals").replayed, job.replay, false, nil, "stopping")
      end
    end
    -- Any other job still queued never started: it is answered (its thread's
    -- turn list says so) rather than dropped without a word (BSWARM-55).
    -- However the loop was stopped, a thread's prompt goes with it (BSWARM-63),
    -- so threadapi can keep it on the thread for the next serve instead of
    -- losing it; one a person cancelled while it waited is just cancelled.
    local drained = h.stop_reason or "shutdown"
    for _, job in ipairs(queue) do
      local thread_job = not control.cancel_requested(job.id) and job.thread_id and not job.workflow_job and not job.replay
      -- a goal's turn is taken up again as the goal, never as its text
      if job.goal_id then pcall(require("goaltasks").cut, job.goal_id) end
      bog.events.emit("serve:done", { id = job.id, ok = false, cancelled = true, goal_id = job.goal_id,
        thread_id = job.thread_id, text = "", result = "the serve stopped before this turn started",
        interrupted = thread_job and drained or nil, unstarted = thread_job and true or nil,
        prompt = thread_job and job.text or nil, approvals = thread_job and job.approvals or nil,
        resume = thread_job and (job.resume or job.goal_id and true) or nil })
      pcall(control.forget_job, job.id)
    end
    for i = #queue, 1, -1 do queue[i] = nil end
    -- Stopping: a thread push still talking to its remote dies with the
    -- daemon instead of outliving it in its own process group.
    pcall(require("threadops").shutdown)
    -- so does a code-mode run (POST /mcp/code), which would hold the process
    if control.stop_runs then pcall(control.stop_runs) end
    for _, s in ipairs(subs) do pcall(bog.events.off, s) end
    h.ended = true
  end)
  bog.sched.add(opts.actor or "serve", co)
  return h
end

-- drain(h, control, opts) -> handle (BSWARM-55): a graceful stop, for
-- SIGTERM/SIGINT or an update. Nothing new starts (control.draining: every
-- write route but cancels, answers and /shutdown is 503 "draining"); the
-- running turn is stopped with what it started, its unanswered calls are
-- answered by case (a parked approval keeps its waitpoint and is listed again
-- by the next serve), its thread is marked interrupted with reason
-- "shutdown", and the session is saved. If the loop has not ended by the
-- deadline (BOGGART_SERVE_DRAIN_TIMEOUT, default 20 s: every wait has one),
-- every child process still running is killed and opts.on_timeout runs (boot:
-- exit). opts.on_drain runs first (boot: stop the triggers).
function M.drain(h, control, opts)
  opts = opts or {}
  if control.draining then return nil, "already draining" end
  control.draining = true
  local timeout = seconds("BOGGART_SERVE_DRAIN_TIMEOUT", 20)
  bog.events.emit("serve:draining", { reason = opts.reason or "shutdown", deadline = os.time() + math.ceil(timeout),
    running = control.running_job, queued = #h.queue })
  if opts.on_drain then pcall(opts.on_drain) end
  local uv = require "uv"
  local reason = opts.reason or "shutdown"
  h.draining, h.stop_reason = true, reason
  -- A running turn may get a grace period to finish on its own
  -- (BOGGART_SERVE_DRAIN_GRACE seconds, default 0, kept under the deadline);
  -- with none, or past it, it is stopped. No new job starts either way.
  local grace = math.min(tonumber(os.getenv("BOGGART_SERVE_DRAIN_GRACE") or "") or 0, timeout / 2)
  if grace ~= grace or grace < 0 then grace = 0 end
  local d = { timer = nil, fired = false }
  if grace > 0 and control.running_job then
    local g = uv.new_timer()
    d.grace = g
    g:start(math.floor(grace * 1000), 0, function()
      pcall(uv.close, g)
      if not h.ended then h:stop(reason) end
    end)
  else
    h:stop(reason)
  end
  local t = uv.new_timer()
  d.timer = t
  t:start(math.floor(timeout * 1000), 0, function()
    d.fired = true
    pcall(uv.close, t)
    if h.ended then return end
    local okp, proc = pcall(require, "proc")
    local killed = okp and proc.kill_all and proc.kill_all("sigkill") or 0
    bog.events.emit("serve:drain_timeout", { killed = killed, waited_s = timeout })
    if opts.on_timeout then opts.on_timeout() end
  end)
  function d:cancel()
    for _, t2 in ipairs({ self.timer, self.grace }) do
      if t2 and not uv.is_closing(t2) then pcall(uv.timer_stop, t2); pcall(uv.close, t2) end
    end
  end
  return d
end

-- Serve turns off the main thread (actors-and-bus Phase 4): the job's model
-- loop runs on a worker actor and each tool call comes back to the turn's
-- actor here, through the gated run_tool perm.turn_opts built, so parked asks,
-- thread modes and the trigger authority apply as before. On by default;
-- BOGGART_SERVE_ACTOR_TURNS=0 (or M.actor_turns = false) keeps serve turns on
-- main unless api.agent_free_main is on (the default; it would refuse them
-- there). A model handoff's request view crosses as its data. A turn that
-- cannot cross here (specialist dispatch, which api.run_on decides first, or
-- one of api.main_exempt's turns) goes to api.run_on, which crosses what it
-- can and lets only the exempt ones run on main.
-- M.actor_setup: Lua source for the actor (a test's scripted model).
M.actor_turns = os.getenv("BOGGART_SERVE_ACTOR_TURNS") ~= "0"
M.actor_setup = nil
function M.run_turn(S, text, on_text, opts)
  if M.actor_turns or (bog.api and bog.api.agent_free_main) then
    local r = table.pack(pcall(require("workers").session_turn, S, text, on_text, opts,
      { setup = M.actor_setup }))
    if not r[1] then error(r[2], 0) end
    if r[2] then return r[3], r[4] end
    return bog.api.run_on(S, text, on_text, opts)
  end
  -- Serve opted out: on_main, so run_on (which crosses main turns itself,
  -- api.actor_turns) does not override it.
  return bog.api.run_on(S, text, on_text, setmetatable({ on_main = true }, { __index = opts }))
end

-- Cancel or stop (BMUX-229): drop the turn's actor AND everything it started
-- -- the sub-agents it spawned (and theirs), and every child process any of
-- them has running (a bash tool call, a build) -- so nothing keeps writing
-- into the worktree after the turn is reported cancelled, and no late ask is
-- attributed to the next job. Returns how many actors and processes went.
function M.kill_turn(turn_actor)
  local sched = bog.sched or require("sched")
  local ids = { turn_actor }
  if sched.descendants then
    for _, id in ipairs(sched.descendants(turn_actor)) do ids[#ids + 1] = id end
  end
  local owners = {}
  for _, id in ipairs(ids) do owners[id] = true end
  local procs = 0
  local okp, proc = pcall(require, "proc")
  if okp and proc.kill_owned then procs = proc.kill_owned(owners) end
  local actors = 0
  -- children first, so none is resumed between its parent's kill and its own
  for i = #ids, 1, -1 do
    local okk, gone = pcall(sched.kill, ids[i])
    if okk and gone then actors = actors + 1 end
  end
  return actors, procs
end

-- job_session(job) -> the id of the session the job's turn will run in, or nil
-- (a thread or an active session with no turn yet has none until it starts).
function M.job_session(job)
  if job.workflow_job or job.replay then return nil end
  if job.sid ~= nil then return math.tointeger(tonumber(job.sid)) or job.sid end
  if job.thread_id ~= nil then
    local ok, row = pcall(function() return require("threadstore").get(job.thread_id) end)
    local sid = ok and type(row) == "table" and row.session_id or nil
    return math.tointeger(tonumber(sid)) or sid
  end
  local S = bog.active_session()
  return S and S.id or nil
end

-- stop_children(actor, why) -> n: every spawned agent still running under
-- `actor` (a finished or cancelled turn) is stopped, with what it started.
-- Only agents: anything else the turn added (a background op) is left alone.
-- A child thread's row says "stopped" with why.
function M.stop_children(actor, why)
  local sched = bog.sched or require("sched")
  local th = package.loaded.thread
  if not (sched.descendants and th and th.live_recs) then return 0 end
  local kids = require("threadkids")
  local n = 0
  for _, id in ipairs(sched.descendants(actor)) do
    if th.live_recs[id] and sched.alive(id) then
      pcall(kids.drop_asks, id, why)
      pcall(kids.finished, id, "stopped", why)
      M.kill_turn(id)
      n = n + 1
    end
  end
  return n
end

-- thread_interrupted(tid) -> bool: the thread's last turn was cut off
-- (threadapi marks it; the next turn to start clears it).
function M.thread_interrupted(tid)
  if tid == nil then return false end
  local ok, row = pcall(function() return require("threadstore").get(tid) end)
  return ok and type(row) == "table" and type(row.meta) == "table" and type(row.meta.interrupted) == "table"
end

-- repair_interrupted(S, thread_id) -> changed, counts: api.repair_interrupted
-- with the approval inbox as the judge of which calls are parked.
function M.repair_interrupted(S, thread_id)
  local approvals = require "approvals"
  local changed, counts = bog.api.repair_interrupted(S, {
    waitpoint = function(name, input)
      return approvals.waiting_for(name, input, { thread_id = thread_id, session = S and S.id })
    end,
  })
  if changed then pcall(bog.save_session) end
  if changed and bog.events then
    bog.events.emit("serve:repaired", { thread_id = thread_id, session = S and S.id,
      parked = counts.parked, unknown = counts.unknown, not_run = counts.not_run })
  end
  return changed, counts
end

-- Run an approved call that a previous serve process parked (approvals.lua):
-- once, in its thread's worktree, through the ordinary gate. The human has
-- approved exactly this call, so its own ask is answered yes; a guard that
-- denies (a credentials file) still denies, and any other ask is refused.
function M.replay(job)
  local row = job.replay
  local okb, bcode, bwhy = require("threadops").begin_turn(nil, { thread = row.thread_id })
  if not okb then
    -- nothing ran (the thread is leased by another live process, say): the
    -- ask goes back to pending rather than being lost (approvals.replayed)
    job.replay_not_started = tostring(bcode) .. ": " .. tostring(bwhy)
    error(job.replay_not_started, 0)
  end
  local perm = require "perm"
  local approvals = require "approvals"
  local run = perm.wrap_run(bog.tools.run, perm.state(), {
    -- answered here and now: never parked, listed or announced, so the
    -- inbox shows no approval:new/resolved pair for it (BMUX-235)
    untracked = true,
    on_ask = function(rec)
      local same = (rec.name or rec.tool) == row.tool
        and approvals.input_hash(rec.name or rec.tool, rec.input) == row.input_hash
      -- the approval was for where the write landed when it was parked, in
      -- the workspace or out of it; a target that moved since is not what was
      -- approved (BMUX-247). A row an older version parked has only
      -- diff.target, set when the write was outside the workspace.
      local was = type(row.resolved) == "string" and row.resolved
        or type(row.diff) == "table" and type(row.diff.target) == "string" and row.diff.target or nil
      local now = rec.resolved
      if type(row.targets) == "table" then
        for i, t in ipairs(row.targets) do
          local cur = type(rec.targets) == "table" and rec.targets[i] or nil
          if not cur or cur.resolved ~= t.resolved then
            was, now = tostring(t.resolved), cur and cur.resolved
            break
          end
        end
      end
      if same and was and now ~= was then
        same = false
        rec.reason = "the write's target changed since it was approved: it was " .. was
          .. ", it is now " .. tostring(now)
        if bog.events then
          pcall(bog.events.emit, "permission:target_changed", { request_id = row.request_id, tool = row.tool,
            was = was, now = tostring(now), thread_id = row.thread_id })
        end
      end
      -- nor for another key or account than the one it named (BBONE-146)
      local as = same and perm.credential_changed({ tool = row.tool, input = row.input, credential = row.credential })
      if as then
        same = false
        rec.reason = "the server or account this call uses changed since it was approved: it is now " .. as
        if bog.events then
          pcall(bog.events.emit, "permission:credential_changed", { request_id = row.request_id, tool = row.tool,
            was = type(row.credential) == "table" and row.credential.label or "not known", now = as,
            thread_id = row.thread_id })
        end
      end
      rec.decision = same and "approve" or "reject"
    end,
  })
  local result = run(row.tool, row.input)
  if type(result) == "string" and result:find("^Tool error:") then error(result, 0) end
  -- The turn that parked this call ended at the restart, its tool_use
  -- answered "[interrupted]". Put the real result there and have the turn
  -- resumed (BMUX-241), so the model sees what it did.
  local okS, S = pcall(function() return bog.active_session and bog.active_session() end)
  if okS and S and M.answer_interrupted(S, row, result) then
    pcall(bog.save_session)
    job.resume_after = true
  end
  return result
end

-- answer_interrupted(sess, row, result) -> true when the transcript ENDS in
-- the tool round that holds the parked call (row.tool, input matching
-- row.input_hash) and its result was "[interrupted]" or still pending: that
-- result becomes `result`. Anything else (the thread has moved on, the call
-- is not there) leaves the transcript alone and returns false.
function M.answer_interrupted(sess, row, result)
  local msgs = type(sess) == "table" and sess.messages
  if type(msgs) ~= "table" or #msgs < 2 then return false end
  local last, prev = msgs[#msgs], msgs[#msgs - 1]
  if last.role ~= "user" or type(last.content) ~= "table" then return false end
  if prev.role ~= "assistant" or type(prev.content) ~= "table" then return false end
  local approvals = require "approvals"
  local uses = {}
  for _, b in ipairs(prev.content) do
    if b.type == "tool_use" and b.id ~= nil then uses[b.id] = b end
  end
  for _, b in ipairs(last.content) do
    local u = b.type == "tool_result" and uses[b.tool_use_id]
    local interrupted = b.pending or (b.is_error and type(b.content) == "string"
      and b.content:sub(1, 13) == "[interrupted]")
    if u and interrupted and u.name == row.tool
        and approvals.input_hash(u.name, u.input or {}) == row.input_hash then
      b.content, b.is_error, b.pending = tostring(result or ""), nil, nil
      return true
    end
  end
  return false
end

return M
