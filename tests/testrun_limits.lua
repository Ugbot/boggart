-- tests/testrun_limits.lua -- resource limits on a child (BTEST-24,
-- proc.start{ rlimits = } and a suite's rlimits, src/ljail.c).
--
--   * a write past fsize is killed by SIGXFSZ and a spin past cpu by SIGXCPU: the suite is an
--     error, never a pass and never a plain failure; within its limits it passes;
--   * the limits bind the child and what it starts, and not this process;
--   * a limit this OS does not hold is named in the verdict's `unenforced`;
--   * a limit that is not one, or a program that is not there, starts nothing that could pass.
-- Run: boggart --eval tests/testrun_limits.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_limits: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local proc, testrun, json, uv = require("proc"), require("testrun"), require("json"), require("uv")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trlim_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base .. "/p"))

-- ---- proc.start --------------------------------------------------------------------------
local function sh(cmd, limits, env)
  return proc.run{ argv = { "sh", "-c", cmd }, cwd = base, rlimits = limits, env = env, timeout_s = 60 }
end
local r = sh("ulimit -n; ulimit -t; echo $A", { nofile = 64, cpu = 7 }, { A = "one", PATH = os.getenv("PATH") })
ok(r.code == 0 and r.out:find("^64\n7\none\n") ~= nil, "the child has them, and its own environment: " .. tostring(r.out))
ok(sh("ulimit -n").out == sh("ulimit -n", { cpu = 7 }).out, "and only those")
r = sh("sh -c 'ulimit -n'; ulimit -n 128 2>/dev/null; ulimit -n", { nofile = 64 })
ok(r.out == "64\n64\n", "what it starts has them, and nobody raises them: " .. r.out)
ok(sh("exit 3", { cpu = 7 }).code == 3, "the exit code is the program's")
for _, bad in ipairs({ { cpu = 0 }, { cpu = -1 }, { cpu = 1.5 }, { cpu = "2" }, { nproc = 5 }, { 5 } }) do
  ok(not pcall(sh, "true", bad), "refused: " .. json.encode(bad))
end
local h = proc.start{ argv = { "true" }, rlimits = { as = 2 ^ 40 | 0 }, timeout_s = 60 }
ok((h.rlimits_unenforced[1] == "as") == not caps.rlimits.as, "a limit this OS does not hold is said to be unenforced")
h:wait()
for _, argv in ipairs({ { "exec-limits", "--cpu=2x", "--", "true" }, { "exec-limits", "--cpu=0", "--", "true" }, { "exec-limits", "--nproc=2", "--", "true" },
  { "exec-limits", "--cpu=2" }, { "exec-limits", "true" } }) do
  ok(proc.run{ argv = { uv.exepath(), table.unpack(argv) }, timeout_s = 60 }.code == 125, "nothing runs: " .. table.concat(argv, " "))
end

-- ---- a suite ---------------------------------------------------------------------------------
local function run(fields, cmd)
  local f = assert(io.open(base .. "/p/s.sh", "wb"))
  f:write(cmd)
  f:close()
  local m = assert(testrun.load_source('suite "s" { adapter = "exit", cmd = { "sh", "s.sh" }, ' .. fields .. " }", { root = base .. "/p" }))
  local p = assert(testrun.plan(m, {}))
  local res = testrun.run(p, { base = base .. "/runs", disk_floor = 0, mode = "gate" })
  return res.suites[1], testrun.verdict(p, res, { sha = false })
end
local s, v = run("rlimits = { fsize = 1000 }", "head -c 500 /dev/zero > small && exec dd if=/dev/zero of=big bs=5000 count=1\n")
ok(s.status == "error" and s.code == 128 + caps.SIGXFSZ and tostring(s.reason):find("SIGXFSZ", 1, true) ~= nil and v.status == "inconclusive",
  "a write past fsize: " .. tostring(s.status) .. " " .. tostring(s.code) .. " " .. tostring(s.reason))
ok(sys.stat(base .. "/p/small") == "file", "one within it is written")
s, v = run("rlimits = { cpu = 2 }", "while :; do :; done\n")
ok(s.status == "error" and not s.timed_out and tostring(s.reason):find("cpu limit of 2 s", 1, true) ~= nil and v.status == "inconclusive",
  "a spin past cpu: " .. tostring(s.status) .. " " .. tostring(s.code) .. " " .. tostring(s.reason))
s, v = run("rlimits = { cpu = 60, fsize = 1048576, nofile = 200 }", "echo fine\n")
ok(s.status == "pass" and #v.unenforced == 0, "within its limits it passes: " .. tostring(s.reason))
s, v = run("rlimits = { cpu = 60, as = " .. (1 << 40) .. " }", "echo fine\n")
ok(s.status == "pass" and (#v.unenforced == 1 and v.unenforced[1].field == "rlimits" and v.unenforced[1].reason:find("on as", 1, true) ~= nil)
  == not caps.rlimits.as, "as is stamped where it does not hold: " .. json.encode(v.unenforced))
local m = assert(testrun.load_source('suite "s" { adapter = "exit", cmd = { "/nonexistent/x" }, rlimits = { cpu = 5 } }', { root = base .. "/p" }))
local res = testrun.run(assert(testrun.plan(m, {})), { base = base .. "/runs", disk_floor = 0 })
ok(res.suites[1].status == "error", "a program that cannot start is an error: " .. tostring(res.suites[1].status))
for _, bad in ipairs({ "{ cpu = 0 }", "{ nproc = 2 }", "5", "{ cpu = 'x' }" }) do
  ok(testrun.load_source('suite "s" { adapter = "exit", cmd = "true", rlimits = ' .. bad .. " }", { root = base .. "/p" }) == nil, "manifest: " .. bad)
end

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_limits: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
