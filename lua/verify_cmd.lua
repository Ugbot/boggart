-- verify_cmd.lua -- run the project's own checks and decide pass/fail as CODE,
-- so an action skill gates completion without a model turn spent on "did it
-- pass?" (docs/skill-conversion.md, the completion-gate pattern ported from
-- ai-grind verification-before-completion). Shared by verify_complete,
-- simplify, tdd, jobs and goals -- one code path for "is it green". What runs a
-- check and reads it is the test runner (lua/testrun, docs/testrun.md): this file
-- finds what to run, has it admitted as a bash call and words the answer.
local M = {}

M.TIMEOUT = 900   -- seconds a verification run may take (opts.timeout overrides)

local function base(dir)
  if dir and dir ~= "" then return dir end
  return sys.cwd and sys.cwd() or nil
end
local function has(dir, name) return dir ~= nil and sys.stat(dir .. "/" .. name) ~= nil end

-- Detect the test command this project actually has, by the files present under
-- `dir` (default: the process cwd). Returns a command string or nil. The guess is
-- the runner's (testrun.infer); a Makefile that names no test target is the last
-- resort, and only here.
function M.detect_test(dir)
  dir = base(dir)
  local spec = dir and require("testrun.infer").detect(dir)
  if spec then return spec.line end
  return has(dir, "Makefile") and "make test" or nil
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

-- Run `cmd` as a suite of the test runner and read its verdict. Returns
-- ok(boolean), output(string), info(table|nil).
--
-- The command is admitted exactly as a `bash` tool call would be (permission
-- rules, headless policy, approvals, evidence) and then executed by M.exec
-- instead of the bash tool. The output keeps the bash tool's `[exit=N]` header,
-- so M.judge and every caller that reads it are unchanged. timeout_sec defaults
-- to 900: a whole suite routinely outlives bash's 120 s. info is M.exec's, when
-- the command was admitted.
-- Because invoke is given a runner, only the runner's own bounds apply: a
-- policy that puts limit or quota obligations (other than calls) on bash
-- fails closed here with unsupported_limit, where the bash tool would
-- enforce them itself.
-- opts.admit: the lines to admit in place of `cmd`, each a call of its own and all
-- of them before anything runs (project, below). The rest of opts is M.exec's.
function M.run(cmd, timeout_sec, opts)
  opts = opts or {}
  timeout_sec = timeout_sec or M.TIMEOUT
  local okt, tools = pcall(require, "tools")
  if not okt or not tools.registry or not tools.registry.bash then
    return false, "no bash tool available"
  end
  local info
  local lines = opts.admit or { cmd }
  local function admit(i)
    return require("invoke").string(nil, "bash", { command = lines[i], timeout_sec = timeout_sec }, {
      registry = tools,
      runner = function()
        if lines[i + 1] then return admit(i + 1) end
        local text
        text, info = M.exec(cmd, timeout_sec, opts)
        return text
      end,
    })
  end
  local out = admit(1)
  if type(out) ~= "string" then return false, tostring(out), info end
  if out:find("^Tool error:") then return false, out, info end
  local code = out:match("^%[exit=(%-?%d+)")
  return code == "0" and M.passed(info), out, info
end

-- passed(info) -> false when the runner read a run as anything but a pass
-- (testrun.verdict): an exit code of 0 is not always one.
function M.passed(info)
  return type(info) ~= "table" or info.verdict == nil or info.verdict == "pass"
end

local function shaped(s)
  return require("util").shape_result(s, { max_bytes = 6000, head_lines = 100 })
end

