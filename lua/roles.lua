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
--   kv role.def.<name>   JSON { name, version, bits, model?, agent?, created, updated }
--                        bits = the bitset as hex, 8 digits per 32-bit word.
--
-- Kinds: skill:<name>, tool:<name> (a trailing * matches a prefix, as an
-- agent allow set does), mcp:<server> (every tool of that server).
local json = require("json")
local M = {}

M.KINDS = { skill = true, tool = true, mcp = true }
local CATALOG_KEY = "role.catalog"
local DEF_PREFIX = "role.def."

M.USAGE = [[
usage: boggart role list [--json]
       boggart role show ROLE [--json]
       boggart role create ROLE [--model M] [--agent A] [MEMBER...]
       boggart role add ROLE MEMBER...
       boggart role remove ROLE MEMBER...
       boggart role set ROLE --model M | --agent A   (an empty value clears it)
       boggart role delete ROLE

  MEMBER is skill:NAME, tool:NAME (tool:mcp__srv__* allowed) or mcp:SERVER.
  A bare NAME is a skill when one of that name exists, else a tool.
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

-- get(name) -> role | nil. A role: { name, version, model, agent, members =
-- { "kind:name", ... } sorted, skills, tools, mcp (lists), bits (array) }.
function M.get(name)
  if not valid_name(name) then return nil end
  local rec = read_rec(name)
  if not rec then return nil end
  local bits = M.decode_bits(rec.bits)
  local role = { name = rec.name, version = rec.version or 1, model = rec.model, agent = rec.agent,
                 created = rec.created, updated = rec.updated, bits = bits,
                 members = {}, skills = {}, tools = {}, mcp = {} }
  for i, key in ipairs(M.catalog()) do
    if bit_test(bits, i - 1) then
      role.members[#role.members + 1] = key
      local kind, n = key:match("^(%a+):(.+)$")
      if kind == "skill" then role.skills[#role.skills + 1] = n
      elseif kind == "tool" then role.tools[#role.tools + 1] = n
      elseif kind == "mcp" then role.mcp[#role.mcp + 1] = n end
    end
  end
  table.sort(role.members); table.sort(role.skills); table.sort(role.tools); table.sort(role.mcp)
  return role
end

-- has(role, "kind:name") -> bool: one AND against the member's bit.
function M.has(role, key)
  local i = M.index_of(key, false)
  return i ~= nil and bit_test(role.bits or {}, i)
end

function M.list()
  local st = store()
  local out = {}
  for _, row in ipairs(st and st.kv_list and st.kv_list(DEF_PREFIX) or {}) do
    local n = row.key:sub(#DEF_PREFIX + 1)
    local r = M.get(n)
    if r then out[#out + 1] = r end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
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
  local rec = { name = o.name, version = 1, bits = "", created = os.time(),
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
  if not rec then return nil, "no role named '" .. tostring(name) .. "'" end
  if field ~= "model" and field ~= "agent" then return nil, "only model and agent can be set" end
  if value == "" then value = nil end
  if field == "agent" and value and not require("agents").load(value) then
    return nil, "no agent spec named '" .. tostring(value) .. "'"
  end
  if rec[field] ~= value then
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

-- The role as an agent spec { system?, model?, skills, mcp } for
-- `boggart export --role` (lua/portable.lua). nil when no such role.
function M.as_spec(name)
  local role = M.get(name)
  if not role then return nil end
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
  out[#out + 1] = "  skills  " .. (#role.skills > 0 and table.concat(role.skills, ", ") or "-")
  out[#out + 1] = "  tools   " .. (#role.tools > 0 and table.concat(role.tools, ", ") or "-")
  out[#out + 1] = "  mcp     " .. (#role.mcp > 0 and table.concat(role.mcp, ", ") or "-")
  return table.concat(out, "\n")
end

local function arr(t) return #t > 0 and t or json.array end

local function public(role)
  return { name = role.name, version = role.version, model = role.model or json.null,
           agent = role.agent or json.null, skills = arr(role.skills), tools = arr(role.tools),
           mcp = arr(role.mcp), members = arr(role.members) }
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
    elseif a == "--model" or a == "--agent" then
      i = i + 1
      if args[i] == nil then return M.USAGE, 2 end
      flags[a:sub(3)] = args[i]
    elseif a:match("^%-%-model=") or a:match("^%-%-agent=") then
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
  local r, err
  if verb == "show" then
    r = M.get(name)
    if not r then return "role: no role named '" .. name .. "'", 1 end
    return show(r)
  elseif verb == "create" then
    r, err = M.create({ name = name, model = flags.model, agent = flags.agent, members = rest })
  elseif verb == "add" or verb == "remove" or verb == "rm" then
    if #rest == 0 then return M.USAGE, 2 end
    r, err = M.change(name, rest, verb == "add")
  elseif verb == "set" then
    if flags.model then r, err = M.set(name, "model", flags.model) end
    if not err and flags.agent then r, err = M.set(name, "agent", flags.agent) end
    if not (flags.model or flags.agent) then return M.USAGE, 2 end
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
