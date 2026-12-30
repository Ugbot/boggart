-- tests/testrun_cache.lua -- a result that is used again, and a run that is done twice
-- (lua/testrun/cache.lua, docs/testrun.md "Reusing a result").
--
--   * unchanged inputs: the second loop run starts neither the suite nor its build, passes
--     with the same tests and says which run it has them from;
--   * a gate run, --no-cache and the check on an agent that says it is done run it;
--   * an input's content, a new or a missing input, a build's input, an allowed variable, the
--     program, the declaration or another Boggart: it runs;
--   * a failure is not kept, nor a result whose inputs changed while the suite ran;
--   * a suite that leaves out what it depends on is not reused, and the verdict says why;
--   * twice: a test, a status or a file that differs between two runs fails the run.
-- Run: boggart --eval tests/testrun_cache.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_cache: skipped (POSIX-only cases)\n")
  os.exit(77)
end
local uv, util, testrun, golden = require("uv"), require("util"), require("testrun"), require("testrun.golden")
bog.store.open()
uv.os_unsetenv("BOGGART_RUN_MARKER")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trcache_" .. tostring(uv.hrtime())
local root = base .. "/p"
assert(sys.mkdir_p(root .. "/src"))
local function write(rel, s) sys.mkdir_p((root .. "/" .. rel):match("^(.*)/")); assert(util.write_file(root .. "/" .. rel, s)) end
local function count(rel) local n = 0; local f = io.open(base .. "/" .. rel); if f then for _ in f:lines() do n = n + 1 end f:close() end return n end
write("src/a.txt", "1\n")
write("lib/x.txt", "1\n")
write("build.sh", "echo b >> " .. base .. "/built\n")
write("tool.sh", "#!/bin/sh\necho s >> " .. base .. "/ran\n[ -f " .. base .. "/edit ] && echo changed >> src/a.txt\n"
  .. "echo 1..2; echo ok 1 - one; echo 'ok 2 - two # SKIP'; exit 0\n")
assert(sys.chmod(root .. "/tool.sh", 493))
local SRC = [[
project "p" { env_allow = { "TRC_FLAVOUR" } }
build "lib" { cmd = { "sh", "${root}/build.sh" }, inputs = { "lib/**" } }
suite "s" { adapter = "tap", needs = { "lib" }, cmd = { "${root}/tool.sh" }, inputs = { "src/**" } }
]]
local function run(src, opts)
  local o = { base = base .. "/runs", disk_floor = 0, evidence = false, history = false }
  for k, v in pairs(opts or {}) do o[k] = v end
  local v = testrun.test(assert(testrun.plan(assert(testrun.load_source(src or SRC, { root = root })))), o)
  return v, v.suites[1]
end
-- ran(what, src, opts): the suite was started; hit(...): it was not
local function ran(what, src, opts)
  local was = count("ran")
  local v, s = run(src, opts)
  ok(count("ran") > was and s.cached == false, what .. ": it runs")
  return v, s
end
local function hit(what, src, opts)
  local was = count("ran")
  local v, s = run(src, opts)
  ok(count("ran") == was and s.cached == true and v.status == "pass", what .. ": it does not run again: " .. v.status .. " " .. tostring(s.reasons[1]))
  return v, s
end

-- ---- 1. a hit ------------------------------------------------------------------------------
local first = ran("the first time")
local v, s = hit("nothing changed")
ok(count("built") == 1 and v.builds[1].cached == true, "nor does the build only it needs")
ok(s.cached_from == first.run_id and #v.tests == 2 and v.tests[1].id == first.tests[1].id and s.counts.skip == 1,
  "its tests and counts are the first run's, which it names: " .. tostring(s.cached_from))
