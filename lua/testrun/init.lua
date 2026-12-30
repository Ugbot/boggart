-- testrun -- Boggart's build and test runner (docs/testrun.md).
--
-- Built so far: the child environment (testrun.env), the manifest, running
-- a plan hermetically (testrun.sched), reading each suite's result through
-- its adapter (testrun.adapters: exit, ctest, pytest, tap, go, nextest, cargo,
-- vitest, jest, busted) and the verdict
-- (testrun.verdict, testrun.report):
--
--   local testrun = require("testrun")
--   local m, err, kind = testrun.load("/repo")        -- /repo/boggart.tests.lua
--   local p, perr = testrun.plan(m, { profile = "quick" })
--   for _, s in ipairs(p.suites) do ... end           -- ordered, with argv/trust
--   local res = testrun.run(p, { jobs = 4 })          -- per-step status, trust, tests, logs
--   local v, info = testrun.test(p, { jobs = 4 })     -- run + verdict + files + evidence
--   os.exit(v.exit_code)                              -- 0 pass, 1 fail, 2 inconclusive, 3 infra
--
-- Loading runs the manifest as data only: see testrun.dsl and testrun.load.
local load = require("testrun.load")
local infer = require("testrun.infer")
local dsl = require("testrun.dsl")
local plan = require("testrun.plan")
local sched = require("testrun.sched")
local adapters = require("testrun.adapters")
local verdict = require("testrun.verdict")
local report = require("testrun.report")

local M = {}

M.MANIFEST = load.MANIFEST
M.LIMITS = load.LIMITS

-- Load <root>/boggart.tests.lua. Returns the manifest or nil, err, kind.
function M.load(root, opts) return load.file(root, opts) end

-- Load a manifest from source text (opts.root names the project root).
function M.load_source(src, opts) return load.source(src, opts) end

-- A manifest guessed from the files at <root>, for a project that declares
-- none (testrun.infer): source_kind "inferred", every step trust "inferred",
-- and gate mode refuses it. Returns the manifest or nil, err, kind ("none":
-- nothing to infer from).
function M.infer(root, opts) return infer.load(root, opts) end

-- open(root) -> the manifest declared at <root>, else the one inferred there | nil,
-- err, kind. lstat too: a dangling manifest link is a broken declaration, not an
-- absent one, and the loader says so.
function M.open(root)
  local path = root .. "/" .. load.MANIFEST
  if sys.stat(path) or require("uv").fs_lstat(path) then return load.file(root) end
  return infer.load(root)
end

-- Write the inferred manifest to <root>/boggart.tests.lua as a draft to
-- review. Never overwrites one. Returns the path, spec or nil, err.
function M.init(root, opts) return infer.init(root, opts) end

-- The cells of the manifest's matrix; opts.cell of testrun.plan takes one by name.
M.cells = plan.cells

-- Resolve a loaded manifest for a host, cell and profile.
function M.plan(m, opts) return plan.make(m, opts) end

-- plan_for(m, kind) -> plan, profile | nil, err. gate and quick are the conventional
-- names: a manifest that does not declare one gets its default selection for it. Any
-- other name is a profile the caller expects to exist.
function M.plan_for(m, kind)
  local p, err = plan.make(m, { profile = kind })
  if p then return p, kind end
  if (kind == "gate" or kind == "quick") and tostring(err):find("no profile", 1, true) then return plan.make(m, {}) end
  return nil, err
end

-- Run a plan: builds, then suites, each in its own run dir with an environment
-- built from scratch, a size-class timeout and spooled output (testrun.sched).
function M.run(p, opts) return sched.run(p, opts) end

-- The verdict for a finished run (testrun.verdict): schema 1 record with the
-- overall status (pass, fail, inconclusive, infra) and its exit code.
function M.verdict(p, res, opts) return verdict.make(p, res, opts) end

-- Check a verdict record (or one decoded from verdict.json) against schema 1.
M.validate = verdict.validate
M.EXIT = verdict.EXIT

