-- principals.lua -- who did it: the people and agents that act through boggart,
-- the identities each surface knows them by, and which human answers for which
-- agent (BTEAM-7, BTEAM-8, BTEAM-10).
--
-- A principal id carries its kind: "human:ana", "agent:reviewer". Rows live in
-- the store (principals, surface_bindings, sponsorships in lua/store.lua);
-- sessions, memory and records carry the id of the principal behind them.
--
-- Resolution of "who is acting now", most specific first:
--   1. the swarm actor running this turn (bog.current_agent, a session id):
--      that session's principal;
--   2. the one a request or a code-mode run came from: the principal bound to
--      the token it was made with (principals.with, invoke.turn);
--   3. the active session's principal;
--   4. the local principal: BOGGART_PRINCIPAL, else the setting
--      config.principal, else the OS user (bound on the `local` surface).
-- Without an open store the id is still answered, just not recorded.
local M = {}

M.KINDS = { human = true, agent = true }
M.AGENT_EMAIL_DOMAIN = "agents.boggart.invalid"
M.SETTING = "config.principal"

local function db() return bog and bog.db end
local function now() return os.time() end

-- One id segment: lower case, no spaces or separators an id or a trailer
-- could be confused by. A name that slugs to nothing is refused by callers.
function M.slug(s)
  local out = tostring(s or ""):lower():gsub("[^%w._-]+", "-"):gsub("^-+", ""):gsub("-+$", "")
  return out
end

-- "ana" -> "human:ana"; "agent:x" stays; nil for anything malformed.
function M.normalize(id, default_kind)
  if type(id) ~= "string" then return nil end
  local kind, rest = id:match("^(%a+):(.+)$")
  if kind and M.KINDS[kind] then
    local s = M.slug(rest)
    return s ~= "" and (kind .. ":" .. s) or nil
  end
  local s = M.slug(id)
  if s == "" then return nil end
  return (default_kind or "human") .. ":" .. s
end

function M.kind_of(id)
  return type(id) == "string" and id:match("^(%a+):") or nil
end

-- put{id, kind?, name?, email?} -> row. Fields left nil keep what is stored.
function M.put(p)
  local id = M.normalize(p.id, p.kind)
  if not id then return nil, "a principal needs an id" end
  local kind = M.kind_of(id)
  local c = db()
  if not c then return { id = id, kind = kind, name = p.name, email = p.email } end
  -- '' stands in for "leave as is": a nil would end the parameter list early
  c:run("INSERT INTO principals(id,kind,name,email,created,updated) VALUES(?,?,NULLIF(?,''),NULLIF(?,''),?,?) "
    .. "ON CONFLICT(id) DO UPDATE SET name=COALESCE(NULLIF(excluded.name,''),name), "
    .. "email=COALESCE(NULLIF(excluded.email,''),email), updated=excluded.updated",
    { id, kind, p.name or "", p.email or "", now(), now() })
  return M.get(id)
end

function M.get(id)
  local c = db()
  id = M.normalize(id)
  if not (c and id) then return nil end
  return c:query("SELECT id,kind,name,email,created,updated,suspended_at,expires_at FROM principals WHERE id=?", { id })[1]
end

function M.list(kind)
  local c = db()
  if not c then return {} end
  if kind then
    return c:query("SELECT id,kind,name,email,created,updated,suspended_at,expires_at FROM principals WHERE kind=? ORDER BY id", { kind })
  end
  return c:query("SELECT id,kind,name,email,created,updated,suspended_at,expires_at FROM principals ORDER BY id")
end

-- ---- standing (BBONE-150) --------------------------------------------------------
-- A principal may act until it is suspended or its time is up. refused() is
-- the one question; docs/team.md#suspend-and-expiry lists who asks it.

-- refused(id) -> nil | why. A principal nobody recorded is not refused; one
-- whose row cannot be read is.
function M.refused(id)
  local c = db()
  id = M.normalize(id)
  if not (c and id) then return nil end
  local ok, row = pcall(function()
    return c:query("SELECT suspended_at,expires_at FROM principals WHERE id=?", { id })[1] or false
  end)
  if not ok then return id .. " cannot be checked: the store did not answer" end
  if not row then return nil end
  if row.suspended_at then return id .. " is suspended" end
  if row.expires_at and row.expires_at <= now() then
    return id .. " expired at " .. os.date("!%Y-%m-%dT%H:%M:%SZ", row.expires_at)
  end
  return nil
end

-- Is there anyone refused() could refuse, now or later?
function M.any_refusable()
  local c = db()
  if not c then return false end
  local ok, any = pcall(function()
    return c:query("SELECT 1 AS n FROM principals WHERE suspended_at IS NOT NULL OR expires_at IS NOT NULL LIMIT 1")[1] or false
  end)
  return not ok or any ~= false
end

-- barred() -> nil | why the one acting now is refused. Asked at every call, so
-- a store where nobody is suspended or expires answers with one small query.
function M.barred()
  if not M.any_refusable() then return nil end
  return M.refused(M.acting())
end

