-- moot.lua -- team artifacts and their file/git binding (BTEAM-9, BTEAM-17,
-- BTEAM-73). docs/moot.md is the spec; this is the binding.
--
-- An artifact is one JSON object {v, kind, id, from, to, hlc, site, prev,
-- merged, deleted, body, sig}. Under <repo>/.boggart/team/ each VERSION is
-- its own file:
--
--   <scope>/<kind>/<id>/<hlc>-<site>.json      scope = a team name | _private
--
-- A site only ever adds files; it never rewrites one. That is what makes git
-- the transport: two clones that both changed things add different files,
-- and a pull merges them without a conflict for git to report. Deciding what
-- the artifact IS from its versions happens here, at read:
--
--   * a scope holds the artifact when its newest version there is not a
--     tombstone; the scopes that hold it are its teams (_private: none);
--   * heads are the live versions no other version names as prev or merged;
--     the newest head (hlc, then site) is the body, the others are reported
--     as conflicts rather than dropped -- concurrent edits are both kept.
--
-- The HLC (hybrid logical clock) is wall milliseconds plus a counter, raised
-- past every hlc this site has read, so an edit made after pulling someone's
-- version always sorts after it even when the two clocks disagree.
--
-- Signatures: a version written here is signed by its author (`from`) with
-- the principal's P-256 key (the one signed skill-packs use, src/lauth.c),
-- when this build has ECDSA. sig is "p256:<public key hex>:<signature hex>"
-- over "boggart-moot/1\n" .. the canonical JSON of every other field. At read
-- a version whose sig does not verify, or that is signed with a key other
-- than the one recorded for its author, is ignored like any malformed file:
-- it claims an author it cannot prove. An unsigned version (an older writer,
-- a build without ECDSA) is still read, and reported unsigned; setting kv
-- team.require_signed refuses unsigned versions from any author whose key is
-- recorded, which closes forgery by leaving the signature off.
--
-- Who sees what is lua/access.lua's rule; read() and everything built on it
-- (the skill loader, `boggart team artifacts`) serve only what the principal
-- may see. Bodies are data (JSON), never code: a team skill carries
-- instructions and tool names, not tool bodies. The one kind that carries tool
-- bodies is domainpack, and nothing here loads it: it is installed by name
-- (lua/domainpack.lua) and runs at its signer's trust tier (lua/packtrust.lua).
local json = require("json")
local A = require("access")
local M = {}

M.VERSION = 1
M.PRIVATE = "_private"
M.KINDS = { skill = true, role = true, agent = true, mcp = true, handoff = true, memory = true, note = true,
            project = true, review = true, domainpack = true }
M.MAX_BYTES = 1024 * 1024
M.CACHE_S = 2

local function store()
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get and st.kv_set) then return nil end
  return st
end

local function valid_id(id)
  return type(id) == "string" and #id <= 128 and id:match("^[%w][%w_.-]*$") ~= nil
end
M.valid_id = valid_id

function M.valid_scope(s) return s == M.PRIVATE or A.valid_team(s) end

-- ---- site and clock -------------------------------------------------------------

local site_cache
local function random_hex(n)
  local f = io.open("/dev/urandom", "rb")
  if f then
    local b = f:read(n); f:close()
    if b and #b == n then return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end
  end
  math.randomseed(os.time() + (sys and sys.pid and sys.pid() or 0))
  local out = {}
  for i = 1, n do out[i] = string.format("%02x", math.random(0, 255)) end
  return table.concat(out)
end

-- This store's site id: made once, kept in kv, so every version this
-- machine writes names the same site.
function M.site()
  local st = store()
  local v = st and st.kv_get("moot.site")
  if type(v) == "string" and v:match("^%x+$") then return v end
  site_cache = site_cache or random_hex(6)
  if st then st.kv_set("moot.site", site_cache) end
  return site_cache
end

local function hlc_parse(h)
  local pt, c = tostring(h or ""):match("^(%d+)%.(%d+)$")
  if not pt then return nil end
  return tonumber(pt), tonumber(c)
