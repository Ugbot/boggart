-- tests/thread_tool_output.lua -- a thread's bash call streams its output
-- and reports its exit code (BMUX-223, the server half of #6269), over real
-- HTTP (tests/serve_fixture.lua).
--
--   * tool:output events carry the command's output while it runs: the first
--     line arrives in an event of its own before the command's second line
--   * tool:result carries exit_code
--   * the bmux turn pane model (bmux.threadview) built from that event log
--     shows the call as failed and, expanded, its input, exit code and output
--   * tool:output names its call (invocation_id), as tool:before does
--   * a read-scoped token gets the calls and their results, with the result's
--     2 KB preview, and no tool:output: not in a log, a replay or a live stream
--   * GET /trace?thread= has the thread's calls and GET /trace/:id one with
--     what went in and came out; a read token gets a preview (BBONE-181)
local json = require("json")
local View = require("bmux.threadview")
local F = dofile("tests/serve_fixture.lua")("thread_tool_output")
local ck, eq = F.ck, F.eq

local result_ok, err = xpcall(function()
  F.start_model({
    { tool_use = { id = "toolu_out", name = "bash",
      -- the second line waits until the first has been seen
      input = { command = "printf 'first-line\\n'; n=0; while [ ! -e " .. F.q(F.root .. "/seen") .. " ] && [ $n -lt 600 ]; do "
        .. "sleep 0.1; n=$((n+1)); done; printf 'second-line\\n'; exit 3" } } },
    { text = "ran it" },
  })
  if not F.start_serve() then return end
  -- a read-scoped token (BMUX-217), and live streams under it and under the
  -- serve's own token, all open before the turn starts
  local function http_as(tok, method, path)
    local raw = F.sh(string.format("curl -s --max-time 60 -X %s -H %s %s", method,
      F.q("Authorization: Bearer " .. tostring(tok)), F.q(F.base .. path)))
    local okj, v = pcall(json.decode, raw)
    return okj and v or raw
  end
  local code = F.shc(string.format("cd %q && %s %q serve pair --scope read </dev/null", F.root, F.env, F.bin)):match("#pair=(%x+)")
  local red = http_as(code, "POST", "/pair")
  local rtok = type(red) == "table" and red.token
  ck(rtok, "a read token [" .. F.oneline(json.encode(red)) .. "]")
  local streams = {}
  local function stream(name, tok, path)
    local st = { out = F.root .. "/" .. name .. ".sse", name = name }
    local p = io.popen(string.format("curl -sN --max-time 240 -H %s %s >%s 2>/dev/null & echo $!",
      F.q("Authorization: Bearer " .. tostring(tok)), F.q(F.base .. path), F.q(st.out)))
    st.pid = tonumber(p:read("l")); p:close()
    streams[#streams + 1] = st
    ck(F.wait_for(function() return (F.read(st.out) or "") ~= "" end), name .. " stream opened")
    return st
  end
  local own = stream("own-threads", F.token, "/threads/events")
  local own_bus = stream("own-bus", F.token, "/events")
  local rd = { stream("read-threads", rtok, "/threads/events"), stream("read-bus", rtok, "/events"),
    stream("read-bus-topics", rtok, "/events?topics=tool:*") }
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "Out", prompt = "run it", mode = "auto" })
  eq(s, 201, "POST /threads with a prompt [" .. F.oneline(json.encode(b)) .. "]")
  local id = type(b) == "table" and b.thread and b.thread.id
  ck(F.wait_for(function() return (F.read(own_bus.out) or ""):find("first-line", 1, true) and (F.read(own_bus.out) or ""):find("event: tool:output", 1, true) end),
    "the first line is on the bus while the command runs")
  F.write(F.root .. "/seen", "")
  local done = F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. tostring(id))
    return s2 == 200 and b2.thread.state ~= "running" and #(b2.thread.recent_turns or {}) > 0
  end, 300)
  ck(done, "the turn finished")
  local s3, log = F.http("GET", "/threads/" .. tostring(id) .. "/events/log")
  eq(s3, 200, "the thread's event log")
  local events = type(log) == "table" and log.events or {}
  local outputs, result, result_at, first_out_at = {}, nil, nil, nil
  for i, e in ipairs(events) do
    if e.event == "tool:output" then
      outputs[#outputs + 1] = e.data.text
      first_out_at = first_out_at or i
    elseif e.event == "tool:result" and e.data.name == "bash" then result, result_at = e.data, i end
  end
  ck(#outputs >= 2, "the output came in more than one event [" .. F.oneline(json.encode(outputs)) .. "]")
  ck(outputs[1] and outputs[1]:find("first-line", 1, true) and not outputs[1]:find("second-line", 1, true),
    "the first line was sent before the command wrote its second")
  ck(table.concat(outputs):find("first%-line\r?\nsecond%-line"), "all of the output was streamed [" .. F.oneline(json.encode(outputs)) .. "]")
  local before_id
  for _, e in ipairs(events) do
    if e.event == "tool:before" and e.data.name == "bash" then before_id = e.data.invocation_id end
  end
  for _, e in ipairs(events) do
    if e.event == "tool:output" then ck(before_id and e.data.invocation_id == before_id, "tool:output names its call") end
  end
  -- what the read token sees
  for _, st in ipairs({ own, own_bus }) do
    ck(F.wait_for(function() return (F.read(st.out) or ""):find("event: tool:output", 1, true) end), st.name .. " carries tool:output live")
  end
  for _, st in ipairs(rd) do
    ck(F.wait_for(function() return (F.read(st.out) or ""):find("event: tool:result", 1, true) end), st.name .. " carries tool:result live")
    ck(not (F.read(st.out) or ""):find("tool:output", 1, true), st.name .. " carries no tool:output")
  end
  rd[#rd + 1] = stream("read-replay", rtok, "/threads/" .. tostring(id) .. "/events?since=0")
  ck(F.wait_for(function() return (F.read(rd[#rd].out) or ""):find("tool:result", 1, true) end), "a read replay has the result")
  ck(not (F.read(rd[#rd].out) or ""):find("tool:output", 1, true), "a read replay has no tool:output")
  for _, path in ipairs({ "/threads/" .. tostring(id) .. "/events/log", "/threads/events/log" }) do
    local rlog = http_as(rtok, "GET", path)
    local seen = {}
    for _, e in ipairs(type(rlog) == "table" and type(rlog.events) == "table" and rlog.events or {}) do
      seen[e.event] = e.data
    end
    ck(seen["tool:before"] and seen["tool:result"], "read " .. path .. ": the call and its result")
    ck(seen["tool:result"] and tostring(seen["tool:result"].preview):find("first-line", 1, true), "read " .. path .. ": the result's preview")
    ck(seen["tool:output"] == nil, "read " .. path .. ": no tool:output")
  end
  -- the invocation log over HTTP
  local s4, tr = F.http("GET", "/trace?thread=" .. tostring(id))
  eq(s4, 200, "GET /trace?thread= [" .. F.oneline(json.encode(tr)) .. "]")
  local calls = type(tr) == "table" and tr.calls or {}
  eq(#calls, 1, "the thread's one call")
  local c = calls[1] or {}
  ck(c.name == "bash" and c.invocation_id == before_id and c.depth == 0, "the call the events named")
  local s5, one = F.http("GET", "/trace/" .. tostring(c.invocation_id))
  ck(s5 == 200 and tostring(one.call.args.command):find("first-line", 1, true)
    and tostring(json.encode(one.call.result)):find("second-line", 1, true), "its arguments and result [" .. F.oneline(json.encode(one)) .. "]")
  local rone = http_as(rtok, "GET", "/trace/" .. tostring(c.invocation_id))
  ck(type(rone) == "table" and rone.call and rone.call.preview == true and type(rone.call.args) == "string"
    and #rone.call.args <= 2048, "a read token gets a preview [" .. F.oneline(json.encode(rone)) .. "]")
  eq((F.http("GET", "/trace?thread=t_nothere")), 404, "no such thread")
  eq((F.http("GET", "/trace/nothere")), 404, "no such call")
  eq((F.http("GET", "/trace?before=x")), 400, "a bad cursor")
  eq((F.http("GET", "/trace?limit=0")), 400, "a bad limit")
  for _, st in ipairs(streams) do if st.pid then os.execute("kill " .. st.pid .. " 2>/dev/null") end end
  eq(result and result.exit_code, 3, "tool:result carries the exit code")
  ck(first_out_at and result_at and first_out_at < result_at, "the output events come before the result")
  -- the bmux turn pane over the same log
  local env = {}
  for _, e in ipairs(events) do env[#env + 1] = { event = e.event, data = e.data } end
  local lines = View.turn_lines(env, { filter = "hide_ok" })
  local keys = View.tool_keys(lines)
  eq(#keys, 1, "hide successful keeps the call that exited 3")
  local text = {}
  for _, l in ipairs(View.turn_lines(env, { expanded = { [keys[1] and keys[1].key or ""] = true } })) do text[#text + 1] = l.text end
  local joined = table.concat(text, "\n")
  ck(joined:find("command: printf", 1, true), "expanded: the input")
  ck(joined:find("-- exit code 3", 1, true), "expanded: the exit code")
  ck(joined:find("-- output\n      first-line\n      second-line", 1, true), "expanded: the streamed output [" .. F.oneline(joined) .. "]")
end, debug.traceback)

F.finish(result_ok, err)
