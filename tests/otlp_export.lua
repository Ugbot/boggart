-- otlp_export.lua -- opt-in OTLP/HTTP export of turn, model-call, tool,
-- invocation and exec-run spans (BBENCH-35, BBONE-158), against a collector
-- stand-in on a loopback port.
--
--   off       no endpoint: nothing queued, no request made
--   turn      a 2-round turn whose first round calls two tools exports one
--             turn span with two chat spans and two tool spans under it; the
--             gate's invocation spans nest under the tool spans; one trace;
--             the turn's gen_ai.usage is the sum of its calls
--   records   each tool call also leaves a span:tool record
--   secrets   tool input and the collector's auth header never reach a span;
--             the header does reach the collector
--   exec      a code-mode exec run is a span with its tool call under it
--   down      a dead collector: the queue drops oldest, failed batches count
--             as dropped, and the loop is never held for 50 ms
-- Run: boggart --eval tests/otlp_export.lua
bog.store.open()
local json = require("json")
local uv = require("uv")
local otlp = require("otlp")
local api = bog.api

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, name .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")")
end

local RUN = string.format("otlp-%d-%d", os.time(), math.random(1, 1e9))
local SECRET = "sk-ant-api03-" .. string.rep("Q7x", 30)
local AUTH = "otlp-collector-token-5521"

-- A collector stand-in: answers every POST with 200 and keeps what it got.
local got = {}
local server = uv.new_tcp()
assert(uv.tcp_bind(server, "127.0.0.1", 0))
assert(uv.listen(server, 16, function()
  local c = uv.new_tcp()
  uv.accept(server, c)
  local buf = ""
  c:read_start(function(err, chunk)
    if err or not chunk then c:close(); return end
    buf = buf .. chunk
    local head_end = buf:find("\r\n\r\n", 1, true)
    if not head_end then return end
    local head = buf:sub(1, head_end - 1)
    local len = tonumber(head:lower():match("content%-length:%s*(%d+)")) or 0
    if #buf - (head_end + 3) < len then return end
    got[#got + 1] = { head = head, body = buf:sub(head_end + 4, head_end + 3 + len) }
    c:write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
      function() c:close() end)
  end)
end))
local port = uv.tcp_getsockname(server).port

local function pump(ms)
  local t0 = uv.hrtime() / 1e6
  while uv.hrtime() / 1e6 - t0 < ms do http.pump(10) end
end

local function attr(span, key)
  for _, a in ipairs(span.attributes or {}) do
    if a.key == key then
      local v = a.value
      return v.stringValue or v.intValue or v.boolValue or v.doubleValue or v.arrayValue
    end
  end
end

