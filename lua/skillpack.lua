-- skillpack.lua -- signed skill packs (BTEAM-18).
--
-- A skill pack is a pack in the one pack format (lua/extensions/loader.lua,
-- docs/extensions.md): pack.lua naming the skill file and the tool files its
-- skill brings, plus a capability manifest saying what the skill may reach.
-- This module makes one from a skill in the skills table, signs it as a
-- principal, and checks a signature when a pack is installed.
--
-- The signature is ECDSA P-256 over SHA-256 of
--
--   "boggart-pack/1\n" .. id .. "\n" .. version .. "\n" .. pack hash
--
-- where the pack hash is the one install records: the manifest bytes and
-- every file it names. The capability manifest is in pack.lua, so a signature
-- covers what the pack says it may do as well as its code. The private key is
-- the principal's, kept sealed in the credential store (src/lauth.c); Lua
-- only ever holds the public key and the signature.
--
-- pack.sig (JSON) beside pack.lua:
--   { format = 1, alg = "ecdsa-p256-sha256", principal, key, hash, sig }
--
-- Whose key is whose: a principal's public key is recorded (kv
-- signing_key:<principal>) when the principal makes it here, or when someone
-- trusts it (M.trust). A signature by a principal whose recorded key differs
-- is refused: it claims an identity it cannot prove. A signature by an
-- unknown principal verifies but is not trusted; what a pack may do at each
-- tier of trust is lua/packtrust.lua's decision, not this module's.
local M = {}

local json = require("json")
local util = require("util")

M.FORMAT = 1
M.ALG = "ecdsa-p256-sha256"

local function auth_c() return rawget(_G, "auth") end

function M.available()
  local a = auth_c()
  return a ~= nil and a.sign ~= nil
end

function M.message(id, version, hash)
  return "boggart-pack/1\n" .. tostring(id) .. "\n" .. tostring(version) .. "\n" .. tostring(hash)
end

local function principal_id(p)
  local P = require("principals")
  return P.normalize(p or P.acting())
end

local KV = "signing_key:"
local function kv_get(k)
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get) then return nil end
  local ok, v = pcall(st.kv_get, k)
  return ok and v or nil
end
local function kv_set(k, v)
  local st = rawget(_G, "bog") and bog.store
  if st and st.kv_set then pcall(st.kv_set, k, v) end
end

-- key_of(principal) -> public key hex recorded for it, or nil.
function M.key_of(principal)
  local id = principal_id(principal)
  local v = id and kv_get(KV .. id)
  return type(v) == "string" and v ~= "" and v or nil
end

-- trust(principal, key): record a principal's public key, as given by them.
function M.trust(principal, key)
  local id = principal_id(principal)
  if not id then return nil, "not a principal id" end
  if type(key) ~= "string" or not key:match("^04%x+$") or #key ~= 130 then
    return nil, "a public key is 130 hex digits starting 04"
  end
  kv_set(KV .. id, key:lower())
  return true
end

-- my_key(principal?) -> public key hex. Makes the principal's key on first
-- use and records it as theirs.
function M.my_key(principal)
  if not M.available() then return nil, "this build cannot sign" end
  local id = principal_id(principal)
  if not id then return nil, "not a principal id" end
  local key, err = auth_c().signing_key(id)
  if not key then return nil, err end
  kv_set(KV .. id, key)
  return key
end

-- person_sign(message, principal?) -> signature hex, key, principal | nil, err.
-- The one place a pack signature, a domain-pack's or a blessing is made. A
-- signature is how code gets authority (lua/packtrust.lua), so each is a person's
-- act: refused to an agent, a tool call and a shell an agent drives, whichever
-- command they came by. message may be a function of the key, for a record that
-- names the key it is signed with.
function M.person_sign(message, principal)
  local who, werr = require("packtrust").person()
  if not who then return nil, werr end
  local id = principal_id(principal or who)
  local key, kerr = M.my_key(id)
  if not key then return nil, kerr end
  if type(message) == "function" then message = message(key) end
  local sig, serr = auth_c().sign(id, message)
  if not sig then return nil, serr end
  return sig, key, id
end

