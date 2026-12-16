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

-- Run `cmd` through the bash tool, with and read its `[exit=N]` prefix (lua/tools.lua
-- tool_bash). Returns ok(boolean), full_output(string). Missing bash -> false.
-- timeout_sec defaults to 900: a whole suite routinely outlives bash's 120 s.
function M.run(cmd, timeout_sec)
  if not (bog and bog.C) then return false, "no bash tool available" end
  local out = bog.C("bash")({ command = cmd, timeout_sec = timeout_sec or M.TIMEOUT })
  if type(out) ~= "string" then return false, tostring(out) end
  if out:find("^Tool error:") then return false, out end
  local code = out:match("^%[exit=(%-?%d+)")
  return code == "0", out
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
