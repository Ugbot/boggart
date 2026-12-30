-- tests/testrun_cli.lua -- `boggart test` (BTEST-8), run as a real process:
--
--   * --list prints the plan, runs nothing (a suite that would create a file
--     does not) and starts no agent session;
--   * the exit code is the verdict: 0 pass, 1 fail, 2 inconclusive, 3 infra,
--     and --json prints a verdict.json with schema 1 that validates;
--   * --explain-env names a secret-looking variable as dropped and never
--     prints its value;
--   * --suite and --label narrow the selection; an undeclared suite is an
--     error (exit 2), not an empty pass;
--   * `boggart "test the parser"` is a prompt, not the test verb.
-- Run: boggart --eval tests/testrun_cli.lua (from the source root)
local caps = sys.caps()
local uv = require("uv")
local json = require("json")
local proc = require("proc")
local testrun = require("testrun")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- The argument parser needs no processes.
do
  local cli = require("testrun.cli")
  local o = assert(cli.parse({ "--suite", "a", "--suite=b", "--label", "x", "--mode", "gate", "--jobs", "3" }))
  ok(o.suites[1] == "a" and o.suites[2] == "b" and o.labels[1] == "x", "parse: repeatable --suite/--label, --flag=value")
  ok(o.mode == "gate" and o.jobs == 3, "parse: --mode and --jobs")
  ok(cli.parse({ "--mode", "fast" }) == nil, "parse: a bad --mode is refused")
  ok(cli.parse({ "--bogus" }) == nil, "parse: an unknown flag is refused")
  ok(cli.parse({ "--profile" }) == nil, "parse: a flag missing its value is refused")
  local was = { BOGGART_AGENT_SHELL = os.getenv("BOGGART_AGENT_SHELL"), BOGGART_AGENT_ID = os.getenv("BOGGART_AGENT_ID") }
  for name in pairs(was) do uv.os_unsetenv(name) end
  ok((cli.parse({ "--accept-drop" }) or {}).accept_drop == true, "parse: a person may accept a drop")
  uv.os_setenv("BOGGART_AGENT_SHELL", "1")
  local none, err = cli.parse({ "--accept-drop" })
  ok(none == nil and tostring(err):find("a person's to give", 1, true), "parse: a shell an agent drives may not")
  uv.os_unsetenv("BOGGART_AGENT_SHELL")
  for name, v in pairs(was) do uv.os_setenv(name, v) end
end

if caps.os == "windows" then
  io.write(string.format("testrun_cli: %d passed, %d failed (process cases are POSIX only)\n", passed, failed))
  return failed == 0 and 0 or 1
end

local base = uv.cwd() .. "/build/testrun_cli_" .. tostring(uv.hrtime())
local proj, home, sub = base .. "/proj", base .. "/home", base .. "/proj/src/deep"
assert(sys.mkdir_p(sub))
assert(sys.mkdir_p(home))

local mf = assert(io.open(proj .. "/boggart.tests.lua", "w"))
mf:write([[
project "cli-fixture" { env_allow = { "FAKE_API_KEY" } }
suite "good" { adapter = "exit", cmd = { "true" }, labels = { "ok" } }
suite "bad" { adapter = "exit", cmd = { "false" }, labels = { "bad" } }
suite "maker" { adapter = "exit", cmd = "touch ${root}/created_by_suite", labels = { "maker" } }
profile "pass" { labels = { "ok" } }
profile "fail" { labels = { "ok", "bad" } }
profile "none" { labels = { "nothing-carries-this" } }
suite "old" { adapter = "ctest", cmd = { "${root}/oldctest" }, labels = { "old" } }
profile "infra" { labels = { "ok", "old" } }
]])
mf:close()
mf = assert(io.open(proj .. "/oldctest", "w"))   -- a tool that cannot do the job is infra
mf:write("#!/bin/sh\necho ctest version 3.10.0\n")
mf:close()
assert(sys.chmod(proj .. "/oldctest", 493))

local SECRET = "fake-secret-value-0451"
local function boggart(args, cwd, safe)
  local argv = { uv.exepath() }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local r = proc.run{
    argv = argv, cwd = cwd or proj, timeout_s = 120,
    env = { PATH = os.getenv("PATH") or "/usr/bin:/bin", HOME = home, BOGGART_HOME = home, BOGGART_DEFAULT_EXTENSIONS = "",
            FAKE_API_KEY = SECRET, BOGGART_SAFE = safe and "1" or nil },
  }
  return r.out or "", r.code
end

