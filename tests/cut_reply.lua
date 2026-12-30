-- cut_reply.lua -- a reply that stops part-way is an error, not an answer.
--
-- A server that ends its body by closing the connection looks the same to the
-- transport whether it finished or was cut off. Only the stream itself says
-- which: message_stop, [DONE] or a finish reason, response.completed. Without
-- the check a dropped link left half a reply in the transcript as if it were
-- whole, and a tool call cut inside its arguments ran with none.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
bog.store.open()
local api, uv, sched = bog.api, require("uv"), require("sched")
bog.sched = bog.sched or sched

-- feed every event but the last `drop`, and report what the decoder made of it
local function decode(new, events, drop)
  local d = new(function() end, function() end)
  for i = 1, #events - (drop or 0) do d.feed("data: " .. events[i] .. "\n\n") end
  d.feed("\n")
  local msg, stop, err = d.finish()
  return msg, stop, err
end

local ANTHROPIC = {
  [[{"type":"message_start","message":{"usage":{"input_tokens":3}}}]],
  [[{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}]],
  [[{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}]],
  [[{"type":"content_block_stop","index":0}]],
  [[{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}]],
  [[{"type":"message_stop"}]],
}
local OPENAI = {
  [[{"choices":[{"delta":{"role":"assistant","content":"Hel"},"finish_reason":null}]}]],
  [[{"choices":[{"delta":{"content":"lo"},"finish_reason":null}]}]],
  [[{"choices":[{"delta":{},"finish_reason":"stop"}]}]],
  "[DONE]",
}
local OPENAI_TOOL = {
  [[{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"bash","arguments":"{\"comm"}}]},"finish_reason":null}]}]],
  [[{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"and\":\"ls\"}"}}]},"finish_reason":null}]}]],
  [[{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}]],
}
local RESPONSES = {
  [[{"type":"response.created","response":{}}]],
  [[{"type":"response.output_text.delta","delta":"Hello"}]],
  [[{"type":"response.completed","response":{"usage":{"input_tokens":3,"output_tokens":2}}}]],
}
local CUT = "cut off before it finished"
local function cut(err) return type(err) == "string" and err:find(CUT, 1, true) ~= nil end

for _, w in ipairs({ { "anthropic", api._new_decoder, ANTHROPIC, 2 }, { "openai", api._new_openai_decoder, OPENAI, 2 },
                     { "openai tool call", api._new_openai_decoder, OPENAI_TOOL, 1 },
                     { "responses", api._new_responses_decoder, RESPONSES, 1 } }) do
  local name, new, events, closing = w[1], w[2], w[3], w[4]
  local _, _, err = decode(new, events)
  ok(err == nil, name .. ": a whole reply is no error (" .. tostring(err) .. ")")
  for drop = closing, #events - 1 do
    _, _, err = decode(new, events, drop)
    ok(cut(err), name .. ": cut " .. drop .. " events early (" .. tostring(err) .. ")")
  end
  _, _, err = decode(new, {})
  ok(err == nil, name .. ": no event at all is not the decoder's to judge")
end
-- either closing event will do: some servers send only one of the two
ok(select(3, decode(api._new_decoder, ANTHROPIC, 1)) == nil, "anthropic: a stop reason without message_stop is whole")
ok(select(3, decode(api._new_openai_decoder, OPENAI, 1)) == nil, "openai: a finish reason without [DONE] is whole")
ok(select(3, decode(api._new_openai_decoder, { OPENAI[1], "[DONE]" })) == nil, "openai: [DONE] without a finish reason is whole")
local _, _, err = decode(api._new_decoder, { ANTHROPIC[1], [[{"type":"error","error":{"message":"overloaded"}}]] })
ok(err == "api stream error: overloaded", "the server's own error is the one reported (" .. tostring(err) .. ")")
local d = api._new_openai_decoder()
d.feed([[{"choices":[{"message":{"role":"assistant","content":"whole"},"finish_reason":"stop"}]}]] .. "\n")
ok(select(3, d.finish()) == nil, "openai: a body that is one plain object is whole")

-- Over a real connection: each request gets the next number of events, then the close.
local plan, asked = {}, 0
local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0)); local port = server:getsockname().port
server:listen(8, function()
  local c = uv.new_tcp(); server:accept(c)
  local got = ""
  c:read_start(function(_, data)
    if not data then return end
    got = got .. data
    local head_end = got:find("\r\n\r\n", 1, true)
    local len = tonumber(got:lower():match("content%-length: (%d+)"))
    if not head_end or not len or #got < head_end + 3 + len then return end
    c:read_stop(); asked = asked + 1
    local out = { "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" }
    for i = 1, plan[asked] or #ANTHROPIC do out[#out + 1] = "data: " .. ANTHROPIC[i] .. "\n\n" end
    c:write(table.concat(out), function() c:shutdown(function() c:close() end) end)
  end)
end)
local function ask(no_replay, on_text)
  asked = 0
  local r = table.pack(pcall(sched.drive, function()
    return api.stream_async({ model = "m", max_tokens = 10, messages = { { role = "user", content = "hi" } }, stream = true },
      on_text, nil, { url = "http://127.0.0.1:" .. port, wire = "anthropic", model = "m", no_replay = no_replay })
  end))
  return r[1], r[2], r[3]
end
local attempts, base, max = api.RETRY.attempts, api.RETRY.base_ms, api.RETRY.max_ms
api.RETRY.base_ms, api.RETRY.max_ms = 5, 10

plan = { 3, 0 }                                       -- cut mid-reply, then before the first event
local fine, msg, stop = ask()
ok(fine and stop == "end_turn" and api.msg_text(msg) == "Hello", "a cut reply is asked for again until it is whole (" .. tostring(msg) .. ")")
ok(asked == 3, "... in three requests (" .. asked .. ")")

plan = { 3, 3, 3, 3, 3 }
fine, msg = ask()
ok(not fine and asked == attempts, "one that is always cut gives up after " .. attempts .. " (" .. asked .. ")")
local text = type(msg) == "table" and (msg.message or msg.msg or json.encode(msg)) or tostring(msg)
ok(text:find(CUT, 1, true), "... and says why (" .. text .. ")")

-- a caller that passes the text on: retried while it has none, an error after
plan = { 0, 2, 3 }
local seen = {}
fine, msg = ask(true, function(t) seen[#seen + 1] = t end)
ok(not fine and asked == 3 and table.concat(seen) == "Hello",
  "no_replay: no text is handed over twice (" .. asked .. " requests, '" .. table.concat(seen) .. "')")
plan, seen = { 2 }, {}
fine, msg, stop = ask(true, function(t) seen[#seen + 1] = t end)
ok(fine and asked == 2 and table.concat(seen) == "Hello", "no_replay: a cut before any text is still retried")
api.RETRY.base_ms, api.RETRY.max_ms = base, max
server:close()

io.write(string.format("cut_reply: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
