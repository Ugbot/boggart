-- verify_cmd.lua -- run the project's own checks and decide pass/fail as CODE,
-- so an action skill gates completion without a model turn spent on "did it
-- pass?" (docs/skill-conversion.md, the completion-gate pattern ported from
-- ai-grind verification-before-completion). Shared by verify_complete,
-- finish_branch, simplify, tdd, cmake_* -- one code path for "is it green".
local M = {}

M.TIMEOUT = 900   -- seconds a verification run may take (opts.timeout overrides)

-- has(dir, name): does dir/name exist? dir nil means the process cwd.
local function has(dir, name)
  if not sys.stat then return false end
  local p = (dir and dir ~= "") and (dir .. "/" .. name) or name
  return sys.stat(p) ~= nil
end

-- Does dir/Makefile define a `test:` target?
local function make_has_test(dir)
  local p = (dir and dir ~= "") and (dir .. "/Makefile") or "Makefile"
  local f = io.open(p, "r")
  if not f then return false end
  local src = f:read("a") or ""
  f:close()
  return ("\n" .. src):find("\ntest%s*:") ~= nil
end

-- ctest exits 0 when it finds no tests at all; --no-tests=error makes an empty
-- suite a failure, so a configured tree with zero add_test cannot pass.
local CTEST = "ctest --test-dir build --output-on-failure --no-tests=error"

local function base(dir)
  if dir and dir ~= "" then return dir end
  return sys.cwd and sys.cwd() or nil
end

-- Detect the test command this project actually has, by the files present
-- under `dir` (default: the process cwd). Returns a command string or nil.
-- Order: most specific first. CMake comes before the generic tests/ -> pytest
-- rule, so a CMake project with tests/ but no build/ yet is not run as pytest.
function M.detect_test(dir)
  dir = base(dir)
  if has(dir, "CMakeLists.txt") then
    if has(dir, "build") then return CTEST end
    return "cmake -S . -B build && cmake --build build && " .. CTEST
  end
  if has(dir, "Cargo.toml") then return "cargo test" end
  if has(dir, "go.mod") then return "go test ./..." end
  if has(dir, "package.json") then return "npm test --silent" end
  if has(dir, "pyproject.toml") or has(dir, "setup.py") or has(dir, "pytest.ini") then
    return "pytest -q"
  end
  -- A bare tests/ dir is only a guess at pytest; a Makefile that names its own
  -- test target is the project saying how it tests.
  if has(dir, "Makefile") and make_has_test(dir) then return "make test" end
  if has(dir, "tests") then return "pytest -q" end
  if has(dir, "Makefile") then return "make test" end
  return nil
end

-- Detect the build command, same idea and same `dir`. Returns a string or nil.
function M.detect_build(dir)
  dir = base(dir)
  if has(dir, "CMakeLists.txt") then
    if has(dir, "build") then return "cmake --build build" end
    return "cmake -S . -B build && cmake --build build"
  end
  if has(dir, "Cargo.toml") then return "cargo build" end
  if has(dir, "go.mod") then return "go build ./..." end
  if has(dir, "Makefile") then return "make" end
  return nil
end

