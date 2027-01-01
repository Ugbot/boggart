-- usage.lua -- token usage and an ESTIMATED cost over a time range (BMUX-212).
--
-- One fold over the telemetry span:turn records (lua/telemetry.lua, written by
-- api.lua's record_call for every model call), grouped by provider, model and
-- thread. The serve route GET /usage and the cTUI/REPL `/usage` command both
-- call M.summary, so they always show the same totals for the same range.
--
-- Costs are estimates from the prices `/cost` and budgets use (api.price_for:
-- the catalog's price of a model, else api.PRICING): not an invoice. A call recorded against a
-- local endpoint (provider "local") costs 0 and is counted under local_calls.
-- Records written before the provider field existed group as "unknown".
local M = {}

M.RANGES = { ["24h"] = 24 * 3600, ["7d"] = 7 * 24 * 3600, ["30d"] = 30 * 24 * 3600 }
M.DEFAULT_RANGE = "24h"
-- The most span:turn rows one summary reads. A range with more is summed over
-- the newest MAX_ROWS and says truncated = true.
M.MAX_ROWS = 200000
M.PAGE = 500                  -- records read and folded between two pauses
M.NOTE = "estimated_cost_usd is an estimate from list prices per model, not a bill"

local function decode(s)
  if type(s) ~= "string" or s == "" then return {} end
  local ok, d = pcall(bog.json.decode, s)
  return (ok and type(d) == "table") and d or {}
end

local function num(v) return math.tointeger(v) or (type(v) == "number" and v) or 0 end

-- session id -> thread id, from each thread's current session and every session
-- a turn of it was recorded under (a model switch or move may change it).
local function thread_index()
  local by_sid, titles = {}, {}
  local db = bog.db
  if not db then return by_sid, titles end
  local okt, rows = pcall(db.query, db, "SELECT id,title,session_id FROM threads", {})
  if okt and type(rows) == "table" then
    for _, r in ipairs(rows) do
      titles[r.id] = r.title
      if r.session_id ~= nil then by_sid[tostring(r.session_id)] = r.id end
    end
  end
  local okn, turns = pcall(db.query, db,
    "SELECT DISTINCT thread_id,session_id FROM thread_turns WHERE session_id >= 0", {})
  if okn and type(turns) == "table" then
    for _, r in ipairs(turns) do
      local k = tostring(r.session_id)
      if by_sid[k] == nil then by_sid[k] = r.thread_id end
    end
  end
  return by_sid, titles
end

local function bucket()
  return { calls = 0, input_tokens = 0, output_tokens = 0, cache_read_tokens = 0,
    cache_write_tokens = 0, estimated_cost_usd = 0, unreported_calls = 0 }
end

local function add(b, d, cost)
  b.calls = b.calls + 1
  if d.usage_reported == false then b.unreported_calls = b.unreported_calls + 1 end
  b.input_tokens = b.input_tokens + num(d.in_tokens)
  b.output_tokens = b.output_tokens + num(d.out_tokens)
  b.cache_read_tokens = b.cache_read_tokens + num(d.cache_read)
  b.cache_write_tokens = b.cache_write_tokens + num(d.cache_write)
  b.estimated_cost_usd = b.estimated_cost_usd + cost
end

-- The estimated USD for one call's tokens. 0 for a local endpoint.
-- prices, when given, keeps what was looked up: one table for many calls
function M.call_cost(d, prices)
  if d.provider == "local" then return 0 end
  local api = bog.api or require("api")
  local p = prices and prices[d.model or ""]
  if not p then
    p = { api.price_for(d.model) }
    if prices then prices[d.model or ""] = p end
  end
  local pin, pout = p[1], p[2]
  return (num(d.in_tokens) * pin + num(d.out_tokens) * pout
    + num(d.cache_read) * pin * api.CACHE_READ_RATIO
    + num(d.cache_write) * pin * api.CACHE_WRITE_RATIO) / 1e6
end

local function round(v) return math.floor(v * 1e6 + 0.5) / 1e6 end

local function sorted(map, key)
  local out = {}
  for k, b in pairs(map) do
    b[key] = k
    b.estimated_cost_usd = round(b.estimated_cost_usd)
    out[#out + 1] = b
  end
  table.sort(out, function(a, b)
    if a.estimated_cost_usd ~= b.estimated_cost_usd then return a.estimated_cost_usd > b.estimated_cost_usd end
    local ta = a.input_tokens + a.output_tokens
    local tb = b.input_tokens + b.output_tokens
    if ta ~= tb then return ta > tb end
    return tostring(a[key]) < tostring(b[key])
  end)
  return out
end

-- summary{range = "24h"|"7d"|"30d", now = epoch seconds?, pause = fn?} -> table | nil, why
-- The records are read a page at a time; pause, when given, runs between pages,
-- so a caller on a scheduler actor lets the loop turn (BMUX-305).
function M.summary(opts)
  opts = opts or {}
  local range = opts.range
  if range == nil or range == "" then range = M.DEFAULT_RANGE end
  local secs = M.RANGES[range]
  if not secs then return nil, "range must be one of 24h, 7d, 30d" end
  local now = math.tointeger(opts.now) or os.time()
  local since = now - secs
  if not bog.db then pcall(bog.store.open) end
  local db = bog.db
  if not db then return nil, "the store is not open" end
  local truncated = false
  local by_sid, titles = thread_index()
  local total = bucket()
  total.local_calls = 0
  local providers, models, threads, prices = {}, {}, {}, {}
  local function fold(r)
    local d = decode(r.payload)
    local provider = (type(d.provider) == "string" and d.provider ~= "") and d.provider or "unknown"
    local model = (type(d.model) == "string" and d.model ~= "") and d.model or "unknown"
    d.provider = provider
    local cost = M.call_cost(d, prices)
    add(total, d, cost)
    if provider == "local" then total.local_calls = total.local_calls + 1 end
    providers[provider] = providers[provider] or bucket()
    add(providers[provider], d, cost)
    local mk = provider .. "\0" .. model
    if not models[mk] then models[mk] = bucket(); models[mk].provider = provider; models[mk].model_id = model end
    add(models[mk], d, cost)
    local tid = by_sid[tostring(r.agent_id)]
    if tid then
      threads[tid] = threads[tid] or bucket()
      add(threads[tid], d, cost)
    end
  end
  -- newest first, each page starting after the last row of the one before
  local seen, ts, id = 0, now + 1, 0
  repeat
    local rows = db:query("SELECT id,ts,agent_id,payload FROM records WHERE kind='span:turn' AND ts>=? "
      .. "AND (ts,id)<(?,?) ORDER BY ts DESC,id DESC LIMIT ?", { since, ts, id, M.PAGE })
    for _, r in ipairs(rows) do
      if seen == M.MAX_ROWS then truncated = true; break end
      seen, ts, id = seen + 1, r.ts, r.id
      fold(r)
    end
    if opts.pause then opts.pause() end
  until truncated or #rows < M.PAGE
  total.estimated_cost_usd = round(total.estimated_cost_usd)
  local by_model = sorted(models, "key")
  for _, b in ipairs(by_model) do b.model, b.key, b.model_id = b.model_id, nil, nil end
  local by_thread = sorted(threads, "thread_id")
  for _, b in ipairs(by_thread) do b.title = titles[b.thread_id] end
  return {
    range = range, since = since, ["until"] = now, estimate = true, note = M.NOTE,
    truncated = truncated, totals = total,
    by_provider = sorted(providers, "provider"), by_model = by_model, by_thread = by_thread,
  }
end

local function fmt_tokens(n)
  if n >= 1e6 then return string.format("%.2fM", n / 1e6) end
  if n >= 1e4 then return string.format("%.1fk", n / 1e3) end
  return tostring(math.tointeger(n) or n)
end
M.fmt_tokens = fmt_tokens

local function clean(s)
  -- titles and model ids are stored text: no control bytes reach the terminal
  return (tostring(s or ""):gsub("[%z\1-\31\127]", "?"))
end

local function line(label, b)
  return string.format("  %-28s %6d calls  in %-8s out %-8s cache r/w %s/%s  ~$%.4f",
    clean(label):sub(1, 28), b.calls, fmt_tokens(b.input_tokens), fmt_tokens(b.output_tokens),
    fmt_tokens(b.cache_read_tokens), fmt_tokens(b.cache_write_tokens), b.estimated_cost_usd)
end

-- render(summary, limit?) -> text, the same totals GET /usage returns
function M.render(s, limit)
  limit = limit or 8
  local t = s.totals
  local out = {
    string.format("usage, last %s: %d calls  in %s  out %s  cache read %s  cache write %s  est. $%.4f",
      s.range, t.calls, fmt_tokens(t.input_tokens), fmt_tokens(t.output_tokens),
      fmt_tokens(t.cache_read_tokens), fmt_tokens(t.cache_write_tokens), t.estimated_cost_usd),
  }
  if t.local_calls > 0 then out[#out + 1] = string.format("  (%d local calls at no per-token cost)", t.local_calls) end
  if t.unreported_calls > 0 then
    out[#out + 1] = string.format("  (%d calls reported no usage and count as 0)", t.unreported_calls)
  end
  if s.truncated then out[#out + 1] = "  (only the newest " .. M.MAX_ROWS .. " calls were counted)" end
  local function section(title, list, key)
    if #list == 0 then return end
    out[#out + 1] = title
    for i, b in ipairs(list) do
      if i > limit then out[#out + 1] = string.format("  ... %d more", #list - limit); break end
      local label = b[key]
      if key == "thread_id" and b.title then label = b.thread_id .. " " .. b.title end
      if key == "model" then label = b.provider .. "/" .. b.model end
      out[#out + 1] = line(label, b)
    end
  end
  section("by provider", s.by_provider, "provider")
  section("by model", s.by_model, "model")
  section("by thread", s.by_thread, "thread_id")
  out[#out + 1] = "costs are estimates from list prices, not a bill"
  return table.concat(out, "\n")
end

-- GET /usage?range=24h|7d|30d on serve (installed by lua/control.lua).
function M.install(C)
  local json = require("json")
  C.route("GET", "/usage", function(req)
    local q = C.parse_query(req.query) or {}
    for k in pairs(q) do
      if k ~= "range" then
        return 400, json.encode({ error = "unsupported query `" .. tostring(k):sub(1, 40) .. "`" }),
          { content_type = "application/json" }
      end
    end
    -- off the loop: a busy month is many thousand records to decode
    return require("threadapi").offloop_route(req, "usage", function()
      local s, why = M.summary({ range = q.range,
        pause = require("ship").is_offloop() and function() coroutine.yield() end or nil })
      if not s then
        return (why and why:find("^range")) and 400 or 503, json.encode({ error = why }),
          { content_type = "application/json" }
      end
      for _, k in ipairs({ "by_provider", "by_model", "by_thread" }) do
        if #s[k] == 0 then s[k] = json.array end
      end
      return 200, json.encode(s), { content_type = "application/json" }
    end)
  end, "token usage and estimated cost by provider, model and thread: ?range=24h|7d|30d (default 24h)")
end

return M
