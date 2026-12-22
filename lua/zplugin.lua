-- zplugin.lua -- the general contract for out-of-process plugins over ZeroMQ
-- (docs/zmq-plugins.md). LLM Station has its own daemon protocol; this is the
-- one any other peer speaks, so a plugin author does not have to reverse
-- engineer Station's wire and boggart does not grow one ad hoc client per peer.
--
-- The contract is transport-agnostic: one msgpack map per message, carried in
-- one ZMQ frame (after the ROUTER identity frame on the host side). The host
-- and plugin halves here take a `send` function, so the protocol logic is the
-- same over a real socket (attach_router / attach_dealer, ZMQ builds only) and
-- over an in-memory pair (tests, every build: the codec needs no libzmq).
--
-- Trust rule: a plugin's declarations are claims. The host keeps the decisions:
-- a tool that is not declared pure or read needs approval, an effect word the
-- contract does not know is "unknown", and a call whose plugin goes away before
-- it answers is uncertain, never failed-without-effect.
local M = {}

M.PROTO = 1
M.HEARTBEAT_S = 5          -- ping interval when idle
M.MISSES = 3               -- missed heartbeats before a plugin is down

local EFFECTS = { pure = true, read = true, write = true, unknown = true }

-- Message types, and who may send each. A peer sending the other side's type
-- is a protocol error, not something to guess at.
local FROM_PLUGIN = { hello = true, result = true, error = true, progress = true,
                      event = true, ping = true, pong = true, bye = true }
local FROM_HOST = { welcome = true, reject = true, call = true, cancel = true,
                    event = true, ping = true, pong = true, bye = true }

local function codec()
  local z = rawget(_G, "zmq")
  if not (z and z.pack and z.unpack) then error("zplugin: the zmq codec is not available") end
  return z
end

-- -> bytes. `body` is a map; `id` correlates call/progress/result/error/cancel.
function M.encode(kind, body, id)
  return codec().pack({ v = M.PROTO, type = kind, id = id, body = body or {} })
end

-- -> envelope | nil, why. Validates shape only; meaning is the caller's.
function M.decode(bytes)
  if type(bytes) ~= "string" then return nil, "not bytes" end
  local ok, env, err = pcall(codec().unpack, bytes)
  if not ok then return nil, tostring(env) end
  if type(env) ~= "table" then return nil, tostring(err or "not a map") end
  if env.v ~= M.PROTO then return nil, "protocol " .. tostring(env.v) .. " (want " .. M.PROTO .. ")" end
  if type(env.type) ~= "string" then return nil, "missing type" end
  if env.body ~= nil and type(env.body) ~= "table" then return nil, "body is not a map" end
  env.body = env.body or {}
  return env
end

