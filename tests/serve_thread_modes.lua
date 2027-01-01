-- tests/serve_thread_modes.lua -- per-thread permission modes (BMUX-194),
-- plan mode (BMUX-195) and the agent's questions (BMUX-197) over real HTTP
-- against `boggart serve` (TCP, its generated token), a scratch repository
-- with a bare origin, and the stand-in Messages API
-- (tests/fixtures/http/messages_server.py).
--
--   * the serve runs with BOGGART_PERM_MODE=auto; thread A is opened in mode
--     'edits': its write runs without asking, its bash parks an approval.
--     Thread B is set to 'smart': its write parks. A thread opened in a repo
--     whose .boggart/project.json sets perm_mode starts in that mode.
--   * POST /threads/A/plan: the turn is offered read tools only and the plan
--     system text, a write it tries is refused, and its last message is the
--     plan (GET /threads/A/plan). POST /threads/A/plan/accept puts A back in
--     'edits' and runs the plan as the next prompt, which writes.
--   * a `choose` call in B's turn parks a question: question:asked with the
--     options and thread_id, GET /threads/B/questions, POST /threads/B/answer
--     resumes the turn with the answer, which is in the thread's history. A
--     question nobody answers expires at its deadline and the model is told.
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
local json = require("json")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix) then
  io.write("serve_thread_modes: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_thread_modes: " .. tool .. " is required and was not found on PATH\n")
    os.exit(1)
  end
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function sleep(s) os.execute("sleep " .. s) end

local cwd = (io.popen("pwd"):read("l"))
local root = dofile("tests/scratch_guard.lua").dir("stm")
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local reqlog = root .. "/requests.jsonl"
local env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_HEADLESS_POLICY HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_PERM_MODE=auto "
  .. "ANTHROPIC_API_KEY=test-key", root .. "/home", root .. "/bh")

local function init_repo(path, files)
  sh("git init -q -b main " .. q(path))
  for name, body in pairs(files) do
    sys.mkdir_p((path .. "/" .. name):gsub("/[^/]+$", ""))
    write_file(path .. "/" .. name, body)
  end
  local G = "git -C " .. q(path) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  sh(G .. "add -A"); sh(G .. "commit -q -m init")
end
local origin, repo, repo2 = root .. "/origin.git", root .. "/repo", root .. "/repo2"
sh("git init -q --bare -b main " .. q(origin))
init_repo(repo, { ["a.txt"] = "one\n" })
sh("git -C " .. q(repo) .. " remote add origin " .. q(origin))
init_repo(repo2, { ["a.txt"] = "two\n", [".boggart/project.json"] = '{"name":"r2","perm_mode":"edits"}' })

local function tool(id, name, input) return { tool_use = { id = id, name = name, input = input } } end
write_file(root .. "/script.json", json.encode({
  -- 1-3: thread A (edits): a write that runs, a bash that asks
  tool("toolu_a1", "write", { path = "a-edit.txt", content = "edited\n" }),
  tool("toolu_a2", "bash", { command = "echo ran > bash.txt" }),
  { text = "A done" },
  -- 4-5: thread B (smart): a write that asks
  tool("toolu_b1", "write", { path = "b.txt", content = "b\n" }),
  { text = "B done" },
  -- 6-7: A's plan turn: a write is refused, then the plan
  tool("toolu_p1", "write", { path = "plan.txt", content = "too early\n" }),
  { text = "PLAN:\n1. write plan.txt saying planned\n2. done" },
  -- 8-9: the accepted plan runs
  tool("toolu_x1", "write", { path = "plan.txt", content = "planned\n" }),
  { text = "executed" },
  -- 10-11: B asks a question, answered over HTTP
  tool("toolu_q1", "choose", { prompt = "Which colour?", options = { { label = "red" }, { label = "blue" } } }),
  { text = "blue it is" },
  -- 12-13: B asks again; nobody answers
  tool("toolu_q2", "choose", { prompt = "Still there?", options = { { label = "yes" }, { label = "no" } } }),
  { text = "carried on" },
}))
local srv = io.popen(string.format("python3 %q %q 170 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", reqlog, root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local pid, base, token, out
local starts = 0
local function stop_serve()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 80 and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) do sleep(0.1); waited = waited + 1 end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  pid = nil
end
local function start_serve()
  starts = starts + 1
  out = root .. "/serve" .. starts .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, out), "r")
  pid = tonumber(p:read("l")); p:close()
  for _ = 1, 200 do
    local log = read_file(out) or ""
    base = log:match("serving on (http://127%.0%.0%.1:%d+)")
    token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
    if base and token then break end
    sleep(0.1)
  end
  return ck(base and token, "serve came up [" .. oneline(read_file(out)) .. "]")
end

