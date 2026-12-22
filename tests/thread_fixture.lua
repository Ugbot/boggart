-- thread_fixture.lua -- shared setup for the thread lifecycle ctests
-- (thread_remove, thread_landed, thread_bootstrap): a private BOGGART_HOME
-- and store under TMPDIR, throwaway repos with a bare origin, and the
-- pass/fail counters.
--
--   local F = dofile("tests/thread_fixture.lua")("thread_remove")
--   ... F.ok(cond, name), F.eq(a, b, name), F.new_repo("r1") ...
--   F.finish(xpcall(body, debug.traceback))
--
-- Exits 77 (skip) when git is not on PATH.
local uv = require("uv")

return function(name)
  local F = { passed = 0, failed = 0, name = name }

  function F.ok(cond, what)
    if cond then F.passed = F.passed + 1 else F.failed = F.failed + 1; io.write("FAIL: ", what, "\n") end
  end
  function F.eq(a, b, what)
    if a == b then F.passed = F.passed + 1
    else F.failed = F.failed + 1; io.write("FAIL: ", what, " (", tostring(a), " ~= ", tostring(b), ")\n") end
  end
  function F.q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  function F.sh(cmd)
    local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
    local out = p:read("a"); p:close()
    local body, code = out:match("^(.-)::(%d+)%s*$")
    return ((body or out):gsub("%s+$", "")), tonumber(code)
  end
  function F.write(path, text)
    local f = assert(io.open(path, "wb")); f:write(text); f:close()
  end
  function F.read(path)
    local f = io.open(path, "rb"); if not f then return nil end
    local s = f:read("a"); f:close(); return s
  end
  function F.have(cmd) return select(2, F.sh("command -v " .. cmd)) == 0 end

  if not F.have("git") then
    io.write(name, ": git not on PATH, skipping\n")
    os.exit(77)
  end

  F.original = assert(uv.cwd())
  -- under TMPDIR (ctest points it into the build tree), not /tmp
  local tmp = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/" .. name .. "_"
    .. string.format("%d", uv.os_getpid()) .. "_" .. os.time()
  assert(sys.mkdir_p(tmp))
  F.real = assert(uv.fs_realpath(tmp))

  -- no model in these tests: a commit or PR without its text falls back to
  -- the message made from the diff (lua/threadmsg.lua); a test that wants
  -- the model's text replaces chat_impl itself
  require("threadmsg").chat_impl = function() error("no model in the thread tests") end

  bog.userdir = F.real .. "/home"
  assert(sys.mkdir_p(bog.userdir))
  if bog.db then bog.db:close() end
  bog.db = nil
  bog.store.open()

  local q, sh = F.q, F.sh
  -- new_repo(name) -> repo, G ("git -C <repo> "): main with one commit, pushed
  -- to a bare origin whose HEAD is main.
  function F.new_repo(rname)
    local origin = F.real .. "/" .. rname .. ".git"
    local repo = F.real .. "/" .. rname
    assert(select(2, sh("git init -q --bare -b main " .. q(origin))) == 0)
    assert(sys.mkdir_p(repo))
    local G = "git -C " .. q(repo) .. " "
    assert(select(2, sh(G .. "init -q -b main")) == 0)
    sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
    sh(G .. "config commit.gpgsign false")
    F.write(repo .. "/a.txt", "one\n")
    sh(G .. "add a.txt"); sh(G .. "commit -q -m init")
    sh(G .. "remote add origin " .. q(origin))
    assert(select(2, sh(G .. "push -q -u origin main")) == 0)
    sh(G .. "remote set-head origin main")
    return repo, G
  end

  -- commit_in(thread, file, text, msg): a commit in the thread's worktree
  function F.commit_in(t, file, text, msg)
    local W = "git -C " .. q(t.cwd) .. " "
    F.write(t.cwd .. "/" .. file, text)
    sh(W .. "add -A")
    return sh(W .. "-c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m " .. q(msg or file))
  end
  function F.branch_exists(G, b)
    return select(2, sh(G .. "rev-parse --verify --quiet refs/heads/" .. q(b))) == 0
  end

  -- finish(xpcall results): report, clean up when green, exit
  function F.finish(result_ok, err)
    uv.chdir(F.original)
    if not result_ok then F.failed = F.failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end
    -- leave nothing behind when green (a red run keeps its fixtures to look at)
    if F.failed == 0 then sh("rm -rf " .. q(F.real)) end
    io.write(string.format("%s: %d passed, %d failed\n", name, F.passed, F.failed))
    os.exit(F.failed == 0 and 0 or 1)
  end

  return F
end