-- Run `cmd` hermetically and read its exit code. Returns ok(boolean),
-- output(string), info(table|nil).
--
-- The command is admitted exactly as a `bash` tool call would be (permission
-- rules, headless policy, approvals, evidence) and then executed by M.exec
-- instead of the bash tool, so the child gets an exact, allow-listed
-- environment and a private HOME/TMPDIR/XDG under a per-run directory that is
-- removed afterwards (BTEST-2, lua/testrun/env.lua). The parent's credentials
-- never reach a verification run.
-- The output keeps the bash tool's `[exit=N]` header, so M.judge and every
-- caller that reads it are unchanged. timeout_sec defaults to 900: a whole
-- suite routinely outlives bash's 120 s. info = { run_dir=, dropped=,
-- code=, timed_out=, cleanup_error= } when the command ran; cleanup_error is
-- set only when the run dir could not be removed.
-- It runs in the sandbox a bash call would (M.exec): info.sandbox_denied is
-- set when the command failed and the sandbox refused it something, and
-- info.sandbox_refused when a sandbox was asked for and there is none, so that
-- nothing was run.
-- Because invoke is given a runner, only the runner's own bounds apply: a
-- policy that puts limit or quota obligations (other than calls) on bash
-- fails closed here with unsupported_limit, where the bash tool would
-- enforce them itself.
function M.run(cmd, timeout_sec, opts)
  opts = opts or {}
  timeout_sec = timeout_sec or M.TIMEOUT
  local okt, tools = pcall(require, "tools")
  if not okt or not tools.registry or not tools.registry.bash then
    return false, "no bash tool available"
  end
  local info
  local out = require("invoke").string(nil, "bash", { command = cmd, timeout_sec = timeout_sec }, {
    registry = tools,
    runner = function()
      local text
      text, info = M.exec(cmd, timeout_sec, opts)
      return text
    end,
  })
  if type(out) ~= "string" then return false, tostring(out), info end
  if out:find("^Tool error:") then return false, out, info end
  local code = out:match("^%[exit=(%-?%d+)")
  return code == "0", out, info
end

-- Where a verification command runs: where the bash tool starts, which is the
-- agent's own worktree, the bound thread's, or the project's root; else the
-- process cwd.
local function workdir()
  local okt, tools = pcall(require, "tools")
  if okt and tools.bash_dir then
    local okr, root = pcall(tools.bash_dir)
    if okr and root and root ~= "" and sys.stat(root) == "dir" then return root end
  end
  return sys.cwd and sys.cwd() or nil
end

-- Execute `cmd` under the shell with a hermetic environment. No permission
-- check: M.run is the admitted entry point. Returns the bash-style
-- "[exit=N]\n<output>" string and info. opts.allow / opts.set / opts.secret_ok
-- go to testrun.env.build; opts.cwd overrides the working directory;
-- opts.on_start(h) gets the process handle once it is running.
--
-- The tests and makefiles it runs are the agent's own, so it runs in the OS
-- jail (lua/jail.lua) as a bash call does: it may write where it runs, in the
-- temp dirs and in its run dir, and reach what the network policy allows. Only
-- the caller's cwd moves the workspace, never a `cd` in the command.
function M.exec(cmd, timeout_sec, opts)
  opts = opts or {}
  local tenv = require("testrun.env")
  local run, err = tenv.mkrun(opts.base)
  if not run then return "[exit=127]\ncannot create a run dir: " .. tostring(err), nil end
  local env, report = tenv.build({ run = run, allow = opts.allow, set = opts.set, secret_ok = opts.secret_ok })
  local cwd, jail = opts.cwd or workdir(), require("jail")
  local spec, jinfo = jail.wrap({ cmd = cmd, cwd = cwd, env = env, timeout_s = timeout_sec or M.TIMEOUT,
    on_start = opts.on_start }, cwd, { run.dir })
  local okp, r
  if spec then okp, r = pcall(require("proc").run, spec) end
  local removed, rm_err = tenv.rmrun(run.dir)
  local info = { run_dir = run.dir, dropped = report.dropped, secret_ok = report.secret_ok }
  if not spec then
    info.code, info.sandbox_refused = 126, jinfo
    return "[exit=126]\n" .. tostring(jinfo), info
  end
  -- A run dir that could not be removed is reported, never dropped silently.
  local note = ""
  if not removed then
    info.cleanup_error = rm_err
    note = "\n[testrun] run dir not removed: " .. run.dir .. ": " .. tostring(rm_err)
  end
  if not okp then return "[exit=127]\n" .. tostring(r) .. note, info end
  info.code, info.timed_out = r.code, r.timed_out
  local out = r.out or ""
  local okc, util = pcall(require, "util")
  local shaped = (okc and util.shape_result) and util.shape_result(out, { max_bytes = 6000, head_lines = 100 }) or out
  local status = string.format("[exit=%d%s]", r.code, r.timed_out and " TIMED OUT" or "")
  -- last, so that a caller that keeps the end of a long output keeps it
  local said, denied = jail.denial(jinfo, r)
  if denied then info.sandbox_denied = said end
  if said then note = "\n" .. said .. note end
  if shaped == "" then return status .. " (no output)" .. note, info end
  return status .. "\n" .. shaped .. note, info
