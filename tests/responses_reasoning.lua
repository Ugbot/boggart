-- responses_reasoning.lua -- the Responses wire sends a model's reasoning back to it (BBENCH-40).
--
-- boggart talks to the Responses API with store=false, so the server keeps
-- nothing between requests. Without the reasoning items a reasoning model
-- (o-series, gpt-5, gpt-oss) re-derives its plan after every tool call and the
-- request prefix changes under the prompt cache. The fix: ask for the
-- reasoning back encrypted (include=["reasoning.encrypted_content"]), keep the
-- items on the turn's thinking block, and send them ahead of that turn's
-- output on the next request -- only to the model that wrote them.
--
-- Part 1 runs two real requests against a local Responses endpoint
-- (tests/fixtures/http/responses_server.py) and checks what the second one
-- carried; part 2 checks the gates offline. Part 1 is skipped without python3.
bog.store.open()
local api = bog.api
local json = require("json")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local function thinking_of(msg)
  for _, b in ipairs(msg and msg.content or {}) do if b.type == "thinking" then return b end end
end
local function items_of(body, kind)
  local out = {}
  for i, it in ipairs(body.input or {}) do if it.type == kind then out[#out + 1] = { i = i, it = it } end end
  return out
end

local TOOLS = { { name = "ls", description = "list files", input_schema = { type = "object" } } }

-- ---- 1. two turns against a local Responses endpoint -------------------------
local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then
  io.write("responses_reasoning: part 1 skipped (no python3)\n")
else
  local sched = require("sched")
  bog.sched = bog.sched or sched
  local log = os.tmpname()
  local srv = io.popen("python3 tests/fixtures/http/responses_server.py " .. log .. " 2 2>/dev/null", "r")
  local port = tonumber(srv:read("l"))
  local rt = { wire = "responses", url = "http://127.0.0.1:" .. port, provider = "rr-local" }
  local model = "gpt-5.6-sol"

  local msgs = { { role = "user", content = "list the files" } }
  local m1, s1, m2
  local okrun, err = pcall(sched.drive, function()
    m1, s1 = api.stream_async({ model = model, max_tokens = 200, stream = true, tools = TOOLS,
                                messages = msgs }, nil, nil, rt)
    msgs[#msgs + 1] = m1
    msgs[#msgs + 1] = { role = "user", content = { { type = "tool_result", tool_use_id = "call_1", content = "a b" } } }
    m2 = api.stream_async({ model = model, max_tokens = 200, stream = true, tools = TOOLS,
                           messages = msgs }, nil, nil, rt)
  end)
  srv:close()
  ok(okrun, "two requests to the local endpoint (" .. tostring(err) .. ")")

  local reqs = {}
  local f = io.open(log)
  for line in (f and f:lines() or function() end) do reqs[#reqs + 1] = json.decode(line) end
  if f then f:close() end
  os.remove(log)
  ok(#reqs == 2, "the endpoint saw two requests (" .. #reqs .. ")")

  ok(s1 == "tool_use", "turn 1 called the tool (" .. tostring(s1) .. ")")
  local th = thinking_of(m1)
  ok(th and th.thinking == "plan 1", "turn 1: the reasoning summary is the thinking text")
  ok(th and th.responses_reasoning and th.responses_reasoning[1].encrypted_content == "ENC-1",
     "turn 1: the encrypted reasoning item is kept on the thinking block")
  ok(th and th.responses_model == model, "turn 1: ...tagged with the model that wrote it")

  local r1, r2 = reqs[1] or {}, reqs[2] or {}
  for k, r in ipairs({ r1, r2 }) do
    ok(r.store == false, "request " .. k .. ": store=false")
    ok(type(r.include) == "table" and r.include[1] == "reasoning.encrypted_content",
       "request " .. k .. ": asks for the reasoning back encrypted")
  end
  local rs, fc = items_of(r2, "reasoning"), items_of(r2, "function_call")
  ok(#rs == 1 and rs[1].it.id == "rs_1" and rs[1].it.encrypted_content == "ENC-1",
     "request 2 carries turn 1's reasoning item (" .. json.encode(r2.input or {}) .. ")")
  ok(#rs == 1 and #fc == 1 and rs[1].i < fc[1].i, "request 2: the reasoning item precedes its function call")
  ok(#rs == 1 and type(rs[1].it.summary) == "table" and rs[1].it.summary[1]
     and rs[1].it.summary[1].text == "plan 1", "request 2: the item goes back with its summary")
  local enc = json.encode(r2)
  ok(not enc:find("responses_model", 1, true) and not enc:find("responses_reasoning", 1, true),
     "request 2: no internal field leaks")
  ok(m2 and m2.content and thinking_of(m2) and thinking_of(m2).responses_reasoning[1].encrypted_content == "ENC-2",
     "turn 2 keeps its own reasoning item")
end

-- ---- 2. the gates, offline ---------------------------------------------------
local turn = { role = "assistant", content = {
  { type = "thinking", thinking = "plan", responses_model = "gpt-5.6-sol",
    responses_reasoning = { { id = "rs_9", encrypted_content = "ENC-9", summary = {} } } },
  { type = "tool_use", id = "call_9", name = "ls", input = {} } } }
local function conv()
  return { { role = "user", content = "go" }, turn,
           { role = "user", content = { { type = "tool_result", tool_use_id = "call_9", content = "x" } } } }
end
local function body(model) return { model = model, max_tokens = 100, messages = conv() } end

local same = api._body_for_wire("responses", body("gpt-5.6-sol"))
ok(#items_of(same, "reasoning") == 1, "same model: the reasoning item goes back")

local other = api._body_for_wire("responses", body("gpt-5.6-mini"))
ok(#items_of(other, "reasoning") == 0, "another model: its reasoning is not sent (it cannot decrypt it)")
ok(other.include and other.include[1] == "reasoning.encrypted_content", "another reasoning model still asks for its own")

local withheld = api._body_for_wire("responses", body("gpt-5.6-sol"), { wire = "responses", reasoning_echo = false })
ok(#items_of(withheld, "reasoning") == 0 and withheld.include == nil,
   "route.reasoning_echo = false: no items and no include")

local plain = api._body_for_wire("responses", { model = "gpt-4.1", max_tokens = 100,
  messages = { { role = "user", content = "hi" } } })
ok(plain.include == nil, "a model that does not reason is not asked for reasoning")
local eff = api._body_for_wire("responses", { model = "some-reasoner", max_tokens = 100, reasoning_effort = "low",
  messages = { { role = "user", content = "hi" } } })
ok(eff.include and eff.include[1] == "reasoning.encrypted_content", "an effort set means a reasoning model")

-- a reasoning item without encrypted content is an id store=false never kept
local d = api._new_responses_decoder(nil, nil)
d.feed('data: ' .. json.encode({ type = "response.output_item.done",
  item = { type = "reasoning", id = "rs_x", summary = {} } }) .. '\n\n')
d.feed('data: ' .. json.encode({ type = "response.output_text.delta", delta = "hi" }) .. '\n\n')
local m = d.finish()
ok(thinking_of(m) == nil, "no encrypted content: nothing kept to send back")

-- the other wires never see the encrypted items
local an = json.encode(api._body_for_wire("anthropic", { model = "claude-sonnet-5", max_tokens = 100, messages = conv() }))
local oa = json.encode(api._body_for_wire("openai", { model = "gpt-5.6-sol", max_tokens = 100, messages = conv() }))
ok(not an:find("ENC-9", 1, true), "anthropic: no encrypted reasoning")
ok(not oa:find("ENC-9", 1, true), "chat completions: no encrypted reasoning")

io.write(failed == 0 and ("responses_reasoning: all " .. passed .. " passed\n")
                      or ("responses_reasoning: " .. failed .. " FAILED, " .. passed .. " passed\n"))
os.exit(failed == 0 and 0 or 1)
