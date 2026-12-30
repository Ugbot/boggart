-- tests/testrun_cgroup.lua -- a step's own cgroup on Linux (lua/testrun/cgroup.lua).
--
--   * a daemon that left its session, cleared its environment and changed to / is
--     found by the group, killed and named, and a gate run does not count the suite;
--     so is one that made a group below its own;
--   * a suite over rlimits.pids is an error, whatever it exited with;
--   * a cgroup that others are in is not made threaded, which would keep every step out;
--   * where there is no group: the suite runs, and pids is listed as unenforced.
--
-- The first part runs anywhere on a directory that stands in for the kernel's: the
-- suite writes what the kernel would. The second is the kernel's own: it needs Linux and
-- a systemd user manager, which starts this file again alone in a scope that holds 500
-- processes, and says when it did not run.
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
local function run(script, fields, sandbox)
  write(root .. "/s.sh", script)
  local m = assert(testrun.load_source('suite "s" { adapter = "exit", cmd = { "sh", "s.sh", "' .. root .. '" }' .. (fields or "") .. " }"
    .. (sandbox and '\nprofile "p" { sandbox = "' .. sandbox .. '" }' or ""), { root = root }))
  local p = assert(testrun.plan(m, { profile = sandbox and "p" }))
  local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0, mode = "gate" })
  return res.suites[1], testrun.verdict(p, res, { sha = false })
end

local function finish()
  require("testrun.env").rmrun(base)
  io.write(string.format("testrun_cgroup: %d passed, %d failed\n", passed, failed))
  os.exit(failed == 0 and 0 or 1)
end

