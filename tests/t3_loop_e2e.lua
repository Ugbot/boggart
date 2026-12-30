-- tests/t3_loop_e2e.lua -- the whole thread loop, end to end, in one test (BMUX-154).
--
-- The loop a person runs from one surface: open a thread on its own branch and
-- worktree, let an agent work in it, approve its write after reading the hunk,
-- see what it changed, commit, push, open a PR, remove the thread. Each piece
-- has its own tests; this one proves the pieces compose, because the failures
-- so far have sat in the seams. Every step goes through the threads/1 API on
-- `boggart serve` over a private unix socket (docs/serve-threads-api.md), the
-- contract every surface shares.
--
--   1. repo     temp repo with one commit and a bare remote
--   2. thread   POST /threads {repo, title, base}: a managed worktree under
--               BOGGART_HOME on a boggart/* branch, turn-0 checkpoint
--   3. fleet    POST /fleet/launch {worktree}: an agent in a second thread's
--               own worktree; its row carries the thread, branch and cwd
--               (BMUX-142); stopped, and that thread removed
--   4. turn     POST /threads/<id>/prompt {approvals: park}: one turn in the
--               worktree against the scripted stand-in Messages API
--   5. approve  the parked write ask carries the '+' hunk; approve it over
--               HTTP; the write lands in the worktree only
--   6. review   GET /threads/<id>/diff lists src/x.txt status A
--   7. commit   POST /threads/<id>/commit: 428 without confirm, then an op
--               whose commit carries the Boggart-Thread trailer
--   8. push     POST /threads/<id>/push: the bare remote has the branch at
--               that sha; the thread's event log has the whole story
--   9. restart  serve stop/start: GET /threads/<id> has the same id, branch,
--               session and diff.files, and the transcript is still there
--  10. pr       POST /threads/<id>/pr against a stubbed host (a fake gh named
--               by BOGGART_GH): 428 without confirm, then an op whose
--               result carries the URL; gh saw --head <branch> --base main;
--               the link is on the thread's prs (BTEAM-54, BMUX-233)
--  11. remove   DELETE /threads/<id>: 409 dirty while the worktree has
--               uncommitted changes, then removed; the branch is kept
--
-- A step whose route is not in this build prints
--   SKIP <step>: blocked by <KEY title>
-- and the run goes on; every step that can run is asserted. When a blocking
-- ticket lands, its step is filled in here (the harness grows one step per
-- ticket).
--
-- Everything stays on this machine: the model is a fixture
-- (tests/fixtures/http/messages_server.py), HOME and BOGGART_HOME are private
-- temp directories, and the serve socket lives under a short path.
--
-- Needs BOGGART_TEST_BIN, git, python3 and a POSIX shell; says so when it skips.
-- T3_E2E_ROOT=<dir, 0700> runs inside that directory and leaves it in place
-- (scripts/demo-t3-loop.sh uses this); otherwise a t3e2e-* directory is made
-- in TMPDIR and removed.
-- Run: BOGGART_TEST_BIN=$PWD/build/boggart build/boggart --eval tests/t3_loop_e2e.lua
local json = require("json")
local uv = require("uv")
local proc = require("proc")

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function have(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix and have("python3") and have("git")) then
  io.write("t3_loop_e2e: skipped (needs BOGGART_TEST_BIN, git, python3, a POSIX shell)\n")
  os.exit(77)
end

-- ---- the tickets each unbuilt step waits on --------------------------------
local BLOCKED = {
  ["BMUX-142"] = "Fleet launch takes worktree, model and thread_id; Fleet rows carry thread, branch and model",
  ["BTEAM-52"] = "Core ship verbs: lua/ship.lua commit/push with argv-only git and a dry-run plan",
  ["BMUX-144"] = "/threads read routes: GET /threads and GET /threads/:id with diff stats",
  ["BMUX-145"] = "/threads write routes: create, prompt, revert, resume, delete; POST /prompt can target a thread",
  ["BTEAM-54"] = "/pr command, Fleet 'pr' action and POST /threads/<id>/pr: push the branch and open a PR from one call",
}

local fails, asserted, skipped = 0, 0, 0
local current = "setup"
local failed_in = {}
local function ck(ok, msg)
  asserted = asserted + 1
  if not ok then
    fails = fails + 1; failed_in[current] = true
    io.write("  FAIL [", current, "]: ", msg, "\n")
  end
  return ok
end
local function eq(a, b, msg)
  return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b)))
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 400)) end
local function skip(step, ...)
  skipped = skipped + 1
  local why = {}
  for _, key in ipairs({ ... }) do why[#why + 1] = key .. " " .. (BLOCKED[key] or "") end
  io.write("SKIP ", step, ": blocked by ", table.concat(why, "; "), "\n")
end
local function pass(step, what)
  io.write(failed_in[step] and "FAIL " or "ok   ", step, ": ", what, "\n")
end

-- ---- the scratch world -----------------------------------------------------
local given_root = os.getenv("T3_E2E_ROOT")
local ROOT = given_root and given_root ~= "" and given_root or dofile("tests/scratch_guard.lua").dir("t3e2e")
ROOT = uv.fs_realpath(ROOT) or ROOT
assert(#ROOT < 60, "keep the root short: the serve socket must stay under 90 chars (" .. ROOT .. ")")
assert(uv.fs_chmod(ROOT, 448))
local HOME = ROOT .. "/h"
local BHOME = HOME .. "/.boggart"
local REPO = ROOT .. "/repo"
local BARE = ROOT .. "/remote.git"
local SOCK = ROOT .. "/s.sock"
for _, d in ipairs({ HOME, BHOME, REPO }) do sys.mkdir_p(d); uv.fs_chmod(d, 448) end
local FIXTURE = uv.cwd() .. "/tests/fixtures/http/messages_server.py"
-- Not in the catalog on purpose: a catalogued model carries its provider's
-- real endpoint, and this test must never leave the machine.
local MODEL = "claude-test-local"

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"EXIT=$?\"", "r")
  local out = p:read("a"); p:close()
  local code = tonumber(out:match("EXIT=(%d+)%s*$"))
  return (out:gsub("EXIT=%d+%s*$", "")), code
end
local GITENV = "env HOME=" .. q(HOME) .. " GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 "
local function git(dir, args)
  local out, code = sh(GITENV .. "git -C " .. q(dir) .. " " .. args)
  return (out:gsub("%s+$", "")), code
end

-- The stubbed PR host: a fake gh that records its argv (one per line) and
-- prints a pull request URL, as `gh pr create` does.
local GH, GH_ARGV = ROOT .. "/gh.sh", ROOT .. "/gh.argv"
local PR_URL = "https://github.com/e2e/repo/pull/42"
-- Only `pr create` is recorded: the serve's PR poll runs `pr view` on its own.
write_file(GH, "#!/bin/sh\n[ \"$1 $2\" = 'pr create' ] || exit 1\nprintf '%s\\n' \"$@\" > " .. q(GH_ARGV)
  .. "\necho " .. PR_URL .. "\n")
assert(uv.fs_chmod(GH, 448))

local server = { port = 0 }
local function env(extra)
  return "env HOME=" .. q(HOME) .. " BOGGART_HOME=" .. q(BHOME) .. " BOGGART_GH=" .. q(GH)
    .. " GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 ANTHROPIC_API_KEY=test-key"
    .. " ANTHROPIC_BASE_URL=http://127.0.0.1:" .. tostring(server.port) .. " " .. (extra or "")
end

-- ---- processes we own: the fixture server and serve -----------------------
local fixture_pipe
local function fixture_start(script)
  local sfile, log = ROOT .. "/script.json", ROOT .. "/requests.jsonl"
  write_file(sfile, json.encode(script))
  fixture_pipe = io.popen(string.format("python3 %q %q 120 %q", FIXTURE, log, sfile), "r")
  server.port = tonumber(fixture_pipe:read("l")) or 0
  server.log = log
  return server.port > 0
end
local function fixture_requests()
  local out = {}
  local f = io.open(server.log or "", "r"); if not f then return out end
  for line in f:lines() do
    local ok, t = pcall(json.decode, line)
    if ok and type(t) == "table" and t.messages then out[#out + 1] = t end
  end
  f:close(); return out
end
local function fixture_stop()
  if not fixture_pipe then return end
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(server.port) .. "/quit", method = "GET", timeout = 5 })
  fixture_pipe:close(); fixture_pipe = nil
end

local serve
-- A deadline only bounds a failure; a passing run returns as soon as fn
-- does, so it is set for a loaded machine (ctest -j8 beside other builds).
local function await(fn, label, seconds)
  local deadline = uv.hrtime() + (seconds or 60) * 1e9
  repeat uv.run("nowait"); if fn() then return true end; uv.sleep(20) until uv.hrtime() > deadline
  error((label or "deadline") .. (serve and ("\n" .. oneline(serve:result().out)) or ""))
end
local function serve_start(cwd)
  local Native = require("terminal.client")
  serve = proc.start("cd " .. q(cwd) .. " && exec " .. env("SHELL=/bin/sh") .. " " .. q(bin)
    .. " serve --socket " .. q(SOCK) .. " --model " .. MODEL, 120)
  await(function()
    local s = uv.fs_lstat(SOCK); return s and s.type == "socket" and s.mode & 63 == 0
  end, "serve socket")
  -- The client's own 5 s deadline is for an interactive surface. Here it
  -- only made a slow answer under a loaded machine a failure: DELETE runs a
  -- checkpoint commit, worktree removal and ref drops as git processes, and
  -- at load ~127 that alone passed 5 s. What is checked is the answer.
  local client = Native.new({ socket = SOCK, timeout_ms = 60000 })
  local function request(method, path, body)
    local done, why, value, status = false
    client:request(method, path, body, function(e, v, st) done, why, value, status = true, e, v, st end)
    await(function() return done end, method .. " " .. path, 65)
    return value, why, status
  end
  await(function() local v = request("GET", "/health"); return v and v.ok end, "serve /health")
  return { client = client, request = request }
end
local function serve_stop(s)
  if s and s.client then pcall(s.client.close, s.client) end
  if serve then
    pcall(uv.kill, serve.pid, "sigterm")
    local r = serve:wait()
    serve = nil
    return r
  end
end

-- ---- the loop ---------------------------------------------------------------
local S = {}   -- what earlier steps learnt: id, cwd, branch, sid, sha, files
local api      -- the running serve: { request = fn(method, path, body) }

-- exact: the route pattern itself; otherwise any route under that prefix
local function routes_have(path, exact)
  local v = api.request("GET", "/routes")
  for _, r in ipairs(v and v.routes or {}) do
    if r.path == path or (not exact and tostring(r.path):find(path, 1, true) == 1) then return true end
  end
  return false
end
-- One call: status, body. An error body is decoded too (why.response).
local function call(method, path, body)
  local v, why, status = api.request(method, path, body)
  if why then return status or 0, why.response or { error = why.message } end
  return status or 200, v or {}
end
local function get_thread()
  local st, b = call("GET", "/threads/" .. S.id)
  return st == 200 and b.thread or nil
end
local function wait_turn(label)
  local t
  await(function()
    t = get_thread()
    return t and (t.active_turn == nil or t.active_turn == json.null) and (t.pending_approvals or 0) == 0
  end, label, 60)
  return t
end
local function wait_op(op, label)
  local o
  await(function()
    local st, b = call("GET", "/threads/" .. S.id .. "/ops/" .. tostring(op))
    o = st == 200 and b.op or nil
    return o and o.state ~= "running"
  end, label, 60)
  return o
end

local function step_repo()
  current = "repo"
  local _, c1 = git(REPO, "init -q -b main")
  write_file(REPO .. "/README.md", "e2e\n")
  git(REPO, "config user.name 'E2E Person'")
  git(REPO, "config user.email e2e@example.invalid")
  git(REPO, "config commit.gpgsign false")
  local _, c2 = git(REPO, "add README.md")
  local _, c3 = git(REPO, "commit -q -m init")
  local _, c4 = sh(GITENV .. "git init -q --bare " .. q(BARE))
  local _, c5 = git(REPO, "remote add origin " .. q(BARE))
  local _, c6 = git(REPO, "push -q origin main")
  ck(c1 == 0 and c2 == 0 and c3 == 0 and c4 == 0 and c5 == 0 and c6 == 0,
     "temp repo, first commit and bare remote")
  S.base = git(REPO, "rev-parse HEAD")
  ck(S.base:match("^%x+$") ~= nil, "repo has a HEAD sha (" .. S.base .. ")")
  pass("repo", "temp repo with one commit and a bare remote")
end

local function step_thread()
  current = "thread"
  local st, b = call("POST", "/threads", { repo = REPO, title = "e2e", base = "main" })
  eq(st, 201, "POST /threads opens a thread [" .. oneline(json.encode(b)) .. "]")
  local t = b.thread or {}
  ck(type(t.id) == "string" and t.id:match("^t_[a-z2-7]+$") ~= nil, "thread id t_<base32> (" .. tostring(t.id) .. ")")
  ck(type(t.branch) == "string" and t.branch:match("^boggart/") ~= nil, "thread branch boggart/* (" .. tostring(t.branch) .. ")")
  eq(t.managed, true, "the thread has a managed worktree")
  eq(t.base_sha, S.base, "the thread records its base sha")
  eq(b.api, "threads/1", "the body names the contract")
  S.id, S.branch = t.id, t.branch
  S.cwd = t.cwd and (uv.fs_realpath(t.cwd) or t.cwd)
  ck(S.cwd ~= nil and uv.fs_stat(S.cwd) ~= nil, "the worktree exists (" .. tostring(S.cwd) .. ")")
  local bhome = uv.fs_realpath(BHOME) or BHOME
  ck(S.cwd ~= nil and S.cwd:find(bhome, 1, true) == 1,
     "the managed worktree lives under BOGGART_HOME, outside the repo (" .. tostring(S.cwd) .. ")")
  if not S.cwd then error("no worktree") end
  eq(git(S.cwd, "rev-parse --abbrev-ref HEAD"), S.branch, "the worktree is on the thread's branch")
  eq(git(S.cwd, "rev-parse HEAD"), S.base, "the branch starts at the base sha")
  local _, rc = git(REPO, "rev-parse --verify --quiet refs/boggart/" .. S.id .. "/turn-0")
  eq(rc, 0, "turn-0 checkpoint ref refs/boggart/" .. S.id .. "/turn-0")
  local lst, list = call("GET", "/threads")
  local listed
  for _, row in ipairs(list.threads or {}) do if row.id == S.id then listed = row end end
  ck(lst == 200 and listed ~= nil, "GET /threads lists the new thread")
  pass("thread", S.id .. " on " .. S.branch .. " in " .. S.cwd)
end

local function step_fleet()
  current = "fleet"
  if not routes_have("/threads") then return skip("fleet launch {worktree}", "BMUX-142") end
  local _, page = call("GET", "/fleet")
  local st, b = call("POST", "/fleet/launch", { host_id = page.host_id, client_id = "t3e2e", command_seq = 1,
    provider = "custom", name = "e2e-shell", cmd = "/bin/sh", args = { "-c", "IFS= read -r line" }, history = 0,
    worktree = { repo = REPO, base = "main" }, title = "fleet" })
  eq(st, 200, "POST /fleet/launch {worktree} [" .. oneline(json.encode(b)) .. "]")
  local id = b.thread_id
  if not ck(type(id) == "string" and id ~= S.id, "the launch opened a thread of its own") then return end
  local function row()
    local _, now = call("GET", "/fleet")
    for _, r in ipairs(now.agents or {}) do if r.id == b.agent_id then return r end end
  end
  local _, tb = call("GET", "/threads/" .. id)
  local t, r = tb.thread or {}, row() or {}
  eq(t.managed, true, "that thread has a managed worktree")
  ck(tostring(t.branch):match("^boggart/fleet%-") ~= nil, "on a branch named for the title (" .. tostring(t.branch) .. ")")
  eq(r.thread_id, id, "the Fleet row names the thread")
  eq(r.branch, t.branch, "and its branch")
  eq(r.cwd, t.cwd, "and runs in its worktree")
  st = call("POST", "/fleet/commands", { host_id = page.host_id, client_id = "t3e2e", command_seq = 2,
    agent_id = b.agent_id, generation = b.generation, action = "stop" })
  eq(st, 200, "stop the agent")
  await(function() local x = row(); return x and x.state == "stopped" end, "the agent stops")
  local gone, gb = call("DELETE", "/threads/" .. id)
  eq(gone, 200, "its clean thread is removed [" .. oneline(json.encode(gb)) .. "]")
  pass("fleet", tostring(b.agent_id) .. " worked in " .. tostring(t.branch))
end

local function step_turn()
  current = "turn"
  local st, b = call("POST", "/threads/" .. S.id .. "/prompt", { text = "create src/x.txt", approvals = "park" })
  eq(st, 202, "the prompt is accepted [" .. oneline(json.encode(b)) .. "]")
  eq(b.thread_id, S.id, "the turn names its thread")
  S.turn = b.turn and b.turn.id or b.id
  local st2 = call("POST", "/threads/" .. S.id .. "/prompt", { text = "again" })
  eq(st2, 409, "a second prompt while the turn is active is refused")
  pass("turn", "turn " .. tostring(S.turn) .. " queued in " .. S.id)
end

local function step_approve()
  current = "approve"
  local ask
  await(function()
    local st, b = call("GET", "/threads/" .. S.id .. "/approvals")
    ask = st == 200 and b.approvals and b.approvals[1] or nil
    return ask ~= nil
  end, "the write parks as an approval ask", 30)
  eq(ask.tool, "write", "the parked ask is the write")
  ck(tostring(ask.summary):find("src/x.txt", 1, true) ~= nil, "the ask summary names the file (" .. tostring(ask.summary) .. ")")
  local d = type(ask.diff) == "table" and ask.diff or {}
  ck(tostring(d.path):find("src/x.txt", 1, true) ~= nil, "the ask diff names the file (" .. tostring(d.path) .. ")")
  eq(d.added, 1, "the ask diff counts one added line")
  local row = d.hunk and d.hunk[1]
  eq(row and row[1], "+", "the hunk's row is an addition")
  eq(row and row[2], "hi", "the hunk carries the line the agent will write")
  eq(read_file(S.cwd .. "/src/x.txt"), nil, "nothing is written before the approval")
  local t = get_thread()
  eq(t and t.pending_approvals, 1, "the thread counts one pending approval")
  local st, ab = call("POST", "/threads/" .. S.id .. "/approvals/" .. ask.request_id, { decision = "approve" })
  eq(st, 200, "approve the write over HTTP [" .. oneline(json.encode(ab)) .. "]")
  t = wait_turn("the turn ends after the approval")
  local last = t.recent_turns and t.recent_turns[#t.recent_turns]
  eq(last and last.state, "done", "the turn finished")
  eq(read_file(S.cwd .. "/src/x.txt"), "hi\n", "the agent's write landed in the worktree")
  eq(read_file(REPO .. "/src/x.txt"), nil, "and not in the source checkout")
  eq(#fixture_requests(), 2, "the tool result went back to the model")
  ck(t.sid ~= nil, "the thread is bound to its session (" .. tostring(t.sid) .. ")")
  S.sid = t.sid
  pass("approve", "write approved with its hunk; session " .. tostring(S.sid))
end

local function step_review()
  current = "review"
  local st, v = call("GET", "/threads/" .. S.id .. "/diff")
  eq(st, 200, "GET /threads/<id>/diff")
  local files = {}
  for _, f in ipairs(v.files or {}) do files[#files + 1] = { path = f.path, status = f.status } end
  table.sort(files, function(a, b) return tostring(a.path) < tostring(b.path) end)
  eq(#files, 1, "one file changed")
  eq(files[1] and files[1].path, "src/x.txt", "the diff lists src/x.txt")
  eq(files[1] and files[1].status, "A", "as added")
  ck(tostring(v.patch):find("+hi", 1, true) ~= nil, "the patch carries the added line")
  local fst, fv = call("GET", "/threads/" .. S.id .. "/files/src/x.txt")
  ck(fst == 200 and tostring(fv.patch):find("+hi", 1, true) ~= nil, "the per-file diff carries the added line")
  S.files = files
  pass("review", json.encode(files))
end

local function step_commit()
  current = "commit"
  local st = call("POST", "/threads/" .. S.id .. "/commit", { message = "feat: x" })
  eq(st, 428, "a commit without confirm asks first")
  local st2, b = call("POST", "/threads/" .. S.id .. "/commit", { message = "feat: x", confirm = true })
  eq(st2, 202, "a confirmed commit is accepted [" .. oneline(json.encode(b)) .. "]")
  local op = b.op and (b.op.id or b.op) or nil
  local o = op and wait_op(op, "the commit op ends") or {}
  eq(o.state, "done", "the commit op is done (" .. tostring(o.error) .. ")")
  local head = git(S.cwd, "rev-parse HEAD")
  eq(o.result and o.result.sha, head, "the commit is the worktree HEAD")
  local msg = git(S.cwd, "log -1 --format=%B")
  ck(msg:find("feat: x", 1, true) ~= nil, "commit message kept")
  ck(msg:find("Boggart-Thread: " .. S.id, 1, true) ~= nil, "Boggart-Thread trailer [" .. oneline(msg) .. "]")
  eq(git(REPO, "rev-parse main"), S.base, "the source branch did not move")
  S.sha = head
  pass("commit", head .. " with Boggart-Thread: " .. S.id)
end

local function step_push()
  current = "push"
  if not S.sha then return skip("push (nothing committed)", "BTEAM-52") end
  local st, b = call("POST", "/threads/" .. S.id .. "/push", { confirm = true })
  eq(st, 202, "a confirmed push is accepted [" .. oneline(json.encode(b)) .. "]")
  local op = b.op and (b.op.id or b.op) or nil
  local o = op and wait_op(op, "the push op ends") or {}
  eq(o.state, "done", "the push op is done (" .. tostring(o.error) .. ")")
  eq(o.result and o.result.branch, S.branch, "the push names the thread branch")
  local remote_sha = sh(GITENV .. "git --git-dir=" .. q(BARE) .. " rev-parse refs/heads/" .. S.branch)
  eq((remote_sha:gsub("%s+$", "")), S.sha, "the bare remote has the thread branch at that sha")
  local main_sha = sh(GITENV .. "git --git-dir=" .. q(BARE) .. " rev-parse refs/heads/main")
  eq((main_sha:gsub("%s+$", "")), S.base, "the remote main did not move")
  -- The thread's own log tells the story a client renders.
  local _, log = call("GET", "/threads/" .. S.id .. "/events/log?since=0")
  local seen = {}
  for _, e in ipairs(log.events or {}) do
    seen[e.event] = true
    if e.event == "permission:ask" then S.ask_event_diff = e.data and e.data.diff end
  end
  for _, name in ipairs({ "thread:created", "thread:turn_queued", "thread:turn_start", "permission:ask",
                          "permission:resolved", "tool:before", "thread:turn_end", "thread:committed",
                          "thread:pushed" }) do
    ck(seen[name], "the thread's event log has " .. name)
  end
  ck(S.ask_event_diff and S.ask_event_diff.hunk ~= nil, "the permission:ask event carries the hunk")
  pass("push", S.branch .. " -> " .. BARE)
end

local function step_restart()
  current = "restart"
  local before = get_thread() or {}
  serve_stop(api)
  api = serve_start(REPO)
  local t
  -- diff is null after a start until git answers for the thread
  await(function()
    t = get_thread(); return t and type(t.diff) == "table" and t.diff ~= json.null and t.diff.files ~= nil
  end, "the thread's diff after restart", 30)
  eq(t.id, S.id, "GET /threads/<id> after restart: same id")
  eq(t.branch, S.branch, "GET /threads/<id> after restart: same branch")
  eq(t.cwd, before.cwd, "GET /threads/<id> after restart: same worktree")
  eq(tostring(t.sid), tostring(S.sid), "GET /threads/<id> after restart: same session")
  eq(t.diff.files, #S.files, "GET /threads/<id> after restart: same diff.files")
  eq(t.state, "idle", "the thread is idle after restart")
  -- the last turn's state is rebuilt from the row (BMUX-234)
  local rt = type(t.recent_turns) == "table" and t.recent_turns or {}
  local last = rt[#rt]
  eq(last and last.state, "done", "recent_turns after restart ends with the finished turn")
  eq(last and tostring(last.id), tostring(S.turn), "and it is the same turn")
  local st, h = call("GET", "/threads/" .. S.id .. "/history")
  ck(st == 200 and (h.total or 0) >= 4, "the transcript survived the restart (" .. tostring(h.total) .. " items)")
  local _, v = call("GET", "/threads/" .. S.id .. "/diff?format=stat")
  eq(#(v.files or {}), #S.files, "GET /threads/<id>/diff after restart: same files")
  pass("restart", "serve stop/start kept thread " .. S.id .. " and session " .. tostring(S.sid))
end

local function step_pr()
  current = "pr"
  if not routes_have("/threads/([^/]+)/pr", true) then return skip("pr (stub host)", "BTEAM-54") end
  if not S.sha then return skip("pr (nothing pushed)", "BTEAM-52") end
  local st = call("POST", "/threads/" .. S.id .. "/pr", { title = "feat: x" })
  eq(st, 428, "a pull request without confirm asks first")
  eq(read_file(GH_ARGV), nil, "and gh pr create did not run")
  local st2, b = call("POST", "/threads/" .. S.id .. "/pr", { title = "feat: x", confirm = true })
  eq(st2, 202, "a confirmed pull request is accepted [" .. oneline(json.encode(b)) .. "]")
  local op = b.op and (b.op.id or b.op) or nil
  local o = op and wait_op(op, "the pr op ends") or {}
  eq(o.state, "done", "the pr op is done (" .. tostring(o.error) .. ")")
  local r = type(o.result) == "table" and o.result or {}
  eq(r.url, PR_URL, "the op result carries the PR URL")
  eq(r.number, 42, "and its number")
  eq(r.head, S.branch, "the head is the thread branch")
  eq(r.base, "main", "the base is the remote's default branch")
  local argv = {}
  for line in (read_file(GH_ARGV) or ""):gmatch("[^\n]*") do argv[#argv + 1] = line end
  eq(table.concat(argv, " ", 1, math.min(#argv, 8)),
    "pr create --head " .. S.branch .. " --base main --title feat: x", "gh saw pr create --head/--base/--title")
  ck((read_file(GH_ARGV) or ""):find("Boggart-Thread: " .. S.id, 1, true) ~= nil, "the default body names the thread")
  local t = get_thread() or {}
  local prs = type(t.prs) == "table" and t.prs or {}
  eq(prs[#prs] and prs[#prs].url, PR_URL, "the link is on the thread's prs")
  local _, log = call("GET", "/threads/" .. S.id .. "/events/log?since=0")
  local opened = false
  for _, e in ipairs(log.events or {}) do if e.event == "thread:pr_opened" then opened = true end end
  ck(opened, "the thread's event log has thread:pr_opened")
  pass("pr", PR_URL .. " from " .. S.branch)
end

local function step_remove()
  current = "remove"
  write_file(S.cwd .. "/scratch.txt", "uncommitted\n")
  local st, b = call("DELETE", "/threads/" .. S.id)
  eq(st, 409, "DELETE refuses a dirty worktree")
  eq(b.code, "dirty", "with code dirty")
  ck(uv.fs_stat(S.cwd .. "/scratch.txt") ~= nil, "and leaves the uncommitted file alone")
  os.remove(S.cwd .. "/scratch.txt")
  local st2, b2 = call("DELETE", "/threads/" .. S.id)
  eq(st2, 200, "DELETE of a clean thread [" .. oneline(json.encode(b2)) .. "]")
  eq(b2.thread and b2.thread.state, "removed", "the thread is removed; the row is kept")
  ck(uv.fs_stat(S.cwd) == nil, "the managed worktree is gone")
  local _, rc = git(REPO, "rev-parse --verify --quiet refs/heads/" .. S.branch)
  eq(rc, 0, "the branch is kept")
  local _, list = call("GET", "/threads")
  local listed = false
  for _, row in ipairs(list.threads or {}) do if row.id == S.id then listed = true end end
  eq(listed, false, "the default list leaves the removed thread out")
  pass("remove", S.id)
end

local function cleanup()
  serve_stop(api)
  fixture_stop()
end

local ok, why = xpcall(function()
  step_repo()
  ck(fixture_start({
    { tool_use = { id = "t1", name = "write", input = { path = "src/x.txt", content = "hi\n" } } },
    { text = "done" },
  }), "stand-in Messages API started")
  api = serve_start(REPO)
  if not routes_have("/threads") then
    for _, st in ipairs({ "thread", "turn", "approve", "review", "commit", "push", "restart", "remove" }) do
      skip(st, "BMUX-144", "BMUX-145")
    end
    step_fleet(); step_pr()
    return
  end
  step_thread()
  step_fleet()
  step_turn()
  step_approve()
  step_review()
  step_commit()
  step_push()
  step_restart()
  step_pr()
  step_remove()
end, debug.traceback)
cleanup()
if not ok then fails = fails + 1; io.write("  FAIL [", current, "]: ", tostring(why), "\n") end
if not given_root then
  if fails == 0 then pcall(sys.rmtree, ROOT) else io.write("  kept ", ROOT, " for inspection\n") end
end

if fails == 0 then
  io.write(string.format("ok  t3_loop_e2e: %d checks passed, %d steps skipped (blocked)\n", asserted, skipped))
  return 0
end
io.write(string.format("FAIL t3_loop_e2e: %d of %d checks failed, %d steps skipped\n", fails, asserted, skipped))
os.exit(1)
