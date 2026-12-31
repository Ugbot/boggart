-- scratch_guard.lua -- a scratch root and the processes a test starts, both
-- gone when the test ends: passed, failed, or killed (BMUX-256, BMUX-168).
--
--   local SG = dofile("tests/scratch_guard.lua")("stp")
--   SG.root                -- 0700 dir, made as .dir() below makes one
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
--
-- A suite that only needs a directory for a Unix socket, its own or that of a
-- `boggart serve` whose home is there, asks for that alone:
--
--   local dir = dofile("tests/scratch_guard.lua").dir("name")
--
-- a new 0700 directory under $TMPDIR. The suite removes it, or the leftovers
-- test does after a ctest run. A socket's path may have 91 bytes (what `serve
-- --socket` and the native client take). Where TMPDIR is too long for one the
-- directory is made in BOGGART_TEST_SHORT_TMP, which ctest gives every test
-- (/tmp/bt-<build>/<number>), or in /tmp for a suite run by hand. The second
-- argument is the length of the longest socket path below it; left out it is
-- the one of a serve whose home is <dir>/home/.boggart. A shell or Python test
-- uses BOGGART_TEST_SHORT_TMP, or TMPDIR when that is not set.
-- No other file in tests/ makes a path in /tmp, and tests/test_registration.lua
-- fails one that does: what is no socket goes under sys.tmpdir() or HOME.
local uv = require("uv")

local M = {}
local BELOW = #"/home/.boggart/bmux-pane-XXXXXX/pane.sock"

function M.dir(name, below)
  local base = sys.tmpdir()
  local room = 91 - #(uv.fs_realpath(base) or base) - #("/" .. name .. "-XXXXXX")
  if room < (below or BELOW) and uv.fs_stat("/tmp") then
    base = os.getenv("BOGGART_TEST_SHORT_TMP") or "/tmp"
  end
  return assert(uv.fs_mkdtemp(base .. "/" .. name .. "-XXXXXX"))
end

local function guard(name)
  local G = { pids = {} }
  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local function alive(pid) return os.execute(string.format("kill -0 %d 2>/dev/null", pid)) == true end
  G.root = assert(uv.fs_realpath(M.dir("gd-" .. name)))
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

return setmetatable(M, { __call = function(_, name) return guard(name) end })
