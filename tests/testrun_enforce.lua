-- tests/testrun_enforce.lua -- no manifest field is accepted and then ignored
-- (BTEST-30).
--
-- Every field a boggart.tests.lua may set is either acted on by the plan,
-- scheduler or verdict, or named in the verdict's `unenforced` list with the
-- reason it was not applied. Pinned here:
--   * testrun.dsl.ENFORCEMENT has an entry for every field in dsl.FIELDS, and
--     the verb table in docs/testrun.md lists exactly those fields;
--   * retries: a suite that fails and then passes is run again in a dir of its
--     own, marked flaky, and judged by the profile's `flaky` (by default
--     inconclusive in gate mode and only reported in loop mode, fail when it
--     says so), never counted as a pass; retries run out is a fail; the profile's
--     retries win over the suite's; expect = "fail" is never retried;
--   * shuffle: a seeded permutation, the same for the same seed, recorded in
--     the verdict's selection.order;
--   * select = "affected", files and, in a profile that confines
--     nothing, network = "none" and outputs are stamped unenforced; locks and
--     network = "any" are not.
-- POSIX only (sh): Windows skips.
-- Run: boggart --eval tests/testrun_enforce.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_enforce: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local testrun = require("testrun")
local dsl = require("testrun.dsl")
local sched = require("testrun.sched")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local base = sys.tmpdir() .. "/bog_trenf_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base))
local runs = base .. "/runs"

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local seq = 0
-- A fresh project dir per case, so attempt counters never leak between cases.
local function plan_of(src, opts)
  seq = seq + 1
  local proj = base .. "/proj" .. seq
  assert(sys.mkdir_p(proj))
  local m, err = testrun.load_source(src, { root = proj })
  assert(m, "manifest: " .. tostring(err))
  local p, perr = testrun.plan(m, opts)
  assert(p, "plan: " .. tostring(perr))
  return p, proj
end

local V = { literals = {}, sha = false }
local function run(p, id, extra)
  local o = { base = runs, run_id = id, seed = 7 }
  for k, v in pairs(extra or {}) do o[k] = v end
  local res = testrun.run(p, o)
  return res, testrun.verdict(p, res, V)
end

local function suite_of(t, name)
  for _, s in ipairs(t.suites or {}) do if s.name == name then return s end end
end

local function unenforced(v, decl, name, field)
  for _, u in ipairs(v.unenforced or {}) do
    if u.decl == decl and u.name == name and u.field == field then return u end
  end
end

-- Passes from its Nth run on, counting runs in a file under the project root.
local function flaky_cmd(n)
  return string.format('"n=$(cat ${root}/count 2>/dev/null || echo 0); n=$((n+1)); echo $n > ${root}/count; '
    .. '[ $n -ge %d ]"', n)
end

-- ---- 1. every field has a rule, and the docs list the same fields ------------------------

for kind, fields in pairs(dsl.FIELDS) do
  for f in pairs(fields) do
    local e = dsl.ENFORCEMENT[kind] and dsl.ENFORCEMENT[kind][f]
    ok(e == true or type(e) == "function", string.format("%s.%s has an enforcement rule", kind, f))
  end
end
for kind, fields in pairs(dsl.ENFORCEMENT) do
  for f in pairs(fields) do
    ok(dsl.FIELDS[kind] and dsl.FIELDS[kind][f], string.format("enforcement rule %s.%s names a real field", kind, f))
  end
end

do
  local doc = assert(read("docs/testrun.md"), "run from the source root")
  for _, kind in ipairs({ "project", "build", "suite", "profile" }) do
    local row = doc:match("\n| `" .. kind .. ' "<name>" {...}` | ([^\n]*) |\n')
    ok(row ~= nil, "docs/testrun.md has a verb row for " .. kind)
    local listed = {}
    for f in (row or ""):gmatch("`([%w_]+)`") do
      if dsl.FIELDS[kind][f] then listed[f] = true end
    end
    for f in pairs(dsl.FIELDS[kind]) do
      ok(listed[f], string.format("docs list %s.%s", kind, f))
    end
  end
end

-- ---- 2. retries and flaky --------------------------------------------------------------