-- test(plan, opts) -> verdict, info
-- Runs the plan (testrun.run takes the same opts), makes the verdict, writes
-- verdict.json, merged.junit.xml and testlog.jsonl into the run dir, appends
-- one evidence row and builds the bounded summary.
--   opts.evidence   false: no evidence row; true: always try; default: try
--                   when a store is open (bog.db)
--   opts.last_green, opts.sha, opts.dirty, opts.literals: see testrun.verdict.
--                   Without last_green, the run store's history says what each
--                   suite last collected when green (testrun.history)
--   opts.history    false: neither read nor add to that history
--   opts.base_sha, opts.criteria  a commit and the criteria's test_refs: a run
--                   that would pass must also show that those tests did not
--                   pass there (testrun.baseline)
--   opts.judge      true: a gate run that only tamper flags hold back is put to
--                   the judge (testrun.tamper)
--   opts.clear_tamper  a person's reason for clearing those flags
--   opts.accept_drop  true: fewer tests than the last green run is intended;
--                   what this run collects becomes the new mark
--   opts.cache      false: run every suite, also one whose inputs are what they were
--                   when it last passed (loop mode only; testrun.cache)
--                   Every suite of a profile with select = "affected" runs too
--   opts.since      loop mode: only the suites that what changed since this commit can
--                   touch (testrun.affected); such a profile asks for it as well
--   opts.twice      true: run the plan a second time with the same seed; a test, a
--                   status or a file in ${run.out} that differs fails the run
--   opts.agent      { run_id, agent_id, parent_id } of the agent it runs for
--                   (default: the one whose turn this is), for its telemetry
-- info = { res, paths = {verdict, junit, jsonl} | nil, write_error, summary,
--          evidence_id, evidence_error, history_error }
-- A gate run is golden (testrun.golden): self-modifying tools are refused
-- until its verdict is made, and an overlay makes a pass inconclusive.
-- The run emits testrun:plan, :suite_start, :test_end, :suite_end and :done
-- (lua/events.lua) and leaves one span:testrun telemetry record.
local test

-- The end of a run: the event, then the record.
local function finished(v, info, agent)
  local trust, suites = nil, {}
  for _, s in ipairs(v.suites) do
    suites[s.name] = s.status
    if type(s.trust) == "string" then trust = trust and adapters.weakest(trust, s.trust) or s.trust end
  end
  local events, json = require("events"), require("json")
  local counts = json.decode(json.encode(v.counts))       -- a handler gets its own
  events.emit("testrun:done", { run_id = v.run_id, status = v.status, exit_code = v.exit_code, counts = counts, ms = v.ms,
    suites = suites, sandbox = v.sandbox, trust = trust, tamper = type(v.tamper) == "table" and #v.tamper or 0,
    verdict = info.paths and info.paths.verdict })
  if not agent then
    local id = events.session_id()
    local rec = id and bog.thread and bog.thread.live_recs and bog.thread.live_recs[id]
    agent = { run_id = rec and rec.run_id or id, agent_id = id, parent_id = rec and rec.parent_id }
  end
  require("telemetry").testrun(agent, { run_id = v.run_id, status = v.status, counts = v.counts, ms = v.ms,
    sandbox = v.sandbox, trust = trust, mode = v.mode, profile = v.profile })
end