end
local function hlc_fmt(pt, c) return string.format("%015d.%06d", pt, c) end
M.hlc_parse = hlc_parse

local last_pt, last_c = 0, 0
local function load_clock()
  local st = store()
  local pt, c = hlc_parse(st and st.kv_get("moot.hlc"))
  if pt and (pt > last_pt or (pt == last_pt and c > last_c)) then last_pt, last_c = pt, c end
end

-- Raise the clock past a version this site has seen.
function M.hlc_observe(h)
  local pt, c = hlc_parse(h)
  if pt and (pt > last_pt or (pt == last_pt and c > last_c)) then last_pt, last_c = pt, c end
end

-- In real milliseconds: with whole seconds, which of two machines wrote last
-- within one second was decided by their site ids.
local function wall()
  local ok, uv = pcall(require, "uv")
  local s, us
  if ok and uv.gettimeofday then s, us = uv.gettimeofday() end
  return s and s * 1000 + us // 1000 or os.time() * 1000
end

function M.hlc_now(wall_ms)
  load_clock()
  local pt = wall_ms or wall()
  if pt > last_pt then last_pt, last_c = pt, 0 else last_c = last_c + 1 end
  local h = hlc_fmt(last_pt, last_c)
  local st = store()
  if st then st.kv_set("moot.hlc", h) end
  return h
end

-- A version's ref, and its file name without .json. Orders like the hlc, then
-- the site, which breaks a tie between two sites at the same instant the same
-- way on every machine.
function M.ref(a) return a.hlc .. "-" .. a.site end

-- ---- the artifact ------------------------------------------------------------------

-- validate(a) -> nil | reason
function M.validate(a)
  if type(a) ~= "table" then return "an artifact is an object" end
  if a.v ~= M.VERSION then return "unknown artifact version " .. tostring(a.v) end
  if not M.KINDS[a.kind] then return "unknown kind '" .. tostring(a.kind) .. "'" end
  if not valid_id(a.id) then return "bad id" end
  local P = require("principals")
  if type(a.from) ~= "string" or P.normalize(a.from) ~= a.from then return "bad from" end
  if a.to ~= nil and a.to ~= "*" and (type(a.to) ~= "string" or P.normalize(a.to) ~= a.to) then return "bad to" end
  if not hlc_parse(a.hlc) then return "bad hlc" end
  if type(a.site) ~= "string" or not a.site:match("^%x+$") or #a.site > 32 then return "bad site" end
  if a.prev ~= nil and type(a.prev) ~= "string" then return "bad prev" end
  if a.merged ~= nil and type(a.merged) ~= "table" then return "bad merged" end
  if a.deleted then
    if a.body ~= nil then return "a tombstone has no body" end
  elseif type(a.body) ~= "table" then
    return "a body is an object"
  end
  if a.sig ~= nil and type(a.sig) ~= "string" then return "bad sig" end
  return nil
end

-- ---- signatures --------------------------------------------------------------------

M.SIG_PREFIX = "p256:"

local function auth_c() return rawget(_G, "auth") end
function M.can_sign() local a = auth_c(); return a ~= nil and a.sign ~= nil and a.verify ~= nil end

-- The bytes a sig covers. Encoded, decoded and encoded again so the signer
-- and every reader hash the same text: json sorts keys, and a number that
-- does not survive a round trip unchanged (a long float) is settled by the
-- first one, which is what readers decode.
function M.sig_message(a)
  local t = {}
  for k, x in pairs(a) do if k ~= "sig" then t[k] = x end end
  return "boggart-moot/1\n" .. json.encode(json.decode(json.encode(t)))
end

local function kv(k)
  local st = store()
  if not st then return nil end
  local ok, v = pcall(st.kv_get, k)
  return ok and v or nil
end

