-- open_files.lua -- a server with many terminals does not run out of files,
-- and running out is an error rather than a crash.
--
-- macOS starts a program with room for 256 open files, a login service
-- included. A terminal costs the server two of them and each client showing it
-- one more, so with about eighty terminals on show none was left. The next git
-- the server ran could not make its private event loop, nobody looked at that
-- result, and the server died of a segmentation fault, every terminal with it.
--   * boggart raises its own limit at start, as far as the system lets it
--   * git called with no file left answers with an error, inline and off the
--     loop, and works again once there is room
-- Each half runs in a child under a limit the shell sets. POSIX only.
-- Run: boggart --eval tests/open_files.lua
local uv = require("uv")
if package.config:sub(1, 1) == "\\" then io.write("open_files: POSIX only, skipping\n"); os.exit(77) end

local part = os.getenv("OPEN_FILES_PART")
if part == "many" then
  local n = 0
  for _ = 1, 600 do
    if not uv.fs_open("/dev/null", "r", 0) then break end
    n = n + 1
  end
  io.write("opened=", n, "\n")
  return
elseif part == "none_left" then
  local sched = require("sched")
  assert(git.is_repo(".") ~= nil)
  local fds = {}
  while true do
    local fd = uv.fs_open("/dev/null", "r", 0)
    if not fd then break end
    fds[#fds + 1] = fd
  end
  -- every number of free files from none up, so each step of starting git is
  -- the one that fails at some point
  local inline, off, why = {}, {}, nil
  for free = 0, 12 do
    local _, code = git.run(".", { "--version" })
    why = why or code
    inline[#inline + 1] = code == 0 and "ok" or "refused"
    local res
    sched.add("t" .. free, coroutine.create(function()
      res = select(2, git.run(".", { "--version" })) == 0 and "ok" or "refused"
    end))
    sched.run({ should_stop = function() return not sched.alive("t" .. free) end })
    off[#off + 1] = tostring(res)
    uv.fs_close(table.remove(fds))
  end
  for _, fd in ipairs(fds) do uv.fs_close(fd) end
  local _, code = git.run(".", { "--version" })
  io.write("why=", tostring(why), "\ninline=", table.concat(inline, ","), " off=", table.concat(off, ","), " after=", tostring(code), "\n")
  return
end

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function child(limit, name)
  local p = io.popen("ulimit " .. limit .. " && OPEN_FILES_PART=" .. name .. " " .. q(uv.exepath())
    .. " --eval tests/open_files.lua 2>&1; echo \"rc=$?\"")
  local out = p:read("a"); p:close()
  return out
end

-- -S: the soft limit only, as launchd and most shells leave it
local out = child("-Sn 256", "many")
ok(out:find("opened=600\n", 1, true) ~= nil, "600 files open under a soft limit of 256 (" .. out .. ")")
-- without -S the hard limit goes down too, so boggart cannot raise it
out = child("-n 128", "many")
local n = tonumber(out:match("opened=(%d+)"))
ok(n and n > 32 and n < 128, "a hard limit is kept (" .. out .. ")")

if os.execute("command -v git >/dev/null 2>&1") then
  out = child("-n 64", "none_left")
  ok(out:find("rc=0", 1, true) ~= nil, "no file left is not a crash (" .. out .. ")")
  ok(out:find("why=[^\n]*too many open files") ~= nil, "... and says what is wrong (" .. out .. ")")
  local inline, off = out:match("inline=(%S+) off=(%S+) after=0\n")
  ok(inline and inline:match("^refused") and inline:match("ok$"), "git is refused, then runs once there is room (" .. out .. ")")
  ok(off and off:match("^refused") and off:match("ok$"), "... off the loop too (" .. out .. ")")
end
io.write(string.format("open_files: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
