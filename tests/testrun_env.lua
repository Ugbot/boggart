-- tests/testrun_env.lua -- children of a verification run get an exact,
-- allow-listed environment and a private HOME/TMPDIR (BTEST-2).
--
-- Before: proc.start passed no env, so every child inherited the whole parent
-- environment, API keys included, and verify_cmd.run went through the bash tool
-- with the user's real HOME. These cases pin the new contract:
--   * proc.start{argv, cwd, env} gives the child exactly `env`, nothing more;
--   * testrun.env.build refuses secret-looking names even when allow-listed and
--     reports them (names only, never values) in the dropped list;
--   * verify_cmd.run runs with that env under a per-run dir it removes after;
--   * the secret-name patterns live in one module (lua/secretish.lua).
-- POSIX only: the cases run `env`, `pwd` and `sh`, so Windows skips with 77.
-- Run: boggart --eval tests/testrun_env.lua
local caps = sys.caps()
if caps.shell_kind == "cmd" then
  io.write("testrun_env: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local uv = require("uv")
local proc = require("proc")
local tenv = require("testrun.env")
local secretish = require("secretish")
local vcmd = require("verify_cmd")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- A private store, so verify_cmd's run dirs land somewhere this test owns.
bog.userdir = sys.tmpdir() .. "/bog_trenv_" .. tostring(os.time()) .. "_" .. tostring(math.random(1, 1e9))
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

-- The parent carries credentials, as a developer's shell does.
assert(uv.os_setenv("FAKE_API_KEY", "fake-secret-value-1"))
assert(uv.os_setenv("BTEST_ALLOWED_TOKEN", "fake-secret-value-2"))
assert(uv.os_setenv("AWS_REGION_BTEST", "fake-secret-value-3"))
assert(uv.os_setenv("BTEST_PLAIN", "plain-value"))
assert(uv.os_setenv("BOGGART_BTEST_LEAK", "fake-boggart-value"))

local function has_name(list, name)
  for _, d in ipairs(list or {}) do if d.name == name then return d end end
  return nil
end

-- ---- secretish: the one definition --------------------------------------------
ok(secretish.is_secret("FAKE_API_KEY"), "*_KEY is secret")
ok(secretish.is_secret("GITHUB_TOKEN"), "*_TOKEN is secret")
ok(secretish.is_secret("DB_PASSWORD"), "*PASSWORD* is secret")
ok(secretish.is_secret("AWS_REGION"), "AWS_* is secret")
ok(secretish.is_secret("ANTHROPIC_BASE_URL"), "ANTHROPIC_* is secret")
ok(secretish.is_secret("OPENAI_ORG"), "OPENAI_* is secret")
ok(secretish.is_secret("GH_HOST"), "GH_* is secret")
ok(secretish.is_secret("my_secret_thing"), "match ignores case")
ok(not secretish.is_secret("PATH"), "PATH is not secret")
ok(not secretish.is_secret("HOME"), "HOME is not secret")
ok(not secretish.is_secret("CARGO_HOME"), "CARGO_HOME is not secret")

-- SECRETISH is defined in exactly one module: no other harness file carries its
-- own copy of the pattern list.
do
  local copies = {}
  local function scan(dir)
    for _, name in ipairs(sys.listdir(dir) or {}) do
      local p = dir .. "/" .. name
      local kind = sys.stat(p)
      if kind == "dir" then scan(p)
      elseif name:match("%.lua$") then
        local f = io.open(p, "r")
        local src = f and f:read("a") or ""
        if f then f:close() end
        if src:find('"PASSWORD"', 1, true) and src:find('"CREDENTIAL"', 1, true) then
          copies[#copies + 1] = p
        end
      end
    end
  end
  scan("lua")
  ok(#copies == 1 and copies[1]:match("lua/secretish%.lua$") ~= nil,
    "the secret-name list exists only in lua/secretish.lua (found: " .. table.concat(copies, ", ") .. ")")
  local f = io.open("lua/tools.lua", "r")
  local src = f and f:read("a") or ""
  if f then f:close() end
  ok(src:find('require("secretish")', 1, true) ~= nil, "tools.lua takes its getenv filter from secretish")
end

-- ---- testrun.env.build ----------------------------------------------------------
local run = assert(tenv.mkrun(bog.userdir .. "/testrun"))
ok(sys.stat(run.dir) == "dir", "mkrun creates the run dir")
ok(sys.stat(run.home) == "dir" and sys.stat(run.tmp) == "dir", "mkrun creates home and tmp")
ok(run.home:sub(1, #run.dir) == run.dir and run.tmp:sub(1, #run.dir) == run.dir, "home/tmp sit under the run dir")

local env, report = tenv.build({
  run = run,
  allow = { "BTEST_ALLOWED_TOKEN", "AWS_REGION_BTEST", "BTEST_PLAIN", "BOGGART_BTEST_LEAK" },
  set = { MY_SUITE_FLAG = "1", SUITE_API_KEY = "nope" },
})
ok(env.PATH == os.getenv("PATH"), "PATH passes through")
ok(env.HOME == run.home, "HOME is the run's private home")
ok(env.TMPDIR == run.tmp and env.TEST_TMPDIR == run.tmp, "TMPDIR and TEST_TMPDIR are private")
ok(env.XDG_CONFIG_HOME and env.XDG_CONFIG_HOME:sub(1, #run.dir) == run.dir, "XDG_CONFIG_HOME is private")
ok(env.XDG_CACHE_HOME and env.XDG_CACHE_HOME:sub(1, #run.dir) == run.dir, "XDG_CACHE_HOME is private")
ok(env.TZ == "UTC" and env.LANG == tenv.lang(sys.caps()), "TZ and LANG are pinned")
if sys.caps().shell_kind ~= "cmd" and os.execute("command -v locale >/dev/null 2>&1") then
  local r = require("proc").run{ argv = { "locale", "charmap" }, env = env, timeout_s = 30 }
  ok(r.out:find("UTF-8", 1, true) ~= nil, "to a locale this system has: " .. env.LANG .. " is " .. r.out)
end
ok(env.GIT_CONFIG_NOSYSTEM == "1", "system git config is ignored")
ok(env.BTEST_PLAIN == "plain-value", "an allow-listed plain name passes")
ok(env.MY_SUITE_FLAG == "1", "an explicit set value passes")
ok(env.FAKE_API_KEY == nil, "a name that was never allow-listed is not passed")
ok(env.BTEST_ALLOWED_TOKEN == nil, "an allow-listed *_TOKEN is still refused")
ok(env.AWS_REGION_BTEST == nil, "an allow-listed AWS_* is still refused")
ok(env.SUITE_API_KEY == nil, "a secret-looking set name is refused too")
ok(env.BOGGART_BTEST_LEAK == nil, "BOGGART_* is stripped even when allow-listed")
do
  local d = has_name(report.dropped, "BTEST_ALLOWED_TOKEN")
  ok(d and d.reason == "secret", "the refused *_TOKEN is reported in the dropped list as secret")
  ok(has_name(report.dropped, "AWS_REGION_BTEST"), "the refused AWS_* is reported")
  ok(has_name(report.dropped, "SUITE_API_KEY"), "the refused set name is reported")
  local fk = has_name(report.dropped, "FAKE_API_KEY")
  ok(fk and fk.reason == "not allowed", "an inherited name that was not allowed is reported as not allowed")
  local leak = false
  for _, x in ipairs(report.dropped) do
    for _, v in pairs(x) do if tostring(v):find("fake%-secret%-value") then leak = true end end
  end
  ok(not leak, "the dropped list carries names, never values")
end

-- Windows stores PATH as "Path": with fold_case the lookup ignores case and
-- the child gets the allow-list's spelling. Exercised here with a fake parent,
-- since the real suite skips on Windows.
do
  local parent = { Path = "C:\\bin", windir = "C:\\Windows", Fake_Api_Key = "fake-secret-value-9", Other = "x" }
  local e3, r3 = tenv.build({ run = run, parent = parent, fold_case = true })
  ok(e3.PATH == "C:\\bin" and e3.Path == nil, "fold_case admits Path as PATH")
  ok(e3.WINDIR == "C:\\Windows", "fold_case admits windir as WINDIR")
  ok(not has_name(r3.dropped, "Path"), "fold_case does not report Path as dropped")
  local fk = has_name(r3.dropped, "Fake_Api_Key")
  ok(fk and fk.reason == "not allowed", "fold_case still drops names that were not allowed")
  local e4, r4 = tenv.build({ run = run, parent = parent, fold_case = true, allow = { "FAKE_API_KEY" } })
  ok(e4.FAKE_API_KEY == nil and e4.Fake_Api_Key == nil, "fold_case still refuses a secret allow-listed in another case")
  local fk4 = has_name(r4.dropped, "Fake_Api_Key")
  ok(fk4 and fk4.reason == "secret", "the folded secret is reported under the parent's spelling")
  local e5, r5 = tenv.build({ run = run, parent = parent, fold_case = false })
  ok(e5.PATH == nil and has_name(r5.dropped, "Path"), "without fold_case, Path is a different name")
end

-- mkrun without a base needs the store dir; it never falls back to a shared tmp.
do
  local saved = bog.userdir
  bog.userdir = nil
  local r, err = tenv.mkrun()
  bog.userdir = saved
  ok(r == nil and type(err) == "string", "mkrun with no base and no store dir fails: " .. tostring(err))
end

-- secret_ok admits a named secret on purpose and records why.
do
  local e2, r2 = tenv.build({ run = run, allow = { "BTEST_ALLOWED_TOKEN" },
                              secret_ok = { BTEST_ALLOWED_TOKEN = "suite talks to a fake server" } })
  ok(e2.BTEST_ALLOWED_TOKEN == "fake-secret-value-2", "secret_ok admits the named secret")
  ok(r2.secret_ok and r2.secret_ok.BTEST_ALLOWED_TOKEN == "suite talks to a fake server",
    "secret_ok is recorded with its reason")
end

-- ---- proc.start{argv, cwd, env} -------------------------------------------------
do
  local r = proc.start({ argv = { "env" }, env = env, timeout_s = 20 }):wait()
  ok(r.code == 0, "env runs from argv with a PATH lookup (code " .. tostring(r.code) .. ")")
  ok(not r.out:find("FAKE_API_KEY", 1, true), "the child does not see FAKE_API_KEY")
  ok(not r.out:find("fake-secret-value", 1, true), "no secret value reaches the child")
  ok(r.out:find("HOME=" .. run.home, 1, true) ~= nil, "the child sees the private HOME")
  ok(r.out:find("BTEST_PLAIN=plain-value", 1, true) ~= nil, "the child sees the allow-listed name")
  local n = 0
  for line in r.out:gmatch("[^\n]+") do if line:find("=", 1, true) then n = n + 1 end end
  local m = 0
  for _ in pairs(env) do m = m + 1 end
  ok(n == m, ("the child env is exactly the given env (%d lines, %d names)"):format(n, m))
end
do
  local r = proc.start({ argv = { "pwd" }, cwd = run.tmp, env = env, timeout_s = 20 }):wait()
  -- macOS resolves /var -> /private/var, so compare the tail.
  ok(r.code == 0 and r.out:find(run.tmp:match("[^/]+$"), 1, true) ~= nil, "cwd is honoured: " .. r.out)
end
do
  local r = proc.start({ cmd = "echo $HOME; exit 4", env = env, timeout_s = 20 }):wait()
  ok(r.code == 4 and r.out:find(run.home, 1, true) ~= nil, "cmd form runs under the shell with the env")
end
do
  local r = proc.start({ argv = { "sh", "-c", "sleep 5" }, env = env, timeout_s = 0.3 }):wait()
  ok(r.timed_out and r.code ~= 0, "timeout_s still kills the child")
end
do
  local r = proc.run({ argv = { "/nonexistent/btest-no-such-binary" }, env = env })
  ok(r.code == 127, "a missing program is code 127")
end
do
  local okb = pcall(proc.start, { env = env })
  ok(not okb, "a spec with neither argv nor cmd is an error")
  local okc = pcall(proc.start, { argv = { "env" }, env = { ["BAD=NAME"] = "x" } })
  ok(not okc, "an env name containing '=' is an error")
end
-- The old positional form keeps inheriting, as every existing caller expects.
do
  local r = proc.run("echo $BTEST_PLAIN", 10)
  ok(r.code == 0 and r.out:find("plain-value", 1, true), "proc.run(cmd, timeout) still inherits")
end
sys.rmtree(run.dir)

-- ---- rmrun: read-only subtrees --------------------------------------------------
-- Go makes its module cache ($HOME/go/pkg/mod) read-only, and a test can chmod
-- 500 a temp dir. rmrun must still remove the run dir, without following a
-- symlink out of it.
do
  local r = assert(tenv.mkrun(bog.userdir .. "/testrun"))
  local outside = bog.userdir .. "/outside_ro"
  sys.mkdir_p(outside .. "/keep")
  local sh = proc.run({ argv = { "sh", "-c",
    'mkdir -p "$1/go/pkg/mod/x" && echo y > "$1/go/pkg/mod/x/f" && chmod -R a-w "$1/go/pkg/mod/x" '
    .. '&& mkdir "$2/ro" && echo z > "$2/ro/f" && chmod 500 "$2/ro" '
    .. '&& mkdir "$2/none" && chmod 000 "$2/none" '
    .. '&& chmod 500 "$3" && ln -s "$3" "$1/link_out"',
    "sh", r.home, r.tmp, outside }, timeout_s = 20 })
  ok(sh.code == 0, "read-only fixture is set up: " .. tostring(sh.out))
  ok(sys.rmtree(r.dir) == nil, "a plain rmtree cannot remove a read-only subtree (fixture is real)")
  local removed, err = tenv.rmrun(r.dir)
  ok(removed == true, "rmrun removes a run dir with read-only subtrees: " .. tostring(err))
  ok(sys.stat(r.dir) == nil, "the run dir is gone after rmrun")
  local _, _, _, mode = sys.stat(outside)
  ok(mode == 320, ("a symlinked dir outside the run keeps its mode (%o)"):format(mode or 0))
  ok(sys.stat(outside .. "/keep") == "dir", "the symlink target's contents survive")
  sys.chmod(outside, 448)
end

-- ---- verify_cmd.run -------------------------------------------------------------
-- Admission is the bash tool's: headless and not allowed, nothing runs.
assert(uv.os_setenv("BOGGART_HEADLESS_POLICY", "deny"))
do
  local exec_calls, saved = 0, vcmd.exec
  vcmd.exec = function(...) exec_calls = exec_calls + 1; return saved(...) end
  local okr, out = vcmd.run("env", 30)
  vcmd.exec = saved
  ok(okr == false and out:find("permission", 1, true) ~= nil, "headless deny refuses the run: " .. tostring(out))
  ok(exec_calls == 0, "a refused run executes nothing")
end
assert(uv.os_setenv("BOGGART_HEADLESS_POLICY", "allow"))
do
  local okr, out, info = vcmd.run("env", 30)
  ok(okr == true, "verify_cmd.run of env passes: " .. tostring(out):sub(1, 200))
  ok(type(out) == "string" and out:find("^%[exit=0%]"), "output keeps the [exit=N] header")
  ok(type(info) == "table" and type(info.run_dir) == "string", "run returns the run dir it used")
  local rd = info and info.run_dir or "\0"
  local home = out:match("\nHOME=([^\n]*)")
  local tmp = out:match("\nTMPDIR=([^\n]*)")
  ok(home and home:sub(1, #rd) == rd, "HOME is under the run dir (" .. tostring(home) .. ")")
  ok(tmp and tmp:sub(1, #rd) == rd, "TMPDIR is under the run dir (" .. tostring(tmp) .. ")")
  ok(not out:find("FAKE_API_KEY", 1, true), "verify_cmd.run hides FAKE_API_KEY")
  ok(not out:find("fake-secret-value", 1, true), "verify_cmd.run leaks no secret value")
  ok(sys.stat(rd) == nil, "the run dir is gone afterwards")
  ok(info and has_name(info.dropped, "FAKE_API_KEY"), "the dropped list names FAKE_API_KEY")
  ok(not out:find("BOGGART_HEADLESS_POLICY", 1, true), "BOGGART_* does not reach the child")
end
do
  local okr, out, info = vcmd.run("exit 3", 30)
  ok(okr == false and out:find("^%[exit=3%]"), "a failing command is not ok and reports its code")
  ok(info and sys.stat(info.run_dir) == nil, "the run dir is removed after a failure too")
end
-- The review repro: a command that leaves a read-only Go-style module cache.
do
  local okr, out, info = vcmd.run(
    'mkdir -p $HOME/go/pkg/mod/x && echo y > $HOME/go/pkg/mod/x/f && chmod -R a-w $HOME/go/pkg/mod/x '
    .. '&& mkdir $TMPDIR/ro && chmod 500 $TMPDIR/ro', 30)
  ok(okr == true, "the read-only fixture command passes: " .. tostring(out))
  ok(info and sys.stat(info.run_dir) == nil, "the run dir is removed despite read-only subtrees")
  ok(info and info.cleanup_error == nil, "no cleanup error is reported when removal worked")
end
-- A run dir that cannot be removed is reported in info and the output.
do
  local saved = sys.rmtree
  sys.rmtree = function() return nil, "simulated failure" end
  local okr, out, info = vcmd.run("true", 30)
  sys.rmtree = saved
  ok(okr == true, "a cleanup failure does not change the verdict")
  ok(info and type(info.cleanup_error) == "string" and info.cleanup_error:find("simulated", 1, true),
    "info.cleanup_error carries the removal failure")
  ok(type(out) == "string" and out:find("[testrun] run dir not removed: ", 1, true) ~= nil,
    "the output names the run dir that was left: " .. tostring(out))
  if info and info.run_dir then sys.rmtree(info.run_dir) end
end
-- green() still drives the gate through run.
ok(vcmd.green("true") == true, "green(true) is green")
ok(type(vcmd.green("false")) == "string", "green(false) is a failure string")

sys.rmtree(bog.userdir)
io.write(string.format("testrun_env: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
