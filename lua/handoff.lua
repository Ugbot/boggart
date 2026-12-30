-- handoff.lua -- passing a piece of work from one principal to another
-- (BTEAM-20).
--
-- A handoff is a row that says "this is yours now, if you take it": who it is
-- from, who it is for (a principal, or nobody in particular), what it is, and
-- what it points at (a thread, a session, a branch). The addressee accepts it
-- or declines it with a reason; nobody else can. One that nobody answers
-- expires after its TTL, so an inbox never fills with offers whose moment has
-- passed. The open handoffs addressed to someone are their inbox: listed in
-- /sessions and GET /sessions, badged on the thread they point at, and put in
-- front of the model at the start of a turn (the prompt frame).
--
-- States: open -> accepted | declined | expired. Every change from `open` is
-- one UPDATE guarded on the state, so of two answers exactly one lands.
--
-- Between machines a handoff travels as a moot artifact (kind "handoff",
-- lua/moot.lua) in a team folder: create{team=T} writes its first version
-- there, and the answer is a new version written by whoever answered. The
-- file/git binding or a hub sync (lua/teamhub.lua) carries the files; this
-- module reads them back into its table (import). The table stays the truth
-- for this machine: a version may open a handoff, or move an open one to
-- accepted/declined, and only when its author is someone allowed to do that
-- here. Expiry is not published; every machine applies the same deadline.
local M = {}
local json = require("json")

M.DEFAULT_TTL_S = 7 * 24 * 3600
M.MAX_TTL_S = 90 * 24 * 3600
M.LIMITS = { title = 200, body = 16000, inbox_frame = 5 }
M.now = os.time

local ready = setmetatable({}, { __mode = "k" })
local expire_due
local function db()
  if not bog.db and bog.store and bog.store.open then bog.store.open() end
  local c = bog.db
  if not c then error("handoff: no store", 0) end
  if not ready[c] then
    assert(c:exec([[
CREATE TABLE IF NOT EXISTS handoffs (
  id TEXT PRIMARY KEY,
  from_principal TEXT NOT NULL,
  to_principal TEXT,              -- NULL: anyone may take it
  title TEXT NOT NULL,
  body TEXT,
  thread_id TEXT,
  session_id INTEGER,
  refs TEXT,                      -- JSON object: branch, paths, links ...
  state TEXT NOT NULL,            -- open|accepted|declined|expired
  created INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  decided_by TEXT,
  decided_at INTEGER,
  reason TEXT
);
CREATE INDEX IF NOT EXISTS handoffs_inbox ON handoffs(state, to_principal);
CREATE INDEX IF NOT EXISTS handoffs_thread ON handoffs(thread_id, state);
]]))
    -- the team folder it travels in; NULL stays on this machine
    local has_team = false
    for _, r in ipairs(c:query("PRAGMA table_info(handoffs)")) do if r.name == "team" then has_team = true end end
    if not has_team then assert(c:exec("ALTER TABLE handoffs ADD COLUMN team TEXT")) end
    ready[c] = true
    expire_due(c)
  end
  return c
end

local function decode(row)
  if not row then return nil end
  local out = {}
  for k, v in pairs(row) do out[k] = v end
  if type(out.refs) == "string" then
    local ok, v = pcall(json.decode, out.refs)
    out.refs = ok and type(v) == "table" and v or nil
  end
  return out
end

local function get_raw(c, id) return c:query("SELECT * FROM handoffs WHERE id=?", { id })[1] end
local import_due
function M.get(id)
  local c = db()
  import_due()
  expire_due(c)
  return decode(get_raw(c, tostring(id or "")))
end

local function emit(name, row)
  if bog.events then
    pcall(bog.events.emit, name, { id = row.id, from = row.from_principal, to = row.to_principal,
      title = row.title, thread_id = row.thread_id, state = row.state, decided_by = row.decided_by })
  end
end

