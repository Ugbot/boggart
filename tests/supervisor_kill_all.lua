-- supervisor_kill_all: stopping agents stops what they started (BSWARM-110).
-- supervisor.kill_all is what Ctrl-C, Esc and a one-shot run's --deadline use.
-- It walked the scheduler's live list while each kill took an entry out of it,
-- so every second agent ran on, and it left the agents' child processes
-- running: each has a process group of its own, so not even the program's
-- exit ended them. supervisor.kill(id) stops one agent and its processes only.
if package.config:sub(1, 1) == "\\" then return 0 end
local uv, proc = require("uv"), require("proc")
local sched = bog.sched or require("sched")
bog.sched = sched
local supervisor = require("supervisor")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end

local handles = {}
local function agent(id)
  sched.add(id, coroutine.create(function()
    handles[id] = proc.start({ argv = { "/bin/sleep", "300" } })
    while true do coroutine.yield() end
  end))
end
local function gone(pid)
  local till = uv.hrtime() + 10 * 1e9
  while uv.hrtime() < till do
    if uv.kill(pid, 0) ~= 0 then return true end
    uv.run("nowait"); uv.sleep(20)
  end
  return false
end

local names = { "k:1", "k:2", "k:3", "k:4", "k:5" }
for _, id in ipairs(names) do agent(id) end
for _ = 1, 3 do sched.step(false) end
local pids = {}
for _, id in ipairs(names) do
  pids[id] = handles[id] and handles[id].pid
  ck(pids[id] and uv.kill(pids[id], 0) == 0, id .. " started its process")
end

supervisor.kill("k:2")
ck(not sched.alive("k:2"), "kill(id): the agent is gone")
ck(gone(pids["k:2"]), "kill(id): and its process")
ck(sched.alive("k:1") and uv.kill(pids["k:1"], 0) == 0, "kill(id): another agent and its process run on")

supervisor.kill_all()
for _, id in ipairs(names) do
  ck(not sched.alive(id), "kill_all: " .. id .. " is gone")
  if not ck(gone(pids[id]), "kill_all: the process of " .. id .. " is gone") then pcall(uv.kill, pids[id], "sigkill") end
end

io.write(fails == 0 and "ok  supervisor_kill_all\n" or string.format("FAIL supervisor_kill_all: %d\n", fails))
return fails
