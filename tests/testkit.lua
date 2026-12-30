-- tests/testkit.lua -- bog.test and the `boggart` adapter (lua/testkit.lua,
-- lua/testrun/adapters/boggart.lua, docs/testrun.md "bog.test").
--
--   * checks, fixtures, tags, pending and skipped cases, and what finish() returns;
--   * a case that waits for a timer completes; one that never comes back fails, by name, when
--     the time of its size class is up;
--   * insulate puts back a changed global and a module; a seed gives one order;
--   * through the runner: a file that fails on purpose passes a suite with expect = "fail"
--     and no other, and files with and without bog.test are read.
-- It does not use the kit to judge the kit.
-- Run: boggart --eval tests/testkit.lua (from the source root)
local testkit, uv, util, json = require("testkit"), require("uv"), require("util"), require("json")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, x) return tostring(s):find(x, 1, true) ~= nil end
local said
-- kit(function(t) ... end, opts) -> finish()'s code, results by name, in order
local function kit(declare, opts)
  local t = testkit.new()
  declare(t)
  said = {}
  local o = { out = function(s) said[#said + 1] = s end, report = "", size = "small", tags = opts and opts.tags or {} }
  for k, v in pairs(opts or {}) do o[k] = v end
  if not (opts and opts.tags) then o.tags = nil end
  local code, list = t.finish(o)
  said = table.concat(said)
  local by = {}
  for _, r in ipairs(list) do by[r.id] = r end
  return code, by, list
end
uv.os_unsetenv("TEST_RANDOM_SEED")
uv.os_unsetenv("TESTKIT_TAGS")
uv.os_unsetenv("TEST_TIMEOUT")
uv.os_unsetenv("TEST_ENDS_NS")

-- ---- 1. checks ---------------------------------------------------------------------------------
local loop = {}
loop.me = loop
local code, by = kit(function(t)
  t.it("equal", function()
    t.eq({ 1, { x = { "a" } } }, { 1, { x = { "a" } } })
    t.eq(0 / 0, 0 / 0)
    t.eq(loop, { me = loop })
    t.neq({ 1 }, { 1, 2 })
    t.neq({ a = 1 }, {})
    t.ok(t.raises(function() error("a bad thing", 0) end, "bad") == "a bad thing")
    t.raises(function() error({ code = "gone" }) end, 'code = "gone"')
  end)
  t.it("eq", function() t.eq({ b = 1, a = { "x\ny" } }, { b = 2 }, "a table") end)
  t.it("neq", function() t.neq("x", "x") end)
  t.it("ok", function() t.ok(nil, "a thing") end)
  t.it("raises nothing", function() t.raises(function() end) end)
  t.it("raises another", function() t.raises(function() error("this") end, "that") end)
  t.it("an error of its own", function() local x = nil; return x.y end)
  t.it("a table raised", function() error({ code = 7 }) end)
end)
ok(code == 1 and by.equal.status == "pass", "what is equal is: " .. tostring(by.equal.message))
for name, want in pairs({
  eq = 'a table: got { a = { "x\\ny" }, b = 1 }, want { b = 2 }', neq = 'got "x" again', ok = "a thing: got nil",
  ["raises nothing"] = "nothing was raised", ["raises another"] = 'without "that"',
  ["an error of its own"] = "attempt to index a nil value", ["a table raised"] = "{ code = 7 }",
}) do
  ok(by[name].status == "fail" and has(by[name].message, want), name .. " fails and says: " .. by[name].message)
end
ok(by.eq.message:match("^[^\n]*testkit%.lua:%d+: a table"), "with the line of the check: " .. by.eq.message:match("^[^\n]*"))
ok(has(said, "FAIL: ok: ") and has(said, "1 passed, 7 failed, 0 skipped"), "and the text has them all")

-- ---- 2. blocks, fixtures, skips, codes -----------------------------------------------------------
local log = {}
local function note(x) return function() log[#log + 1] = x end end
local kept
code, by = kit(function(t)
  t.describe("outer", function()
    t.before_each(note("b1"))
    t.after_each(note("a1"))
    t.describe("inner", function()
      t.before_each(note("b2"))
      t.after_each(note("a2"))
      t.it("fails", function() log[#log + 1] = "it"; kept = t.tmpdir(); util.write_file(kept .. "/x", "1"); error("no") end)
      t.pending("later", "not written")
    end)
    t.it("skips", function() t.skip("no network") end)
  end)
  t.describe("broken", function() error("half a block") end)
end)
ok(table.concat(log, " ") == "b1 b2 it a2 a1 b1 a1", "fixtures run outside in and back out, after a failure too: " .. table.concat(log, " "))
ok(kept and not sys.stat(kept), "a case's directory goes with it")
ok(by["outer: inner: later"].status == "skip" and by["outer: inner: later"].message == "not written", "pending is a skip with its reason")
ok(by["outer: skips"].status == "skip" and by["outer: skips"].message == "no network", "so is skip()")
ok(has(by["broken: (the block itself)"].message, "half a block"), "a block that does not load is a failure")
local two = testkit.new()
two.it("same", note(""))
ok(not pcall(two.it, "same", note("")), "two cases with one name are an error")
ok(kit(function(t) t.it("a", note("")) t.pending("b") end) == 0, "0: all passed")
ok(kit(function(t) t.pending("b") end) == 77, "77: none ran")
ok(kit(function() end) == 1, "1: there is nothing here")
code, by = kit(function(t)
  t.it("fast #quick", note(""))
  t.describe("block #slow", function() t.it("one", note("")) end)
  t.it("untagged", note(""))
end, { tags = { "slow" } })
ok(code == 0 and next(by) == "block #slow: one" and next(by, "block #slow: one") == nil, "a tag on a block selects its cases")
ok(kit(function(t) t.it("a", note("")) end, { tags = { "none" } }) == 77, "a tag nothing has: none ran")

-- ---- 3. waiting ------------------------------------------------------------------------------------
code, by = kit(function(t)
  t.it("a timer", function()
    local timer = uv.new_timer()
    uv.update_time()
    local got = t.await(function(done) uv.timer_start(timer, 40, 0, function() done("rang") end) end)
    uv.close(timer)
    t.eq(got, "rang")
  end)
  t.it("a child", function()
    require("proc").sleep(0.01)
    t.eq(require("proc").run{ argv = { uv.exepath(), "--version" }, timeout_s = 60 }.code, 0)
  end)
end)
ok(code == 0 and by["a timer"].ms >= 35, "a case that waits completes: " .. said)
local sizes = require("testrun.dsl").SIZES
local small = sizes.small
sizes.small = 0.6
code, by = kit(function(t)
  t.after_each(note(""))
  t.it("hangs", function() t.await(function() end) end)
  t.it("spins politely", function() while true do coroutine.yield() end end)
end)
sizes.small = small
ok(code == 1 and has(by.hangs.message, "timed out after 0.") and has(by.hangs.message, "'await'"), "one that never comes back is named at its size's limit, with where it waits: " .. by.hangs.message)
ok(has(by["spins politely"].message, "not run: the file's 0.6 s were over"), "and the rest of the file is not run: " .. by["spins politely"].message)
uv.os_setenv("TEST_TIMEOUT", "20")
uv.os_setenv("TEST_ENDS_NS", tostring(uv.hrtime() + 3000000000)) -- 17 of the 20 seconds went on starting
code, by = kit(function(t) t.it("hangs", function() t.await(function() end) end) end)
uv.os_unsetenv("TEST_TIMEOUT"); uv.os_unsetenv("TEST_ENDS_NS")
ok(code == 1 and has(by.hangs.message, "timed out after ") and tonumber(by.hangs.message:match("timed out after ([%d.]+)")) <= 1, "a program that started late names it before the runner stops it: " .. tostring(by.hangs.message))

-- ---- 4. insulate, order -------------------------------------------------------------------------------
rawset(_G, "TESTKIT_G", "before")
local before = package.loaded["testrun.junit"]
code, by = kit(function(t)
  t.insulate("changes", function()
    rawset(_G, "TESTKIT_IN_BLOCK", 1)
    t.it("a global", function()
      TESTKIT_G = "changed"
      rawset(_G, "TESTKIT_NEW", 1)
      package.loaded["testrun.junit"] = { fake = true }
      package.loaded["testkit.made_up"] = true
      t.ok(require("testrun.junit").fake)
    end)
    t.it("nothing the other sees", function()
      t.eq({ TESTKIT_G, rawget(_G, "TESTKIT_NEW") }, { "before" })
      t.ok(not package.loaded["testkit.made_up"])
    end)
  end)
end)
ok(code == 0, "a case sees none of another's changes: " .. said)
ok(rawget(_G, "TESTKIT_G") == "before" and rawget(_G, "TESTKIT_NEW") == nil and rawget(_G, "TESTKIT_IN_BLOCK") == nil
  and package.loaded["testrun.junit"] == before and package.loaded["testkit.made_up"] == nil, "globals and modules are as they were")
rawset(_G, "TESTKIT_G", nil)
local function order(seed)
  local _, _, list = kit(function(t) for i = 1, 20 do t.it("c" .. i, note("")) end end, { seed = seed })
  local out = {}
  for i, r in ipairs(list) do out[i] = r.id end
  return table.concat(out, " ")
end
ok(order(7) == order(7) and order(7) ~= order(8) and #order(8) == #order(7), "one seed is one order of 20, another another")
ok(order():match("^c1 c2 c3 .* c20$"), "without a seed cases run as declared")

-- ---- 5. through the runner ------------------------------------------------------------------------------
if sys.caps().shell_kind ~= "cmd" then
  uv.os_unsetenv("BOGGART_RUN_MARKER")
  local testrun = require("testrun")
  local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_testkit_" .. tostring(uv.hrtime())
  local root = uv.cwd()
  local function run(src, opts)
    local o = { base = base, disk_floor = 0, evidence = false, history = false, cache = false }
    for k, v in pairs(opts or {}) do o[k] = v end
    local v = testrun.test(assert(testrun.plan(assert(testrun.load_source(src, { root = root })))), o)
    return v, v.suites[1], json.encode(v.reasons)
  end
  local FAILS = 'suite "k" { adapter = "boggart", files = "tests/fixtures/testkit/fails.lua"%s }'
  local v, s, why = run(FAILS:format(', expect = "fail"'))
  ok(v.status == "pass" and v.counts.tests.fail == 1 and v.counts.tests.pass == 1, 'a file that fails on purpose passes with expect = "fail": ' .. v.status .. " " .. why)
  v, s, why = run(FAILS:format(""))
  ok(v.status == "fail" and s.trust == "parsed", "and fails without: " .. why)
  local t = {}
  for _, x in ipairs(v.tests) do t[x.id] = x end
  local bad = t["tests/fixtures/testkit/fails.lua::a file: fails on purpose"]
  ok(bad and bad.status == "fail" and has(bad.message, "a sum: got 2, want 3"), "the verdict has the case and why: " .. json.encode(bad or v.tests))
  v, s, why = run('suite "k" { adapter = "boggart", files = "tests/fixtures/testkit/hangs.lua", size = "small" }', { timeout_mult = 0.25 })
  ok(v.status == "fail" and has(json.encode(v.tests), "waits for ever") and has(json.encode(v.tests), "timed out after"),
    "a case that hangs is named before the suite's time is up: " .. why .. json.encode(v.tests))
  v, s, why = run('suite "k" { adapter = "boggart", files = { "tests/fixtures/testkit/pl*.lua" } }')
  ok(v.status == "pass" and s.trust == "exit_only" and v.tests[1].id == "tests/fixtures/testkit/plain.lua::(exit code)", "a file without bog.test is its exit code: " .. why)
  v, s, why = run('suite "k" { adapter = "boggart", files = "tests/fixtures/testkit/forgets.lua" }')
  ok(v.status == "fail" and has(json.encode(v.tests), "reached"), "cases nobody ran are run: " .. why)
  v, s, why = run('suite "k" { adapter = "boggart", files = "tests/fixtures/testkit/f*.lua", args = { "#none" } }')
  ok(v.status ~= "pass" and s.status == "no_tests", "a tag no case has is not a pass: " .. s.status .. why)
  v, s, why = run('suite "k" { adapter = "boggart", files = "tests/fixtures/testkit/f*.lua", args = { "#quick" } }')
  ok(#v.tests == 1 and has(v.tests[1].id, "forgets.lua::is run all the same"), "a tag picks its cases over all files: " .. json.encode(v.tests))
  for name, src in pairs({
    ["no file is called"] = 'files = { "tests/fixtures/testkit/plain.lua", "tests/nope*.lua" }',
    ["names no files"] = 'files = {}',
    ["is not a #tag"] = 'files = "tests/fixtures/testkit/plain.lua", args = { "-x" }',
    ["cmd is the program alone"] = 'files = "tests/fixtures/testkit/plain.lua", cmd = { "boggart", "--eval" }',
  }) do
    v, s, why = run('suite "k" { adapter = "boggart", ' .. src .. " }")
    ok(v.status ~= "pass" and has(why .. json.encode(s), name), name .. ": " .. why)
  end
  pcall(require("testrun.env").rmrun, base)
end

io.write(string.format("testkit: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
