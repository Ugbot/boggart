-- mcpcode.lua -- the code-mode MCP surface: exec, wait, cancel, end_task,
-- show_required_actions (BBONE-108, BBONE-123).
--
-- `boggart mcp --code-mode` (the `code` profile) lists these five tools and
-- nothing else; serve offers the same surface on POST /mcp/code. A client
-- does not pick tools one call at a time; it sends a program (Lua, run in the
-- same sandbox as the `lua` tool, with tools.call/search/describe in scope)
-- and gets back a run. A run that finishes inside wait_ms answers in the exec
-- reply; a longer one keeps its run_id and the client follows it with wait,
-- stops it with cancel, and drops a whole task's runs with end_task.
--
-- Why a run is a scheduler actor and not a plain call: a program whose
-- tools.call waits on a process yields, and the wait has to be bounded by the
-- caller's wait_ms without abandoning the run. Between calls the run keeps
-- going: the stdio server turns the scheduler while it waits for the next
-- line (lua/mcpserve.lua), and serve's loop runs it like any other actor, so
-- a long run finishes on its own and wait only collects it (BBONE-124).
-- run_timeout_ms is wall-clock, from exec.
--
-- Where the program runs (BBONE-120): in a pooled child process, `boggart
-- exec-worker` (lua/execpool.lua, lua/execworker.lua), not in this one. The
-- run's actor here holds the lua tool call and answers the worker's frames:
-- each crossing the program makes is admitted in this process, under the
-- floor and budgets below. Stopping a run kills its actor, and the pool kills
-- the worker with it, so a program wedged in C dies at its deadline too.
--
-- Declared successes only: inside a run, tools.call returns a tool's answer
-- only when the tool succeeded; a failure is raised into the program as its
-- typed "Tool error: [kind] ..." (lua/tools.lua deliver). A program that does
-- not catch it fails the run with that kind, so a run reports done only when
-- every failure it met was handled on purpose. A failed or timed-out run
-- carries result_shapes in error.data: the keys and types of what its tool
-- calls returned, never the values (lua/resultshape.lua, BBONE-128).
--
-- notifications/cancelled naming an exec request cancels the run it started;
-- naming a wait in flight, it ends that wait early (BBONE-125).
--
-- Every run has a caller (BBONE-182): the principal who sent the exec, or the
-- scoped serve token when it is bound to none, as approvals names a decider.
-- It comes from the bearer, never from the client's own words, so it is the
-- same after the serve restarts. The run, its refusals and every row it writes
-- to the invocation log carry it.
--
-- A run can be watched (BBONE-175): run:start, run:output, run:tool_call and
-- run:end on the bus, and serve's GET /runs, GET /runs/<id> and
-- POST /runs/<id>/cancel (M.install). Watchers get heads of the intent and the
-- program, never the program itself, all through the credential scanner. The
-- run's lua call is an invocation like any other: its events, its evidence and
-- its log row carry the program as the inbox shows it (M.program_view).
--
-- Output is paged by bytes: each reply carries at most page_bytes of the
-- run's output from its cursor, with has_more and next_cursor; the run's
-- error (when it failed) rides on the last page only, so a client reading
-- pages in order sees it once, after everything the program printed.
--
-- A gated call in a program sent to serve parks in its approval inbox and the
-- run waits for the answer (BBONE-173, park_hooks); its reply lists the asks
-- under `approvals`. Elsewhere, or under an explicit headless policy, a
-- program reaches nothing the headless permission rules refuse: the run
-- goes through perm like any other tools/call, and every tools.call inside it
-- is admitted one by one (lua/invoke.lua), under the run budgets of BBONE-121.
-- Under that sits the code-mode floor (BBONE-119, tools.code_mode_refusal): no
-- shell (bash, sys.exec, sys.shell, any effect-exec tool), no agent starts and
-- no full-authority skill body, whatever the headless rules allow.
local json = require("json")
local TR = require("toolresult")
local M = {}

M.MAX_PROGRAM = 64 * 1024        -- bytes of program source exec accepts
M.MAX_WAIT_MS = 30000            -- longest one exec/wait call holds the reply
M.DEFAULT_WAIT_MS = 10000
M.MAX_RUN_MS = 900000            -- longest a run may live, wall clock
M.DEFAULT_RUN_MS = 300000
M.PAGE_BYTES = 16 * 1024         -- default bytes of output per reply
M.MAX_PAGE_BYTES = 64 * 1024
M.MAX_PARKED = 32               -- calls that may wait in the inbox at once, all runs
M.KEEP_DONE = 64                 -- finished runs kept for wait before the oldest go
M.HEAD_BYTES = 200               -- of the intent, goal and program a watcher is shown
M.LIVE_MAX = 60 * 1024           -- output of a running program kept for watchers
M.LIVE_MS = 150                  -- run:output events of one run are at least this far apart
M.EVENTS_MAX = 500               -- run:output and run:tool_call events one run may emit
M.PREVIEW_BYTES = 2048           -- output a read-scoped token is shown

M.NAMES = { "exec", "wait", "cancel", "end_task", "show_required_actions" }

-- Where a program runs (BBONE-120): in a pooled `boggart exec-worker` child
-- (lua/execpool.lua), so a sandbox hole or a crash costs that child and not
-- this server. Its tool calls still come back here to be admitted. The pool
-- is the default; BOGGART_EXEC_POOL=0 runs programs in this process, as they
-- ran before the pool, for a host that cannot start children. A pool that
-- fails to start a worker fails the run: it never falls back on its own.
M.POOL = nil -- true/false overrides the environment (tests)
function M.use_pool()
  if M.POOL ~= nil then return M.POOL end
  return require("execpool").enabled()
end
-- Start the pool's warm worker now, when the pool is in use.
function M.prewarm()
  if M.use_pool() then pcall(function() require("execpool").refill() end) end
end

