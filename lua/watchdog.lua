-- watchdog.lua -- liveness checks for the agents on the shared loop.
--
-- 1. Think stalls: an agent burning tokens WITHOUT acting (the 151:1
--    think:output stall that produced the 11/14 chapter-run failure). An agent
--    that has taken several model turns with no new tool call while its output
--    keeps growing gets ONE nudge via its inbox ("stop planning, act"). If it
--    keeps stalling, Phase 0's max_rounds / token_budget fail it and the exit
--    contract reports the failure.
-- 2. Stalled waits: an agent parked on a latch, a worker batch, an IO request
--    or a child process that has seen no progress for longer than that wait
--    kind's threshold is reported once per wait ("agent:stalled", naming the
--    agent and the wait kind). Nothing here kills it: a stalled wait may be a
--    slow server, and the person or the supervisor decides.
-- 3. CPU spin: an agent holding the loop in Lua. The loop cannot turn while it
--    spins, so this timer could never see it; the scheduler's count-hook probe
--    (lua/sched.lua) reports it from inside the spin ("agent:spin") and, past
--    spin_kill_ms, unwinds the agent. A spin inside C is reported once it
--    returns; it cannot be interrupted in-process.
local M = {}
M.interval_ms = 8000   -- how often to look
M.stall_turns = 4      -- model turns with no new tool call before nudging
M.min_output  = 2000   -- ... and only once it has actually burned this many tokens
-- Quiet time (ms) before a wait counts as stalled, per wait kind; nil = never.
-- "decision" waits on a person and "recv" is an idle agent waiting for mail,
-- so neither is a stall. An io wait that streams calls sched.progress on each
-- chunk, so only a silent request ages; proc is long because a child process
-- (a build, a test run) is legitimately quiet for minutes and has its own
-- timeout in the tool that started it. The test runner calls sched.progress too:
-- output of a suite and its end are news (lua/testrun/sched.lua).
M.wait_ms = { latch = 120000, worker = 120000, io = 300000, proc = 900000 }
M.spin_ms = 2000       -- one resume holding the loop this long is a spin
M.spin_kill_ms = nil   -- unwind a spinning agent past this; nil = report only

local function report(kind, id, data)
  data.id = id
  if bog and bog.log then
    if kind == "spin" then
      bog.log(string.format("watchdog: agent %s spinning on the loop (%.0f ms)", tostring(id), data.ms))
    else
      bog.log(string.format("watchdog: agent %s stalled on %s wait (%.0f ms without progress)",
        tostring(id), data.wait, data.ms))
    end
  end
  if bog and bog.events and bog.events.emit then
    pcall(bog.events.emit, kind == "spin" and "agent:spin" or "agent:stalled", data)
  end
  local rec = bog and bog.thread and type(bog.thread.live_recs) == "table" and bog.thread.live_recs[id]
  if bog and bog.telemetry and bog.telemetry.decision then
    pcall(bog.telemetry.decision, { run_id = rec and rec.run_id or id, agent_id = id },
      { tool = "(watchdog)", decision = kind == "spin" and "spin" or ("stall:" .. data.wait) })
  end
end

-- Called by the scheduler's spin probe. `live` is true when the report comes
-- from inside the spin, false when it is measured after the resume returned.
function M.on_spin(id, ms, live)
  report("spin", id, { ms = ms, live = live })
end

