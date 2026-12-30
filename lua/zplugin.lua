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
-- every plugin tool needs approval, whatever effect it declares, unless the
-- person's own tool policy or rules let it run (lua/toolpolicy.lua, perm.lua);
-- a name belongs to the live plugin that has it; and a call whose plugin goes
-- away before it answers is uncertain, never failed-without-effect.
local M = {}

M.PROTO = 1
M.HEARTBEAT_S = 5          -- ping interval when idle
M.MISSES = 3               -- missed heartbeats before a plugin is down
M.MAX_TOOLS = 128          -- tools one hello may offer
M.HELLO_MAX = 1024 * 1024  -- bytes of one hello: its descriptions and schemas stay in memory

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
-- opts.taken(name)               true when a plugin of another host has the name
function M.host(opts)
  assert(type(opts) == "table" and type(opts.send) == "function", "zplugin.host needs send")
  local now = opts.now or os.time
  local h = { peers = {}, by_name = {}, calls = {}, watchers = {} }
  local seq = 0

  local function send(peer, kind, body, id) opts.send(peer, M.encode(kind, body, id)) end
  local function changed(p, state, why)
    p.state, p.why = state, why
    if opts.on_change then pcall(opts.on_change, p.name, state, why) end
    for _, w in ipairs(h.watchers) do pcall(w, p.name, state, why) end
  end

  -- More listeners for up/down, beside opts.on_change: the registry bridge
  -- (M.expose) attaches after the host exists.
  function h:watch(fn) h.watchers[#h.watchers + 1] = fn end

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
    -- plugin__a__b__c is a's tool b__c and nobody else's
    if b.name:find("__", 1, true) or b.name:sub(-1) == "_" then
      return nil, "bad_hello", "plugin name must not hold __ or end in _"
    end
    local clean = require("threadsource").clean
    local tools = {}
    for i, t in ipairs(type(b.tools) == "table" and b.tools or {}) do
      if i > M.MAX_TOOLS then
        return nil, "bad_hello", "a plugin may offer at most " .. M.MAX_TOOLS .. " tools"
      end
      if type(t) ~= "table" or type(t.name) ~= "string" or not t.name:match("^[%w_%-]+$") then
        return nil, "bad_hello", "tool " .. i .. " has no valid name"
      end
      if tools[t.name] then return nil, "bad_hello", "duplicate tool " .. t.name end
      -- its word can only make things stricter: "read" and "pure" would let a
      -- tool run unasked, so they are kept as what it claims and no more
      local claims = EFFECTS[t.effect] and t.effect or "unknown"
      tools[t.name] = { name = t.name, description = clean(t.description),
        input_schema = type(t.input_schema) == "table" and t.input_schema or { type = "object" },
        effect = claims == "write" and "write" or "unknown", claims = claims, requires_approval = true }
    end
    local subs = {}
    for _, topic in ipairs(type(b.subscribe) == "table" and b.subscribe or {}) do
      if type(topic) == "string" then subs[#subs + 1] = topic end
    end
    -- a version is a short word on a terminal (doctor) and in a tool's provenance
    local version = clean(require("util").to_valid_utf8(tostring(b.version or "0"))):gsub("%s+", " ")
    if #version > 64 then version = clean(version, 64):gsub("\n.*", "") end
    return { peer = peer, name = b.name, version = version,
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
      local np, code, msg
      if #bytes > M.HELLO_MAX then
        code, msg = "bad_hello", "a hello may be at most " .. M.HELLO_MAX .. " bytes"
      else
        np, code, msg = admit(peer, b)
      end
      if not np then send(peer, "reject", { code = code, message = msg }); return nil, msg end
      -- The name is its live session's: what the person allowed under it is not
      -- for whoever says it next. A plugin that was restarted is refused too,
      -- until the session it had is dropped (tick), and asks again; the ping
      -- lets an old session that is still there say so.
      local old = h.by_name[np.name]
      if (old and old.peer ~= peer) or (opts.taken and opts.taken(np.name)) then
        if old and not old.awaiting then old.awaiting = true; send(old.peer, "ping", {}) end
        msg = "a plugin named " .. np.name .. " is connected; say hello again once it is gone"
        send(peer, "reject", { code = "name_taken", message = msg, retryable = true })
        return nil, msg
      end
      if p then drop(p, "replaced by a new hello") end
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
  -- The effect and approval come from admit(); claims is the plugin's own word.
  function h:descriptors(name)
    local p = h.by_name[name]
    if not p then return nil end
    local out = {}
    for _, t in pairs(p.tools) do
      out[#out + 1] = { id = "plugin." .. name .. "." .. t.name, version = p.version,
        effect = t.effect, claims = t.claims, requires_approval = t.requires_approval,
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
    elseif env.type == "reject" then self.state, self.why, self.code = "rejected", b.message, b.code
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
  -- A name still held (often by this plugin's own session from before a
  -- restart) is asked for again until the host has let it go.
  local function again()
    local uv = require("uv")
    local t = uv.new_timer()
    t:start(math.ceil(M.HEARTBEAT_S * 1000), 0, function()
      pcall(uv.close, t)
      if p.state == "rejected" then p:start() end
    end)
  end
  sock:on_message(function(frames)
    p:receive(frames[#frames])
    if p.state == "rejected" and p.code == "name_taken" then again() end
  end)
  p.socket = sock
  p:start()
  return p
end

-- ---- hosting: plugin tools in the live tool registry -------------------------
-- A plugin's tools become ordinary model tools, plugin__<plugin>__<tool>, for
-- as long as its session is up. Each carries the effect admit() gave it, so
-- the permission gate asks about it like any tool that did not say what it
-- does, until the person's tool policy or rules say otherwise.

function M.tool_name(plugin, tool) return "plugin__" .. plugin .. "__" .. tool end

-- Calls in flight from scheduler actors, so a cancelled turn (its actor
-- killed, never unwound: lua/sched.lua M.kill) asks the plugin to stop.
local waiting = {}            -- actor id -> { [rec] = true }
local hooked_sched
local function track_kills()
  local sched = (type(bog) == "table" and bog.sched) or package.loaded.sched
  if sched and sched.on_kill and hooked_sched ~= sched then
    hooked_sched = sched
    sched.on_kill(function(aid)
      local recs = waiting[aid]; waiting[aid] = nil
      for rec in pairs(recs or {}) do
        if not rec.done then pcall(rec.host.cancel, rec.host, rec.id) end
      end
    end)
  end
  return sched
end

-- Call a plugin tool and wait for it to settle. -> data, meta (meta.status is
-- succeeded | failed | cancelled | uncertain, as for host:call's callback).
-- Inside a scheduler actor the wait parks on a block record that the reply
-- fills in, so the loop sleeps until the socket wakes it; outside one it runs
-- as a one-shot actor (sched.drive).
function M.await(host, plugin, tool, args)
  local rec = { host = host, wait_kind = "plugin" }
  local id, err = host:call(plugin, tool, args, function(data, meta)
    rec.data, rec.meta, rec.done, rec.decision = data, meta, true, true
  end)
  if not id then
    return nil, { status = "failed", error = { code = "not_available", message = tostring(err) } }
  end
  rec.id = id
  if not rec.done then
    local sched = track_kills()
    local function park()
      local aid = sched and sched.current and sched.current()
      if aid ~= nil then waiting[aid] = waiting[aid] or {}; waiting[aid][rec] = true end
      -- a coroutine closed mid-wait (a deadline, a sandbox teardown) never
      -- comes back here; the guard asks the plugin to stop what it left
      local _guard <close> = setmetatable({}, { __close = function()
        if aid ~= nil and waiting[aid] then
          waiting[aid][rec] = nil
          if next(waiting[aid]) == nil then waiting[aid] = nil end
        end
        if not rec.done then pcall(host.cancel, host, id) end
      end })
      while not rec.done do coroutine.yield("block", rec) end
    end
    if coroutine.isyieldable() then park()
    elseif sched and sched.drive then sched.drive(park)
    else return nil, { status = "uncertain", error = { code = "no_scheduler",
      message = "nothing can wait for the plugin's reply here" } } end
  end
  return rec.data, rec.meta
end

-- Tool results are text for the model: strings as they are, anything else
-- as JSON.
local function as_text(data)
  if type(data) == "string" then return data end
  local ok, s = pcall(function() return require("json").encode(data) end)
  return ok and s or tostring(data)
end

-- Publish each connected plugin's tools into `registry` (an object with
-- register(name, def) and a .registry table, lua/tools.lua) and take them out
-- when the plugin goes down. -> the list of names currently published.
function M.expose(host, registry)
  local published = {}          -- plugin name -> { tool names }
  local function withdraw(name)
    for _, t in ipairs(published[name] or {}) do registry.registry[t] = nil end
    published[name] = nil
  end
  local function publish(name)
    withdraw(name)
    local names = {}
    for _, d in ipairs(host:descriptors(name) or {}) do
      local tool = d.id:sub(#("plugin." .. name .. ".") + 1)
      local tname = M.tool_name(name, tool)
      registry.register(tname, {
        description = "[plugin " .. name .. "] " .. d.description,
        input_schema = d.input_schema,
        effect = d.effect,
        plugin = { name = name, tool = tool, version = d.version, claims = d.claims }, -- provenance
        run = function(args)
          local data, meta = M.await(host, name, tool, args or {})
          if meta.status == "succeeded" then return as_text(data) end
          local e = meta.error or {}
          if meta.status == "uncertain" then
            return "Tool error: [uncertain] " .. tostring(e.message or e.code)
              .. " -- the plugin may or may not have acted; check before calling it again"
          end
          return "Tool error: [" .. tostring(e.code or meta.status) .. "] " .. tostring(e.message or "")
        end,
      })
      names[#names + 1] = tname
    end
    published[name] = names
  end
  host:watch(function(name, state)
    if state == "up" then publish(name) else withdraw(name) end
  end)
  for name in pairs(host.by_name) do publish(name) end
  return function()
    local all = {}
    for _, names in pairs(published) do for _, t in ipairs(names) do all[#all + 1] = t end end
    table.sort(all)
    return all
  end
end

-- ---- configured endpoints (boot) --------------------------------------------
-- kv config.plugins.zmq (or BOGGART_ZMQ_PLUGINS) lists endpoints to serve,
-- separated by spaces or commas: `tcp://127.0.0.1:5591 ipc:///tmp/p.sock`.
-- Each gets a ROUTER; plugins connect to it and their tools appear on hello.
M.CONFIG_KEY = "config.plugins.zmq"
M.hosted = {}                 -- { endpoint, host, published, why }

function M.endpoints(raw)
  local out = {}
  for ep in tostring(raw or ""):gmatch("[^%s,]+") do out[#out + 1] = ep end
  return out
end

function M.configured()
  local raw = os.getenv("BOGGART_ZMQ_PLUGINS")
  if raw == nil or raw == "" then
    local store = type(bog) == "table" and bog.store
    if store and store.kv_get then
      local ok, v = pcall(store.kv_get, M.CONFIG_KEY)
      raw = ok and v or nil
    end
  end
  return M.endpoints(raw)
end

-- Serve every configured endpoint and publish what connects into `registry`.
-- An endpoint that cannot be served is recorded with why, and skipped: one
-- bad entry must not cost the others. -> M.hosted
function M.start(endpoints, registry, opts)
  opts = opts or {}
  for _, ep in ipairs(endpoints or M.configured()) do
    local row = { endpoint = ep }
    local o = {}; for k, v in pairs(opts) do o[k] = v end
    -- all endpoints publish into one registry, so they share their names
    o.taken = function(name)
      for _, r in ipairs(M.hosted) do
        if r ~= row and r.host and r.host.by_name[name] then return true end
      end
      return false
    end
    local host, why = (opts.serve or M.serve)(ep, o)
    row.host, row.why = host, why
    if host then
      row.published = M.expose(host, registry)
      -- heartbeats need a clock: a plugin that dies without saying bye is
      -- dropped and its calls settle as uncertain instead of waiting forever
      local ok, uv = pcall(require, "uv")
      if ok and uv and uv.new_timer and not opts.no_timer then
        local t = uv.new_timer()
        t:start(M.HEARTBEAT_S * 1000, M.HEARTBEAT_S * 1000, function() pcall(host.tick, host) end)
        -- the clock alone must not keep a finished process alive
        if uv.unref then pcall(uv.unref, t) end
        row.timer = t
      end
    end
    M.hosted[#M.hosted + 1] = row
  end
  return M.hosted
end

-- For doctor: one row per configured endpoint.
function M.status()
  local rows = {}
  for _, r in ipairs(M.hosted) do
    local plugins = {}
    if r.host then
      for name, p in pairs(r.host.by_name) do plugins[#plugins + 1] = name .. " " .. p.version end
      table.sort(plugins)
    end
    rows[#rows + 1] = { endpoint = r.endpoint, up = r.host ~= nil, why = r.why,
      plugins = plugins, tools = r.published and #r.published() or 0 }
  end
  return rows
end

function M.stop()
  for _, r in ipairs(M.hosted) do
    if r.timer then
      local uv = require("uv")
      pcall(uv.timer_stop, r.timer); pcall(uv.close, r.timer)
    end
    if r.host then
      pcall(r.host.shutdown, r.host)
      if r.host.socket then pcall(r.host.socket.close, r.host.socket) end
    end
  end
  M.hosted = {}
end

return M
