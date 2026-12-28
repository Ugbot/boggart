-- tests/serve_perm_holes.lua -- the permission holes of slice 2 over real
-- HTTP, serve with BOGGART_HEADLESS_POLICY=inbox:
--   BMUX-244  a thread turn's bash runs in the thread's worktree, not the
--             serve's cwd
--   BMUX-243  after "always" for bash, a command that writes outside the
--             workspace still asks and writes nothing until answered; an
--             in-workspace command runs unasked
--   BMUX-246  that "always" widens its thread only; an ask parked before a
--             restart and answered "always" after it widens only its own
--             thread, and the process tool_policy never changes
--   BMUX-247  a write approved through a link repointed while it waited is
--             refused and writes to neither target; an unchanged one runs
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
  io.write("serve_perm_holes: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_perm_holes: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/gd-ph-%d", math.random(1, 1e8))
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
sys.mkdir_p(root .. "/outside")
local OUTF = root .. "/outside/f"
local function bash(id, command) return { tool_use = { id = id, name = "bash", input = { command = command } } } end
local function write(id, path, content) return { tool_use = { id = id, name = "write", input = { path = path, content = content } } } end
-- a '../' climb past / from any worktree, then down to the scratch root
local CLIMB = string.rep("../", 40) .. root:sub(2) .. "/outside/f"
local function script(climb)
  write_file(root .. "/script.json", json.encode({
    bash("toolu_pwd", "pwd > where.txt; touch made.txt"), { text = "pwd done" },          -- 1, 2
    bash("toolu_in", "echo in > in.txt"), { text = "in done" },                          -- 3, 4
    bash("toolu_out", "echo x > " .. climb), { text = "out denied" },                     -- 5, 6
    bash("toolu_in2", "echo in2 > in2.txt"), { text = "in2 done" },                      -- 7, 8
    bash("toolu_b", "echo b > b.txt"),                                                   -- 9 (restart)
    bash("toolu_b2", "echo b2 > b2.txt"), { text = "b done" },                           -- 10, 11
    bash("toolu_c", "echo c > c.txt"), { text = "c denied" },                            -- 12, 13
    write("toolu_lnk", "lnk.txt", "moved\n"), { text = "lnk refused" },                  -- 14, 15
    write("toolu_lnk2", "lnk2.txt", "kept\n"), { text = "lnk2 done" },                   -- 16, 17
    write("toolu_lnk3", "lnk3.txt", "moved3\n"),                                         -- 18 (restart)
  }))
end
-- the climb is spelled with backslash escapes (`\.\./`), which sh reads as
-- `../`: the check must read it the same way (review of BMUX-243); the plain
-- spelling is covered in tests/perm_holes.lua
script((CLIMB:gsub("%.%./", "\\.\\./")))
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
local function sse_start()
  sse_n = sse_n + 1
  local path = root .. "/sse" .. sse_n .. ".txt"
  os.execute(string.format("curl -sN --max-time 60 -H %s %s > %q 2>/dev/null &",
    q("Authorization: Bearer " .. token), q(base .. "/events"), path))
  sleep(0.3)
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