-- A plan of the project's own (M.green): run in loop mode, nothing taken from an
-- earlier run. The text is the runner's summary, then what each step that did not
-- pass printed last.
local function exec_plan(plan, opts)
  local testrun = require("testrun")
  for _, list in ipairs(opts.cap and { plan.builds, plan.suites } or {}) do
    for _, s in ipairs(list) do s.timeout_s = math.min(testrun.timeout_for(s), opts.cap) end
  end
  local v, rinfo = testrun.test(plan, { mode = "loop", cache = false, base = opts.base })
  local out = { rinfo.summary }
  for _, list in ipairs({ v.builds, v.suites }) do
    for _, e in ipairs(list ~= bog.json.array and list or {}) do
      if e.verdict ~= "pass" and e.tail and #out < 4 then out[#out + 1] = string.format("--- %s %s\n%s", e.kind, e.name, e.tail) end
    end
  end
  local res = rinfo.res or {}
  return string.format("[exit=%d]\n%s", v.exit_code, shaped(table.concat(out, "\n"))),
    { run_dir = res.dir, code = v.exit_code, ms = v.ms, verdict = v.status, reasons = v.reasons, sandbox_refused = res.refused }
end

-- Execute `cmd` under the shell as the one suite of a run (testrun.sched): an
-- exact, allow-listed environment and a private HOME/TMPDIR/XDG under a run dir
-- that is removed afterwards, so the parent's credentials never reach it; its own
-- process group, with nothing left running behind it; and the sandbox a bash call
-- of the caller's would get (testrun.confine), since the tests and makefiles it
-- runs are the agent's own. Only opts.cwd moves the workspace, never a `cd` in the
-- command. No permission check: M.run is the admitted entry point.
--
-- Returns the bash-style "[exit=N]\n<output>" string and info: run_dir, dropped
-- (what the environment left out), code, ms, timed_out, verdict and reasons (the
-- runner's), cleanup_error when the run dir could not be removed,
-- sandbox_denied when the command failed and the sandbox refused it something,
-- sandbox_refused when one was asked for and cannot be applied, so that nothing
-- ran. opts: cwd, base (where run dirs go), allow (more variables to let
-- through), on_start(h) gets the process handle once it is running, plan a plan
-- to run in place of `cmd`, and cap the most seconds a step of it may take.
function M.exec(cmd, timeout_sec, opts)
  opts, timeout_sec = opts or {}, timeout_sec or M.TIMEOUT
  if opts.plan then return exec_plan(opts.plan, opts) end
  local sh, flag = sys.shell()
  local cwd = opts.cwd or require("testrun.confine").workspace()
  local suite = { name = "c", adapter = "exit", argv = { sh, flag, cmd }, verbatim = true, trust = "shell", timeout_s = timeout_sec }
  -- short names: a Unix socket under TMPDIR has about 100 bytes for its whole path
  local okr, res = pcall(require("testrun.sched").run,
    { root = cwd, cell = {}, builds = {}, suites = { suite }, project = { env_allow = opts.allow } },
    { base = opts.base, cell = "v", disk_floor = 0, workspace = cwd, on_start = opts.on_start })
  if not okr then res = { status = "infra", reason = tostring(res), suites = { {} } } end
  local s = res.suites[1]
  local v = res.status == "ok" and require("testrun.verdict").judge(suite, s, { flaky = "report" }) or { verdict = "infra", reasons = { res.reason } }
  local info = { run_dir = res.dir, dropped = s.env_dropped or {}, code = s.code, ms = s.took, timed_out = s.timed_out, verdict = v.verdict,
    reasons = v.reasons, sandbox_refused = res.refused, sandbox_denied = s.sandbox_denied and s.sandbox_said or nil }
  local out = ""
  local f = s.code and s.log and io.open(s.log, "rb")
  if f then out = f:read("a"); f:close() end
  local note = s.sandbox_said and "\n" .. s.sandbox_said or ""       -- last: a caller that keeps the end of a long output keeps it
  -- A run dir that could not be removed is reported, never dropped silently.
  if res.dir then
    local removed, rm_err = require("testrun.env").rmrun(res.dir)
    if not removed then
      info.cleanup_error = rm_err
      note = note .. "\n[testrun] run dir not removed: " .. res.dir .. ": " .. tostring(rm_err)
    end
  end
  if not s.code then                                               -- it never started
    info.code = res.refused and 126 or 127
    return string.format("[exit=%d]\n%s%s", info.code, tostring(res.reason or s.reason), note), info
  end
  local status = string.format("[exit=%d%s]", s.code, s.timed_out and " TIMED OUT" or "")
  if out == "" then return status .. " (no output)" .. note, info end
  return status .. "\n" .. shaped(out) .. note, info
end

local function shquote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- The words of a step as a shell line, or the ones its adapter gives a suite with none.
local function step_line(s)
  local argv_text, argv = require("testrun.cli").argv_text, s.argv
  if not argv then
    local ad = require("testrun").adapters.get(s.adapter)
    local ok, given = pcall(ad and ad.argv, s, { vars = {}, report = "report.xml", report_dir = ".", write = function(n) return n end })
    return argv_text(ok and given or { tostring(s.adapter) })
  end
  return argv_text(argv) .. (#(s.args or {}) > 0 and " " .. argv_text(s.args) or "")
end

-- project(dir) -> what proves the project there: a line that names every command it
-- runs, the runner's plan for it and the lines the permission rules read | nil: nothing
-- to run | nil, nil, why: a declared manifest that cannot be used. The manifest's own
-- word first (its `quick` profile, else its default selection), then the guess, then a
-- bare Makefile.
local function project(dir)
  local testrun, here = require("testrun"), "cd " .. shquote(dir) .. " && "
  local m, err, kind = testrun.open(dir)
  if not m then
    if kind ~= "none" then return nil, nil, "manifest: " .. tostring(err) end
    local cmd = M.detect_test(dir)
    return cmd and here .. cmd
  end
  local p, perr = testrun.plan_for(m, "quick")
  if not p then return nil, nil, tostring(perr) end
  -- A step that is a shell command is read by itself, as it is written: beside others
  -- a quote or a comment in it would hide them, and quoted no rule would see inside it.
  local all, words, admit = {}, {}, {}
  for _, list in ipairs({ p.builds, p.suites }) do
    for _, s in ipairs(list) do
      if s.argv and s.trust == "shell" then
        all[#all + 1] = s.argv[#s.argv]
        admit[#admit + 1] = here .. all[#all]
      else
        all[#all + 1] = step_line(s)
        words[#words + 1] = all[#all]
      end
    end
  end
  if #words > 0 then table.insert(admit, 1, here .. table.concat(words, " && ")) end
  return here .. table.concat(all, " && "), p, #admit > 0 and admit or nil
end

-- The gate: run the project's tests through the test runner, return true only when
-- its verdict is a pass, else what happened (a string): a failure with its output,
-- or, when nothing was proven either way (no test ran, a tool is missing, no
-- sandbox), the reason. Drops straight into a skill `verify`.
-- When there is nothing to run it does NOT pass: it returns
-- { unverified = true, reason = ... } so a completion gate cannot certify work
-- it never checked. cmd: one command to judge by instead. opts:
--   dir               where the project is (default: the process cwd)
--   allow_unverified  true -> nothing detected counts as green (the old pass)
--   timeout           seconds for the command (default M.TIMEOUT), or the most for a
--                     step of the project's plan (default: what the plan says)
-- Callers must compare with `== true`: the unverified table is truthy.
function M.green(cmd, opts)
  opts = opts or {}
  local ropts
  if not cmd then
    local dir = base(opts.dir)
    local line, plan, more = project(dir)
    if more and not line then return "verification failed (" .. dir .. "):\n" .. more end
    if not line then
      if opts.allow_unverified then return true end
      return { unverified = true, reason = "no test command detected" }
    end
    cmd, ropts = line, { plan = plan, admit = plan and more, cap = opts.timeout }
  end
  local ok, out, info = M.run(cmd, opts.timeout, ropts)
  if ok then return true end
  local verdict = type(info) == "table" and info.verdict or "fail"
  if verdict == "inconclusive" or verdict == "infra" then
    return "verification inconclusive (`" .. cmd .. "`): " .. tostring(info.reasons and info.reasons[1] or verdict) .. "\n" .. out
  end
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
