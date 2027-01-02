-- tests/mcp_serve.lua -- boggart as an MCP server (BTEAM-57, BTEAM-58).
--
--   * `boggart mcp` over stdio, driven by boggart's own MCP client (src/lmcp.c):
--     read is listed with its schema, bash is not; read CMakeLists.txt answers
--     'project(' (#6042)
--   * --protocol legacy / modern is what the client negotiates (conn:info());
--     --allow bash lists bash as destructive and a call is refused with no
--     headless policy -- the marker file is never made (#6043)
--   * stdout is JSON-RPC and nothing else, a bad line included (#6044)
--   * boggart_run: progress notifications first, then a result whose
--     structuredContent carries ok, answer and session_id (#6045)
--   * boggart_sessions lists that session; boggart_transcript returns its
--     messages (#6046)
--   * serve: GET /runs, GET /runs/:id, POST /runs/:id/cancel and the run:*
--     events over code-mode runs; a read token looks and gets a preview (BBONE-175)
--   * serve: POST /mcp with the bearer lists the same tools; without it 401;
--     /routes names POST /mcp; an allowed bash is still refused there (#6047)
--
-- Uses tests/serve_fixture.lua: private HOME/BOGGART_HOME, the stand-in model.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("mcp_serve")
local ck, eq, q = F.ck, F.eq, F.q

local function body()
  -- one reply per model request, in order: the stdio boggart_run, then the
  -- two HTTP boggart_run turns (the second outlives its wait); "done" after
  F.start_model({ { text = "ran it" }, { text = "remote answer" }, { wait = 3, text = "late answer" } })
  local root = F.root
  -- `boggart mcp` with no headless policy at all (the fixture sets deny)
  local menv = F.env:gsub("BOGGART_HEADLESS_POLICY=deny ", "") .. " BOGGART_MCP_TEST=1"
  local function mcp_cmd(args)
    return string.format("cd %q && exec env -u BOGGART_HEADLESS_POLICY %s %q mcp %s",
      F.cwd, menv, F.bin, args or "")
  end
  local function connect(args)
    return mcp.connect({ command = "/bin/sh", args = { "-c", mcp_cmd(args) } })
  end
  local function tool_list(conn)
    local raw, e = conn:list_tools()
    ck(raw ~= nil, "tools/list answered (" .. tostring(e) .. ")")
    local okj, r = pcall(json.decode, raw or "")
    local by = {}
    for _, t in ipairs(okj and type(r) == "table" and r.tools or {}) do by[t.name] = t end
    return by
  end

  -- #6042: the default list, and a real read
  local conn, cerr = connect("")
  ck(conn ~= nil, "connect to boggart mcp (" .. tostring(cerr) .. ")")
  if conn then
    local by = tool_list(conn)
    ck(by.read ~= nil, "read is listed")
    ck(by.read and type(by.read.inputSchema) == "table" and by.read.inputSchema.properties ~= nil,
       "read carries its input schema")
    ck(by.read and by.read.annotations and by.read.annotations.readOnlyHint == true, "read is readOnlyHint")
    ck(by.bash == nil, "bash is not listed by default")
    ck(by.write == nil, "write is not listed by default")
    ck(by.boggart_run == nil, "boggart_run is opt-in")
    ck(by.boggart_sessions ~= nil, "boggart_sessions is listed (read-only)")
    local res, e = conn:call("read", json.encode({ path = "CMakeLists.txt" }))
    ck(res ~= nil and res:find("project(", 1, true) ~= nil,
       "read CMakeLists.txt returns project( [" .. F.oneline(res or e) .. "]")
    local res2 = conn:call("bash", json.encode({ command = "true" }))
    ck(res2 == nil or res2:find("not available", 1, true) or res2:find("isError", 1, true),
       "an unlisted tool cannot be called [" .. F.oneline(res2) .. "]")
    local info = json.decode(conn:info())
    eq(info.era, "modern", "auto negotiates the modern era")
    conn:close()
  end

  -- #6043: the two eras, and an allowed bash under no headless policy
  for _, era in ipairs({ "legacy", "modern" }) do
    local c = connect("--protocol " .. era)
    ck(c ~= nil, "--protocol " .. era .. " connects")
    if c then
      eq(json.decode(c:info()).era, era, "--protocol " .. era .. " is what conn:info() reports")
      local by = tool_list(c)
      ck(by.read ~= nil, era .. ": read listed")
      c:close()
    end
  end
  local mark = root .. "/MARK"
  local c = connect("--allow bash")
  ck(c ~= nil, "--allow bash connects")
  if c then
    local by = tool_list(c)
    ck(by.bash ~= nil, "--allow bash lists bash")
    ck(by.bash and by.bash.annotations and by.bash.annotations.destructiveHint == true
       and by.bash.annotations.readOnlyHint == false, "bash is destructiveHint")
    local res = c:call("bash", json.encode({ command = "touch " .. mark }))
    ck(res ~= nil and res:find("permission", 1, true) ~= nil,
       "bash is refused with no headless policy [" .. F.oneline(res) .. "]")
    c:close()
  end
  F.sleep(0.2)
  eq(sys.stat(mark), nil, "the refused bash made no marker")

  -- #6044: stdout is JSON-RPC and nothing else
  local lines = {
    json.encode({ jsonrpc = "2.0", id = 1, method = "initialize",
                  params = { protocolVersion = "2025-11-25", capabilities = {}, clientInfo = { name = "t", version = "0" } } }),
    json.encode({ jsonrpc = "2.0", method = "notifications/initialized" }),
    json.encode({ jsonrpc = "2.0", id = 2, method = "tools/list" }),
    "this is not json",
    json.encode({ jsonrpc = "2.0", id = 3, method = "no/such" }),
    json.encode({ jsonrpc = "2.0", id = 4, method = "tools/call", params = { name = "read", arguments = { path = "CMakeLists.txt" } } }),
  }
  local infile = root .. "/in.jsonl"
  F.write(infile, table.concat(lines, "\n") .. "\n")
  local out, code = F.shout("(" .. mcp_cmd("") .. ") <" .. q(infile))
  eq(code, 0, "boggart mcp exits 0 when stdin closes")
  local n, bad, ids = 0, 0, {}
  for l in out:gmatch("[^\n]+") do
    n = n + 1
    local okj, m = pcall(json.decode, l)
    if not (okj and type(m) == "table" and m.jsonrpc == "2.0") then bad = bad + 1
    elseif m.id ~= nil and m.id ~= json.null then ids[m.id] = m end
  end
  eq(bad, 0, "every stdout line is JSON-RPC [" .. F.oneline(out) .. "]")
  eq(n, 5, "one reply per request (none for the notification), one parse error")
  ck(ids[1] and ids[1].result and ids[1].result.protocolVersion == "2025-11-25", "initialize answered")
  ck(ids[3] and ids[3].error and ids[3].error.code == -32601, "unknown method is -32601")
  ck(ids[4] and ids[4].result and not ids[4].result.isError, "read over a raw pipe")
  local _, ucode = F.shout("(" .. mcp_cmd("--protocol xml") .. ") </dev/null")
  eq(ucode, 2, "a bad --protocol exits 2")

  -- the working directory's name is data, not shell: boggart_diff in a git
  -- repo whose path holds $( runs nothing, and still reports the tree
  do
    local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
    local evil = root .. "/q$(touch PWNED)z"
    sys.mkdir_p(evil)
    local gi = F.shout("git -C " .. shq(evil) .. " init -q 2>&1; echo \"EXIT=$?\"")
    ck(gi:find("EXIT=0", 1, true), "git init in the evil dir [" .. F.oneline(gi) .. "]")
    F.write(evil .. "/new.txt", "x\n")
    local dl = {
      json.encode({ jsonrpc = "2.0", id = 1, method = "initialize",
                    params = { protocolVersion = "2025-11-25", capabilities = {}, clientInfo = { name = "t", version = "0" } } }),
      json.encode({ jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "boggart_diff", arguments = {} } }),
    }
    local dfile = root .. "/diff.jsonl"
    F.write(dfile, table.concat(dl, "\n") .. "\n")
    local dout = F.shout("cd " .. shq(evil) .. " && exec env -u BOGGART_HEADLESS_POLICY " .. menv
      .. " " .. shq(F.bin) .. " mcp <" .. shq(dfile))
    local reply
    for l in dout:gmatch("[^\n]+") do
      local okj, m = pcall(json.decode, l)
      if okj and type(m) == "table" and m.id == 2 then reply = m end
    end
    local sc = reply and reply.result and reply.result.structuredContent or {}
    ck(reply and reply.result and not reply.result.isError, "boggart_diff in the evil dir answers [" .. F.oneline(dout) .. "]")
    local named = false
    for _, f in ipairs(type(sc.files) == "table" and sc.files or {}) do
      if f.path == "new.txt" then named = true end
    end
    ck(named, "boggart_diff in the evil dir names new.txt [" .. F.oneline(dout) .. "]")
    for _, d in ipairs({ evil, root, F.cwd }) do
      eq(sys.stat(d .. "/PWNED"), nil, "boggart_diff ran no shell from the dir name: no PWNED in " .. d)
    end
  end

  -- #6045: boggart_run, progress first
  local run_lines = {
    json.encode({ jsonrpc = "2.0", id = 1, method = "initialize",
                  params = { protocolVersion = "2025-11-25", capabilities = {}, clientInfo = { name = "t", version = "0" } } }),
    json.encode({ jsonrpc = "2.0", id = 2, method = "tools/call",
                  params = { name = "boggart_run", arguments = { prompt = "say it", timeout_s = 120 },
                             _meta = { progressToken = "p1" } } }),
  }
  F.write(infile, table.concat(run_lines, "\n") .. "\n")
  out = F.shout("(" .. mcp_cmd("--allow boggart_run") .. ") <" .. q(infile))
  local seq, result = {}, nil
  for l in out:gmatch("[^\n]+") do
    local okj, m = pcall(json.decode, l)
    if okj and type(m) == "table" then
      if m.method == "notifications/progress" then seq[#seq + 1] = "progress"
      elseif m.id == 2 then seq[#seq + 1] = "result"; result = m.result end
    end
  end
  ck(#seq >= 2 and seq[1] == "progress" and seq[#seq] == "result",
     "at least one progress notification, then the result (" .. table.concat(seq, ",") .. ")")
  local sc = result and result.structuredContent or {}
  eq(sc.ok, true, "boggart_run: structuredContent.ok [" .. F.oneline(out) .. "]")
  eq(sc.answer, "ran it", "boggart_run: structuredContent.answer")
  ck(math.type(sc.session_id) == "integer", "boggart_run: structuredContent.session_id")
  eq(result and result.isError, false, "boggart_run: not an error")

  -- #6046: sessions and transcript
  c = connect("")
  if c then
    local res = c:call("boggart_sessions", json.encode({}))
    local okj, r = pcall(json.decode, res or "")
    ck(res ~= nil and res:find('"id":' .. tostring(sc.session_id), 1, true) ~= nil
       or (res or ""):find("\"id\": " .. tostring(sc.session_id), 1, true) ~= nil,
       "boggart_sessions lists the run's session [" .. F.oneline(res) .. "]")
    local tr = c:call("boggart_transcript", json.encode({ session_id = sc.session_id }))
    ck(tr ~= nil, "boggart_transcript answers")
    c:close()
  end
  -- the structured form, over a raw pipe (lmcp hands back the text content)
  F.write(infile, json.encode({ jsonrpc = "2.0", id = 9, method = "tools/call",
    params = { name = "boggart_transcript", arguments = { session_id = sc.session_id } } }) .. "\n")
  out = F.shout("(" .. mcp_cmd("") .. ") <" .. q(infile))
  local okt, tm = pcall(json.decode, out:match("[^\n]+") or "")
  local msgs = okt and tm.result and tm.result.structuredContent and tm.result.structuredContent.messages or {}
  ck(type(msgs) == "table" and #msgs >= 2, "boggart_transcript returns >= 2 messages [" .. F.oneline(out) .. "]")

  -- #6047: serve's /mcp
  F.env = F.env .. " BOGGART_MCP_ALLOW=bash,boggart_run"
  ck(F.start_serve(), "serve started")
  local s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 1, method = "tools/list" })
  eq(s, 200, "POST /mcp with the bearer")
  local http_names = {}
  for _, t in ipairs(type(b) == "table" and b.result and b.result.tools or {}) do http_names[t.name] = true end
  ck(http_names.read and http_names.boggart_sessions, "HTTP /mcp lists read and boggart_sessions")
  ck(http_names.bash, "HTTP /mcp honours BOGGART_MCP_ALLOW")
  ck(not http_names.write, "HTTP /mcp lists no write")
  local raw = F.sh(string.format("curl -s --max-time 10 -X POST -H 'content-type: application/json' "
    .. "--data-binary %s -w '\\n%%{http_code}' %s",
    q(json.encode({ jsonrpc = "2.0", id = 1, method = "tools/list" })), q(F.base .. "/mcp")))
  eq(raw:match("(%d%d%d)$"), "401", "POST /mcp without the bearer is 401")
  s, b = F.http("GET", "/routes")
  local listed = false
  for _, r in ipairs(type(b) == "table" and b.routes or {}) do
    if r.method == "POST" and r.path == "/mcp" then listed = true end
  end
  ck(listed, "/routes lists POST /mcp")
  local hmark = root .. "/HMARK"
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 2, method = "tools/call",
    params = { name = "bash", arguments = { command = "touch " .. hmark } } })
  eq(s, 200, "tools/call bash over HTTP answers")
  ck(type(b) == "table" and b.result and b.result.isError == true,
     "an allowed bash is still refused over HTTP (headless deny) [" .. F.oneline(json.encode(b)) .. "]")
  -- inline on serve's loop a subprocess is refused with a reason, not waited on
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 3, method = "tools/call",
    params = { name = "boggart_diff", arguments = {} } })
  eq(s, 200, "tools/call boggart_diff over HTTP answers")
  ck(type(b) == "table" and b.result and b.result.isError == true
     and tostring(b.result.content[1].text):find("subprocess", 1, true) ~= nil,
     "a subprocess over HTTP /mcp is refused with a reason [" .. F.oneline(json.encode(b)) .. "]")
  s, b = F.http("GET", "/health")
  eq(s, 200, "the serve still answers after the refused subprocess")
  -- BBONE-108: POST /mcp/code is the code profile. A run is an actor on
  -- serve's loop; an exec holds its reply until the run ends (wait_ms).
  s, b = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = 11, method = "tools/list" })
  local code_names = {}
  for _, t in ipairs(type(b) == "table" and b.result and b.result.tools or {}) do code_names[#code_names + 1] = t.name end
  table.sort(code_names)
  eq(table.concat(code_names, ","), "cancel,end_task,exec,show_required_actions,wait",
     "POST /mcp/code lists the code-mode tools [" .. F.oneline(json.encode(b)) .. "]")
  s, b = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = 12, method = "tools/call",
    params = { name = "exec", arguments = { program = "return 40 + 2", intent = "add over http" } } }, 40)
  local xsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  eq(xsc.status, "done", "exec over HTTP: the held reply says done [" .. F.oneline(json.encode(b)) .. "]")
  eq(xsc.output, "42", "exec over HTTP: with the output")
  s, b = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = 13, method = "tools/call",
    params = { name = "exec", arguments = { program = "return tools.call('read', { path = 'no/such/file' })",
                                            intent = "declared", wait_ms = 0 } } }, 40)
  xsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  ck(type(xsc.run_id) == "string", "exec over HTTP with wait_ms 0 names its run")
  s, b = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = 14, method = "tools/call",
    params = { name = "wait", arguments = { run_id = xsc.run_id, wait_ms = 20000 } } }, 40)
  xsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  eq(xsc.status, "failed", "wait over HTTP: a failed read fails the run [" .. F.oneline(json.encode(b)) .. "]")
  ck(type(xsc.error) == "table" and xsc.error.kind ~= "runtime_error",
     "wait over HTTP: with the read's own kind [" .. F.oneline(json.encode(xsc.error)) .. "]")
  -- a session of its own at initialize: what tells two clients of one token apart
  do
    local function post(m, session)
      local raw = F.sh(string.format("curl -s -i --max-time 60 -X POST -H %s %s -H 'content-type: application/json' --data-binary %s %s",
        F.q("Authorization: Bearer " .. tostring(F.token)), session and "-H " .. F.q("Mcp-Session-Id: " .. session) or "",
        F.q(json.encode(m)), F.q(F.base .. "/mcp/code")))
      local head, body = raw:match("^(.-)\r?\n\r?\n(.*)$")
      local okj, v = pcall(json.decode, body or "")
      return okj and v or body, (head or ""):match("[Mm]cp%-[Ss]ession%-[Ii]d: (%S+)")
    end
    local function hello()
      return select(2, post({ jsonrpc = "2.0", id = 1, method = "initialize", params = { protocolVersion = "2025-06-18", capabilities = {} } }))
    end
    local one, two = hello(), hello()
    ck(one and two and #one >= 32 and one ~= two, "initialize gives each client a session [" .. tostring(one) .. "]")
    ck(select(2, post({ jsonrpc = "2.0", id = 2, method = "tools/list" }, one)) == nil, "...and no other reply does")
    local function spin(session)
      local v = post({ jsonrpc = "2.0", id = 5, method = "tools/call", params = { name = "exec", arguments = {
        program = "local i = 0; while true do i = i + 1; tools.search('q' .. i) end", intent = "shared token", wait_ms = 0 } } }, session)
      return type(v) == "table" and v.result and v.result.structuredContent and v.result.structuredContent.run_id
    end
    local function state(run)
      local _, v = F.http("GET", "/runs/" .. tostring(run)); return type(v) == "table" and v.run and v.run.status
    end
    local r1, r2 = spin(one), spin(two)
    post({ jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = 5 } }, one)
    eq(state(r1), "cancelled", "a cancel stops its own client's run")
    eq(state(r2), "running", "and not the other's of the same number")
    F.http("POST", "/runs/" .. tostring(r2) .. "/cancel", {})
    eq((F.http("DELETE", "/mcp/code")), 405, "a session is not ended by its client")
  end
  -- BBONE-175: the same runs over /runs, and their events on GET /events
  do
    local ev = root .. "/runs.sse"
    local rtok
    do
      local code = F.shc(string.format("cd %q && %s %q serve pair --scope read </dev/null", root, F.env, F.bin)):match("#pair=(%x+)")
      local raw = F.sh(string.format("curl -s --max-time 60 -X POST -H %s %s", F.q("Authorization: Bearer " .. tostring(code)), F.q(F.base .. "/pair")))
      local okj, v = pcall(json.decode, raw)
      rtok = okj and type(v) == "table" and v.token
      ck(rtok, "a read token for /runs")
    end
    local function as_reader(method, path)
      local raw = F.sh(string.format("curl -s --max-time 60 -X %s -H %s -w '\\n%%{http_code}' %s", method,
        F.q("Authorization: Bearer " .. tostring(rtok)), F.q(F.base .. path)))
      local text, code = raw:match("^(.*)\n(%d%d%d)$")
      local okj, v = pcall(json.decode, text or "")
      return tonumber(code), okj and v or text
    end
    local pids = {}
    for name, tok in pairs({ [ev] = F.token, [ev .. ".read"] = rtok }) do
      local p = io.popen(string.format("curl -sN --max-time 300 -H %s %s >%s 2>/dev/null & echo $!",
        F.q("Authorization: Bearer " .. tostring(tok)), F.q(F.base .. "/events?topics=run:*"), F.q(name)))
      pids[#pids + 1] = p:read("l"); p:close()
      ck(F.wait_for(function() return (F.read(name) or "") ~= "" end), "a run:* stream opened")
    end
    local function events(run_id, path)
      local out = {}
      for l in (F.read(path or ev) or ""):gmatch("data: ([^\n]+)") do
        local okj, e = pcall(json.decode, l)
        if okj and type(e) == "table" and type(e.data) == "table" and e.data.run_id == run_id then out[#out + 1] = e end
      end
      return out
    end
    local function exec(args)
      local _, x = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = 16, method = "tools/call",
        params = { name = "exec", arguments = args } }, 60)
      return type(x) == "table" and x.result and x.result.structuredContent or {}
    end
    -- a program that prints, calls a tool and goes on until it is stopped
    local secret = "ghp_" .. string.rep("Ab1", 12)
    local spin = "-- the head " .. secret .. "\nprint('line one')\ntools.search('read')\n"
      .. "pcall(tools.call, 'read', { path = 'no/such' })\nprint('" .. secret .. "')\nprint('line two')\n"
      .. "pcall(tools.call, 'read', { path = 'no/such' })\nlocal i = 0; while true do i = i + 1; tools.search('q' .. i) end"
    local r = exec({ program = spin, intent = "watch me", goal = "a goal", wait_ms = 0, task_id = "seen" })
    eq(r.status, "running", "/runs: the run goes on")
    local row
    ck(F.wait_for(function()
      local _, l = F.http("GET", "/runs?status=running")
      for _, x in ipairs(type(l) == "table" and type(l.runs) == "table" and l.runs or {}) do if x.run_id == r.run_id then row = x end end
      return row and row.calls == 2
    end), "/runs lists it with its calls [" .. F.oneline(json.encode(row)) .. "]")
    row = row or {}
    eq(row.status, "running", "/runs: running")
    ck(tostring(row.caller):find("^human:"), "/runs: the caller")
    eq(r.caller, nil, "...whose name the reply leaves out")
    eq(row.intent, "watch me", "/runs: the intent")
    ck(tostring(row.program_head):find("^%-%- the head"), "/runs: the head of the program")
    eq(row.run_timeout_ms, 300000, "/runs: its time budget")
    ck((tonumber(row.remaining_ms) or 0) > 0 and row.remaining_ms <= 300000, "/runs: what is left of it")
    ck(math.type(row.started_at) == "integer" and (tonumber(row.elapsed_ms) or -1) >= 0, "/runs: when it started")
    ck(row.output == nil, "/runs: the list carries no output")
    local s1, one = F.http("GET", "/runs/" .. r.run_id)
    eq(s1, 200, "GET /runs/:id")
    ck(type(one) == "table" and one.run and tostring(one.run.output):find("line one\n.*line two"),
      "GET /runs/:id shows what a running program printed [" .. F.oneline(json.encode(one)) .. "]")
    ck(F.wait_for(function() return #events(r.run_id) >= 4 end), "run events reach GET /events")
    local kinds, printed = {}, {}
    for _, e in ipairs(events(r.run_id)) do
      kinds[#kinds + 1] = e.event
      if e.event == "run:output" then printed[#printed + 1] = e.data.text end
      if e.event == "run:tool_call" then
        eq(e.data.tool, "read", "run:tool_call names the tool"); eq(e.data.ok, false, "...and that it failed")
      end
    end
    eq(kinds[1], "run:start", "run:start comes first")
    ck(table.concat(kinds, " "):find("run:output.*run:tool_call.*run:output"), "output and calls in order [" .. table.concat(kinds, " ") .. "]")
    ck(table.concat(printed):find("line one", 1, true) and table.concat(printed):find("line two", 1, true), "run:output carries the text")
    -- a reader sees the run, a preview, and cannot stop it
    local s2, seen = as_reader("GET", "/runs/" .. r.run_id)
    eq(s2, 200, "a read token can look at a run")
    eq((as_reader("POST", "/runs/" .. r.run_id .. "/cancel")), 403, "...and cannot cancel it")
    ck(F.wait_for(function() return #events(r.run_id, ev .. ".read") >= 3 end), "a read token gets run events")
    for _, e in ipairs(events(r.run_id, ev .. ".read")) do ck(e.event ~= "run:output", "...without run:output") end
    -- cancel
    local s3, gone = F.http("POST", "/runs/" .. r.run_id .. "/cancel", {})
    eq(s3, 200, "POST /runs/:id/cancel")
    eq(type(gone) == "table" and gone.cancelled, true, "cancel: it was running")
    eq(type(gone) == "table" and gone.run and gone.run.status, "cancelled", "cancel: the run is cancelled")
    eq(type(gone) == "table" and gone.run and type(gone.run.cancelled_by) == "table" and gone.run.cancelled_by.principal, row.caller, "cancel: by whom")
    ck(F.wait_for(function() local es = events(r.run_id); return es[#es] and es[#es].event == "run:end" end), "run:end comes last")
    local es = events(r.run_id)
    eq(es[#es].data.status, "cancelled", "run:end: the status")
    _, one = F.http("GET", "/runs/" .. r.run_id)
    ck(type(one) == "table" and one.run and tostring(one.run.output):find("line two", 1, true), "a cancelled run keeps what it had printed")
    s3, gone = F.http("POST", "/runs/" .. r.run_id .. "/cancel", {})
    eq(type(gone) == "table" and gone.cancelled, false, "cancel again: it had ended")
    -- output is paged, and a reader gets its first 2 KB only
    local big = exec({ program = "return string.rep('x', 9000)", intent = "big" })
    local _, p1 = F.http("GET", "/runs/" .. tostring(big.run_id) .. "?page_bytes=5000")
    p1 = type(p1) == "table" and p1.run or {}
    eq(#tostring(p1.output), 5000, "a page of the output"); eq(p1.has_more, true, "...with more")
    local _, p2 = F.http("GET", "/runs/" .. tostring(big.run_id) .. "?cursor=" .. tostring(p1.next_cursor))
    p2 = type(p2) == "table" and p2.run or {}
    eq(#tostring(p2.output), 4000, "...and the rest from its cursor")
    _, seen = as_reader("GET", "/runs/" .. tostring(big.run_id) .. "?page_bytes=60000&cursor=" .. tostring(p1.next_cursor))
    seen = type(seen) == "table" and seen.run or {}
    eq(#tostring(seen.output), 2048, "a read token gets a preview")
    eq(seen.offset, 0, "...the start of it, whatever cursor it asks for"); eq(seen.next_cursor, nil, "...and no cursor")
    -- a run nobody follows still ends at its deadline
    local late = exec({ program = "local i = 0; while true do i = i + 1; tools.search('q' .. i) end", intent = "late", run_timeout_ms = 1500, wait_ms = 0 })
    ck(F.wait_for(function() local x = events(late.run_id); return x[#x] and x[#x].event == "run:end" end), "a run past its deadline ends with nobody asking")
    local x = events(late.run_id)
    eq(x[#x] and x[#x].data.status, "timeout", "...as a timeout")
    -- the secret in the program and its output is in no row, page or event
    local _, all = F.http("GET", "/runs")
    local _, page = F.http("GET", "/runs/" .. r.run_id)
    for what, v in pairs({ list = json.encode(all), page = json.encode(page), events = F.read(ev) or "" }) do
      ck(not v:find(secret, 1, true), "a credential is redacted in the " .. what)
    end
    eq((F.http("GET", "/runs/run-nope")), 404, "an unknown run is 404")
    eq((F.http("GET", "/runs?status=odd")), 400, "an unknown status is 400")
    eq((F.http("GET", "/runs/" .. tostring(big.run_id) .. "?cursor=" .. r.run_id .. "@0")), 400, "another run's cursor is 400")
    for _, pid in ipairs(pids) do os.execute("kill " .. pid .. " 2>/dev/null") end
  end
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 15, method = "tools/list" })
  local still = {}
  for _, t in ipairs(type(b) == "table" and b.result and b.result.tools or {}) do still[t.name] = true end
  ck(still.read and not still.exec, "POST /mcp keeps its own profile beside /mcp/code")
  -- BTEAM-67: one boggart_run call over HTTP returns the remote answer
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 6, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "answer me", wait_s = 60 } } }, 70)
  local rsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  eq(s, 200, "boggart_run over HTTP answers")
  eq(rsc.answer, "remote answer", "boggart_run over HTTP returns the turn's answer [" .. F.oneline(json.encode(b)) .. "]")
  eq(rsc.ok, true, "boggart_run over HTTP: ok")
  ck(rsc.job_id ~= nil and rsc.job_id ~= json.null, "boggart_run over HTTP names its job")
  ck(math.type(rsc.session_id) == "integer", "boggart_run over HTTP names the session it ran in")
  eq(b.result and b.result.content and b.result.content[1].text, "remote answer", "the text content is the answer")
  -- a turn that outlives the wait answers with the job id and how to follow it
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 7, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "take your time", wait_s = 1 } } })
  rsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  eq(rsc.accepted, true, "past wait_s: accepted [" .. F.oneline(json.encode(b)) .. "]")
  eq(rsc.still_running, true, "past wait_s: still_running")
  ck(rsc.answer == nil and rsc.job_id ~= nil, "past wait_s: the job id, no answer")
  ck(tostring(b.result and b.result.content[1].text):find("boggart_transcript", 1, true) ~= nil,
     "past wait_s: says how to follow the job")
  -- wait_s = 0 is the old contract: queued at once
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 8, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "queued only", wait_s = 0 } } })
  rsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  ck(rsc.accepted == true and rsc.still_running == nil and rsc.job_id ~= nil,
     "wait_s = 0 answers the job id at once [" .. F.oneline(json.encode(b)) .. "]")
  -- the queue is serial: a waited call behind both returns once they ended,
  -- so the thread checks below find it empty
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 9, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "after them", wait_s = 60 } } }, 70)
  rsc = type(b) == "table" and b.result and b.result.structuredContent or {}
  eq(rsc.answer, "done", "a waited call behind queued turns answers once they ended [" .. F.oneline(json.encode(b)) .. "]")
  -- boggart_run over HTTP takes the same door POST /prompt does: a session id
  -- must be an integer, and a thread's session queues through the thread
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 4, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "hi", session_id = "1; x" } } })
  ck(type(b) == "table" and b.result and b.result.isError == true
     and tostring(b.result.content[1].text):find("integer", 1, true) ~= nil,
     "boggart_run over HTTP refuses a non-integer session_id [" .. F.oneline(json.encode(b)) .. "]")
  -- an unknown session is refused before anything is queued (BTEAM-63); a real
  -- one that no thread owns is queued
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 10, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "hi", session_id = 99999, wait_s = 0 } } })
  ck(type(b) == "table" and b.result and b.result.isError == true
     and tostring(b.result.content[1].text):find("no session 99999", 1, true) ~= nil,
     "boggart_run over HTTP refuses an unknown session_id [" .. F.oneline(json.encode(b)) .. "]")
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 11, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "again", session_id = rsc.session_id, wait_s = 60 } } }, 70)
  eq(type(b) == "table" and b.result and b.result.structuredContent and b.result.structuredContent.answer, "done",
     "boggart_run over HTTP runs in a real session [" .. F.oneline(json.encode(b)) .. "]")
  -- a thread gets its session on its first turn
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "mcp door", prompt = "first", run = true,
    approvals = "headless" })
  eq(s, 201, "a thread opens for the door check [" .. F.oneline(json.encode(b)) .. "]")
  local tid = type(b) == "table" and type(b.thread) == "table" and b.thread.id or nil
  local function thread_now()
    local _, tb = F.http("GET", "/threads/" .. tostring(tid))
    return type(tb) == "table" and (type(tb.thread) == "table" and tb.thread or tb) or {}
  end
  local function idle()
    local t = thread_now()
    return (t.active_turn == nil or t.active_turn == json.null) and t or nil
  end
  local th = tid and F.wait_for(function() local t = idle(); return t and t.sid and t end, 300) or {}
  local tsid = math.tointeger(tonumber(th.sid))
  ck(tsid ~= nil, "the thread has a session after its first turn [" .. F.oneline(json.encode(tid and thread_now() or th)) .. "]")
  if tsid then
    s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 5, method = "tools/call",
      params = { name = "boggart_run", arguments = { prompt = "say it", session_id = tsid } } }, 70)
    local scx = type(b) == "table" and b.result and b.result.structuredContent or {}
    ck(type(b) == "table" and b.result and not b.result.isError, "boggart_run on a thread's session queues ["
       .. F.oneline(json.encode(b)) .. "]")
    eq(scx.thread_id, tid, "boggart_run on a thread's session goes through that thread")
    F.wait_for(idle, 300)
  end
  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", method = "notifications/initialized" })
  eq(s, 202, "a notification is 202")
  s = F.http("GET", "/mcp")
  eq(s, 405, "GET /mcp is 405 (no server stream)")
  F.sleep(0.3)
  eq(sys.stat(hmark), nil, "the HTTP bash made no marker")
end

F.finish(xpcall(body, debug.traceback))
