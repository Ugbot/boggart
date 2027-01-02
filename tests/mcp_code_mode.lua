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
--   perm      a program reaches a gated tool only as the headless rules allow,
--             and show_required_actions names the refusal
--   declared  a tool failure raises in the program: uncaught it fails the run
--             with the tool's kind, caught (pcall) the run goes on (BBONE-108)
--   shapes    a failed run's error.data.result_shapes has the keys and types
--             of what its tool calls returned, never the values (BBONE-128)
--   cancelled notifications/cancelled on an exec request cancels its run (BBONE-125)
--   shared    over HTTP, a cancel from one of two clients that share a token
--             never stops the other's run
--   profile   --profile code is the code-mode surface; an unknown one is refused
--   stdio     over a pipe, a run goes on between calls (BBONE-124), and a
--             notifications/cancelled reaches an exec while it holds its reply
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

-- A tool that answers JSON with values a reply must never carry.
bog.tools.register("_json", { description = "json", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function()
    return json.encode({ id = 7, items = { { name = "SECRET-A" }, { name = "SECRET-B", extra = true } } })
  end })
bog.tools.register("_fails", { description = "always fails", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function() return "Tool error: [not_found] no such record" end })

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
  eq(#tools, 5, "exactly five tools listed")
  for _, n in ipairs({ "exec", "wait", "cancel", "end_task", "show_required_actions" }) do
    ok(by[n] ~= nil, n .. " is listed")
  end
  ok(by.read == nil and by.lua == nil, "registry tools are not listed")
  eq(by.exec and by.exec._meta and by.exec._meta["anthropic/alwaysLoad"], true, "exec is alwaysLoad")
  eq(by.wait and by.wait._meta and by.wait._meta["anthropic/alwaysLoad"], true, "wait is alwaysLoad")
  ok(by.cancel and by.cancel._meta == nil, "cancel is not alwaysLoad")
  -- exec says what there is to call, in the 2 KB a client reads
  local function described()
    for _, t in ipairs(rpc("tools/list", {}).result.tools) do if t.name == "exec" then return t.description end end
  end
  local d = described()
  ok(#d <= 2000, "exec's description fits (" .. #d .. ")")
  ok(d:find("read(path, max_lines?, start_line?, whole?)", 1, true) ~= nil, "it has read with its arguments")
  ok(d:find("_json()", 1, true) ~= nil, "and a tool that is not boggart's own: " .. d)
  ok(d:find("[ ,]write[,;]") or d:find("[ ,]write$"), "the rest by name")
  ok(not d:find("[ ,(]bash[,;(]") and not d:find("plan_wave", 1, true), "nothing a program may not run")
  local st = require("perm").state()
  local saved = st.tool_policy
  st.tool_policy = { code_search = "deny" }
  ok(not described():find("code_search(", 1, true), "nor what policy turns off")
  st.tool_policy = saved
  for i = 1, 60 do
    bog.tools.register("_many_tools_of_one_service_" .. i, { description = "one of many", effect = "pure",
      input_schema = { type = "object", properties = { account = { type = "string" }, page = { type = "integer" } } },
      run = function() return "" end })
  end
  d = described()
  ok(#d <= 2000, "with many tools it still fits (" .. #d .. ")")
  ok(d:find("; %d+ more: tools%.search%(%)$"), "and says how many are not in it: " .. d:sub(-60))
  ok(d:find("read(path", 1, true) ~= nil, "without losing the first ones")
  for i = 1, 60 do bog.tools.registry["_many_tools_of_one_service_" .. i] = nil end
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

  r = call("exec", { program = "return tools.call('list', 'src')", intent = "a string for the arguments" })
  v = r.structuredContent or {}
  eq(v.error and v.error.kind, "validation_error", "arguments that are not a table: validation_error")
  ok(v.error and v.error.message:find('tools.call("list", { ... })', 1, true), "which shows the call: " .. json.encode(v.error or {}))
  r = call("exec", { program = "for _, n in ipairs({ 'read', 'list', 'kv', 'write' }) do print(tools.describe(n)[1].name) end",
                     intent = "describe four" })
  eq((r.structuredContent or {}).output, "read\nlist\nkv\nwrite", "describing one tool after another is no loop")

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
                           intent = "gated", task_id = "gated-task" }).structuredContent or {}
  local f = io.open(mark, "r")
  if f then f:close(); os.remove(mark) end
  ok(f == nil, "perm: a gated tool is refused with no headless policy")
  eq(v.status, "failed", "perm: an uncaught refusal fails the run")
  eq(v.error and v.error.kind, "permission_error", "perm: with the refusal's kind")
  local acts = call("show_required_actions", { task_id = "gated-task" }).structuredContent or {}
  eq(acts.count, 1, "perm: show_required_actions lists the refusal")
  local a1 = (acts.actions or {})[1] or {}
  eq(a1.tool, "bash", "perm: the action names the tool")
  eq(a1.run_id, v.run_id, "perm: and the run")
  ok(type(a1.resolve) == "string" and a1.resolve:find("bash", 1, true), "perm: and says how to allow it")
  local none = call("show_required_actions", { task_id = "nothing-here" }).structuredContent or {}
  eq(none.count, 0, "perm: another task has no actions")
end

-- declared successes ----------------------------------------------------------
do
  local v = call("exec", { program = "local r = tools.call('_fails', {}); print('carried on'); return r",
                           intent = "uncaught" }).structuredContent or {}
  eq(v.status, "failed", "declared: an uncaught tool failure fails the run")
  eq(v.error and v.error.kind, "not_found", "declared: with the tool's own kind")
  ok(v.error and tostring(v.error.message):find("no such record", 1, true), "declared: and its message")
  v = call("exec", { program = "local ok, e = pcall(tools.call, '_fails', {}); "
                       .. "return ok and 'no' or ('handled: ' .. tostring(e):match('%[(.-)%]'))",
                     intent = "caught" }).structuredContent or {}
  eq(v.status, "done", "declared: a caught failure leaves the run done")
  eq(v.output, "handled: not_found", "declared: the program saw the typed error")
  v = call("exec", { program = "return tools.call('_json', {})", intent = "ok" }).structuredContent or {}
  eq(v.status, "done", "declared: a success is returned as before")
end

-- result shapes ---------------------------------------------------------------
do
  local v = call("exec", { program = "local r = json.decode(tools.call('_json', {})); "
                       .. "tools.call('_json', {}); return r.results[1].name",
                     intent = "wrong key" }).structuredContent or {}
  eq(v.status, "failed", "shapes: indexing a missing key fails the run")
  local rs = v.error and v.error.data and v.error.data.result_shapes or {}
  local s1 = (rs.shapes or {})[1] or {}
  eq(s1.tool, "_json", "shapes: names the tool")
  eq(s1.calls, 2, "shapes: two calls of one shape are one entry")
  eq(s1.shape, "{ id: number; items: Array<{ name: string; extra?: boolean }> }", "shapes: keys and types")
  local raw = json.encode(v)
  ok(not raw:find("SECRET", 1, true), "shapes: no value reaches the reply")
  local done = call("exec", { program = "return tools.call('_json', {})", intent = "fine" }).structuredContent or {}
  ok(done.error == nil, "shapes: a successful run carries none")

  local RS = require("resultshape")
  eq(RS.shape({ ["/a/b.c"] = { n = 1 }, ["/d.e"] = { n = 2 } }), "Record<string, { n: number }>",
     "shapes: an object keyed by data is a Record")
  local deep = { v = 1 }
  for _ = 1, 10 do deep = { d = deep } end
  ok(RS.shape(deep):find("{…}", 1, true) ~= nil, "shapes: depth is bounded")
  local wide = {}
  for i = 1, 40 do wide["k" .. i] = i end
  ok(RS.shape(wide):find("…24 more", 1, true) ~= nil, "shapes: keys shown are bounded")
  local many = {}
  for i = 1, 200 do
    local o = {}
    for j = 1, 16 do o["f" .. i .. "_" .. j] = { x = { y = { z = j } } } end
    many[#many + 1] = { tool = "t" .. i, text = json.encode(o) }
  end
  local sk = RS.sketch(many, 0)
  local bytes = 0
  for _, sh in ipairs(sk.shapes) do bytes = bytes + #sh.tool + #sh.shape + 16 end
  ok(bytes <= RS.MAX_BYTES, "shapes: one failure's shapes fit in 4 KiB (" .. bytes .. ")")
  ok(sk.unsketched > 0, "shapes: what did not fit is counted")
  eq(RS.sketch({ { tool = "x", text = "Tool error: [timeout] slow" } }).shapes[1].shape,
     "Tool error [timeout]", "shapes: a failure shows its kind only")
end

-- notifications/cancelled -----------------------------------------------------
do
  seq = seq + 1
  local rid = seq
  local r = json.decode(json.encode(S.dispatch({ jsonrpc = "2.0", id = rid, method = "tools/call",
    params = { name = "exec", arguments = { program = "return tools.call('_sleep', { ms = 5000 })",
                                            intent = "to cancel", wait_ms = 0 } } }, ctx)))
  local v = r.result.structuredContent or {}
  eq(v.status, "running", "cancelled: running first")
  local note = S.dispatch({ jsonrpc = "2.0", method = "notifications/cancelled",
                            params = { requestId = rid, reason = "user stopped it" } }, ctx)
  eq(note, nil, "cancelled: a notification gets no reply")
  local w = call("wait", { run_id = v.run_id, wait_ms = 0 }).structuredContent or {}
  eq(w.status, "cancelled", "cancelled: the exec's run is cancelled")
  ok(w.error and tostring(w.error.message):find("user stopped it", 1, true), "cancelled: with the reason")
  S.dispatch({ jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = "never-sent" } }, ctx)
  ok(true, "cancelled: an unknown request id is ignored")
end

-- shared token -----------------------------------------------------------------
-- Two clients of one serve, each counting its requests from 1. serve sets the
-- caller and the session on the context for each request (lua/control.lua).
do
  local h = S.context({ code_mode = true, config_allow = false, transport = "http" })
  local SLOW = "return tools.call('_sleep', { ms = 60000 })"
  local function as(who, msg)
    h.caller, h.client_session = { principal = who.principal, token = who.token }, who.session
    msg.jsonrpc = "2.0"
    return S.dispatch(msg, h)
  end
  local function exec(who, id)
    local r = as(who, { id = id, method = "tools/call", params = { name = "exec",
      arguments = { program = SLOW, intent = "shared", wait_ms = 0 } } })
    return r.result.structuredContent.run_id
  end
  local function cancel(who, id) as(who, { method = "notifications/cancelled", params = { requestId = id } }) end
  local function status(run) return h.code.runs[run].status end
  local function stop(who, run)
    as(who, { id = "stop " .. run, method = "tools/call", params = { name = "cancel", arguments = { run_id = run } } })
  end

  local a, b = { token = "tok_1", session = "aaaa" }, { token = "tok_1", session = "bbbb" }
  local ra, rb = exec(a, 5), exec(b, 5)
  cancel(a, 5)
  eq(status(ra), "cancelled", "shared: a client's cancel stops its own run")
  eq(status(rb), "running", "shared: and not the one another session started under that id")
  cancel(b, 5)
  eq(status(rb), "cancelled", "shared: which its own client can still stop")

  -- two tokens of one principal
  local p, r = { principal = "agent:x", token = "tok_1" }, { principal = "agent:x", token = "tok_2" }
  local rp, rr = exec(p, 6), exec(r, 6)
  cancel(p, 6)
  eq(status(rp) .. " " .. status(rr), "cancelled running", "shared: a principal's tokens are two clients")
  stop(r, rr)

  -- no session to tell them apart: the id names nobody, the run id still does
  local n, m = { token = "tok_3" }, { token = "tok_3" }
  local rn = exec(n, 7)
  cancel(n, 7)
  eq(status(rn), "cancelled", "shared: a client that sends no session cancels its request")
  local r1, r2 = exec(n, 8), exec(m, 8)
  cancel(n, 8)
  eq(status(r1) .. " " .. status(r2), "running running", "shared: an id two of them use stops neither run")
  stop(n, r1)
  eq(status(r1) .. " " .. status(r2), "cancelled running", "shared: cancel with a run id stops that one")
  cancel(n, 8)
  eq(status(r2), "running", "shared: a cancel that comes late does not reach the other")
  stop(m, r2)
  -- another's wait under the id, held off the loop
  local r3, r4 = exec(n, 9), exec(m, 10)
  local msg = { id = 9, method = "tools/call", params = { name = "wait", arguments = { run_id = r4, wait_ms = 30000 } } }
  local held, sent = as(m, msg), nil
  ok(require("mcpcode").http_hold(h, msg, held, function(x) sent = x end), "shared: a wait is held")
  cancel(m, 9)
  eq(status(r3), "running", "shared: giving up a wait does not stop the run of that number")
  stop(m, r4)
  ok(sent ~= nil and next(h.code.held_waits) == nil, "shared: the wait is answered and forgotten")
  cancel(n, 9)
  eq(status(r3), "cancelled", "shared: and the exec can be cancelled again")
  -- a session header that is no session counts as none
  local odd = exec({ token = "tok_4", session = ("x"):rep(5000) }, 11)
  cancel({ token = "tok_4" }, 11)
  eq(status(odd), "cancelled", "shared: a header out of bounds is ignored")
  -- the record of ids goes with the runs
  h.code.runs, h.code.order = {}, {}
  local last = exec(n, 12)
  local left = 0
  for _ in pairs(h.code.by_request) do left = left + 1 end
  eq(left, 1, "shared: ids are forgotten with their runs")
  stop(n, last)
end

-- profile ---------------------------------------------------------------------
do
  local o = S.parse_args({ "--profile", "code" })
  eq(o and o.code_mode, true, "profile: --profile code is code mode")
  eq(S.context(o).profile, "code", "profile: the context names it")
  local bad, err = S.parse_args({ "--profile=nope" })
  ok(bad == nil and tostring(err):find("unknown profile", 1, true), "profile: an unknown one is refused")
  local d = S.parse_args({ "--profile", "default" })
  ok(d and not d.code_mode, "profile: default is the allow-list")
end

-- stdio: runs go on between calls; cancel reaches a held exec -----------------
do
  local uv = require("uv")
  local dir = os.tmpname()
  os.remove(dir)
  sys.mkdir_p(dir)
  local function put(name, s) local f = assert(io.open(dir .. "/" .. name, "w")); f:write(s); f:close() end
  -- The child registers the same sleeping tool, then serves stdio.
  put("child.lua", [[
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
    return require("mcpserve").stdio_main({ "--code-mode" })
  ]])
  local function line(id, name, args)
    return json.encode({ jsonrpc = "2.0", id = id, method = "tools/call", params = { name = name, arguments = args } }) .. "\n"
  end
  -- six sleeps in a row: done only if the run moves while nobody is calling
  put("l1", line(1, "exec", { program = "for i = 1, 6 do tools.call('_sleep', { ms = 120 }) end return 'six'",
                              intent = "background", wait_ms = 0 }))
  put("l2", line(2, "wait", { run_id = "run-1", wait_ms = 0 }))
  put("l3", line(3, "exec", { program = "return tools.call('_sleep', { ms = 20000 })", intent = "held",
                              wait_ms = 20000 }))
  put("l4", json.encode({ jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = 3 } }) .. "\n")
  -- The first run waits for the pool's first worker to boot (BBONE-120), so
  -- the gaps leave room for a slow boot on a loaded machine.
  local cmd = string.format("cd %q && (cat l1; sleep 4; cat l2; cat l3; sleep 1.5; cat l4; sleep 1) | "
    .. "env -u BOGGART_HEADLESS_POLICY %q --eval child.lua 2>/dev/null", dir, uv.exepath())
  local t0 = uv.hrtime()
  local p = io.popen(cmd)
  local out = p:read("a")
  p:close()
  local took = (uv.hrtime() - t0) / 1e9
  local by = {}
  for l in out:gmatch("[^\n]+") do
    local okj, m = pcall(json.decode, l)
    if okj and type(m) == "table" and m.id then by[m.id] = m end
  end
  local sc = function(id) return by[id] and by[id].result and by[id].result.structuredContent or {} end
  eq(sc(1).status, "running", "stdio: the first exec answers running")
  eq(sc(2).status, "done", "stdio: the run finished while nobody was calling")
  eq(sc(2).output, "six", "stdio: with its output")
  eq(sc(3).status, "cancelled", "stdio: notifications/cancelled reached the held exec")
  ok(took < 16, "stdio: the held exec answered at the cancel, not its wait_ms (" .. string.format("%.1f", took) .. " s)")
  for _, n in ipairs({ "child.lua", "l1", "l2", "l3", "l4" }) do os.remove(dir .. "/" .. n) end
  os.remove(dir)
end

local idle = 0
for _, a in ipairs(bog.sched.actors) do if tostring(a.id):find("^exec:") then idle = idle + 1 end end
eq(idle, 0, "no exec actors left running")

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
