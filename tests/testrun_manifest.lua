-- tests/testrun_manifest.lua -- the data-only test manifest, boggart.tests.lua
-- (BTEST-4).
--
-- A manifest is Lua run in an empty _ENV: the DSL verbs (project, build,
-- suite, when, profile), string/table/math and a read-only `host`. No io, os,
-- require or load, under an instruction and a memory cap. The verbs only
-- append declarations; testrun.plan turns them into ordered builds and suites.
-- These cases pin the acceptance criteria:
--   * io.open / os.execute fail to load, naming the global;
--   * an infinite loop and an unbounded allocation are stopped by the caps;
--   * the same manifest loads to an identical plan and manifest_digest;
--   * when{'os:macos'}{...} applies only on macos and leaks into nothing later;
--   * '${unknown}' is a load error, '%{...}' stays literal, a missing build is a
--     plan error;
--   * boggart.tests.lua at a git root is not ignored by Boggart's .gitignore.
-- Run: boggart --eval tests/testrun_manifest.lua
local testrun = require("testrun")
local tools = require("tools")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function has(s, needle) return type(s) == "string" and s:find(needle, 1, true) ~= nil end

local ROOT = "/proj"
local function load(src, opts)
  opts = opts or {}
  opts.root = opts.root or ROOT
  return testrun.load_source(src, opts)
end

-- ---- a well-formed manifest ---------------------------------------------------
local GOOD = [[
project "invoice-svc" {
  env_allow = { "CARGO_HOME", "RUSTUP_HOME" },
  protect   = { "tests/**", "conftest.py" },
}

build "debug" {
  cmd = { "cargo", "build", "--locked", "--tests" },
  inputs = { "src/**", "Cargo.lock" },
  size = "medium",
}

suite "unit" {
  adapter = "nextest", needs = { "debug" }, args = { "--profile", "ci" },
  size = "medium", labels = { "quick", "gate" }, min_tests = 1, retries = 2,
  locks = { "port:5432" }, network = "none",
}

suite "spec"  { adapter = "boggart", files = "spec/**/*_spec.lua", size = "small", labels = { "quick", "gate" } }
suite "guard" { adapter = "exit", cmd = "make lint-violation-fixture > ${run.out}/lint.txt", expect = "fail", labels = { "gate" } }

when { "os:macos" } { suite "unit" { env = { DYLD_FALLBACK_LIBRARY_PATH = "${run.home}/lib" } } }

suite "later" { adapter = "exit", cmd = { "true" }, labels = { "gate" } }

profile "quick" { labels = { "quick" }, retries = 0 }
profile "gate"  { labels = { "gate" }, flaky = "inconclusive", no_tests = "fail" }
]]

