-- stepcore.lua -- the agent core as a step function, for hosts with no event loop.
--
-- lua/sched.lua parks the process in uv.run("once") while actors wait. A host
-- with no event loop of its own (a WASM instance under node, a worker runtime)
-- cannot block like that, so here the wait becomes a return to the host:
--
--   step(completions) -> { pending = { effect, ... }, done = bool, ... }
--
--   1. The host calls step with the results of effects that have finished.
--   2. The core hands each result to the actor waiting on it, resumes actors
--      until every one is blocked or finished, and returns the effects they
--      are now blocked on.
--   3. The host performs those effects and calls step again.
--
-- Nothing here touches a socket, a file or a clock: every outside action is an
-- effect the host performs, so one module serves every host and the model key
-- never enters the core. Effect kinds:
--
--   store.get  { key, encoding }     -> body string, or nil when absent
--   store.put  { key, body, encoding } -> true
--   model.call { request }           -> an Anthropic Messages response table
--
-- A session's state is a SQLite database (meta, messages, files) that the
-- core runs in memory: loaded from the stored image with db.deserialize at
-- the start of a turn, written as the turn goes, and handed back with
-- conn:serialize at its end. The image is binary and effects travel as JSON,
-- so its body crosses as base64 (encoding = "base64"); a host decodes it and
-- keeps the real database file, which any SQLite can open.
--
-- An actor asks for one with coroutine.yield("effect", req), the counterpart of
-- sched.lua's "io"/"proc" yields. Transcripts stay Anthropic blocks, the same
-- shape the native wires keep.
--
-- The host side is two JSON-string calls (host_init, host_step) so the WASM
-- export and a native test drive the identical path.
local json = require("json")
local db = require("db")
local b64 = require("b64")

local M = {}

M.MAX_ROUNDS = 8            -- model calls per turn before the turn gives up
M.STATE_VERSION = 2         -- 2: a SQLite image (1 was a JSON document)

M.SCHEMA = [[
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE messages(seq INTEGER PRIMARY KEY, role TEXT NOT NULL, content TEXT NOT NULL);
CREATE TABLE files(path TEXT PRIMARY KEY, body TEXT NOT NULL);
]]

-- Tools the model sees. They work on the session's virtual files, which live
-- in the persisted state: the core has no filesystem.
M.TOOLS = {
  { name = "read", description = "Read a file from the session workspace.",
    input_schema = { type = "object", properties = { path = { type = "string" } }, required = { "path" } } },
  { name = "write", description = "Write a file in the session workspace, replacing it.",
    input_schema = { type = "object",
      properties = { path = { type = "string" }, content = { type = "string" } },
      required = { "path", "content" } } },
}

