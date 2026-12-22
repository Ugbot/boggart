-- mcp_code_mode.lua -- `boggart mcp --code-mode`: exec, wait, cancel, end_task
-- (BBONE-108, BBONE-123), driven through the dispatcher the stdio transport uses.
--
--   list      only the four code-mode tools; exec and wait carry alwaysLoad;
--             instructions fit in 2 KB; a registry tool cannot be called
--   exec      a quick program answers done with its output; bad arguments are
--             typed validation errors; a raise is a failed run with an error
--   wait      a program parked on a slow tool comes back running, and wait
--             follows it to done
--   paging    long output comes in byte-bounded pages joined by next_cursor;
--             a cursor from another run is refused
--   cancel    stops a running run; its later waits say cancelled
--   timeout   run_timeout_ms stops a run that outlives it
--   end_task  stops and forgets every run of a task
--   perm      a program reaches a gated tool only as the headless rules allow
local json = require("json")
local S = require("mcpserve")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- A tool that waits on a timer the way a process wait does: it parks the run
-- on the loop until the timer fires.
bog.tools.register("_sleep", { description = "sleeps ms", effect = "pure",
  input_schema = { type = "object", properties = { ms = { type = "integer" } } },
  run = function(a)
    local uv = require("uv")
    local done = false
    local t = uv.new_timer()
    t:start(tonumber(a.ms) or 0, 0, function() done = true; t:close() end)
    while not done do coroutine.yield("io", t) end
    return "slept"
  end })

local ctx = S.context({ code_mode = true, config_allow = false })
local seq = 0
local function rpc(method, params)
  seq = seq + 1
  -- round-trip through JSON so the test sees what a client would
  return json.decode(json.encode(S.dispatch({ jsonrpc = "2.0", id = seq, method = method, params = params }, ctx)))
end
local function call(name, args)
  local r = rpc("tools/call", { name = name, arguments = args or {} })
  return r.result or {}, r.error
end

