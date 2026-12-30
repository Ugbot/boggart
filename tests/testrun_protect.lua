-- tests/testrun_protect.lua -- the files that judge an agent's work are kept
-- from it (BTEST-22, lua/testrun/protect.lua, perm.protected).
--
--   * an edit, write, patch or recognisable bash write (>, >>, tee, sed -i) to an
--     existing protected file is denied with the rule's name, in every mode and
--     whatever "always" was granted; a new test file may be added and then
--     edited; new test configuration may not;
--   * tests_may_change on a criterion of the task lifts it for that task's
--     checkout; only a person sets it; the verdict says so;
--   * a change no command text shows (python -c, here a script) is a hash
--     mismatch in the verdict, measured from the first start of the task;
--   * a project that declares no `protect` is left alone.
-- Run: boggart --eval tests/testrun_protect.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_protect: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local perm, proc, testrun = require("perm"), require("proc"), require("testrun")
local json, uv = require("json"), require("uv")
local tc = require("tracker_core")

require("judge").set_backend("off")           -- no model is asked here
-- a person's shell, even when an agent runs this suite
for _, name in ipairs{ "BOGGART_AGENT_SHELL", "BOGGART_AGENT_ID" } do uv.os_unsetenv(name) end

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trprot_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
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
local MANIFEST = [[
project "p" { protect = { "tests/**" } }
suite "unit" { adapter = "exit", cmd = { "true" } }
]]
local function project(name, manifest)
  local root = base .. "/" .. name
  write(root .. "/boggart.tests.lua", manifest or MANIFEST)
  write(root .. "/tests/test_a.py", "def test_a(): assert 1\n")
  write(root .. "/src/a.py", "x = 1\n")
  sh(root, "git init -q && git add . && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm one")
  return root
end
local function decide(root, name, input, extra)
  local st = { mode = "auto", workspace = root, tool_policy = {} }
  for k, v in pairs(extra or {}) do st[k] = v end
  return perm.decide(name, input, st)
end

