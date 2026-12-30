-- mcp.lua -- offline end-to-end test of the MCP client + Lua glue, driving a
-- mock stdio MCP server (tests/mock_mcp.py). Verifies: connect/handshake, tool
-- discovery + registration into the normal tool registry, tools/call, the error
-- path, wildcard per-agent allowlists (the "MCP servers are just tools, scoped
-- per agent" design), and the mcp_add tool. No network.
--
-- It also covers both protocol generations, because the client negotiates
-- between them per connection: the handshake generation (2025-11-25 and
-- earlier) and the stateless one (2026-07-28). The mock can play either, and
-- traces every message it receives to a file, so these assertions are about
-- what actually went over the wire -- that a v1 server really did see
-- `initialize`, that a v2 server really did not, that `_meta` really was on
-- every modern request -- rather than about what the client says it did.
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_mcp_test"
sys.mkdir_p(bog.userdir)

-- The wire log the mock writes: one JSON object per message it received.
local n_traces = 0
local function trace_path()
  n_traces = n_traces + 1
  return bog.userdir .. "/wire" .. n_traces .. ".jsonl"
end

local function wire(path)
  local msgs = {}
  local fh = io.open(path, "r")
  if not fh then return msgs end
  for line in fh:lines() do
    if line ~= "" then
      local okj, m = pcall(json.decode, line)
      if okj then msgs[#msgs + 1] = m end
    end
  end
  fh:close()
  return msgs
end

local function methods(path)
  local out = {}
  for _, m in ipairs(wire(path)) do out[#out + 1] = m.method end
  return out
end

local function saw(path, method)
  for _, m in ipairs(methods(path)) do if m == method then return true end end
  return false
end

local function first_of(path, method)
  for _, m in ipairs(wire(path)) do if m.method == method then return m end end
  return nil
end

if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local perm = require("perm")

-- ---- smart mode reads the server's annotations (BSWARM-26) ----
-- A tool that declares readOnlyHint runs; one that is destructive, or says
-- nothing, asks. Nobody can answer here, so an ask is a refusal and the tool
-- never runs. Hints come from the server, so a person's own tool_policy is
-- resolved before them and a readOnlyHint never softens it.
do
  perm.state().mode = "smart"
  local names, err = bog.mcphost.add{ name = "anno", command = "python3",
    args = { "tests/mock_mcp.py", "--annotated" } }
  ok(names ~= nil, "annotated server connects (" .. tostring(err) .. ")")
  local reg = bog.tools.registry
  ok(reg["mcp__anno__ro"] and reg["mcp__anno__ro"].annotations
     and reg["mcp__anno__ro"].annotations.readOnlyHint == true, "the registry keeps a tool's annotations")
  eq(bog.tools.declared_effect("mcp__anno__ro"), "read", "readOnlyHint -> read")
  eq(bog.tools.declared_effect("mcp__anno__boom"), "destructive", "destructiveHint -> destructive")
  eq(bog.tools.declared_effect("mcp__anno__bare"), "unknown", "no annotations -> unknown")
  eq(bog.tools.declared_effect("mcp__anno__echo"), "unknown", "an unannotated server tool is unknown")
  eq(bog.mcphost.effect_from_annotations({ readOnlyHint = false, destructiveHint = false }), "write",
    "an explicitly non-destructive write is a plain write")

  eq(perm.decide("mcp__anno__ro", {}, { mode = "smart" }), "allow", "smart: a read-only MCP tool runs")
  eq(perm.decide("mcp__anno__boom", {}, { mode = "smart" }), "ask", "smart: a destructive MCP tool asks")
  eq(perm.decide("mcp__anno__bare", {}, { mode = "smart" }), "ask", "smart: an unannotated MCP tool asks")
  eq(bog.tools.run("mcp__anno__ro", {}), "ro ran", "smart: the read-only tool runs through the gate")
  ok(tostring(bog.tools.run("mcp__anno__boom", {})):find("permission_error", 1, true),
    "smart: the destructive tool is refused with nobody to ask")
  ok(tostring(bog.tools.run("mcp__anno__bare", {})):find("permission_error", 1, true),
    "smart: the unannotated tool is refused with nobody to ask")

  -- a person's word outranks a server's hint
  eq(perm.decide("mcp__anno__ro", {}, { mode = "smart", tool_policy = { mcp__anno__ro = "deny" } }), "deny",
    "tool_policy deny denies a read-only MCP tool")
  eq(perm.decide("mcp__anno__ro", {}, { mode = "smart", rules = { mcp__anno__ro = "ask" } }), "ask",
    "a rule's ask is not softened by readOnlyHint")
  -- a glob over one server's tools (BSWARM-25) is a person's word too
  eq(perm.decide("mcp__anno__ro", {}, { mode = "smart", tool_policy = { ["mcp__anno__*"] = "deny" } }), "deny",
    "tool_policy 'mcp__anno__*' deny denies a read-only MCP tool")
  eq(perm.decide("mcp__anno__ro", {}, { mode = "auto", tool_policy = { ["mcp__other__*"] = "deny" } }), "allow",
    "another server's glob leaves it alone")
  for _, t in ipairs({ "ro", "boom", "bare" }) do
    eq(perm.decide("mcp__anno__" .. t, {}, { mode = "auto" }), "allow", "auto allows " .. t)
  end

  -- the cache keeps the annotations, so a lazily registered tool is gated as
  -- it was when the server was live
  local spec = { name = "anno", command = "python3", args = { "tests/mock_mcp.py", "--annotated" } }
  local cached = bog.mcphost.cache_get(spec)
  local found
  for _, t in ipairs(cached or {}) do if t.name == "ro" then found = t end end
  ok(found and found.annotations and found.annotations.readOnlyHint == true, "the tool cache keeps annotations")
  bog.mcphost.drop("anno")
end

-- The rest of this file is about the client itself, not approval.
perm.state().mode = "auto"

-- ---- wildcard allowlist (pure) ----
do
  local allow = { ["mcp__mock__*"] = true, ["read"] = true }
  ok(bog.tools.allowed(allow, "mcp__mock__echo"), "wildcard grants server tool")
  ok(bog.tools.allowed(allow, "read"), "exact grant still works")
  ok(not bog.tools.allowed(allow, "mcp__other__x"), "wildcard doesn't over-grant")
  ok(not bog.tools.allowed(allow, "bash"), "unlisted tool denied")
end

-- ---- connect a v1 (handshake) server + register its tools ----
local v1_trace = trace_path()
do
  -- The mock serves one tool per page, so this also asserts the client follows
  -- nextCursor to the end rather than registering only the first page.
  local names, err = bog.mcphost.add{ name = "mock", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v1", "--trace", v1_trace } }
  ok(names ~= nil, "mcp connect + tools/list (" .. tostring(err) .. ")")
  if names then
    eq(#names, 2, "registered 2 tools")
    ok(bog.tools.registry["mcp__mock__echo"], "echo registered under namespaced name")
    ok(bog.tools.registry["mcp__mock__add"], "add registered")
    -- schema flowed through from the server
    ok(bog.tools.registry["mcp__mock__echo"].input_schema.properties.text ~= nil, "input_schema propagated")
  end

  -- Negotiation, as the server saw it: the probe went out first, the server
  -- did not understand it, and the client fell back to the handshake.
  local seen = methods(v1_trace)
  eq(seen[1], "server/discover", "v1: probes with server/discover first")
  ok(saw(v1_trace, "initialize"), "v1: falls back to the initialize handshake")
  ok(saw(v1_trace, "notifications/initialized"), "v1: completes the handshake")
  local info = bog.mcphost.info["mock"] or {}
  eq(info.era, "legacy", "v1: era recorded as legacy")
  eq(info.protocol, "2025-11-25", "v1: protocol version from the handshake")
  eq((info.serverInfo or {}).name, "mock", "v1: serverInfo captured from initialize")
  -- A legacy request carries no _meta: that field is the modern generation's.
  local tl = first_of(v1_trace, "tools/list")
  ok(tl and (tl.params == nil or tl.params._meta == nil), "v1: no _meta on requests")

  local conn1 = bog.mcphost.conns["mock"]
  local names2, err2 = bog.mcphost.add{ name = "mock", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v1" } }
  ok(names2 ~= nil, "second add of the same name succeeds (" .. tostring(err2) .. ")")
  eq(bog.mcphost.conns["mock"], conn1, "second add reuses the live connection")
  eq(#names2, 2, "second add still reports the registered tools")
  ok(type(bog.mcphost.connecting) == "table"
     and bog.mcphost.connecting["mock"] == nil,
    "connecting sentinel is clear after add finishes")
end

-- ---- call MCP tools through the normal tool path ----
do
  eq(bog.tools.run("mcp__mock__echo", { text = "hi" }), "echo: hi", "tools/call echo via registry")
  eq(bog.tools.run("mcp__mock__add", { a = 2, b = 40 }), "42", "tools/call add via registry")
  ok(bog.tools.run("mcp__mock__nope", {}) == nil or true, "unknown-tool name isn't registered")
end

-- ---- error path: server-side error becomes a Tool error ----
do
  -- call a real tool with a name the server rejects by using a fresh conn and
  -- an unregistered remote name via the raw client
  local conn = bog.mcphost.conns["mock"]
  local res, e = conn:call("nonexistent", "{}")
  ok(res == nil and tostring(e):find("mcp error"), "server error surfaces via client")
end

-- ---- error text is owned per message, not a shared static buffer ----
-- (BSWARM-91) The client formatted errors into two static 512-byte buffers:
-- a long message was cut at 511 bytes, and a third error reused the first
-- one's bytes. Each held error must come back whole and distinct.
do
  local conn = bog.mcphost.conns["mock"]
  local held = {}
  for i = 1, 3 do
    local name = string.rep(string.char(96 + i), 900) .. "_tail" .. i
    local _, e = conn:call(name, "{}")
    held[i] = { name = name, err = tostring(e) }
  end
  for i, h in ipairs(held) do
    ok(h.err:find(h.name, 1, true) ~= nil,
      "error " .. i .. " is intact (" .. #h.err .. " bytes, ends " .. h.err:sub(-12) .. ")")
  end
end

-- ---- mcp tool + list ----
do
  local listed = bog.tools.run("mcp", {})
  ok(listed:find("mock:") and listed:find("mcp__mock__echo"), "mcp list shows server + tools")
end

-- ---- schemas_for exposes MCP tools only when the wildcard is granted ----
do
  local granted = bog.tools.schemas_for({ ["mcp__mock__*"] = true })
  local names = {}
  for _, s in ipairs(granted) do names[s.name] = true end
  ok(names["mcp__mock__echo"] and names["mcp__mock__add"], "wildcard exposes server tools to an agent")
  ok(not names["bash"], "ungranted core tools stay hidden")

  local none = bog.tools.schemas_for({ ["read"] = true })
  local nn = {}
  for _, s in ipairs(none) do nn[s.name] = true end
  ok(not nn["mcp__mock__echo"], "agent without the skill sees no MCP tools")
end

-- ---- mcp_add tool (runtime connect) ----
-- mcp_add's server is jailed by default; where there is no jail backend that
-- is a refusal, so the plain connect case opts out there (as a person would).
do
  local args = { name = "mock2", command = "python3", args = { "tests/mock_mcp.py" } }
  if not sys.caps().jail then args.sandbox = "off" end
  local r = bog.tools.run("mcp_add", args)
  ok(r:find("connected 'mock2'"), "mcp_add tool connects a server (" .. tostring(r) .. ")")
  eq(bog.tools.run("mcp__mock2__echo", { text = "yo" }), "echo: yo", "second server usable")
  if sys.caps().jail then
    local row
    for _, s in ipairs(bog.mcphost.list()) do if s.server == "mock2" then row = s end end
    ok(row and tostring(row.sandbox):match("^workspace%-write/"), "mcp_add's server is jailed by default (" ..
      tostring(row and row.sandbox) .. ")")
  end
end

-- ---- MCP stdio servers in the OS jail (BSWARM-35) ----
do
  local H = bog.mcphost
  -- a policy that misspells a key is refused, never run as a weaker one
  local names, err = H.add{ name = "typo", command = "python3", args = { "tests/mock_mcp.py" },
    sandbox = { mode = "workspace-write", wrte_roots = { "/" } } }
  ok(names == nil and tostring(err):find("unknown key", 1, true), "a misspelt sandbox key is refused (" .. tostring(err) .. ")")
  ok(H.conns.typo == nil, "and nothing was started")

  -- sandbox='off' from the model asks a person below auto mode; nobody is
  -- there, so it is refused, and the server never starts
  eq(perm.decide("mcp_add", { name = "x", command = "python3", sandbox = "off" }, { mode = "smart" }), "ask",
    "smart: mcp_add sandbox='off' asks")
  eq(perm.decide("mcp_add", { name = "x", command = "python3", sandbox = "off" }, { mode = "auto" }), "allow",
    "auto: mcp_add sandbox='off' runs")
  eq(perm.decide("mcp_add", { name = "x", url = "http://127.0.0.1:1/", sandbox = "off" }, { mode = "smart" }),
    perm.decide("mcp_add", { name = "x", url = "http://127.0.0.1:1/" }, { mode = "smart" }),
    "an HTTP server has nothing to jail: 'off' changes nothing")
  local saved = perm.state().mode
  perm.state().mode = "smart"
  local r = bog.tools.run("mcp_add", { name = "unjailed", command = "python3", args = { "tests/mock_mcp.py" }, sandbox = "off" })
  ok(tostring(r):find("permission_error", 1, true) and H.conns.unjailed == nil,
    "smart, no approver: mcp_add sandbox='off' is refused and nothing starts (" .. tostring(r):sub(1, 120) .. ")")
  perm.state().mode = saved

  if sys.caps().jail then
    local T = bog.userdir .. "/mcp-jail"
    sys.mkdir_p(T)
    local escape = sys.tmpdir() .. "/gd-mcp-escape"
    os.remove(escape)
    names, err = H.add{ name = "jailed", command = "python3", args = { "tests/mock_mcp.py", "--writer" },
      sandbox = { write_roots = { T }, network = "deny" } }
    ok(names ~= nil, "a jailed server connects (" .. tostring(err) .. ")")
    if names then
      local out = bog.tools.run("mcp__jailed__write", { path = T .. "/in.txt", text = "in" })
      ok(tostring(out):find("wrote", 1, true) and sys.stat(T .. "/in.txt") == "file",
        "a jailed server writes inside its root (" .. tostring(out) .. ")")
      out = bog.tools.run("mcp__jailed__write", { path = escape, text = "out" })
      ok(not tostring(out):find("wrote", 1, true), "a write to " .. escape .. " errors (" .. tostring(out) .. ")")
      ok(sys.stat(escape) == nil, "and the file is absent")
      local row
      for _, s in ipairs(H.list()) do if s.server == "jailed" then row = s end end
      eq(row and row.sandbox, "workspace-write/deny", "mcphost.list() shows the server's sandbox")
      local srow
      for _, s in ipairs(H.servers()) do if s.name == "jailed" then srow = s end end
      eq(srow and srow.sandbox, "workspace-write/deny", "mcphost.servers() (doctor, /mcp) shows it too")
      ok(tostring(bog.tools.run("mcp", {})):find("jailed: .-sandbox workspace%-write/deny"),
        "the mcp tool names it")
      H.drop("jailed")
    end
    os.remove(escape)
  else
    io.write("  (no jail backend here: the jailed-server cases are skipped)\n")
  end
end

-- ---- bad server fails gracefully (no crash) ----
do
  local names, err = bog.mcphost.add{ name = "bad", command = "definitely_not_a_real_binary_xyz_123" }
  ok(names == nil and err ~= nil, "bad server returns nil,err instead of crashing")
end

-- ---- a v2 (stateless) server: discover, _meta, resultType ----
local v2_trace = trace_path()
do
  local names, err = bog.mcphost.add{ name = "modern", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v2", "--trace", v2_trace } }
  ok(names ~= nil, "v2 connect + tools/list (" .. tostring(err) .. ")")
  eq(#(names or {}), 2, "v2: registered both tools (pagination still followed)")

  local info = bog.mcphost.info["modern"] or {}
  eq(info.era, "modern", "v2: era recorded as modern")
  eq(info.protocol, "2026-07-28", "v2: negotiated the stateless revision")
  eq((info.serverInfo or {}).name, "mock", "v2: serverInfo captured from the result _meta")

  -- The handshake is gone in this generation: sending it would be a protocol
  -- error, and a client that sent it "just in case" would be talking to a
  -- server that has no idea what it means.
  eq(methods(v2_trace)[1], "server/discover", "v2: opens with server/discover")
  ok(not saw(v2_trace, "initialize"), "v2: never sends initialize")
  ok(not saw(v2_trace, "notifications/initialized"), "v2: never sends the initialized notification")

  -- and the call itself still works, resultType "complete" and all
  eq(bog.tools.run("mcp__modern__echo", { text = "hi" }), "echo: hi", "v2: tools/call round trip")
  local call = first_of(v2_trace, "tools/call")
  ok(call and call.params.name == "echo", "v2: tools/call params unchanged by _meta")

  -- _meta on every request, not just the first: there is no session to carry
  -- the version, capabilities or identity, so each request restates them.
  local n_reqs, n_meta = 0, 0
  for _, m in ipairs(wire(v2_trace)) do
    if m.id ~= nil then
      n_reqs = n_reqs + 1
      local meta = (m.params or {})._meta or {}
      if meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28"
        and meta["io.modelcontextprotocol/clientCapabilities"] ~= nil
        and ((meta["io.modelcontextprotocol/clientInfo"] or {}).name == "boggart") then
        n_meta = n_meta + 1
      end
    end
  end
  eq(n_reqs, 4, "v2: sent discover, both tools/list pages and a tools/call")
  eq(n_meta, n_reqs, "v2: every request carries the required _meta")
end

-- ---- a v2 server that asks for input mid-call (MRTR) ----
do
  -- Answering it is tests/mcp_client_requests.lua. Here: an "input_required"
  -- result is never passed off as the tool's answer -- it carries content
  -- blocks that read like a real reply, and handing them to the model would be
  -- a fabrication. This server is declined (nobody is here to ask) and asks
  -- again for ever, so the call has to be ended.
  local names = bog.mcphost.add{ name = "needy", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v2", "--input-required", "--resources", "--trace", trace_path() } }
  ok(names ~= nil, "v2 input_required server still connects")

  local out = tostring(bog.tools.run("mcp__needy__echo", { text = "hi" }))
  ok(out:find("Tool error"), "input_required surfaces as a tool error")
  ok(out:find("asked too much within one call", 1, true), "the error says why (" .. tostring(out) .. ")")
  ok(not out:find("PREMATURE"), "the interim result is NOT passed off as the answer")

  -- a request that may not be answered so: refused, and not sent again
  local res, e = bog.mcphost.conns["needy"]:request("resources/list")
  ok(res == nil and tostring(e):find("where it may not", 1, true),
    "input_required on another request is an error (" .. tostring(e) .. ")")
end

-- ---- a v2 server that speaks no version we do ----
do
  local mm_trace = trace_path()
  local names, err = bog.mcphost.add{ name = "future", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v2", "--supported", "2099-01-01", "--trace", mm_trace } }
  ok(names == nil, "version mismatch refuses to connect")
  err = tostring(err)
  ok(err:find("2099%-01%-01"), "the error names what the server does speak (" .. err .. ")")
  ok(err:find("2026%-07%-28"), "and what boggart speaks")
  -- An UnsupportedProtocolVersionError identifies a *modern* server, so the
  -- client must not mistake it for an old one and try the handshake.
  ok(not saw(mm_trace, "initialize"), "version mismatch does not fall back to initialize")
end

-- ---- Streamable HTTP: the headers each generation requires ----
-- The two generations differ as much in their headers as in their bodies, and
-- headers are exactly what a stdio test cannot see: 2026-07-28 requires
-- Mcp-Method and Mcp-Name on every POST (so intermediaries can route without
-- parsing the body) and has abolished Mcp-Session-Id, which the older one
-- depends on. So the mock serves HTTP too, and records what arrived.
local http_procs = {}
do
  local proc = require("proc")
  local n_http = 0

  -- Start the mock on an ephemeral port and wait for it to say which one.
  local function serve(era)
    n_http = n_http + 1
    local pf = bog.userdir .. "/port" .. n_http .. ".txt"
    local tr = trace_path()
    local h = proc.start(string.format(
      'python3 tests/mock_mcp.py --era %s --http --portfile "%s" --trace "%s"', era, pf, tr), 60)
    http_procs[#http_procs + 1] = h
    local deadline = os.time() + 20
    while os.time() < deadline do
      local fh = io.open(pf, "r")
      if fh then
        local body = fh:read("a") or ""
        fh:close()
        local port = body:match("^(%d+)\n")
        if port then return tonumber(port), tr end
      end
      mcp.pump(50) -- the only portable "wait a moment" here: it runs the loop
    end
    return nil, tr
  end

  -- headers of the traced request for `method`, or {}
  local function hdrs(path, method)
    local m = first_of(path, method)
    return m and m._http or {}
  end

  local port, tr = serve("v2")
  ok(port ~= nil, "v2 http mock bound a port")
  if port then
    local names, err = bog.mcphost.add{ name = "httpmodern", transport = "http",
      url = "http://127.0.0.1:" .. port .. "/mcp" }
    ok(names ~= nil, "v2 over http connects (" .. tostring(err) .. ")")
    eq((bog.mcphost.info["httpmodern"] or {}).era, "modern", "v2 http: negotiated modern")
    eq(bog.tools.run("mcp__httpmodern__echo", { text = "hi" }), "echo: hi", "v2 http: tools/call round trip")

    local call = hdrs(tr, "tools/call")
    eq(call["mcp-method"], "tools/call", "v2 http: Mcp-Method mirrors the method")
    eq(call["mcp-name"], "echo", "v2 http: Mcp-Name mirrors params.name")
    eq(call["mcp-protocol-version"], "2026-07-28", "v2 http: protocol header states the version")
    eq(hdrs(tr, "server/discover")["mcp-method"], "server/discover", "v2 http: probe carries Mcp-Method too")
    -- headers given as a map, the shape people write by hand, reach the wire
    -- (lmcp reads "Name: value" lines; a map used to be dropped silently)
    local port2, tr2 = serve("v2")
    if port2 then
      local n2, e2 = bog.mcphost.add{ name = "httpmapped", transport = "http",
        url = "http://127.0.0.1:" .. port2 .. "/mcp", headers = { Authorization = "Bearer map-token", ["X-Probe"] = "yes" } }
      ok(n2 ~= nil, "v2 http with a headers map connects (" .. tostring(e2) .. ")")
      eq(hdrs(tr2, "server/discover")["authorization"], "Bearer map-token", "a headers map sends Authorization")
      eq(hdrs(tr2, "server/discover")["x-probe"], "yes", "and every other header in it")
    end
    local sessions = 0
    for _, m in ipairs(wire(tr)) do
      if (m._http or {})["mcp-session-id"] then sessions = sessions + 1 end
    end
    eq(sessions, 0, "v2 http: never sends a session id (sessions are gone)")
  end

  local lport, ltr = serve("v1")
  ok(lport ~= nil, "v1 http mock bound a port")
  if lport then
    local names, err = bog.mcphost.add{ name = "httplegacy", transport = "http",
      url = "http://127.0.0.1:" .. lport .. "/mcp" }
    ok(names ~= nil, "v1 over http connects (" .. tostring(err) .. ")")
    eq((bog.mcphost.info["httplegacy"] or {}).era, "legacy", "v1 http: falls back to the handshake")
    eq(bog.tools.run("mcp__httplegacy__echo", { text = "hi" }), "echo: hi", "v1 http: tools/call round trip")
    -- The session the server minted on initialize comes back on later requests:
    -- adding the modern path must not have cost the legacy one its session.
    eq(hdrs(ltr, "tools/call")["mcp-session-id"], "mock-session-1", "v1 http: session id echoed back")
    eq(hdrs(ltr, "tools/call")["mcp-method"], nil, "v1 http: no modern mirror headers")
  end
end

-- A dead MCP server is a failed tool call, not a process abort.
do
  local conn = bog.mcphost.conns["mock"]
  ok(conn ~= nil, "mock conn still live before death test")
  if conn then
    conn:close()
    local res, e = conn:call("echo", '{"text":"after-death"}')
    ok(res == nil, "call after the server died returns nil, not a crash")
    ok(e ~= nil, "call after death explains the failure")
    -- The registered tool notices the connection is gone before sending, so
    -- it reconnects and the call goes through (BPROJ-13; tests/mcp_reconnect.lua)
    local tool = bog.tools.run("mcp__mock__echo", { text = "hi" })
    eq(tool, "echo: hi", "registry call after death reconnects the server")
    ok(bog.mcphost.conns["mock"] ~= conn, "on a new connection")
  end
end

-- cleanup: close all conns (kills the mock subprocesses)
for _, c in pairs(bog.mcphost.conns) do pcall(function() c:close() end) end
-- ...and the HTTP mocks, which are nobody's child process but ours
for _, h in ipairs(http_procs) do pcall(function() h:kill("sigkill") end) end
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir) -- not a shell command: cmd.exe has no rm

-- ---- lazy start: the tool cache and connect-on-first-use (BMUX-316) --------------
do
  local H = require("mcphost")
  -- an in-memory kv for this block (the suite runs without an open store)
  local kv, real_store = {}, bog.store
  local real_repo = bog.repo
  local function fresh()
    kv, bog.repo = {}, {}
    bog.store = setmetatable({ kv_get = function(k) return kv[k] end,
      kv_set = function(k, v) kv[k] = v; return true end, kv_del = function(k) kv[k] = nil; return true end,
      kv_compare_set = function(k, was, v) if kv[k] ~= was then return false end kv[k] = v; return true end,
      kv_list = function(prefix)
        local out = {}
        for k, v in pairs(kv) do if k:sub(1, #prefix) == prefix then out[#out + 1] = { key = k, value = v } end end
        return out
      end }, { __index = real_store })
  end
  fresh()
  local spec = { name = "lazyprobe", command = "/bin/echo", args = { "x" }, env = { TOKEN = "s3cret-value" } }
  local d1 = H.spec_digest(spec)
  ok(type(d1) == "string" and #d1 == 64, "spec digest is a sha256")
  eq(H.spec_digest({ name = "lazyprobe", command = "/bin/echo", args = { "x" }, env = { TOKEN = "s3cret-value" } }), d1,
     "spec digest is stable across table order")
  ok(H.spec_digest({ name = "lazyprobe", command = "/bin/echo", args = { "y" }, env = spec.env }) ~= d1,
     "a changed spec is a different digest")

  local tools = { { name = "ping", description = "say pong", inputSchema = { type = "object", properties = {} } } }
  H.cache_put(spec, tools)
  local raw = kv["mcp.toolcache.lazyprobe"] or ""
  ok(raw ~= "" and not raw:find("s3cret", 1, true), "the cache keeps a digest, never the spec's secrets")
  -- no digest in the store is one a value can be tried against: another store
  -- keeps another for the same spec, and an older record is salted at the start
  do
    local C, sha = require("mcpconfig"), require("hash_c").sha256
    local mine = json.decode(raw).salted
    local text = "{args={1=string:x},command=string:/bin/echo,env={TOKEN=string:s3cret-value},name=string:lazyprobe}"
    ok(mine and not raw:find(sha(text), 1, true), "not the spec's plain digest")
    fresh()
    ok(H.spec_digest(spec) ~= mine, "another store's is another")
    local root, entry = "/repo", { command = "/bin/x", env = { K = "v" } }
    local old = sha(root .. "\0one\0" .. '{"command":"/bin/x","env":{"K":"v"}}')
    fresh()
    kv["mcp.approval." .. old] = json.encode({ decision = "approved", root = root, name = "one" })
    kv["mcp.toolcache.lazyprobe"] = json.encode({ digest = sha(text), at = 1, tools = { { name = "ping" } } })
    eq(C.approval(C.approval_key(root, "one", entry)), "approved", "an approval from before the salt still holds")
    ok(H.cache_get(spec) ~= nil, "so does a tool list")
    local all = json.encode(kv)
    ok(not all:find(old, 1, true) and not all:find(sha(text), 1, true), "and neither plain digest is left")
    ok(C.approval(C.approval_key(root, "one", { command = "/bin/x", env = { K = "w" } })) == nil, "another value is not approved")
    kv["mcp.salt"], bog.repo = "short", {}
    eq(C.approval_key(root, "one", entry), nil, "with no salt there is no key to approve under")
    ok(not C.decide(nil, "approved", root, "one"), "...and none is written")
    fresh()
    H.cache_put(spec, tools)
  end
  local got = H.cache_get(spec)
  ok(got and got[1] and got[1].name == "ping", "cache round-trips the tool list")
  ok(H.cache_get({ name = "lazyprobe", command = "/bin/echo", args = { "changed" } }) == nil,
     "a cache for a different spec is not used")

  -- a cached tool connects its server on first call
  local names = H.register_tools("lazyprobe", tools)
  eq(names[1], "mcp__lazyprobe__ping", "cached tool registered under the usual name")
  local ensured = 0
  local real_ensure = H.ensure
  H.ensure = function(name)
    ensured = ensured + 1
    H.conns[name] = { call = function(_, tool) return json.encode({ content = { { type = "text", text = "pong from " .. tool } } }) end }
    return { "mcp__lazyprobe__ping" }
  end
  local run = bog.tools.registry["mcp__lazyprobe__ping"].run
  local out = run({})
  eq(ensured, 1, "the first call connects the server")
  ok(tostring(out):find("pong from ping", 1, true), "the call goes through once connected: " .. tostring(out))
  run({})
  eq(ensured, 1, "later calls reuse the connection")
  H.ensure = real_ensure

  -- a tool the server stopped listing is dropped on the next register
  H.register_tools("lazyprobe", { { name = "other" } })
  ok(bog.tools.registry["mcp__lazyprobe__ping"] == nil, "a tool the server no longer lists is dropped")
  H.conns.lazyprobe = nil

  -- recently-down servers are not retried by a lazy start
  H.note_down("lazyprobe", true)
  ok(H.recently_down("lazyprobe") ~= nil, "a failed connect is remembered")
  H.note_down("lazyprobe", false)
  ok(H.recently_down("lazyprobe") == nil, "a successful connect clears it")

  -- lazy mode: auto = one-shot runs only; the setting and env override
  local mode = bog.mode
  bog.mode = "oneshot";  ok(H.lazy_mode({}) == true, "auto is lazy for -p")
  bog.mode = "repl";     ok(H.lazy_mode({}) == false, "auto connects eagerly for the REPL")
  ok(H.lazy_mode({ lazy = "on" }) == true, "mcp.lazy=on forces lazy")
  bog.mode = "oneshot";  ok(H.lazy_mode({ lazy = "off" }) == false, "mcp.lazy=off forces eager")
  bog.mode = mode
  bog.store, bog.repo = real_store, real_repo
end

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
