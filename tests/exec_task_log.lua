-- exec_task_log.lua -- code-mode tasks in the invocation log (BBONE-156).
--
--   goal      the first exec of a task records its goal (else its intent)
--   runs      every run of a task logs its invocations under one run id
--   end_task  records the client's outcome and feedback beside what the runs
--             did, and says where the record is
--   export    the task exports as one training line: goal, invocations,
--             outcome, feedback
--   caller    who asked is on the run, its log rows and its refusals; one
--             caller's notifications/cancelled does not reach another's run
--   deadline  over HTTP a run ends at its deadline with nobody asking
--   no db     with no evidence database the runs still work
-- Run: boggart --eval tests/exec_task_log.lua
local json = require("json")
local S = require("mcpserve")
local log = require("invocation_log")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name) ok(a == b, name .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

bog.tools.register("_task_echo", { description = "echo", effect = "pure",
  input_schema = { type = "object", properties = { text = { type = "string" } } },
  run = function(a) return "echo:" .. tostring(a.text) end })

local seq = 0
local function call(ctx, name, args)
  seq = seq + 1
  local r = json.decode(json.encode(S.dispatch({ jsonrpc = "2.0", id = seq, method = "tools/call",
    params = { name = name, arguments = args } }, ctx)))
  return (r.result or {}).structuredContent or {}
end

-- no db first: the record is an observation, so a log that cannot be
-- written never fails the run
do
  log.configure{ db = { exec = function() return nil, "no database" end } }
  local ctx = S.context({ code_mode = true, config_allow = false })
  local v = call(ctx, "exec", { program = "return tools.call('_task_echo', { text = 'a' })",
                                intent = "echo", task_id = "nodb" })
  eq(v.status, "done", "no db: the run still works")
  eq(v.output, "echo:a", "no db: its output")
  local e = call(ctx, "end_task", { task_id = "nodb", outcome = "succeeded" })
  eq(e.runs, 1, "no db: end_task ends the run")
  eq(e.recorded, false, "no db: and says nothing was recorded")
end

local db = assert(require("db").open(os.tmpname()))
assert(require("evidence").configure{ db = db })
assert(require("evidence_retention").configure{ db = db })
assert(log.configure{ db = db })

local ctx = S.context({ code_mode = true, config_allow = false })
local v1 = call(ctx, "exec", { program = "return tools.call('_task_echo', { text = 'one' })",
                               intent = "first echo", goal = "echo two words", task_id = "t1" })
eq(v1.status, "done", "runs: first run done")
local v2 = call(ctx, "exec", { program = "return tools.call('_task_echo', { text = 'two' })",
                               intent = "second echo", goal = "a later goal", task_id = "t1" })
eq(v2.status, "done", "runs: second run done")
local other = call(ctx, "exec", { program = "return 1", intent = "unrelated work" })
ok(other.task_id ~= "t1", "runs: another task")

local e = call(ctx, "end_task", { task_id = "t1", outcome = "succeeded", feedback = "both words echoed" })
eq(e.runs, 2, "end_task: both runs ended")
eq(e.recorded, true, "end_task: recorded")
ok(type(e.log_run_id) == "string", "end_task: names the log run")

local rows = log.query{ run_id = e.log_run_id }
local echoes, paths = 0, {}
for _, r in ipairs(rows) do
  paths[r.call_path] = true
  if r.name == "_task_echo" then echoes = echoes + 1 end
end
eq(echoes, 2, "runs: both runs' tool calls under the task's run id")
ok(paths["lua/_task_echo"], "runs: call path through the program")

local text, n = log.export_training{ run_id = e.log_run_id }
eq(n, 1, "export: one line for the task")
local rec = json.decode((text:gsub("\n$", "")))
eq(rec.goal, "echo two words", "export: the first goal")
eq(rec.outcome and rec.outcome.reported, "succeeded", "export: the reported outcome")
eq(rec.outcome and rec.outcome.runs and rec.outcome.runs.done, 2, "export: what the runs did")
eq(rec.feedback, "both words echoed", "export: the feedback")
eq(#(rec.invocations or {}), #rows, "export: the invocations")

-- a task with no goal takes its intent; ended while running counts as running
do
  local v = call(ctx, "exec", { program = "return tools.call('_task_echo', { text = 'x' })",
                                intent = "intent as goal", task_id = "t2" })
  eq(v.status, "done", "intent: run done")
  local r = call(ctx, "end_task", { task_id = "t2" })
  local out = log.export_training{ run_id = r.log_run_id }
  local t2 = json.decode((out:gsub("\n$", "")))
  eq(t2.goal, "intent as goal", "intent: becomes the goal")
  eq(t2.feedback, nil, "intent: no feedback given, none recorded")
  local bad = call(ctx, "end_task", { task_id = "t2" })
  eq(bad.kind, "not_found", "an ended task cannot be ended again")
  local typed = call(ctx, "end_task", { task_id = other.task_id, outcome = 5 })
  eq(typed.kind, "validation_error", "outcome must be a string")
end

-- over HTTP a run ends at its deadline with nobody asking, also when the loop
-- had not turned for a while before the request: a timer counts from that turn
do
  local http, uv = S.context({ code_mode = true, config_allow = false, transport = "http" }), require("uv")
  http.caller = { token = "tok_late" }
  bog.tools.register("_stuck", { description = "never answers", effect = "pure",
    input_schema = { type = "object", properties = {} },
    run = function() while true do coroutine.yield("io") end end })
  local ended = {}
  local h = bog.events.on("run:end", function(_, e) ended[e.run_id] = e.status end)
  uv.run("nowait")
  local t0 = uv.hrtime()
  while uv.hrtime() - t0 < 80e6 do end
  local v = call(http, "exec", { program = "tools.call('_stuck', {})", intent = "a tool that never answers",
                                 run_timeout_ms = 300, wait_ms = 0 })
  local until_ = os.time() + 20
  while not ended[v.run_id] and os.time() < until_ do bog.sched.step(false) end
  eq(ended[v.run_id], "timeout", "deadline: a run nobody asks about is stopped at it")
  if not ended[v.run_id] then call(http, "wait", { run_id = v.run_id, wait_ms = 0 }) end
  bog.events.off(h)
end

-- the caller (BBONE-182): over HTTP the host says who sent each request
do
  local P = require("principals")
  local http = S.context({ code_mode = true, config_allow = false, transport = "http" })
  local me = P.local_id()
  local function wait(id)
    local sched, deadline = bog.sched, os.time() + 60
    local v
    repeat
      sched.step(false)
      v = call(http, "wait", { run_id = id, wait_ms = 0 })
    until v.status ~= "running" or os.time() > deadline
    return v
  end
  http.caller = { token = "tok_a1" }
  local prog = "return tools.call('_task_echo', { text = 'who' })"
  local a = call(http, "exec", { program = prog, intent = "who am i", task_id = "ca" })
  eq(a.caller, "token:tok_a1", "caller: a token with no principal is its own")
  eq(a.caller_token, "tok_a1", "caller: and names the token")
  http.caller = { principal = "human:ana", token = "tok_b2" }
  local b = call(http, "exec", { program = prog, intent = "who am i", task_id = "cb" })
  eq(b.caller, "human:ana", "caller: a token bound to a principal is that principal")
  local seen = wait(a.run_id)
  eq(seen.status, "done", "caller: the run finished")
  eq(seen.caller, "token:tok_a1", "caller: a wait by someone else does not change it")
  wait(b.run_id)
  for id, want in pairs({ ca = "token:tok_a1", cb = "human:ana" }) do
    local n, bad = 0, 0
    for _, r in ipairs(log.query{ run_id = call(http, "end_task", { task_id = id }).log_run_id }) do
      n = n + 1
      if r.account ~= want then bad = bad + 1; io.write("  ", r.call_path, " account ", tostring(r.account), "\n") end
    end
    ok(n >= 2, "caller: the program and its tool call are logged")
    eq(bad, 0, "caller: every row of the run is charged to " .. want)
  end
  local mine = call(ctx, "exec", { program = "return 1", intent = "stdio", task_id = "cm" })
  eq(mine.caller, nil, "caller: over stdio a reply does not tell the model the account's name")
  local rows = log.query{ run_id = call(ctx, "end_task", { task_id = "cm" }).log_run_id }
  eq(rows[1] and rows[1].account, me, "caller: the log charges it to the person this process runs for")
  eq(mine.caller_token, nil, "caller: with no token")

  -- a refusal says whose run needs the approval
  http.caller = { principal = "human:ana", token = "tok_b2" }
  local g = call(http, "exec", { program = "return tools.call('bash', { command = 'true' })", intent = "gated", task_id = "cg" })
  wait(g.run_id)
  local act = (call(http, "show_required_actions", { task_id = "cg" }).actions or {})[1] or {}
  eq(act.tool, "bash", "caller: the refusal is listed")
  eq(act.caller, "human:ana", "caller: with whose run it was")

  -- JSON-RPC ids are each client's own: 7 from one is not 7 from another
  bog.tools.register("_park", { description = "waits", effect = "pure",
    input_schema = { type = "object", properties = {} }, run = function()
      local uv = require("uv"); local t = uv.new_timer(); local done = false
      t:start(60000, 0, function() done = true end)
      while not done do coroutine.yield("io", t) end
    end })
  local function send(who, msg)
    http.caller = who
    local r = S.dispatch(msg, http)
    return r and r.result and r.result.structuredContent or {}
  end
  local ana, bob = { principal = "human:ana" }, { principal = "human:bob" }
  local function exec7(who) return send(who, { jsonrpc = "2.0", id = 7, method = "tools/call",
    params = { name = "exec", arguments = { program = "tools.call('_park', {})", intent = "park" } } }).run_id end
  local ra = exec7(ana)
  local rb = exec7(bob)
  send(ana, { jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = 7 } })
  eq(call(http, "wait", { run_id = ra, wait_ms = 0 }).status, "cancelled", "caller: a cancelled request ends its sender's run")
  for i = 1, 5 do send(bob, { jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = "never-" .. i } }) end
  ok(next(http.code.interrupted) == nil, "caller: cancelling requests that never were leaves nothing behind on serve")
  eq(call(http, "wait", { run_id = rb, wait_ms = 0 }).status, "running", "caller: and not another caller's with the same id")
  call(http, "cancel", { run_id = rb })
  -- a serve's run ids are not used again by the next serve
  local again = S.context({ code_mode = true, config_allow = false, transport = "http" })
  local r1 = call(again, "exec", { program = "return 1", intent = "x" })
  ok(r1.run_id ~= a.run_id and call(again, "wait", { run_id = a.run_id }).kind == "not_found",
    "caller: an earlier serve's run id names nothing here")
  call(again, "cancel", { run_id = r1.run_id })

  -- a run nobody asks about ends at its deadline, also when the loop's clock
  -- was behind when the run began, so that its timer fires early
  local uv = require("uv")
  local late = call(again, "exec", { program = "while true do tools.search('x') end", intent = "warm", wait_ms = 0 })
  call(again, "cancel", { run_id = late.run_id })
  uv.update_time()
  local t0 = uv.hrtime()
  while uv.hrtime() - t0 < 300e6 do end -- 300 ms in which the loop did not turn
  late = call(again, "exec", { program = "while true do tools.search('x') end", intent = "late", run_timeout_ms = 200, wait_ms = 0 })
  local ended
  bog.events.on("run:end", function(_, d) if d.run_id == late.run_id then ended = d.status end end, { source = "exec_task_log" })
  t0 = uv.hrtime()
  while not ended and uv.hrtime() - t0 < 5e9 do uv.run("nowait"); uv.sleep(5) end
  eq(ended, "timeout", "deadline: the run ended with nobody asking")
end

if failed == 0 then
  io.write(string.format("ok  exec_task_log: %d checks\n", passed))
else
  io.write(string.format("FAIL exec_task_log: %d of %d checks failed\n", failed, passed + failed))
  os.exit(1)
end
