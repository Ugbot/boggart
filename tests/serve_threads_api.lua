-- tests/serve_threads_api.lua -- the /threads contract (docs/serve-threads-api.md)
-- driven over real HTTP against `boggart serve` on TCP with its generated
-- token, a scratch repository with a local bare origin, and the stand-in
-- Messages API (tests/fixtures/http/messages_server.py).
--
-- Every route is exercised: list, open, get, rename/pin/settle/archive,
-- prompt (one active turn per thread), approvals (a gated write parked and
-- approved over HTTP), cancel, the per-thread event log and SSE stream with
-- ?since= replay, history, diff (whole, stat, per turn, per file), commit
-- (trailer, confirm), push (the branch reaches origin; a protected branch is
-- refused), remove (dirty refused, ?discard=1). Plus: auth refusal,
-- traversal in thread ids and file paths, POST /prompt {cwd} refused and
-- {thread} accepted, the token banner and token file (BMUX-175), and a serve
-- restart after which the threads, their history and their diff are back.
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
-- Skips (77) only off POSIX or when run outside CMake; on a POSIX host a missing
-- tool is a failure, so CI without python3 or curl cannot pass silently.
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
  io.write("serve_threads_api: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_threads_api: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/gd-sta-%d", math.random(1, 1e8))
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

