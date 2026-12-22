-- wire.lua -- the per-wire request-body transforms (lua/api.lua). The exact
-- shape each wire sends is verified against the documented provider contracts,
-- offline, via the api._body_for_wire test hook. This is where the "400 on
-- Sonnet" class of bug is caught before it reaches a live endpoint.
local api = bog.api or require("api")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local function base(extra)
  local b = { model = "claude-sonnet-5", max_tokens = 16000,
              messages = { { role = "user", content = "hi" } }, stream = true }
  for k, v in pairs(extra or {}) do b[k] = v end
  return b
end

-- ---- Anthropic: forced tool_choice, only where the model accepts it ---------------
-- Opus 5.5, Sonnet 5.5, Fable 5.1/5.2 and Mythos 5.1/5.2 400 on {type="tool"}.
do
  local tools = { { name = "read", description = "r", input_schema = { type = "object" } } }
  local out = api._body_for_wire("anthropic", base{ tools = tools, tool_choice = { name = "read" } })
  ok(type(out.tool_choice) == "table" and out.tool_choice.type == "tool" and out.tool_choice.name == "read",
    "anthropic: Sonnet 5 still gets the forced tool")
  for _, m in ipairs{ "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-fable-5-1",
                      "claude-mythos-5-2" } do
    out = api._body_for_wire("anthropic", base{ model = m, tools = tools, tool_choice = { name = "read" } })
    ok(out.tool_choice == nil, "anthropic: no forced tool_choice for " .. m .. " (it 400s)")
    ok(api.rejects_forced_tool(m), "rejects_forced_tool(" .. m .. ")")
  end
  ok(not api.rejects_forced_tool("claude-opus-5") and not api.rejects_forced_tool(nil),
    "rejects_forced_tool: Opus 5 and no model are fine")
end
-- ---- Anthropic: effort on Haiku 5.5, not on Haiku 4.5 ------------------------------------
do
  local out = api._body_for_wire("anthropic", base{ model = "claude-haiku-5-5", reasoning_effort = "low" })
  eq(out.output_config and out.output_config.effort, "low", "anthropic: Haiku 5.5 takes effort")
  out = api._body_for_wire("anthropic", base{ model = "claude-haiku-4-5-20251001", reasoning_effort = "low" })
  ok(out.output_config == nil, "anthropic: Haiku 4.5 gets no effort (it 400s)")
end
-- ---- pricing rows for the current generation (first substring hit wins) -------------------
do
  local function price(m)
    for _, row in ipairs(api.PRICING) do if m:find(row[1], 1, true) then return row[2], row[3] end end
  end
  local i, o = price("claude-opus-5-5"); ok(i == 4.0 and o == 20.0, "pricing: Opus 5.5 is 4/20")
  i, o = price("claude-opus-5"); ok(i == 5.0 and o == 25.0, "pricing: Opus 5 is 5/25")
  i, o = price("claude-sonnet-5-5"); ok(i == 2.0 and o == 10.0, "pricing: Sonnet 5.5 is 2/10")
  i, o = price("claude-fable-5-2"); ok(i == 8.0 and o == 40.0, "pricing: Fable 5.2 is 8/40")
  i, o = price("claude-haiku-5-5"); ok(i == 0.10 and o == 0.50, "pricing: Haiku 5.5 is 0.10/0.50")
  i, o = price("claude-haiku-4-5-20251001"); ok(i == 1.0 and o == 5.0, "pricing: Haiku 4.5 is 1/5")
end

-- ---- Anthropic: effort -> output_config.effort, NEVER reasoning_effort or
-- ---- thinking.budget_tokens (both 400 on the 4.7+/5 family) -----------------
do
  local out = api._body_for_wire("anthropic", base{ reasoning_effort = "medium" })
  ok(out.reasoning_effort == nil, "anthropic: reasoning_effort (OpenAI field) is dropped")
  ok(out.thinking == nil, "anthropic: never sends thinking{} (400 on Sonnet 5)")
  ok(type(out.output_config) == "table", "anthropic: effort becomes output_config")
  eq(out.output_config.effort, "medium", "anthropic: output_config.effort carries the level")
