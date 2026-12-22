-- effects: idempotency keys for a model's effectful tool calls (BSWARM-44).
--
-- After a crash between a tool starting and its result being saved, nothing
-- in the transcript says whether the effect happened. Running it again could
-- do it twice (a second commit, a second message sent, a second payment), and
-- that is worse than asking. So every call whose tool may change something
-- gets a key derived from what it is -- the thread, the round, the model's
-- tool_use id, the tool and its input -- and two journal rows' worth of state:
--
--   intent  written before the tool runs
--   done    written after, with the result the model was given
--
-- A call whose key is done returns the recorded result without running. A
-- call whose key has only an intent is refused as "outcome unknown": the
-- previous run may or may not have taken effect, and it is the model's (or
-- the human's) job to look before trying again. Reads and pure tools are not
-- recorded: repeating them changes nothing.
--
-- While a keyed call runs, current() names its key, so an adapter that can
-- pass it on (an MCP tools/call's _meta.idempotency_key) lets the server
-- deduplicate as well.
local M = {}
local json = require("json")

M.TTL_S = 30 * 24 * 3600   -- rows older than this are pruned when the table opens
M.now = os.time

local ready = setmetatable({}, { __mode = "k" })
local function db()
  local c = bog and bog.db
  if not c then return nil end
  if not ready[c] then
    c:exec([[
CREATE TABLE IF NOT EXISTS tool_effects (
  key TEXT PRIMARY KEY,
  thread_id TEXT NOT NULL,
  tool_use_id TEXT NOT NULL,
  tool TEXT NOT NULL,
  state TEXT NOT NULL,           -- intent|done
  result TEXT,
  created INTEGER NOT NULL,
  updated INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS tool_effects_updated ON tool_effects(updated);
]])
    c:run("DELETE FROM tool_effects WHERE updated < ?", { M.now() - M.TTL_S })
    ready[c] = true
  end
  return c
end

local function sha256(s)
  local ok, h = pcall(require, "hash_c")
  if ok and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return require("workflow").hash(s)
end

-- The same input always gives the same key: tables are encoded with sorted keys.
local function canon(v)
  if type(v) ~= "table" then return json.encode(v) end
  if #v > 0 then
    local parts = {}
    for i = 1, #v do parts[i] = canon(v[i]) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(x, y) return tostring(x) < tostring(y) end)
  local parts = {}
  for i, k in ipairs(keys) do parts[i] = json.encode(tostring(k)) .. ":" .. canon(v[k]) end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- round is the assistant message's place in the transcript. Some servers
-- give no tool_use id and the wire adapter numbers them per message
-- (call_1, call_2, ...), so without it the same command in a later round
-- would be taken for a repeat of the first.
function M.key(thread_id, tool_use_id, tool, input, round)
  return sha256(table.concat({ tostring(thread_id), tostring(round or ""), tostring(tool_use_id), tostring(tool),
    canon(input or {}) }, "\0"))
end

-- Does a call to this tool need a key? Only a registered read or pure tool
-- does not; an unknown tool is treated as an effect.
function M.effectful(name)
  local tools = bog and bog.tools or package.loaded.tools
  local effect = tools and tools.effect_of and tools.effect_of(name) or "unknown"
  return effect ~= "read" and effect ~= "pure"
end

function M.get(key)
  local c = db()
  return c and c:query("SELECT * FROM tool_effects WHERE key=?", { key })[1] or nil
end

-- A turn that finished has every result in its transcript, which is then the
-- record; its keys are dropped so a session id used again (a deleted row's
-- id reused, a test fixture) cannot meet a stale result. A turn that crashed
-- never gets here, which is what keeps its keys for the resume.
function M.forget(thread_id)
  local c = db()
  if c and thread_id ~= nil then c:run("DELETE FROM tool_effects WHERE thread_id=?", { tostring(thread_id) }) end
end

-- The key of the keyed call running on this coroutine, if any.
local running = setmetatable({}, { __mode = "k" })
local MAIN = {}
function M.current()
  return running[coroutine.running() or MAIN]
end

-- call() -> {thread_id, round, tool_use_id, name} of the model tool call
-- running on this coroutine (M.run), or nil. A copy: callers cannot change
-- the context the next call sees.
local calls = setmetatable({}, { __mode = "k" })
function M.call()
  local c = calls[coroutine.running() or MAIN]
  if not c then return nil end
  return { thread_id = c.thread_id, round = c.round, tool_use_id = c.tool_use_id, name = c.name }
end
local keyed

M.UNKNOWN = "Tool error: [outcome_unknown] this exact call (same tool, input and tool_use id) "
  .. "was started before and never recorded an outcome, so it may or may not have taken effect. "
  .. "It was not run again: check whether it did before calling it again."

-- A call cut off rather than returned: the turn running it was killed while
-- the call was out of its hands (an actor's tool waiting on the main thread
-- when the turn is cancelled or the process drains). On main such a kill
-- closes the coroutine and nothing after the call runs; an actor's turn only
-- learns of it as a raise, which would otherwise be recorded as the call's
-- outcome and given to the model. cut_off(msg) is that raise: keyed leaves
-- the intent standing (a replay says outcome unknown) and run_on re-raises it
-- instead of turning it into a tool result.
local CUT = { __tostring = function(e) return e.msg end }
function M.cut_off(msg) return setmetatable({ cut_off = true, msg = tostring(msg) }, CUT) end
function M.is_cut_off(e) return type(e) == "table" and getmetatable(e) == CUT end

-- run(ctx, fn, ...) -> fn's result, or the recorded one, or the refusal.
-- ctx = {thread_id, round, tool_use_id, name, input}. Without a thread, a tool_use
-- id or a store, or for a read/pure tool, fn just runs.
function M.run(ctx, fn, ...)
  -- Every call, keyed or not, is the coroutine's current tool call while it
  -- runs, so code it reaches (an approval provider keying its own record of
  -- an ask, BBONE-205) can name the model's tool_use id.
  local co = coroutine.running() or MAIN
  local outer_call = calls[co]
  calls[co] = type(ctx) == "table" and ctx.tool_use_id ~= nil and ctx or outer_call
  local res = table.pack(pcall(keyed, ctx, fn, ...))
  calls[co] = outer_call
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

function keyed(ctx, fn, ...)
  local c = db()
  if not (c and ctx and ctx.thread_id and ctx.tool_use_id and ctx.name) or not M.effectful(ctx.name) then
    return fn(...)
  end
  local key = M.key(ctx.thread_id, ctx.tool_use_id, ctx.name, ctx.input, ctx.round)
  local t = M.now()
  -- The intent is the claim: of two runs racing on one key, exactly one
  -- inserts it and runs; the other sees a row it did not write.
  local claimed = c:run("INSERT OR IGNORE INTO tool_effects(key,thread_id,tool_use_id,tool,state,created,updated) "
    .. "VALUES(?,?,?,?,'intent',?,?)", { key, tostring(ctx.thread_id), tostring(ctx.tool_use_id), ctx.name, t, t })
  -- A store that cannot take the row cannot key the call either; the call
  -- runs as it would have without this journal rather than not at all.
  if type(claimed) ~= "table" then return fn(...) end
  if claimed.changes ~= 1 then
    local row = M.get(key)
    if row and row.state == "done" then return row.result end
    return M.UNKNOWN
  end
  local co = coroutine.running() or MAIN
  local outer = running[co]
  running[co] = key
  local res = table.pack(pcall(fn, ...))
  running[co] = outer
  if not res[1] and M.is_cut_off(res[2]) then error(res[2], 0) end
  -- A raise is an outcome too: the call returned, with an error, and a replay
  -- of the same call should say the same thing rather than run it again.
  local recorded = res[1] and res[2] or ("Tool error: " .. tostring(res[2]))
  if type(recorded) ~= "string" then recorded = tostring(recorded) end
  c:run("UPDATE tool_effects SET state='done', result=?, updated=? WHERE key=?", { recorded, M.now(), key })
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

return M
