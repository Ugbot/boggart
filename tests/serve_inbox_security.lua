-- tests/serve_inbox_security.lua -- the approval inbox's security and resume
-- edges over real HTTP, serve with BOGGART_HEADLESS_POLICY=inbox:
--   1. BMUX-240: answering a write's ask with "always" runs THAT call (no
--      policy_changed), and later writes inside the workspace run unasked, but
--      a write through a dangling link to outside, and a '../' write to
--      outside, still ask (and the ask names where it lands, BMUX-238) and
--      write nothing when denied.
--   2. BMUX-241: an ask parked before a serve restart, approved after it, runs
--      the call AND resumes the turn: the model gets the real tool result.
--   3. BMUX-235: serve stopping with that approved replay still queued (behind
--      another thread's parked turn) leaves the ask pending for the next serve
--      instead of failing it as "outcome unknown"; approved again, it runs.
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
  io.write("serve_inbox_security: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_inbox_security: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/gd-sec-%d", math.random(1, 1e8))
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
-- a '../' climb past / from any worktree, then down to the scratch root
sys.mkdir_p(root .. "/outside")
local ABS_REL = string.rep("../", 24) .. root:sub(2) .. "/outside/abs.txt"
write_file(root .. "/script.json", json.encode({
  -- 1: A, always, then two outside writes that must still ask
  { tool_use = { id = "toolu_n", name = "write", input = { path = "normal.txt", content = "normal\n" } } },
  { text = "normal done" },
  { tool_use = { id = "toolu_l", name = "write", input = { path = "leaf.txt", content = "leaf\n" } } },
  { text = "leaf denied" },
  { tool_use = { id = "toolu_x", name = "write", input = { path = ABS_REL, content = "abs\n" } } },
  { text = "abs denied" },
  -- 2: B parks, restart, approve: the turn resumes
  { tool_use = { id = "toolu_t4", name = "write", input = { path = "t4.txt", content = "t4\n" } } },
  { text = "turn four done" },
  -- 3: C parks, restart, D parks live, C approved (queued), stop, start, C again
  { tool_use = { id = "toolu_c", name = "write", input = { path = "c.txt", content = "c\n" } } },
  { tool_use = { id = "toolu_d", name = "write", input = { path = "d.txt", content = "d\n" } } },
  { text = "c done" },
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

  -- ---- 1: always for write never widens the workspace (BMUX-240) -------------
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write normal" })
  eq(s, 202, "prompt A")
  local n = one_pending(function(it) return it.thread_id == A.id end)
  ck(n ~= nil, "the in-workspace write asks first")
  if n then
    s, b = http("POST", "/approvals/" .. n.id, { decision = "always" })
    eq(s, 200, "answer it always")
  end
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq(read_file(A.cwd .. "/normal.txt"), "normal\n", "the call the always answered ran")
  local r2 = requests()[2]
  local res2, err2 = result_for(r2, "toolu_n")
  ck(res2 and not res2:find("policy_changed", 1, true) and not err2,
    "and its tool_result is not policy_changed [" .. oneline(res2) .. "]")

  -- a dangling leaf link inside the worktree pointing outside
  local target = root .. "/outside/leaf-target.txt"
  sh("ln -s " .. q(target) .. " " .. q(A.cwd .. "/leaf.txt"))
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write leaf" })
  eq(s, 202, "prompt A: write through the link")
  local l = one_pending(function(it) return it.thread_id == A.id end)
  ck(l ~= nil, "a write through a dangling link to outside still asks after always")
  if l then
    eq(l.why, "outside the workspace", "why: outside the workspace")
    ck(tostring(l.summary):find("outside/leaf-target.txt", 1, true),
      "the ask names where the write lands (BMUX-238) [" .. oneline(l.summary) .. "]")
    eq(sys.stat(target), nil, "nothing is written while it waits")
    s = http("POST", "/approvals/" .. l.id, { decision = "deny" })
    eq(s, 200, "deny it")
  end
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq(sys.stat(target), nil, "the denied link write never happened")

  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write abs" })
  eq(s, 202, "prompt A: a '../' write")
  local x = one_pending(function(it) return it.thread_id == A.id end)
  ck(x ~= nil, "a '../' write to outside still asks after always")
  if x then
    eq(x.why, "outside the workspace", "why: outside the workspace")
    eq(sys.stat(root .. "/outside/abs.txt"), nil, "nothing is written while it waits")
    s = http("POST", "/approvals/" .. x.id, { decision = "deny" })
    eq(s, 200, "deny it")
  end
  ck(idle(A.id) ~= nil, "A's turn ends")
  eq(sh("ls " .. q(root .. "/outside")), "", "nothing at all was written outside the workspace")
  eq(count_requests(), 6, "six model requests so far")
  stop_serve()

  -- ---- 2: approved after a restart, the turn resumes (BMUX-241) -----------------
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  s, b = http("POST", "/threads", { repo = repo, title = "bravo" })
  eq(s, 201, "open B")
  local B = type(b) == "table" and b.thread or {}
  s = http("POST", "/threads/" .. B.id .. "/prompt", { text = "write t4" })
  eq(s, 202, "prompt B")
  local t4 = one_pending(function(it) return it.thread_id == B.id end)
  ck(t4 ~= nil, "B parks the write")
  stop_serve()
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local again = one_pending(function(it) return t4 and it.id == t4.id end)
  ck(again ~= nil and again.orphaned == true, "after the restart it is an orphan")
  if again then
    s, b = http("POST", "/approvals/" .. again.id, { decision = "allow" })
    eq(s, 200, "approve it"); eq(type(b) == "table" and b.outcome, "queued", "its replay is queued")
  end
  ck(wait_for(function() return read_file(B.cwd .. "/t4.txt") == "t4\n" end, 100), "the call ran")
  ck(wait_for(function() return count_requests() >= 8 end, 100), "the turn went back to the model")
  local res8 = result_for(requests()[8], "toolu_t4")
  ck(res8 and res8 ~= "[interrupted]" and not res8:find("Tool error", 1, true),
    "the model saw the real tool result [" .. oneline(res8) .. "]")
  ck(wait_for(function() return find_event(B.id, "thread:approval_applied", function(d) return d.ok == true and d.resumed == true end) end, 50),
    "thread:approval_applied says resumed")
  ck(wait_for(function() return find_event(B.id, "thread:turn_end", function(d)
    return type(d.turn) == "table" and d.turn.state == "done" and tostring(d.text):find("turn four done", 1, true) end) end, 100),
    "the resumed turn ends done with the model's reply")
  ck(idle(B.id) ~= nil, "B is idle")
  local hs, hist = http("GET", "/threads/" .. B.id .. "/history")
  local htext = hs == 200 and json.encode(hist) or ""
  ck(htext:find("turn four done", 1, true), "the transcript holds the reply")
  -- the event seq the history is as of, for a client to drop what its live
  -- feed shows too (BMUX-238 (4))
  ck(type(hist) == "table" and type(hist.seq) == "number" and hist.seq > 0 and type(hist.epoch) == "string",
    "the history says which event seq it is as of")
  stop_serve()

  -- ---- 3: a queued replay survives serve stopping (BMUX-235) ---------------------
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  s, b = http("POST", "/threads", { repo = repo, title = "charlie" })
  local C = type(b) == "table" and b.thread or {}
  s, b = http("POST", "/threads", { repo = repo, title = "delta" })
  local D = type(b) == "table" and b.thread or {}
  s = http("POST", "/threads/" .. C.id .. "/prompt", { text = "write c" })
  eq(s, 202, "prompt C")
  local ca = one_pending(function(it) return it.thread_id == C.id end)
  ck(ca ~= nil, "C parks the write")
  stop_serve()
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  s = http("POST", "/threads/" .. D.id .. "/prompt", { text = "write d" })
  eq(s, 202, "prompt D")
  local da = one_pending(function(it) return it.thread_id == D.id and not it.orphaned end)
  ck(da ~= nil, "D parks its write live, holding the serial queue")
  if ca then
    s, b = http("POST", "/approvals/" .. ca.id, { decision = "allow" })
    eq(s, 200, "approve C's orphan"); eq(type(b) == "table" and b.outcome, "queued", "queued behind D's turn")
  end
  sleep(0.5)
  eq(sys.stat(C.cwd .. "/c.txt"), nil, "C's call has not run yet")
  stop_serve()
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120") then return end
  local back = one_pending(function(it) return ca and it.id == ca.id end)
  ck(back ~= nil, "after the stop C's approved-but-unrun ask is pending again")
  ck(not find_event(C.id, "thread:approval_applied", function(d) return d.ok == false end),
    "and was not failed as outcome unknown")
  if back then
    s, b = http("POST", "/approvals/" .. back.id, { decision = "allow" })
    eq(s, 200, "approve it again"); eq(type(b) == "table" and b.outcome, "queued", "queued")
  end
  ck(wait_for(function() return read_file(C.cwd .. "/c.txt") == "c\n" end, 100), "now it runs")
  local dorph = one_pending(function(it) return da and it.id == da.id end)
  if dorph then http("POST", "/approvals/" .. dorph.id, { decision = "deny" }) end
  ck(idle(C.id) ~= nil, "C is idle")
  eq(sys.stat(D.cwd .. "/d.txt"), nil, "D's denied write never happened")
  stop_serve()
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_inbox_security: always stays inside the workspace; restarted asks resume; queued replays survive a stop\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_inbox_security: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
