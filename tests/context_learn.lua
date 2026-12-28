-- tests/context_learn.lua -- a provider that refuses a request as too long
-- states its window: boggart keeps the number for the model, compacts, and
-- sends the request once more. And compact_at_tokens compacts a large window
-- early.
-- Run: boggart --eval tests/context_learn.lua
bog.store.open()
local json = require("json")
local api = bog.api

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

require("catalog").import({
  providers = { cltest = { url = "http://127.0.0.1:9", wire = "anthropic" } },
  models = {
    ["cl-model"] = { provider = "cltest", context = 1000000 },
    ["cl-other"] = { provider = "cltest", context = 1000000 },
  },
}, "test")
bog.store.kv_del("learned.context")
bog.store.kv_set("config.context", json.encode({ ["someone-elses-model"] = 5 }))
local config_before = bog.store.kv_get("config.context")

-- ---- what the refusals look like --------------------------------------------------
local function refusal(body) local w, p = api.context_refusal(body); return tostring(w) .. "/" .. tostring(p) end
for _, c in ipairs({
  { [[{"error":{"message":"prompt is too long: 230000 tokens > 200000 maximum"}}]], "200000/230000" },
  { "input length and `max_tokens` exceed context limit: 188240 + 21333 > 200000, decrease input length", "200000/188240" },
  { "This model's maximum context length is 128000 tokens. However, your messages resulted in 130000 tokens.", "128000/130000" },
  { "maximum context length is 131072 tokens. However, you requested 140000 tokens (130000 in the messages, 10000 in the completion).", "131072/130000" },
  { [[{"error":{"message":"the request exceeds the available context size, try increasing it","type":"exceed_context_size_error","n_prompt_tokens":9000,"n_ctx":8192}}]], "8192/9000" },
  { "request (9000 tokens) exceeds the available context size (8192 tokens), try increasing it", "8192/9000" },
  { "messages: roles must alternate", "nil/nil" },
}) do ck(refusal(c[1]) == c[2], c[1] .. " -> " .. refusal(c[1])) end

