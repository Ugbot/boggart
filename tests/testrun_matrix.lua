-- tests/testrun_matrix.lua -- the cells of a matrix, only the suites a change touches, and
-- the plan as a ctest file (lua/testrun/{plan,affected,export}.lua, docs/testrun.md).
--
--   * a 2 by 2 matrix is four cells, each with its own plan and the same digest on every load;
--   * a run is the first cell this machine can run; the verdict says there are others;
--   * affected selection: the verdict names the suites selected and left out; whatever cannot
--     be known to be untouched runs, and a gate run and --no-cache run everything;
--   * the exported file gives ctest the same suites with the same results.
-- Run: boggart --eval tests/testrun_matrix.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_matrix: skipped (POSIX-only cases)\n")
  os.exit(77)
end
local uv, util, testrun, cli, json = require("uv"), require("util"), require("testrun"), require("testrun.cli"), require("json")
local proc = require("proc")
bog.store.open()
uv.os_unsetenv("BOGGART_RUN_MARKER")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, x) return tostring(s):find(x, 1, true) ~= nil end
local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trmatrix_" .. tostring(uv.hrtime())
local root = base .. "/p"
local function write(rel, s) sys.mkdir_p((root .. "/" .. rel):match("^(.*)/")); assert(util.write_file(root .. "/" .. rel, s)) end
local RUN = { base = base .. "/runs", disk_floor = 0, evidence = false, history = false }
local function boggart_test(args) return cli.main(args, { cwd = root, run_opts = RUN }) end

