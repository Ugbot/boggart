-- waitpoint: suspend work to the store and resume it on a token (BSWARM-42).
--
-- A waitpoint is a row that outlives the process: something is waiting for
-- CI to finish, a review, a timer or an outside system, and whatever answers
-- it names the row by its token. The coroutine that suspended parks on it in
-- memory; if the process stops, the row stays, and whoever re-enters the work
-- after a restart calls wait(token) again and gets the answer (or parks until
-- there is one). The token is a correlation id, not a credential: answering
-- over HTTP goes through the control server's authentication, and the actor
-- that answered is recorded.
--
-- States: waiting -> resolved | expired -> consumed. resolve() and expiry
-- are compare-and-set on `waiting`, so of two answers exactly one lands and
-- the other gets "stale waitpoint". A settled row is consumed by the wait()
-- that receives it; a consumed or unknown token is stale.
--
-- Approval asks are waitpoints of their own (lua/approvals.lua, kv rows) and
-- are answered through /approvals; kind `approval` is accepted here for work
-- that waits on a decision made elsewhere, but not answered by POST
-- /waitpoints.
local M = {}
local json = require("json")

M.KINDS = { approval = true, ci = true, review = true, timer = true, external = true }
M.SWEEP_S = 1
M.now = os.time

local ready = setmetatable({}, { __mode = "k" })
local expire_due
local function db()
  if not bog.db and bog.store and bog.store.open then bog.store.open() end
  local c = bog.db
  if not c then error("waitpoint: no store", 0) end
  if not ready[c] then
    assert(c:exec([[
CREATE TABLE IF NOT EXISTS waitpoints (
  token TEXT PRIMARY KEY,
  thread_id TEXT,
  kind TEXT NOT NULL,
  payload TEXT,
  state TEXT NOT NULL,            -- waiting|resolved|expired|consumed
  prev_status TEXT,               -- the thread's status before it waited
  created INTEGER NOT NULL,
  expires_at INTEGER,
  resolution TEXT,
  resolved_by TEXT,
  resolved_at INTEGER
);
CREATE INDEX IF NOT EXISTS waitpoints_state ON waitpoints(state, expires_at);
]]))
    ready[c] = true
    -- A deadline that passed while no process was running is applied the
    -- moment the table is first touched, before anyone can answer it.
    expire_due(c)
  end
  return c
end

local function decode(row)
  if not row then return nil end
  local out = {}
  for k, v in pairs(row) do out[k] = v end
  for _, k in ipairs({ "payload", "resolution" }) do
    if type(out[k]) == "string" then
      local ok, v = pcall(json.decode, out[k])
      out[k] = ok and v or nil
    end
  end
  return out
end

local function get_raw(c, token) return c:query("SELECT * FROM waitpoints WHERE token=?", { token })[1] end
function M.get(token) return decode(get_raw(db(), token)) end

-- ---- the waiting thread's status --------------------------------------------
-- A thread that waits is listed as `waiting` (live, not done) and goes back
-- to the status it had when the answer is consumed.
local function thread_status(id)
  if id == nil then return nil end
  local ok, row = pcall(function() return require("threadstore").get(id) end)
  if ok and row then return "thread", row.state end
  local s = bog.db:query("SELECT status FROM sessions WHERE id=?", { tonumber(id) or id })[1]
  if s then return "session", s.status end
end
local function set_thread_status(id, status)
  local where = thread_status(id)
  if where == "thread" then pcall(require("threadstore").set, id, { state = status })
  elseif where == "session" and bog.store and bog.store.thread_set_status then
    pcall(bog.store.thread_set_status, tonumber(id) or id, status)
  end
end

-- ---- settling ------------------------------------------------------------------
-- Every change from `waiting` is one UPDATE guarded on the state, so the
-- winner is whoever's statement changed the row.
local function settle(c, token, state, resolution, actor)
  local r = c:run("UPDATE waitpoints SET state=?, resolution=?, resolved_by=?, resolved_at=? "
    .. "WHERE token=? AND state='waiting'", { state, json.encode(resolution), actor, M.now(), token })
  return type(r) == "table" and r.changes == 1
end

expire_due = function(c)
  local due = c:query("SELECT token FROM waitpoints WHERE state='waiting' AND expires_at IS NOT NULL AND expires_at<=?",
    { M.now() })
  local n = 0
  for _, row in ipairs(due) do
    if settle(c, row.token, "expired", { expired = true }, "expiry") then n = n + 1 end
  end
  return n
end
function M.expire_due() return expire_due(db()) end

local function token()
  local ok, bytes = pcall(function() return require("uv").random(16) end)
  if not ok or type(bytes) ~= "string" then error("waitpoint: no random source", 0) end
  return "wp_" .. bytes:gsub(".", function(ch) return string.format("%02x", ch:byte()) end)
end