-- Kept under 2 KB: clients truncate or drop longer server instructions.
M.INSTRUCTIONS = table.concat({
  "boggart code mode. Do work by sending a Lua program to exec, not by calling tools one at a time.",
  "In the program: tools.call(name, args) runs a boggart tool and returns its text; exec's description",
  "lists them, tools.search(query) finds one and tools.describe(name) gives its schema;",
  "tools.save{name=, fn=<the function>, description=, input_schema=} keeps a function as a tool;",
  "json.encode/decode; print() and the returned value become the run's output.",
  "exec answers with a run: status running|done|failed|cancelled|timeout, run_id, task_id, and a page",
  "of output (has_more, next_cursor). While status is running, call wait(run_id) until it is not.",
  "Page through long output with wait(run_id, cursor=next_cursor).",
  "cancel(run_id) stops one run; end_task(task_id) stops and forgets every run of a task.",
  "Runs keep going between calls. A failed tools.call raises its typed error in the program;",
  "catch it with pcall to carry on. A failed run's error.data.result_shapes shows the keys and",
  "types its tool calls returned. No shell: bash, sys.exec/sys.shell and agent spawns are refused here.",
  "Gated tools (write, edit, ...) follow the server's permission rules: a run whose reply lists",
  "approvals is waiting for a person to allow a call, so keep calling wait;",
  "show_required_actions lists the refusals and approvals waiting.",
}, " ")

local function clamp(n, lo, hi, default)
  n = tonumber(n)
  if not n or n ~= n then return default end
  n = math.floor(n)
  if n < lo then return lo end
  if n > hi then return hi end
  return n
end

local function now_ms() return require("uv").hrtime() / 1e6 end

local function fail(kind, msg) return TR.mcp(TR.error_text(kind, msg)) end

local function state(ctx)
  -- serve's run and task ids carry a tag of this process: a client that asks
  -- for run-1 after a restart must not be shown another client's run-1. A
  -- stdio server has one client, which knows when it ended.
  ctx.code = ctx.code or { tag = ctx.transport == "http" and require("evidence").id("t"):sub(3, 10) .. "-" or "",
                           runs = {}, order = {}, seq = 0, tasks = 0, task_log = {},
                           by_request = {}, interrupted = {}, held_waits = {} }
  return ctx.code
end

local function terminal(run) return run.status ~= "running" end

-- A task's record in the invocation log (lua/invocation_log.lua, BBONE-156).
-- Every run of a task runs under one evidence run id, so the task's
-- invocations, its goal and its outcome export as one training record. The
-- goal is the first goal (else intent) the task was given; end_task writes
-- the outcome and the client's feedback. A host with no evidence database
-- still runs programs: the record is an observation, never a precondition.
local function annotate(log_run, fields)
  local ok, err = pcall(require("invocation_log").annotate, log_run, fields)
  if not ok and bog and bog.log then bog.log("exec task record: " .. tostring(err)) end
  return ok
end

local function task_of(st, task_id, a)
  local t = st.task_log[task_id]
  if not t then
    t = { log_run = require("evidence").id("run"), runs = 0 }
    st.task_log[task_id] = t
  end
  t.runs = t.runs + 1
  if not t.goal then
    local goal = type(a.goal) == "string" and a.goal ~= "" and a.goal or a.intent
    if type(goal) == "string" and goal ~= "" then
      t.goal = goal
      annotate(t.log_run, { goal = goal })
    end
  end
  return t
end

