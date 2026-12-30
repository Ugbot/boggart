-- tests/testrun_demo_py.lua -- the demo of testrun_demo_c.lua on a small
-- Python project, with a key in the environment that its tests must not see
-- (docs/testrun.md, "Demo"). Needs a python3 on PATH that has pytest, and
-- exits 77 without one.
-- Run: boggart --eval tests/testrun_demo_py.lua (from the source root)
local session = dofile("tests/testrun_demo_session.lua")
local uv = require("uv")
local NAME = "testrun_demo_py"
if sys.caps().shell_kind == "cmd" then session.skip(NAME, "POSIX only") end

-- A pytest installed for one user is under the real home, which neither ctest
-- nor the runner hands on: look there, and pass its directory on by name.
local home = (uv.os_get_passwd() or {}).homedir
local found, out = session.has({ "python3", "-c", "import os, pytest; print(os.path.dirname(os.path.dirname(pytest.__file__)))" },
  { PATH = os.getenv("PATH") or "/usr/bin:/bin", HOME = home or "/" })
local site = found and out:match("([^\r\n]+)")
if not site then session.skip(NAME, "no python3 with pytest on PATH") end
uv.os_setenv("PYTHONPATH", site)
uv.os_setenv("FAKE_API_KEY", "sk-not-a-real-key")

os.exit(session.run{
  name = NAME, fixture = "py_pytest", files = { "calc.py", "test_calc.py" },
  manifest = [[
project "calc" { env_allow = { "PYTHONPATH" } }
suite "unit" { adapter = "pytest", cmd = { "python3", "-m", "pytest" } }
]],
  source = "calc.py", good = "return a + b", bad = "return a - b", failing = "unit::test_calc::test_adds", tests = 3,
  check = function(ok, v)
    local seen
    for _, t in ipairs(v.tests) do if t.id:find("no_key_in_the_environment", 1, true) then seen = t.status end end
    ok(os.getenv("FAKE_API_KEY") and seen == "pass", "FAKE_API_KEY is set here and not in the tests: " .. tostring(seen))
  end,
})
