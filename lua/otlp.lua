-- otlp.lua -- opt-in OTLP/HTTP (JSON) export of turn, model-call, tool,
-- invocation and run spans to any OpenTelemetry collector (BBENCH-35,
-- BBONE-158).
--
-- Off unless an endpoint is set: BOGGART_OTLP_ENDPOINT, or
-- otlp.configure{endpoint=...}. Off, every hook is one table lookup and no
-- span is built. On, spans are queued and POSTed in batches to <endpoint>
-- /v1/traces from a uv timer, never from the code that produced them: a slow
-- or dead collector must not slow a turn. The queue is bounded and drops its
-- oldest span when full; a batch the collector refused or never answered is
-- dropped too. Both count in status().dropped, so lost telemetry is visible
-- rather than silent. There is no retry: the local span:* records
-- (lua/telemetry.lua) are the durable copy, OTLP is a view of them.
--
-- What a span carries is shape and numbers: names, ids, model, token counts,
-- timing, status. Never prompts, tool arguments or results -- those can hold
-- anything, credentials included. The few free-text strings that do go out
-- (an exec run's intent, an error message) pass the credential scanner first.
-- Collector auth headers (BOGGART_OTLP_HEADERS, "k=v,k2=v2") are sent with
-- the request and appear nowhere else, status() included.
--
-- Attribute names follow the OpenTelemetry GenAI semantic conventions where
-- one exists (gen_ai.operation.name, gen_ai.request.model,
-- gen_ai.usage.input_tokens, gen_ai.tool.name, ...); boggart's own ids are
-- under boggart.*.
local json = require("json")
local M = {}

M.DEFAULTS = {
  max_queue = 2048,  -- spans held while waiting to send; oldest dropped past this
  max_batch = 256,   -- spans per POST
  flush_ms = 1000,   -- how long a span waits for company before a POST
  poll_ms = 20,      -- how often an in-flight POST is checked
  timeout_s = 5,     -- a POST the collector has not answered by then is dropped
  service_name = "boggart",
}

local config = {}
local queue, qhead, qtail = {}, 1, 0
local inflight -- { req, n, started }
local flush_timer, poll_timer
local stats = { exported = 0, dropped = 0, failed = 0, batches = 0 }
local last_error
local remote -- { trace_id, span_id } of the process that started this one, or nil
local relay -- fn(span): where a worker state's closed spans go instead of the queue
local current = setmetatable({}, { __mode = "k" }) -- coroutine -> span

local function uvmod()
  local ok, uv = pcall(require, "uv")
  return ok and uv or nil
end

-- "k=v,k2=v2" -> { "k: v", ... }. OTel's own header syntax, so an existing
-- OTEL_EXPORTER_OTLP_HEADERS value can be reused as is.
local function parse_headers(s)
  local out = {}
  for pair in tostring(s or ""):gmatch("[^,]+") do
    local k, v = pair:match("^%s*([^=]-)%s*=%s*(.-)%s*$")
    if k and k ~= "" then out[#out + 1] = k .. ": " .. v end
  end
  return out
end

-- The traces URL: an endpoint that already names /v1/traces is used as is,
-- otherwise it is the collector's base URL (OTEL_EXPORTER_OTLP_ENDPOINT's rule).
local function traces_url(endpoint)
  if endpoint == nil or endpoint == "" then return nil end
  endpoint = tostring(endpoint)
  if endpoint:find("/v1/traces/?$") then return endpoint end
  return (endpoint:gsub("/+$", "")) .. "/v1/traces"
end

local function load_env()
  if config.env_loaded then return end
  config.env_loaded = true
  if config.endpoint == nil then
    local e = os.getenv("BOGGART_OTLP_ENDPOINT")
    if e and e ~= "" then config.endpoint = e end
  end
  if config.headers == nil then
    local h = os.getenv("BOGGART_OTLP_HEADERS")
    if h and h ~= "" then config.headers = parse_headers(h) end
  end
end

local function opt(name) local v = config[name]; if v == nil then v = M.DEFAULTS[name] end; return v end

-- configure{endpoint, headers = "k=v,.." | {"k: v",..}, service_name,
-- max_queue, max_batch, flush_ms, timeout_s}. endpoint = false turns export
-- off even when the environment names one. Returns true.
function M.configure(o)
  o = o or {}
  for k, v in pairs(o) do
    assert(k == "endpoint" or k == "headers" or M.DEFAULTS[k] ~= nil, "otlp: unknown option " .. tostring(k))
    if k == "headers" and type(v) == "string" then v = parse_headers(v) end
    config[k] = v
  end
  config.env_loaded = true -- explicit configuration wins over the environment
  return true
end

-- Forget configuration, queue and counters (tests).
function M.reset()
  if inflight then pcall(function() inflight.req:close() end) end
  inflight = nil
  for _, t in ipairs({ flush_timer, poll_timer }) do
    if t then pcall(function() t:stop(); t:close() end) end
  end
  flush_timer, poll_timer = nil, nil
  config, queue, qhead, qtail = {}, {}, 1, 0
  stats = { exported = 0, dropped = 0, failed = 0, batches = 0 }
  last_error = nil
  remote, relay = nil, nil
end

function M.enabled()
  if relay then return true end
  if not config.env_loaded then load_env() end
  return config.endpoint ~= nil and config.endpoint ~= false and config.endpoint ~= ""
end

local function queued() return qtail - qhead + 1 end

function M.status()
  local url = M.enabled() and not relay and traces_url(config.endpoint) or nil
  -- userinfo in a URL is a credential; the status line never carries it
  if url then url = url:gsub("^(%a[%w+.-]*://)[^/@]*@", "%1") end
  return { enabled = M.enabled(), endpoint = url, queued = queued(),
           inflight = inflight and inflight.n or 0, exported = stats.exported,
           dropped = stats.dropped, failed = stats.failed, batches = stats.batches,
           last_error = last_error }
end

-- ---- ids and clocks ---------------------------------------------------------

local function hex(bytes)
  return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function random_hex(n)
  local uv = uvmod()
  local ok, b = false, nil
  if uv and uv.random then ok, b = pcall(uv.random, n) end
  if not ok or type(b) ~= "string" or #b ~= n then
    local t = {}
    for i = 1, n do t[i] = string.char(math.random(0, 255)) end
    b = table.concat(t)
  end
  return hex(b)
end

M.span_id = function() return random_hex(8) end

-- One trace per boggart run: the id is derived from the run id, so every
-- agent of a fan-out (they share run_id) lands in the same trace without
-- passing a context between them. A remote parent (set_remote_parent) replaces
-- it: the trace is then the caller's.
function M.trace_id(key)
  if key == nil then return random_hex(16) end
  return require("hash_c").sha256("boggart-trace\0" .. tostring(key)):sub(1, 32)
end

-- Wall clock in Unix nanoseconds, as a 64-bit integer.
function M.now_ns()
  local uv = uvmod()
  if uv and uv.gettimeofday then
    local s, us = uv.gettimeofday()
    if s then return math.tointeger(s) * 1000000000 + math.tointeger(us or 0) * 1000 end
  end
  return os.time() * 1000000000
end

-- ---- spans --------------------------------------------------------------------

local function scrub(s)
  local ok, r = pcall(function() return require("secretscan").redact(s) end)
  return ok and r or "[unavailable]"
end

-- ---- trace context across processes (W3C Trace Context) ------------------------
-- A process started to do part of a larger piece of work (a coding run's
-- child, lua/runjob.lua) has no span of its caller's to nest under: its run id
-- is new, so its trace would be too. The caller hands it a traceparent, and
-- every span that would have been a root here becomes a child of that one.

-- "00-<trace id>-<span id>-<flags>" -> { trace_id, span_id } | nil. Malformed
-- is nil and not an error, as the spec asks: a bad header costs the link to
-- the caller, never the work. A version above 00 may carry more fields after
-- the flags; version 00 may not.
function M.parse_traceparent(s)
  if type(s) ~= "string" then return nil end
  local ver, tid, sid, flags, rest = s:match("^(%x%x)%-(%x+)%-(%x+)%-(%x%x)(.*)$")
  if not ver or s:find("%u") or ver == "ff" or #tid ~= 32 or #sid ~= 16 then return nil end
  if tid:find("^0+$") or sid:find("^0+$") then return nil end
  if rest ~= "" and (ver == "00" or rest:sub(1, 1) ~= "-") then return nil end
  return { trace_id = tid, span_id = sid }
end

-- The traceparent naming a span as parent. Always "sampled": boggart keeps
-- every span it starts.
function M.traceparent(span)
  if not span then return nil end
  return "00-" .. span.trace_id .. "-" .. span.span_id .. "-01"
end

-- What to hand a process started from here: the current span on this
-- coroutine, else the context this process was itself given (so a chain does
-- not break at a link that exports nothing), else nil.
function M.context()
  return M.traceparent(M.current() or remote)
end

-- Adopt a caller's traceparent for the whole process, not one coroutine: the
-- sub-agents a run spawns turn on coroutines of their own, and they belong to
-- the caller's trace too. nil or a malformed value clears it.
-- -> whether one is now set
function M.set_remote_parent(tp)
  remote = M.parse_traceparent(tp)
  return remote ~= nil
end

-- spec: { name, parent = span | nil, trace_key = any (no parent),
--         kind = "internal"|"client"|"server", attrs = {}, start_ns }
-- -> span, or nil when export is off.
function M.start(spec)
  if not M.enabled() then return nil end
  local parent = spec.parent or remote
  return {
    name = tostring(spec.name or "span"),
    trace_id = parent and parent.trace_id or M.trace_id(spec.trace_key),
    span_id = M.span_id(),
    parent_span_id = parent and parent.span_id or nil,
    kind = spec.kind or "internal",
    start_ns = spec.start_ns or M.now_ns(),
    attrs = spec.attrs or {},
  }
end

-- Add attributes to an open span.
function M.set(span, attrs)
  if not span then return end
  for k, v in pairs(attrs or {}) do span.attrs[k] = v end
end

-- Add numbers to an open span's attributes (token usage summed over rounds).
function M.add(span, attrs)
  if not span then return end
  for k, v in pairs(attrs or {}) do
    if type(v) == "number" then span.attrs[k] = (span.attrs[k] or 0) + v end
  end
end

local function enqueue(s)
  if relay then return relay(s) end
  local max = opt("max_queue")
  while queued() >= max do
    queue[qhead] = nil
    qhead = qhead + 1
    stats.dropped = stats.dropped + 1
  end
  qtail = qtail + 1
  queue[qtail] = s
  M.schedule()
end

-- Close a span and queue it. err: nil (ok) or a message/true (error status).
function M.finish(span, attrs, err)
  if not span or span.end_ns then return end
  M.set(span, attrs)
  span.end_ns = M.now_ns()
  if span.end_ns < span.start_ns then span.end_ns = span.start_ns end
  if err ~= nil and err ~= false then
    span.status = { code = 2, message = type(err) == "string" and scrub(err):sub(1, 512) or nil }
  end
  enqueue(span)
end

-- The span work on this coroutine nests under (a tool span while the tool
-- runs, an exec run's span while its program runs).
function M.current()
  local co = coroutine.running()
  return current[co]
end

-- Set the current span for this coroutine; returns the previous one, to be
-- passed back to restore().
function M.push(span)
  local co = coroutine.running()
  local prev = current[co]
  current[co] = span
  return prev
end
function M.restore(prev) current[coroutine.running()] = prev end

-- ---- turns on worker actors ------------------------------------------------------
-- An agent's turn usually runs in another Lua state on another thread
-- (workers.coordinator), with its own copy of this module. That state lives
-- for one turn and its loop stops with it, so a queue there would be lost, and
-- it cannot see a span or an endpoint set on the main thread. So it keeps no
-- queue: the main thread tells it whether export is on and what to nest under
-- (carry), it adopts that (join), and each span it closes is posted back and
-- queued on the main thread (accept).
function M.carry()
  if not M.enabled() then return nil end
  return { parent = M.context() }
end

-- carried: what carry() returned over there, or nil when export is off, which
-- must hold here even if the environment names an endpoint.
function M.join(carried, post)
  if type(carried) ~= "table" then return M.configure{ endpoint = false } end
  M.set_remote_parent(carried.parent)
  relay = function(s)
    -- Nanoseconds as text: past 2^53 a JSON number may come back rounded.
    post({ name = s.name, trace_id = s.trace_id, span_id = s.span_id, parent_span_id = s.parent_span_id,
      kind = s.kind, start_ns = string.format("%d", s.start_ns), end_ns = string.format("%d", s.end_ns),
      attrs = s.attrs, status = s.status })
  end
end

function M.accept(s)
  if not M.enabled() or type(s) ~= "table" then return end
  s.start_ns, s.end_ns = math.tointeger(tonumber(s.start_ns)), math.tointeger(tonumber(s.end_ns))
  if not (s.start_ns and s.end_ns and s.trace_id and s.span_id) then return end
  enqueue(s)
end

-- ---- encoding -------------------------------------------------------------------

local KIND = { internal = 1, server = 2, client = 3, producer = 4, consumer = 5 }

local function value(v)
  local t = type(v)
  if t == "string" then return { stringValue = v }
  elseif t == "boolean" then return { boolValue = v }
  elseif t == "number" then
    if math.type(v) == "integer" then return { intValue = tostring(v) } end
    if v == math.floor(v) and v > -2^53 and v < 2^53 then return { intValue = string.format("%d", v) } end
    return { doubleValue = v }
  elseif t == "table" then
    local vals = {}
    for _, x in ipairs(v) do vals[#vals + 1] = value(x) end
    return { arrayValue = { values = #vals > 0 and vals or json.array } }
  end
  return { stringValue = tostring(v) }
end

local function attributes(attrs)
  local keys = {}
  for k, v in pairs(attrs or {}) do if v ~= nil then keys[#keys + 1] = k end end
  table.sort(keys)
  local out = {}
  for _, k in ipairs(keys) do out[#out + 1] = { key = k, value = value(attrs[k]) } end
  return #out > 0 and out or json.array
end

-- The OTLP/JSON ExportTraceServiceRequest body for a list of closed spans.
function M.encode(spans)
  local out = {}
  for _, s in ipairs(spans) do
    out[#out + 1] = {
      traceId = s.trace_id, spanId = s.span_id, parentSpanId = s.parent_span_id,
      name = s.name, kind = KIND[s.kind] or 1,
      startTimeUnixNano = string.format("%d", s.start_ns),
      endTimeUnixNano = string.format("%d", s.end_ns or s.start_ns),
      attributes = attributes(s.attrs),
      status = s.status or { code = 0 },
    }
  end
  local version = (bog and bog.version) or (boggart and boggart.version) or nil
  return json.encode({ resourceSpans = { {
    resource = { attributes = attributes({ ["service.name"] = opt("service_name"),
                                           ["telemetry.sdk.name"] = "boggart",
                                           ["telemetry.sdk.language"] = "lua" }) },
    scopeSpans = { { scope = { name = "boggart", version = type(version) == "string" and version or nil },
                     spans = #out > 0 and out or json.array } },
  } } })
end

-- ---- transport --------------------------------------------------------------------

local function stop_poll()
  if poll_timer then pcall(function() poll_timer:stop() end) end
end

-- Check the in-flight POST; settle it when it ended or ran out of time.
local function settle(force)
  if not inflight then return true end
  local st, code = inflight.req:status()
  local now = (uvmod() and uvmod().hrtime() / 1e6) or (os.clock() * 1000)
  local late = now - inflight.started > opt("timeout_s") * 1000 + 500
  if st == "running" and not late and not force then return false end
  if st == "done" and type(code) == "number" and code >= 200 and code < 300 then
    stats.exported = stats.exported + inflight.n
  else
    stats.failed = stats.failed + 1
    stats.dropped = stats.dropped + inflight.n
    last_error = st == "done" and ("HTTP " .. tostring(code))
      or st == "running" and "timeout" or tostring(code or st)
  end
  pcall(function() inflight.req:close() end)
  inflight = nil
  return true
end

local function begin_post()
  if inflight or queued() <= 0 then return false end
  if not (http and http.begin) then
    last_error = "http unavailable"
    return false
  end
  local batch = {}
  local max = opt("max_batch")
  while qhead <= qtail and #batch < max do
    batch[#batch + 1] = queue[qhead]
    queue[qhead] = nil
    qhead = qhead + 1
  end
  local headers = { "content-type: application/json" }
  for _, h in ipairs(config.headers or {}) do headers[#headers + 1] = h end
  local ok, req = pcall(http.begin, { url = traces_url(config.endpoint), method = "POST",
    headers = headers, body = M.encode(batch), timeout = opt("timeout_s") })
  if not ok or not req then
    stats.failed = stats.failed + 1
    stats.dropped = stats.dropped + #batch
    last_error = tostring(req)
    return false
  end
  stats.batches = stats.batches + 1
  local uv = uvmod()
  inflight = { req = req, n = #batch, started = uv and uv.hrtime() / 1e6 or os.clock() * 1000 }
  return true
end

local function timer(ms, rep, fn)
  local uv = uvmod()
  if not (uv and uv.new_timer) then return nil end
  local t = uv.new_timer()
  t:start(ms, rep, fn)
  -- Telemetry never keeps a finished process alive; drain() is the exit path.
  pcall(function() t:unref() end)
  return t
end

local poll_tick
poll_tick = function()
  if not settle(false) then return end
  -- More waiting: send the next batch straight away rather than after flush_ms.
  if begin_post() then return end
  stop_poll()
end

local function start_poll()
  if poll_timer then
    pcall(function() poll_timer:start(opt("poll_ms"), opt("poll_ms"), poll_tick) end)
  else
    poll_timer = timer(opt("poll_ms"), opt("poll_ms"), poll_tick)
  end
end

-- Start a POST now if none is in flight (async: returns at once).
function M.flush()
  if not M.enabled() then return false end
  if inflight then settle(false) end
  if inflight then return false end
  local started = begin_post()
  if started then start_poll() end
  return started
end

-- Arm the flush timer: a full batch goes at once, anything less after flush_ms.
function M.schedule()
  if queued() >= opt("max_batch") and not inflight then
    M.flush()
    return
  end
  if flush_timer and flush_timer:is_active() then return end
  local function fire() M.flush() end
  if flush_timer then
    pcall(function() flush_timer:start(opt("flush_ms"), 0, fire) end)
  else
    flush_timer = timer(opt("flush_ms"), 0, fire)
  end
end

-- Send what is queued and wait for it, up to timeout_ms: the exit path of a
-- one-shot run, whose loop is about to stop. -> status()
function M.drain(timeout_ms)
  if not M.enabled() then return M.status() end
  local uv = uvmod()
  local function now() return uv and uv.hrtime() / 1e6 or os.clock() * 1000 end
  local deadline = now() + (timeout_ms or 2000)
  while (inflight or queued() > 0) and now() < deadline do
    if not inflight then
      if not begin_post() then break end
    end
    if http and http.pump then http.pump(20) elseif uv then uv.run("nowait") end
    settle(false)
  end
  if inflight then settle(true) end
  return M.status()
end

return M