-- --list: the plan, and nothing runs.
do
  local out, code = boggart({ "test", "--list" })
  ok(code == 0, "--list exits 0 (got " .. tostring(code) .. ": " .. out .. ")")
  ok(out:find("suite maker", 1, true) and out:find("suite good", 1, true), "--list names the suites")
  ok(sys.stat(proj .. "/created_by_suite") == nil, "--list does not run the suite that would create a file")
  ok(not out:find("credentials", 1, true) and not out:find("Welcome", 1, true),
     "--list starts no agent session and prints no welcome")
  local jout, jcode = boggart({ "test", "--list", "--json", "--suite", "good" })
  local okd, p = pcall(json.decode, jout)
  ok(jcode == 0 and okd and type(p) == "table" and #p.suites == 1 and p.suites[1].name == "good",
     "--list --json --suite: the narrowed plan as JSON")
end

-- The manifest is found from a subdirectory, as git finds its repo.
do
  local out, code = boggart({ "test", "--list" }, sub)
  ok(code == 0 and out:find("suite good", 1, true), "found boggart.tests.lua from a subdirectory")
end

-- Exit codes are the verdict.
local function verdict_of(profile)
  local out, code = boggart({ "test", "--profile", profile, "--json" })
  local okd, v = pcall(json.decode, out)
  if not okd then v = nil end
  return v, code, out
end
for _, c in ipairs({ { "pass", "pass", 0 }, { "fail", "fail", 1 }, { "none", "inconclusive", 2 },
                     { "infra", "infra", 3 } }) do
  local v, code, out = verdict_of(c[1])
  ok(code == c[3], string.format("profile %s exits %d (got %s)", c[1], c[3], tostring(code)))
  ok(v and v.schema == 1 and v.status == c[2], string.format("profile %s: --json schema 1, status %s (%s)",
     c[1], c[2], v and tostring(v.status) or out:sub(1, 200)))
  ok(v and testrun.validate(v), "profile " .. c[1] .. ": the printed verdict validates against schema 1")
  ok(v and v.sandbox == "none", "profile " .. c[1] .. ": sandbox none")
end

-- Golden mode (BTEST-19): a gate run says which code judged it, and an overlay
-- module costs it its pass.
do
  local function gate(...)
    local out, code = boggart({ ... })
    local okd, v = pcall(json.decode, out)
    return okd and type(v) == "table" and v or { harness = {} }, code, out
  end
  local a, code, out = gate("test", "--profile", "pass", "--mode", "gate", "--json")
  ok(code == 0 and a.status == "pass", "a gate run with no overlay passes: " .. out:sub(1, 300))
  ok(a.harness.golden == true and a.harness.state == "golden", "and is golden")
  ok(type(a.harness_digest) == "string" and a.harness_digest:match("^%x+$") and #a.harness_digest == 64,
     "with a harness digest (" .. tostring(a.harness_digest) .. ")")
  local b = gate("test", "--profile", "pass", "--mode", "gate", "--json")
  ok(b.harness_digest == a.harness_digest, "the same binary gives the same digest")

  assert(sys.mkdir_p(home .. "/lua"))
  -- a tool's kept revisions are history: no loader reads a dot directory
  sys.mkdir_p(home .. "/lua/tools/.revisions/t_1")
  local rev = assert(io.open(home .. "/lua/tools/.revisions/t_1/000001-aa.lua", "w"))
  rev:write("return {}\n"); rev:close()
  local r = gate("test", "--profile", "pass", "--mode", "gate", "--json")
  ok(r.status == "pass" and r.harness.state == "golden",
     "a tool's revision history is not an overlay: " .. tostring(r.reasons and r.reasons[1]))
  local mod = home .. "/lua/zz_overlay_fixture.lua"
  local f = assert(io.open(mod, "w")); f:write("return { f = function() end }\n"); f:close()
  local v
  v, code, out = gate("test", "--profile", "pass", "--mode", "gate", "--json")
  ok(v.harness.state == "overlaid" and v.harness.golden == false, "an overlay module: harness overlaid: " .. out:sub(1, 300))
  ok(v.status == "inconclusive" and code == 2, "and the gate is inconclusive (exit " .. tostring(code) .. ")")
  ok(v.reasons and tostring(v.reasons[1]):find("zz_overlay_fixture.lua", 1, true), "naming the file")
  ok(testrun.validate(v), "in a valid schema 1 record")
  v, code = gate("test", "--profile", "fail", "--mode", "gate", "--json")
  ok(v.status == "fail" and code == 1, "a fail is still a fail")
  v, code = gate("test", "--profile", "pass", "--json")
  ok(v.status == "pass" and v.harness.state == "overlaid", "loop mode passes and says overlaid")
  out, code = boggart({ "test", "--profile", "pass", "--mode", "gate", "--json" }, nil, true)
  ok(code == 0 and json.decode(out).harness.state == "golden",
     "safe mode loads no overlay, so its gate counts: " .. out:sub(1, 300))
  os.remove(mod)

  -- self-modification is refused while a gate runs, and only then
  local golden = require("testrun.golden")
  local tools = require("tools")
  local def = { name = "golden_probe", description = "x", lua = "return 'x'" }
  local during = golden.run(function() return tools.run("define_tool", def) end)
  ok(tostring(during):find("gate test run", 1, true) and not tools.registry.golden_probe,
     "define_tool is refused during a gate run: " .. tostring(during))
  ok(not pcall(golden.run, function() error("x") end) and golden.refusal("define_tool") == nil,
     "and allowed again after one, even one that raised")
