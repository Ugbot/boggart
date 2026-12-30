-- tests/testrun_demo_c.lua -- a scripted agent, a small C project, and the
-- runner's verdict between the agent and "done" (docs/testrun.md, "Demo").
-- What happens is in tests/testrun_demo_session.lua. Needs cmake and a C
-- compiler, and exits 77 without one of them.
-- Run: boggart --eval tests/testrun_demo_c.lua (from the source root)
local session = dofile("tests/testrun_demo_session.lua")
local NAME = "testrun_demo_c"
if sys.caps().shell_kind == "cmd" then session.skip(NAME, "POSIX only") end

-- ctest names the cmake that configured this build
local cmake = os.getenv("BOGGART_TEST_CMAKE")
if cmake and cmake:find("/", 1, true) then
  require("uv").os_setenv("PATH", cmake:match("^(.*)/") .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"))
end
if not session.has{ "cmake", "--version" } then session.skip(NAME, "no cmake") end
if not session.has{ "cc", "--version" } then session.skip(NAME, "no C compiler called cc") end

os.exit(session.run{
  name = NAME, fixture = "c_cmake", files = { "CMakeLists.txt", "calc.c", "calc.h", "test_calc.c" },
  -- --clean-first: the edit and the build before it can fall in one tick of
  -- the file clock, and make would then see nothing to do
  manifest = [[
project "calc" {}
build "configure" { cmd = { "cmake", "-S", ".", "-B", "build" } }
build "build" { cmd = { "cmake", "--build", "build", "--clean-first" } }
suite "unit" { adapter = "ctest", cmd = { "ctest", "--test-dir", "build" }, needs = { "configure", "build" } }
]],
  source = "calc.c", good = "return a + b;", bad = "return a - b;", failing = "unit::adds", tests = 2,
})