-- create{kind, thread_id?, payload?, expires_in?} -> token, row
function M.create(o)
  o = o or {}
  if not M.KINDS[o.kind] then return nil, "unknown waitpoint kind: " .. tostring(o.kind) end
  local expires_in = o.expires_in
  if expires_in ~= nil and (type(expires_in) ~= "number" or expires_in ~= expires_in or expires_in <= 0) then
    return nil, "expires_in must be a positive number of seconds"
  end
  local c = db()
  local t, now = token(), M.now()
  local thread_id = o.thread_id ~= nil and tostring(o.thread_id) or nil
  local _, prev = thread_status(thread_id)
  -- '' and -1 stand in for NULL: a nil would end the parameter list early
  assert(c:run("INSERT INTO waitpoints(token,thread_id,kind,payload,state,prev_status,created,expires_at) "
    .. "VALUES(?,NULLIF(?,''),?,?,'waiting',NULLIF(?,''),?,NULLIF(?,-1))",
    { t, thread_id or "", o.kind, json.encode(o.payload or {}), prev or "", now,
      expires_in and math.ceil(now + expires_in) or -1 }))
  if thread_id then set_thread_status(thread_id, "waiting") end
  if bog.events then pcall(bog.events.emit, "waitpoint:new", { token = t, kind = o.kind, thread_id = thread_id }) end
  return t, M.get(t)
end

-- resolve(token, resolution, actor) -> row | nil, "stale waitpoint"
function M.resolve(t, resolution, actor)
  if type(resolution) ~= "table" then resolution = { value = resolution } end
  local c = db()
  expire_due(c)
  if not settle(c, t, "resolved", resolution, actor and tostring(actor) or "unknown") then
    return nil, "stale waitpoint"
  end
  local row = M.get(t)
  if bog.events then pcall(bog.events.emit, "waitpoint:resolved", { token = t, kind = row.kind,
    thread_id = row.thread_id, resolved_by = row.resolved_by }) end
  return row
end

-- The settled row's answer goes to exactly one wait().
local function consume(c, t)
  local r = c:run("UPDATE waitpoints SET state='consumed' WHERE token=? AND state IN ('resolved','expired')", { t })
  if not (type(r) == "table" and r.changes == 1) then return nil end
  local row = M.get(t)
  if row.thread_id then
    local _, now = thread_status(row.thread_id)
    if now == "waiting" then set_thread_status(row.thread_id, row.prev_status or "running") end
  end
  return row
end

-- wait(token) -> resolution, row | nil, why
-- Returns at once if the answer is already in; otherwise parks this coroutine
-- (yielding "waitpoint" to the scheduler, which resumes it on its next pass)
-- until it is answered or expires. After a restart this is how work resumes:
-- call wait() with the token it saved.
function M.wait(t)
  local c = db()
  while true do
    expire_due(c)
    local raw = get_raw(c, t)
    if not raw or raw.state == "consumed" then return nil, "stale waitpoint" end
    if raw.state ~= "waiting" then
      local row = consume(c, t)
      if not row then return nil, "stale waitpoint" end
      return row.resolution, row
    end
    if not coroutine.isyieldable() then return nil, "waiting" end
    coroutine.yield("waitpoint", t)
  end
end

-- suspend{kind, thread_id?, payload?, expires_in?} -> resolution, row
function M.suspend(o)
  local t, row = M.create(o)
  if not t then return nil, row end
  if o and o.on_token then o.on_token(t, row) end
  return M.wait(t)
end

-- list{thread_id?, kind?, state?} -> rows (waiting by default), oldest first
function M.list(f)
  f = f or {}
  local c = db()
  expire_due(c)
  local sql, args = "SELECT * FROM waitpoints WHERE state=?", { f.state or "waiting" }
  if f.thread_id then sql = sql .. " AND thread_id=?"; args[#args + 1] = tostring(f.thread_id) end
  if f.kind then sql = sql .. " AND kind=?"; args[#args + 1] = f.kind end
  local out = {}
  for _, row in ipairs(c:query(sql .. " ORDER BY created, token", args)) do out[#out + 1] = decode(row) end
  return out
end

-- ---- serve wiring ----------------------------------------------------------------
local function respond(status, body)
  return status, json.encode(body), { content_type = "application/json" }
end

local timer
function M.install(C)
  C.route("GET", "/waitpoints", function(req)
    local q = C.parse_query(req.query)
    local rows = M.list({ thread_id = q.thread ~= "" and q.thread or nil, kind = q.kind ~= "" and q.kind or nil })
    local items = {}
    for _, row in ipairs(rows) do if row.kind ~= "approval" then items[#items + 1] = row end end
    return respond(200, { waitpoints = #items == 0 and json.array or items })
  end, "every pending waitpoint (ci, review, timer, external); ?thread= ?kind=")
  C.route("POST", "/waitpoints/([^/]+)", function(req, raw)
    local t = tostring(raw):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    local b = {}
    if req.body and req.body ~= "" then
      local okj, v = pcall(json.decode, req.body)
      if not okj or type(v) ~= "table" then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
      b = v
    end
    local row = M.get(t)
    if row and row.kind == "approval" then
      return respond(400, { error = "an approval is answered through /approvals", code = "bad_request" })
    end
    local actor = req.token_id and ("token:" .. tostring(req.token_id)) or ("serve:" .. tostring(req.scope or "owner"))
    local res, why = M.resolve(t, b.resolution == nil and {} or b.resolution, actor)
    if not res then return respond(409, { error = why, code = "stale_waitpoint" }) end
    return respond(200, res)
  end, "answer a pending waitpoint: {resolution: {...}}; 409 stale_waitpoint when it is no longer waiting")
  -- Deadlines pass while nobody asks: sweep them so a parked waiter and the
  -- list see the expiry promptly.
  local okuv, uv = pcall(require, "uv")
  if okuv and uv.new_timer and not timer then
    timer = uv.new_timer()
    timer:start(M.SWEEP_S * 1000, M.SWEEP_S * 1000, function() pcall(M.expire_due) end)
    if timer.unref then timer:unref() end
  end
end

return M