-- sign(dir, principal?) -> sig record | nil, err. Writes dir/pack.sig.
function M.sign(dir, principal)
  local L = require("extensions.loader")
  local hash, m = L.pack_hash(dir)
  if not hash then return nil, m end
  local id = principal_id(principal)
  -- Signing says "this is mine". Someone else's pack, unchanged, is not; to
  -- vouch for it there is a blessing, which keeps their name on it and has its
  -- diff read first (lua/packtrust.lua).
  local text = util.read_file(dir .. "/" .. L.SIG_FILE)
  local theirs = text and M.check(text, m, hash)
  if theirs and theirs.principal ~= id then
    return nil, "it is signed by " .. theirs.principal .. " and unchanged; bless it instead of signing it"
  end
  if m.signer and m.signer ~= id then
    return nil, "its manifest names " .. m.signer .. " as its signer, not " .. tostring(id)
  end
  local sig, key = M.person_sign(M.message(m.id, m.version, hash), id)
  if not sig then return nil, key end
  local rec = { format = M.FORMAT, alg = M.ALG, principal = id, key = key, hash = hash, sig = sig }
  local ok, werr = util.write_file(dir .. "/" .. L.SIG_FILE, json.encode(rec) .. "\n")
  if not ok then return nil, werr or "could not write the signature" end
  return rec
end

-- check(sig_text, manifest, hash) -> { principal, key, trusted } | nil, err.
-- What install calls; also usable on its own.
function M.check(sig_text, m, hash)
  local ok, rec = pcall(json.decode, sig_text or "")
  if not ok or type(rec) ~= "table" then return nil, "pack.sig is not JSON" end
  if rec.format ~= M.FORMAT then return nil, "pack.sig format must be " .. M.FORMAT end
  if rec.alg ~= M.ALG then return nil, "pack.sig alg must be " .. M.ALG end
  local id = principal_id(rec.principal)
  if not id or id ~= rec.principal then return nil, "pack.sig names no principal" end
  if type(rec.key) ~= "string" or type(rec.sig) ~= "string" then return nil, "pack.sig needs key and sig" end
  if rec.hash ~= hash then return nil, "the pack changed after it was signed" end
  if m.signer and m.signer ~= id then return nil, "signed by " .. id .. ", but its manifest names " .. m.signer end
  local a = auth_c()
  if not (a and a.verify) then return nil, "this build cannot check signatures" end
  local good, why = a.verify(rec.key, M.message(m.id, m.version, hash), rec.sig)
  if not good then return nil, why or "the signature does not verify" end
  local known = M.key_of(id)
  if known and known ~= rec.key:lower() then
    return nil, "signed as " .. id .. " with a key that is not " .. id .. "'s"
  end
  return { principal = id, key = rec.key:lower(), trusted = known ~= nil }
end

-- verify(dir) -> { principal, key, trusted } | nil, err.
function M.verify(dir)
  local L = require("extensions.loader")
  local hash, m = L.pack_hash(dir)
  if not hash then return nil, m end
  local text = util.read_file(dir .. "/" .. L.SIG_FILE)
  if not text then return nil, "unsigned" end
  return M.check(text, m, hash)
end

-- ---- export from the skills table --------------------------------------------------

