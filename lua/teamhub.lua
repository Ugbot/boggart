-- teamhub.lua -- a serve as a team hub: /team/* routes, and the client that
-- talks to one (BTEAM-22, BTEAM-31). docs/team.md#the-hub is the user's page.
--
-- What a hub adds to a serve:
--
--   * a principal registry and invitations: the owner invites a principal
--     into teams; the invitation is a one-time code carried in a URL
--     (http://hub:port/#join=CODE). Accepting it (POST /team/join, the code as
--     the bearer) records the principal and its memberships and hands back a
--     key of its own: a token of scope "team" bound to that principal on the
--     `token` surface. Revoking that one token shuts that one person out; the
--     serve's own bearer is never handed to anyone.
--   * artifact push and pull by watermark: the moot artifacts (lua/moot.lua)
--     travel as the very version files the git binding holds. The hub numbers
--     every version it holds in arrival order (table team_log); a puller asks
--     for what came after its watermark and gets only the versions it may see.
--     The watermark is the hub's arrival number, not the version's clock: a
--     version written last week on a laptop that was offline arrives today and
--     must still reach everyone who pulled yesterday.
--   * session shares: an invitation to follow one session, read-only, from a
--     cursor (a message index). Accepting it attaches a follower: a token of
--     scope "follow" that can read that share's events and nothing else, until
--     the share expires or is revoked. A follower may ask to wait (?wait=S):
--     with nothing new, the hub holds the request until a message is saved,
--     the share ends, or the wait runs out, so following is one request per
--     change rather than a poll every second. Or it opens the share's stream
--     (GET .../stream, server-sent events): the messages from its cursor, then
--     the turn as it is written, until the share or its token ends (BTEAM-32).
--   * team secrets (BTEAM-75, lua/teamsecrets.lua): a member presents its box
--     key and gets back every team secret its teams may use, each sealed in C
--     to that key. Neither the hub's Lua nor the wire sees a value.
--
-- Merging is not the hub's job. A version is a file that is never rewritten,
-- so push and pull only ever add files; what an artifact IS is decided at read
-- by moot.merge, the same on the hub as on every clone.
local json = require("json")
local moot = require("moot")
local A = require("access")
local P = require("principals")
local M = {}

M.PULL_LIMIT, M.PULL_LIMIT_MAX = 200, 1000
M.PUSH_MAX = 500                       -- versions per POST
M.EVENTS_LIMIT, M.EVENTS_LIMIT_MAX = 100, 500
M.SHARE_TTL, M.SHARE_TTL_MAX = 24 * 3600, 30 * 24 * 3600
-- A held events request re-checks the session this often, and is held at
-- most this long: under the 30 s the client gives one request.
M.EVENTS_POLL_MS, M.EVENTS_WAIT_MAX = 200, 25
M.FOLLOW_WAIT = 20
-- Streams of shares open at once, in all and per share; the text of one
-- message in a frame; and the bytes a slow reader may be behind before its
-- stream waits for it (the live text it misses comes with the message).
M.STREAMS_MAX, M.STREAMS_PER_SHARE = 64, 16
M.STREAM_TEXT_MAX, M.STREAM_BACKLOG = 256 * 1024, 1024 * 1024
M.TOKEN_CHECK_MS = 2000

local ready = setmetatable({}, { __mode = "k" })
local function db()
  if not bog.db and bog.store and bog.store.open then bog.store.open() end
  local c = bog.db
  if not c then error("teamhub: no store", 0) end
  if not ready[c] then
    assert(c:exec([[
CREATE TABLE IF NOT EXISTS team_log (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,  -- arrival order: the watermark
  root TEXT NOT NULL,                     -- the .boggart/team folder it is in
  scope TEXT NOT NULL,
  kind TEXT NOT NULL,
  id TEXT NOT NULL,
  ref TEXT NOT NULL,                      -- <hlc>-<site>, the file name
  from_principal TEXT NOT NULL,
  origin TEXT NOT NULL,                   -- local | push | hub
  received INTEGER NOT NULL,
  UNIQUE (root, scope, kind, id, ref)
);
CREATE TABLE IF NOT EXISTS team_shares (
  id TEXT PRIMARY KEY,
  session_id INTEGER NOT NULL,
  created_by TEXT NOT NULL,
  label TEXT,
  cursor INTEGER NOT NULL,                -- a follower starts after this message number, and no earlier
  created INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked_at INTEGER,
  followers INTEGER NOT NULL DEFAULT 0
);
]]))
    -- how the share counts the session's messages (look, below)
    local has = {}
    for _, r in ipairs(c:query("PRAGMA table_info(team_shares)")) do has[r.name] = true end
    if not has.base then assert(c:exec("ALTER TABLE team_shares ADD COLUMN base INTEGER NOT NULL DEFAULT 0")) end
    if not has.marks then assert(c:exec("ALTER TABLE team_shares ADD COLUMN marks TEXT NOT NULL DEFAULT ''")) end
    ready[c] = true
  end
  return c
end

local function arr(t) return #t == 0 and json.array or t end
local function emit(name, data) if bog.events then pcall(bog.events.emit, name, data) end end

local function random_id(prefix)
  local s = serve and serve.token and serve.token(8)
  if not s then
    local f = io.open("/dev/urandom", "rb")
    local b = f and f:read(8); if f then f:close() end
    s = b and b:gsub(".", function(ch) return string.format("%02x", ch:byte()) end) or tostring(os.time())
  end
  return prefix .. s:gsub("[^%w]", "")
end

-- ---- versions on disk ---------------------------------------------------------------

local function version_path(root, scope, art)
  return table.concat({ root, scope, art.kind, art.id, moot.ref(art) .. ".json" }, "/")
end

local function strip_nulls(a)
  for k, x in pairs(a) do if x == json.null then a[k] = nil end end
  return a
end

-- check(scope, art) -> nil | why: what a version must be to be written under
-- a root, wherever it came from.
local function check(scope, art)
  if type(art) ~= "table" then return "a version is an object" end
  strip_nulls(art)
  local why = moot.validate(art)
  if why then return why end
  -- Refused here as well as at read, so a forged version never reaches the
  -- hub's disk or another member's pull.
  local signed, serr = moot.check_sig(art)
  if not signed then return serr end
  if not moot.valid_scope(scope) then return "not a team name: '" .. tostring(scope) .. "'" end
  local okj, enc = pcall(json.encode, art)
  if not okj or #enc > moot.MAX_BYTES then return "larger than " .. moot.MAX_BYTES .. " bytes" end
  return nil
end

-- put(root, scope, art, origin) -> "added" | "have" | nil, why. A version
-- already on disk under its name is the same version: names are never reused.
local function put(root, scope, art, origin)
  local path = version_path(root, scope, art)
  if sys.stat(path) then
    db():run("INSERT OR IGNORE INTO team_log(root,scope,kind,id,ref,from_principal,origin,received) "
      .. "VALUES(?,?,?,?,?,?,?,?)", { root, scope, art.kind, art.id, moot.ref(art), art.from, origin, os.time() })
    return "have"
  end
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local tmp = path .. ".tmp"
  local ok, werr = require("util").write_file(tmp, json.encode(art) .. "\n")
  if not ok then return nil, werr end
  local rok, rerr = os.rename(tmp, path)
  if not rok then return nil, rerr end
  moot.hlc_observe(art.hlc)
  db():run("INSERT OR IGNORE INTO team_log(root,scope,kind,id,ref,from_principal,origin,received) "
    .. "VALUES(?,?,?,?,?,?,?,?)", { root, scope, art.kind, art.id, moot.ref(art), art.from, origin, os.time() })
  return "added"
end

-- index(root) -> n, read: give every version under root that the log has not seen
-- an arrival number. Versions that came by git, or were written by `boggart
-- team share`, enter the log here, as origin "local".
-- read(row) -> art | nil[, why] is the version of a log row as this scan found
-- it. why: its file is there and is refused, such as one changed since it was
-- signed.
function M.index(root)
  root = root or moot.root()
  local versions, errors = moot.scan(root)
  local c = db()
  local n = 0
  for _, v in ipairs(versions) do
    local r = c:run("INSERT OR IGNORE INTO team_log(root,scope,kind,id,ref,from_principal,origin,received) "
      .. "VALUES(?,?,?,?,?,?,?,?)", { root, v.scope, v.art.kind, v.art.id, moot.ref(v.art), v.art.from, "local", os.time() })
    if type(r) == "table" and (r.changes or 0) > 0 then n = n + 1 end
  end
  local good, bad = {}, {}
  for _, v in ipairs(versions) do good[v.path] = v.art end
  for _, e in ipairs(errors) do bad[e.path] = e.error end
  return n, function(row)
    local path = table.concat({ root, row.scope, row.kind, row.id, row.ref .. ".json" }, "/")
    return good[path], bad[path]
  end
end

-- ---- who may see and write a raw version ---------------------------------------------

local function team_set(pid)
  local set = {}
  for _, t in ipairs(A.teams(pid)) do set[t] = true end
  return set
end

-- A version in a team folder is for that team's members; one in _private is
-- for its author alone. Tombstones go to the same people as the versions they
-- end, so a pull can see a move as well as an edit.
local function may_see(pid, teams, scope, from)
  if scope == moot.PRIVATE then return from == pid end
  return teams[scope] == true
end

-- ---- hub side: pull and push ------------------------------------------------------------

-- What the log has at a watermark, for the puller to show with its next pull: a
-- hash, since the row may be one it may not see. "" where there is no row.
local function log_at(root, seq)
  local r = db():query("SELECT scope,kind,id,ref,received FROM team_log WHERE root=? AND seq=?", { root, seq })[1]
  if not r then return "" end
  return require("hash_c").sha256(table.concat({ seq, r.scope, r.kind, r.id, r.ref, r.received }, "\1")):sub(1, 32)
end

-- since(principal, watermark, limit, root, at) -> { versions, watermark, at,
-- more, reset?, withheld? }. The watermark moves past every row looked at, seen
-- or not, so a puller does not ask again for what it may not have. withheld
-- names the versions it may have whose file here is refused: { seq, scope, kind,
-- id, ref, error }.
-- A hub put back from an older copy gives numbers the puller is already past to
-- other versions. `at` is what the hub said with that watermark; where the log
-- does not have that row now, or ends before the watermark, the answer starts at
-- the beginning again and says reset.
function M.since(pid, since, limit, root, at)
  root = root or moot.root()
  local _, read = M.index(root)
  since = math.max(0, math.tointeger(tonumber(since) or 0) or 0)
  if P.refused(pid) then return { versions = {}, watermark = since, more = false } end
  local reset
  if since > 0 then
    if type(at) == "string" and at ~= "" then reset = log_at(root, since) ~= at
    else
      local last = db():query("SELECT MAX(seq) AS n FROM team_log WHERE root=?", { root })[1]
      reset = since > (last and math.tointeger(last.n) or 0)
    end
    if reset then since = 0 end
  end
  limit = math.min(math.max(1, math.tointeger(tonumber(limit) or M.PULL_LIMIT) or M.PULL_LIMIT), M.PULL_LIMIT_MAX)
  local rows = db():query("SELECT seq,scope,kind,id,ref,from_principal FROM team_log WHERE root=? AND seq>? "
    .. "ORDER BY seq LIMIT ?", { root, since, limit })
  local teams = team_set(pid)
  local out, mark, withheld = {}, since, {}
  for _, r in ipairs(rows) do
    mark = r.seq
    if may_see(pid, teams, r.scope, r.from_principal) then
      local a, why = read(r)
      if a then out[#out + 1] = { seq = r.seq, scope = r.scope, art = a }
      elseif why then
        withheld[#withheld + 1] = { seq = r.seq, scope = r.scope, kind = r.kind, id = r.id, ref = r.ref, error = why }
      end
    end
  end
  return { versions = out, watermark = mark, at = mark > 0 and log_at(root, mark) or nil, more = #rows == limit,
           reset = reset or nil, withheld = #withheld > 0 and withheld or nil }
end

-- accept(principal, list, root) -> { accepted, have, rejected }. A principal
-- writes only as itself, and only into its own teams or its own _private.
function M.accept(pid, list, root)
  root = root or moot.root()
  if P.refused(pid) then return nil, P.refused(pid) end
  local res = { accepted = 0, have = 0, rejected = {} }
  if type(list) ~= "table" then return nil, "versions is a list" end
  if #list > M.PUSH_MAX then return nil, "at most " .. M.PUSH_MAX .. " versions per push" end
  local teams = team_set(pid)
  for i, it in ipairs(list) do
    local scope, art = type(it) == "table" and it.scope, type(it) == "table" and it.art
    local why = check(scope, art)
    if not why and art.from ~= pid then why = "from is " .. tostring(art.from) .. ", not you (" .. pid .. ")" end
    if not why and scope ~= moot.PRIVATE and not teams[scope] then why = "you are not in team " .. scope end
    local got
    if not why then got, why = put(root, scope, art, "push") end
    if got == "added" then res.accepted = res.accepted + 1
    elseif got == "have" then res.have = res.have + 1
    else
      res.rejected[#res.rejected + 1] = { index = i, ref = type(art) == "table" and art.hlc and art.site
        and moot.ref(art) or nil, error = why }
    end
  end
  if res.accepted > 0 then
    moot.invalidate()
    emit("team:pushed", { principal = pid, accepted = res.accepted })
  end
  return res
end

-- ---- principals and invitations -------------------------------------------------------

function M.registry()
  local out = {}
  for _, p in ipairs(P.list()) do
    out[#out + 1] = { id = p.id, kind = p.kind, name = p.name, teams = arr(A.teams(p.id)),
                      expires_at = p.expires_at, refused = P.refused(p.id) }
  end
  return out
end

local function team_names(t)
  if type(t) == "string" then t = A.team_list(t) end
  if t == nil then return {} end
  if type(t) ~= "table" then return nil, "teams is a list of names" end
  local out = {}
  for _, n in ipairs(t) do
    if not A.valid_team(n) then return nil, "not a team name: '" .. tostring(n) .. "'" end
    out[#out + 1] = n
  end
  table.sort(out)
  return out
end

-- register{id, name?, email?, teams?, suspended?, expires_at?} -> row: the owner
-- records a principal and its memberships directly, and says whether it may act:
-- suspended is true or false, expires_at epoch seconds or null for no end.
function M.register(p)
  local pid = P.normalize(p.id)
  if not pid then return nil, "a principal needs an id" end
  local teams, why = team_names(p.teams)
  if not teams then return nil, why end
  local row = P.put({ id = pid, name = p.name, email = p.email })
  for _, t in ipairs(teams) do
    local okj, jerr = A.join(pid, t)
    if not okj then return nil, jerr end
  end
  if type(p.suspended) == "boolean" then
    row, why = (p.suspended and P.suspend or P.resume)(pid)
    if not row then return nil, why end
  end
  if p.expires_at ~= nil then
    if p.expires_at ~= json.null and not math.tointeger(p.expires_at) then return nil, "expires_at is epoch seconds or null" end
    row, why = P.expire(pid, p.expires_at ~= json.null and p.expires_at or nil)
    if not row then return nil, why end
  end
  return { id = row.id, kind = row.kind, name = row.name, teams = arr(A.teams(pid)),
           expires_at = row.expires_at, refused = P.refused(pid) }
end

-- invite{principal, teams?, ttl_s?, label?, url?} -> { code, id, url, ... }.
-- The code is shown once, here; only its hash is kept.
function M.invite(o)
  local pid = P.normalize(o.principal)
  if not pid then return nil, "an invitation names the principal it is for" end
  if P.refused(pid) then return nil, P.refused(pid) end
  local teams, why = team_names(o.teams)
  if not teams then return nil, why end
  local code, rec = require("servetokens").invite({ principal = pid, teams = teams }, o.ttl_s,
    o.label or ("join " .. pid))
  if not code then return nil, rec end
  local base = tostring(o.url or ""):gsub("/+$", "")
  return { code = code, id = rec.id, principal = pid, teams = arr(teams), expires_at = rec.expires_at,
           url = base ~= "" and (base .. "/#join=" .. code) or nil }
end

-- join(invite_id, label) -> { token, id, principal, teams }: accept a join
-- invitation. The invitation is gone either way; a key comes back once.
function M.join(invite_id, label)
  local T = require("servetokens")
  local rec, why = T.take(invite_id, "invite")
  if not rec then return nil, why, 410 end
  local inv = rec.invite or {}
  if not inv.principal then return nil, "this invitation is not one to join a team", 400 end
  local pid = P.normalize(inv.principal)
  if P.refused(pid) then return nil, P.refused(pid), 403 end
  P.put({ id = pid })
  for _, t in ipairs(inv.teams or {}) do A.join(pid, t) end
  local tok, trec = T.mint("team", label or ("key for " .. pid), { principal = pid, invited_by = rec.id })
  if not tok then return nil, trec, 500 end
  P.bind("token", trec.id, pid)
  emit("team:joined", { principal = pid, token_id = trec.id, teams = inv.teams })
  return { token = tok, id = trec.id, principal = pid, teams = arr(A.teams(pid)) }
end

-- ---- session shares (BTEAM-31) ---------------------------------------------------------

local SHARE = "SELECT id,session_id,created_by,label,cursor,created,expires_at,revoked_at,followers FROM team_shares"
local function share_row(id)
  return db():query(SHARE .. " WHERE id=?", { tostring(id or "") })[1]
end

local function share_live(row)
  if not row then return nil, "no such share", 404 end
  if row.revoked_at then return nil, "the share was revoked", 410 end
  if row.expires_at <= os.time() then return nil, "the share has expired", 410 end
  local barred = P.refused(row.created_by)
  if barred then return nil, "the share is " .. row.created_by .. "'s: " .. barred, 410 end
  return row
end

local function session_messages(sid)
  local s = bog.store.sess_load(sid)
  if not s then return nil end
  return s
end

-- A cursor is the number of the last message read, and a message keeps its
-- number for a share while the transcript changes around it. An index would
-- not do: a compaction puts a summary in place of the oldest messages, and one
-- who had read 40 would be told nothing until the 6 left had grown to 41. The
-- message at index i has the number base + i; `marks` are digests of the
-- messages at the last look, from which the next one sees how far they moved.
local MARK = 16
local function text_of(m)
  local c = type(m) == "table" and m.content
  if type(c) == "table" then c = type(c[1]) == "table" and c[1].text end
  return type(c) == "string" and c or ""
end
local function mark(m)
  local parts = { type(m) == "table" and tostring(m.role) or "" }
  if type(m) == "table" and type(m.content) == "table" then
    for _, b in ipairs(m.content) do
      if type(b) == "table" then parts[#parts + 1] = tostring(b.text or b.id or b.tool_use_id or b.name or b.type) end
    end
  else
    parts[2] = text_of(m)
  end
  return require("hash_c").sha256(table.concat(parts, "\1")):sub(1, MARK)
end

-- how api.lua and ctxgraph/outline.lua open the summary a compaction leaves
local COMPACTED = "[Earlier conversation compacted"
local function is_summary(m) return text_of(m):sub(1, #COMPACTED) == COMPACTED end

-- renumber(base, marks, floor, msgs) -> base, marks for the transcript msgs.
-- Only a changed first message can move the numbers. A session that was cut
-- back keeps them, so what is put back later is not taken for new, and in a
-- transcript that is not recognised everything counts as old: a share made
-- "from now" (its cursor is `floor`) must not show a message that was there
-- when it was made.
local function renumber(base, marks, floor, msgs)
  if #msgs == 0 then return base, marks end
  local n = #marks // MARK
  local function was(i) return marks:sub((i - 1) * MARK + 1, i * MARK) end
  local now, from = {}, 1
  if n > 0 and #msgs >= n and mark(msgs[1]) == was(1) and mark(msgs[n]) == was(n) then
    now[1], from = marks, n + 1   -- nothing but new messages
  end
  for i = from, #msgs do now[#now + 1] = mark(msgs[i]) end
  if from == 1 and n > 0 and now[1] ~= was(1) then
    -- The newest message of the last look that is still there says how far all
    -- of them moved. Two can read the same, so those before it are compared
    -- too, back to the first message (the summary) on either side.
    local at, moved = {}, nil
    for j = #now, 1, -1 do at[now[j]] = at[now[j]] or {}; table.insert(at[now[j]], j) end
    for i = n, 1, -1 do
      for _, j in ipairs(at[was(i)] or {}) do
        local t = 1
        while i - t > 1 and j - t > 1 and now[j - t] == was(i - t) do t = t + 1 end
        if i - t <= 1 or j - t <= 1 then moved = i - j; break end
      end
      if moved then break end
    end
    if moved then base = base + moved
    elseif is_summary(msgs[1]) then base = base + n   -- none is left: these all came after them
    elseif floor > 0 then base = math.min(base, floor - #msgs) end
  end
  return base, table.concat(now)
end

-- look(row) -> session, base: the session a share is of, and how far its
-- numbers are ahead of the indexes. The marks are read before the transcript,
-- so it is never older than they are, and written only if no other look came
-- between.
local function look(row)
  local s, base
  for _ = 1, 3 do
    local was = db():query("SELECT base, marks FROM team_shares WHERE id=?", { row.id })[1]
    s = session_messages(row.session_id)
    if not (was and s) then return nil end
    local marks
    base, marks = renumber(was.base, was.marks, row.cursor, s.messages)
    if base == was.base and marks == was.marks then break end
    local u = db():run("UPDATE team_shares SET base=?, marks=? WHERE id=? AND base=? AND marks=?",
      { base, marks, row.id, was.base, was.marks })
    if u and u.changes == 1 then break end
  end
  return s, base
end

-- share{session_id, from_now?, ttl_s?, label?, url?, by?} -> invitation. The
-- invitation is a document a person can pass on: where the hub is, which
-- share, the cursor following starts at, and the one-time code.
function M.share(o)
  local sid = math.tointeger(tonumber(o.session_id))
  if not sid then return nil, "a share names a session_id" end
  local s = session_messages(sid)
  if not s then return nil, "no session " .. sid end
  local ttl = math.tointeger(tonumber(o.ttl_s)) or M.SHARE_TTL
  ttl = math.max(1, math.min(ttl, M.SHARE_TTL_MAX))
  local id = random_id("sh_")
  local now = os.time()
  local cursor = o.from_now and #s.messages or 0
  local by = P.normalize(o.by) or P.local_id()
  local base, marks = renumber(0, "", cursor, s.messages)
  db():run("INSERT INTO team_shares(id,session_id,created_by,label,cursor,created,expires_at,base,marks) "
    .. "VALUES(?,?,?,?,?,?,?,?,?)",
    { id, sid, by, o.label or "", cursor, now, now + ttl, base, marks })
  local code, rec = require("servetokens").invite({ share = id }, ttl, o.label or ("follow session " .. sid))
  if not code then return nil, rec end
  local base = tostring(o.url or ""):gsub("/+$", "")
  emit("share:created", { share = id, session_id = sid, by = by })
  return { v = 1, kind = "session-share", share = id, session_id = sid, title = s.title, cursor = cursor,
           code = code, invite_id = rec.id, expires_at = now + ttl, hub = base ~= "" and base or nil,
           url = base ~= "" and (base .. "/#follow=" .. code) or nil }
end

function M.shares()
  local out = {}
  for _, r in ipairs(db():query(SHARE .. " ORDER BY created DESC")) do
    r.state = r.revoked_at and "revoked" or (r.expires_at <= os.time() and "expired" or "live")
    out[#out + 1] = r
  end
  return out
end

-- revoke(id) -> row: the share ends, and every follower's token with it.
function M.revoke(id)
  local row = share_row(id)
  if not row then return nil, "no such share", 404 end
  db():run("UPDATE team_shares SET revoked_at=? WHERE id=? AND revoked_at IS NULL", { os.time(), row.id })
  local T = require("servetokens")
  T.remove_where(function(r) return r.share == row.id or (type(r.invite) == "table" and r.invite.share == row.id) end)
  emit("share:revoked", { share = row.id })
  return share_row(row.id)
end

-- follow(invite_id, label) -> { token, share, session_id, cursor }: accept a
-- share invitation; the follower is attached from the share's cursor.
function M.follow(invite_id, label)
  local T = require("servetokens")
  local rec, why = T.take(invite_id, "invite")
  if not rec then return nil, why, 410 end
  local share_id = type(rec.invite) == "table" and rec.invite.share
  if not share_id then return nil, "this invitation is not one to follow a session", 400 end
  local row, serr, code = share_live(share_row(share_id))
  if not row then return nil, serr, code end
  local tok, trec = T.mint("follow", label or ("follower of " .. row.id), { share = row.id, expires_at = row.expires_at })
  if not tok then return nil, trec, 500 end
  db():run("UPDATE team_shares SET followers=followers+1 WHERE id=?", { row.id })
  emit("share:attached", { share = row.id, session_id = row.session_id, token_id = trec.id })
  return { token = tok, id = trec.id, share = row.id, session_id = row.session_id, cursor = row.cursor,
           expires_at = row.expires_at }
end

local function flatten(content)
  if type(content) == "string" then return content end
  local parts = {}
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if type(b) == "table" then
      if b.type == "text" then parts[#parts + 1] = tostring(b.text or "")
      elseif b.type == "tool_use" then parts[#parts + 1] = "[tool_use " .. tostring(b.name) .. "]"
      elseif b.type == "tool_result" then parts[#parts + 1] = "[tool_result]" end
    end
  end
  return table.concat(parts, "\n")
end
M.flatten = flatten

-- events(share_id, cursor, limit) -> { events, cursor, ... }. The cursor is a
-- message number (look): events after it, oldest first, and the cursor to ask
-- from next. A cursor before the share's own is raised to it: a share made
-- "from now" does not hand out what came before, nor a summary, which tells of
-- it. One past the end (the session was cut back) is lowered to the end.
function M.events(share_id, cursor, limit)
  local row, why, code = share_live(share_row(share_id))
  if not row then return nil, why, code end
  local s, base = look(row)
  if not s then return nil, "the shared session is gone", 410 end
  local total = base + #s.messages
  cursor = math.max(row.cursor, math.min(total, math.tointeger(tonumber(cursor) or 0) or 0))
  limit = math.min(math.max(1, math.tointeger(tonumber(limit) or M.EVENTS_LIMIT) or M.EVENTS_LIMIT), M.EVENTS_LIMIT_MAX)
  local out = {}
  local first = math.max(1, cursor - base + 1)
  local last = math.min(#s.messages, first + limit - 1)
  if first == 1 and row.cursor > 0 and is_summary(s.messages[1]) then first = 2 end
  for i = first, last do
    local m = s.messages[i]
    out[#out + 1] = { seq = base + i, role = type(m) == "table" and m.role or nil,
                      text = flatten(type(m) == "table" and m.content), content = type(m) == "table" and m.content or nil }
  end
  local st = db():query("SELECT status, updated FROM sessions WHERE id=?", { row.session_id })[1] or {}
  return { share = row.id, session_id = row.session_id, title = s.title, events = arr(out),
           cursor = math.max(cursor, base + last), total = total, more = last < #s.messages,
           status = st.status, updated = st.updated, expires_at = row.expires_at }
end

-- The number of a share's last message and its base, or nil when the session is
-- gone. That reads the whole transcript and every follower asks five times a
-- second, so it is done again only when the stored size, which is cheap to
-- read, or the time of the last save has moved.
local counted = {} -- share id -> { bytes, updated, n, base }
local function last_number(row)
  local r = db():query("SELECT octet_length(messages) AS bytes, updated FROM sessions WHERE id=?", { row.session_id })[1]
  if not r then counted[row.id] = nil; return nil end
  local c = counted[row.id]
  if not c or c.bytes ~= r.bytes or c.updated ~= r.updated then
    local s, base = look(row)
    if not s then return nil end
    c = { bytes = r.bytes, updated = r.updated, n = base + #s.messages, base = base }
    counted[row.id] = c
  end
  return c.n, c.base
end

-- changed(share_id, cursor) -> bool: is there something a held follower
-- should be told: a message after cursor, the session cut back to before it,
-- or the share having ended. One small query, so a held request costs little
-- while it waits.
local function changed(share_id, cursor)
  local row = share_row(share_id)
  if not share_live(row) then counted[tostring(share_id)] = nil; return true end
  local n = last_number(row)
  return n == nil or n > math.max(row.cursor, cursor) or n < cursor and n >= row.cursor
end
M.changed = changed

-- hold(reply, share_id, cursor, limit, wait_s) -> "defer": answer later, when
-- changed() says so or the wait is over, with whatever events() says then.
function M.hold(reply, share_id, cursor, limit, wait_s)
  local uv = require("uv")
  local deadline = uv.now() + math.floor(wait_s * 1000)
  local timer = uv.new_timer()
  local function answer()
    pcall(uv.timer_stop, timer); pcall(uv.close, timer)
    local res, why, code = M.events(share_id, cursor, limit)
    if res then
      pcall(reply.send, reply, 200, json.encode(res), { content_type = "application/json" })
    else
      pcall(reply.send, reply, code or 404, json.encode({ error = why }), { content_type = "application/json" })
    end
  end
  uv.timer_start(timer, M.EVENTS_POLL_MS, M.EVENTS_POLL_MS, function()
    local okc, ch = pcall(changed, share_id, cursor)
    if not okc or ch or uv.now() >= deadline then answer() end
  end)
  return "defer"
end

-- ---- the live stream (BTEAM-32) ------------------------------------------------------
--
-- One SSE stream is one channel on the listener. Frames, in order:
--
--   share    {share, session_id, title, cursor, total, expires_at}: opened
--   message  {seq, role, text, truncated?}, the frame's id is seq: a saved
--            message; every one after the cursor, oldest first
--   live     {cursor}: the replay is over; what follows is happening now
--   turn     {state = "start"|"end"|"error"}
--   delta    {text}: assistant text as the model writes it. It is a preview:
--            the message that is saved carries the whole text
--   tool     {name}: the turn calls a tool
--   reset    {cursor}: the session got shorter (compacted, rewound)
--   end      {reason}: the share or this follower's token ended; then it closes
--
-- A reader that lost its stream asks again with ?cursor= (or Last-Event-ID)
-- and misses no message; live text it was not there for is not repeated.
-- Saved messages are found by looking at the store, as hold() does, so a
-- session another process runs is followed too, by message.
local streams = {}             -- channel -> { share, session_id, cursor, token_id, live, ending, checked }
local stream_seq, stream_timer, stream_events = 0, nil, nil

local LIVE = {
  ["turn:start"] = function() return "turn", { state = "start" } end,
  ["turn:end"] = function() return "turn", { state = "end" } end,
  ["turn:error"] = function() return "turn", { state = "error" } end,
  ["turn:text"] = function(d) return "delta", { text = tostring(d.text or "") } end,
  ["tool:before"] = function(d) return "tool", { name = tostring(d.name or "") } end,
}

local function frame(server, channel, event, data, id)
  local okj, payload = pcall(json.encode, data)
  if okj then pcall(server.broadcast, server, event, payload, channel, id) end
  return okj and #payload or 0
end

local function stop_streams()
  if stream_timer then pcall(stream_timer.stop, stream_timer); pcall(stream_timer.close, stream_timer) end
  for _, h in ipairs(stream_events or {}) do bog.events.off(h) end
  stream_timer, stream_events, streams = nil, nil, {}
end

-- why this stream must end now, or nil and its share
local function ended(s, now)
  local row, why = share_live(share_row(s.share))
  if not row then counted[s.share] = nil; return why end
  if s.token_id and now - (s.checked or 0) >= M.TOKEN_CHECK_MS then
    s.checked = now
    if not require("servetokens").live(s.token_id) then return "this follower's token was revoked" end
  end
  return nil, row
end

-- one look at one stream: what is saved after its cursor, as far as its
-- reader has kept up
local function pump(server, channel, s, now)
  local pending = server:backlog(channel)
  if s.ending then
    -- the last frame is out (or its reader is not reading): close
    if pending == 0 or now >= s.ending then server:close_streams(channel); streams[channel] = nil end
    return
  end
  local why, row = ended(s, now)
  if why then
    frame(server, channel, "end", { reason = why })
    s.ending = now + 5000
    return
  end
  if pending > M.STREAM_BACKLOG then return end
  local n, base = last_number(row)
  if not n then
    frame(server, channel, "end", { reason = "the shared session is gone" })
    s.ending = now + 5000
    return
  end
  if base ~= s.base or n < s.cursor and n >= row.cursor then
    s.cursor, s.base = math.max(row.cursor, math.min(n, s.cursor)), base
    frame(server, channel, "reset", { cursor = s.cursor })
  end
  if n > s.cursor then
    local res = M.events(s.share, s.cursor, M.EVENTS_LIMIT_MAX)
    local sent = 0
    for _, e in ipairs(res and res.events or {}) do
      local text = e.text or ""
      local cut = #text > M.STREAM_TEXT_MAX
      if cut then
        local at = M.STREAM_TEXT_MAX
        while at > 0 and text:byte(at + 1) & 0xC0 == 0x80 do at = at - 1 end
        text = text:sub(1, at)
      end
      sent = sent + frame(server, channel, "message", { seq = e.seq, role = e.role, text = text, truncated = cut or nil },
        tostring(e.seq))
      s.cursor = e.seq
      if sent > M.STREAM_BACKLOG then break end
    end
    -- a summary that is not for this share is passed over
    if res and sent <= M.STREAM_BACKLOG then s.cursor = res.cursor end
  end
  if not s.live and s.cursor >= n then
    s.live = true
    frame(server, channel, "live", { cursor = s.cursor })
  end
end

-- stream(C, share_id, cursor, token_id) -> channel | nil, why, status
function M.stream(C, share_id, cursor, token_id)
  local row, why, code = share_live(share_row(share_id))
  if not row then return nil, why, code end
  local all, here = 0, 0
  for _, s in pairs(streams) do all = all + 1; if s.share == row.id then here = here + 1 end end
  if all >= M.STREAMS_MAX or here >= M.STREAMS_PER_SHARE then
    return nil, "too many streams are open", 503
  end
  local sess, base = look(row)
  if not sess then return nil, "the shared session is gone", 410 end
  local uv = require("uv")
  stream_seq = stream_seq + 1
  local channel = "share:" .. stream_seq
  local from = math.max(row.cursor, math.tointeger(tonumber(cursor) or 0) or 0)
  streams[channel] = { share = row.id, session_id = row.session_id, base = base, cursor = from,
    token_id = token_id, title = sess.title, total = base + #sess.messages, expires_at = row.expires_at }
  if not stream_events then
    stream_events = {}
    for name, view in pairs(LIVE) do
      stream_events[#stream_events + 1] = bog.events.on(name, function(_, d)
        if type(d) ~= "table" or not C.server then return end
        for ch, s in pairs(streams) do
          if s.live and not s.ending and d.session == s.session_id and C.server:backlog(ch) <= M.STREAM_BACKLOG then
            local event, data = view(d)
            -- a share that ended since the last look shows nothing more
            if share_live(share_row(s.share)) then frame(C.server, ch, event, data) end
          end
        end
      end, { desc = "hub: live turns to a share's followers", source = "teamhub" })
    end
  end
  if not stream_timer then
    -- the first look is one loop turn on: C upgrades the connection only
    -- after this handler has returned
    stream_timer = uv.new_timer()
    stream_timer:start(0, M.EVENTS_POLL_MS, function()
      local server = C.server
      if not server then return stop_streams() end
      local now = uv.now()
      for ch, s in pairs(streams) do
        if server:clients(ch) == 0 then
          -- not upgraded yet on its first look, gone on a later one
          if s.seen or s.waited then streams[ch] = nil else s.waited = true end
        else
          if not s.seen then
            s.seen = true
            frame(server, ch, "share", { share = s.share, session_id = s.session_id, title = s.title,
              cursor = s.cursor, total = s.total, expires_at = s.expires_at })
          end
          local ok, err = pcall(pump, server, ch, s, now)
          if not ok and bog.log then bog.log("team stream: " .. tostring(err)) end
        end
      end
      if next(streams) == nil then stop_streams() end
    end)
    stream_timer:unref()
  end
  return channel
end

-- a share's stream is told why it ends, here, before it is closed (ended)
function M.streams_to(token_id)
  for _, s in pairs(streams) do if s.token_id == token_id then return true end end
  return false
end
function M.stream_count() local n = 0; for _ in pairs(streams) do n = n + 1 end; return n end

-- ---- serve wiring ------------------------------------------------------------------

local function respond(status, body)
  return status, json.encode(body), { content_type = "application/json" }
end

-- The caller: the owner (the serve's own bearer, no scope), else the
-- principal bound to its token. A team key with no binding is nobody.
local function caller(req)
  if req.scope == nil then return P.local_id(), true end
  local pid = req.token_id and P.resolve("token", req.token_id)
  if pid then return not P.refused(pid) and pid or nil, false end
  if req.scope == "read" or req.scope == "write" then return P.local_id(), false end
  return nil, false
end

function M.install(C)
  local function body_of(req)
    if not req.body or req.body == "" then return {} end
    local okj, v = pcall(json.decode, req.body)
    if not okj or type(v) ~= "table" then return nil end
    return v
  end
  local function hub_url(b)
    return (type(b) == "table" and type(b.url) == "string" and b.url ~= "" and b.url) or C.served_url
  end
  local function owner_only(req)
    local _, owner = caller(req)
    if not owner then return respond(403, { error = "only the hub's owner can do this", code = "forbidden" }) end
  end

  C.route("GET", "/team/whoami", function(req)
    local pid, owner = caller(req)
    if not pid then return respond(403, { error = "this key names no principal", code = "forbidden" }) end
    return respond(200, { principal = pid, owner = owner, teams = arr(A.teams(pid)) })
  end, "the principal this key acts as, and its teams")

  C.route("GET", "/team/principals", function(req)
    local pid = caller(req)
    if not pid then return respond(403, { error = "this key names no principal", code = "forbidden" }) end
    return respond(200, { principals = arr(M.registry()) })
  end, "the hub's principal registry: id, kind, name, teams")

  C.route("POST", "/team/principals", function(req)
    local no = owner_only(req); if no then return no end
    local b = body_of(req)
    if not b then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
    local row, why = M.register(b)
    if not row then return respond(400, { error = why, code = "bad_request" }) end
    return respond(201, row)
  end, "owner: record a principal, its teams and whether it may act: {id, name?, email?, teams?, suspended?, expires_at?}")

  C.route("POST", "/team/invites", function(req)
    local no = owner_only(req); if no then return no end
    local b = body_of(req)
    if not b then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
    local inv, why = M.invite({ principal = b.principal, teams = b.teams, ttl_s = b.ttl_s, label = b.label,
                                url = hub_url(b) })
    if not inv then return respond(400, { error = why, code = "bad_request" }) end
    return respond(201, inv)
  end, "owner: a one-time invitation for a principal into teams: {principal, teams?, ttl_s?, url?} -> "
    .. "{code, url (#join=), expires_at}", { sensitive = true })

  C.route("POST", "/team/join", function(req)
    if req.scope ~= "invite" or not req.token_id then
      return respond(400, { error = "POST /team/join takes an invitation code as the bearer", code = "bad_request" })
    end
    local b = body_of(req) or {}
    local label = type(b.label) == "string" and b.label:sub(1, 80) or nil
    local res, why, code = M.join(req.token_id, label)
    if not res then return respond(code or 400, { error = why, code = "invite" }) end
    return respond(201, res)
  end, "accept a join invitation (the code as the bearer): -> {token, id, principal, teams}, the "
    .. "principal's own key", { sensitive = true })

  C.route("GET", "/team/artifacts", function(req)
    local pid = caller(req)
    if not pid then return respond(403, { error = "this key names no principal", code = "forbidden" }) end
    local q = C.parse_query(req.query)
    local r = M.since(pid, q.since, q.limit, nil, q.at)
    r.versions = arr(r.versions)
    return respond(200, r)
  end, "pull: the artifact versions the caller may see that arrived after ?since= (a watermark); ?at= what came "
    .. "with that watermark, ?limit= -> {versions:[{seq, scope, art}], watermark, at?, more, reset?, "
    .. "withheld?:[{seq, scope, kind, id, ref, error}]}; reset: the hub went back to an older copy, so this starts "
    .. "at the beginning; "
    .. "withheld are ones whose file on the hub is refused, such as one changed since it was signed")

  C.route("POST", "/team/artifacts", function(req)
    local pid = caller(req)
    if not pid then return respond(403, { error = "this key names no principal", code = "forbidden" }) end
    local b = body_of(req)
    if not b then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
    local res, why = M.accept(pid, b.versions)
    if not res then return respond(400, { error = why, code = "bad_request" }) end
    res.rejected = arr(res.rejected)
    return respond(200, res)
  end, "push: {versions:[{scope, art}]}; each is written as the caller, into its teams or _private "
    .. "-> {accepted, have, rejected}")

  C.route("POST", "/team/shares", function(req)
    local no = owner_only(req); if no then return no end
    local b = body_of(req)
    if not b then return respond(400, { error = "body must be a JSON object", code = "bad_request" }) end
    local inv, why = M.share({ session_id = b.session_id, from_now = b.from_now == true, ttl_s = b.ttl_s,
                               label = b.label, url = hub_url(b) })
    if not inv then return respond(400, { error = why, code = "bad_request" }) end
    return respond(201, inv)
  end, "owner: share a session read-only: {session_id, from_now?, ttl_s?, label?} -> the invitation "
    .. "{share, cursor, code, url (#follow=)}", { sensitive = true })

  C.route("GET", "/team/shares", function(req)
    local no = owner_only(req); if no then return no end
    return respond(200, { shares = arr(M.shares()) })
  end, "owner: the session shares, live and ended")

  C.route("DELETE", "/team/shares/([%w_]+)", function(req, id)
    local no = owner_only(req); if no then return no end
    local row, why, code = M.revoke(id)
    if not row then return respond(code or 404, { error = why }) end
    return respond(200, row)
  end, "owner: end a share; its followers' tokens stop working")

  C.route("POST", "/team/follow", function(req)
    if req.scope ~= "invite" or not req.token_id then
      return respond(400, { error = "POST /team/follow takes a share invitation as the bearer", code = "bad_request" })
    end
    local b = body_of(req) or {}
    local label = type(b.label) == "string" and b.label:sub(1, 80) or nil
    local res, why, code = M.follow(req.token_id, label)
    if not res then return respond(code or 400, { error = why, code = "invite" }) end
    return respond(201, res)
  end, "accept a share invitation (the code as the bearer): -> {token, share, session_id, cursor}",
    { sensitive = true })

  -- the owner, or a follower of this very share
  local function follower_only(req, id)
    if req.scope == "follow" then
      local rec = req.token_id and require("servetokens").get(req.token_id)
      if not (rec and rec.share == id) then
        return respond(403, { error = "this token follows another share", code = "forbidden" })
      end
    elseif req.scope ~= nil then
      return respond(403, { error = "only the owner or a follower of this share", code = "forbidden" })
    end
  end

  C.route("GET", "/team/shares/([%w_]+)/stream", function(req, id)
    local no, body, headers = follower_only(req, id)
    if no then return no, body, headers end
    local q = C.parse_query(req.query)
    local channel, why, code = M.stream(C, id, (req.headers and req.headers["last-event-id"]) or q.cursor, req.token_id)
    if not channel then return respond(code or 404, { error = why }) end
    return "stream", channel
  end, "SSE: a share's messages after ?cursor= (or Last-Event-ID), then its turns as they are written: "
    .. "share, message {seq, role, text}, live, turn, delta {text}, tool {name}, reset, end {reason}")

  C.route("GET", "/team/shares/([%w_]+)/events", function(req, id)
    local no, body, headers = follower_only(req, id)
    if no then return no, body, headers end
    local q = C.parse_query(req.query)
    local res, why, code = M.events(id, q.cursor, q.limit)
    if not res then return respond(code or 404, { error = why }) end
    local wait = math.min(math.max(0, tonumber(q.wait) or 0), M.EVENTS_WAIT_MAX)
    if wait > 0 and #res.events == 0 and type(req.reply) == "userdata" then
      return M.hold(req.reply, id, res.cursor, q.limit, wait)
    end
    return respond(200, res)
  end, "a share's events after ?cursor= (a message index); ?wait=S holds the request (up to "
    .. M.EVENTS_WAIT_MAX .. " s) until there is one: -> {events:[{seq, role, text, content}], cursor, more, status}")

  C.route("POST", "/team/secrets", function(req)
    local pid = caller(req)
    if not pid then return respond(403, { error = "this key names no principal", code = "forbidden" }) end
    local b = body_of(req)
    if not b or type(b.box_key) ~= "string" then
      return respond(400, { error = "body is {box_key}: the caller's public box key", code = "bad_request" })
    end
    local TS = require("teamsecrets")
    if not TS.can_travel() then
      return respond(501, { error = "this hub cannot carry team secrets", code = "unsupported" })
    end
    return respond(200, { principal = pid, secrets = arr(TS.sealed_for(pid, b.box_key)) })
  end, "the team secrets the caller's teams may use, each sealed to its {box_key} -> "
    .. "{secrets:[{name, teams, blob}]}; no value is readable on the way")
end

-- ---- the client: a hub's member, and a follower ----------------------------------------

local function state_path() return bog.userdir and (bog.userdir .. "/team/hub.json") or nil end

function M.state()
  local p = state_path()
  local raw = p and require("util").read_file(p)
  local okj, t = pcall(json.decode, raw or "")
  if not okj or type(t) ~= "table" then t = {} end
  t.marks = type(t.marks) == "table" and t.marks or {}
  t.follows = type(t.follows) == "table" and t.follows or {}
  return t
end

-- The file holds keys: 0600 from before anything is in it, in a 0700
-- directory, renamed into place.
function M.save_state(t)
  local p = state_path()
  if not p then return nil, "no user directory" end
  local d = p:match("^(.*)/[^/]+$")
  sys.mkdir_p(d)
  pcall(sys.chmod, d, 448)
  local tmp = p .. ".tmp"
  local f, why = io.open(tmp, "w")
  if not f then return nil, why end
  pcall(sys.chmod, tmp, 384)
  f:write(json.encode(t)); f:close()
  local ok, rerr = os.rename(tmp, p)
  if not ok then return nil, rerr end
  return true
end

-- url_code("http://h:p/#join=CODE", "join") -> base, code
function M.split_url(u, what)
  local base, code = tostring(u or ""):match("^(.-)/?#" .. what .. "=([%w_%-]+)$")
  return base, code
end

local function conn(base, token)
  local T = require("threadcli")
  local host, port = T.parse_url(base)
  if not host then return nil, "the hub URL must be http://HOST:PORT" end
  return T.new_conn({ tcp = { host = host, port = port }, token = token, where = base })
end

-- Run fn inside the scheduler: the HTTP client parks its coroutine on the
-- loop, which only a scheduled actor can do.
local function run_sched(fn)
  if coroutine.isyieldable() then return fn() end
  bog.sched = bog.sched or require("sched")
  local res
  local name = "teamhub:cli:" .. tostring(os.clock())
  bog.sched.add(name, coroutine.create(function()
    local ok, a, b = xpcall(fn, debug.traceback)
    if ok then res = { a, b } else res = { nil, a } end
  end))
  bog.sched.run({ should_stop = function() return bog.sched.by_id[name] == nil end })
  -- the length is given: a failure is { nil, why }, whose # may be 0
  return table.unpack(res or { nil, "the client did not finish" }, 1, 2)
end

local function call(c, method, path, body)
  local status, dec = c:call(method, path, body, 30000)
  if not status then return nil, "cannot reach " .. tostring(c.where) .. ": " .. tostring(type(dec) == "table" and dec.message or dec) end
  if status < 200 or status >= 300 then
    return nil, (type(dec) == "table" and dec.error or ("HTTP " .. status)) .. " (HTTP " .. status .. ")"
  end
  return dec
end

-- The hub decides which of its teams a member is in; this machine mirrors
-- that, so what a sync pulls is visible here by the same rule (access.visible)
-- that the hub used to send it. Only teams this mirror added are ever left:
-- a membership made here by hand is not the hub's to take away.
local function mirror_teams(st, pid, teams)
  local had, prev, tracked = {}, {}, {}
  for _, t in ipairs(A.teams(pid)) do had[t] = true end
  for _, t in ipairs(type(st.teams) == "table" and st.teams or {}) do prev[t] = true end
  local now = {}
  for _, t in ipairs(type(teams) == "table" and teams or {}) do
    if A.valid_team(t) then
      now[t] = true
      if not had[t] then A.join(pid, t); tracked[t] = true
      elseif prev[t] then tracked[t] = true end
    end
  end
  for t in pairs(prev) do
    if not now[t] then A.leave(pid, t) end
  end
  st.teams = A.team_list(tracked)
end

-- The hub knows this machine's person as `pid`, and what it sends is theirs to
-- see and theirs to answer. A machine that never said who its person is (no
-- BOGGART_PRINCIPAL, no setting) acts as the OS account, which is somebody
-- else to the access rule whenever the two names differ: everything pulled
-- was invisible and nothing written was pushed. It takes the invitation's
-- name; one that was set stays, and the caller says so.
-- -> "adopted" | the other principal this machine acts as | nil (the same)
local function be_principal(st, pid)
  local P = require("principals")
  local was = P.local_id()
  if was == pid or P.kind_of(pid) ~= "human" then return was ~= pid and was or nil end
  local env, set = os.getenv("BOGGART_PRINCIPAL"), bog.store.kv_get(P.SETTING)
  if (env and env ~= "") or (type(set) == "string" and set ~= "" and set ~= st.adopted) then return was end
  bog.store.kv_set(P.SETTING, pid)
  st.adopted = pid
  return "adopted"
end

-- join_hub(url#join=CODE, label?) -> { principal, teams, url, adopted?, acting? }
function M.join_hub(u, label)
  local base, code = M.split_url(u, "join")
  if not base then return nil, "a join link looks like http://HOST:PORT/#join=CODE" end
  return run_sched(function()
    local c, cerr = conn(base, code)
    if not c then return nil, cerr end
    local res, why = call(c, "POST", "/team/join", { label = label })
    if not res then return nil, why end
    local st = M.state()
    st.url, st.token, st.principal, st.token_id = base, res.token, res.principal, res.id
    st.marks = {}
    mirror_teams(st, res.principal, res.teams)
    local as = be_principal(st, res.principal)
    local ok, serr = M.save_state(st)
    if not ok then return nil, serr end
    return { principal = res.principal, teams = res.teams, url = base,
      adopted = as == "adopted" or nil, acting = as ~= "adopted" and as or nil }
  end)
end

-- sync(root?) -> { pushed, have, rejected, pulled, refused, watermark }. Push first:
-- this site's own new versions, by local arrival number; then pull from the
-- hub's watermark until it has nothing more. A version that came from the
-- hub is logged as such and never sent back; a version someone else wrote
-- (it came by git) is theirs to push.
--
-- A version refused here (check above) or withheld by the hub is listed in
-- `refused` and asked for again by the next sync: a key recorded since, or a
-- file put back, lets it in. One that a newer version here has replaced no
-- longer matters and is left out. At most REFUSED_MAX are remembered.
--
-- A hub that went back to an older copy says reset (M.since): everything is
-- pulled from the beginning, which brings only what is not here, and this
-- site's own versions are offered again, since the hub may have lost them.
M.REFUSED_MAX = 50

-- Whether this folder has a newer version than the refused one, that reads.
local function replaced(root, r)
  if not (moot.valid_scope(r.scope) and moot.KINDS[r.kind or 0] and moot.valid_id(r.id) and type(r.ref) == "string") then return false end
  local dir = table.concat({ root, r.scope, r.kind, r.id }, "/")
  for _, f in ipairs(sys.stat(dir) == "dir" and sys.listdir(dir) or {}) do
    local ref = f:match("^(.+)%.json$")
    if ref and ref > r.ref and moot.read_file(dir .. "/" .. f, r.kind, r.id) then return true end
  end
  return false
end

function M.sync(root)
  root = root or moot.root()
  local st = M.state()
  if not (st.url and st.token) then return nil, "not joined to a hub (boggart team hub join URL)" end
  local mark = st.marks[root] or {}
  return run_sched(function()
    local c, cerr = conn(st.url, st.token)
    if not c then return nil, cerr end
    local out = { pushed = 0, have = 0, rejected = {}, pulled = 0, refused = {} }
    local refused = {}
    -- a page of the hub's answer: keep what is good, note what is not
    local function take(res)
      for _, w in ipairs(type(res.withheld) == "table" and res.withheld or {}) do
        if type(w) ~= "table" then w = {} end
        refused[#refused + 1] = { scope = w.scope, kind = w.kind, id = w.id, ref = w.ref, seq = w.seq,
          error = "the hub refuses its own copy: " .. tostring(w.error) }
      end
      for _, v in ipairs(res.versions or {}) do
        if type(v) ~= "table" then v = {} end
        local art = v.art
        local why, got = check(v.scope, art), nil
        if not why then got, why = put(root, v.scope, art, "hub") end
        if got == "added" then out.pulled = out.pulled + 1
        elseif not got then
          local a = type(art) == "table" and art or {}
          refused[#refused + 1] = { scope = v.scope, kind = a.kind, id = a.id,
            ref = tostring(a.hlc) .. "-" .. tostring(a.site), seq = v.seq, error = why }
        end
      end
      local left, again = {}, {}
      for _, r in ipairs(refused) do
        if not replaced(root, r) then
          left[#left + 1] = r
          if #again < M.REFUSED_MAX then again[#again + 1] = math.tointeger(r.seq) end
        end
      end
      refused, mark.refused = left, arr(again)
    end
    local me, merr = call(c, "GET", "/team/whoami")
    if not me then return nil, merr end
    mirror_teams(st, st.principal, me.teams)
    M.save_state(st)
    out.teams = arr(st.teams)
    local _, read = M.index(root)
    -- all: also what this person wrote on another machine and has here from the hub
    local function push(all)
      local push_from = math.tointeger(mark.push or 0) or 0
      while true do
        local rows = db():query("SELECT seq,scope,kind,id,ref,from_principal FROM team_log WHERE root=? AND seq>? "
          .. (all and "" or "AND origin='local' ") .. "ORDER BY seq LIMIT ?", { root, push_from, M.PUSH_MAX })
        if #rows == 0 then return nil end
        local batch = {}
        for _, r in ipairs(rows) do
          if r.from_principal == st.principal then
            local a, why = read(r)
            if a then batch[#batch + 1] = { scope = r.scope, art = a }
            elseif why and not all then
              out.refused[#out.refused + 1] = { scope = r.scope, kind = r.kind, id = r.id, ref = r.ref, error = "not sent: " .. why }
            end
          end
        end
        if #batch > 0 then
          local res, why = call(c, "POST", "/team/artifacts", { versions = batch })
          if not res then return why end
          out.pushed = out.pushed + (res.accepted or 0)
          out.have = out.have + (res.have or 0)
          for _, r in ipairs(res.rejected or {}) do out.rejected[#out.rejected + 1] = r end
        end
        push_from = rows[#rows].seq
        mark.push = push_from
        st.marks[root] = mark
        M.save_state(st)
      end
    end
    local failed = not mark.again and push()
    if failed then return nil, failed end
    for _, seq in ipairs(type(mark.refused) == "table" and mark.refused or {}) do
      seq = math.tointeger(seq) or 1
      local res, why = call(c, "GET", "/team/artifacts?since=" .. (seq - 1) .. "&limit=1")
      if not res then return nil, why end
      take(res)
    end
    local since = math.tointeger(mark.pull or 0) or 0
    for _ = 1, 10000 do
      local res, why = call(c, "GET", "/team/artifacts?since=" .. since .. "&limit=" .. M.PULL_LIMIT
        .. (type(mark.at) == "string" and "&at=" .. mark.at or ""))
      if not res then return nil, why end
      if res.reset == true then
        if out.reset then return nil, "the hub went back to an older copy twice during this sync" end
        out.reset, refused, mark.again = true, {}, true
      end
      take(res)
      since = math.tointeger(res.watermark) or since
      mark.pull = since
      mark.at = type(res.at) == "string" and res.at:match("^%x+$") or nil
      st.marks[root] = mark
      M.save_state(st)
      if not res.more then break end
    end
    if mark.again then      -- also one that an earlier sync did not finish
      mark.push = 0
      failed = push(true)
      if failed then return nil, failed end
      mark.again = nil
      M.save_state(st)
    end
    moot.invalidate()
    out.watermark = since
    -- what the hub sent is shown to a person: no control bytes, nothing long
    local function clean(x) return (tostring(x):gsub("%c", " "):sub(1, 200)) end
    for i, r in ipairs(refused) do
      if i > M.REFUSED_MAX then out.refused_more = #refused - M.REFUSED_MAX; break end
      out.refused[#out.refused + 1] = { scope = clean(r.scope), kind = clean(r.kind), id = clean(r.id),
        ref = clean(r.ref), error = clean(r.error) }
    end
    -- handoffs that arrived, and answers to ours, reach the inbox now rather
    -- than at its next read
    local okh, hres = pcall(require("handoff").import, { root = root })
    out.handoffs = okh and { added = hres.added, answered = hres.answered,
      ignored = #hres.ignored > 0 and hres.ignored or nil } or { error = tostring(hres) }
    out.secrets = M.take_secrets(c, st)
    return out
  end)
end

-- take_secrets(conn, state) -> { names } | { error }: ask the hub for the
-- team secrets this member may use and open each into the local store. A
-- secret the hub delivered before and no longer does (the member left the
-- team, or it was removed) is removed here too; one set by hand is left.
function M.take_secrets(c, st)
  local TS = require("teamsecrets")
  if not TS.can_travel() then return { error = "this build cannot carry team secrets" } end
  local key, kerr = TS.box_key(st.principal)
  if not key then return { error = kerr } end
  local res, why = call(c, "POST", "/team/secrets", { box_key = key })
  if not res then return { error = why } end
  local names, now, failed = {}, {}, {}
  for _, it in ipairs(type(res.secrets) == "table" and res.secrets or {}) do
    local ok, oerr = TS.open(st.principal, it)
    if ok then names[#names + 1] = it.name; now[it.name] = true
    else failed[#failed + 1] = { name = it.name, error = oerr } end
  end
  for _, n in ipairs(type(st.secrets) == "table" and st.secrets or {}) do
    if not now[n] then TS.remove(n) end
  end
  table.sort(names)
  st.secrets = names
  M.save_state(st)
  return { names = arr(names), failed = #failed > 0 and failed or nil }
end

-- follow_once(target) -> events, info. target is a follow link (accepted
-- here, once) or a share id already followed from this machine; the cursor
-- is kept, so the next call continues where this one stopped.
function M.follow_once(target, opts)
  opts = opts or {}
  return run_sched(function()
    local st = M.state()
    local f
    local base, code = M.split_url(target, "follow")
    if base then
      local c, cerr = conn(base, code)
      if not c then return nil, cerr end
      local res, why = call(c, "POST", "/team/follow", { label = opts.label })
      if not res then return nil, why end
      f = { url = base, token = res.token, share = res.share, session_id = res.session_id, cursor = res.cursor }
      st.follows[res.share] = f
      M.save_state(st)
    else
      f = st.follows[tostring(target)]
      if not f then return nil, "not following " .. tostring(target) .. " (give the #follow= link)" end
    end
    local c, cerr = conn(f.url, f.token)
    if not c then return nil, cerr end
    local events = {}
    local info
    for _ = 1, 1000 do
      local wait = (#events == 0 and tonumber(opts.wait)) and math.floor(tonumber(opts.wait)) or 0
      local res, why = call(c, "GET", "/team/shares/" .. f.share .. "/events?cursor=" .. math.floor(f.cursor or 0)
        .. (wait > 0 and ("&wait=" .. wait) or ""))
      if not res then return nil, why end
      for _, e in ipairs(res.events or {}) do events[#events + 1] = e end
      f.cursor = res.cursor
      info = res
      if not res.more then break end
    end
    st = M.state()
    st.follows[f.share] = f
    M.save_state(st)
    return events, info
  end)
end

-- ---- CLI: boggart team hub|sync|follow|shares --------------------------------------------

M.USAGE = [[
usage: boggart team hub invite PRINCIPAL [--team T1,T2] [--ttl S] [--url URL]
       boggart team hub join URL#join=CODE [--label TEXT]
       boggart team hub status [--json]
       boggart team hub leave
       boggart team sync [--json]
       boggart team share-session SESSION_ID [--from-now] [--ttl S] [--url URL]
       boggart team shares [--json]
       boggart team unshare SHARE_ID
       boggart team follow URL#follow=CODE | SHARE_ID [--once] [--timeout S] [--json]

  On a hub (a machine running `boggart serve`), `hub invite` and
  `share-session` print a one-time link. On a member's machine, `hub join`
  accepts the link and keeps the key it returns; `sync` pushes this
  repository's new .boggart/team versions and pulls what the hub has.]]

local function print_events(events, as_json, out)
  for _, e in ipairs(events) do
    if as_json then out[#out + 1] = json.encode({ seq = e.seq, role = e.role, text = e.text })
    else out[#out + 1] = string.format("[%d] %s: %s", e.seq, tostring(e.role), tostring(e.text)) end
  end
end

function M.cli(verb, rest, flags)
  if verb == "hub" then
    local sub = rest[1]
    if sub == "invite" then
      local inv, why = M.invite({ principal = rest[2], teams = flags.team, ttl_s = flags.ttl,
                                  url = flags.url or require("servetokens").listener_url() })
      if not inv then return "team hub: " .. tostring(why), 1 end
      if flags.json then return json.encode(inv), 0 end
      return table.concat({
        "invitation for " .. inv.principal .. (#inv.teams > 0 and (" into " .. table.concat(inv.teams, ", ")) or "")
          .. " (one use, expires " .. os.date("!%Y-%m-%dT%H:%M:%SZ", inv.expires_at) .. "):",
        "  " .. (inv.url or ("<hub url>/#join=" .. inv.code)),
        "accept on their machine: boggart team hub join '<that link>'",
        "cancel: boggart serve tokens rm " .. inv.id }, "\n"), 0
    elseif sub == "join" then
      if not rest[2] then return M.USAGE, 2 end
      local res, why = M.join_hub(rest[2], flags.label)
      if not res then return "team hub join: " .. tostring(why), 1 end
      if flags.json then return json.encode(res), 0 end
      return "joined " .. res.url .. " as " .. tostring(res.principal)
        .. (type(res.teams) == "table" and #res.teams > 0 and (" (" .. table.concat(res.teams, ", ") .. ")") or "")
        .. (res.adopted and ("\nthis machine now acts as " .. res.principal .. " (boggart team hub leave undoes it)") or "")
        .. (res.acting and ("\nbut this machine acts as " .. res.acting .. ", who sees none of it and whose work a sync "
          .. "does not send: set BOGGART_PRINCIPAL=" .. res.principal) or ""), 0
    elseif sub == "status" then
      local st = M.state()
      local view = { url = st.url, principal = st.principal, token_id = st.token_id, marks = st.marks }
      if flags.json then return json.encode(view), 0 end
      if not st.url then return "not joined to a hub", 0 end
      return "hub " .. st.url .. " as " .. tostring(st.principal) .. " (key " .. tostring(st.token_id) .. ")", 0
    elseif sub == "leave" then
      local st = M.state()
      if st.principal then mirror_teams(st, st.principal, {}) end
      -- what the hub delivered goes with it; a secret set here by hand stays
      for _, n in ipairs(type(st.secrets) == "table" and st.secrets or {}) do require("teamsecrets").remove(n) end
      st.secrets = nil
      -- the name the join gave this machine, unless it was changed since
      local P = require("principals")
      if st.adopted and bog.store.kv_get(P.SETTING) == st.adopted then bog.store.kv_del(P.SETTING) end
      st.adopted = nil
      st.url, st.token, st.principal, st.token_id, st.marks, st.teams = nil, nil, nil, nil, {}, nil
      local ok, why = M.save_state(st)
      if not ok then return "team hub leave: " .. tostring(why), 1 end
      return "left the hub (its owner can revoke the key: boggart serve tokens rm ID)", 0
    end
    return M.USAGE, 2
  elseif verb == "sync" then
    local res, why = M.sync()
    if not res then return "team sync: " .. tostring(why), 1 end
    if flags.json then
      res.rejected, res.refused = arr(res.rejected), arr(res.refused)
      return json.encode(res), #res.rejected + #res.refused > 0 and 1 or 0
    end
    local lines = { string.format("pushed %d (%d already there), pulled %d; watermark %d",
      res.pushed, res.have, res.pulled, res.watermark or 0) }
    if res.reset then
      lines[#lines + 1] = "the hub went back to an older copy: everything was compared again, and what you wrote was sent again"
    end
    for _, r in ipairs(res.rejected) do lines[#lines + 1] = "  rejected " .. tostring(r.ref) .. ": " .. tostring(r.error) end
    for _, r in ipairs(res.refused) do
      lines[#lines + 1] = "  refused " .. r.scope .. "/" .. r.kind .. "/" .. r.id .. " " .. r.ref .. ": " .. r.error
    end
    if res.refused_more then lines[#lines + 1] = "  and " .. res.refused_more .. " more refused, which the next sync will not ask for" end
    local ho = res.handoffs or {}
    if ho.error then lines[#lines + 1] = "handoffs not read: " .. tostring(ho.error)
    elseif (ho.added or 0) + (ho.answered or 0) > 0 then
      lines[#lines + 1] = string.format("handoffs: %d new, %d answered", ho.added, ho.answered)
    end
    for _, g in ipairs(ho.ignored or {}) do lines[#lines + 1] = "  handoff " .. tostring(g.id) .. ": " .. tostring(g.error) end
    local sec = res.secrets or {}
    if sec.error then lines[#lines + 1] = "team secrets not delivered: " .. tostring(sec.error)
    elseif sec.names and #sec.names > 0 then lines[#lines + 1] = "team secrets: " .. table.concat(sec.names, ", ") end
    for _, f in ipairs(sec.failed or {}) do lines[#lines + 1] = "  secret " .. tostring(f.name) .. ": " .. tostring(f.error) end
    return table.concat(lines, "\n"), #res.rejected + #res.refused > 0 and 1 or 0
  elseif verb == "share-session" then
    local inv, why = M.share({ session_id = rest[1], from_now = flags["from-now"], ttl_s = flags.ttl,
                               url = flags.url or require("servetokens").listener_url() })
    if not inv then return "team share-session: " .. tostring(why), 1 end
    if flags.json then return json.encode(inv), 0 end
    return table.concat({
      "share " .. inv.share .. " of session " .. inv.session_id .. " from message " .. inv.cursor
        .. " (read-only, one follower per link, expires " .. os.date("!%Y-%m-%dT%H:%M:%SZ", inv.expires_at) .. "):",
      "  " .. (inv.url or ("<hub url>/#follow=" .. inv.code)),
      "follow: boggart team follow '<that link>'",
      "end it: boggart team unshare " .. inv.share }, "\n"), 0
  elseif verb == "shares" then
    local list = M.shares()
    if flags.json then return json.encode(arr(list)), 0 end
    if #list == 0 then return "no session shares", 0 end
    local out = {}
    for _, r in ipairs(list) do
      out[#out + 1] = string.format("%-20s session %-6s %-8s followers %d", r.id, tostring(r.session_id), r.state, r.followers)
    end
    return table.concat(out, "\n"), 0
  elseif verb == "unshare" then
    if not rest[1] then return M.USAGE, 2 end
    local row, why = M.revoke(rest[1])
    if not row then return "team unshare: " .. tostring(why), 1 end
    return "ended share " .. row.id, 0
  elseif verb == "follow" then
    local target = rest[1]
    if not target then return M.USAGE, 2 end
    local deadline = os.time() + (tonumber(flags.timeout) or 0)
    local function wait_for()
      if not flags.timeout then return M.FOLLOW_WAIT end
      return math.max(1, math.min(M.FOLLOW_WAIT, deadline - os.time()))
    end
    local first = true
    repeat
      -- After the first answer, each request waits on the hub for the next
      -- message, so a quiet session costs one request per FOLLOW_WAIT.
      local t0 = os.time()
      local events, info = M.follow_once(target, { label = flags.label, wait = (not first) and wait_for() or nil })
      if not events then return "team follow: " .. tostring(info), 1 end
      if first and info and not flags.json then
        io.stdout:write(string.format("following session %s (%s)\n", tostring(info.session_id), tostring(info.title or "")))
      end
      first = false
      local out = {}
      print_events(events, flags.json, out)
      if #out > 0 then io.stdout:write(table.concat(out, "\n"), "\n"); io.stdout:flush() end
      target = info and info.share or target
      if flags.once or os.time() >= deadline and flags.timeout then break end
      -- a hub from before ?wait= answers at once: do not spin on it
      if #events == 0 and os.time() - t0 < 1 then require("proc").sleep(1) end
    until false
    return "", 0
  end
  return nil
end

return M
