-- learning/runtime.lua -- the switch that lets a real session feed the learning
-- pipeline.
--
-- Without this module every stage of learning (mining.align, mining.compile,
-- learning.evaluate, harden.propose, harden.admit, learning.registry) was only
-- ever driven by tests: nothing in a running session collected the workflow
-- runs it had just made, so no candidate could ever come from real use.
--
-- When switched on (`config.learning.enabled`, off by default, or /learn on),
-- this module watches root workflow runs end. A run that succeeded with its
-- evidence fully observed is remembered by id. Once a workflow version has
-- `min_runs` such runs, the most recent ones are split (two to train on, the
-- rest held back), and:
--
--   1. the two training traces are aligned and handed to harden.propose, which
--      compiles an inactive candidate and names its residual model decisions;
--   2. the candidate is evaluated on the held-back runs with replay adapters:
--      each capability call answers with what that run actually recorded, and
--      the verifier requires the same calls, in order, with the same arguments,
--      and the same final result. This proves the compiled code reproduces the
--      runs it never saw, nothing more;
--   3. harden.admit runs the promotion evidence gate and registers the
--      candidate INACTIVE in a learning registry; the registry then stores its
--      own evaluation so a host can activate it later.
--
-- Nothing here activates, routes to or executes a learned workflow. Activation
-- needs a host runtime qualification (none is assumed: the default check
-- refuses), and routing (session.learning) stays a host configuration.
local M = {}

local json = require("json")

local DEFAULT_MIN_RUNS = 4
local MAX_RUNS = 8 -- mining.align compares at most 8 traces; keep the window inside it

-- ---- config ------------------------------------------------------------------
local function kv_get(k)
  local st = type(bog) == "table" and bog.store
  if not (st and st.kv_get) then return nil end
  local ok, v = pcall(st.kv_get, k)
  return ok and v or nil
end
local function kv_set(k, v)
  local st = type(bog) == "table" and bog.store
  if st and st.kv_set then pcall(st.kv_set, k, v) end
end

-- The switch. Off unless someone turned it on: learning reads the session's
-- recorded evidence back and runs compiled code against it, which a user has
-- to ask for.
function M.configured()
  local v = kv_get("config.learning.enabled")
  return v == "on" or v == "1" or v == "true"
end

function M.min_runs()
  local n = tonumber(kv_get("config.learning.min_runs"))
  if n and n >= 4 and n <= MAX_RUNS and n % 1 == 0 then return n end
  return DEFAULT_MIN_RUNS
end

-- ---- state -------------------------------------------------------------------
local state = nil -- non-nil while enabled: { db, project, registry, unsubscribe, pending, timer, proposals }

local function canonical(v)
  return require("learning.identity").canonical(v)
end
local function same(a, b) return canonical(a) == canonical(b) end

local function ensure_tables(db)
  assert(db:exec([[
CREATE TABLE IF NOT EXISTS learning_observed(project TEXT NOT NULL,workflow TEXT NOT NULL,version TEXT NOT NULL,
  run_id TEXT NOT NULL,scope TEXT NOT NULL,seq INTEGER PRIMARY KEY AUTOINCREMENT,UNIQUE(project,run_id));
CREATE TABLE IF NOT EXISTS learning_proposals(project TEXT NOT NULL,workflow TEXT NOT NULL,version TEXT NOT NULL,
  window TEXT NOT NULL,body TEXT NOT NULL,PRIMARY KEY(project,workflow,version,window));
]]))
end

-- ---- evidence -> traces --------------------------------------------------------
local function trace_of(db, run_id, scope)
  local events, why = require("mining.recognize").native(run_id, scope, db)
  if not events then return nil, why end
  return { id = run_id, scope = scope, revision = "1", source_ref = run_id, events = events }
end

local UNREPLAYABLE = {
  event_limit = true, step_limit = true, ambiguous_occurrence = true, unmatched_or_duplicate_terminal = true,
  incomplete_observation = true, artifact_not_resolved = true, imported_effect_and_revision_unavailable = true,
  effect_unavailable = true, outcome_not_proven = true,
}

