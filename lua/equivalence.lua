-- equivalence.lua -- the check a compiled step must pass before it replaces a
-- model step (BSWARM-87, docs/compounding.md).
--
-- Compiling a model step into code is only safe if the code does what the
-- model did. So a ledger records, per task shape, the inputs a model step saw
-- and what it answered; a candidate code step is replayed over those recorded
-- inputs and promoted only when it matches every one. A mismatch keeps the
-- model step and keeps the inputs it failed on, so whoever drafts the next
-- candidate can see what it got wrong.
--
--   local eq = require("equivalence").new{ store = equivalence.kv_store() }
--   local step = eq:step("summarise-diff", model_callable)   -- records samples
--   ... the model step runs on real inputs ...
--   local ok, report = eq:promote("summarise-diff", code_fn)  -- replay, then trust
--
-- A promoted step still runs as first(code, model): the code is a prefer
-- before (lua/callable.lua), so an input it declines or fails on reaches the
-- model, which records it as one more sample.
--
-- Samples are JSON values: an input that cannot be stored cannot be replayed,
-- so it is not recorded. The samples and the failures persist when a store is
-- given. A promotion persists too when the code came as Lua source
-- (promote(shape, fn, { source })): a later process reloads the source and
-- replays the recorded inputs again before it trusts it, so code that no
-- longer matches what the model answers is dropped, not run. A promotion of
-- a bare function lives only in the process that made it.
local json = require("json")

local M = {}
M.MIN_SAMPLES = 3    -- fewer recorded inputs than this proves nothing
M.MAX_SAMPLES = 32   -- per shape; the oldest is dropped first
M.MAX_FAILURES = 16  -- per shape

local Ledger = {}
Ledger.__index = Ledger

local function encode(v)
  local ok, s = pcall(json.encode, v)
  if ok and type(s) == "string" then return s end
end

local function shape_ok(shape)
  return type(shape) == "string" and #shape > 0 and #shape <= 128
end

-- A store over the process's key-value store, for samples that outlive the
-- process. nil when there is no store open.
function M.kv_store()
  local s = rawget(_G, "bog") and bog.store
  if not (s and s.kv_get and s.kv_set) then return nil end
  if s.is_open and not s.is_open() then return nil end
  return { get = function(k) return s.kv_get(k) end, set = function(k, v) return s.kv_set(k, v) end }
end

local function memory_store()
  local t = {}
  return { get = function(k) return t[k] end, set = function(k, v) t[k] = v end }
end

-- new{ store = {get, set}, min_samples, max_samples, compare = fn(expected, got, input) }
function M.new(opts)
  opts = opts or {}
  return setmetatable({
    store = opts.store or memory_store(),
    min_samples = opts.min_samples or M.MIN_SAMPLES,
    max_samples = opts.max_samples or M.MAX_SAMPLES,
    compare = opts.compare,
    -- loader(source, shape) -> function | nil, why: how persisted source
    -- becomes code again (costledger.load_code: sandboxed and bounded)
    loader = opts.loader or function(src, shape) return require("costledger").load_code(src, shape) end,
    promoted = {},
    reloaded = {},  -- shape -> true once this process tried the persisted source
  }, Ledger)
end

function Ledger:load(shape)
  local raw = self.store.get("equivalence." .. shape)
  local ok, rec = pcall(json.decode, raw or "")
  if not ok or type(rec) ~= "table" then rec = {} end
  rec.samples = type(rec.samples) == "table" and rec.samples or {}
  rec.failures = type(rec.failures) == "table" and rec.failures or {}
  return rec
end

function Ledger:save(shape, rec)
  self.store.set("equivalence." .. shape, json.encode(rec))
end