-- A scan reads every version in the folder and a hub scans on each pull, so a
-- signature that was good is remembered: by the hash of the key, the signature
-- and the text it covers, which is all that verify() is given. Whose key it is
-- is asked every time.
local good_sigs, n_good = {}, 0
M.MAX_GOOD_SIGS = 20000
local function verified(au, key, message, sig)
  local okh, h = pcall(require, "hash_c")
  local id = okh and type(h) == "table" and h.sha256 and h.sha256(key .. ":" .. sig .. "\n" .. message) or nil
  if id and good_sigs[id] then return true end
  if not au.verify(key, message, sig) then return false end
  if id then
    if n_good >= M.MAX_GOOD_SIGS then good_sigs, n_good = {}, 0 end
    good_sigs[id], n_good = true, n_good + 1
  end
  return true
end

-- check_sig(a) -> status | nil, why. status: "unsigned", "signed" (a good
-- signature by a key nobody recorded for the author) or "trusted" (by the
-- key recorded for the author, lua/skillpack.lua's signing_key:<principal>).
function M.check_sig(a)
  local SP = require("skillpack")
  local known = SP.key_of(a.from)
  if a.sig == nil then
    local strict = kv("team.require_signed")
    if known and (strict == "1" or strict == "true" or strict == "yes") then return nil, "unsigned, and " .. a.from .. " signs" end
    return "unsigned"
  end
  local key, sig = a.sig:match("^p256:(04%x+):(%x+)$")
  if not key or #key ~= 130 or #sig ~= 128 then return nil, "sig is not p256:<key>:<signature>" end
  key = key:lower()
  local au = auth_c()
  -- A build without ECDSA cannot tell a good signature from a forged one;
  -- it reads the version as unsigned rather than vouching for it.
  if not (au and au.verify) then return "unsigned" end
  if not verified(au, key, M.sig_message(a), sig) then return nil, "the signature does not verify" end
  if known and known ~= key then return nil, "signed as " .. a.from .. " with a key that is not theirs" end
  return known and "trusted" or "signed"
end

-- sign(a) -> sig | nil, err: a's author signs it. The author's key is made on
-- first use and recorded as theirs.
function M.sign(a)
  local SP = require("skillpack")
  local key, kerr = SP.my_key(a.from)
  if not key then return nil, kerr end
  local sig, serr = auth_c().sign(a.from, M.sig_message(a))
  if not sig then return nil, serr end
  return M.SIG_PREFIX .. key .. ":" .. sig
end

-- ---- the binding ------------------------------------------------------------------

function M.root(opts)
  if opts and opts.root then return opts.root end
  -- An embedder (or a test standing in for a second clone) points the
  -- binding at another checkout without changing directory.
  if M.root_override then return M.root_override end
  local env = os.getenv("BOGGART_TEAM_DIR")
  if env and env ~= "" then return env end
  -- the caller's checkout, or its repository when only that has a team folder
  local ok, r = pcall(function()
    local here = bog.tools.project_root()
    if sys.stat(here .. "/.boggart/team") == "dir" then return here end
    local repo = bog.tools.repo_root()
    return sys.stat(repo .. "/.boggart/team") == "dir" and repo or here
  end)
  local base = ok and r or (sys.cwd and sys.cwd()) or "."
  return base .. "/.boggart/team"
end

local function list_dirs(p)
  local out = {}
  if sys.stat(p) ~= "dir" then return out end
  for _, n in ipairs(sys.listdir(p) or {}) do
    if n:sub(1, 1) ~= "." and sys.stat(p .. "/" .. n) == "dir" then out[#out + 1] = n end
  end
  table.sort(out)
  return out
end

-- read_file(path, kind, id) -> art, signed | nil, why: one version file, checked
-- against the folder and the name it has, and its signature (check_sig).
function M.read_file(path, kind, id)
  local st, _, size = sys.stat(path)
  if st ~= "file" then return nil, "not a file" end
  if (size or 0) > M.MAX_BYTES then return nil, "larger than " .. M.MAX_BYTES .. " bytes" end
  local ok, a = pcall(json.decode, require("util").read_file(path) or "")
  if not ok or type(a) ~= "table" then return nil, "not a JSON object" end
  -- A hand-written null means absent, as the spec's example shows.
  for k, x in pairs(a) do if x == json.null then a[k] = nil end end
  local why = M.validate(a)
  if why then return nil, why end
  if a.kind ~= kind or a.id ~= id then return nil, "kind/id do not match its folder" end
  if M.ref(a) .. ".json" ~= path:match("[^/]+$") then return nil, "file name is not its hlc-site" end
  local signed, serr = M.check_sig(a)
  if not signed then return nil, serr end
  return a, signed
end

-- digest(a) -> sha256 of what the version says and its signature: the same on
-- every machine, however the file is laid out.
function M.digest(a) return require("hash_c").sha256(M.sig_message(a) .. "\n" .. (a.sig or "")) end

-- scan(root) -> versions, errors. A version: { art, scope, path }. A file
-- that is not a valid artifact, or whose name or folder disagrees with what
-- it says, is an error and is ignored: a file may not claim a team it was
-- not put in, nor a site or clock other than its name's.
function M.scan(root)
  local versions, errors = {}, {}
  for _, scope in ipairs(list_dirs(root)) do
    if M.valid_scope(scope) then
      for _, kind in ipairs(list_dirs(root .. "/" .. scope)) do
        for _, id in ipairs(list_dirs(root .. "/" .. scope .. "/" .. kind)) do
          local dir = table.concat({ root, scope, kind, id }, "/")
          for _, f in ipairs(sys.listdir(dir) or {}) do
            local path = dir .. "/" .. f
            if f:match("^.+%.json$") then
              local art, signed = M.read_file(path, kind, id)
              if not art then errors[#errors + 1] = { path = path, error = signed }
              else versions[#versions + 1] = { art = art, scope = scope, path = path, signed = signed } end
            end
          end
        end
      end
    end
  end
  return versions, errors
end

-- files(kind, opts) -> { { art, path }, ... }, newest first: every version file of
-- a kind in the folder, whoever may see it and whether or not scan() accepts it
-- (superseded, deleted, or signed with a key its author has since replaced).
-- Nothing here may be used as an artifact; it answers "is this text from the
-- team folder", where leaving a file out would be the unsafe answer.
function M.files(kind, opts)
  local root, out = M.root(opts), {}
  for _, scope in ipairs(list_dirs(root)) do
    for _, id in ipairs(list_dirs(root .. "/" .. scope .. "/" .. kind)) do
      local dir = table.concat({ root, scope, kind, id }, "/")
      for _, f in ipairs(sys.listdir(dir) or {}) do
        local path = dir .. "/" .. f
        local st, _, size = sys.stat(path)
        if f:match("%.json$") and st == "file" and (size or 0) <= M.MAX_BYTES then
          local ok, a = pcall(json.decode, require("util").read_file(path) or "")
          if ok and type(a) == "table" then out[#out + 1] = { art = a, path = path, name = f } end
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.name > b.name end)
  return out
end

local function newer(a, b) return M.ref(a) > M.ref(b) end

-- merge(versions) -> { [kind.."/"..id] = merged } (see the header).
function M.merge(versions)
  local groups = {}
  for _, v in ipairs(versions) do
    M.hlc_observe(v.art.hlc)
    local k = v.art.kind .. "/" .. v.art.id
    groups[k] = groups[k] or {}
    table.insert(groups[k], v)
  end
  local out = {}
  for key, vs in pairs(groups) do
    local latest = {}
    for _, v in ipairs(vs) do
      local cur = latest[v.scope]
      if not cur or newer(v.art, cur.art) then latest[v.scope] = v end
    end
    local live, teams, private = {}, {}, false
    for scope, v in pairs(latest) do
      if not v.art.deleted then
        live[scope] = true
        if scope == M.PRIVATE then private = true else teams[#teams + 1] = scope end
      end
    end
    if next(live) then
      local named = {}
      for _, v in ipairs(vs) do
        if v.art.prev then named[v.art.prev] = true end
        for _, r in ipairs(v.art.merged or {}) do named[r] = true end
      end
      local heads, seen = {}, {}
      for _, v in ipairs(vs) do
        local r = M.ref(v.art)
        if live[v.scope] and not v.art.deleted and not named[r] and not seen[r] then
          seen[r] = true
          heads[#heads + 1] = v
        end
      end
      table.sort(heads, function(a, b) return newer(a.art, b.art) end)
      local win = heads[1]
      if win then
        table.sort(teams)
        local conflicts = {}
        for i = 2, #heads do conflicts[#conflicts + 1] = M.ref(heads[i].art) end
        local a = win.art
        out[key] = { kind = a.kind, id = a.id, from = a.from, to = a.to, owner = a.from, body = a.body,
                     version = M.ref(a), teams = teams, private = private, conflicts = conflicts,
                     versions = #vs, path = win.path, signed = win.signed, scope = win.scope, art = a }
      end
    end
  end
  return out
end

local cache = {}
function M.invalidate() cache = {} end

-- all(opts) -> merged map, errors, unfiltered. Cached briefly per root: the
-- skill loader asks on every resolve, and a git pull between two turns is
-- seen within CACHE_S.
function M.all(opts)
  local root = M.root(opts)
  local c = cache[root]
  if c and os.time() - c.at <= M.CACHE_S then return c.merged, c.errors end
  local versions, errors = M.scan(root)
  local merged = M.merge(versions)
  cache[root] = { at = os.time(), merged = merged, errors = errors }
  return merged, errors
end

-- read(opts) -> sorted list of the merged artifacts opts.principal (default:
-- whoever is acting) may see; opts.kind narrows. This is what a sync serves.
function M.read(opts)
  opts = opts or {}
  local merged = M.all(opts)
  local out = {}
  for _, m in pairs(merged) do
    if (not opts.kind or m.kind == opts.kind) and A.visible(opts.principal, m) then out[#out + 1] = m end
  end
  table.sort(out, function(a, b) return a.kind .. "/" .. a.id < b.kind .. "/" .. b.id end)
  return out
end
M.serve = M.read

function M.get(kind, id, opts)
  local m = M.all(opts)[kind .. "/" .. id]
  if not m then return nil end
  if not A.visible(opts and opts.principal, m) then return nil end
  return m
end

-- write{kind, id, body | deleted, scope?, to?, merged?} -> art, path | nil, err.
-- prev is the version this site last saw, so the new one supersedes it rather
-- than standing beside it as a conflict.
function M.write(w, opts)
  opts = opts or {}
  if not M.KINDS[w.kind] then return nil, "unknown kind '" .. tostring(w.kind) .. "'" end
  if not valid_id(w.id) then return nil, "an artifact id is letters, digits, _ . - (128 at most)" end
  local scope = w.scope or M.PRIVATE
  if not M.valid_scope(scope) then return nil, "not a team name: '" .. tostring(scope) .. "'" end
  local root = M.root(opts)
  M.invalidate()
  local cur = M.all(opts)[w.kind .. "/" .. w.id]
  local P = require("principals")
  local art = { v = M.VERSION, kind = w.kind, id = w.id, from = P.normalize(opts.principal or P.acting()),
                to = w.to, site = opts.site or M.site(), prev = w.prev or (cur and cur.version) or nil,
                merged = w.merged, deleted = w.deleted or nil, body = (not w.deleted) and w.body or nil }
  art.hlc = M.hlc_now(opts.wall_ms)
  local why = M.validate(art)
  if why then return nil, why end
  if opts.sign ~= false and M.can_sign() then
    local sig, serr = M.sign(art)
    if not sig then return nil, "could not sign as " .. art.from .. ": " .. tostring(serr) end
    art.sig = sig
  end
  local dir = table.concat({ root, scope, w.kind, w.id }, "/")
  sys.mkdir_p(dir)
  local path = dir .. "/" .. M.ref(art) .. ".json"
  if sys.stat(path) then return nil, "version " .. M.ref(art) .. " already exists" end
  local tmp = path .. ".tmp"
  local ok, err = require("util").write_file(tmp, json.encode(art) .. "\n")
  if not ok then return nil, err end
  local rok, rerr = os.rename(tmp, path)
  if not rok then return nil, rerr end
  M.invalidate()
  return art, path
end

-- move(kind, id, scope) -> art | nil, err: the artifact into `scope` and out
-- of every other one, as a new version there and tombstones elsewhere.
function M.move(kind, id, scope, opts)
  local cur = M.get(kind, id, opts)
  if not cur then return nil, "no " .. kind .. " '" .. tostring(id) .. "' you can see" end
  local from_scopes = {}
  for _, t in ipairs(cur.teams) do from_scopes[#from_scopes + 1] = t end
  if cur.private then from_scopes[#from_scopes + 1] = M.PRIVATE end
  local art, err = M.write({ kind = kind, id = id, body = cur.body, to = cur.to, scope = scope,
                             prev = cur.version, merged = #cur.conflicts > 0 and cur.conflicts or nil }, opts)
  if not art then return nil, err end
  for _, s in ipairs(from_scopes) do
    if s ~= scope then
      -- prev is the old version, not the new one: naming the new one would
      -- make it superseded, and the move would delete what it moved.
      local t, derr = M.write({ kind = kind, id = id, deleted = true, scope = s, prev = cur.version }, opts)
      if not t then return nil, derr end
    end
  end
  return art
end

-- withdraw(kind, id, team?) -> teams | nil, err: take the artifact out of a
-- team (or every team of the acting principal's that has it) with a
-- tombstone. Its versions stay in the folder's history.
function M.withdraw(kind, id, team, opts)
  local cur = M.get(kind, id, opts)
  if not cur then return nil, "no " .. tostring(kind) .. " '" .. tostring(id) .. "' you can see" end
  -- A tombstone names its own team's last version. Naming cur's would
  -- supersede it in every other team that still has the artifact.
  local last, out = {}, {}
  for _, v in ipairs((M.scan(M.root(opts)))) do
    if v.art.kind == kind and v.art.id == id and (not last[v.scope] or newer(v.art, last[v.scope])) then
      last[v.scope] = v.art
    end
  end
  for _, t in ipairs(cur.teams) do
    if last[t] and (team == nil or t == team) and A.visible(opts and opts.principal, { teams = { t } }) then
      local art, err = M.write({ kind = kind, id = id, deleted = true, scope = t, prev = M.ref(last[t]) }, opts)
      if not art then return nil, err end
      out[#out + 1] = t
    end
  end
  if #out == 0 then return nil, "it is not in " .. (team and ("team " .. team) or "a team of yours") end
  return out
end

-- ---- skills from the binding ------------------------------------------------------

-- A skill body -> a skill table, or nil and why. Only data crosses: the
-- fields below, strings and lists of strings.
function M.skill_of(body)
  if type(body) ~= "table" then return nil, "no body" end
  local s = {}
  if body.description ~= nil and type(body.description) ~= "string" then return nil, "bad description" end
  if body.instructions ~= nil and type(body.instructions) ~= "string" then return nil, "bad instructions" end
  s.description, s.instructions = body.description, body.instructions
  if body.tools ~= nil then
    if type(body.tools) ~= "table" then return nil, "bad tools" end
    s.tools = {}
    for _, t in ipairs(body.tools) do
      if type(t) ~= "string" then return nil, "bad tools" end
      s.tools[#s.tools + 1] = t
    end
  end
  if body.verify ~= nil then
    if type(body.verify) ~= "string" then return nil, "bad verify" end
    s.verify = body.verify
  end
  return s
end

-- skill(name) -> skill, provenance | nil: a skill from the binding that the
-- acting principal may see (lua/skills.lua asks after its own sources).
function M.skill(name, opts)
  if not valid_id(name) then return nil end
  local okm, m = pcall(M.get, "skill", name, opts)
  if not (okm and m) then return nil end
  local s = M.skill_of(m.body)
  if not s then return nil end
  return s, { source = "team", teams = m.teams, from = m.from, version = m.version,
              signed = m.signed, hash = M.digest(m.art), root = M.root(opts), scope = m.scope }
end

-- pinned_skill(name, pin) -> skill, provenance | nil, why: the version a run
-- started on, pin = { root, scope, version, hash } from the provenance above.
-- Versions are kept, so the file is still there when a newer one arrives. One
-- that is gone, or no longer says what it said, is refused by name: a run is
-- never moved to another version. The pin is the grant (as for a pack), so
-- whoever may see the skill now is not asked again.
function M.pinned_skill(name, pin)
  local what = name .. "@" .. pin.version .. ", the version this run started with, "
  local path = table.concat({ pin.root, pin.scope, "skill", name, pin.version .. ".json" }, "/")
  if not sys.stat(path) then return nil, what .. "is no longer in the team folder" end
  local art, signed = M.read_file(path, "skill", name)
  if not art then return nil, what .. "is refused: " .. signed end
  if M.digest(art) ~= pin.hash then return nil, what .. "has been changed" end
  local s, why = M.skill_of(art.body)
  if not s then return nil, what .. "is refused: " .. why end
  return s, { source = "team", teams = pin.scope ~= M.PRIVATE and { pin.scope } or {}, from = art.from,
              version = pin.version, signed = signed, hash = pin.hash, root = pin.root, scope = pin.scope }
end

-- The body to share a local skill as. A function, a provided tool or a
-- code verify cannot travel as data and is refused rather than dropped.
function M.skill_body(name)
  local s, prov = require("skills").load(name)
  if not s then return nil, "no skill named '" .. tostring(name) .. "'" end
  -- a shared skill has no place for the pack it came from (lua/packtrust.lua)
  local theirs = require("skillpack").foreign(name, s, prov)
  if theirs then return nil, theirs end
  if type(s.instructions) == "function" then return nil, "its instructions are a function" end
  if type(s.provides) == "table" and next(s.provides) then
    return nil, "it provides tools (code); export it as a signed pack instead: boggart pack export " .. tostring(name)
  end
  if s.verify ~= nil and type(s.verify) ~= "string" then return nil, "its verify is code" end
  local body = { description = s.description, instructions = s.instructions, verify = s.verify }
  if type(s.tools) == "table" and #s.tools > 0 then body.tools = s.tools end
  return body
end

-- ---- agent specs from the binding ------------------------------------------------

-- agent_of(body) -> spec | nil, why. An agent spec as data: a system prompt,
-- a model and skill names. A spec module can do more (it is Lua); a shared
-- one cannot, for the same reason a shared skill carries no code.
function M.agent_of(body)
  if type(body) ~= "table" then return nil, "no body" end
  local s = {}
  for _, f in ipairs({ "system", "model", "description" }) do
    if body[f] ~= nil and type(body[f]) ~= "string" then return nil, "bad " .. f end
    s[f] = body[f]
  end
  s.skills = {}
  if body.skills ~= nil then
    if type(body.skills) ~= "table" then return nil, "bad skills" end
    for _, n in ipairs(body.skills) do
      if type(n) ~= "string" or not valid_id(n) then return nil, "bad skills" end
      s.skills[#s.skills + 1] = n
    end
  end
  return s
end

-- agent(name) -> spec, provenance | nil: an agent spec from the binding the
-- acting principal may see (lua/agents.lua asks after its own modules).
function M.agent(name, opts)
  if not valid_id(name) then return nil end
  local okm, m = pcall(M.get, "agent", name, opts)
  if not (okm and m) then return nil end
  local s = M.agent_of(m.body)
  if not s then return nil end
  return s, { source = "team", teams = m.teams, from = m.from, version = m.version }
end

-- ---- CLI (boggart team artifacts|share|move; lua/access.lua parses) ---------------

local function row(m)
  return string.format("%-8s %-28s %-24s %s%s%s", m.kind, m.id,
    #m.teams > 0 and table.concat(m.teams, ",") or "(private)", m.from,
    m.signed == "unsigned" and "  unsigned" or (m.signed == "signed" and "  (key not recorded)" or ""),
    #m.conflicts > 0 and ("  conflicts: " .. #m.conflicts) or "")
end

function M.cli(verb, rest, flags)
  if verb == "artifacts" or verb == "ls-artifacts" then
    local list = M.read({ principal = flags.principal })
    local _, errors = M.all()
    if flags.json then
      local out = {}
      for i, m in ipairs(list) do
        out[i] = { kind = m.kind, id = m.id, from = m.from, version = m.version, signed = m.signed,
                   teams = #m.teams > 0 and m.teams or json.array,
                   conflicts = #m.conflicts > 0 and m.conflicts or json.array }
      end
      return json.encode({ artifacts = #out > 0 and out or json.array,
                           errors = #errors > 0 and errors or json.array }), 0
    end
    local out = {}
    for _, m in ipairs(list) do out[#out + 1] = row(m) end
    for _, e in ipairs(errors) do out[#out + 1] = "ignored " .. e.path .. ": " .. e.error end
    if #out == 0 then return "no team artifacts you can see in " .. M.root(), 0 end
    return table.concat(out, "\n"), 0
  elseif verb == "share" then
    local kind, id = rest[1], rest[2]
    if not (kind and id) then return A.USAGE, 2 end
    local body, err
    if kind == "memory" then
      -- the id comes from the title, and a memory of one's own needs no folder
      local MEM = require("memory")
      if not flags.team then return "team: a memory is shared with a team: --team TEAM", 2 end
      if not A.visible(nil, { teams = { flags.team } }) then return "team: not a member of team " .. flags.team, 1 end
      body, err = MEM.share_body(id, flags.team)
      id = MEM.artifact_id(id)
    elseif flags.file then
      local raw = require("util").read_file(flags.file)
      local ok, b = pcall(json.decode, raw or "")
      if ok and type(b) == "table" then body = b else err = "--file is not a JSON object" end
    elseif kind == "skill" then
      body, err = M.skill_body(id)
    elseif kind == "domainpack" then
      body, err = require("domainpack").share_body(id, { project = flags.project })
    elseif kind == "role" then
      body, err = require("roles").share_body(id)
    else
      err = "a " .. kind .. " needs --file BODY.json"
    end
    if not body then return "team: " .. tostring(err), 1 end
    local art, werr = M.write({ kind = kind, id = id, body = body, scope = flags.team or M.PRIVATE })
    if not art then return "team: " .. tostring(werr), 1 end
    return string.format("%s %s -> %s (%s)", kind, id, flags.team or M.PRIVATE, M.ref(art)), 0
  elseif verb == "withdraw" then
    local kind, id = rest[1], rest[2]
    if not (kind and id) then return A.USAGE, 2 end
    if kind == "memory" and not M.get(kind, id) then id = require("memory").artifact_id(id) end
    local gone, err = M.withdraw(kind, id, flags.team)
    if not gone then return "team: " .. tostring(err), 1 end
    return string.format("%s %s withdrawn from %s", kind, id, table.concat(gone, ", ")), 0
  elseif verb == "move" then
    local kind, id = rest[1], rest[2]
    local scope = flags.private and M.PRIVATE or flags.team
    if not (kind and id and scope) then return A.USAGE, 2 end
    local art, err = M.move(kind, id, scope)
    if not art then return "team: " .. tostring(err), 1 end
    return string.format("%s %s -> %s (%s)", kind, id, scope, M.ref(art)), 0
  end
  return "team: unknown verb '" .. tostring(verb) .. "'\n" .. A.USAGE, 2
end

return M
