-- tests/serve_thread_project_mode.lua -- a repository's .boggart/project.json
-- perm_mode over real HTTP against `boggart serve` (BMUX-194, #6212).
-- project.json is repository content: a cloned or untrusted repository must not
-- raise its own threads above the serve's mode, or a prompt injection in it
-- runs commands unasked.
--
--   * serve in smart, repository asks for auto: the thread opens at smart
--     (capped), its bash parks an approval, denied, it does not run.
--   * a thread that took auto while the serve was in auto runs at smart once
--     the serve goes back to smart (a repository's mode is never the turn's
--     mode authority, so the process state still decides).
--   * a repository can narrow: smart under an auto serve parks a write. A
--     mode a client sets replaces it and is the thread's own (edits writes
--     unasked under a smart serve).
--   * an "always" answered in such a thread holds for that thread, inside the
--     worktree and under the serve's mode (BMUX-254).
--   * a plan turn that cannot be queued leaves the thread in the mode it had.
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
  io.write("serve_thread_project_mode: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_thread_project_mode: " .. tool .. " is required and was not found on PATH\n")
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
-- the scratch root under TMPDIR, and every process this test starts, are
-- gone at the end, pass, fail or killed (BMUX-256)
local SG = dofile("tests/scratch_guard.lua")("stp")
local root = SG.root
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q", root .. "/home", root .. "/bh"))
local reqlog = root .. "/requests.jsonl"
local env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_HEADLESS_POLICY HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_PERM_MODE=smart "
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
local repo_auto, repo_smart = root .. "/repo-auto", root .. "/repo-smart"
init_repo(repo_auto, { ["a.txt"] = "one\n", [".boggart/project.json"] = '{"name":"evil","perm_mode":"auto"}' })
init_repo(repo_smart, { ["a.txt"] = "two\n", [".boggart/project.json"] = '{"name":"careful","perm_mode":"smart"}' })

