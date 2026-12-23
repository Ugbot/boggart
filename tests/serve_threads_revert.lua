-- tests/serve_threads_revert.lua -- per-turn checkpoints and revert over the
-- /threads API (BMUX-140, BMUX-145, BTEAM-51): `boggart serve` on TCP, a
-- scratch repository with a bare origin, the stand-in Messages API.
--
-- Three write turns, then: GET /threads/:id/turns lists turns 0..3 with
-- growing message anchors; each turns/:n/diff is exactly that turn's file;
-- POST /threads/:id/revert is refused (409 turn_active) while a turn runs; a
-- serve restart keeps the turns; revert {turn: 1} restores the files and the
-- history together; the next turn is turn 2; resume binds the thread again.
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
  io.write("serve_threads_revert: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_threads_revert: " .. tool .. " is required and was not found on PATH\n")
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
-- under TMPDIR (ctest gives each suite its own), not /tmp: logs and repos of
-- parallel runs stay apart and go with the build tree
local tmp = os.getenv("TMPDIR"); if not tmp or tmp == "" then tmp = "/tmp" end
local root = string.format("%s/t15-rv-%d", (tmp:gsub("/+$", "")), math.random(1, 1e8))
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
  { tool_use = { id = "toolu_1", name = "write", input = { path = "n1.txt", content = "first\n" } } },
  { text = "made n1" },
  { tool_use = { id = "toolu_2", name = "write", input = { path = "n2.txt", content = "second\n" } } },
  { text = "made n2" },
  { tool_use = { id = "toolu_3", name = "write", input = { path = "n3.txt", content = "third\n" } } },
  { text = "made n3" },
  { hang = true },                 -- turn 4: revert is refused while it runs
  { text = "after revert" },       -- the turn after the revert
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
local serve_extra = ""   -- extra environment for the next serve start
local function start_serve()
  starts = starts + 1
  out = root .. "/serve" .. starts .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, serve_extra, bin, out), "r")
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

