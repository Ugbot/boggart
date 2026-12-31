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
--   tool.call  { key, tool_use_id, name, input } -> the tool's result, or
--                                       suspended = true in place of one
--   file.read  { path, encoding }    -> a file of the base, or nil when absent;
--                                       asked only when config.base is set
--
-- A session's state is a SQLite database (meta, messages, files, calls) that
-- the core runs in memory: loaded from the stored image with db.deserialize at
-- the start of a turn, written as the turn goes, and handed back with
-- conn:serialize at its end. The image is binary and effects travel as JSON,
-- so its body crosses as base64 (encoding = "base64"); a host decodes it and
-- keeps the real database file, which any SQLite can open.
--
-- File bodies are not in the image: files maps a path to a SHA-256, and the
-- body is its own object, blobs/<sha256>, fetched on first read and stored
-- once however many sessions and forks hold it.
--
-- A host may put a base under the session's files (config.base): a repository
-- at one commit, say. A path the session has not written is then read from the
-- host, which must give the same base on every invocation. Only what the
-- session writes is ever stored, and the result of a turn lists it (files), so
-- a host can carry the changes back to where the base came from.
--
-- A host may declare tools of its own. The core cannot run them, so a call is
-- a tool.call effect, and the host may answer that the result will come later
-- (suspended = true). The turn then stops with the unanswered calls in the
-- stored state, the instance can be thrown away, and a later invocation given
-- the results (host_init with results in place of a prompt) carries on.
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
local hash = require("hash_c")

local M = {}

M.MAX_ROUNDS = 8            -- model calls per turn before the turn gives up
M.STATE_VERSION = 3         -- 3: file bodies are blobs (2 kept them in the image, 1 was JSON)

local FILES = "CREATE TABLE files(path TEXT PRIMARY KEY, sha TEXT NOT NULL, size INTEGER NOT NULL);"
-- calls holds the tool calls of the last assistant message while any of them
-- is unanswered, in the order the model made them; content is NULL until the
-- result arrives. It is empty whenever the session is not suspended.
local CALLS = [[
CREATE TABLE calls(ix INTEGER PRIMARY KEY, key TEXT NOT NULL UNIQUE, tool_use_id TEXT NOT NULL,
  name TEXT NOT NULL, input TEXT NOT NULL, content TEXT, is_error INTEGER NOT NULL DEFAULT 0);
]]
M.SCHEMA = [[
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE messages(seq INTEGER PRIMARY KEY, role TEXT NOT NULL, content TEXT NOT NULL);
]] .. FILES .. CALLS