local function spans_of(requests)
  local out = {}
  for _, r in ipairs(requests) do
    local body = json.decode(r.body)
    for _, rs in ipairs(body.resourceSpans or {}) do
      for _, ss in ipairs(rs.scopeSpans or {}) do
        for _, s in ipairs(ss.spans or {}) do out[#out + 1] = s end
      end
    end
  end
  return out
end

-- A pure tool behind the real gate, so the invocation spans come from
-- lua/invoke.lua and not from this test.
bog.tools.register("_otlp_echo", { description = "echo", effect = "pure",
  input_schema = { type = "object", properties = { text = { type = "string" } } },
  run = function(a) return "echo:" .. tostring(a.text and #a.text) end })
require("perm").state().mode = "auto"

-- Round 1 calls _otlp_echo twice; round 2 answers.
local function two_round_turn(run_id, id)
  local n = 0
  local function mock(_, sink)
    n = n + 1
    if sink then sink("x") end
    if n == 1 then
      return { role = "assistant", content = {
        { type = "tool_use", id = "u1", name = "_otlp_echo", input = { text = "key " .. SECRET } },
        { type = "tool_use", id = "u2", name = "_otlp_echo", input = { text = "two" } } },
        usage = { input_tokens = 100, output_tokens = 20 } }, "tool_use"
    end
    return { role = "assistant", content = { { type = "text", text = "done" } },
             usage = { input_tokens = 150, output_tokens = 5 } }, "end_turn"
  end
  local s = { id = id, model = "otlp-mock", messages = {}, compact_ratio = 0.99, context_limit = 100000 }
  local _, stop = api.run_on(s, "go", nil, { stream = mock, run_id = run_id,
    system = function() return "" end, tools = function() return {} end, on_tool = function() end,
    run_tool = function(name, input) return bog.tools.run(name, input) end })
  return stop, n
end

-- off -------------------------------------------------------------------------
do
  otlp.reset()
  uv.os_unsetenv("BOGGART_OTLP_ENDPOINT")
  eq(otlp.enabled(), false, "off: no endpoint, no export")
  local stop = two_round_turn("off-" .. RUN, 9711)
  eq(stop, "end_turn", "off: the turn runs")
  eq(otlp.status().queued, 0, "off: nothing queued")
  otlp.flush()
  pump(150)
  eq(#got, 0, "off: no request made")
end

-- turn ------------------------------------------------------------------------
do
  otlp.reset()
  uv.os_setenv("BOGGART_OTLP_ENDPOINT", "http://127.0.0.1:" .. port)
  uv.os_setenv("BOGGART_OTLP_HEADERS", "authorization=Bearer " .. AUTH)
  eq(otlp.enabled(), true, "turn: the environment turns export on")
  local run_id = "turn-" .. RUN
  local stop, calls = two_round_turn(run_id, 9712)
  eq(stop, "end_turn", "turn: ends")
  eq(calls, 2, "turn: two model calls")
  local st = otlp.drain(5000)
  eq(st.queued, 0, "turn: queue drained")
  eq(st.dropped, 0, "turn: nothing dropped")
  ok(#got >= 1, "turn: the collector got a request")
  local spans = spans_of(got)
  eq(st.exported, #spans, "turn: exported counts what the collector got")

  local turn, chats, tools, invokes = {}, {}, {}, {}
  for _, s in ipairs(spans) do
    local op = attr(s, "gen_ai.operation.name")
    if op == "invoke_agent" then turn[#turn + 1] = s
    elseif op == "chat" then chats[#chats + 1] = s
    elseif s.name:find("^execute_tool ") then tools[#tools + 1] = s
    elseif s.name:find("^invoke ") then invokes[#invokes + 1] = s end
  end
  eq(#turn, 1, "turn: one turn span")
  eq(#chats, 2, "turn: two chat spans")
  eq(#tools, 2, "turn: two tool spans")
  eq(#invokes, 2, "turn: two invocation spans")
  local t = turn[1] or {}
  eq(attr(t, "boggart.run_id"), run_id, "turn: run id on the turn")
  eq(attr(t, "gen_ai.usage.input_tokens"), "250", "turn: input tokens summed over calls")
  eq(attr(t, "gen_ai.usage.output_tokens"), "25", "turn: output tokens summed over calls")
  eq(attr(t, "boggart.stop"), "end_turn", "turn: stop reason")
  ok(t.parentSpanId == nil, "turn: a root span")
  eq(t.traceId, otlp.trace_id(run_id), "turn: the trace is the run's")
  local tool_ids = {}
  for _, c in ipairs(chats) do
    eq(c.parentSpanId, t.spanId, "chat under the turn")
    eq(c.traceId, t.traceId, "chat in the turn's trace")
    eq(c.name, "chat otlp-mock", "chat span named for the model")
  end
  eq(attr(chats[1] or {}, "gen_ai.usage.input_tokens"), "100", "chat 1: its own input tokens")
  for _, s in ipairs(tools) do
    eq(s.parentSpanId, t.spanId, "tool under the turn")
    eq(attr(s, "gen_ai.tool.name"), "_otlp_echo", "tool span names the tool")
    tool_ids[s.spanId] = true
  end
  for _, s in ipairs(invokes) do
    ok(tool_ids[s.parentSpanId], "invocation under its tool span")
    eq(s.traceId, t.traceId, "invocation in the turn's trace")
    eq(attr(s, "boggart.status"), "succeeded", "invocation status")
  end
  ok(tonumber(t.endTimeUnixNano) >= tonumber(t.startTimeUnixNano), "turn: end after start")
  ok(tonumber(t.startTimeUnixNano) > 1.6e18, "turn: Unix nanoseconds")

  -- records
  local n_tool = 0
  for _, r in ipairs(bog.store.records_for(run_id) or {}) do
    if r.kind == "span:tool" then
      n_tool = n_tool + 1
      local p = json.decode(r.payload)
      ok(p.name == "_otlp_echo" and p.ok == true, "span:tool record names the tool and its result")
    end
  end
  eq(n_tool, 2, "records: one span:tool record per tool call")

  -- secrets
  for _, r in ipairs(got) do
    ok(not r.body:find(SECRET, 1, true), "secrets: tool input not exported")
    ok(not r.body:find(AUTH, 1, true), "secrets: auth header not in the body")
    ok(r.head:find("authorization: Bearer " .. AUTH, 1, true) ~= nil, "secrets: auth header sent to the collector")
    ok(r.head:find("POST /v1/traces", 1, true) ~= nil, "posted to /v1/traces")
  end
  ok(not json.encode(otlp.status()):find(AUTH, 1, true), "secrets: status does not show the header")
end

-- exec ------------------------------------------------------------------------
do
  got = {}
  local S = require("mcpserve")
  local ctx = S.context({ code_mode = true, config_allow = false })
  local r = S.dispatch({ jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "exec",
    arguments = { program = "return tools.call('_otlp_echo', { text = 'x' })", intent = "echo once",
                  task_id = "otlp-task" } } }, ctx)
  local v = r.result and r.result.structuredContent or {}
  eq(v.status, "done", "exec: run done")
  otlp.drain(5000)
  local spans = spans_of(got)
  local run, by_id = nil, {}
  for _, s in ipairs(spans) do
    by_id[s.spanId] = s
    if s.name == "exec" then run = s end
  end
  ok(run ~= nil, "exec: the run is a span")
  eq(run and attr(run, "boggart.exec.task_id"), "otlp-task", "exec: task id on the run span")
  eq(run and attr(run, "boggart.exec.status"), "done", "exec: status on the run span")
  local echo
  for _, s in ipairs(spans) do if s.name == "invoke _otlp_echo" then echo = s end end
  ok(echo ~= nil, "exec: the program's tool call is a span")
  -- _otlp_echo runs inside the lua tool's invocation, which runs under the run
  local lua_span = echo and by_id[echo.parentSpanId]
  eq(lua_span and lua_span.name, "invoke lua", "exec: tool call under the lua invocation")
  eq(lua_span and lua_span.parentSpanId, run and run.spanId, "exec: lua invocation under the run")
end

-- down ------------------------------------------------------------------------
-- The lag check is wall-clock: a loaded machine (ctest -j8 beside other work)
-- can deschedule this process past 50 ms in any window, which is the machine,
-- not the exporter (BTEST-33). An exporter that held the loop would do so on
-- every run, so a lag miss reruns the scenario, up to three times; every
-- other check must hold on each run.
local function down_run()
  otlp.reset()
  -- a port that was free a moment ago: nothing listens there
  local probe = uv.new_tcp()
  assert(uv.tcp_bind(probe, "127.0.0.1", 0))
  local dead = uv.tcp_getsockname(probe).port
  probe:close()
  otlp.configure{ endpoint = "http://127.0.0.1:" .. dead, max_queue = 8, max_batch = 4, flush_ms = 10, timeout_s = 1 }
  for i = 1, 20 do otlp.finish(otlp.start{ name = "s" .. i, trace_key = RUN }) end
  local st = otlp.status()
  -- one batch went out as soon as a batch was full; the rest wait in a
  -- queue of 8, and everything older than that was dropped
  eq(st.queued, 8, "down: the queue stays bounded")
  eq(st.dropped, 20 - 8 - st.inflight, "down: a full queue drops its oldest")
  local before = st.dropped
  -- turn the loop for 400 ms while a probe timer measures how late it runs
  local max_lag, last = 0, uv.hrtime() / 1e6
  local tick = uv.new_timer()
  tick:start(5, 5, function()
    local now = uv.hrtime() / 1e6
    if now - last > max_lag then max_lag = now - last end
    last = now
  end)
  local stopper = uv.new_timer()
  stopper:start(400, 0, function() uv.stop() end)
  uv.run("default")
  tick:stop(); tick:close(); stopper:close()
  st = otlp.status()
  ok(st.dropped > before, "down: failed batches count as dropped (" .. st.dropped .. ")")
  ok(st.failed >= 1, "down: failed posts counted")
  ok(st.last_error ~= nil, "down: last error kept")
  eq(st.exported, 0, "down: nothing exported")
  return max_lag
end
do
  local lag, seen = nil, {}
  for _ = 1, 3 do
    lag = down_run()
    seen[#seen + 1] = string.format("%.1f", lag)
    if lag < 50 then break end
  end
  ok(lag < 50, "down: loop never held 50 ms (max per run: " .. table.concat(seen, ", ") .. " ms)")
end

otlp.reset()
server:close()
uv.os_unsetenv("BOGGART_OTLP_ENDPOINT")
uv.os_unsetenv("BOGGART_OTLP_HEADERS")
if failed == 0 then
  io.write(string.format("ok  otlp_export: %d checks\n", passed))
else
  io.write(string.format("FAIL otlp_export: %d of %d checks failed\n", failed, passed + failed))
  os.exit(1)
end
