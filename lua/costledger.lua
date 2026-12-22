-- costledger.lua -- model calls and tokens per task shape, and the compile
-- trigger that reads them (BCALL-3, docs/compounding.md).
--
-- The flywheel claim is "model calls per task shape trend down while the
-- number of shapes handled trends up". That is only a claim until the
-- telemetry can show it, so this module makes it countable:
--
--   * a task shape is a name for one kind of repeated work: a child spawned
--     to carry out skills (spawn{skills=}) is the shape "skills:a+b"; an
--     equivalence step (lua/equivalence.lua) is the shape it was named with.
--   * every model call made for a shape carries task_shape on its span:turn
--     record (api.lua), and every finished run of a shape appends one
--     shape:run record saying whether code or the model answered.
--   * ledger() folds those records into calls and tokens per run, per shape,
--     with the trend from earlier runs to later ones, and a per-day curve of
--     calls per run against shapes handled.
--
-- The compile trigger reads the ledger: a shape that runs often, still
-- reaches the model, and has enough recorded inputs whose answers never
-- changed is a candidate to compile. candidates() ranks them; proposal()
-- says what to write; compile() replays a drafted function over the recorded
-- inputs (equivalence promote) and only then lets it answer ahead of the
-- model, as first(code, model): code that declines or fails a skill's verify
-- still reaches the model. notice() runs after each unit run, so a shape is
-- proposed the moment it qualifies, and compiled at once if a drafter is set
-- (M.drafter, a function(candidate) -> function | Lua source).
local json = require("json")

local M = {}
M.MIN_RUNS = 3          -- a shape seen fewer times is not "called often"
M.MAX_ROWS = 200000     -- newest records one fold reads
M.BUCKET = 86400        -- the curve's bucket, in seconds
M.CODE_BUDGET = 1e6     -- VM instructions one call of drafted source may take
M.RANGES = { ["24h"] = 24 * 3600, ["7d"] = 7 * 24 * 3600, ["30d"] = 30 * 24 * 3600 }

local function decode(s)
  if type(s) ~= "string" or s == "" then return {} end
  local ok, d = pcall(json.decode, s)
  return (ok and type(d) == "table") and d or {}
end
local function num(v) return tonumber(v) or 0 end

-- shape_of(skill_names) -> "skills:a+b". Order is kept: a unit runs its
-- skills' befores in the order named, so a+b and b+a are different work.
-- Bounded to what an equivalence ledger accepts (128 bytes).
function M.shape_of(names)
  if type(names) ~= "table" or #names == 0 then return nil end
  local s = "skills:" .. table.concat(names, "+")
  if #s <= 128 then return s end
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
  return s:sub(1, 116) .. string.format("#%08x", h)
end

-- run(ctx, shape, { via = "code"|"model", ok, calls? }): one finished run of
-- a shape. calls is the model calls the caller knows it made, for a step
-- whose calls are not tagged spans; a thread run leaves it out and its tagged
-- span:turn records are counted instead.
function M.run(ctx, shape, d)
  if type(shape) ~= "string" or shape == "" then return end
  local tel = rawget(_G, "bog") and bog.telemetry
  if not (tel and tel.shape_run) then return end
  d = d or {}
  tel.shape_run(ctx or {}, { shape = shape, via = d.via, ok = d.ok ~= false,
    calls = d.calls })
end