-- ---- the turn ---------------------------------------------------------------------
local function conv()
  local msgs = { { role = "user", content = "Fix the build." } }
  for i = 1, 12 do
    msgs[#msgs + 1] = { role = "assistant", content = { { type = "text", text = "step " .. i } } }
    msgs[#msgs + 1] = { role = "user", content = string.rep("make output line\n", 600) }
  end
  msgs[#msgs + 1] = { role = "assistant", content = { { type = "text", text = "done" } } }
  return msgs
end
-- `refuse(n)` says whether the nth request of the conversation is refused
local function turn(s, refuse)
  local calls, compactions = {}, 0
  local function mock(body)
    local last = body.messages[#body.messages]
    if body.tools == nil and json.encode(last):find("ummar", 1, true) then
      compactions = compactions + 1
      return { role = "assistant", content = { { type = "text", text = "SUMMARY" } } }, "end_turn"
    end
    calls[#calls + 1] = #json.encode(body.messages)
    if refuse(#calls) then
      api.fail(api.classify_status(400,
        [[{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 230000 tokens > 200000 maximum"}}]]))
    end
    return { role = "assistant", content = { { type = "text", text = "ok" } },
             usage = { input_tokens = 900, output_tokens = 2 } }, "end_turn"
  end
  local tool = { name = "noop", description = "x", input_schema = { type = "object" } }
  local ok, msg, stop = pcall(api.run_on, s, "go on", nil, { stream = mock, compact_route = s.model,
    system = function() return "" end, tools = function() return { tool } end })
  return { ok = ok, msg = msg, stop = stop, calls = calls, compactions = compactions }
end

do
  local s = { id = 971, model = "cl-model", messages = conv() }
  local r = turn(s, function(n) return n == 1 end)
  ck(r.ok and r.stop == "end_turn", "the turn completes after the refusal (" .. tostring(r.msg) .. ")")
  ck(#r.calls == 2, "the request is sent once more (sent " .. #r.calls .. " times)")
  ck(r.compactions >= 1, "after a compaction")
  ck((r.calls[2] or 0) < r.calls[1], "and is smaller than the refused one")
  local kept = api.learned_context()["127.0.0.1:9"]
  ck(kept and kept["cl-model"] and kept["cl-model"].window == 200000,
     "learned.context has the stated window (" .. tostring(bog.store.kv_get("learned.context")) .. ")")
  ck(bog.store.kv_get("config.context") == config_before, "config.context is unchanged")
  local n, from = api.context_window{ model = "cl-model", messages = {} }
  ck(n == 200000 and from:find("learned", 1, true), "a later session starts from it (" .. n .. ", " .. from .. ")")
  ck(api.context_limit{ model = "cl-other", messages = {} } == 1000000, "another model is unaffected")
end

-- A learned window is what one endpoint said at one time: it does not size the
-- same model elsewhere, a local server's own report beats it, and it lapses.
do
  local s = { model = "cl-model", messages = {} }
  local here = { model = "cl-model", url = "http://127.0.0.1:9/v1" }
  local function win(route) return (api.context_window(s, route)) end
  ck(win(here) == 200000, "the endpoint that stated it is sized by it (" .. win(here) .. ")")
  local there = { model = "cl-model", url = "https://other.example" }
  ck(win(there) == 1000000, "the same model at another endpoint is not (" .. win(there) .. ")")

  local local_context, base = api.local_context, auth.base_url()
  auth.set("base_url", "http://127.0.0.1:9")
  api.local_context = function() return 131072 end
  local n, from = api.context_window(s, here)
  ck(n == 131072 and from == "the local server", "a server's current window beats the learned one (" .. n .. ", " .. from .. ")")
  ck(win() == 131072, "and before the first turn")
  ck(win(there) == 1000000, "but it says nothing about another endpoint (" .. win(there) .. ")")
  api.local_context = local_context
  if base then auth.set("base_url", base) else auth.clear("base_url") end

  local time = os.time
  os.time = function(t) return t and time(t) or time() + api.LEARNED_TTL_S + 1 end
  local later = win(here)
  os.time = time
  ck(later == 1000000, "a learned window lapses (" .. later .. ")")
  bog.store.kv_set("learned.context", json.encode({ ["cl-model"] = 32768 }))
  ck(win(here) == 1000000, "an entry that names no endpoint is not used")
  bog.store.kv_set("learned.context", json.encode({ ["127.0.0.1:9"] = { ["cl-model"] = { window = 200000, at = time() } } }))
end

-- A model that refuses the second one too is not asked a third time.
do
  local r = turn({ id = 972, model = "cl-other", messages = conv() }, function() return true end)
  ck(not r.ok and api.is_error(r.msg), "a second refusal ends the turn")
  ck(#r.calls == 2, "after exactly one retry (sent " .. #r.calls .. " times)")
end

-- The user's own window for the model was too large: the session is corrected,
-- the setting is not rewritten, and it still wins for the next session.
do
  bog.store.kv_set("config.context", json.encode({ ["cl-model"] = 400000 }))
  local s = { id = 973, model = "cl-model", messages = conv() }
  local r = turn(s, function(n) return n == 1 end)
  ck(r.ok and s.context_limit == 200000, "the session uses the stated window over config.context")
  ck(api.context_limit{ model = "cl-model", messages = {} } == 400000, "config.context still overrides a learned window")
end
bog.store.kv_del("config.context")

-- ---- compact_at_tokens ---------------------------------------------------------------
do
  local tc = require("threadconfig")
  local s = { model = "cl-other", context_limit = 1000000, messages = {} }
  ck(api.compact_threshold(s) == 850000, "a 1M window compacts at 850k by itself")
  ck(tc.set_user("compact_at_tokens", "200000"), "config set accepts compact_at_tokens")
  ck(api.compact_threshold(s) == 200000, "compact_at_tokens=200000 compacts there (got " .. api.compact_threshold(s) .. ")")
  ck(api.compact_threshold{ context_limit = 100000, messages = {} } == 84000,
     "a window that compacts earlier anyway is unchanged")
  s.compact_ratio = 0.5
  ck(api.compact_threshold(s) == 500000, "a session's compact_ratio overrides it")
  ck(not tc.set_user("compact_at_tokens", "lots"), "a value that is not a count is refused")

  -- /doctor names the window, its source and the threshold
  bog.session.model, bog.session.context_limit = "cl-model", nil
  local text = bog.lifecycle.doctor()
  ck(text:find("200000 tokens  (learned from the provider), compacts at", 1, true) ~= nil,
     "doctor prints the window and its source: " .. tostring(text:match("[^\n]*context[^\n]*")))
  tc.set_user("compact_at_tokens", nil)
end
bog.store.kv_del("learned.context")

if fails == 0 then
  io.write("ok  context_learn: a stated window is learned, compacted to and retried once\n")
else
  io.write(string.format("FAIL context_learn: %d check(s) failed\n", fails))
  os.exit(1)
end
