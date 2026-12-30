-- domainpack.lua -- a domain modeled as executable capability, scoped to a
-- project (BCALL-4, docs/compounding.md "widen").
--
-- Domain modeling used to end in a document. A domain-pack is the executable
-- form of the same model, one JSON-able manifest:
--
--   { name = "k8s", description = "...",
--     vocabulary = { { term = "rollout", meaning = "..." }, ... },
--     actions   = { rollout_status = { description, input_schema?, body }, ... },
--     verifiers = { rollout_healthy = { description, input_schema?, body }, ... },
--     skills    = { deploy = { description, instructions, uses = { "rollout_status" },
--                              verify = "rollout_healthy" }, ... },
--     capabilities = { tools = { "read" }, exec = true, ... } }
--
-- install(manifest, { project }) registers all four in the project:
--   * vocabulary -> one project memory per term, so recall in that project
--     finds the domain's words and nobody else's
--   * actions and verifiers -> tools, compiled through the same sandbox as
--     define_tool, carried by one skill `domain_<name>` so they are granted as
--     a set (skill__domain_<name>__<tool>)
--   * skills -> `<name>_<skill>` skills over those tools; `verify` names a
--     verifier, so the domain's own check is the skill's check. The model is
--     told to run it, and a unit run of the skill (spawn{skills=}) runs it in
--     code on the answer: called with { output, task, path }, it passes by
--     answering "ok" (or { ok = true }); anything else is the failure reason
--     and fails the run (skills.tool_verdict)
--   * every skill is keyed to the project: other projects do not list them
-- Everything is checked before anything is written, so a manifest with one
-- bad body installs nothing. Installing a pack again replaces it.
--
-- export() gives back the manifest as installed, which is what moves a domain
-- between machines; one that came from someone else carries their signature as
-- `sig`, and install() takes it as theirs. share_body() signs it as a moot
-- artifact and install_shared() installs one: such a pack keeps its origin (who signed which
-- bytes), and until a person here blesses it its bodies may use only what
-- `capabilities` declares (lua/packtrust.lua). A pack made here has no origin
-- and is held to nothing but the user's rules, like any define_tool tool.
local json = require("json")

local M = {}
M.MAX_TERMS = 200
M.MAX_TOOLS = 64
M.MAX_SKILLS = 32

local IDENT = "^[%a_][%w_]*$"
local function ident(s, max) return type(s) == "string" and s:match(IDENT) and #s <= (max or 48) end
local function str(s, max) return type(s) == "string" and s ~= "" and #s <= (max or 4096) end

local function kv_key(project, name) return "domainpack:" .. project .. ":" .. name end
function M.carrier(name) return "domain_" .. name end
function M.skill_name(name, skill) return name .. "_" .. skill end
function M.tool_name(name, tool) return "skill__" .. M.carrier(name) .. "__" .. tool end