-- Cut `text` at most `max` bytes from `from`, never inside a UTF-8 sequence.
local function slice(text, from, max)
  local last = math.min(#text, from + max - 1)
  if last < #text then
    while last >= from and (text:byte(last + 1) or 0) >= 0x80 and (text:byte(last + 1) or 0) < 0xC0 do
      last = last - 1
    end
    if last < from then last = math.min(#text, from + max - 1) end -- one huge sequence: cut anyway
  end
  return text:sub(from, last), last
end

-- Client text as a watcher sees it: credentials out, control bytes out, short.
-- Scanned before it is cut, so a credential across the cut is still seen.
local function head(text)
  if type(text) ~= "string" then return nil end
  local clean = require("secretscan").redact((slice(text, 1, 4096)))
  return (slice((clean:gsub("[%z\1-\8\11-\31\127]", "?")), 1, M.HEAD_BYTES))
end

-- program_view(program) -> the program as the approval inbox shows it, and as
-- events, the evidence and the invocation log carry it (BBONE-225): control
-- bytes and credentials out, cut at PROGRAM_MAX bytes.
M.PROGRAM_MAX = 4000
function M.program_view(program)
  if type(program) ~= "string" then return nil end
  local clean = require("threadsource").clean
  -- cut far past what is shown first, so the scan's own cost is bounded
  return clean(require("secretscan").redact(clean(program, 8 * M.PROGRAM_MAX)), M.PROGRAM_MAX)
end

local function emit(name, run, data)
  if not (bog and bog.events and bog.events.emit) then return end
  data.run_id, data.task_id, data.caller = run.id, head(run.task_id), run.caller.id
  pcall(bog.events.emit, name, data)
end

-- run:output and run:tool_call: a program may print and call in a loop, so
-- past EVENTS_MAX the run goes on unannounced until its run:end.
local function progress(run, name, data)
  if run.events >= M.EVENTS_MAX then return end
  run.events = run.events + 1
  emit(name, run, data)
end

-- What the program printed since the last run:output.
local function flush_output(run)
  if #run.pending == 0 then return end
  local text = table.concat(run.pending, "\n")
  run.pending, run.flushed_ms = {}, now_ms()
  progress(run, "run:output", { text = (require("secretscan").redact(text)) })
end

local function on_print(run, text)
  if terminal(run) or run.live_full then return end
  local room = M.LIVE_MAX - #run.live
  if #text >= room then text = slice(text, 1, math.max(room, 0)); run.live_full = true end
  run.live = run.live == "" and text or run.live .. "\n" .. text
  run.pending[#run.pending + 1] = text
  if now_ms() - run.flushed_ms >= M.LIVE_MS then flush_output(run) end
end

local function on_call(run, name, result)
  run.calls = run.calls + 1
  if not run.pooled then return end
  flush_output(run)
  local bad = type(result) == "string" and result:sub(1, 11) == "Tool error:"
  progress(run, "run:tool_call", { tool = tostring(name):sub(1, 128), n = run.calls, ok = not bad,
    kind = bad and TR.parse(result).kind or nil })
end

-- Close a run's OTLP span (lua/otlp.lua) once, with its final status.
local function finish_span(run)
  if not run.span then return end
  local span = run.span
  run.span = nil
  require("otlp").finish(span, { ["boggart.exec.status"] = run.status },
    run.status ~= "done" and (run.error and run.error.kind and tostring(run.error.kind) or run.status) or nil)
end

-- A run that has just ended: take what its program report saw, close the
-- report, and say so to anyone holding a reply for it (serve's /mcp/code).
-- A run that did not succeed gets the shapes of the results its program
-- received, which is what a program that crashed on a result needs to fix
-- itself; a cancelled one does not (nobody is fixing it).
local function finalize(run)
  -- an ask it still has parked: nobody will run that call now
  for _, rec in ipairs(run.asks or {}) do
    if rec.decision == nil then rec.decision, rec.reason = "reject", "the run ended (" .. run.status .. ")" end
    pcall(require("perm").settle, rec)
  end
  run.asks = nil
  if run.park_timer then pcall(function() run.park_timer:stop(); run.park_timer:close() end); run.park_timer = nil end
  if run.timer then pcall(function() run.timer:stop(); run.timer:close() end); run.timer = nil end
  if run.report_token then
    local T = require("tools")
    local rep = T.program_reports[run.report_token]
    T.close_report(run.report_token)
    run.report_token = nil
    if rep then
      run.refused = rep.refused
      if (run.status == "failed" or run.status == "timeout") and run.error and not rep.results:empty() then
        run.error.data = run.error.data or {}
        run.error.data.result_shapes = rep.results:sketch()
      end
    end
  end
  finish_span(run)
  flush_output(run)
  emit("run:end", run, { status = run.status, kind = run.error and run.error.kind or nil,
    elapsed_ms = math.floor(run.ended_ms - run.started_ms), calls = run.calls,
    refused = run.refused and #run.refused or 0, output_bytes = #(run.output or "") })
end

-- Stop a running run's actor and everything it started.
local function stop(run, status, err)
  if terminal(run) then return false end
  local sched = bog.sched
  if sched then
    for _, d in ipairs(sched.descendants(run.actor)) do pcall(sched.kill, d) end
    pcall(sched.kill, run.actor)
  end
  run.status, run.ended_ms = status, now_ms()
  run.error = err
  finalize(run)
  return true
end

-- Any running run past its wall-clock deadline is stopped as a timeout.
local function reap(st)
  local t = now_ms()
  for _, id in ipairs(st.order) do
    local run = st.runs[id]
    -- a run waiting for a person is bounded by its ask's own deadline (park)
    if run and not terminal(run) and #(run.asks or {}) == 0 and t >= run.deadline_ms then
      stop(run, "timeout", { kind = "timeout", status = TR.STATUS.timeout,
        message = string.format("run passed its %d ms run_timeout_ms and was stopped", run.run_ms) })
    end
  end
end

function M.tick(st) reap(st) end

-- Who is asking. serve sets ctx.caller per request, in the shape approvals
-- records who decided ({principal?, token?}); over stdio it is the person (or
-- agent, BOGGART_PRINCIPAL) this process runs for.
local function caller_of(ctx)
  local by = ctx.caller or { principal = require("principals").local_id() }
  return { id = by.principal or ("token:" .. tostring(by.token)), token = by.token, principal = by.principal }
end

-- JSON-RPC ids are numbers or strings; 5 and "5" are different requests, and
-- so is the 5 of another client. Over HTTP a client is its caller, its token
-- and the session it was given at initialize: two that share a token count
-- their requests from the same number.
local function request_key(ctx, id)
  if id == nil then return nil end
  local by, s = caller_of(ctx), ctx.client_session
  if type(s) ~= "string" or #s > 128 or not s:find("^[\33-\126]+$") then s = "-" end
  return table.concat({ by.id, tostring(by.token), s, type(id) .. ":" .. tostring(id) }, " ")
end

-- by_request[key] is the runs that exec requests under this id started. One is
-- the rule. A client that sends no session (the newer protocol has none) can
-- share its ids with another, so over HTTP an id stays with every run that was
-- under way, or had just ended, when it came again: a cancel for it then names
-- nobody (M.cancel_request).
M.SHARED_ID_MS = 60000
local function note_request(ctx, st, key, run)
  local ids = {}
  for _, id in ipairs(ctx.transport == "http" and st.by_request[key] or {}) do
    local r = st.runs[id]
    if r and (not terminal(r) or now_ms() - (r.ended_ms or 0) < M.SHARED_ID_MS) then ids[#ids + 1] = id end
  end
  ids[#ids + 1] = run.id
  st.by_request[key] = ids
end

-- Forget the oldest finished runs past KEEP_DONE, so a long session's memory
-- stays bounded; running runs are never dropped.
local function trim(st)
  local done = 0
  for _, id in ipairs(st.order) do
    local r = st.runs[id]
    if r and terminal(r) then done = done + 1 end
  end
  local i = 1
  while done > M.KEEP_DONE and i <= #st.order do
    local r = st.runs[st.order[i]]
    if r and terminal(r) then
      st.runs[st.order[i]] = nil
      table.remove(st.order, i)
      done = done - 1
    else
      i = i + 1
    end
  end
  -- A task whose runs have all been forgotten cannot be ended any more, so
  -- its record goes too: the goal stays in the log, without an outcome.
  local live = {}
  for _, id in ipairs(st.order) do
    local r = st.runs[id]
    if r then live[r.task_id] = true end
  end
  for task_id in pairs(st.task_log) do
    if not live[task_id] then st.task_log[task_id] = nil end
  end
  for k, ids in pairs(st.by_request) do
    local known = false
    for _, id in ipairs(ids) do known = known or st.runs[id] ~= nil end
    if not known then st.by_request[k] = nil end
  end
end

-- Turn the scheduler until `run` ends, wait_ms passes or its deadline does.
-- Other runs' actors progress too: they share the loop.
local function pump(st, run, wait_ms, request)
  if terminal(run) then return end
  M.tick(st)
  if terminal(run) then return end
  if type(bog.activate_agents) == "function" then pcall(bog.activate_agents) end
  local sched = bog.sched or require("sched")
  bog.sched = sched
  local uv = require("uv")
  local until_ms = math.min(now_ms() + wait_ms, run.deadline_ms)
  local fired = false
  local timer = uv.new_timer()
  -- +1: the loop's clock is coarser than hrtime, and a timer that fires a
  -- fraction early would leave a run just short of its deadline for reap.
  timer:start(math.max(0, math.ceil(until_ms - now_ms()) + 1), 0, function() fired = true end)
  if wait_ms <= 0 then
    pcall(sched.step, false)
  else
    pcall(sched.run, { should_stop = function()
      return terminal(run) or (fired and now_ms() >= until_ms)
        or (request ~= nil and st.interrupted[request] == true)
    end })
  end
  pcall(function() timer:stop(); timer:close() end)
  if request ~= nil then st.interrupted[request] = nil end
  M.tick(st)
end

local function cursor_of(run, offset) return run.id .. "@" .. tostring(offset) end

-- A gated call on serve's /mcp/code is asked, not refused (BBONE-173): the ask
-- parks in the approval inbox (lua/approvals.lua) and the run waits for it,
-- while wait goes on reporting "running". Only there: `boggart mcp` over stdio
-- has no inbox. An operator's explicit headless policy other than "inbox"
-- decides as before.
local function parks(ctx)
  if ctx.transport ~= "http" then return false end
  local hd = require("perm").headless_policy(require("perm").state())
  return hd == nil or hd == "" or hd == "inbox"
end

-- The perm hooks that park a run's asks. Time spent waiting for a person is
-- added to the run's deadline. Each ask has its own, kept by a timer, since
-- no request may come to notice it; nothing is persisted, because the program
-- it belongs to does not outlive this process.
local function park_hooks(run, program)
  local perm, uv = require("perm"), require("uv")
  run.asks = {}
  local limit = require("serveloop").seconds("BOGGART_SERVE_PARK_TIMEOUT", 600)
  local arm
  function arm()
    if run.park_timer then run.park_timer:stop() end
    local first
    for _, rec in ipairs(run.asks or {}) do
      if rec.decision == nil then first = math.min(first or math.huge, rec.asked_at + limit) end
    end
    if not first then return end
    run.park_timer = run.park_timer or uv.new_timer()
    run.park_timer:start(math.max(1, math.ceil((first - perm.clock()) * 1000)), 0, function()
      for _, rec in ipairs(run.asks or {}) do
        if perm.clock() >= rec.asked_at + limit then perm.expire(rec, "timeout") end
      end
      arm() -- the loop's clock lags perm's, so a timer can fire a little early
    end)
  end
  return {
    before_track = function(rec)
      -- its own session, so it is never taken for the serve's running turn's
      rec.serve_job, rec.session = "exec:" .. run.id, "exec:" .. run.id
      rec.agent_id, rec.agent_name = "exec:" .. run.id, "code mode"
      rec.run_id, rec.program = run.id, program
      -- the ask for the program itself, when a rule has one approved
      if type(rec.input) == "table" and rec.input.code == program then
        rec.shown_input = { code = M.program_view(program) }
      end
      rec.deadline = os.time() + math.ceil(limit)
    end,
    on_ask = function(rec)
      local waiting = 0
      for _, r in pairs(perm.pending) do
        if r.decision == nil and tostring(r.serve_job):sub(1, 5) == "exec:" then waiting = waiting + 1 end
      end
      if waiting > M.MAX_PARKED then
        rec.decision = "reject"
        rec.reason = string.format("%d code-mode calls already wait for a person; try again once some are answered", M.MAX_PARKED)
        return
      end
      if #run.asks == 0 then run.parked_ms = now_ms() end
      run.asks[#run.asks + 1] = rec
      arm()
      if bog.events then pcall(bog.events.emit, "mcpcode:run_parked", { run_id = run.id, request_id = rec.request_id }) end
      while rec.decision == nil do coroutine.yield("block", rec) end
    end,
    on_done = function(rec)
      for i, r in ipairs(run.asks or {}) do
        if r == rec then
          table.remove(run.asks, i)
          if #run.asks == 0 then
            run.deadline_ms = run.deadline_ms + (now_ms() - run.parked_ms)
            if run.arm_deadline then run.arm_deadline() end
          end
          break
        end
      end
      if run.asks then arm() end
    end,
  }
end

-- Whose run it is, for a reply: who a token speaks for. Without one it is this
-- machine's own account, whose name is no business of the model that reads the
-- reply (and of its provider); GET /runs and the log name it.
local function shown_caller(run) return run.caller.token and run.caller.id or nil end

-- The reply for a run: its state and one page of its output from `offset`.
local function view(run, offset, page_bytes)
  local out = run.output or ""
  local text, last = slice(out, offset + 1, page_bytes)
  local has_more = last < #out
  local v = {
    run_id = run.id, task_id = run.task_id, intent = run.intent, goal = run.goal,
    caller = shown_caller(run), caller_token = run.caller.token,
    status = run.status,
    elapsed_ms = math.floor((run.ended_ms or now_ms()) - run.started_ms),
    output = text, offset = offset, total_bytes = #out, has_more = has_more,
  }
  if has_more then v.next_cursor = cursor_of(run, last) end
  for _, rec in ipairs(run.asks or {}) do
    if rec.decision == nil then
      v.approvals = v.approvals or {}
      v.approvals[#v.approvals + 1] = { id = rec.request_id, tool = rec.name, summary = rec.summary, deadline = rec.deadline }
    end
  end
  -- The terminal data rides on the last page only.
  if terminal(run) and not has_more and run.error then v.error = run.error end
  return v
end

local function answer(v)
  local r = TR.mcp(json.encode(v))
  r.structuredContent = v
  return r
end

-- A client in a server pane works in its own directory, `dir`, not in the
-- serve's: the serve's rules and mode, read at each call as they always are,
-- with that directory for a workspace, and relative paths taken from it.
-- Changes `hooks`; -> the state the run's calls are asked under.
local function elsewhere(dir, hooks)
  local perm = require("perm")
  local function now()
    local st = {}
    for k, v in pairs(perm.state()) do st[k] = v end
    st.workspace = dir
    return st
  end
  hooks.owns_mode, hooks.anchor, hooks.follow = true, true, now
  local track = hooks.before_track
  if track then
    hooks.before_track = function(rec)
      rec.perm_state = nil -- "always" is for the serve, not for one run's copy
      return track(rec)
    end
  end
  return now()
end

local function start(ctx, st, a)
  local perm = require("perm")
  st.seq = st.seq + 1
  local id = "run-" .. st.tag .. st.seq
  local task_id = a.task_id
  if type(task_id) ~= "string" or task_id == "" then
    st.tasks = st.tasks + 1
    task_id = "task-" .. st.tag .. st.tasks
  end
  local run_ms = clamp(a.run_timeout_ms, 1, M.MAX_RUN_MS, M.DEFAULT_RUN_MS)
  local t0 = now_ms()
  local task = task_of(st, task_id, a)
  local run = { id = id, task_id = task_id, intent = a.intent,
                goal = type(a.goal) == "string" and a.goal or nil, caller = caller_of(ctx),
                status = "running", started_ms = t0, run_ms = run_ms, deadline_ms = t0 + run_ms,
                actor = "exec:" .. id .. ":" .. tostring({}), output = "",
                started_at = os.time(), program_head = head(a.program), pooled = M.use_pool(),
                live = "", pending = {}, flushed_ms = 0, calls = 0, events = 0 }
  st.runs[id] = run
  st.order[#st.order + 1] = id
  -- The run as an OTLP span in its task's trace; the program's tool calls
  -- nest under it. The intent is client text, so it passes the credential
  -- scanner before it leaves.
  local otlp = require("otlp")
  run.log_run = task.log_run
  run.span = otlp.start{ name = "exec", trace_key = task.log_run, attrs = {
    ["gen_ai.operation.name"] = "invoke_agent", ["boggart.exec.run_id"] = id,
    ["boggart.exec.task_id"] = task_id, ["boggart.run_id"] = task.log_run,
    ["boggart.exec.caller"] = run.caller.id,
    ["boggart.exec.intent"] = require("secretscan").redact(tostring(a.intent)):sub(1, 200) } }
  -- The program's report (lua/tools.lua open_report): declared successes
  -- only, its results logged for shapes, its refusals noted.
  run.report_token = "exec:" .. id .. ":" .. tostring(run)
  require("tools").open_report(run.report_token, { declared_only = true, pool = run.pooled,
    on_call = function(name, r) on_call(run, name, r) end,
    on_print = run.pooled and function(text) on_print(run, text) end or nil })
  -- The code-mode floor (BBONE-119) rides in the run's authority, so every
  -- call the program makes -- through a coroutine or a nested lua run too --
  -- is refused a shell, an agent start or a full-authority skill body before
  -- the headless rules are asked.
  local hooks = parks(ctx) and park_hooks(run, a.program) or {}
  hooks.context = require("invoke").code_mode_context()
  hooks.shown_input = { code = M.program_view(a.program), timeout_ms = run_ms }
  -- a token that is a principal's: the run is that one's, not the serve's
  hooks.principal = run.caller.token and run.caller.principal or nil
  local gate = ctx.workspace and elsewhere(ctx.workspace, hooks) or perm.state()
  local runner = perm.wrap_run(bog.tools.run, gate, hooks)
  local co = coroutine.create(function()
    if run.span then otlp.push(run.span) end
    -- The lua tool's own running-time deadline is the shorter of its host cap
    -- and run_timeout_ms; the wall-clock one is reap's.
    local okc, res = pcall(require("invoke").with_correlation,
      { run_id = task.log_run, account = run.caller.id },
      runner, "lua", { code = a.program, timeout_ms = run_ms, _report = run.report_token })
    if terminal(run) then return end -- cancelled while parked
    run.ended_ms = now_ms()
    if not okc then
      run.status = "failed"
      run.error = { kind = TR.UNTAGGED, status = TR.STATUS[TR.UNTAGGED], message = tostring(res) }
      finalize(run)
      return
    end
    res = type(res) == "string" and res or tostring(res)
    local p = TR.parse(res)
    if p.ok then
      run.status, run.output = "done", res
    else
      run.status = p.kind == "timeout" and "timeout" or "failed"
      run.error = { kind = p.kind, status = p.status, message = p.message }
    end
    finalize(run)
  end)
  bog.sched = bog.sched or require("sched")
  bog.sched.add(run.actor, co)
  emit("run:start", run, { intent = head(run.intent), program_head = run.program_head, run_timeout_ms = run_ms })
  -- On serve nobody turns this module's clock between requests, so the run's
  -- deadline is a timer there; stdio polls (M.poll).
  if ctx.transport == "http" then
    run.timer = require("uv").new_timer()
    -- set again when an ask is answered: the wait moved the deadline
    function run.arm_deadline()
      if not run.timer then return end
      run.timer:start(math.max(1, math.ceil(run.deadline_ms - now_ms()) + 1), 0, function()
        reap(st)
        -- a timer counts from the loop's cached time, which is behind hrtime
        -- after a slow callback, so it can fire before the deadline: go again
        if not terminal(run) and #(run.asks or {}) == 0 then run.arm_deadline() end
      end)
    end
    run.arm_deadline()
  end
  return run
end

local function get_run(ctx, id)
  if type(id) ~= "string" or id == "" then return nil, fail("validation_error", "needs run_id") end
  local run = state(ctx).runs[id]
  if not run then return nil, fail("not_found", "no run " .. id .. " (finished runs are kept for a while, then dropped)") end
  return run
end

-- The output offset a wait cursor names. -> offset | nil, error result
local function cursor_offset(run, cursor)
  if cursor == nil then return 0 end
  local rid, off = tostring(cursor):match("^(.-)@(%d+)$")
  off = tonumber(off)
  if rid ~= run.id or not off or off > #(run.output or "") then
    return nil, fail("validation_error", "cursor " .. tostring(cursor) .. " is not a cursor of " .. run.id)
  end
  return off
end

-- --------------------------------------------------------------------------
local EXEC = "Run a Lua program against boggart's tools and return its run. In the program, with no require: "
  .. "tools.call(name, {args}) returns the tool's text, json.encode/decode, print() and the returned value "
  .. "are the output. Do a whole step in one program: loop, filter and join there. A failed tools.call raises "
  .. "its typed error (catch it with pcall). tools.search(words) -> {results={{name,signature}},total}; "
  .. "tools.describe(name) has the schema. intent: a few words on what it is for. "
  .. "Answers within wait_ms with status done|failed|timeout and the first page of output, "
  .. "or running and a run_id for wait."

-- What exec says it can call. A client that has to look the tools up first
-- spends a program or two on it in every task, so the description has them:
-- the calls that read a project, then every tool that is not one of boggart's
-- own (an extension's, an MCP server's, a saved one: a name alone says little),
-- each with its arguments, then the names of the rest. Only what a program may
-- run is there, and the whole fits DESCRIPTION_MAX: clients cut a description
-- at 2 KB without a word.
M.DESCRIPTION_MAX = 2000
M.FIRST = { "read", "list", "code_search", "symbol_search", "find_references" }
function M.exec_description()
  local tools, TI, invoke = bog.tools, require("toolindex"), require("invoke")
  local cat = TI.registry_catalog(function(name)
    return invoke.permits(name) and not tools.code_mode_refusal(name) and name:sub(1, 7) ~= "skill__"
  end)
  local by, added, rest = {}, {}, {}
  for _, c in ipairs(cat) do by[c.name] = c end
  local text = EXEC .. "\nTools:"
  local sep = " "
  local more = "; %d more: tools.search()"
  local function put(s)
    if #text + #sep + #s + #more + 4 > M.DESCRIPTION_MAX then return false end
    text, sep = text .. sep .. s, ", "
    return true
  end
  for _, name in ipairs(M.FIRST) do
    if by[name] and put(TI.call_form(name, by[name])) then by[name] = nil end
  end
  for _, c in ipairs(cat) do
    if by[c.name] then
      local own = tools.EFFECTS[c.name] ~= nil
      table.insert(own and rest or added, c.name)
    end
  end
  local left = 0
  for _, name in ipairs(added) do
    if not put(TI.call_form(name, by[name])) and not put(name) then left = left + 1 end
  end
  for _, name in ipairs(rest) do
    if left > 0 or not put(name) then left = left + 1 end
  end
  if left > 0 then text = text .. string.format(more, left) end
  return text
end

local exec = {
  name = "exec",
  direct = true, -- turns the scheduler itself; must not be driven from inside it
  meta = { ["anthropic/alwaysLoad"] = true },
  description = EXEC,
  describe = function()
    local ok, text = pcall(M.exec_description)
    return ok and text or EXEC
  end,
  input_schema = { type = "object", properties = {
    program = { type = "string", description = "Lua source, at most 64 KiB" },
    intent = { type = "string", description = "what this run is for, a few words" },
    goal = { type = "string", description = "the larger goal the task serves (optional)" },
    task_id = { type = "string", description = "group this run with earlier ones (default: a new task)" },
    run_timeout_ms = { type = "integer", description = "wall-clock limit for the run, max 900000 (default 300000)" },
    wait_ms = { type = "integer", description = "how long to hold this reply for the result, max 30000 (default 10000)" },
    page_bytes = { type = "integer", description = "output bytes per page, max 65536 (default 16384)" } },
    required = { "program", "intent" } },
  run = function(a, env)
    if type(a.program) ~= "string" or a.program:match("^%s*$") then
      return fail("validation_error", "exec needs program (Lua source)")
    end
    if #a.program > M.MAX_PROGRAM then
      return fail("validation_error", string.format("program is %d bytes; exec takes at most %d",
        #a.program, M.MAX_PROGRAM))
    end
    if type(a.intent) ~= "string" or a.intent:match("^%s*$") then
      return fail("validation_error", "exec needs intent: what this run is for, in a few words")
    end
    local ctx = env.ctx
    local st = state(ctx)
    local run = start(ctx, st, a)
    local key = request_key(ctx, env.request_id)
    if key then note_request(ctx, st, key, run) end
    -- On serve's loop the run is an actor the loop already turns, and the
    -- reply is held off the loop instead (M.http_hold).
    if not env.inline then pump(st, run, clamp(a.wait_ms, 0, M.MAX_WAIT_MS, M.DEFAULT_WAIT_MS), key) end
    trim(st)
    return answer(view(run, 0, clamp(a.page_bytes, 1, M.MAX_PAGE_BYTES, M.PAGE_BYTES)))
  end,
}

local wait = {
  name = "wait",
  direct = true,
  meta = { ["anthropic/alwaysLoad"] = true },
  description = "Wait for a run started by exec, up to wait_ms, and return its status and a page of "
    .. "output. With cursor (a next_cursor from an earlier reply) return the page from there.",
  input_schema = { type = "object", properties = {
    run_id = { type = "string" },
    cursor = { type = "string", description = "next_cursor from the previous page" },
    wait_ms = { type = "integer", description = "max 30000 (default 10000)" },
    page_bytes = { type = "integer", description = "max 65536 (default 16384)" } },
    required = { "run_id" } },
  run = function(a, env)
    local run, e = get_run(env.ctx, a.run_id)
    if not run then return e end
    local offset, ce = cursor_offset(run, a.cursor)
    if not offset then return ce end
    local st = state(env.ctx)
    if not env.inline then
      pump(st, run, clamp(a.wait_ms, 0, M.MAX_WAIT_MS, M.DEFAULT_WAIT_MS),
        request_key(env.ctx, env.request_id))
    end
    return answer(view(run, offset, clamp(a.page_bytes, 1, M.MAX_PAGE_BYTES, M.PAGE_BYTES)))
  end,
}

local cancel = {
  name = "cancel",
  direct = true,
  description = "Stop a running run. Answers with its final status; a run that already ended is left as it was.",
  input_schema = { type = "object", properties = { run_id = { type = "string" } }, required = { "run_id" } },
  run = function(a, env)
    local run, e = get_run(env.ctx, a.run_id)
    if not run then return e end
    local stopped = stop(run, "cancelled", { kind = "cancelled", status = 499, message = "cancelled by the client" })
    local v = view(run, 0, 0)
    v.output, v.has_more, v.next_cursor, v.offset = nil, nil, nil, nil
    v.error = run.error
    v.cancelled = stopped
    return answer(v)
  end,
}

local end_task = {
  name = "end_task",
  direct = true,
  description = "End a task: stop its running runs and forget all of them. outcome (succeeded, "
    .. "failed, abandoned, or a few words) and feedback (what went well or wrong) are recorded "
    .. "with the task's goal and tool calls.",
  input_schema = { type = "object", properties = {
    task_id = { type = "string" },
    outcome = { type = "string", description = "how the task ended, in a word or a few" },
    feedback = { type = "string", description = "what went well or wrong (optional)" } },
    required = { "task_id" } },
  run = function(a, env)
    if type(a.task_id) ~= "string" or a.task_id == "" then return fail("validation_error", "end_task needs task_id") end
    if a.outcome ~= nil and type(a.outcome) ~= "string" then return fail("validation_error", "outcome is a string") end
    if a.feedback ~= nil and type(a.feedback) ~= "string" then return fail("validation_error", "feedback is a string") end
    local st = state(env.ctx)
    local cancelled, ended, keep = 0, 0, {}
    local statuses = {}
    for _, id in ipairs(st.order) do
      local run = st.runs[id]
      if run and run.task_id == a.task_id then
        local was = run.status
        if stop(run, "cancelled", { kind = "cancelled", status = 499, message = "task ended" }) then
          cancelled = cancelled + 1
        end
        statuses[was] = (statuses[was] or 0) + 1
        st.runs[id] = nil
        ended = ended + 1
      else
        keep[#keep + 1] = id
      end
    end
    if ended == 0 and not st.task_log[a.task_id] then return fail("not_found", "no runs for task " .. a.task_id) end
    st.order = keep
    -- The task's outcome: what the client said, beside what its runs did
    -- (a run still going when the task ended counts as running).
    local task = st.task_log[a.task_id]
    st.task_log[a.task_id] = nil
    local recorded = false
    if task then
      recorded = annotate(task.log_run, {
        outcome = { reported = a.outcome, runs = statuses, cancelled = cancelled },
        feedback = a.feedback })
    end
    return answer({ task_id = a.task_id, runs = ended, cancelled = cancelled,
                    log_run_id = task and task.log_run or nil, recorded = recorded })
  end,
}

-- What a person has to do before the task can go further: the asks its runs
-- have parked in serve's inbox, and the calls that were refused. A gated tool
-- the rules refuse comes back to the program as a permission_error, and is
-- noted here against its run, so a client can show the operator what to allow
-- rather than retrying blind.
local show_required_actions = {
  name = "show_required_actions",
  direct = true,
  description = "List what needs a person before runs can go further: tool calls waiting for an "
    .. "approval, and those the permission rules refused, by run and task, and how to allow them. Pass task_id to narrow.",
  input_schema = { type = "object", properties = {
    task_id = { type = "string", description = "only this task's runs (optional)" } } },
  run = function(a, env)
    if a.task_id ~= nil and type(a.task_id) ~= "string" then
      return fail("validation_error", "task_id is a string")
    end
    local st = state(env.ctx)
    local T = require("tools")
    local actions = {}
    for _, id in ipairs(st.order) do
      local run = st.runs[id]
      if run and (a.task_id == nil or run.task_id == a.task_id) then
        for _, rec in ipairs(run.asks or {}) do
          if rec.decision == nil then
            actions[#actions + 1] = { kind = "approval", run_id = run.id, task_id = run.task_id,
              run_status = run.status, tool = rec.name, message = rec.summary, approval_id = rec.request_id,
              resolve = "a person answers it in the serve's approval inbox (POST /approvals/<approval_id>); "
                .. "then call wait on the run" }
          end
        end
        -- a live run's refusals are in its open report; an ended one kept them
        local refused = run.refused
        if run.report_token and T.program_reports[run.report_token] then
          refused = T.program_reports[run.report_token].refused
        end
        for _, r in ipairs(refused or {}) do
          actions[#actions + 1] = { kind = "permission", run_id = run.id, task_id = run.task_id,
            caller = shown_caller(run), run_status = run.status, tool = r.tool, message = r.message,
            resolve = "allow " .. r.tool .. " for this server (BOGGART_HEADLESS_POLICY, or a perm rule "
              .. "for the tool), then run the program again" }
        end
      end
    end
    return answer({ actions = #actions > 0 and actions or json.array, count = #actions })
  end,
}

M.TOOLS = { exec, wait, cancel, end_task, show_required_actions }

-- notifications/cancelled (BBONE-125). The request it names is an exec (its
-- run is cancelled, whether the reply already went or is still being held)
-- or a wait still in flight (that wait answers now; the run goes on). An id
-- this server never saw is ignored, as the protocol asks, and so is one that
-- two clients are using: `cancel` with the run's own id stops the right one.
function M.cancel_request(ctx, request_id, reason)
  local st = ctx.code
  local key = request_key(ctx, request_id)
  if not st or not key then return false end
  -- only pump reads this, and serve holds a reply off the loop instead: kept
  -- there it would grow by one for every id a client cares to name
  if ctx.transport ~= "http" then st.interrupted[key] = true end
  local ids = st.by_request[key]
  if not ids or #ids ~= 1 or st.held_waits[key] then return false end
  local run = st.runs[ids[1]]
  if not run then return false end
  return stop(run, "cancelled", { kind = "cancelled", status = 499,
    message = "cancelled by the client (notifications/cancelled" .. (type(reason) == "string" and reason ~= ""
      and (": " .. reason:sub(1, 200)) or "") .. ")" })
end

-- For a transport that turns the loop between requests (stdio): reap runs
-- past their deadline, and say how many ms until the next deadline (nil when
-- nothing is running) so the transport can wake for it.
function M.poll(ctx)
  local st = ctx.code
  if not st then return nil end
  reap(st)
  local next_ms
  local t = now_ms()
  for _, id in ipairs(st.order) do
    local run = st.runs[id]
    if run and not terminal(run) then
      local left = math.max(0, run.deadline_ms - t)
      if not next_ms or left < next_ms then next_ms = left end
    end
  end
  return next_ms
end

-- serve's POST /mcp/code: an exec or wait whose run is still going when the
-- inline call answers is held (lua/control.lua "defer") until the run ends or
-- wait_ms passes, then answered with the run as it is then, so a client sees
-- the same wait_ms behaviour over HTTP as over stdio. `msg` is the request,
-- `r` the reply built inline, `send(reply)` delivers the held reply.
-- -> true when held (the caller answers "defer"), false to answer r now.
function M.http_hold(ctx, msg, r, send)
  if type(msg) ~= "table" or msg.method ~= "tools/call" or type(msg.params) ~= "table" then return false end
  local name = msg.params.name
  if name ~= "exec" and name ~= "wait" then return false end
  local sc = type(r) == "table" and type(r.result) == "table" and r.result.structuredContent
  if type(sc) ~= "table" or sc.status ~= "running" or type(sc.run_id) ~= "string" then return false end
  local a = type(msg.params.arguments) == "table" and msg.params.arguments or {}
  local wait_ms = clamp(a.wait_ms, 0, M.MAX_WAIT_MS, M.DEFAULT_WAIT_MS)
  local st = state(ctx)
  local run = st.runs[sc.run_id]
  if wait_ms <= 0 or not run then return false end
  local offset = name == "wait" and (cursor_offset(run, a.cursor) or 0) or 0
  local page = clamp(a.page_bytes, 1, M.MAX_PAGE_BYTES, M.PAGE_BYTES)
  local function refresh()
    reap(st)
    local fresh = answer(view(run, offset, page))
    for k, v in pairs(fresh) do r.result[k] = v end
  end
  if terminal(run) then refresh(); return false end
  local uv = require("uv")
  local sub, parked, timer, sent = nil, nil, nil, false
  local wkey = name == "wait" and request_key(ctx, msg.id) or nil
  if wkey then st.held_waits[wkey] = (st.held_waits[wkey] or 0) + 1 end
  local function finish()
    if sent then return end
    sent = true
    if wkey then
      local left = st.held_waits[wkey] - 1
      st.held_waits[wkey] = left > 0 and left or nil
    end
    if parked then pcall(bog.events.off, parked); parked = nil end
    if sub then pcall(bog.events.off, sub); sub = nil end
    if timer then pcall(uv.timer_stop, timer); pcall(uv.close, timer); timer = nil end
    refresh()
    pcall(send, r)
  end
  sub = bog.events.on("run:end", function(_, d)
    if type(d) == "table" and d.run_id == run.id then finish() end
  end, { desc = "POST /mcp/code holds " .. run.id, source = "mcpcode.lua" })
  -- a call that parks now is news; one already parked was reported, and this
  -- wait holds for its answer
  parked = bog.events.on("mcpcode:run_parked", function(_, d)
    if type(d) == "table" and d.run_id == run.id then finish() end
  end, { desc = "POST /mcp/code holds " .. run.id, source = "mcpcode.lua" })
  timer = uv.new_timer()
  local left = #(run.asks or {}) > 0 and wait_ms
    or math.min(wait_ms, math.max(1, math.ceil(run.deadline_ms - now_ms()) + 1))
  uv.timer_start(timer, math.max(1, left), 0, finish)
  return true
end

-- ---- serve's /runs (BBONE-175) ---------------------------------------------
M.API = "runs/1"
local STATUSES = { running = true, done = true, failed = true, cancelled = true, timeout = true }

-- What there is to show of a run's output: the program's answer once it has
-- one, else what it printed before it was stopped or failed, or so far. The
-- answer went through the credential scanner with the tool call; the rest did
-- not.
local function shown_output(run)
  if run.output ~= "" then return run.output end
  return (require("secretscan").redact(run.live))
end

-- A run as a watcher sees it: no program, no output.
local function row(run)
  local e = run.error
  local T = package.loaded["tools"]
  local rep = run.report_token and T and T.program_reports[run.report_token] or nil
  local refused = rep and rep.refused or run.refused or {}
  local t = now_ms()
  return { run_id = run.id, task_id = head(run.task_id), log_run_id = run.log_run, caller = run.caller.id, caller_token = run.caller.token,
    intent = head(run.intent), goal = head(run.goal), program_head = run.program_head, status = run.status,
    started_at = run.started_at, elapsed_ms = math.floor((run.ended_ms or t) - run.started_ms),
    run_timeout_ms = run.run_ms,
    remaining_ms = not terminal(run) and math.max(0, math.floor(run.deadline_ms - t)) or nil,
    calls = run.calls, refused = #refused,
    output_bytes = #shown_output(run),
    cancelled_by = run.cancelled_by, error = e and { kind = e.kind, message = head(tostring(e.message)) } or nil }
end

-- install(C, contexts): contexts() -> the code-mode contexts this serve has.
function M.install(C, contexts)
  local JSON = { content_type = "application/json" }
  local function answer_json(status, v) v.api = M.API; return status, json.encode(v), JSON end
  local function find(id)
    for _, ctx in ipairs(contexts()) do
      local st = ctx.code
      if st then reap(st) end
      if st and st.runs[id] then return st.runs[id] end
    end
  end

  -- The serve is ending (lua/serveloop.lua). A run is an actor of its own: one
  -- left going would keep the process up until its deadline.
  function C.stop_runs()
    for _, ctx in ipairs(contexts()) do M.shutdown(ctx) end
  end
  -- A client's token has ended (its pane closed): nobody is left to read what
  -- its runs answer, or to go on from an ask one waits on.
  function C.stop_caller_runs(token)
    for _, ctx in ipairs(contexts()) do
      for _, run in pairs(ctx.code and ctx.code.runs or {}) do
        if run.caller.token == token then
          stop(run, "cancelled", { kind = "cancelled", status = 499, message = "the client's pane closed" })
        end
      end
    end
  end

  C.route("GET", "/runs", function(req)
    local q = C.parse_query(req.query) or {}
    if q.status ~= nil and not STATUSES[q.status] then
      return answer_json(400, { error = "status is running, done, failed, cancelled or timeout" })
    end
    local out, live = {}, 0
    for _, ctx in ipairs(contexts()) do
      local st = ctx.code
      if st then
        reap(st)
        for i = #st.order, 1, -1 do
          local run = st.runs[st.order[i]]
          if run then
            if not terminal(run) then live = live + 1 end
            if (q.status == nil or run.status == q.status) and (q.task_id == nil or run.task_id == q.task_id) then
              out[#out + 1] = row(run)
            end
          end
        end
      end
    end
    return answer_json(200, { runs = #out > 0 and out or json.array, running = live })
  end, "code-mode runs, newest first: ?status=running|done|failed|cancelled|timeout&task_id=")

  C.route("GET", "/runs/([^/]+)", function(req, id)
    local run = find(id)
    if not run then return answer_json(404, { error = "no such run" }) end
    local q = C.parse_query(req.query) or {}
    local shown = setmetatable({ output = shown_output(run) }, { __index = run })
    local offset, page = 0, clamp(q.page_bytes, 1, M.MAX_PAGE_BYTES, M.PAGE_BYTES)
    local reader = req.scope == "read"
    if reader then page = math.min(page, M.PREVIEW_BYTES)
    else
      local bad
      offset, bad = cursor_offset(shown, q.cursor)
      if not offset then return answer_json(400, { error = bad.structuredContent.message }) end
    end
    local v, r = view(shown, offset, page), row(run)
    r.output, r.offset, r.total_bytes, r.has_more = v.output, v.offset, v.total_bytes, v.has_more
    if reader then r.preview = true else r.next_cursor = v.next_cursor end
    return answer_json(200, { run = r })
  end, "one code-mode run with a page of its output (what it has printed, until it answers): ?cursor=&page_bytes=; "
    .. "a read-scoped token gets the first 2 KB")

  C.route("POST", "/runs/([^/]+)/cancel", function(req, id)
    local run = find(id)
    if not run then return answer_json(404, { error = "no such run" }) end
    local by = require("approvals").decider(req)
    if not terminal(run) then run.cancelled_by = by end
    local stopped = stop(run, "cancelled", { kind = "cancelled", status = 499,
      message = "cancelled by " .. tostring(by.principal or ("token:" .. tostring(by.token))) })
    return answer_json(200, { cancelled = stopped, run = row(run) })
  end, "stop a running code-mode run; one that had ended is left as it was (cancelled: false)")
end

-- Stop every running run (the server is going away). The pool goes too, also
-- when no program was ever run: prewarm() started a worker for the first one.
function M.shutdown(ctx)
  local st = ctx.code
  for _, id in ipairs(st and st.order or {}) do
    local run = st.runs[id]
    if run then stop(run, "cancelled", { kind = "cancelled", status = 499, message = "server shut down" }) end
  end
  if package.loaded["execpool"] then require("execpool").shutdown() end
end

return M
