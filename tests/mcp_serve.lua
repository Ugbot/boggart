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
