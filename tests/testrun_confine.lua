-- tests/testrun_confine.lua -- steps in the OS sandbox (lua/testrun/confine.lua,
-- docs/testrun.md "Confinement").
--
--   * network = "none": a suite cannot connect to 127.0.0.1, where another can;
--     the verdict says which sandbox held it and network_enforced = true;
--   * writes land in the run dir and in the declared outputs of a build and of what
--     a suite needs; not in the checkout, .git, another build's outputs or the home;
--   * an output that holds .git, a protected file or leaves the project, by its name
--     or through a link, and a cache that holds the checkout: nothing starts;
--   * an adapter's probe runs the project's program in the same sandbox;
--   * the user's credential files cannot be read;
--   * inside another sandbox, or with no backend: "best" runs and says none,
--     "required" is infra and starts nothing.
--   * Landlock: the verdict names its ABI, `none` is held by the socket filter on any ABI
--     and `localhost` on none (a stand-in for the kernel; the real one is
--     tests/jail_linux.lua's).
-- Skips (77) where the OS applies no sandbox here, and says why.
-- Run: boggart --eval tests/testrun_confine.lua (from the source root)
local uv, json, util, testrun = require("uv"), require("json"), require("util"), require("testrun")
local proc, confine, sched = require("proc"), require("testrun.confine"), require("testrun.sched")

local function run_at(root, src, opts)
  local m = assert(testrun.load_source(src, { root = root }))
  local o = { base = root .. "/../runs", disk_floor = 0, history = false, evidence = false }
  for k, v in pairs(opts or {}) do o[k] = v end
  return testrun.test(assert(testrun.plan(m, { profile = o.profile })), o)
end

-- This file again, started inside a jail: what a run says there.
if os.getenv("TRC_NESTED") then
  local root, out = os.getenv("TRC_NESTED"), {}
  for _, p in ipairs({ "best", "required" }) do
    local v = run_at(root, [[
      suite "s" { adapter = "exit", cmd = { "touch", "${root}/ran" }, network = "none" }
      profile "best" { sandbox = "best" }
      profile "required" { sandbox = "required" }]], { profile = p })
    out[p] = { status = v.status, sandbox = v.sandbox, network = v.network_enforced, unenforced = v.unenforced,
               reasons = v.reasons, ran = sys.stat(root .. "/ran") ~= nil }
    os.remove(root .. "/ran")
  end
  io.write("NESTED ", json.encode(out), "\n")
  os.exit(0)
end

local name, why = confine.available()
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trconf_" .. tostring(uv.hrtime())
local root = base .. "/project"
assert(sys.mkdir_p(root .. "/.git/hooks"))
local function read(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
local function suite(v, n, list) for _, s in ipairs(v[list or "suites"]) do if s.name == n then return s end end end
local function done()
  require("testrun.env").rmrun(base)
  io.write(string.format("testrun_confine: %d passed, %d failed\n", passed, failed))
  os.exit(failed == 0 and 0 or 1)
end

-- ---- 1. no backend: any platform --------------------------------------------------------
do
  local jail = require("jail")
  local backend = jail.backend
  jail.backend = function() return nil end
  local src = [[suite "s" { adapter = "exit", cmd = { "]] .. uv.exepath() .. [[", "--version" }, network = "none" }
    profile "best" { sandbox = "best" }
    profile "required" { sandbox = "required" }]]
  local v = run_at(root, src, { profile = "required" })
  ok(v.status == "infra" and v.sandbox == "none" and v.reasons[1]:find("requires a sandbox", 1, true),
    "required with no backend is infra: " .. v.status .. " " .. tostring(v.reasons[1]))
  ok(suite(v, "s").status == "not_run", "and starts nothing")
  v = run_at(root, src, { profile = "best" })
  ok(v.status == "pass" and v.sandbox == "none" and v.network_enforced == false, "best runs, and says none")
  ok(#v.unenforced == 1 and v.unenforced[1].field == "network", "with the network it did not hold listed")
  -- A Linux kernel, as far as this file can tell: the jail it would start is
  -- replaced by one that shows the policy and runs the command.
  local argv, caps, seen = jail.argv, sys.caps, {}
  jail.backend = function() return "landlock" end
  sys.caps = function() local c = caps(); c.jail, c.jail_abi = "landlock", 3; return c end
  jail.argv = function(prof, a) seen[#seen + 1] = prof; return a end
  local TRUE = '"' .. uv.exepath() .. '", "--version"'
  v = run_at(root, 'suite "s" { adapter = "exit", cmd = { ' .. TRUE .. ' }, network = "none" }')
  ok(v.sandbox == "landlock:v3" and v.network_enforced == true and seen[#seen].network == "deny",
    "Landlock is named with its ABI, and none is held below ABI 4 too: " .. tostring(v.sandbox))
  v = run_at(root, 'suite "s" { adapter = "exit", cmd = { ' .. TRUE .. ' }, network = "localhost" }')
  ok(v.status == "pass" and v.sandbox == "landlock:v3" and v.network_enforced == false and seen[#seen].network == "allow"
    and v.unenforced[1].reason:find("by port", 1, true), "localhost is not, and the reason is given")
  v = run_at(root, 'suite "s" { adapter = "exit", cmd = { ' .. TRUE .. ' }, network = "localhost" } profile "r" { sandbox = "required" }', { profile = "r" })
  ok(v.status == "infra" and suite(v, "s").status == "not_run", "so a required sandbox does not run it")
  local OUT = [[build "b" { cmd = { ]] .. TRUE .. [[ }, outputs = { %q } } suite "s" { adapter = "exit", needs = { "b" }, cmd = { ]] .. TRUE .. [[ }, network = "none" }]]
  v = run_at(root, OUT:format("new/lib"))
  ok(suite(v, "s").status == "error" and tostring(suite(v, "s").reasons[1]):find('declared as "new/lib/"', 1, true) ~= nil,
    "an output that is not there yet has to be a directory: " .. tostring(suite(v, "s").reasons[1]))
  v = run_at(root, OUT:format("new/lib/**"))
  ok(suite(v, "s").status == "pass" and sys.stat(root .. "/new/lib") == "dir" and seen[#seen].write_roots[2] == root .. "/new/lib",
    "and is made: " .. tostring(suite(v, "s").reasons[1]))
  jail.backend, jail.argv, sys.caps = backend, argv, caps
end
if not name then
  io.write("testrun_confine: the rest skipped: ", tostring(why), "\n")
  require("testrun.env").rmrun(base)
  os.exit(failed == 0 and 77 or 1)
end

-- ---- 2. the network ------------------------------------------------------------------------
do
  local srv = uv.new_tcp()
  assert(uv.tcp_bind(srv, "127.0.0.1", 0))
  assert(uv.listen(srv, 8, function() local c = uv.new_tcp(); uv.accept(srv, c); uv.close(c) end))
  local port = uv.tcp_getsockname(srv).port
  local function connect(net)
    return run_at(root, string.format([[suite "s" { adapter = "exit", cmd = { "/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/%d" }%s }]],
      port, net and (', network = "' .. net .. '"') or ""))
  end
  local v = connect("none")
  ok(v.status == "fail" and suite(v, "s").code == 1, "network = none: no connection to 127.0.0.1: " .. v.status)
  ok(v.sandbox == name and v.network_enforced == true, "the verdict says so: " .. tostring(v.sandbox))
  ok(#v.unenforced == 0 and testrun.validate(v), "nothing is left unenforced, and it validates")
  ok(suite(v, "s").sandbox == name and suite(v, "s").network_enforced == true, "its suite says the same")
  v = connect("any")
  ok(v.status == "pass" and v.sandbox == "none" and v.network_enforced == false, "network = any connects, unconfined: " .. v.status)
  v = connect("localhost")
  ok(v.status == "pass", "network = localhost connects: " .. v.status)
  ok(v.network_enforced == (name == "seatbelt"), "and is held where the OS can state it")
  uv.close(srv)
end

-- ---- 3. writes ----------------------------------------------------------------------------------
do
  local v = run_at(root, [[
    project "p" { protect = { "tests/**" }, caches = { "]] .. base .. [[/cache" } }
    build "lib" { cmd = "mkdir -p build && echo x > build/lib && if echo x > src.txt; then exit 3; fi", outputs = { "build/**" } }
    build "doc" { cmd = "mkdir -p site && echo x > site/index", outputs = { "site/" } }
    suite "inside" { adapter = "exit", needs = { "lib" }, network = "none",
      cmd = "set -e; echo x > ${run.tmp}/a; echo x > $HOME/b; echo x > ${run.out}/c; echo x > build/log; mkdir -p ]] .. base .. [[/cache; echo x > ]] .. base .. [[/cache/d" }
    suite "home" { adapter = "exit", cmd = { "touch", "]] .. base .. [[/outside.txt" } }
    suite "git" { adapter = "exit", cmd = { "touch", "${root}/.git/hooks/post-commit" } }
    suite "checkout" { adapter = "exit", cmd = { "touch", "${root}/made" } }
    suite "notmine" { adapter = "exit", needs = { "lib" }, cmd = { "touch", "${root}/site/made" } }
    suite "missing" { adapter = "exit", cmd = { "no-such-program-here" } }
    profile "gate" { sandbox = "required" }]], { profile = "gate" })
  ok(suite(v, "lib", "builds").status == "pass" and read(root .. "/build/lib") == "x\n" and not read(root .. "/src.txt"),
    "a build writes its outputs and not the source: " .. tostring(suite(v, "lib", "builds").tail))
  ok(suite(v, "inside").status == "pass", "a suite writes in its run dir, its build's outputs and the caches: " .. tostring(suite(v, "inside").tail))
  for n, file in pairs({ home = base .. "/outside.txt", git = root .. "/.git/hooks/post-commit", checkout = root .. "/made", notmine = root .. "/site/made" }) do
    ok(suite(v, n).status == "fail" and sys.stat(file) == nil, n .. ": the write is refused: " .. suite(v, n).status)
  end
  ok(suite(v, "missing").status == "error" and tostring(suite(v, "missing").reasons[1]):find("did not start", 1, true),
    "a program that is not there is an error, not a failure: " .. tostring(suite(v, "missing").reasons[1]))
  ok(v.sandbox == name and v.network_enforced == false, "one sandbox for every step; the network was not asked for by all")
end

-- ---- 4. policies that are refused --------------------------------------------------------------------
do
  assert(sys.mkdir_p(base .. "/elsewhere"))
  assert(uv.fs_symlink(base .. "/elsewhere", root .. "/link"))
  assert(uv.fs_symlink(root .. "/.git", root .. "/gitlink"))
  for _, c in ipairs({ { ".", "whole project" }, { "**", "whole project" }, { ".git/hooks", ".git" }, { ".GIT/hooks", ".git" },
      { "../elsewhere", "outside" }, { "link/**", "outside" }, { "gitlink", ".git" }, { "tests/out", "protected" },
      { "deep", "protected" }, { "pytest.ini", "protected" } }) do
    local v = run_at(root, string.format([[project "p" { protect = { "tests/**", "deep/golden/*.txt" } }
      build "b" { cmd = "touch ${root}/ran", outputs = { %q } }
      suite "s" { adapter = "exit", cmd = { "true" }, needs = { "b" } }
      profile "p" { sandbox = "best" }]], c[1]), { profile = "p" })
    local b = suite(v, "b", "builds")
    ok(b.status == "error" and tostring(b.reasons[1]):find(c[2], 1, true) and v.status ~= "pass" and not sys.stat(root .. "/ran"),
      "output " .. c[1] .. " is refused: " .. tostring(b.reasons[1]))
  end
  local base_dir = base .. "/runs"
  for _, c in ipairs({ { "/", "holds" }, { base, "holds" }, { root, "holds" }, { root .. "/.git", "in the project" }, { "cache", "absolute" }, { base_dir .. "/x", "is in" } }) do
    local v = run_at(root, string.format([[project "p" { caches = { %q } }
      suite "s" { adapter = "exit", cmd = { "true" }, network = "none" }]], c[1]))
    ok(suite(v, "s").status == "error" and tostring(suite(v, "s").reasons[1]):find(c[2], 1, true),
      "cache " .. c[1] .. " is refused: " .. tostring(suite(v, "s").reasons[1]))
  end
end

-- ---- 5. the probe, and the credentials -----------------------------------------------------------------
do
  assert(util.write_file(root .. "/tool.sh", "touch " .. root .. "/probed; exit 0\n"))
  sched.adapters.probing = { name = "probing", trust = "parsed", argv = function() return { "true" } end,
    probe = function(_, x) return x.run({ "sh", root .. "/tool.sh" }).code == 0 end,
    parse = function() local c = require("testrun.adapters.common"); local r = c.result("parsed"); c.add(r, { id = "t", status = "pass" }); return r end }
  run_at(root, 'suite "s" { adapter = "probing", network = "none" }')
  ok(sys.stat(root .. "/probed") == nil, "a probe runs in the sandbox too")
  sched.adapters.probing = nil

  if name == "seatbelt" then
    local home = os.getenv("HOME")
    local me = base .. "/home"
    assert(sys.mkdir_p(me .. "/.aws"))
    assert(util.write_file(me .. "/.aws/credentials", "not a real one\n"))
    uv.os_setenv("HOME", me)
    local function cat(net) return run_at(root, string.format([[suite "s" { adapter = "exit", network = %q, cmd = "cat %s/.aws/credentials && echo x > $HOME/.env && cat $HOME/.env" }]], net, me)) end
    ok(cat("any").status == "pass", "an unconfined suite reads the user's credentials")
    ok(cat("none").status == "fail", "a confined one does not")
    ok(run_at(root, [[suite "s" { adapter = "exit", network = "none", cmd = "echo x > $HOME/.env && cat $HOME/.env" }]]).status == "pass",
      "and it can have a .env of its own")
    uv.os_setenv("HOME", home)
  end
end

-- ---- 6. inside another sandbox ------------------------------------------------------------------------------
if name == "seatbelt" then
  local r = proc.run{ argv = { "env", "TRC_NESTED=" .. root, uv.exepath(), "jail", "--profile",
    json.encode({ write_roots = { "/" }, network = "allow" }), "--", uv.exepath(), "--eval", "tests/testrun_confine.lua" }, timeout_s = 120 }
  local okd, n = pcall(json.decode, tostring(r.out):match("NESTED ([^\n]*)") or "")
  ok(okd and type(n) == "table" and n.best, "the nested run answers: " .. tostring(r.out):sub(-400))
  if okd and type(n) == "table" and n.best then
    ok(n.best.status == "pass" and n.best.ran and n.best.sandbox == "none" and n.best.network == false and #n.best.unenforced == 1,
      "nested, best runs and says sandbox = none")
    ok(n.required.status == "infra" and not n.required.ran and n.required.sandbox == "none", "nested, required is infra and runs nothing: "
      .. tostring(n.required.reasons[1]))
  end
end
done()