-- What one run did: each capability call (id, version, args, recorded outcome)
-- in order, and the run's final result, read back from its native evidence.
local function record_of(trace)
  local t, why = require("mining.align").normalize(trace)
  if not t then return nil, why end
  -- Some unknowns are inherent to any native trace (implementation revisions,
  -- unobserved paths) and are carried on the candidate by the compiler. These
  -- are the ones that mean this run's own record cannot be replayed.
  for _, u in ipairs(t.unknowns) do
    if UNREPLAYABLE[u.code] then return nil, { code = "evidence_incomplete", detail = u.code } end
  end
  local calls = {}
  for _, s in ipairs(t.steps) do
    local d = s.descriptor
    if not d or s.status ~= "succeeded" then return nil, { code = "call_not_replayable" } end
    calls[#calls + 1] = { id = d.id, version = tostring(d.version), effect = d.effect, args = s.input,
      outcome = { status = s.status, result = s.output } }
  end
  local result, terminal
  for _, e in ipairs(trace.events) do
    if e.kind == "workflow.terminal" then terminal = e; result = e.payload and e.payload.result end
  end
  if not terminal then return nil, { code = "terminal_unobserved" } end
  return { calls = calls, result = result, terminal_ref = terminal.event_id }
end

-- ---- dataset and policy --------------------------------------------------------
-- Replay is per example: an adapter answers only the call that example made at
-- that point, so the candidate cannot pass by calling things in another order
-- or with other arguments.
local function build(workflow_id, runs, records)
  local examples, by_example = {}, {}
  local llm = 0
  for i, run in ipairs(runs) do
    local rec = records[i]
    local split = i <= 2 and "train" or (i == 3 and "validation" or "heldout")
    local context = { supported = true }
    local model_calls = 0
    for n, call in ipairs(rec.calls) do
      context["call_" .. n .. "_args"] = call.args
      if require("workflow").tier_of(call.id) == "llm" then model_calls = model_calls + 1 end
    end
    llm = llm + model_calls
    local row = {
      id = run.run_id, task = run.run_id, session = run.run_id, variant = run.run_id,
      trace = run.run_id, scope = run.scope, split = split,
    }
    if split ~= "train" then
      row.mode = "fresh"; row.applicable = true
      row.evidence_ref = "evidence:" .. run.run_id
      row.context = context
      row.expected = { result = rec.result, calls = rec.calls }
      -- Execution cost is counted in model calls, measured from the recorded
      -- run (baseline) and the same calls the candidate still makes; a
      -- compiled workflow does not pretend to save a call it still makes.
      row.costs = {
        candidate = { execution = model_calls, failed_runs = 0, fallback = 0, repairs = 0 },
        baseline = { execution = model_calls, failed_runs = 0, fallback = 0, repairs = 0 },
      }
      row.baseline_verified = true
      row.baseline_evidence_ref = rec.terminal_ref and ("evidence:" .. rec.terminal_ref) or row.evidence_ref
      by_example[run.run_id] = { calls = rec.calls, cursor = 0 }
    end
    examples[#examples + 1] = row
  end
  local dataset = {
    id = "session:" .. workflow_id, revision = runs[#runs].run_id, examples = examples,
    costs = { unit = "model_calls", horizon = #runs,
      candidate = { discovery = 0, imports = 0, mining = 0, synthesis = 0, evaluation = 0 },
      baseline = { discovery = 0, imports = 0, mining = 0, synthesis = 0, evaluation = 0 } },
  }
  local adapters = {}
  for _, rec in ipairs(records) do
    for _, call in ipairs(rec.calls) do
      if not adapters[call.id] then
        local cap_id = call.id
        adapters[cap_id] = {
          id = "replay:" .. cap_id, revision = "1", version = call.version,
          isolation = "mock", effect = call.effect,
          model = require("workflow").tier_of(cap_id) == "llm",
          call = function(args, meta)
            local ex = by_example[meta and meta.example_id]
            if not ex then return { status = "failed", error = { code = "replay_unknown_example" } } end
            ex.cursor = ex.cursor + 1
            local want = ex.calls[ex.cursor]
            if not want or want.id ~= cap_id or not same(want.args, args) then
              return { status = "failed", error = { code = "replay_mismatch" } }
            end
            return { status = "succeeded", result = want.outcome.result, usage = {} }
          end,
        }
      end
    end
  end
  local db = state.db
  local policy = {
    id = "session-replay", revision = "1", adapters = adapters,
    applicability = { id = "recorded-context", revision = "1",
      check = function(context) return context.supported == true end },
    source_authority = { id = "retained-evidence", revision = "1",
      -- Synthesis may only have read runs this store still retains.
      check = function(sources)
        local retention = require("evidence_retention")
        for _, s in ipairs(sources) do
          local ok, scope = pcall(retention.assert_run, db, s.trace)
          if not ok or scope ~= s.scope then return false end
        end
        return true, "evidence:retained:" .. #sources
      end },
    verifiers = { { id = "replay-equivalence", revision = "1",
      verify = function(observed, expected)
        local calls = observed.calls or {}
        local same_calls = #calls == #expected.calls
        for n, call in ipairs(calls) do
          local want = expected.calls[n]
          if not want or call.id ~= want.id or not same(call.args, want.args) then same_calls = false end
        end
        return { passed = same_calls and observed.status == "succeeded" and same(observed.result, expected.result),
          wrong_recipient = false, duplicated_effects = 0 }
      end } },
  }
  return dataset, policy, llm
end

-- ---- the pipeline --------------------------------------------------------------
local function emit(name, payload)
  local ev = type(bog) == "table" and bog.events
  if ev and ev.emit then pcall(ev.emit, name, payload) end
end

local function record_proposal(workflow_id, version, window, body)
  state.db:run("INSERT OR REPLACE INTO learning_proposals VALUES(?,?,?,?,?)",
    { state.project, workflow_id, version, window, json.encode(body) })
  emit("learning:proposal", body)
  return body
end

-- propose(workflow_id, version) -> outcome table
-- Runs the pipeline once over the latest observed runs of that workflow
-- version. The outcome says how far it got: "waiting" (too few runs),
-- "refused" (a stage said no, with the code), "registered" (proposed,
-- evaluated, admitted inactive) or "seen" (this exact window was done before).
function M.propose(workflow_id, version)
  if not state then return nil, { code = "learning_disabled" } end
  local need = state.min_runs
  local rows = state.db:query(
    "SELECT run_id,scope FROM learning_observed WHERE project=? AND workflow=? AND version=? ORDER BY seq DESC LIMIT ?",
    { state.project, workflow_id, version, need })
  if #rows < need then return { status = "waiting", have = #rows, need = need } end
  local runs = {}
  for i = #rows, 1, -1 do runs[#runs + 1] = rows[i] end
  local ids = {}
  for _, r in ipairs(runs) do ids[#ids + 1] = r.run_id end
  local window = require("workflow").hash(table.concat(ids, "\n"))
  local prior = state.db:query("SELECT body FROM learning_proposals WHERE project=? AND workflow=? AND version=? AND window=?",
    { state.project, workflow_id, version, window })[1]
  if prior then local b = json.decode(prior.body); b.status = "seen"; return b end

  local base = { workflow = workflow_id, workflow_version = version, runs = ids }
  local function refuse(stage, why)
    base.status = "refused"; base.stage = stage
    base.code = type(why) == "table" and why.code or tostring(why)
    base.detail = type(why) == "table" and why.detail or nil
    return record_proposal(workflow_id, version, window, base)
  end

  local traces, records = {}, {}
  for i, r in ipairs(runs) do
    local tr, why = trace_of(state.db, r.run_id, r.scope)
    if not tr then return refuse("evidence", why) end
    local rec, why2 = record_of(tr)
    if not rec then return refuse("evidence", why2) end
    traces[i], records[i] = tr, rec
  end
  local aligned, why = require("mining.align").compare({ traces[1], traces[2] })
  if not aligned then return refuse("align", why) end

  -- Residual decisions are the calls this workflow's own tiering says needed
  -- a model; harden.propose tags them so the candidate names what is left.
  local residual = {}
  for _, call in ipairs(records[1].calls) do
    if require("workflow").tier_of(call.id) == "llm" then residual[call.id] = true end
  end
  local harden = require("harden")
  local candidate, perr = harden.propose(aligned, { residual_capabilities = residual })
  if not candidate then return refuse("propose", perr) end
  base.source_hash = candidate.source_hash
  base.tiers = candidate.tiers

  local dataset, policy = build(workflow_id, runs, records)
  local report = require("learning.evaluate").run(candidate, dataset, policy)
  base.eligible = report.eligibility == true
  base.reasons = report.reasons
  if not report.eligibility then return refuse("evaluate", { code = report.reasons[1] or "evaluation_failed" }) end

  local cversion = "mined-" .. candidate.source_hash:sub(1, 16)
  base.candidate_version = cversion
  local existing = state.registry:get(workflow_id, cversion)
  if existing then
    base.status = "registered"; base.state = existing.state; base.duplicate = true
    return record_proposal(workflow_id, version, window, base)
  end
  local admitted, aerr = harden.admit(candidate, report, state.registry, workflow_id, cversion)
  if not admitted then return refuse("admit", aerr) end
  -- The registry keeps the report it produced itself; activation accepts only
  -- that one, so a host can later activate without re-running the evidence.
  -- Fresh replay cursors: the adapters above have already been consumed.
  local dataset2, policy2 = build(workflow_id, runs, records)
  local stored = state.registry:evaluate(workflow_id, cversion, dataset2, policy2)
  base.status = "registered"
  base.state = stored and stored.eligibility and "evaluated" or "candidate"
  return record_proposal(workflow_id, version, window, base)
end

-- Run every proposal the observer queued. Called from a zero-delay timer so
-- the pipeline never runs inside the workflow run that just ended; callers
-- (and tests) can also drain synchronously.
function M.drain()
  if not state then return {} end
  local out = {}
  local pending = state.pending
  state.pending = {}
  for key, item in pairs(pending) do
    local ok, res, err = pcall(M.propose, item.workflow, item.version)
    out[key] = ok and (res or err) or { status = "refused", stage = "internal", code = tostring(res) }
  end
  return out
end

local function schedule()
  if state.timer then return end
  local ok, uv = pcall(require, "uv")
  if not ok or not uv.new_timer then return end
  local t = uv.new_timer()
  state.timer = t
  uv.timer_start(t, 0, 0, function()
    if state then state.timer = nil end
    pcall(uv.close, t)
    M.drain()
  end)
  uv.unref(t)
end

-- The workflow terminal observer (lua/workflow.lua M.observe).
local function on_terminal(snap, info)
  if not state then return end
  if info.nested or snap.learning ~= nil then return end -- children and learned runs teach nothing new
  if snap.status ~= "succeeded" or snap.effects_incomplete then return end
  if not (snap.evidence and snap.evidence.coverage == "observed") then return end
  local wf = snap.workflow or {}
  if type(wf.id) ~= "string" or wf.version == nil or type(info.scope) ~= "string" then return end
  local version = tostring(wf.version)
  local ok = pcall(state.db.run, state.db,
    "INSERT OR IGNORE INTO learning_observed(project,workflow,version,run_id,scope) VALUES(?,?,?,?,?)",
    { state.project, wf.id, version, snap.id, info.scope })
  if not ok then return end
  state.pending[wf.id .. "\0" .. version] = { workflow = wf.id, version = version }
  schedule()
end

-- enable(opts) -> true | nil, err
--   opts.db             SQLite connection (default bog.db)
--   opts.project        registry project (default "session")
--   opts.min_runs       runs per workflow version before proposing (4..8)
--   opts.qualification  a host runtime qualification for later activation;
--                       without one activation is refused, by design
function M.enable(opts)
  opts = opts or {}
  if state then return true end
  local db = opts.db or (type(bog) == "table" and bog.db)
  if not db then return nil, { code = "learning_database_unavailable" } end
  local ok, e = pcall(ensure_tables, db)
  if not ok then return nil, { code = "learning_database_unavailable", detail = tostring(e) } end
  local project = opts.project or "session"
  local registry, why = M.open_registry(db, project, opts.qualification)
  if not registry then return nil, why end
  local min = tonumber(opts.min_runs) or M.min_runs()
  if min < 4 or min > MAX_RUNS or min % 1 ~= 0 then return nil, { code = "learning_invalid_min_runs" } end
  state = { db = db, project = project, registry = registry, pending = {}, min_runs = min }
  state.unsubscribe = require("workflow").observe(on_terminal)
  return true
end

-- The registry for `project` with the session's own validation: every run a
-- candidate was compiled from must still be retained. Shared with
-- `boggart learning` (lua/learning/cli.lua), so an owner acting from the
-- command line meets exactly the checks a live session applies.
function M.open_registry(db, project, qualification)
  return require("learning.registry").open {
    db = db, project = project,
    revisions = { policy = "session-replay-1" },
    validate = function(candidate)
      -- Current authority: every run the candidate was compiled from is still
      -- retained; a deleted or rescoped source withdraws the candidate.
      local retention = require("evidence_retention")
      for _, s in ipairs(candidate.manifest and candidate.manifest.sources or {}) do
        local okr, scope = pcall(retention.assert_run, db, s.trace)
        if not okr or scope ~= s.scope then return false end
      end
      return true, "evidence:retained"
    end,
    qualification = qualification or { id = "unqualified", revision = "1",
      check = function() return false end },
  }
end

function M.disable()
  if not state then return true end
  if state.unsubscribe then state.unsubscribe() end
  if state.timer then pcall(function() local uv = require("uv"); uv.timer_stop(state.timer); uv.close(state.timer) end) end
  state = nil
  return true
end

function M.enabled() return state ~= nil end
function M.registry() return state and state.registry end

function M.status()
  local out = { enabled = state ~= nil, configured = M.configured(), min_runs = state and state.min_runs or M.min_runs(),
    workflows = {}, proposals = {} }
  if not state then return out end
  out.project = state.project
  for _, r in ipairs(state.db:query(
    "SELECT workflow,version,count(*) AS n FROM learning_observed WHERE project=? GROUP BY workflow,version ORDER BY workflow,version",
    { state.project })) do
    out.workflows[#out.workflows + 1] = { workflow = r.workflow, version = r.version, runs = r.n }
  end
  for _, r in ipairs(state.db:query("SELECT body FROM learning_proposals WHERE project=? ORDER BY rowid", { state.project })) do
    out.proposals[#out.proposals + 1] = json.decode(r.body)
  end
  return out
end

-- Boot: honour the stored switch.
function M.boot()
  if M.configured() then return M.enable() end
  return false
end

function M.describe()
  local s = M.status()
  local lines = { string.format("learning: %s (switch %s)  min_runs=%d", s.enabled and "on" or "off",
    s.configured and "on" or "off", s.min_runs) }
  for _, w in ipairs(s.workflows) do
    lines[#lines + 1] = string.format("  %-24s v%-6s runs=%d", w.workflow, w.version, w.runs)
  end
  for _, p in ipairs(s.proposals) do
    lines[#lines + 1] = string.format("  proposal %s v%s: %s%s", p.workflow, p.workflow_version, p.status,
      p.status == "refused" and (" at " .. tostring(p.stage) .. " (" .. tostring(p.code) .. ")")
        or p.candidate_version and (" " .. p.candidate_version .. " [" .. tostring(p.state) .. "]") or "")
  end
  return table.concat(lines, "\n")
end

-- /learn [on|off] | /learn runs <n>
function M.command(rest)
  local a, b = (rest or ""):match("^(%S*)%s*(%S*)")
  if a == "" or a == "status" then return M.describe() end
  if a == "on" then
    kv_set("config.learning.enabled", "on")
    local ok, why = M.enable()
    if not ok then return "learn: " .. tostring(why and why.code) end
    return M.describe()
  elseif a == "off" then
    kv_set("config.learning.enabled", "off")
    M.disable()
    return M.describe()
  elseif a == "runs" then
    local n = tonumber(b)
    if not n or n < 4 or n > MAX_RUNS or n % 1 ~= 0 then return "learn: runs needs a whole number from 4 to " .. MAX_RUNS end
    kv_set("config.learning.min_runs", tostring(n))
    if state then state.min_runs = n end
    return M.describe()
  end
  return "usage: /learn [on|off|status] | /learn runs <n>"
end

return M
