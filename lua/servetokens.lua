-- servetokens.lua -- scoped, revocable serve tokens and one-time pairing codes
-- (BMUX-217).
--
-- A serve listener has one token of its own (lua/control.lua, BMUX-175): the
-- key to everything, regenerated each start. This module adds tokens a person
-- hands to another client and can take back:
--
--   boggart serve pair [--scope read|write] [--ttl S]
--       a one-time pairing code, printed as a URL whose fragment carries it
--       (a fragment never reaches a server or its logs). The client redeems it
--       once with POST /pair (Authorization: Bearer <code>) and gets a token of
--       that scope back. The code works once and expires after --ttl seconds
--       (default 600): every wait has a deadline.
--   boggart serve tokens [list]          id, scope, label, created -- never a secret
--   boggart serve tokens rm <id>         revoked: that token's next request is a 401
--
-- Scopes: "read" may only GET/HEAD; "write" may also POST but may not change a
-- permission mode or answer an approval "always" (a lasting rule); it may
-- allow or deny the one call (the scoped-client rule, control.mode_changing).
-- A pairing code may only redeem itself.
--
-- Storage: $BOGGART_HOME/serve/tokens.json, 0600 in a 0700 directory, holding
-- SHA-256 hashes only. A secret is shown once, when it is made, and never
-- written anywhere (a route that mints one answers past the invocation record,
-- control.route{sensitive}). The serve checks the file on every scoped request
-- and re-reads it whenever it changed, so a revocation made by another process
-- takes effect at once. Hashes are compared in constant time
-- (serve.verify_token, C). Every change is a read, an edit and a whole-file
-- write, so it runs under a lock shared by all processes of the home (locked).
local M = {}

local json = require "json"

M.PAIR_TTL = 600            -- seconds a pairing code lives by default
M.PAIR_TTL_MAX = 24 * 3600
M.SCOPES = { read = true, write = true }
-- Scopes a token can hold but a pairing code cannot grant: they only make
-- sense with a record that says whose they are (lua/teamhub.lua, BTEAM-22,
-- BTEAM-31). "team" is a principal's own key, reaching /team/ routes only;
-- "follow" reads one shared session's events and nothing else; "code" is a
-- server pane's, reaching POST /mcp/code only (lua/bmux/codetokens.lua).
M.TOKEN_SCOPES = { read = true, write = true, team = true, follow = true, code = true }
M.INVITE_TTL = 24 * 3600
M.INVITE_TTL_MAX = 30 * 24 * 3600

local override_dir
-- Tests point the store somewhere else.
function M.set_dir(dir) override_dir = dir end

local function dir()
  if override_dir then return override_dir end
  local base = bog and bog.userdir
  if not base then return nil end
  return base .. "/serve"
end
function M.path()
  local d = dir()
  return d and (d .. "/tokens.json") or nil
end

local function sha256(s)
  local h = require("hash_c")
  return h.sha256(s)
end
M.hash = sha256

local function secret(n)
  local s = serve and serve.token and serve.token(n or 24)
  if not s then error("no entropy source for a token", 0) end
  return s
end

local function ct_equal(a, b)
  if serve and serve.verify_token then return serve.verify_token(a, b) end
  if #a ~= #b then return false end
  local d = 0
  for i = 1, #a do d = d | (a:byte(i) ~ b:byte(i)) end
  return d == 0
end

