-- scratch_guard.lua -- a scratch root and the processes a test starts, both
-- gone when the test ends: passed, failed, or killed (BMUX-256, BMUX-168).
--
--   local SG = dofile("tests/scratch_guard.lua")("stp")
--   SG.root                -- 0700 dir under $TMPDIR (not a hard-coded /tmp),
--                          -- or under a second argument: "/tmp" for a suite
--                          -- whose Unix socket must fit in 104 bytes
--   SG.track(pid)          -- a process this test started (a serve, a CLI, or
--                          -- a subshell around one: its children go too)
--   SG.stop(pid)           -- TERM, up to 8 s, then KILL
--   local problems = SG.finish()   -- stop all, remove the root, then check:
--                                  -- {"pid 123 still alive", "root ... remains"}
--
-- A watchdog shell started here waits for this test process to exit and then
-- does the same (TERM, KILL, rm -rf), so a test killed by ctest's timeout or
-- an interrupt leaves nothing behind either. The tracked pids live in a file
-- inside the root, which the watchdog reads.
local uv = require("uv")

return function(name, under)
  local G = { pids = {} }
  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local function alive(pid) return os.execute(string.format("kill -0 %d 2>/dev/null", pid)) == true end
  local base = (under or os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
  if base == "" then base = "/tmp" end
  G.root = string.format("%s/gd-%s-%d-%d", base, name, uv.os_getpid(), math.random(1, 1e8))
  assert(sys.mkdir_p(G.root))
  os.execute(string.format("chmod 700 %s", q(G.root)))
  G.root = assert(uv.fs_realpath(G.root))
  G.pidfile = G.root .. "/.pids"
  local me = uv.os_getpid()
  -- Also anything whose command line names the root (the stand-in model
  -- server, a CLI): pkill -f on it. The root is spelt in two halves in the
  -- watchdog's own command line, so the pattern never matches the watchdog.
  local cut = #G.root - 4
  os.execute(string.format("(trap '' HUP INT; while kill -0 %d 2>/dev/null; do sleep 1; done; "
    .. "d=%s; d=\"$d\"%s; "
    .. "for p in $(cat \"$d/.pids\" 2>/dev/null); do pkill -TERM -P $p 2>/dev/null; kill -TERM $p 2>/dev/null; done; "
    .. "pkill -TERM -f \"$d\" 2>/dev/null; sleep 2; "
    .. "for p in $(cat \"$d/.pids\" 2>/dev/null); do pkill -KILL -P $p 2>/dev/null; kill -KILL $p 2>/dev/null; done; "
    .. "pkill -KILL -f \"$d\" 2>/dev/null; rm -rf \"$d\") "
    .. ">/dev/null 2>&1 </dev/null &", me, q(G.root:sub(1, cut)), q(G.root:sub(cut + 1))))

  function G.track(pid)
    pid = math.tointeger(tonumber(pid))
    if not pid then return nil end
    G.pids[#G.pids + 1] = pid
    local f = io.open(G.pidfile, "a")
    if f then f:write(pid, "\n"); f:close() end
    return pid
  end

  -- a tracked pid may be a subshell wrapping the real process: its direct
  -- children get the same signals
  function G.stop(pid)
    if not pid or not alive(pid) then return end
    os.execute(string.format("pkill -TERM -P %d 2>/dev/null; kill -TERM %d 2>/dev/null", pid, pid))
    for _ = 1, 80 do
      if not alive(pid) then return end
      os.execute("sleep 0.1")
    end
    os.execute(string.format("pkill -KILL -P %d 2>/dev/null; kill -KILL %d 2>/dev/null", pid, pid))
    for _ = 1, 20 do
      if not alive(pid) then return end
      os.execute("sleep 0.1")
    end
  end

  -- finish() -> problems (empty when clean)
  function G.finish()
    for _, pid in ipairs(G.pids) do G.stop(pid) end
    os.execute("rm -rf " .. q(G.root))
    local problems = {}
    for _, pid in ipairs(G.pids) do
      if alive(pid) then problems[#problems + 1] = "pid " .. pid .. " is still alive" end
    end
    if sys.stat(G.root) then problems[#problems + 1] = "scratch root " .. G.root .. " remains" end
    return problems
  end

  return G
end