do -- fails once, passes on the retry: flaky, inconclusive by default in a gate
  local p = plan_of('suite "f" { adapter = "exit", cmd = ' .. flaky_cmd(2) .. ', retries = 2 }')
  local res, v = run(p, "flaky-default", { mode = "gate" })
  local r = suite_of(res, "f")
  ok(r.status == "pass" and r.flaky == true, "flaky: the retry passed and the step is marked flaky")
  ok(#(r.attempts or {}) == 1 and r.attempts[1].status == "fail", "flaky: the failed attempt is kept")
  ok(r.attempts and r.attempts[1].dir ~= r.dir, "flaky: each attempt has its own dir")
  ok(r.attempts and read(r.attempts[1].log) ~= nil, "flaky: the failed attempt's log is kept")
  local e = suite_of(v, "f")
  ok(e.rule == "flaky" and e.verdict == "inconclusive", "flaky: inconclusive by default, got " .. tostring(e.verdict))
  ok(e.attempts == 2 and e.flaky == true, "flaky: the verdict records two attempts")
  ok(v.status == "inconclusive" and v.exit_code == 2, "flaky: the gate run is inconclusive, exit 2, never a pass")
  ok(testrun.validate(v), "flaky verdict validates")
  ok(v.counts.suites.pass == 0 and v.counts.tests.pass == 0 and v.counts.tests.flaky == 1,
    "flaky: not counted in counts.pass (suites or tests)")
  ok(e.flaky_level == "suite", "flaky: an adapter that cannot select one test stamps suite-level")
end

do -- the same flake in loop mode is reported and lets the run by
  local p = plan_of('suite "f" { adapter = "exit", cmd = ' .. flaky_cmd(2) .. ', retries = 2 }')
  local _, v = run(p, "flaky-loop")
  ok(v.status == "pass" and v.exit_code == 0, "loop: a flake exits 0, got " .. tostring(v.exit_code))
  ok(tostring(v.reasons[1]):find("flaky", 1, true) ~= nil, "loop: the flake is named: " .. tostring(v.reasons[1]))
  ok(v.counts.suites.pass == 0 and v.counts.suites.flaky == 1 and v.counts.tests.pass == 0 and v.counts.tests.flaky == 1,
    "loop: a flake is not counted in counts.pass")
  ok(testrun.validate(v), "loop flaky verdict validates")
  local x = require("testrun.report").junit(v)
  ok(x:find("<error message=\"flaky", 1, true) ~= nil, "merged.junit.xml does not show the flake green")
  local pr = require("tracker_prove").judge("f::f", v)
  ok(pr == "inconclusive", "a criterion is not proven by a flaky test, got " .. tostring(pr))

  local p2 = plan_of('suite "f" { adapter = "exit", cmd = ' .. flaky_cmd(2) .. ', retries = 1 }\n'
    .. 'profile "strict" { flaky = "inconclusive" }', { profile = "strict" })
  local _, v2 = run(p2, "flaky-loop-strict")
  ok(v2.status == "inconclusive", "loop: a profile that names flaky decides")
end

-- ---- 2b. the ratchet and the flake history, from the run store ---------------------------

if bog and bog.db then
  local tap = 'suite "t" { adapter = "tap", cmd = { "sh", "-c", "cat ${root}/out.tap" } }'
  local p, proj = plan_of(tap)
  local function put(n)
    local f = assert(io.open(proj .. "/out.tap", "w"))
    f:write("1..", n, "\n")
    for i = 1, n do f:write("ok ", i, " case_", i, "\n") end
    f:close()
  end
  local n = 0
  local function go(extra)
    n = n + 1
    local o = { base = runs, run_id = "ratchet-" .. n, evidence = false, literals = {} }
    for k, v in pairs(extra or {}) do o[k] = v end
    return testrun.test(p, o)
  end
  put(3)
  local v, info = go()
  ok(v.status == "pass" and info.history_error == nil, "ratchet: first run green: " .. tostring(info.history_error))
  put(2)
  v = go()
  ok(v.status == "inconclusive" and v.exit_code == 2 and v.suites[1].rule == "ratchet",
    "ratchet: a test deleted after a green run is inconclusive, got " .. tostring(v.status))
  ok(tostring(v.reasons[1]):find("collected count dropped", 1, true) ~= nil,
    "ratchet: the reason says the collected count dropped: " .. tostring(v.reasons[1]))
  v = go()
  ok(v.status == "inconclusive", "ratchet: running again does not lower the mark")
  v = go({ accept_drop = true })
  ok(v.status == "pass", "accept_drop: the drop is intended")
  v = go()
  ok(v.status == "pass", "accept_drop: the new count is the mark")
  put(4)
  ok(go().status == "pass", "ratchet: more tests are fine")
  put(3)
  ok(go().status == "inconclusive", "ratchet: and raise the mark")

  -- a branch from before the tests were added is not blamed for lacking them
  local proc = require("proc")
  local repo = base .. "/repo"
  local function sh(cmd)
    local r = proc.run{ argv = { "sh", "-c", cmd }, cwd = base, timeout_s = 60 }
    assert(r.code == 0, cmd .. ": " .. tostring(r.out))
  end
  local cfg = "-c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false"
  sh("git init -q repo && cd repo && printf '1..1\nok 1 a\n' > out.tap && git add . && git " .. cfg .. " commit -qm one"
    .. " && git worktree add -q ../old HEAD && printf '1..2\nok 1 a\nok 2 b\n' > out.tap && git " .. cfg .. " commit -qam two"
    .. " && git worktree add -q ../new HEAD")
  local function at(root)
    n = n + 1
    local m = assert(testrun.load_source(tap, { root = root }))
    return testrun.test(assert(testrun.plan(m)), { base = runs, run_id = "ratchet-" .. n, evidence = false, literals = {} })
  end
  ok(at(repo).status == "pass", "ratchet: green at the newer commit")
  ok(at(base .. "/old").status == "pass", "ratchet: a checkout without that commit is not held to it")
  sh("printf '1..1\nok 1 a\n' > new/out.tap")
  ok(at(base .. "/new").status == "inconclusive", "ratchet: another worktree that contains it is")

  -- flakes are remembered
  local fp = plan_of('suite "f" { adapter = "exit", cmd = ' .. flaky_cmd(2) .. ', retries = 1 }')
  local fv = testrun.test(fp, { base = runs, run_id = "flake-1", evidence = false, literals = {} })
  ok(fv.suites[1].rule == "flaky", "flake history: the first flake")
  sh("printf 0 > '" .. fp.root .. "/count'")
  fv = testrun.test(fp, { base = runs, run_id = "flake-2", evidence = false, literals = {} })
  ok(tostring(fv.reasons[1]):find("flaky in 1 earlier run", 1, true) ~= nil,
    "flake history: the next run says it flaked before: " .. tostring(fv.reasons[1]))
else
  ok(false, "no store open: the ratchet cases did not run")
end

do -- the profile says a flake is a fail
  local p = plan_of('suite "f" { adapter = "exit", cmd = ' .. flaky_cmd(2) .. ', retries = 1 }\n'
    .. 'profile "gate" { flaky = "fail" }', { profile = "gate" })
  local _, v = run(p, "flaky-fail")
  local e = suite_of(v, "f")
  ok(e.rule == "flaky" and e.verdict == "fail", "flaky = fail: a flake fails the suite")
  ok(v.status == "fail", "flaky = fail: the run fails")
end

do -- retries run out
  local p = plan_of('suite "f" { adapter = "exit", cmd = { "false" }, retries = 2 }')
  local res, v = run(p, "retries-out")
  local r = suite_of(res, "f")
  ok(r.status == "fail" and #(r.attempts or {}) == 2 and not r.flaky, "retries = 2: three attempts, still fail")
  ok(suite_of(v, "f").verdict == "fail" and suite_of(v, "f").attempts == 3, "retries out: verdict fail, 3 attempts")
end

do -- the profile's retries win over the suite's
  local p = plan_of('suite "f" { adapter = "exit", cmd = ' .. flaky_cmd(2) .. ', retries = 2 }\n'
    .. 'profile "quick" { retries = 0 }', { profile = "quick" })
  local res = run(p, "profile-retries")
  local r = suite_of(res, "f")
  ok(r.status == "fail" and r.attempts == nil, "profile retries = 0: no retry")
  ok(sched.retries_for(p, { retries = 5 }) == 0, "retries_for: profile over suite")
  ok(sched.retries_for({}, { retries = 3 }) == 3 and sched.retries_for({}, {}) == 0, "retries_for: suite, else 0")
end

do -- a suite that is meant to fail is not retried
  local p = plan_of('suite "g" { adapter = "exit", cmd = { "false" }, retries = 2, expect = "fail" }')
  local res, v = run(p, "expect-fail")
  ok(suite_of(res, "g").attempts == nil, "expect = fail: not retried")
  ok(suite_of(v, "g").verdict == "pass", "expect = fail: its failure is the pass")
end

-- ---- 3. shuffle ------------------------------------------------------------------------

do
  local list = {}
  for i = 1, 8 do list[i] = i end
  local a, b = sched.shuffled(list, 42), sched.shuffled(list, 42)
  ok(table.concat(a, ",") == table.concat(b, ","), "shuffled: the same seed gives the same order")
  local seen = {}
  for _, x in ipairs(a) do seen[x] = true end
  local all = #a == 8
  for i = 1, 8 do all = all and seen[i] end
  ok(all, "shuffled: a permutation")
  local differs = false
  for s = 1, 20 do
    if table.concat(sched.shuffled(list, s), ",") ~= "1,2,3,4,5,6,7,8" then differs = true end
  end
  ok(differs, "shuffled: some seed changes the order")
  ok(table.concat(list, ",") == "1,2,3,4,5,6,7,8", "shuffled: the input is left alone")

  local src = {}
  for i = 1, 6 do src[#src + 1] = string.format('suite "s%d" { adapter = "exit", cmd = { "true" } }', i) end
  src[#src + 1] = 'profile "mix" { shuffle = true }'
  local p = plan_of(table.concat(src, "\n"), { profile = "mix" })
  local res, v = run(p, "shuffle")
  ok(type(res.order) == "table" and #res.order == 6, "shuffle: the run records the order suites started in")
  local want = {}
  for i, s in ipairs(sched.shuffled(p.suites, 7)) do want[i] = s.name end
  ok(table.concat(res.order or {}, ",") == table.concat(want, ","), "shuffle: the order follows the seed")
  ok(v.selection.order and #v.selection.order == 6, "shuffle: the verdict carries selection.order")
  ok(v.status == "pass" and testrun.validate(v), "shuffle: the run passes and validates")

  local p2 = plan_of(table.concat(src, "\n", 1, 6))
  local res2 = run(p2, "noshuffle")
  ok(res2.order == nil, "no shuffle: no order recorded, declaration order is used")
end

-- ---- 4. stamped, not silently ignored ----------------------------------------------------

do
  local p = plan_of([[
project "demo" { protect = { "tests/**" }, env_allow = { "LANG" } }
build "b" { cmd = { "true" }, inputs = { "src/**" }, outputs = { "out/" } }
suite "closed" { adapter = "exit", cmd = { "true" }, network = "none", needs = { "b" }, files = { "x.lua" } }
suite "open" { adapter = "exit", cmd = { "true" }, network = "any", locks = { "port:5432" } }
profile "gate" { select = "affected", sandbox = "none" }
]], { profile = "gate" })
  local _, v = run(p, "stamped")
  local u = unenforced(v, "suite", "closed", "network")
  ok(u and u.value == "none" and tostring(u.reason):find("network", 1, true),
    "network = none is stamped unenforced with a reason")
  ok(v.network_enforced == false, "network = none: network_enforced stays false")
  ok(unenforced(v, "suite", "open", "network") == nil, "network = any is not stamped")
  ok(unenforced(v, "suite", "open", "locks") == nil, "locks are enforced, not stamped")
  ok(unenforced(v, "suite", "closed", "files") ~= nil, "files without inputs is stamped (tests/testrun_matrix.lua)")
  ok(unenforced(v, "profile", "gate", "select") ~= nil, "select = affected is stamped when nothing narrowed the run")
  ok(unenforced(v, "profile", "gate", "sandbox") == nil and v.sandbox == "none",
    "sandbox = none is what ran, and the record says so")
  ok(unenforced(v, "build", "b", "outputs") ~= nil, "outputs nothing was held to are stamped")
  ok(unenforced(v, "project", "demo", "protect") == nil, "protect is enforced (tests/testrun_protect.lua)")
  ok(unenforced(v, "project", "demo", "env_allow") == nil, "env_allow is enforced")
  ok(unenforced(v, "build", "b", "inputs") == nil, "build inputs are read (tests/testrun_cache.lua)")
  ok(v.status == "pass", "stamping does not change the status")
  ok(testrun.validate(v), "stamped verdict validates")

  local p2 = plan_of('suite "s" { adapter = "exit", cmd = { "true" } }')
  local _, v2 = run(p2, "plain")
  ok(#v2.unenforced == 0, "a manifest using only enforced fields has nothing stamped")
end

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_enforce: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