-- record(shape, input, output): a model step answered `output` for `input`.
-- A repeated input keeps its latest answer. -> true | nil, why
function Ledger:record(shape, input, output)
  if not shape_ok(shape) then return nil, "shape must be a non-empty string of at most 128 bytes" end
  if output == nil then return nil, "a model step that answered nothing is not a sample" end
  local ein, eout = encode(input), encode(output)
  if not ein or not eout then return nil, "input and output must be JSON values to be replayed" end
  local rec = self:load(shape)
  for i = #rec.samples, 1, -1 do
    if rec.samples[i].input == ein then
      -- The same input asked again is the evidence a step is deterministic:
      -- an answer that changes means no code can match the model on it, and
      -- the compile trigger (lua/costledger.lua) leaves the shape alone.
      rec.repeats = (tonumber(rec.repeats) or 0) + 1
      if rec.samples[i].output ~= eout then rec.conflicts = (tonumber(rec.conflicts) or 0) + 1 end
      table.remove(rec.samples, i)
    end
  end
  rec.samples[#rec.samples + 1] = { input = ein, output = eout }
  while #rec.samples > self.max_samples do table.remove(rec.samples, 1) end
  self:save(shape, rec)
  return true
end

-- samples(shape) -> { { input, output }, ... } decoded, oldest first
function Ledger:samples(shape)
  local out = {}
  for _, s in ipairs(self:load(shape).samples) do
    out[#out + 1] = { input = json.decode(s.input), output = json.decode(s.output) }
  end
  return out
end

-- stats(shape) -> { samples, repeats, conflicts, failures, promoted }:
-- how much evidence the shape has and whether it looks deterministic.
-- promoted: code answers for the shape now (promoted here, or persisted
-- source reloaded and re-checked); promoted_before: a promotion is on record.
function Ledger:stats(shape)
  -- first: reloading persisted code may demote it, which rewrites the record
  local promoted = shape_ok(shape) and self:promoted_code(shape) ~= nil or false
  local rec = shape_ok(shape) and self:load(shape) or { samples = {}, failures = {} }
  return { samples = #rec.samples, repeats = tonumber(rec.repeats) or 0,
           conflicts = tonumber(rec.conflicts) or 0, failures = #rec.failures,
           promoted = promoted,
           promoted_before = type(rec.promoted) == "table" }
end

-- failures(shape) -> the inputs the last rejected candidate got wrong
function Ledger:failures(shape)
  return self:load(shape).failures
end

-- check(shape, code) -> report: replay every recorded input through `code`
-- (a function or Callable) and compare with what the model answered.
--   { ok, total, matched, failures = { { input, expected, got?, error? } }, reason? }
function Ledger:check(shape, code)
  local report = { ok = false, total = 0, matched = 0, failures = {} }
  if not shape_ok(shape) then report.reason = "invalid shape"; return report end
  for _, s in ipairs(self:samples(shape)) do
    report.total = report.total + 1
    -- each replay gets its own copy: a step that mutates its input cannot
    -- change what the next comparison sees
    local input = json.decode(json.encode(s.input))
    local ok, got = pcall(code, input)
    local same, why = false, nil
    if not ok then
      why = tostring(got); got = nil
    elseif self.compare then
      local cok, verdict = pcall(self.compare, s.output, got, s.input)
      same = cok and verdict == true
      if not same then why = cok and type(verdict) == "string" and verdict or nil end
    else
      same = encode(got) ~= nil and encode(got) == encode(s.output)
    end
    if same then report.matched = report.matched + 1
    else
      report.failures[#report.failures + 1] = { input = s.input, expected = s.output, got = got, error = why }
    end
  end
  if report.total < self.min_samples then
    report.reason = string.format("%d recorded input%s; %d needed before code can replace the model",
      report.total, report.total == 1 and "" or "s", self.min_samples)
  elseif #report.failures > 0 then
    report.reason = string.format("%d of %d recorded inputs differ from the model", #report.failures, report.total)
  else
    report.ok = true
  end
  return report
end

-- promote(shape, code) -> true, report | false, report. Only a candidate that
-- matches the model on every recorded input replaces it; otherwise the model
-- step stays and the failing inputs are kept for the next attempt.
function Ledger:promote(shape, code, opts)
  local report = self:check(shape, code)
  local rec = self:load(shape)
  if report.ok then
    self.promoted[shape] = code
    self.reloaded[shape] = true
    rec.failures = {}
    local src = opts and opts.source
    rec.promoted = { samples = report.total, source = type(src) == "string" and src or nil }
  else
    rec.failures = {}
    for i = 1, math.min(#report.failures, M.MAX_FAILURES) do
      local f = report.failures[i]
      rec.failures[i] = { input = f.input, expected = f.expected,
                          got = encode(f.got) and f.got or nil, error = f.error }
    end
  end
  if shape_ok(shape) then self:save(shape, rec) end
  return report.ok, report
end

-- demote(shape): the code stops answering, here and in later processes.
function Ledger:demote(shape)
  self.promoted[shape] = nil
  self.reloaded[shape] = true
  if not shape_ok(shape) then return end
  local rec = self:load(shape)
  if rec.promoted then rec.promoted = nil; self:save(shape, rec) end
end

-- promoted_code(shape) -> the code answering for the shape, or nil. The first
-- ask in a process reloads source an earlier process promoted, and replays
-- the recorded inputs through it: the samples may have moved on since (newer
-- answers replace older ones), and code that no longer matches is demoted
-- with the inputs it got wrong kept, as a rejected draft's are.
function Ledger:promoted_code(shape)
  local code = self.promoted[shape]
  if code or self.reloaded[shape] or not shape_ok(shape) then return code end
  self.reloaded[shape] = true
  local rec = self:load(shape)
  local src = type(rec.promoted) == "table" and rec.promoted.source
  if type(src) ~= "string" then return nil end
  local fn, why = self.loader(src, shape)
  local report
  if fn then report = self:check(shape, fn)
  else report = { ok = false, failures = {}, reason = "persisted code does not load: " .. tostring(why) } end
  if report.ok then
    self.promoted[shape] = fn
    return fn
  end
  rec.promoted = nil
  rec.failures = {}
  for i = 1, math.min(#report.failures, M.MAX_FAILURES) do
    local f = report.failures[i]
    rec.failures[i] = { input = f.input, expected = f.expected,
                        got = encode(f.got) and f.got or nil, error = f.error }
  end
  rec.stale = report.reason
  self:save(shape, rec)
  return nil
end

-- step(shape, model) -> a Callable for the step. Until a candidate is
-- promoted it is the model, recording each answer as a sample; once promoted
-- the code runs first and the model answers whatever the code will not.
--
-- Each invocation is one run of the shape in the cost ledger
-- (lua/costledger.lua): answered by code, or by one model step.
function Ledger:step(shape, model)
  local callable = require("callable")
  local m = callable.coerce(model)
  local ledger = self
  return callable.new({
    name = shape,
    prefer = true,
    before = function(ctx)
      local code = ledger:promoted_code(shape)
      if not code then return nil end
      local v = code(ctx.args)
      if v ~= nil then ctx.__eq_via = "code"; return { done = v } end
    end,
    run = function(args, ctx)
      if ctx then ctx.__eq_via = "model" end
      local ein = encode(args)
      local out = m(args)
      if ein then ledger:record(shape, json.decode(ein), out) end
      return out
    end,
    finally = function(ctx, _, err)
      local via = ctx and ctx.__eq_via
      if via then
        pcall(require("costledger").run, nil, shape,
          { via = via, ok = err == nil, calls = via == "model" and 1 or 0 })
      end
    end,
  })
end

-- shared() -> the process's ledger over the key-value store (in memory when
-- no store is open): the one spawned skill units record into and the compile
-- trigger reads, so a promotion there changes how the next unit runs.
local shared
function M.shared()
  if not shared then
    -- resolved on each access: a store opened after the ledger was made is
    -- used from then on, and memory holds what came before it
    local mem = memory_store()
    shared = M.new({ store = {
      get = function(k) local kv = M.kv_store(); if kv then return kv.get(k) end return mem.get(k) end,
      set = function(k, v) local kv = M.kv_store(); if kv then return kv.set(k, v) end return mem.set(k, v) end,
    } })
  end
  return shared
end
function M._reset_shared() shared = nil end

return M
