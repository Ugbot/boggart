-- serve_fixture.lua -- shared setup for the thread-source ctests over real
-- HTTP (thread_from_pr, thread_from_issue, thread_from_ticket): a private
-- HOME/BOGGART_HOME (0700) under a short path, a scratch repo with a
-- bare origin, the stand-in Messages API, a fake gh
-- (tests/fixtures/fake_gh.sh) and `boggart serve` on TCP.
--
--   local F = dofile("tests/serve_fixture.lua")("thread_from_pr")
--   F.start_serve(); local s, b = F.http("POST", "/threads", {...})
--   F.finish(xpcall(body, debug.traceback))  -- stops everything it started
--
-- Exits 77 without BOGGART_TEST_BIN or a POSIX shell; 1 without python3,
-- curl or git.
local json = require("json")

return function(name)
  local F = { fails = 0, name = name }
  function F.ck(ok, msg) if not ok then F.fails = F.fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
  function F.eq(a, b, msg) return F.ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
  function F.oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

  local bin = os.getenv("BOGGART_TEST_BIN")
  F.bin = bin
  if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
    io.write(name, ": skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
    os.exit(77)
  end
  local function has(cmd)
    local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
    local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
  end
  for _, tool in ipairs({ "python3", "curl", "git" }) do
    if not has(tool) then io.write("FAIL ", name, ": ", tool, " is required and was not found on PATH\n"); os.exit(1) end
  end

  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  F.q = q
  function F.write(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
  function F.read(path)
    local f = io.open(path, "r"); if not f then return nil end
    local s = f:read("a"); f:close(); return s
  end
  function F.sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
  -- stdout only, and the exit code
  function F.shout(cmd)
    local p = io.popen(cmd .. " 2>/dev/null; echo \"::$?\""); local s = p:read("a"); p:close()
    local body, code = s:match("^(.-)::(%d+)%s*$")
    return body or s, tonumber(code)
  end
  function F.shc(cmd)
    local p = io.popen(cmd .. " 2>&1; echo \"::$?\""); local s = p:read("a"); p:close()
    local body, code = s:match("^(.-)::(%d+)%s*$")
    return body or s, tonumber(code)
  end
  -- in process: a shell per 0.1 s poll is itself load on a loaded machine
  function F.sleep(s) require("uv").sleep(math.floor(s * 1000)) end
  -- Waits here are bounded by wall time, not a count of polls, and sized for a
  -- loaded machine (ctest -j8 beside an outside VM, load 20-70): there a poll
  -- count of 20 s or a 10 s curl ran out with nothing wrong (BTEST-40). A
  -- passing run returns as soon as its condition holds.
  local function deadline(secs) return require("uv").hrtime() + secs * 1e9 end
  local function before(at) return require("uv").hrtime() < at end
  function F.git(dir, args) return (F.sh("git -C " .. q(dir) .. " " .. args):gsub("%s+$", "")) end

  F.cwd = (io.popen("pwd"):read("l"))
  -- mkdtemp, not a time-seeded random name: copies started in the same second
  -- (two worktrees' ctest runs, --repeat) drew the same root, and one copy's
  -- passing cleanup removed the other's serve mid-run
  math.randomseed(os.time() + math.floor(os.clock() * 1e6))
  F.root = dofile("tests/scratch_guard.lua").dir((name:gsub("thread_from_", "tf")))
  local root = F.root
  sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh"); sys.mkdir_p(root .. "/gh")
  os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
  F.D = root .. "/gh"
  F.env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE -u BOGGART_SERVE_URL -u BOGGART_SERVE_SOCKET BOGGART_SERVE_PRINT_TOKEN=1 BOGGART_DEFAULT_EXTENSIONS= HOME=%q "
    .. "BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid "
    .. "GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=deny "
    .. "ANTHROPIC_API_KEY=test-key BOGGART_GH=%q FAKEGH_DIR=%q",
    root .. "/home", root .. "/bh", F.cwd .. "/tests/fixtures/fake_gh.sh", F.D)

  -- ctest kills a suite that times out, and finish() never runs. This shell
  -- outlives the suite: when it is gone, whatever serve it still had is
  -- stopped, and anything whose command line names the root (the stand-in
  -- model). The root stays, with its logs. It is spelt in two halves here so
  -- that pkill does not match this shell.
  F.pidfile = root .. "/serve.pid"
  os.execute(string.format("(trap '' HUP INT; while kill -0 %d 2>/dev/null; do sleep 1; done; "
    .. "d=%s; d=\"$d\"%s; [ -d \"$d\" ] || exit 0; p=$(cat \"$d/serve.pid\" 2>/dev/null); "
    .. "[ -n \"$p\" ] && kill -TERM $p 2>/dev/null; pkill -TERM -f \"$d/\" 2>/dev/null; "
    .. "sleep 5; [ -n \"$p\" ] && kill -KILL $p 2>/dev/null; pkill -KILL -f \"$d/\" 2>/dev/null) "
    .. ">/dev/null 2>&1 </dev/null &", require("uv").os_getpid(), q(root:sub(1, #root - 4)), q(root:sub(-4))))

  -- the scratch repository: main with one commit, pushed to a bare origin
  F.origin, F.repo = root .. "/origin.git", root .. "/repo"
  F.sh("git init -q --bare -b main " .. q(F.origin))
  F.sh("git init -q -b main " .. q(F.repo))
  F.G = "git -C " .. q(F.repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  F.write(F.repo .. "/a.txt", "one\n")
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m init")
  F.sh(F.G .. "remote add origin " .. q(F.origin)); F.sh(F.G .. "push -q -u origin main")
  F.sh(F.G .. "remote set-head origin main")

  -- the stand-in model: script entries, then "done"
  F.reqlog = root .. "/requests.jsonl"
  function F.start_model(script)
    F.write(root .. "/script.json", json.encode(script or { { text = "ok" } }))
    F.srv = io.popen(string.format("python3 %q %q %d %q",
      F.cwd .. "/tests/fixtures/http/messages_server.py", F.reqlog, F.model_life or 150, root .. "/script.json"), "r")
    F.mport = tonumber(F.srv:read("l"))
    F.ck(F.mport ~= nil, "stand-in server started")
    F.env = F.env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", F.mport or 0)
  end

  -- Stops it and waits until it is gone: a serve that still exists still holds
  -- its threads, so the next one would find them taken. It is killed only when
  -- it hangs.
  function F.stop_serve()
    if not F.pid then return end
    local function there() return os.execute(string.format("kill -0 %d 2>/dev/null", F.pid)) end
    for _, signal in ipairs({ "TERM", "KILL" }) do
      if not there() then break end
      os.execute(string.format("kill -%s %d 2>/dev/null", signal, F.pid))
      local at = deadline(60)
      while before(at) and there() do F.sleep(0.1) end
    end
    F.pid = nil
    F.write(F.pidfile, "")
  end

  function F.start_serve()
    F.out = root .. "/serve.log"
    -- a second serve appends to the same log: its address is after the first's
    local from = #(F.read(F.out) or "") + 1
    local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
      root, F.env, bin, F.out), "r")
    F.pid = tonumber(p:read("l")); p:close()
    F.write(F.pidfile, tostring(F.pid or ""))
    local at = deadline(60)
    F.base, F.token = nil, nil
    while before(at) do
      local log = (F.read(F.out) or ""):sub(from)
      F.base = log:match("serving on (http://127%.0%.0%.1:%d+)")
      F.token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
      if F.base and F.token then break end
      F.sleep(0.1)
    end
    return F.ck(F.base and F.token, "serve came up [" .. F.oneline(F.read(F.out)) .. "]")
  end

  function F.http(method, path, body, maxt)
    local auth = "-H " .. q("Authorization: Bearer " .. tostring(F.token))
    local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(body))) or ""
    local raw = F.sh(string.format("curl -s --max-time %d -X %s %s %s -w '\\n%%{http_code}' %s",
      maxt or 60, method, auth, data, q(F.base .. path)))
    local text, code = raw:match("^(.*)\n(%d%d%d)$")
    local okj, dec = pcall(json.decode, text or "")
    return tonumber(code), okj and dec or text
  end

  -- tries keeps its old reading, tenths of a second, as a floor under 60 s
  function F.wait_for(pred, tries)
    local at = deadline(math.max((tries or 200) / 10, 60))
    repeat
      local v = pred()
      if v then return v end
      F.sleep(0.1)
    until not before(at)
    return nil
  end

  -- poll an op at path(op) until it is no longer running
  function F.wait_op(path)
    return F.wait_for(function()
      local s, b = F.http("GET", path)
      return s == 200 and b.op.state ~= "running" and b.op
    end, 300)
  end

  -- the CLI against this serve -> stdout, exit code
  function F.cli(args)
    return F.shout(string.format("cd %q && %s BOGGART_THREAD_OP_WAIT=60 %q thread --url %q --token %q %s </dev/null",
      F.repo, F.env, bin, F.base, F.token, args))
  end

  -- run a Lua snippet with the serve's BOGGART_HOME (the store), e.g. to seed
  -- the tracker before the serve starts
  function F.eval(code)
    local path = root .. "/eval.lua"
    F.write(path, code)
    return F.shc(string.format("cd %q && %s %q --eval %q </dev/null", root, F.env, bin, path))
  end

  function F.finish(result_ok, err)
    F.stop_serve()
    if F.mport then os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", F.mport)) end
    if F.srv then F.srv:close() end
    if not result_ok then F.fails = F.fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end
    if F.fails == 0 then
      -- worktrees live under BOGGART_HOME (inside root): one sweep removes all
      F.sh("rm -rf " .. q(root))
      io.write("ok  ", name, "\n")
      os.exit(0)
    end
    io.write(string.format("FAIL %s: %d check(s) failed (logs in %s)\n", name, F.fails, root))
    os.exit(1)
  end
  return F
end
