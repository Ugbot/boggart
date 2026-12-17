-- tests/serve_two_inbox.lua -- several serves on one BOGGART_HOME share one kv
-- store, so they share the waitpoint rows (BSWARM-43, BMUX-163). An ask parked
-- by a serve that is still running belongs to it: no other serve lists it,
-- denies it or replays it. Once its owner is gone it is an orphan, and of two
-- serves answering it exactly one wins (compare-and-set on the row); the call
-- runs once. A decision made in a process with no serve loop (no serve up at
-- all) is recorded as "decided" and the next serve applies it.
-- Stand-in Messages API, scratch repo with a bare origin, isolated HOME and
-- BOGGART_HOME, real serve processes over TCP.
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
  io.write("serve_two_inbox: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_two_inbox: " .. tool .. " is required and was not found on PATH\n")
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
local root = string.format("/tmp/gd-s2i-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local env = string.format("env -u BOGGART_SERVE_TOKEN HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=inbox BOGGART_SERVE_PARK_TIMEOUT=300 "
  .. "ANTHROPIC_API_KEY=test-key", root .. "/home", root .. "/bh")

local origin, repo = root .. "/origin.git", root .. "/repo"
sh("git init -q --bare -b main " .. q(origin))
sh("git init -q -b main " .. q(repo))
local G = "git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
write_file(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")
sh(G .. "remote add origin " .. q(origin)); sh(G .. "push -q -u origin main"); sh(G .. "remote set-head origin main")

-- one stand-in model for every serve; requests are answered in this order
write_file(root .. "/script.json", json.encode({
  { tool_use = { id = "toolu_x", name = "write", input = { path = "x.txt", content = "DENIED CONTENT\n" } } },
  { text = "x denied" },
  { tool_use = { id = "toolu_y", name = "write", input = { path = "y.txt", content = "y once\n" } } },
  { text = "y resumed" },   -- the replayed call's turn resumes with its result (BMUX-241)
  { tool_use = { id = "toolu_z", name = "write", input = { path = "z.txt", content = "z later\n" } } },
  { text = "spare" }, { text = "spare" },
}))
local srv = io.popen(string.format("python3 %q %q 150 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", root .. "/requests.jsonl", root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local S = {}
local function start(name)
  local out = root .. "/" .. name .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, out), "r")
  local s = { name = name, pid = tonumber(p:read("l")), log = out }; p:close()
  for _ = 1, 200 do
    local log = read_file(out) or ""
    s.base = log:match("serving on (http://127%.0%.0%.1:%d+)")
    s.token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
    if s.base and s.token then break end
    sleep(0.1)
  end
  ck(s.base and s.token, name .. " came up [" .. oneline(read_file(out)) .. "]")
  S[name] = s
  return s
end
local function stop(s)
  if not (s and s.pid) then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", s.pid))
  for _ = 1, 80 do
    if not os.execute(string.format("kill -0 %d 2>/dev/null", s.pid)) then break end
    sleep(0.1)
  end
  os.execute(string.format("kill -KILL %d 2>/dev/null", s.pid))
  s.pid = nil
end

local function curl_cmd(s, method, path, body)
  local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(body))) or ""
  return string.format("curl -s --max-time 10 -X %s -H %s %s -w '\\n%%{http_code}' %s",
    method, q("Authorization: Bearer " .. s.token), data, q(s.base .. path))
end
local function parse(raw)
  local text, code = (raw or ""):match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text, text
end
local function http(s, method, path, body) return parse(sh(curl_cmd(s, method, path, body))) end

local function wait_for(pred, tries)
  for _ = 1, tries or 200 do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
end
local function approvals(s) local c, b = http(s, "GET", "/approvals"); return c == 200 and type(b) == "table" and b.approvals or {} end
local function find(s, id) for _, it in ipairs(approvals(s)) do if it.id == id then return it end end end
local function one_pending(s, pred)
  return wait_for(function() for _, it in ipairs(approvals(s)) do if not pred or pred(it) then return it end end end, 150)
end
local function log_events(s, tid)
  local c, b = http(s, "GET", "/threads/" .. tid .. "/events/log")
  return c == 200 and b.events or {}
end
local function count_events(s, tid, name, pred)
  local n = 0
  for _, e in ipairs(log_events(s, tid)) do
    if e.event == name and (not pred or pred(e.data or {})) then n = n + 1 end
  end
  return n
end
local function idle(s, tid)
  return wait_for(function()
    local c, b = http(s, "GET", "/threads/" .. tid)
    return c == 200 and b.thread and b.thread.active_turn == json.null
  end, 300)
end