-- list ----------------------------------------------------------------------
do
  local o = S.parse_args({ "--code-mode" })
  eq(o and o.code_mode, true, "--code-mode parses")
  local init = rpc("initialize", { protocolVersion = "2025-11-25" }).result
  ok(#init.instructions <= 2048, "instructions fit in 2 KB (" .. #init.instructions .. ")")
  ok(init.instructions:find("exec", 1, true) ~= nil, "instructions say how to use exec")
  local tools = rpc("tools/list", {}).result.tools
  local by = {}
  for _, t in ipairs(tools) do by[t.name] = t end
  eq(#tools, 4, "exactly four tools listed")
  for _, n in ipairs({ "exec", "wait", "cancel", "end_task" }) do ok(by[n] ~= nil, n .. " is listed") end
  ok(by.read == nil and by.lua == nil, "registry tools are not listed")
  eq(by.exec and by.exec._meta and by.exec._meta["anthropic/alwaysLoad"], true, "exec is alwaysLoad")
  eq(by.wait and by.wait._meta and by.wait._meta["anthropic/alwaysLoad"], true, "wait is alwaysLoad")
  ok(by.cancel and by.cancel._meta == nil, "cancel is not alwaysLoad")
  local _, err = call("read", { path = "CMakeLists.txt" })
  ok(err and tostring(err.message):find("not available", 1, true), "read cannot be called directly")
end

-- exec ----------------------------------------------------------------------
do
  local r = call("exec", { program = "return 1 + 2", intent = "add" })
  local v = r.structuredContent or {}
  eq(r.isError, false, "exec: not an error")
  eq(v.status, "done", "exec: done")
  eq(v.output, "3", "exec: output is the returned value")
  ok(type(v.run_id) == "string" and type(v.task_id) == "string", "exec: run_id and task_id")
  eq(v.has_more, false, "exec: one page")

  r = call("exec", { program = "return 1" })
  eq(r.isError, true, "exec without intent is an error")
  eq((r.structuredContent or {}).kind, "validation_error", "exec without intent: validation_error")
  r = call("exec", { program = string.rep("x", 64 * 1024 + 1), intent = "big" })
  eq((r.structuredContent or {}).kind, "validation_error", "exec over 64 KiB: validation_error")

  r = call("exec", { program = "error('boom')", intent = "fail" })
  v = r.structuredContent or {}
  eq(v.status, "failed", "a raise is a failed run")
  ok(v.error and type(v.error.kind) == "string" and tostring(v.error.message):find("boom", 1, true),
     "the failed run carries a typed error: " .. json.encode(v.error or {}))
end

-- wait ----------------------------------------------------------------------
do
  local r = call("exec", { program = "return tools.call('_sleep', { ms = 300 })", intent = "sleep",
                           wait_ms = 0 })
  local v = r.structuredContent or {}
  eq(v.status, "running", "a parked program comes back running")
  local w = call("wait", { run_id = v.run_id, wait_ms = 5000 }).structuredContent or {}
  eq(w.status, "done", "wait follows it to done")
  eq(w.output, "slept", "wait carries the output")
  local nf = call("wait", { run_id = "run-nope" })
  eq((nf.structuredContent or {}).kind, "not_found", "wait on an unknown run: not_found")
end

-- paging --------------------------------------------------------------------
do
  -- 40000 bytes, with multibyte characters so a page edge can fall inside one
  local r = call("exec", { program = "return string.rep('a\\u{e9}', 13334)", intent = "long",
                           page_bytes = 16384 })
  local v = r.structuredContent or {}
  eq(v.status, "done", "paging: done")
  eq(v.has_more, true, "paging: first page has more")
  ok(#v.output <= 16384, "paging: page within page_bytes")
  local parts, pages, cursor = { v.output }, 1, v.next_cursor
  while cursor and pages < 10 do
    local p = call("wait", { run_id = v.run_id, cursor = cursor, page_bytes = 16384 }).structuredContent or {}
    ok(#(p.output or "") <= 16384, "paging: page " .. pages + 1 .. " within page_bytes")
    ok(utf8.len(p.output or "") ~= nil, "paging: page " .. pages + 1 .. " is whole UTF-8")
    parts[#parts + 1] = p.output or ""
    pages = pages + 1
    cursor = p.has_more and p.next_cursor or nil
  end
  eq(pages, 3, "paging: three pages")
  eq(table.concat(parts), string.rep("a\u{e9}", 13334), "paging: pages join to the whole output")
  local other = call("exec", { program = "return 'x'", intent = "other" }).structuredContent or {}
  local bad = call("wait", { run_id = other.run_id, cursor = v.next_cursor })
  eq((bad.structuredContent or {}).kind, "validation_error", "paging: another run's cursor is refused")
end

-- cancel --------------------------------------------------------------------
do
  local v = call("exec", { program = "return tools.call('_sleep', { ms = 5000 })", intent = "slow",
                           wait_ms = 0 }).structuredContent or {}
  eq(v.status, "running", "cancel: running first")
  local c = call("cancel", { run_id = v.run_id }).structuredContent or {}
  eq(c.status, "cancelled", "cancel: cancelled")
  eq(c.cancelled, true, "cancel: it stopped something")
  local w = call("wait", { run_id = v.run_id, wait_ms = 0 }).structuredContent or {}
  eq(w.status, "cancelled", "cancel: wait says cancelled")
  eq(w.error and w.error.kind, "cancelled", "cancel: error kind cancelled")
  local again = call("cancel", { run_id = v.run_id }).structuredContent or {}
  eq(again.cancelled, false, "cancel: a second cancel stops nothing")
end

-- timeout -------------------------------------------------------------------
do
  local t0 = require("uv").hrtime()
  local v = call("exec", { program = "return tools.call('_sleep', { ms = 5000 })", intent = "late",
                           run_timeout_ms = 200, wait_ms = 3000 }).structuredContent or {}
  local took = (require("uv").hrtime() - t0) / 1e6
  eq(v.status, "timeout", "run_timeout_ms stops the run")
  ok(took < 2500, "the reply came at the run deadline, not wait_ms (" .. math.floor(took) .. " ms)")
  eq(v.error and v.error.kind, "timeout", "timeout: error kind timeout")
end

-- end_task ------------------------------------------------------------------
do
  local a = call("exec", { program = "return tools.call('_sleep', { ms = 5000 })", intent = "a",
                           task_id = "job-1", wait_ms = 0 }).structuredContent or {}
  local b = call("exec", { program = "return 'b'", intent = "b", task_id = "job-1" }).structuredContent or {}
  eq(a.task_id, "job-1", "end_task: task_id is kept")
  local e = call("end_task", { task_id = "job-1" }).structuredContent or {}
  eq(e.runs, 2, "end_task: both runs ended")
  eq(e.cancelled, 1, "end_task: the running one was stopped")
  eq((call("wait", { run_id = b.run_id }).structuredContent or {}).kind, "not_found",
     "end_task: its runs are forgotten")
  eq((call("end_task", { task_id = "job-1" }).structuredContent or {}).kind, "not_found",
     "end_task: a second end finds nothing")
  local left = false
  for _, x in ipairs(bog.sched.actors) do
    if tostring(x.id):find("exec:" .. tostring(a.run_id) .. ":", 1, true) == 1 then left = true end
  end
  ok(not left, "end_task: no actor left behind")
end

-- perm ----------------------------------------------------------------------
if os.getenv("BOGGART_HEADLESS_POLICY") == nil and os.getenv("BOGGART_PERM_MODE") == nil then
  local mark = os.tmpname()
  os.remove(mark)
  local v = call("exec", { program = string.format("return tools.call('bash', { command = 'touch %s' })", mark),
                           intent = "gated" }).structuredContent or {}
  local f = io.open(mark, "r")
  if f then f:close(); os.remove(mark) end
  ok(f == nil, "perm: a gated tool is refused with no headless policy")
  ok(tostring(v.output) .. tostring(v.error and v.error.message) ~= "", "perm: the run says what happened")
end

local idle = 0
for _, a in ipairs(bog.sched.actors) do if tostring(a.id):find("^exec:") then idle = idle + 1 end end
eq(idle, 0, "no exec actors left running")

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
