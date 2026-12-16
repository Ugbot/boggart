-- tests/serve_threads_liveness.lua -- a parked approval is bounded and never
-- holds the serve queue (BMUX-144 review). boggart serve runs one turn at a
-- time; a thread turn parks gated calls until a client answers. Here nobody
-- answers, and the test asserts that:
--   1. another thread's queued turn still runs: the ask expires after
--      BOGGART_SERVE_PARK_CONTENDED once work is waiting (decision "expired",
--      permission:resolved and thread:approval_expired on the thread's log);
--   2. with nothing queued, BOGGART_SERVE_PARK_TIMEOUT still ends the wait;
--   3. SIGTERM stops a daemon whose only turn is parked.
-- Real HTTP against `boggart serve` on TCP, a scratch repository, and the
-- stand-in Messages API (tests/fixtures/http/messages_server.py).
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
  io.write("serve_threads_liveness: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_threads_liveness: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/gd-stl-%d", math.random(1, 1e8))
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
  { tool_use = { id = "toolu_a1", name = "write", input = { path = "a1.txt", content = "a\n" } } },
  { text = "alpha gave up" },      -- A, after its ask expired (contended)
  { text = "bravo ran" },          -- B, queued behind A
  { tool_use = { id = "toolu_a2", name = "write", input = { path = "a2.txt", content = "a\n" } } },
  { text = "alpha gave up again" },-- A, after its ask expired (nothing queued)
  { tool_use = { id = "toolu_a3", name = "write", input = { path = "a3.txt", content = "a\n" } } },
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

local result_ok, err = xpcall(function()
  -- ---- 1: an unanswered ask does not hold the queue ------------------------------
  -- A parks a gated write and nobody answers. B is prompted meanwhile. With
  -- other work queued the ask expires after BOGGART_SERVE_PARK_CONTENDED, A's
  -- turn ends with the write refused, and B runs.
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=120 BOGGART_SERVE_PARK_CONTENDED=1") then return end
  local s, b = http("POST", "/threads", { repo = repo, title = "alpha" })
  eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread or {}
  s, b = http("POST", "/threads", { repo = repo, title = "bravo" })
  eq(s, 201, "open B")
  local B = type(b) == "table" and b.thread or {}
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write a1" })
  eq(s, 202, "prompt A")
  ck(wait_for(function() local t = thread(A.id); return t and t.pending_approvals == 1 end, 150),
    "A parks its write as an approval")
  local t0 = now()
  s, b = http("POST", "/threads/" .. B.id .. "/prompt", { text = "run b" })
  eq(s, 202, "prompt B while A waits")
  ck(idle(B.id) ~= nil, "B's turn runs and ends although nobody answered A")
  local waited = now() - t0
  ck(waited < 60, "well before the uncontended timeout (" .. waited .. "s)")
  s, b = http("GET", "/threads/" .. B.id)
  local recent = type(b) == "table" and b.thread and b.thread.recent_turns or {}
  eq(recent[#recent] and recent[#recent].state, "done", "B's turn is done")
  s, b = http("GET", "/threads/" .. B.id .. "/history")
  ck(json.encode(type(b) == "table" and b.items or {}):find("bravo ran", 1, true), "B's reply is in its history")
  local res = find_event(A.id, "permission:resolved", function(d) return d.decision == "expired" end)
  ck(res ~= nil, "A's ask resolved as expired on A's log")
  ck(res and tostring(res.data.reason):find("queued", 1, true), "because other work was queued (" .. tostring(res and res.data.reason) .. ")")
  ck(find_event(A.id, "thread:approval_expired") ~= nil, "thread:approval_expired on A's log")
  ck(idle(A.id) ~= nil, "A is idle")
  eq(sys.stat(A.cwd .. "/a1.txt"), nil, "the expired write never happened")
  s, b = http("GET", "/threads/" .. A.id .. "/history")
  ck(json.encode(type(b) == "table" and b.items or {}):find("alpha gave up", 1, true), "A's turn went on with the refusal")
  eq(count_requests(), 3, "three model requests: A, A after the refusal, B")
  stop_serve()

  -- ---- 2: nothing queued: the full timeout still bounds the ask -----------------
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=2 BOGGART_SERVE_PARK_CONTENDED=1") then return end
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write a2" })
  eq(s, 202, "prompt A after a restart")
  ck(wait_for(function() local t = thread(A.id); return t and t.pending_approvals == 1 end, 150), "A parks again")
  ck(idle(A.id) ~= nil, "the ask expires on its own and A's turn ends")
  res = find_event(A.id, "permission:resolved", function(d) return d.decision == "expired" end)
  eq(res and res.data.reason, "timeout", "expired by the plain timeout")
  eq(sys.stat(A.cwd .. "/a2.txt"), nil, "and the write never happened")
  stop_serve()

  -- ---- 3: a parked turn does not keep the daemon alive on SIGTERM ---------------
  if not start_serve("BOGGART_SERVE_PARK_TIMEOUT=300") then return end
  s = http("POST", "/threads/" .. A.id .. "/prompt", { text = "write a3" })
  eq(s, 202, "prompt A once more")
  ck(wait_for(function() local t = thread(A.id); return t and t.pending_approvals == 1 end, 150), "A parks a third time")
  local p = pid
  os.execute(string.format("kill -TERM %d 2>/dev/null", p))
  local gone = wait_for(function() return not os.execute(string.format("kill -0 %d 2>/dev/null", p)) end, 50)
  ck(gone, "serve exits within 5s of SIGTERM with an ask parked")
  if gone then pid = nil end
  ck(not (read_file(out) or ""):find("a3.txt", 1, true) or sys.stat(A.cwd .. "/a3.txt") == nil, "the parked write never happened")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_threads_liveness: a parked ask is bounded and never holds the queue\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_threads_liveness: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