local result_ok, err = xpcall(function()
  -- ---- 1: a live serve's ask is its own ------------------------------------------
  local A = start("A")
  local c, b = http(A, "POST", "/threads", { repo = repo, title = "two" })
  eq(c, 201, "open a thread on A")
  local T = type(b) == "table" and b.thread or {}
  eq(http(A, "POST", "/threads/" .. T.id .. "/prompt", { text = "write x" }), 202, "prompt it")
  local x = one_pending(A, function(it) return it.thread_id == T.id end)
  ck(x ~= nil, "A parks the write of x.txt")
  if not x then return end
  local B = start("B")
  sleep(1.5) -- past one sweep tick of B
  eq(find(B, x.id), nil, "B does not list an ask A still holds")
  local _, _, raw = http(B, "GET", "/approvals")
  eq(raw, '{"approvals":[]}', "B's inbox is empty")
  c, b = http(B, "POST", "/approvals/" .. x.id, { decision = "deny" })
  eq(c, 409, "B cannot deny A's ask")
  eq(type(b) == "table" and b.code, "stale_request", "stale_request")
  c = http(B, "POST", "/approvals/" .. x.id, { decision = "allow" })
  eq(c, 409, "nor allow it")
  eq(count_events(A, T.id, "thread:approval_decided", function(d) return d.request_id == x.id end), 0,
    "no decision reached the thread log")
  ck(find(A, x.id) ~= nil, "A still holds the ask")
  -- A denies; then A goes away and B is asked to allow what A denied
  c = http(A, "POST", "/approvals/" .. x.id, { decision = "deny" })
  eq(c, 200, "A denies its own ask")
  ck(idle(A, T.id), "A's turn ends")
  stop(A)
  c, b = http(B, "POST", "/approvals/" .. x.id, { decision = "allow" })
  eq(c, 409, "after A stops, B cannot allow the ask A denied")
  sleep(1)
  eq(sys.stat(T.cwd .. "/x.txt"), nil, "the denied write never happened")

  -- ---- 2: an orphan answered by two serves runs once --------------------------------
  A = start("A2")
  eq(http(A, "POST", "/threads/" .. T.id .. "/prompt", { text = "write y" }), 202, "prompt the thread on A2")
  local y = one_pending(A, function(it) return it.thread_id == T.id end)
  ck(y ~= nil, "A2 parks the write of y.txt")
  if not y then return end
  local C = start("C")
  eq(find(C, y.id), nil, "C does not list it while A2 lives")
  stop(A)
  local yb = one_pending(B, function(it) return it.id == y.id end)
  ck(yb and yb.orphaned == true, "once A2 is gone, the running B lists it as an orphan, without a restart")
  ck(one_pending(C, function(it) return it.id == y.id end), "so does C")
  -- both answer at once
  local fb, fc = root .. "/allow_b.txt", root .. "/allow_c.txt"
  os.execute(string.format("(%s > %q 2>&1 &) ; (%s > %q 2>&1 &)",
    curl_cmd(B, "POST", "/approvals/" .. y.id, { decision = "allow" }), fb,
    curl_cmd(C, "POST", "/approvals/" .. y.id, { decision = "allow" }), fc))
  ck(wait_for(function() return (read_file(fb) or ""):find("%d%d%d$") and (read_file(fc) or ""):find("%d%d%d$") end, 100),
    "both answers came back")
  local cb, bb = parse(read_file(fb)); local cc, bc = parse(read_file(fc))
  local codes = { cb, cc }; table.sort(codes)
  eq(codes[1], 200, "one serve wins [" .. oneline(read_file(fb)) .. " / " .. oneline(read_file(fc)) .. "]")
  eq(codes[2], 409, "the other gets 409")
  local winner = cb == 200 and B or C
  local loser = winner == B and C or B
  eq((cb == 200 and bb or bc).outcome, "queued", "the winner queues the replay")
  eq((cb == 200 and bc or bb).code, "stale_request", "the loser is told stale_request")
  ck(wait_for(function() return read_file(T.cwd .. "/y.txt") == "y once\n" end, 100), "y.txt is written")
  ck(wait_for(function() return count_events(winner, T.id, "thread:approval_applied", function(d) return d.request_id == y.id end) == 1 end, 50),
    "the outcome is on the thread log")
  sleep(1.5)
  eq(count_events(winner, T.id, "thread:approval_applied", function(d) return d.request_id == y.id end), 1, "exactly once")
  eq(find(loser, y.id), nil, "the loser no longer lists it")
  eq(find(winner, y.id), nil, "nor the winner")

  -- ---- 3: decided while no serve was up ------------------------------------------
  ck(idle(winner, T.id), "the resumed turn ends")
  stop(loser)        -- the winner holds the thread's lease; prompt there
  eq(http(winner, "POST", "/threads/" .. T.id .. "/prompt", { text = "write z" }), 202, "prompt the thread again")
  local z = one_pending(winner, function(it) return it.thread_id == T.id end)
  ck(z ~= nil, "it parks the write of z.txt")
  if not z then return end
  stop(winner)
  write_file(root .. "/decide.lua", string.format([[
local approvals = require("approvals")
local res, code, why = approvals.decide(%q, "allow")
local secs = require("serveloop").seconds
io.write(require("json").encode({ outcome = res and res.outcome, code = code, why = why,
  park = secs("BOGGART_SERVE_PARK_TIMEOUT", 600), nan = secs("T15_NAN", 600) }), "\n")
]], z.id))
  -- (an infinite park timeout is clamped: every wait has a finite, storable deadline)
  local o = sh(string.format("cd %q && %s BOGGART_SERVE_PARK_TIMEOUT=1e999 T15_NAN=nan %q --eval %q",
    root, env, bin, root .. "/decide.lua"))
  ck(o:find('"park":604800', 1, true), "BOGGART_SERVE_PARK_TIMEOUT=1e999 is clamped to a week [" .. oneline(o) .. "]")
  ck(o:find('"nan":600', 1, true), "a NaN timeout falls back to the default")
  ck(o:find('"outcome":"decided"', 1, true), "with no serve up, a decision is recorded [" .. oneline(o) .. "]")
  eq(sys.stat(T.cwd .. "/z.txt"), nil, "nothing ran yet")
  local D = start("D")
  ck(wait_for(function() return read_file(T.cwd .. "/z.txt") == "z later\n" end, 100),
    "the next serve applies the recorded decision")
  ck(wait_for(function() return count_events(D, T.id, "thread:approval_applied", function(d) return d.request_id == z.id and d.ok == true end) == 1 end, 50),
    "and writes the outcome to the thread")
  eq(#approvals(D), 0, "the inbox is empty")
  stop(D)
end, debug.traceback)

for _, s in pairs(S) do stop(s) end
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
if fails == 0 then
  io.write("ok  serve_two_inbox: serves sharing a home answer only their own or orphaned asks, once\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_two_inbox: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
