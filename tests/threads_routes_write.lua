-- tests/threads_routes_write.lua -- the /threads write routes over real HTTP
-- (BMUX-145 #5646-#5648, BMUX-140 #5634, BMUX-192, BMUX-237): `boggart serve`
-- on TCP, a scratch repository with a bare origin, the stand-in Messages API.
--
--   * POST /threads {title, prompt} opens an idle thread on boggart/a-* whose
--     diff counts the one file its turn wrote
--   * two parallel POST /threads get two worktrees, each with its own x.txt,
--     and neither the serve's cwd nor the source checkout is touched
--   * POST /prompt {cwd} is 400; POST /prompt {thread} grows that session
--   * a turn that spawns a child agent adds one checkpoint row, not two
--   * the diff modes: ?mode=uncommitted, ?mode=branch, /commits and one commit
--   * DELETE of a dirty thread is 409; ?discard=1 removes it with its hidden
--     refs and keeps its branch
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
  io.write("threads_routes_write: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL threads_routes_write: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/t15-rw-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local out, reqlog = root .. "/serve.log", root .. "/requests.jsonl"
local env = string.format("env -u BOGGART_SERVE_TOKEN HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=deny ANTHROPIC_API_KEY=test-key",
  root .. "/home", root .. "/bh")

-- the repository and its bare origin
local origin, repo = root .. "/origin.git", root .. "/repo"
sh("git init -q --bare -b main " .. q(origin))
sh("git init -q -b main " .. q(repo))
local G = "git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
write_file(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")
sh(G .. "remote add origin " .. q(origin)); sh(G .. "push -q -u origin main"); sh(G .. "remote set-head origin main")

-- what the stand-in model says, one entry per request, in order (the serve
-- runs turns one at a time, so the order is the queue's)
write_file(root .. "/script.json", json.encode({
  { tool_use = { id = "toolu_a", name = "write", input = { path = "a.txt", content = "a\n" } } },
  { text = "made a" },
  { tool_use = { id = "toolu_x1", name = "write", input = { path = "x.txt", content = "one\n" } } },
  { text = "x one" },
  { tool_use = { id = "toolu_x2", name = "write", input = { path = "x.txt", content = "two\n" } } },
  { text = "x two" },
  { text = "grown" },
  { tool_use = { id = "toolu_s", name = "spawn", input = { task = "child task: say hello" } } },
  -- held until the test has seen the child's first request: the parent's
  -- turn ending stops a child it never awaited (BMUX-206), and a child's
  -- turn runs on a worker actor that takes a moment to start. Whichever of
  -- the two asks first gets this reply; the other gets "done".
  { wait_file = root .. "/release-spawner", text = "spawned" },
  -- the rest get "done"
}))
local srv = io.popen(string.format("python3 %q %q 150 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", reqlog, root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local pid, base, token
local function stop_serve()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 80 and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) do sleep(0.1); waited = waited + 1 end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  pid = nil
end

local starts = 0
local function start_serve()
  starts = starts + 1
  out = root .. "/serve" .. starts .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, out), "r")
  pid = tonumber(p:read("l")); p:close()
  local waited = 0
  base, token = nil, nil
  while waited < 600 do
    local log = read_file(out) or ""
    base = log:match("serving on (http://127%.0%.0%.1:%d+)")
    token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
    if base and token then break end
    sleep(0.1); waited = waited + 1
  end
  return ck(base and token, "serve came up with a token banner [" .. oneline(read_file(out)) .. "]")
end

-- http(method, path, body?, opts?) -> status, decoded body (or raw text)
local function http(method, path, body, o)
  o = o or {}
  local auth = o.token == false and "" or ("-H " .. q("Authorization: Bearer " .. (o.token or token)))
  local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(type(body) == "string" and body or json.encode(body))) or ""
  local raw = sh(string.format("curl -s %s --max-time 60 -X %s %s %s -w '\\n%%{http_code}' %s",
    o.as_is and "--path-as-is" or "", method, auth, data, q(base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text, text
end

-- Waits and curls are sized for a loaded machine (ctest -j8 beside an outside
-- VM): a 10 s curl or 20 s of polls ran out there with nothing wrong, and a
-- DELETE that checkpoints, removes a worktree and drops refs needs more
-- (BTEST-40). They bound only a failure; a passing run is no slower.
local function wait_for(pred, tries)
  for _ = 1, math.max(tries or 600, 600) do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
  return nil
end

local function thread(id) local s, b = http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function idle(id) return wait_for(function() local t = thread(id); return t and t.active_turn == json.null and t end, 300) end

local function approve_all(id, turns_wanted)
  -- answer each parked write as it comes, until the thread is idle
  for _ = 1, 600 do
    local t = thread(id)
    if t and t.active_turn == json.null then return t end
    local st, bb = http("GET", "/threads/" .. id .. "/approvals")
    if st == 200 and bb.approvals[1] then
      http("POST", "/threads/" .. id .. "/approvals/" .. bb.approvals[1].request_id, { decision = "approve" })
    end
    sleep(0.1)
  end
end

local function files_of(d)
  local o = {}
  for _, f in ipairs(type(d) == "table" and d.files or {}) do o[#o + 1] = tostring(f.status) .. " " .. tostring(f.path) end
  table.sort(o)
  return table.concat(o, ",")
end

local function turns_of(id) local s, b = http("GET", "/threads/" .. id .. "/turns"); return s == 200 and b.turns or {} end
local function files_list(d)
  local o = {}
  for _, f in ipairs(type(d) == "table" and type(d.files) == "table" and d.files or {}) do o[#o + 1] = tostring(f.path) end
  table.sort(o); return table.concat(o, ",")
end
local function git(dir, args) return (sh("git -C " .. q(dir) .. " " .. args):gsub("%s+$", "")) end

local result_ok, err = xpcall(function()
  if not start_serve() then return end

  -- ---- #5646 POST /threads with a prompt -> an idle thread on boggart/a-*, one file --------
  local s, b = http("POST", "/threads", { repo = repo, title = "a", base = "main", prompt = "create a.txt" })
  eq(s, 201, "POST /threads with a prompt")
  local A = type(b) == "table" and b.thread or {}
  ck(type(b) == "table" and type(b.turn) == "table", "the prompt queued a turn")
  ck(approve_all(A.id) ~= nil, "A's turn ends [" .. oneline(read_file(out)) .. "]")
  local ta = idle(A.id) or {}
  eq(ta.state, "idle", "the thread is idle")
  ck(tostring(ta.branch):match("^boggart/a%-") ~= nil, "on branch boggart/a-* (" .. tostring(ta.branch) .. ")")
  local diffed = wait_for(function() local t = thread(A.id); return t and type(t.diff) == "table" and t.diff.files == 1 and t end, 100)
  ck(diffed, "diff.files = 1")
  eq(read_file(A.cwd .. "/a.txt"), "a\n", "a.txt is in A's worktree")

  -- ---- #5647 two parallel POST /threads: two worktrees, separate x.txt -----------------
  local p1 = io.popen(string.format("curl -s --max-time 20 -H %s -H 'content-type: application/json' --data-binary %s %s",
    q("Authorization: Bearer " .. token), q(json.encode({ repo = repo, title = "x1", base = "main", prompt = "write x" })), q(base .. "/threads")))
  local p2 = io.popen(string.format("curl -s --max-time 20 -H %s -H 'content-type: application/json' --data-binary %s %s",
    q("Authorization: Bearer " .. token), q(json.encode({ repo = repo, title = "x2", base = "main", prompt = "write x" })), q(base .. "/threads")))
  local r1, r2 = p1:read("a"), p2:read("a"); p1:close(); p2:close()
  local okb1, B1 = pcall(json.decode, r1); local okb2, B2 = pcall(json.decode, r2)
  B1 = okb1 and type(B1) == "table" and B1.thread or {}; B2 = okb2 and type(B2) == "table" and B2.thread or {}
  ck(B1.id and B2.id and B1.id ~= B2.id, "two threads [" .. oneline(r1) .. " / " .. oneline(r2) .. "]")
  ck(B1.cwd and B2.cwd and B1.cwd ~= B2.cwd, "two worktrees")
  for _ = 1, 600 do
    local t1, t2 = thread(B1.id), thread(B2.id)
    if t1 and t2 and t1.active_turn == json.null and t2.active_turn == json.null then break end
    for _, id in ipairs({ B1.id, B2.id }) do
      local st, bb = http("GET", "/threads/" .. id .. "/approvals")
      if st == 200 and bb.approvals[1] then
        http("POST", "/threads/" .. id .. "/approvals/" .. bb.approvals[1].request_id, { decision = "approve" })
      end
    end
    sleep(0.1)
  end
  local x1, x2 = read_file(B1.cwd .. "/x.txt"), read_file(B2.cwd .. "/x.txt")
  ck(x1 and x2 and x1 ~= x2 and ((x1 == "one\n" and x2 == "two\n") or (x1 == "two\n" and x2 == "one\n")),
    "each worktree has its own x.txt (" .. tostring(x1) .. "/" .. tostring(x2) .. ")")
  eq(read_file(root .. "/x.txt"), nil, "the serve's cwd is untouched")
  eq(read_file(repo .. "/x.txt"), nil, "the source checkout is untouched")

  -- ---- #5648 POST /prompt {cwd} -> 400; {thread} grows that session ---------------------
  eq((http("POST", "/prompt", { text = "hi", cwd = repo })), 400, "POST /prompt {cwd} -> 400")
  s, b = http("GET", "/threads/" .. A.id .. "/history")
  local before = type(b) == "table" and b.total or 0
  s, b = http("POST", "/prompt", { text = "grow A", thread = A.id })
  eq(s, 202, "POST /prompt {thread} accepted")
  ck(idle(A.id) ~= nil, "that turn ends")
  s, b = http("GET", "/threads/" .. A.id .. "/history")
  ck(type(b) == "table" and (b.total or 0) > before and json.encode(b.items):find("grow A", 1, true),
    "POST /prompt {thread} grew A's session (" .. tostring(before) .. " -> " .. tostring(type(b) == "table" and b.total) .. ")")

  -- ---- spawned child turns add no checkpoint rows (BMUX-140 #5634) --------------------------
  s, b = http("POST", "/threads", { repo = repo, title = "spawner", base = "main", prompt = "spawn a child" })
  eq(s, 201, "a thread whose turn spawns a child")
  local C = type(b) == "table" and b.thread or {}
  -- the child's own conversation opens with its task (the parent's later
  -- requests only carry it inside the spawn call)
  local function child_ran()
    for line in (read_file(reqlog) or ""):gmatch("[^\n]+") do
      local okj, r = pcall(json.decode, line)
      local m1 = okj and type(r) == "table" and type(r.messages) == "table" and r.messages[1]
      if m1 and m1.role == "user" and json.encode(m1.content):find("child task: say hello", 1, true) then return true end
    end
  end
  ck(wait_for(child_ran, 200), "the child agent ran (a request opens with its task)")
  write_file(root .. "/release-spawner", "")
  ck(approve_all(C.id) ~= nil, "C's turn ends")
  sleep(1)
  local tc = turns_of(C.id)
  eq(#tc, 2, "turns 0 and 1 only: the child's turn added no checkpoint row")

  -- ---- diff modes (BMUX-192): branch, uncommitted, commits, one commit ------------------
  s, b = http("POST", "/threads/" .. A.id .. "/commit", { message = "add a", confirm = true })
  eq(s, 202, "commit A")
  ck(wait_for(function() local t = thread(A.id); return t and t.op == json.null and t.dirty == false end, 100), "the commit lands")
  write_file(A.cwd .. "/u.txt", "u\n")
  s, b = http("GET", "/threads/" .. A.id .. "/diff?mode=uncommitted")
  eq(s == 200 and files_list(b), "u.txt", "uncommitted: only the file not committed yet")
  eq(type(b) == "table" and b.mode, "uncommitted", "the body names its mode")
  s, b = http("GET", "/threads/" .. A.id .. "/diff?mode=branch")
  eq(s == 200 and files_list(b), "a.txt,u.txt", "branch: everything against the base")
  eq((http("GET", "/threads/" .. A.id .. "/diff?mode=sideways")), 400, "an unknown mode -> 400")
  s, b = http("GET", "/threads/" .. A.id .. "/commits")
  local commits = type(b) == "table" and b.commits or {}
  eq(s == 200 and #commits, 1, "one commit on the thread")
  eq(commits[1] and commits[1].subject, "add a", "with its subject")
  s, b = http("GET", "/threads/" .. A.id .. "/commits/" .. tostring(commits[1] and commits[1].sha) .. "/diff")
  eq(s == 200 and files_list(b), "a.txt", "the commit's own change")
  local base_sha = git(repo, "rev-parse main")
  eq((http("GET", "/threads/" .. A.id .. "/commits/" .. base_sha .. "/diff")), 404, "a commit that is not the thread's -> 404")
  s, b = http("GET", "/threads/" .. A.id .. "/turns/1/diff")
  eq(s == 200 and files_list(b), "a.txt", "turn 1 is exactly a.txt")

  -- ---- DELETE: dirty -> 409; ?discard=1 -> removed, hidden refs gone, branch kept ------
  s, b = http("DELETE", "/threads/" .. A.id)
  eq(s, 409, "DELETE of a dirty thread -> 409")
  eq(type(b) == "table" and b.code, "dirty", "with code dirty")
  ck(git(repo, "for-each-ref refs/boggart/" .. A.id .. "/") ~= "", "A has hidden refs before removal")
  -- 'add a' is on no remote: BMUX-139's removal refuses that without ?force=1
  s, b = http("DELETE", "/threads/" .. A.id .. "?discard=1")
  eq(s, 409, "DELETE ?discard=1 with an unpushed commit -> 409")
  eq(type(b) == "table" and b.code, "unpushed", "with code unpushed")
  s, b = http("DELETE", "/threads/" .. A.id .. "?discard=1&force=1")
  eq(s, 200, "DELETE ?discard=1&force=1")
  eq(type(b) == "table" and b.thread and b.thread.state, "removed", "the thread is removed")
  eq(sys.stat(A.cwd), nil, "its worktree is gone")
  eq(git(repo, "for-each-ref --format='%(refname)' refs/boggart/" .. A.id .. "/"), "refs/boggart/" .. A.id .. "/final",
    "its turn and pre-revert refs are gone (BMUX-237); the removal's final checkpoint stays (BMUX-139)")
  ck(git(repo, "rev-parse --verify -q refs/heads/" .. tostring(ta.branch)) ~= "", "its branch is kept")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  threads_routes_write: create with a prompt, parallel threads, POST /prompt, child turns, diff modes, DELETE\n")
  os.exit(0)
end
io.write(string.format("FAIL threads_routes_write: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
