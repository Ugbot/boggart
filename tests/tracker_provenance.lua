-- tests/tracker_provenance.lua -- who recorded a criterion's result, and
-- `tracker prove` (BTEST-18).
--
-- Pinned here:
--   * a tracker made before provenance gains source and verdict_digest, keeps
--     every row and stamps them legacy; a legacy pass still closes a strict
--     task, with a warning;
--   * a result recorded through the agent-facing tool is source=agent, even
--     when the model passes source=runner, and does not close a strict task;
--     the CLI records human, record_junit ci, prove runner;
--   * prove runs only the suites its refs name, records pass and fail with
--     source=runner and the sha256 of verdict.json, and a ref that matches no
--     collected test is inconclusive and recorded as nothing;
--   * prove narrows a suite to the tests its refs name where the adapter can
--     filter (ctest -R, pytest -k, go -run, nextest -E), and leaves a suite
--     that already selects its own tests alone;
--   * the run's merged.junit.xml is read by tracker_file.record_junit;
--   * the test_run tool with criterion=N records like prove, so a strict close
--     accepts it; without one it is `boggart test`;
--   * export/import carry source and verdict_digest.
-- POSIX only (sh, printf): Windows skips.
-- Run: boggart --eval tests/tracker_provenance.lua
if sys.caps().shell_kind == "cmd" then
  io.write("tracker_provenance: skipped (POSIX-only cases)\n")
  os.exit(77)
end

