-- mcp_client_requests.lua -- the MCP client's own capabilities (BSWARM-80):
-- roots, sampling and elicitation, declared and answered, against the mock
-- stdio server (tests/mock_mcp.py --ask), which sends each request in the
-- middle of a tools/call and echoes back the answer it got.
--
--   declared     initialize carries roots, sampling and elicitation, and so
--                does every request of the stateless generation; a spec that
--                asks for none gets none
--   which model  modelPreferences choose, and only among what the user has set up
--   round trips  the stateless generation's input_required results: answered,
--                and the request sent again with the answers
--   roots        roots/list answers with the project directory
--   sampling     a model call behind the approval: allowed in auto mode or by
--                a person, refused headless (-1, the spec's "user rejected")
--   elicitation  reaches the person (M.ui.elicit) or is declined headless --
--                answered either way, never left to hang the call
--   between calls  what a server asks with nobody waiting on it is answered
--                by a background actor, up to a limit
--   over http    the same in the middle of a POST answered with a stream
--   no handler   the C client refuses a request nobody handles (-32601)
--                rather than leaving the server waiting; ping always answers
local json = require("json")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_mcp_client_requests"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local H = bog.mcphost
local perm = require("perm")

local function first(path, method)
  local fh = io.open(path, "r")
  if not fh then return nil end
  for line in fh:lines() do
    local okj, m = pcall(json.decode, line)
    if okj and type(m) == "table" and m.method == method then fh:close(); return m end
  end
  fh:close()
  return nil
end

-- The answers the mock got, from the echo tool's result. Called on the
-- connection itself: the tool's own approval is not what is under test.
local function answers(server)
  local res, err = H.conns[server]:call("echo", '{"text":"x"}')
  if not res then return {}, err end
  local okr, r = pcall(json.decode, res)
  local out = okr and type(r) == "table" and r.content and r.content[1].text or res
  local okj, t = pcall(json.decode, out)
  if not okj or type(t) ~= "table" then return {}, out end
  return t, out
end

-- ---- what the client declares ----
do
  local tr = bog.userdir .. "/v1.jsonl"
  ok(H.add{ name = "decl", command = "python3", args = { "tests/mock_mcp.py", "--trace", tr } }, "v1 connects")
  local caps = ((first(tr, "initialize") or {}).params or {}).capabilities or {}
  ok(type(caps.roots) == "table", "initialize declares roots")
  ok(type(caps.sampling) == "table", "initialize declares sampling")
  ok(type(caps.elicitation) == "table", "initialize declares elicitation")

  local tr2 = bog.userdir .. "/v2.jsonl"
  ok(H.add{ name = "decl2", command = "python3", args = { "tests/mock_mcp.py", "--era", "v2", "--trace", tr2 } },
    "v2 connects")
  local meta = ((first(tr2, "tools/list") or {}).params or {})._meta or {}
  local mc = meta["io.modelcontextprotocol/clientCapabilities"] or {}
  ok(type(mc.roots) == "table" and next(mc.roots) == nil, "a v2 request's _meta declares roots")
  ok(type(mc.sampling) == "table", "and sampling")
  ok(type(mc.elicitation) == "table", "and elicitation")

  local tr3 = bog.userdir .. "/none.jsonl"
  ok(H.add{ name = "bare", command = "python3", args = { "tests/mock_mcp.py", "--trace", tr3 },
    client_caps = {} }, "a spec may declare nothing")
  local none = ((first(tr3, "initialize") or {}).params or {}).capabilities or {}
  ok(next(none) == nil, "and then nothing is declared")
end

-- ---- roots and ping ----
do
  ok(H.add{ name = "rooted", command = "python3", args = { "tests/mock_mcp.py", "--ask", "roots,ping" } },
    "a server that asks for roots connects")
  local a, raw = answers("rooted")
  local root = ((a.roots or {}).roots or {})[1] or {}
  eq(root.uri, "file://" .. sys.cwd(), "roots/list answers with the project directory (" .. tostring(raw) .. ")")
  ok(type(a.ping) == "table" and a.ping.error == nil, "ping is answered")
end

-- ---- a server that never stops asking ----
do
  ok(H.add{ name = "greedy", command = "python3",
    args = { "tests/mock_mcp.py", "--ask", string.rep("roots,", 33) .. "ping" } }, "connects")
  local a, raw = answers("greedy")
  eq(((a.roots or {}).error or {}).code, -1, "the 33rd request within one call is refused (" .. tostring(raw) .. ")")
end

-- ---- sampling: behind the approval ----
do
  ok(H.add{ name = "sampler", command = "python3", args = { "tests/mock_mcp.py", "--ask", "sampling" } },
    "a server that asks for sampling connects")
  local sent
  local real_impl = H.sample_impl
  H.sample_impl = function(body, route)
    sent = body
    return "4", "test-model"
  end
  local st = perm.state()
  local mode0, ni0 = st.mode, bog.perm_noninteractive

  st.mode = "auto"
  local a, raw = answers("sampler")
  local s = a.sampling or {}
  eq(type(s.content) == "table" and s.content.text, "4", "auto mode: the model's answer goes back (" .. tostring(raw) .. ")")
  eq(s.role, "assistant", "as the assistant's message")
  eq(s.model, "test-model", "naming the model")
  eq(sent and sent.system, "Answer briefly.", "the server's system prompt is used")
  eq(sent and sent.messages[1].content[1].text, "What is 2+2?", "and its messages, as content blocks")
  eq(sent and sent.max_tokens, 50, "and its maxTokens")

  -- Inside a coroutine the model call yields (it is an HTTP request under the
  -- scheduler). The handler runs under a continuation, so that yield suspends
  -- the wait instead of failing as a yield across the C boundary.
  H.sample_impl = function()
    coroutine.yield("model-io")
    return "5", "test-model"
  end
  local co = coroutine.create(function() return answers("sampler") end)
  local model_yields, done, cerr = 0, nil, nil
  for _ = 1, 2000 do
    local okc, y = coroutine.resume(co)
    if not okc then cerr = y; break end
    if coroutine.status(co) == "dead" then done = y; break end
    if y == "model-io" then model_yields = model_yields + 1 end
    mcp.pump(5)
  end
  ok(cerr == nil, "a yielding handler does not break the call (" .. tostring(cerr) .. ")")
  eq(model_yields, 1, "the model call's yield reached the scheduler")
  eq(type(done) == "table" and ((done.sampling or {}).content or {}).text, "5", "and its answer still went back")
  H.sample_impl = function(body, route)
    sent = body
    return "4", "test-model"
  end

  st.mode = "smart"
  bog.perm_noninteractive = true
  sent = nil
  local real_hd = os.getenv("BOGGART_HEADLESS_POLICY")
  a, raw = answers("sampler")
  s = a.sampling or {}
  ok(sent == nil, "headless: no model call is made")
  eq(type(s.error) == "table" and s.error.code, -1, "headless: refused as user-rejected (" .. tostring(raw) .. ")")
  ok(real_hd == nil or real_hd ~= "allow", "(the test's environment has no allow policy)")

  bog.perm_noninteractive = false
  local asked
  H.ui.confirm = function(server, summary) asked = summary; return false end
  a = answers("sampler")
  ok(asked and asked:find("sampler", 1, true) and asked:find("What is 2+2?", 1, true),
    "interactive: the person sees who asks and what")
  eq(type(a.sampling) == "table" and type(a.sampling.error) == "table" and a.sampling.error.code, -1,
    "a person's no is a refusal")
  -- the ask is one of perm's, and what is shown cannot drive a terminal
  local rec, listed
  H.ui.confirm = function(_, summary, r)
    asked, rec, listed = summary, r, perm.pending_list()
    return false
  end
  local _, serr, code = H.sample("sampler", { maxTokens = 9e9, systemPrompt = "be\7 kind", messages = {
    { role = "user", content = { type = "text", text = "\27[2Jhi\226\128\174 there\nand more" } } } })
  ok(code == -1 and tostring(serr):find("declined", 1, true), "declined (" .. tostring(serr) .. ")")
  ok(#listed == 1 and rec and listed[1].request_id == rec.request_id and listed[1].tool == "mcp_sampling",
    "the ask is listed with the others while it waits")
  eq(#perm.pending_list(), 0, "and settled after")
  ok(not asked:find("[%c]") and not asked:find("\226\128\174", 1, true) and asked:find("hi? there and more", 1, true),
    "the summary is clean (" .. asked .. ")")
  ok(asked:find("up to 4096 tokens", 1, true), "and says how much it may cost")
  ok(rec and rec.detail:find("system: be? kind\nuser: ?[2Jhi? there\nand more", 1, true),
    "all that would be sent is there to read (" .. tostring(rec and rec.detail) .. ")")
  H.ui.confirm = function() return true end
  a = answers("sampler")
  eq(((a.sampling or {}).content or {}).text, "4", "a person's yes runs it")

  H.ui.confirm = nil
  H.sample_impl = real_impl
  st.mode, bog.perm_noninteractive = mode0, ni0
end

-- ---- which model a sampling request gets ----
do
  local route, presets, catalog = require("route"), require("presets"), require("catalog")
  catalog.seed_if_empty()
  local has0, base0, saved0, st = auth.has_key, auth.base_url, presets.load(), perm.state()
  local impl0, sroute0, smodel0, mode0 = H.sample_impl, bog.session.route, bog.session.model, st.mode
  local ni0 = bog.perm_noninteractive
  local keys, base = {}, nil
  auth.has_key = function(slot) return keys[slot or "anthropic"] == true end
  auth.base_url = function() return base end
  presets.save{ mine = { url = "http://127.0.0.1:9", wire = "openai", model = "house-model-7b" },
    cloudy = { url = "https://api.x.ai/v1", wire = "openai", model = "grok-private" } }
  bog.session.route, bog.session.model = "mine", "house-model-7b"
  -- somebody says yes to each: what may be used unasked is further down
  st.mode, bog.perm_noninteractive = "smart", false
  local function yes() return true end
  H.ui.confirm = yes
  local went
  H.sample_impl = function(body, r) went = r; return "ok", r.model end
  local function sample(prefs, content)
    went, st.recent = nil, nil
    local r, why = H.sample("sampler", { maxTokens = 5, modelPreferences = prefs,
      messages = { { role = "user", content = content or { type = "text", text = "x" } } } })
    return r and r.model or why
  end
  local function hint(...)
    local l = {}
    for i, n in ipairs{ ... } do l[i] = { name = n } end
    return { hints = l }
  end

  eq(sample(nil), "house-model-7b", "no preference: the session's model")
  eq(sample(hint("claude")), "house-model-7b", "a catalogued model with no key is not used")
  eq(sample(hint("grok")), "house-model-7b", "nor a preset for a vendor with no key")
  keys.anthropic = true
  local opus = sample(hint("claude-opus-5-5"))
  eq(opus, "claude-opus-5-5", "a hint names one the user has a key for")
  ok(went and went.url:find("api.anthropic.com", 1, true) and went.key_slot == "anthropic", "which goes to its own endpoint")
  ok(sample(hint("CLAUDE-3-SONNET-20240229")):find("^claude%-sonnet"), "a model that has been replaced finds its family")
  ok(sample(hint("gemini-pro", "sonnet", "opus")):find("sonnet"), "hints are taken in order, past one nothing fits")
  eq(sample(hint("house")), "house-model-7b", "a hint can be the session's own")
  eq(sample(hint("grok")), "house-model-7b", "another vendor's key does not set this one up")
  local h = hint("claude")
  eq(sample(h), "claude-haiku-5-5", "several fit and nothing else is said: the cheapest")
  h.intelligencePriority, h.costPriority = 0.9, 0.2
  eq(sample(h), "claude-fable-5-2", "intelligence first: the dearest")
  h.intelligencePriority, h.speedPriority = 0.1, 0.8
  eq(sample(h), "claude-haiku-5-5", "cost or speed first: the cheapest")
  bog.session.route, bog.session.model = nil, "claude-sonnet-5-5"
  eq(sample(hint("claude")), "claude-sonnet-5-5", "the session's own when it fits")
  bog.session.route, bog.session.model = "mine", "house-model-7b"

  -- priorities with no hint do not go shopping
  eq(sample{ costPriority = 1 }, "house-model-7b", "cost alone: the session's model")
  eq(sample{ intelligencePriority = 1 }, "house-model-7b", "intelligence alone: the same")
  presets.set("cheap", { url = "http://127.0.0.1:9", wire = "openai", model = "house-small" })
  presets.set("strong", { url = "http://127.0.0.1:9", wire = "openai", model = "house-large" })
  eq(sample{ speedPriority = 1 }, "house-small", "unless the user has named a cheap one")
  eq(sample{ intelligencePriority = 1, costPriority = 0.5 }, "house-large", "or a strong one")

  -- a configured endpoint is where requests go
  base = "http://127.0.0.1:9"
  eq(sample(hint("claude")), "house-model-7b", "with an endpoint configured the catalogue is not used")
  base = "https://api.anthropic.com"
  eq(sample(hint("opus-5-5")), "claude-opus-5-5", "except the models of that vendor")
  base = nil

  H.sample_impl = function(body, r) went = body; return "ok", r.model end
  H.sample("sampler", { maxTokens = -3.5, messages = { { role = "user", content = { type = "text", text = "x" } } } })
  eq(went and went.max_tokens, 1, "a maxTokens that is not a count is made one")
  H.sample_impl = function(body, r) went = r; return "ok", r.model end

  local pic = { type = "image", data = "AAAA", mimeType = "image/png" }
  presets.set("blind", { url = "http://127.0.0.1:9", wire = "openai", model = "blind-model" })
  eq(sample(hint("blind"), pic), "house-model-7b", "a picture does not go to a model not known to see")
  eq(sample(hint("opus-5-5"), pic), "claude-opus-5-5", "and does to one that is")

  -- odd shapes are no preference
  for _, odd in ipairs{ "x", { hints = "claude" }, { hints = { 1, {}, { name = 5 }, { name = "" }, { name = "%" } } },
      { costPriority = "much", intelligencePriority = {} }, { costPriority = -4 } } do
    eq(sample(odd), "house-model-7b", "no preference in " .. json.encode(odd))
  end

  -- with nobody asked, nothing dearer than the session's model
  catalog.import({ models = {
    ["lopsided-model"] = { provider = "anthropic", input_price = 0.5, output_price = 50 },
    ["varies-model"] = { provider = "anthropic", input_price = -1e6, output_price = -1e6 } } }, "user")
  presets.set("mystery", { url = "https://models.example", wire = "openai", model = "mystery-model" })
  bog.session.route, bog.session.model = nil, "claude-sonnet-5-5"
  local SESSION = "claude-sonnet-5-5"
  local asks = 0
  H.ui.confirm = function() asks = asks + 1; return true end
  eq(sample(hint("claude-opus-5-5")), "claude-opus-5-5", "dearer, and a person said yes: used")
  eq(sample(hint("mystery")), "mystery-model", "so is one whose price is not known")
  eq(asks, 2, "each was asked about")
  local function unasked(how)
    eq(sample(hint("claude-opus-5-5")), SESSION, how .. ": a dearer model is not used")
    ok(went and went.model == SESSION, how .. ": the request went to the session's")
    eq(sample(hint("claude-haiku-5-5")), "claude-haiku-5-5", how .. ": a cheaper one is")
    eq(sample(hint("lopsided")), SESSION, how .. ": nor one with cheaper input and dearer output")
    eq(sample(hint("mystery")), SESSION, how .. ": nor one whose price is not known")
    eq(sample(hint("varies")), SESSION, how .. ": nor one whose price varies")
  end
  asks = 0
  st.mode = "auto"
  unasked("auto mode")
  bog.session.route = "mystery"
  eq(sample(hint("claude-haiku-5-5")), "mystery-model", "the session's price not known: the session's model")
  bog.session.route = nil
  st.mode = "smart"
  local policy0 = st.tool_policy
  st.tool_policy = { mcp_sampling = "allow" }
  unasked("a tool policy")
  st.tool_policy = policy0
  local headless0 = st.headless
  st.headless, bog.perm_noninteractive = "allow", true
  unasked("the headless policy")
  st.headless, bog.perm_noninteractive = headless0, false
  eq(asks, 0, "and nobody was asked in any of those")
  -- a question the mode answered while it waited was not answered by a person
  H.ui.confirm = function(_, _, r) r.decision, r.approval = "approve", { kind = "policy" }; return true end
  unasked("a mode changed while it waited")
  bog.session.route, bog.session.model = "mine", "house-model-7b"

  -- and the person is told which
  local said
  H.ui.confirm = function(_, s) said = s; return false end
  sample(hint("claude-opus-5-5"))
  ok(said and said:find("on claude-opus-5-5 @ api.anthropic.com", 1, true), "the ask names the model (" .. tostring(said) .. ")")
  ok(went == nil, "and a no sends nothing")

  H.ui.confirm, bog.perm_noninteractive = nil, ni0
  auth.has_key, auth.base_url, H.sample_impl, st.mode = has0, base0, impl0, mode0
  bog.session.route, bog.session.model = sroute0, smodel0
  presets.save(saved0)
end

-- ---- elicitation: a person or a decline ----
do
  ok(H.add{ name = "asker", command = "python3", args = { "tests/mock_mcp.py", "--ask", "elicitation" } },
    "a server that elicits connects")
  local ni0 = bog.perm_noninteractive

  bog.perm_noninteractive = true
  H.ui.elicit = function() error("must not be asked headless") end
  local a, raw = answers("asker")
  eq((a.elicitation or {}).action, "decline", "headless: declined, not hung (" .. tostring(raw) .. ")")

  bog.perm_noninteractive = false
  local seen
  H.ui.elicit = function(server, p) seen = p.message; return { name = "Ada", extra = "dropped" } end
  a = answers("asker")
  eq(seen, "Who are you?", "interactive: the person sees the server's message")
  eq((a.elicitation or {}).action, "accept", "and their answer is accepted")
  eq(((a.elicitation or {}).content or {}).name, "Ada", "with the field they gave")
  ok(((a.elicitation or {}).content or {}).extra == nil, "and only the fields the schema asked for")

  H.ui.elicit = function() return {} end
  a = answers("asker")
  eq((a.elicitation or {}).action, "decline", "a required field left empty declines the form")
  H.ui.elicit = function() return "cancel" end
  a = answers("asker")
  eq((a.elicitation or {}).action, "cancel", "a person who backs out cancels")

  -- a form is made into fields to show, and what comes back is checked
  local form
  local function ask(schema, reply)
    form = nil
    H.ui.elicit = function(_, f) form = f; return reply end
    return H.elicit("asker", { message = "Pick\27[31m", requestedSchema = schema })
  end
  local S = { type = "object", required = { "mail", "size" }, properties = {
    mail = { type = "string", format = "email", title = "Your\7 address" },
    size = { type = "string", oneOf = { { const = "s", title = "Small" }, { const = "l", title = "Large" } } },
    n = { type = "integer", minimum = 1, maximum = 8, default = 2 },
    day = { type = "string", format = "date", default = "2026-02-30" },
    tags = { type = "array", maxItems = 2, items = { type = "string", enum = { "x", "y", "z" } } },
    note = { type = "string", maxLength = 3 }, yes = { type = "boolean" } } }
  local r = ask(S, { mail = "a@b.example", size = "Large", n = "3", tags = "z, x", yes = "no", note = "" })
  eq(json.encode({ form.message, form.fields[2].label }), '["Pick?[31m","Your? address"]', "its text is clean")
  eq(form.fields[3].default, 2, "a default is offered")
  ok(form.fields[1].default == nil, "one that is not valid is not")
  eq(r.action, "accept", "answers as typed are taken")
  local c = r.content or {}
  eq(json.encode({ c.mail, c.size, c.n, c.yes, c.tags or 0 }), '["a@b.example","l",3,false,["z","x"]]', "as the types asked for")
  ok(c.note == nil and c.day == nil, "and what was left blank is left out")
  for _, wrong in ipairs{ { "mail", "nobody" }, { "size", "Huge" }, { "n", 9 }, { "n", 2.5 }, { "n", "1e999" },
      { "day", "2026-13-01" }, { "tags", { "x", "y", "z" } }, { "note", "four" }, { "yes", "maybe" } } do
    local v = { mail = "a@b.example", size = "s" }
    v[wrong[1]] = wrong[2]
    eq(ask(S, v).action, "decline", wrong[1] .. " = " .. json.encode(wrong[2]) .. " is not sent")
  end
  eq(ask({ type = "object", properties = {} }, {}).action, "accept", "a form with no fields is a yes")
  -- one that cannot be shown whole is not shown
  local many = {}
  for i = 1, 33 do many["f" .. i] = { type = "string" } end
  for what, schema in pairs{ ["33 fields"] = { properties = many },
      ["a nested object"] = { properties = { o = { type = "object" } } },
      ["an undescribed field it requires"] = { properties = {}, required = { "ghost" } },
      ["an empty choice"] = { properties = { o = { type = "string", enum = {} } } } } do
    eq(ask(schema, {}).action, "decline", what .. ": declined")
    ok(form == nil, what .. ": nobody is asked")
  end

  H.ui.elicit = nil
  bog.perm_noninteractive = ni0
end

-- ---- a server that asks while nobody waits on it ----
-- The answers are read from the mock's trace: nothing here calls the server
-- again, or H.poll(), so only the event loop and the scheduler can answer.
do
  local sched = require("sched")
  local tr
  local function start(name, kinds)
    tr = bog.userdir .. "/" .. name .. ".jsonl"
    ok(H.add{ name = name, command = "python3",
      args = { "tests/mock_mcp.py", "--ask-after", kinds, "--trace", tr } }, name .. " connects")
    ok(H.conns[name]:call("echo", '{"text":"x"}'), "its tool answers first")
  end
  -- turn the loop as a front end does, until `done` says so
  local function turn(done)
    local by = os.time() + 30
    local tick = uv.new_timer()
    tick:start(20, 20, function() end)
    while not done() and os.time() < by do
      uv.run("once")
      sched.resume_ready()
    end
    tick:close()
  end
  -- the client's answers so far: how many, and the last for each id
  local function traced()
    local out, count = {}, 0
    for line in io.lines(tr) do
      local okj, m = pcall(json.decode, line)
      if okj and type(m) == "table" and not m.method and m.id then
        out[m.id], count = m, count + 1
      end
    end
    return count, out
  end
  local ni0, max0, asked = bog.perm_noninteractive, H.IDLE_ASKS, {}
  bog.perm_noninteractive = false
  H.ui.elicit = function(server)
    asked[#asked + 1] = { server = server, actor = sched.by_id[sched.current()] }
    return { name = "Ada" }
  end

  start("later", "roots,elicitation,ping")
  turn(function() return traced() >= 3 end)
  local n, a = traced()
  eq(n, 3, "all three are answered with no further call or model request")
  eq(((((a["after-1"] or {}).result or {}).roots or {})[1] or {}).uri, "file://" .. sys.cwd(), "roots/list as in a call")
  eq((((a["after-2"] or {}).result or {}).content or {}).name, "Ada", "the person's answer went back")
  ok((a["after-3"] or {}).result, "ping too")
  eq((asked[1] or {}).server, "later", "the person is told which server asks")
  ok(((asked[1] or {}).actor or {}).background, "from a background actor, not in a turn")

  -- untended, a server gets so many answers that cost something and no more
  asked, H.IDLE_ASKS = {}, 2
  start("needy", "elicitation,elicitation,elicitation,elicitation,roots")
  turn(function() return traced() >= 5 end)
  n, a = traced()
  eq(n, 5, "every request is answered")
  eq(#asked, 2, "two reach the person")
  eq(((a["after-3"] or {}).error or {}).code, -1, "the third is refused")
  ok((a["after-5"] or {}).result, "what costs nothing is not counted")
  H.poll()
  H.conns.needy:call("echo", '{"text":"x"}')
  turn(function() return traced() >= 10 end)
  eq(#asked, 4, "the next model request starts the count again")

  -- a server dropped while a person is deciding is not asked about again
  asked = {}
  H.ui.elicit = function() asked[#asked + 1] = 1; H.drop("goner"); return { name = "Ada" } end
  start("goner", "elicitation,elicitation")
  turn(function() return #asked > 0 and sched.count() == 0 end)
  eq(#asked, 1, "one question, then the server is gone")
  eq(sched.count(), 0, "and nothing is left running for it")
  H.IDLE_ASKS, H.ui.elicit, bog.perm_noninteractive = max0, nil, ni0
end

-- ---- Streamable HTTP: asked in the middle of a POST ----
-- The mock answers the tools/call POST with an event stream, asks on it, and
-- waits for each answer to be POSTed before it goes on.
do
  local sched = require("sched")
  local proc = require("proc")
  local procs = {}
  local function lines(path)
    local out = {}
    local fh = io.open(path, "r")
    for line in fh and fh:lines() or function() end do
      local okj, m = pcall(json.decode, line)
      if okj and type(m) == "table" then out[#out + 1] = m end
    end
    if fh then fh:close() end
    return out
  end
  local function add(name, flags, spec)
    local pf, tr = bog.userdir .. "/" .. name .. ".port", bog.userdir .. "/" .. name .. ".jsonl"
    procs[#procs + 1] = proc.start(string.format('python3 tests/mock_mcp.py --http --portfile "%s" --trace "%s" %s',
      pf, tr, flags), 120)
    local by, port = os.time() + 30, nil
    while not port and os.time() < by do
      local fh = io.open(pf, "r")
      port = fh and (fh:read("a") or ""):match("^(%d+)\n")
      if fh then fh:close() end
      mcp.pump(20)
    end
    spec = spec or {}
    spec.name, spec.transport, spec.url = name, "http", "http://127.0.0.1:" .. tostring(port) .. "/mcp"
    ok(H.add(spec), name .. " connects over http")
    return tr
  end
  local ni0 = bog.perm_noninteractive
  bog.perm_noninteractive = false

  local tr = add("posted", "--ask roots,elicitation,ping")
  local who
  H.ui.elicit = function(server) who = server; return { name = "Ada" } end
  local a, raw = answers("posted")
  eq(((a.roots or {}).roots or {})[1] and a.roots.roots[1].uri, "file://" .. sys.cwd(),
    "roots/list is answered while the POST is open (" .. tostring(raw) .. ")")
  eq(((a.elicitation or {}).content or {}).name, "Ada", "and so is an elicitation")
  eq(who, "posted", "which names the server")
  ok(type(a.ping) == "table" and a.ping.error == nil, "and ping")
  local replies = {}
  for _, m in ipairs(lines(tr)) do if not m.method then replies[#replies + 1] = m end end
  eq(#replies, 3, "each answer is a POST of its own")
  eq(((replies[1] or {})._http or {})["mcp-session-id"], "mock-session-1", "in the same session")
  local notes = table.concat(H.conns.posted:notifications(), " ")
  eq(notes, "notifications/tools/list_changed", "a notification on the stream is kept, once")

  -- a person who takes longer than a call may does not cost the call
  add("slow", "--ask elicitation", { call_timeout_s = 1 })
  H.ui.elicit = function()
    local by = uv.hrtime() + 1.5e9
    while uv.hrtime() < by do mcp.pump(20) end
    return { name = "Ada" }
  end
  a, raw = answers("slow")
  eq(((a.elicitation or {}).content or {}).name, "Ada", "a slow answer is still an answer (" .. tostring(raw) .. ")")

  -- a server that says nothing at all does, with the scheduler asleep in the loop
  local hold = bog.userdir .. "/hold"
  local fh = io.open(hold .. ".go", "w"); fh:close()
  add("mute", '--hold "' .. hold .. '"', { call_timeout_s = 1 })
  os.rename(hold .. ".go", hold .. ".gone")
  local res, err
  sched.add("mute", coroutine.create(function() res, err = H.conns.mute:call("echo", '{"text":"x"}') end))
  sched.run({})
  ok(res == nil and tostring(err):find("timeout", 1, true), "a call has a deadline of its own (" .. tostring(err) .. ")")
  os.rename(hold .. ".gone", hold .. ".go")

  -- the stateless generation's rounds are POSTs like the first, headers and all
  tr = add("around", "--era v2 --mrtr elicitation")
  H.ui.elicit = function() return { name = "Ada" } end
  a, raw = answers("around")
  eq(((a["k/elicitation"] or {}).content or {}).name, "Ada", "input_required over http (" .. tostring(raw) .. ")")
  local last = lines(tr)
  last = last[#last]
  eq((last._http or {})["mcp-method"], "tools/call", "the retry names its method")
  eq((last._http or {})["mcp-name"], "echo", "and its tool")

  -- 2026-07-28 took these requests away: a server that sends one is not answered
  tr = add("stale", "--era v2 --ask roots,ping")
  a, raw = answers("stale")
  eq(raw, "{}", "the call completes")
  local sent = 0
  for _, m in ipairs(lines(tr)) do if not m.method then sent = sent + 1 end end
  eq(sent, 0, "and the client sent no response")

  H.ui.elicit, bog.perm_noninteractive = nil, ni0
  for _, h in ipairs(procs) do pcall(function() h:kill("sigkill") end) end
end

-- ---- the stateless generation: input_required ----
do
  local ni0, impl0 = bog.perm_noninteractive, H.sample_impl
  local st = perm.state()
  local mode0 = st.mode
  st.mode, bog.perm_noninteractive = "auto", false
  st.recent = nil -- the sampling turns above, which one more would make a run of
  H.sample_impl = function() return "4", "test-model" end
  local forms = 0
  H.ui.elicit = function() forms = forms + 1; return { name = "Ada" } end
  local n = 0
  local function add(...)
    n = n + 1
    local name, tr = "rounds" .. n, bog.userdir .. "/rounds" .. n .. ".jsonl"
    ok(H.add{ name = name, command = "python3",
      args = { "tests/mock_mcp.py", "--era", "v2", "--trace", tr, ... } }, name .. " connects")
    return name, function(method)
      local out = {}
      for line in io.lines(tr) do
        local m = json.decode(line)
        if m.method == method then out[#out + 1] = m end
        if not m.method then out.replied = true end
      end
      return out
    end
  end

  -- three rounds: two requests, one, and one that only has us come back
  local name, sent = add("--mrtr", "sampling,elicitation/roots/")
  local a, raw = answers(name)
  eq((((a["k/sampling"] or {}).content) or {}).text, "4", "a sampling turn is answered (" .. tostring(raw) .. ")")
  eq((a["k/elicitation"] or {}).action, "accept", "a form is")
  eq(((((a["k/roots"] or {}).roots) or {})[1] or {}).uri, "file://" .. sys.cwd(), "and roots, in a later round")
  local calls = sent("tools/call")
  eq(#calls, 4, "the call was sent once and three times more")
  for i = #calls + 1, 4 do calls[i] = { params = {} } end
  local ids = {}
  for i, m in ipairs(calls) do
    ok(m.id and not ids[m.id], "attempt " .. i .. " has an id of its own")
    ids[m.id or 0] = true
    eq(json.encode({ m.params.name, (m.params.arguments or {}).text }), '["echo","x"]', "attempt " .. i .. " is the same call")
  end
  ok(calls[1].params.requestState == nil and calls[1].params.inputResponses == nil, "the first carries no answers")
  ok(calls[4].params.inputResponses == nil and calls[4].params.requestState, "a round that asked nothing gets the state alone")
  local third = calls[3].params.inputResponses or {}
  ok(third["k/roots"] and not third["k/sampling"],
    "a round gets its own answers, not the last one's")
  ok(not sent("tools/call").replied, "and no JSON-RPC response is ever sent")

  -- under the scheduler the wait and the person's answer both yield
  local sched = require("sched")
  H.ui.elicit = function()
    local rec = { decision = nil }
    local t = uv.new_timer()
    t:start(20, 0, function() t:close(); rec.decision = "ok" end)
    coroutine.yield("block", rec)
    return { name = "Ada" }
  end
  name, sent = add("--mrtr", "elicitation", "--no-state")
  a = nil
  local t0 = uv.hrtime()
  sched.add("rounds", coroutine.create(function() a, raw = answers(name) end))
  sched.run({})
  eq((((a or {})["k/elicitation"] or {}).content or {}).name, "Ada", "answered from an actor (" .. tostring(raw) .. ")")
  ok((uv.hrtime() - t0) / 1e9 < 30, "without waiting for the call's deadline to wake it")
  ok(sent("tools/call")[2].params.requestState == nil, "no state given, none sent back")

  -- prompts and resources ask the same way
  H.ui.elicit = function() forms = forms + 1; return { name = "Ada" } end
  forms = 0
  name = add("--mrtr", "elicitation", "--prompts", "--resources")
  local res, err = H.conns[name]:request("resources/read", '{"uri":"mem://a"}')
  ok(res and res:find("contents of mem://a", 1, true), "resources/read goes round (" .. tostring(err) .. ")")
  res, err = H.conns[name]:request("prompts/get", '{"name":"greet","arguments":{"arg":"Bo"}}')
  ok(res and res:find("Say hello to Bo", 1, true), "and prompts/get (" .. tostring(err) .. ")")
  eq(forms, 2, "each after a form")

  -- a refused model turn ends the call: the server is not waiting for a no
  st.mode = "smart"
  H.ui.confirm = function() return false end
  name, sent = add("--mrtr", "sampling")
  res, err = H.conns[name]:call("echo", '{"text":"x"}')
  ok(res == nil and tostring(err):find("sampling refused", 1, true), "a refusal is the caller's error (" .. tostring(err) .. ")")
  eq(#sent("tools/call"), 1, "and the call is not sent again")
  H.ui.confirm = nil

  -- a declined form is an answer
  H.ui.elicit = function() return "decline" end
  name = add("--mrtr", "elicitation")
  a, raw = answers(name)
  eq((a["k/elicitation"] or {}).action, "decline", "a declined form goes back as one (" .. tostring(raw) .. ")")

  -- what was not offered is not answered
  forms = 0
  H.ui.elicit = function() forms = forms + 1; return {} end
  ok(H.add{ name = "unoffered", command = "python3", client_caps = { roots = true },
    args = { "tests/mock_mcp.py", "--era", "v2", "--mrtr", "roots,elicitation" } }, "connects")
  res, err = H.conns.unoffered:call("echo", '{"text":"x"}')
  ok(res == nil and tostring(err):find("did not offer", 1, true), "an undeclared request ends the call (" .. tostring(err) .. ")")
  eq(forms, 0, "and reaches nobody")

  -- and a server that keeps having us come back is left
  name, sent = add("--mrtr", string.rep("/", 100))
  res, err = H.conns[name]:call("echo", '{"text":"x"}')
  ok(res == nil and tostring(err):find("too much", 1, true), "the rounds are counted (" .. tostring(err) .. ")")
  eq(#sent("tools/call"), 33, "one call and 32 rounds")

  H.ui.elicit, H.sample_impl, bog.perm_noninteractive, st.mode = nil, impl0, ni0, mode0
end

-- ---- no handler: the C client answers rather than leave the server waiting ----
do
  ok(H.add{ name = "raw", command = "python3", args = { "tests/mock_mcp.py", "--ask", "roots,ping" } },
    "connects")
  local c = H.conns.raw
  c:on_request(nil)
  local res, err = c:call("echo", '{"text":"x"}')
  ok(res ~= nil, "the call completes (" .. tostring(err) .. ")")
  local okr, r = pcall(json.decode, res or "")
  local text = okr and type(r) == "table" and r.content and r.content[1].text or ""
  local okj, a = pcall(json.decode, text)
  a = okj and a or {}
  eq(type(a.roots) == "table" and type(a.roots.error) == "table" and a.roots.error.code, -32601,
    "an unhandled request is refused as method-not-found (" .. tostring(text) .. ")")
  ok(type(a.ping) == "table" and a.ping.error == nil, "ping needs no handler")
end

for _, c in pairs(H.conns) do pcall(function() c:close() end) end
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