local function count(t) local n = 0; for _ in pairs(t or {}) do n = n + 1 end; return n end
local function sorted_keys(t)
  local ks = {}
  for k in pairs(t or {}) do ks[#ks + 1] = k end
  table.sort(ks)
  return ks
end

-- validate(manifest) -> nil | why. Compiles every body.
function M.validate(m)
  if type(m) ~= "table" then return "a domain-pack must be an object" end
  if not (ident(m.name, 32) and m.name:match("^%l")) then
    return "name must be lower-case letters, digits and _ (at most 32), starting with a letter"
  end
  if m.description ~= nil and not str(m.description, 2000) then return "description must be a string" end
  local vocab = m.vocabulary or {}
  if type(vocab) ~= "table" then return "vocabulary must be a list of { term, meaning }" end
  if #vocab > M.MAX_TERMS then return "at most " .. M.MAX_TERMS .. " vocabulary terms" end
  for i, v in ipairs(vocab) do
    if type(v) ~= "table" or not str(v.term, 120) or not str(v.meaning, 4000) then
      return "vocabulary[" .. i .. "] needs a term and a meaning"
    end
  end
  local T = require("tools")
  local all = {}
  for _, kind in ipairs({ "actions", "verifiers" }) do
    local group = m[kind] or {}
    if type(group) ~= "table" then return kind .. " must be an object keyed by tool name" end
    for tname, d in pairs(group) do
      if not ident(tname) then return kind .. " key '" .. tostring(tname) .. "' must match [A-Za-z_][A-Za-z0-9_]*" end
      if all[tname] then return "'" .. tname .. "' is both an action and a verifier" end
      all[tname] = kind
      if type(d) ~= "table" or not str(d.body, 256 * 1024) then
        return kind .. "." .. tname .. " needs a Lua body"
      end
      if d.description ~= nil and not str(d.description, 2000) then
        return kind .. "." .. tname .. ".description must be a string"
      end
      if d.input_schema ~= nil and type(d.input_schema) ~= "table" then
        return kind .. "." .. tname .. ".input_schema must be a JSON object"
      end
      local ok, err = pcall(T.build_def, tname, d.description or tname, d.input_schema, d.body)
      if not ok then
        return kind .. "." .. tname .. ": " .. (tostring(err):gsub("^.-tool body compile error: ", ""))
      end
    end
  end
  if count(all) > M.MAX_TOOLS then return "at most " .. M.MAX_TOOLS .. " actions and verifiers" end
  local skills = m.skills or {}
  if type(skills) ~= "table" then return "skills must be an object keyed by skill name" end
  if count(skills) > M.MAX_SKILLS then return "at most " .. M.MAX_SKILLS .. " skills" end
  for sname, s in pairs(skills) do
    if not ident(sname, 32) then return "skills key '" .. tostring(sname) .. "' must match [A-Za-z_][A-Za-z0-9_]*" end
    if type(s) ~= "table" or not str(s.instructions, 32 * 1024) then
      return "skills." .. sname .. " needs instructions"
    end
    if s.uses ~= nil and type(s.uses) ~= "table" then return "skills." .. sname .. ".uses must be a list" end
    for _, u in ipairs(s.uses or {}) do
      if not all[u] then return "skills." .. sname .. " uses '" .. tostring(u) .. "', which this pack does not define" end
    end
    if s.verify ~= nil and all[s.verify] ~= "verifiers" then
      return "skills." .. sname .. ".verify must name one of this pack's verifiers"
    end
  end
  local cwhy = require("extensions.loader").validate_capabilities(m.capabilities)
  if cwhy then return cwhy end
  return nil
end

-- ---- origin: what a shared pack is known by --------------------------------------

local ORIGIN = "domainpack_origin:"
-- A pack id cannot hold ':', so a domain-pack's signature and blessing are never
-- taken for a pack directory's of the same name.
function M.trust_id(name) return "domain:" .. name end

-- Encoded twice over, so the signer and every reader hash the same text
-- whichever of them decoded it (as moot.sig_message).
function M.hash(m)
  return require("workflow").hash("boggart-domainpack/1\n" .. json.encode(json.decode(json.encode(m))))
end

-- The manifest as the files a reviewer reads: each body and each skill's
-- instructions on its own, and everything else in manifest.lua.
function M.files(m)
  local rest = json.decode(json.encode(m))
  local files = {}
  for _, kind in ipairs({ "actions", "verifiers" }) do
    for tname, d in pairs(rest[kind] or {}) do
      files[kind .. "/" .. tname .. ".lua"] = d.body
      d.body = nil
    end
  end
  for sname, s in pairs(rest.skills or {}) do
    files["skills/" .. sname .. ".md"] = s.instructions
    s.instructions = nil
  end
  files["manifest.lua"] = require("util").serialize(rest) .. "\n"
  return files
end

-- check_shared(body, name) -> manifest, origin | nil, why. Everything a body
-- from someone else must be before any of it is used: a manifest of that name
-- that validates, signed, over exactly these bytes.
function M.check_shared(body, name)
  if type(body) ~= "table" or type(body.manifest) ~= "table" then return nil, "it holds no manifest" end
  local m = body.manifest
  if type(body.sig) ~= "table" then return nil, "it is not signed" end
  if m.name ~= name then return nil, "it is shared as '" .. tostring(name) .. "' but names itself '" .. tostring(m.name) .. "'" end
  local why = M.validate(m)
  if why then return nil, why end
  local h = M.hash(m)
  local sig, serr = require("skillpack").check(json.encode(body.sig), { id = M.trust_id(name), version = M.SHARE_VERSION }, h)
  if not sig then return nil, serr end
  return m, { id = M.trust_id(name), version = h:sub(1, 12), hash = h, capabilities = m.capabilities or {},
              signature = { principal = sig.principal, key = sig.key }, sig = body.sig }
end
M.SHARE_VERSION = "1"

local function need_store()
  if not (rawget(_G, "bog") and bog.db and bog.store and bog.store.kv_set) then
    return "the store is not open"
  end
end

local function project_of(opts)
  local P = require("project")
  local project = (opts and opts.project) or P.current()
  if project == P.GLOBAL then
    return nil, "a domain-pack belongs to a project; switch to one (or name it) first"
  end
  if not P.get(project) then return nil, "no project called '" .. tostring(project) .. "'" end
  return project
end

local function glossary(m)
  local lines = {}
  for _, v in ipairs(m.vocabulary or {}) do lines[#lines + 1] = "- " .. v.term .. ": " .. v.meaning end
  return table.concat(lines, "\n")
end

-- get(project, name) -> the installed record { manifest, skills, tools, terms }
function M.get(project, name)
  if need_store() then return nil end
  local raw = bog.store.kv_get(kv_key(project, name))
  local ok, rec = pcall(json.decode, raw or "")
  if ok and type(rec) == "table" and type(rec.manifest) == "table" then return rec end
end

-- The packs installed in a project, by name: kept as one key per project so
-- listing does not depend on how the key-value store is laid out.
local function index_key(project) return "domainpacks:" .. project end
function M.names(project)
  if need_store() then return {} end
  local ok, list = pcall(json.decode, bog.store.kv_get(index_key(project)) or "")
  return (ok and type(list) == "table") and list or {}
end
local function index_set(project, name, present)
  local list, out = M.names(project), {}
  for _, n in ipairs(list) do if n ~= name then out[#out + 1] = n end end
  if present then out[#out + 1] = name; table.sort(out) end
  bog.store.kv_set(index_key(project), json.encode(out))
end

-- list(project?) -> { { name, description, terms, tools, skills, trust? }, ... }
-- trust (packtrust.status, and the signer) only for a pack that was shared.
function M.list(project)
  project = project or require("project").current()
  local out = {}
  if need_store() then return out end
  for _, name in ipairs(M.names(project)) do
    local rec = M.get(project, name)
    if rec then
      out[#out + 1] = { name = name, description = rec.manifest.description,
        terms = #rec.terms, tools = #rec.tools, skills = #rec.skills,
        signer = rec.origin and rec.origin.signature.principal or nil,
        trust = rec.origin and require("packtrust").status(rec.origin) or nil }
    end
  end
  return out
end

-- The other projects whose install of pack `name` holds skill `sn`. Skill
-- names are global, so one pack installed in two projects shares its skills:
-- each project keys them, and they go only when the last project drops them.
local function holders(sn, name, except)
  local out = {}
  for _, p in ipairs(require("project").list()) do
    local pn = p.name
    if pn ~= except then
      local rec = M.get(pn, name)
      for _, x in ipairs(rec and rec.skills or {}) do
        if x == sn then out[#out + 1] = pn; break end
      end
    end
  end
  return out
end

local function remove(project, rec)
  local skills = require("skills")
  local name = rec.manifest.name
  for _, sn in ipairs(rec.skills) do
    local others = holders(sn, name, project)
    if #others > 0 then
      pcall(bog.store.skill_projects_put, sn, others)
    else
      bog.store.kv_del("skill:" .. sn)
      if skills._dbcache then skills._dbcache[sn] = nil end
      package.loaded["skills." .. sn] = nil
      pcall(bog.store.skill_projects_put, sn, {})
      -- a removed skill provides nothing: this prunes its tools from the registry
      pcall(require("tools").materialize_skill, sn)
    end
  end
  for _, title in ipairs(rec.terms) do pcall(bog.store.mem_del, title, project) end
  bog.store.kv_del(kv_key(project, name))
  index_set(project, name, false)
end

-- uninstall(name, { project }) -> true | nil, why
function M.uninstall(name, opts)
  local why = need_store(); if why then return nil, why end
  local project, perr = project_of(opts); if not project then return nil, perr end
  local rec = M.get(project, name)
  if not rec then return nil, "no domain-pack '" .. tostring(name) .. "' in project " .. project end
  remove(project, rec)
  return true
end

-- Another project holding a different pack of this name, where either came from
-- someone else. Skill names are global, so installing would change what that
-- project runs, and whose code it is, from here.
local function clash(name, origin, project)
  for _, p in ipairs(require("project").list()) do
    local rec = p.name ~= project and M.get(p.name, name)
    if rec and (rec.origin and rec.origin.hash) ~= (origin and origin.hash) then return p.name end
  end
end

-- The origin of a manifest that is, byte for byte, one a colleague shared in the
-- team folder: copying it out of there and installing it is installing theirs.
-- Returns nil for one this person signed, or one not shared; nil, why when it is
-- there but would be refused. Who the version says it is from is not asked:
-- anyone who can write to the folder can write that. An older version is as much
-- theirs as the current one, so the whole history is looked through.
local function shared_origin(m, opts)
  local h = M.hash(m)
  local ok, art = pcall(function()
    return require("moot").get("domainpack", m.name, { principal = opts and opts.principal, root = opts and opts.root })
  end)
  local body = ok and art and art.body
  if type(body) ~= "table" or type(body.manifest) ~= "table" or M.hash(body.manifest) ~= h then
    local theirs, refused
    for _, v in ipairs(require("moot").files("domainpack", opts)) do
      local b = v.art.body
      local okh, vh = pcall(function() return M.hash(b.manifest) end)
      if okh and vh == h then
        local good, o = M.check_shared(b, m.name)
        if not good then refused = refused or { from = v.art.from, why = o }
        elseif require("packtrust").status(o).tier == "own" then return nil
        else theirs = theirs or o end
      end
    end
    if theirs or not refused then return theirs end
    return nil, "domain-pack '" .. m.name .. "' was shared by " .. tostring(refused.from) .. " and is refused: "
      .. tostring(refused.why)
  end
  local same, origin = M.check_shared(body, m.name)
  if not same then return nil, "domain-pack '" .. m.name .. "' is shared by " .. tostring(art.from) .. " and refused: " .. tostring(origin) end
  if require("packtrust").status(origin).tier == "own" then return nil end
  return origin
end

-- install(manifest | json, { project }) -> report | nil, why
--   report = { name, project, skills = {...}, tools = {...}, terms = n, replaced,
--              trust? }
local function install(m, opts, origin)
  local why = need_store(); if why then return nil, why end
  if type(m) == "string" then
    local ok, d = pcall(json.decode, m)
    if not ok or type(d) ~= "table" then return nil, "the manifest is not JSON" end
    m = d
  end
  if type(m) == "table" and m.sig ~= nil then
    -- What export() gave for somebody else's pack. The signature is over the
    -- manifest without it.
    local bare = {}
    for k, v in pairs(m) do if k ~= "sig" then bare[k] = v end end
    local good, from = M.check_shared({ manifest = bare, sig = m.sig }, m.name)
    if not good then return nil, "domain-pack '" .. tostring(m.name) .. "' refused: " .. tostring(from) end
    m = bare
    -- one's own come home again is installed as it was made: with no origin
    if require("packtrust").status(from).tier ~= "own" then origin = from end
  end
  why = M.validate(m); if why then return nil, why end
  local project, perr = project_of(opts); if not project then return nil, perr end
  if not origin then
    -- Exporting a shared pack and installing the manifest is still that pack:
    -- it does not become this machine's own by the round trip.
    local ok, known = pcall(json.decode, bog.store.kv_get(ORIGIN .. M.hash(m)) or "")
    if ok and type(known) == "table" and known.hash == M.hash(m) then origin = known end
  end
  if not origin then
    origin, why = shared_origin(m, opts)
    if why then return nil, why end
  end
  local other = clash(m.name, origin, project)
  if other then
    return nil, "project " .. other .. " has a different domain-pack '" .. m.name
      .. "', and one of the two is shared; uninstall that one first"
  end
  local skills = require("skills")
  -- a schema or name the skill writer cannot take is a refusal, not a raise
  -- half way through
  local function save(...)
    local ok, r, err = pcall(skills.save, ...)
    if not ok then return nil, r end
    return r, err
  end
  local carrier = M.carrier(m.name)
  -- a pack does not take over a skill it did not create
  local prev = M.get(project, m.name)
  local own = {}
  for _, sn in ipairs(prev and prev.skills or {}) do own[sn] = true end
  local names = { carrier }
  for _, sn in ipairs(sorted_keys(m.skills)) do names[#names + 1] = M.skill_name(m.name, sn) end
  for _, sn in ipairs(names) do
    if not own[sn] and skills.load(sn) and #holders(sn, m.name, project) == 0 then
      return nil, "a skill called '" .. sn .. "' already exists and is not this pack's"
    end
  end
  if prev then remove(project, prev) end

  local rec = { manifest = m, skills = {}, tools = {}, terms = {}, origin = origin }
  -- On every skill of the pack, not only the one with the bodies: each is what
  -- its signer wrote, and none may be exported as this person's own.
  local from = origin and { id = origin.id, version = origin.version, hash = origin.hash,
    capabilities = origin.capabilities, signature = origin.signature } or nil
  local function rollback(err)
    pcall(remove, project, rec)
    return nil, err
  end

  -- the carrier: every action and verifier, granted together, and the
  -- glossary as its instructions so an agent given it speaks the domain
  local provides = {}
  for _, kind in ipairs({ "actions", "verifiers" }) do
    for tname, d in pairs(m[kind] or {}) do
      provides[tname] = { description = (kind == "verifiers" and "[verifier] " or "") .. (d.description or tname),
        input_schema = d.input_schema, body = d.body, cpu = d.cpu }
      rec.tools[#rec.tools + 1] = M.tool_name(m.name, tname)
    end
  end
  table.sort(rec.tools)
  local voc = glossary(m)
  local ok, err = save(carrier, {
    description = "The " .. m.name .. " domain" .. (m.description and (": " .. m.description) or "")
      .. " Its actions and verifiers as tools, and its vocabulary.",
    instructions = "You are working in the " .. m.name .. " domain."
      .. (voc ~= "" and ("\n\nVocabulary:\n" .. voc) or ""),
    tools = {}, provides = provides, invocation = "model",
    origin = from,
  }, "domainpack:" .. m.name, "db")
  if not ok then return rollback("carrier skill: " .. tostring(err)) end
  rec.skills[#rec.skills + 1] = carrier

  for _, sn in ipairs(sorted_keys(m.skills)) do
    local s = m.skills[sn]
    local qual = M.skill_name(m.name, sn)
    local tools = {}
    for _, u in ipairs(s.uses or {}) do tools[#tools + 1] = M.tool_name(m.name, u) end
    if s.verify then
      local vt = M.tool_name(m.name, s.verify)
      local have = false
      for _, t in ipairs(tools) do if t == vt then have = true end end
      if not have then tools[#tools + 1] = vt end
    end
    local oks, serr = save(qual, {
      description = s.description or (m.name .. ": " .. sn),
      instructions = s.instructions .. (voc ~= "" and ("\n\nVocabulary of the " .. m.name .. " domain:\n" .. voc) or ""),
      -- code = true: on a unit run of the skill (spawn{skills=}) the verifier
      -- runs in code on the answer, as well as being offered to the model
      tools = tools, verify = s.verify and { tool = M.tool_name(m.name, s.verify), code = true } or nil,
      invocation = "model", origin = from,
    }, "domainpack:" .. m.name, "db")
    if not oks then return rollback("skill " .. qual .. ": " .. tostring(serr)) end
    rec.skills[#rec.skills + 1] = qual
  end
  for _, sn in ipairs(rec.skills) do skills.key_to_project(sn, project) end

  for _, v in ipairs(m.vocabulary or {}) do
    local title = v.term .. " (" .. m.name .. ")"
    local okm, merr = pcall(bog.store.mem_put, title, v.meaning, project)
    if not okm then return rollback("vocabulary: " .. tostring(merr)) end
    rec.terms[#rec.terms + 1] = title
  end

  bog.store.kv_set(kv_key(project, m.name), json.encode(rec))
  if origin then bog.store.kv_set(ORIGIN .. origin.hash, json.encode(origin)) end
  index_set(project, m.name, true)
  if rawget(_G, "bog") and bog.events and bog.events.emit then
    pcall(bog.events.emit, "domainpack:installed", { name = m.name, project = project })
  end
  return { name = m.name, project = project, skills = rec.skills, tools = rec.tools,
           terms = #rec.terms, replaced = prev ~= nil,
           signer = origin and origin.signature.principal or nil,
           trust = origin and require("packtrust").status(origin) or nil }
end
function M.install(m, opts) return install(m, opts) end

local function installed(name, opts)
  local why = need_store(); if why then return nil, why end
  local project, perr = project_of(opts); if not project then return nil, perr end
  local rec = M.get(project, name)
  if not rec then return nil, "no domain-pack '" .. tostring(name) .. "' in project " .. project end
  return rec
end

-- share_body(name, { project }) -> moot body { manifest, sig } | nil, why. A pack
-- that came from someone else goes on with their signature, not a new one.
function M.share_body(name, opts)
  local rec, why = installed(name, opts)
  if not rec then return nil, why end
  local m = rec.manifest
  if rec.origin then return { manifest = m, sig = rec.origin.sig } end
  local SP = require("skillpack")
  local h = M.hash(m)
  local sig, key, me = SP.person_sign(SP.message(M.trust_id(name), M.SHARE_VERSION, h))
  if not sig then return nil, key end
  return { manifest = m, sig = { format = SP.FORMAT, alg = SP.ALG, principal = me, key = key, hash = h, sig = sig } }
end

-- install_shared(name, { project, principal?, root? }) -> report | nil, why: the
-- domain-pack of that name in the team binding, if the acting principal may see
-- it. The report also has `conflicts`, how many concurrent versions lost to it.
function M.install_shared(name, opts)
  local why = need_store(); if why then return nil, why end
  local art = require("moot").get("domainpack", tostring(name), opts)
  if not art then return nil, "no shared domain-pack '" .. tostring(name) .. "' you can see" end
  local m, origin = M.check_shared(art.body, name)
  if not m then return nil, "domain-pack '" .. tostring(name) .. "' refused: " .. tostring(origin) end
  local r, err = install(m, opts, origin)
  if not r then return nil, err end
  r.conflicts = #art.conflicts
  return r
end

-- subject(name, { project }?) -> what to review or bless (lua/packtrust.lua) for
-- an installed shared pack. Without a project, the one every project agrees on.
function M.subject(name, opts)
  local why = need_store(); if why then return nil, why end
  local rec
  if opts and opts.project then
    local project, perr = project_of(opts); if not project then return nil, perr end
    rec = M.get(project, name)
  else
    for _, p in ipairs(require("project").list()) do rec = rec or M.get(p.name, name) end
  end
  if not rec then return nil, "no domain-pack '" .. tostring(name) .. "' is installed" end
  if not rec.origin then return nil, "domain-pack '" .. tostring(name) .. "' was made here; it needs no blessing" end
  if M.hash(rec.manifest) ~= rec.origin.hash then
    return nil, "the installed domain-pack '" .. tostring(name) .. "' is not what was signed; install it again"
  end
  local s = {}
  for k, v in pairs(rec.origin) do s[k] = v end
  s.files = M.files(rec.manifest)
  return s
end

-- export(name, { project }) -> manifest | nil, why: what was installed, to
-- install somewhere else. A pack that came from someone else goes with their
-- signature (`sig`), or on a machine that never saw it shared it would arrive as
-- that machine's own.
function M.export(name, opts)
  local rec, why = installed(name, opts)
  if not rec then return nil, why end
  if not rec.origin then return rec.manifest end
  local out = {}
  for k, v in pairs(rec.manifest) do out[k] = v end
  out.sig = rec.origin.sig
  return out
end

-- The model-facing entry point: the domain_modeling skill provides it as a
-- tool, so it is only offered to an agent doing domain modeling.
function M.tool(a)
  a = a or {}
  local action = a.action or "list"
  local opts = { project = a.project }
  local function err(s) return "Tool error: [validation_error] " .. tostring(s) end
  if action == "install" then
    local r, why = M.install(a.manifest, opts)
    if not r then return err(why) end
    return string.format("%s domain-pack '%s' in project %s: %d skills (%s), %d tools, %d vocabulary terms.",
      r.replaced and "Replaced" or "Installed", r.name, r.project, #r.skills,
      table.concat(r.skills, ", "), #r.tools, r.terms)
  elseif action == "list" then
    local P = require("project")
    local rows = M.list(a.project or P.current())
    if #rows == 0 then return "No domain-packs in this project." end
    local out = {}
    for _, r in ipairs(rows) do
      out[#out + 1] = string.format("%s: %d skills, %d tools, %d terms%s", r.name, r.skills, r.tools, r.terms,
        r.description and (" -- " .. r.description) or "")
    end
    return table.concat(out, "\n")
  elseif action == "export" then
    local m, why = M.export(a.name, opts)
    if not m then return err(why) end
    return json.encode(m)
  elseif action == "uninstall" then
    local ok, why = M.uninstall(a.name, opts)
    if not ok then return err(why) end
    return "Removed domain-pack '" .. tostring(a.name) .. "'."
  end
  return err("action must be install, list, export or uninstall")
end

return M
