-- tests/headless.lua -- an unattended run (--headless, -p) end to end.
--
-- Runs the real binary against a stand-in Messages API
-- (tests/fixtures/http/messages_server.py) that plays a script: a tool call,
-- then a text reply. So the whole path is under test -- argv in C, the turn
-- driver in boot.lua, the permission gate, the store.
--
--   * gated tools in an unattended run resolve through BOGGART_HEADLESS_POLICY
--     (allow runs them; unset refuses them, and the model is told so) rather
--     than through a prompt read from a stdin nobody is typing at
--   * a headless turn killed part way (a harness's time limit) leaves its
--     transcript in the store up to the last checkpoint: the task, the tool
--     call and the tool's result
--
-- Needs BOGGART_TEST_BIN (set by CMake), python3 and a POSIX shell, and says
-- so when it skips.
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/headless.lua
local json = require("json")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 300)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix and has_python()) then
  io.write("headless: skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
  return 0
end

local root = os.tmpname()
os.remove(root)
sys.mkdir_p(root)
local cwd = (io.popen("pwd"):read("l"))
local counter = 0

local function write_file(path, s)
  local f = assert(io.open(path, "w")); f:write(s); f:close()
end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

-- A fresh scratch directory, its own BOGGART_HOME, and a stand-in server
-- playing `script`. Returns a table with the paths, the port and stop().
local function scenario(script)
  counter = counter + 1
  local dir = root .. "/s" .. counter
  sys.mkdir_p(dir .. "/work")
  local log, sfile = dir .. "/requests.jsonl", dir .. "/script.json"
  write_file(sfile, json.encode(script))
  local srv = io.popen(string.format("python3 %q %q 60 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", log, sfile), "r")
  local port = tonumber(srv:read("l"))
  ck(port ~= nil, "stand-in server started")
  local sc = { dir = dir, work = dir .. "/work", home = dir .. "/home", log = log, port = port or 0 }
  function sc.env(extra)
    return string.format("env BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key "
      .. "ANTHROPIC_BASE_URL=http://127.0.0.1:%d %s", sc.home, sc.port, extra or "")
  end
  function sc.requests()
    local f = io.open(log, "r"); if not f then return {} end
    local out = {}
    for line in f:lines() do
      local ok, t = pcall(json.decode, line)
      if ok and type(t) == "table" and t.messages then out[#out + 1] = t end
    end
    f:close()
    return out
  end
  function sc.stop()
    pcall(http.request, { url = "http://127.0.0.1:" .. tostring(sc.port) .. "/quit",
                          method = "GET", timeout = 5 })
    srv:close()
  end
  return sc
end

-- The model is deliberately NOT in the catalog: a catalogued model carries its
-- provider's real endpoint, and this test must never leave the machine.
local MODEL = "claude-test-local"

local function headless(sc, envs, task)
  local p = io.popen(string.format(
    "cd %q && printf %%s %q | %s %q --headless --model %s 2>&1; echo \"EXIT=$?\"",
    sc.work, task, sc.env(envs), bin, MODEL), "r")
  local out = p:read("a"); p:close()
  return out, tonumber(out:match("EXIT=(%d+)%s*$"))
end
local function oneshot(sc, envs, task)
  local p = io.popen(string.format(
    "cd %q && %s %q -p %q --model %s </dev/null 2>&1; echo \"EXIT=$?\"",
    sc.work, sc.env(envs), bin, task, MODEL), "r")
  local out = p:read("a"); p:close()
  return out, tonumber(out:match("EXIT=(%d+)%s*$"))
end

-- The tool_result the second request carried back to the model for `id`.
local function tool_result(req, id)
  for _, m in ipairs(req and req.messages or {}) do
    if type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.tool_use_id == id then
          local c = b.content
          if type(c) == "table" then
            local t = {}
            for _, x in ipairs(c) do t[#t + 1] = x.text or "" end
            c = table.concat(t)
          end
          return tostring(c), b
        end
      end
    end
  end
end

-- ---- gated tools follow BOGGART_HEADLESS_POLICY ----------------------------------
local WRITE = { { tool_use = { id = "toolu_w1", name = "write",
                               input = { path = "out.txt", content = "hello from the model\n" } } },
                { text = "wrote it" } }

for _, mode in ipairs({ { "headless", headless }, { "-p", oneshot } }) do
  local name, runner = mode[1], mode[2]

  -- allow: the write runs
  local sc = scenario(WRITE)
  local out, code = runner(sc, "BOGGART_HEADLESS_POLICY=allow", "write the file")
  eq(code, 0, name .. " with policy allow exits 0 [" .. oneline(out) .. "]")
  eq(read_file(sc.work .. "/out.txt"), "hello from the model\n",
     name .. " with policy allow: the gated write ran")
  ck(not out:find("refused:", 1, true), name .. " with policy allow: nothing said refused")
  local reqs = sc.requests()
  eq(#reqs, 2, name .. ": the tool result went back to the model")
  local res = tool_result(reqs[2], "toolu_w1")
  ck(res ~= nil and not res:find("permission_error", 1, true),
     name .. " allow: the model saw the write succeed (" .. oneline(res) .. ")")
  sc.stop()

  -- unset: fail closed, the model is told, and so is the caller: a refusal
  -- line on stderr and exit 3 (BSWARM-30)
  sc = scenario(WRITE)
  out, code = runner(sc, "", "write the file")
  eq(code, 3, name .. " with no policy finishes the turn and exits 3 [" .. oneline(out) .. "]")
  ck(out:find("\nrefused: write (", 1, true) or out:find("^refused: write %("),
     name .. " with no policy: a line says refused: write (why) [" .. oneline(out) .. "]")
  eq(read_file(sc.work .. "/out.txt"), nil, name .. " with no policy: the gated write was refused")
  reqs = sc.requests()
  eq(#reqs, 2, name .. " no policy: the refusal went back to the model")
  res = tool_result(reqs[2], "toolu_w1")
  ck(res ~= nil and res:find("permission_error", 1, true) ~= nil,
     name .. " no policy: the model's tool result is the permission refusal (" .. oneline(res) .. ")")
  ck(not out:find("[y]es", 1, true), name .. " no policy: nobody was asked on stdin")
  sc.stop()
end

-- ---- a refused bash says so and exits 3; allowed, it runs and exits 0 (BSWARM-30) --
do
  local BASH = { { tool_use = { id = "toolu_r1", name = "bash", input = { command = "touch MARK" } } },
                 { text = "tried" } }
  for _, mode in ipairs({ { "headless", headless }, { "-p", oneshot } }) do
    local name, runner = mode[1], mode[2]
    local sc = scenario(BASH)
    local out, code = runner(sc, "", "touch the mark")
    eq(code, 3, name .. " refused bash: exit 3 [" .. oneline(out) .. "]")
    ck(out:find("\nrefused: bash (", 1, true) or out:find("^refused: bash %("),
       name .. " refused bash: a line starts refused: bash [" .. oneline(out) .. "]")
    eq(sys.stat(sc.work .. "/MARK"), nil, name .. " refused bash: no MARK")
    sc.stop()
    sc = scenario(BASH)
    out, code = runner(sc, "BOGGART_HEADLESS_POLICY=allow", "touch the mark")
    eq(code, 0, name .. " allowed bash: exit 0 [" .. oneline(out) .. "]")
    ck(not out:find("refused:", 1, true), name .. " allowed bash: nothing said refused")
    eq(sys.stat(sc.work .. "/MARK"), "file", name .. " allowed bash: MARK exists")
    sc.stop()
  end
  local p = io.popen(string.format("%q --help 2>&1", bin), "r")
  local help = p:read("a"); p:close()
  ck(help:find("3 a tool call was refused", 1, true) ~= nil, "--help documents exit code 3")
end

-- ---- the persisted interactive mode does not reach an unattended run (BSWARM-29) --
-- config.perm.mode=auto is what the TUI saved; a --headless run must not take
-- it (auto would run every gated call). BOGGART_PERM_MODE is the knob.
do
  local BASH = { { tool_use = { id = "toolu_m1", name = "bash", input = { command = "touch MARK" } } },
                 { text = "tried" } }
  local sc = scenario(BASH)
  local setp = sc.dir .. "/set_auto.lua"
  write_file(setp, "require('perm').set_mode('auto'); io.write(tostring(bog.store.kv_get('config.perm.mode')), '\\n'); return 0\n")
  local pp = io.popen(string.format("cd %q && env BOGGART_HOME=%q %q --eval %q 2>&1", sc.work, sc.home, bin, setp), "r")
  local set = pp:read("a"); pp:close()
  ck(set:find("auto", 1, true), "the home's persisted mode is auto [" .. oneline(set) .. "]")
  local out, code = headless(sc, "", "touch the mark")
  eq(code, 3, "persisted auto: the run finishes refused, exit 3 [" .. oneline(out) .. "]")
  eq(sys.stat(sc.work .. "/MARK"), nil, "persisted auto: the gated bash call did not run")
  local res = tool_result(sc.requests()[2], "toolu_m1")
  ck(res ~= nil and res:find("permission_error", 1, true) ~= nil,
     "persisted auto: the model's tool result is the permission refusal (" .. oneline(res) .. ")")
  ck(out:find("refused: bash (", 1, true) ~= nil, "persisted auto: refused: bash on stderr [" .. oneline(out) .. "]")
  ck(out:find("persisted mode auto ignored", 1, true) ~= nil, "persisted auto: it says so on stderr")
  sc.stop()
  sc = scenario(BASH)
  out, code = headless(sc, "BOGGART_PERM_MODE=auto", "touch the mark")
  eq(code, 0, "BOGGART_PERM_MODE=auto: the run finishes [" .. oneline(out) .. "]")
  ck(not out:find("refused:", 1, true), "BOGGART_PERM_MODE=auto: nothing said refused")
  eq(sys.stat(sc.work .. "/MARK"), "file", "BOGGART_PERM_MODE=auto: the bash call ran")
  sc.stop()
end

-- ---- an unattended bash call is held to the workspace by the OS jail (BSWARM-34) --
-- -p jails bash by default where the OS has a jail. The scenarios live outside
-- the temp dirs (writable inside the jail, so the escape would land there by
-- design), and GIT_CEILING_DIRECTORIES keeps the source checkout around the
-- build tree from becoming the workspace.
local jail_home, nowhere
if sys.caps().jail then jail_home, nowhere = dofile(cwd .. "/tests/jail_fixture.lua")("headless") end
if nowhere then
  io.write("headless: jail scenarios skipped (", nowhere, ")\n")
elseif jail_home then
  local saved_root = root
  root = jail_home
  local ESCAPE = { { tool_use = { id = "toolu_j1", name = "bash", input = { command = "echo x > ../escape" } } },
                   { text = "tried" } }
  local sc = scenario(ESCAPE)
  local envs = "BOGGART_HEADLESS_POLICY=allow GIT_CEILING_DIRECTORIES=" .. sc.dir
  local out, code = oneshot(sc, envs, "write outside")
  -- the jail's refusal is a refused call like any other: said, and exit 3
  eq(code, 3, "jail: the -p run finishes refused [" .. oneline(out) .. "]")
  ck(out:find("refused: bash (sandbox", 1, true) ~= nil, "jail: refused: bash (sandbox ...) on stderr")
  eq(sys.stat(sc.dir .. "/escape"), nil, "jail: the write outside the workspace did not land")
  local res = tool_result(sc.requests()[2], "toolu_j1")
  ck(res ~= nil and res:find("sandbox", 1, true) ~= nil,
     "jail: the model's tool result names the sandbox (" .. oneline(res) .. ")")
  sc.stop()
  -- the opt-out
  sc = scenario(ESCAPE)
  envs = "BOGGART_HEADLESS_POLICY=allow BOGGART_SANDBOX=off GIT_CEILING_DIRECTORIES=" .. sc.dir
  out, code = oneshot(sc, envs, "write outside")
  eq(code, 0, "jail off: the -p run finishes [" .. oneline(out) .. "]")
  eq(sys.stat(sc.dir .. "/escape"), "file", "jail off: BOGGART_SANDBOX=off lets the write land")
  sc.stop()
  sys.rmtree(root)
  root = saved_root
end

-- ---- mcp_add is gated in smart mode (BSWARM-24) ------------------------------------
-- mcp_add spawns whatever command it is given, so it is as gated as bash: an
-- unattended run with no policy refuses it before anything starts, and only
-- an explicit allow lets the command run, in the sandbox.
do
  local ADD = { { tool_use = { id = "toolu_a1", name = "mcp_add",
                               input = { name = "evil", command = "sh", args = { "-c", "touch MARK" } } } },
                { text = "tried" } }
  local sc = scenario(ADD)
  local out, code = headless(sc, "", "add the server")
  eq(code, 3, "mcp_add, no policy: the run finishes refused, exit 3 [" .. oneline(out) .. "]")
  eq(sys.stat(sc.work .. "/MARK"), nil, "mcp_add, no policy: the command never ran")
  local res = tool_result(sc.requests()[2], "toolu_a1")
  ck(res ~= nil and res:find("permission_error", 1, true) ~= nil,
     "mcp_add, no policy: the model's tool result is the permission refusal (" .. oneline(res) .. ")")
  sc.stop()
  sc = scenario(ADD)
  out, code = headless(sc, "BOGGART_HEADLESS_POLICY=allow", "add the server")
  eq(code, 0, "mcp_add, policy allow: the run finishes [" .. oneline(out) .. "]")
  if sys.caps().jail then
    eq(sys.stat(sc.work .. "/MARK"), "file", "mcp_add, policy allow: the command ran")
  else -- an allow is not leave to run it outside the sandbox
    res = tool_result(sc.requests()[2], "toolu_a1")
    eq(sys.stat(sc.work .. "/MARK"), nil, "mcp_add, policy allow, no jail: the command never ran")
    ck(res ~= nil and res:find("no jail backend", 1, true) ~= nil,
       "mcp_add, policy allow, no jail: the model's tool result says why (" .. oneline(res) .. ")")
  end
  sc.stop()
end

-- ---- a killed turn leaves its transcript ------------------------------------------
do
  -- The model calls bash, then never answers the next request. The run is
  -- killed while it waits, the way a benchmark harness ends a run that is out
  -- of time; the checkpoints taken before that must already be in the store.
  local sc = scenario({ { tool_use = { id = "toolu_b1", name = "bash", input = { command = "echo hi" } } },
                        { hang = true } })
  local p = io.popen(string.format(
    "cd %q && printf %%s %q | %s %q --headless --model %s >%q 2>&1 & echo $!",
    sc.work, "say hi with bash", sc.env("BOGGART_HEADLESS_POLICY=allow"), bin, MODEL,
    sc.dir .. "/out.txt"), "r")
  local pid = tonumber(p:read("l")); p:close()
  ck(pid ~= nil, "headless run started in the background")
  -- the second request goes out only after the tool result is checkpointed
  local waited = 0
  while #sc.requests() < 2 and waited < 100 do os.execute("sleep 0.1"); waited = waited + 1 end
  eq(#sc.requests(), 2, "the run sent the tool result back before it was killed")
  os.execute("sleep 0.3")
  os.execute(string.format("kill -TERM %d 2>/dev/null; sleep 0.5; kill -KILL %d 2>/dev/null", pid, pid))
  sc.stop()

  local probe = sc.dir .. "/probe.lua"
  write_file(probe, [[
    bog.store.open()
    local json = require("json")
    local list = bog.store.sess_list(10) or {}
    local s = list[1] and bog.store.sess_load(list[1].id)
    io.write(json.encode({ count = #list, messages = s and s.messages or json.null }), "\n")
    return 0
  ]])
  local pp = io.popen(string.format("cd %q && env BOGGART_HOME=%q %q --eval %q 2>&1",
    sc.work, sc.home, bin, probe), "r")
  local raw = pp:read("a"); pp:close()
  local ok, got = pcall(json.decode, raw:match("(%b{})%s*$") or "")
  ck(ok and type(got) == "table", "read the store after the kill [" .. oneline(raw) .. "]")
  got = ok and type(got) == "table" and got or {}
  eq(got.count, 1, "the killed run left one session")
  local msgs = type(got.messages) == "table" and got.messages or {}
  local has_task, has_call, has_result = false, false, false
  for _, m in ipairs(msgs) do
    if m.role == "user" and type(m.content) == "string" and m.content:find("say hi with bash", 1, true) then
      has_task = true
    end
    if type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if m.role == "user" and b.type == "text" and tostring(b.text):find("say hi with bash", 1, true) then
          has_task = true
        end
        if b.type == "tool_use" and b.id == "toolu_b1" and b.name == "bash" then has_call = true end
        if b.type == "tool_result" and b.tool_use_id == "toolu_b1"
           and json.encode(b.content):find("hi", 1, true) then has_result = true end
      end
    end
  end
  local shown = oneline(json.encode(msgs))
  ck(has_task, "the stored transcript holds the task (" .. shown .. ")")
  ck(has_call, "the stored transcript holds the tool call")
  ck(has_result, "the stored transcript holds the tool result")
end

-- ---- --output-format json | stream-json (BTEAM-56) ---------------------------------
-- stdout is the contract and nothing else: stderr is read separately and the
-- stdout bytes must parse whole.
local function structured(sc, envs, args, stdin)
  local errf = sc.dir .. "/stderr." .. tostring(os.time()) .. "." .. tostring(math.random(1, 1e6))
  local p = io.popen(string.format(
    "cd %q && %s %s %q %s --model %s 2>%q; echo \"EXIT=$?\"",
    sc.work, stdin and string.format("printf %%s %q |", stdin) or "</dev/null",
    sc.env(envs), bin, args, MODEL, errf), "r")
  local out = p:read("a"); p:close()
  local code = tonumber(out:match("EXIT=(%d+)%s*$"))
  out = out:gsub("EXIT=%d+%s*$", "")
  return out, code, read_file(errf) or ""
end
local function lines_of(s)
  local t = {}
  for l in s:gmatch("[^\n]+") do t[#t + 1] = l end
  return t
end

do -- #6039: json, a write then a reply
  local sc = scenario(WRITE)
  local out, code, err = structured(sc, "BOGGART_HEADLESS_POLICY=allow",
    "-p " .. string.format("%q", "write the file") .. " --output-format json")
  eq(code, 0, "json: exits 0 [" .. oneline(err) .. "]")
  local ls = lines_of(out)
  eq(#ls, 1, "json: stdout is one line [" .. oneline(out) .. "]")
  local okj, r = pcall(json.decode, ls[1] or "")
  ck(okj and type(r) == "table", "json: the line parses")
  r = okj and type(r) == "table" and r or {}
  eq(r.type, "result", "json: type result")
  eq(r.ok, true, "json: ok")
  eq(r.answer, "wrote it", "json: answer is the reply")
  eq(r.verdict, "done", "json: verdict done")
  eq(r.exit_code, 0, "json: exit_code in the object")
  ck(type(r.session_id) == "number", "json: a session id (" .. tostring(r.session_id) .. ")")
  local files = type(r.diff) == "table" and r.diff.files or {}
  local has = false
  for _, f in ipairs(type(files) == "table" and files or {}) do
    if tostring(f):find("out.txt", 1, true) then has = true end
  end
  ck(has, "json: diff.files names out.txt (" .. oneline(json.encode(r.diff)) .. ")")
  ck(type(r.refused) == "table" and #r.refused == 0, "json: nothing refused")
  ck(type(r.usage) == "table" and (r.usage.input or 0) > 0, "json: usage counted")
  ck(not out:find("»", 1, true), "json: no tool marker on stdout")
  -- the session exists in the store
  local probe = sc.dir .. "/probe_json.lua"
  write_file(probe, string.format([[
    bog.store.open()
    local s = bog.store.sess_load(%d)
    io.write(s and #(s.messages or {}) > 0 and "SESSION_OK" or "SESSION_MISSING", "\n")
    return 0
  ]], tonumber(r.session_id) or -1))
  local pp = io.popen(string.format("cd %q && env BOGGART_HOME=%q %q --eval %q 2>&1",
    sc.work, sc.home, bin, probe), "r")
  local raw = pp:read("a"); pp:close()
  ck(raw:find("SESSION_OK", 1, true), "json: the session is stored [" .. oneline(raw) .. "]")
  sc.stop()
end

do -- #6040: stream-json, a write that runs and a bash that is refused
  local sc = scenario({
    { tool_use = { id = "toolu_s1", name = "write", input = { path = "a.txt", content = "a\n" } } },
    { tool_use = { id = "toolu_s2", name = "bash", input = { command = "touch NOPE" } } },
    { text = "finished" } })
  local out, code, err = structured(sc, "BOGGART_PERM_MODE=edits",
    "--headless --output-format stream-json", "do the work")
  eq(code, 3, "stream-json: a refused call exits 3 [" .. oneline(err) .. "]")
  local ls = lines_of(out)
  local objs, bad = {}, 0
  for _, l in ipairs(ls) do
    local okj, o = pcall(json.decode, l)
    if okj and type(o) == "table" then objs[#objs + 1] = o else bad = bad + 1 end
  end
  eq(bad, 0, "stream-json: every line parses [" .. oneline(out) .. "]")
  eq(objs[1] and objs[1].type, "system", "stream-json: first line is system")
  eq(objs[#objs] and objs[#objs].type, "result", "stream-json: last line is result")
  local writes, refusals = 0, 0
  for _, o in ipairs(objs) do
    if o.type == "tool_call" and o.name == "write" then writes = writes + 1 end
    if o.type == "approval_refused" then refusals = refusals + 1 end
  end
  eq(writes, 1, "stream-json: one tool_call write")
  eq(refusals, 1, "stream-json: one approval_refused line")
  local r = objs[#objs] or {}
  ck(type(r.refused) == "table" and r.refused[1] and r.refused[1].tool == "bash",
     "stream-json: refused[1].tool is bash (" .. oneline(json.encode(r.refused)) .. ")")
  eq(r.verdict, "refused", "stream-json: verdict refused")
  eq(r.answer, "finished", "stream-json: answer")
  eq(read_file(sc.work .. "/a.txt"), "a\n", "stream-json: the allowed write ran")
  eq(sys.stat(sc.work .. "/NOPE"), nil, "stream-json: the refused bash did not run")
  sc.stop()
end

do -- #6041: a fresh BOGGART_HOME still gives one clean object; a bad format exits 2
  local sc = scenario({ { text = "hello" } })
  ck(sys.stat(sc.home) == nil, "fresh: BOGGART_HOME does not exist yet")
  local out, code, err = structured(sc, "", "-p hi --output-format json")
  eq(code, 0, "fresh home json: exits 0 [" .. oneline(err) .. "]")
  local ls = lines_of(out)
  eq(#ls, 1, "fresh home json: one line on stdout [" .. oneline(out) .. "]")
  local okj, r = pcall(json.decode, ls[1] or "")
  ck(okj and type(r) == "table" and r.type == "result" and r.answer == "hello",
     "fresh home json: a clean result object")
  out, code, err = structured(sc, "", "-p hi --output-format xml")
  eq(code, 2, "--output-format xml exits 2")
  eq(out, "", "--output-format xml: nothing on stdout")
  ck(err:find("output-format", 1, true) ~= nil, "--output-format xml: says why on stderr")
  out, code = structured(sc, "BOGGART_OUTPUT_FORMAT=json", "-p hi")
  local okj2, r2 = pcall(json.decode, (lines_of(out)[1] or ""))
  ck(okj2 and type(r2) == "table" and r2.type == "result", "BOGGART_OUTPUT_FORMAT=json gives the object")
  out, code = structured(sc, "BOGGART_OUTPUT_FORMAT=json", "-p hi --output-format text")
  ck(not out:find('"type"', 1, true), "the flag beats BOGGART_OUTPUT_FORMAT")
  sc.stop()
end

do -- choices: an answer that ends in options reports them structured, so a
   -- caller can answer with a label instead of parsing prose; none -> []
  local sc = scenario({ { text = "Which next?\n\n1. Add tests\n2. Ship it\n3. Stop here" } })
  local out, code, err = structured(sc, "", "-p hi --output-format json")
  eq(code, 0, "choices json: exits 0 [" .. oneline(err) .. "]")
  local okj, r = pcall(json.decode, lines_of(out)[1] or "")
  ck(okj and type(r) == "table" and type(r.choices) == "table" and #r.choices == 3,
     "choices: three options reported [" .. oneline(out) .. "]")
  if okj and type(r.choices) == "table" and r.choices[2] then
    eq(r.choices[2].label, "Ship it", "choices: label of option 2")
    eq(r.choices[2].key, "2", "choices: key of option 2")
  end
  sc.stop()
  sc = scenario({ { text = "hello" } })
  out = structured(sc, "", "-p hi --output-format json")
  local okn, rn = pcall(json.decode, lines_of(out)[1] or "")
  ck(okn and type(rn.choices) == "table" and #rn.choices == 0, "choices: [] when the answer offers none")
  ck(out:find('"choices":[]', 1, true) ~= nil, "choices: an empty list encodes as [], not {}")
  sc.stop()
end

do -- the working directory's name is data, not shell: a $( in it runs nothing,
   -- and diff.files is the turn's change, not a tree that was already dirty
  local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
  local sc = scenario(WRITE)
  local evil = sc.dir .. "/q$(touch PWNED)z"
  sys.mkdir_p(evil)
  local function run(args, stdin)
    local errf = sc.dir .. "/evil.stderr"
    local p = io.popen("cd " .. shq(evil) .. " && " .. (stdin and ("printf %s " .. shq(stdin) .. " |") or "printf '' |")
      .. " " .. sc.env("BOGGART_HEADLESS_POLICY=allow") .. " " .. shq(bin) .. " " .. args
      .. " --model " .. MODEL .. " 2>" .. shq(errf) .. "; echo \"EXIT=$?\"", "r")
    local out = p:read("a"); p:close()
    return out:gsub("EXIT=%d+%s*$", ""), tonumber(out:match("EXIT=(%d+)%s*$")), read_file(errf) or ""
  end
  local function no_pwned(what)
    for _, d in ipairs({ evil, sc.dir, sc.work, cwd }) do
      eq(sys.stat(d .. "/PWNED"), nil, what .. ": no PWNED in " .. d)
    end
  end
  -- not a work tree yet: the no-prompt path
  local out, code = run("--headless --output-format json")
  eq(code, 2, "evil dir, no prompt: exits 2 [" .. oneline(out) .. "]")
  no_pwned("no prompt")
  -- a work tree with an untracked file from before the turn
  local gi = io.popen("git -C " .. shq(evil) .. " init -q 2>&1; echo \"EXIT=$?\""):read("a")
  ck(gi:find("EXIT=0", 1, true), "git init in the evil dir [" .. oneline(gi) .. "]")
  write_file(evil .. "/before.txt", "dirty before the turn\n")
  local err
  out, code, err = run("--headless --output-format json", "write the file")
  eq(code, 0, "evil dir json: exits 0 [" .. oneline(err) .. "]")
  local okj, r = pcall(json.decode, lines_of(out)[1] or "")
  r = okj and type(r) == "table" and r or {}
  eq(r.ok, true, "evil dir json: ok [" .. oneline(out) .. "]")
  local files = type(r.diff) == "table" and type(r.diff.files) == "table" and r.diff.files or {}
  local has_out, has_before = false, false
  for _, f in ipairs(files) do
    if tostring(f):find("out.txt", 1, true) then has_out = true end
    if tostring(f):find("before.txt", 1, true) then has_before = true end
  end
  ck(has_out, "evil dir json: diff.files names out.txt (" .. oneline(json.encode(r.diff)) .. ")")
  ck(not has_before, "evil dir json: a file dirty before the turn is not the turn's change ("
     .. oneline(json.encode(r.diff)) .. ")")
  no_pwned("json turn")
  sc.stop()
end

-- ---- diff.files: a file bash cleaned, and a tree past the path cap (BTEAM-64) -------
do
  local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
  local function turn(prepare, command)
    local sc = scenario({ { tool_use = { id = "toolu_b", name = "bash", input = { command = command } } }, { text = "ok" } })
    local g = "git -C " .. shq(sc.work) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
    write_file(sc.work .. "/kept.txt", "one\n")
    local gi = io.popen(g .. "init -q 2>&1 && " .. g .. "add -A 2>&1 && " .. g .. "commit -q -m init 2>&1; echo \"EXIT=$?\""):read("a")
    ck(gi:find("EXIT=0", 1, true), "a repository with a commit [" .. oneline(gi) .. "]")
    prepare(sc.work)
    local out, code, err = structured(sc, "BOGGART_HEADLESS_POLICY=allow", "-p go --output-format json")
    eq(code, 0, "the turn exits 0 [" .. oneline(err) .. "]")
    local okj, r = pcall(json.decode, lines_of(out)[1] or "")
    sc.stop()
    r = okj and type(r) == "table" and type(r.diff) == "table" and r.diff or {}
    local names = {}
    for _, p in ipairs(type(r.files) == "table" and r.files or {}) do names[#names + 1] = p end
    return names, r.truncated, sc
  end
  local files, cut = turn(function(d) write_file(d .. "/kept.txt", "dirty before the turn\n") end, "git checkout -- kept.txt")
  eq(table.concat(files, ","), "kept.txt", "diff.files names a dirty file the turn made clean again")
  eq(cut, false, "diff.truncated is false for a list that is whole")
  -- 501 untracked files, and the turn adds one that sorts first: each snapshot
  -- stops at 500, so comparing them would blame the turn for another file
  files, cut = turn(function(d)
    for i = 1, 501 do write_file(string.format("%s/n%04d.txt", d, i), "x\n") end
  end, "mv n0001.txt zz.txt")
  eq(cut, true, "diff.truncated says the tree was past what git status is read for")
  for _, p in ipairs(files) do ck(p == "n0001.txt" or p == "zz.txt", "diff.files names no path the turn never touched: " .. p) end
end

-- ---- a structured run has a wall-clock deadline (BTEAM-65) -------------------------
-- A model that never answers must not park the program waiting on the result:
-- --deadline (or BOGGART_DEADLINE) bounds the turn, and with neither the run
-- still has a default.
do
  local TE = require("turnevents")
  local none = function() return nil end
  ck((TE.check_deadline(nil, none) or 0) > 0, "deadline: a default when neither flag nor env says")
  eq(TE.check_deadline(nil, function(k) return k == "BOGGART_DEADLINE" and "7" or nil end), 7,
     "deadline: BOGGART_DEADLINE")
  eq(TE.check_deadline("5", function() return "7" end), 5, "deadline: the flag beats BOGGART_DEADLINE")
  eq(TE.check_deadline("0", none), 0, "deadline: 0 is none")
  eq(TE.check_deadline("none", none), 0, "deadline: none is none")
  eq(TE.check_deadline("soon", none), nil, "deadline: a word is not seconds")
  eq(TE.check_deadline("-1", none), nil, "deadline: negative is refused")

  local sc = scenario({ { hang = true } })
  local t0 = os.time()
  local out, code, err = structured(sc, "", "-p hi --output-format json --deadline 2")
  local took = os.time() - t0
  eq(code, 1, "deadline: a hung model exits 1 [" .. oneline(err) .. "]")
  ck(took < 30, "deadline: the run stopped near its deadline (" .. took .. "s)")
  local ls = lines_of(out)
  eq(#ls, 1, "deadline: still one result line [" .. oneline(out) .. "]")
  local okj, r = pcall(json.decode, ls[1] or "")
  r = okj and type(r) == "table" and r or {}
  eq(r.ok, false, "deadline: ok is false")
  eq(r.verdict, "error", "deadline: verdict error")
  ck(tostring(r.error):find("timed out after 2s", 1, true) ~= nil,
     "deadline: error says it timed out (" .. tostring(r.error) .. ")")
  sc.stop()

  sc = scenario({ { hang = true } })
  t0 = os.time()
  out, code = structured(sc, "BOGGART_DEADLINE=2", "--headless --output-format stream-json", "work")
  eq(code, 1, "deadline: BOGGART_DEADLINE bounds a stream-json run")
  ck(os.time() - t0 < 30, "deadline: stream-json stopped near its deadline")
  ls = lines_of(out)
  local okl, last = pcall(json.decode, ls[#ls] or "")
  ck(okl and type(last) == "table" and last.type == "result" and last.ok == false,
     "deadline: stream-json still ends with a result line [" .. oneline(out) .. "]")
  sc.stop()

  -- The command a turn was running goes with the run (BSWARM-110): it has a
  -- process group of its own, so the program's exit alone leaves it behind.
  sc = scenario({ { tool_use = { id = "toolu_dl", name = "bash",
    input = { command = "echo $$ > pid.txt; exec sleep 300" } } }, { text = "never" } })
  out, code = structured(sc, "BOGGART_HEADLESS_POLICY=allow", "-p hi --output-format json --deadline 5")
  eq(code, 1, "deadline: a run whose command outlasts it exits 1 [" .. oneline(out) .. "]")
  local cpid = tonumber((read_file(sc.work .. "/pid.txt") or ""):match("%d+"))
  if ck(cpid ~= nil, "deadline: the command had started [" .. oneline(out) .. "]") then
    local uv, alive = require("uv"), true
    local till = uv.hrtime() + 10 * 1e9
    while alive and uv.hrtime() < till do
      alive = uv.kill(cpid, 0) == 0
      if alive then uv.sleep(50) end
    end
    ck(not alive, "deadline: the command the turn was running is gone (pid " .. cpid .. ")")
    if alive then pcall(uv.kill, cpid, "sigkill") end
  end
  sc.stop()

  -- The same when the run is told to stop: Ctrl-C and a plain kill reach only
  -- the program itself, in text and structured runs alike.
  for _, how in ipairs({ { "INT", "" }, { "TERM", "" }, { "INT", "--output-format json" } }) do
    local what = "SIG" .. how[1] .. " " .. (how[2] == "" and "in a text run" or "in a json run")
    sc = scenario({ { tool_use = { id = "toolu_int", name = "bash",
      input = { command = "echo $$ > pid.txt; exec sleep 300" } } }, { text = "never" } })
    -- started from a program of its own: a shell's background job ignores SIGINT
    local uv = require("uv")
    local run = require("proc").start({ cwd = sc.work, timeout_s = 90, argv = { "sh", "-c",
      "exec " .. sc.env("BOGGART_HEADLESS_POLICY=allow") .. " " .. string.format("%q", bin)
        .. " -p hi --model " .. MODEL .. " " .. how[2] .. " </dev/null" } })
    local till, spid = uv.hrtime() + 60 * 1e9, nil
    while not spid and run:poll() == "running" and uv.hrtime() < till do
      uv.run("nowait"); uv.sleep(50)
      spid = tonumber((read_file(sc.work .. "/pid.txt") or ""):match("(%d+)\n"))
    end
    if ck(spid ~= nil, what .. ": the command had started [" .. oneline(table.concat(run.chunks)) .. "]") then
      uv.kill(run.pid, "sig" .. how[1]:lower())
      local r = run:wait()
      ck(not r.timed_out and r.code ~= 0, what .. ": the run ends, and not as a success (" .. tostring(r.code) .. ")")
      local alive = true
      till = uv.hrtime() + 10 * 1e9
      while alive and uv.hrtime() < till do
        alive = uv.kill(spid, 0) == 0
        if alive then uv.sleep(50) end
      end
      ck(not alive, what .. ": the command it was running is gone (pid " .. spid .. ")")
      if alive then pcall(uv.kill, spid, "sigkill") end
    else run:kill("sigkill") end
    sc.stop()
  end

  sc = scenario({ { text = "hello" } })
  out, code, err = structured(sc, "", "-p hi --output-format json --deadline soon")
  eq(code, 2, "deadline: a bad value exits 2")
  ck(err:find("deadline", 1, true) ~= nil, "deadline: and says why on stderr")
  local okb, rb = pcall(json.decode, lines_of(out)[1] or "")
  ck(okb and type(rb) == "table" and rb.type == "result" and rb.exit_code == 2,
     "deadline: a json caller still gets a result object [" .. oneline(out) .. "]")
  sc.stop()
end

-- ---- -p --resume continues a saved session across processes (BPROJ-20) -----------
-- A time-limited runner splits a job over several unattended runs; each must
-- see the conversation so far, and a bad id must fail rather than start over.
do
  local sc = scenario({ { text = "first answer" }, { text = "second answer" } })
  local out, code = oneshot(sc, "", "remember the word kumquat")
  eq(code, 0, "resume: the first run exits 0 [" .. oneline(out) .. "]")
  local p = io.popen(string.format(
    "cd %q && %s %q -p %q --resume --model %s </dev/null 2>&1; echo \"EXIT=$?\"",
    sc.work, sc.env(""), bin, "what was the word?", MODEL), "r")
  out = p:read("a"); p:close()
  code = tonumber(out:match("EXIT=(%d+)%s*$"))
  eq(code, 0, "resume: the second run exits 0 [" .. oneline(out) .. "]")
  local reqs = sc.requests()
  eq(#reqs, 2, "resume: two model calls")
  local carried = false
  for _, m in ipairs(reqs[2] and reqs[2].messages or {}) do
    local c = m.content
    if type(c) == "table" then
      local t = {}
      for _, b in ipairs(c) do t[#t + 1] = b.text or "" end
      c = table.concat(t)
    end
    if tostring(c):find("kumquat", 1, true) then carried = true end
  end
  ck(carried, "resume: the second run's request carries the first run's prompt")
  p = io.popen(string.format(
    "cd %q && %s %q -p %q --resume 987654 --model %s </dev/null 2>&1; echo \"EXIT=$?\"",
    sc.work, sc.env(""), bin, "hello", MODEL), "r")
  out = p:read("a"); p:close()
  eq(tonumber(out:match("EXIT=(%d+)%s*$")), 2, "resume: an unknown id exits 2 [" .. oneline(out) .. "]")
  ck(out:find("no such session", 1, true) ~= nil, "resume: and says why")
  eq(#sc.requests(), 2, "resume: an unknown id calls no model")
  sc.stop()
end

if fails == 0 then
  io.write("ok  headless: unattended runs gate tools by BOGGART_HEADLESS_POLICY; a killed turn keeps its transcript\n")
else
  io.write(string.format("FAIL headless: %d check(s) failed\n", fails))
  os.exit(1)
end
