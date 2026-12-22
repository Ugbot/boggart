-- roles.lua -- a role is a named, versioned bundle over the catalog: the
-- skills, tools and MCP servers an agent may use, plus an optional default
-- model and agent spec (BTEAM-69). A session runs AS a role: it is offered
-- only the role's set and can dispatch nothing outside it.
--
-- Not the model roles of lua/catalog.lua (`boggart models role critic ...`),
-- which bind an intent to a model. A role bundle may name a model; it does
-- not bind one.
--
-- Membership is a bitset over a stable catalog index, so a check is an AND
-- and a role record stays small however much the catalog grows:
--
--   kv role.catalog      JSON array of "kind:name"; position = bit. Append
--                        only: an entry keeps its bit for good, so a role
--                        written before the catalog grew decodes the same.
--   kv role.def.<name>   JSON { name, version, bits, model?, agent?, teams?, created, updated }
--                        bits = the bitset as hex, 8 digits per 32-bit word.
--
-- Kinds: skill:<name>, tool:<name> (a trailing * matches a prefix, as an
-- agent allow set does), mcp:<server> (every tool of that server),
-- memory:<scope> (a scoped memory store, lua/memory.lua, the role may open:
-- see memory_authorizer).
--
-- Teams: a role may carry teams (lua/access.lua, BTEAM-70). It is then
-- visible -- listed, usable, runnable -- only to a principal in one of them.
-- A role with no teams is everyone's on this machine, as roles were before
-- teams: a role has no owner, so "no teams" cannot mean "the owner's alone"
-- the way it does for a shared artifact.
--
-- The team binding: a role may also come from <repo>/.boggart/team/ as a moot
-- `role` artifact (lua/moot.lua, docs/moot.md) with body { members, model?,
-- agent? }. Its teams are the folders that hold it and its owner is its
-- author, so the access rule there is the moot one: a `_private` role is its
-- author's alone. A store role of the same name comes first, as a local skill
-- shadows a team one. A team role is changed by sharing a new version, never
-- through `boggart role add|set|delete`, which would fork it silently.
local json = require("json")
local M = {}

M.KINDS = { skill = true, tool = true, mcp = true, memory = true }
local CATALOG_KEY = "role.catalog"
local DEF_PREFIX = "role.def."

M.USAGE = [[
usage: boggart role list [--json]
       boggart role show ROLE [--json]
       boggart role create ROLE [--model M] [--agent A] [--teams T,U] [MEMBER...]
       boggart role add ROLE MEMBER...
       boggart role remove ROLE MEMBER...
       boggart role set ROLE --model M | --agent A | --teams T,U   (empty clears)
       boggart role delete ROLE

  MEMBER is skill:NAME, tool:NAME (tool:mcp__srv__* allowed), mcp:SERVER or
  memory:SCOPE. A bare NAME is a skill when one of that name exists, else a
  tool. A role with --teams is visible only to members of one of them.
  Run as a role with `boggart -p --role ROLE "..."` or `/role ROLE`.]]

-- ---- bitsets ----------------------------------------------------------------------
-- An array of 32-bit words, word w holding bits (w-1)*32 .. w*32-1. 32 rather
-- than 64 so the hex form never meets Lua's signed-integer formatting.

local function bit_set(b, i, on)
  local w, m = i // 32 + 1, 1 << (i % 32)
  for k = #b + 1, w do b[k] = 0 end
  if on then b[w] = b[w] | m else b[w] = b[w] & ~m end
end