end

-- The human summary on a failing run names the suite and points at verdict.json.
do
  local out, code = boggart({ "test", "--profile", "fail" })
  ok(code == 1, "summary run exits 1")
  ok(out:find("testrun FAIL", 1, true) and out:find("bad", 1, true) and out:find("verdict.json", 1, true),
     "summary names the status, the failing suite and verdict.json")
  local n = 0
  for _ in out:gmatch("[^\n]+") do n = n + 1 end
  ok(n <= 40, "summary is at most 40 lines")
end

-- --suite / --label narrow; an undeclared suite is an error.
do
  local out, code = boggart({ "test", "--suite", "maker", "--json" })
  local okd, v = pcall(json.decode, out)
  ok(code == 0 and okd and #v.suites == 1 and v.suites[1].name == "maker", "--suite runs only that suite")
  ok(sys.stat(proj .. "/created_by_suite") == "file", "the selected suite ran")
  ok(okd and v.selection.requested and v.selection.requested.suites[1] == "maker",
     "the verdict records the requested selection")
  out, code = boggart({ "test", "--label", "bad", "--json" })
  okd, v = pcall(json.decode, out)
  ok(code == 1 and okd and #v.suites == 1 and v.suites[1].name == "bad", "--label selects by label")
  out, code = boggart({ "test", "--suite", "nope" })
  ok(code == 2 and out:find("no suite 'nope'", 1, true), "an undeclared --suite is exit 2 naming it")
  out, code = boggart({ "test", "--frobnicate" })
  ok(code == 2 and out:find("usage", 1, true), "a usage error is exit 2 with the usage")
end

-- --explain-env: names, never values.
do
  local out, code = boggart({ "test", "--explain-env", "--suite", "good" })
  ok(code == 0, "--explain-env exits 0")
  ok(out:find("dropped: FAKE_API_KEY (secret)", 1, true), "--explain-env lists FAKE_API_KEY as a dropped secret")
  ok(not out:find(SECRET, 1, true), "--explain-env never prints the secret's value")
  ok(out:find("TEST_REPORT", 1, true) and out:find("HOME", 1, true), "--explain-env lists the names a step gets")
  local jout = boggart({ "test", "--explain-env", "--json" })
  ok(not jout:find(SECRET, 1, true), "--explain-env --json never prints the secret's value")
end

-- No manifest anywhere up the tree: exit 2, nothing run.
do
  -- outside the checkout: Boggart's own boggart.tests.lua is above build/
  local bare = os.tmpname() .. "_no_manifest"
  assert(sys.mkdir_p(bare))
  local out, code = boggart({ "test" }, bare)
  sys.rmtree(bare)
  ok(code == 2 and out:find("no boggart.tests.lua", 1, true), "no manifest: exit 2 naming the file")
end

-- Only the bare word is the verb: one argv "test the parser" is a prompt,
-- which with no credentials stops at the provider, not in the test runner.
do
  local out = boggart({ "test the parser" })
  ok(not out:find("boggart test:", 1, true) and not out:find("testrun ", 1, true),
     "\"test the parser\" is not the test verb")
  ok(out:find("credentials", 1, true) ~= nil, "\"test the parser\" goes to an agent session (" .. out:sub(1, 200) .. ")")
end

-- A deep build directory must not push the file name off the end of the line.
do
  local report = require("testrun.report")
  local deep = "/" .. string.rep("d", 400) .. "/verdict.json"
  local line = report._path_line("verdict: ", deep)
  ok(#line <= report.MAX_LINE and line:sub(-#"/verdict.json") == "/verdict.json",
     "a long verdict path keeps its file name (" .. #line .. " chars)")
end

pcall(sys.rmtree, base)
io.write(string.format("testrun_cli: %d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