-- capabilities_of(skill, provided) -> the capability manifest the skill needs.
function M.capabilities_of(skill, provided)
  local L = require("extensions.loader")
  local tools, servers, seen = {}, {}, {}
  local caps = { exec = false, write = false, network = false }
  for _, t in ipairs(skill.tools or {}) do
    if type(t) == "string" and not seen[t] and not (provided or {})[t] then
      seen[t] = true
      local srv = t:match("^mcp__(.-)__")
      if srv then
        if not seen["mcp:" .. srv] then seen["mcp:" .. srv] = true; servers[#servers + 1] = srv end
      else
        tools[#tools + 1] = t
      end
      for flag in pairs(L.tool_needs(t)) do caps[flag] = true end
    end
  end
  table.sort(tools); table.sort(servers)
  caps.tools, caps.mcp = tools, servers
  return caps
end

-- foreign(name, skill, provenance) -> why | nil: this skill came in a pack that is
-- not the person's own. A copy of it made anywhere else would be free of the
-- trust that pack is held to (lua/packtrust.lua), so it travels only as that pack.
function M.foreign(name, skill, prov)
  if type(skill.origin) == "table" then
    return tostring(name) .. " belongs to the shared pack " .. tostring(skill.origin.id) .. "; share the pack"
  end
  if type(prov) == "table" and prov.source == "pack" then
    local s = require("extensions.loader").subject(prov.pack, prov.version)
    if not s or require("packtrust").status(s).tier ~= "own" then
      return tostring(name) .. " belongs to the pack " .. prov.pack .. "@" .. prov.version .. "; share the pack"
    end
  end
end

local function slug_id(name) return (tostring(name):lower():gsub("[^%l%d_%-%.]", "-")) end

-- export(name, opts) -> { dir, manifest, signature? } | nil, err
--   opts.dir      where to write the pack (default <BOGGART_HOME>/packs-out/<id>-<version>)
--   opts.id       pack id (default: the skill name)
--   opts.version  default "1.0.0"
--   opts.sign     false to leave it unsigned (default: sign as the acting principal)
--   opts.principal
-- The skill must be data: instructions a string, tools a list, and any tool it
-- provides a sandboxed `body` -- what a pack can carry. A built-in skill with
-- functions in it cannot be exported.
function M.export(name, opts)
  opts = opts or {}
  local S = require("skills")
  local skill, prov = S.load(name)
  if type(skill) ~= "table" then return nil, "no skill named " .. tostring(name) end
  local theirs = M.foreign(name, skill, prov)
  if theirs then return nil, theirs end
  -- Asked before anything is written, so a refusal leaves no unsigned pack.
  if opts.sign ~= false then
    local who, werr = require("packtrust").person()
    if not who then return nil, werr end
  end
  for k, v in pairs(skill) do
    if type(v) == "function" then
      return nil, "skill " .. name .. " has a function in " .. tostring(k) .. "; a pack carries data skills only"
    end
  end
  local provided, tool_files = {}, {}
  for tname, p in pairs(skill.provides or {}) do
    if type(p) ~= "table" or type(p.body) ~= "string" then
      return nil, "skill " .. name .. " provides " .. tostring(tname) .. " without a sandboxed body"
    end
    provided[tname] = true
    tool_files[tname] = "return " .. util.serialize({
      description = p.description or tname,
      input_schema = p.input_schema or { type = "object", properties = {} },
      body = p.body,
      cpu = p.cpu == true or nil,
    }) .. "\n"
  end
  local data = {}
  for k, v in pairs(skill) do if k ~= "provides" then data[k] = v end end
  local id = opts.id or slug_id(name)
  local version = opts.version or "1.0.0"
  local m = {
    format = 1, id = id, version = version, host = "^1.0",
    description = skill.description,
    skills = { [name] = "skills/" .. name .. ".lua" },
    capabilities = M.capabilities_of(skill, provided),
    -- in the bytes that are signed, so removing pack.sig does not make this
    -- pass for a pack nobody signed
    signer = opts.sign ~= false and principal_id(opts.principal) or nil,
  }
  local tool_names = {}
  for tname in pairs(tool_files) do tool_names[#tool_names + 1] = tname end
  table.sort(tool_names)
  if #tool_names > 0 then
    m.tools = {}
    for _, tname in ipairs(tool_names) do m.tools[tname] = "tools/" .. tname .. ".lua" end
  end
  local okp, projects = pcall(function() return bog.store.skill_projects(name) end)
  if okp and type(projects) == "table" and #projects > 0 then m.projects = projects end
  local L = require("extensions.loader")
  local why = L.validate(m)
  if why then return nil, "export: " .. why end

  local dir = opts.dir or (bog.userdir .. "/packs-out/" .. id .. "-" .. version)
  local function put(rel, text)
    local p = dir .. "/" .. rel
    sys.mkdir_p((p:match("^(.*)/[^/]*$")))
    local ok, werr = util.write_file(p, text)
    if not ok then error(werr or ("could not write " .. p), 0) end
  end
  local ok, werr = pcall(function()
    put("pack.lua", "-- skill pack exported from the skills table (lua/skillpack.lua)\nreturn "
      .. util.serialize(m) .. "\n")
    put(m.skills[name], S.to_lua(name, data))
    for _, tname in ipairs(tool_names) do put(m.tools[tname], tool_files[tname]) end
  end)
  if not ok then return nil, tostring(werr) end
  local out = { dir = dir, manifest = m }
  if opts.sign ~= false then
    local sig, serr = M.sign(dir, opts.principal)
    if not sig then return nil, "export: written to " .. dir .. " but not signed: " .. tostring(serr) end
    out.signature = sig
  end
  return out
end

return M
