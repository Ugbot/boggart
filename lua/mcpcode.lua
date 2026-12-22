-- mcpcode.lua -- the code-mode MCP surface: exec, wait, cancel, end_task
-- (BBONE-108, BBONE-123).
--
-- `boggart mcp --code-mode` lists these four tools and nothing else. A client
-- does not pick tools one call at a time; it sends a program (Lua, run in the
-- same sandbox as the `lua` tool, with tools.call/search/describe in scope)
-- and gets back a run. A run that finishes inside wait_ms answers in the exec
-- reply; a longer one keeps its run_id and the client follows it with wait,
-- stops it with cancel, and drops a whole task's runs with end_task.
--
-- Why a run is a scheduler actor and not a plain call: a program whose
-- tools.call waits on a process yields, and the wait has to be bounded by the
-- caller's wait_ms without abandoning the run. The actor parks between calls
-- and resumes on the next exec or wait; while the server sits reading stdin
-- nothing runs, so run_timeout_ms is wall-clock and counts that idle time too.
--
-- Output is paged by bytes: each reply carries at most page_bytes of the
-- run's output from its cursor, with has_more and next_cursor; the run's
-- error (when it failed) rides on the last page only, so a client reading
-- pages in order sees it once, after everything the program printed.
--
-- A program reaches nothing the headless permission rules refuse: the run
-- goes through perm like any other tools/call, and every tools.call inside it
-- is admitted one by one (lua/invoke.lua), under the run budgets of BBONE-121.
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
M.KEEP_DONE = 64                 -- finished runs kept for wait before the oldest go

M.NAMES = { "exec", "wait", "cancel", "end_task" }

-- Kept under 2 KB: clients truncate or drop longer server instructions.
M.INSTRUCTIONS = table.concat({
  "boggart code mode. Do work by sending a Lua program to exec, not by calling tools one at a time.",
  "In the program: tools.call(name, args) runs a boggart tool and returns its text;",
  "tools.search(query) and tools.describe(name) find tools and their schemas;",
  "tools.save{name=, fn=<the function>, description=, input_schema=} keeps a function as a tool;",
  "json.encode/decode; print() and the returned value become the run's output.",
  "exec answers with a run: status running|done|failed|cancelled|timeout, run_id, task_id, and a page",
  "of output (has_more, next_cursor). While status is running, call wait(run_id) until it is not.",
  "Page through long output with wait(run_id, cursor=next_cursor).",
  "cancel(run_id) stops one run; end_task(task_id) stops and forgets every run of a task.",
  "Gated tools (write, edit, bash, ...) follow the server's headless permission rules;",
  "a refusal comes back as a typed error inside the program's output.",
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
  ctx.code = ctx.code or { runs = {}, order = {}, seq = 0, tasks = 0, task_log = {} }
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

-- Close a run's OTLP span (lua/otlp.lua) once, with its final status.
local function finish_span(run)
  if not run.span then return end
  local span = run.span
  run.span = nil
  require("otlp").finish(span, { ["boggart.exec.status"] = run.status },
    run.status ~= "done" and (run.error and run.error.kind and tostring(run.error.kind) or run.status) or nil)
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
  finish_span(run)
  return true
end

-- Any running run past its wall-clock deadline is stopped as a timeout.
local function reap(st)
  local t = now_ms()
  for _, id in ipairs(st.order) do
    local run = st.runs[id]
    if run and not terminal(run) and t >= run.deadline_ms then
      stop(run, "timeout", { kind = "timeout", status = TR.STATUS.timeout,
        message = string.format("run passed its %d ms run_timeout_ms and was stopped", run.run_ms) })
    end
  end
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
end

-- Turn the scheduler until `run` ends, wait_ms passes or its deadline does.
-- Other runs' actors progress too: they share the loop.
local function pump(st, run, wait_ms)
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
    end })
  end
  pcall(function() timer:stop(); timer:close() end)
  reap(st)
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

local function cursor_of(run, offset) return run.id .. "@" .. tostring(offset) end

-- The reply for a run: its state and one page of its output from `offset`.
local function view(run, offset, page_bytes)
  local out = run.output or ""
  local text, last = slice(out, offset + 1, page_bytes)
  local has_more = last < #out
  local v = {
    run_id = run.id, task_id = run.task_id, intent = run.intent, goal = run.goal,
    status = run.status,
    elapsed_ms = math.floor((run.ended_ms or now_ms()) - run.started_ms),
    output = text, offset = offset, total_bytes = #out, has_more = has_more,
  }
  if has_more then v.next_cursor = cursor_of(run, last) end
  -- The terminal data rides on the last page only.
  if terminal(run) and not has_more and run.error then v.error = run.error end
  return v