-- A path is a key into the virtual file table, not an OS path, but "a/./b"
-- and "a/b" must still name one file or a read misses what a write stored.
local function norm_path(p)
  if type(p) ~= "string" or p == "" then return nil, "path must be a non-empty string" end
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #parts == 0 then return nil, "path escapes the workspace: " .. p end
      parts[#parts] = nil
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  if #parts == 0 then return nil, "path names no file: " .. p end
  return table.concat(parts, "/")
end

local function must(ok, err)
  if not ok then error("session store: " .. tostring(err), 2) end
  return ok
end

-- The files live in the session database: a tool call is a row read or
-- written, so the image a turn saves holds exactly what the model wrote.
local function run_tool(st, name, input)
  input = type(input) == "table" and input or {}
  local path, perr = norm_path(input.path)
  if not path then return perr, true end
  if name == "read" then
    local rows = must(st.conn:query("SELECT body FROM files WHERE path = ?", { path }))
    if not rows[1] then return "no such file: " .. path, true end
    return rows[1].body, false
  elseif name == "write" then
    if type(input.content) ~= "string" then return "content must be a string", true end
    must(st.conn:run("INSERT INTO files(path, body) VALUES (?, ?) "
      .. "ON CONFLICT(path) DO UPDATE SET body = excluded.body", { path, input.content }))
    return ("wrote %d bytes to %s"):format(#input.content, path), false
  end
  return "unknown tool: " .. tostring(name), true
end

local function effect(req)
  local res = coroutine.yield("effect", req)
  if type(res) ~= "table" then error("effect " .. req.kind .. ": malformed completion") end
  if res.ok == false then error("effect " .. req.kind .. " failed: " .. tostring(res.error)) end
  return res.value
end

local function state_key(session) return "sessions/" .. session .. "/state.db" end

local function meta(conn, key)
  local rows = must(conn:query("SELECT value FROM meta WHERE key = ?", { key }))
  return rows[1] and rows[1].value
end

-- A session from its stored image, or a fresh one. The transcript is read
-- once into memory as well: every model call sends all of it.
-- parent: a fork's host names the session the image came from, and the image
-- is adopted: its meta.session is rewritten to this session (the fork shares
-- its parent's stored image unchanged until its first turn commits).
local function open_state(session, image, parent)
  local st = { session = session, messages = {} }
  if image == nil then
    st.conn = must(db.deserialize(""))
    must(st.conn:exec(M.SCHEMA))
    must(st.conn:run("INSERT INTO meta(key, value) VALUES ('version', ?), ('session', ?), ('turns', '0')",
      { tostring(M.STATE_VERSION), session }))
    st.turns = 0
    return st
  end
  local conn, err = db.deserialize(image)
  if not conn then error("stored state for " .. session .. " is not a SQLite image: " .. tostring(err)) end
  local okv, version = pcall(meta, conn, "version")
  local oks, owner = pcall(meta, conn, "session")
  local adopt = parent ~= nil and owner == parent and owner ~= session
  if not (okv and oks) or version ~= tostring(M.STATE_VERSION) or (owner ~= session and not adopt) then
    conn:close()
    error("stored state for " .. session .. " is not a version " .. M.STATE_VERSION .. " state of this session")
  end
  if adopt then must(conn:run("UPDATE meta SET value = ? WHERE key = 'session'", { session })) end
  st.conn = conn
  st.turns = tonumber(meta(conn, "turns")) or 0
  for _, r in ipairs(must(conn:query("SELECT role, content FROM messages ORDER BY seq"))) do
    st.messages[#st.messages + 1] = { role = r.role, content = json.decode(r.content) }
  end
  return st
end

local function append(st, msg)
  must(st.conn:run("INSERT INTO messages(role, content) VALUES (?, ?)", { msg.role, json.encode(msg.content) }))
  st.messages[#st.messages + 1] = msg
end

-- One turn: hydrate if needed, call the model, run its tool calls, repeat
-- until it stops asking for tools, then persist. The turn is one transaction
-- and the image is stored once, at its end, so a turn lost mid-way leaves the
-- last whole one -- in the bucket and in this core's own copy.
local function turn(core, prompt)
  if not core.state then
    local body = effect({ kind = "store.get", key = state_key(core.session), encoding = "base64" })
    local image = nil
    if body ~= nil and body ~= json.null then
      if type(body) ~= "string" then error("store.get returned a " .. type(body) .. ", not an image") end
      image = b64.decode(body)
      if not image then error("stored state for " .. core.session .. " is not valid base64") end
    end
    core.state = open_state(core.session, image, core.parent)
  end
  local st = core.state
  local mark = #st.messages
  must(st.conn:exec("BEGIN"))
  local ok, err = pcall(function()
    append(st, { role = "user", content = { { type = "text", text = prompt } } })
    local rounds = 0
    repeat
      rounds = rounds + 1
      if rounds > M.MAX_ROUNDS then error("turn exceeded " .. M.MAX_ROUNDS .. " model rounds", 0) end
      local resp = effect({ kind = "model.call", request = {
        model = core.model, max_tokens = core.max_tokens, system = core.system,
        tools = M.TOOLS, messages = st.messages } })
      if type(resp) ~= "table" or type(resp.content) ~= "table" then
        error("model.call returned no content", 0)
      end
      append(st, { role = "assistant", content = resp.content })
      local results = {}
      for _, b in ipairs(resp.content) do
        if b.type == "tool_use" then
          local out, is_err = run_tool(st, b.name, b.input)
          core.tool_calls[#core.tool_calls + 1] = { name = b.name, is_error = is_err }
          results[#results + 1] = { type = "tool_result", tool_use_id = b.id, content = out,
                                    is_error = is_err or nil }
        end
      end
      if #results > 0 then
        append(st, { role = "user", content = results })
      elseif resp.stop_reason == "tool_use" then
        error("model stopped for tool_use but sent no tool_use block", 0)
      end
    until #results == 0
    st.turns = st.turns + 1
    must(st.conn:run("UPDATE meta SET value = ? WHERE key = 'turns'", { tostring(st.turns) }))
    must(st.conn:exec("COMMIT"))
  end)
  if not ok then
    st.conn:exec("ROLLBACK")
    for k = #st.messages, mark + 1, -1 do st.messages[k] = nil end
    error(err, 0)
  end
  -- Serialized between steps, after COMMIT: the image is the committed state.
  local image = must(st.conn:serialize())
  effect({ kind = "store.put", key = state_key(core.session), body = b64.encode(image), encoding = "base64" })
  local last = st.messages[#st.messages]
  local text = {}
  for _, b in ipairs(last.content) do if b.type == "text" then text[#text + 1] = b.text end end
  core.reply = table.concat(text)
end

-- ---- the step driver --------------------------------------------------------

local Core = {}
Core.__index = Core

function M.new(config)
  config = config or {}
  if type(config.session) ~= "string" or not config.session:match("^[%w_.-]+$") then
    error("config.session must be a plain id ([A-Za-z0-9_.-]+)")
  end
  if config.parent ~= nil and (type(config.parent) ~= "string" or not config.parent:match("^[%w_.-]+$")) then
    error("config.parent must be a plain id ([A-Za-z0-9_.-]+)")
  end
  return setmetatable({
    session = config.session, parent = config.parent, model = config.model or "default",
    system = config.system, max_tokens = config.max_tokens or 1024,
    actors = {}, waiting = {}, next_effect = 0, errors = {}, tool_calls = {},
  }, Core)
end

-- Start a turn. It runs on the next step.
function Core:submit(prompt)
  if type(prompt) ~= "string" or prompt == "" then error("prompt must be a non-empty string") end
  local co = coroutine.create(function() turn(self, prompt) end)
  self.actors[#self.actors + 1] = { co = co, resume = {} }
end

-- Resume one actor with args; record what it now waits on.
local function run_actor(core, a, ...)
  local ok, why, req = coroutine.resume(a.co, ...)
  if not ok then
    core.errors[#core.errors + 1] = tostring(why)
    a.dead = true
  elseif coroutine.status(a.co) == "dead" then
    a.dead = true
  elseif why == "effect" and type(req) == "table" and type(req.kind) == "string" then
    core.next_effect = core.next_effect + 1
    local id = core.next_effect
    req.id = id
    core.waiting[id] = a
    a.effect = id
    return req
  else
    -- Any other yield would park the actor with nothing able to wake it.
    core.errors[#core.errors + 1] = "actor yielded " .. tostring(why) .. ", which the step core does not drive"
    a.dead = true
  end
end

function Core:step(completions)
  local pending = {}
  local runnable = {}
  for _, c in ipairs(completions or {}) do
    local a = type(c) == "table" and self.waiting[c.id]
    if not a then
      self.errors[#self.errors + 1] = "completion for unknown effect " .. tostring(type(c) == "table" and c.id)
    else
      self.waiting[c.id] = nil
      a.effect = nil
      runnable[#runnable + 1] = { a, c }
    end
  end
  for _, a in ipairs(self.actors) do
    if not a.started then a.started = true; runnable[#runnable + 1] = { a } end
  end
  for _, r in ipairs(runnable) do
    local req
    if r[2] ~= nil then req = run_actor(self, r[1], r[2]) else req = run_actor(self, r[1]) end
    if req then pending[#pending + 1] = req end
  end
  local live = {}
  for _, a in ipairs(self.actors) do if not a.dead then live[#live + 1] = a end end
  self.actors = live
  return {
    pending = pending, done = #live == 0,
    errors = self.errors, reply = self.reply, tool_calls = self.tool_calls,
    turns = self.state and self.state.turns or nil,
  }
end

-- ---- JSON-string entry points (the WASM exports call these) -------------------

local host_core = nil

-- config: { session, prompt, model?, system?, max_tokens? }. Starts the turn.
function M.host_init(config_json)
  local ok, err = pcall(function()
    local cfg = json.decode(config_json)
    if type(cfg) ~= "table" then error("config must be a JSON object") end
    host_core = M.new(cfg)
    host_core:submit(cfg.prompt)
  end)
  if not ok then host_core = nil; return json.encode({ ok = false, error = tostring(err) }) end
  return json.encode({ ok = true })
end

-- completions: [ { id, ok, value?, error? }, ... ]
function M.host_step(completions_json)
  if not host_core then return json.encode({ done = true, pending = json.array, errors = { "host_step before host_init" } }) end
  local ok, res = pcall(function()
    local comps = json.decode(completions_json ~= "" and completions_json or "[]")
    local r = host_core:step(comps)
    if #r.pending == 0 then r.pending = json.array end
    if #r.errors == 0 then r.errors = json.array end
    if #r.tool_calls == 0 then r.tool_calls = json.array end
    return json.encode(r)
  end)
  if not ok then return json.encode({ done = true, pending = json.array, errors = { tostring(res) } }) end
  return res
end

return M