expire_due = function(c)
  local due = c:query("SELECT id FROM handoffs WHERE state='open' AND expires_at<=?", { M.now() })
  local n = 0
  for _, row in ipairs(due) do
    local r = c:run("UPDATE handoffs SET state='expired', decided_at=? WHERE id=? AND state='open'",
      { M.now(), row.id })
    if type(r) == "table" and r.changes == 1 then
      n = n + 1
      emit("handoff:expired", decode(get_raw(c, row.id)))
    end
  end
  return n
end
function M.expire_due() return expire_due(db()) end

local function new_id()
  local ok, bytes = pcall(function() return require("uv").random(8) end)
  if not ok or type(bytes) ~= "string" then error("handoff: no random source", 0) end
  return "ho_" .. bytes:gsub(".", function(ch) return string.format("%02x", ch:byte()) end)
end

local function P() return require("principals") end
local function who(actor) return actor and P().normalize(actor) or P().acting() end

-- ---- travel: a handoff as a moot artifact -----------------------------------------

-- The version body: what another machine needs to hold the same row. The
-- session id is this machine's and does not travel.
local function wire(row)
  return { sender = row.from_principal, title = row.title, body = row.body, thread_id = row.thread_id,
           refs = row.refs, created = row.created, expires_at = row.expires_at, state = row.state,
           decided_by = row.decided_by, decided_at = row.decided_at, reason = row.reason }
end

-- publish(row, author) -> art | nil, why: write row's current state as a new
-- version in its team folder, as `author` (the sender, or who answered).
local function publish(row, author)
  return require("moot").write({ kind = "handoff", id = row.id, to = row.to_principal or "*",
    scope = row.team, body = wire(row) }, { principal = author })
end

-- create{to?, title, body?, thread_id?, session_id?, refs?, ttl_s?, from?, team?}
--   -> row | nil, why
-- `to` is a principal id ("human:ana", "agent:reviewer"; a bare name is a
-- human); nil leaves it for anyone. `from` defaults to whoever is acting.
-- `team` publishes it in that team's folder, so it reaches the team's
-- members by git or a hub sync; the sender has to be in that team.
function M.create(o)
  o = o or {}
  if type(o.title) ~= "string" or not o.title:match("%S") then return nil, "a handoff needs a title" end
  if #o.title > M.LIMITS.title then return nil, "title is longer than " .. M.LIMITS.title .. " bytes" end
  if o.body ~= nil and type(o.body) ~= "string" then return nil, "body must be a string" end
  if o.body and #o.body > M.LIMITS.body then return nil, "body is longer than " .. M.LIMITS.body .. " bytes" end
  if o.refs ~= nil and type(o.refs) ~= "table" then return nil, "refs must be an object" end
  local to
  if o.to ~= nil and o.to ~= "" then
    to = P().normalize(o.to)
    if not to then return nil, "unknown principal: " .. tostring(o.to) end
    local barred = P().refused(to)
    if barred then return nil, barred .. ": it cannot take a handoff" end
  end
  local ttl = o.ttl_s == nil and M.DEFAULT_TTL_S or tonumber(o.ttl_s)
  if not ttl or ttl ~= ttl or ttl <= 0 or ttl > M.MAX_TTL_S then
    return nil, "ttl_s must be a positive number of seconds, at most " .. M.MAX_TTL_S
  end
  local from = who(o.from)
  if not from then return nil, "no principal to hand off from" end
  if P().refused(from) then return nil, P().refused(from) end
  if to and to == from then return nil, "a handoff to yourself is a note, not a handoff" end
  local team
  if o.team ~= nil and o.team ~= "" then
    local A = require("access")
    team = tostring(o.team)
    if not A.valid_team(team) then return nil, "not a team name: " .. team end
    local mine = false
    for _, t in ipairs(A.teams(from)) do if t == team then mine = true end end
    if not mine then return nil, from .. " is not in team " .. team end
  end
  local c = db()
  local id, now = new_id(), M.now()
  local sid = math.tointeger(tonumber(o.session_id))
  -- '' and -1 stand in for NULL: a nil would end the parameter list early
  assert(c:run("INSERT INTO handoffs(id,from_principal,to_principal,title,body,thread_id,session_id,refs,"
    .. "state,created,expires_at,team) VALUES(?,?,NULLIF(?,''),?,NULLIF(?,''),NULLIF(?,''),NULLIF(?,-1),?,'open',?,?,"
    .. "NULLIF(?,''))",
    { id, from, to or "", o.title, o.body or "", o.thread_id and tostring(o.thread_id) or "", sid or -1,
      json.encode(o.refs or {}), now, math.ceil(now + ttl), team or "" }))
  local row = decode(get_raw(c, id))
  if team then
    local art, werr = publish(row, from)
    if not art then
      -- a team handoff that cannot reach the team is not made at all
      c:run("DELETE FROM handoffs WHERE id=?", { id })
      return nil, "cannot publish to team " .. team .. ": " .. tostring(werr)
    end
  end
  emit("handoff:new", row)
  return row
