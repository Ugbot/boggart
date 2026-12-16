-- tests/serve_threads.lua -- a queued prompt runs in the session it names,
-- inside that session's thread worktree, over the real `boggart serve` loop.
--
-- tests/threadops.lua covers threadops.begin_turn on its own; this one drives
-- the daemon, so the serve loop's own call (lua/boot.lua, BMUX-185) is what is
-- under test. Two threads, A and B, are opened on one repo, each with a seeded
-- conversation. Then, against the stand-in Messages API:
--
--   * a prompt for B runs first, so B is the active session;
--   * a prompt for A follows: its request carries A's conversation and not B's,
--     the model's relative write lands in A's worktree (not B's, not the repo),
--     and the turn is stored in A's session, not B's;
--   * a prompt for a session that does not exist fails the turn (not_found).
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell,
-- and skips (77) without them.
local json = require("json")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 400)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix and has("python3") and has("curl") and has("git")) then
  io.write("serve_threads: skipped (needs BOGGART_TEST_BIN, git, python3, curl, a POSIX shell)\n")
  os.exit(77)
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
-- Short and 0700: a unix socket path is limited to ~104 bytes and serve refuses
-- a socket in a directory others can use.
local root = string.format("/tmp/gd-st-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local sock, reqlog, out, events = root .. "/s.sock", root .. "/requests.jsonl", root .. "/serve.log", root .. "/events.txt"
local env = string.format("env HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 BOGGART_HEADLESS_POLICY=allow "
  .. "ANTHROPIC_API_KEY=test-key", root .. "/home", root .. "/bh")

-- the repository both threads fork from
local repo = root .. "/repo"
sh("git init -q -b main " .. q(repo))
local G = "git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
write_file(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")

-- Seed: two threads, each bound once so it has a session, each session holding
-- a short conversation of its own. Run as the daemon will run, same store.
write_file(root .. "/seed.lua", [[
  local json = require("json")
  local T = require("threadops")
  local out = {}
  for _, name in ipairs({ "alpha", "bravo" }) do
    local t = assert(T.open({ repo = ]] .. string.format("%q", repo) .. [[, title = name }))
    local _, sid = assert(T.bind(t.id))
    local S = bog.active_session()
    S.messages = {
      { role = "user", content = "seed-" .. name },
      { role = "assistant", content = { { type = "text", text = "noted " .. name } } },
    }
    bog.save_session()
    out[name] = { id = t.id, cwd = t.cwd, sid = sid }
  end
  T.unbind()
  io.write("SEED", json.encode(out), "\n")
  return 0
]])
local seed_raw = sh(string.format("cd %q && %s %q --eval %q", root, env, bin, root .. "/seed.lua"))
local okd, seed = pcall(json.decode, seed_raw:match("SEED(%b{})") or "")
if not (okd and type(seed) == "table" and seed.alpha and seed.bravo) then
  io.write("FAIL serve_threads: could not seed the threads [", oneline(seed_raw), "]\n")
  os.exit(1)
end
local A, B = seed.alpha, seed.bravo
ck(A.sid ~= B.sid, "the two threads have their own sessions")

-- B's turn: one text reply. A's turn: a relative write, then a reply.
write_file(root .. "/script.json", json.encode({
  { text = "bravo done" },
  { tool_use = { id = "toolu_a1", name = "write", input = { path = "from-alpha.txt", content = "alpha\n" } } },
  { text = "alpha done" },
}))
local srv = io.popen(string.format("python3 %q %q 90 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", reqlog, root .. "/script.json"), "r")
local port = tonumber(srv:read("l"))
ck(port ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", port or 0)

local pid
local function stop_serve()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 50 and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) do sleep(0.1); waited = waited + 1 end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  pid = nil
end

local result_ok, err = xpcall(function()
  local p = io.popen(string.format("(cd %q && exec %s %q serve --socket %q --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, sock, out), "r")
  pid = tonumber(p:read("l")); p:close()
  local waited = 0
  while waited < 150 do
    if sh(string.format("curl -s --max-time 1 --unix-socket %q http://localhost/health", sock)):find('"ok":true', 1, true) then break end
    sleep(0.1); waited = waited + 1
  end
  ck(waited < 150, "serve came up [" .. oneline(read_file(out)) .. "]")
  os.execute(string.format("curl -s -N --max-time 80 --unix-socket %q http://localhost/events >%q 2>/dev/null &", sock, events))
  sleep(0.3)

  local function prompt(text, sid)
    return sh(string.format("curl -s --max-time 5 --unix-socket %q -H 'content-type: application/json' "
      .. "-X POST -d %s http://localhost/prompt", sock, q(json.encode({ text = text, sid = sid }))))
  end
  local function done_count()
    local n = 0
    for _ in (read_file(events) or ""):gmatch("event: serve:done") do n = n + 1 end
    return n
  end
  local function wait_done(n)
    local w = 0
    while done_count() < n and w < 400 do sleep(0.1); w = w + 1 end
    return done_count()
  end

  ck(prompt("turn for bravo", B.sid):find('"accepted":true', 1, true), "prompt for B accepted")
  eq(wait_done(1), 1, "B's turn done")
  ck(prompt("turn for alpha", A.sid):find('"accepted":true', 1, true), "prompt for A accepted")
  eq(wait_done(2), 2, "A's turn done")
  ck(prompt("turn for nobody", "987654"):find('"accepted":true', 1, true), "prompt for an unknown session accepted")
  eq(wait_done(3), 3, "the unknown session's turn ends")
  local ev = read_file(events) or ""
  ck(ev:find("not_found", 1, true) ~= nil, "an unknown session fails the turn with not_found [" .. oneline(ev:sub(-300)) .. "]")

  -- what the model was sent
  local reqs = {}
  for line in (read_file(reqlog) or ""):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, line); if okj then reqs[#reqs + 1] = json.encode(r.messages or {}) end
  end
  ck(#reqs >= 3, "three model requests (" .. #reqs .. ")")
  local rb, ra = reqs[1] or "", reqs[2] or ""
  ck(rb:find("seed-bravo", 1, true) and not rb:find("seed-alpha", 1, true), "B's request carries B's conversation only")
  ck(ra:find("seed-alpha", 1, true) ~= nil, "A's request carries A's conversation")
  ck(ra:find("turn for alpha", 1, true) ~= nil, "and A's prompt")
  ck(not ra:find("seed-bravo", 1, true) and not ra:find("turn for bravo", 1, true), "and nothing of B's")

  -- where the write landed
  ck(read_file(A.cwd .. "/from-alpha.txt") == "alpha\n", "the relative write landed in A's worktree")
  ck(read_file(B.cwd .. "/from-alpha.txt") == nil, "not in B's worktree")
  ck(read_file(repo .. "/from-alpha.txt") == nil and read_file(root .. "/from-alpha.txt") == nil,
    "not in the source repo or the daemon's directory")

  stop_serve()

  -- what each session holds now
  write_file(root .. "/probe.lua", [[
    local json = require("json")
    bog.store.open()
    local function text(id)
      local s = bog.store.sess_load(tonumber(id) or id)
      return s and json.encode(s.messages or {}) or ""
    end
    io.write("PROBE", json.encode({ a = text("]] .. A.sid .. [["), b = text("]] .. B.sid .. [[") }), "\n")
    return 0
  ]])
  local raw = sh(string.format("cd %q && %s %q --eval %q", root, env, bin, root .. "/probe.lua"))
  local okp, got = pcall(json.decode, raw:match("PROBE(%b{})") or "")
  ck(okp and type(got) == "table", "read the store back [" .. oneline(raw) .. "]")
  got = (okp and type(got) == "table") and got or {}
  ck(tostring(got.a):find("turn for alpha", 1, true) ~= nil, "A's turn is stored in A's session")
  ck(tostring(got.a):find("alpha done", 1, true) ~= nil, "with the model's reply")
  ck(not tostring(got.b):find("turn for alpha", 1, true), "and not in B's")
  ck(tostring(got.b):find("turn for bravo", 1, true) ~= nil, "B's turn is stored in B's session")
end, debug.traceback)

stop_serve()
pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port or 0) .. "/quit", method = "GET", timeout = 5 })
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_threads: a queued prompt runs in its own session and thread worktree\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_threads: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