end

local function answer(v)
  local r = TR.mcp(json.encode(v))
  r.structuredContent = v
  return r
end

local function start(ctx, st, a)
  local perm = require("perm")
  st.seq = st.seq + 1
  local id = "run-" .. st.seq
  local task_id = a.task_id
  if type(task_id) ~= "string" or task_id == "" then
    st.tasks = st.tasks + 1
    task_id = "task-" .. st.tasks
  end
  local run_ms = clamp(a.run_timeout_ms, 1, M.MAX_RUN_MS, M.DEFAULT_RUN_MS)
  local t0 = now_ms()
  local task = task_of(st, task_id, a)
  local run = { id = id, task_id = task_id, intent = a.intent,
                goal = type(a.goal) == "string" and a.goal or nil,
                status = "running", started_ms = t0, run_ms = run_ms, deadline_ms = t0 + run_ms,
                actor = "exec:" .. id .. ":" .. tostring({}), output = "" }
  st.runs[id] = run
  st.order[#st.order + 1] = id
  -- The run as an OTLP span in its task's trace; the program's tool calls
  -- nest under it. The intent is client text, so it passes the credential
  -- scanner before it leaves.
  local otlp = require("otlp")
  run.span = otlp.start{ name = "exec", trace_key = task.log_run, attrs = {
    ["gen_ai.operation.name"] = "invoke_agent", ["boggart.exec.run_id"] = id,
    ["boggart.exec.task_id"] = task_id, ["boggart.run_id"] = task.log_run,
    ["boggart.exec.intent"] = require("secretscan").redact(tostring(a.intent)):sub(1, 200) } }
  local runner = perm.wrap_run(bog.tools.run, perm.state())
  local co = coroutine.create(function()
    if run.span then otlp.push(run.span) end
    -- The lua tool's own running-time deadline is the shorter of its host cap
    -- and run_timeout_ms; the wall-clock one is reap's.
    local okc, res = pcall(require("invoke").with_correlation, { run_id = task.log_run },
      runner, "lua", { code = a.program, timeout_ms = run_ms })
    if terminal(run) then return end -- cancelled while parked
    run.ended_ms = now_ms()
    if not okc then
      run.status = "failed"
      run.error = { kind = TR.UNTAGGED, status = TR.STATUS[TR.UNTAGGED], message = tostring(res) }
      finish_span(run)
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
    finish_span(run)
  end)
  bog.sched = bog.sched or require("sched")
  bog.sched.add(run.actor, co)
  return run
end

local function get_run(ctx, id)
  if type(id) ~= "string" or id == "" then return nil, fail("validation_error", "needs run_id") end
  local run = state(ctx).runs[id]
  if not run then return nil, fail("not_found", "no run " .. id .. " (finished runs are kept for a while, then dropped)") end
  return run
end

-- --------------------------------------------------------------------------
local exec = {
  name = "exec",
  direct = true, -- turns the scheduler itself; must not be driven from inside it
  meta = { ["anthropic/alwaysLoad"] = true },
  description = "Run a Lua program against boggart's tools and return its run. The program calls "
    .. "tools.call(name, args) (text back), tools.search(query), tools.describe(name), json.*; "
    .. "print() and the returned value are its output. intent says in a few words what it is for. "
    .. "Answers within wait_ms with status done|failed|timeout and the first page of output, "
    .. "or status running and a run_id to follow with wait. Pass task_id to group runs.",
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
    pump(st, run, clamp(a.wait_ms, 0, M.MAX_WAIT_MS, M.DEFAULT_WAIT_MS))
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
    local offset = 0
    if a.cursor ~= nil then
      local rid, off = tostring(a.cursor):match("^(.-)@(%d+)$")
      off = tonumber(off)
      if rid ~= run.id or not off or off > #(run.output or "") then
        return fail("validation_error", "cursor " .. tostring(a.cursor) .. " is not a cursor of " .. run.id)
      end
      offset = off
    end
    local st = state(env.ctx)
    pump(st, run, clamp(a.wait_ms, 0, M.MAX_WAIT_MS, M.DEFAULT_WAIT_MS))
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

M.TOOLS = { exec, wait, cancel, end_task }

-- Stop every running run (the server is going away).
function M.shutdown(ctx)
  local st = ctx.code
  if not st then return end
  for _, id in ipairs(st.order) do
    local run = st.runs[id]
    if run then stop(run, "cancelled", { kind = "cancelled", status = 499, message = "server shut down" }) end
  end
end

return M
