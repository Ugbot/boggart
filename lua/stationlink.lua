-- stationlink.lua -- policy for the native LLM Station ZMQ transport (src/lstation.c).
--
-- C moves bytes; this file decides. The transport rule is binary
-- (docs/station-zmq.md): when the ZMQ client is built and a daemon answers a
-- ping, everything that uses LLM Station goes over ZMQ and the MCP mount is
-- not connected. When it is not built, or no daemon is reachable, or a call
-- dies mid-flight, station-backed tools degrade to the native tiers (bm25,
-- grep, no completion) as if no station existed. Never to MCP. Forcing the
-- MCP path stays possible for testing the adapter: BOGGART_STATION_FORCE_MCP=1.
--
-- Crash tolerance: the daemon's correlation and subscription state is RAM, so
-- down is a normal state here. A failed send, a timed-out call or a failed
-- ping flips the transport down (one "station.down" bus event, no retry
-- storm). Reconnection is lazy, behind a jittered backoff; success re-issues
-- subscriptions and emits "station.up". A dead daemon costs one timeout.
local M = {}

M.PING_TIMEOUT_MS = 1500
M.CALL_TIMEOUT_MS = 30000
M.RETRY_AFTER_S = 2.0          -- base backoff before another connect attempt
M.PROTOCOL_VERSION = 1         -- Station's DaemonProtocol::PROTOCOL_VERSION
M.RELAUNCH_AFTER_S = 30        -- minimum gap between autostart launches

M.conn = nil                   -- live boggart.station connection, or nil
M.state = "down"               -- "up" | "down"
M.why = "not yet attempted"    -- last reason for being down
M.index_state = nil            -- "held", "indexing" or "ready"; partial unless ready
M.topics = { "chat.*" }        -- re-subscribed after every (re)connect
local last_attempt = 0
local pending_claim = nil      -- workspace we launched a daemon for, not yet claimed

-- msg_types the daemon answers inline on its poll thread.
local QUERY_MSG = { ping = true, hello = true, list_tools = true, tool_schema = true, status = true }

-- Tools that ride the query channel: answered inline on the daemon's poll
-- thread, ~0.1ms vs 10-110ms over cmd. The judgement that a tool is fast is
-- ours (a slow one stalls every client), so the set stays small: index-backed
-- completions and LSP queries, the as-you-type path.
M.fast_tools = {
  smart_complete = true,
  lsp_query = true,
  symbol_search = true,
  code_search = true,
}

-- ---- in-flight requests: cancel, status, reconcile -------------------------
-- Every tool request in flight is tracked so the host can act on it:
--  * cancel: a cancelled turn kills its actor, and a killed actor's coroutine
--    is dropped without unwinding (lua/sched.lua), so its pending reply would
--    hold a native slot until the timeout and the daemon would keep working.
--    The scheduler's kill hook cancels the actor's handles instead: the slot is
--    freed and the daemon is sent a best-effort cancel for that correlation id.
--  * status: by local operation id, in flight or a bounded record of how it
--    ended. Station has no durable operation identity, so this is local truth.
--  * reconcile: the daemon's correlation state is RAM, so after a reconnect no
--    reply for a request sent on the old connection can arrive. Those requests
--    are settled as uncertain (effects not proven absent) and reported.
M.MAX_OUTCOMES = 64
M.generation = 0               -- bumps on every successful (re)connect
M.inflight = {}                -- seq -> record
M.outcomes = {}                -- operation key -> finished record (bounded)
M.stats = { cancelled = 0, reconciled = 0, uncertain = 0 }
local seq, outcome_order = 0, {}

local function op_key(rec) return rec.operation_id or ("req-" .. rec.seq) end