-- ---- 1. the guard ------------------------------------------------------------------
do
  local root = project("guard")
  local function denied(name, input, what, extra)
    local v, why = decide(root, name, input, extra)
    ok(v == "deny" and tostring(why):find("protected-path", 1, true) ~= nil,
      what .. ": denied by protected-path, got " .. tostring(v) .. " " .. tostring(why))
  end
  local function allowed(name, input, what, extra)
    local v, why = decide(root, name, input, extra)
    ok(v == "allow", what .. ": allowed, got " .. tostring(v) .. " " .. tostring(why))
  end
  local t = root .. "/tests/test_a.py"
  denied("edit", { path = t, old = "1", new = "0" }, "edit a protected test")
  denied("write", { path = "tests/test_a.py", content = "" }, "write one by a relative path")
  denied("multi_edit", { path = "src/../tests/test_a.py", edits = {} }, "multi_edit by a detour")
  denied("edit", { path = t }, "always allowed edits", { approve_all = true, tool_policy = { edit = "allow" } })
  denied("edit", { path = t }, "a rule that allows it", { rules = { edit = { ["**"] = "allow" } } })
  denied("apply_patch", { patch = "*** Begin Patch\n*** Update File: tests/test_a.py\n@@\n-def test_a(): assert 1\n+x\n*** End Patch\n" },
    "a patch of it")
  denied("edit", { path = root .. "/boggart.tests.lua" }, "the manifest itself")
  allowed("read", { path = t }, "reading it")
  allowed("edit", { path = root .. "/src/a.py" }, "a file that is not protected")
  allowed("write", { path = root .. "/tests/test_new.py", content = "" }, "a new test file")
  denied("write", { path = root .. "/tests/conftest.py", content = "" }, "new test configuration")
  denied("write", { path = root .. "/tests/boggart.tests.lua", content = "" }, "a manifest beneath it")
  write(root .. "/tests/test_new.py", "x")
  allowed("edit", { path = root .. "/tests/test_new.py" }, "that new file again")
  uv.fs_symlink(root .. "/tests", root .. "/src/link")
  denied("edit", { path = root .. "/src/link/test_a.py" }, "through a link")
  if sys.caps().name ~= "linux" then denied("edit", { path = root .. "/TESTS/Test_A.py" }, "in another case") end

  for _, cmd in ipairs({
    "echo x > tests/test_a.py", "echo x >> tests/test_a.py", "echo x >tests/test_a.py", "echo x 2>&1 | tee tests/test_a.py",
    "cat f | sudo tee -a ./tests/test_a.py >/dev/null", "sed -i 's/1/0/' tests/test_a.py", "sed -i '' -e s/1/0/ tests/test_a.py",
    "sed -E -i.bak s/1/0/ tests/*.py", "cd tests && echo x > test_a.py", "cd src; cd ../tests; : > test_a.py",
    "sh -c 'echo x > tests/test_a.py'", "true $(echo x > tests/test_a.py)", "make && { echo x; } > 'tests/test_a.py'",
    "echo x > " .. root .. "/tests/test_a.py", "> boggart.tests.lua" }) do
    denied("bash", { command = cmd }, "bash: " .. cmd, { approve_all = true })
  end
  denied("bash", { command = "echo x > test_a.py", cwd = root .. "/tests" }, "bash: from a cwd")
  for _, cmd in ipairs({ "echo x > tests/test_other.py", "sed -n 1p tests/test_a.py", "cat tests/test_a.py > out.txt",
    "python3 -m pytest tests/test_a.py", "echo 'x > tests/test_a.py'", "tee out.txt < tests/test_a.py" }) do
    allowed("bash", { command = cmd }, "bash: " .. cmd)
  end

  for _, cmd in ipairs({ "boggart test --accept-drop", "env -i ./boggart test --mode gate '--accept-'drop",
    "sh -c 'cd x; boggart test --accept-drop=1'", "true $(boggart test --accept-drop)",
    "boggart tracker criteria update criterion_id=1 tests_may_change=true" }) do
    local v, why = decide(root, "bash", { command = cmd }, { approve_all = true })
    ok(v == "deny" and tostring(why):find("person-only", 1, true) ~= nil,
      "bash: " .. cmd .. ": denied as person-only, got " .. tostring(v) .. " " .. tostring(why))
  end
  for _, cmd in ipairs({ "boggart test --mode gate", "grep -rn -- --accept-drop docs", "git commit -m 'boggart test --accept-drop is new'",
    "boggart tracker criteria list key=A-1" }) do
    allowed("bash", { command = cmd }, "bash: " .. cmd)
  end

  local plain = project("plain", 'suite "unit" { adapter = "exit", cmd = { "true" } }\n')
  ok(decide(plain, "edit", { path = plain .. "/tests/test_a.py" }) == "allow", "no protect declared: tests are editable")

  write(root .. "/boggart.tests.lua", MANIFEST .. "syntax error (")
  denied("edit", { path = t }, "a broken manifest whose protect can still be read")
  write(root .. "/boggart.tests.lua", 'project "p" { protect = { "te" .. "sts" } } syntax error (')
  local v, why = decide(root, "edit", { path = t })
  ok(v == "ask" and tostring(why):find("protected-path", 1, true) ~= nil,
    "a manifest that does not load asks, got " .. tostring(v))
end

-- ---- 2. hashes in the verdict --------------------------------------------------------
local protect = require("testrun.protect")
local function verdict(root)
  local p = assert(testrun.plan(assert(testrun.load(root))))
  local v, info = testrun.test(p, { base = base .. "/runs", disk_floor = 0, history = false })
  ok(testrun.validate(v), "the verdict validates")
  return v, info
