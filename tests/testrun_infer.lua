-- tests/testrun_infer.lua -- inferred manifests and `boggart test --init` (BTEST-9).
--
--   * detection picks the tool from the files at the root, in verify_cmd's
--     order; CMake with no build/ gets a configure build and a build build,
--     and the ctest suite needs both;
--   * a pytest project infers a pytest suite; init writes boggart.tests.lua,
--     which the loader reads back to the same steps, and init never
--     overwrites a manifest;
--   * an inferred manifest stamps every step trust "inferred"; loop mode runs
--     it, gate mode runs nothing and is inconclusive (exit 2, "no tests
--     declared");
--   * end to end through the binary: `boggart test` passes a CMake project
--     from a clean checkout (no build/, no manifest), `--mode gate` exits 2,
--     and `--init` then a declared run passes.
-- Run: boggart --eval tests/testrun_infer.lua (from the source root)
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_infer: skipped (POSIX-only fixtures)\n")
  os.exit(77)
end

local uv = require("uv")
local proc = require("proc")
local testrun = require("testrun")
local infer = require("testrun.infer")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local base = sys.tmpdir() .. "/bog_trinfer_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
assert(sys.mkdir_p(base))

local function project(name, files)
  local dir = base .. "/" .. name
  assert(sys.mkdir_p(dir))
  for path, body in pairs(files) do
    local full = dir .. "/" .. path
    local parent = full:match("^(.*)/[^/]*$")
    assert(sys.mkdir_p(parent))
    if body == true then assert(sys.mkdir_p(full))
    else
      local f = assert(io.open(full, "w")); f:write(body); f:close()
    end
  end
  return dir
end

-- ---- detection ------------------------------------------------------------------
do
  local cases = {
    { "cmake_clean", { ["CMakeLists.txt"] = "", tests = true }, "cmake" },
    { "cargo", { ["Cargo.toml"] = "" }, "cargo" },
    { "go", { ["go.mod"] = "module x\n" }, "go" },
    { "vitest", { ["package.json"] = '{"devDependencies":{"vitest":"^3"}}' }, "vitest" },
    { "jest", { ["package.json"] = '{"devDependencies":{"jest":"^29","jest-junit":"^16"}}' }, "jest" },
    { "jest_noreporter", { ["package.json"] = '{"devDependencies":{"jest":"^29"}}' }, "npm" },
    { "pyproject", { ["pyproject.toml"] = "" }, "pytest" },
    { "make_test", { Makefile = "all:\n\ttrue\ntest:\n\ttrue\n" }, "make" },
    { "bare_tests", { tests = true }, "pytest" },
  }
  for _, c in ipairs(cases) do
    local spec, err = infer.detect(project(c[1], c[2]))
    ok(spec and spec.kind == c[3], c[1] .. " infers " .. c[3] .. " (got " .. tostring(spec and spec.kind or err) .. ")")
  end
  local none, nerr = infer.detect(project("make_no_test", { Makefile = "all:\n\ttrue\n" }))
  ok(none == nil and tostring(nerr):find("nothing to infer", 1, true),
     "a Makefile with no test target infers nothing, not a `make test` that cannot pass")
  local m, _, kind = testrun.infer(project("empty", {}))
  ok(m == nil and kind == "none", "an empty directory infers nothing (kind none)")

  local spec = infer.detect(base .. "/cmake_clean")
  local bnames = {}
  for i, b in ipairs(spec.builds) do bnames[i] = b.name end
  ok(table.concat(bnames, ",") == "configure,build", "CMake with no build/: configure then build")
  ok(table.concat(spec.suites[1].needs, ",") == "configure,build" and spec.suites[1].adapter == "ctest",
     "the ctest suite needs both builds")
  local built = infer.detect(project("cmake_built", { ["CMakeLists.txt"] = "", build = true }))
  ok(#built.builds == 1 and built.builds[1].name == "build", "CMake with a build/: no configure step")
end

-- ---- pytest: infer, init, load back ---------------------------------------------
do
  local dir = project("py", { ["pyproject.toml"] = "[project]\nname = \"py\"\n",
                              ["tests/test_a.py"] = "def test_a():\n    assert True\n" })
  local m, err = testrun.infer(dir)
  ok(m ~= nil, "pytest project infers a manifest: " .. tostring(err))
  local p = assert(testrun.plan(m))
  ok(p.manifest_source == "inferred", "the plan says manifest_source inferred")
  ok(#p.suites == 1 and p.suites[1].adapter == "pytest", "one pytest suite")
  ok(p.suites[1].trust == "inferred", "an inferred suite is stamped trust inferred")

  local path, ierr = testrun.init(dir)
  ok(path == dir .. "/boggart.tests.lua", "init writes boggart.tests.lua at the root: " .. tostring(ierr))
  local mf, ferr = testrun.load(dir)
  ok(mf ~= nil and mf.source_kind == "file", "the written manifest loads via the loader: " .. tostring(ferr))
  local pf = assert(testrun.plan(mf))
  ok(pf.manifest_digest == p.manifest_digest, "init wrote exactly the inferred text")
  local function steps(pl)
    local t = {}
    for _, b in ipairs(pl.builds) do t[#t + 1] = "build " .. b.name .. " " .. table.concat(b.argv, " ") end
    for _, s in ipairs(pl.suites) do
      t[#t + 1] = string.format("suite %s %s %s needs=%s size=%s", s.name, s.adapter, table.concat(s.argv, " "),
        table.concat(s.needs or {}, ","), tostring(s.size))
    end
    return table.concat(t, "\n")
  end
  ok(steps(pf) == steps(p), "the declared manifest plans the same steps as the inferred one")
  ok(pf.suites[1].trust == nil and pf.manifest_source == "file", "declared, the suite loses the inferred stamp")

  local again, aerr = testrun.init(dir)
  ok(again == nil and tostring(aerr):find("already exists", 1, true), "init never overwrites a manifest")
end

-- ---- the agent tool: test_run{init=true} ----------------------------------------------
do
  local tool = require("testrun.tool")
  ok(tool.tool.input_schema.properties.init ~= nil, "test_run declares an init argument")
  local dir = project("py_tool", { ["pyproject.toml"] = "[project]\nname = \"t\"\n",
                                   ["tests/test_a.py"] = "def test_a():\n    assert True\n" })
  local out = tool.run({ init = true }, { cwd = dir })
  ok(out:find("wrote " .. dir .. "/boggart.tests.lua", 1, true), "test_run{init=true} writes at the working directory: " .. out)
  ok(out:find("adapter = \"pytest\"", 1, true), "the reply carries the draft for review: " .. out)
  local mf, ferr = testrun.load(dir)
  ok(mf ~= nil and mf.source_kind == "file", "the tool's draft loads via the loader: " .. tostring(ferr))
  local want = assert(infer.source(dir))
  local f = assert(io.open(dir .. "/boggart.tests.lua", "rb"))
  ok(f:read("a") == want, "the tool wrote exactly what init infers")
  f:close()

  out = tool.run({ init = true }, { cwd = dir })
  ok(out:find("^Error:") and out:find("already exists", 1, true), "the tool never overwrites a manifest: " .. out)
  out = tool.run({ init = true, list = true }, { cwd = dir })
  ok(out:find("^Error:") and out:find("runs nothing", 1, true), "init with a selection is refused: " .. out)

  local other = project("py_root", { ["pyproject.toml"] = "" })
  out = tool.run({ init = true, root = other .. "/" }, { cwd = dir })
  ok(sys.stat(other .. "/boggart.tests.lua") == "file", "root= picks where init writes: " .. out)
end

-- ---- loop runs it at trust inferred; gate refuses it --------------------------------
do
  local dir = project("mk", { Makefile = "test:\n\ttouch ran_by_suite\n" })
  local m = assert(testrun.infer(dir))
  local p = assert(testrun.plan(m))
  local v = testrun.test(p, { mode = "gate", base = base .. "/runs", disk_floor = 0, evidence = false })
  ok(v.status == "inconclusive" and v.exit_code == 2, "gate mode on an inferred manifest is inconclusive (exit 2)")
  ok(v.reasons[1] and v.reasons[1]:find("no tests declared", 1, true), "gate names the reason: no tests declared")
  ok(sys.stat(dir .. "/ran_by_suite") == nil, "gate mode runs nothing from a guessed manifest")
  ok(testrun.validate(v), "the gate refusal is a valid schema 1 record")

  local lv = testrun.test(p, { mode = "loop", base = base .. "/runs", disk_floor = 0, evidence = false })
  ok(lv.status == "pass", "loop mode runs the inferred manifest: " .. table.concat(lv.reasons or {}, "; "))
  ok(sys.stat(dir .. "/ran_by_suite") ~= nil, "loop mode ran the suite")
  ok(lv.manifest_source == "inferred" and lv.suites[1] and lv.suites[1].trust == "inferred",
     "loop mode stamps trust inferred on the verdict")

  -- A gate verdict made from a real run is refused the same way, so a caller
  -- that skips testrun.test cannot pass a guess through a gate.
  local res = testrun.run(p, { mode = "gate", base = base .. "/runs", disk_floor = 0 })
  local gv = testrun.verdict(p, res, {})
  ok(gv.status == "inconclusive", "testrun.verdict refuses an inferred manifest in gate mode too")
end

-- ---- end to end: a CMake project from a clean checkout -----------------------------
local function which(name)
  local r = proc.run{ argv = { "sh", "-c", 'command -v "$1"', "sh", name }, timeout_s = 10 }
  local p = r.code == 0 and (r.out or ""):match("^%s*(.-)%s*$") or nil
  return p ~= "" and p or nil
end
local CMAKE = os.getenv("BOGGART_TEST_CMAKE") or which("cmake")
local cmake_dir = CMAKE and CMAKE:match("^(.*)/[^/]*$")
if not cmake_dir or sys.stat(cmake_dir .. "/ctest") ~= "file" then
  io.write("testrun_infer: no cmake/ctest; the CMake end-to-end case is not run\n")
else
  local dir = project("cm", {
    ["CMakeLists.txt"] = "cmake_minimum_required(VERSION 3.21)\nproject(inferfix NONE)\nenable_testing()\n"
      .. "add_test(NAME ok COMMAND ${CMAKE_COMMAND} -E true)\n",
  })
  local home = base .. "/home"
  assert(sys.mkdir_p(home))
  local PATH = cmake_dir .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin")
  local function boggart(args)
    local argv = { uv.exepath() }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, cwd = dir, timeout_s = 300,
                        env = { PATH = PATH, HOME = home, BOGGART_HOME = home } }
    return r.out or "", r.code
  end
  local out, code = boggart({ "test", "--list" })
  ok(code == 0 and out:find("manifest inferred", 1, true) and out:find("build configure", 1, true)
     and out:find("suite ctest", 1, true), "--list shows the inferred CMake plan: " .. out)

  out, code = boggart({ "test", "--mode", "gate" })
  ok(code == 2 and out:find("no tests declared", 1, true), "gate on a clean CMake checkout: exit 2 (" .. tostring(code) .. ") " .. out)
  ok(sys.stat(dir .. "/build") == nil, "gate configured nothing")

  out, code = boggart({ "test" })
  ok(code == 0, "boggart test passes a clean CMake checkout with an inferred manifest (exit " .. tostring(code) .. "): " .. out)
  ok(out:find("inferred manifest", 1, true), "the summary says the manifest was inferred")

  out, code = boggart({ "test", "--init" })
  ok(code == 0 and sys.stat(dir .. "/boggart.tests.lua") == "file", "--init writes the manifest: " .. out)
  out, code = boggart({ "test", "--mode", "gate" })
  ok(code == 0, "once declared, the gate counts it (exit " .. tostring(code) .. "): " .. out)
end

sys.rmtree(base)
io.write(string.format("testrun_infer: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
