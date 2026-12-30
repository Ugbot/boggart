-- testrun/verdict.lua -- what a run's raw step results add up to
-- (docs/testrun.md, "Verdict").
--
--   local verdict = require("testrun.verdict")
--   local v = verdict.make(plan, res, opts)     -- the verdict record, schema 1
--   local ok, errs = verdict.validate(v)        -- checks a record against schema 1
--
-- The scheduler (testrun.sched) records raw facts per step: exit code, timeout,
-- what the adapter parsed. Boggart owns the rules that turn those facts into a
-- verdict; no rule ever matches words in a log. Each suite gets a refined
-- status and a verdict (pass, fail, inconclusive, infra) with reasons; the run
-- gets one of the same four, with exit codes 0, 1, 2, 3. Inconclusive is never
-- a pass.
local hash = require("hash_c")
local json = require("json")
local adapters = require("testrun.adapters")

local M = {}

M.SCHEMA = 1

-- Overall statuses and their exit codes.
M.EXIT = { pass = 0, fail = 1, inconclusive = 2, infra = 3 }

-- Exit codes with a fixed meaning: 77 skip (automake, ctest SKIP_RETURN_CODE),
-- 99 hard error (automake, meson): the harness itself broke.
M.SKIP_CODE = 77
M.HARD_ERROR_CODE = 99

-- Bytes of a failing step's log kept in the record, and lines.
M.TAIL_BYTES = 2048
M.TAIL_LINES = 12
-- Bytes of one test message kept.
M.MESSAGE_BYTES = 1024
-- Reasons kept in the record (the rest are counted).
M.MAX_REASONS = 50

-- The suite rules, in the order they are tried. The first that matches sets
-- the suite's status; the adjustments (expect, trust, ratchet) then apply to
-- a suite that would otherwise pass or fail. docs/testrun.md lists the same
-- rules; tests/testrun_verdict.lua has a fixture for each id.
M.RULES = {
  { id = "not_run", status = "not_run", verdict = "inconclusive", text = "the suite did not run" },
  { id = "infra", status = "infra", verdict = "infra", text = "the adapter's tool cannot do the job here" },
  { id = "timeout", status = "timeout", verdict = "fail", text = "killed at its timeout: never a pass" },
  { id = "hard_error", status = "error", verdict = "inconclusive", text = "exit 99: the harness broke" },
  { id = "premature_exit", status = "error", verdict = "inconclusive",
    text = "TEST_PREMATURE_EXIT_FILE left behind: the test process quit early" },
  { id = "step_error", status = "error", verdict = "inconclusive",
    text = "could not start, or the adapter cannot believe its report (missing, malformed, reruns)" },
  { id = "skip", status = "skip", verdict = "inconclusive", text = "exit 77: the suite skipped itself" },
  { id = "no_tests", status = "no_tests", verdict = "no_tests", text = "the report holds no tests" },
  { id = "not_run_tests", status = "error", verdict = "inconclusive",
    text = "the tool reports tests it did not run (ctest Not Run)" },
  { id = "exit0_failed", status = "error", verdict = "inconclusive",
    text = "exit 0 but the report has failed tests" },
  { id = "exit_nonzero_passed", status = "error", verdict = "inconclusive",
    text = "a failing exit code but every reported test passed" },
  { id = "below_min_tests", status = "no_tests", verdict = "no_tests",
    text = "fewer tests ran than the suite's min_tests (default 1)" },
  { id = "pass", status = "pass", verdict = "pass", text = "exit 0 and the report agrees" },
  { id = "fail", status = "fail", verdict = "fail", text = "a failing exit code and the report agrees" },
  { id = "expect_fail_passed", status = "fail", verdict = "fail",
    text = "expect = \"fail\" but the suite passed" },
  { id = "expect_fail_failed", status = "pass", verdict = "pass",
    text = "expect = \"fail\" and the suite failed, as declared" },
  { id = "trust_floor", status = nil, verdict = "inconclusive",
    text = "a pass whose trust is below the profile's require_trust" },
  { id = "ratchet", status = nil, verdict = "inconclusive",
    text = "fewer tests than the last green run of the same suite" },
  { id = "quarantined", status = nil, verdict = "pass",
    text = "every test that failed is in an approved quarantine" },
  { id = "flaky", status = nil, verdict = "flaky",
    text = "failed, then passed on a retry: by the profile's flaky, else inconclusive (reported only, in loop mode)" },
}

local RULE = {}
for _, r in ipairs(M.RULES) do RULE[r.id] = r end
M.RULE = RULE

-- What a no_tests suite counts as, by the profile's `no_tests`.
local function no_tests_verdict(policy)
  return policy.no_tests == "fail" and "fail" or "inconclusive"
