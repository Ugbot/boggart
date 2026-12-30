-- goal.lua -- run turns toward a goal until a done-check passes, or a budget is
-- spent. The difference between an agent that answers and one that achieves.
--
-- A goal is three things:
--   * a task       -- what to work toward (the first turn's instruction);
--   * a done-check -- how we know it is achieved;
--   * a budget     -- the hard turn cap that makes "run until" safe rather than
--                     "run forever". A goal is NEVER unbounded.
--
-- The supervisor runs a turn, re-checks, and feeds the check's own output back
-- as the next turn's context -- a failing test, a missing file, a fact that is
-- not yet set -- so the model steers itself with evidence instead of a guess.
--
-- Two families of check. Deterministic ones (function / shell / fact / exists)
-- are reliable and are what the tests exercise. The default, when no check is
-- given, is model-judged: the model is told to end its reply with a sentinel
-- once the goal is met, and the loop watches the stream for it -- no second
-- model call. The turn runner is injectable, so the loop, the budget and every
-- deterministic check are testable with no model and no tty.
local M = {}

-- The anti-runaway cap. Every goal inherits this unless it asks for fewer; a
-- caller may raise it, but there is always a finite ceiling.
M.DEFAULT_MAX_TURNS = 8

-- The token the model emits to declare the goal met, in model-judged mode. Kept
-- distinctive so it will not appear by accident in ordinary prose.
M.SENTINEL = "<<GOAL-MET>>"

-- ---- deterministic checks --------------------------------------------------
-- Each check is a function () -> met:boolean, detail:string. detail is the
-- evidence fed back to the next turn, so it should say *why* not-yet-met.

local function trim_tail(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  return "...(truncated)...\n" .. s:sub(#s - n + 1)
end

-- Run a shell command, capturing stdout+stderr and the exit code. sys.exec
-- (lua/proc.lua) yields under a scheduler coroutine so /until does not freeze
-- the studio frame loop or starve a peer agent's HTTP stream; off a coroutine
-- it still blocks, which is what the tests and a bare REPL check want.
local function run_shell(cmd)
  local ok, r = pcall(sys.exec, cmd, 30)
  if not ok or type(r) ~= "table" then
    return 1, "could not launch: " .. cmd
  end
  return r.code or 1, r.out or ""
end

-- compile a `done` spec into a check function.
local function compile(done)
  if type(done) == "function" then return done end
  if type(done) ~= "table" then
    return function() return false, "no done-check" end
  end

  if done.shell then
    return function()
      local exit, out = run_shell(done.shell)
      if exit == 0 then return true, "`" .. done.shell .. "` succeeded" end
      return false, "`" .. done.shell .. "` exited " .. tostring(exit)
        .. ":\n" .. trim_tail(out, 1500)
    end
  end

  if done.exists then
    return function()
      if sys.stat(done.exists) then return true, done.exists .. " exists" end
      return false, done.exists .. " does not exist yet"
    end
  end

  if done.fact ~= nil then
    return function()
      local cur = bog.blackboard and bog.blackboard.get(done.fact)
      local want = done.is
      local met = (want == nil) and (cur ~= nil) or (tostring(cur) == tostring(want))
      if met then return true, "fact '" .. tostring(done.fact) .. "' is " .. tostring(cur) end
      return false, "fact '" .. tostring(done.fact) .. "' is " .. tostring(cur)
        .. (want ~= nil and (", want " .. tostring(want)) or " (unset)")
    end
  end

  return function() return false, "unrecognised done-check" end
end
-- Exposed so other supervisors (loop.lua) reuse the same escape-hatch checks.
M.compile = compile

-- ---- the prompts fed to each turn ------------------------------------------
-- Model-judged goals get the sentinel instruction; checked goals do not (the
-- check, not the model, decides). The continuation carries the last check's
-- detail so the model sees the current obstacle.
--
-- spec.react shapes the same supervisor as a ReAct loop (Yao et al.): Thought
-- then Action (tools) then Observation (the check / tool results). The inner
-- turn is already that loop via tool_use; these prompts make the outer turns
-- the same contract, instead of a vague "keep going".

local function sentinel_note(model_judged)
  if not model_judged then return "" end
  return "\n\nWhen the goal is fully and verifiably achieved -- not before -- end "
    .. "your reply with the exact token " .. M.SENTINEL .. " on its own line. Do "
    .. "not emit it while any part remains undone."
end

local function react_note()
  return "\n\nThis is a ReAct loop (Reason + Act). Each turn:\n"
    .. "1. Thought -- what you know, what is blocking, the next move. Keep it short.\n"
    .. "2. Action -- call tools. Prefer one focused action, or a tight related batch.\n"
    .. "3. Observation -- tool results are the environment; do not invent them."
end

local function first_prompt(task, model_judged, react)
  local body = "Goal: " .. task .. "\n\nWork toward this goal now."
  if react then body = body .. react_note() end
  return body .. sentinel_note(model_judged)
end

local function continue_prompt(task, detail, turn, max, model_judged, react)
  local L = {
    "Goal: " .. task,
    "",
    "The goal is not yet met (turn " .. turn .. " of at most " .. max .. ").",
  }
  if detail and detail ~= "" then
    L[#L + 1] = ""
    L[#L + 1] = react and "Observation (the environment, not a guess):" or "Current obstacle:"
    L[#L + 1] = detail
  end
  L[#L + 1] = ""
  L[#L + 1] = react and "Thought, then Action." or "Continue working toward the goal."
  local body = table.concat(L, "\n")
  if react then body = body .. react_note() end
  return body .. sentinel_note(model_judged)
end

-- ---- the supervisor --------------------------------------------------------
-- spec = {
--   task      = string,                       -- required
--   done      = function | {shell=} | {exists=} | {fact=,is=},  -- optional
--   max_turns = number,                       -- optional, capped default
--   react     = boolean,                      -- ReAct-shaped prompts
--   on_text   = function(chunk),              -- optional stream sink
--   runner    = function(text, sink) -> ...,  -- optional; defaults to a real turn
--   deadline_s = number,                      -- optional wall-clock limit
--   budget_usd = number,                      -- optional estimated-USD limit
--   session   = table,                        -- the session the limits go on
--                                             -- (default: the active one)
--   persist   = boolean,                      -- keep the goal in the store
--                                             -- (lua/goalstore.lua) so it can
--                                             -- be reopened, resumed or replanned
--   goal_id   = string,                       -- continue a stored goal (from
--                                             -- goalstore.resume / .spec)
--   turns_done, resume_note, last_detail      -- set by goalstore.spec
--   tasks     = {string | {task=, name=, ...}, ...},  -- run the goal as
--                                             -- independent tasks, each by its
--                                             -- own agent (lua/goaltasks.lua),
--   verify    = string,                       -- and this command decides
-- }
-- returns { met, turns, detail, budget, stop, goal_id }
--   stop is nil when the goal was met or its turns ran out, "deadline" or
--   "budget_usd" when a limit ended it.
--
-- The turn cap bounds how many turns, not how long or how much: one slow or
-- expensive turn could still run for an hour. deadline_s and budget_usd go on
-- the session for the goal's duration (lua/limits.lua), so the turn loop
-- enforces them mid-turn -- an in-flight call is abandoned at the deadline --
-- and the supervisor checks them between turns.
local function goal_session(spec)
  if type(spec.session) == "table" then return spec.session end
  if bog.active_session then
    local ok, s = pcall(bog.active_session)
    if ok and type(s) == "table" then return s end
  end
  return bog.session
end

function M.run(spec)
  assert(type(spec) == "table" and type(spec.task) == "string" and spec.task ~= "",
    "goal.run needs a task string")
  local max = math.max(1, math.floor(tonumber(spec.max_turns) or M.DEFAULT_MAX_TURNS))
  local runner = spec.runner or function(text, sink) return bog.api.run_turn(text, sink) end
  local check = spec.done and compile(spec.done) or nil
  local model_judged = (check == nil)

  local react = spec.react and true or false
  -- A resumed goal keeps the turns it already spent: the budget is the whole
  -- goal's, not each process's.
  local turns, met, detail, stop = math.max(0, math.floor(tonumber(spec.turns_done) or 0)), false, nil, nil
  local first_turn = turns + 1
  detail = spec.last_detail

  -- Limits on the session for this goal only, restored on every way out.
  local L = require("limits")
  local sess = (spec.deadline_s or spec.budget_usd) and goal_session(spec) or nil
  local restore = {}
  if sess and spec.deadline_s then
    local old = sess.deadline_at
    sess.deadline_at = L.deadline_for(spec.deadline_s, sess)
    restore[#restore + 1] = function() sess.deadline_at = old end
  end
  if sess and tonumber(spec.budget_usd) then
    restore[#restore + 1] = L.limit_usd(sess, tonumber(spec.budget_usd))
  end
  -- A persisted goal records its turns, effects and workers as it goes, so a
  -- crash part way leaves a goal a human can reopen (BSWARM-13). If the run
  -- unwinds with an error the goal stays "running" with no driver, which every
  -- reader sees as interrupted.
  local tasks = type(spec.tasks) == "table" or spec.split == true
  local GS, goal_id
  if (spec.goal_id or spec.persist) and not tasks then
    GS = require("goalstore")
    goal_id = spec.goal_id
    if not goal_id then
      local okg, id = pcall(GS.open, { task = spec.task, done = spec.done, max_turns = max,
        react = react, plan = spec.plan })
      goal_id = okg and id or nil
    end
    if goal_id then
      local s = goal_session(spec)
      restore[#restore + 1] = GS.attach(goal_id, type(s) == "table" and s.id or nil)
    else
      GS = nil
    end
  end
  local _restore <close> = setmetatable({}, { __close = function()
    for i = #restore, 1, -1 do restore[i]() end
  end })
  local function limit_hit()
    if not sess then return nil end
    if L.expired(sess) then return "deadline" end
    if spec.budget_usd and L.over_budget(sess) then return "budget_usd" end
    return nil
  end
  if tasks then return require("goaltasks").run(spec, limit_hit) end

  -- What it may cost, before any turn spends anything (BMUX-338). The
  -- estimate goes back in the result; a front end shows it via on_estimate.
  local estimate
  do
    local oke, e = pcall(M.estimate, { task = spec.task, max_turns = max, turns_done = turns,
      session = goal_session(spec) })
    if oke then estimate = e end
    if estimate and spec.on_estimate then pcall(spec.on_estimate, estimate) end
  end

  -- A deterministic goal might already be satisfied before we spend a turn.
  if check then met, detail = check() end

  while not met and turns < max do
    stop = limit_hit()
    if stop then
      detail = (stop == "deadline") and "the goal's wall-clock deadline passed"
        or "the goal's USD budget is spent"
      break
    end
    turns = turns + 1
    local text
    if turns == 1 then
      text = first_prompt(spec.task, model_judged, react)
    else
      text = continue_prompt(spec.task, detail, turns, max, model_judged, react)
    end
    -- The first turn after a resume carries what the store knows that the
    -- model does not: the plan, and which side effects are uncertain.
    if turns == first_turn and spec.resume_note then
      text = text .. "\n\n" .. spec.resume_note
    end

    local saw_sentinel = false
    runner(text, function(chunk)
      if spec.on_text then spec.on_text(chunk) end
      if model_judged and chunk and chunk:find(M.SENTINEL, 1, true) then
        saw_sentinel = true
      end
    end)

    if check then
      met, detail = check()
    else
      met = saw_sentinel
    end
    if GS then pcall(GS.turn, goal_id, turns, detail) end
  end

  if not met and not stop then stop = limit_hit() end
  local r = { met = met, turns = turns, detail = detail, budget = max, stop = stop, goal_id = goal_id,
    estimate = estimate }
  if GS then pcall(GS.finish, goal_id, r) end
  return r
end

-- ---- the pre-run estimate (BMUX-338) ---------------------------------------
-- What a goal may cost before it runs, off the pricing table (api.price_known),
-- the same table /cost and the USD budget use. A rough ceiling, not a quote:
-- every turn is taken to make ESTIMATE_CALLS model calls, each sending the
-- whole conversation so far and writing ESTIMATE_OUTPUT tokens that the next
-- call then sends back. A goal met early spends less; a tool that reads a
-- large file makes a call spend more.
M.ESTIMATE_CALLS = 3
M.ESTIMATE_OUTPUT = 1500

-- estimate{task, max_turns?, turns_done?, model?, session?, route?} ->
--   { model, known, turns, input_tokens, output_tokens, per_turn_usd, max_usd }
-- known is false when the model has no price and the default rate was used.
function M.estimate(spec)
  spec = spec or {}
  local sess = spec.session
  if type(sess) ~= "table" then
    local ok, s = pcall(function() return bog.active_session and bog.active_session() or bog.session end)
    sess = ok and type(s) == "table" and s or {}
  end
  local model = spec.model or sess.model
  local pin, pout, known = 3, 15, false
  local api = rawget(_G, "bog") and bog.api
  if api and api.price_known then pin, pout, known = api.price_known(model, spec.route) end
  local okw, W = pcall(require, "window")
  local base
  if okw and W.request_tokens then
    local okt, n = pcall(W.request_tokens, type(sess.messages) == "table" and sess.messages or {})
    base = okt and tonumber(n) or nil
  end
  base = (base or 0) + math.ceil(#tostring(spec.task or "") / 4)
  local max = math.max(1, math.floor(tonumber(spec.max_turns) or M.DEFAULT_MAX_TURNS))
  local turns = math.max(0, max - math.max(0, math.floor(tonumber(spec.turns_done) or 0)))
  local calls, out = turns * M.ESTIMATE_CALLS, M.ESTIMATE_OUTPUT
  -- call k sends the base plus the k-1 answers before it
  local input = calls * base + out * calls * (calls - 1) // 2
  local output = calls * out
  local usd = (input * pin + output * pout) / 1e6
  local first = (M.ESTIMATE_CALLS * base + out * M.ESTIMATE_CALLS * (M.ESTIMATE_CALLS - 1) // 2) * pin / 1e6
    + M.ESTIMATE_CALLS * out * pout / 1e6
  return { model = model, known = known and true or false, turns = turns, input_tokens = input,
    output_tokens = output, per_turn_usd = turns > 0 and first or 0, max_usd = usd }
end

-- The line a front end shows before a goal starts.
function M.estimate_line(e)
  if e.turns == 0 then return "estimate: no turns left to spend" end
  return string.format("estimate: ~$%.4f for the first turn, up to ~$%.4f over %d turn%s (%s%s; an estimate, not a bill)",
    e.per_turn_usd, e.max_usd, e.turns, e.turns == 1 and "" or "s", tostring(e.model or "default model"),
    e.known and "" or ", unpriced: default rate")
end

-- ReAct: the same supervisor, with Thought → Action → Observation prompts.
function M.react(spec)
  spec = spec or {}
  local s = {}
  for k, v in pairs(spec) do s[k] = v end
  s.react = true
  return M.run(s)
end

return M