-- what the stand-in model says, one entry per request, in order
write_file(root .. "/script.json", json.encode({
  { tool_use = { id = "toolu_w1", name = "write", input = { path = "hello.txt", content = "hi\n" } } },
  { text = "made hello" },
  { hang = true },                 -- B's first turn: cancelled while running
  { text = "bravo two" },          -- B's second turn
  { text = "after restart" },      -- A, after the restart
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

local result_ok, err = xpcall(function()
  if not start_serve() then return end

  -- ---- BMUX-175: the token file -----------------------------------------------
  local port = base:match(":(%d+)$")
  local tfile = root .. "/bh/serve/" .. port .. ".token"
  ck((read_file(out) or ""):find("token file: " .. tfile, 1, true), "banner names the token file")
  ck((read_file(out) or ""):find("/console/#token=" .. token, 1, true), "banner prints a console URL carrying the token")
  eq((read_file(tfile) or ""):gsub("%s+$", ""), token, "token file holds the token")
  eq(sh("stat -c %a " .. q(tfile) .. " 2>/dev/null || stat -f %Lp " .. q(tfile)):gsub("%s+$", ""), "600", "token file mode")
  eq(sh("stat -c %a " .. q(root .. "/bh/serve") .. " 2>/dev/null || stat -f %Lp " .. q(root .. "/bh/serve")):gsub("%s+$", ""), "700", "token dir mode")

  -- ---- auth ------------------------------------------------------------------
  eq((http("GET", "/threads", nil, { token = false })), 401, "no token -> 401")
  eq((http("GET", "/threads", nil, { token = "deadbeef" })), 401, "wrong token -> 401")
  eq((http("POST", "/threads", { repo = repo }, { token = false })), 401, "no token on a mutation -> 401")
  local s, b, raw = http("GET", "/routes")
  ck(s == 200 and not raw:find(token, 1, true), "/routes does not carry the token")
  local need = { "GET /threads", "POST /threads", "GET /threads/([^/]+)", "PATCH /threads/([^/]+)",
    "DELETE /threads/([^/]+)", "POST /threads/([^/]+)/prompt", "POST /threads/([^/]+)/cancel",
    "GET /threads/([^/]+)/events", "GET /threads/([^/]+)/history", "GET /threads/([^/]+)/diff",
    "GET /threads/([^/]+)/turns/(%d+)/diff", "GET /threads/([^/]+)/files/(.+)",
    "GET /threads/([^/]+)/approvals", "POST /threads/([^/]+)/approvals/([^/]+)",
    "POST /threads/([^/]+)/commit", "POST /threads/([^/]+)/push", "GET /threads/events",
    "POST /threads/gc", "GET /threads/gc/([%w_]+)", "POST /threads/([^/]+)/cleanup",
    "POST /threads/([^/]+)/setup", "GET /threads/([^/]+)/pr", "POST /threads/([^/]+)/pr/refresh",
    "POST /threads/([^/]+)/pr/watch", "POST /threads/([^/]+)/pr/fix", "POST /threads/([^/]+)/merge" }
  local have = {}
  for _, r in ipairs(type(b) == "table" and b.routes or {}) do have[r.method .. " " .. r.path] = true end
  for _, n in ipairs(need) do ck(have[n], "/routes lists " .. n) end

  -- ---- open -------------------------------------------------------------------
  s, b = http("GET", "/threads")
  ck(s == 200 and b.api == "threads/1" and #b.threads == 0, "empty list to start")
  eq((http("POST", "/threads", { repo = "relative/path" })), 400, "relative repo -> 400")
  eq((http("POST", "/threads", { repo = root .. "/nope" })), 404, "missing repo -> 404")
  eq((http("POST", "/threads", "not json")), 400, "a body that is not JSON -> 400")
  eq((http("POST", "/threads", { repo = repo, base = "no-such-ref" })), 400, "unresolvable base -> 400")
  s, b = http("POST", "/threads", { repo = repo, title = "alpha work", base = "main" })
  eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread or {}
  ck(type(A.id) == "string" and A.id:match("^t_"), "A has a thread id")
  ck(tostring(A.branch):find("^boggart/alpha%-work%-"), "A is on a new boggart/ branch (" .. tostring(A.branch) .. ")")
  eq(A.base, "main", "A's base")
  ck(type(A.cwd) == "string" and sys.stat(A.cwd) == "dir" and A.cwd ~= repo, "A has its own worktree")
  ck(type(A.diff) == "table" and A.diff.files == 0 and A.diff.added == 0, "a new thread's diff summary is there at once, empty")
  s, b = http("POST", "/threads", { repo = repo, task = "bravo task" })
  eq(s, 201, "open B from a task")
  local B = type(b) == "table" and b.thread or {}
  eq(B.title, "bravo task", "a task names the thread")
  s, b = http("POST", "/threads", { repo = repo, title = "guard", branch = "master" })
  eq(s, 201, "open C on a protected branch name")
  local C = type(b) == "table" and b.thread or {}

  -- ---- ids ---------------------------------------------------------------------
  eq((http("GET", "/threads/..%2F..%2Fetc%2Fpasswd")), 400, "encoded traversal in an id -> 400")
  eq((http("GET", "/threads/T_UPPER")), 400, "malformed id -> 400")
  eq((http("GET", "/threads/t_aaaaaaaaaaaaaaaa")), 404, "unknown id -> 404")
  ck((http("GET", "/threads/../routes", nil, { as_is = true })) ~= 200, "a dot segment never reaches another route")
  eq((http("POST", "/threads/t_aaaaaaaaaaaaaaaa/prompt", { text = "x" })), 404, "prompt to an unknown id -> 404")

  -- ---- prompt A: a gated write parks as an approval ---------------------------
  eq((http("POST", "/prompt", { text = "x", cwd = "/tmp" })), 400, "POST /prompt {cwd} -> 400")
  eq((http("POST", "/threads/" .. A.id .. "/prompt", { text = "" })), 400, "empty prompt -> 400")
  s, b = http("POST", "/threads/" .. A.id .. "/prompt", { text = "create hello.txt" })
  eq(s, 202, "prompt A accepted")
  local turnA = type(b) == "table" and b.turn or {}
  ck(type(turnA.id) == "string", "the prompt returns a turn id")
  s, b = http("POST", "/threads/" .. A.id .. "/prompt", { text = "again" })
  eq(s, 409, "a second prompt while A's turn is active -> 409")
  eq(type(b) == "table" and b.code, "turn_active", "with code turn_active")
  local ask = wait_for(function()
    local st, bb = http("GET", "/threads/" .. A.id .. "/approvals")
    return st == 200 and bb.approvals[1]
  end, 300)
  ck(ask and ask.tool == "write", "the write is parked as an approval [" .. oneline(read_file(out)) .. "]")
  local t = thread(A.id)
  eq(t and t.pending_approvals, 1, "the thread counts one pending approval")
  eq(t and type(t.active_turn) == "table" and t.active_turn.state, "running", "A's turn is running")
  if ask then
    eq((http("POST", "/threads/" .. A.id .. "/approvals/" .. ask.request_id, { decision = "maybe" })), 400, "a bad decision -> 400")
    eq((http("POST", "/threads/" .. B.id .. "/approvals/" .. ask.request_id, { decision = "approve" })), 404, "another thread's ask -> 404")
    s, b = http("POST", "/threads/" .. A.id .. "/approvals/" .. ask.request_id, { decision = "approve" })
    eq(s, 200, "approve the write")
    eq((http("POST", "/threads/" .. A.id .. "/approvals/" .. ask.request_id, { decision = "approve" })), 404, "a settled ask -> 404")
  end
  t = idle(A.id)
  ck(t ~= nil, "A's turn ends")
  eq(read_file((A.cwd or "") .. "/hello.txt"), "hi\n", "the write landed in A's worktree")
  eq(read_file(repo .. "/hello.txt"), nil, "not in the source repo")
  eq(read_file(root .. "/hello.txt"), nil, "not in the daemon's directory")
  s, b = http("GET", "/threads/" .. A.id)
  local recent = type(b) == "table" and b.thread and b.thread.recent_turns or {}
  eq(recent[#recent] and recent[#recent].state, "done", "A's turn finished done")
  eq(recent[#recent] and recent[#recent].id, turnA.id, "under the id the prompt returned")

  -- ---- list: dirty, branch, base, activity ---------------------------------------
  local la = wait_for(function()
    local st, bb = http("GET", "/threads")
    if st ~= 200 then return nil end
    for _, x in ipairs(bb.threads) do if x.id == A.id and x.dirty == true then return x end end
  end, 100)
  ck(la ~= nil, "GET /threads shows A dirty")
  if la then
    eq(la.dirty_files, 1, "one dirty file")
    eq(la.base, "main", "list carries base"); eq(la.branch, A.branch, "list carries branch")
    eq(la.pending_approvals, 0, "no approvals pending now")
    ck((la.last_activity or 0) > 0, "list carries last activity")
    eq(la.turns, 1, "one turn checkpointed")
  end
  -- BMUX-144: the diff summary against base_sha
  local ld = wait_for(function()
    local st, bb = http("GET", "/threads")
    if st ~= 200 then return nil end
    for _, x in ipairs(bb.threads) do
      if x.id == A.id and type(x.diff) == "table" and x.diff.files == 1 then return x end
    end
  end, 100)
  ck(ld ~= nil, "GET /threads shows diff.files=1 for A")
  if ld then
    eq(ld.diff.added, 1, "diff.added"); eq(ld.diff.removed, 0, "diff.removed")
    eq(ld.diff.base_sha, A.base_sha, "diff is against base_sha")
  end

  -- ---- diff -------------------------------------------------------------------------
  s, b = http("GET", "/threads/" .. A.id .. "/diff")
  eq(s, 200, "diff")
  local f1 = type(b) == "table" and b.files and b.files[1] or {}
  eq(f1.path, "hello.txt", "diff names hello.txt"); eq(f1.status, "A", "as added")
  ck(type(b) == "table" and tostring(b.patch):find("+hi", 1, true), "diff carries the patch")
  s, b = http("GET", "/threads/" .. A.id .. "/diff?format=stat")
  ck(s == 200 and b.patch == nil and #b.files == 1, "format=stat omits the patch")
  s, b = http("GET", "/threads/" .. A.id .. "/files/hello.txt")
  ck(s == 200 and tostring(b.patch):find("+hi", 1, true), "one file's patch")
  eq((http("GET", "/threads/" .. A.id .. "/files/..%2F..%2Fetc%2Fpasswd")), 400, "file traversal -> 400")
  s, b = http("GET", "/threads/" .. A.id .. "/turns/1/diff")
  ck(s == 200 and b.files[1] and b.files[1].path == "hello.txt", "turn 1's diff names hello.txt")
  eq((http("GET", "/threads/" .. A.id .. "/turns/9/diff")), 404, "a turn that never ran -> 404")

  -- ---- history ------------------------------------------------------------------
  s, b = http("GET", "/threads/" .. A.id .. "/history")
  local kinds = {}
  for _, it in ipairs(type(b) == "table" and b.items or {}) do kinds[it.kind] = (kinds[it.kind] or 0) + 1 end
  ck(s == 200 and kinds.user and kinds.tool and kinds.text, "history holds the prompt, the tool call and the reply")

  -- ---- events -------------------------------------------------------------------
  s, b = http("GET", "/threads/" .. A.id .. "/events/log?since=0")
  local names = {}
  for _, e in ipairs(type(b) == "table" and b.events or {}) do
    names[e.event] = true
    ck(e.thread_id == A.id, "every event carries A's id (" .. tostring(e.event) .. ")")
  end
  for _, n in ipairs({ "thread:created", "thread:turn_queued", "thread:turn_start", "permission:ask",
                       "permission:resolved", "tool:before", "thread:turn_end" }) do
    ck(names[n], "A's log has " .. n)
  end
  local last = type(b) == "table" and b.last_seq or 0
  local mid = type(b) == "table" and b.events[3] and b.events[3].seq or 0
  s, b = http("GET", "/threads/" .. A.id .. "/events/log?since=" .. mid)
  ck(s == 200 and b.events[1] and b.events[1].seq == mid + 1 or (b.events[1] and b.events[1].seq > mid), "since= replays after that seq")
  local seen, dup = {}, false
  for _, e in ipairs(type(b) == "table" and b.events or {}) do if seen[e.seq] then dup = true end; seen[e.seq] = true end
  ck(not dup, "no duplicates in a replay")
  local sse = root .. "/a-events.txt"
  os.execute(string.format("curl -s -N --max-time 60 -H %s %s >%q 2>/dev/null &",
    q("Authorization: Bearer " .. token), q(base .. "/threads/" .. A.id .. "/events?since=" .. mid), sse))
  local gl = wait_for(function()
    local st, bb = http("GET", "/threads/events/log?since=0")
    return st == 200 and bb.last_seq and bb.last_seq >= last and bb
  end, 20)
  ck(gl and #gl.events > 0, "the all-threads log has events")

  -- ---- commit and push ------------------------------------------------------------
  eq((http("POST", "/threads/" .. A.id .. "/commit", { message = 7 })), 400, "a message that is not a string -> 400")
  -- no message at all is allowed (the model writes one, BMUX-193): still gated
  eq((http("POST", "/threads/" .. A.id .. "/commit", {})), 428, "commit without a message still asks to confirm")
  s, b = http("POST", "/threads/" .. A.id .. "/commit", { message = "add hello" })
  eq(s, 428, "commit without confirm under smart mode -> 428")
  eq(type(b) == "table" and b.code, "confirm_required", "with code confirm_required")
  s, b = http("POST", "/threads/" .. A.id .. "/commit", { message = "add hello", confirm = true })
  eq(s, 202, "commit accepted")
  local op = type(b) == "table" and b.op or {}
  eq(op.id, "op_1", "the refused commit used no op id")
  local done = wait_for(function()
    local st, bb = http("GET", "/threads/" .. A.id .. "/ops/" .. tostring(op.id))
    return st == 200 and bb.op.state ~= "running" and bb.op
  end, 200)
  eq(done and done.state, "done", "commit finished [" .. oneline(done and done.error) .. "]")
  local body = sh("git -C " .. q(A.cwd) .. " log -1 --format=%B")
  ck(body:find("add hello", 1, true) and body:find("Boggart-Thread: " .. A.id, 1, true), "the commit carries the trailer")
  local committed = wait_for(function()
    local x = thread(A.id)
    return x and x.dirty == false and type(x.diff) == "table" and x.diff.files == 1 and x
  end, 100)
  ck(committed ~= nil, "after the commit A is clean but its diff against base still has 1 file")
  s, b = http("POST", "/threads/" .. A.id .. "/push", { confirm = true })
  eq(s, 202, "push accepted")
  op = type(b) == "table" and b.op or {}
  done = wait_for(function()
    local st, bb = http("GET", "/threads/" .. A.id .. "/ops/" .. tostring(op.id))
    return st == 200 and bb.op.state ~= "running" and bb.op
  end, 300)
  eq(done and done.state, "done", "push finished [" .. oneline(done and done.error) .. "]")
  ck(sh("git --git-dir=" .. q(origin) .. " branch --list " .. q(A.branch)):find(A.branch, 1, true), "the branch reached origin")
  eq(sh("git --git-dir=" .. q(origin) .. " rev-parse main"), sh(G .. "rev-parse main"), "origin's main did not move")
  s, b = http("POST", "/threads/" .. C.id .. "/push", { confirm = true })
  eq(s, 403, "push of a protected branch -> 403")
  ck(type(b) == "table" and tostring(b.error):find("protected branch master", 1, true), "named as the protected branch")
  s, b = http("GET", "/threads/" .. A.id .. "/events/log?since=" .. last)
  local after = {}
  for _, e in ipairs(type(b) == "table" and b.events or {}) do after[e.event] = true end
  ck(after["thread:committed"] and after["thread:pushed"], "thread:committed and thread:pushed on A's log")
  -- the stream stays open while the commit and push run (a loaded machine took
  -- longer than the old 3 s window); wait for the live frame to land in the file
  local stream = wait_for(function()
    local t = read_file(sse) or ""
    return t:find("event: thread:committed", 1, true) and t
  end, 300) or read_file(sse) or ""
  ck(stream:find('"type":"replay"', 1, true), "the SSE stream opens with a replay frame")
  ck(stream:find("event: thread:committed", 1, true), "and then carries live events")

  -- ---- B: one active turn, cancel -------------------------------------------------------
  s, b = http("POST", "/threads/" .. B.id .. "/prompt", { text = "this one hangs" })
  eq(s, 202, "prompt B accepted")
  local turnB = type(b) == "table" and b.turn or {}
  ck(wait_for(function() local x = thread(B.id); return x and type(x.active_turn) == "table" and x.active_turn.state == "running" end, 200),
    "B's turn is running")
  eq((http("POST", "/threads/" .. B.id .. "/prompt", { text = "again" })), 409, "concurrent prompt to B -> 409")
  eq((http("POST", "/prompt", { text = "again", thread = B.id })), 409, "POST /prompt {thread} obeys the same rule")
  local bsid = (thread(B.id) or {}).sid
  ck(bsid ~= nil, "B has a session while its turn runs")
  s, b = http("POST", "/prompt", { text = "again", sid = bsid })
  eq(s, 409, "POST /prompt {sid} of a thread's session goes through the thread's door")
  eq(type(b) == "table" and b.code, "turn_active", "with code turn_active")
  s, b = http("GET", "/threads/" .. B.id .. "/events/log?since=1")
  eq(type(b) == "table" and b.gap, false, "a since older than the thread's first event is not a gap")
  eq((http("POST", "/threads/" .. B.id .. "/commit", { message = "x", confirm = true })), 409, "commit during a turn -> 409")
  eq((http("POST", "/threads/" .. A.id .. "/cancel", {})), 409, "cancel with no active turn -> 409")
  -- The stand-in answers in order, so the turn must have asked before it is
  -- cancelled: otherwise B's second turn gets the reply that hangs.
  ck(wait_for(function()
    local _, asked = (read_file(reqlog) or ""):gsub("\n", "")
    return asked >= 3
  end, 200), "B's first turn reached the model")
  s, b = http("POST", "/threads/" .. B.id .. "/cancel", { turn = turnB.id })
  eq(s, 202, "cancel B's turn")
  t = idle(B.id)
  ck(t ~= nil, "B's turn stops")
  s, b = http("GET", "/threads/" .. B.id)
  recent = type(b) == "table" and b.thread and b.thread.recent_turns or {}
  eq(recent[#recent] and recent[#recent].state, "cancelled", "B's turn is cancelled")
  s, b = http("POST", "/prompt", { text = "second for bravo", thread = B.id })
  eq(s, 202, "POST /prompt {thread} queues a turn in B")
  ck(idle(B.id) ~= nil, "B's second turn ends")
  s, b = http("GET", "/threads/" .. B.id .. "/history")
  local hist = json.encode(type(b) == "table" and b.items or {})
  ck(hist:find("second for bravo", 1, true) and hist:find("bravo two", 1, true), "B's session grew with that turn")
  ck(not hist:find("create hello.txt", 1, true), "and holds nothing of A's")

  -- ---- metadata -----------------------------------------------------------------------
  eq((http("PATCH", "/threads/" .. B.id, { colour = "red" })), 400, "unknown PATCH field -> 400")
  s, b = http("PATCH", "/threads/" .. B.id, { title = "bravo renamed", pinned = true })
  ck(s == 200 and b.thread.title == "bravo renamed" and b.thread.pinned == true, "rename and pin")
  s, b = http("GET", "/threads")
  eq(type(b) == "table" and b.threads[1] and b.threads[1].id, B.id, "a pinned thread lists first")
  s, b = http("PATCH", "/threads/" .. C.id, { settled = true })
  ck(s == 200 and b.thread.settled == true, "settle C")
  s, b = http("PATCH", "/threads/" .. B.id, { archived = true })
  ck(s == 200 and b.thread.state == "archived", "archive B")
  s, b = http("POST", "/threads/" .. B.id .. "/prompt", { text = "x" })
  eq(s, 409, "an archived thread refuses a prompt")
  s, b = http("GET", "/threads?view=active")
  local ids = {}
  for _, x in ipairs(type(b) == "table" and b.threads or {}) do ids[x.id] = true end
  ck(ids[A.id] and not ids[B.id] and not ids[C.id], "view=active leaves out archived and settled")
  s, b = http("GET", "/threads?view=archived")
  ck(s == 200 and #b.threads == 1 and b.threads[1].id == B.id, "view=archived")
  s, b = http("PATCH", "/threads/" .. B.id, { archived = false })
  ck(s == 200 and b.thread.state == "idle", "unarchive B")

  -- ---- remove ----------------------------------------------------------------------------
  write_file(B.cwd .. "/scratch.txt", "dirty\n")
  s, b = http("DELETE", "/threads/" .. B.id)
  eq(s, 409, "removing a dirty thread -> 409")
  eq(type(b) == "table" and b.code, "dirty", "with code dirty")
  s, b = http("DELETE", "/threads/" .. B.id .. "?discard=1")
  ck(s == 200 and b.thread.state == "removed", "?discard=1 removes it")
  eq(sys.stat(B.cwd), nil, "B's worktree is gone")
  ck(sh(G .. "branch --list " .. q(B.branch)):find(B.branch, 1, true), "B's branch is kept")
  eq((http("POST", "/threads/" .. B.id .. "/prompt", { text = "x" })), 409, "a removed thread refuses a prompt")
  s, b = http("GET", "/threads?view=removed")
  ck(s == 200 and #b.threads == 1, "view=removed")

  -- ---- BMUX-139: unpushed commits; BMUX-151: cleanup after landing, gc ---------------------
  local function op_wait(path)
    local st, ob
    ck(wait_for(function()
      st, ob = http("GET", path)
      return st == 200 and ob.op.state ~= "running"
    end, 200), "op finished: " .. path)
    return type(ob) == "table" and ob.op or {}
  end
  s, b = http("POST", "/threads", { repo = repo, title = "delta work", base = "main" })
  local D = type(b) == "table" and b.thread or {}
  local DG = "git -C " .. q(D.cwd or "/nonexistent") .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  write_file(D.cwd .. "/d.txt", "d\n"); sh(DG .. "add -A"); sh(DG .. "commit -q -m delta")
  s, b = http("DELETE", "/threads/" .. D.id)
  ck(s == 409 and b.code == "unpushed", "commits on no remote -> 409 unpushed: " .. oneline(b and b.error))
  eq(sys.stat(D.cwd), "dir", "... the worktree stays")
  s, b = http("DELETE", "/threads/" .. D.id .. "?force=1&delete_branch=1")
  ck(s == 200 and b.thread.state == "removed" and b.branch_deleted == true, "?force=1&delete_branch=1 removes it and its branch")
  eq(type(b) == "table" and b.checkpoint, "refs/boggart/" .. D.id .. "/final", "... after a final checkpoint")
  eq(sh(G .. "log -1 --format=%s refs/boggart/" .. D.id .. "/final^"):gsub("%s+$", ""), "delta", "the dropped commit is under the checkpoint")

  s, b = http("POST", "/threads", { repo = repo, title = "echo work", base = "main" })
  local E = type(b) == "table" and b.thread or {}
  local EG = "git -C " .. q(E.cwd or "/nonexistent") .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  write_file(E.cwd .. "/e.txt", "e\n"); sh(EG .. "add -A"); sh(EG .. "commit -q -m echo")
  s, b = http("POST", "/threads/" .. E.id .. "/cleanup", {})
  eq(s, 202, "cleanup is an op")
  local eop = op_wait("/threads/" .. E.id .. "/ops/" .. tostring(type(b) == "table" and b.op and b.op.id))
  ck(eop.state == "failed" and eop.code == "conflict", "an unlanded thread's cleanup fails with conflict: " .. oneline(eop.error))
  eq(sys.stat(E.cwd), "dir", "... and changes nothing")
  sh(G .. "merge -q --ff-only " .. q(E.branch)); sh(G .. "push -q origin main")
  s, b = http("POST", "/threads/" .. E.id .. "/cleanup", {})
  eop = op_wait("/threads/" .. E.id .. "/ops/" .. tostring(type(b) == "table" and b.op and b.op.id))
  ck(eop.state == "done" and eop.result.state == "landed", "once merged, cleanup lands it: " .. oneline(json.encode(eop)))
  eq(sys.stat(E.cwd), nil, "E's worktree is gone")
  ck(not sh(G .. "branch --list " .. q(E.branch)):find("%S"), "E's branch is gone")
  eq(sh(G .. "for-each-ref refs/boggart/" .. E.id .. "/"):gsub("%s+$", ""), "", "E's per-turn refs are gone")
  ck(sh(G .. "rev-parse --verify -q refs/boggart/archive/" .. E.id):find("%x"), "E's archive ref exists")
  s, b = http("GET", "/threads?view=archived")
  local arch = {}
  for _, x in ipairs(type(b) == "table" and b.threads or {}) do arch[x.id] = x.state end
  eq(arch[E.id], "landed", "view=archived lists the landed thread")

  s, b = http("POST", "/threads/gc", { older_than_days = 0, dry_run = true })
  eq(s, 202, "gc is an op")
  local gop = op_wait("/threads/gc/" .. tostring(type(b) == "table" and b.op and b.op.id))
  ck(gop.state == "done" and gop.result.dry_run == true and type(gop.result.disk_before_kb) == "number",
    "gc --dry-run reports, with disk use: " .. oneline(json.encode(gop.result)))
  eq((http("POST", "/threads/gc", { older_than_days = -1 })), 400, "a negative age -> 400")
  eq((http("POST", "/threads/" .. A.id .. "/setup", {})), 404, "setup without a worktree block -> 404")

  -- ---- BMUX-152: the repo's setup is the thread's first op, run only after a yes ---------
  sys.mkdir_p(repo .. "/.boggart")
  write_file(repo .. "/.boggart/project.json", '{"worktree":{"setup":"echo built > setup.out"}}')
  sh(G .. "add .boggart/project.json && " .. G .. "commit -q -m bootstrap")
  s, b = http("POST", "/threads", { repo = repo, title = "boot work", base = "main" })
  local Bt = type(b) == "table" and b.thread or {}
  ck(s == 201 and type(b.setup) == "table" and b.setup.id, "a repo with a setup gets a setup op: " .. oneline(json.encode(b)))
  local sop = op_wait("/threads/" .. tostring(Bt.id) .. "/ops/" .. tostring(type(b.setup) == "table" and b.setup.id))
  ck(sop.state == "done" and type(sop.result) == "table" and sop.result.setup.state == "untrusted",
    "without a yes the setup is not run: " .. oneline(json.encode(sop)))
  eq(read_file((Bt.cwd or "") .. "/setup.out"), nil, "... nothing ran")
  eq((http("POST", "/threads/" .. tostring(Bt.id) .. "/setup", {})), 428, "POST setup without confirm -> 428")
  s, b = http("POST", "/threads/" .. tostring(Bt.id) .. "/setup", { confirm = true })
  eq(s, 202, "POST setup with confirm is an op")
  sop = op_wait("/threads/" .. tostring(Bt.id) .. "/ops/" .. tostring(type(b) == "table" and b.op and b.op.id))
  ck(sop.state == "done" and type(sop.result) == "table" and sop.result.setup.state == "ok",
    "a confirmed setup runs: " .. oneline(json.encode(sop)))
  eq(read_file((Bt.cwd or "") .. "/setup.out"), "built\n", "... in the worktree")

  -- ---- restart ------------------------------------------------------------------------------
  local old_epoch = (select(2, http("GET", "/threads/events/log")) or {}).epoch
  stop_serve()
  eq(read_file(tfile), nil, "the token file is removed on stop")
  if not start_serve() then return end
  s, b = http("GET", "/threads?view=all")
  ids = {}
  for _, x in ipairs(type(b) == "table" and b.threads or {}) do ids[x.id] = x end
  ck(ids[A.id] and ids[C.id] and not ids[B.id] and not ids[D.id], "after a restart the threads are back (removed left out)")
  eq(ids[A.id] and ids[A.id].title, "alpha work", "with their titles")
  eq(ids[C.id] and ids[C.id].settled, true, "and their metadata")
  s, b = http("GET", "/threads/events/log")
  ck(s == 200 and b.epoch ~= old_epoch, "a new epoch tells clients to start their seq over")
  s, b = http("GET", "/threads/" .. A.id .. "/history")
  hist = json.encode(type(b) == "table" and b.items or {})
  ck(hist:find("create hello.txt", 1, true) and hist:find("made hello", 1, true), "A's history survives")
  s, b = http("GET", "/threads/" .. A.id .. "/diff?format=stat")
  ck(s == 200 and b.files[1] and b.files[1].path == "hello.txt", "A's diff survives (committed, still against base)")
  ck(wait_for(function()
    local st, bb = http("GET", "/threads")
    for _, x in ipairs(st == 200 and bb.threads or {}) do
      if x.id == A.id and type(x.diff) == "table" and x.diff.files == 1 then return true end
    end
  end, 100), "after a restart the list has A's diff summary again")
  s, b = http("POST", "/threads/" .. A.id .. "/prompt", { text = "after restart please" })
  eq(s, 202, "A takes a prompt after the restart")
  ck(idle(A.id) ~= nil, "and finishes it")
  s, b = http("GET", "/threads/" .. A.id .. "/history")
  ck(json.encode(type(b) == "table" and b.items or {}):find("after restart", 1, true), "in A's session")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_threads_api: every /threads route over real HTTP\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_threads_api: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