local function http(method, path, body)
  local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(type(body) == "string" and body or json.encode(body))) or ""
  local raw = sh(string.format("curl -s --max-time 10 -X %s -H %s %s -w '\\n%%{http_code}' %s",
    method, q("Authorization: Bearer " .. token), data, q(base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end
local function wait_for(pred, tries)
  for _ = 1, tries or 200 do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
  return nil
end
local function thread(id) local s, b = http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function idle(id) return wait_for(function() local t = thread(id); return t and t.active_turn == json.null and t end, 300) end
local function first_ask(id)
  return wait_for(function()
    local st, bb = http("GET", "/threads/" .. id .. "/approvals")
    return st == 200 and bb.approvals[1]
  end, 300)
end
local function requests()
  local list = {}
  for line in (read_file(reqlog) or ""):gmatch("[^\n]+") do
    local okj, v = pcall(json.decode, line)
    if okj then list[#list + 1] = v end
  end
  return list
end
local function tool_names(req)
  local n = {}
  for _, t in ipairs(type(req) == "table" and req.tools or {}) do n[#n + 1] = t.name end
  return "," .. table.concat(n, ",") .. ","
end
local function system_text(req)
  local s = req and req.system
  if type(s) == "string" then return s end
  local parts = {}
  for _, b in ipairs(type(s) == "table" and s or {}) do parts[#parts + 1] = tostring(b.text or "") end
  return table.concat(parts, "\n")
end
local function events(id)
  local s, b = http("GET", "/threads/" .. id .. "/events/log?since=0")
  return s == 200 and b.events or {}
end
local function find_event(id, name)
  for _, e in ipairs(events(id)) do if e.event == name then return e end end
end

local result_ok, err = xpcall(function()
  if not start_serve() then return end

  -- ---- BMUX-194: modes per thread ----------------------------------------------
  eq((http("POST", "/threads", { repo = repo, title = "bad", mode = "yolo" })), 400, "an unknown mode -> 400")
  local s, b = http("POST", "/threads", { repo = repo, title = "alpha", mode = "edits" })
  eq(s, 201, "open A in edits")
  local A = type(b) == "table" and b.thread or {}
  eq(A.perm_mode, "edits", "A's own mode")
  eq(A.effective_mode, "edits", "A's turns run in edits")
  s, b = http("POST", "/threads", { repo = repo, title = "bravo" })
  local B = type(b) == "table" and b.thread or {}
  eq(B.perm_mode, json.null, "B has no mode of its own")
  eq(B.effective_mode, "auto", "B follows the serve's mode (BOGGART_PERM_MODE=auto)")
  eq((http("POST", "/threads/" .. B.id .. "/mode", { mode = "nope" })), 400, "set an unknown mode -> 400")
  s, b = http("POST", "/threads/" .. B.id .. "/mode", { mode = "smart" })
  eq(s, 200, "set B to smart")
  eq(type(b) == "table" and b.mode, "smart", "B is smart")
  s, b = http("GET", "/threads/" .. B.id .. "/mode")
  ck(s == 200 and b.mode == "smart" and b.effective == "smart" and #b.modes == 6, "GET mode lists the six modes")
  s, b = http("POST", "/threads", { repo = repo2, title = "charlie" })
  local C = type(b) == "table" and b.thread or {}
  eq(C.perm_mode, "edits", "a thread in a repo whose project.json sets perm_mode starts in it")
  s, b = http("PATCH", "/threads/" .. C.id, { mode = "manual" })
  eq(s == 200 and b.thread.perm_mode, "manual", "PATCH sets the mode too")
  ck(find_event(C.id, "thread:mode") ~= nil, "a mode change is on the thread's log")

  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "edit and run" })
  eq(s, 202, "prompt A")
  local ask = first_ask(A.id)
  ck(ask and ask.tool == "bash", "A (edits): the write ran unasked and bash parked [" .. oneline(read_file(out)) .. "]")
  eq(read_file((A.cwd or "") .. "/a-edit.txt"), "edited\n", "A's write landed without an approval")
  if ask then http("POST", "/threads/" .. A.id .. "/approvals/" .. ask.request_id, { decision = "deny" }) end
  ck(idle(A.id), "A's turn ends")
  eq(read_file((A.cwd or "") .. "/bash.txt"), nil, "the denied bash did not run")

  s = http("POST", "/threads/" .. B.id .. "/prompt", { text = "write b" })
  eq(s, 202, "prompt B")
  ask = first_ask(B.id)
  ck(ask and ask.tool == "write", "B (smart) under an auto serve: the write parked")
  if ask then http("POST", "/threads/" .. B.id .. "/approvals/" .. ask.request_id, { decision = "deny" }) end
  ck(idle(B.id), "B's turn ends")
  eq(read_file((B.cwd or "") .. "/b.txt"), nil, "B's denied write did not land")

  -- ---- BMUX-195: plan mode -------------------------------------------------------
  eq((http("GET", "/threads/" .. A.id .. "/plan")), 404, "no plan yet -> 404")
  eq((http("POST", "/threads/" .. A.id .. "/plan/accept")), 409, "accept with no plan -> 409")
  local before = #requests()
  s, b = http("POST", "/threads/" .. A.id .. "/plan", { text = "plan the plan file" })
  eq(s, 202, "a plan turn is accepted")
  eq((thread(A.id) or {}).perm_mode, "plan", "A is in plan mode for it")
  local t = idle(A.id)
  ck(t ~= nil, "the plan turn ends")
  local reqs = requests()
  local preq = reqs[before + 1]
  ck(preq and tool_names(preq):find(",read,") and not tool_names(preq):find(",write,")
    and not tool_names(preq):find(",bash,"), "the plan turn offers read tools only (" .. tool_names(preq) .. ")")
  ck(system_text(preq):find("PLAN MODE", 1, true), "the plan turn carries the plan system text")
  eq(read_file((A.cwd or "") .. "/plan.txt"), nil, "the write the plan turn tried was refused")
  s, b = http("GET", "/threads/" .. A.id .. "/plan")
  eq(s, 200, "GET plan")
  local plan = type(b) == "table" and b.plan or {}
  eq(plan.state, "proposed", "the plan is proposed")
  ck(tostring(plan.text):find("1. write plan.txt", 1, true), "the plan is the turn's last message")
  ck(find_event(A.id, "thread:plan") ~= nil, "thread:plan is on the log")
  ck(t and type(t.plan) == "table" and t.plan.state == "proposed", "the thread view carries the plan state")
  s, b = http("POST", "/threads/" .. A.id .. "/plan/accept")
  eq(s, 202, "accept the plan")
  eq(type(b) == "table" and b.mode, "edits", "accepting restores the mode A had before plan")
  ck(type(b) == "table" and type(b.turn) == "table", "accepting queues the execute turn")
  ck(idle(A.id), "the execute turn ends")
  eq(read_file((A.cwd or "") .. "/plan.txt"), "planned\n", "the plan ran in edits mode")
  reqs = requests()
  local xreq = reqs[before + 3]
  ck(json.encode(xreq and xreq.messages or {}):find("Carry out this plan", 1, true)
    and json.encode(xreq and xreq.messages or {}):find("write plan.txt saying planned", 1, true),
    "the execute turn's prompt carries the plan")
  s, b = http("GET", "/threads/" .. A.id .. "/plan")
  eq(type(b) == "table" and b.plan and b.plan.state, "accepted", "the plan is marked accepted")

  -- ---- BMUX-197: questions ---------------------------------------------------------
  eq((http("POST", "/threads/" .. B.id .. "/answer", { key = "a" })), 404, "no open question -> 404")
  s = http("POST", "/threads/" .. B.id .. "/prompt", { text = "ask me" })
  eq(s, 202, "prompt B to ask")
  local qn = wait_for(function()
    local st, bb = http("GET", "/threads/" .. B.id .. "/questions")
    return st == 200 and bb.questions[1]
  end, 300)
  ck(qn ~= nil, "the question is parked on B [" .. oneline(read_file(out)) .. "]")
  if qn then
    eq(qn.prompt, "Which colour?", "with its prompt")
    eq(#qn.options, 2, "and its options")
    eq(qn.options[2].key, "b", "keyed a/b")
    ck(type(qn.deadline) == "number" and qn.deadline > os.time(), "and a deadline")
    local ev = find_event(B.id, "question:asked")
    ck(ev and ev.data.thread_id == B.id and #ev.data.options == 2, "question:asked carries thread_id and options")
    eq((thread(B.id) or {}).pending_questions, 1, "the thread counts the open question")
    local gs, gb = http("GET", "/questions")
    ck(gs == 200 and gb.questions[1] and gb.questions[1].id == qn.id, "GET /questions lists it too")
    eq((http("POST", "/threads/" .. A.id .. "/questions/" .. qn.id, { key = "a" })), 404, "another thread's question -> 404")
    eq((http("POST", "/threads/" .. B.id .. "/answer", { key = "z" })), 400, "an option it does not have -> 400")
    s, b = http("POST", "/threads/" .. B.id .. "/answer", { key = "b" })
    eq(s, 200, "answer the question")
    eq(type(b) == "table" and b.answer and b.answer.label, "blue", "the answer is the option picked")
    eq((http("POST", "/threads/" .. B.id .. "/questions/" .. qn.id, { key = "a" })), 404, "a settled question -> 404")
  end
  ck(idle(B.id), "B's turn ends after the answer")
  s, b = http("GET", "/threads/" .. B.id .. "/history")
  ck(json.encode(type(b) == "table" and b.items or {}):find("you chose b) blue", 1, true),
    "the answer is in the thread's history")

  -- the next one is left alone until its deadline. Only this one has a short
  -- deadline: on a loaded machine the calls above take longer than it lasts.
  stop_serve()
  env = env .. " BOGGART_SERVE_QUESTION_TIMEOUT=2"
  if not start_serve() then return end
  s = http("POST", "/threads/" .. B.id .. "/prompt", { text = "ask again" })
  eq(s, 202, "prompt B to ask again")
  ck(wait_for(function() return find_event(B.id, "question:expired") end, 150),
    "an unanswered question expires at its deadline")
  ck(idle(B.id), "B's turn carries on and ends")
  s, b = http("GET", "/threads/" .. B.id .. "/history")
  ck(json.encode(type(b) == "table" and b.items or {}):find("Nobody answered", 1, true),
    "the model is told nobody answered")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
if fails == 0 then
  io.write("ok  serve_thread_modes: modes, plan and questions over real HTTP\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_thread_modes: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