-- This machine's person cannot be shut out of it here: whoever could undo that
-- would be the one shut out.
local function standing(id, set, value)
  local c = db()
  local pid = M.normalize(id)
  if not c then return nil, "store not open" end
  if not pid then return nil, "not a principal id" end
  if not M.get(pid) then return nil, "no principal " .. pid end
  if value and pid == M.local_id() then return nil, pid .. " is this machine's own principal" end
  c:run("UPDATE principals SET " .. set .. "=NULLIF(?,0), updated=? WHERE id=?", { value or 0, now(), pid })
  return M.get(pid)
end

-- suspend(id) / resume(id) -> row | nil, why. At once, everywhere, until resumed.
function M.suspend(id) return standing(id, "suspended_at", now()) end
function M.resume(id) return standing(id, "suspended_at", nil) end
-- expire(id, at) -> row | nil, why. `at` in epoch seconds; nil: no end.
function M.expire(id, at)
  at = at and math.tointeger(tonumber(at))
  if at and at < 1 then return nil, "not a time" end
  return standing(id, "expires_at", at)
end

-- ---- surface bindings ----------------------------------------------------------
-- bind(surface, external_id, principal_id): this surface's identity is that
-- principal from now on. Rebinding moves it; one identity, one principal.
function M.bind(surface, external_id, principal_id)
  local c = db()
  local pid = M.normalize(principal_id)
  if type(surface) ~= "string" or surface == "" or external_id == nil or tostring(external_id) == "" then
    return nil, "a binding needs a surface and an external id"
  end
  if not pid then return nil, "a binding needs a principal" end
  if not c then return nil, "store not open" end
  if not M.get(pid) then M.put({ id = pid }) end
  c:run("INSERT INTO surface_bindings(surface,external_id,principal_id,created) VALUES(?,?,?,?) "
    .. "ON CONFLICT(surface,external_id) DO UPDATE SET principal_id=excluded.principal_id",
    { surface, tostring(external_id), pid, now() })
  return pid
end

function M.unbind(surface, external_id)
  local c = db()
  if not c then return false end
  local r = c:run("DELETE FROM surface_bindings WHERE surface=? AND external_id=?",
    { surface, tostring(external_id) })
  return type(r) == "table" and (r.changes or 0) > 0
end

-- resolve(surface, external_id) -> principal id | nil
function M.resolve(surface, external_id)
  local c = db()
  if not c or external_id == nil then return nil end
  local row = c:query("SELECT principal_id FROM surface_bindings WHERE surface=? AND external_id=?",
    { surface, tostring(external_id) })[1]
  return row and row.principal_id or nil
end

function M.bindings(principal_id)
  local c = db()
  if not c then return {} end
  return c:query("SELECT surface,external_id,principal_id,created FROM surface_bindings "
    .. "WHERE principal_id=? ORDER BY surface, external_id", { M.normalize(principal_id) or "" })
end

-- ---- sponsorship -----------------------------------------------------------------
-- sponsor(agent, human): the human answers for the agent. Only a human can
-- sponsor, and only an agent is sponsored.
function M.sponsor(agent_id, sponsor_id)
  local a, s = M.normalize(agent_id, "agent"), M.normalize(sponsor_id)
  if M.kind_of(a) ~= "agent" then return nil, "only an agent has a sponsor" end
  if M.kind_of(s) ~= "human" then return nil, "only a human can sponsor an agent" end
  local c = db()
  if not c then return nil, "store not open" end
  if not M.get(a) then M.put({ id = a }) end
  if not M.get(s) then M.put({ id = s }) end
  c:run("INSERT INTO sponsorships(agent_id,sponsor_id,created) VALUES(?,?,?) "
    .. "ON CONFLICT(agent_id) DO UPDATE SET sponsor_id=excluded.sponsor_id, created=excluded.created",
    { a, s, now() })
  return s
end

function M.sponsor_of(agent_id)
  local c = db()
  local a = M.normalize(agent_id, "agent")
  if not (c and a) then return nil end
  local row = c:query("SELECT sponsor_id FROM sponsorships WHERE agent_id=?", { a })[1]
  return row and row.sponsor_id or nil
end

-- agent(name, sponsor?) -> id. The agent's principal, made on first use and
-- sponsored by `sponsor` (default: the local principal, when that is a human)
-- unless someone already answers for it.
function M.agent(name, sponsor)
  local id = M.normalize(name, "agent")
  if not id or M.kind_of(id) ~= "agent" then return nil, "an agent principal needs a name" end
  if not db() then return id end
  if not M.get(id) then
    M.put({ id = id, name = tostring(name):gsub("^agent:", ""),
            email = id:sub(7) .. "@" .. M.AGENT_EMAIL_DOMAIN })
  end
  if not M.sponsor_of(id) then
    local s = sponsor or M.local_id()
    if M.kind_of(s) == "human" then M.sponsor(id, s) end
  end
  return id
end