local function query(since, untl, limit)
  local db = rawget(_G, "bog") and bog.db
  if not db then return nil, "the store is not open" end
  local rows = db:query("SELECT id,ts,agent_id,kind,payload FROM records "
    .. "WHERE kind IN ('span:turn','shape:run','shape:compile') AND ts>=? AND ts<=? "
    .. "ORDER BY id DESC LIMIT ?", { since, untl, limit + 1 })
  local truncated = #rows > limit
  local out = {}
  for i = math.min(#rows, limit), 1, -1 do out[#out + 1] = rows[i] end
  return out, truncated
end

local function cpr(calls, runs) return runs > 0 and calls / runs or nil end

-- Trend over a shape's runs, oldest first: the later half against the
-- earlier half, so one odd run does not flip it.
local function trend(runs)
  if #runs < 2 then return nil end
  local half = #runs // 2
  local e, l = 0, 0
  for i = 1, half do e = e + runs[i].calls end
  for i = half + 1, #runs do l = l + runs[i].calls end
  local ec, lc = e / half, l / (#runs - half)
  return (lc < ec and "down") or (lc > ec and "up") or "flat", ec, lc
end

-- ledger{ range = "24h"|"7d"|"30d"|"all", since?, now?, bucket? } ->
-- { shapes = { {shape, runs, code_runs, model_runs, failed_runs,
--   model_calls, in_tokens, out_tokens, cache_read, cache_write,
--   calls_per_run, last_run_calls, prev_run_calls, trend, early_cpr,
--   late_cpr, unclosed_calls, compiles, promoted} ... },
--   curve = { {start, runs, model_calls, shapes, calls_per_run} ... },
--   flywheel = { shapes_down, shapes_up, reach_first, reach_last, turning },
--   totals = { shapes, runs, model_calls, calls_per_run } } | nil, why
function M.ledger(opts)
  opts = opts or {}
  local now = math.tointeger(opts.now) or os.time()
  local since = opts.since
  if not since then
    local range = opts.range or "7d"
    if range == "all" then since = 0
    else
      local secs = M.RANGES[range]
      if not secs then return nil, "range must be one of 24h, 7d, 30d, all" end
      since = now - secs
    end
  end
  local rows, truncated = query(since, now, opts.limit or M.MAX_ROWS)
  if not rows then return nil, truncated end

  local by, pending = {}, {}
  local function shape(name)
    local s = by[name]
    if not s then
      s = { shape = name, runs = 0, code_runs = 0, model_runs = 0, failed_runs = 0,
            model_calls = 0, in_tokens = 0, out_tokens = 0, cache_read = 0, cache_write = 0,
            unclosed_calls = 0, compiles = 0, promoted = false, _runs = {} }
      by[name] = s
    end
    return s
  end
  for _, r in ipairs(rows) do
    local p = decode(r.payload)
    if r.kind == "span:turn" and type(p.task_shape) == "string" then
      local k = p.task_shape .. "\0" .. tostring(r.agent_id)
      local c = pending[k] or { calls = 0, in_tokens = 0, out_tokens = 0, cache_read = 0, cache_write = 0 }
      pending[k] = c
      c.calls = c.calls + 1
      c.in_tokens = c.in_tokens + num(p.in_tokens); c.out_tokens = c.out_tokens + num(p.out_tokens)
      c.cache_read = c.cache_read + num(p.cache_read); c.cache_write = c.cache_write + num(p.cache_write)
    elseif r.kind == "shape:run" and type(p.shape) == "string" then
      local s = shape(p.shape)
      local k = p.shape .. "\0" .. tostring(r.agent_id)
      local c = pending[k] or { calls = 0, in_tokens = 0, out_tokens = 0, cache_read = 0, cache_write = 0 }
      pending[k] = nil
      local calls = math.max(c.calls, num(p.calls))
      s.runs = s.runs + 1
      if p.via == "code" then s.code_runs = s.code_runs + 1 else s.model_runs = s.model_runs + 1 end
      if p.ok == false then s.failed_runs = s.failed_runs + 1 end
      s.model_calls = s.model_calls + calls
      s.in_tokens = s.in_tokens + c.in_tokens; s.out_tokens = s.out_tokens + c.out_tokens
      s.cache_read = s.cache_read + c.cache_read; s.cache_write = s.cache_write + c.cache_write
      s._runs[#s._runs + 1] = { ts = num(r.ts), calls = calls }
    elseif r.kind == "shape:compile" and type(p.shape) == "string" then
      local s = shape(p.shape)
      s.compiles = s.compiles + 1
      if p.ok then s.promoted = true end
    end
  end
  -- calls made for a run that has not finished (or never recorded its end)
  -- still cost something: counted, but not as a run
  for k, c in pairs(pending) do
    local s = shape(k:match("^(.-)%z"))
    s.unclosed_calls = s.unclosed_calls + c.calls
    s.model_calls = s.model_calls + c.calls
    s.in_tokens = s.in_tokens + c.in_tokens; s.out_tokens = s.out_tokens + c.out_tokens
  end

  local bucket = opts.bucket or M.BUCKET
  local buckets, list = {}, {}
  local totals = { shapes = 0, runs = 0, model_calls = 0 }
  local down, up = 0, 0
  for name, s in pairs(by) do
    local runs = s._runs
    s._runs = nil
    s.calls_per_run = cpr(s.model_calls - s.unclosed_calls, s.runs)
    s.last_run_calls = runs[#runs] and runs[#runs].calls or nil
    s.prev_run_calls = runs[#runs - 1] and runs[#runs - 1].calls or nil
    s.trend, s.early_cpr, s.late_cpr = trend(runs)
    if s.trend == "down" then down = down + 1 elseif s.trend == "up" then up = up + 1 end
    if s.runs > 0 then totals.shapes = totals.shapes + 1 end
    totals.runs = totals.runs + s.runs
    totals.model_calls = totals.model_calls + s.model_calls
    for _, r in ipairs(runs) do
      local start = r.ts - r.ts % bucket
      local b = buckets[start]
      if not b then b = { start = start, runs = 0, model_calls = 0, _shapes = {} }; buckets[start] = b end
      b.runs = b.runs + 1
      b.model_calls = b.model_calls + r.calls
      b._shapes[name] = true
    end
    list[#list + 1] = s
  end
  table.sort(list, function(a, b)
    if a.model_calls ~= b.model_calls then return a.model_calls > b.model_calls end
    return a.shape < b.shape
  end)
  local curve = {}
  for _, b in pairs(buckets) do
    local n = 0
    for _ in pairs(b._shapes) do n = n + 1 end
    b._shapes, b.shapes, b.calls_per_run = nil, n, cpr(b.model_calls, b.runs)
    curve[#curve + 1] = b
  end
  table.sort(curve, function(a, b) return a.start < b.start end)
  totals.calls_per_run = cpr(totals.model_calls, totals.runs)
  local first, last = curve[1], curve[#curve]
  local fly = { shapes_down = down, shapes_up = up,
    reach_first = first and first.shapes or 0, reach_last = last and last.shapes or 0 }
  -- turning: more shapes getting cheaper than dearer, and reach not shrinking
  fly.turning = down > up and fly.reach_last >= fly.reach_first
  return { since = since, ["until"] = now, truncated = truncated or false,
    shapes = list, curve = curve, flywheel = fly, totals = totals }
end

-- ---- the compile trigger ----------------------------------------------------

-- candidates{ ledger?, equivalence?, min_runs?, range? } -> list, sorted by
-- model calls spent, of { shape, status, runs, model_calls, calls_per_run,
-- samples, conflicts, failures, reason }. status:
--   ready             enough runs and agreeing samples: draft code now
--   collecting        called often, but too few recorded inputs to check code
--   nondeterministic  the model answered one input two ways: not compilable
-- A shape already answered only by code, or with code promoted in this
-- process, is not a candidate.
function M.candidates(opts)
  opts = opts or {}
  local l = opts.ledger
  if not l then
    local why
    l, why = M.ledger({ range = opts.range or "30d" })
    if not l then return nil, why end
  end
  local eq = opts.equivalence or require("equivalence").shared()
  local min_runs = opts.min_runs or M.MIN_RUNS
  local out = {}
  for _, s in ipairs(l.shapes) do
    if s.runs >= min_runs and s.model_runs > 0 then
      local st = eq:stats(s.shape)
      if not st.promoted then
        local c = { shape = s.shape, runs = s.runs, model_runs = s.model_runs,
          model_calls = s.model_calls, calls_per_run = s.calls_per_run,
          samples = st.samples, conflicts = st.conflicts, failures = st.failures }
        if st.conflicts > 0 then
          c.status = "nondeterministic"
          c.reason = string.format("the model gave %d recorded input%s different answers",
            st.conflicts, st.conflicts == 1 and "" or "s")
        elseif st.samples < eq.min_samples then
          c.status = "collecting"
          c.reason = string.format("%d of %d recorded inputs needed to check code against the model",
            st.samples, eq.min_samples)
        else
          c.status = "ready"
          c.reason = string.format("%d runs, %d model calls; %d recorded inputs agree",
            s.runs, s.model_calls, st.samples)
        end
        out[#out + 1] = c
      end
    end
  end
  return out
end

-- proposal(candidate, equivalence?) -> text asking for the code: what the
-- shape costs, the recorded inputs and answers to match, and what the last
-- rejected draft got wrong.
function M.proposal(c, eq)
  eq = eq or require("equivalence").shared()
  local lines = {
    string.format("Compile task shape %s: %d runs cost %d model calls (%s per run).",
      c.shape, c.runs, c.model_calls, c.calls_per_run and string.format("%.1f", c.calls_per_run) or "?"),
    "Write a Lua function(args) that returns the same answer the model gave for each",
    "recorded input below, and returns nil for any input it cannot answer (the model",
    "then answers it). It must not call tools or keep state between calls.",
    "", "Recorded inputs and the model's answers:",
  }
  local samples = eq:samples(c.shape)
  for i = 1, math.min(#samples, 8) do
    lines[#lines + 1] = "  " .. json.encode(samples[i].input) .. " -> " .. json.encode(samples[i].output)
  end
  local fails = eq:failures(c.shape)
  if #fails > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "The last draft differed on:"
    for i = 1, math.min(#fails, 5) do
      local f = fails[i]
      lines[#lines + 1] = "  " .. json.encode(f.input) .. ": want " .. json.encode(f.expected)
        .. (f.error and (", error " .. f.error) or (", got " .. json.encode(f.got or json.null)))
    end
  end
  return table.concat(lines, "\n")
end

-- Drafted source runs with no host access (string/table/math and the pure
-- builtins, but not pcall, which could swallow the budget error) and a
-- bounded instruction count, in a coroutine of its own so the
-- budget hook does not replace the scheduler's on the caller.
local function pure_env()
  local env = {}
  for _, k in ipairs({ "ipairs", "pairs", "next", "select", "tonumber", "tostring", "type",
                       "error", "assert", "rawequal", "rawlen", "rawget" }) do env[k] = _G[k] end
  for _, lib in ipairs({ "string", "table", "math", "utf8" }) do
    local t = {}
    for k, v in pairs(_G[lib] or {}) do t[k] = v end
    env[lib] = t
  end
  return env
end

local function bounded(fn, budget)
  return function(args)
    local co = coroutine.create(fn)
    debug.sethook(co, function() error("compiled code ran past its instruction budget", 0) end, "", budget)
    local ok, v = coroutine.resume(co, args)
    if not ok then error(v, 0) end
    if coroutine.status(co) ~= "dead" then error("compiled code yielded", 0) end
    return v
  end
end

-- load_code(source, shape) -> function | nil, why
function M.load_code(src, shape)
  local chunk, err = load(src, "=compiled:" .. tostring(shape), "t", pure_env())
  if not chunk then return nil, err end
  local ok, fn = pcall(bounded(chunk, M.CODE_BUDGET))
  if not ok then return nil, tostring(fn) end
  if type(fn) ~= "function" then return nil, "the source must return a function(args)" end
  return bounded(fn, M.CODE_BUDGET)
end

-- compile(shape, code, { equivalence? }) -> ok, report. code is a function or
-- Lua source returning one. Promoted only when it matches the model on every
-- recorded input (equivalence promote); the outcome is a shape:compile record.
function M.compile(shape, code, opts)
  opts = opts or {}
  local eq = opts.equivalence or require("equivalence").shared()
  if type(code) == "string" then
    local fn, why = M.load_code(code, shape)
    if not fn then
      local report = { ok = false, total = 0, matched = 0, failures = {}, reason = "draft does not load: " .. tostring(why) }
      M.compiled(shape, report)
      return false, report
    end
    code = fn
  end
  if type(code) ~= "function" and not (type(code) == "table" and getmetatable(code)) then
    return false, { ok = false, total = 0, matched = 0, failures = {}, reason = "code must be a function or Lua source" }
  end
  local ok, report = eq:promote(shape, code)
  M.compiled(shape, report)
  return ok, report
end

function M.compiled(shape, report)
  local tel = rawget(_G, "bog") and bog.telemetry
  if tel and tel.shape_compile then
    tel.shape_compile({}, { shape = shape, ok = report.ok, total = report.total,
      matched = report.matched, reason = report.reason })
  end
end

-- M.drafter: function(candidate, proposal_text) -> function | Lua source |
-- nil. Unset by default: drafting with a model is an extension's choice.
M.drafter = nil
local announced = {}

-- notice(shape) -> candidate | nil: after a run of `shape`, check whether it
-- has just qualified; if so, announce it once (event compile:candidate) and,
-- when a drafter is set, draft and compile it now.
function M.notice(shape, opts)
  opts = opts or {}
  if type(shape) ~= "string" then return nil end
  -- The cheap checks first: this runs after every unit run, and the fold
  -- reads the whole range, so it is only done for a shape that could qualify.
  local eq = opts.equivalence or require("equivalence").shared()
  local st = eq:stats(shape)
  if st.promoted or st.conflicts > 0 or st.samples < eq.min_samples then return nil end
  if announced[shape] and not (opts.drafter or M.drafter) then return nil end
  local l = M.ledger({ range = "30d" })
  if not l then return nil end
  local list = M.candidates({ ledger = l, equivalence = opts.equivalence, min_runs = opts.min_runs })
  local c
  for _, x in ipairs(list or {}) do if x.shape == shape then c = x end end
  if not (c and c.status == "ready") then return nil end
  local draft = opts.drafter or M.drafter
  if not announced[shape] then
    announced[shape] = true
    local ok, ev = pcall(require, "events")
    if ok and ev.emit then pcall(ev.emit, "compile:candidate", c) end
    if rawget(_G, "bog") and bog.log then bog.log("compile candidate: " .. shape .. " (" .. c.reason .. ")") end
  end
  if draft then
    local okd, code = pcall(draft, c, M.proposal(c, opts.equivalence))
    if okd and code ~= nil then
      c.promoted, c.report = M.compile(shape, code, { equivalence = opts.equivalence })
    elseif not okd then
      c.draft_error = tostring(code)
    end
  end
  return c
end
function M._reset() announced = {} end

-- render(ledger, candidates) -> text for /ledger
function M.render(l, cands)
  local out = {}
  out[#out + 1] = string.format("%d task shapes, %d runs, %d model calls (%s per run)",
    l.totals.shapes, l.totals.runs, l.totals.model_calls,
    l.totals.calls_per_run and string.format("%.2f", l.totals.calls_per_run) or "-")
  for _, s in ipairs(l.shapes) do
    out[#out + 1] = string.format("  %-40s runs %3d (code %d)  calls %4d  %s/run  last %s prev %s  tokens %d/%d%s",
      s.shape, s.runs, s.code_runs, s.model_calls,
      s.calls_per_run and string.format("%.2f", s.calls_per_run) or "-",
      tostring(s.last_run_calls or "-"), tostring(s.prev_run_calls or "-"),
      s.in_tokens, s.out_tokens, s.trend and ("  trend " .. s.trend) or "")
  end
  local f = l.flywheel
  out[#out + 1] = string.format("flywheel: %d shapes cheaper, %d dearer; shapes handled %d -> %d%s",
    f.shapes_down, f.shapes_up, f.reach_first, f.reach_last, f.turning and " (turning)" or "")
  if cands and #cands > 0 then
    out[#out + 1] = "compile candidates:"
    for _, c in ipairs(cands) do
      out[#out + 1] = string.format("  %-40s %-16s %s", c.shape, c.status, c.reason)
    end
  end
  return table.concat(out, "\n")
end

return M