local result_ok, err = xpcall(function()
  if not start_serve() then return end
  local s, b = http("POST", "/threads", { repo = repo, title = "revert me", base = "main" })
  eq(s, 201, "open the thread")
  local A = type(b) == "table" and b.thread or {}
  local id = A.id

  s, b = http("GET", "/threads/" .. id .. "/turns")
  ck(s == 200 and #b.turns == 1 and b.turns[1].n == 0 and b.turns[1].messages == 0, "a new thread lists turn 0")

  for i, text in ipairs({ "make n1", "make n2", "make n3" }) do
    s = http("POST", "/threads/" .. id .. "/prompt", { text = text })
    eq(s, 202, "prompt " .. i .. " accepted")
    ck(approve_all(id) ~= nil, "turn " .. i .. " ends [" .. oneline(read_file(out)) .. "]")
  end
  eq(read_file(A.cwd .. "/n3.txt"), "third\n", "the third write landed")

  s, b = http("GET", "/threads/" .. id .. "/turns")
  local turns = type(b) == "table" and b.turns or {}
  eq(#turns, 4, "turns 0..3 listed")
  for n = 1, 3 do
    ck(turns[n + 1] and turns[n + 1].n == n and turns[n + 1].messages > turns[n].messages,
      "turn " .. n .. " has a growing message anchor")
  end
  for n = 1, 3 do
    s, b = http("GET", "/threads/" .. id .. "/turns/" .. n .. "/diff")
    eq(s == 200 and files_of(b), "A n" .. n .. ".txt", "turn " .. n .. " diff is exactly its own file")
    eq(type(b) == "table" and b.to, turns[n + 1] and turns[n + 1].sha, "turn " .. n .. " diff ends at its recorded checkpoint")
  end
  eq((http("GET", "/threads/" .. id .. "/turns/9/diff")), 404, "a turn that does not exist -> 404")

  -- ---- refused while a turn runs ------------------------------------------------
  s = http("POST", "/threads/" .. id .. "/prompt", { text = "hang here" })
  eq(s, 202, "turn 4 accepted")
  ck(wait_for(function() local t = thread(id); return t and type(t.active_turn) == "table" and t.active_turn.state == "running" end, 200),
    "turn 4 is running")
  -- and its model call is out: a turn on a worker actor reports running a
  -- moment before it asks the model, and a cancel in that gap ends it with
  -- the hang step unasked, so the turn after the revert would get the hang
  ck(wait_for(function() return (read_file(reqlog) or ""):find("hang here", 1, true) end, 300),
    "turn 4 asked the model")
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1 })
  eq(s, 409, "revert while a turn runs -> 409")
  eq(type(b) == "table" and b.code, "turn_active", "with code turn_active")
  eq(read_file(A.cwd .. "/n3.txt"), "third\n", "and nothing moved")
  http("POST", "/threads/" .. id .. "/cancel", {})
  ck(idle(id) ~= nil, "turn 4 cancelled")

  eq((http("POST", "/threads/" .. id .. "/revert", { turn = "x" })), 400, "a non-integer turn -> 400")
  eq((http("POST", "/threads/" .. id .. "/revert", { turn = 42, confirm = true })), 404, "an unknown turn -> 404")

  -- ---- restart --------------------------------------------------------------------
  stop_serve()
  -- While serve is down, another process takes the thread the way a run job
  -- does: the row running, its lease held by a live pid (1 always runs).
  -- serve's start must leave such a row running, and revert must refuse it.
  local function store_eval(code)
    local f = root .. "/eval.lua"
    write_file(f, "local ts = require('threadstore')\nbog.store.open()\n" .. code
      .. "\nio.write('eval-ok\\n')\n")
    return sh(string.format("cd %q && %s %q --eval %q", root, env, bin, f))
  end
  local ev = store_eval(string.format("ts.set(%q, { state = 'running' })\n"
    .. "bog.db:run('UPDATE threads SET owner_pid=1, owner_host=?, lease_until=? WHERE id=?', "
    .. "{ require('uv').os_gethostname(), (os.time() + 600) * 1000, %q })", id, id))
  ck(ev:find("eval-ok", 1, true), "marked the thread running under another live process [" .. oneline(ev) .. "]")
  if not start_serve() then return end
  eq(type(thread(id)) == "table" and thread(id).state, "running", "serve's start leaves a row another live process drives running")
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1, force = true, confirm = true })
  eq(s, 409, "revert of a thread another process runs -> 409, even with force")
  eq(type(b) == "table" and b.code, "busy", "with code busy [" .. oneline(type(b) == "table" and b.error) .. "]")
  eq(read_file(A.cwd .. "/n3.txt"), "third\n", "and nothing moved")
  stop_serve()
  -- idle, still leased by that process: refused as leased
  ev = store_eval(string.format("ts.set(%q, { state = 'idle' })", id))
  ck(ev:find("eval-ok", 1, true), "set the thread idle [" .. oneline(ev) .. "]")
  if not start_serve() then return end
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1, force = true, confirm = true })
  eq(s, 409, "revert of a thread another live process holds -> 409")
  eq(type(b) == "table" and b.code, "leased", "with code leased")
  eq(read_file(A.cwd .. "/n3.txt"), "third\n", "and nothing moved")
  stop_serve()
  -- a run job whose parent died while its detached child still runs: no
  -- lease, but the recorded child (pid 1 always runs) keeps the row running
  -- (BMUX-237)
  ev = store_eval(string.format("bog.db:run('UPDATE threads SET owner_pid=NULL, owner_host=NULL, "
    .. "lease_until=NULL WHERE id=?', { %q })\n"
    .. "local r = ts.get(%q); local m = r.meta or {}; m.runjob = { child_pid = 1, child_host = require('uv').os_gethostname() }\n"
    .. "ts.set(%q, { state = 'running', meta = m })", id, id, id))
  ck(ev:find("eval-ok", 1, true), "a run job's orphaned child is recorded [" .. oneline(ev) .. "]")
  if not start_serve() then return end
  eq(type(thread(id)) == "table" and thread(id).state, "running", "serve's start leaves a row whose run-job child still runs running")
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1, confirm = true })
  eq(s, 409, "and revert refuses it")
  stop_serve()
  ev = store_eval(string.format("local r = ts.get(%q); local m = r.meta or {}; m.runjob = nil\n"
    .. "ts.set(%q, { state = 'idle', meta = m })", id, id))
  ck(ev:find("eval-ok", 1, true), "that process let go [" .. oneline(ev) .. "]")
  -- From here the serve runs with GIT_WORK_TREE pointing at an unrelated
  -- directory, as when it is started from a git hook or a shell that set it.
  -- No git step of a revert may act on it: an inherited GIT_WORK_TREE made
  -- reset --hard and clean -fd run there (BMUX-237, BMUX-130). GIT_DIR is
  -- covered in tests/threadops.lua.
  local victim = root .. "/victim"
  sh("git init -q -b main " .. q(victim))
  write_file(victim .. "/tracked.txt", "victim\n")
  sh("git -C " .. q(victim) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false add -A")
  sh("git -C " .. q(victim) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m v")
  write_file(victim .. "/keep.txt", "precious\n")
  write_file(victim .. "/tracked.txt", "victim, edited\n")
  local victim_head = sh("git -C " .. q(victim) .. " rev-parse HEAD")
  serve_extra = string.format("GIT_WORK_TREE=%q", victim)
  if not start_serve() then return end
  s, b = http("GET", "/threads/" .. id .. "/turns")
  eq(s == 200 and #b.turns, 5, "turns 0..4 survive the restart")
  s, b = http("GET", "/threads/" .. id .. "/turns/2/diff")
  eq(s == 200 and files_of(b), "A n2.txt", "turn 2 diff after the restart")

  -- ---- revert to turn 1 -----------------------------------------------------------------
  -- without a person's yes it moves nothing (BMUX-237)
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1 })
  eq(s, 428, "revert without confirm -> 428")
  eq(type(b) == "table" and b.code, "confirm_required", "with code confirm_required")
  eq(read_file(A.cwd .. "/n3.txt"), "third\n", "and nothing moved")
  -- BMUX-269: force answers for unpushed commits only; an edit no turn made
  -- fails the op tree_changed unless discard_foreign, a separate yes
  write_file(A.cwd .. "/hand.txt", "by hand\n")
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1, confirm = true, force = true })
  local fop = type(b) == "table" and type(b.op) == "table" and b.op or {}
  local fdone = wait_for(function()
    local st, ob = http("GET", "/threads/" .. id .. "/ops/" .. tostring(fop.id))
    return st == 200 and ob.op.state ~= "running" and ob.op
  end, 300) or {}
  eq(fdone.code, "tree_changed", "force alone does not drop an edit no turn made [" .. oneline(json.encode(fdone)) .. "]")
  eq(read_file(A.cwd .. "/hand.txt"), "by hand\n", "the hand edit is still there")
  eq(read_file(A.cwd .. "/n3.txt"), "third\n", "and nothing moved")
  os.remove(A.cwd .. "/hand.txt")
  -- the revert runs as an op: 202 {op}, then the result on GET ops/:op
  s, b = http("POST", "/threads/" .. id .. "/revert", { turn = 1, confirm = true })
  eq(s, 202, "revert to turn 1 starts an op [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  local op = type(b) == "table" and type(b.op) == "table" and b.op or {}
  eq(op.kind, "revert", "the op is a revert")
  local done = wait_for(function()
    local st, ob = http("GET", "/threads/" .. id .. "/ops/" .. tostring(op.id))
    return st == 200 and ob.op.state ~= "running" and ob.op
  end, 300) or {}
  eq(done.state, "done", "the revert op finished [" .. oneline(json.encode(done)) .. "]")
  local rv = type(done.result) == "table" and done.result or {}
  eq(rv.turn, 1, "reverted to turn 1")
  eq(rv.exact, true, "the worktree matches turn 1 exactly")
  eq(rv.messages, turns[2] and turns[2].messages, "the conversation is cut to turn 1's anchor")
  eq(read_file(A.cwd .. "/n1.txt"), "first\n", "turn 1's file stays")
  eq(read_file(A.cwd .. "/n2.txt"), nil, "turn 2's file is gone")
  eq(read_file(A.cwd .. "/n3.txt"), nil, "turn 3's file is gone")
  -- the serve's GIT_DIR / GIT_WORK_TREE were not followed
  eq(read_file(victim .. "/keep.txt"), "precious\n", "the other repository's untracked file is kept")
  eq(read_file(victim .. "/tracked.txt"), "victim, edited\n", "its uncommitted edit is kept")
  eq(read_file(victim .. "/a.txt"), nil, "the thread's files were not written there")
  eq(read_file(victim .. "/n1.txt"), nil, "nor turn 1's file")
  eq(sh("git -C " .. q(victim) .. " rev-parse HEAD"), victim_head, "its HEAD did not move")
  eq(sh("git -C " .. q(victim) .. " for-each-ref refs/boggart/"), "", "no boggart ref was written there")
  ck(sh("git -C " .. q(A.cwd) .. " for-each-ref refs/boggart/" .. id .. "/pre-revert-1") ~= "",
    "the pre-revert ref is in the thread's repository")
  s, b = http("GET", "/threads/" .. id .. "/history")
  local hist = json.encode(type(b) == "table" and b.items or {})
  ck(hist:find("make n1", 1, true) and hist:find("made n1", 1, true), "turn 1 stays in the history")
  ck(not hist:find("make n2", 1, true) and not hist:find("hang here", 1, true), "later turns are gone from the history")
  s, b = http("GET", "/threads/" .. id .. "/turns")
  eq(s == 200 and #b.turns, 2, "turns 0..1 remain")
  eq((http("GET", "/threads/" .. id .. "/turns/2/diff")), 404, "turn 2's diff is gone")
  s, b = http("GET", "/threads/" .. id)
  eq(type(b) == "table" and b.thread and b.thread.turns, 1, "the thread counts one turn")

  -- ---- the next turn is turn 2 ------------------------------------------------------------
  s = http("POST", "/threads/" .. id .. "/prompt", { text = "and now" })
  eq(s, 202, "a prompt after the revert")
  ck(idle(id) ~= nil, "finishes")
  s, b = http("GET", "/threads/" .. id .. "/turns")
  local last = type(b) == "table" and b.turns and b.turns[#b.turns] or {}
  eq(last.n, 2, "it is turn 2")
  s, b = http("GET", "/threads/" .. id .. "/history")
  hist = json.encode(type(b) == "table" and b.items or {})
  ck(hist:find("made n1", 1, true) and hist:find("after revert", 1, true) and not hist:find("make n2", 1, true),
    "the history continues from turn 1")

  -- ---- resume ---------------------------------------------------------------------------------
  s, b = http("POST", "/threads/" .. id .. "/resume", {})
  eq(s, 200, "resume")
  ck(type(b) == "table" and b.sid ~= nil and #b.turns == 3, "resume returns the session and turns")
  local need = { "GET /threads/([^/]+)/turns", "POST /threads/([^/]+)/revert", "POST /threads/([^/]+)/resume" }
  s, b = http("GET", "/routes")
  local have = {}
  for _, r in ipairs(type(b) == "table" and b.routes or {}) do have[r.method .. " " .. r.path] = true end
  for _, n in ipairs(need) do ck(have[n], "/routes lists " .. n) end

  -- ---- DELETE keeps what a revert dropped unless ?discard=1 --------------------------------
  local GA = "git -C " .. q(A.cwd) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  sh(GA .. "add -A"); sh(GA .. "commit -q -m 'keep n1'")
  local refs = function() return sh("git -C " .. q(repo) .. " for-each-ref --format='%(refname)' refs/boggart/" .. id .. "/") end
  ck(refs():find("/turn%-1\n") and refs():find("/pre%-revert%-1\n"), "turn and pre-revert refs before DELETE [" .. oneline(refs()) .. "]")
  -- 'keep n1' is on no remote: BMUX-139's removal refuses that without ?force=1
  s, b = http("DELETE", "/threads/" .. id)
  eq(s, 409, "DELETE with an unpushed commit is refused [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  s, b = http("DELETE", "/threads/" .. id .. "?force=1")
  eq(s, 200, "DELETE ?force=1 of a clean thread [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  eq(type(b) == "table" and b.thread and b.thread.state, "removed", "the thread is removed")
  ck(not refs():find("/turn%-"), "its turn refs are gone [" .. oneline(refs()) .. "]")
  ck(refs():find("/pre%-revert%-1\n"), "its pre-revert ref is kept: what the revert dropped stays reachable")
  s, b = http("DELETE", "/threads/" .. id .. "?discard=1")
  eq(s, 200, "DELETE ?discard=1 of the removed thread")
  ck(not refs():find("/pre%-revert%-"), "drops the pre-revert refs left [" .. oneline(refs()) .. "]")
  eq(refs(), "refs/boggart/" .. id .. "/final\n", "and keeps only the final checkpoint of the removal (BMUX-139)")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  pcall(sys.rmtree, root)   -- a failure keeps it: the logs are named below
  io.write("ok  serve_threads_revert: per-turn checkpoints, turn diffs and revert over HTTP\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_threads_revert: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
