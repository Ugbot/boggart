-- tests/testrun_quarantine.lua -- a known-bad test runs without gating only with
-- a person's yes and only for a while, and until_fail hunts a flake (BTEST-24,
-- lua/testrun/quarantine.lua, testrun.until_fail).
--
--   * a proposal needs a test, an owner, a ticket, a reason and an end, and does nothing until
--     a person approves it; an agent cannot, by the tool, its shell or its shell without the mark;
--   * a suite that expects to fail is refused, and an entry for one is ignored;
--   * approved: the test runs, stays a failure in the record, and does not decide; another
--     failure still does; a run of nothing else is not a pass; a criterion is not proven by it;
--   * past its end, or ended, it gates again;
--   * until_fail stops at the first failure and says which run that was.
-- Run: boggart --eval tests/testrun_quarantine.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_quarantine: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local proc, testrun, json, uv = require("proc"), require("testrun"), require("json"), require("uv")
local quarantine, cli, tool = require("testrun.quarantine"), require("testrun.cli"), require("testrun.tool")
require("judge").set_backend("off")
-- a person's shell, even when an agent runs this suite
for _, name in ipairs{ "BOGGART_AGENT_SHELL", "BOGGART_AGENT_ID" } do uv.os_unsetenv(name) end
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trq_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
local root = base .. "/p"
assert(sys.mkdir_p(root))
local function write(path, s)
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end
local function sh(cmd)
  local r = proc.run{ argv = { "sh", "-c", cmd }, cwd = root, timeout_s = 60 }
  assert(r.code == 0, cmd .. ": " .. tostring(r.out))
end
write(root .. "/boggart.tests.lua", [[
project "p" {}
build "once" { cmd = "echo x >> builds" }
suite "unit"  { adapter = "tap", cmd = { "sh", "unit.sh" }, needs = { "once" } }
suite "guard" { adapter = "tap", cmd = { "sh", "guard.sh" }, expect = "fail" }
suite "solo"  { adapter = "exit", cmd = { "sh", "solo.sh" }, labels = { "solo" } }
profile "both" { labels = { "none" } }
]])
write(root .. "/unit.sh", "cat out; exit $(cat code)\n")
write(root .. "/guard.sh", "echo 'not ok 1 - g'; echo 1..1; exit 1\n")
write(root .. "/solo.sh", "exit 0\n")
local function unit(a, b)
  write(root .. "/out", string.format("%s 1 - a\n%s 2 - b\n1..2\n", a and "ok" or "not ok", b and "ok" or "not ok"))
  write(root .. "/code", (a and b) and "0" or "1")
end
unit(true, false)
sh("git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm x")

local RUN = { base = base .. "/runs", disk_floor = 0, history = false, evidence = false }
local function run(suites, mode)
  local p = assert(testrun.plan(assert(testrun.load(root)), { suites = suites or { "unit" } }))
  local o = { mode = mode or "gate" }
  for k, v in pairs(RUN) do o[k] = v end
  local v = testrun.test(p, o)
  local okv, why = testrun.validate(v)
  ok(okv, "the verdict validates: " .. json.encode(why or json.null))
  return v
end
local function boggart(...) return cli.main({ "--root", root, ... }, { run_opts = RUN }) end
local function said(s, x) return tostring(s):find(x, 1, true) ~= nil end
local function status(v) return v.status .. " " .. json.encode(v.reasons) end

-- ---- 1. a proposal does nothing ---------------------------------------------------------------
local plan = assert(testrun.plan(assert(testrun.load(root)), {}))
local GOOD = { test = "unit::b", owner = "sam", ticket = "DEMO-1", days = 7, reason = "races on slow disks" }
local function with(k, v)
  local e = {}
  for f, x in pairs(GOOD) do e[f] = x end
  e[k] = v
  return e
end
ok(run().status == "fail", "without a quarantine the test gates")
for _, k in ipairs({ "test", "owner", "ticket", "days", "reason" }) do
  local e = with(k, nil)
  e[k] = nil
  ok(quarantine.propose(plan, e) == nil, "refused without " .. k)