end

-- Only the addressee answers; one addressed to nobody is anyone's to answer.
local function decide(id, state, actor, reason)
  local c = db()
  import_due()
  expire_due(c)
  local raw = get_raw(c, tostring(id or ""))
  if not raw then return nil, "no such handoff: " .. tostring(id), "not_found" end
  local by = who(actor)
  if P().refused(by) then return nil, P().refused(by), "forbidden" end
  if raw.state ~= "open" then return nil, "handoff " .. raw.id .. " is " .. raw.state, "stale" end
  if state == "accepted" and raw.from_principal == by then
    return nil, "handoff " .. raw.id .. " is your own: it waits for someone else to take it", "forbidden"
  end
  if raw.to_principal and raw.to_principal ~= by then
    return nil, "handoff " .. raw.id .. " is addressed to " .. raw.to_principal .. ", not " .. tostring(by), "forbidden"
  end
  local r = c:run("UPDATE handoffs SET state=?, decided_by=?, decided_at=?, reason=NULLIF(?,'') "
    .. "WHERE id=? AND state='open'", { state, by, M.now(), reason or "", raw.id })
  if not (type(r) == "table" and r.changes == 1) then
    return nil, "handoff " .. raw.id .. " was answered first by someone else", "stale"
  end
  local row = decode(get_raw(c, raw.id))
  emit("handoff:" .. state, row)
  if row.team then
    -- The answer stands here either way; a failed write is reported so the
    -- caller knows the sender will not hear of it until it is retried.
    local art, werr = publish(row, by)
    if not art then row.travel_error = tostring(werr) end
  end
  return row
end

-- authorised(state, author, sender, to, decided_by) -> bool: may a version
-- written by `author` say this? The same rule decide() applies locally.
local function authorised(state, author, sender, to, decided_by)
  if state == "open" then return author == sender end
  if state ~= "accepted" and state ~= "declined" then return false end
  if decided_by ~= author then return false end
  if to then return author == to end
  return not (state == "accepted" and author == sender)
end

local import_seen = setmetatable({}, { __mode = "k" })

