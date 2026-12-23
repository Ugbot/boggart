-- tests/headless_inbox.lua -- BOGGART_HEADLESS_POLICY=inbox over real HTTP
-- (BMUX-165, BMUX-163, BSWARM-43). serve parks gated calls in the one approval
-- inbox (GET /approvals, POST /approvals/:id) instead of denying them: a plain
-- POST /prompt job and a thread turn. /events carries approval:new and
-- approval:resolved once per item. A parked ask survives a serve restart and
-- approving it afterwards creates the file. Every wait has a deadline: an
-- unanswered ask expires. Outside serve (-p) there is no inbox: refused, exit 3.
-- Stand-in Messages API (tests/fixtures/http/messages_server.py), scratch repo
-- with a bare origin, isolated HOME and BOGGART_HOME.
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
  io.write("headless_inbox: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL headless_inbox: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/gd-hin-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local out, reqlog = root .. "/serve.log", root .. "/requests.jsonl"
local env = string.format("env -u BOGGART_SERVE_TOKEN HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=inbox ANTHROPIC_API_KEY=test-key",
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
  { tool_use = { id = "toolu_p", name = "write", input = { path = "p.txt", content = "p\n" } } },
  { text = "p done" },
  { tool_use = { id = "toolu_a", name = "write", input = { path = "denied.txt", content = "a\n" } } },
  { text = "a denied" },
  { tool_use = { id = "toolu_b", name = "write", input = { path = "b.txt", content = "b survives\n" } } },
  { text = "b resumed" },   -- the replayed call's turn resumes with its result (BMUX-241)
  { tool_use = { id = "toolu_c", name = "write", input = { path = "c.txt", content = "c\n" } } },
  { text = "c gave up" },
  { tool_use = { id = "toolu_d", name = "write", input = { path = "d.txt", content = "d\n" } } },
  { text = "d refused" },
  -- long enough that the cancel lands while it sleeps, however slow the box:
  -- with 2 s a loaded run saw the command finish before the cancel arrived
  { tool_use = { id = "toolu_e", name = "bash", input = { command = "sleep 30; echo late > late.txt" } } },
  { text = "after the cancel" },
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
local function start_serve(extra)
  starts = starts + 1
  out = root .. "/serve" .. starts .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env .. " " .. (extra or ""), bin, out), "r")
  pid = tonumber(p:read("l")); p:close()
  local waited = 0
  base, token = nil, nil
  while waited < 200 do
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
  local raw = sh(string.format("curl -s %s --max-time 10 -X %s %s %s -w '\\n%%{http_code}' %s",
    o.as_is and "--path-as-is" or "", method, auth, data, q(base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text, text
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


local function count_requests()
  local n = 0
  for _ in ((read_file(reqlog) or "")):gmatch("[^\n]+") do n = n + 1 end
  return n
end
local function log_events(id)
  local s, b = http("GET", "/threads/" .. id .. "/events/log")
  return s == 200 and b.events or {}
end
local function find_event(id, name, pred)
  for _, e in ipairs(log_events(id)) do
    if e.event == name and (not pred or pred(e.data or {})) then return e end
  end
end
local function now() return tonumber(sh("date +%s")) or os.time() end


local function approvals() local s, b = http("GET", "/approvals"); return s == 200 and type(b) == "table" and b.approvals or {} end
local function one_pending(pred)
  return wait_for(function()
    for _, it in ipairs(approvals()) do if not pred or pred(it) then return it end end
  end, 150)
end
local sse_n = 0
-- The stream asks for a replay from before this serve's first event (an id
-- of no epoch gets a "gap" frame, then the whole ring, then live frames, each
-- once), so it counts the same however late curl connects. A fixed 0.3 s head
-- start was not enough under ctest -j8 beside builds (BTEST-38).
local function sse_start()
  sse_n = sse_n + 1
  local path = root .. "/sse" .. sse_n .. ".txt"
  os.execute(string.format("curl -sN --max-time 120 -H %s %s > %q 2>/dev/null &",
    q("Authorization: Bearer " .. token), q(base .. "/events?last_event_id=start"), path))
  return path
end
local function sse_count(path, name, id)
  local n = 0
  for line in ((read_file(path) or "")):gmatch("[^\n]+") do
    local payload = line:match("^data: (.*)$")
    if payload then
      local okj, e = pcall(json.decode, payload)
      if okj and type(e) == "table" and e.event == name and type(e.data) == "table" and e.data.id == id then n = n + 1 end
    end
  end
  return n
end

local result_ok, err = xpcall(function()
  -- ---- 1: policy inbox parks a plain serve job (POST /prompt) ------------------
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local s, b, raw = http("GET", "/approvals")
  eq(raw, '{"approvals":[]}', "an idle serve has an empty inbox")
  local sse = sse_start()
  s, b = http("POST", "/prompt", { text = "write p" })
  eq(s, 200, "POST /prompt accepted")
  local job = type(b) == "table" and b.id
  local p = one_pending()
  ck(p ~= nil, "the gated write is parked in GET /approvals, not denied")
  if p then
    eq(p.source, "serve", "a serve ask"); eq(p.tool, "write", "its tool"); eq(p.job, job, "its job")
    ck(type(p.diff) == "table" and p.diff.hunk and p.diff.hunk[1] and p.diff.hunk[1][2] == "p", "with the hunk")
    s = http("POST", "/approvals/" .. p.id, { decision = "allow" })
    eq(s, 200, "allow it")
    ck(wait_for(function() return read_file(root .. "/p.txt") == "p\n" end, 100), "the file exists")
    ck(wait_for(function() return (read_file(sse) or ""):find('"p done"', 1, true) end, 100), "the turn went on")
    s, b = http("POST", "/approvals/" .. p.id, { decision = "allow" })
    eq(s, 409, "a decided id is stale"); eq(type(b) == "table" and b.code, "stale_request", "stale_request")
  end

  -- ---- 2: a thread turn's ask, denied through the inbox --------------------------
  s, b = http("POST", "/threads", { repo = repo, title = "alpha" })
  eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread or {}
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write a", approvals = "headless" })
  eq(s, 202, "prompt A (approvals=headless still parks under policy inbox)")
  local a = one_pending(function(it) return it.thread_id == A.id end)
  ck(a ~= nil, "A's write is in the inbox under A's thread id")
  if a then
    eq(thread(A.id).pending_approvals, 1, "and counted on the thread")
    s = http("POST", "/approvals/" .. a.id, { decision = "deny" })
    eq(s, 200, "deny it")
    ck(idle(A.id) ~= nil, "A's turn ends")
    eq(sys.stat(A.cwd .. "/denied.txt"), nil, "the denied write never happened")
    ck(find_event(A.id, "thread:approval_decided", function(d) return d.decision == "reject" end) ~= nil,
      "the denial is on A's log")
  end
  if p and a then
    wait_for(function() return sse_count(sse, "approval:resolved", a.id) >= 1 end, 150)
    sleep(0.5)   -- a duplicate would come right behind the first
    eq(sse_count(sse, "approval:new", p.id), 1, "/events: approval:new once for the job's ask")
    eq(sse_count(sse, "approval:resolved", p.id), 1, "/events: approval:resolved once for the job's ask")
    eq(sse_count(sse, "approval:new", a.id), 1, "/events: approval:new once for A's ask")
    eq(sse_count(sse, "approval:resolved", a.id), 1, "/events: approval:resolved once for A's ask")
  end

  -- ---- 3: a parked ask survives a serve restart (BSWARM-43) -----------------------
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write b" })
  eq(s, 202, "prompt A again")
  local bk = one_pending(function(it) return it.thread_id == A.id end)
  ck(bk ~= nil, "A parks the write of b.txt")
  stop_serve()
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local again = one_pending(function(it) return bk and it.id == bk.id end)
  ck(again ~= nil, "after the restart the ask is still listed")
  if again then
    eq(again.orphaned, true, "as an orphan of the old process")
    eq(again.thread_id, A.id, "under A")
    ck(type(again.diff) == "table" and again.diff.hunk and again.diff.hunk[1][2] == "b survives", "with its hunk")
    eq(thread(A.id).pending_approvals, 1, "A counts it")
    s, b = http("POST", "/threads/" .. A.id .. "/approvals/" .. again.id, { decision = "approve" })
    eq(s, 200, "approve it through the thread route")
    eq(type(b) == "table" and b.outcome, "queued", "its replay is queued")
    ck(wait_for(function() return read_file(A.cwd .. "/b.txt") == "b survives\n" end, 100),
      "approving it after the restart creates the file")
    ck(wait_for(function() return find_event(A.id, "thread:approval_applied", function(d) return d.ok == true end) end, 50),
      "thread:approval_applied ok on A's log")
    eq(#approvals(), 0, "the inbox is empty")
    s = http("POST", "/approvals/" .. again.id, { decision = "allow" })
    eq(s, 409, "it cannot be approved twice")
  end
  ck(idle(A.id) ~= nil, "A is idle")
  stop_serve()

  -- ---- 4: every wait has a deadline ------------------------------------------------
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=1") then return end
  sse = sse_start()
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write c" })
  eq(s, 202, "prompt A with a 1s park timeout")
  ck(idle(A.id) ~= nil, "nobody answers and A's turn ends")
  local res = find_event(A.id, "permission:resolved", function(d) return d.decision == "expired" end)
  ck(res ~= nil, "the ask resolved as expired")
  ck(wait_for(function() return (read_file(sse) or ""):find('"approval:resolved"', 1, true)
    and (read_file(sse) or ""):find('"expired"', 1, true) end, 30), "approval:resolved says expired")
  eq(sys.stat(A.cwd .. "/c.txt"), nil, "the expired write never happened")
  eq(#approvals(), 0, "nothing left in the inbox")
  stop_serve()

  -- ---- 5: -p has no inbox: refused, exit 3 ----------------------------------------
  local work = root .. "/work"; sys.mkdir_p(work)
  local _, _, code = os.execute(string.format("cd %q && %s %q -p 'write d' --model claude-test-local >%q 2>%q </dev/null",
    work, env, bin, root .. "/p.out", root .. "/p.err"))
  eq(code, 3, "-p with policy inbox and no serve exits 3")
  ck((read_file(root .. "/p.err") or ""):find("refused", 1, true), "and says refused [" .. oneline(read_file(root .. "/p.err")) .. "]")
  eq(sys.stat(work .. "/d.txt"), nil, "the write never happened")

  -- ---- 6: cancel stops the turn's processes (BMUX-229) -----------------------------
  -- policy allow, so the bash call runs at once; the turn is cancelled while
  -- the command sleeps, and its write must never land in the worktree
  if not start_serve("BOGGART_HEADLESS_POLICY=allow") then return end
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "sleep then write", approvals = "headless" })
  eq(s, 202, "prompt A with a slow bash call")
  ck(wait_for(function() return sh("pgrep -f '[s]leep 30; echo late' || true"):find("%d") end, 100),
    "the bash call is running")
  s = http("POST", "/threads/" .. A.id .. "/cancel", {})
  eq(s, 202, "cancel the turn")
  ck(idle(A.id) ~= nil, "the turn ends")
  -- the command is killed, not left to finish: it would write in 30 s
  ck(wait_for(function() return not sh("pgrep -f '[s]leep 30; echo late' || true"):find("%d") end, 100),
    "and the command is gone")
  -- searched under the whole scratch root: bash starts in the project root,
  -- which for this serve is its launch directory, not the thread worktree
  eq(sh("find " .. q(root) .. " -name late.txt"), "", "nothing the turn started writes after the cancel")
  stop_serve()
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  headless_inbox: serve parks gated calls in one inbox, and they survive a restart\n")
  os.exit(0)
end
io.write(string.format("FAIL headless_inbox: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
