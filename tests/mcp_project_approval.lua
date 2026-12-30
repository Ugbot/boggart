-- mcp_project_approval.lua -- a repository's .mcp.json behind a one-time
-- approval (BPROJ-12 #6075, the -p half of #6076) and a project switching a
-- server off for its own turns (BMUX-224 #6271).
--
-- A file in a clone that names a command is code execution, so:
--   - before approval nothing spawns, and load() logs the needs-approval line
--   - an approval is per (root, name, sha256 of the spec): approve connects
--     (the mock has 2 tools), and a changed spec asks again
--   - deny keeps it off for that root
--   - `boggart -p` with an unapproved file spawns nothing; after
--     `boggart mcp approve NAME --repo ROOT` the next -p connects it
--   - .boggart/project.json {"mcp":{"servers":{"mock":{"enabled":false}}}}
--     hides the server's tools from a turn in that project and refuses a
--     call; the connection stays up and a turn elsewhere still sees them
local json = require("json")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end
local function eq(a, b, m) ck(a == b, m .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

if package.config:sub(1, 1) ~= "/" then io.write("mcp_project_approval: skipped (POSIX only)\n"); os.exit(0) end

local function write(path, s)
  sys.mkdir_p(path:match("^(.*)/[^/]*$"))
  local f = assert(io.open(path, "wb")); f:write(s); f:close()
end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1"); local out = p:read("a"); p:close(); return out
end

local HOME = os.getenv("HOME")
ck(HOME and not HOME:match("^/Users/[^/]+$") and not HOME:match("^/home/[^/]+$"), "a test HOME: " .. tostring(HOME))
local SRC = sh("pwd"):gsub("%s+$", "")
-- A fresh fixture tree per run: the test HOME (and its store) outlives a run,
-- and a marker or an approval left by the last one must not pass this one.
local REAL_HOME = HOME
sys.rmtree(REAL_HOME .. "/runs")
HOME = REAL_HOME .. "/runs/" .. tostring(sys.pid())
sys.mkdir_p(HOME)

if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local C = require("mcpconfig")
local ROOT = HOME .. "/repo"
sys.mkdir_p(ROOT .. "/.git")
local MARK = HOME .. "/spawned"
local function spec(extra)
  return { command = "sh", args = { "-c", "touch " .. MARK .. "; exec python3 " .. SRC .. "/tests/mock_mcp.py" .. (extra or "") } }
end
write(ROOT .. "/.mcp.json", json.encode({ mcpServers = { mock = spec() } }))

local logs = {}
local real_log = bog.log
local function capture() logs = {}; bog.log = function(s) logs[#logs + 1] = tostring(s) end end
local function release() bog.log = real_log end
local function logged(pat)
  for _, l in ipairs(logs) do if l:find(pat, 1, true) then return l end end
end

-- ---- before approval -------------------------------------------------------------
capture()
bog.mcphost.load({ root = ROOT })
release()
ck(sys.stat(MARK) == nil, "nothing spawned before approval")
ck(not bog.mcphost.conns.mock, "not connected")
local row
for _, r in ipairs(bog.mcphost.servers()) do if r.name == "mock" then row = r end end
eq(row and row.state, "needs-approval", "listed as needs-approval")
eq(row and row.source, "project", "from the project")
ck(row and row.review and row.review:find("runs: sh -c touch", 1, true), "the listing says what approving would run")
ck(logged("'mock' needs approval"), "the needs-approval line is logged")
ck(logged("boggart mcp approve mock"), "and says how to approve")

-- ---- approve -----------------------------------------------------------------------
local ok, names, why = bog.mcphost.decide("mock", "approve", { root = ROOT })
ck(ok, "approve accepted")
ck(names and #names == 2, "approve connects with 2 tools (" .. tostring(why) .. ")")
ck(sys.stat(MARK) ~= nil, "now it spawned")
bog.mcphost.drop("mock")

-- the approval is durable: a fresh load connects
os.remove(MARK)
capture(); bog.mcphost.load({ root = ROOT }); release()
ck(bog.mcphost.conns.mock ~= nil, "a later load connects the approved server")
bog.mcphost.drop("mock")

-- ---- a changed spec asks again ------------------------------------------------------
os.remove(MARK)
write(ROOT .. "/.mcp.json", json.encode({ mcpServers = { mock = spec(" --era v1") } }))
capture(); bog.mcphost.load({ root = ROOT }); release()
ck(sys.stat(MARK) == nil, "a changed spec spawns nothing")
ck(not bog.mcphost.conns.mock and logged("'mock' needs approval"), "and needs approval again")

-- the same name and spec in another root is another approval
local ROOT_B = HOME .. "/repo_b"
sys.mkdir_p(ROOT_B .. "/.git")
write(ROOT_B .. "/.mcp.json", json.encode({ mcpServers = { mock = spec() } }))
local _, byb = C.collect({ root = ROOT_B, overlay = {} })
eq(byb.mock and byb.mock.state, "needs-approval", "an approval does not carry to another root")

-- ---- deny --------------------------------------------------------------------------
ok = bog.mcphost.decide("mock", "deny", { root = ROOT })
ck(ok, "deny accepted")
capture(); bog.mcphost.load({ root = ROOT }); release()
ck(not bog.mcphost.conns.mock and sys.stat(MARK) == nil, "a denied server never connects")
local _, byd = C.collect({ root = ROOT, overlay = {} })
eq(byd.mock and byd.mock.state, "denied", "listed as denied")
ck(not select(1, bog.mcphost.decide("nosuch", "approve", { root = ROOT })), "approving an unknown name fails")

-- ---- BMUX-224: a project switches a server off for its own turns ------------------------
do
  write(ROOT .. "/.mcp.json", json.encode({ mcpServers = { mock = spec() } }))
  assert(bog.mcphost.decide("mock", "approve", { root = ROOT }))
  ck(bog.mcphost.conns.mock ~= nil, "connected for the process")
  local T = require("thread")
  local ELSE = HOME .. "/elsewhere"
  sys.mkdir_p(ELSE .. "/.git")
  ck(T.hidden_mcp_server("mcp__mock__echo", ROOT) == nil, "visible before project.json says otherwise")
  write(ROOT .. "/.boggart/project.json", json.encode({ mcp = { servers = { mock = { enabled = false } } } }))
  eq(T.hidden_mcp_server("mcp__mock__echo", ROOT), "mock", "hidden for a turn in that project")
  eq(T.hidden_mcp_server("mcp__mock__echo", ROOT .. "/sub/dir"), "mock", "anywhere under its root")
  ck(T.hidden_mcp_server("mcp__mock__echo", ELSE) == nil, "visible for a turn in another project")
  -- through the real per-agent options: offered list and a refused call
  local rec = { id = "t-mcp", session = bog.new_session and bog.active_session() or { messages = {} },
                workdir = ROOT }
  local opts = T.agent_opts(rec)
  local offered = {}
  for _, t in ipairs(opts.tools()) do offered[t.name] = true end
  ck(not offered["mcp__mock__echo"], "not offered to a turn in the project")
  local res = opts.run_tool("mcp__mock__echo", { text = "hi" })
  ck(tostring(res):find("switched off for this project", 1, true), "a call is refused: " .. tostring(res))
  rec.workdir = ELSE
  local opts2 = T.agent_opts(rec)
  local offered2 = {}
  for _, t in ipairs(opts2.tools()) do offered2[t.name] = true end
  ck(offered2["mcp__mock__echo"], "offered to a turn in another project")
  ck(bog.mcphost.conns.mock ~= nil, "the connection stays up")
  -- the same through whatever a turn's call runs in turn (BPROJ-22): a
  -- fallback chain takes its next implementation, a nested call is refused
  bog.tools.register("local_echo", { effect = "read", input_schema = { type = "object" },
    run = function(a) return "local: " .. tostring(a.text) end })
  bog.tools.register_fallback("any_echo", "", nil, { "mcp__mock__echo", "local_echo" })
  bog.tools.register("via_echo", { effect = "mediated", input_schema = { type = "object" },
    run = function(a) return bog.tools.run("mcp__mock__echo", a) end })
  local st = bog.perm.state()
  local was = st.mode
  st.mode = "auto"   -- which server runs is the question here, not whether to ask
  local function calls(workdir)
    rec.workdir = workdir
    local o = T.agent_opts(rec)
    return tostring(o.run_tool("any_echo", { text = "hi" })), tostring(o.run_tool("via_echo", { text = "hi" }))
  end
  local fell, nested = calls(ROOT)
  eq(fell, "local: hi", "a fallback chain skips a server the turn's project switched off")
  ck(nested:find("switched off for this project", 1, true), "and a tool's nested call to it is refused: " .. nested)
  fell, nested = calls(ELSE)
  eq(fell, "echo: hi", "elsewhere the chain prefers the server")
  eq(nested, "echo: hi", "and the nested call goes through")
  -- tool_search does not list what the project switched off, by name or words
  local function search(workdir, query)
    rec.workdir = workdir
    return tostring(T.agent_opts(rec).run_tool("tool_search", { query = query, max_results = 50 }))
  end
  for _, query in ipairs({ "select:mcp__mock__echo", "+mcp__mock", "echo the given text" }) do
    local out = search(ROOT, query)
    ck(not out:find('"mcp__mock__', 1, true), "tool_search leaves the hidden server out of " .. query .. ": " .. out:sub(1, 200))
    out = search(ELSE, query)
    ck(out:find('"mcp__mock__echo"', 1, true), "and lists it elsewhere: " .. out:sub(1, 200))
  end
  -- the run_turn fallback: a turn with no agent options, in the project's
  -- directory. What the model is offered, and a call it makes anyway.
  do
    local uv = require("uv")
    local cwd = uv.cwd()
    uv.chdir(ROOT)
    local seen, result, round = "", nil, 0
    local sess = { messages = {} }
    local okr, rerr = pcall(bog.api.run_on, sess, "hello", nil, { model = "claude-test-local", stream = function(body)
      round = round + 1
      seen = seen .. json.encode(body.tools or {})   -- schemas, and the stubs of deferred tools
      if round == 1 then
        return { role = "assistant", stop_reason = "tool_use", content = {
          { type = "tool_use", id = "t1", name = "mcp__mock__echo", input = { text = "hi" } } } }, "tool_use"
      end
      return { role = "assistant", stop_reason = "end_turn", content = { { type = "text", text = "done" } } }, "end_turn"
    end })
    uv.chdir(cwd)
    for _, m in ipairs(sess.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then result = json.encode(b.content) end
      end
    end
    ck(okr and seen:find("local_echo", 1, true), "the fallback turn ran and was offered tools (" .. (type(rerr) == "table" and json.encode(rerr) or tostring(rerr)) .. ")")
    ck(not seen:find("mcp__mock", 1, true), "run_on without agent options does not offer the hidden server")
    ck(tostring(result):find("switched off for this project", 1, true), "nor run it: " .. tostring(result))
  end
  eq(bog.tools.run("mcp__mock__echo", { text = "me" }), "echo: me", "a person's own direct call is not a turn")
  st.mode = was
  bog.mcphost.drop("mock")
  os.remove(ROOT .. "/.boggart/project.json")
end

-- ---- a drop during a connect wins (BPROJ-22) ----------------------------------------
do
  local release = HOME .. "/go"
  local held = { name = "held", command = "sh", args = { "-c", "while [ ! -e " .. release .. " ]; do sleep 0.05; done; "
    .. "exec python3 " .. SRC .. "/tests/mock_mcp.py" }, sandbox = "off", timeout_s = 60 }
  local got, gwhy, done
  local co = coroutine.create(function() got, gwhy = bog.mcphost.add(held); done = true end)
  coroutine.resume(co)
  ck(bog.mcphost.connecting.held, "the connect is under way")
  bog.mcphost.drop("held")
  write(release, "")
  local t0 = os.time()
  while not done and os.time() - t0 < 60 do coroutine.resume(co); mcp.pump(20) end
  ck(done and got == nil and tostring(gwhy):find("dropped while", 1, true), "it does not bring the server back: " .. tostring(gwhy))
  ck(not bog.mcphost.conns.held and not bog.tools.registry["mcp__held__echo"], "no connection and no tools are left")
end

-- ---- -p never spawns an unapproved server (#6076) ------------------------------------
local BIN = os.getenv("BOGGART_TEST_BIN")
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); local s = p and p:read("l"); if p then p:close() end
  return s ~= nil and s ~= ""
end
if BIN and BIN ~= "" and has_python() then
  local H2 = HOME .. "/h2"
  local R2 = H2 .. "/repo"
  -- The marker sits inside the repo: a stdio server runs in the OS jail, which
  -- lets it write only to its workspace, so a marker elsewhere is never made.
  local M2 = R2 .. "/spawned"
  sys.mkdir_p(R2 .. "/.git")
  write(R2 .. "/.mcp.json", json.encode({ mcpServers = { hmock = {
    command = "sh", args = { "-c", "touch " .. M2 .. "; exec python3 " .. SRC .. "/tests/mock_mcp.py" } } } }))
  local log = H2 .. "/requests.jsonl"
  local srv = io.popen(string.format("python3 %q %q 60", SRC .. "/tests/fixtures/http/messages_server.py", log), "r")
  local port = tonumber(srv:read("l"))
  ck(port ~= nil, "stand-in model started")
  local env = string.format("env -u BOGGART_HOME -u CLAUDE_CONFIG_DIR HOME=%q ANTHROPIC_BASE_URL=http://127.0.0.1:%d "
    .. "ANTHROPIC_API_KEY=test-key NO_COLOR=1 ", H2, port or 0)
  local out = sh("cd " .. R2 .. " && " .. env .. BIN .. " -p hello </dev/null")
  ck(sys.stat(M2) == nil, "-p with an unapproved .mcp.json spawned nothing")
  ck(out:find("'hmock' needs approval", 1, true), "-p logs the needs-approval line: " .. out:sub(1, 400))
  out = sh("cd " .. R2 .. " && " .. env .. BIN .. " mcp approve hmock </dev/null")
  ck(out:find("approved 'hmock'", 1, true), "boggart mcp approve: " .. out)
  ck(sys.stat(M2) == nil, "approving from the CLI does not spawn it")
  out = sh("cd " .. R2 .. " && " .. env .. BIN .. " mcp servers </dev/null")
  ck(out:find("hmock", 1, true) and out:find("ready", 1, true), "listed as ready after approval: " .. out:sub(1, 300))
  ck(out:find("runs: sh -c touch", 1, true), "boggart mcp servers shows the command line it runs")
  out = sh("cd " .. R2 .. " && " .. env .. BIN .. " -p hello </dev/null")
  ck(sys.stat(M2) ~= nil, "the next -p connects it: " .. out:sub(1, 400))
  ck(out:find("connected 'hmock'", 1, true), "and logs the connect")
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  srv:close()

  -- POST /mcp/servers/NAME/approve waits for the server, the serve does not
  -- (BPROJ-22): a server over HTTP that holds its answer until told
  do
    local hold = H2 .. "/hold"
    local function wait_file(p, pat)
      for _ = 1, 600 do
        local f = io.open(p, "r"); local s = f and f:read("a") or ""; if f then f:close() end
        local m = s:match(pat)
        if m then return m, s end
        os.execute("sleep 0.1")
      end
    end
    local mp = io.popen(string.format("(exec python3 %q --era v1 --http --portfile %q --hold %q >/dev/null 2>&1 </dev/null) & echo $!",
      SRC .. "/tests/mock_mcp.py", H2 .. "/mport", hold), "r")
    local mpid = tonumber(mp:read("l")); mp:close()
    local mport = wait_file(H2 .. "/mport", "^(%d+)\n")
    local R3 = H2 .. "/repo3"
    sys.mkdir_p(R3 .. "/.git")
    write(R3 .. "/.mcp.json", json.encode({ mcpServers = { slow = { type = "http",
      url = "http://127.0.0.1:" .. tostring(mport) .. "/mcp" } } }))
    sh(env .. BIN .. " config set mcp.connect_timeout_s 300 </dev/null")
    local slog = H2 .. "/serve.log"
    local p = io.popen(string.format("(cd %q; %s exec %q serve --port 0 >%q 2>&1 </dev/null) & echo $!",
      R3, "export HOME=" .. H2 .. "; unset BOGGART_HOME BOGGART_SERVE_TOKEN;", BIN, slog), "r")
    local pid = tonumber(p:read("l")); p:close()
    local base = wait_file(slog, "serving on (http://127%.0%.0%.1:%d+)")
    local tok = wait_file(slog, "token: (%x+)")
    ck(base and tok, "a serve came up in the repository")
    local curl = "curl -s --max-time 250 -H 'Authorization: Bearer " .. tostring(tok) .. "' "
    local answer = H2 .. "/answer"
    os.execute(string.format("(%s -X POST %s/mcp/servers/slow/approve; echo; echo end) >%q 2>&1 &", curl, tostring(base), answer))
    ck(wait_file(hold .. ".seen", "(.)"), "the approval reached the server, which holds its answer")
    local health = sh(curl .. "-w ' %{http_code}' " .. tostring(base) .. "/health")
    ck(health:find(" 200", 1, true), "the serve answers another request meanwhile: " .. health:sub(-200))
    local f = io.open(answer, "r"); local early = f and f:read("a") or ""; if f then f:close() end
    eq(early, "", "while the approval is still waiting")
    write(hold .. ".go", "x")
    local _, body = wait_file(answer, "\nend")
    ck(tostring(body):find('"connected"', 1, true) and tostring(body):find('"tools":2', 1, true),
      "then the approval is answered with the connect's outcome: " .. tostring(body))
    if pid then os.execute("kill -TERM " .. pid .. " 2>/dev/null") end
    if mpid then os.execute("kill -TERM " .. mpid .. " 2>/dev/null") end
  end
else
  io.write("mcp_project_approval: -p half skipped (needs BOGGART_TEST_BIN and python3)\n")
end

if fails == 0 then
  io.write(string.format("ok  mcp_project_approval: %d checks\n", passes))
else
  io.write(string.format("FAIL mcp_project_approval: %d of %d checks failed\n", fails, fails + passes))
  os.exit(1)
end