-- ---- keys (BBONE-150) ------------------------------------------------------------
-- key(agent, {scope?, ttl_s?, label?}) -> secret, record | nil, why. A key of
-- `boggart serve` that is this agent's: a token of the serve's store
-- (lua/servetokens.lua) bound to it, so what is done with the key is done as the
-- agent, and stops with it. The secret is in this one answer and nowhere else.
M.KEY_SCOPES = { read = true, write = true, team = true }
M.KEY_TTL_MAX = 366 * 24 * 3600
function M.key(agent_id, o)
  o = o or {}
  local id = M.normalize(agent_id, "agent")
  if M.kind_of(id) ~= "agent" then return nil, "a key is an agent's; a person pairs (boggart serve pair) or joins a hub" end
  if not M.get(id) then return nil, "no principal " .. id end
  if M.refused(id) then return nil, M.refused(id) end
  local scope = o.scope or "read"
  if not M.KEY_SCOPES[scope] then return nil, "a key's scope is read, write or team" end
  local ttl = o.ttl_s and math.tointeger(tonumber(o.ttl_s))
  if o.ttl_s and not (ttl and ttl >= 1 and ttl <= M.KEY_TTL_MAX) then return nil, "a key lasts from a second to a year" end
  local secret, rec = require("servetokens").mint(scope, o.label or ("key of " .. id),
    { principal = id, expires_at = ttl and now() + ttl or nil })
  if not secret then return nil, rec end
  M.bind("token", rec.id, id)
  return secret, rec
end

-- ---- who is acting -----------------------------------------------------------------
local function os_user()
  return os.getenv("USER") or os.getenv("USERNAME") or os.getenv("LOGNAME") or "local"
end

local ensured = setmetatable({}, { __mode = "k" })
-- The principal of this process's person: BOGGART_PRINCIPAL, else the
-- setting, else the OS user. Recorded (with its `local` binding) once per
-- store, so a fresh store names its owner without a setup step.
function M.local_id()
  local configured = os.getenv("BOGGART_PRINCIPAL")
  if (configured == nil or configured == "") and bog and bog.store and bog.store.kv_get then
    local ok, v = pcall(bog.store.kv_get, M.SETTING)
    if ok and type(v) == "string" and v ~= "" then configured = v end
  end
  local user = os_user()
  local id = M.normalize(configured ~= nil and configured ~= "" and configured or user) or "human:local"
  local c = db()
  if c and ensured[c] ~= id then
    if not M.get(id) then M.put({ id = id, name = id:match("^%a+:(.+)$") }) end
    -- The OS account is bound only when it is the one acting: an explicit
    -- BOGGART_PRINCIPAL names someone else for this run, not for the account.
    if not configured or configured == "" then
      if not M.resolve("local", user) then M.bind("local", user, id) end
    end
    ensured[c] = id
  end
  return id
end

function M.of_session(sid)
  local c = db()
  local n = math.tointeger(tonumber(sid))
  if not (c and n) then return nil end
  local row = c:query("SELECT principal FROM sessions WHERE id=?", { n })[1]
  return row and row.principal or nil
end

-- with(id, fn, ...) -> fn's results: `id` acts while fn runs, which does not
-- yield. nil id: just fn.
local standin
function M.with(id, fn, ...)
  if not id then return fn(...) end
  local was = standin
  standin = id
  local res = table.pack(pcall(fn, ...))
  standin = was
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end
-- act_as(id): in a state that works for one agent's turn (lua/workers.lua)
function M.act_as(id) standin = id end

function M.acting()
  local p = bog and bog.current_agent and M.of_session(bog.current_agent)
  if p then return p end
  local turn = require("invoke").turn()
  p = turn and turn.principal or standin
  if p then return p end
  local s = bog and bog.active_session and bog.active_session()
  p = s and s.id and M.of_session(s.id)
  if p then return p end
  return M.local_id()
end

-- ---- commits (BTEAM-10) ------------------------------------------------------------
-- commit_identity(principal_id) -> {author = "Name <email>", coauthor = "Name
-- <email>"|nil, principal} | nil. Only an agent changes a commit's author: a
-- human's commits keep the repository identity, which is already theirs. The
-- sponsor goes in Co-Authored-By so `git log` answers both "which agent wrote
-- this" and "who answers for it". fallback_email is the repository's own
-- user.email, for a sponsor whose row has none.
-- A name or address that goes into "Name <email>": one line, no brackets
-- that would end the address early.
local function ident(s) return (tostring(s or ""):gsub("[%c<>]+", " "):gsub("^%s+", ""):gsub("%s+$", "")) end

function M.commit_identity(principal_id, fallback_email)
  local id = M.normalize(principal_id, "agent")
  if M.kind_of(id) ~= "agent" then return nil end
  local row = M.get(id) or {}
  local name = ident(row.name or id:sub(7))
  local email = ident(row.email or (id:sub(7) .. "@" .. M.AGENT_EMAIL_DOMAIN))
  local out = { principal = id, author = name .. " <" .. email .. ">" }
  local sid = M.sponsor_of(id)
  if sid then
    local s = M.get(sid) or {}
    local semail = ident(s.email or fallback_email)
    if semail ~= "" then
      out.sponsor = sid
      out.coauthor = ident(s.name or sid:sub(7)) .. " <" .. semail .. ">"
    end
  end
  return out
end

return M
