-- boggart.tests.lua -- how Boggart tests itself, for `boggart test`
-- (docs/testrun.md). The labels are ctest's own, set in CMakeLists.txt:
--   quick  hermetic, no network, no keys, fast
--   gate   quick plus the slow ones: what a change must pass
--   slow   takes minutes; in neither
--   live   needs a network, a key or an installed program
-- `full` is all of them but live: what a commit must pass before it lands.
-- The suite `cases` runs the files written with bog.test on their own, without ctest, and
-- the verdict then names their cases: boggart test --suite cases
--   host   cannot pass inside a sandbox: starts one of its own, runs ps, or
--          writes files a sandbox protects
-- An agent spawned in a worktree of this repository is held to `quick`, and
-- one closing a ticket to `gate`, before it may say it is done. One whose
-- commands are sandboxed is held to `sandboxed`: quick without the host ones,
-- which have to be run outside before its work lands.
project "boggart" {}

build "configure" { cmd = { "cmake", "-S", ".", "-B", "build" }, size = "enormous" }
build "build" { cmd = { "cmake", "--build", "build", "--parallel", "4" }, size = "enormous" }

local function labelled(label)
  return { adapter = "ctest", cmd = { "ctest", "--test-dir", "build" },
           args = { "-L", "^" .. label .. "$", "--parallel", "4" },
           needs = { "configure", "build" }, labels = { label }, size = "enormous" }
end
suite "quick" (labelled("quick"))
suite "gate" (labelled("gate"))
suite "live" (labelled("live"))
local full = labelled("full")
full.args = { "-LE", "^live$", "--parallel", "4" }
suite "full" (full)
local inside = labelled("quick")
inside.args = { "-L", "^quick$", "-LE", "^host$", "--parallel", "4" }
inside.labels = { "sandboxed" }
suite "sandboxed" (inside)
suite "cases" {
  adapter = "boggart", cmd = { "./boggart" }, needs = { "configure", "build" }, labels = { "cases" }, size = "large",
  files = { "tests/cell_partition.lua", "tests/grapheme_edit.lua", "tests/help.lua", "tests/http_body.lua",
            "tests/looplag.lua", "tests/mining_ast.lua", "tests/policy.lua", "tests/store_save.lua",
            "tests/trace.lua", "tests/voice_build.lua" },
}

profile "quick" { labels = { "quick" } }
profile "gate" { labels = { "gate" }, no_tests = "fail" }
profile "full" { labels = { "full" }, no_tests = "fail" }
profile "live" { labels = { "live" } }
profile "sandboxed" { labels = { "sandboxed" }, no_tests = "fail" }