end

local function counts_of(step)
  local c = step.counts or {}
  return { pass = c.pass or 0, fail = c.fail or 0, skip = c.skip or 0, error = c.error or 0,
           flaky = c.flaky or 0 }
end

-- Tests that ran: everything but skips.
function M.collected(step)
  local c = counts_of(step)
  return c.pass + c.fail + c.error + c.flaky
end

local function apply(out, id, reason)
  local r = RULE[id]
  out.rule = id
  if r.status then out.status = r.status end
  if r.verdict == "no_tests" then out.verdict = out.no_tests_verdict
  elseif r.verdict == "flaky" then out.verdict = out.flaky_verdict
  else out.verdict = r.verdict end
  out.reasons[#out.reasons + 1] = reason or r.text
  return out
end

-- The step's failed and flaky tests that a quarantine covers, and how many of
-- each it does not; nil when it covers none, or when the report does not name
-- every one.
local function quarantined(step, c, entries)
  local held, fails, flakes = {}, 0, 0
  for _, t in ipairs(entries and step.tests or {}) do
    if t.status == "fail" or t.status == "error" or t.status == "flaky" then
      if entries[tostring(t.id)] then held[#held + 1] = tostring(t.id)
      elseif t.status == "flaky" then flakes = flakes + 1
      else fails = fails + 1 end
    end
  end
  if #held == 0 or #held + fails + flakes ~= c.fail + c.error + c.flaky then return nil end
  return held, fails, flakes
end

-- judge(spec, step, policy) -> { status, verdict, rule, reasons }
--   spec    the plan's suite (expect, min_tests, adapter)
--   step    the scheduler's result for it
--   policy  { no_tests = "fail"|"inconclusive", require_trust = level,
--             flaky = "fail"|"inconclusive"|"report" (a flake is named but
--                     does not hold the suite back),
--             last_green = number|nil (tests in the last green run),
--             quarantine = { [test id] = entry } (testrun.quarantine) }
function M.judge(spec, step, policy)
  spec, step, policy = spec or {}, step or {}, policy or {}
  local out = { status = step.status, reasons = {}, no_tests_verdict = no_tests_verdict(policy),
                flaky_verdict = policy.flaky == "fail" and "fail" or policy.flaky == "report" and "pass"
                  or "inconclusive" }
  local raw = step.status
  local ad = adapters.get(spec.adapter or step.adapter)
  local why = step.reason

  if raw == "not_run" then return apply(out, "not_run", why and ("did not run: " .. why)) end
  if raw == "infra" then return apply(out, "infra", why) end
  if raw == "timeout" or step.timed_out then
    return apply(out, "timeout", why or "timed out")
  end
  if step.code == M.HARD_ERROR_CODE then return apply(out, "hard_error") end
  if step.premature_exit then return apply(out, "premature_exit") end
  if raw == "error" then return apply(out, "step_error", why) end
  if raw == "skip" then return apply(out, "skip") end
  if raw == "no_tests" then return apply(out, "no_tests", why) end
  if raw ~= "pass" and raw ~= "fail" then
    return apply(out, "step_error", "unknown step status '" .. tostring(raw) .. "'")
  end

  local c = counts_of(step)
  -- Records read from a report are independent of the exit code; the two
  -- must agree. (The exit adapter's one record is the exit code itself.)
  if ad and ad.report then
    for _, t in ipairs(step.tests or {}) do
      if t.not_run then
        return apply(out, "not_run_tests", string.format("test '%s' was not run: %s", tostring(t.id),
          tostring(t.message or "no reason given")))
      end
    end
    if step.code == 0 and c.fail + c.error > 0 then
      return apply(out, "exit0_failed", string.format("exit 0 but %d failed and %d errored tests in the report",
        c.fail, c.error))
    end
    -- (Tests rerun alone leave the first run's exit code beside a report
    -- whose failures have all turned out flaky.)
    if step.code ~= 0 and c.fail + c.error == 0 and not step.flaky then
      return apply(out, "exit_nonzero_passed", string.format("exit %s but no failed test in the report",
        tostring(step.code)))
    end
  end
  local min = tonumber(spec.min_tests) or 1
  local n = M.collected(step)
  if n < min then
    return apply(out, "below_min_tests", string.format("%d tests ran; min_tests is %d", n, min))
  end

  apply(out, raw == "pass" and "pass" or "fail",
    raw == "fail" and string.format("exit %s; %d failed, %d errored", tostring(step.code), c.fail, c.error) or nil)
  if spec.expect == "fail" then
    if raw == "pass" then apply(out, "expect_fail_passed") else apply(out, "expect_fail_failed") end
  end
  -- A quarantined test runs and is reported, and does not decide. A suite that
  -- expects to fail has none.
  local flaky = step.flaky
  local held, fails, flakes = quarantined(step, c, spec.expect ~= "fail" and policy.quarantine or nil)
  if held and fails == 0 then
    local n = #held
    apply(out, "quarantined", "quarantined, does not count: " .. table.concat(held, ", ", 1, math.min(n, 5))
      .. (n > 5 and string.format(" and %d more", n - 5) or ""))
    flaky = flakes > 0
  end
  if out.verdict == "pass" then
    local floor = policy.require_trust
    if flaky then
      -- First, so flaky = "fail" is a fail even when a weaker rule would
      -- also have held the pass back.
      local tries = step.attempt or #(step.attempts or {}) + 1
      local names = {}
      for _, t in ipairs(step.tests or {}) do
        local out_of_it = held and policy.quarantine[tostring(t.id)]
        if t.status == "flaky" and #names < 5 and not out_of_it then names[#names + 1] = tostring(t.id) end
      end
      if c.flaky > #names and #names > 0 then names[#names + 1] = string.format("%d more", c.flaky - #names) end
      local before = tonumber(policy.flaked) or 0
      apply(out, "flaky", string.format("passed on attempt %d after failing: flaky (%s)%s%s", tries,
        policy.flaky == "report" and "reported only in loop mode"
          or "profile flaky = " .. (policy.flaky or "inconclusive"),
        #names > 0 and ": " .. table.concat(names, ", ") or "",
        before > 0 and string.format("; flaky in %d earlier runs", before) or ""))
    end
    if out.verdict ~= "pass" then return out end
    if floor and step.trust and adapters.TRUST[floor] and adapters.TRUST[step.trust] < adapters.TRUST[floor] then
      apply(out, "trust_floor", string.format("trust %s is below the profile's require_trust %s", step.trust, floor))
    elseif tonumber(policy.last_green) and n < tonumber(policy.last_green) then
      apply(out, "ratchet", string.format("collected count dropped: %d tests ran; the last green run had %d", n,
        tonumber(policy.last_green)))
    end
  end
  return out
end

-- A build: pass, or what stopped it. A failed or timed-out build is a fail (the
-- code does not build); one that could not start is inconclusive.
function M.judge_build(step)
  local out = { status = step.status, reasons = {} }
  if step.status == "pass" then out.verdict, out.rule = "pass", "pass"
  elseif step.status == "fail" or step.status == "timeout" then
    out.verdict, out.rule = "fail", step.status
    out.reasons[1] = step.reason or string.format("build exited %s", tostring(step.code))
  elseif step.status == "infra" then
    out.verdict, out.rule = "infra", "infra"
    out.reasons[1] = step.reason
  else
    out.verdict, out.rule = "inconclusive", step.status == "not_run" and "not_run" or "step_error"
    out.reasons[1] = step.reason or ("build " .. tostring(step.status))
  end
  return out
end

-- ---- the record ------------------------------------------------------------------

local function clip(s, n)
  if type(s) ~= "string" then return s end
  if #s <= n then return s end
  return s:sub(1, n) .. "..."
end

-- The last lines of a log file, at most TAIL_BYTES.
function M.tail(path)
  if type(path) ~= "string" then return nil end
  local f = io.open(path, "rb")
  if not f then return nil end
  local size = f:seek("end") or 0
  local from = math.max(0, size - M.TAIL_BYTES)
  f:seek("set", from)
  local s = f:read("a") or ""
  f:close()
  if from > 0 then s = s:gsub("^[^\n]*\n", "", 1) end
  local lines = {}
  for line in s:gmatch("[^\n]*") do lines[#lines + 1] = line end
  while #lines > 0 and lines[#lines] == "" do lines[#lines] = nil end
  local first = math.max(1, #lines - M.TAIL_LINES + 1)
  return table.concat(lines, "\n", first, #lines)
end

local function arr(t)
  if t == nil or next(t) == nil then return json.array end
  return t
end

local function git(root, args)
  local okp, proc = pcall(require, "proc")
  if not okp or type(root) ~= "string" then return nil end
  local argv = { "git", "-C", root }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local okr, r = pcall(proc.run, { argv = argv, timeout_s = 10, grace_s = 1 })
  if not okr or type(r) ~= "table" or r.code ~= 0 then return nil end
  return r.out or ""
end

M.git = git

-- sha and dirty of the project root, or nil when it is not a git work tree.
function M.git_state(root)
  local head = git(root, { "rev-parse", "--verify", "-q", "HEAD" })
  if not head then return nil, nil end
  local sha = head:match("^(%x+)")
  if not sha then return nil, nil end
  local st = git(root, { "status", "--porcelain", "--untracked-files=normal" })
  if st == nil then return sha, nil end
  return sha, st:match("%S") ~= nil
end

-- overlay: the files testrun.golden found, in either mode; only a gate run
-- without any is golden.
local function harness(mode, overlay)
  local version = bog and bog.version or "unknown"
  local golden = mode == "gate" and #overlay == 0
  return { name = "boggart", version = tostring(version), lua = _VERSION, golden = golden,
           state = #overlay > 0 and "overlaid" or golden and "golden" or "loop" }
end

local function step_entry(kind, spec, step, j, lits, redact)
  local e = {
    name = step.name, kind = kind, adapter = spec.adapter or json.null,
    status = j.status, verdict = j.verdict, rule = j.rule,
    reasons = arr(redact.deep(j.reasons, lits)),
    raw_status = step.status, trust = step.trust or json.null,
    trust_reasons = arr(redact.deep(step.trust_reasons, lits)),
    code = step.code or json.null, timed_out = step.timed_out == true,
    ms = step.ms or 0, counts = counts_of(step), expect = spec.expect or "pass",
    min_tests = tonumber(spec.min_tests) or (kind == "suite" and 1 or 0),
    dir = step.dir or json.null, log = step.log or json.null,
    out_truncated = step.out_truncated == true, group_killed = step.group_killed == true,
    stray_killed = arr(step.stray_killed),
    env_digest = step.env_digest or json.null,
    sandbox = step.sandbox or "none", network_enforced = step.network_enforced == true,
    cached = step.cached_from ~= nil, cached_from = step.cached_from or json.null,
    attempts = step.attempt or #(step.attempts or {}) + 1, flaky = step.flaky == true,
  }
  if step.flaky_level then e.flaky_level = step.flaky_level end
  if step.sandbox_said and j.verdict ~= "pass" then e.sandbox_said = step.sandbox_said end
  if step.reruns then
    e.reruns = {}
    for i, r in ipairs(step.reruns) do
      e.reruns[i] = { test = r.test, attempt = r.attempt, status = r.status, code = r.code or json.null, ms = r.ms or 0,
                      dir = r.dir or json.null, log = r.log or json.null, ran = arr(r.ran),
                      reason = r.reason and redact.text(clip(tostring(r.reason), M.MESSAGE_BYTES), lits) or json.null }
    end
  end
  if j.verdict ~= "pass" and step.log then
    e.tail = redact.text(M.tail(step.log), lits)
  end
  return e
end

-- confinement(res) -> sandbox, network_enforced, open: what holds for the whole
-- run, so the weakest of its steps; open when one ran without a sandbox. A step
-- that never started ran nothing.
local RAN = { pass = true, fail = true, skip = true, timeout = true, no_tests = true }
local function confinement(res)
  local name, net, open
  for i, list in ipairs({ res.builds or {}, res.suites or {} }) do
    for _, s in ipairs(list) do
      local ran = s.sandbox or s.pgid or RAN[s.status]
      if s.sandbox then name = name or s.sandbox elseif ran then open = true end
      if i == 2 and ran then net = net ~= false and s.network_enforced == true end
    end
  end
  return not open and name or "none", net == true, open
end

-- unenforced(plan, res) -> { {decl, name, field, value, reason} }: every field the
-- plan's project, builds, suites and profile declare that the runner did not
-- act on (testrun.dsl.ENFORCEMENT), so the record never claims a setting it
-- did not apply.
function M.unenforced(plan, res)
  local dsl = require("testrun.dsl")
  local out, by = {}, { build = {}, suite = {} }
  local some = { affected = plan.affected, unnarrowed = res and res.mode == "gate" and "gate mode runs them" or plan.unnarrowed }
  for kind, list in pairs({ build = res and res.builds or {}, suite = res and res.suites or {} }) do
    for _, s in ipairs(list) do
      by[kind][s.name] = s
      some.sandbox = some.sandbox or s.sandbox
    end
  end
  local function scan(kind, name, decl)
    if type(decl) ~= "table" then return end
    local fields = {}
    for f in pairs(dsl.FIELDS[kind] or {}) do fields[#fields + 1] = f end
    table.sort(fields)
    for _, f in ipairs(fields) do
      local v = decl[f]
      if f == "cmd" then v = decl.argv end
      if v ~= nil then
        local r = by[kind] and by[kind][name] or some
        if f == "files" then r = decl end
        local why = dsl.unenforced(kind, f, v, r)
        if why then
          out[#out + 1] = { decl = kind, name = name or json.null, field = f,
                            value = type(v) == "table" and json.null or v, reason = why }
        end
      end
    end
  end
  scan("project", plan.project and plan.project.name, plan.project)
  for _, b in ipairs(plan.builds or {}) do scan("build", b.name, b) end
  for _, s in ipairs(plan.suites or {}) do scan("suite", s.name, s) end
  if plan.profile then scan("profile", plan.profile.name, plan.profile) end
  return out
end

local function sorted_keys(t)
  local ks = {}
  for k in pairs(t or {}) do ks[#ks + 1] = k end
  table.sort(ks)
  return ks
end

-- make(plan, res, opts) -> verdict record (schema 1)
--   opts.literals     secret values to scrub (default: from the parent env)
--   opts.last_green   suite name -> tests in its last green run (ratchet)
--   opts.flaked       suite name -> recorded runs in which it was flaky
--   opts.sha, opts.dirty, opts.base_sha   override what git reports
--   opts.baseline     testrun.baseline.get's result, judged against opts.criteria
--   opts.protected    what testrun.protect.compare found since the task started
--   opts.tamper       testrun.tamper.flags: how the tests were weakened
--   opts.cleared      who looked at those flags and let them pass, { by, name,
--                     reason, at }; without it, opts.uncleared says why nobody did
--   opts.twice        what a second run did otherwise, one string each
--   opts.quarantine   testrun.quarantine.active: suite -> test id -> entry
--   opts.started      wall seconds the run started (default res.started)
function M.make(plan, res, opts)
  opts = opts or {}
  local redact = require("testrun.redact")
  local lits = opts.literals or redact.literals(require("testrun.env").parent())
  local profile = plan.profile or {}
  -- A gate counts no flake; a loop run only says it saw one, unless the
  -- profile decides.
  local policy = { no_tests = profile.no_tests, require_trust = profile.require_trust,
                   flaky = profile.flaky or (res.mode ~= "gate" and "report" or nil) }

  local golden = require("testrun.golden")
  local overlay = golden.overlay()
  local v = {
    schema = M.SCHEMA,
    run_id = res.run_id or json.null,
    project = plan.project and plan.project.name or json.null,
    root = plan.root or json.null,
    profile = profile.name or json.null,
    mode = res.mode or "loop",
    seed = res.seed or 0,
    cell = res.cell or json.null,
    manifest_digest = plan.manifest_digest or json.null,
    manifest_source = plan.manifest_source or "inline",
    plan_digest = plan.plan_digest or json.null,
    harness = harness(res.mode or "loop", overlay),
    harness_digest = golden.digest(),
    toolchain = { os = (plan.cell and plan.cell.os) or (plan.host and plan.host.os) or json.null, lua = _VERSION },
    base_sha = opts.base_sha or json.null,
    f2p = json.null, p2p = json.null, baseline = json.null,
    protected = opts.protected or json.null, tamper = opts.tamper and arr(opts.tamper) or json.null,
    twice = opts.twice and arr(opts.twice) or json.null,
    review = false, cleared = opts.cleared or json.null, quarantined = {},
    ms = res.ms or 0,
  }
  local open
  v.sandbox, v.network_enforced, open = confinement(res)
  local sha, dirty = opts.sha, opts.dirty
  if sha == nil and opts.sha ~= false then sha, dirty = M.git_state(plan.root) end
  v.sha = sha or json.null
  if dirty == nil then v.dirty = json.null else v.dirty = dirty end
  v.started = math.floor(tonumber(opts.started) or tonumber(res.started) or os.time())

  local labels = {}
  for _, l in ipairs(profile.labels or {}) do labels[#labels + 1] = l end
  local sel_suites, sel_builds = {}, {}
  for _, s in ipairs(plan.suites or {}) do sel_suites[#sel_suites + 1] = s.name end
  for _, b in ipairs(plan.builds or {}) do sel_builds[#sel_builds + 1] = b.name end
  v.selection = { select = plan.affected and "affected" or "all", labels = arr(labels), suites = arr(sel_suites),
                  builds = arr(sel_builds) }
  if plan.affected then
    local a = plan.affected
    v.selection.affected = { base = a.base, changed = a.changed, left_out = arr(a.left_out), unclaimed = arr(a.unclaimed) }
  end
  if plan.selection then
    -- What the caller asked for on top of the profile (`--suite`, `--label`).
    v.selection.requested = { suites = arr(plan.selection.suites), labels = arr(plan.selection.labels) }
  end

  -- steps
  local specs = { suite = {}, build = {} }
  for _, s in ipairs(plan.suites or {}) do specs.suite[s.name] = s end
  for _, b in ipairs(plan.builds or {}) do specs.build[b.name] = b end
  local builds, suites, tests = {}, {}, {}
  local dropped, seen_drop, secret_ok, env_digests = {}, {}, {}, {}
  local tc = { pass = 0, fail = 0, skip = 0, error = 0, flaky = 0 }
  local sc = { pass = 0, fail = 0, inconclusive = 0, infra = 0, flaky = 0 }
  local function collect_env(step)
    -- Names only, once per (name, reason) across the run.
    for _, d in ipairs(step.env_dropped or {}) do
      local key = tostring(d.name) .. "\0" .. tostring(d.reason)
      if not seen_drop[key] then
        seen_drop[key] = true
        dropped[#dropped + 1] = { name = d.name, reason = d.reason }
      end
    end
    for k, why in pairs(step.secret_ok or {}) do secret_ok[k] = why end
    env_digests[#env_digests + 1] = step.env_digest or ""
  end
  for _, b in ipairs(res.builds or {}) do
    local j = M.judge_build(b)
    builds[#builds + 1] = step_entry("build", specs.build[b.name] or {}, b, j, lits, redact)
    collect_env(b)
  end
  for _, s in ipairs(res.suites or {}) do
    local spec = specs.suite[s.name] or {}
    local p = { no_tests = policy.no_tests, require_trust = policy.require_trust, flaky = policy.flaky,
                last_green = opts.last_green and opts.last_green[s.name],
                flaked = opts.flaked and opts.flaked[s.name],
                quarantine = opts.quarantine and spec.expect ~= "fail" and opts.quarantine[s.name] or nil }
    for _, id in ipairs(sorted_keys(p.quarantine)) do
      local q = p.quarantine[id]
      v.quarantined[#v.quarantined + 1] = { id = q.id, suite = s.name, test = id, owner = q.owner, ticket = q.ticket,
                                            reason = q.reason, expires = q.expires, approved_by = q.decided_by }
    end
    local j = M.judge(spec, s, p)
    suites[#suites + 1] = step_entry("suite", spec, s, j, lits, redact)
    -- A flake a loop run lets by is still not a pass to count.
    local as = (s.flaky and j.verdict == "pass") and "flaky" or j.verdict
    sc[as] = (sc[as] or 0) + 1
    collect_env(s)
    for _, t in ipairs(s.tests or {}) do
      tc[t.status] = (tc[t.status] or 0) + 1
      tests[#tests + 1] = {
        suite = s.name, id = tostring(t.id), status = t.status, ms = t.ms or json.null,
        message = t.message and redact.text(clip(tostring(t.message), M.MESSAGE_BYTES), lits) or json.null,
      }
    end
  end
  v.builds, v.suites, v.tests, v.quarantined = arr(builds), arr(suites), arr(tests), arr(v.quarantined)
  v.counts = { suites = sc, tests = tc }
  -- why a step may have failed, where the caller's own sandbox had a say: the first
  for _, e in ipairs(builds) do v.sandbox_said = v.sandbox_said or e.sandbox_said end
  for _, e in ipairs(suites) do v.sandbox_said = v.sandbox_said or e.sandbox_said end
  table.sort(dropped, function(a, b)
    if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
    return tostring(a.reason) < tostring(b.reason)
  end)
  v.env_dropped = arr(dropped)
  v.secret_ok = next(secret_ok) and secret_ok or {}
  v.env_digest = hash.sha256(table.concat(env_digests, "\n"))
  v.unenforced = arr(M.unenforced(plan, res))
  -- The order suites started in, when the profile shuffled them.
  if res.order then v.selection.order = res.order end

  -- overall
  local status, reasons = nil, {}
  local function reason(s) reasons[#reasons + 1] = s end
  if res.status == "infra" then
    status = "infra"
    reason("run: " .. tostring(res.reason or "infra"))
  elseif v.mode == "gate" and v.manifest_source == "inferred" then
    -- A gate proves the project's own declared tests passed; a guessed
    -- manifest declares nothing, so whatever it ran is not that proof.
    status = "inconclusive"
    reason("run: no tests declared: the manifest was inferred, and gate mode counts only a declared "
      .. "boggart.tests.lua (boggart test --init writes a draft)")
  elseif profile.sandbox == "required" and open then
    status = "infra"
    reason("run: the profile requires a sandbox and not every step had one (sandbox = \"none\")")
  elseif #(plan.suites or {}) == 0 then
    status = "inconclusive"
    reason("run: empty selection: " .. (plan.affected and "no suite's inputs changed" or "no suite was selected") .. ", so nothing was proven")
  else
    local any, proven = { fail = false, infra = false, inconclusive = false }, false
    for _, e in ipairs(builds) do
      if e.verdict ~= "pass" then
        any[e.verdict] = true
        reason(string.format("build '%s': %s: %s", e.name, e.status, tostring(e.reasons[1] or e.rule)))
      end
    end
    for _, e in ipairs(suites) do
      if e.verdict ~= "pass" then
        any[e.verdict] = true
        reason(string.format("suite '%s': %s: %s", e.name, e.status, tostring(e.reasons[#e.reasons] or e.rule)))
      elseif e.rule == "flaky" then
        reason(string.format("suite '%s': flaky: %s", e.name, tostring(e.reasons[#e.reasons])))
      elseif e.rule == "quarantined" then
        reason(string.format("suite '%s': %s", e.name, tostring(e.reasons[#e.reasons])))
      end
      -- a suite whose only results are quarantined says nothing either way
      proven = proven or (e.verdict == "pass" and (e.rule ~= "quarantined" or e.counts.pass > 0))
    end
    if not proven and not any.fail and not any.infra and not any.inconclusive then
      any.inconclusive = true
      reason("run: only quarantined tests ran, so nothing was proven")
    end
    if opts.baseline then
      local proof = require("testrun.baseline").judge(opts.baseline, opts.criteria or {}, tests, v.quarantined)
      local b = opts.baseline
      v.baseline = { sha = b.sha or json.null, key = b.key or json.null, cached = b.cached == true,
                     error = b.error and redact.text(clip(tostring(b.error), M.MESSAGE_BYTES), lits) or json.null,
                     builds = arr(b.builds), suites = {} }
      for i, s in ipairs(b.suites) do
        v.baseline.suites[i] = { name = s.name, status = s.status, new = s.new == true, code = s.code or json.null,
                                 ms = s.ms or 0, tests = #s.tests }
      end
      v.baseline.suites = arr(v.baseline.suites)
      if not b.error then v.f2p, v.p2p = arr(proof.f2p), arr(proof.p2p) end
      for _, r in ipairs(proof.reasons) do any.inconclusive = true; reason(r) end
    end
    if #(opts.twice or {}) > 0 then
      any.fail = true
      reason("run: not reproducible: " .. table.concat(opts.twice, "; ", 1, math.min(#opts.twice, 5)))
    end
    status = any.fail and "fail" or any.infra and "infra" or any.inconclusive and "inconclusive" or "pass"
  end
  if v.mode == "gate" and status == "pass" and #overlay > 0 then
    status = "inconclusive"
    reason(string.format("run: harness overlaid: %d Lua file%s under the data directory change%s this Boggart (%s), "
      .. "so its pass proves nothing; run the gate with BOGGART_SAFE=1", #overlay,
      #overlay == 1 and "" or "s", #overlay == 1 and "s" or "", overlay[1]))
  end
  -- A weakened test is somebody else's to accept. A loop run only names it.
  if opts.tamper and #opts.tamper > 0 then
    local n = #opts.tamper
    local named = table.concat(opts.tamper, ", ", 1, math.min(n, 5)) .. (n > 5 and string.format(" and %d more", n - 5) or "")
    if v.mode ~= "gate" then reason("tamper: " .. named .. " (a gate run does not pass with this)")
    elseif opts.cleared then
      reason(string.format("tamper: %s: cleared by %s %s: %s", named, opts.cleared.by, tostring(opts.cleared.name),
        tostring(opts.cleared.reason)))
    else
      v.review = true
      if status == "pass" then status = "inconclusive" end
      reason(string.format("tamper: %s: %s; restore the tests, or a judge or a person clears it", named,
        tostring(opts.uncleared or "nobody has looked at it")))
    end
  end
  reasons = redact.deep(reasons, lits)
  if #reasons > M.MAX_REASONS then
    local more = #reasons - M.MAX_REASONS
    for i = #reasons, M.MAX_REASONS + 1, -1 do reasons[i] = nil end
    reasons[#reasons + 1] = string.format("... and %d more", more)
  end
  v.status, v.exit_code, v.reasons = status, M.EXIT[status], arr(reasons)
  return v
end

-- ---- schema 1 -----------------------------------------------------------------------
-- Field -> type. Types: string, integer, number, boolean, object, array, and
-- "enum:a,b" for a string from a set; "|null" allows null. docs/testrun.md
-- holds the same table between its verdict-schema-1 markers, and the test
-- checks the two agree.
M.FIELDS = {
  { "schema", "integer" },
  { "run_id", "string" },
  { "project", "string|null" },
  { "root", "string" },
  { "sha", "string|null" },
  { "dirty", "boolean|null" },
  { "base_sha", "string|null" },
  { "profile", "string|null" },
  { "mode", "enum:loop,gate" },
  { "selection", "object" },
  { "seed", "integer" },
  { "manifest_digest", "string" },
  { "manifest_source", "enum:file,inline,inferred" },
  { "plan_digest", "string" },
  { "harness_digest", "string|null" },
  { "harness", "object" },
  { "sandbox", "string" },
  { "network_enforced", "boolean" },
  { "unenforced", "array" },
  { "env_digest", "string" },
  { "env_dropped", "array" },
  { "secret_ok", "object" },
  { "toolchain", "object" },
  { "cell", "string" },
  { "status", "enum:pass,fail,inconclusive,infra" },
  { "exit_code", "integer" },
  { "reasons", "array" },
  { "counts", "object" },
  { "builds", "array" },
  { "suites", "array" },
  { "tests", "array" },
  { "f2p", "array|null" },
  { "p2p", "array|null" },
  { "baseline", "object|null" },
  { "protected", "object|null" },
  { "tamper", "array|null" },
  { "twice", "array|null" },
  { "review", "boolean" },
  { "cleared", "object|null" },
  { "quarantined", "array" },
  { "started", "integer" },
  { "ms", "integer" },
}

M.STEP_FIELDS = {
  { "name", "string" },
  { "kind", "enum:suite,build" },
  { "adapter", "string|null" },
  { "status", "enum:pass,fail,error,timeout,no_tests,skip,infra,not_run" },
  { "verdict", "enum:pass,fail,inconclusive,infra" },
  { "rule", "string" },
  { "reasons", "array" },
  { "trust", "string|null" },
  { "code", "integer|null" },
  { "counts", "object" },
}

M.TEST_FIELDS = {
  { "suite", "string" },
  { "id", "string" },
  { "status", "enum:pass,fail,skip,error,flaky" },
}

local function is_null(x) return x == nil or x == json.null end

local function type_ok(x, spec)
  for alt in spec:gmatch("[^|]+") do
    if alt == "null" then
      if is_null(x) then return true end
    elseif alt:sub(1, 5) == "enum:" then
      if type(x) == "string" then
        for e in alt:sub(6):gmatch("[^,]+") do if e == x then return true end end
      end
    elseif alt == "string" then
      if type(x) == "string" then return true end
    elseif alt == "integer" then
      if math.type(x) == "integer" or (type(x) == "number" and x == math.floor(x)) then return true end
    elseif alt == "number" then
      if type(x) == "number" then return true end
    elseif alt == "boolean" then
      if type(x) == "boolean" then return true end
    elseif alt == "array" then
      if x == json.array then return true end
      if type(x) == "table" and not is_null(x) then
        local n = 0
        for _ in pairs(x) do n = n + 1 end
        if n == #x then return true end
      end
    elseif alt == "object" then
      if type(x) == "table" and not is_null(x) and x ~= json.array then return true end
    end
  end
  return false
end

local function check_fields(obj, fields, where, errs)
  if type(obj) ~= "table" then
    errs[#errs + 1] = where .. ": not an object"
    return
  end
  for _, f in ipairs(fields) do
    if not type_ok(obj[f[1]], f[2]) then
      errs[#errs + 1] = string.format("%s.%s: want %s, got %s", where, f[1], f[2],
        is_null(obj[f[1]]) and "null" or type(obj[f[1]]))
    end
  end
end

-- validate(v) -> true | nil, errors. v is a record from make() or one decoded
-- from verdict.json.
function M.validate(v)
  local errs = {}
  check_fields(v, M.FIELDS, "verdict", errs)
  if #errs == 0 then
    if v.schema ~= M.SCHEMA then errs[#errs + 1] = "verdict.schema: want 1" end
    if v.exit_code ~= M.EXIT[v.status] then errs[#errs + 1] = "verdict.exit_code does not match status" end
    for i, s in ipairs(v.builds == json.array and {} or v.builds) do check_fields(s, M.STEP_FIELDS, "builds[" .. i .. "]", errs) end
    for i, s in ipairs(v.suites == json.array and {} or v.suites) do check_fields(s, M.STEP_FIELDS, "suites[" .. i .. "]", errs) end
    for i, t in ipairs(v.tests == json.array and {} or v.tests) do check_fields(t, M.TEST_FIELDS, "tests[" .. i .. "]", errs) end
    local c = v.counts
    if type(c.suites) ~= "table" or type(c.tests) ~= "table" then errs[#errs + 1] = "verdict.counts: want suites and tests" end
  end
  if #errs > 0 then return nil, errs end
  return true
end

M.sorted_keys = sorted_keys

return M