-- differences(a, b) -> what run b did otherwise than run a, one line each, at
-- most 50: a suite's status, a test's, a file a suite left in ${run.out}.
function M.differences(a, b)
  local out = {}
  local function differ(what, was, is)
    if was ~= is and #out < 50 then
      out[#out + 1] = string.format("%s: %s, then %s", (what:gsub("%c", " "):sub(1, 300)), was or "absent", is or "absent")
    end
  end
  if b.status ~= "ok" then return { "the second run did not run: " .. tostring(b.reason) } end
  local second = {}
  for _, s in ipairs(b.suites) do second[s.name] = s end
  for _, s in ipairs(a.suites) do
    local t = second[s.name]
    differ(s.name, s.status, t.status)
    for i, of in ipairs({
      function(r) local m = {}; for _, x in ipairs(r.tests or {}) do m[tostring(x.id)] = x.status end return m end,
      function(r) return r.dir and sys.stat(r.dir .. "/out") and require("testrun.protect").collect(r.dir .. "/out", { "**" }) or {} end,
    }) do
      local was, is, names = of(s), of(t), {}
      for k in pairs(was) do names[#names + 1] = k end
      for k in pairs(is) do if was[k] == nil then names[#names + 1] = k end end
      table.sort(names)
      for _, k in ipairs(names) do
        if i == 1 then differ(s.name .. "::" .. k, was[k], is[k])
        else differ(s.name .. " ${run.out}/" .. k, was[k] and was[k]:sub(1, 12), is[k] and is[k]:sub(1, 12)) end
      end
    end
  end
  return out
end

function M.test(p, opts)
  opts = opts or {}
  if opts.mode == "gate" then
    return require("testrun.golden").run(function() return test(p, opts) end)
  end
  return test(p, opts)
end

-- narrow(plan, opts) -> the plan a run with these opts would run
function M.narrow(p, opts)
  if (opts.mode or "loop") ~= "loop" or p.affected then return p end
  if opts.since or p.profile and p.profile.select == "affected" and opts.cache ~= false then
    return require("testrun.affected").narrow(p, opts.since)
  end
  return p
end

function test(p, opts)
  p = M.narrow(p, opts)
  if opts.mode == "gate" and p.manifest_source == "inferred" then
    -- The verdict is inconclusive whatever runs (testrun.verdict), so nothing
    -- is started, and nothing is written: there is no run to point at.
    local res = { mode = "gate", builds = {}, suites = {}, started = os.time(),
                  run_id = opts.run_id or require("testrun.env").run_id(),
                  cell = opts.cell or sched.cell_name(p.cell) }
    local v = verdict.make(p, res, opts)
    return v, { res = nil, summary = report.summary(v, nil) }
  end
  local rbase = opts.base or (bog and type(bog.userdir) == "string" and bog.userdir ~= "" and bog.userdir .. "/testrun")
  -- a runner that was killed left its baseline worktree in the repository
  if rbase and p.root then pcall(require("testrun.baseline").prune, p.root, rbase) end
  local ropts = { on_event = function(what, d) require("events").emit("testrun:" .. what, d) end }
  for k, x in pairs(opts) do ropts[k] = x end
  local cache = require("testrun.cache")
  local reuse
  if (opts.mode or "loop") == "loop" and opts.cache ~= false and not opts.twice then
    -- What cannot be looked up is run.
    local okc, c = pcall(cache.look, p, opts, opts.cell or sched.cell_name(p.cell))
    if okc then reuse, ropts.cached, ropts.uncached = c, c.hits, c.why end
  end
  local res = sched.run(p, ropts)
  local vopts, past = {}, nil
  for k, x in pairs(opts) do vopts[k] = x end
  if opts.twice and res.status == "ok" then
    local again = {}
    for k, x in pairs(opts) do again[k] = x end
    again.run_id, again.seed = nil, res.seed
    vopts.twice = M.differences(res, sched.run(p, again))
  end
  if opts.history ~= false and res.status == "ok" then
    -- A store that cannot be read must not lose the run; it is reported.
    local okh, herr = pcall(function()
      past = require("testrun.history").open(p, res.cell, opts.sha)
      if not past then return end
      local green, flaked = past:lookup()
      if not opts.accept_drop then vopts.last_green = opts.last_green or green end
      vopts.flaked = opts.flaked or flaked
    end)
    if not okh then past = nil; vopts.history_error = type(herr) == "table" and herr.code or tostring(herr) end
  end
  if opts.quarantine == nil and p.root then
    -- Without the store no test is in quarantine: every one counts.
    local okq, q = pcall(function() return require("testrun.quarantine").active(p.root) end)
    if okq then vopts.quarantine = q
    else vopts.history_error = vopts.history_error or (type(q) == "table" and q.code or tostring(q)) end
  end
  local seen, flags
  if p.root then
    local okt, terr = pcall(function()
      local tamper, inv = require("testrun.tamper"), nil
      seen, inv = require("testrun.protect").compare(p.root)
      if seen then flags = tamper.flags(p.root, seen, inv) end
    end)
    -- Not knowing whether the tests were weakened is not a pass.
    if not okt then
      flags = { "unread: " .. tostring(type(terr) == "table" and terr.code or terr):sub(1, 200) }
      vopts.uncleared = "what changed since the task started is not known"
    end
  end
  local v = verdict.make(p, res, vopts)
  -- Only a run that would pass has anything to prove.
  if opts.base_sha and #(opts.criteria or {}) > 0 and v.status == "pass" then
    vopts.baseline = require("testrun.baseline").get(p, res, opts)
    vopts.base_sha = vopts.baseline.sha or opts.base_sha
    v = verdict.make(p, res, vopts)
  end
  if seen or flags then
    vopts.protected, vopts.tamper = seen, flags
    if v.mode == "gate" and #flags > 0 and seen then
      local okw, cleared, why = pcall(require("testrun.tamper").review, p.root, seen, flags,
        { clear_tamper = opts.clear_tamper, judge = opts.judge and v.status == "pass" })
      if okw then vopts.cleared, vopts.uncleared = cleared, why
      else vopts.uncleared = "the review failed: " .. tostring(type(cleared) == "table" and cleared.code or cleared) end
    end
    v = verdict.make(p, res, vopts)
  end
  local info = { res = res, history_error = vopts.history_error }
  if past then
    local okr, rerr = pcall(past.record, past, v)
    if not okr then info.history_error = type(rerr) == "table" and rerr.code or tostring(rerr) end
  end
  if reuse then pcall(cache.keep, reuse, p, res, v, opts) end
  info.paths, info.write_error = report.write(v, res.dir)
  local want = opts.evidence
  if want == nil then want = (bog and bog.db) ~= nil end
  if want then
    local okr, id, err = pcall(report.record, v)
    if okr then info.evidence_id, info.evidence_error = id, err
    else info.evidence_error = tostring(id) end
  end
  info.summary = report.summary(v, info.paths)
  finished(v, info, opts.agent)
  return v, info
end

-- until_fail(p, { id = "suite::test", n = 20 }, opts) -> result | nil, err
-- Run one test up to n times and stop at the first run it does not pass: how
-- often does it flake, and with which seed? p: a plan of that suite, narrowed to
-- the test (opts.tests of testrun.plan). An adapter that cannot run one test
-- alone runs its suite and this looks at the one. The builds run once. There
-- are no retries, and nothing is kept as evidence: it hunts, it proves nothing.
-- result = { id, n, attempt, status ("pass" | "fail" | "inconclusive" |
--   "infra"), reason, seed, run_id, dir, log, ms }
M.UNTIL_FAIL_MAX = 1000
function M.until_fail(p, want, opts)
  local suite, test = tostring(want.id):match("^([^:]+)::(.+)$")
  local n = math.tointeger(tonumber(want.n))
  if not suite then return nil, "until_fail runs one test, as <suite>::<test>" end
  if not n or n < 1 or n > M.UNTIL_FAIL_MAX then return nil, "until_fail needs n from 1 to " .. M.UNTIL_FAIL_MAX end
  if #p.suites ~= 1 or p.suites[1].name ~= suite then return nil, "until_fail needs a plan of suite '" .. suite .. "' alone" end
  local out = { id = want.id, n = n, attempt = 0, status = "pass", ms = 0 }
  local one = {}
  for k, x in pairs(p) do one[k] = x end
  one.profile = { retries = 0, name = p.profile and p.profile.name, timeout_mult = p.profile and p.profile.timeout_mult }
  for i = 1, n do
    local o = {}
    for k, x in pairs(opts or {}) do o[k] = x end
    o.mode, o.run_id = "loop", nil
    local res = sched.run(one, o)
    local v = verdict.make(one, res, { sha = false })
    out.attempt, out.seed, out.run_id, out.dir, out.ms = i, v.seed, v.run_id, res.dir, out.ms + v.ms
    local s = res.suites[1] or {}
    out.log = s.log
    local status, why
    for _, t in ipairs(v.tests) do               -- the verdict's: secrets are scrubbed there
      if t.id == test then status, why = t.status, t.message ~= require("json").null and t.message or nil break end
    end
    if status == "pass" and v.status ~= "pass" then
      -- another test's failure is not this one's; a run that broke is no pass
      local other = false
      for _, t in ipairs(s.tests) do other = other or t.status == "fail" or t.status == "error" end
      if not other then status = nil end
    end
    if status == "fail" or status == "error" or s.status == "timeout" then
      out.status, out.reason = "fail", why or s.reason
      return out
    elseif status ~= "pass" then
      -- not a run of the test: a failed build, no such test, a skip, a crash
      out.status = v.status == "infra" and "infra" or "inconclusive"
      out.reason = status == "skip" and "the test was skipped" or v.reasons[1] or "no result for this test"
      return out
    end
    if i < n and res.dir then pcall(require("testrun.env").rmrun, res.dir) end
    if i == 1 then
      one.builds, one.suites = {}, { {} }
      for k, x in pairs(p.suites[1]) do one.suites[1][k] = x end
      one.suites[1].needs = nil
    end
  end
  return out
end

function M.until_fail_text(r)
  local lines = {}
  if r.status == "pass" then lines[1] = string.format("until_fail %s: passed %d of %d", r.id, r.attempt, r.n)
  else
    lines[1] = string.format("until_fail %s: %s on attempt %d of %d (seed %s)%s", r.id,
      r.status == "fail" and "failed" or r.status, r.attempt, r.n, tostring(r.seed),
      r.reason and ": " .. tostring(r.reason):gsub("%c+", " "):sub(1, 500) or "")
    if r.log then lines[2] = "log: " .. r.log end
  end
  return table.concat(lines, "\n")
end

M.report = report

-- digest(v, info) -> sha256 hex of the verdict.json test() wrote, else of the
-- record itself (a run stopped before it made a dir). What a tracker result
-- or a completion record cites, so anyone can check it names this run.
function M.digest(v, info)
  local hash = require("hash_c")
  local path = info and info.paths and info.paths.verdict
  local f = path and io.open(path, "rb")
  if f then
    local d = hash.sha256(f:read("a"))
    f:close()
    return d
  end
  return hash.sha256(require("json").encode(v))
end

-- Size classes in seconds, and the timeout a step gets under a multiplier.
M.SIZES = sched.SIZES
M.timeout_for = sched.timeout_for

-- The adapter registry and trust levels (testrun.adapters).
M.adapters = adapters

-- Canonical encoding of a plan (what plan_digest hashes).
M.encode = plan.encode

-- Substitute the fixed tokens (${root}, ${run.home}, ${run.tmp}, ${run.out},
-- ${cell.os}, ${cell.tier}, $TEST_REPORT) in a string. Evaluates nothing.
M.expand = dsl.expand

return M
