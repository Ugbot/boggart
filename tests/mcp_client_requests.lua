-- mcp_client_requests.lua -- the MCP client's own capabilities (BSWARM-80):
-- roots, sampling and elicitation, declared and answered, against the mock
-- stdio server (tests/mock_mcp.py --ask), which sends each request in the
-- middle of a tools/call and echoes back the answer it got.
--
--   declared     initialize carries roots, sampling and elicitation; a spec
--                that asks for none gets none, and the stateless generation
--                (no server requests, only MRTR, not implemented) gets none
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
  -- The stateless generation asks through input_required results (MRTR), not
  -- requests, and boggart does not implement MRTR: declaring there would
  -- invite what it cannot complete.
  ok(next(mc) == nil, "a v2 request's _meta declares none of them")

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
  H.ui.confirm = function() return true end
  a = answers("sampler")
  eq(((a.sampling or {}).content or {}).text, "4", "a person's yes runs it")

  H.ui.confirm = nil
  H.sample_impl = real_impl
  st.mode, bog.perm_noninteractive = mode0, ni0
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