end
for _, bad in ipairs({ with("days", 0), with("days", 91), with("days", 1.5), with("owner", "a\nb"), with("test", "unit"),
  with("test", "nope::b") }) do
  ok(quarantine.propose(plan, bad) == nil, "refused: " .. json.encode(bad))
end
local e, err = quarantine.propose(plan, with("test", "guard::g"))
ok(e == nil and said(err, "never quarantined"), "a guard suite's test is refused: " .. tostring(err))

local text = tool.run({ root = root, quarantine = GOOD }, { run_opts = RUN })
local id = tonumber(text:match("^#(%d+) pending"))
ok(id and said(text, "until a person approves it"), "an agent's proposal is pending: " .. text)
local v = run()
ok(v.status == "fail" and #v.quarantined == 0, "and changes nothing: " .. status(v))
ok(quarantine.propose(plan, GOOD) == nil, "one open entry per test")

-- ---- 2. only a person approves -----------------------------------------------------------------
uv.os_setenv("BOGGART_AGENT_SHELL", "1")
local out, code = boggart("--quarantine-approve", tostring(id))
ok(code == 2 and said(out, "a person's to give"), "not from an agent's shell: " .. out)
out, code = boggart("--quarantine", "unit::a", "--owner", "x", "--ticket", "y", "--days", "1", "--why", "z")
ok(code == 0 and said(out, "pending") and said(out, "proposed by agent"), "which can only propose: " .. out)
local other = out:match("^#(%d+)")
uv.os_unsetenv("BOGGART_AGENT_SHELL")
local perm = require("perm")
for _, cmd in ipairs({ "boggart test --quarantine-approve 1", "env -i ./boggart test --quarantine-approve=1" }) do
  ok(perm.decide("bash", { command = cmd }, { mode = "auto", workspace = root, tool_policy = {} }) == "deny", "denied: " .. cmd)
end
ok(run().status == "fail", "still nothing")
out, code = boggart("--quarantine-approve", tostring(id))
ok(code == 0 and said(out, "approved by"), "a person approves it: " .. out)
ok(select(2, boggart("--quarantine-approve", tostring(id))) == 2, "once")

-- ---- 3. approved ---------------------------------------------------------------------------------
v = run()
ok(v.status == "pass" and v.suites[1].rule == "quarantined" and v.suites[1].status == "fail" and v.counts.tests.fail == 1,
  "it runs, is recorded as failed, and does not decide: " .. status(v))
ok(#v.quarantined == 1 and v.quarantined[1].id == id and v.quarantined[1].owner == "sam" and v.quarantined[1].ticket == "DEMO-1"
  and v.quarantined[1].approved_by ~= "" and v.quarantined[1].expires > os.time(), "the verdict names it: " .. json.encode(v.quarantined))
ok(require("tracker_prove").judge("unit::b", v) == "fail", "it proves no criterion")
unit(false, false)
v = run()
ok(v.status == "fail", "another test's failure still decides: " .. status(v))
unit(true, true)
ok(run().suites[1].rule == "pass", "a passing one is a pass")
unit(true, false)
-- the entry is the repository's: another checkout has it too
sh("git worktree add -q ../w2 HEAD")
ok(quarantine.active(base .. "/w2").unit.b.id == id, "every checkout sees it")
-- a guard suite that got an entry some other way
bog.db:run("INSERT INTO testrun_quarantine(project,suite,test,owner,ticket,reason,expires,by,at,state) "
  .. "SELECT project,'guard','g',owner,ticket,reason,expires,by,at,state FROM testrun_quarantine WHERE id=?", { id })
v = run({ "guard" })
ok(v.suites[1].rule == "expect_fail_failed" and #v.quarantined == 0, "an entry for a guard suite is ignored: " .. status(v))
-- the only test there is
e = assert(quarantine.propose(plan, with("test", "solo::solo")))
assert(quarantine.approve(plan, e.id, "sam"))
write(root .. "/solo.sh", "exit 1\n")
v = run({ "solo" })
ok(v.status == "inconclusive" and said(json.encode(v.reasons), "only quarantined tests ran"), "alone it proves nothing: " .. status(v))
v = run({ "solo", "unit" })
ok(v.status == "pass", "beside a suite that passed it does not decide: " .. status(v))

-- ---- 4. it ends ------------------------------------------------------------------------------------
bog.db:run("UPDATE testrun_quarantine SET expires=? WHERE id=?", { os.time() - 1, id })
v = run()
ok(v.status == "fail" and #v.quarantined == 0, "an expired quarantine gates again: " .. status(v))
out = boggart("--quarantine-list")
ok(said(out, "#" .. id .. " expired unit::b") and said(out, "#" .. other .. " pending unit::a"), "the list says so: " .. out)
e = assert(quarantine.propose(plan, GOOD))
assert(quarantine.approve(plan, e.id, "sam"))
ok(run().status == "pass", "a new one after it")
out, code = boggart("--quarantine-end", tostring(e.id))
ok(code == 0 and run().status == "fail", "and a person ends it early: " .. out)

-- a flake in quarantine is not held against the run, one outside it is
local flaky = { status = "pass", code = 0, flaky = true, attempt = 2, counts = { pass = 1, flaky = 1 },
                tests = { { id = "a", status = "pass" }, { id = "b", status = "flaky" } } }
local J = require("testrun.verdict").judge
ok(J({ adapter = "tap" }, flaky, {}).verdict == "inconclusive" and J({ adapter = "tap" }, flaky, { quarantine = { b = {} } }).verdict == "pass"
  and J({ adapter = "tap" }, flaky, { quarantine = { a = {} } }).verdict == "inconclusive", "a quarantined flake")

-- nor does the baseline proof hold it against the run that it passed before
local B = { sha = "0123456789abcdef", suites = { { name = "unit", tests = { { id = "a", status = "fail" }, { id = "b", status = "pass" } } } } }
local now = { { suite = "unit", id = "a", status = "pass" }, { suite = "unit", id = "b", status = "fail" } }
local bj = require("testrun.baseline").judge
ok(#bj(B, { "unit::a" }, now, {}).reasons == 1 and #bj(B, { "unit::a" }, now, { { suite = "unit", test = "b" } }).reasons == 0
  and #bj(B, { "unit::a" }, { { suite = "unit", id = "a", status = "fail" }, now[2] }, { { suite = "unit", test = "a" } }).reasons > 0,
  "a quarantined test that was green at the base")

-- ---- 5. until_fail ------------------------------------------------------------------------------------
write(root .. "/count", "")
write(root .. "/unit.sh", "echo x >> count; echo 'ok 1 - a'; if [ $(wc -l < count) -eq 3 ]; then echo 'not ok 2 - b'; echo 1..2; exit 1; fi\n"
  .. "echo 'ok 2 - b'; echo 1..2\n")
write(root .. "/builds", "")
local function lines(name) local n = 0 for _ in io.lines(root .. "/" .. name) do n = n + 1 end return n end
text = tool.run({ root = root, until_fail = { id = "unit::b", n = 10 } }, { run_opts = RUN })
ok(said(text, "status: fail") and said(text, "failed on attempt 3 of 10") and lines("count") == 3,
  "until_fail stops at the first failure and says which: " .. text)
ok(lines("builds") == 1, "the builds run once")
local log = text:match("log: ([^\n]+)")
ok(log and sys.stat(log) == "file", "the failing run's log is kept")
out, code = boggart("--until-fail", "unit::b", "--times", "4")
ok(code == 0 and said(out, "passed 4 of 4") and lines("count") == 7, "n runs without one: " .. out)
out, code = boggart("--until-fail", "unit::nope", "--times", "4")
ok(code == 2 and said(out, "inconclusive on attempt 1"), "a test that is not there is not a pass: " .. out)
for _, bad in ipairs({ { id = "unit", n = 2 }, { id = "unit::b", n = 0 }, { id = "unit::b", n = 1001 }, { id = "no::b" } }) do
  ok(tool.run({ root = root, until_fail = bad }, { run_opts = RUN }):find("^Error") ~= nil, "refused: " .. json.encode(bad))
end
ok(tool.run({ root = root, until_fail = { id = "unit::b" }, mode = "gate" }, { run_opts = RUN }):find("^Error") ~= nil, "it is not a gate")

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_quarantine: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
