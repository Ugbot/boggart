-- tests/test_registration.lua -- every tests/*.lua is a registered ctest or a
-- named helper, every Lua suite carries LABELS and SKIP_RETURN_CODE 77 (BTEST-3).
--
-- Three parts:
--   1. this build tree: `ctest --show-only=json-v1` must list the once-orphaned
--      suites, give every Lua suite exactly one label set from quick/gate/live/slow
--      and SKIP_RETURN_CODE 77, and keep live probes out of `-L quick`;
--      and run every non-live Lua suite with a throwaway HOME and
--      CLAUDE_CONFIG_DIR empty, so none reads the host's MCP config (BMUX-124);
--   2. a scratch CMake project that includes cmake/TestRegistration.cmake:
--      an unlisted tests/dummy_unregistered.lua fails configure and the message
--      names the file; listing it in tests/HELPERS.txt lets configure pass; a
--      suite that exits 77 is reported Skipped, not Passed or Failed; with
--      HOMES, a suite sees HOME=<HOMES>/<name>;
--   3. the text of the tests: none names a path in /tmp but the ones listed in
--      TMP_TEXT, which are data and no file on disk.
-- Needs cmake and ctest (CMAKE_COMMAND, CTEST_COMMAND) and the build dir
-- (BOGGART_BUILD_DIR); ctest sets them. Missing any of them: skip with 77.
-- Run: boggart --eval tests/test_registration.lua
local uv = require("uv")
local json = require("json")
local proc = require("proc")

local cmake = os.getenv("CMAKE_COMMAND")
local ctest = os.getenv("CTEST_COMMAND")
local build = os.getenv("BOGGART_BUILD_DIR")
local bin = os.getenv("BOGGART_TEST_BIN")
local scratch_base = os.getenv("BOGGART_TEST_TMP")
if not (cmake and ctest and build and bin and scratch_base) then
  io.write("test_registration: skipped (needs CMAKE_COMMAND, CTEST_COMMAND, BOGGART_BUILD_DIR, "
    .. "BOGGART_TEST_BIN and BOGGART_TEST_TMP; ctest sets them)\n")
  os.exit(77)
end

local passed, failed = 0, 0
local function ok(cond, name, detail)
  if cond then passed = passed + 1
  else
    failed = failed + 1
    io.write("FAIL: ", name, "\n")
    if detail then io.write("  ", (tostring(detail):gsub("\n", "\n  ")), "\n") end
  end
end

local function run(argv, cwd)
  local r = proc.run({ argv = argv, cwd = cwd, timeout_s = 120 })
  return r.code, r.out or ""
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function write(path, s)
  local f = assert(io.open(path, "wb")); f:write(s); f:close()
end

-- ---- 1. this build tree ---------------------------------------------------
local code, out = run({ ctest, "--test-dir", build, "--show-only=json-v1" })
ok(code == 0, "ctest --show-only=json-v1 runs", out)
local listing = (code == 0) and json.decode(out) or { tests = {} }
local tests, commands = {}, {}
for _, t in ipairs(listing.tests or {}) do
  local props = {}
  for _, p in ipairs(t.properties or {}) do props[p.name] = p.value end
  tests[t.name] = props
  commands[t.name] = t.command or {}
end

-- The HOME a suite runs with: a `cmake -E env HOME=` in its command applies
-- after ctest's ENVIRONMENT, so it wins; else the ENVIRONMENT entry.
local function effective_env(name, var)
  local prefix = var .. "="
  for _, a in ipairs(commands[name] or {}) do
    if a:sub(1, #prefix) == prefix then return a:sub(#prefix + 1) end
  end
  local env = tests[name] and tests[name].ENVIRONMENT
  local val
  for _, e in ipairs(type(env) == "table" and env or {}) do
    if e:sub(1, #prefix) == prefix then val = e:sub(#prefix + 1) end
  end
  return val
end
-- Isolated means set and not the account's real home directory: suites use
-- testhome/<name> in the build tree.
local function norm(p) return (p:gsub("\\\\", "/"):gsub("/+$", "")) end
local pw = uv.os_get_passwd and uv.os_get_passwd()
local real_home = pw and pw.homedir and norm(pw.homedir)
local function isolated(path)
  if path == nil or path == "" then return false end
  local p = norm(path)
  return real_home == nil or (p ~= real_home and p:sub(1, #real_home + 1) ~= real_home .. "/")
      or p:sub(1, #norm(build) + 1) == norm(build) .. "/"
end

for _, name in ipairs({ "swarmbench", "bench_control_unix", "ctxgraph_fresh", "provider_claude_loader",
                        "test_registration" }) do
  ok(tests[name] ~= nil, "ctest -N lists " .. name)
end

local helpers = {}
for line in (read("tests/HELPERS.txt") or ""):gmatch("[^\n]+") do
  local name = line:gsub("#.*", ""):match("^%s*(.-)%s*$")
  if name ~= "" then helpers[name] = true end
end
ok(next(helpers) ~= nil, "tests/HELPERS.txt exists and names at least one helper")

local allowed = { quick = true, gate = true, live = true, slow = true, host = true, threads = true }
local lua_suites, live = 0, {}
local dir = assert(uv.fs_scandir("tests"))
while true do
  local entry, kind = uv.fs_scandir_next(dir)
  if not entry then break end
  local stem = entry:match("^(.+)%.lua$")
  if stem and kind == "file" and not helpers[entry] and tests[stem] then
    lua_suites = lua_suites + 1
    local p = tests[stem]
    ok(p.SKIP_RETURN_CODE == 77, stem .. " has SKIP_RETURN_CODE 77", "got " .. tostring(p.SKIP_RETURN_CODE))
    local labels = type(p.LABELS) == "table" and p.LABELS or {}
    local good = #labels > 0
    for _, l in ipairs(labels) do
      if not allowed[l] then good = false end
      if l == "live" then live[#live + 1] = stem; if #labels ~= 1 then good = false end end
      if l == "slow" and #labels ~= 1 then good = false end
    end
    ok(good, stem .. " has LABELS from quick|gate|live|slow|host|threads (live, slow alone)", "got " .. table.concat(labels, ","))
    -- BMUX-124: bmux_session_transfer and bmux_ctui_sessions set only
    -- BOGGART_HOME, read the developer's ~/.claude.json, and failed whenever
    -- one of those MCP servers timed out.
    if labels[1] ~= "live" then
      local home = effective_env(stem, "HOME")
      ok(isolated(home), stem .. " runs with a throwaway HOME, not the real one", "HOME=" .. tostring(home))
      if uv.os_uname().sysname ~= "Windows_NT" and stem ~= "leftovers" then
        local tmp, fx = effective_env(stem, "TMPDIR") or "", tests[stem].FIXTURES_REQUIRED
        ok(tmp:find("/" .. stem .. "$") ~= nil or tmp:find(norm(build), 1, true) == 1, stem .. " has a TMPDIR of its own", "TMPDIR=" .. tmp)
        ok(table.concat(type(fx) == "table" and fx or { tostring(fx) }, " "):find("leftovers", 1, true), stem .. " is covered by the leftovers check")
      end
      ok(effective_env(stem, "CLAUDE_CONFIG_DIR") == "", stem .. " runs with CLAUDE_CONFIG_DIR empty",
        "CLAUDE_CONFIG_DIR=" .. tostring(effective_env(stem, "CLAUDE_CONFIG_DIR")))
    end
  end
  if helpers[entry] then
    ok(tests[stem] == nil, entry .. " is a helper and not also a registered suite")
  end
end
ok(lua_suites > 200, "found the Lua suites in the listing", lua_suites)
ok(#live >= 1, "at least one live probe is labelled live")
-- Any other test too: without one of these `-L gate` and `boggart test` leave it out.
for name, p in pairs(tests) do
  local chosen = false
  for _, l in ipairs(type(p.LABELS) == "table" and p.LABELS or {}) do chosen = chosen or l == "gate" or l == "live" or l == "slow" end
  ok(chosen, name .. " is labelled gate, live or slow")
end

-- BTEST-30: testhome/ outlives a run, so the session the control suite's
-- fired trigger created was still there and its empty-store check failed. A FRESH suite's home
-- is emptied by a setup fixture before every run.
local ctl = tests.control or {}
local req = ctl.FIXTURES_REQUIRED
req = type(req) == "table" and req or { req }
local has_fixture = false
for _, f in ipairs(req) do if f == "control_home" then has_fixture = true end end
ok(has_fixture, "control requires the control_home fixture", "FIXTURES_REQUIRED=" .. tostring(table.concat(req, ",")))
local fh = tests.control_fresh_home or {}
local fhs = type(fh.FIXTURES_SETUP) == "table" and fh.FIXTURES_SETUP or { fh.FIXTURES_SETUP }
ok(fhs[1] == "control_home", "control_fresh_home sets up control_home", tostring(fhs[1]))
local fcmd = table.concat(commands.control_fresh_home or {}, " ")
local chome = effective_env("control", "HOME")
ok(chome and fcmd:find("rm -rf", 1, true) and fcmd:find(norm(chome), 1, true),
  "control_fresh_home empties the HOME control runs with", fcmd .. " / HOME=" .. tostring(chome))

local function names(argv)
  local c, o = run(argv)
  local set = {}
  if c == 0 then
    for _, t in ipairs((json.decode(o) or {}).tests or {}) do set[t.name] = true end
  end
  return c, set
end
local cq, quick = names({ ctest, "--test-dir", build, "--show-only=json-v1", "-L", "^quick$" })
local cl, livel = names({ ctest, "--test-dir", build, "--show-only=json-v1", "-L", "^live$" })
ok(cq == 0 and cl == 0, "ctest -N -L quick / -L live run")
ok(livel.provider_claude_loader, "provider_claude_loader is in ctest -N -L live")
ok(not quick.provider_claude_loader, "provider_claude_loader is not in -L quick")
for _, n in ipairs(live) do ok(livel[n] and not quick[n], n .. ": live, not quick") end
ok(quick.swarmbench and quick.test_registration, "swarmbench and test_registration are quick")

-- ---- 2. the registration check on a scratch project ----------------------
local src = uv.cwd()
local root = assert(uv.fs_mkdtemp(scratch_base .. "/treg-XXXXXX"))
assert(uv.fs_mkdir(root .. "/tests", 448))
local function slash(p) return (p:gsub("\\", "/")) end
write(root .. "/CMakeLists.txt", ([[
cmake_minimum_required(VERSION 3.20)
project(treg NONE)
include("%s/cmake/TestRegistration.cmake")
enable_testing()
foreach(suite ok skip home fresh)
  add_test(NAME ${suite} COMMAND "%s" --eval tests/${suite}.lua
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
endforeach()
boggart_finish_lua_suites(TESTS_DIR ${CMAKE_CURRENT_SOURCE_DIR}/tests
                          HELPERS ${CMAKE_CURRENT_SOURCE_DIR}/tests/HELPERS.txt
                          HOMES ${CMAKE_CURRENT_BINARY_DIR}/homes
                          FRESH fresh)
]]):format(slash(src), slash(bin)))
write(root .. "/tests/ok.lua", "return 0\n")
write(root .. "/tests/home.lua", [[
local h = (os.getenv("HOME") or ""):gsub("\\", "/")
if not h:find("/homes/home$") then io.write("HOME=", h, "\n") return 1 end
if (os.getenv("CLAUDE_CONFIG_DIR") or "") ~= "" then io.write("CLAUDE_CONFIG_DIR set\n") return 1 end
if os.getenv("ANTHROPIC_BASE_URL") then io.write("ANTHROPIC_BASE_URL set\n") return 1 end
if os.getenv("BOGGART_HOME") then io.write("BOGGART_HOME set\n") return 1 end
for _, k in ipairs({ "CONFIG", "DATA", "STATE", "CACHE" }) do
  if os.getenv("XDG_" .. k .. "_HOME") then io.write("XDG_" .. k .. "_HOME set\n") return 1 end
end
return 0
]])
-- Leaves a marker in its HOME and fails if the last run's marker is still
-- there: passes twice in a row only when FRESH empties the home in between.
write(root .. "/tests/fresh.lua", [[
local uv = require("uv")
local h = os.getenv("HOME")
uv.fs_mkdir(h, 448)
if uv.fs_stat(h .. "/marker") then io.write("stale home: last run's marker\n") return 1 end
local f = assert(io.open(h .. "/marker", "wb")); f:write("x"); f:close()
return 0
]])
write(root .. "/tests/skip.lua", "io.write('skip: not here\\n')\nreturn 77\n")
write(root .. "/tests/dummy_unregistered.lua", "return 0\n")

local c1, o1 = run({ cmake, "-S", root, "-B", root .. "/b" })
ok(c1 ~= 0, "configure fails with an unregistered tests/*.lua", o1)
ok(o1:find("dummy_unregistered.lua", 1, true) ~= nil, "the failure names the file", o1)

write(root .. "/tests/HELPERS.txt", "# shared fixtures, not suites\ndummy_unregistered.lua\n")
local c2, o2 = run({ cmake, "-S", root, "-B", root .. "/b" })
ok(c2 == 0, "listing it in tests/HELPERS.txt makes configure pass", o2)

-- A stale helper entry (no such file) is an error too, so the list cannot rot.
write(root .. "/tests/HELPERS.txt", "dummy_unregistered.lua\ngone.lua\n")
local c3, o3 = run({ cmake, "-S", root, "-B", root .. "/b" })
ok(c3 ~= 0 and o3:find("gone.lua", 1, true) ~= nil, "a HELPERS.txt entry with no file fails configure", o3)
write(root .. "/tests/HELPERS.txt", "dummy_unregistered.lua\n")
assert(run({ cmake, "-S", root, "-B", root .. "/b" }) == 0)

-- An extra test directory (BOGGART_EXTRA_TESTS) gets the same check against
-- its own HELPERS.txt (BBENCH-20).
local xroot = root .. "/x"
for _, d in ipairs({ xroot, xroot .. "/extra" }) do assert(uv.fs_mkdir(d, 448)) end
write(xroot .. "/CMakeLists.txt", ([[
cmake_minimum_required(VERSION 3.20)
project(xreg NONE)
include("%s/cmake/TestRegistration.cmake")
enable_testing()
add_test(NAME listed COMMAND "%s" --version)
boggart_check_extra_suites(${CMAKE_CURRENT_SOURCE_DIR}/extra)
]]):format(slash(src), slash(bin)))
write(xroot .. "/extra/listed.lua", "return 0\n")
write(xroot .. "/extra/silent.lua", "return 0\n")
local x1, xo1 = run({ cmake, "-S", xroot, "-B", xroot .. "/b" })
ok(x1 ~= 0 and xo1:find("silent.lua", 1, true) ~= nil and not xo1:find("listed.lua", 1, true),
  "an unlisted suite in an extra directory fails configure by name", xo1)
write(xroot .. "/extra/HELPERS.txt", "silent.lua # shared\n")
local x2, xo2 = run({ cmake, "-S", xroot, "-B", xroot .. "/b" })
ok(x2 == 0, "its HELPERS.txt accounts for it", xo2)
write(xroot .. "/extra/HELPERS.txt", "silent.lua\ngone.lua\n")
local x3, xo3 = run({ cmake, "-S", xroot, "-B", xroot .. "/b" })
ok(x3 ~= 0 and xo3:find("gone.lua", 1, true) ~= nil, "and an entry with no file fails there too", xo3)

-- run from a shell that exports an endpoint and a data directory: the home
-- suite must see neither
local c4, o4 = run({ cmake, "-E", "env", "ANTHROPIC_BASE_URL=http://127.0.0.1:9",
  "BOGGART_HOME=" .. root .. "/exported", "XDG_DATA_HOME=" .. root .. "/exported", "XDG_CONFIG_HOME=" .. root .. "/exported",
  "XDG_STATE_HOME=" .. root .. "/exported", "XDG_CACHE_HOME=" .. root .. "/exported",
  ctest, "--test-dir", root .. "/b", "--output-on-failure" })
ok(c4 == 0, "ctest exits 0 when one suite skips and the rest pass", o4)
ok(o4:match("skip [ .]*%*+Skipped") ~= nil, "exit 77 is reported Skipped", o4)
ok(o4:match("ok [ .]*Passed") ~= nil, "exit 0 is reported Passed", o4)
ok(o4:match("home [ .]*Passed") ~= nil, "with HOMES a suite runs with HOME=<HOMES>/<name>", o4)
ok(o4:match("fresh [ .]*Passed") ~= nil, "a FRESH suite passes on its first run", o4)
local c4b, o4b = run({ ctest, "--test-dir", root .. "/b", "-R", "^fresh$", "--output-on-failure" })
ok(c4b == 0 and o4b:match("fresh_home [ .]*Passed") ~= nil and o4b:match("fresh [ .]*Passed") ~= nil,
  "a FRESH suite passes again in the same build dir: -R pulls its home-emptying setup in", o4b)
ok(not o4:match("skip [ .]*Passed") and not o4:match("skip [ .]*%*+Failed"), "the skip is neither Passed nor Failed", o4)

local _, j5 = run({ ctest, "--test-dir", root .. "/b", "--show-only=json-v1" })
local d5 = json.decode(j5) or {}
local skipprops = {}
for _, t in ipairs(d5.tests or {}) do
  if t.name == "skip" then for _, p in ipairs(t.properties or {}) do skipprops[p.name] = p.value end end
end
ok(skipprops.SKIP_RETURN_CODE == 77, "the module sets SKIP_RETURN_CODE 77 on a Lua suite")

local rmok, rmerr = require("testrun.env").rmrun(root)
ok(rmok, "scratch project removed", rmerr)

-- ---- 3. no test names a path in /tmp ----------------------------------------
-- A file goes under sys.tmpdir() (the suite's own TMPDIR, swept when the run
-- ends) or HOME, and a directory for a Unix socket comes from
-- tests/scratch_guard.lua. So a "/tmp" in the code of a test is refused unless
-- its file and exact text are listed here, because it is data: what a parser is
-- given, what a policy refuses, an existing directory to run in. A name that is
-- finished at run time (mkdtemp's X's, a format, something joined on) is a file
-- about to be made: no entry here allows one.
local TMP_TEXT = {
  ["bmux_checkpoint.lua"] = { "/tmp", "/tmp/", "/tmp/w" },
  ["bmux_ctl_terminal.lua"] = { "/tmp/missing.sock" },
  ["bmux_fleet_resume.lua"] = { "/tmp" },
  ["bmux_fleet_threads.lua"] = { "/tmp" },
  ["bmux_server_ctl.lua"] = { "/tmp/x" },
  ["bmux_workspace_view.lua"] = { "/tmp" },
  ["c/osc.c"] = { "/tmp/%zz", "/tmp/a", "/tmp/test", "/tmp/work%20tree", "/tmp?foo" },
  ["c/pty_transport.c"] = { "/tmp" },
  ["c/terminal_events.c"] = { "/tmp" },
  ["ctxgraph_backend.lua"] = { "/tmp/x" },
  ["exec_jail.lua"] = { "/tmp", "/tmp/a/b", "/tmp/x" },
  ["fixtures/bmux_checkpoint.lua"] = { "/tmp/work" },
  ["ghostty_oracle_test.py"] = { "/tmp/escape" },
  ["jail_linux.lua"] = { "/tmp" },
  ["leftovers.lua"] = { "/tmp" },
  ["manualfleet.lua"] = { "/tmp" },
  ["mining_recognition.lua"] = { "/tmp" },
  ["perm.lua"] = { "/tmp", "/tmp/elsewhere" },
  ["perm_base.lua"] = { "/tmp/x" },
  ["perm_bash_rules.lua"] = { "/tmp/zzz" },
  ["perm_thread_mode.lua"] = { "/tmp/bmux194-outside.txt" },
  ["scratch_guard.lua"] = { "/tmp" },   -- the one place that may make a directory there
  ["serve_threads_api.lua"] = { "/tmp" },
  ["spawn_foreign_backend.lua"] = { "/tmp", "/tmp/m.json" },
  ["studio_bmux.lua"] = { "/tmp" },
  ["terminal.lua"] = { "/tmp" },
  ["terminal_images.lua"] = { "/tmp" },
  ["terminal_registry.lua"] = { "/tmp" },
  ["terminal_replica.lua"] = { "/tmp" },
  ["terminal_signals.lua"] = { "/tmp" },
  ["testrun_adapters.lua"] = { "/tmp" },
  ["testrun_manifest.lua"] = { "/tmp/pwned" },
  ["thread_cli.lua"] = { "/tmp/x" },
  ["zplugin.lua"] = { "/tmp/x" },
}
local COMMENT = { lua = "^%s*%-%-", sh = "^%s*#", py = "^%s*#", c = "^%s*/?[/*][/*%s]", js = "^%s*//", mjs = "^%s*//" }

-- tmp_text(line, ext) -> { { text =, built = }, ... }: the paths in /tmp a line names
local function tmp_text(line, ext)
  local found = {}
  if line:find(COMMENT[ext]) then return found end
  for at, text, after in line:gmatch("()(/tmp%f[^%w_%-][^%s\"'`,;()%[%]{}<>|&\\]*)()") do
    local before, rest = line:sub(1, at - 1):gsub("/private$", ""), line:sub(after)
    local joined = rest:find("^[\"']%s*%.%.") ~= nil
    -- below another directory: $run/tmp, dir .. "/tmp"
    local below = before:find("[%w_.%%})%-]$") or before:find("[%w_)]%s*%.%.%s*[\"']$")
    -- what stands in when TMPDIR or HOME is not set
    local default = text == "/tmp" and not joined and (before:upper():find("TMPDIR", 1, true) or before:find("HOME", 1, true))
    if not below and not default then
      found[#found + 1] = { text = text, built = joined or text:find("XXX", 1, true) ~= nil
        or text:find("$", 1, true) ~= nil or text:find("%%%-?%d*[ds]") ~= nil }
    end
  end
  return found
end

for _, c in ipairs({
  { [[uv.fs_mkdtemp('/tmp/bmux-x-XXXXXX')]], "built" }, { [[string.format("/tmp/gd-%d", n)]], "built" },
  { [["/tmp/bog-" .. pid]], "built" }, { [['/tmp/'..name]], "built" }, { [["/private/tmp" .. "/x"]], "built" },
  { [[dir=/tmp/demo-$n]], "built", "sh" }, { [[ROOT = "/tmp/acpt-%d" % n]], "built", "py" },
  { [[io.open("/tmp/x")]], "named" }, { [[cwd='/tmp']], "named" }, { [[osc("7;file:///tmp")]], "named" },
  { [[(os.getenv("TMPDIR") or "/tmp") .. "/x"]] }, { [[mktemp -d "${TMPDIR:-/tmp}/x.XXXXXX"]], nil, "sh" },
  { [[dir .. "/tmp/x"]] }, { [["$RUN/tmp/x"]], nil, "sh" }, { [[-- a file in /tmp/x]] }, { [["/tmpfoo/x"]] },
}) do
  local f = tmp_text(c[1], c[3] or "lua")[1]
  ok((f and (f.built and "built" or "named")) == c[2], "the /tmp check reads: " .. c[1], f and f.text)
end

local function code_files(at, below, out)
  local scan = assert(uv.fs_scandir(at .. below))
  while true do
    local entry, kind = uv.fs_scandir_next(scan)
    if not entry then return out end
    if kind == "directory" then code_files(at, below .. entry .. "/", out)
    elseif COMMENT[entry:match("%.(%w+)$")] then out[below .. entry] = at .. below .. entry end
  end
end
local listed = {}
for file, texts in pairs(TMP_TEXT) do for _, text in ipairs(texts) do listed[file .. " " .. text] = false end end
local files = code_files("tests/", "", {})
files["test_registration.lua"] = nil   -- the list above, and the examples
code_files("tools/termbench/", "", files)
for file, path in pairs(files) do
  local n = 0
  for line in (read(path) .. "\n"):gmatch("(.-)\r?\n") do
    n = n + 1
    for _, f in ipairs(tmp_text(line, file:match("%.(%w+)$"))) do
      local key = file .. " " .. f.text
      ok(not f.built and listed[key] ~= nil, string.format("%s:%d names %s", path, n, f.text),
        "use sys.tmpdir(), or .dir() of tests/scratch_guard.lua for a socket"
        .. (f.built and "" or "; text that is no file on disk is listed in TMP_TEXT"))
      if listed[key] ~= nil then listed[key] = true end
    end
  end
end
for key, seen in pairs(listed) do ok(seen, "TMP_TEXT lists " .. key .. ", which is not there any more") end

io.write(string.format("test_registration: %d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