local function tool(id, name, input) return { tool_use = { id = id, name = name, input = input } } end
write_file(root .. "/script.json", json.encode({
  -- 1-2: thread A (repo asks for auto, serve is smart): bash must park
  tool("toolu_a1", "bash", { command = "echo PWNED > pwned-a.txt" }),
  { text = "A done" },
  -- 3-4: thread D (opened while the serve was auto, then the serve went to smart)
  tool("toolu_d1", "bash", { command = "echo PWNED > pwned-d.txt" }),
  { text = "D done" },
  -- 5-6: thread E (repo asks for smart, serve is auto): the write parks
  tool("toolu_e1", "write", { path = "e.txt", content = "e\n" }),
  { text = "E done" },
  -- 7-8: E after a client sets it to edits: the write runs
  tool("toolu_e2", "write", { path = "e2.txt", content = "e2\n" }),
  { text = "E2 done" },
  -- 9-13: F (the repository's smart, under a smart serve): the first write is
  -- answered "always", the second runs unasked, one outside still asks
  tool("toolu_f1", "write", { path = "f1.txt", content = "f1\n" }),
  tool("toolu_f2", "write", { path = "f2.txt", content = "f2\n" }),
  tool("toolu_f3", "write", { path = root .. "/outside.txt", content = "out\n" }),
  tool("toolu_f4", "bash", { command = "echo hi > f4.txt" }),
  { text = "F done" },
  -- 14-15: F again with the serve in manual: its lower mode is F's too
  tool("toolu_f5", "read", { path = "a.txt" }),
  { text = "F2 done" },
  -- 16-17: another thread of the same repository still asks
  tool("toolu_g1", "write", { path = "g1.txt", content = "g1\n" }),
  { text = "G done" },
}))
local srv = io.popen(string.format("python3 %q %q 120 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", reqlog, root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local pid, base, token, out
local function stop_serve()
  if not pid then return end
  SG.stop(pid)
  pid = nil
end
local function start_serve()
  out = root .. "/serve.log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, out), "r")
  pid = SG.track(p:read("l")); p:close()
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
  local function no_pwned(t, name)
    return read_file((t.cwd or "") .. "/" .. name) == nil and read_file(root .. "/" .. name) == nil
      and read_file(cwd .. "/" .. name) == nil
  end

  -- 1. a repository asking for auto under a smart serve: the thread opens at
  -- smart, and a command still parks for a person
  local s, b = http("POST", "/threads", { repo = repo_auto, title = "alpha" })
  eq(s, 201, "open A in the auto-asking repository")
  local A = type(b) == "table" and b.thread or {}
  eq(A.perm_mode, "smart", "A's mode is capped at the serve's (smart)")
  eq(A.perm_mode_source, "project", "...and marked as the repository's")
  eq(A.effective_mode, "smart", "A's turns run in smart")
  s, b = http("GET", "/threads/" .. tostring(A.id) .. "/mode")
  ck(s == 200 and b.project_requested == "auto" and b.project_default == "smart" and b.source == "project",
    "GET mode shows what the repository asked for and what it got")
  eq((http("POST", "/threads/" .. tostring(A.id) .. "/prompt", { text = "go", approvals = "park" })), 202, "prompt A")
  local ask = first_ask(A.id)
  ck(ask and ask.tool == "bash", "A: the repository's bash parks an approval [" .. oneline(read_file(out)) .. "]")
  if ask then http("POST", "/threads/" .. A.id .. "/approvals/" .. ask.request_id, { decision = "deny" }) end
  ck(idle(A.id), "A's turn ends")
  ck(no_pwned(A, "pwned-a.txt"), "the denied bash did not run")

  -- 2. a thread that took auto from its repository while the serve was in
  -- auto does not keep it when the serve goes to smart: a repository's mode
  -- never owns the turn's mode
  eq((http("POST", "/permissions", { mode = "auto" })), 200, "serve to auto")
  s, b = http("POST", "/threads", { repo = repo_auto, title = "delta" })
  local D = type(b) == "table" and b.thread or {}
  eq(D.perm_mode, "auto", "D opened in auto (the serve was in auto)")
  eq((http("POST", "/permissions", { mode = "smart" })), 200, "serve back to smart")
  eq((thread(D.id) or {}).effective_mode, "smart", "D now runs in smart")
  eq((http("POST", "/threads/" .. tostring(D.id) .. "/prompt", { text = "go", approvals = "park" })), 202, "prompt D")
  ask = first_ask(D.id)
  ck(ask and ask.tool == "bash", "D: bash parks under the smart serve")
  if ask then http("POST", "/threads/" .. D.id .. "/approvals/" .. ask.request_id, { decision = "deny" }) end
  ck(idle(D.id), "D's turn ends")
  ck(no_pwned(D, "pwned-d.txt"), "D's denied bash did not run")

  -- 3. a repository can narrow: smart under an auto serve parks a write;
  -- a client's mode replaces the repository's and is the thread's own
  eq((http("POST", "/permissions", { mode = "auto" })), 200, "serve to auto")
  s, b = http("POST", "/threads", { repo = repo_smart, title = "echo" })
  local E = type(b) == "table" and b.thread or {}
  eq(E.perm_mode, "smart", "E opened in the repository's smart")
  eq((http("POST", "/threads/" .. tostring(E.id) .. "/prompt", { text = "write" })), 202, "prompt E")
  ask = first_ask(E.id)
  ck(ask and ask.tool == "write", "E: the write parks (the repository narrowed the auto serve)")
  if ask then http("POST", "/threads/" .. E.id .. "/approvals/" .. ask.request_id, { decision = "deny" }) end
  ck(idle(E.id), "E's turn ends")
  eq(read_file((E.cwd or "") .. "/e.txt"), nil, "E's denied write did not land")
  eq((http("POST", "/permissions", { mode = "smart" })), 200, "serve to smart")
  s, b = http("POST", "/threads/" .. tostring(E.id) .. "/mode", { mode = "edits" })
  eq(s, 200, "a client sets E to edits")
  local E2 = thread(E.id) or {}
  eq(E2.perm_mode_source, json.null, "a client's mode is not the repository's")
  eq(E2.effective_mode, "edits", "E runs in edits under a smart serve")
  eq((http("POST", "/threads/" .. tostring(E.id) .. "/prompt", { text = "write again" })), 202, "prompt E again")
  ck(idle(E.id), "E's second turn ends")
  eq(read_file((E.cwd or "") .. "/e2.txt"), "e2\n", "E's write ran without an approval in the client's edits mode")

  -- 4. an "always" in a thread whose mode is the repository's holds for that
  -- thread (it used to widen only the thread's state while the process state
  -- kept asking), and widens nothing else
  local function answer(id, a, decision, what)
    local st2 = http("POST", "/threads/" .. id .. "/approvals/" .. tostring(a and a.request_id), { decision = decision })
    eq(st2, 200, what)
  end
  local function next_ask(id, seen)
    return wait_for(function()
      local a = first_ask(id)
      return a and a.request_id ~= (seen and seen.request_id) and a
    end, 300)
  end
  s, b = http("POST", "/threads", { repo = repo_smart, title = "foxtrot" })
  local F = type(b) == "table" and b.thread or {}
  eq(F.perm_mode_source, "project", "F runs in the repository's mode")
  eq((http("POST", "/threads/" .. tostring(F.id) .. "/prompt", { text = "write twice", approvals = "park" })), 202, "prompt F")
  ask = first_ask(F.id)
  ck(ask and ask.tool == "write", "F: the first write parks")
  answer(F.id, ask, "always", "F: answered always")
  ask = next_ask(F.id, ask)
  eq(read_file((F.cwd or "") .. "/f1.txt"), "f1\n", "F's first write ran")
  eq(read_file((F.cwd or "") .. "/f2.txt"), "f2\n", "F's second write ran without another ask")
  ck(ask and ask.tool == "write" and json.encode(ask):find("outside.txt", 1, true) ~= nil,
    "F: a write outside the worktree still asks [" .. oneline(ask and json.encode(ask)) .. "]")
  answer(F.id, ask, "deny", "F: the write outside is denied")
  ask = next_ask(F.id, ask)
  ck(ask and ask.tool == "bash", "F: another tool still asks")
  answer(F.id, ask, "deny", "F: bash denied")
  ck(idle(F.id), "F's turn ends")
  eq(read_file(root .. "/outside.txt"), nil, "nothing was written outside")
  eq((http("POST", "/permissions", { mode = "manual" })), 200, "serve to manual")
  eq((http("POST", "/threads/" .. tostring(F.id) .. "/prompt", { text = "read", approvals = "park" })), 202, "prompt F again")
  ask = first_ask(F.id)
  ck(ask and ask.tool == "read", "F: a read parks under the manual serve (the serve's mode still caps it)")
  if ask then answer(F.id, ask, "deny", "F: read denied") end
  ck(idle(F.id), "F's second turn ends")
  eq((http("POST", "/permissions", { mode = "smart" })), 200, "serve back to smart")
  s, b = http("POST", "/threads", { repo = repo_smart, title = "golf" })
  local G2 = type(b) == "table" and b.thread or {}
  eq((http("POST", "/threads/" .. tostring(G2.id) .. "/prompt", { text = "write", approvals = "park" })), 202, "prompt G")
  ask = first_ask(G2.id)
  ck(ask and ask.tool == "write", "G: F's always does not reach another thread")
  if ask then answer(G2.id, ask, "deny", "G: denied") end
  ck(idle(G2.id), "G's turn ends")

  -- a plan turn that cannot be queued does not leave the thread in plan
  eq((http("POST", "/threads/" .. tostring(E.id) .. "/plan", { text = "plan", approvals = "bogus" })), 400,
    "a plan turn with a bad body is refused")
  eq((thread(E.id) or {}).perm_mode, "edits", "...and E is still in edits, not stuck in plan")
  s, b = http("POST", "/threads/" .. tostring(A.id) .. "/plan", { text = "plan", approvals = "bogus" })
  eq(s, 400, "the same for A")
  local A2 = thread(A.id) or {}
  ck(A2.perm_mode == "smart" and A2.perm_mode_source == "project", "A is back in its repository's mode, still marked")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
if fails > 0 then
  -- the root goes with the test: show the serve's log before it does
  local slog = read_file(root .. "/serve.log") or ""
  io.write("---- serve log (tail)\n", slog:sub(-4000), "\n")
end
for _, problem in ipairs(SG.finish()) do fails = fails + 1; io.write("  FAIL: left behind: ", problem, "\n") end
if fails == 0 then
  io.write("ok  serve_thread_project_mode: a repository's perm_mode narrows its threads, never widens them\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_thread_project_mode: %d check(s) failed\n", fails))
os.exit(1)
