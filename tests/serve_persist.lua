-- tests/serve_persist.lua -- turns that arrive over `boggart serve` are kept.
--
-- A prompt POSTed to the daemon (HTTP /prompt, a trigger, a webhook, the
-- console) runs on the active session like a REPL turn, and must be stored the
-- way a REPL turn is: checkpointed while it runs, titled from its first prompt,
-- and saved before serve:done goes out. Before BMUX-136 none of that happened:
-- the row was created empty and the next start pruned it as junk.
--
-- Runs the real binary on a unix socket against the stand-in Messages API
-- (tests/fixtures/http/messages_server.py), drives it with curl, then reads the
-- store back after the daemon has stopped.
--
--   * two prompts, two serve:done; the row holds >= 4 messages and the title is
--     the first prompt's first 60 characters, whitespace collapsed
--   * reopening the store prunes nothing and the row is still there
--   * a turn whose request fails still leaves the user's message saved
--
-- Needs BOGGART_TEST_BIN (set by CMake), python3, curl and a POSIX shell, and
-- says so when it skips.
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
if not (bin and bin ~= "" and posix and has("python3") and has("curl")) then
  io.write("serve_persist: skipped (needs BOGGART_TEST_BIN, python3, curl, a POSIX shell)\n")
  return 0
end

local function write_file(path, s)
  local f = assert(io.open(path, "w")); f:write(s); f:close()
end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s
end
local function sleep(s) os.execute("sleep " .. s) end

local cwd = (io.popen("pwd"):read("l"))
-- A unix socket path must stay short (sun_path is ~104 bytes) and ctest's
-- TMPDIR can be long, so the scratch root is a short /tmp path. Its parent
-- directory must be 0700: serve refuses a socket in a directory others can use.
local root = string.format("/tmp/gd-sp-%d", math.random(1, 1e8))
sys.mkdir_p(root)
os.execute(string.format("chmod 700 %q", root))
local counter = 0
local MODEL = "claude-test-local"   -- not in the catalog: never leaves the machine

-- One daemon against one stand-in server playing `script`.
local function scenario(script)
  counter = counter + 1
  local dir = root .. "/s" .. counter
  sys.mkdir_p(dir .. "/home"); sys.mkdir_p(dir .. "/bh")
  os.execute(string.format("chmod 700 %q %q %q", dir, dir .. "/home", dir .. "/bh"))
  local sc = { dir = dir, home = dir .. "/home", bh = dir .. "/bh", sock = dir .. "/s.sock",
               log = dir .. "/requests.jsonl", out = dir .. "/serve.log", events = dir .. "/events.txt" }
  write_file(dir .. "/script.json", json.encode(script))
  local srv = io.popen(string.format("python3 %q %q 60 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", sc.log, dir .. "/script.json"), "r")
  sc.port = tonumber(srv:read("l"))
  ck(sc.port ~= nil, "stand-in server started")
  sc.port = sc.port or 0
  sc.env = string.format("env HOME=%q BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key "
    .. "ANTHROPIC_BASE_URL=http://127.0.0.1:%d", sc.home, sc.bh, sc.port)

  function sc.start()
    -- exec, so $! is the daemon itself and SIGTERM reaches it
    local p = io.popen(string.format("(cd %q && exec %s %q serve --socket %q --model %s >>%q 2>&1 </dev/null) & echo $!",
      dir, sc.env, bin, sc.sock, MODEL, sc.out), "r")
    sc.pid = tonumber(p:read("l")); p:close()
    local waited = 0
    while waited < 100 do
      local s = sh(string.format("curl -s --max-time 1 --unix-socket %q http://localhost/health", sc.sock))
      if s:find('"ok":true', 1, true) then break end
      sleep(0.1); waited = waited + 1
    end
    ck(waited < 100, "serve came up on the socket [" .. oneline(read_file(sc.out)) .. "]")
    -- the event stream, captured for the length of the scenario
    os.execute(string.format("curl -s -N --max-time 60 --unix-socket %q http://localhost/events >%q 2>/dev/null &",
      sc.sock, sc.events))
    sleep(0.3)
  end
  function sc.prompt(text)
    return sh(string.format("curl -s --max-time 5 --unix-socket %q -H 'content-type: application/json' "
      .. "-X POST -d %q http://localhost/prompt", sc.sock, json.encode({ text = text })))
  end
  function sc.done_count()
    local n = 0
    for _ in (read_file(sc.events) or ""):gmatch("event: serve:done") do n = n + 1 end
    return n
  end
  function sc.wait_done(n)
    local waited = 0
    while sc.done_count() < n and waited < 300 do sleep(0.1); waited = waited + 1 end
    return sc.done_count()
  end
  function sc.stop_serve()
    if sc.pid then
      os.execute(string.format("kill -TERM %d 2>/dev/null", sc.pid))
      local waited = 0
      while waited < 50 and os.execute(string.format("kill -0 %d 2>/dev/null", sc.pid)) do
        sleep(0.1); waited = waited + 1
      end
      ck(waited < 50, "serve exited on SIGTERM")
      os.execute(string.format("kill -KILL %d 2>/dev/null", sc.pid))
      sc.pid = nil
    end
  end
  function sc.stop()
    sc.stop_serve()
    pcall(http.request, { url = "http://127.0.0.1:" .. tostring(sc.port) .. "/quit",
                          method = "GET", timeout = 5 })
    srv:close()
  end
  -- Read the store the way a fresh start does: store.open() (which runs the
  -- startup prune), then report what is there.
  function sc.probe()
    local probe = dir .. "/probe.lua"
    write_file(probe, [[
      local json = require("json")
      bog.store.open()
      local pruned = bog.store.prune_empty_sessions()
      local rows = bog.db:query("SELECT id, json_array_length(messages) AS n, title FROM sessions ORDER BY id")
      local s = rows[1] and bog.store.sess_load(rows[1].id)
      io.write(json.encode({ pruned = pruned, rows = rows,
                             messages = s and s.messages or json.null }), "\n")
      return 0
    ]])
    local raw = sh(string.format("cd %q && %s %q --eval %q", dir, sc.env, bin, probe))
    local ok, got = pcall(json.decode, raw:match("(%b{})%s*$") or "")
    ck(ok and type(got) == "table", "read the store [" .. oneline(raw) .. "]")
    return ok and type(got) == "table" and got or { rows = {} }, raw
  end
  return sc