end
do
  local out = api._body_for_wire("anthropic", base{ reasoning_effort = "minimal" })
  eq(out.output_config.effort, "low", "anthropic: 'minimal' maps to Anthropic 'low' (no minimal there)")
end
do
  local out = api._body_for_wire("anthropic", base{ reasoning_effort = "xhigh" })
  eq(out.output_config.effort, "xhigh", "anthropic: xhigh passes through")
end
do
  local out = api._body_for_wire("anthropic", base{})   -- no effort
  ok(out.output_config == nil, "anthropic: no effort -> no output_config (defaults to server high)")
end
do
  -- effort only for a Claude model, not a local anthropic-wire server (ds4)
  local out = api._body_for_wire("anthropic",
    { model = "deepseek-v4-flash", max_tokens = 8000, reasoning_effort = "high",
      messages = { { role = "user", content = "hi" } } })
  ok(out.output_config == nil, "anthropic: output_config not sent to a non-Claude model")
  ok(out.reasoning_effort == nil, "anthropic: reasoning_effort still stripped for non-Claude too")
end

-- ---- Anthropic: signature-less thinking blocks are dropped, signed kept -----
do
  local msgs = {
    { role = "user", content = "write" },
    { role = "assistant", content = {
        { type = "thinking", thinking = "from gpt-oss, no sig" },   -- cross-model: drop
        { type = "text", text = "ok" },
    } },
    { role = "user", content = "more" },
    { role = "assistant", content = {
        { type = "thinking", thinking = "real anthropic", signature = "abc123" }, -- keep
        { type = "text", text = "done" },
    } },
  }
  local out = api._body_for_wire("anthropic", base{ messages = msgs })
  eq(#out.messages[2].content, 1, "anthropic: signature-less thinking block dropped")
  eq(out.messages[2].content[1].type, "text", "anthropic: the text block survives the drop")
  eq(#out.messages[4].content, 2, "anthropic: a SIGNED thinking block is kept")
  eq(out.messages[4].content[1].signature, "abc123", "anthropic: the kept thinking keeps its signature")
end
do
  -- an assistant turn whose ONLY block was a bad thinking block must not go empty
  local msgs = { { role = "user", content = "x" },
    { role = "assistant", content = { { type = "thinking", thinking = "orphan" } } } }
  local out = api._body_for_wire("anthropic", base{ messages = msgs })
  ok(#out.messages[2].content >= 1, "anthropic: a stripped-to-empty assistant turn gets a placeholder (no empty-content 400)")
end

-- ---- OpenAI / Responses: reasoning_effort passes; xhigh/max clamp to high ----
do
  local out = api._body_for_wire("openai", { model = "gpt-oss-120b", max_tokens = 100,
    messages = { { role = "user", content = "hi" } }, reasoning_effort = "medium" })
  eq(out.reasoning_effort, "medium", "openai: reasoning_effort passes through")
end
do
  local out = api._body_for_wire("openai", { model = "gpt-oss-120b", max_tokens = 100,
    messages = { { role = "user", content = "hi" } }, reasoning_effort = "xhigh" })
  eq(out.reasoning_effort, "high", "openai: xhigh clamps to high (OpenAI has no xhigh)")
  ok(out.output_config == nil, "openai: no Anthropic output_config leaks onto the OpenAI wire")
end
do
  local out = api._body_for_wire("responses", { model = "gpt-5.6-sol", max_tokens = 100,
    messages = { { role = "user", content = "hi" } }, reasoning_effort = "max" })
  ok(type(out.reasoning) == "table" and out.reasoning.effort == "high", "responses: max clamps to high under reasoning.effort")
end

-- ---- prompt caching: cache_control only on a real Claude body ---------------
do
  local out = api._body_for_wire("anthropic", base{})
  ok(type(out.cache_control) == "table" and out.cache_control.type == "ephemeral",
     "anthropic: a Claude body carries top-level ephemeral cache_control")
end
do
  local out = api._body_for_wire("anthropic",
    { model = "deepseek-v4-flash", max_tokens = 8000,
      messages = { { role = "user", content = "hi" } } })
  ok(out.cache_control == nil, "anthropic: a non-Claude (ds4) body has NO cache_control (ds4 ignores it)")
end
do
  local o = api._body_for_wire("openai", { model = "gpt-oss-120b", max_tokens = 100,
    messages = { { role = "user", content = "hi" } } })
  local r = api._body_for_wire("responses", { model = "gpt-5.6-sol", max_tokens = 100,
    messages = { { role = "user", content = "hi" } } })
  ok(o.cache_control == nil and r.cache_control == nil, "openai/responses bodies never carry cache_control")
end

-- ---- prompt caching beyond Claude ids (BBENCH-33) ---------------------------
-- A provider the catalog flags cache_control = true gets it for any model; an
-- unflagged one keeps the Claude-only rule; false withholds it even from Claude.
do
  local kimi = { model = "kimi-k2", max_tokens = 100, messages = { { role = "user", content = "hi" } } }
  local flagged = api._body_for_wire("anthropic", kimi, { wire = "anthropic", cache_control = true })
  ok(type(flagged.cache_control) == "table" and flagged.cache_control.type == "ephemeral",
     "anthropic: a flagged provider's kimi-k2 gets cache_control")
  local unflagged = api._body_for_wire("anthropic", kimi, { wire = "anthropic" })
  ok(unflagged.cache_control == nil, "anthropic: an unflagged provider's kimi-k2 does not")
  local off = api._body_for_wire("anthropic", base{}, { wire = "anthropic", cache_control = false })
  ok(off.cache_control == nil, "anthropic: cache_control = false withholds it from a Claude model too")
end
-- The flag travels catalog -> route: a catalogued provider's column reaches the
-- route a model id resolves to.
if bog.store and bog.store.open then
  pcall(bog.store.open)
  local catalog = require("catalog")
  catalog.import({
    providers = { ["wire-cache"] = { url = "https://cache.example.test/anthropic", wire = "anthropic",
                                     cache_control = true },
                  ["wire-nocache"] = { url = "https://nocache.example.test/anthropic", wire = "anthropic" } },
    models = { ["wire-kimi-k2"] = { provider = "wire-cache" }, ["wire-other"] = { provider = "wire-nocache" } },
  }, "test")
  local d = catalog.destination("wire-kimi-k2")
  eq(d and d.cache_control, true, "catalog: a provider's cache_control reaches its destination")
  local d2 = catalog.destination("wire-other")
  eq(d2 and d2.cache_control, nil, "catalog: an unflagged provider's destination has none")
  local seedp = catalog.provider("anthropic")
  if seedp then eq(seedp.cache_control, true, "catalog: the seeded anthropic provider is flagged") end
end

-- ---- Responses: prompt_cache_key per session, system prompt and toolset ------
do
  local tools = { { name = "read", description = "r", input_schema = { type = "object" } } }
  local function body(sys, t)
    return { model = "gpt-5.6-sol", max_tokens = 100, system = sys, tools = t,
             messages = { { role = "user", content = "hi" } } }
  end
  local k1 = api.prompt_cache_key(body("sys", tools), 101)
  local k1b = api.prompt_cache_key(body("sys", tools), 101)
  local k2 = api.prompt_cache_key(body("sys", tools), 102)
  local tools2 = { tools[1], { name = "write", description = "w", input_schema = { type = "object" } } }
  local k3 = api.prompt_cache_key(body("sys", tools2), 101)
  local k4 = api.prompt_cache_key(body("other system", tools), 101)
  ok(type(k1) == "string" and #k1 > 0 and #k1 <= 64, "responses: a prompt_cache_key of a sane length")
  eq(k1, k1b, "responses: the key is stable within a session")
  ok(k1 ~= k2, "responses: different sessions get different keys")
  ok(k1 ~= k3, "responses: a different toolset gets a different key")
  ok(k1 ~= k4, "responses: a different system prompt gets a different key")
  local out = api._body_for_wire("responses", body("sys", tools))
  ok(type(out.prompt_cache_key) == "string" and out.prompt_cache_key ~= "",
     "responses: the body carries prompt_cache_key")
  local oai = api._body_for_wire("openai", body("sys", tools))
  ok(oai.prompt_cache_key == nil, "openai chat: no prompt_cache_key there")
end

-- ---- cost math: cache read @0.1x, write @1.25x, fresh input @1x --------------
-- M.cost returns nil for a local endpoint, so stub status() to a cloud Claude.
do
  local real = api.status
  api.status = function() return { is_local = false, model = "claude-sonnet-5" } end
  local function cost_of(u) return api.cost({ model = "claude-sonnet-5", usage = u }) end
  local base_c = cost_of({ input = 1000000, output = 0, cached = 0, cache_write = 0 })
  ok(base_c and base_c > 0, "cost: fresh input is priced")
  ok(math.abs(cost_of({ cached = 1000000 }) / base_c - api.CACHE_READ_RATIO) < 1e-9,
     "cost: cache-read tokens priced at 0.1x fresh input")
  ok(math.abs(cost_of({ cache_write = 1000000 }) / base_c - api.CACHE_WRITE_RATIO) < 1e-9,
     "cost: cache-write tokens priced at 1.25x fresh input")
  api.status = real
end

-- ---- Anthropic: tool input_schema is sanitised to valid draft-2020-12 -------
-- One invalid tool schema (an MCP server or a model-authored tool) 400s the
-- WHOLE request. The wire must normalise every schema so it cannot.
do
  local tools = {
    { name = "good", description = "d",
      input_schema = { type = "object", properties = { x = { type = "string" } } } },
    -- a draft-07 $schema URI, a draft-04 boolean exclusiveMinimum, an array with
    -- no items, a property given as a bare type string, and a non-object top.
    { name = "bad", description = "d", input_schema = {
        ["$schema"] = "http://json-schema.org/draft-07/schema#",
        type = "string",  -- not an object at the top
        properties = {
          n = { type = "integer", exclusiveMinimum = true },
          tags = { type = "array" },        -- no items
          note = "string",                   -- bare type, not a schema object
        },
        definitions = { Foo = { type = "object" } },
      } },
  }
  local out = api._body_for_wire("anthropic", base{ tools = tools })
  local by = {}
  for _, t in ipairs(out.tools) do by[t.name] = t end

  eq(by.good.input_schema.type, "object", "anthropic: a valid schema is preserved")
  eq(by.good.input_schema.properties.x.type, "string", "anthropic: valid nested property kept")

  local s = by.bad.input_schema
  eq(s.type, "object", "anthropic: a non-object top-level schema is forced to object")
  eq(s["$schema"], nil, "anthropic: a foreign $schema URI is stripped")
  eq(s.properties.n.exclusiveMinimum, nil, "anthropic: draft-04 boolean exclusiveMinimum is dropped")
  eq(s.properties.tags.items and s.properties.tags.items.type, "string",
     "anthropic: an array without items gets a permissive items")
  eq(type(s.properties.note), "table", "anthropic: a bare-string property becomes a schema object")
  eq(s.properties.note.type, "string", "anthropic: the bare-string property keeps its type")
  eq(s.definitions, nil, "anthropic: draft-07 'definitions' is migrated")
  ok(type(s["$defs"]) == "table", "anthropic: ...to '$defs'")

  -- The OpenAI/responses wires normalise via `parameters`, not `input_schema`.
  local oai = api._body_for_wire("openai", base{ tools = tools, reasoning_effort = "low" })
  ok(type(oai.tools[1]["function"].parameters) == "table", "openai: tools still carry parameters")
end

-- ---- server-side web search (/websearch anthropic) ---------------------------------------
-- A Claude model on the Anthropic wire gets the server tool in place of the
-- client web_search; its server blocks go back exactly as they came, and only
-- beside the tool. Everywhere else they become text.
do
  local client_ws = { name = "web_search", description = "search",
                      input_schema = { type = "object", properties = { query = { type = "string" } } } }
  local read = { name = "read", description = "r", input_schema = { type = "object" } }
  local hist = {
    { role = "user", content = "find the docs" },
    { role = "assistant", content = {
      { type = "server_tool_use", id = "srvtoolu_1", name = "web_search", input = { query = "boggart docs" } },
      { type = "web_search_tool_result", tool_use_id = "srvtoolu_1", content = {
        { type = "web_search_result", title = "Boggart docs", url = "https://docs.example.test/",
          encrypted_content = "ENC-1" } } },
      { type = "text", text = "Found it." } } },
    { role = "user", content = "thanks" },
  }
  local function find_tool(tools, name)
    for _, t in ipairs(tools or {}) do if t.name == name then return t end end
  end
  local on = { wire = "anthropic", server_search = true }
  local out = api._body_for_wire("anthropic", base{ tools = { read, client_ws }, messages = hist }, on)
  local ws = find_tool(out.tools, "web_search")
  eq(ws and ws.type, "web_search_20250305", "anthropic: a Claude model gets the server web_search tool")
  ok(ws and ws.input_schema == nil and ws.description == nil, "anthropic: the server tool carries no client schema")
  ok(find_tool(out.tools, "read").input_schema ~= nil, "anthropic: other tools keep their schema")
  local blocks = out.messages[2].content
  eq(blocks[1].type, "server_tool_use", "anthropic: the server call goes back as it came")
  eq(blocks[2].type, "web_search_tool_result", "anthropic: so does its result")
  eq(blocks[2].content[1].encrypted_content, "ENC-1", "anthropic: with its encrypted_content intact")

  -- a non-Claude model on the same wire keeps the client tool, and the blocks are text
  out = api._body_for_wire("anthropic", base{ model = "deepseek-v4", tools = { client_ws }, messages = hist }, on)
  ws = find_tool(out.tools, "web_search")
  ok(ws and ws.type == nil and ws.input_schema ~= nil, "anthropic: a non-Claude model keeps the client web_search")
  eq(out.messages[2].content[1].type, "text", "anthropic: ...and gets the server call as text")
  ok(out.messages[2].content[2].text:find("https://docs.example.test/", 1, true) ~= nil,
     "anthropic: ...and the results as text, URLs kept")

  -- search provider not anthropic: no server tool, blocks flattened
  out = api._body_for_wire("anthropic", base{ tools = { client_ws }, messages = hist },
                           { wire = "anthropic", server_search = false })
  ok(find_tool(out.tools, "web_search").type == nil, "anthropic: provider off -> the client tool")
  eq(out.messages[2].content[1].type, "text", "anthropic: provider off -> server blocks are text")
  ok(hist[2].content[1].type == "server_tool_use", "anthropic: the transcript itself is untouched")

  -- the other wires: text, nothing lost
  local oai = api._body_for_wire("openai", base{ messages = hist }, on)
  local amsg
  for _, m in ipairs(oai.messages) do if m.role == "assistant" then amsg = m end end
  ok(amsg and amsg.content:find("Boggart docs", 1, true) and amsg.content:find("Found it.", 1, true),
     "openai: server search results ride as assistant text")
  local rsp = api._body_for_wire("responses", base{ messages = hist }, on)
  ok(require("json").encode(rsp.input):find("docs.example.test", 1, true) ~= nil,
     "responses: server search results ride as text")
end

io.write(failed == 0 and ("wire: all " .. passed .. " passed\n")
                      or ("wire: " .. failed .. " FAILED, " .. passed .. " passed\n"))
os.exit(failed == 0 and 0 or 1)