-- One sweep over the scheduler's parked actors for stalled waits.
function M.check_waits()
  local sched = bog and bog.sched
  if not (sched and sched.actors and sched.wait_of) then return end
  for _, a in ipairs(sched.actors) do
    local label, quiet = sched.wait_of(a)
    local limit = label and M.wait_ms[label]
    -- A parent parked on its children (a loop's pool, a fan-out) is not the
    -- stall: the children are checked on their own, and name the real wait.
    local waiting_on_kids = label == "latch" and sched.descendants and #sched.descendants(a.id) > 0
    -- A block whose record already holds its decision is answered, only not
    -- yet resumed: the child that answered it may have just exited, and a
    -- sweep landing before the next resume_ready would name a finished wait.
    local answered = a.status == "blocked" and type(a.wait) == "table" and a.wait.decision ~= nil
    if limit and quiet >= limit and not a.stall_reported and not a.paused and not waiting_on_kids
        and not answered then
      a.stall_reported = true
      report("stall", a.id, { wait = label, ms = quiet })
    end
  end
end

-- Hand the spin thresholds to the scheduler (its probe does the measuring).
function M.arm_spin()
  local sched = bog and bog.sched
  if not sched then return end
  sched.spin_ms, sched.spin_kill_ms, sched.on_spin = M.spin_ms, M.spin_kill_ms, M.on_spin
end

local timer

-- One sweep over the live agents (bog.thread.live, id -> rec). Public so a test
-- can drive it deterministically without the timer.
function M.tick()
  M.check_waits()
  local live = bog.thread and bog.thread.live_recs
  if type(live) ~= "table" then return end
  for id, rec in pairs(live) do
    local s = rec.session or {}
    local turns = s._turns or 0
    local tools = s._tools or 0
    local out = (s.usage and s.usage.output) or 0
    local base_t = rec._wd_turns or 0
    local base_tool = rec._wd_tools or 0
    if tools > base_tool then
      -- A tool ran since last look: real progress. Reset the baseline + arming.
      rec._wd_turns, rec._wd_tools, rec._wd_nudged = turns, tools, false
    elseif (turns - base_t) >= M.stall_turns and out >= M.min_output and not rec._wd_nudged then
      -- Stalled: many turns, no new tool call, tokens climbing. Classify first
      -- (swarm.supervise on the tier ladder, opt-in; nil keeps the old reading
      -- of "stuck"), then nudge accordingly -- once.
      local status = bog.ladder_sites and bog.ladder_sites.supervise(rec) or "stuck"
      rec._wd_status = status
      if status == "progressing" or status == "done" then
        -- not a stall after all: re-baseline instead of nagging a working agent
        rec._wd_turns, rec._wd_tools = turns, tools
        goto continue
      end
      rec._wd_nudged = true
      s.inbox = s.inbox or {}
      if status == "needs_human" then
        s.inbox[#s.inbox + 1] = "You appear blocked on something only a person can supply. "
          .. "Say plainly what you need and stop; do not keep planning."
        if bog.events and bog.events.emit then
          pcall(bog.events.emit, "agent:needs_human", { id = id })
        end
      elseif status == "looping" then
        s.inbox[#s.inbox + 1] = "You are repeating yourself. Stop and change approach: "
          .. "try something you have not tried, or say plainly that you are blocked and why."
      else
        s.inbox[#s.inbox + 1] =
          "You have taken several turns without calling a tool. Stop planning and ACT "
          .. "now: call a tool to make progress, or say plainly that you are blocked and why."
      end
      if bog.log then
        bog.log(string.format("watchdog: nudged stalled agent %d (%d turns, no tool call)",
          id, turns - base_t))
      end
      if bog.telemetry then
        bog.telemetry.decision({ run_id = rec.run_id or id, agent_id = id },
          { tool = "(watchdog)", decision = "nudge" })
      end
    end
    ::continue::
  end
end

function M.start(interval)
  if timer then return end
  local ok, uv = pcall(require, "uv")
  if not ok or not uv then return end
  interval = interval or M.interval_ms
  M.arm_spin()
  timer = uv.new_timer()
  uv.timer_start(timer, interval, interval, function() pcall(M.tick) end)
end

function M.stop()
  if timer then pcall(function() timer:stop(); timer:close() end); timer = nil end
  local sched = bog and bog.sched
  if sched and sched.on_spin == M.on_spin then sched.spin_ms, sched.spin_kill_ms, sched.on_spin = nil, nil, nil end
end

return M