end

local function user_texts(msgs)
  local out = {}
  for _, m in ipairs(type(msgs) == "table" and msgs or {}) do
    if m.role == "user" then
      if type(m.content) == "string" then out[#out + 1] = m.content
      elseif type(m.content) == "table" then
        for _, b in ipairs(m.content) do if b.type == "text" then out[#out + 1] = tostring(b.text) end end
      end
    end
  end
  return out
end

-- ---- two prompts: saved, titled, kept --------------------------------------
do
  local sc = scenario({ { text = "first reply" }, { text = "second reply" } })
  sc.start()
  local first = "  please   look at\tthe build " .. string.rep("x", 80)
  ck(sc.prompt(first):find('"accepted":true', 1, true), "first prompt accepted")
  eq(sc.wait_done(1), 1, "first serve:done")
  ck(sc.prompt("and now the tests"):find('"accepted":true', 1, true), "second prompt accepted")
  eq(sc.wait_done(2), 2, "second serve:done")
  sc.stop_serve()

  local log = read_file(sc.out) or ""
  ck(not log:find("empty session", 1, true), "the start pruned nothing [" .. oneline(log) .. "]")

  local got = sc.probe()
  eq(got.pruned, 0, "reopening the store prunes nothing")
  eq(#(got.rows or {}), 1, "one session row")
  local row = (got.rows or {})[1] or {}
  ck((tonumber(row.n) or 0) >= 4, "the row holds both turns (" .. tostring(row.n) .. " messages)")
  local want = first:gsub("%s+", " "):sub(1, 60)
  eq(row.title, want, "titled from the first prompt")
  local texts = table.concat(user_texts(got.messages), "\n")
  ck(texts:find("and now the tests", 1, true) ~= nil, "the second prompt is in the transcript")

  -- and the next start does not log a prune either
  sc.start()
  local list = sh(string.format("curl -s --max-time 2 --unix-socket %q http://localhost/sessions", sc.sock))
  ck(list:find(want, 1, true) ~= nil, "GET /sessions after restart lists it [" .. oneline(list) .. "]")
  sc.stop()
  ck(not (read_file(sc.out) or ""):find("empty session", 1, true), "the restart pruned nothing")
end

-- ---- a failed turn still keeps the user's message --------------------------
do
  -- 500 is retried (api.RETRY, 4 attempts): every attempt gets one.
  local boom = {}
  for i = 1, 6 do boom[i] = { status = 500, message = "boom" } end
  local sc = scenario(boom)
  sc.start()
  ck(sc.prompt("this one fails"):find('"accepted":true', 1, true), "failing prompt accepted")
  eq(sc.wait_done(1), 1, "serve:done for the failed turn")
  local ev = read_file(sc.events) or ""
  ck(ev:find('"ok":false', 1, true) ~= nil, "the failed turn reports ok=false [" .. oneline(ev:sub(-400)) .. "]")
  sc.stop()
  local got = sc.probe()
  eq(got.pruned, 0, "failed turn: nothing pruned")
  local row = (got.rows or {})[1] or {}
  eq(row.title, "this one fails", "failed turn: titled")
  local texts = table.concat(user_texts(got.messages), "\n")
  ck(texts:find("this one fails", 1, true) ~= nil, "failed turn: the user message is saved ["
     .. oneline(json.encode(got.messages)) .. "]")
end

if fails == 0 then
  io.write("ok  serve_persist: serve turns are checkpointed, titled and kept across restarts\n")
else
  io.write(string.format("FAIL serve_persist: %d check(s) failed\n", fails))
  os.exit(1)
end
return 0
