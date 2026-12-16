-- runjob_idempotent.lua -- runjob.run keyed by idempotency_key / task_id
-- (lua/runjob.lua, BBONE-29 core half).
--
-- Real binary, real git, the stand-in Messages API
-- (tests/fixtures/http/messages_server.py):
--
--   * the same task_id twice on one repo (the 2026-12-16 e2e: "e2e-1" made a
--     second thread and a second commit) returns the first run's result --
--     same thread, branch, commit -- and makes no thread, branch, commit or
--     model request of its own; it still does after the store is reopened
--   * idempotency_key wins over task_id; a different key runs fresh;
--     dedup = false opts out; a key reused for another prompt is refused
--   * a run refused at start releases its key; a holder that died is taken
--     over; a run in flight is joined, in this process (two coroutines) and
--     from another process
--   * retention: rows past DEDUP_TTL_S and beyond DEDUP_MAX are dropped
--
-- Needs BOGGART_TEST_BIN (CMake sets it), git and python3; exits 77 without.
local json = require("json")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(c, name) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end end
local function eq(a, b, name)
  ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b)))
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function read_file(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
local function write_file(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("runjob_idempotent: skipped (needs BOGGART_TEST_BIN and a POSIX system)\n"); os.exit(77)
end
if select(2, sh("git --version")) ~= 0 or select(2, sh("python3 -c 1")) ~= 0 then
  io.write("runjob_idempotent: skipped (needs git and python3)\n"); os.exit(77)
end

local cwd = uv.cwd()
local tmp = os.tmpname(); os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_ri"))
local root = assert(uv.fs_realpath(tmp .. "_ri"))
bog.userdir = root .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local runjob = require("runjob")
local ts = require("threadstore")

local repo = root .. "/repos/proj"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh(G .. "init -q -b main")) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid"); sh(G .. "config commit.gpgsign false")
write_file(repo .. "/README", "hello\n")
assert(select(2, sh(G .. "add README && " .. G .. "commit -q -m init")) == 0)

local counter = 0
local function server(script)
  counter = counter + 1
  local dir = root .. "/srv" .. counter
  sys.mkdir_p(dir)
  write_file(dir .. "/script.json", json.encode(script))
  local p = io.popen(string.format("python3 %q %q 120 %q", cwd .. "/tests/fixtures/http/messages_server.py",
    dir .. "/requests.jsonl", dir .. "/script.json"), "r")
  local port = tonumber(p:read("l"))
  local s = { port = port, p = p, log = dir .. "/requests.jsonl" }
  function s.stop()
    if s.stopped then return end
    s.stopped = true
    pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
    p:close()
  end
  function s.requests()
    local body = read_file(s.log) or ""
    local n = 0
    for _ in body:gmatch("[^\n]+") do n = n + 1 end
    return n
  end
  s.env = { ANTHROPIC_API_KEY = "test-key", ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(port) }
  return s
end

local MODEL = "claude-test-local"
local WRITER = { mode = "smart", headless = "deny",
                 rules = { write = { ["*"] = "allow" }, edit = { ["*"] = "allow" }, bash = { ["*"] = "allow" } } }
local function opts(srv, extra)
  local o = { repo = repo, base = "HEAD", prompt = "add hello", env = srv.env, bin = bin,
              agent = { model = MODEL, perm_base = WRITER } }
  for k, v in pairs(extra or {}) do o[k] = v end
  return o
end
local function write_hello(tag)
  return {
    { tool_use = { id = "h" .. tag, name = "write", input = { path = "hello.txt", content = "hello " .. tag .. "\n" } } },
    { text = "done" } }
end
local function nthreads() return #ts.list() end
local function branches() return sh(G .. "for-each-ref --format='%(refname)' refs/heads/") end
local function trailer_commits(tid)
  local out = sh(G .. "log --all --format=%H --grep=" .. q("Boggart-Task: " .. tid))
  local n = 0
  for _ in out:gmatch("%x+") do n = n + 1 end
  return n
end

-- ---- the e2e case: task_id "e2e-1" twice ---------------------------------------
local first
do
  local srv = server(write_hello("e2e"))
  local res, err = runjob.run(opts(srv, { task_id = "e2e-1", verify = "true" }))
  srv.stop()
  ok(res ~= nil and res.ok == true, "the first run of e2e-1 ran and passed (" .. tostring(err) .. ")")
  res = res or {}
  first = res
  ok(type(res.commit_sha) == "string" and #res.commit_sha >= 40, "the first run committed")
  eq(res.dedup, nil, "the first run is not a replay")
  eq(res.idempotency_key, "e2e-1", "the result names its key")
  local row = runjob.key_row("e2e-1")
  eq(row and row.state, "done", "the key is recorded done")
  eq(row and row.thread_id, res.thread_id, "the key row names the thread")

  local threads0, branches0, reqs0 = nthreads(), branches(), srv.requests()
  -- the model is gone: had a second agent run, it could not have reached one
  local res2, err2 = runjob.run(opts(srv, { task_id = "e2e-1", verify = "true" }))
  ok(res2 ~= nil, "the repeat returned a result (" .. tostring(err2) .. ")")
  res2 = res2 or {}
  eq(res2.dedup, "replayed", "the repeat is a replay")
  eq(res2.thread_id, res.thread_id, "same thread")
  eq(res2.branch, res.branch, "same branch")
  eq(res2.commit_sha, res.commit_sha, "same commit")
  eq(res2.commits and res2.commits[1], res.commit_sha, "same commits")
  eq(res2.ok, true, "same verdict")
  eq(nthreads(), threads0, "no second thread")
  eq(branches(), branches0, "no second branch")
  eq(srv.requests(), reqs0, "no model request")
  eq(trailer_commits("e2e-1"), 1, "one commit carries Boggart-Task: e2e-1")

  -- the key survives a restart of the store
  bog.db:close(); bog.db = nil; bog.store.open()
  local res3 = runjob.run(opts(srv, { task_id = "e2e-1", verify = "true" })) or {}
  eq(res3.dedup, "replayed", "after a restart the repeat is still a replay")
  eq(res3.thread_id, res.thread_id, "after a restart: same thread")
  eq(res3.commit_sha, res.commit_sha, "after a restart: same commit")
  eq(trailer_commits("e2e-1"), 1, "still one commit for e2e-1")
end

-- ---- idempotency_key over task_id; a different key; opting out -------------------
do
  local srv = server(write_hello("k"))
  local a = runjob.run(opts(srv, { task_id = "t-a", idempotency_key = "idem-K", verify = "true" })) or {}
  local b = runjob.run(opts(srv, { task_id = "t-b", idempotency_key = "idem-K", verify = "true" })) or {}
  srv.stop()
  ok(a.thread_id and a.thread_id ~= first.thread_id, "a different key runs fresh")
  eq(a.dedup, nil, "the first run of idem-K runs")
  eq(b.dedup, "replayed", "a different task_id with the same idempotency_key is a replay")
  eq(b.thread_id, a.thread_id, "and returns the first run's thread")
  eq(trailer_commits("t-b"), 0, "no commit for the second delivery")

  local srv2 = server({ { text = "ok" } })
  local t0 = nthreads()
  local c = runjob.run(opts(srv2, { task_id = "e2e-1", dedup = false })) or {}
  srv2.stop()
  ok(c.thread_id and c.thread_id ~= first.thread_id, "dedup = false runs fresh")
  eq(nthreads(), t0 + 1, "and makes its own thread")
  eq(runjob.key_row("e2e-1").thread_id, first.thread_id, "without touching the key")

  local t1 = nthreads()
  local d, derr = runjob.run(opts(srv2, { task_id = "e2e-1", prompt = "something else" }))
  ok(d == nil and tostring(derr):find("different request", 1, true), "a key reused for another prompt is refused: " .. tostring(derr))
  eq(nthreads(), t1, "and starts nothing")
end

-- ---- a refusal at start releases the key ------------------------------------------
do
  local r, e = runjob.run({ repo = repo, prompt = "add hello", task_id = "rel-1",
                            agent = function() return nil, "no profile" end })
  ok(r == nil and tostring(e):find("no profile", 1, true), "a refused start fails")
  eq(runjob.key_row("rel-1"), nil, "and releases the key")
  local srv = server({ { text = "ok" } })
  local r2 = runjob.run(opts(srv, { task_id = "rel-1" })) or {}
  srv.stop()
  ok(r2.thread_id ~= nil and r2.dedup == nil, "so the retry runs fresh")
  eq(runjob.key_row("rel-1") and runjob.key_row("rel-1").state, "done", "and records its result")
end

-- ---- a holder that died is taken over ------------------------------------------------
local host = uv.os_gethostname()
local function child_pid(cmd, args)
  local exited = false
  local h, pid = uv.spawn(cmd, { args = args }, function() exited = true end)
  assert(h, pid)
  return h, pid, function() return exited end
end
do
  local h, pid, done = child_pid("true", {})
  while not done() do uv.run("once") end
  uv.close(h)
  local now = os.time()
  bog.db:run("INSERT INTO runjob_keys(key,state,owner_pid,owner_host,created,updated) VALUES(?,?,?,?,?,?)",
    { "dead-1", "running", pid, host, now, now })
  local srv = server({ { text = "ok" } })
  local t0 = nthreads()
  local r = runjob.run(opts(srv, { task_id = "dead-1" })) or {}
  srv.stop()
  ok(r.thread_id ~= nil and r.dedup == nil, "a key held by a dead process runs fresh")
  eq(nthreads(), t0 + 1, "on a thread of its own")
  eq(runjob.key_row("dead-1").owner_pid, uv.os_getpid(), "the key changed hands")
end

-- ---- joined from another process --------------------------------------------------------
do
  local h, pid = child_pid("sleep", { "30" })
  local now = os.time()
  bog.db:run("INSERT INTO runjob_keys(key,state,owner_pid,owner_host,created,updated) VALUES(?,?,?,?,?,?)",
    { "xproc-1", "running", pid, host, now, now })
  local finish = uv.new_timer()
  finish:start(400, 0, function()
    bog.db:run("UPDATE runjob_keys SET state='done', thread_id=?, result=?, updated=? WHERE key=?",
      { "t_other", json.encode({ thread_id = "t_other", branch = "boggart/other", ok = true }), os.time(), "xproc-1" })
  end)
  local t0, c0 = nthreads(), uv.now()
  local r, e = runjob.run({ repo = repo, prompt = "add hello", task_id = "xproc-1", bin = bin })
  finish:close()
  uv.process_kill(h, "sigkill"); uv.close(h)
  ok(r ~= nil, "a run held by another live process is joined (" .. tostring(e) .. ")")
  r = r or {}
  eq(r.dedup, "joined", "dedup says joined")
  eq(r.thread_id, "t_other", "with the holder's result")
  ok(uv.now() - c0 >= 300, "after waiting for it")
  eq(nthreads(), t0, "starting nothing")
  -- a joiner gives up at its deadline
  local h2, pid2 = child_pid("sleep", { "30" })
  bog.db:run("INSERT INTO runjob_keys(key,state,owner_pid,owner_host,created,updated) VALUES(?,?,?,?,?,?)",
    { "xproc-2", "running", pid2, host, now, now })
  local r2, e2 = runjob.run({ repo = repo, prompt = "add hello", task_id = "xproc-2", bin = bin,
                              deadline_ms = runjob.now_ms() + 300 })
  uv.process_kill(h2, "sigkill"); uv.close(h2)
  ok(r2 == nil and e2 == "timeout", "a joiner stops at its deadline: " .. tostring(e2))
  eq(runjob.key_row("xproc-2").owner_pid, pid2, "and leaves the holder's key alone")
end

-- ---- joined in this process: two coroutines, one run -----------------------------------
do
  local srv = server(write_hello("j"))
  local t0 = nthreads()
  local out = {}
  local function co_for(i)
    return coroutine.create(function()
      out[i] = table.pack(runjob.run(opts(srv, { task_id = "join-1", verify = "true" })))
    end)
  end
  local cos = { co_for(1), co_for(2) }
  local c0 = uv.now()
  while (coroutine.status(cos[1]) ~= "dead" or coroutine.status(cos[2]) ~= "dead") and uv.now() - c0 < 60000 do
    for _, co in ipairs(cos) do
      if coroutine.status(co) == "suspended" then
        local okr, err = coroutine.resume(co)
        if not okr then io.write("coroutine error: ", tostring(err), "\n") end
      end
    end
    uv.run("nowait"); uv.sleep(2); uv.update_time()
  end
  srv.stop()
  local a, b = out[1] and out[1][1] or {}, out[2] and out[2][1] or {}
  ok(a.thread_id ~= nil and a.thread_id == b.thread_id, "both callers get one thread ("
     .. tostring(a.thread_id) .. ", " .. tostring(b.thread_id) .. ")")
  eq(a.commit_sha, b.commit_sha, "and one commit")
  eq(a.dedup, nil, "the first caller ran")
  eq(b.dedup, "joined", "the second joined it")
  eq(nthreads(), t0 + 1, "one thread made")
  eq(trailer_commits("join-1"), 1, "one commit for join-1")
end

-- ---- retention ------------------------------------------------------------------------------
do
  local now = os.time()
  bog.db:run("INSERT INTO runjob_keys(key,state,result,created,updated) VALUES(?,?,?,?,?)",
    { "old-1", "done", "{}", now - runjob.DEDUP_TTL_S - 10, now - runjob.DEDUP_TTL_S - 10 })
  local keep = runjob.DEDUP_MAX
  runjob.DEDUP_MAX = 3
  for i = 1, 5 do
    bog.db:run("INSERT INTO runjob_keys(key,state,result,created,updated) VALUES(?,?,?,?,?)",
      { "cap-" .. i, "done", "{}", now + i, now + i })
  end
  runjob.run({ repo = repo, prompt = "x", task_id = "prune-1", agent = function() return nil, "no" end })
  eq(runjob.key_row("old-1"), nil, "a key past DEDUP_TTL_S is dropped")
  local n = bog.db:query("SELECT count(*) AS n FROM runjob_keys WHERE state='done'")[1].n
  eq(n, 3, "at most DEDUP_MAX finished keys are kept")
  ok(runjob.key_row("cap-5") ~= nil and runjob.key_row("cap-1") == nil, "the newest are the ones kept")
  runjob.DEDUP_MAX = keep
end

io.write(string.format("runjob_idempotent: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