-- A disposable store: start from no tracker tables at all.
for _, t in ipairs{ "trk_projects", "trk_tasks", "trk_criteria", "trk_deps", "trk_tags", "trk_tag_rules",
                    "trk_commits", "trk_issues" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function q(sql, p) return bog.db:query(sql, p or {}) or {} end
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

-- ---- 1. migration of a pre-provenance tracker ---------------------------------------------

bog.db:run([[CREATE TABLE trk_criteria (
    id INTEGER PRIMARY KEY, uid TEXT, task_id INTEGER NOT NULL, text TEXT NOT NULL,
    test_ref TEXT DEFAULT '', last_result TEXT DEFAULT '', last_run_at INTEGER, created INTEGER)]])
bog.db:run("INSERT INTO trk_criteria VALUES(1,'u1',900,'old pass','tests/a::b','pass',100,90)")
bog.db:run("INSERT INTO trk_criteria VALUES(2,'u2',900,'old fail','tests/a::c','fail',100,90)")
bog.db:run("INSERT INTO trk_criteria VALUES(3,'u3',901,'never run','','',NULL,90)")

local tc = require("tracker_core")
local tf = require("tracker_file")
assert(tc.ensure_schema())
do
  local cols = {}
  for _, r in ipairs(q("PRAGMA table_info(trk_criteria)")) do cols[r.name] = true end
  ok(cols.source and cols.verdict_digest, "migration adds source and verdict_digest")
  local rows = q("SELECT * FROM trk_criteria ORDER BY id")
  ok(#rows == 3, "migration keeps every row")
  ok(rows[1] and rows[1].text == "old pass" and rows[1].last_result == "pass" and rows[1].test_ref == "tests/a::b",
    "migration keeps the row's data")
  local legacy = true
  for _, r in ipairs(rows) do legacy = legacy and r.source == "legacy" end
  ok(legacy, "migration stamps every existing row legacy")
  ok(tc.migrate_provenance() == false, "migration runs once")
  bog.db:run("DELETE FROM trk_criteria")
end

-- ---- 2. sources and the strict close gate --------------------------------------------------

local T = tc.native
has(T{ noun = "project", action = "create", key = "PRV", name = "Provenance", close_policy = "strict" },
  "(strict)", "strict project")
has(T{ noun = "task", action = "create", project = "PRV", title = "Gated" }, "`PRV-1`", "task")
T{ noun = "criteria", action = "add", key = "PRV-1", text = "adds", test_ref = "unit::adds" }
local cid = tonumber(T{ noun = "criteria", action = "list", key = "PRV-1" }:match("#(%d+)"))

local out = tc.tool.run{ noun = "criteria", action = "record", criterion_id = cid, result = "pass", source = "runner",
                         verdict_digest = string.rep("f", 64) }
has(out, "source agent", "the tool records source=agent whatever the model passes")
local row = q("SELECT * FROM trk_criteria WHERE id = ?", { cid })[1]
ok(row.source == "agent" and row.verdict_digest == "", "an agent record has no digest")
has(T{ noun = "criteria", action = "list", key = "PRV-1" }, "[agent]", "the list names an agent's result")
out = T{ noun = "status", key = "PRV-1", status = "done" }
iserr(out, "an agent-recorded pass does not close a strict task")
has(out, "recorded by an agent", "the refusal names the agent")
has(T{ noun = "status", key = "PRV-1", status = "done", override = true }, "criteria warnings", "override still closes")
T{ noun = "status", key = "PRV-1", status = "open" }

local cli = require("tracker_cli")
-- (a shell of a person's, even when an agent runs this suite)
for _, name in ipairs{ "BOGGART_AGENT_SHELL", "BOGGART_AGENT_ID" } do require("uv").os_unsetenv(name) end
local text, code = cli.run{ "criteria", "record", "criterion_id=" .. cid, "result=pass", "source=runner" }
ok(code == 0 and text:find("source human", 1, true), "the CLI records source=human -- got: " .. tostring(text))
out = T{ noun = "status", key = "PRV-1", status = "done" }
ok(out:find("^Status") and not out:find("warnings"), "a human-recorded pass closes a strict task -- got: " .. out)
T{ noun = "status", key = "PRV-1", status = "open" }

bog.db:run("UPDATE trk_criteria SET source = 'legacy' WHERE id = ?", { cid })
out = T{ noun = "status", key = "PRV-1", status = "done" }
ok(out:find("^Status"), "a legacy pass still closes a strict task -- got: " .. out)
has(out, "legacy", "with a warning naming legacy")
T{ noun = "status", key = "PRV-1", status = "open" }
iserr(T{ noun = "criteria", action = "record", criterion_id = cid, result = "pass", source = "legacy" },
  "nobody records a new legacy result")

-- ---- 3. prove ---------------------------------------------------------------------------------

local base = sys.tmpdir() .. "/bog_prove_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
local proj, runs = base .. "/proj", base .. "/runs"
assert(sys.mkdir_p(proj))
local f = assert(io.open(proj .. "/boggart.tests.lua", "wb"))
f:write([[
suite "unit" { adapter = "tap", cmd = { "sh", "-c", "printf '1..2\nok 1 - adds\nnot ok 2 - subtracts\n'; exit 1" } }
suite "other" { adapter = "exit", cmd = { "sh", "-c", "echo ran > ${root}/other-ran" } }
]])
f:close()

T{ noun = "task", action = "create", project = "PRV", title = "Proved" }            -- PRV-2
T{ noun = "criteria", action = "add", key = "PRV-2", text = "adds", test_ref = "unit::adds" }
T{ noun = "criteria", action = "add", key = "PRV-2", text = "nothing", test_ref = "unit::missing" }
local prove = require("tracker_prove")
local r, perr = prove.run{ key = "PRV-2", root = proj, run = { base = runs, evidence = false } }
ok(r ~= nil, "prove runs -- " .. tostring(perr))
r = r or { criteria = {} }
local by = {}
for _, c in ipairs(r.criteria) do by[c.test_ref] = c end
ok(by["unit::adds"] and by["unit::adds"].outcome == "pass" and by["unit::adds"].recorded,
  "prove: a matching passing test is a recorded pass")
ok(by["unit::missing"] and by["unit::missing"].outcome == "inconclusive" and not by["unit::missing"].recorded,
  "prove: a ref matching no collected test is inconclusive and not recorded")
ok(r.status == "inconclusive" and r.exit_code == 2, "prove: inconclusive overall, exit 2")
ok(sys.stat(proj .. "/other-ran") == nil, "prove: only the suites the refs name ran")
local vtext = r.verdict_path and read(r.verdict_path)
ok(vtext and r.digest == require("hash_c").sha256(vtext), "prove: the digest is the sha256 of verdict.json")
local adds = q("SELECT c.* FROM trk_criteria c JOIN trk_tasks t ON t.id = c.task_id WHERE t.key = 'PRV-2' AND c.test_ref = 'unit::adds'")[1]
ok(adds and adds.last_result == "pass" and adds.source == "runner" and adds.verdict_digest == r.digest,
  "prove: recorded with source=runner and the verdict digest")
local missing = q("SELECT c.* FROM trk_criteria c JOIN trk_tasks t ON t.id = c.task_id WHERE t.key = 'PRV-2' AND c.test_ref = 'unit::missing'")[1]
ok(missing and missing.last_result == "" and missing.source == "", "prove: the inconclusive one is left unrecorded")
iserr(T{ noun = "status", key = "PRV-2", status = "done" }, "prove: an inconclusive criterion still blocks the close")
T{ noun = "criteria", action = "remove", criterion_id = math.tointeger(missing.id) }
out = T{ noun = "status", key = "PRV-2", status = "done" }
ok(out:find("^Status") and not out:find("warnings"), "prove: a runner-recorded pass closes the strict task -- got: " .. out)

-- the merged JUnit report reads back through record_junit
has(r.junit_path and tf.record_junit(r.junit_path, { "PRV" }, { source = "runner", digest = r.digest }),
  "Recorded", "merged.junit.xml is accepted by record_junit")
iserr("Error: " .. tostring(select(2, tf.record_junit(r.junit_path or "", { "PRV" }, { source = "legacy" }))),
  "record_junit refuses a legacy source")

-- one criterion, and a failing test
T{ noun = "task", action = "create", project = "PRV", title = "Fails" }              -- PRV-3
T{ noun = "criteria", action = "add", key = "PRV-3", text = "subtracts", test_ref = "unit::subtracts" }
local sid = tonumber(T{ noun = "criteria", action = "list", key = "PRV-3" }:match("#(%d+)"))
local r2 = prove.run{ criterion = sid, root = proj, run = { base = runs, evidence = false } }
ok(r2 and r2.criteria[1].outcome == "fail" and r2.exit_code == 1, "prove criterion=N: a failing test is a fail")
local srow = q("SELECT * FROM trk_criteria WHERE id = ?", { sid })[1]
ok(srow.last_result == "fail" and srow.source == "runner", "prove: a fail is recorded with source=runner")

-- the CLI
text, code = cli.run{ "prove", "PRV-3", "root=" .. proj }
ok(code == 1 and text:find("fail", 1, true), "cli prove: exit 1 on a failing criterion -- got: " .. tostring(text))
text, code = cli.run{ "prove" }
ok(code == 1 and text:find("needs a task key", 1, true), "cli prove: no key is an error")

-- ---- 3b. the test_run tool ----------------------------------------------------------------

local trt = require("testrun.tool")
trt.register()
ok(bog.tools.registry.test_run ~= nil, "test_run is registered")
ok(bog.tools.declared_effect("test_run") == "exec", "test_run is an exec tool (its permission class admits a committed manifest unasked)")
T{ noun = "task", action = "create", project = "PRV", title = "Tool-proved" }        -- PRV-4
T{ noun = "criteria", action = "add", key = "PRV-4", text = "adds", test_ref = "unit::adds" }
local tid = tonumber(T{ noun = "criteria", action = "list", key = "PRV-4" }:match("#(%d+)"))
local ropts = { run_opts = { base = runs, evidence = false } }
out = trt.run({ criterion = tid, root = proj }, ropts)
has(out, "status: pass (exit 0)", "test_run{criterion=N}: the criterion passes")
local trow = q("SELECT * FROM trk_criteria WHERE id = ?", { tid })[1]
ok(trow.last_result == "pass" and trow.source == "runner" and #(trow.verdict_digest or "") == 64,
  "test_run{criterion=N}: recorded with source=runner and the verdict digest")
out = T{ noun = "status", key = "PRV-4", status = "done" }
ok(out:find("^Status") and not out:find("warnings"), "test_run{criterion=N}: the strict close succeeds -- got: " .. out)
iserr(trt.run({ criterion = tid, root = proj, suites = "other" }, ropts), "test_run: criterion refuses a suite selection")
iserr(trt.run({ criterion = 999999, root = proj }, ropts), "test_run: an unknown criterion is an error")
-- without a criterion it is `boggart test`: the verdict, and nothing recorded
out = trt.run({ root = proj, suites = "unit" }, ropts)
has(out, "status: fail (exit 1)", "test_run: a failing suite is a fail")
has(trt.run({ root = proj, list = true }, ropts), "suite other", "test_run list: the plan")
ok(sys.stat(proj .. "/other-ran") == nil, "test_run list: runs nothing")

-- ---- 3c. prove narrows a suite to the named tests -----------------------------------------

do
  local ads = require("testrun.adapters")
  local function same(a, b) return table.concat(a or { "<nil>" }, "\0") == table.concat(b or { "<nil>" }, "\0") end
  ok(same(ads.get("ctest").select({ "adds", "a.b+" }, { "ctest" }), { "-R", "^(adds|a\\.b\\+)$" }),
    "ctest select: an anchored -R with each name quoted")
  ok(ads.get("ctest").select({ "adds" }, { "ctest", "-R", "^unit" }) == nil,
    "ctest select: a suite with its own -R keeps it")
  ok(same(ads.get("pytest").select({ "tests/test_a.py::TestC::test_x[1]", "m::test_y" }, { "python3" }),
    { "-k", "test_x or test_y" }), "pytest select: -k on each test function")
  ok(ads.get("pytest").select({ "m::test x" }, { "python3" }) == nil, "pytest select: a non-identifier runs whole")
  ok(same(ads.get("go").select({ "example.com/p::TestA/sub", "example.com/p::TestB" }, { "go", "test" }),
    { "-run", "^(TestA|TestB)$" }), "go select: -run on the top-level tests")
  ok(ads.get("go").select({ "p::TestA" }, { "go", "test", "-run=X" }) == nil, "go select: its own -run is kept")
  ok(same(ads.get("nextest").select({ "crate::tests::adds" }, { "cargo" }), { "-E", "test(~adds)" }),
    "nextest select: a filterset per test")
  ok(ads.get("tap").select == nil, "tap has no filter: its suites run whole")
  local tf_ = prove.tests_for({ "ct::adds", "ct::adds", "unit::", "unit::x", "py::f.py::t" })
  ok(same(tf_.ct, { "adds" }) and tf_.unit == nil and same(tf_.py, { "f.py::t" }),
    "tests_for: ids per suite, deduped; a bare suite ref runs it whole")
end

-- End to end through ctest (a hand-written CTestTestfile: no configure step).
if os.execute("command -v ctest >/dev/null 2>&1") then
  local ct = base .. "/ctproj"
  assert(sys.mkdir_p(ct .. "/ct"))
  local tf2 = assert(io.open(ct .. "/ct/CTestTestfile.cmake", "wb"))
  tf2:write('add_test(adds "sh" "-c" "touch ' .. ct .. '/adds-ran")\n')
  tf2:write('add_test(slow "sh" "-c" "touch ' .. ct .. '/slow-ran")\n')
  tf2:close()
  local mf = assert(io.open(ct .. "/boggart.tests.lua", "wb"))
  mf:write('suite "ct" { adapter = "ctest", args = { "--test-dir", "${root}/ct" } }\n')
  mf:close()
  T{ noun = "task", action = "create", project = "PRV", title = "Narrowed" }        -- PRV-5
  T{ noun = "criteria", action = "add", key = "PRV-5", text = "adds", test_ref = "ct::adds" }
  local nid = tonumber(T{ noun = "criteria", action = "list", key = "PRV-5" }:match("#(%d+)"))
  local rn, nerr = prove.run{ criterion = nid, root = ct, run = { base = runs, evidence = false } }
  ok(rn and rn.criteria[1].outcome == "pass" and rn.criteria[1].recorded,
    "prove ctest: the named test passes and is recorded -- " .. tostring(nerr or (rn and rn.criteria[1].reason)))
  ok(sys.stat(ct .. "/adds-ran") == "file", "prove ctest: the named test ran")
  ok(sys.stat(ct .. "/slow-ran") == nil, "prove ctest: a test the ref does not name did not run")
  T{ noun = "status", key = "PRV-5", status = "done" }
else
  io.write("tracker_provenance: ctest not found, narrowing run skipped\n")
end

-- ---- 4. export / import carry provenance ----------------------------------------------------

local file = base .. "/tracker.jsonl"
assert(tf.export(file, { "PRV" }))
local exported = read(file) or ""
has(exported, '"source":"runner"', "export carries source")
has(exported, '"verdict_digest":"' .. r.digest .. '"', "export carries the verdict digest")
assert(tf.import(file))
local back = q([[SELECT c.* FROM trk_criteria c JOIN trk_tasks t ON t.id = c.task_id
                 WHERE t.key = 'PRV-2' AND c.test_ref = 'unit::adds']])[1]
ok(back and back.source == "runner" and back.verdict_digest == r.digest, "import restores source and digest")
-- a file from before provenance: its results come in as legacy
local old = exported:gsub(',"source":"[%w]+"', ""):gsub(',"verdict_digest":"%x+"', "")
local of = assert(io.open(file, "wb")); of:write(old); of:close()
assert(tf.import(file))
back = q([[SELECT c.* FROM trk_criteria c JOIN trk_tasks t ON t.id = c.task_id
           WHERE t.key = 'PRV-2' AND c.test_ref = 'unit::adds']])[1]
ok(back and back.source == "legacy", "an old file's results import as legacy")

pcall(require("testrun.env").rmrun, base)
io.write(string.format("tracker_provenance: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