-- ---- 1. cells --------------------------------------------------------------------------------
local LINUX = { os = "linux", arch = "x86_64" }
local MATRIX = [[
project "p" { matrix = { os = { "linux", "macos" }, tier = { "debug", "asan" } } }
suite "s" { adapter = "exit", cmd = { "echo", "${cell.os}", "${cell.tier}" } }
when { "tier:asan" } { suite "s" { timeout_s = 9 } }
when { "arch:arm64" } { suite "arm" { adapter = "exit", cmd = { "true" } } }
]]
local function digests(src, host)
  local m = assert(testrun.load_source(src, { root = "/p", host = host }))
  local names, seen, n = {}, {}, 0
  for _, c in ipairs(testrun.cells(m)) do
    local p = assert(testrun.plan(m, { cell = c.name }))
    names[#names + 1] = c.name .. (c.here and "*" or "") .. " " .. p.plan_digest
    if not seen[p.plan_digest] then seen[p.plan_digest], n = true, n + 1 end
    ok(p.cell.os == c.cell.os and p.cell.tier == c.cell.tier, "the plan of " .. c.name .. " is for that cell")
    ok(p.suites[1].timeout_s == (p.cell.tier == "asan" and 9 or nil), "conditions are decided per cell: " .. c.name)
  end
  return names, n, m
end
local names, distinct, m = digests(MATRIX, LINUX)
ok(#names == 4 and distinct == 4, "2 by 2 is four cells with a plan each: " .. table.concat(names, ", "))
ok(names[1]:match("^%S+") == "linux-debug*" and names[4]:match("^%S+") == "macos-asan", "in declared order, those for this host marked")
ok(table.concat(names, "\n") == table.concat(digests(MATRIX, LINUX), "\n"), "another load gives the same digests")
ok(testrun.plan(m).cell.tier == "debug", "with no cell asked for, the first for this host")
local none, why = testrun.plan(assert(testrun.load_source(MATRIX, { root = "/p", host = { os = "windows" } })))
ok(not none and has(why, "no cell of the matrix is for this machine") and has(why, "macos-asan"), "none for this host is an error naming them: " .. tostring(why))
none, why = testrun.plan(m, { cell = "linux-tsan" })
ok(not none and has(why, "no cell 'linux-tsan'"), "an unknown cell is an error: " .. tostring(why))
none, why = testrun.plan(assert(testrun.load_source('suite "s" { adapter = "exit", cmd = { "true" } }', { root = "/p" })), { cell = "x" })
ok(not none and has(why, "declares no matrix"), "so is a cell of a project without a matrix: " .. tostring(why))
ok(#testrun.plan(m, { cell = { os = "linux", arch = "arm64" } }).suites == 2, "arch: is a condition")
for _, bad in ipairs({ "{ os = {} }", "{ cpu = { \"x\" } }", "{ tier = { \"../x\" } }", "{ tier = { \"a\", \"a\" } }", "\"linux\"", "{ \"linux\" }" }) do
  ok(not testrun.load_source('project "p" { matrix = ' .. bad .. " }", { root = "/p" }), "a load error: matrix = " .. bad)
end
local many = {}
for i = 1, 65 do many[i] = '"t' .. i .. '"' end
none, why = testrun.load_source('project "p" { matrix = { tier = { ' .. table.concat(many, ",") .. " } } }", { root = "/p" })
ok(not none and has(why, "at most 64"), "65 cells are too many: " .. tostring(why))

local OS = sys.caps().name
local OTHER = OS == "linux" and "macos" or "linux"
write("boggart.tests.lua", ('project "p" { matrix = { os = { "%s", "%s" }, tier = { "debug", "asan" } } }\n'):format(OTHER, OS)
  .. 'suite "s" { adapter = "exit", cmd = { "test", "${cell.tier}", "=", "asan" } }\n')
local text, code = boggart_test({ "--list" })
ok(code == 0 and has(text, "cell " .. OS .. "-debug\n") and select(2, text:gsub("\ncell ", "")) == 4
  and select(2, text:gsub("%(not for this machine%)", "")) == 2, "--list shows the four and which are for this machine:\n" .. text)
text, code = boggart_test({ "--json" })
local v = json.decode(text)
ok(code == 1 and has(json.encode(v.unenforced), "one cell of 4"), "a run takes the first for this machine and says there are others: " .. json.encode(v.unenforced))
ok(select(2, boggart_test({ "--cell", OS .. "-asan" })) == 0, "--cell takes another")
text, code = boggart_test({ "--cell", OTHER .. "-asan" })
ok(code == 2 and has(text, "not for this machine"), "one for another system does not run here: " .. text)

-- ---- 2. affected selection ---------------------------------------------------------------------
local function git(...)
  local r = proc.run{ argv = { "git", "-C", base, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", ... }, timeout_s = 60 }
  assert(r.code == 0, r.out)
  return r.out
end
write("boggart.tests.lua", [[
project "p" {}
build "lib" { cmd = { "true" }, inputs = { "lib/**" } }
build "other" { cmd = { "true" }, inputs = { "other/**" } }
suite "a" { adapter = "exit", cmd = { "true" }, inputs = { "a/**" }, needs = { "lib" } }
suite "b" { adapter = "exit", cmd = { "true" }, inputs = { "${root}/b/*.c" }, files = { "tests/b.sh" }, needs = { "other" } }
suite "unsaid" { adapter = "exit", cmd = { "true" }, labels = { "slow" } }
suite "wrong" { adapter = "exit", cmd = { "true" }, inputs = { "typo/**" }, labels = { "slow" } }
suite "a2" { adapter = "exit", cmd = { "true" }, inputs = { "a/**" }, labels = { "loop" } }
suite "b2" { adapter = "exit", cmd = { "true" }, inputs = { "b/**" }, labels = { "loop" } }
profile "loop" { labels = { "loop" }, select = "affected" }
]])
for _, f in ipairs({ "lib/l.c", "other/o.c", "a/deep/x.c", "b/y.c", "b/notes.txt", "tests/b.sh", "README" }) do write(f, "1\n") end
write("../beside/z.c", "1\n")
write("../.gitignore", "/runs/\n")
git("init", "-q")
git("add", "p", "beside", ".gitignore")
git("commit", "-q", "-m", "one")
-- what a run since HEAD selects, and its verdict
local function since(args)
  local t = boggart_test({ "--json", table.unpack(args or { "--since", "HEAD" }) })
  local okj, r = pcall(json.decode, t)
  assert(okj, t)
  return table.concat(r.selection.suites, " "), r
end
local function put_back() git("checkout", "-q", "HEAD", "--", "p", "beside") end
local ids, r = since()
ok(ids == "unsaid wrong", "nothing changed: only the suites nobody can speak for: " .. ids)
ok(r.selection.select == "affected" and table.concat(r.selection.affected.left_out, " ") == "a b a2 b2", "the verdict says it was narrowed and what is left out")
ok(r.dirty == false, "and that the tree was clean: " .. tostring(r.dirty))
write("a/deep/x.c", "2\n")
ok(select(2, since()).dirty == true, "or was not")
write("README", "2\n")
ids, r = since()
ok(ids == "a unsaid wrong a2" and r.status == "pass", "a changed input selects its suites: " .. ids .. " " .. r.status)
ok(table.concat(r.selection.builds, " ") == "lib", "and the builds they need: " .. table.concat(r.selection.builds, " "))
ok(r.selection.affected.changed == 2 and table.concat(r.selection.affected.unclaimed, " ") == "README", "a changed file no suite declares is named")
ok(testrun.validate(r), "the record validates")
local all = select(2, since({}))
ok(r.plan_digest ~= all.plan_digest and all.selection.select == "all" and #all.selection.suites == 6, "a narrowed plan is another plan; without --since all run")
ids, r = since({ "--profile", "loop" })
ok(ids == "a2", 'a profile with select = "affected" narrows a loop run: ' .. ids)
ok(#r.unenforced == 0, "and nothing is listed as not applied: " .. json.encode(r.unenforced))
text = boggart_test({ "--profile", "loop", "--list" })
ok(has(text, "suite a2") and not has(text, "suite b2") and has(text, "left out, not touched since"), "--list shows what would run:\n" .. text)
text = boggart_test({ "--profile", "loop" })
ok(has(text, "not touched by the 2 files changed") and has(text, "no suite's input: README"), "the summary says it:\n" .. text)
for _, args in ipairs({ { "--profile", "loop", "--no-cache" }, { "--profile", "loop", "--mode", "gate" } }) do
  ids, r = since(args)
  ok(ids == "a2 b2" and has(json.encode(r.unenforced), "every selected suite ran"), table.concat(args, " ") .. " runs all of them and says so: " .. ids)
end
text, code = boggart_test({ "--since", "HEAD", "--mode", "gate" })
ok(code == 2 and has(text, "loop mode"), "--since in a gate run is a mistake")
put_back()
write("lib/new.c", "1\n")
ok(since() == "a unsaid wrong", "a new file is a change, and a build's input its suites': " .. since())
git("add", "p")
git("commit", "-q", "-m", "two")
ok(since({ "--since", "HEAD~1" }) == "a unsaid wrong", "--since counts what was committed: " .. since({ "--since", "HEAD~1" }))
assert(os.rename(root .. "/b/y.c", root .. "/b/z.c"))
write("tests/b.sh", "2\n")
ok(since() == "b unsaid wrong b2", "so is a renamed one, and `files` count: " .. since())
assert(os.rename(root .. "/b/z.c", root .. "/b/y.c"))
put_back()
write("../beside/z.c", "2\n")
r = select(2, since())
ok(r.selection.affected.unclaimed[1] == "../beside/z.c", "a file beside the project is seen: " .. json.encode(r.selection.affected.unclaimed))
write("boggart.tests.lua", util.read_file(root .. "/boggart.tests.lua") .. "-- x\n")
ids = since()
ok(ids == "a b unsaid wrong a2 b2", "a changed manifest touches everything: " .. ids)
put_back()
for _, ref in ipairs({ "nowhere", "--help" }) do
  ids, r = since({ "--since=" .. ref })
  ok(#r.selection.suites == 6 and r.selection.select == "all", "a commit that is not there leaves nothing out: " .. ref)
end
sys.mkdir_p(root .. "/b/nested")
proc.run{ argv = { "git", "init", "-q", root .. "/b/nested" }, timeout_s = 30 }
write("b/nested/f", "1\n")
ok(#select(2, since()).selection.suites == 6, "a repository inside it may hold any change")

-- ---- 3. export ctest -----------------------------------------------------------------------------
root = base .. "/x y"
write("boggart.tests.lua", [[
project "x" {}
build "made" { cmd = { "sh", "-c", "echo built > '${root}/made.txt'" } }
suite "good" { adapter = "exit", cmd = { "sh", "${root}/t.sh", "a;b", 'q"$HOME\\' }, needs = { "made" }, env = { TRM = "x;y ${root}" }, labels = { "quick", "gate" } }
suite "bad" { adapter = "exit", cmd = "exit 3" }
suite "expected" { adapter = "exit", cmd = "exit 3", expect = "fail" }
suite "skipped" { adapter = "exit", cmd = "exit 77", locks = { "port:1" } }
suite "tap" { adapter = "tap", cmd = { "printf", "1..2\\nok 1 - a\\nnot ok 2 - b # TODO later\\n" } }
suite "tapbad" { adapter = "tap", cmd = { "printf", "1..2\\nok 1 - a\\nnot ok 2 - issue #12\\n" } }
]])
write("t.sh", [=[
[ -f "$(dirname "$0")/made.txt" ] && [ "$1" = 'a;b' ] && [ "$2" = 'q"$HOME\' ] && [ "$TRM" = "x;y $(cd "$(dirname "$0")" && pwd)" ] && [ "$(pwd)" = "$(cd "$(dirname "$0")" && pwd)" ]
]=])
text, code = boggart_test({ "export", "ctest" })
ok(code == 0 and has(text, "1 builds, 6 suites"), "export writes the file: " .. text)
ok(select(2, boggart_test({ "export", "ctest" })) == 0, "and writes it again")
if os.execute("command -v ctest >/dev/null 2>&1") then
  local c = proc.run{ argv = { "ctest", "--test-dir", root, "--output-on-failure", "-j", "2" }, cwd = root, timeout_s = 120 }
  local _, mine = since({})
  local want = {}
  for _, s in ipairs(mine.suites) do want[s.name] = s.verdict end
  local theirs, n = {}, 0
  for name, how in c.out:gmatch("Test +#%d+: (%S+) %.+ *(%*?%*?%*?%a+)") do theirs[name], n = how, n + 1 end
  for name, verdict in pairs(want) do
    -- a program that reports a failure and exits 0 contradicts itself: inconclusive here, failed there
    local how = verdict == "pass" and "Passed" or name == "skipped" and "***Skipped" or "***Failed"
    ok(theirs[name] == how, name .. ": " .. verdict .. " here is " .. tostring(theirs[name]) .. " there")
  end
  ok(n == #mine.suites + #mine.builds and theirs["build:made"] == "Passed", "ctest runs each suite and each build once: " .. n .. "\n" .. c.out)
  local passes = -1                          -- the build is none of the suites
  for _, how in pairs(theirs) do if how == "Passed" then passes = passes + 1 end end
  ok(passes == mine.counts.suites.pass and passes == 3, "as many pass: " .. passes .. " and " .. tostring(mine.counts.suites.pass))
  c = proc.run{ argv = { "ctest", "--test-dir", root, "-N", "-L", "quick" }, cwd = root, timeout_s = 60 }
  ok(has(c.out, "good") and not has(c.out, "expected"), "labels are labels")
else
  io.write("testrun_matrix: no ctest here, so the exported file was not run\n")
end
write("CTestTestfile.cmake", "# somebody's\n")
text, code = boggart_test({ "export", "ctest" })
ok(code == 2 and has(text, "did not write it") and util.read_file(root .. "/CTestTestfile.cmake") == "# somebody's\n", "a file somebody else wrote stays: " .. text)
sys.mkdir_p(base .. "/out")
ok(select(2, boggart_test({ "export", "ctest", "--out", base .. "/out", "--suite", "good" })) == 0
  and has(util.read_file(base .. "/out/CTestTestfile.cmake"), root), "--out puts it elsewhere")
write("boggart.tests.lua", 'suite "r" { adapter = "exit", cmd = { "cp", "x", "${run.out}/x" } }\nsuite "p" { adapter = "pytest" }\n')
text, code = boggart_test({ "export", "ctest", "--out", base .. "/out", "--suite", "r" })
ok(code == 2 and has(text, "suite 'r' uses ${run.out}"), "what ctest cannot run is an error, not a hole: " .. text)
text, code = boggart_test({ "export", "ctest", "--out", base .. "/out", "--suite", "p" })
ok(code == 2 and has(text, "suite 'p' has no cmd"), "so is a command the adapter makes: " .. text)
ok(select(2, boggart_test({ "export", "make" })) == 2 and select(2, boggart_test({ "--out", "x" })) == 2, "only ctest, and --out only with it")

pcall(require("testrun.env").rmrun, base)
io.write(string.format("testrun_matrix: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