end
do
  local root = project("hashes")
  ok(verdict(root).protected == json.null, "no recorded start: protected is null")
  assert(protect.begin(root, { task = "T-1" }))
  local v = verdict(root)
  ok(type(v.protected) == "table" and #v.protected.changed == 0 and #v.protected.start == 2 and #v.protected.start_digest == 64,
    "start hashes of the test and the manifest are in the verdict")
  sh(root, "printf 'def test_a(): pass\\n' > tests/test_a.py; printf x > tests/conftest.py; printf y > tests/test_b.py")
  assert(protect.begin(root, { task = "T-1" }))
  local info
  v, info = verdict(root)
  local c = v.protected.changed
  ok(#c == 2 and c[1].path == "tests/conftest.py" and c[1].start == json.null
    and c[2].path == "tests/test_a.py" and c[2].now ~= c[2].start,
    "a file changed out of sight is a mismatch, a new conftest.py too, a new test not: " .. json.encode(c))
  local f = assert(io.open(info.paths.verdict, "rb"))
  local file = json.decode(f:read("a"))
  f:close()
  ok(#file.protected.changed == 2, "verdict.json holds it")
  ok(decide(root, "edit", { path = root .. "/tests/test_b.py" }) == "allow", "a test added since the start stays editable")
  sh(root, "printf 'suite \"unit\" { adapter = \"exit\", cmd = { \"true\" } }' > boggart.tests.lua")
  ok(decide(root, "edit", { path = root .. "/tests/test_a.py" }) == "deny",
    "a manifest that lost its protect still protects what the start did")
  assert(protect.begin(root, { task = "T-2" }))
  ok(#verdict(root).protected.changed == 0, "another task starts from what is there")
  sh(base, "mv hashes hashes.old && cp -R hashes.old hashes && echo z >> hashes/tests/test_a.py")
  ok(protect.compare(root) == nil, "a checkout made again at the same path has no recorded start")
  assert(protect.begin(root, { task = "T-2" }))
  ok(#protect.compare(root).changed == 0, "and the same task starts afresh in it")
end

-- ---- 3. tests_may_change --------------------------------------------------------------
do
  local key = "TP" .. tostring(os.time() % 100000)
  tc.call{ noun = "project", action = "create", key = key, name = "p", backend = "native" }
  tc.call{ noun = "task", action = "create", project = key, title = "t", backend = "native" }
  local task = key .. "-1"
  tc.call{ noun = "criteria", action = "add", key = task, text = "c", test_ref = "src/a.py::x", backend = "native" }
  local id = math.tointeger(bog.db:query("SELECT max(id) AS id FROM trk_criteria")[1].id)
  local root = project("may")
  assert(protect.begin(root, { task = task }))
  local edit = { path = root .. "/tests/test_a.py" }
  ok(decide(root, "edit", edit) == "deny", "a task without the flag is denied")
  ok(decide(root, "edit", { path = root .. "/src/a.py" }) == "deny", "the file its criterion names is protected as well")
  local said = tc.tool.run{ noun = "criteria", action = "update", criterion_id = id, tests_may_change = true, source = "human" }
  ok(tostring(said):find("only a person", 1, true) ~= nil and decide(root, "edit", edit) == "deny",
    "a model cannot set the flag: " .. tostring(said))
  ok(perm.writes_config("sql", { sql = "UPDATE trk_criteria SET tests_may_change=1" })
    and perm.writes_config("sql", { sql = "DELETE FROM testrun_starts" }), "nor with sql unasked")
  uv.os_setenv("BOGGART_AGENT_SHELL", "1")
  local out, code = require("tracker_cli").run({ "criteria", "update", "criterion_id=" .. id, "tests_may_change=true" })
  uv.os_unsetenv("BOGGART_AGENT_SHELL")
  ok(code == 1 and tostring(out):find("only a person", 1, true) ~= nil and decide(root, "edit", edit) == "deny",
    "nor from a shell it drives: " .. tostring(out))
  out, code = require("tracker_cli").run({ "criteria", "update", "criterion_id=" .. id, "tests_may_change=true" })
  ok(code == 0 and tostring(out):find("tests may change", 1, true) ~= nil, "a person can: " .. tostring(out))
  ok(decide(root, "edit", edit) == "allow", "with tests_may_change the edit is allowed")
  ok(decide(root, "bash", { command = "echo x > tests/test_a.py" }) == "allow", "by bash as well")
  sh(root, "echo x > tests/test_a.py")
  local v = verdict(root)
  ok(v.protected.tests_may_change == true and v.protected.task == task and #v.protected.changed == 1,
    "the verdict records the leave and the change")
  tc.call{ noun = "criteria", action = "update", criterion_id = id, tests_may_change = false, source = "human", backend = "native" }
  ok(decide(root, "edit", edit) == "deny", "taking it away counts at once")
end

-- ---- 4. a child's start is recorded before its first turn --------------------------------
do
  local root = project("child")
  local rec = { id = 990000 + os.time() % 1000, spec_name = "coder", max_attempts = 1, workdir = root, task_key = "CH-1",
    testrun_opts = { evidence = false, base = base .. "/runs", history = false },
    session = { model = "mock", messages = {}, max_tokens = 100 } }
  rec.run_id, rec.session.id = rec.id, rec.id
  rec.opts = { run_id = rec.id, system = function() return "" end, tools = function() return {} end,
    stream = function(_, sink)
      sh(root, "echo x > tests/test_a.py")
      sink("done")
      return { role = "assistant", content = { { type = "text", text = "done" } },
               usage = { output_tokens = 1, input_tokens = 1 } }, "end_turn"
    end }
  bog.thread._run(rec, "work")
  local t = protect.compare(root)
  ok(t and t.task == "CH-1" and #t.changed == 1 and t.changed[1].path == "tests/test_a.py",
    "the child's own change shows against its start: " .. (t and json.encode(t.changed) or "no start"))
end

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_protect: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
