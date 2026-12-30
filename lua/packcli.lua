-- packcli.lua -- `boggart pack ...`: skill packs from a shell (BTEAM-18).
--
-- Packs were driven from Lua only (lua/skillpack.lua, lua/extensions/loader.lua),
-- so sharing a skill with a colleague meant writing a script on both ends.
-- These verbs are the whole loop: export a skill as a signed pack, hand over
-- your public key once, and on the other machine trust that key, verify the
-- pack and install it. Each verb returns (text, exit code): 0 done, 1 failed,
-- 2 usage, so a test drives it without a process.
local json = require("json")
local M = {}

M.USAGE = [[
usage: boggart pack export SKILL [--dir DIR] [--id ID] [--pack-version V] [--no-sign] [--json]
       boggart pack sign DIR
       boggart pack verify DIR [--json]
       boggart pack install DIR | domain:NAME [--project P] [--json]
       boggart pack review ID[@VERSION] | domain:NAME | DIR [--json]
       boggart pack bless ID[@VERSION] | domain:NAME | DIR [--reviewed TOKEN] [--json]
       boggart pack unbless ID[@VERSION] | domain:NAME | DIR
       boggart pack activate ID[@VERSION] [--json]
       boggart pack disable ID
       boggart pack uninstall ID@VERSION | domain:NAME [--project P]
       boggart pack list [--json]
       boggart pack key [--json]
       boggart pack trust PRINCIPAL KEY
       boggart pack keys [--json]

  export   write a skill from the skills table as a pack, signed as you
  sign     sign (or re-sign) a pack directory as you
  verify   check a pack's signature: who signed it, and whether their key is
           one this machine has recorded
  install  check and install a pack (refused if it changed after signing);
           domain:NAME installs a domain-pack shared in .boggart/team/
           (boggart team share domainpack NAME) into a project
  review   what a pack holds, as a diff from the last version blessed here,
           ending with the token that says you read it
  bless    lift a pack out of its sandbox, on the record as you. Until then a
           pack you did not sign may use only what its manifest declares. One
           whose signer's key is not recorded here needs --reviewed TOKEN
  unbless  take a blessing back
  activate  switch a version on, the newest installed if none is named, with
           the packs it needs. An older one is the way back. What is already
           running keeps the version it started with
  disable  switch a pack off; its versions stay installed
  uninstall  remove an installed version, or a project's domain-pack
  list     installed packs, their versions, signers and trust
  key      your public signing key, to give to whoever installs your packs
  trust    record a colleague's public key as theirs
  keys     the keys recorded here]]