-- load() -> list of records. A missing file is an empty list; an unreadable
-- or corrupt one is too (nothing it held can be trusted), never an error on
-- the request path.
function M.load()
  local p = M.path()
  if not p then return {} end
  local f = io.open(p, "r")
  if not f then return {} end
  local s = f:read("a"); f:close()
  local ok, t = pcall(json.decode, s)
  if not ok or type(t) ~= "table" or type(t.tokens) ~= "table" then return {} end
  local out = {}
  for _, r in ipairs(t.tokens) do
    if type(r) == "table" and type(r.id) == "string" and type(r.hash) == "string" then
      out[#out + 1] = r
    end
  end
  return out
end

-- save(list): written to a temp file made 0600 before anything is in it, then
-- renamed over the store. Expired pairing codes are dropped on the way.
function M.save(list)
  local d = M.path() and dir()
  if not d then return nil, "no user directory" end
  pcall(sys.mkdir_p, d)
  pcall(sys.chmod, d, 448)              -- 0700
  local now = os.time()
  local keep = {}
  for _, r in ipairs(list) do
    if not ((r.kind == "pair" or r.kind == "invite") and (r.expires_at or 0) <= now) then keep[#keep + 1] = r end
  end
  local p = M.path()
  local tmp = p .. ".tmp." .. secret(4)
  local f, why = io.open(tmp, "w")
  if not f then return nil, why end
  pcall(sys.chmod, tmp, 384)            -- 0600
  f:write(json.encode({ tokens = #keep > 0 and keep or json.array }))
  f:close()
  local ok, rerr = os.rename(tmp, p)
  if not ok then os.remove(tmp); return nil, rerr end
  return true
end

-- locked(fn, ...) -> fn's results | nil, why. One change to the store at a
-- time, across processes: a CLI pairing while the serve redeems must not write
-- back a list without the other's record. The lock is SQLite's own on an empty
-- database beside the store, so a process that dies holding it lets go; a
-- waiter gives up after the connection's busy timeout (5 s). fn never yields.
local function locked(fn, ...)
  local d = M.path() and dir()
  if not d then return nil, "no user directory" end
  pcall(sys.mkdir_p, d)
  pcall(sys.chmod, d, 448)              -- 0700
  local conn, why = db.open(d .. "/tokens.lock")
  if not conn then return nil, "cannot lock the token store: " .. tostring(why) end
  local okl, lerr = conn:exec("BEGIN IMMEDIATE")
  if not okl then conn:close(); return nil, "the token store is busy: " .. tostring(lerr) end
  local res = table.pack(pcall(fn, ...))
  conn:exec("ROLLBACK")
  conn:close()
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end
M.locked = locked        -- lua/webpush.lua keeps its own file under the same lock
-- a changer whose whole body holds the lock
local function changes(name)
  local fn = M[name]
  M[name] = function(...) return locked(fn, ...) end
end

local function new_id(list)
  for _ = 1, 16 do
    local id = "tok_" .. secret(4)
    local clash = false
    for _, r in ipairs(list) do if r.id == id then clash = true end end
    if not clash then return id end
  end
  error("could not pick a token id", 0)
end

local function public(r)
  return { id = r.id, kind = r.kind or "token", scope = r.scope, label = r.label,
    created_at = r.created_at, expires_at = r.expires_at, grants = r.grants,
    paired_from = r.paired_from, principal = r.principal, share = r.share, invite = r.invite,
    pane = r.pane, serve = r.serve, pid = r.pid }
end
M.public = public

-- mint(scope, label) -> secret, record. The secret is returned once.
function M.mint(scope, label, extra)
  if not M.TOKEN_SCOPES[scope] then return nil, "scope must be read, write, team, follow or code" end
  local list = M.load()
  local s = secret(24)
  local r = { id = new_id(list), kind = "token", scope = scope, hash = sha256(s),
    label = label, created_at = os.time() }
  for k, v in pairs(extra or {}) do r[k] = v end
  list[#list + 1] = r
  local ok, why = M.save(list)
  if not ok then return nil, why end
  return s, public(r)
end
changes("mint")

-- pair(scope, ttl) -> code, record: a one-time pairing code.
function M.pair(scope, ttl, label)
  if not M.SCOPES[scope] then return nil, "scope must be read or write" end
  ttl = tonumber(ttl) or M.PAIR_TTL
  if ttl ~= ttl or ttl < 1 then ttl = M.PAIR_TTL end
  ttl = math.min(math.floor(ttl), M.PAIR_TTL_MAX)
  local list = M.load()
  local code = secret(16)
  local now = os.time()
  local r = { id = new_id(list), kind = "pair", scope = "pair", grants = scope,
    hash = sha256(code), label = label, created_at = now, expires_at = now + ttl }
  list[#list + 1] = r
  local ok, why = M.save(list)
  if not ok then return nil, why end
  return code, public(r)
end
changes("pair")

-- invite(what, ttl, label) -> code, record: a one-time invitation. `what`
-- says what accepting it gives (lua/teamhub.lua reads it): {principal,
-- teams} to join a hub, {share} to follow a session. Like a pairing code it
-- is only a bearer for the one route that takes it, it works once, and every
-- one has a deadline.
function M.invite(what, ttl, label)
  if type(what) ~= "table" then return nil, "an invitation says what it grants" end
  ttl = tonumber(ttl) or M.INVITE_TTL
  if ttl ~= ttl or ttl < 1 then ttl = M.INVITE_TTL end
  ttl = math.min(math.floor(ttl), M.INVITE_TTL_MAX)
  local list = M.load()
  local code = secret(16)
  local now = os.time()
  local r = { id = new_id(list), kind = "invite", scope = "invite", invite = what,
    hash = sha256(code), label = label, created_at = now, expires_at = now + ttl }
  list[#list + 1] = r
  local ok, why = M.save(list)
  if not ok then return nil, why end
  return code, public(r)
end
changes("invite")

-- take(id, kind) -> record | nil, why: remove a one-time record and hand it
-- back, in one save, so of two acceptances only one finds it.
function M.take(id, kind)
  local list = M.load()
  local idx
  for i, r in ipairs(list) do
    if r.id == id and r.kind == kind then idx = i end
  end
  if not idx then return nil, "the invitation was already used or revoked" end
  local r = table.remove(list, idx)
  local ok, why = M.save(list)
  if not ok then return nil, why end
  if (r.expires_at or 0) <= os.time() then return nil, "the invitation has expired" end
  return public(r)
end
changes("take")

-- get(id) -> the public record of a token or code, never its hash.
function M.get(id)
  for _, r in ipairs(M.load()) do
    if r.id == id then return public(r) end
  end
  return nil
end

-- remove_where(pred) -> n: revoke every record pred(public record) accepts
-- (a revoked share takes its followers' tokens with it).
function M.remove_where(pred)
  local list, keep, n = M.load(), {}, 0
  for _, r in ipairs(list) do
    if pred(public(r)) then n = n + 1 else keep[#keep + 1] = r end
  end
  if n > 0 then
    local ok, why = M.save(keep)
    if not ok then return nil, why end
  end
  return n
end
changes("remove_where")

-- The verifier's view of the store, kept while the file is unchanged: a flood
-- of wrong bearers then costs a stat and a hash each, not a read and a JSON
-- decode. Every save renames a new file over the store, so its inode changes
-- with each write; mtime and size cover an edit in place. A revocation made by
-- another process is still seen on the next request.
local cache = { key = nil, list = nil }
local function stamp(p)
  local okc, uv = pcall(require, "uv")
  local st = okc and uv.fs_stat and uv.fs_stat(p)
  if not st then return nil end
  local mt = st.mtime or {}
  return table.concat({ tostring(st.ino), tostring(st.size), tostring(mt.sec), tostring(mt.nsec) }, ":")
end
local function load_cached()
  local p = M.path()
  if not p then return {} end
  local key = stamp(p)
  if not key then cache.key, cache.list = nil, nil; return M.load() end
  if cache.key == key and cache.path == p then return cache.list end
  local list = M.load()
  cache.key, cache.list, cache.path = key, list, p
  return list
end

-- Whose a token or an invitation is may not act any more (principals.refused).
local function refused(r)
  local P = require("principals")
  local who = r.principal or type(r.invite) == "table" and r.invite.principal or P.resolve("token", r.id)
  return who and P.refused(who) or nil
end

-- live(id) -> bool: is this token still good? For a connection that was opened
-- with it and is still open.
function M.live(id)
  for _, r in ipairs(load_cached()) do
    if r.id == id then return not (r.expires_at and r.expires_at <= os.time() or refused(r)) end
  end
  return false
end

-- verify(bearer) -> id, scope | nil. Called by the C listener for any bearer
-- that is not the listener's own token. Every record is compared (no early
-- exit on a match). One past its expiry is not accepted, nor one that belongs
-- to a principal who is suspended or expired.
function M.verify(bearer)
  if type(bearer) ~= "string" or bearer == "" then return nil end
  local h = sha256(bearer)
  local hit
  local now = os.time()
  for _, r in ipairs(load_cached()) do
    if ct_equal(r.hash, h) and not hit then hit = r end
  end
  if not hit then return nil end
  if hit.expires_at and hit.expires_at <= now or refused(hit) then return nil end
  if hit.kind == "pair" or hit.kind == "invite" then
    if not hit.expires_at then return nil end
    return hit.id, hit.kind
  end
  if not M.TOKEN_SCOPES[hit.scope] then return nil end
  -- a pane's token ends with the serve that has the pane, cleanly or not
  if hit.scope == "code" and hit.serve ~= require("perm").process_tag() then return nil end
  return hit.id, hit.scope
end

-- redeem(pair_id) -> secret, record | nil, why. The code is removed and the
-- token written in one save: the code cannot be redeemed twice.
function M.redeem(pair_id, label)
  local list = M.load()
  local idx
  for i, r in ipairs(list) do
    if r.id == pair_id and r.kind == "pair" then idx = i end
  end
  if not idx then return nil, "the pairing code was already used or revoked" end
  local p = table.remove(list, idx)
  if (p.expires_at or 0) <= os.time() then
    M.save(list)
    return nil, "the pairing code has expired"
  end
  local s = secret(24)
  local r = { id = new_id(list), kind = "token", scope = p.grants, hash = sha256(s),
    label = label or p.label, created_at = os.time(), paired_from = p.id }
  if not M.SCOPES[r.scope] then return nil, "the pairing code grants no valid scope" end
  list[#list + 1] = r
  local ok, why = M.save(list)
  if not ok then return nil, why end
  return s, public(r)
end
changes("redeem")

function M.list()
  local out, now = {}, os.time()
  for _, r in ipairs(M.load()) do
    if not ((r.kind == "pair" or r.kind == "invite") and (r.expires_at or 0) <= now) then out[#out + 1] = public(r) end
  end
  table.sort(out, function(a, b) return (a.created_at or 0) < (b.created_at or 0) end)
  return out
end

function M.rm(id)
  local list = M.load()
  for i, r in ipairs(list) do
    if r.id == id then
      table.remove(list, i)
      local ok, why = M.save(list)
      if not ok then return nil, why end
      return true
    end
  end
  return nil, "no token " .. tostring(id)
end
changes("rm")

-- Where the serve listens, for the printed pairing URL: --url, else the one
-- listener with a <port>.host file under $BOGGART_HOME/serve (BMUX-228).
local function find_listener()
  local d = dir()
  if not d then return nil end
  local okl, names = pcall(sys.listdir, d)
  if not okl or type(names) ~= "table" then return nil end
  local found = {}
  for _, n in ipairs(names) do
    local port = type(n) == "string" and n:match("^(%d+)%.host$")
    if port then
      local f = io.open(d .. "/" .. n, "r")
      local host = f and f:read("l"); if f then f:close() end
      if host and host ~= "" then
        found[#found + 1] = string.format(host:find(":") and "http://[%s]:%s" or "http://%s:%s", host, port)
      end
    end
  end
  if #found == 1 then return found[1] end
  return nil, #found
end

-- The listener's URL, when exactly one serve on this machine wrote one.
function M.listener_url() return (find_listener()) end

local USAGE = [[
usage: boggart serve pair [--scope read|write] [--ttl SECONDS] [--label TEXT] [--url URL]
       boggart serve tokens [list] [--json]
       boggart serve tokens rm <id>]]

-- cli(args) -> text, exit code
function M.cli(args)
  args = args or {}
  local verb = args[1]
  local opts, pos = {}, {}
  local i = 2
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then return USAGE, 0
    elseif a == "--json" then opts.json = true
    elseif (a == "--scope" or a == "--ttl" or a == "--label" or a == "--url") and args[i + 1] then
      opts[a:sub(3)] = args[i + 1]; i = i + 1
    elseif a:sub(1, 1) == "-" then return "serve: unknown option " .. a .. "\n" .. USAGE, 2
    else pos[#pos + 1] = a end
    i = i + 1
  end
  if verb == "pair" then
    local scope = opts.scope or "read"
    if not M.SCOPES[scope] then return "serve pair: --scope must be read or write", 2 end
    local code, rec = M.pair(scope, opts.ttl, opts.label)
    if not code then return "serve pair: " .. tostring(rec), 1 end
    local base = opts.url
    if not base then
      local n
      base, n = find_listener()
      if not base then
        base = "http://127.0.0.1:<port>"
        if n and n > 1 then base = base .. "  (several serves are running: pass --url)" end
      end
    end
    base = tostring(base):gsub("/+$", "")
    local lines = {
      "pairing link (one use, " .. rec.grants .. " scope, expires in "
        .. tostring(rec.expires_at - rec.created_at) .. " s):",
      "  " .. base .. "/#pair=" .. code,
      "redeem: curl -X POST -H 'Authorization: Bearer <code>' " .. base .. "/pair",
      "pairing id: " .. rec.id .. "   (boggart serve tokens rm " .. rec.id .. " cancels it)",
    }
    if opts.json then
      return json.encode({ url = base .. "/#pair=" .. code, id = rec.id, scope = rec.grants,
        expires_at = rec.expires_at }), 0
    end
    return table.concat(lines, "\n"), 0
  elseif verb == "tokens" then
    local sub = pos[1] or "list"
    if sub == "list" or sub == "ls" then
      local list = M.list()
      if opts.json then return json.encode({ tokens = #list > 0 and list or json.array }), 0 end
      if #list == 0 then return "no scoped tokens", 0 end
      local out = {}
      for _, r in ipairs(list) do
        out[#out + 1] = string.format("%-14s %-6s %-5s %s%s", r.id, r.kind, r.kind == "pair" and r.grants or r.scope,
          os.date("!%Y-%m-%dT%H:%M:%SZ", r.created_at or 0), (r.label and ("  " .. r.label) or "")
            .. (r.principal and "  " .. r.principal or "")
            .. (r.kind == "token" and r.expires_at and os.date("!  until %Y-%m-%dT%H:%M:%SZ", r.expires_at) or ""))
      end
      return table.concat(out, "\n"), 0
    elseif sub == "rm" or sub == "revoke" then
      if not pos[2] then return "serve tokens rm: name a token id\n" .. USAGE, 2 end
      local ok, why = M.rm(pos[2])
      if not ok then return "serve tokens rm: " .. tostring(why), 1 end
      return "revoked " .. pos[2], 0
    end
    return USAGE, 2
  end
  return USAGE, 2
end

return M
