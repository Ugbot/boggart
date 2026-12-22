-- tests/testrun_adapter_go.lua -- the go adapter against a real `go test`
-- (BTEST-15). Live: exits 77 when no go is installed (BOGGART_TEST_GO unset
-- or not runnable).
--
-- Runs tests/fixtures/testrun/go_project through testrun.run and checks the
-- step reads the same records as the recorded go-1.26.5/mixed.jsonl: a pass,
-- a failure, a skip and subtests, the empty package left out, trust parsed
-- and the suite failed. Then go_buildfail: a test binary that does not
-- compile is an error record, so the suite fails rather than passing empty.
-- Run: boggart --eval tests/testrun_adapter_go.lua
local go = os.getenv("BOGGART_TEST_GO")
if not go or go == "" or sys.stat(go) ~= "file" or sys.caps().shell_kind == "cmd" then
  io.write("testrun_adapter_go: skipped (no go; set BOGGART_TEST_GO)\n")
  os.exit(77)
end
local testrun = require("testrun")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local base = sys.tmpdir() .. "/bog_trgo_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base))
local function run_on(dir, id)
  local src = string.format('suite "go" { adapter = "go", cmd = { %q, "test" }, size = "large" }', go)
  local m = assert(testrun.load_source(src, { root = sys.cwd() .. "/tests/fixtures/testrun/" .. dir }))
  local p = assert(testrun.plan(m))
  local res = testrun.run(p, { base = base, run_id = id, disk_floor = 0 })
  return res.suites[1], p, res
end

local s = run_on("go_project", "mixed")
local P = "example.com/fixture/calc::"
local st = {}
for _, t in ipairs(s.tests or {}) do st[t.id] = t.status end
ok(s.trust == "parsed", "go run: trust parsed, got " .. tostring(s.trust) .. " " .. tostring(s.reason))
ok(s.status == "fail" and s.code == 1, "go run: the suite failed with exit 1, got " .. tostring(s.status))
ok(st[P .. "TestAdd"] == "pass" and st[P .. "TestBroken"] == "fail" and st[P .. "TestSkipped"] == "skip"
  and st[P .. "TestTable/zero"] == "pass" and st[P .. "TestTable"] == "pass", "go run: records match the fixture")
ok(#(s.tests or {}) == 6, "go run: six records, the empty package is not a test")

local b = run_on("go_buildfail", "buildfail")
ok(b.status == "fail" and b.tests and #b.tests == 1 and b.tests[1].id == "example.com/buildfail::(build)"
  and b.tests[1].status == "error", "go run: a build failure is one error record")

sys.rmtree(base)
io.write(string.format("testrun_adapter_go: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