end

local function shquote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- The gate: detect the test command, run it, return true when green or the
-- failure output (a string) when red. Drops straight into a skill `verify`.
-- When no test command is detectable it does NOT pass: it returns
-- { unverified = true, reason = ... } so a completion gate cannot certify work
-- it never checked. opts:
--   dir               where to detect and run (default: the process cwd)
--   allow_unverified  true -> nothing detected counts as green (the old pass)
--   timeout           seconds for the run (default M.TIMEOUT)
-- Callers must compare with `== true`: the unverified table is truthy.
function M.green(cmd, opts)
  opts = opts or {}
  local dir = opts.dir
  if not cmd then
    cmd = M.detect_test(dir)
    if not cmd then
      if opts.allow_unverified then return true end
      return { unverified = true, reason = "no test command detected" }
    end
    -- A detected command belongs to `dir`; run it there.
    if dir and dir ~= "" then cmd = "cd " .. shquote(dir) .. " && " .. cmd end
  end
  local ok, out = M.run(cmd, opts.timeout)
  if ok then return true end
  local msg = "verification failed (`" .. cmd .. "`):\n" .. out
  -- coding.verify on the tier ladder (opt-in): name the kind of failure so the
  -- next step fits it. nil leaves the message exactly as it was.
  local cls = bog and bog.ladder_sites and bog.ladder_sites.classify_failure(cmd, out)
  if cls then msg = msg .. "\nfailure class: " .. cls end
  return msg
end

-- Judge a checker's output: pass or fail, decided by what the checker SAID it
-- decided, never by a word that happens to appear in a log. Used by the exit
-- contract (lua/thread.lua check_exit_contract). In order:
--   * a table is a structured verdict: ok == false, or a status other than
--     pass/ok, fails with its reason;
--   * a leading `[exit=N]` header (the bash tool's convention, lua/tools.lua
--     tool_bash) wins: 0 passes, anything else (or TIMED OUT) fails;
--   * a leading `Tool error` fails (the tool itself did not run);
--   * the last `VERDICT: <WORD>` line decides (judge/review verifiers): ISSUE,
--     FAIL, FAILED or BLOCK fail, anything else passes;
--   * otherwise it passes: a checker that ran and reported no verdict.
-- Returns ok(boolean), why(string|nil). `why` keeps the head of the output
-- (including the `[exit=N]` header) so the reason names the exit code.
local FAIL_VERDICT = { ISSUE = true, ISSUES = true, FAIL = true, FAILED = true, BLOCK = true, BLOCKED = true }
function M.judge(out)
  if type(out) == "table" then
    local status = out.status and tostring(out.status):lower()
    if out.ok == false or (status and status ~= "pass" and status ~= "ok" and status ~= "passed") then
      local why = out.reason or out.why or out.message or out.error or status or "not ok"
      return false, tostring(why)
    end
    return true, nil
  end
  if type(out) ~= "string" then return false, "no output" end
  local head = out:sub(1, 200)
  local code, rest = out:match("^%[exit=(%-?%d+)([^%]]*)%]")
  if code then
    if code == "0" and not rest:find("TIMED OUT", 1, true) then return true, nil end
    return false, head
  end
  if out:find("^%s*Tool error") then return false, head end
  local verdict
  for word in out:gmatch("VERDICT:%s*(%a+)") do verdict = word:upper() end
  if verdict and FAIL_VERDICT[verdict] then
    local line = out:match("(VERDICT:%s*" .. verdict .. "[^\n]*)") or ("VERDICT: " .. verdict)
    return false, line:sub(1, 200)
  end
  return true, nil
end

return M
