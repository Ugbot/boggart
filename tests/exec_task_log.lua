-- exec_task_log.lua -- code-mode tasks in the invocation log (BBONE-156).
--
--   goal      the first exec of a task records its goal (else its intent)
--   runs      every run of a task logs its invocations under one run id
--   end_task  records the client's outcome and feedback beside what the runs
--             did, and says where the record is
--   export    the task exports as one training line: goal, invocations,
--             outcome, feedback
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

if failed == 0 then
  io.write(string.format("ok  exec_task_log: %d checks\n", passed))
else
  io.write(string.format("FAIL exec_task_log: %d of %d checks failed\n", failed, passed + failed))
  os.exit(1)
end