-- parse(argv) -> positional, flags. Flags are --name or --name VALUE; the
-- boolean ones are listed so a value is never swallowed by mistake.
local BOOL = { json = true, ["no-sign"] = true, help = true }
function M.parse(argv)
  local pos, flags = {}, {}
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local name, inline = tostring(a):match("^%-%-([%w%-]+)=(.*)$")
    if not name then name = tostring(a):match("^%-%-([%w%-]+)$") end
    if name then
      if inline then flags[name] = inline
      elseif BOOL[name] then flags[name] = true
      else flags[name] = argv[i + 1]; i = i + 1 end
    else
      pos[#pos + 1] = a
    end
    i = i + 1
  end
  return pos, flags
end

local function signer_text(sig)
  if not sig then return "unsigned" end
  return "signed by " .. tostring(sig.principal) .. (sig.trusted and " (key recorded here)" or " (key NOT recorded here: "
    .. "boggart pack trust " .. tostring(sig.principal) .. " KEY)")
end

local function recorded_keys()
  local out = {}
  local ok, rows = pcall(bog.store.kv_list, "signing_key:")
  for _, r in ipairs(ok and type(rows) == "table" and rows or {}) do
    if type(r.value) == "string" and r.value ~= "" then
      out[#out + 1] = { principal = r.key:sub(#"signing_key:" + 1), key = r.value }
    end
  end
  table.sort(out, function(a, b) return a.principal < b.principal end)
  return out
end

-- The pack a verb names: "domain:NAME", a directory, or ID[@VERSION].
local function subject(ref, flags)
  local L = require("extensions.loader")
  local dom = ref:match("^domain:(.+)$")
  if dom then return require("domainpack").subject(dom, { project = flags.project }) end
  if ref:find("/", 1, true) then return L.subject_at(ref) end
  local id, version = ref:match("^(.-)@(.+)$")
  return L.subject(id or ref, version)
end

local function trust_text(t)
  if not t then return "" end
  if t.authority == "full" then return t.blessed_by and ("blessed by " .. t.blessed_by) or "full authority" end
  return "sandboxed (" .. t.tier .. ")"
end

local function size(t) local n = 0; for _ in pairs(t or {}) do n = n + 1 end; return n end

-- rows(step?) -> what `list` prints and Studio's Library shows: one row for each
-- installed version, and for each domain-pack a project got from someone else.
--   { id, version, active, signature, error, trust, problem, description,
--     capabilities, brings, project?, name? }
-- error: its signature does not check. problem: the loader refuses it, and why.
-- brings: how many skills, tools, workflows and hooks it holds. Every signature is
-- checked again, so step, when given, is called after each row and may yield.
-- description and capabilities are the pack's own words.
function M.rows(step)
  local L, SP = require("extensions.loader"), require("skillpack")
  local rows, active = {}, L.active()
  local function add(row)
    rows[#rows + 1] = row
    if step then step() end
  end
  for _, id in ipairs(sys.listdir(L.root()) or {}) do
    if not id:match("^%.") and sys.stat(L.root() .. "/" .. id) == "dir" then
      for _, ver in ipairs(L.installed(id)) do
        local dir = L.root() .. "/" .. id .. "/" .. ver
        -- checked again here, not read from install's record: a key
        -- trusted since then makes the pack trusted now
        local sig, why = SP.verify(dir)
        local m = L.read_manifest(dir) or {}
        local row = { id = id, version = ver, signature = sig,
                      error = (not sig and why ~= "unsigned") and why or nil, active = active[id] == ver,
                      description = m.description, capabilities = m.capabilities,
                      brings = { skills = size(m.skills), tools = size(m.tools), workflows = size(m.workflows),
                                 hooks = size(m.hooks) } }
        if not row.error then
          local s, serr = L.subject(id, ver)
          row.trust = s and require("packtrust").status(s) or nil
          row.problem = serr
        end
        add(row)
      end
    end
  end
  for _, p in ipairs(require("project").list()) do
    for _, d in ipairs(require("domainpack").list(p.name)) do
      if d.trust then
        local rec = require("domainpack").get(p.name, d.name)
        local s = rec.origin
        add({ id = s.id, version = s.version, project = p.name, name = d.name, active = true, trust = d.trust,
          description = d.description, capabilities = rec.manifest.capabilities,
          brings = { skills = d.skills, tools = d.tools, workflows = 0, hooks = 0 },
          signature = { principal = s.signature.principal, key = s.signature.key,
                        trusted = SP.key_of(s.signature.principal) == s.signature.key } })
      end
    end
  end
  table.sort(rows, function(a, b)
    if a.id ~= b.id then return a.id < b.id end
    if a.project ~= b.project then return tostring(a.project) < tostring(b.project) end
    if L.parse_version(a.version) and L.parse_version(b.version) then return L.compare(a.version, b.version) < 0 end
    return tostring(a.version) < tostring(b.version)
  end)
  return rows
end

-- main(argv) -> text, code. argv starts after the word "pack".
function M.main(argv)
  local pos, flags = M.parse(argv or {})
  local verb = pos[1]
  if not verb or flags.help or verb == "help" then return M.USAGE, verb and 0 or 2 end
  local SP = require("skillpack")
  local L = require("extensions.loader")

  if verb == "export" then
    local name = pos[2]
    if not name then return M.USAGE, 2 end
    local out, err = SP.export(name, { dir = flags.dir, id = flags.id, version = flags["pack-version"],
                                       sign = not flags["no-sign"] })
    if not out then return "pack export: " .. tostring(err), 1 end
    if flags.json then
      return json.encode({ dir = out.dir, id = out.manifest.id, version = out.manifest.version,
                           capabilities = out.manifest.capabilities, signature = out.signature }), 0
    end
    return table.concat({
      "exported " .. name .. " as " .. out.manifest.id .. "@" .. out.manifest.version .. " to " .. out.dir,
      out.signature and ("signed as " .. out.signature.principal .. "; they need your key: boggart pack key")
        or "not signed" }, "\n"), 0

  elseif verb == "sign" then
    local dir = pos[2]
    if not dir then return M.USAGE, 2 end
    local rec, err = SP.sign(dir)
    if not rec then return "pack sign: " .. tostring(err), 1 end
    local m = L.read_manifest(dir)
    return "signed " .. dir .. " as " .. rec.principal
      .. ((m and m.entry and not m.signer) and ("\nits manifest names no signer, so without pack.sig it passes for an "
        .. "unsigned pack: add signer = \"" .. rec.principal .. "\" to pack.lua and sign it again") or ""), 0

  elseif verb == "verify" then
    local dir = pos[2]
    if not dir then return M.USAGE, 2 end
    local v, err = SP.verify(dir)
    if flags.json then
      return json.encode(v and { ok = true, principal = v.principal, key = v.key, trusted = v.trusted }
        or { ok = false, error = err }), v and 0 or 1
    end
    if not v then return "pack verify: " .. tostring(err), 1 end
    return signer_text(v), 0

  elseif verb == "install" then
    local dir = pos[2]
    if not dir then return M.USAGE, 2 end
    local dom = dir:match("^domain:(.+)$")
    if dom then
      local r, derr = require("domainpack").install_shared(dom, { project = flags.project })
      if not r then return "pack install: " .. tostring(derr), 1 end
      if flags.json then return json.encode(r), 0 end
      return string.format("installed %s in project %s, signed by %s, %s%s%s", dir, r.project, r.signer,
        trust_text(r.trust),
        r.conflicts > 0 and ("\n" .. r.conflicts .. " concurrent version(s) were not used: boggart team artifacts") or "",
        r.trust.authority ~= "full" and ("\nread and bless it: boggart pack review " .. dir) or ""), 0
    end
    local rec, err = L.install(dir)
    if not rec then return "pack install: " .. tostring(err), 1 end
    if flags.json then
      return json.encode({ id = rec.id, version = rec.version, hash = rec.hash, signature = rec.signature,
                           trust = rec.trust }), 0
    end
    return "installed " .. tostring(rec.id) .. "@" .. tostring(rec.version) .. ", " .. signer_text(rec.signature)
      .. ", " .. trust_text(rec.trust)
      .. "\nswitch it on: boggart pack activate " .. tostring(rec.id) .. "@" .. tostring(rec.version), 0

  elseif verb == "review" or verb == "bless" or verb == "unbless" then
    if not pos[2] then return M.USAGE, 2 end
    local T = require("packtrust")
    local function fail(e) return "pack " .. verb .. ": " .. tostring(e), 1 end
    local s, serr = subject(pos[2], flags)
    if not s then return fail(serr) end
    if verb == "review" then
      local r, err = T.review(s)
      if not r then return fail(err) end
      if flags.json then
        return json.encode({ id = s.id, version = s.version, hash = s.hash, tier = r.tier, token = r.token,
                             base = r.base and r.base.hash or nil, text = r.text }), 0
      end
      return r.text .. "\n\nif you read this and vouch for it: boggart pack bless " .. pos[2]
        .. (flags.project and (" --project " .. flags.project) or "") .. " --reviewed " .. r.token, 0
    end
    local rec, err
    if verb == "bless" then rec, err = T.bless(s, { reviewed = flags.reviewed }) else rec, err = T.unbless(s) end
    if not rec then return fail(err) end
    if flags.json then return json.encode(rec), 0 end
    return (verb == "bless" and "blessed " or "took back the blessing of ") .. s.id .. "@" .. tostring(s.version)
      .. " as " .. rec.by, 0

  elseif verb == "activate" or verb == "disable" then
    local ref = pos[2]
    if not ref or ref:find("[/:]") then return M.USAGE, 2 end
    if verb == "disable" then
      local ok, err = L.disable(ref)
      if not ok then return "pack disable: " .. tostring(err), 1 end
      return "switched off " .. ref, 0
    end
    local id, version = ref:match("^(.-)@(.+)$")
    local rec, err = L.activate(id or ref, version)
    if not rec then return "pack activate: " .. tostring(err), 1 end
    if flags.json then return json.encode({ id = rec.id, version = rec.version, trust = rec.trust }), 0 end
    return "switched on " .. rec.id .. "@" .. rec.version .. ", " .. trust_text(rec.trust)
      .. (rec.trust.authority ~= "full" and ("\nread and bless it: boggart pack review " .. rec.id) or ""), 0

  elseif verb == "uninstall" then
    local ref = pos[2]
    if not ref then return M.USAGE, 2 end
    local dom = ref:match("^domain:(.+)$")
    local ok, err
    if dom then ok, err = require("domainpack").uninstall(dom, { project = flags.project })
    else
      local id, version = ref:match("^(.-)@(.+)$")
      if not id or not L.parse_version(version) or ref:find("/", 1, true) then return M.USAGE, 2 end
      if L.active()[id] == version then
        ok, err = L.disable(id)
        if not ok then return "pack uninstall: " .. tostring(err), 1 end
      end
      ok, err = L.remove(id, version)
    end
    if not ok then return "pack uninstall: " .. tostring(err), 1 end
    return "uninstalled " .. ref, 0

  elseif verb == "list" then
    local rows = M.rows()
    if flags.json then return json.encode(#rows == 0 and json.array or rows), 0 end
    if #rows == 0 then return "no packs installed", 0 end
    local out = {}
    for _, r in ipairs(rows) do
      out[#out + 1] = string.format("%-24s %-10s %-7s %s", r.id, tostring(r.version), r.active and "active" or "",
        r.error and ("signature does not check: " .. r.error) or (signer_text(r.signature) .. "  " .. trust_text(r.trust)))
    end
    return table.concat(out, "\n"), 0

  elseif verb == "key" then
    local key, err = SP.my_key()
    if not key then return "pack key: " .. tostring(err), 1 end
    local me = require("principals").acting()
    if flags.json then return json.encode({ principal = me, key = key }), 0 end
    return me .. " " .. key .. "\nthey record it with: boggart pack trust " .. me .. " " .. key, 0

  elseif verb == "trust" then
    if not (pos[2] and pos[3]) then return M.USAGE, 2 end
    -- Trusting a key is how its owner's packs get authority here, so like a
    -- signature or a blessing it is a person's to do.
    local who, werr = require("packtrust").person()
    if not who then return "pack trust: " .. werr, 1 end
    local ok, err = SP.trust(pos[2], pos[3])
    if not ok then return "pack trust: " .. tostring(err), 1 end
    return "recorded " .. require("principals").normalize(pos[2]) .. "'s key", 0

  elseif verb == "keys" then
    local list = recorded_keys()
    if flags.json then return json.encode(#list == 0 and json.array or list), 0 end
    if #list == 0 then return "no keys recorded", 0 end
    local out = {}
    for _, r in ipairs(list) do out[#out + 1] = r.principal .. " " .. r.key end
    return table.concat(out, "\n"), 0
  end
  return M.USAGE, 2
end

return M
