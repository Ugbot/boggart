-- testrun/cgroup.lua -- Linux: a cgroup (v2) of its own for each step
-- (docs/testrun.md, "Running a plan").
--
--   local groups = cgroup.open(limited)      -- once a run, before its first step: nil, why where
--                                            -- there can be none; limited: a step has rlimits.pids
--   local g = groups:step(pids)              -- pids: rlimits.pids, or nil
--   g.wrap(argv)                             -- joins the group, then becomes argv
--   local left, over = g:close(main_pid)     -- kills what is left: { {pid, name} }; over: hit pids
--   groups:close()
--
-- A process cannot leave its cgroup by leaving its session, clearing its environment
-- and changing directory, which is all the sweep of /proc has to go by. It needs a
-- cgroup this user may add to: a `systemd-run --user --scope`, a user service, a
-- container with its own. Where there is none the runner sweeps as before.
local uv = require("uv")

local M = { ROOT = "/sys/fs/cgroup", SELF = "/proc/self/cgroup" }
M.mkdir = function(path) return uv.fs_mkdir(path, 493) end   -- the kernel fills it with its files
M.PREFIX = "boggart-step-"

local function read(path)
  local f = io.open(path, "r")
  local s = f and f:read("a")
  if f then f:close() end
  return s
end
-- What the kernel says to a control file comes with the flush.
local function put(path, s)
  local f = io.open(path, "w")
  if not f then return false end
  local w = f:write(s)
  return f:close() and w and true or false
end

-- Children get the pids limit only from a cgroup that holds no process itself. When
-- the one there is us, we move one down. The kernel does not refuse it in one that
-- holds others: it makes the cgroup threaded, and then no process can join a child.
-- So the group is looked at first, and what we asked for is taken back when one came
-- in meanwhile.
local function give_pids(at)
  local control = at .. "/cgroup.subtree_control"
  local function on() return (read(control) or ""):find("pids", 1, true) ~= nil end
  if on() then return true end
  local me, inside = tostring(sys.pid()), read(at .. "/cgroup.procs")
  if inside and inside:match("^%s*(%d+)%s*$") == me then
    M.mkdir(at .. "/boggart-runner")
    if not put(at .. "/boggart-runner/cgroup.procs", me) then return false end
    inside = read(at .. "/cgroup.procs")
  end
  if not inside or inside:find("%d") or not put(control, "+pids") then return false end
  if (read(at .. "/cgroup.type") or ""):find("threaded", 1, true) then
    put(control, "-pids")
    return false
  end
  return on()
end

-- Joins, or does not run: a step outside its group would be one nobody watches.
local JOIN = 'echo $$ > "$1/cgroup.procs" || { echo "cgroup: cannot join $1" >&2; exit 125; }; shift; exec "$@"'
local function joined(dir, argv)
  local out = { "/bin/sh", "-c", JOIN, "sh", dir }
  for _, a in ipairs(argv) do out[#out + 1] = a end
  return out
end

-- A step that did not join its group, or nil. The code is also a program's own, so
-- the message has to be there too.
function M.unstarted(code, log)
  local f = code == 125 and log and io.open(log, "rb")
  local s = f and f:read(400)
  if f then f:close() end
  return s and s:find("cgroup: cannot join ", 1, true) and "did not start: its cgroup could not be joined" or nil
end

-- dir and every group below it, the deepest first: a step may add to its own.
local function tree(dir, out)
  out = out or {}
  local it = uv.fs_scandir(dir)
  while it do
    local n, kind = uv.fs_scandir_next(it)
    if not n then break end
    if kind == "directory" then tree(dir .. "/" .. n, out) end
  end
  out[#out + 1] = dir
  return out
end
local function drop(dir)
  for _, d in ipairs(tree(dir)) do uv.fs_rmdir(d) end
  return not sys.stat(dir)
end

local seq, late = 0, {}
local function make(at)
  seq = seq + 1
  local dir = string.format("%s/%s%d-%d", at, M.PREFIX, sys.pid(), seq)
  if not M.mkdir(dir) or not read(dir .. "/cgroup.procs") then return nil end
  return dir
end

function M.open(limited)
  if sys.caps().name ~= "linux" and not M.TEST then return nil, "not Linux" end
  -- Only v2 has the line "0::<path>"; ours may be the runner's leaf already.
  local path = ("\n" .. (read(M.SELF) or "")):match("\n0::(/[^\n]*)")
  if not path then return nil, "no cgroup v2" end
  local at = M.ROOT .. path:gsub("/boggart%-runner$", ""):gsub("/$", "")
  -- What a runner that was killed left, once it is empty. One that is alive may be
  -- about to start a step in its own.
  local it = uv.fs_scandir(at)
  while it do
    local n = uv.fs_scandir_next(it)
    if not n then break end
    local pid = n:sub(1, #M.PREFIX) == M.PREFIX and tonumber(n:match("^(%d+)%-", #M.PREFIX + 1))
    if pid and uv.kill(pid, 0) ~= 0 then drop(at .. "/" .. n) end
  end
  for d in pairs(late) do if drop(d) then late[d] = nil end end
  local held = limited and give_pids(at) or false
  local try = make(at)
  if not try then return nil, "this user may not make a cgroup in " .. at end
  local r = require("proc").run{ argv = joined(try, { "/bin/sh", "-c", ":" }), timeout_s = 10, grace_s = 1 }
  uv.fs_rmdir(try)
  if r.code ~= 0 then return nil, "a process cannot be moved to a cgroup in " .. at end
  return setmetatable({ at = at, dirs = {}, held = held }, { __index = M })
end

function M:step(pids)
  local dir = make(self.at)
  if not dir then return nil end
  self.dirs[#self.dirs + 1] = dir
  local held = pids and self.held and put(dir .. "/pids.max", tostring(pids)) or false
  local g = { dir = dir, pids = held and pids or nil, wrap = function(argv) return joined(dir, argv) end }
  function g:close(main)
    local left = {}
    for _, d in ipairs(tree(dir)) do
      for id in (read(d .. "/cgroup.procs") or ""):gmatch("%d+") do
        local pid = tonumber(id)
        if pid ~= main then
          local name = (read("/proc/" .. pid .. "/comm") or "?"):gsub("%s+$", "")
          left[#left + 1] = { pid = pid, name = name, via = "cgroup", in_group = false }
        end
      end
    end
    -- the whole group at once with those below it, so nothing forks its way out; Linux 5.14
    if #left > 0 and not (sys.stat(dir .. "/cgroup.kill") and put(dir .. "/cgroup.kill", "1")) then
      for _, p in ipairs(left) do pcall(uv.kill, p.pid, sys.caps().SIGKILL) end
    end
    -- `local`: this group's limit, not one a step set on a group of its own; Linux 6.11
    local over = tonumber((read(dir .. "/pids.events.local") or read(dir .. "/pids.events") or ""):match("max (%d+)")) or 0
    return left, self.pids ~= nil and over > 0
  end
  return g
end

-- An emptied group goes; one whose last process is still dying is the next run's.
function M:close()
  for _, d in ipairs(self.dirs) do if not drop(d) then late[d] = true end end
  self.dirs = {}
end

return M
