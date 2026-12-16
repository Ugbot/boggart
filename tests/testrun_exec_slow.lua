-- tests/testrun_exec_slow.lua -- the size classes at full length (BTEST-5).
--
-- Two suites under -j2, no multiplier:
--   * size=small sleeping 90 s: the 60 s class expires, the suite ends status
--     timeout (never pass), and afterwards kill(-pgid, 0) fails with ESRCH;
--   * size=large running 125 s: inside the 900 s class, so it passes.
-- About 125 s of wall time, so ctest labels it `slow` (in neither quick nor
-- gate). POSIX only: Windows skips with 77.
-- Run: boggart --eval tests/testrun_exec_slow.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_exec_slow: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local uv = require("uv")
local testrun = require("testrun")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local base = sys.tmpdir() .. "/bog_trslow_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base))

local m = assert(testrun.load_source([[
suite "sleeper" { adapter = "exit", size = "small", cmd = { "sleep", "90" } }
suite "long"    { adapter = "exit", size = "large", cmd = { "sleep", "125" } }
]], { root = base }))
local p = assert(testrun.plan(m, { host = { os = "linux" } }))

local t0 = uv.hrtime()
local res = testrun.run(p, { base = base .. "/runs", run_id = "slow", jobs = 2 })
local el = (uv.hrtime() - t0) / 1e9

local sleeper, long
for _, s in ipairs(res.suites) do
  if s.name == "sleeper" then sleeper = s elseif s.name == "long" then long = s end
end

ok(sleeper.status == "timeout", "the small suite sleeping 90 s ends status timeout: " .. tostring(sleeper.status))
ok(sleeper.status ~= "pass", "a timeout is never pass")
ok(sleeper.timeout_s == 60, "a small suite gets 60 s: " .. tostring(sleeper.timeout_s))
ok(sleeper.ms >= 60000 and sleeper.ms < 75000, "it ended after the class and the grace: " .. tostring(sleeper.ms))
local gone = false
for _ = 1, 60 do
  if not sys.kill_tree(sleeper.pgid, 0) then gone = true; break end
  uv.sleep(50)
end
local _, err = sys.kill_tree(sleeper.pgid, 0)
ok(gone and tostring(err):lower():find("no such process") ~= nil,
  "kill(-pgid, 0) afterwards fails with ESRCH: " .. tostring(err))

ok(long.status == "pass", "the large suite running 125 s passes: " .. tostring(long.status))
ok(long.timeout_s == 900, "a large suite gets 900 s")
ok(long.ms >= 125000, "it really ran 125 s: " .. tostring(long.ms))
ok(el < 200, "the two ran in parallel under -j2: " .. string.format("%.1f s", el))

require("testrun.env").rmrun(base)
io.write(string.format("testrun_exec_slow: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