-- ---- 2. the kernel, in a scope of its own (started by the end of part 1) ----------------------
if os.getenv("BOGGART_TEST_CGROUP") then
  local at = cgroup.ROOT .. tostring(read(cgroup.SELF)):match("0::(/[^\n]*)")
  local open_ok, why = cgroup.open()
  ok(open_ok, "the scope can hold groups: " .. tostring(why))
  local function daemon(how)
    os.remove(root .. "/pid")
    local s, v = run(how .. "\nn=0; while [ ! -s \"$1/pid\" ] && [ $n -lt 200 ]; do sleep 0.05; n=$((n+1)); done; exit 0\n")
    local pid = tonumber(read(root .. "/pid"))
    local by
    for _, p in ipairs(s.stray_killed or {}) do if p.pid == pid then by = p.via end end
    local deadline = uv.hrtime() + 20e9
    while pid and alive(pid) and uv.hrtime() < deadline do uv.run("nowait"); uv.sleep(20) end
    ok(pid and not alive(pid), "the daemon is gone")
    return s, v, by
  end
  -- nothing of the run is left in it: not its session, directory, environment or files
  local LOST = "cd / && exec setsid env -i /bin/sh -c 'echo $$ > \"$0/pid\"; exec sleep 300' \"$1\" </dev/null >/dev/null 2>&1"
  local s, v, by = daemon("( " .. LOST .. " ) &")
  ok(by == "cgroup" and s.status == "error" and v.status == "inconclusive", "a daemon with no trace of the run is found by its group: "
    .. s.status .. " " .. tostring(by))
  s, v, by = daemon([[g=]] .. cgroup.ROOT .. [[$(sed -n 's/^0:://p' /proc/self/cgroup); mkdir "$g/below"
    ( echo 0 > "$g/below/cgroup.procs"; ]] .. LOST .. " ) &")
  ok(by == "cgroup" and v.status == "inconclusive", "so is one in a group it made below: " .. s.status .. " " .. tostring(by))

  -- others here (this shell's `sleep`): the limit is not to be had, and groups still are
  local h = require("proc").start{ argv = { "sleep", "300" }, timeout_s = 300 }
  s, v = run("exit 0", ", rlimits = { pids = 64 }")
  ok(s.status == "pass" and #v.unenforced == 1, "beside another process the limit is listed as not held: " .. s.status .. " " .. tostring(s.reason))
  ok(cgroup.open() ~= nil and read(at .. "/cgroup.type") == "domain\n", "and the cgroup is as it was: " .. tostring(read(at .. "/cgroup.type")))
  h:kill("sigkill"); h:_cleanup()
  local deadline = uv.hrtime() + 20e9
  while alive(h.pid) and uv.hrtime() < deadline do uv.run("nowait"); uv.sleep(20) end

  local BOMB = "b() { b | b & }; b; sleep 1; exit 0\n"
  s, v = run(BOMB, ", rlimits = { pids = 64 }")
  ok(#v.unenforced == 0 and s.status == "error" and tostring(s.reason):find("limit of 64", 1, true) ~= nil and v.status == "inconclusive",
    "a fork bomb stops at its limit: " .. s.status .. " " .. tostring(s.reason))
  local events = read(at .. "/pids.events.local") or "max 0"
  ok(events:find("max 0", 1, true), "and the scope's own was never reached: " .. events)
  s, v = run("i=0; while [ $i -lt 20 ]; do sleep 0.1 & i=$((i+1)); done; wait; exit 0\n", ", rlimits = { pids = 64 }")
  ok(s.status == "pass" and v.status == "pass" and #v.unenforced == 0, "a suite within its limit passes: " .. s.status .. " " .. tostring(s.reason))

  s, v = run([[g=]] .. cgroup.ROOT .. [[$(sed -n 's/^0:://p' /proc/self/cgroup); mkdir "$g/in" "$g/in/bomb"
    (echo 0 > "$g/in/cgroup.procs"; exec true); echo 0 > "$g/in/cgroup.procs"; echo +pids > "$g/cgroup.subtree_control" || exit 8
    echo 3 > "$g/in/pids.max"; (for i in 1 2 3 4 5; do sleep 0.1 & done) 2>/dev/null; wait; exit 0
]], ", rlimits = { pids = 64 }")
  ok(s.status == "pass", "a limit the suite put on a group of its own is not its own limit: " .. s.status .. " " .. tostring(s.reason))
  if require("jail").backend() then
    s, v = run("echo $$ > " .. at .. "/boggart-runner/cgroup.procs && exit 0; exit 9\n", "", "required")
    ok(s.status == "fail" and s.code == 9 and tostring(v.sandbox):find("^landlock"), "a confined suite cannot leave its group: "
      .. s.status .. " " .. tostring(s.reason) .. " " .. tostring(v.sandbox))
  end
  local function count()
    local n, it = 0, uv.fs_scandir(at)
    while it do
      local name = uv.fs_scandir_next(it)
      if not name then return n end
      if name:sub(1, #cgroup.PREFIX) == cgroup.PREFIX then n = n + 1 end
    end
  end
  deadline = uv.hrtime() + 20e9
  repeat run("exit 0") until count() == 0 or uv.hrtime() > deadline
  ok(count() == 0, "no group is left behind: " .. tostring(count()))
  finish()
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

s = run('g=$(ls -d ' .. me .. '/boggart-step-* | tail -1); mkdir "$g/below"\n'
  .. '(cd / && exec env -i /bin/sleep 300 </dev/null >/dev/null 2>&1) &\necho $! >> "$g/below/cgroup.procs"; echo $! > "$1/daemon"\n')
d, named = tonumber(read(root .. "/daemon")), nil
for _, p in ipairs(s.stray_killed or {}) do if p.pid == d then named = p.via end end
ok(named ~= nil and s.status == "error" and read(made .. "/cgroup.kill") == "1", "what is in a group below it is found too: " .. s.status)

-- the first group is open()'s own trial, the second the step's
local plain, nth = cgroup.mkdir, 0
cgroup.mkdir = function(path)
  nth = nth + 1
  return plain(path) and (nth ~= 2 or uv.fs_chmod(path .. "/cgroup.procs", 292)) and true
end
s, v = run("exit 0")
if uv.getuid and uv.getuid() ~= 0 then
  ok(s.status == "error" and tostring(s.reason):find("could not be joined", 1, true) ~= nil and v.status == "inconclusive",
    "a step that cannot join did not start: it is no test's failure: " .. s.status .. " " .. tostring(s.reason))
end
cgroup.mkdir = plain

-- a program that is not there is an error, as it is without a group
write(root .. "/plain", "no program\n")
for _, prog in ipairs({ "no-such-program-here", "./no-such", "./plain", root }) do
  local m = assert(testrun.load_source('suite "s" { adapter = "exit", cmd = { "' .. prog .. '" } }', { root = root }))
  s = testrun.run(assert(testrun.plan(m)), { base = base .. "/runs", disk_floor = 0 }).suites[1]
  ok(s.status == "error" and tostring(s.reason):find(prog, 1, true) ~= nil, "a program that cannot start is an error: " .. s.status .. " " .. tostring(s.reason))
end
write(root .. "/prog", "#!/bin/sh\nexit 0\n")
assert(uv.fs_chmod(root .. "/prog", 493))
local program = require("testrun.env").program
for _, prog in ipairs({ "./prog", root .. "/prog", "sh" }) do ok(program(prog, root, "/nowhere::/bin"), prog .. " is one that can") end
ok(program("prog", root, "/nowhere:") and not program("prog", root, "/bin"), "looked for on the step's own PATH")

-- an empty group: of a runner that is gone, and of one that is about to start a step
local dead = assert(require("proc").run{ argv = { "/bin/sh", "-c", "echo $$" }, timeout_s = 20 }.out:match("%d+"))
local theirs, ours = me .. "/boggart-step-" .. dead .. "-1", me .. "/boggart-step-" .. sys.pid() .. "-999"
assert(uv.fs_mkdir(theirs, 493)); assert(uv.fs_mkdir(ours, 493))
run("exit 0")
ok(not sys.stat(theirs), "what a runner that is gone left is removed")
ok(sys.stat(ours) == "dir", "the empty group of a living one is not")

-- the kernel gives the limit only to a group with no process of its own. It takes the
-- write all the same, and then lets no process into a group below
write(me .. "/cgroup.subtree_control", "memory\n")
write(me .. "/cgroup.procs", "1\n2\n")
s, v = run("exit 0", ", rlimits = { pids = 64 }")
ok(s.status == "pass" and #v.unenforced == 1 and v.unenforced[1].reason:find("on pids", 1, true) ~= nil, "a limit that is not held is listed")
ok(read(me .. "/cgroup.subtree_control") == "memory\n", "and is not asked for with others in the group: " .. tostring(read(me .. "/cgroup.subtree_control")))

-- no group to be had
write(cgroup.SELF, "4:memory:/old\n")
s, v = run("exit 0", ", rlimits = { pids = 64 }")
ok(s.status == "pass" and #v.unenforced == 1, "without cgroup v2 the suite runs and the limit is listed")
cgroup.TEST, cgroup.ROOT, cgroup.SELF, cgroup.mkdir = nil, real.ROOT, real.SELF, real.mkdir

-- ---- 2. the kernel ----------------------------------------------------------------------------
if sys.caps().name == "linux" then
  local proc = require("proc")
  local function scope(argv, timeout_s)
    local a = { "systemd-run", "--user", "--scope", "--quiet", "-p", "TasksMax=500" }
    for _, w in ipairs(argv) do a[#a + 1] = w end
    return proc.run{ argv = a, timeout_s = timeout_s }
  end
  if scope({ "true" }, 30).code == 0 then
    local r = scope({ "env", "BOGGART_TEST_CGROUP=1", uv.exepath(), "--eval", "tests/testrun_cgroup.lua" }, 240)
    ok(r.code == 0, "in a scope of its own: " .. tostring(r.out))
  else
    io.write("testrun_cgroup: the kernel's own not run: no systemd user manager here\n")
  end
else
  io.write("testrun_cgroup: the kernel's own not run: not Linux\n")
end
finish()