local function settle(rec, status, reason)
  if rec.status ~= "in_flight" then return end
  M.inflight[rec.seq] = nil
  rec.status, rec.reason, rec.finished = status, reason, os.time()
  rec.handle = nil
  if status == "uncertain" then M.stats.uncertain = M.stats.uncertain + 1 end
  local k = op_key(rec)
  if M.outcomes[k] == nil then outcome_order[#outcome_order + 1] = k end
  M.outcomes[k] = rec
  while #outcome_order > M.MAX_OUTCOMES do M.outcomes[table.remove(outcome_order, 1)] = nil end
end

local function cancel_record(rec, reason)
  if rec.status ~= "in_flight" then return false end
  if rec.handle and rec.handle.cancel then pcall(rec.handle.cancel, rec.handle) end
  M.stats.cancelled = M.stats.cancelled + 1
  -- the daemon may already have acted: a cancel is a request, not a rollback
  settle(rec, "cancelled", reason or "cancelled")
  return true
end

local function cancel_actor(aid)
  for _, rec in pairs(M.inflight) do
    if rec.actor == aid then cancel_record(rec, "turn cancelled") end
  end
end

local hooked_sched
local function track_kills()
  local sched = (type(bog) == "table" and bog.sched) or package.loaded.sched
  if sched and sched.on_kill and hooked_sched ~= sched then
    hooked_sched = sched; sched.on_kill(cancel_actor)
  end
  return sched
end

-- Cancel an in-flight request by operation id (or "req-<seq>").
-- -> true | nil, why
function M.cancel(key, reason)
  for _, rec in pairs(M.inflight) do
    if op_key(rec) == key then return cancel_record(rec, reason) end
  end
  if M.outcomes[key] then return nil, "not in flight (" .. M.outcomes[key].status .. ")" end
  return nil, "unknown operation"
end

local function public(rec)
  return { seq = rec.seq, operation_id = rec.operation_id, tool = rec.tool,
    msg_type = rec.msg_type, status = rec.status, reason = rec.reason,
    generation = rec.generation, started = rec.started, finished = rec.finished }
end

-- -> record | nil. Live requests first, then remembered outcomes.
function M.operation(key)
  for _, rec in pairs(M.inflight) do
    if op_key(rec) == key then return public(rec) end
  end
  local rec = M.outcomes[key]
  return rec and public(rec) or nil
end

function M.pending()
  local out = {}
  for _, rec in pairs(M.inflight) do out[#out + 1] = public(rec) end
  table.sort(out, function(a, b) return a.seq < b.seq end)
  return out
end

-- Settle every request sent on an older connection as uncertain. Runs on each
-- reconnect; callable by hand. -> list of settled records.
function M.reconcile()
  local settled = {}
  for _, rec in pairs(M.inflight) do
    if rec.generation < M.generation then
      if rec.handle and rec.handle.cancel then pcall(rec.handle.cancel, rec.handle) end
      settle(rec, "uncertain", "connection reset; the daemon lost its correlation state")
      settled[#settled + 1] = public(rec)
    end
  end
  M.stats.reconciled = M.stats.reconciled + #settled
  if #settled > 0 and type(bog) == "table" and bog.log then
    bog.log(string.format("station: reconciled %d request(s) orphaned by a reconnect as uncertain", #settled))
  end
  return settled
end

local function emit(topic, why)
  if rawget(_G, "bus") and bus.publish then
    pcall(bus.publish, topic, string.format('{"why":%q}', tostring(why or "")))
  end
end

-- Is the ZMQ transport even a possibility in this binary/session?
function M.enabled()
  local st = rawget(_G, "station")
  if not (st and st.built and st.built()) then return false, "not built" end
  if os.getenv("BOGGART_STATION_FORCE_MCP") == "1" then
    return false, "BOGGART_STATION_FORCE_MCP=1"
  end
  return true
end

function M.up() return M.state == "up" and M.conn ~= nil end

-- Search results before this are partial. Re-asks, since indexing finishes on its own.
function M.index_ready()
  if not M.up() then return false end
  local ok, reply = pcall(function()
    return M.conn:request("query", "hello", nil, { proto = tostring(M.PROTOCOL_VERSION) },
                          M.PING_TIMEOUT_MS):wait()
  end)
  if ok then M.check_hello(reply) end
  return M.index_state == "ready"
end

local function mark_down(why)
  local was = M.state
  M.state, M.why = "down", tostring(why or "unknown")
  if M.conn then pcall(function() M.conn:close() end) end
  M.conn = nil
  if was == "up" then
    bog.log("station: transport down (" .. M.why .. ")")
    emit("station.down", M.why)
  end
end

function M.ping(timeout_ms)
  if not M.conn then return false, "no connection" end
  local ok, p, err = pcall(function()
    local h = M.conn:request("query", "ping", nil, {}, timeout_ms or M.PING_TIMEOUT_MS)
    return h:wait()
  end)
  if not ok then return false, tostring(p) end
  if not p then return false, err end
  return true
end

-- Judge a hello reply. A daemon too old to know hello answers an error, and a
-- mismatched one refuses; either way the wire cannot be trusted.
function M.check_hello(reply)
  if type(reply) ~= "table" then return false, "no hello reply" end
  if reply.error then return false, "incompatible: " .. tostring(reply.error) end
  if reply.proto ~= tostring(M.PROTOCOL_VERSION) then
    return false, "incompatible: daemon protocol " .. tostring(reply.proto)
  end
  M.index_state = reply.index_state
  return true
end

local function handshake(conn)
  local ok, reply = pcall(function()
    return conn:request("query", "hello", nil, { proto = tostring(M.PROTOCOL_VERSION) },
                        M.PING_TIMEOUT_MS):wait()
  end)
  if not ok then return false, tostring(reply) end
  return M.check_hello(reply)
end

-- Connect + ping, once. Success wires subscriptions and announces station.up.
local function try_connect(workspace)
  local st = rawget(_G, "station")
  -- The uv loop must exist before connect() parks ZMQ_FD on it.
  pcall(require, "uv")
  local conn, err = st.connect(workspace or (sys.cwd and sys.cwd()) or ".")
  if not conn then return nil, err end
  M.conn = conn
  local alive, why = M.ping()
  if not alive then
    pcall(function() conn:close() end)
    M.conn = nil
    return nil, "daemon not answering (" .. tostring(why) .. ")"
  end
  local compatible, reason = handshake(conn)
  if not compatible then
    pcall(function() conn:close() end)
    M.conn = nil
    return nil, reason
  end
  for _, t in ipairs(M.topics) do pcall(function() conn:subscribe(t) end) end
  M.state, M.why = "up", ""
  M.generation = M.generation + 1
  pcall(M.reconcile)
  -- The first answer after our own launch is the daemon we started: record
  -- its pid so stop/restart can tell ours from someone else's.
  if pending_claim then
    local okl, ls = pcall(require, "llmstation")
    if okl and ls.claim then pcall(ls.claim, pending_claim) end
    pending_claim = nil
  end
  bog.log("station: ZMQ transport up (" .. conn:endpoint() .. ")")
  emit("station.up", conn:endpoint())
  return conn
end

-- The lazy driver: a live transport or a reason. Down states retry at most
-- once per jittered backoff window.
function M.ensure(workspace)
  if M.up() then return M.conn end
  local okd, why = M.enabled()
  if not okd then return nil, why end
  local now = os.time()
  if now - last_attempt < M.RETRY_AFTER_S + math.random() then
    return nil, M.why
  end
  last_attempt = now
  local conn, err = try_connect(workspace)
  if not conn then
    M.why = tostring(err)
    return nil, M.why
  end
  return conn
end

-- One station tool call over ZMQ. Returns the tool's text output, or nil +
-- err. A transport-shaped failure (send, timeout) flips the state down so
-- the caller's next tier takes over.
--   opts.timeout_ms, opts.channel ("query" forces the inline path),
--   opts.msg_type (default tool_exec), opts.workspace (route to another
--   workspace through the same daemon, llm-station ADR-023; first use
--   cold-builds that workspace daemon-side, so allow a generous timeout).
-- Native encoding is flat strings. cJSON uses %.15g in the MCP client:
-- 16-digit integers may become exponent-form JSON and take Station's float
-- conversion path. The common numeric range is therefore at most 15 digits.
function M.validate_params(params)
  if type(params) ~= "table" then return nil, "arguments must be an object" end
  for k, v in pairs(params) do
    if type(k) ~= "string" or (type(v) ~= "string" and
      not (type(v) == "number" and math.type(v) == "integer" and v >= -999999999999999 and v <= 999999999999999)) then
      return nil, "Station flat encoding supports only string keys and string/integer values in [-999999999999999, 999999999999999]"
    end
  end
  return true
end

-- Structured transport evidence. Never switches transport or equates a lost
-- response / remote tool error with proof that effects did not happen.
function M.request(tool, params, opts)
  opts = opts or {}; params = params or {}
  local receipt = {transport="zmq", remote_correlation="unavailable"}
  local function fail(code, message, unsent)
    receipt.dispatch = unsent and "not_sent" or "unknown"
    return nil, {status=unsent and "failed" or "uncertain", effect_disproven=unsent == true,
      error={code=code,message=tostring(message),retryable=false}, receipt=receipt}
  end
  local valid, why = M.validate_params(params)
  if not valid then return fail("unsupported_encoding", why, true) end
  local copied = {}; for k,v in pairs(params) do copied[k]=v end
  if opts.workspace then copied.workspace = tostring(opts.workspace) end
  local connected, conn, err = pcall(M.ensure, opts.workspace)
  if not connected or not conn then
    receipt.fallback="native"
    return fail("transport_unavailable", connected and err or conn, true)
  end
  local msg_type = opts.msg_type or "tool_exec"
  local channel = opts.channel or (QUERY_MSG[msg_type] and "query")
    or (msg_type == "tool_exec" and M.fast_tools[tool] and "query") or "cmd"
  local called, h, request_error = pcall(function()
    return conn:request(channel,msg_type,tool,copied,opts.timeout_ms or M.CALL_TIMEOUT_MS)
  end)
  if not called then mark_down(h); return fail("transport_error",h,false) end
  -- Native request returns nil only before allocation/send (pending slots full).
  if not h then return fail("request_refused",request_error,true) end
  -- Protocol queries (ping, hello, schema) carry no effects worth tracking.
  local rec
  -- A coroutine closed mid-wait (a deadline, a sandbox teardown) never
  -- returns here; the guard cancels what it left behind.
  local _guard <close> = setmetatable({}, { __close = function()
    if rec and rec.status == "in_flight" then cancel_record(rec, "abandoned") end
  end })
  if msg_type == "tool_exec" then
    local sched = track_kills()
    seq = seq + 1
    rec = { seq = seq, operation_id = opts.operation_id, tool = tool, msg_type = msg_type,
      status = "in_flight", handle = h, generation = M.generation, started = os.time(),
      actor = sched and sched.current and sched.current() }
    M.inflight[seq] = rec
    receipt.request = op_key(rec)
  end
  local waited,p,kind,ch = pcall(function() return h:wait() end)
  if rec and rec.status == "cancelled" then
    receipt.dispatch = "unknown"
    return nil, {status="cancelled", effect_disproven=false,
      error={code="cancelled",message=tostring(rec.reason),retryable=false}, receipt=receipt}
  end
  if not waited or not p then
    if not M.ping() then mark_down(waited and kind or p) end
    if rec then settle(rec, "uncertain", tostring(waited and kind or p)) end
    return fail("reply_unavailable",waited and kind or p,false)
  end
  if type(p) ~= "table" or (msg_type == "tool_exec" and p.ok ~= "true" and p.ok ~= "false"
    and not p.error and ch ~= "error") then
    if rec then settle(rec, "uncertain", "invalid response") end
    return fail("invalid_response", "missing Station tool outcome", false)
  end
  receipt.dispatch="replied"; receipt.remote=p; receipt.message_type=kind; receipt.channel=ch
  if ch == "error" or p.error or p.ok == "false" then
    if rec then settle(rec, "uncertain", "remote error") end
    return nil, {status="uncertain",error={code="remote_error",message=tostring(p.error or p.err or p.data or "failed"),retryable=false},receipt=receipt}
  end
  if rec then settle(rec, "succeeded") end
  return p.data or "", {status="succeeded",receipt=receipt}
end

function M.call(tool, params, opts)
  local value, meta = M.request(tool,params,opts)
  if meta.status ~= "succeeded" then return nil, "station call failed: " .. meta.error.message end
  return value, meta.receipt.remote
end

-- As-you-type completion: query channel, short deadline, nil on any trouble.
-- The caller passes `prefix` from the live buffer since the daemon's index
-- sees only the saved file. Never raises; a miss means no candidates.
function M.complete(file, line, col, prefix, limit)
  if not M.up() then return nil end
  local ok, out = pcall(M.call, "smart_complete", {
    file = tostring(file), line = tostring(line), column = tostring(col),
    prefix = prefix or "", limit = tostring(limit or 6),
  }, { timeout_ms = 300 })
  if not ok or not out or out == "" then return nil end
  return out
end

-- Raw query-channel access for protocol msg_types (status, tool_schema, ...).
function M.query(msg_type, params, timeout_ms)
  return M.call(nil, params, {
    msg_type = msg_type, channel = "query", timeout_ms = timeout_ms })
end

-- Drain the socket for event delivery when no call is in flight.
function M.pump()
  if M.conn then pcall(function() M.conn:pump(0) end) end
end

-- ---- starting the daemon --------------------------------------------------
-- boggart can bring LLM Station up itself when the binary is installed:
-- `/station start` on demand, or autostart (kv config.station.autostart, off by
-- default) the first time anything wants the link. The daemon is per
-- workspace and outlives us -- it is shared with other clients -- so boggart
-- never stops one it did not explicitly start... except through `/station stop`,
-- which is the user saying so.
M.AUTOSTART_KEY = "config.station.autostart"
-- A cold daemon indexes the workspace before it binds its socket: ~85s on
-- this repository (vendored deps under build*/). Explicit /station start waits
-- this long; autostart never waits at all.
M.START_WAIT_S = 150
local last_launch = nil         -- when autostart last fired

-- A daemon can die or idle out mid-session, so autostart may fire again, but
-- no more than once per window: a daemon that cannot start must not respawn hot.
function M.may_autolaunch(now)
  return last_launch == nil or now - last_launch >= M.RELAUNCH_AFTER_S
end

local function kv_get(k)
  local store = type(bog) == "table" and bog.store
  if not (store and store.kv_get) then return nil end
  local ok, v = pcall(store.kv_get, k)
  return ok and v or nil
end

function M.autostart_enabled() return kv_get(M.AUTOSTART_KEY) == "on" end

function M.set_autostart(on)
  local store = bog and bog.store
  if not (store and store.kv_set) then return nil, "store not open" end
  store.kv_set(M.AUTOSTART_KEY, on and "on" or "off")
  return on and true or false
end

local function binary()
  local ok, ls = pcall(require, "llmstation")
  if not (ok and ls and ls.locate) then return nil, nil end
  local p, src = ls.locate()
  return p, ls, src
end

-- Start the workspace daemon (if not already answering) and wait for it,
-- cooperatively, up to `wait_s`. -> true, how | nil, why. Never raises.
function M.start(workspace, wait_s)
  if M.up() then return true, "already up" end
  local okd, why = M.enabled()
  if not okd then
    return nil, "the ZMQ client is " .. tostring(why)
      .. (why == "not built" and " (build with -DBOGGART_STATION=ON)" or "")
  end
  local bin, ls = binary()
  if not bin then return nil, "llm-station binary not found (set BOGGART_LLM_STATION)" end
  workspace = workspace or (sys.cwd and sys.cwd()) or "."
  last_attempt = 0
  if M.ensure(workspace) then return true, "already running" end
  if not ls.launch(workspace) then return nil, "could not launch " .. bin end
  last_launch = os.time()
  pending_claim = workspace
  local deadline = os.time() + (wait_s or M.START_WAIT_S)
  local proc = require("proc")
  while os.time() <= deadline do
    proc.sleep(0.5)
    last_attempt = 0
    if M.ensure(workspace) then return true, "started" end
  end
  return nil, "launched, but no answer within " .. (wait_s or M.START_WAIT_S) .. "s: " .. tostring(M.why)
end

-- Stop this workspace's daemon. -> true | nil, why
-- Refuses a daemon some other client started: it is shared, and stopping it
-- pulls the index out from under whoever launched it. Unknown ownership (no
-- lsof, not registered) is not proof it is someone else's, so it proceeds.
function M.stop(workspace)
  local bin, ls = binary()
  if not bin then return nil, "llm-station binary not found" end
  workspace = workspace or (sys.cwd and sys.cwd()) or "."
  local okd, d = pcall(ls.daemon, workspace)
  if okd and type(d) == "table" and d.owner == "external" then
    return nil, string.format("refusing: the daemon (pid %d) was not started by boggart%s",
      d.pid, d.cmdline and (" -- " .. d.cmdline) or "")
  end
  mark_down("stopped by user")
  local q = function(x) return "'" .. tostring(x):gsub("'", "'\\''") .. "'" end
  local ok, r = pcall(sys.exec, q(bin) .. " stop --workspace " .. q(workspace) .. " 2>&1", 60)
  if not ok then return nil, tostring(r) end
  if r and r.code and r.code ~= 0 then
    local msg = (r.out or ""):gsub("%s+$", "")
    return nil, msg ~= "" and msg or ("exit " .. tostring(r.code))
  end
  pcall(ls.release, workspace)
  return true
end

function M.status()
  local okd, why = M.enabled()
  local bin, ls, source = binary()
  local okp, daemon = false, nil
  if ls and ls.daemon then okp, daemon = pcall(ls.daemon, (sys.cwd and sys.cwd()) or ".") end
  return {
    built = okd or why ~= "not built",
    enabled = okd, why_disabled = (not okd) and why or nil,
    up = M.up(), endpoint = M.up() and M.conn:endpoint() or nil,
    why_down = (not M.up()) and M.why or nil,
    binary = bin, source = source, autostart = M.autostart_enabled(),
    inflight = #M.pending(), cancelled = M.stats.cancelled,
    uncertain = M.stats.uncertain, reconciled = M.stats.reconciled,
    daemon = okp and type(daemon) == "table" and daemon or nil,
  }
end

-- Is ZMQ the active way to reach LLM Station? Probes on first ask. With
-- autostart on and the daemon absent, the first ask LAUNCHES it and returns
-- without waiting -- a search must never stall for a cold daemon; the next ask
-- after it comes up connects.
function M.active()
  if M.up() then return true end
  local okd = M.enabled()
  if not okd then return false end
  if M.ensure() ~= nil then return true end
  local now = os.time()
  if M.may_autolaunch(now) and M.autostart_enabled() then
    local bin, ls = binary()
    if bin then
      last_launch = now
      pending_claim = (sys.cwd and sys.cwd()) or "."
      pcall(ls.launch, pending_claim)
      if bog and bog.log then bog.log("station: autostarting llm-station for this workspace") end
    end
  end
  return false
end

return M
