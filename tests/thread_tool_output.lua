-- tests/thread_tool_output.lua -- a thread's bash call streams its output
-- and reports its exit code (BMUX-223, the server half of #6269), over real
-- HTTP (tests/serve_fixture.lua).
--
--   * tool:output events carry the command's output while it runs: the first
--     line arrives in an event of its own before the command's second line
--   * tool:result carries exit_code
--   * the bmux turn pane model (bmux.threadview) built from that event log
--     shows the call as failed and, expanded, its input, exit code and output
local json = require("json")
local View = require("bmux.threadview")
local F = dofile("tests/serve_fixture.lua")("thread_tool_output")
local ck, eq = F.ck, F.eq

local result_ok, err = xpcall(function()
  F.start_model({
    { tool_use = { id = "toolu_out", name = "bash",
      input = { command = "printf 'first-line\\n'; sleep 0.6; printf 'second-line\\n'; exit 3" } } },
    { text = "ran it" },
  })
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "Out", prompt = "run it", mode = "auto" })
  eq(s, 201, "POST /threads with a prompt [" .. F.oneline(json.encode(b)) .. "]")
  local id = type(b) == "table" and b.thread and b.thread.id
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
