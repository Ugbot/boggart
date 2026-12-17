-- tests/serve_threads_review.lua -- review depth over the /threads API and the
-- thread CLI: `boggart serve` on TCP, a scratch repository with a bare origin,
-- the stand-in Messages API.
--
--   BMUX-242 (2)  after a serve restart `boggart thread show` lists the turns
--   BMUX-130      POST /threads/:id/diff computes the diff off the loop: a git
--                 that takes 2 s does not hold GET /routes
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
  io.write("serve_threads_review: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_threads_review: " .. tool .. " is required and was not found on PATH\n")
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

-- what the stand-in model says, one entry per request, in order
local big, big1 = {}, {}
for i = 1, 20 do big[i] = "line " .. i; big1[i] = big[i] end
big1[2], big1[19] = "X2", "X19"
local BIG = table.concat(big, "\n") .. "\n"
local BIG1 = table.concat(big1, "\n") .. "\n"
write_file(repo .. "/big.txt", BIG)
sh(G .. "add -A"); sh(G .. "commit -q -m big"); sh(G .. "push -q origin main")

-- what the stand-in model says, one entry per request, in order
write_file(root .. "/script.json", json.encode({
  { tool_use = { id = "toolu_1", name = "write", input = { path = "big.txt", content = BIG1 } } },
  { text = "edited big" },
  { tool_use = { id = "toolu_2", name = "write", input = { path = "b.txt", content = "bee\n" } } },
  { text = "made b" },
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
  -- a watchdog: if this test process dies (ctest's timeout kills it before
  -- the cleanup below runs), the serve is killed too, so no serve outlives it
  if pid then
    os.execute(string.format("(while kill -0 %d 2>/dev/null && kill -0 %d 2>/dev/null; do sleep 1; done; "
      .. "kill -0 %d 2>/dev/null || kill -KILL %d 2>/dev/null) >/dev/null 2>&1 </dev/null &",
      sys.pid(), pid, sys.pid(), pid))
  end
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


-- the thread CLI against the running serve: rc, stdout, stderr
local runs = 0
local function cli(args)
  runs = runs + 1
  local o, e = root .. "/cli" .. runs .. ".out", root .. "/cli" .. runs .. ".err"
  local rc = select(3, os.execute(string.format("cd %q && %s %q thread --url %s --token %s %s >%q 2>%q </dev/null",
    root, env, bin, base, token, args, o, e)))
  return rc, read_file(o) or "", read_file(e) or ""
end

local function op_result(id, b)
  local op = type(b) == "table" and type(b.op) == "table" and b.op or {}
  return wait_for(function()
    local st, ob = http("GET", "/threads/" .. id .. "/ops/" .. tostring(op.id))
    return st == 200 and ob.op.state ~= "running" and ob.op
  end, 300) or {}
end

local function git_in(dir, args) return sh("git -C " .. q(dir) .. " " .. args) end

local result_ok, err = xpcall(function()
  if not start_serve() then return end
  local s, b = http("POST", "/threads", { repo = repo, title = "review me", base = "main" })
  eq(s, 201, "open the thread")
  local A = type(b) == "table" and b.thread or {}
  local id = A.id
  for i, text in ipairs({ "edit big", "make b" }) do
    s = http("POST", "/threads/" .. id .. "/prompt", { text = text })
    eq(s, 202, "prompt " .. i .. " accepted")
    ck(approve_all(id) ~= nil, "turn " .. i .. " ends [" .. oneline(read_file(out)) .. "]")
  end
  eq(read_file(A.cwd .. "/b.txt"), "bee\n", "turn 2's write landed")

  -- ---- BMUX-242 (2): show after a restart lists the turns ---------------------------
  stop_serve()
  if not start_serve() then return end
  local rc, o, e = cli("show " .. id)
  eq(rc, 0, "thread show after a restart [" .. oneline(e) .. "]")
  local after = o:match("recent turns:\n(.*)$") or ""
  local listed = 0
  for line in after:gmatch("[^\n]+") do if line:match("^  %S") then listed = listed + 1 end end
  ck(listed >= 2, "show lists both turns under 'recent turns:' [" .. oneline(o) .. "]")
  -- a thread whose stored turn summaries are gone (turns run before they
  -- were stored, or a row written over): show falls back to the durable
  -- checkpoints and the transcript, never a bare header
  stop_serve()
  local f = root .. "/eval.lua"
  write_file(f, "local ts = require('threadstore')\nbog.store.open()\n"
    .. string.format("local r = ts.get(%q); local m = r.meta or {}; m.recent_turns = nil; ts.set(%q, { meta = m })\n", id, id)
    .. "io.write('eval-ok\\n')\n")
  local ev = sh(string.format("cd %q && %s %q --eval %q", root, env, bin, f))
  ck(ev:find("eval-ok", 1, true), "dropped the stored turn summaries [" .. oneline(ev) .. "]")
  if not start_serve() then return end
  rc, o, e = cli("show " .. id)
  eq(rc, 0, "thread show without stored summaries [" .. oneline(e) .. "]")
  ck(not o:find("recent turns:\n$") and not o:find("recent turns:\nturns:", 1, true), "no bare 'recent turns:' header [" .. oneline(o) .. "]")
  ck(o:find("\nturns:\n  turn 1 %x%x%x%x%x%x%x  > edit big\n  turn 2 %x%x%x%x%x%x%x  > make b\n"),
    "show lists turn 1 and 2 with their checkpoints and prompts [" .. oneline(o) .. "]")

  local W = A.cwd

  -- ---- BMUX-130 #5598: the diff off the loop --------------------------------------
  -- a git that takes 2 s while the flag file exists; POST /threads/:id/diff
  -- runs it as proc children on a background actor, so GET /routes answers
  -- at once while the diff is still being computed
  local realgit = sh("command -v git"):gsub("%s+$", "")
  local stub, flag = root .. "/stub", root .. "/slow.flag"
  sys.mkdir_p(stub)
  write_file(stub .. "/git", "#!/bin/sh\n[ -f " .. q(flag) .. " ] && sleep 2\nexec " .. q(realgit) .. ' "$@"\n')
  os.execute("chmod 700 " .. q(stub .. "/git"))
  stop_serve()
  serve_extra = string.format("PATH=%q", stub .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"))
  if not start_serve() then return end
  write_file(W .. "/fresh.txt", "untracked only\n")
  write_file(flag, "1")
  local function ms() local p = io.popen("python3 -c 'import time; print(int(time.time()*1000))'"); local v = tonumber(p:read("l")); p:close(); return v end
  local t0 = ms()
  s, b = http("POST", "/threads/" .. id .. "/diff", { mode = "uncommitted" })
  local t1 = ms()
  eq(s, 202, "POST diff starts an op [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  ck(t1 - t0 < 1500, "and answers before git does (" .. (t1 - t0) .. " ms)")
  local t2 = ms()
  local rs = http("GET", "/routes")
  local t3 = ms()
  eq(rs, 200, "GET /routes while the diff runs")
  ck(t3 - t2 < 500, "GET /routes is not held by the slow git (" .. (t3 - t2) .. " ms, want < 500)")
  local st0, ob0 = http("GET", "/threads/" .. id .. "/ops/" .. tostring(b.op and b.op.id))
  eq(st0 == 200 and ob0.op.state, "running", "the diff is still running then")
  local d = op_result(id, b)
  os.remove(flag)
  eq(d.state, "done", "the diff op finished [" .. oneline(json.encode(d)) .. "]")
  local dr = type(d.result) == "table" and d.result or {}
  ck(files_of(dr):find("A fresh.txt", 1, true), "it names the untracked file [" .. files_of(dr) .. "]")
  ck(type(dr.patch) == "string" and dr.patch:find("+untracked only", 1, true), "with its added line")
  s, b = http("GET", "/threads/" .. id .. "/diff?mode=uncommitted&format=stat")
  eq(files_of(dr), s == 200 and files_of(b), "the same files as GET /threads/:id/diff")
  serve_extra = ""

  s, b = http("GET", "/routes")
  local have = {}
  for _, rr in ipairs(type(b) == "table" and b.routes or {}) do have[rr.method .. " " .. rr.path] = true end
  for _, n in ipairs({ "POST /threads/([^/]+)/diff" }) do
    ck(have[n], "/routes lists " .. n)
  end
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_threads_review: show after restart, diff off the loop\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_threads_review: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