local valid, invalid = testrun.validate(v)
ok(#v.unenforced == 0 and valid, "the record validates: " .. tostring(invalid))
ok(require("testrun.report").summary(v):find("not run again, their inputs have not changed since: s (" .. first.run_id .. ")", 1, true) ~= nil,
  "and the summary says so")
ran("gate", nil, { mode = "gate" })
ran("cache = false", nil, { cache = false })
write("boggart.tests.lua", SRC)
local was = count("ran")
local c = require("testrun.contract").check({ id = 1, workdir = root, testrun_opts = { base = base .. "/runs", disk_floor = 0, evidence = false, history = false } },
  { kind = "quick", root = root })
ok(c.ok and count("ran") == was + 1, "the check on an agent that is done: it runs: " .. tostring(c.reason))
os.remove(root .. "/boggart.tests.lua")

-- ---- 2. misses -------------------------------------------------------------------------------
hit("before the changes")
for _, m in ipairs({
  { "an input's content", function() write("src/a.txt", "2\n") end },
  { "a new input", function() write("src/deep/b.txt", "") end },
  { "an input that is gone", function() os.remove(root .. "/src/deep/b.txt"); write("src/a.txt", "3\n") end },
  { "a build's input", function() write("lib/x.txt", "2\n") end },
  { "an allowed variable", function() uv.os_setenv("TRC_FLAVOUR", "blue") end },
  { "the program", function() write("tool.sh", io.open(root .. "/tool.sh"):read("a") .. "# newer\n"); sys.chmod(root .. "/tool.sh", 493) end },
}) do
  m[2]()
  ran(m[1])
  hit(m[1] .. ", once run")
end
local OTHER = SRC:gsub('inputs = { "src', 'min_tests = 2, inputs = { "src')
ran("another declaration", OTHER)
local digest = golden.digest
golden.digest = function() return "another" end
ran("another Boggart")
golden.digest = digest
local overlay = golden.overlay
golden.overlay = function() return { "adapters/tap.lua" } end
ran("a Boggart changed by files in its data directory")
golden.overlay = overlay
hit("and this one again")

-- ---- 3. what is not kept ------------------------------------------------------------------------
write("src/a.txt", "4\n")
write("../edit", "")
ran("inputs that change while it runs")
os.remove(base .. "/edit")
ran("so the next one has nothing to go by")
write("bad.sh", "#!/bin/sh\necho s >> " .. base .. "/ran\necho 1..1; echo not ok 1; exit 1\n")
sys.chmod(root .. "/bad.sh", 493)
local BAD = SRC:gsub("tool.sh", "bad.sh")
ran("a failure", BAD)
ran("a failure is not kept", BAD)
assert(uv.fs_symlink(root .. "/tool.sh", root .. "/src/link"))
for _, m in ipairs({
  { "declares no inputs", SRC:gsub(', inputs = { "lib/%*%*" }', "") },
  { "shell command", SRC:gsub('cmd = { "${root}/tool.sh" }', 'cmd = "sh ./tool.sh"') },
  { "names no file", SRC:gsub('"src/%*%*"', '"nothing/**"') },
  { "is a link", SRC },
}) do
  ran(m[1], m[2])
  local v2 = ran(m[1] .. ", again", m[2])
  local why
  for _, u in ipairs(v2.unenforced) do if u.field == "inputs" then why = u.reason end end
  ok(tostring(why):find(m[1], 1, true) ~= nil, "the verdict says why: " .. m[1] .. ": " .. tostring(why))
end
os.remove(root .. "/src/link")

-- ---- 4. twice -------------------------------------------------------------------------------------------
v = run(nil, { twice = true })
ok(v.status == "pass" and #v.twice == 0, "a suite that does the same twice passes: " .. tostring(v.reasons[1]))
ok(run().twice == require("json").null, "a run done once says nothing of it")
write("odd.sh", "n=$(cat " .. base .. "/n 2>/dev/null || echo 0); echo $((n+1)) > " .. base .. "/n\n"
  .. "echo $n > \"$TEST_UNDECLARED_OUTPUTS_DIR/n.txt\"; echo 1..2; echo ok 1 - steady\n"
  .. "if [ $((n % 2)) = 0 ]; then echo ok 2 - odd; else echo 'ok 2 - odd # SKIP'; fi\n")
v = run('suite "s" { adapter = "tap", cmd = { "sh", "${root}/odd.sh" } }', { twice = true })
ok(v.status == "fail" and v.exit_code == 1 and tostring(v.reasons[1]):find("not reproducible", 1, true) ~= nil,
  "one that does not fails: " .. v.status .. " " .. tostring(v.reasons[1]))
local told = table.concat(v.twice, "\n")
ok(#v.twice == 2 and told:find("odd: pass, then skip", 1, true) and told:find("${run.out}/n.txt: ", 1, true), "naming the test and the file: " .. told)
ok(testrun.validate(v), "and validates")
local o = require("testrun.cli").parse({ "--twice", "--no-cache" })
ok(o and o.twice and o.no_cache, "the switches are there")

require("testrun.env").rmrun(base)
io.write(string.format("testrun_cache: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
