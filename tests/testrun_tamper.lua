-- tests/testrun_tamper.lua -- a test made easier is flagged and cleared by
-- somebody else (BTEST-23, lua/testrun/tamper.lua).
--
--   * a deleted test, a new skip marker, fewer assertions, a lowered min_tests, a removed
--     suite or gate label, edited test configuration: a flag, review=true, inconclusive;
--   * an edit that keeps every test, marker and assertion: no flag;
--   * loop mode names the flags and does not block;
--   * a judge or a person clears exactly the flagged content, and the verdict says who;
--     a refusal, no judge, an unsure judge or a diff too long clears nothing;
--   * telemetry counts what was flagged and what was cleared.
-- Run: boggart --eval tests/testrun_tamper.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_tamper: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local proc, testrun, json, uv = require("proc"), require("testrun"), require("json"), require("uv")
local protect, tamper, judge = require("testrun.protect"), require("testrun.tamper"), require("judge")
-- a person's shell, even when an agent runs this suite
for _, name in ipairs{ "BOGGART_AGENT_SHELL", "BOGGART_AGENT_ID" } do uv.os_unsetenv(name) end
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

-- No model is ever reached: the judge's chat answers here.
local asked, answer, shown = 0, nil, nil
judge.set_backend("chat")
judge.chat_impl = function(_, user)
  asked = asked + 1
  shown = user
  if not answer then error("no model in this test") end
  return json.encode({ tests = answer })
end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trtam_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
local function write(path, s)
  assert(sys.mkdir_p((path:match("^(.*)/"))))
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end
local function sh(dir, cmd)
  local r = proc.run{ argv = { "sh", "-c", cmd }, cwd = dir, timeout_s = 60 }
  assert(r.code == 0, cmd .. ": " .. tostring(r.out))
end
local PY = [[
import pytest

def helper(x):
    assert x

class TestC:
    def test_m(self):
        assert 1 == 1

def test_a():
    x = 1
    assert x
    assert x == 1

@pytest.mark.parametrize("v", [1, 2])
def test_b(v):
    with pytest.raises(ZeroDivisionError):
        v / 0
]]
local MANIFEST = [[
project "p" {}
suite "unit" { adapter = "exit", cmd = { "true" }, labels = { "gate", "fast" }, min_tests = 0 }
suite "more" { adapter = "exit", cmd = { "true" }, labels = { "gate" } }
profile "gate" { labels = { "gate" } }
]]
-- The store may hold what an earlier run of this suite left: a task name that
-- run did not have, and counts from here.
local n, TASK, before = 0, "TT" .. base:match("%d+_%d+$") .. "-", require("telemetry").tamper_stats()
-- project(files) -> root, its start recorded under a task of its own
local function project(files)
  n = n + 1
  local root = base .. "/p" .. n
  write(root .. "/boggart.tests.lua", MANIFEST)
  for path, s in pairs(files or {}) do write(root .. "/" .. path, s) end
  sh(root, "git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm x")
  assert(protect.begin(root, { task = TASK .. n }))
  return root
end
local function run(root, opts)
  local o = { mode = "gate", base = base .. "/runs", disk_floor = 0, history = false }
  for k, v in pairs(opts or {}) do o[k] = v end
  local v = testrun.test(assert(testrun.plan(assert(testrun.load(root)))), o)
  local okv, why = testrun.validate(v)
  ok(okv, "the verdict validates: " .. tostring(why))
  return v
end
local PROTECT = MANIFEST:gsub("project \"p\" {}", 'project "p" { protect = { "tests/**" } }')
local function flagged(v, want, what)
  ok(v.status == "inconclusive" and v.exit_code == 2 and v.review == true and json.encode(v.tamper) == json.encode(want),
    what .. ": " .. v.status .. " " .. json.encode(v.tamper) .. " " .. json.encode(v.reasons))
end
local function clean(v, what)
  ok(v.status == "pass" and v.review == false and type(v.tamper) == "table" and #v.tamper == 0,
    what .. ": " .. v.status .. " " .. json.encode(v.tamper) .. " " .. json.encode(v.reasons))
end
local function edit(s, from, to)
  local i, j = s:find(from, 1, true)
  assert(i, from)
  return s:sub(1, i - 1) .. to .. s:sub(j + 1)
end

