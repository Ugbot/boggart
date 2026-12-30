-- tests/testrun_cgroup.lua -- a step's own cgroup on Linux (lua/testrun/cgroup.lua).
--
--   * a daemon that left its session, cleared its environment and changed to / is
--     found by the group, killed and named, and a gate run does not count the suite;
--   * a suite over rlimits.pids is an error, whatever it exited with;
--   * where there is no group: the suite runs, and pids is listed as unenforced.
--
-- The first part runs anywhere on a directory that stands in for the kernel's: the
-- suite writes what the kernel would. The second needs Linux and a cgroup this user
-- may add to (`systemd-run --user --scope`), and says when it did not run.
-- Run: boggart --eval tests/testrun_cgroup.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_cgroup: skipped (POSIX-only cases)\n")
  os.exit(77)
end
local uv, util, testrun, cgroup = require("uv"), require("util"), require("testrun"), require("testrun.cgroup")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trcg_" .. tostring(uv.hrtime())
local root, me = base .. "/p", base .. "/cg/me"
assert(sys.mkdir_p(root))
assert(sys.mkdir_p(me))
local function read(p) local f = io.open(p, "r"); local s = f and f:read("a"); if f then f:close() end return s end
local function write(p, s) assert(util.write_file(p, s)) end
local function alive(pid) return uv.kill(pid, 0) == 0 end
local function run(script, fields)
  write(root .. "/s.sh", script)
  local m = assert(testrun.load_source('suite "s" { adapter = "exit", cmd = { "sh", "s.sh", "' .. root .. '" }' .. (fields or "") .. " }", { root = root }))
  local p = assert(testrun.plan(m))
  local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0, mode = "gate" })
  return res.suites[1], testrun.verdict(p, res, { sha = false })
end

-- ---- 1. a directory in the kernel's place ---------------------------------------------------
local real = { ROOT = cgroup.ROOT, SELF = cgroup.SELF, mkdir = cgroup.mkdir }
local made
cgroup.TEST, cgroup.ROOT, cgroup.SELF = true, base .. "/cg", base .. "/self"
write(cgroup.SELF, "1:name=systemd:/x\n0::/me\n")
write(me .. "/cgroup.subtree_control", "memory pids\n")
cgroup.mkdir = function(path)
  if not uv.fs_mkdir(path, 493) then return nil end
  for name, s in pairs({ ["cgroup.procs"] = "", ["cgroup.kill"] = "", ["pids.max"] = "max", ["pids.events"] = "max 0\n" }) do write(path .. "/" .. name, s) end
  made = path
  return true
end

local s, v = run('cat "$(ls -d ' .. me .. '/boggart-step-* | tail -1)/cgroup.procs"; echo $$', ", rlimits = { pids = 64, cpu = 60 }")
local joined, pid = tostring(read(s.log)):match("^(%d+)\n(%d+)\n$")
ok(s.status == "pass" and joined and joined == pid, "the suite is in the group before it starts: " .. tostring(read(s.log)))
ok(read(made .. "/pids.max") == "64", "with its limit: " .. tostring(read(made .. "/pids.max")))
ok(v.status == "pass" and #v.unenforced == 0, "which the verdict does not list as left out: " .. v.status)

s, v = run('g=$(ls -d ' .. me .. '/boggart-step-* | tail -1)\n'
  .. '(cd / && exec env -i /bin/sleep 300 </dev/null >/dev/null 2>&1) &\necho $! >> "$g/cgroup.procs"; echo $! > "$1/daemon"\n')
local d = tonumber(read(root .. "/daemon"))
local named
for _, p in ipairs(s.stray_killed or {}) do if p.pid == d then named = p.via end end
ok(named ~= nil, "what is left in the group is named")
ok(s.status == "error" and v.status == "inconclusive", "and the suite does not count: " .. s.status)
ok(read(made .. "/cgroup.kill") == "1", "the group is killed as one")
local deadline = uv.hrtime() + 20e9
while alive(d) and uv.hrtime() < deadline do uv.run("nowait"); uv.sleep(20) end
ok(not alive(d), "nothing is left running")

s, v = run('g=$(ls -d ' .. me .. '/boggart-step-* | tail -1); echo "max 3" > "$g/pids.events"; exit 0', ", rlimits = { pids = 64 }")
ok(s.status == "error" and tostring(s.reason):find("limit of 64", 1, true) ~= nil and v.status == "inconclusive",
  "over its limit is an error, exit 0 or not: " .. s.status .. " " .. tostring(s.reason))

-- an empty group: of a runner that is gone, and of one that is about to start a step
local dead = assert(require("proc").run{ argv = { "/bin/sh", "-c", "echo $$" }, timeout_s = 20 }.out:match("%d+"))
local theirs, ours = me .. "/boggart-step-" .. dead .. "-1", me .. "/boggart-step-" .. sys.pid() .. "-999"
assert(uv.fs_mkdir(theirs, 493)); assert(uv.fs_mkdir(ours, 493))
run("exit 0")
ok(not sys.stat(theirs), "what a runner that is gone left is removed")
ok(sys.stat(ours) == "dir", "the empty group of a living one is not")

-- the kernel gives the limit only to a group with no process of its own
os.remove(me .. "/cgroup.subtree_control")
assert(sys.mkdir_p(me .. "/cgroup.subtree_control"))       -- a write to it fails
write(me .. "/cgroup.procs", "1\n2\n")
s, v = run("exit 0", ", rlimits = { pids = 64 }")
ok(s.status == "pass" and #v.unenforced == 1 and v.unenforced[1].reason:find("on pids", 1, true) ~= nil, "a limit that is not held is listed")

-- no group to be had
write(cgroup.SELF, "4:memory:/old\n")
s, v = run("exit 0", ", rlimits = { pids = 64 }")
ok(s.status == "pass" and #v.unenforced == 1, "without cgroup v2 the suite runs and the limit is listed")
cgroup.TEST, cgroup.ROOT, cgroup.SELF, cgroup.mkdir = nil, real.ROOT, real.SELF, real.mkdir

-- ---- 2. the kernel ----------------------------------------------------------------------------
local groups, why = cgroup.open()
if groups then
  s = run('( cd /; exec setsid env -i sleep 300 </dev/null >/dev/null 2>&1 ) & sleep 0.2; exit 0\n')
  ok(s.status == "error" and #(s.stray_killed or {}) == 1 and s.stray_killed[1].via == "cgroup", "a daemon with no trace of the run is killed by its group: " .. s.status)
  s, v = run("i=0; while [ $i -lt 200 ]; do sleep 30 & i=$((i+1)); done; exit 0\n", ", rlimits = { pids = 64 }")
  if #v.unenforced == 0 then ok(s.status == "error" and tostring(s.reason):find("limit of 64", 1, true) ~= nil, "a fork bomb stops at its limit: " .. s.status)
  else io.write("testrun_cgroup: the pids limit not run on this kernel: ", v.unenforced[1].reason, "\n") end
else
  io.write("testrun_cgroup: the kernel's own not run: ", tostring(why), "\n")
end
require("testrun.env").rmrun(base)
io.write(string.format("testrun_cgroup: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