local function requests()
  local out = {}
  for line in ((read_file(reqlog) or "")):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, line)
    out[#out + 1] = okj and r or {}
  end
  return out
end
-- the tool_result a request carried for tool_use id `tid`, or nil
local function result_for(req, tid)
  for _, m in ipairs((req or {}).messages or {}) do
    if m.role == "user" and type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.tool_use_id == tid then
          local c = b.content
          if type(c) == "table" then
            local parts = {}
            for _, p in ipairs(c) do parts[#parts + 1] = tostring(p.text or "") end
            c = table.concat(parts)
          end
          return tostring(c), b.is_error
        end
      end
    end
  end
end


local result_ok, err = xpcall(function()
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local s, b = http("POST", "/threads", { repo = repo, title = "alpha" })
  eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread or {}
  local Acwd = sh("cd " .. q(A.cwd) .. " && pwd -P"):gsub("%s+$", "")

  -- ---- BMUX-244: a thread's bash runs in its worktree --------------------------
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "where am I" })
  eq(s, 202, "prompt A: pwd")
  local p = one_pending(function(it) return it.thread_id == A.id end)
  ck(p ~= nil and p.tool == "bash", "the bash call asks (smart)")
  if p then eq(select(1, http("POST", "/approvals/" .. p.id, { decision = "allow" })), 200, "allow it") end
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq((read_file(A.cwd .. "/where.txt") or ""):gsub("%s+$", ""), Acwd, "where.txt names the thread's worktree (#6288)")
  eq(sys.stat(A.cwd .. "/made.txt"), "file", "made.txt is in the worktree")
  eq(sys.stat(root .. "/made.txt"), nil, "the serve's cwd is untouched")
  eq(sys.stat(repo .. "/made.txt"), nil, "the main checkout is untouched")

  -- ---- BMUX-243: always for bash does not reach outside ---------------------------
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "in" })
  eq(s, 202, "prompt A: in-workspace bash")
  local i = one_pending(function(it) return it.thread_id == A.id end)
  ck(i ~= nil, "it asks first")
  if i then eq(select(1, http("POST", "/approvals/" .. i.id, { decision = "always" })), 200, "answer always") end
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq(read_file(A.cwd .. "/in.txt"), "in\n", "the call the always answered ran")

  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "out" })
  eq(s, 202, "prompt A: a bash write outside")
  local o = one_pending(function(it) return it.thread_id == A.id end)
  ck(o ~= nil, "a bash write outside the workspace still asks after always (#6286)")
  if o then
    ck(tostring(o.why):find("outside the workspace", 1, true), "why says outside the workspace [" .. oneline(o.why) .. "]")
    eq(sys.stat(OUTF), nil, "nothing exists outside while it waits")
    eq(select(1, http("POST", "/approvals/" .. o.id, { decision = "deny" })), 200, "deny it")
  end
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq(sys.stat(OUTF), nil, "the denied command wrote nothing outside")

  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "in2" })
  eq(s, 202, "prompt A: another in-workspace bash")
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq(read_file(A.cwd .. "/in2.txt"), "in2\n", "an in-workspace bash under the always ran unasked (#6287)")
  ck(not find_event(A.id, "permission:ask", function(d) return tostring(d.summary):find("in2", 1, true) end),
    "and was never asked")

  -- ---- BMUX-246: the always is A's, not the process's or B's ---------------------
  local ps, pb = http("GET", "/permissions")
  eq(ps, 200, "GET /permissions")
  eq(type(pb) == "table" and type(pb.tool_policy) == "table" and pb.tool_policy.bash, nil,
    "the process tool_policy holds no bash grant")
  s, b = http("POST", "/threads", { repo = repo, title = "bravo" })
  eq(s, 201, "open B")
  local B = type(b) == "table" and b.thread or {}
  s = http("POST", "/threads/" .. B.id .. "/prompt", { text = "b" })
  eq(s, 202, "prompt B")
  local bq = one_pending(function(it) return it.thread_id == B.id end)
  ck(bq ~= nil and bq.tool == "bash", "B's bash still asks: A's always is A's only")
  stop_serve()

  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local orphan = one_pending(function(it) return bq and it.id == bq.id end)
  ck(orphan ~= nil and orphan.orphaned == true, "after the restart B's ask is an orphan")
  if orphan then
    s, b = http("POST", "/approvals/" .. orphan.id, { decision = "always" })
    eq(s, 200, "answer it always after the restart [" .. oneline(json.encode(b)) .. "]")
    eq(type(b) == "table" and b.outcome, "queued", "its replay is queued")
  end
  ck(wait_for(function() return read_file(B.cwd .. "/b.txt") == "b\n" end, 100), "the approved call ran in B's worktree")
  ck(wait_for(function() return read_file(B.cwd .. "/b2.txt") == "b2\n" end, 150),
    "the resumed turn's next bash ran unasked under B's always")
  ck(idle(B.id) ~= nil, "B is idle")
  ps, pb = http("GET", "/permissions")
  eq(type(pb) == "table" and type(pb.tool_policy) == "table" and pb.tool_policy.bash, nil,
    "the process tool_policy is unchanged after the restart's always (#6292)")
  s, b = http("POST", "/threads", { repo = repo, title = "charlie" })
  eq(s, 201, "open C")
  local C = type(b) == "table" and b.thread or {}
  s = http("POST", "/threads/" .. C.id .. "/prompt", { text = "c" })
  eq(s, 202, "prompt C")
  local cq = one_pending(function(it) return it.thread_id == C.id end)
  ck(cq ~= nil and cq.tool == "bash", "a second thread's bash still asks (#6292)")
  if cq then http("POST", "/approvals/" .. cq.id, { decision = "deny" }) end
  ck(idle(C.id) ~= nil, "C's turn ends")
  eq(sys.stat(C.cwd .. "/c.txt"), nil, "the denied call did not run")

  -- ---- BMUX-247: an approved write re-resolves its target ------------------------
  local TA, TB = root .. "/outside/A.txt", root .. "/outside/B.txt"
  sh("ln -s " .. q(TA) .. " " .. q(C.cwd .. "/lnk.txt"))
  s = http("POST", "/threads/" .. C.id .. "/prompt", { text = "lnk" })
  eq(s, 202, "prompt C: write through a link")
  local la = one_pending(function(it) return it.thread_id == C.id end)
  ck(la ~= nil, "the write through the link asks")
  if la then
    ck(tostring(la.summary):find("outside/A.txt", 1, true), "the ask names A [" .. oneline(la.summary) .. "]")
    sh("ln -sfn " .. q(TB) .. " " .. q(C.cwd .. "/lnk.txt"))
    eq(select(1, http("POST", "/approvals/" .. la.id, { decision = "allow" })), 200, "approve it after the repoint")
  end
  ck(idle(C.id) ~= nil, "C's turn ends")
  eq(sys.stat(TA), nil, "nothing was written at A (#6293)")
  eq(sys.stat(TB), nil, "nothing was written at B")
  local res = result_for(requests()[15], "toolu_lnk")
  ck(res and res:find("target changed", 1, true), "the model is told the target changed [" .. oneline(res) .. "]")

  local TK = root .. "/outside/K.txt"
  sh("ln -s " .. q(TK) .. " " .. q(C.cwd .. "/lnk2.txt"))
  s = http("POST", "/threads/" .. C.id .. "/prompt", { text = "lnk2" })
  eq(s, 202, "prompt C: an unchanged link")
  local lk = one_pending(function(it) return it.thread_id == C.id end)
  ck(lk ~= nil, "it asks")
  if lk then eq(select(1, http("POST", "/approvals/" .. lk.id, { decision = "allow" })), 200, "approve it") end
  ck(idle(C.id) ~= nil, "C's turn ends")
  eq(read_file(TK), "kept\n", "an unchanged target runs after approval (#6294)")
  eq(count_requests(), 17, "seventeen model requests")

  -- the same across a restart, with both targets inside the workspace, so the
  -- ask never named one (BMUX-260)
  local IA, IB = C.cwd .. "/in-a.txt", C.cwd .. "/in-b.txt"
  sh("ln -s in-a.txt " .. q(C.cwd .. "/lnk3.txt"))
  s = http("POST", "/threads/" .. C.id .. "/prompt", { text = "lnk3" })
  eq(s, 202, "prompt C: write through a link inside the workspace")
  local li = one_pending(function(it) return it.thread_id == C.id end)
  ck(li ~= nil and li.tool == "write", "it asks")
  stop_serve()
  sh("ln -sfn in-b.txt " .. q(C.cwd .. "/lnk3.txt"))
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local lo = one_pending(function(it) return li and it.id == li.id end)
  ck(lo ~= nil and lo.orphaned == true, "after the restart it is an orphan")
  if lo then eq(select(1, http("POST", "/approvals/" .. lo.id, { decision = "allow" })), 200, "approve it after the repoint") end
  local applied = wait_for(function()
    return find_event(C.id, "thread:approval_applied", function(d) return li and d.request_id == li.id end)
  end, 300)
  ck(applied ~= nil, "the replay ended")
  if applied then
    eq(applied.data.ok, false, "and was refused")
    ck(tostring(applied.data.result):find("target changed", 1, true), "saying why [" .. oneline(applied.data.result) .. "]")
  end
  local moved = find_event(C.id, "permission:target_changed", function(d) return li and d.request_id == li.id end)
  ck(moved and tostring(moved.data.was):find("in-a.txt", 1, true) and tostring(moved.data.now):find("in-b.txt", 1, true),
    "permission:target_changed names both [" .. oneline(json.encode(moved)) .. "]")
  eq(sys.stat(IA), nil, "nothing was written at the old target")
  eq(sys.stat(IB), nil, "nothing was written at the new one")
  stop_serve()
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_perm_holes: thread bash runs in its worktree; bash always stays inside; always widens one thread; moved targets refuse\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_perm_holes: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