local function bit_test(b, i)
  local w = b[i // 32 + 1]
  return w ~= nil and (w & (1 << (i % 32))) ~= 0
end

function M.encode_bits(b)
  local n = #b
  while n > 0 and b[n] == 0 do n = n - 1 end
  local out = {}
  for k = 1, n do out[k] = string.format("%08x", b[k]) end
  return table.concat(out)
end

function M.decode_bits(s)
  local b = {}
  if type(s) ~= "string" then return b end
  for chunk in s:gmatch("%x%x%x%x%x%x%x%x") do b[#b + 1] = tonumber(chunk, 16) end
  return b
end

-- any(a AND b): the whole membership check.
function M.intersects(a, b)
  for k = 1, math.min(#a, #b) do
    if (a[k] & b[k]) ~= 0 then return true end
  end
  return false
end

M.bit_set, M.bit_test = bit_set, bit_test

-- ---- the catalog index ---------------------------------------------------------------

local function store()
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get and st.kv_set) then return nil end
  return st
end

function M.catalog()
  local st = store()
  local raw = st and st.kv_get(CATALOG_KEY)
  if not raw or raw == "" then return {}, raw end
  local ok, list = pcall(json.decode, raw)
  if not ok or type(list) ~= "table" then return {}, raw end
  return list, raw
end

-- The bit of "kind:name", appending it when it is new. -> index (0-based)
-- | nil, err. A compare-and-set append, so two processes adding members at
-- once cannot hand the same bit to two names.
function M.index_of(key, create)
  local st = store()
  if not st then return nil, "the store is not open" end
  for _ = 1, 20 do
    local list, raw = M.catalog()
    for i, k in ipairs(list) do if k == key then return i - 1 end end
    if not create then return nil end
    list[#list + 1] = key
    local nxt = json.encode(list)
    local ok
    if st.kv_compare_set then ok = st.kv_compare_set(CATALOG_KEY, raw, nxt)
    else st.kv_set(CATALOG_KEY, nxt); ok = true end
    if ok then return #list - 1 end
  end
  return nil, "the role catalog kept changing under this write"
end

-- ---- members ----------------------------------------------------------------------

local function skill_exists(name)
  local ok, S = pcall(require, "skills")
  return ok and S.load(name) ~= nil
end

-- "kind:name" from what a person typed. -> key | nil, err
function M.parse_member(word)
  word = tostring(word or "")
  local kind, name = word:match("^(%a+):(.+)$")
  if kind and not M.KINDS[kind] then kind, name = nil, nil end
  if not kind then
    name = word
    kind = skill_exists(word) and "skill" or "tool"
  end
  if name == "" or name:find("[%s%c]") then return nil, "not a member: '" .. word .. "'" end
  if kind == "mcp" and not name:match("^[%w_%-]+$") then return nil, "not an MCP server name: '" .. name .. "'" end
  if kind == "memory" and #name > 128 then return nil, "not a memory scope: '" .. name .. "'" end
  if kind == "skill" and not skill_exists(name) then return nil, "no skill named '" .. name .. "'" end
  return kind .. ":" .. name
end

-- ---- records ----------------------------------------------------------------------

local function valid_name(name)
  return type(name) == "string" and name:match("^[%w_%-]+$") ~= nil and #name <= 64
end

local function read_rec(name)
  local st = store()
  local raw = st and st.kv_get(DEF_PREFIX .. name)
  if not raw or raw == "" then return nil end
  local ok, rec = pcall(json.decode, raw)
  if not ok or type(rec) ~= "table" then return nil end
  return rec
end

local function write_rec(rec)
  local st = store()
  if not st then return nil, "the store is not open" end
  rec.updated = os.time()
  st.kv_set(DEF_PREFIX .. rec.name, json.encode(rec))
  return true
end

-- A team list as stored: sorted valid names, or nil for none.
local function team_field(v)
  local list = require("access").team_list(v)
  return #list > 0 and list or nil
end

local function fill_members(role)
  for i, key in ipairs(M.catalog()) do
    if bit_test(role.bits, i - 1) then
      role.members[#role.members + 1] = key
      local kind, n = key:match("^(%a+):(.+)$")
      if kind == "skill" then role.skills[#role.skills + 1] = n
      elseif kind == "tool" then role.tools[#role.tools + 1] = n
      elseif kind == "mcp" then role.mcp[#role.mcp + 1] = n
      elseif kind == "memory" then role.memory[#role.memory + 1] = n end
    end
  end
  table.sort(role.members); table.sort(role.skills); table.sort(role.tools); table.sort(role.mcp)
  table.sort(role.memory)
  return role
end

-- A member key as a team role body carries it. Stricter than parse_member
-- in one way (the kind must be written out: a bare name's meaning depends
-- on the reader's skills) and looser in another (a skill this machine lacks
-- is kept: it resolves to nothing here, which narrows, never widens).
local function body_member(w)
  if type(w) ~= "string" then return nil end
  local kind, n = w:match("^(%a+):(.+)$")
  if not (kind and M.KINDS[kind]) or n:find("[%s%c]") or #n > 128 then return nil end
  if kind == "mcp" and not n:match("^[%w_%-]+$") then return nil end
  return kind .. ":" .. n
end

-- role_of(body) -> { members, model?, agent? } | nil, why: a team role's body
-- read as data. A member it cannot read refuses the whole role, since
-- dropping one would hand out a role its author did not write.
function M.role_of(body)
  if type(body) ~= "table" or type(body.members) ~= "table" then return nil, "no members list" end
  local out = { members = {} }
  for _, w in ipairs(body.members) do
    local key = body_member(w)
    if not key then return nil, "not a member: " .. tostring(w) end
    out.members[#out.members + 1] = key
  end
  for _, f in ipairs({ "model", "agent" }) do
    if body[f] ~= nil and (type(body[f]) ~= "string" or body[f] == "") then return nil, "bad " .. f end
    out[f] = body[f]
  end
  return out
end

-- from_binding(name) -> role | nil: the team role of that name, whoever
-- asks (as get). Bits come from the shared catalog index, so a check on a
-- team role is the same AND as on a stored one.
local function from_binding(name)
  local okm, moot = pcall(require, "moot")
  if not okm then return nil end
  local okr, merged = pcall(moot.all)
  local m = okr and type(merged) == "table" and merged["role/" .. name] or nil
  if not m then return nil end
  local body = M.role_of(m.body)
  if not body then return nil end
  local bits = {}
  for _, key in ipairs(body.members) do
    local i = M.index_of(key, true)
    if i then bit_set(bits, i, true) end
  end
  return fill_members({ name = name, version = math.max(1, m.versions or 1), model = body.model,
                        agent = body.agent, teams = #m.teams > 0 and m.teams or nil, owner = m.from,
                        source = "team", ref = m.version, bits = bits,
                        members = {}, skills = {}, tools = {}, mcp = {}, memory = {} })
end

-- get(name) -> role | nil. A role: { name, version, model, agent, teams,
-- members = { "kind:name", ... } sorted, skills, tools, mcp, memory (lists),
-- bits (array), source ("store" | "team"), owner (team roles) }. Found
-- whoever asks: visibility is visible()'s question.
function M.get(name)
  if not valid_name(name) then return nil end
  local rec = read_rec(name)
  if not rec then return from_binding(name) end
  return fill_members({ name = rec.name, version = rec.version or 1, model = rec.model, agent = rec.agent,
                        teams = team_field(rec.teams), created = rec.created, updated = rec.updated,
                        bits = M.decode_bits(rec.bits), source = "store",
                        members = {}, skills = {}, tools = {}, mcp = {}, memory = {} })
end

-- visible(role, principal?) -> bool, why. The access rule (lua/access.lua)
-- over the role's teams; principal nil = whoever is acting now.
function M.visible(role, principal)
  if not (role and (role.teams or role.owner)) then return true end
  return require("access").visible(principal, { owner = role.owner, teams = role.teams })
end

-- has(role, "kind:name") -> bool: one AND against the member's bit.
function M.has(role, key)
  local i = M.index_of(key, false)
  return i ~= nil and bit_test(role.bits or {}, i)
end

-- list(opts?) -> the roles the acting principal (opts.principal) may see;
-- opts.all lists every role.
function M.list(opts)
  opts = opts or {}
  local st = store()
  local out = {}
  local seen = {}
  for _, row in ipairs(st and st.kv_list and st.kv_list(DEF_PREFIX) or {}) do
    local n = row.key:sub(#DEF_PREFIX + 1)
    local r = M.get(n)
    if r then seen[r.name] = true end
    if r and (opts.all or M.visible(r, opts.principal)) then out[#out + 1] = r end
  end
  local okm, moot = pcall(require, "moot")
  local okr, merged = false, nil
  if okm then okr, merged = pcall(moot.all) end
  for key in pairs(okr and type(merged) == "table" and merged or {}) do
    local n = key:match("^role/(.+)$")
    if n and not seen[n] then
      local r = M.get(n)
      if r and (opts.all or M.visible(r, opts.principal)) then out[#out + 1] = r end
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- share_body(name) -> body | nil, err: a stored role as a team role body
-- (`boggart team share role NAME`). Teams are not in it: the folder it is
-- shared into is its team.
function M.share_body(name)
  local role = M.get(name)
  if not (role and M.visible(role)) then return nil, "no role named '" .. tostring(name) .. "'" end
  return { members = #role.members > 0 and role.members or json.array, model = role.model, agent = role.agent }
end

local function team_role_refusal(name)
  return "role '" .. name .. "' comes from the team binding (.boggart/team); change it with "
    .. "`boggart team share role " .. name .. " --team TEAM --file BODY.json`"
end

-- create{name, model?, agent?, members?} -> role | nil, err
function M.create(o)
  o = o or {}
  if not valid_name(o.name) then return nil, "a role name (letters, digits, _ and -) is required" end
  if read_rec(o.name) then return nil, "role '" .. o.name .. "' already exists" end
  if o.agent and o.agent ~= "" and not require("agents").load(o.agent) then
    return nil, "no agent spec named '" .. tostring(o.agent) .. "'"
  end
  -- Every member checked before anything is written: a typo must not leave
  -- an empty role behind.
  for _, w in ipairs(o.members or {}) do
    local key, err = M.parse_member(w)
    if not key then return nil, err end
  end
  local teams = team_field(o.teams)
  if o.teams and o.teams ~= "" and not teams then return nil, "not a team list: '" .. tostring(o.teams) .. "'" end
  local rec = { name = o.name, version = 1, bits = "", created = os.time(), teams = teams,
                model = (o.model ~= "" and o.model) or nil, agent = (o.agent ~= "" and o.agent) or nil }
  local ok, err = write_rec(rec)
  if not ok then return nil, err end
  if o.members and #o.members > 0 then
    local r, e = M.change(o.name, o.members, true, true)
    if not r then return nil, e end
  end
  return M.get(o.name)
end

-- change(name, words, on) -> role | nil, err. Adds (on) or removes members;
-- the version goes up once per change that altered the set.
function M.change(name, words, on, quiet_version)
  local rec = read_rec(name)
  if not rec and from_binding(name) then return nil, team_role_refusal(name) end
  if not rec then return nil, "no role named '" .. tostring(name) .. "'" end
  local bits = M.decode_bits(rec.bits)
  local before = M.encode_bits(bits)
  for _, w in ipairs(words or {}) do
    local key, err = M.parse_member(w)
    if not key then return nil, err end
    local i, ierr = M.index_of(key, on)
    if on and not i then return nil, ierr end
    if i then bit_set(bits, i, on) end
  end
  rec.bits = M.encode_bits(bits)
  if rec.bits ~= before and not quiet_version then rec.version = (rec.version or 1) + 1 end
  local ok, err = write_rec(rec)
  if not ok then return nil, err end
  return M.get(name)
end

function M.set(name, field, value)
  local rec = read_rec(name)
  if not rec and from_binding(name) then return nil, team_role_refusal(name) end
  if not rec then return nil, "no role named '" .. tostring(name) .. "'" end
  if field ~= "model" and field ~= "agent" and field ~= "teams" then
    return nil, "only model, agent and teams can be set"
  end
  if value == "" then value = nil end
  if field == "agent" and value and not require("agents").load(value) then
    return nil, "no agent spec named '" .. tostring(value) .. "'"
  end
  local changed = rec[field] ~= value
  if field == "teams" then
    local t = team_field(value)
    if value and not t then return nil, "not a team list: '" .. tostring(value) .. "'" end
    value = t
    changed = table.concat(rec.teams or {}, ",") ~= table.concat(t or {}, ",")
  end
  if changed then
    rec[field] = value
    rec.version = (rec.version or 1) + 1
  end
  local ok, err = write_rec(rec)
  if not ok then return nil, err end
  return M.get(name)
end

function M.delete(name)
  local st = store()
  if not st then return nil, "the store is not open" end
  if not read_rec(name) and from_binding(name) then return nil, team_role_refusal(name) end
  if not read_rec(name) then return nil, "no role named '" .. tostring(name) .. "'" end
  st.kv_del(DEF_PREFIX .. name)
  return true
end

-- ---- running as a role ------------------------------------------------------------

-- resolve(role) -> skills, allow, instructions_prefix.
--   skills  the role's skills, then the agent spec's
--   allow   what the role may run: the tools those skills grant, the role's
--           tools, and mcp__<server>__* for each of its servers. Never empty:
--           an empty allow set means the whole registry to lua/thread.lua,
--           and a role must narrow, never widen.
function M.resolve(role)
  local spec = role.agent and require("agents").load(role.agent) or nil
  local skills, seen = {}, {}
  local function add(n) if not seen[n] then seen[n] = true; skills[#skills + 1] = n end end
  for _, n in ipairs(role.skills or {}) do add(n) end
  for _, n in ipairs(spec and type(spec.skills) == "table" and spec.skills or {}) do add(n) end
  local _, allow = require("skills").resolve(skills)
  allow = allow or {}
  for _, t in ipairs(role.tools or {}) do allow[t] = true end
  for _, s in ipairs(role.mcp or {}) do allow["mcp__" .. s .. "__*"] = true end
  if next(allow) == nil then allow["role:" .. role.name .. ":nothing"] = true end
  local prefix = spec and type(spec.system) == "string" and spec.system or nil
  return skills, allow, prefix
end

-- memory_authorizer(sess, base?) -> authorize(scope, operation) for
-- lua/memory.lua's open{authorize=...}. A session running as a role may open
-- only the role's memory:<scope> members; outside a role, base decides (no
-- base: allowed). A role deleted since it was chosen opens nothing, as its
-- turn runs nothing. Read at each call, so a member removed mid-session is
-- refused from then on.
function M.memory_authorizer(sess, base)
  return function(scope, operation)
    local name = sess and sess.role
    if name then
      local role = M.get(name)
      if not (role and M.visible(role) and M.has(role, "memory:" .. tostring(scope))) then return false end
    end
    if base then return base(scope, operation) == true end
    return true
  end
end

-- The role as an agent spec { system?, model?, skills, mcp } for
-- `boggart export --role` (lua/portable.lua). nil when no such role, or it
-- is for teams the acting principal is not in.
function M.as_spec(name)
  local role = M.get(name)
  if not (role and M.visible(role)) then return nil end
  local skills, _, system = M.resolve(role)
  return { system = system, model = role.model, skills = skills, mcp = role.mcp, role_version = role.version }
end

-- use(sess, name|nil, opts) -> role | nil, err. Puts the session in the role
-- (nil leaves it). The role's model becomes the session's unless opts.keep_model
-- (a --model given on the command line wins).
function M.use(sess, name, opts)
  opts = opts or {}
  if name == nil or name == "" or name == "off" or name == "none" then
    sess.role = nil
    return true
  end
  local role = M.get(name)
  if not role then return nil, "no role named '" .. tostring(name) .. "' (boggart role list)" end
  -- A role for other teams is refused as an unknown one would be, with why.
  local vis, why = M.visible(role, opts.principal)
  if not vis then return nil, "role '" .. role.name .. "' is " .. tostring(why) end
  sess.role = role.name
  if role.model and not opts.keep_model then
    sess.model = role.model
    if bog and bog.session and bog.session ~= sess and opts.mirror then bog.session.model = role.model end
  end
  return role
end

-- ---- CLI --------------------------------------------------------------------------

function M.describe(role)
  local out = { string.format("%s  v%d", role.name, role.version) }
  if role.model then out[#out + 1] = "  model   " .. role.model end
  if role.agent then out[#out + 1] = "  agent   " .. role.agent end
  if role.teams then out[#out + 1] = "  teams   " .. table.concat(role.teams, ", ") end
  if role.source == "team" then
    out[#out + 1] = "  source  team binding, by " .. tostring(role.owner) .. (role.teams and "" or " (private)")
  end
  out[#out + 1] = "  skills  " .. (#role.skills > 0 and table.concat(role.skills, ", ") or "-")
  out[#out + 1] = "  tools   " .. (#role.tools > 0 and table.concat(role.tools, ", ") or "-")
  out[#out + 1] = "  mcp     " .. (#role.mcp > 0 and table.concat(role.mcp, ", ") or "-")
  if #role.memory > 0 then out[#out + 1] = "  memory  " .. table.concat(role.memory, ", ") end
  return table.concat(out, "\n")
end

local function arr(t) return #t > 0 and t or json.array end

local function public(role)
  return { name = role.name, version = role.version, model = role.model or json.null,
           agent = role.agent or json.null, teams = role.teams or json.array, skills = arr(role.skills),
           tools = arr(role.tools), mcp = arr(role.mcp), memory = arr(role.memory), members = arr(role.members),
           source = role.source or "store", owner = role.owner or json.null }
end
M.public = public

function M.main(args)
  args = args or {}
  local verb = args[1]
  local rest, flags = {}, {}
  local i = 2
  while i <= #args do
    local a = args[i]
    if a == "--json" then flags.json = true
    elseif a == "--model" or a == "--agent" or a == "--teams" then
      i = i + 1
      if args[i] == nil then return M.USAGE, 2 end
      flags[a:sub(3)] = args[i]
    elseif a:match("^%-%-model=") or a:match("^%-%-agent=") or a:match("^%-%-teams=") then
      local k, v = a:match("^%-%-(%a+)=(.*)$")
      flags[k] = v
    elseif a == "-h" or a == "--help" then return M.USAGE, 0
    else rest[#rest + 1] = a end
    i = i + 1
  end
  if not store() or (bog.store.is_open and not bog.store.is_open()) then return "role: the store is not open", 1 end
  local function show(r)
    if flags.json then return json.encode(public(r)), 0 end
    return M.describe(r), 0
  end
  if verb == nil or verb == "-h" or verb == "--help" or verb == "help" then return M.USAGE, verb and 0 or 2 end
  if verb == "list" or verb == "ls" then
    local list = M.list()
    if flags.json then
      local out = {}
      for k, r in ipairs(list) do out[k] = public(r) end
      return json.encode(arr(out)), 0
    end
    if #list == 0 then return "no roles (boggart role create NAME skill:core ...)", 0 end
    local out = {}
    for _, r in ipairs(list) do
      out[#out + 1] = string.format("%-20s v%-3d %d skill%s, %d tool%s, %d server%s%s", r.name, r.version,
        #r.skills, #r.skills == 1 and "" or "s", #r.tools, #r.tools == 1 and "" or "s",
        #r.mcp, #r.mcp == 1 and "" or "s", r.model and ("  model " .. r.model) or "")
    end
    return table.concat(out, "\n"), 0
  end
  local name = table.remove(rest, 1)
  if not name then return M.USAGE, 2 end
  -- A role for teams the caller is not in is not there for them: no show,
  -- change or delete by name.
  if verb ~= "create" and M.get(name) and not M.visible(M.get(name)) then
    return "role: no role named '" .. name .. "'", 1
  end
  local r, err
  if verb == "show" then
    r = M.get(name)
    if not r then return "role: no role named '" .. name .. "'", 1 end
    return show(r)
  elseif verb == "create" then
    r, err = M.create({ name = name, model = flags.model, agent = flags.agent, teams = flags.teams, members = rest })
  elseif verb == "add" or verb == "remove" or verb == "rm" then
    if #rest == 0 then return M.USAGE, 2 end
    r, err = M.change(name, rest, verb == "add")
  elseif verb == "set" then
    if flags.model then r, err = M.set(name, "model", flags.model) end
    if not err and flags.agent then r, err = M.set(name, "agent", flags.agent) end
    if not err and flags.teams then r, err = M.set(name, "teams", flags.teams) end
    if not (flags.model or flags.agent or flags.teams) then return M.USAGE, 2 end
  elseif verb == "delete" then
    local ok, derr = M.delete(name)
    if not ok then return "role: " .. derr, 1 end
    return "deleted role " .. name, 0
  else
    return "role: unknown verb '" .. tostring(verb) .. "'\n" .. M.USAGE, 2
  end
  if not r then return "role: " .. tostring(err), 1 end
  return show(r)
end

-- /role [NAME|off]: the REPL's and the cTUI's view of the same thing.
function M.command(sess, rest)
  rest = tostring(rest or ""):match("^%s*(.-)%s*$")
  if rest == "" then
    local cur = sess and sess.role
    local out = { "role: " .. (cur or "(none: every tool)") }
    for _, r in ipairs(M.list()) do
      out[#out + 1] = string.format("  %s %s  v%d", r.name == cur and "*" or " ", r.name, r.version)
    end
    out[#out + 1] = "  /role NAME runs this conversation as NAME; /role off leaves it"
    return table.concat(out, "\n")
  end
  local r, err = M.use(sess, rest, { mirror = true })
  if not r then return "role: " .. tostring(err) end
  if r == true then return "role: off (every tool)" end
  return "role: " .. r.name .. " v" .. r.version .. "\n" .. M.describe(r)
end

return M
