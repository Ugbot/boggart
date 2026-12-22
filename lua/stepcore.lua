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
--   store.get  { key }               -> body string, or nil when absent
--   store.put  { key, body }         -> true
--   model.call { request }           -> an Anthropic Messages response table
--
-- An actor asks for one with coroutine.yield("effect", req), the counterpart of
-- sched.lua's "io"/"proc" yields. Transcripts stay Anthropic blocks, the same
-- shape the native wires keep.
--
-- The host side is two JSON-string calls (host_init, host_step) so the WASM
-- export and a native test drive the identical path.
local json = require("json")

local M = {}

M.MAX_ROUNDS = 8            -- model calls per turn before the turn gives up
M.STATE_VERSION = 1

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

local function run_tool(state, name, input)
  input = type(input) == "table" and input or {}
  local path, perr = norm_path(input.path)
  if not path then return perr, true end
  if name == "read" then
    local body = state.files[path]
    if body == nil then return "no such file: " .. path, true end
    return body, false
  elseif name == "write" then
    if type(input.content) ~= "string" then return "content must be a string", true end
    state.files[path] = input.content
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

local function state_key(session) return "sessions/" .. session .. "/state.json" end

local function fresh_state(session)
  return { version = M.STATE_VERSION, session = session, turns = 0, messages = {}, files = {} }
end

-- One turn: hydrate if needed, call the model, run its tool calls, repeat
-- until it stops asking for tools, then persist. The state is written once at
-- the end of the turn, so a turn lost mid-way leaves the last whole one.
local function turn(core, prompt)
  if not core.state then
    local body = effect({ kind = "store.get", key = state_key(core.session) })
    if body ~= nil and body ~= json.null then
      local st = json.decode(body)
      if type(st) ~= "table" or st.version ~= M.STATE_VERSION or st.session ~= core.session then
        error("stored state for " .. core.session .. " is not a version " .. M.STATE_VERSION .. " state of this session")
      end
      st.messages, st.files = st.messages or {}, st.files or {}
      core.state = st
    else
      core.state = fresh_state(core.session)
    end
  end
  local st = core.state
  st.messages[#st.messages + 1] = { role = "user", content = { { type = "text", text = prompt } } }
  local rounds, stop = 0, nil
  repeat
    rounds = rounds + 1
    if rounds > M.MAX_ROUNDS then error("turn exceeded " .. M.MAX_ROUNDS .. " model rounds") end
    local resp = effect({ kind = "model.call", request = {
      model = core.model, max_tokens = core.max_tokens, system = core.system,
      tools = M.TOOLS, messages = st.messages } })
    if type(resp) ~= "table" or type(resp.content) ~= "table" then
      error("model.call returned no content")
    end
    st.messages[#st.messages + 1] = { role = "assistant", content = resp.content }
    stop = resp.stop_reason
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
      st.messages[#st.messages + 1] = { role = "user", content = results }
    elseif stop == "tool_use" then
      error("model stopped for tool_use but sent no tool_use block")
    end
  until #results == 0
  st.turns = st.turns + 1
  effect({ kind = "store.put", key = state_key(core.session), body = json.encode(st) })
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
  return setmetatable({
    session = config.session, model = config.model or "default",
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