-- ---- host side -------------------------------------------------------------
-- opts.send(peer, bytes)        required: deliver to one plugin
-- opts.now()                     clock in seconds (default os.time)
-- opts.on_event(name, topic, data), opts.on_change(name, state, why)
function M.host(opts)
  assert(type(opts) == "table" and type(opts.send) == "function", "zplugin.host needs send")
  local now = opts.now or os.time
  local h = { peers = {}, by_name = {}, calls = {} }
  local seq = 0

  local function send(peer, kind, body, id) opts.send(peer, M.encode(kind, body, id)) end
  local function changed(p, state, why)
    p.state, p.why = state, why
    if opts.on_change then pcall(opts.on_change, p.name, state, why) end
  end

  -- Settle a plugin's in-flight calls when it goes away. Its work may have
  -- happened; nothing proves otherwise.
  local function drop(p, why)
    if p.state == "down" then return end
    changed(p, "down", why)
    for id, c in pairs(h.calls) do
      if c.peer == p.peer then
        h.calls[id] = nil
        pcall(c.cb, nil, { status = "uncertain", error = { code = "plugin_down", message = why } })
      end
    end
    if h.by_name[p.name] == p then h.by_name[p.name] = nil end
    h.peers[p.peer] = nil
  end

  local function admit(peer, b)
    if b.proto ~= M.PROTO then
      return nil, "proto_mismatch", "plugin speaks protocol " .. tostring(b.proto)
    end
    if type(b.name) ~= "string" or not b.name:match("^[%w_%-]+$") then
      return nil, "bad_hello", "plugin name must be [A-Za-z0-9_-]+"
    end
    local tools = {}
    for i, t in ipairs(type(b.tools) == "table" and b.tools or {}) do
      if type(t) ~= "table" or type(t.name) ~= "string" or not t.name:match("^[%w_%-]+$") then
        return nil, "bad_hello", "tool " .. i .. " has no valid name"
      end
      if tools[t.name] then return nil, "bad_hello", "duplicate tool " .. t.name end
      local effect = EFFECTS[t.effect] and t.effect or "unknown"
      tools[t.name] = { name = t.name, description = tostring(t.description or ""),
        input_schema = type(t.input_schema) == "table" and t.input_schema or { type = "object" },
        effect = effect, requires_approval = not (effect == "pure" or effect == "read") }
    end
    local subs = {}
    for _, topic in ipairs(type(b.subscribe) == "table" and b.subscribe or {}) do
      if type(topic) == "string" then subs[#subs + 1] = topic end
    end
    return { peer = peer, name = b.name, version = tostring(b.version or "0"),
             tools = tools, subscribe = subs, seen = now(), state = "up" }
  end

  -- Feed one message from `peer` (the ROUTER identity, or any stable key).
  function h:receive(peer, bytes)
    local env, why = M.decode(bytes)
    if not env then send(peer, "error", { code = "bad_envelope", message = why }); return nil, why end
    if not FROM_PLUGIN[env.type] then
      send(peer, "error", { code = "bad_type", message = "a plugin may not send " .. env.type })
      return nil, "bad type"
    end
    local p, b = h.peers[peer], env.body
    if env.type == "hello" then
      local np, code, msg = admit(peer, b)
      if not np then send(peer, "reject", { code = code, message = msg }); return nil, msg end
      -- a restarted plugin says hello again under the same name: the old
      -- incarnation's calls are orphaned
      local old = h.by_name[np.name]
      if old then drop(old, "replaced by a new hello") end
      h.peers[peer], h.by_name[np.name] = np, np
      send(peer, "welcome", { proto = M.PROTO, name = np.name })
      changed(np, "up", "hello")
      return true
    end
    if not p then
      send(peer, "error", { code = "no_session", message = "send hello first" })
      return nil, "no session"
    end
    p.seen = now()
    if env.type == "ping" then send(peer, "pong", {}, env.id)
    elseif env.type == "pong" then p.awaiting = nil
    elseif env.type == "bye" then drop(p, "bye")
    elseif env.type == "event" then
      if opts.on_event and type(b.topic) == "string" then pcall(opts.on_event, p.name, b.topic, b.data) end
    else
      local c = env.id and h.calls[env.id]
      if not c or c.peer ~= peer then return nil, "stale or foreign id" end
      if env.type == "progress" then
        if c.on_progress then pcall(c.on_progress, b.data) end
      else
        h.calls[env.id] = nil
        if env.type == "result" then
          pcall(c.cb, b.data, { status = "succeeded" })
        else
          -- a remote error does not prove the tool had no effect, unless the
          -- plugin says it refused before doing anything
          local status = b.code == "cancelled" and "cancelled"
            or (b.not_started == true and "failed") or "uncertain"
          pcall(c.cb, nil, { status = status, error = { code = tostring(b.code or "remote_error"),
            message = tostring(b.message or ""), retryable = b.retryable == true } })
        end
      end
    end
    return true
  end

  -- Invoke a declared tool. cb(data, meta) runs exactly once. -> id | nil, err
  function h:call(name, tool, args, cb, on_progress)
    local p = h.by_name[name]
    if not p then return nil, "plugin " .. tostring(name) .. " is not connected" end
    if not p.tools[tool] then return nil, "plugin " .. name .. " has no tool " .. tostring(tool) end
    seq = seq + 1
    local id = name .. "-" .. seq
    h.calls[id] = { peer = p.peer, tool = tool, cb = cb or function() end, on_progress = on_progress }
    send(p.peer, "call", { tool = tool, args = args or {} }, id)
    return id
  end

  -- Ask the plugin to stop a call. The call settles when the plugin answers
  -- (an error with code "cancelled", or a result that raced the cancel).
  function h:cancel(id)
    local c = h.calls[id]
    if not c then return nil, "not in flight" end
    send(c.peer, "cancel", {}, id)
    return true
  end

  -- Deliver a host event to every plugin that subscribed to a matching topic
  -- ("chat.*" matches "chat.delta").
  function h:publish(topic, data)
    for peer, p in pairs(h.peers) do
      for _, s in ipairs(p.subscribe) do
        local prefix = s:match("^(.-)%*$")
        if s == topic or (prefix and topic:sub(1, #prefix) == prefix) then
          send(peer, "event", { topic = topic, data = data }); break
        end
      end
    end
  end

  -- Heartbeats. Call periodically: pings idle plugins and drops the silent.
  function h:tick()
    local t = now()
    for _, p in pairs(h.peers) do
      if t - p.seen >= M.HEARTBEAT_S * M.MISSES then drop(p, "heartbeat lost")
      elseif t - p.seen >= M.HEARTBEAT_S and not p.awaiting then
        p.awaiting = true; send(p.peer, "ping", {})
      end
    end
  end

  -- Capability descriptors for a plugin's tools, for the host to register.
  -- The effect and approval come from admit(), not from the plugin verbatim.
  function h:descriptors(name)
    local p = h.by_name[name]
    if not p then return nil end
    local out = {}
    for _, t in pairs(p.tools) do
      out[#out + 1] = { id = "plugin." .. name .. "." .. t.name, version = p.version,
        effect = t.effect, requires_approval = t.requires_approval,
        description = t.description, input_schema = t.input_schema,
        target = "plugin:" .. name }
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
  end

  function h:shutdown()
    for peer, p in pairs(h.peers) do send(peer, "bye", {}); drop(p, "host shutdown") end
  end
  return h
end

-- ---- plugin side -----------------------------------------------------------
-- spec = { name, version, subscribe = {topics},
--          tools = { [name] = { description, input_schema, effect,
--                               run = function(args, ctx) -> data | nil, err } },
--          on_event = function(topic, data) }
-- opts.send(bytes) delivers to the host.
-- ctx.progress(data) streams progress; ctx.cancelled() is true once the host
-- asked to cancel. A run that returns after a cancel still reports its result:
-- the host must see what actually happened.
function M.plugin(spec, opts)
  assert(type(spec) == "table" and type(spec.name) == "string", "zplugin.plugin needs a name")
  assert(type(opts) == "table" and type(opts.send) == "function", "zplugin.plugin needs send")
  local self = { state = "new", running = {} }
  local function send(kind, body, id) opts.send(M.encode(kind, body, id)) end

  function self:start()
    local tools = {}
    for name, t in pairs(spec.tools or {}) do
      tools[#tools + 1] = { name = name, description = t.description,
        input_schema = t.input_schema, effect = t.effect }
    end
    table.sort(tools, function(a, b) return a.name < b.name end)
    self.state = "hello"
    send("hello", { proto = M.PROTO, name = spec.name, version = spec.version,
                    tools = tools, subscribe = spec.subscribe })
  end

  local function run(id, b)
    local t = spec.tools and spec.tools[b.tool]
    if not t then
      return send("error", { code = "unknown_tool", message = tostring(b.tool), not_started = true }, id)
    end
    local flag = { cancelled = false }
    self.running[id] = flag
    local ctx = { id = id,
      progress = function(data) send("progress", { data = data }, id) end,
      cancelled = function() return flag.cancelled end }
    local ok, data, err = pcall(t.run, b.args or {}, ctx)
    self.running[id] = nil
    if not ok then return send("error", { code = "runtime_error", message = tostring(data) }, id) end
    if data == nil then
      if flag.cancelled then return send("error", { code = "cancelled", message = tostring(err or "cancelled") }, id) end
      return send("error", { code = "remote_error", message = tostring(err or "failed") }, id)
    end
    send("result", { data = data }, id)
  end

  function self:receive(bytes)
    local env, why = M.decode(bytes)
    if not env then return nil, why end
    if not FROM_HOST[env.type] then return nil, "a host may not send " .. env.type end
    local b = env.body
    if env.type == "welcome" then self.state = "up"
    elseif env.type == "reject" then self.state, self.why = "rejected", b.message
    elseif env.type == "call" then
      if self.state ~= "up" then
        return send("error", { code = "no_session", message = "not welcomed", not_started = true }, env.id)
      end
      run(env.id, b)
    elseif env.type == "cancel" then
      local f = self.running[env.id]; if f then f.cancelled = true end
    elseif env.type == "ping" then send("pong", {}, env.id)
    elseif env.type == "event" then
      if spec.on_event then pcall(spec.on_event, b.topic, b.data) end
    elseif env.type == "bye" then self.state = "closed"
    end
    return true
  end

  function self:emit(topic, data) send("event", { topic = topic, data = data }) end
  function self:stop() send("bye", {}); self.state = "closed" end
  return self
end

-- ---- real sockets (ZMQ builds) ----------------------------------------------
-- Host: a ROUTER bound to `endpoint`. Plugin: a DEALER connected to it. The
-- frames are [identity, envelope] at the ROUTER, [envelope] at the DEALER.
function M.serve(endpoint, opts)
  local z = rawget(_G, "zmq")
  if not (z and z.built and z.built()) then return nil, "zmq not built (-DBOGGART_ZMQ=ON)" end
  local sock, err = z.socket("ROUTER")
  if not sock then return nil, err end
  local ok, berr = sock:bind(endpoint)
  if not ok then sock:close(); return nil, berr end
  local o = {}; for k, v in pairs(opts or {}) do o[k] = v end
  o.send = function(peer, bytes) sock:send({ peer, bytes }) end
  local host = M.host(o)
  sock:on_message(function(frames) host:receive(frames[1], frames[#frames]) end)
  host.socket = sock
  return host
end

function M.connect(endpoint, spec)
  local z = rawget(_G, "zmq")
  if not (z and z.built and z.built()) then return nil, "zmq not built (-DBOGGART_ZMQ=ON)" end
  local sock, err = z.socket("DEALER")
  if not sock then return nil, err end
  local ok, cerr = sock:connect(endpoint)
  if not ok then sock:close(); return nil, cerr end
  local p = M.plugin(spec, { send = function(bytes) sock:send({ bytes }) end })
  sock:on_message(function(frames) p:receive(frames[#frames]) end)
  p.socket = sock
  p:start()
  return p
end

return M