-- Tools the model sees. They work on the session's virtual files, which live
-- in the persisted state, over the host's base when there is one: the core has
-- no filesystem.
M.TOOLS = {
  { name = "read", description = "Read a file from the session workspace.",
    input_schema = { type = "object", properties = { path = { type = "string" } }, required = { "path" } } },
  { name = "write", description = "Write a file in the session workspace, replacing it.",
    input_schema = { type = "object",
      properties = { path = { type = "string" }, content = { type = "string" } },
      required = { "path", "content" } } },
  { name = "edit", description = "Replace one piece of text in a file of the session workspace. `old` must be in the file exactly once.",
    input_schema = { type = "object",
      properties = { path = { type = "string" }, old = { type = "string" }, new = { type = "string" } },
      required = { "path", "old", "new" } } },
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

-- Ask the host for an effect and return its completion as given.
local function perform(req)
  local res = coroutine.yield("effect", req)
  if type(res) ~= "table" then error("effect " .. req.kind .. ": malformed completion") end
  return res
end

-- The same for an effect the turn cannot go on without: only its value.
local function effect(req)
  local res = perform(req)
  if res.ok == false then error("effect " .. req.kind .. " failed: " .. tostring(res.error)) end
  -- Taking this for a value would read a suspended store.get as "absent".
  if res.suspended == true then error("effect " .. req.kind .. " cannot be suspended; only tool.call can") end
  return res.value
end

local function blob_key(sha) return "blobs/" .. sha end

-- st.bodies holds the bodies this core has seen; st.stored marks the ones the
-- store already has, so a turn puts only what it wrote.
local function load_blob(st, sha)
  local body = st.bodies[sha]
  if body then return body end
  local enc = effect({ kind = "store.get", key = blob_key(sha), encoding = "base64" })
  body = type(enc) == "string" and b64.decode(enc) or nil
  -- Not a tool error: the session names a body the store has lost, and a model
  -- told "no such file" would write over it.
  if not body then error("stored blob " .. sha .. " is missing or not base64", 0) end
  if hash.sha256(body) ~= sha then error("stored blob " .. sha .. " does not match its hash", 0) end
  st.bodies[sha] = body
  return body
end

local function write_file(st, path, body)
  local sha = hash.sha256(body)
  st.bodies[sha] = body
  must(st.conn:run("INSERT INTO files(path, sha, size) VALUES (?, ?, ?) "
    .. "ON CONFLICT(path) DO UPDATE SET sha = excluded.sha, size = excluded.size", { path, sha, #body }))
end

-- A file as the session sees it: its own copy, else the base's. nil, why when
-- there is no text to give, which is the model's to deal with.
local function read_file(core, st, path)
  local rows = must(st.conn:query("SELECT sha FROM files WHERE path = ?", { path }))
  local body
  if rows[1] then
    body = load_blob(st, rows[1].sha)
  elseif core.base then
    local res = perform({ kind = "file.read", path = path, encoding = "base64" })
    if res.suspended == true then error("effect file.read cannot be suspended; only tool.call can", 0) end
    -- Not "no such file": the model would write a new one over it.
    if res.ok == false then return nil, "cannot read " .. path .. ": " .. tostring(res.error) end
    if res.value ~= nil and res.value ~= json.null then
      body = type(res.value) == "string" and b64.decode(res.value) or nil
      if not body then error("file.read of " .. path .. " returned no base64", 0) end
    end
  end
  if not body then return nil, "no such file: " .. path end
  -- A host may give any bytes; the transcript is JSON text.
  if not utf8.len(body) then return nil, "not a UTF-8 text file: " .. path end
  return body
end

-- The core's own tools. Returns content, is_error.
local function run_tool(core, st, name, input)
  input = type(input) == "table" and input or {}
  if name ~= "read" and name ~= "write" and name ~= "edit" then return "unknown tool: " .. tostring(name), true end
  local path, perr = norm_path(input.path)
  if not path then return perr, true end
  if name ~= "write" then
    local body, why = read_file(core, st, path)
    if not body then return why, true end
    if name == "read" then return body, false end
    local old, new = input.old, input.new
    if type(old) ~= "string" or old == "" then return "`old` must be a non-empty string", true end
    if type(new) ~= "string" then return "`new` must be a string", true end
    local from, to = body:find(old, 1, true)
    if not from then return "`old` not found in " .. path, true end
    -- from + 1, so that a piece of text that overlaps itself counts as two
    if body:find(old, from + 1, true) then
      return "`old` matches more than once in " .. path .. "; add context to make it unique", true
    end
    write_file(st, path, body:sub(1, from - 1) .. new .. body:sub(to + 1))
    return "edited " .. path, false
  end
  if type(input.content) ~= "string" then return "content must be a string", true end
  write_file(st, path, input.content)
  return ("wrote %d bytes to %s"):format(#input.content, path), false
end

-- What a host answered for one of its tools, as tool_result content. A failed
-- call is the model's to deal with, like any tool error; it does not end the turn.
local function result_of(res)
  local v = res.value
  if res.ok == false then v = res.error end
  if v == nil or v == json.null then v = "" end
  if type(v) ~= "string" then v = json.encode(v) end
  return v, res.ok == false
end

local function state_key(session) return "sessions/" .. session .. "/state.db" end

local function meta(conn, key)
  local rows = must(conn:query("SELECT value FROM meta WHERE key = ?", { key }))
  return rows[1] and rows[1].value
end

-- A session from its stored image, or a fresh one. The transcript is read
-- once into memory as well: every model call sends all of it.
-- parents: a fork's host names the session the image came from, and the image
-- is adopted: its meta.session is rewritten to this session (the fork shares
-- its parent's stored image unchanged until its first turn commits). It is a
-- set because a fork of a fork that never ran still has the grandparent's.
local function open_state(session, image, parents)
  local st = { session = session, messages = {}, bodies = {}, stored = {} }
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
  local adopt = oks and owner ~= nil and owner ~= session and parents[owner]
  if not (okv and oks) or (version ~= tostring(M.STATE_VERSION) and version ~= "2")
    or (owner ~= session and not adopt) then
    conn:close()
    error("stored state for " .. session .. " is not a version " .. M.STATE_VERSION .. " state of this session")
  end
  if adopt then must(conn:run("UPDATE meta SET value = ? WHERE key = 'session'", { session })) end
  st.conn = conn
  if version == "2" then
    -- Version 2 kept bodies in the files table. They become blobs the store
    -- does not have yet, so the first turn that commits puts them.
    local rows = must(conn:query("SELECT path, body FROM files"))
    must(conn:exec("DROP TABLE files;" .. FILES .. CALLS))
    for _, r in ipairs(rows) do write_file(st, r.path, r.body) end
    must(conn:run("UPDATE meta SET value = ? WHERE key = 'version'", { tostring(M.STATE_VERSION) }))
  else
    for _, r in ipairs(must(conn:query("SELECT DISTINCT sha FROM files"))) do st.stored[r.sha] = true end
  end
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

-- Names one call for good: the host dedupes on it when a turn lost after the
-- call is run again, and answers a suspended call by it. The hash is there
-- because a rerun turn may make a different call at the same place, and some
-- servers number their tool_use ids from zero in every response.
local function call_key(st, ix, b)
  local what = json.encode({ tostring(b.name), b.input or json.null })
  return ("%s-%d-%d-%s"):format(st.session, #st.messages, ix, hash.sha256(what):sub(1, 16))
end

-- The tool_result message for the answered calls, in the order they were made.
local function append_results(core, st, calls)
  local results = {}
  for _, c in ipairs(calls) do
    core.tool_calls[#core.tool_calls + 1] = { name = c.name, is_error = c.is_error }
    results[#results + 1] = { type = "tool_result", tool_use_id = c.tool_use_id, content = c.content,
                              is_error = c.is_error or nil }
  end
  append(st, { role = "user", content = results })
end

-- Run every tool call of one assistant message. A suspended call does not hold
-- the others back: the model made them together, so a host is told of all it
-- must answer at once. Returns "none", "answered", or "suspended" with the
-- calls recorded in the state.
local function run_calls(core, st, content)
  local calls, waiting = {}, false
  for _, b in ipairs(content) do
    if b.type == "tool_use" then
      if type(b.id) ~= "string" then error("model sent a tool_use block with no id", 0) end
      local c = { ix = #calls + 1, tool_use_id = b.id, name = tostring(b.name), input = b.input }
      c.key = call_key(st, c.ix, b)
      if core.host_tools[c.name] then
        local res = perform({ kind = "tool.call", key = c.key, tool_use_id = b.id, name = c.name, input = b.input })
        if res.suspended == true and res.ok ~= false then waiting = true
        else c.content, c.is_error = result_of(res) end
      else
        c.content, c.is_error = run_tool(core, st, b.name, b.input)
      end
      calls[#calls + 1] = c
    end
  end
  if #calls == 0 then return "none" end
  if not waiting then append_results(core, st, calls); return "answered" end
  for _, c in ipairs(calls) do
    must(st.conn:run("INSERT INTO calls(ix, key, tool_use_id, name, input) VALUES (?, ?, ?, ?, ?)",
      { c.ix, c.key, c.tool_use_id, c.name, json.encode(c.input or {}) }))
    if c.content then
      must(st.conn:run("UPDATE calls SET content = ?, is_error = ? WHERE ix = ?",
        { c.content, c.is_error and 1 or 0, c.ix }))
    end
  end
  return "suspended"
end

-- The calls a suspended session still waits on, as the host is told of them.
local function waiting_calls(st)
  local out = {}
  for _, r in ipairs(must(st.conn:query(
    "SELECT key, tool_use_id, name, input FROM calls WHERE content IS NULL ORDER BY ix"))) do
    out[#out + 1] = { key = r.key, tool_use_id = r.tool_use_id, name = r.name, input = json.decode(r.input) }
  end
  return out
end

-- Record delivered results. Returns true once every call has one, with the
-- tool_result message appended.
local function deliver(core, st, results)
  local calls = must(st.conn:query("SELECT key, content IS NOT NULL AS answered FROM calls"))
  if #calls == 0 then error("session " .. st.session .. " is not waiting on any tool call", 0) end
  local answered = {}
  for _, c in ipairs(calls) do answered[c.key] = c.answered == 1 end
  for _, r in ipairs(results) do
    local key = type(r) == "table" and r.key
    if type(key) ~= "string" or answered[key] == nil then
      error("session " .. st.session .. " is not waiting on tool call " .. tostring(key), 0)
    end
    -- A result may be delivered twice; the first one stands.
    if not answered[key] then
      local content, is_err = result_of(r)
      must(st.conn:run("UPDATE calls SET content = ?, is_error = ? WHERE key = ?", { content, is_err and 1 or 0, key }))
      answered[key] = true
    end
  end
  for _, done in pairs(answered) do if not done then return false end end
  local rows = must(st.conn:query("SELECT tool_use_id, name, content, is_error FROM calls ORDER BY ix"))
  for _, r in ipairs(rows) do r.is_error = r.is_error == 1 end
  must(st.conn:exec("DELETE FROM calls"))
  append_results(core, st, rows)
  return true
end

local function hydrate(core)
  local body = effect({ kind = "store.get", key = state_key(core.session), encoding = "base64" })
  local image = nil
  if body ~= nil and body ~= json.null then
    if type(body) ~= "string" then error("store.get returned a " .. type(body) .. ", not an image") end
    image = b64.decode(body)
    if not image then error("stored state for " .. core.session .. " is not valid base64") end
  end
  return open_state(core.session, image, core.parents)
end

-- Blobs first: the image must never name a body the store does not have, and
-- a turn lost between the two leaves only blobs nothing points at.
local function persist(core, st)
  for _, r in ipairs(must(st.conn:query("SELECT sha FROM files ORDER BY path"))) do
    if not st.stored[r.sha] then
      effect({ kind = "store.put", key = blob_key(r.sha), body = b64.encode(st.bodies[r.sha]), encoding = "base64" })
      st.stored[r.sha] = true
    end
  end
  -- Serialized between steps, after COMMIT: the image is the committed state.
  local image = must(st.conn:serialize())
  effect({ kind = "store.put", key = state_key(core.session), body = b64.encode(image), encoding = "base64" })
end

-- One turn: hydrate if needed, call the model, run its tool calls, repeat
-- until it stops asking for tools or a host suspends one, then persist. job is
-- { prompt = text } to begin a turn or { results = {...} } to carry on a
-- suspended one. All of it is one transaction and the image is stored once, at
-- its end, so a turn lost mid-way leaves the last whole one -- in the bucket
-- and in this core's own copy.
local function turn(core, job)
  core.reply, core.suspended, core.files = nil, {}, nil
  if not core.state then core.state = hydrate(core) end
  local st = core.state
  local mark, turns = #st.messages, st.turns
  must(st.conn:exec("BEGIN"))
  local ok, err = pcall(function()
    local waiting = waiting_calls(st)
    local suspended = false
    if job.results then
      suspended = not deliver(core, st, job.results)
    elseif #waiting > 0 then
      -- The transcript ends in unanswered calls; nothing may follow it but
      -- their results.
      error(("session %s waits on %d tool call(s), first %s; deliver results before a new prompt")
        :format(st.session, #waiting, waiting[1].key), 0)
    else
      append(st, { role = "user", content = { { type = "text", text = job.prompt } } })
    end
    -- Counted from the prompt or the resume: each resume needs an event from
    -- outside, so a session cannot spin through them on its own.
    local rounds = 0
    while not suspended do
      rounds = rounds + 1
      if rounds > M.MAX_ROUNDS then error("turn exceeded " .. M.MAX_ROUNDS .. " model rounds", 0) end
      local resp = effect({ kind = "model.call", request = {
        model = core.model, max_tokens = core.max_tokens, system = core.system,
        tools = core.tools, messages = st.messages } })
      if type(resp) ~= "table" or type(resp.content) ~= "table" then
        error("model.call returned no content", 0)
      end
      append(st, { role = "assistant", content = resp.content })
      local what = run_calls(core, st, resp.content)
      if what == "none" then
        if resp.stop_reason == "tool_use" then
          error("model stopped for tool_use but sent no tool_use block", 0)
        end
        st.turns = st.turns + 1
        must(st.conn:run("UPDATE meta SET value = ? WHERE key = 'turns'", { tostring(st.turns) }))
        break
      end
      suspended = what == "suspended"
    end
    must(st.conn:exec("COMMIT"))
    return suspended
  end)
  if not ok then
    st.conn:exec("ROLLBACK")
    for k = #st.messages, mark + 1, -1 do st.messages[k] = nil end
    st.turns = turns
    error(err, 0)
  end
  local stored, perr = pcall(persist, core, st)
  if not stored then
    -- This copy is now ahead of the bucket; the next turn starts from what
    -- was stored.
    st.conn:close()
    core.state = nil
    error(perr, 0)
  end
  core.files = must(st.conn:query("SELECT path, sha, size FROM files ORDER BY path"))
  if err then core.suspended = waiting_calls(st); return end
  local last = st.messages[#st.messages]
  local text = {}
  for _, b in ipairs(last.content) do if b.type == "text" then text[#text + 1] = b.text end end
  core.reply = table.concat(text)
end

-- ---- the step driver --------------------------------------------------------

local Core = {}
Core.__index = Core

local function plain_id(v) return type(v) == "string" and v:match("^[%w_.-]+$") ~= nil end

-- JSON decoding cannot tell [] from {}, so an empty "required" would go out as
-- {} and the model API would refuse the schema. Absent means the same thing.
local function fix_schema(s)
  if type(s) ~= "table" then return end
  if type(s.required) == "table" and next(s.required) == nil then s.required = nil end
  if type(s.properties) == "table" then for _, p in pairs(s.properties) do fix_schema(p) end end
  fix_schema(s.items)
end

-- The tools a request carries: the core's own, then the host's.
local function tool_list(declared)
  if declared == nil then return M.TOOLS, {} end
  if type(declared) ~= "table" then error("config.tools must be an array of tools") end
  local list, names, host = {}, {}, {}
  for _, t in ipairs(M.TOOLS) do list[#list + 1] = t; names[t.name] = true end
  for i, t in ipairs(declared) do
    if type(t) ~= "table" or type(t.name) ~= "string" or #t.name > 64 or not t.name:match("^[%w_-]+$") then
      error("config.tools[" .. i .. "] needs a name of 1 to 64 characters from [A-Za-z0-9_-]")
    end
    if names[t.name] then error("config.tools names " .. t.name .. " twice, or it is one of the core's own tools") end
    if type(t.input_schema) ~= "table" or t.input_schema.type ~= "object" then
      error("config.tools: " .. t.name .. " needs an input_schema of type object")
    end
    if t.description == json.null then t.description = nil end
    if t.description ~= nil and type(t.description) ~= "string" then
      error("config.tools: the description of " .. t.name .. " must be a string")
    end
    fix_schema(t.input_schema)
    names[t.name], host[t.name] = true, true
    list[#list + 1] = { name = t.name, description = t.description, input_schema = t.input_schema }
  end
  if #list == #M.TOOLS and next(declared) ~= nil then error("config.tools must be an array of tools") end
  return list, host
end

function M.new(config)
  config = config or {}
  if not plain_id(config.session) then
    error("config.session must be a plain id ([A-Za-z0-9_.-]+)")
  end
  local parents = {}
  local named = config.parent
  if type(named) ~= "table" then named = { named } end
  for _, p in ipairs(named) do
    if not plain_id(p) then error("config.parent must be a plain id ([A-Za-z0-9_.-]+), or an array of them") end
    parents[p] = true
  end
  local tools, host_tools = tool_list(config.tools)
  return setmetatable({
    session = config.session, parents = parents, model = config.model or "default",
    system = config.system, max_tokens = config.max_tokens or 1024, base = config.base == true,
    tools = tools, host_tools = host_tools, suspended = {},
    actors = {}, waiting = {}, next_effect = 0, errors = {}, tool_calls = {},
  }, Core)
end

local function spawn(core, job)
  core.actors[#core.actors + 1] = { co = coroutine.create(function() turn(core, job) end) }
end

-- Start a turn. It runs on the next step.
function Core:submit(prompt)
  if type(prompt) ~= "string" or prompt == "" then error("prompt must be a non-empty string") end
  spawn(self, { prompt = prompt })
end

-- Carry on a suspended turn with results: { { key, ok, value?, error? }, ... }.
-- While some calls are still unanswered the turn stays suspended, with what
-- was delivered kept.
function Core:resume(results)
  if type(results) ~= "table" then error("results must be an array") end
  if #results == 0 and next(results) ~= nil then error("results must be an array") end
  spawn(self, { results = results })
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
    turns = self.state and self.state.turns or nil, suspended = self.suspended,
    -- The files the session holds as stored: with a base, what it changed.
    files = #live == 0 and self.files or nil,
  }
end

-- ---- JSON-string entry points (the WASM exports call these) -------------------

local host_core = nil

-- config: { session, prompt | results, parent?, tools?, base?, model?, system?,
-- max_tokens? }. Starts the turn, or carries on a suspended one.
function M.host_init(config_json)
  local ok, err = pcall(function()
    local cfg = json.decode(config_json)
    if type(cfg) ~= "table" then error("config must be a JSON object") end
    for k, v in pairs(cfg) do if v == json.null then cfg[k] = nil end end
    if cfg.prompt ~= nil and cfg.results ~= nil then
      error("config takes a prompt or results, not both")
    end
    host_core = M.new(cfg)
    if cfg.results ~= nil then host_core:resume(cfg.results) else host_core:submit(cfg.prompt) end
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
    if #r.suspended == 0 then r.suspended = json.array end
    if r.files and #r.files == 0 then r.files = json.array end
    return json.encode(r)
  end)
  if not ok then return json.encode({ done = true, pending = json.array, errors = { tostring(res) } }) end
  return res
end

return M