local m, err = load(GOOD)
ok(m ~= nil, "a well-formed manifest loads: " .. tostring(err))
if m then
  ok(m.project and m.project.name == "invoice-svc", "project name is recorded")
  local p, perr = testrun.plan(m, { host = { os = "linux" } })
  ok(p ~= nil, "the manifest plans: " .. tostring(perr))
  if p then
    ok(#p.builds == 1 and p.builds[1].name == "debug", "one build, in order")
    local names = {}
    for i, s in ipairs(p.suites) do names[i] = s.name end
    ok(table.concat(names, ",") == "unit,spec,guard,later", "suites keep declaration order: " .. table.concat(names, ","))
    ok(p.suites[1].argv == nil and p.suites[1].adapter == "nextest", "an adapter suite with no cmd has no argv")
    ok(p.suites[3].trust == "shell" and p.suites[3].argv[1] == "sh" and p.suites[3].argv[2] == "-c",
      "a string command runs via sh -c and is stamped trust='shell'")
    ok(p.builds[1].trust == nil and p.builds[1].argv[1] == "cargo", "an argv command is not stamped shell")
    ok(type(p.manifest_digest) == "string" and #p.manifest_digest == 64, "plan carries a sha256 manifest_digest")
  end
  -- a profile selects suites by label and only the builds they need
  local q = testrun.plan(m, { host = { os = "linux" }, profile = "quick" })
  ok(q and #q.suites == 2 and q.suites[1].name == "unit" and q.suites[2].name == "spec",
    "profile quick selects the quick-labelled suites")
  ok(q and #q.builds == 1, "profile quick keeps the build its suites need")
  local g = testrun.plan(m, { host = { os = "linux" }, profile = "gate" })
  ok(g and g.profile and g.profile.flaky == "inconclusive", "the selected profile is in the plan")
  local _, uerr = testrun.plan(m, { profile = "nope" })
  ok(has(uerr, "nope"), "an unknown profile is a plan error naming it: " .. tostring(uerr))
end

-- ---- criterion 1: no io / os / require / load -------------------------------------
do
  local _, e1 = load([[ local f = io.open("/etc/passwd") ]])
  ok(has(e1, "'io'"), "io.open fails to load, naming io: " .. tostring(e1))
  local _, e2 = load([[ os.execute("touch /tmp/pwned") ]])
  ok(has(e2, "'os'"), "os.execute fails to load, naming os: " .. tostring(e2))
  local _, e3 = load([[ local x = require("json") ]])
  ok(has(e3, "'require'"), "require is not available: " .. tostring(e3))
  local _, e4 = load([[ load("return 1")() ]])
  ok(has(e4, "'load'"), "load is not available: " .. tostring(e4))
  local _, e5 = load([[ dofile("x.lua") ]])
  ok(has(e5, "'dofile'"), "dofile is not available: " .. tostring(e5))
  local _, e6 = load([[ x = 1 ]])
  ok(has(e6, "'x'"), "assigning a global is refused, naming it: " .. tostring(e6))
  local _, e7 = load([[ host.os = "windows" ]])
  ok(e7 ~= nil, "host is read-only")
  local _, e8 = load("\27Lua")
  ok(e8 ~= nil, "a binary chunk is refused")
  local _, e9 = load([[ local s = ("x"):rep(10) ; return string.dump ]])
  ok(e9 == nil, "string methods work inside a manifest: " .. tostring(e9))
  local _, e10 = load([[ string.dump(function() end) ]])
  ok(e10 ~= nil, "string.dump is refused")
  local _, e11 = load([[ local r = math.random() ]])
  ok(e11 ~= nil, "math.random is refused (a manifest must be deterministic)")
end

-- ---- criterion 2: instruction and memory caps -------------------------------------
do
  local t0 = os.clock()
  local _, e1, kind1 = load([[ while true do end ]])
  ok(has(e1, "instruction"), "an infinite loop is stopped by the instruction cap: " .. tostring(e1))
  ok(kind1 == "timeout", "the loop's error kind is timeout: " .. tostring(kind1))
  ok(os.clock() - t0 < 30, "the loop is stopped promptly")
  local _, e1b = load([[ local function f() return f() end f() ]])
  ok(e1b ~= nil and (has(e1b, "instruction")), "an infinite tail-call is stopped too: " .. tostring(e1b))

  local _, e2, kind2 = load([[ local s = "x" while true do s = s .. s end ]])
  ok(e2 ~= nil and (has(e2, "alloc") or has(e2, "MB") or has(e2, "memory")),
    "unbounded string growth is stopped by the memory cap: " .. tostring(e2))
  ok(kind2 == "resource", "the allocation error kind is resource: " .. tostring(kind2))
  local _, e3, kind3 = load([[ local t = {} while true do t[#t + 1] = { 1, 2, 3, 4, 5, 6, 7, 8 } end ]])
  ok(kind3 == "resource", "unbounded table growth is stopped by the memory cap: " .. tostring(e3))

  -- the host is fine afterwards
  local again = load([[ suite "a" { adapter = "exit", cmd = { "true" } } ]])
  ok(again ~= nil, "a manifest loads normally after a capped one")
  local _, big = load(string.rep(" ", testrun.LIMITS.source_bytes + 1))
  ok(has(big, "bytes"), "an oversized manifest is refused before it runs: " .. tostring(big))

  -- A C call is a handful of instructions however long it runs, so the
  -- instruction cap alone let this spin for about a minute. The wall-clock
  -- deadline stops it (shortened here so the suite stays quick).
  local uv = require("uv")
  local saved = testrun.LIMITS.wall_ms
  ok(type(saved) == "number" and saved > 0, "the manifest has a wall-clock deadline: " .. tostring(saved))
  testrun.LIMITS.wall_ms = 500
  local w0 = uv.hrtime()
  local _, ew, kindw = load([[ local s = ("x"):rep(16 * 1024 * 1024 - 1) while true do s:find("y", 1, true) end ]])
  local took = (uv.hrtime() - w0) / 1e6
  testrun.LIMITS.wall_ms = saved
  ok(kindw == "timeout" and has(ew, "deadline"), "a C-heavy loop is stopped by the deadline: " .. tostring(ew))
  ok(took < 5000, string.format("the deadline stops it promptly (%.0f ms)", took))

  -- The kind comes from the limit that stopped the chunk, not from the text.
  local _, er, kindr = load([[ local s = ("x"):rep(20e6) ]])
  ok(kindr == "resource", "a native size bound is kind resource: " .. tostring(kindr) .. " " .. tostring(er))
  local _, ef, kindf = load([[ error("restricted allocation budget exhausted", 0) ]])
  ok(kindf == "runtime" and has(ef, "allocation budget"), "a manifest cannot raise its way to kind resource: " .. tostring(kindf))
  local _, ef2, kindf2 = load([[ error("restricted native call: rep output bound exceeded", 0) ]])
  ok(kindf2 == "runtime", "a forged native refusal is still kind runtime: " .. tostring(kindf2) .. " " .. tostring(ef2))
  local _, ep, kindp = load([[ local x = string.format("%p", {}) ]])
  ok(kindp == "runtime" and ep ~= nil, "a refused (not oversized) native call stays kind runtime: " .. tostring(kindp))
end

-- ---- criterion 3: deterministic plan and digest -----------------------------------
do
  local SRC = GOOD .. [[
local extra = { zeta = 1, alpha = 2, mid = 3, beta = 4, omega = 5 }
for k in pairs(extra) do suite ("gen_" .. k) { adapter = "exit", cmd = { "echo", k } } end
]]
  local a = assert(load(SRC))
  local b = assert(load(SRC))
  local pa = assert(testrun.plan(a, { host = { os = "linux" } }))
  local pb = assert(testrun.plan(b, { host = { os = "linux" } }))
  ok(pa.manifest_digest == pb.manifest_digest, "manifest_digest is identical across loads")
  ok(pa.plan_digest == pb.plan_digest, "plan_digest is identical across loads")
  ok(testrun.encode(pa) == testrun.encode(pb), "the encoded plans are byte-identical")
  local names = {}
  for _, s in ipairs(pa.suites) do if s.name:sub(1, 4) == "gen_" then names[#names + 1] = s.name end end
  ok(table.concat(names, ",") == "gen_alpha,gen_beta,gen_mid,gen_omega,gen_zeta",
    "pairs() in a manifest iterates in sorted order: " .. table.concat(names, ","))
  local c = assert(load(SRC .. "\n-- a comment\n"))
  ok(testrun.plan(c, { host = { os = "linux" } }).manifest_digest ~= pa.manifest_digest,
    "a changed manifest changes the digest")
  ok(testrun.plan(a, { host = { os = "macos" } }).plan_digest ~= pa.plan_digest,
    "the plan digest depends on the host the plan was made for")
end

-- ---- determinism holes: next, reference keys, addresses ---------------------------
do
  -- Lua seeds its string hash per process, so `next` walks a table in a
  -- different order in each process. It is not in the manifest's _ENV.
  local _, en = load([[ local t = { a = 1 } for k in next, t do end ]])
  ok(has(en, "'next'"), "next is not available in a manifest: " .. tostring(en))
  local _, ek = load([[ for k in pairs({ [{}] = 1 }) do end ]])
  ok(has(ek, "keys"), "pairs over a table-keyed table is refused: " .. tostring(ek))
  local _, ef = load([[ for k in pairs({ [function() end] = 2 }) do end ]])
  ok(ef ~= nil, "pairs over a function-keyed table is refused")
  local mixed = assert(load([[
local t = { [3] = "n3", [1] = "n1", b = "sb", a = "sa", [true] = "t", [false] = "f" }
local order = {}
for k, v in pairs(t) do order[#order + 1] = v end
suite (table.concat(order, "-")) { adapter = "exit", cmd = { "true" } }
]]))
  ok(mixed.decls[1].name == "n1-n3-sa-sb-f-t", "pairs orders numbers, strings, then booleans: " .. tostring(mixed.decls[1].name))
  local _, et = load([[ suite (tostring({})) { adapter = "exit", cmd = { "true" } } ]])
  ok(has(et, "tostring"), "tostring of a table (an address) is refused: " .. tostring(et))
  local plain = assert(load([[ suite (tostring(12) .. tostring(true)) { adapter = "exit", cmd = { "true" } } ]]))
  ok(plain.decls[1].name == "12true", "tostring of a plain value works")
end

-- ---- criterion 4: scoped when -------------------------------------------------------
do
  local SRC = [[
suite "unit" { adapter = "exit", cmd = { "true" }, env = { A = "1" } }
when { "os:macos" } {
  suite "unit" { env = { DYLD = "${run.home}/lib" } },
  build "b" { cmd = { "make" } },
  timeout_mult = 3,
}
suite "later" { adapter = "exit", cmd = { "true" } }
when { "os:linux" } { when { "tier:asan" } { suite "later" { env = { ASAN = "1" } } } }
]]
  local m = assert(load(SRC))
  local mac = assert(testrun.plan(m, { host = { os = "macos" } }))
  local lin = assert(testrun.plan(m, { host = { os = "linux" } }))
  local function suite(p, n) for _, s in ipairs(p.suites) do if s.name == n then return s end end end
  ok(suite(mac, "unit").env.DYLD == "${run.home}/lib" and suite(mac, "unit").env.A == "1",
    "on macos the when block merges into suite unit")
  ok(suite(lin, "unit").env.DYLD == nil and suite(lin, "unit").env.A == "1",
    "on linux suite unit is untouched")
  ok(#mac.builds == 1 and #lin.builds == 0, "a build declared only under when exists only when it applies")
  ok(mac.settings.timeout_mult == 3 and lin.settings.timeout_mult == nil,
    "a when-scoped setting applies only when its condition holds")
  ok(suite(mac, "later").env == nil or next(suite(mac, "later").env) == nil,
    "nothing from the macos block leaks into a later declaration")
  ok(suite(lin, "later").env == nil or suite(lin, "later").env.ASAN == nil,
    "nested when needs both conditions (no tier given)")
  local asan = assert(testrun.plan(m, { host = { os = "linux" }, cell = { tier = "asan" } }))
  ok(suite(asan, "later").env.ASAN == "1", "nested when applies when both conditions hold")
  local _, e = load([[ when { "planet:mars" } { suite "x" { adapter = "exit" } } ]])
  ok(has(e, "planet"), "an unknown when key is a load error: " .. tostring(e))
  -- the real host is the default
  local real = assert(testrun.plan(m))
  ok((sys.caps().name == "macos") == (suite(real, "unit").env.DYLD ~= nil), "the default host is sys.caps()")
end

-- ---- criterion 5: tokens, %{...} and missing builds ----------------------------------
do
  local _, e1 = load([[ suite "x" { adapter = "exit", cmd = { "echo", "${unknown}" } } ]])
  ok(has(e1, "${unknown}"), "'${unknown}' is a load error naming it: " .. tostring(e1))
  local _, e1b = load([[ suite "x" { adapter = "exit", cmd = "echo ${HOME}" } ]])
  ok(has(e1b, "${HOME}"), "a shell-style ${VAR} is not a token and is refused: " .. tostring(e1b))
  local _, e1c = load([[ suite "x" { adapter = "exit", cmd = { "echo", "${root" } } ]])
  ok(e1c ~= nil, "an unterminated token is a load error")
  local m = assert(load([[
suite "x" { adapter = "exit", cmd = { "echo", "%{os.execute('touch /tmp/pwned')}", "${root}/a", "$TEST_REPORT", "$HOME" } }
]]))
  local p = assert(testrun.plan(m, { host = { os = "linux" } }))
  local argv = p.suites[1].argv
  ok(argv[2] == "%{os.execute('touch /tmp/pwned')}", "a %{...} string is kept literally")
  ok(argv[3] == "${root}/a" and argv[4] == "$TEST_REPORT", "known tokens are kept for the runner to expand")
  local x = testrun.expand(argv[2], { root = "/r" })
  ok(x == argv[2], "expand leaves %{...} alone and evaluates nothing")
  ok(testrun.expand("${root}/a ${cell.os} $TEST_REPORT $HOME", { root = "/r", ["cell.os"] = "linux", TEST_REPORT = "/o/r.xml" })
     == "/r/a linux /o/r.xml $HOME", "expand substitutes the fixed tokens only")
  local _, e2 = testrun.plan(assert(load([[ suite "x" { adapter = "exit", cmd = { "true" }, needs = { "missing" } } ]])))
  ok(has(e2, "missing"), "a suite needing a missing build is a plan error naming it: " .. tostring(e2))
  local _, e3 = load([[ suite "x" { adapter = "exit", colour = "red" } ]])
  ok(has(e3, "colour"), "an unknown field is a load error naming it: " .. tostring(e3))
  local _, e4 = load([[ suite "x" { adapter = "exit" } suite "x" { adapter = "exit" } ]])
  ok(has(e4, "x"), "a duplicate suite is a load error: " .. tostring(e4))
  local _, e5 = load([[ suite "x" { adapter = "exit", cmd = { "a", 1 } } ]])
  ok(e5 ~= nil, "a non-string argv element is a load error")
  local _, e6 = load([[ suite "x" { adapter = "exit", size = "huge" } ]])
  ok(has(e6, "huge"), "an unknown size is a load error: " .. tostring(e6))
  local _, e7 = testrun.plan(assert(load([[ when { "os:linux" } { suite "only" { adapter = "exit", cmd = { "true" }, env = { A = "1" } } } ]])), { host = { os = "linux" } })
  ok(e7 == nil, "a suite declared only under when is a whole declaration when it applies: " .. tostring(e7))
  local _, e8 = testrun.plan(assert(load([[ suite "x" { cmd = { "true" } } ]])))
  ok(has(e8, "adapter"), "a suite with no adapter is a plan error: " .. tostring(e8))
  local _, e9 = testrun.plan(assert(load([[ suite "x" { adapter = "exit" } ]])))
  ok(has(e9, "cmd"), "an exit suite with no cmd is a plan error: " .. tostring(e9))
  local _, e10 = load([[ suite "x" ]])
  ok(has(e10, "without a body"), "a verb with no body is a load error: " .. tostring(e10))
end

-- ---- loading from a project root ------------------------------------------------------
local tmp = sys.tmpdir() .. "/bog_trman_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
sys.mkdir_p(tmp)
do
  local f = assert(io.open(tmp .. "/" .. testrun.MANIFEST, "w")); f:write(GOOD); f:close()
  local m1, e1 = testrun.load(tmp)
  ok(m1 ~= nil and m1.root == tmp and m1.path == tmp .. "/boggart.tests.lua", "testrun.load(root) reads boggart.tests.lua: " .. tostring(e1))
  local _, e2 = testrun.load(tmp .. "/nope")
  ok(has(e2, "boggart.tests.lua"), "a missing manifest is an error naming the file: " .. tostring(e2))
  local _, e3 = load([[ suite "x" { adapter = "exit" } error("boom") ]])
  ok(has(e3, "boom") and has(e3, "tests:"), "a runtime error names the manifest chunk: " .. tostring(e3))
end

-- ---- the same plan in separate processes ---------------------------------------------
-- Two loads in one process share a hash seed, so they cannot show the order
-- drifting. Load the same manifest in fresh boggart processes and compare.
do
  local uv = require("uv")
  local exe = uv.exepath()
  local proj = tmp .. "/xproc"
  sys.mkdir_p(proj)
  local f = assert(io.open(proj .. "/" .. testrun.MANIFEST, "w"))
  f:write([[
local t = {}
for _, k in ipairs({ "kilo", "alpha", "lima", "echo", "bravo", "juliet", "golf", "delta", "india",
                     "charlie", "foxtrot", "hotel" }) do t[k] = #k end
for k, n in pairs(t) do suite ("s_" .. k) { adapter = "exit", cmd = { "echo", k }, labels = { "l" .. n } } end
]])
  f:close()
  local script = tmp .. "/xproc_plan.lua"
  f = assert(io.open(script, "w"))
  f:write(string.format([[
local testrun = require("testrun")
local m = assert(testrun.load(%q))
local p = assert(testrun.plan(m, { host = { os = "linux" } }))
local names = {}
for _, s in ipairs(p.suites) do names[#names + 1] = s.name end
io.write("PLAN ", p.plan_digest, " ", table.concat(names, ","), "\n")
]], proj))
  f:close()
  local function q(v) return "'" .. v:gsub("'", "'\\''") .. "'" end
  local seen = {}
  for i = 1, 3 do
    local r = sys.exec(q(exe) .. " --eval " .. q(script) .. " 2>&1", 30)
    local line = r and r.out and r.out:match("PLAN [^\n]+")
    ok(line ~= nil, "process " .. i .. " printed a plan: " .. tostring(r and (r.out or "") .. (r.err or "")))
    seen[#seen + 1] = line or ("none" .. i)
  end
  ok(seen[1] == seen[2] and seen[2] == seen[3], "three processes give the same plan_digest and suite order:\n  "
    .. table.concat(seen, "\n  "))
  ok(has(seen[1], "s_alpha,s_bravo,s_charlie,s_delta,s_echo,s_foxtrot,s_golf,s_hotel,s_india,s_juliet,s_kilo,s_lima"),
    "the suites are in sorted key order: " .. tostring(seen[1]))
end

-- ---- loading a file: regular file inside the root only -----------------------------
do
  local uv = require("uv")
  local outside = tmp .. "/outside"
  sys.mkdir_p(outside)
  local f = assert(io.open(outside .. "/secret.lua", "w")); f:write("SECRET_TOKEN_VALUE = = ="); f:close()
  local r1 = tmp .. "/r1"
  sys.mkdir_p(r1)
  assert(uv.fs_symlink(outside .. "/secret.lua", r1 .. "/" .. testrun.MANIFEST))
  local m1, e1, k1 = testrun.load(r1)
  ok(m1 == nil and has(e1, "symlink") and k1 == "io", "a manifest symlink that leaves the root is refused: " .. tostring(e1))
  ok(not has(e1, "SECRET_TOKEN_VALUE"), "the refused target's text is not quoted")

  local r2 = tmp .. "/r2"
  sys.mkdir_p(r2 .. "/ci")
  f = assert(io.open(r2 .. "/ci/tests.lua", "w")); f:write(GOOD); f:close()
  assert(uv.fs_symlink("ci/tests.lua", r2 .. "/" .. testrun.MANIFEST))
  local m2, e2 = testrun.load(r2)
  ok(m2 ~= nil, "a manifest symlink inside the root is followed: " .. tostring(e2))

  local r3 = tmp .. "/r3"
  sys.mkdir_p(r3 .. "/" .. testrun.MANIFEST)
  local m3, e3 = testrun.load(r3)
  ok(m3 == nil and has(e3, "not a regular file"), "a directory named boggart.tests.lua is refused: " .. tostring(e3))

  local r4 = tmp .. "/r4"
  sys.mkdir_p(r4)
  f = assert(io.open(r4 .. "/" .. testrun.MANIFEST, "w")); f:write(string.rep("-", testrun.LIMITS.source_bytes + 1)); f:close()
  local m4, e4, k4 = testrun.load(r4)
  ok(m4 == nil and k4 == "resource" and has(e4, "bytes"), "an oversized manifest file is refused by its size: " .. tostring(e4))
end

-- ---- criterion 6a: the manifest is not git-ignored ------------------------------------
do
  local git = io.popen("command -v git 2>/dev/null"):read("*l")
  if not git or git == "" then
    io.write("testrun_manifest: git not on PATH, skipping the check-ignore case\n")
  else
    local repo = tmp .. "/repo"
    sys.mkdir_p(repo .. "/.boggart")
    local src = assert(io.open(".gitignore")):read("a")
    local f = assert(io.open(repo .. "/.gitignore", "w")); f:write(src); f:close()
    f = assert(io.open(repo .. "/boggart.tests.lua", "w")); f:write(GOOD); f:close()
    f = assert(io.open(repo .. "/.boggart/tests.lua", "w")); f:write(GOOD); f:close()
    local function ign(path)
      local cmd = string.format("cd '%s' && GIT_CONFIG_NOSYSTEM=1 git -c core.excludesFile=/dev/null init -q . >/dev/null 2>&1 && "
        .. "GIT_CONFIG_NOSYSTEM=1 git -c core.excludesFile=/dev/null check-ignore -q '%s'", repo, path)
      local _, _, code = os.execute(cmd)
      return code
    end
    ok(ign("boggart.tests.lua") == 1, "git check-ignore exits 1 for boggart.tests.lua at the root")
    ok(ign(".boggart/tests.lua") == 0, "the rejected .boggart/tests.lua location would be ignored")
  end
end
sys.rmtree(tmp)

-- ---- Boggart's own manifest (BTEST-16) ------------------------------------------------
do
  local testrun = require("testrun")
  local m, err = testrun.load(".")
  ok(m ~= nil, "Boggart's own boggart.tests.lua loads: " .. tostring(err))
  local labels = assert(io.open("cmake/TestRegistration.cmake")):read("a")
  for _, name in ipairs({ "quick", "gate", "live" }) do
    local p, perr = testrun.plan(m or { suites = {}, profiles = {} }, { profile = name })
    local s = p and p.suites and p.suites[1]
    ok(s and #p.suites == 1 and s.name == name, "profile " .. name .. " selects its one suite: " .. tostring(perr))
    ok(labels:find("%f[%w]" .. name .. "%f[%W]"), "ctest has the label " .. name)
  end
end

-- ---- criterion 6b: run_bounded's budget is tools.bounded_call ----------------------------
do
  ok(type(tools.bounded_call) == "function", "tools.bounded_call is exported")
  local okc, a, b = tools.bounded_call(function(x, y) return x + y, "two" end, nil, 2, 3)
  ok(okc == true and a == 5 and b == "two", "bounded_call returns every result")
  local okl, msg, kind = tools.bounded_call(function() while true do end end, { instructions = 1e6, check_every = 10000 })
  ok(okl == false and kind == tools.ERR.timeout and has(msg, "instruction"), "bounded_call stops a loop at its own cap: " .. tostring(msg))
  local oke, emsg, ekind = tools.bounded_call(function() error("nope", 0) end)
  ok(oke == false and ekind == tools.ERR.runtime and emsg == "nope", "bounded_call reports a raised error as runtime")
  local okm, mmsg, mkind = tools.bounded_call(function() local s = "x" while true do s = s .. s end end, { memory_kb = 8 * 1024 })
  ok(okm == false and mkind == tools.ERR.resource, "bounded_call stops allocation at its own memory cap: " .. tostring(mmsg))
  local okf, _, fkind = tools.bounded_call(function() error("restricted allocation budget exhausted", 0) end)
  ok(okf == false and fkind == tools.ERR.runtime, "bounded_call does not classify by error text")
  local libs = tools.bounded_libs()
  local okr, rmsg, rkind = tools.bounded_call(function() return libs.string.rep("x", 20e6) end)
  ok(okr == false and rkind == tools.ERR.resource, "a native size bound is resource_limit: " .. tostring(rkind) .. " " .. tostring(rmsg))
  local uv = require("uv")
  local t0 = uv.hrtime()
  local okw, wmsg, wkind = tools.bounded_call(function()
    local s = libs.string.rep("x", 16 * 1024 * 1024 - 1)
    while true do libs.string.find(s, "y", 1, true) end
  end, { instructions = 2e6, wall_ms = 300, check_every = 1000 })
  local ms = (uv.hrtime() - t0) / 1e6
  ok(okw == false and wkind == tools.ERR.timeout and has(wmsg, "deadline"), "bounded_call honours wall_ms: " .. tostring(wmsg))
  ok(ms < 5000, string.format("the deadline stops the call promptly (%.0f ms)", ms))
  local okn = tools.bounded_call(function() return 1 end, { wall_ms = 1000 })
  ok(okn == true, "a call inside its deadline succeeds")
end

io.write(string.format("testrun_manifest: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