-- import(opts?) -> { added, answered, ignored = {{id, error}} }: read the
-- handoff artifacts the local principal may see from the team binding
-- (opts.root, else moot's root) into the table. A version opens a handoff
-- this machine has not seen, or answers one that is open here; anything
-- else (a stale version, an answer by someone it was not for, a handoff that
-- claims a sender who did not write it) is ignored and reported.
function M.import(opts)
  opts = opts or {}
  local moot = require("moot")
  local c = db()
  local merged = moot.all(opts)
  import_seen[merged] = true
  local res = { added = 0, answered = 0, ignored = {} }
  local function skip(id, why) res.ignored[#res.ignored + 1] = { id = id, error = why } end
  local me = P().local_id()
  for _, m in ipairs(moot.read({ root = opts.root, kind = "handoff", principal = me })) do
    local b = type(m.body) == "table" and m.body or {}
    local sender = type(b.sender) == "string" and P().normalize(b.sender) or nil
    local to = m.to ~= "*" and m.to or nil
    local state = b.state
    local raw = get_raw(c, m.id)
    if not tostring(m.id):match("^ho_%x+$") then skip(m.id, "not a handoff id")
    elseif not raw then
      local exp = tonumber(b.expires_at)
      if not sender then skip(m.id, "no sender")
      elseif type(b.title) ~= "string" or b.title == "" or #b.title > M.LIMITS.title then skip(m.id, "bad title")
      elseif b.body ~= nil and (type(b.body) ~= "string" or #b.body > M.LIMITS.body) then skip(m.id, "bad body")
      elseif not exp then skip(m.id, "no deadline")
      elseif not authorised(state, m.from, sender, to, b.decided_by) then
        skip(m.id, tostring(m.from) .. " may not make it " .. tostring(state))
      else
        local decided = state ~= "open"
        c:run("INSERT OR IGNORE INTO handoffs(id,from_principal,to_principal,title,body,thread_id,refs,state,created,"
          .. "expires_at,decided_by,decided_at,reason,team) VALUES(?,?,NULLIF(?,''),?,NULLIF(?,''),NULLIF(?,''),?,?,?,?,"
          .. "NULLIF(?,''),NULLIF(?,-1),NULLIF(?,''),NULLIF(?,''))",
          { m.id, sender, to or "", b.title, b.body or "", type(b.thread_id) == "string" and b.thread_id or "",
            json.encode(type(b.refs) == "table" and b.refs or {}), state,
            math.tointeger(tonumber(b.created)) or M.now(), math.ceil(exp),
            decided and b.decided_by or "", decided and (math.tointeger(tonumber(b.decided_at)) or M.now()) or -1,
            decided and type(b.reason) == "string" and b.reason or "", m.teams[1] or "" })
        res.added = res.added + 1
        emit(decided and ("handoff:" .. state) or "handoff:new", decode(get_raw(c, m.id)))
      end
    elseif state == "open" or state == raw.state then
      -- nothing new: the version this machine already holds, or one behind it
    elseif raw.state ~= "open" then
      skip(m.id, "already " .. raw.state .. " here")
    elseif not authorised(state, m.from, raw.from_principal, raw.to_principal, b.decided_by) then
      skip(m.id, tostring(m.from) .. " may not make it " .. tostring(state))
    else
      local r = c:run("UPDATE handoffs SET state=?, decided_by=?, decided_at=?, reason=NULLIF(?,'') "
        .. "WHERE id=? AND state='open'", { state, m.from, math.tointeger(tonumber(b.decided_at)) or M.now(),
          type(b.reason) == "string" and b.reason or "", m.id })
      if type(r) == "table" and r.changes == 1 then
        res.answered = res.answered + 1
        emit("handoff:" .. state, decode(get_raw(c, m.id)))
      end
    end
  end
  return res
end

-- Before a read: import what the binding holds, unless it is the same read
-- (moot caches one for a moment) as last time. Never raises: a broken team
-- folder must not take the inbox down with it.
import_due = function()
  pcall(function()
    local merged = require("moot").all()
    if not import_seen[merged] then M.import() end
  end)
end

-- accept(id, actor?, note?) -> row | nil, why, code
function M.accept(id, actor, note) return decide(id, "accepted", actor, note) end
-- decline(id, actor?, reason) -> row | nil, why, code. The reason is
-- required: the sender has to decide what happens to the work next.
function M.decline(id, actor, reason)
  if type(reason) ~= "string" or not reason:match("%S") then return nil, "a decline needs a reason", "bad_request" end
  return decide(id, "declined", actor, reason)
end

-- inbox(principal?) -> open handoffs for that principal (default: whoever is
-- acting), the ones addressed to them first, oldest first within each.
function M.inbox(principal)
  local c = db()
  import_due()
  expire_due(c)
  local p = who(principal)
  local out = {}
  for _, row in ipairs(c:query("SELECT * FROM handoffs WHERE state='open' AND "
    .. "(to_principal=? OR (to_principal IS NULL AND from_principal<>?)) "
    .. "ORDER BY (to_principal IS NULL), created, id", { p, p })) do
    out[#out + 1] = decode(row)
  end
  return out
end

-- list{state?, to?, from?, thread_id?, limit?} -> rows, newest first.
-- state "all" lists every state.
function M.list(f)
  f = f or {}
  local c = db()
  import_due()
  expire_due(c)
  local where, args = {}, {}
  if f.state ~= "all" then where[#where + 1] = "state=?"; args[#args + 1] = f.state or "open" end
  if f.to then where[#where + 1] = "to_principal=?"; args[#args + 1] = P().normalize(f.to) or "" end
  if f.from then where[#where + 1] = "from_principal=?"; args[#args + 1] = P().normalize(f.from) or "" end
  if f.thread_id then where[#where + 1] = "thread_id=?"; args[#args + 1] = tostring(f.thread_id) end
  local sql = "SELECT * FROM handoffs" .. (#where > 0 and (" WHERE " .. table.concat(where, " AND ")) or "")
    .. " ORDER BY created DESC, id DESC LIMIT ?"
  args[#args + 1] = math.tointeger(tonumber(f.limit)) or 100
  local out = {}
  for _, row in ipairs(c:query(sql, args)) do out[#out + 1] = decode(row) end
  return out
end

-- open_for_thread(thread_id) -> how many open handoffs point at a thread.
-- Never raises: it decorates a thread view, which must not fail over it.
function M.open_for_thread(thread_id)
  local ok, n = pcall(function()
    local c = db()
    local row = c:query("SELECT COUNT(*) AS n FROM handoffs WHERE thread_id=? AND state='open' AND expires_at>?",
      { tostring(thread_id), M.now() })[1]
    return row and row.n or 0
  end)
  return ok and math.tointeger(n) or 0
end

-- ---- text -----------------------------------------------------------------------
local function one_line(s) return (tostring(s or ""):gsub("[%c]+", " ")) end
local function left(row)
  local s = row.expires_at - M.now()
  if s >= 86400 then return math.floor(s / 86400) .. "d" end
  if s >= 3600 then return math.floor(s / 3600) .. "h" end
  return math.max(0, math.floor(s / 60)) .. "m"
end

function M.line(row)
  local at = row.thread_id and (" thread " .. row.thread_id) or row.session_id and (" session " .. row.session_id) or ""
  return string.format("%s  from %s%s  %s%s  (%s left)", row.id, row.from_principal,
    row.to_principal and "" or " (to anyone)", one_line(row.title), at, left(row))
end

function M.inbox_text(principal)
  local rows = M.inbox(principal)
  if #rows == 0 then return "(no open handoffs)" end
  local out = {}
  for _, row in ipairs(rows) do out[#out + 1] = M.line(row) end
  return table.concat(out, "\n")
end

-- The startup packet: what is waiting for the acting principal, put in the
-- prompt frame so an agent starting work sees it without being told to look.
-- nil when nothing is waiting, so an empty inbox costs no prompt bytes.
function M.frame()
  -- never the reason a store is opened
  if not bog.db then return nil end
  local ok, rows = pcall(M.inbox)
  if not ok or #rows == 0 then return nil end
  local lines = { "# Handoffs waiting for you" }
  for i, row in ipairs(rows) do
    if i > M.LIMITS.inbox_frame then
      lines[#lines + 1] = "- ... and " .. (#rows - M.LIMITS.inbox_frame) .. " more (handoff inbox)"
      break
    end
    lines[#lines + 1] = "- " .. M.line(row)
  end
  lines[#lines + 1] = "Accept one with the handoff tool before starting on it, or decline it with a "
    .. "reason; do not start on one you have not accepted."
  return table.concat(lines, "\n")
end

-- ---- the tool the model is offered ---------------------------------------------------
M.tools = {
  handoff = {
    effect = "record",
    description = "Hand work to another principal (a person, human:<name>, or an agent, "
      .. "agent:<name>), or answer one handed to you. action: create (to?, title, body?, "
      .. "thread_id?, ttl_s?, team?), accept (id, note?), decline (id, reason), inbox, show (id). "
      .. "With team, it reaches that team's members on other machines. "
      .. "Open handoffs expire after their TTL (default 7 days).",
    input_schema = { type = "object",
      properties = {
        action = { type = "string", description = "create | accept | decline | inbox | show" },
        id = { type = "string" },
        to = { type = "string", description = "principal id; omit for anyone" },
        title = { type = "string" },
        body = { type = "string", description = "what is done, what is left, where to start" },
        thread_id = { type = "string" },
        ttl_s = { type = "number" },
        team = { type = "string", description = "a team of yours to publish it to, for other machines" },
        note = { type = "string" },
        reason = { type = "string" },
      }, required = { "action" } },
    run = function(a)
      a = type(a) == "table" and a or {}
      local act = a.action
      if act == "inbox" then return M.inbox_text() end
      if act == "decline" and (type(a.reason) ~= "string" or not a.reason:match("%S")) then
        return "Tool error: [validation_error] decline needs a reason"
      end
      if act == "show" then
        local row = M.get(a.id)
        return row and json.encode(row) or ("Tool error: [not_found] no such handoff: " .. tostring(a.id))
      end
      local row, why
      if act == "create" then
        local sid = bog.active_session and bog.active_session() and bog.active_session().id
        row, why = M.create({ to = a.to, title = a.title, body = a.body, thread_id = a.thread_id,
          session_id = sid, ttl_s = a.ttl_s, team = a.team })
      elseif act == "accept" then row, why = M.accept(a.id, nil, a.note)
      elseif act == "decline" then row, why = M.decline(a.id, nil, a.reason)
      else
        return "Tool error: [validation_error] action must be create, accept, decline, inbox or show"
      end
      if not row then return "Tool error: " .. tostring(why) end
      return json.encode(row)
    end,
  },
}

-- ---- /handoff ------------------------------------------------------------------------
-- /handoff                         the inbox
-- /handoff accept <id> [note]
-- /handoff decline <id> <reason>
-- /handoff to <principal|*> <title>
function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if rest == "" or rest == "inbox" then return M.inbox_text() end
  local verb, id, more = rest:match("^(%S+)%s+(%S+)%s*(.*)$")
  if verb == "accept" or verb == "decline" then
    if verb == "decline" and more == "" then return "usage: /handoff decline <id> <reason>" end
    local row, why = M[verb](id, nil, more)
    if not row then return "handoff: " .. tostring(why) end
    return verb .. "ed " .. row.id .. ": " .. one_line(row.title)
      .. (row.thread_id and ("  (thread " .. row.thread_id .. ")") or "")
  elseif verb == "to" and more ~= "" then
    local sid = bog.active_session and bog.active_session() and bog.active_session().id
    local row, why = M.create({ to = id ~= "*" and id or nil, title = more, session_id = sid })
    if not row then return "handoff: " .. tostring(why) end
    return "handed off " .. row.id .. " to " .. (row.to_principal or "anyone")
  end
  return "usage: /handoff [inbox | accept <id> [note] | decline <id> <reason> | to <principal|*> <title>]"
end

local function arr(t) return #t == 0 and json.array or t end

-- ---- boggart team handoff -------------------------------------------------------------
M.USAGE = [[
usage: boggart team handoff [inbox] [--json]
       boggart team handoff to PRINCIPAL|'*' TITLE... [--team TEAM] [--body TEXT] [--ttl S]
       boggart team handoff accept ID [NOTE...]
       boggart team handoff decline ID REASON...
       boggart team handoff list [--json]
       boggart team handoff show ID

  With --team the handoff is written to .boggart/team/TEAM/handoff/, so it
  reaches the team's members by git or `boggart team sync`; their answer
  comes back the same way.]]

function M.cli(rest, flags)
  flags = flags or {}
  local verb = rest[1] or "inbox"
  local function words(from) return table.concat(rest, " ", from) end
  local function out(row, text)
    if flags.json then return json.encode(row), 0 end
    return text .. (row.travel_error and ("\n(not published: " .. row.travel_error .. ")") or ""), 0
  end
  if verb == "inbox" or verb == "list" then
    local rows = verb == "inbox" and M.inbox() or M.list({ state = "all" })
    if flags.json then return json.encode(arr(rows)), 0 end
    if #rows == 0 then return "(no open handoffs)", 0 end
    local lines = {}
    for _, row in ipairs(rows) do
      lines[#lines + 1] = verb == "list" and (row.state .. "  " .. M.line(row)) or M.line(row)
    end
    return table.concat(lines, "\n"), 0
  elseif verb == "show" and rest[2] then
    local row = M.get(rest[2])
    if not row then return "handoff: no such handoff: " .. rest[2], 1 end
    return json.encode(row), 0
  elseif verb == "to" and rest[2] and rest[3] then
    local row, why = M.create({ to = rest[2] ~= "*" and rest[2] or nil, title = words(3), body = flags.body,
      ttl_s = flags.ttl, team = flags.team })
    if not row then return "handoff: " .. tostring(why), 1 end
    return out(row, "handed off " .. row.id .. " to " .. (row.to_principal or "anyone")
      .. (row.team and (" via team " .. row.team) or ""))
  elseif (verb == "accept" or verb == "decline") and rest[2] then
    if verb == "decline" and not rest[3] then return M.USAGE, 2 end
    local row, why = M[verb](rest[2], nil, words(3))
    if not row then return "handoff: " .. tostring(why), 1 end
    return out(row, verb .. "ed " .. row.id .. ": " .. one_line(row.title))
  end
  return M.USAGE, 2
end

-- ---- serve wiring ----------------------------------------------------------------
local function respond(status, body)
  return status, json.encode(body), { content_type = "application/json" }
end

-- The principal an HTTP caller acts as: the one bound to its token on the
-- `token` surface, else the serve's own principal (the owner's).
function M.http_actor(req)
  local p = req.token_id and P().resolve("token", req.token_id)
  return p or P().local_id()
end

function M.install(C)
  local function body_of(req)
    if not req.body or req.body == "" then return {} end
    local okj, v = pcall(json.decode, req.body)
    if not okj or type(v) ~= "table" then return nil end
    return v
  end
  local function unescape(s) return (tostring(s):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end
  C.route("GET", "/handoffs", function(req)
    local q = C.parse_query(req.query)
    local function opt(k) return q[k] ~= nil and q[k] ~= "" and q[k] or nil end
    if opt("inbox") then
      return respond(200, { handoffs = arr(M.inbox(M.http_actor(req))) })
    end
    return respond(200, { handoffs = arr(M.list({ state = opt("state"), to = opt("to"), from = opt("from"),
      thread_id = opt("thread"), limit = opt("limit") })) })
  end, "handoffs: open ones by default; ?state=open|accepted|declined|expired|all ?to= ?from= ?thread= "
    .. "?inbox=1 (the caller's own inbox)")
  C.route("POST", "/handoffs", function(req)
    local b = body_of(req)
    if not b then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
    local row, why = M.create({ to = b.to, title = b.title, body = b.body, thread_id = b.thread_id,
      session_id = b.session_id, refs = b.refs, ttl_s = b.ttl_s, team = b.team, from = M.http_actor(req) })
    if not row then return respond(400, { error = why, code = "bad_request" }) end
    return respond(201, row)
  end, "hand work to a principal: {to?, title, body?, thread_id?, session_id?, refs?, ttl_s?, team?}")
  local function answer(verb)
    return function(req, raw)
      local b = body_of(req)
      if not b then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
      local row, why, code = M[verb](unescape(raw), M.http_actor(req), b.reason or b.note)
      if not row then
        local status = code == "not_found" and 404 or code == "forbidden" and 403
          or code == "bad_request" and 400 or 409
        return respond(status, { error = why, code = code or "stale" })
      end
      return respond(200, row)
    end
  end
  C.route("POST", "/handoffs/([^/]+)/accept", answer("accept"),
    "accept a handoff addressed to the caller: {note?}; 409 once it is answered or expired")
  C.route("POST", "/handoffs/([^/]+)/decline", answer("decline"),
    "decline a handoff addressed to the caller: {reason}; 409 once it is answered or expired")
end

return M
