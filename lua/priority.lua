-- priority.lua -- background mode: run this boggart at a lower OS scheduling
-- priority (uv_os_setpriority), so indexing, imports or a long unattended run
-- give way to whatever the person at the machine is doing (perf plan T4-8,
-- BSWARM-90). `boggart --background` or BOGGART_LOW_PRIORITY=1 turns it on at
-- start-up; /perf says which mode the process is in.
local M = {}

-- A nice value, not libuv's UV_PRIORITY_BELOW_NORMAL constant: libuv maps that
-- to 10 on Unix and to BELOW_NORMAL on Windows, and naming the number keeps
-- /perf's report the same on both.
M.BACKGROUND = 10

local mode = "normal"

local function uv() local ok, u = pcall(require, "uv"); return ok and u or nil end

-- Lower this process's priority. Only ever lowers: raising it back needs
-- privileges an unprivileged process does not have on Unix, so "normal" after
-- "background" is refused rather than half-done.
function M.background()
  local u = uv()
  if not (u and u.os_setpriority) then return nil, "this build has no uv_os_setpriority" end
  local cur = u.os_getpriority and u.os_getpriority(0) or 0
  if cur < M.BACKGROUND then
    local ok, err = u.os_setpriority(0, M.BACKGROUND)
    if not ok then return nil, tostring(err) end
  end
  mode = "background"
  return true
end

local function wanted(flag)
  if flag then return true end
  local v = os.getenv("BOGGART_LOW_PRIORITY")
  return v ~= nil and v ~= "" and v ~= "0"
end

-- Called once from boot with boggart.background (the --background flag).
function M.startup(flag)
  if not wanted(flag) then return true end
  local ok, err = M.background()
  if not ok then io.stderr:write("boggart: background priority: ", tostring(err), "\n") end
  return ok, err
end

-- -> { mode = "normal"|"background", nice = n|nil }
function M.status()
  local u = uv()
  local nice = u and u.os_getpriority and u.os_getpriority(0) or nil
  return { mode = mode, nice = nice }
end

function M.report_line()
  local s = M.status()
  return string.format("process priority: %s%s", s.mode, s.nice and (" (nice " .. s.nice .. ")") or "")
end

return M