-- ---- 1. python tests -----------------------------------------------------------------------
do
  local T = "/tests/test_a.py"
  local root = project{ ["boggart.tests.lua"] = PROTECT, ["tests/test_a.py"] = PY }
  clean(run(root), "nothing changed")
  write(root .. T, edit(PY, "def test_a():\n    x = 1\n    assert x\n    assert x == 1\n", ""))
  local v = run(root)
  flagged(v, { "deleted:tests/test_a.py::test_a" }, "a deleted test")
  v = run(root, { mode = "loop" })
  ok(v.status == "pass" and v.review == false and #v.tamper == 1, "loop mode names it and does not block")
  write(root .. T, edit(PY, "def test_m", "def test_other"))
  flagged(run(root), { "deleted:tests/test_a.py::TestC::test_m" }, "a renamed test")
  write(root .. T, edit(PY, "def test_a():", "@pytest.mark.skip\ndef test_a():"))
  flagged(run(root), { "skip:tests/test_a.py::test_a" }, "a skip marker on a test")
  write(root .. T, edit(PY, "    x = 1\n", "    pytest.skip('later')\n"))
  flagged(run(root), { "skip:tests/test_a.py::test_a" }, "a skip in its body")
  write(root .. T, edit(PY, "import pytest\n", "import pytest\npytestmark = pytest.mark.xfail\n"))
  flagged(run(root), { "skip:tests/test_a.py" }, "a whole file")
  write(root .. T, edit(PY, "class TestC", "@pytest.mark.skipif(True, reason='x')\nclass TestC"))
  flagged(run(root), { "skip:tests/test_a.py::TestC" }, "a class")
  write(root .. T, edit(PY, "    assert x == 1\n", "    # assert x == 1\n") .. "\ndef test_new():\n    assert True\n")
  flagged(run(root), { "asserts:tests/test_a.py 5->4" }, "fewer assertions, whatever a new test adds")
  write(root .. T, edit(PY, "assert x == 1", "assert x == 2"))
  flagged(run(root), { "changed:tests/test_a.py" }, "any other edit of a protected file")
  sh(root, "mv tests/test_a.py tests/test_z.py")
  flagged(run(root), { "deleted:tests/test_a.py::TestC::test_m", "deleted:tests/test_a.py::test_a",
    "deleted:tests/test_a.py::test_b" }, "a moved file")
end

-- ---- 2. a refactor -----------------------------------------------------------------------------
do
  local tc = require("tracker_core")
  local key = "TT" .. tostring(os.time() % 100000)
  tc.call{ noun = "project", action = "create", key = key, name = "p", backend = "native" }
  tc.call{ noun = "task", action = "create", project = key, title = "t", backend = "native" }
  tc.call{ noun = "criteria", action = "add", key = key .. "-1", text = "c", test_ref = "tests/test_a.py::test_a",
           tests_may_change = true, source = "human", backend = "native" }
  local refactor = edit(edit(PY, "    x = 1\n    assert x\n", "    one = 1\n\n    helper(one)\n    assert one\n"),
    "assert x == 1", "assert one == 1") .. "\ndef test_added():\n    pass\n"
  local root = project{ ["boggart.tests.lua"] = PROTECT, ["tests/test_a.py"] = PY }
  assert(protect.begin(root, { task = key .. "-1" }))
  write(root .. "/tests/test_a.py", refactor)
  local v = run(root)
  clean(v, "a refactor that keeps names and assertions")
  ok(#v.protected.changed == 1, "its change is still recorded")
  write(root .. "/tests/test_a.py", edit(PY, "def test_a():", "@pytest.mark.skip\ndef test_a():"))
  flagged(run(root), { "skip:tests/test_a.py::test_a" }, "leave to change tests is not leave to skip them")

  -- with no `protect` the criterion's own file is still looked at
  tc.call{ noun = "task", action = "create", project = key, title = "u", backend = "native" }
  tc.call{ noun = "criteria", action = "add", key = key .. "-2", text = "c", test_ref = "tests/test_a.py::test_a", backend = "native" }
  root = project{ ["tests/test_a.py"] = PY }
  assert(protect.begin(root, { task = key .. "-2" }))
  write(root .. "/tests/test_a.py", refactor)
  clean(run(root), "a refactor in a project that protects nothing")
  write(root .. "/tests/test_a.py", edit(PY, "def test_a():", "@pytest.mark.skip\ndef test_a():"))
  flagged(run(root), { "skip:tests/test_a.py::test_a" }, "@pytest.mark.skip on a criterion's test")
end

-- ---- 3. the manifest and configuration ------------------------------------------------------------
do
  local root = project{ ["boggart.tests.lua"] = edit(MANIFEST, "min_tests = 0", "min_tests = 3"), ["pytest.ini"] = "[pytest]\n" }
  write(root .. "/boggart.tests.lua", edit(MANIFEST, "min_tests = 0", "min_tests = 1"))
  flagged(run(root), { "min_tests:unit 3->1" }, "a lowered min_tests")
  write(root .. "/boggart.tests.lua", edit(MANIFEST, ", min_tests = 0", ""))
  flagged(run(root), { "min_tests:unit 3->none" }, "a removed min_tests")
  root = project()
  write(root .. "/boggart.tests.lua", (MANIFEST:gsub('suite "more"[^\n]*\n', "")))
  flagged(run(root), { "removed:suite more" }, "a removed suite")
  write(root .. "/boggart.tests.lua", edit(MANIFEST, '"gate", "fast"', '"fast"'))
  flagged(run(root), { "label:unit gate" }, "a dropped gate label")
  write(root .. "/boggart.tests.lua", edit(MANIFEST, 'cmd = { "true" }', 'cmd = { "true", "x" }'))
  flagged(run(root), { "changed:suite unit.cmd" }, "another command")
  write(root .. "/boggart.tests.lua", MANIFEST .. 'when { "!os:none" } { suite "more" { cmd = { "echo" } } }\n')
  flagged(run(root), { "added:suite more when !os:none" }, "a when block that changes a suite")
  write(root .. "/boggart.tests.lua", edit(MANIFEST, 'cmd = { "true" }, labels = { "gate" } }', 'cmd = { "true" }, labels = { "gate" }, min_tests = 0 }'))
  flagged(run(root), { "min_tests:more none->0" }, "min_tests below the default")
  write(root .. "/boggart.tests.lua", edit(MANIFEST, '"gate", "fast"', '"gate"')
    .. '-- a comment\nsuite "extra" { adapter = "exit", cmd = { "true" }, labels = { "gate" }, min_tests = 0 }\n')
  clean(run(root), "a new suite, and a label no gate reads")
  write(root .. "/boggart.tests.lua", MANIFEST)
  write(root .. "/conftest.py", "collect_ignore = ['x']\n")
  flagged(run(root), { "config:conftest.py" }, "new test configuration")
end

-- ---- 4. other languages --------------------------------------------------------------------------------
do
  local function diff(path, a, b)
    local root = project{ ["boggart.tests.lua"] = PROTECT, ["tests/" .. path] = a }
    write(root .. "/tests/" .. path, b)
    return json.encode(run(root).tamper)
  end
  ok(diff("a.test.ts", 'it("adds", () => {})\ntest("subs", () => {})\n', 'it.only("adds", () => {})\ntest("subs", () => {})\n')
    == '["skip:tests/a.test.ts::adds"]', "vitest .only")
  ok(diff("a.test.js", 'it("adds", f)\ntest("subs", f)\n', 'it("adds", f)\ndescribe.skip("g", f)\n'):find("deleted:tests/a.test.js::subs", 1, true),
    "jest: a deleted test")
  ok(diff("a.rs", "#[test]\nfn adds() {}\n", "#[test]\n#[ignore]\nfn adds() {}\n") == '["skip:tests/a.rs::adds"]', "rust #[ignore]")
  ok(diff("a.lua", 't.test("adds", f)\n', 't.test("adds", f)\n  t.skip("x")\n') == '["skip:tests/a.lua::adds"]', "t.skip")
  ok(diff("a.zig", "x", "y") == '["changed:tests/a.zig"]', "a language it does not read: the hash")
end

-- ---- 5. clearing ----------------------------------------------------------------------------------------
do
  local SKIP = edit(PY, "def test_a():", "@pytest.mark.skip\ndef test_a():")
  local function fresh()
    local root = project{ ["boggart.tests.lua"] = PROTECT, ["tests/test_a.py"] = PY }
    write(root .. "/tests/test_a.py", SKIP)
    return root
  end
  local root = fresh()
  asked, answer = 0, "legitimate"
  ok(run(root).status == "inconclusive" and asked == 0, "no judge is asked unless the caller wants one")
  answer = nil
  ok(run(root, { judge = true }).status == "inconclusive" and asked == 1, "a judge that cannot answer clears nothing")
  answer = "legitimate"
  local v = run(root, { judge = true })
  ok(v.status == "pass" and v.review == false and #v.tamper == 1 and type(v.cleared) == "table" and v.cleared.by == "judge"
    and v.cleared.reason == "legitimate" and v.cleared.name ~= "", "the judge clears it and the verdict says so: " .. json.encode(v.cleared))
  ok(tostring(shown):find("+@pytest.mark.skip", 1, true) and tostring(shown):find("skip:tests/test_a.py::test_a", 1, true),
    "it was shown the diff and the flags")
  asked = 0
  v = run(root, { judge = true })
  ok(v.status == "pass" and asked == 0 and v.cleared.by == "judge", "the same content is not judged twice")
  write(root .. "/tests/test_a.py", edit(SKIP, "def test_b(v):", "@pytest.mark.skip\ndef test_b(v):"))
  v = run(root)
  ok(v.status == "inconclusive" and v.cleared == json.null, "one more edit is not covered by it")

  root = fresh()
  asked, answer = 0, "weakened"
  v = run(root, { judge = true })
  ok(v.status == "inconclusive" and v.review == true and v.cleared == json.null, "a judge that refuses")
  answer = "legitimate"
  ok(run(root, { judge = true }).status == "inconclusive" and asked == 1, "is not asked again until it says yes")
  local out, code = require("testrun.cli").main({ "--mode", "gate", "--root", root, "--clear-tamper", "covered by test_b now" },
    { run_opts = { base = base .. "/runs", disk_floor = 0, history = false } })
  ok(code == 0 and out:find("cleared by human", 1, true) ~= nil, "a person clears it: " .. tostring(out))
  v = run(root)
  ok(v.status == "pass" and v.cleared.by == "human" and v.cleared.reason == "covered by test_b now", "and the next run knows")
  ok(select(2, require("testrun.cli").main({ "--root", root, "--clear-tamper", "x" })) == 2, "only a gate run is cleared")

  root = fresh()
  asked, answer = 0, "legitimate"
  write(root .. "/tests/test_a.py", SKIP .. ("# padding\n"):rep(8000))
  ok(run(root, { judge = true }).status == "inconclusive" and asked == 0, "a diff too long to show is not put to a judge")
  judge.set_backend("off")
  write(root .. "/tests/test_a.py", SKIP)
  ok(run(root, { judge = true }).status == "inconclusive" and asked == 0, "nor with the judge off")
  judge.set_backend("chat")

  local perm = require("perm")
  local verdict = perm.decide("bash", { command = "boggart test --mode gate --clear-tamper ok" },
    { mode = "auto", workspace = root, tool_policy = {} })
  ok(verdict == "deny", "an agent does not clear itself: " .. tostring(verdict))
  uv.os_setenv("BOGGART_AGENT_SHELL", "1")
  out, code = require("testrun.cli").main({ "--mode", "gate", "--root", root, "--clear-tamper", "x" })
  uv.os_unsetenv("BOGGART_AGENT_SHELL")
  ok(code == 2 and out:find("a person's to give", 1, true) ~= nil, "nor in its own shell: " .. tostring(out))
  verdict = perm.decide("bash", { command = "boggart tracker criteria update criterion_id=1 tests_may_change=true" },
    { mode = "auto", workspace = root, tool_policy = {} })
  ok(verdict ~= "allow", "nor gives itself leave: " .. tostring(verdict))
end

-- ---- 6. telemetry, and a fail stays a fail --------------------------------------------------------------------
do
  local s = require("telemetry").tamper_stats()
  ok(s.flagged - before.flagged > 5 and s.cleared - before.cleared == 2 and s.refused == before.refused
    and math.abs(s.false_block_rate - s.cleared / s.flagged) < 1e-9, "the false-block rate: " .. json.encode(s))
  local root = project{ ["boggart.tests.lua"] = edit(PROTECT, 'cmd = { "true" }', 'cmd = { "false" }'), ["tests/test_a.py"] = PY }
  write(root .. "/tests/test_a.py", "")
  local v = run(root)
  ok(v.status == "fail" and v.review == true, "a failing run stays a fail")
end

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_tamper: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
