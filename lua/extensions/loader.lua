-- extensions/loader.lua -- versioned Lua packs: install, activate, pin, roll back.
--
-- A pack is a directory with a pack.lua manifest naming the skills, tools,
-- workflows and event hooks it brings, the host API range it was written for,
-- the packs it depends on, and an optional profile (model, policy, MCP) for
-- the run that uses it. docs/extensions.md is the reference.
--
-- Before this the only units were single files (a skill, a tool, an ext module)
-- that could be edited in place. Editing in place has two failures packs
-- exist to remove: a change lands half-applied when its second file is bad, and
-- a run that started on the old code finishes on the new. So:
--
--   * install copies the pack into <BOGGART_HOME>/packs/<id>/<version>/ with
--     the hash of every file. An installed version is never rewritten; a
--     different body under the same version is refused.
--   * activate stages everything first (compiles tool bodies, loads and
--     validates skills, compiles workflows and hooks, checks names, the host
--     API and the dependency graph) and only then registers it. A refusal
--     leaves the registry, the hooks and the active set exactly as they were.
--   * a run takes a pin (the active versions when it began). A workflow run
--     started through start_workflow uses its pinned workflow version to the
--     end, and a version a live run holds cannot be removed. Skills resolve
--     through a pin too (skills.resolve(names, {pin=})), so an agent keeps
--     the skill text it started with while a newer one goes live.
--
-- What a pack declares never runs with host authority: tool and hook bodies
-- compile in the same sandbox define_tool uses, workflow sources run in the
-- workflow sandbox, and manifests and skill files are data loaded with an
-- empty environment under an instruction cap. The one exception is `entry`, a
-- boot extension (lua/ext.lua) that only runs when the user names the pack as
-- an extension; activate() never runs it.
--
-- This is the only pack format and the only place packs are read: lua/ext.lua
-- finds `pack:<id>` through locate() and read_manifest() and activates the
-- declared parts here, so there is one manifest, one loader and one layout.
local M = {}

local util = require("util")
local json = require("json")

-- The host API packs declare against (manifest `host`). The major moves when
-- something a pack can rely on changes shape: the manifest fields, the tool
-- file format, the hook payload or the workflow contract.
M.HOST_API = "1.0.0"
-- The manifest format this loader reads. A manifest must say which format it
-- is, so a future format is refused rather than half-read.
M.FORMAT = 1

local versions = {}   -- versions[id][version] = { manifest, dir, hash, files, art }
local active = {}     -- active[id] = version
local registered = {} -- registered[id] = { version, tools = {names}, hooks = {handles} }
local held = {}       -- held[ref] = { pin, label }
local held_serial = 0
local inherited = nil -- the pin a worker thread was handed at spawn (inherit)

local function E(code, msg) return nil, code .. ": " .. msg end
local function hash(s) return require("workflow").hash(s) end

local function copy(v)
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in pairs(v) do t[k] = copy(x) end
  return t
end

local function sorted_keys(t)
  local out = {}
  for k in pairs(t or {}) do out[#out + 1] = k end
  table.sort(out, function(a, b) return tostring(a) < tostring(b) end)
  return out
end

function M.root()
  return (bog and bog.userdir or ((os.getenv("HOME") or ".") .. "/.boggart")) .. "/packs"
end

-- ---- versions and ranges -----------------------------------------------------
-- Plain MAJOR.MINOR.PATCH. Pre-release tags are refused rather than ordered
-- wrongly: nothing in a pack's life needs them yet.
function M.parse_version(s)
  if type(s) ~= "string" then return nil end
  local a, b, c = s:match("^(%d+)%.(%d+)%.(%d+)$")
  if not a then a, b = s:match("^(%d+)%.(%d+)$"); c = "0" end
  if not a then a = s:match("^(%d+)$"); b, c = "0", "0" end
  if not a then return nil end
  return { tonumber(a), tonumber(b), tonumber(c) }
end

function M.compare(a, b)
  local x, y = M.parse_version(a), M.parse_version(b)
  for i = 1, 3 do
    if x[i] ~= y[i] then return x[i] < y[i] and -1 or 1 end
  end
  return 0
end

-- satisfies(version, range): space-separated comparators, all of which must
-- hold. "^1.2" (same major, >= 1.2), "~1.2.3" (same minor), ">=1 <2", "=1.0.0"
-- or a bare version (exact), "*" (anything).
function M.satisfies(v, range)
  if not M.parse_version(v) or type(range) ~= "string" then return false end
  local any = false
  for term in range:gmatch("%S+") do
    any = true
    if term ~= "*" then
      local op, ver = term:match("^([%^~<>=]*)(.+)$")
      local p = M.parse_version(ver)
      if not p then return false end
      local c = M.compare(v, ver)
      local q = M.parse_version(v)
      local ok
      if op == "^" then ok = c >= 0 and q[1] == p[1]
      elseif op == "~" then ok = c >= 0 and q[1] == p[1] and q[2] == p[2]
      elseif op == ">=" then ok = c >= 0
      elseif op == ">" then ok = c > 0
      elseif op == "<=" then ok = c <= 0
      elseif op == "<" then ok = c < 0
      elseif op == "=" or op == "" then ok = c == 0
      else return false end
      if not ok then return false end
    end
  end
  return any
end

local function valid_range(range)
  if type(range) ~= "string" or not range:match("%S") then return false end
  for term in range:gmatch("%S+") do
    if term ~= "*" then
      local op, ver = term:match("^([%^~<>=]*)(.+)$")
      if not op or not M.parse_version(ver) then return false end
      if not ({ ["^"] = 1, ["~"] = 1, [">="] = 1, [">"] = 1, ["<="] = 1, ["<"] = 1, ["="] = 1, [""] = 1 })[op] then
        return false
      end
    end
  end
  return true
end

-- ---- data files ----------------------------------------------------------------
-- A manifest or skill file is data. It loads with an empty environment and a
-- capped instruction count, so a file that has grown code can neither reach
-- the host nor hang the loader.
--
-- What comes back is a copy holding strings, numbers, booleans and tables of
-- them, and nothing else. A function left in it would run later, on the host's
-- path and outside the sandbox and the pack's floor, and could rewrite the
-- tables it closed over after they had been checked (a skill that named one
-- tool at activation and another when it was resolved).
--
-- The copy is a tree, so a table or string the file names twice is held twice
-- from then on, and a few dozen bytes that nest one table in the next would
-- become gigabytes. It is counted as it is copied. The allocation cap is for a
-- string doubled in place, which takes almost no instructions.
local DATA_INSTRUCTIONS = 1000000
local DATA_DEPTH = 32
local DATA_NODES = 50000
local DATA_BYTES = 8 * 1024 * 1024
local DATA_MEMORY = 64 * 1024 * 1024
local function plain_data(v, where, depth, seen)
  local t = type(v)
  seen.nodes = seen.nodes + 1
  if t == "string" then seen.bytes = seen.bytes + #v end
  if seen.nodes > DATA_NODES or seen.bytes > DATA_BYTES then
    error("it holds too much data (at most " .. DATA_NODES .. " values and " .. DATA_BYTES .. " bytes of text)", 0)
  end
  if t == "string" or t == "number" or t == "boolean" or t == "nil" then return v end
  if t ~= "table" then error(where .. " is a " .. t .. "; a pack's files hold plain data only", 0) end
  -- also what ends a table that contains itself
  if depth > DATA_DEPTH then error(where .. " is nested too deep", 0) end
  local out = {}
  for k, x in next, v do
    if type(k) ~= "string" and type(k) ~= "number" then
      error(where .. " has a " .. type(k) .. " for a key; a pack's files hold plain data only", 0)
    end
    if type(k) == "string" then seen.bytes = seen.bytes + #k end
    -- the path is for the reader of the refusal; past a few levels it is noise
    out[k] = plain_data(x, depth < 6 and (where .. "." .. tostring(k):sub(1, 80)) or where, depth + 1, seen)
  end
  return out
end
local function data_chunk(text, chunkname)
  local chunk, err = load(text, chunkname, "t", {})
  if not chunk then return nil, err end
  local co = coroutine.create(chunk)
  debug.sethook(co, function() error("data file runs too long", 0) end, "", DATA_INSTRUCTIONS)
  local ok, res
  if sys.memcapable and sys.memcapable() then
    local limit = sys.memlimit(DATA_MEMORY)
    ok, res = sys.memresume(limit, co)
    if not ok and sys.memfailed(limit) then return nil, "data file uses too much memory" end
  else
    ok, res = coroutine.resume(co)
  end
  if not ok then return nil, tostring(res) end
  if coroutine.status(co) ~= "dead" then return nil, "data file yielded" end
  local okp, plain = pcall(plain_data, res, "it", 0, { nodes = 0, bytes = 0 })
  if not okp then return nil, tostring(plain) end
  return plain
end

local function safe_rel(rel)
  return type(rel) == "string" and rel ~= "" and rel:sub(1, 1) ~= "/" and not rel:find("\\", 1, true)
    and not rel:find("%.%.") and rel:match("%.lua$") ~= nil
end

local TOOL_NAME = "^[%a_][%w_]*$"
local PACK_ID = "^[%l][%l%d_%-%.]*$"

-- validate(manifest) -> nil | reason
function M.validate(m)
  if type(m) ~= "table" then return "pack.lua must return a table" end
  if m.format ~= M.FORMAT then
    return "format must be " .. M.FORMAT .. " (got " .. tostring(m.format) .. ")"
  end
  if type(m.id) ~= "string" or not m.id:match(PACK_ID) or #m.id > 64 then
    return "id must be lower-case letters, digits, '.', '-' or '_' (64 at most)"
  end
  if not M.parse_version(m.version) or m.version ~= table.concat(M.parse_version(m.version), ".") then
    return "version must be MAJOR.MINOR.PATCH"
  end
  if not valid_range(m.host) then return "host must be a version range for the host API, e.g. \"^1.0\"" end
  if m.core ~= nil and (type(m.core) ~= "string" or not m.core:match("^%d")) then
    return "core must be the oldest boggart version the pack runs on, e.g. \"0.2.0\""
  end
  if m.description ~= nil and type(m.description) ~= "string" then return "description must be a string" end
  -- Whose pack this is, in the bytes the signature covers: a pack that says it
  -- is signed is never taken for one that simply is not (lua/ext.lua).
  if m.signer ~= nil and require("principals").normalize(m.signer) ~= m.signer then
    return "signer must be a principal, e.g. \"human:ana\""
  end
  if m.entry ~= nil and (type(m.entry) ~= "string" or not m.entry:match("^[%w_%-/]+$") or m.entry:find("..", 1, true)) then
    return "entry must be a module name inside the pack, e.g. \"init\""
  end
  for _, f in ipairs({ "depends", "skills", "tools", "workflows", "profile", "files" }) do
    if m[f] ~= nil and type(m[f]) ~= "table" then return f .. " must be a table" end
  end
  for dep, range in pairs(m.depends or {}) do
    if type(dep) ~= "string" or not dep:match(PACK_ID) then return "depends: bad pack id " .. tostring(dep) end
    if not valid_range(range) then return "depends." .. dep .. ": bad version range" end
  end
  local skills = require("skills")
  for name, rel in pairs(m.skills or {}) do
    if type(name) ~= "string" or skills.normalize_name(name) ~= name then return "skills: bad name " .. tostring(name) end
    if not safe_rel(rel) then return "skills." .. name .. ": file must be a relative .lua path inside the pack" end
  end
  for name, rel in pairs(m.tools or {}) do
    if type(name) ~= "string" or not name:match(TOOL_NAME) then return "tools: bad name " .. tostring(name) end
    if not safe_rel(rel) then return "tools." .. name .. ": file must be a relative .lua path inside the pack" end
  end
  for wid, rel in pairs(m.workflows or {}) do
    if type(wid) ~= "string" or wid == "" then return "workflows: bad id " .. tostring(wid) end
    if not safe_rel(rel) then return "workflows." .. wid .. ": file must be a relative .lua path inside the pack" end
  end
  if m.hooks ~= nil then
    if type(m.hooks) ~= "table" then return "hooks must be a list" end
    for i, h in ipairs(m.hooks) do
      if type(h) ~= "table" or type(h.on) ~= "string" or h.on == "" or not safe_rel(h.file) then
        return "hooks[" .. i .. "] needs { on = <event pattern>, file = <relative .lua path> }"
      end
    end
  end
  for i, rel in ipairs(m.files or {}) do
    if not safe_rel(rel) then return "files[" .. i .. "] must be a relative .lua path inside the pack" end
  end
  local cwhy = M.validate_capabilities(m.capabilities)
  if cwhy then return cwhy end
  local p = m.profile
  if p ~= nil then
    if p.model ~= nil and type(p.model) ~= "string" then return "profile.model must be a string" end
    if p.policy ~= nil then
      if type(p.policy) ~= "table" then return "profile.policy must be a table" end
      for k in pairs(p.policy) do
        if not M.POLICY_KEYS[k] then return "profile.policy." .. tostring(k) .. " is not a policy key (mode, rules, tool_policy, guards)" end
      end
      if p.policy.mode ~= nil and type(p.policy.mode) ~= "string" then return "profile.policy.mode must be a string" end
    end
    if p.mcp ~= nil then
      if type(p.mcp) ~= "table" then return "profile.mcp must be a list of MCP server names" end
      for i, n in pairs(p.mcp) do
        if math.type(i) ~= "integer" or type(n) ~= "string" or n == "" then
          return "profile.mcp must be a list of MCP server names"
        end
      end
    end
  end
  return nil
end

-- ---- the capability manifest (BTEAM-18) ----------------------------------------
-- `capabilities` says, before anything is installed, what the pack's skills
-- may reach: the tools they name, the MCP servers whose tools they name, and
-- whether among those are tools that run programs, write, or go to the
-- network. A signature (lua/skillpack.lua) covers it with the rest of the
-- manifest, so what a reviewer read is what activates. A pack that declares
-- capabilities is held to them at activation: a skill naming a tool outside
-- them refuses the whole pack. A pack without the field is not checked (packs
-- written before it), and says so in its record.
M.CAPABILITY_KEYS = { tools = true, mcp = true, exec = true, write = true, network = true }

local function string_list(v)
  if type(v) ~= "table" then return false end
  for k, x in pairs(v) do
    if math.type(k) ~= "integer" or type(x) ~= "string" or x == "" then return false end
  end
  return true
end

function M.validate_capabilities(c)
  if c == nil then return nil end
  if type(c) ~= "table" then return "capabilities must be a table" end
  for k in pairs(c) do
    if not M.CAPABILITY_KEYS[k] then
      return "capabilities." .. tostring(k) .. " is not a capability (tools, mcp, exec, write, network)"
    end
  end
  for _, f in ipairs({ "tools", "mcp" }) do
    if c[f] ~= nil and not string_list(c[f]) then return "capabilities." .. f .. " must be a list of names" end
  end
  for _, f in ipairs({ "exec", "write", "network" }) do
    if c[f] ~= nil and type(c[f]) ~= "boolean" then return "capabilities." .. f .. " must be true or false" end
  end
  return nil
end

-- The MCP server a namespaced tool name belongs to ("mcp__srv__tool",
-- "mcp__srv__*"), or nil.
local function mcp_server_of(name) return name:match("^mcp__(.-)__") end

-- Tools whose declared effect does not say they start a program. Git runs what
-- the repository tells it to: hooks on commit, push, merge and checkout, and
-- the filters, textconv and fsmonitor commands of .git/config on nearly
-- everything else. gh runs git. So a pack that could write files and call one of
-- these would have a shell without ever declaring one.
M.RUNS_PROGRAMS = { commit = true, push = true, integrate = true, worktree = true, checkpoint = true,
  restore = true, history = true, git_diff = true, pr_comments = true, pr_reply = true, tracker = true }
-- And those that reach a server without a name that says so.
M.USES_NETWORK = { push = true, pr_comments = true, pr_reply = true, tracker = true, generate_image = true,
  judge = true, gestalt_schema = true, gestalt_lineage = true, gestalt_query = true, gestalt_graph = true }

-- What a tool name needs declared beyond its name: { exec, write, network }.
function M.tool_needs(name)
  local need = {}
  if M.RUNS_PROGRAMS[name] then need.exec = true end
  if M.USES_NETWORK[name] then need.network = true end
  local srv = mcp_server_of(name)
  if srv then need.network = true; need.exec = true; return need end
  if name:match("^web_") or name:match("^http") then need.network = true end
  local ok, T = pcall(require, "tools")
  local e = ok and T.EFFECTS and T.EFFECTS[name]
  if e == "exec" or e == "mediated" then need.exec = true end
  if e == "write" or e == "destructive" then need.write = true end
  return need
end

-- check_capabilities(manifest, skills) -> nil | reason. skills: name -> skill
-- table. Tools the pack itself brings are always within reach.
function M.check_capabilities(m, skills)
  local c = m.capabilities
  if c == nil then return nil end
  local tools, servers = {}, {}
  for _, t in ipairs(c.tools or {}) do tools[t] = true end
  for _, srv in ipairs(c.mcp or {}) do servers[srv] = true end
  for t in pairs(m.tools or {}) do tools[t] = true end
  for _, name in ipairs(sorted_keys(skills)) do
    for _, t in ipairs(skills[name].tools or {}) do
      if type(t) == "string" then
        local srv = mcp_server_of(t)
        if srv then
          if not servers[srv] then
            return "skill " .. name .. " names " .. t .. " but capabilities.mcp does not list " .. srv
          end
        elseif not tools[t] then
          return "skill " .. name .. " names tool " .. t .. " but capabilities.tools does not list it"
        end
        if not (m.tools or {})[t] then
          for flag in pairs(M.tool_needs(t)) do
            if c[flag] ~= true then
              return "skill " .. name .. " names " .. t .. ", which needs capabilities." .. flag .. " = true"
            end
          end
        end
      end
    end
  end
  return nil
end

-- The permission keys a profile's policy may set. Each is a restriction the
-- run gets on top of whatever it already runs under (see thread.new_agent):
-- a pack can make its runs ask or refuse more, never less.
M.POLICY_KEYS = { mode = true, rules = true, tool_policy = true, guards = true }

-- core_cmp(a, b): dotted boggart versions compared numerically ("0.10.0" >
-- "0.9.1"). A suffix after the numbers (+commit, -rc1) is ignored, since
-- whether a pack runs is about the release, not the build.
function M.core_cmp(a, b)
  local function parts(v)
    local t = {}
    for n in tostring(v):match("^[%d%.]*"):gmatch("%d+") do t[#t + 1] = tonumber(n) end
    return t
  end
  local x, y = parts(a), parts(b)
  for i = 1, math.max(#x, #y) do
    local p, q = x[i] or 0, y[i] or 0
    if p ~= q then return p < q and -1 or 1 end
  end
  return 0
end

-- core_refusal(manifest, core?) -> nil | reason. A pack whose `core` is newer
-- than this boggart is refused with both versions named, before any of its
-- code runs, rather than failing somewhere inside it.
function M.core_refusal(m, core)
  core = core or (rawget(_G, "bog") and bog.version) or (rawget(_G, "boggart") or {}).version
  if m.core ~= nil and core and M.core_cmp(core, m.core) < 0 then
    return string.format("pack %s %s needs core %s or newer; this is %s", m.id, m.version, m.core, tostring(core))
  end
end

-- Every file the manifest names, sorted, without repeats.
local function manifest_files(m)
  local set, out = {}, {}
  local function add(rel) if not set[rel] then set[rel] = true; out[#out + 1] = rel end end
  for _, rel in pairs(m.skills or {}) do add(rel) end
  for _, rel in pairs(m.tools or {}) do add(rel) end
  for _, rel in pairs(m.workflows or {}) do add(rel) end
  for _, h in ipairs(m.hooks or {}) do add(h.file) end
  if m.entry then add(m.entry .. ".lua") end
  for _, rel in ipairs(m.files or {}) do add(rel) end
  table.sort(out)
  return out
end

-- read_pack(dir) -> { manifest, text, files = {rel = {text, hash}}, hash } | nil, err
-- The pack hash covers the manifest bytes and every file's path and bytes, so
-- two packs are the same version only when nothing in them differs.
local function read_pack(dir)
  local text = util.read_file(dir .. "/pack.lua")
  if not text then return E("manifest_invalid", "no pack.lua in " .. dir) end
  local m, lerr = data_chunk(text, "@" .. dir .. "/pack.lua")
  if lerr then return E("manifest_invalid", lerr) end
  local why = M.validate(m)
  if why then return E("manifest_invalid", why) end
  local files, parts = {}, { "pack.lua\0" .. hash(text) }
  for _, rel in ipairs(manifest_files(m)) do
    local body = util.read_file(dir .. "/" .. rel)
    if not body then return E("manifest_invalid", "missing file " .. rel) end
    files[rel] = { text = body, hash = hash(body) }
    parts[#parts + 1] = rel .. "\0" .. files[rel].hash
  end
  return { manifest = m, text = text, files = files, hash = hash(table.concat(parts, "\n")) }
end

-- read_manifest(dir) -> manifest | nil, err: the manifest of a pack
-- directory (a source tree or an installed version), validated, with every
-- file it names present.
function M.read_manifest(dir)
  local pack, err = read_pack(dir)
  if not pack then return nil, err end
  return copy(pack.manifest)
end

-- pack_hash(dir) -> hash, manifest | nil, err: the hash install records and
-- a signature covers (lua/skillpack.lua): the manifest bytes and every file
-- the manifest names. pack.sig is not among them, so signing does not change
-- what is signed.
function M.pack_hash(dir)
  local pack, err = read_pack(dir)
  if not pack then return nil, err end
  return pack.hash, copy(pack.manifest)
end

-- The signature file beside pack.lua. Read by lua/skillpack.lua.
M.SIG_FILE = "pack.sig"

-- Does the manifest declare anything activate() registers?
function M.declares(m)
  return next(m.skills or {}) ~= nil or next(m.tools or {}) ~= nil
    or next(m.workflows or {}) ~= nil or next(m.hooks or {}) ~= nil
end

-- What lua/packtrust.lua judges: this version's bytes, who signed them, and
-- what its manifest declares. A manifest with no capabilities declares none.
local function subject_of(id, version, v, with_files)
  local s = { id = id, version = version, hash = v.hash, signature = v.signature, signer = v.manifest.signer,
              capabilities = copy(v.manifest.capabilities) or {} }
  if with_files then
    s.files = { ["pack.lua"] = v.text }
    for rel, f in pairs(v.files) do s.files[rel] = f.text end
  end
  return s
end

local function record_of(id, version, v)
  local file_hashes = {}
  for rel, f in pairs(v.files) do file_hashes[rel] = f.hash end
  return { id = id, version = version, hash = v.hash, dir = v.dir, files = file_hashes,
           active = active[id] == version, signature = v.signature,
           capabilities = v.manifest and copy(v.manifest.capabilities) or nil,
           trust = require("packtrust").status(subject_of(id, version, v)) }
end

-- ---- install -----------------------------------------------------------------------

-- Load an installed version from disk, checking its files still hash to what
-- install recorded: a pack edited where it is stored is not that version any more.
-- `root` is another store's packs directory (a pin shared from another
-- interpreter, see share()); its versions are cached apart from this store's,
-- so the same id@version from two homes is never confused.
local foreign = {}    -- foreign[root][id][version] = pack, for roots other than M.root()
local function load_installed(id, version, root)
  local cache = versions
  if root and root ~= M.root() then
    foreign[root] = foreign[root] or {}
    cache = foreign[root]
  else
    root = M.root()
  end
  local cached = cache[id] and cache[id][version]
  if cached then return cached end
  local dir = root .. "/" .. id .. "/" .. version
  if sys.stat(dir) ~= "dir" then return E("not_installed", id .. "@" .. version) end
  local pack, err = read_pack(dir)
  if not pack then return nil, err end
  local want = util.read_file(dir .. "/.pack-hash")
  if want and want:match("^%x+") ~= pack.hash then
    return E("hash_mismatch", id .. "@" .. version .. " was changed after it was installed")
  end
  if pack.manifest.id ~= id or pack.manifest.version ~= version then
    return E("manifest_invalid", dir .. " holds " .. tostring(pack.manifest.id) .. "@" .. tostring(pack.manifest.version))
  end
  local sig_text = util.read_file(dir .. "/" .. M.SIG_FILE)
  if sig_text then
    local v, verr = require("skillpack").check(sig_text, pack.manifest, pack.hash)
    if not v then return E("signature_invalid", id .. "@" .. version .. ": " .. tostring(verr)) end
    pack.signature = v
  end
  pack.dir = dir
  cache[id] = cache[id] or {}
  cache[id][version] = pack
  return pack
end

-- install(path) -> record | nil, err. Idempotent for identical content.
function M.install(path)
  if type(path) ~= "string" or sys.stat(path) ~= "dir" then return E("not_found", "no pack directory at " .. tostring(path)) end
  local pack, err = read_pack(path)
  if not pack then return nil, err end
  local m = pack.manifest
  -- A signed pack is checked before anything is written: a signature that
  -- does not match these bytes means they are not what was signed. An
  -- unsigned pack installs too: installing gives no authority, and what the
  -- pack may do once active is its trust tier's (lua/packtrust.lua).
  local sig_text = util.read_file(path .. "/" .. M.SIG_FILE)
  if sig_text then
    local v, verr = require("skillpack").check(sig_text, m, pack.hash)
    if not v then return E("signature_invalid", m.id .. "@" .. m.version .. ": " .. tostring(verr)) end
    pack.signature, pack.sig_text = v, sig_text
  end
  local base = M.root() .. "/" .. m.id
  local dest = base .. "/" .. m.version
  if sys.stat(dest) == "dir" then
    local have, lerr = load_installed(m.id, m.version)
    if not have then return nil, lerr end
    if have.hash ~= pack.hash then
      return E("version_exists", m.id .. "@" .. m.version .. " is installed with different content; bump the version")
    end
    return record_of(m.id, m.version, have)
  end
  -- Write beside the destination and rename into place, so a failed copy
  -- never leaves something that looks like an installed version.
  local stage = base .. "/.staging-" .. m.version .. "-" .. tostring(sys.pid and sys.pid() or 0)
  if sys.stat(stage) then sys.rmtree(stage) end
  local function put(rel, text)
    local p = stage .. "/" .. rel
    sys.mkdir_p((p:match("^(.*)/[^/]*$")))
    local ok, werr = util.write_file(p, text)
    if not ok then error(werr or ("could not write " .. p), 0) end
  end
  local ok, werr = pcall(function()
    sys.mkdir_p(stage)
    put("pack.lua", pack.text)
    for rel, f in pairs(pack.files) do put(rel, f.text) end
    if pack.sig_text then put(M.SIG_FILE, pack.sig_text) end
    put(".pack-hash", pack.hash .. "\n")
  end)
  if ok then
    local rok, rerr = os.rename(stage, dest)
    if not rok then ok, werr = false, rerr end
  end
  if not ok then
    if sys.stat(stage) then sys.rmtree(stage) end
    return E("install_failed", tostring(werr))
  end
  pack.dir = dest
  versions[m.id] = versions[m.id] or {}
  versions[m.id][m.version] = pack
  return record_of(m.id, m.version, pack)
end

-- subject(id, version?) -> what to review or bless (lua/packtrust.lua) for an
-- installed version: the one named, else the active one, else the newest.
function M.subject(id, version)
  if not version then
    local list = M.installed(id)
    version = active[id] or list[#list]
    if not version then return E("not_installed", id) end
  end
  local pack, err = load_installed(id, version)
  if not pack then return nil, err end
  return subject_of(id, version, pack, true)
end

-- snapshot(dir) -> { manifest, subject } | nil, err: a pack directory read once,
-- its signature checked if it has one. subject.files holds the bytes that were
-- hashed, so whoever judges the subject can run those and not the disk's.
function M.snapshot(dir)
  local pack, err = read_pack(dir)
  if not pack then return nil, err end
  local m = pack.manifest
  local sig_text = util.read_file(dir .. "/" .. M.SIG_FILE)
  if sig_text then
    local v, verr = require("skillpack").check(sig_text, m, pack.hash)
    if not v then return E("signature_invalid", m.id .. "@" .. m.version .. ": " .. tostring(verr)) end
    pack.signature = v
  end
  return { manifest = copy(m), subject = subject_of(m.id, m.version, pack, true) }
end

-- subject_at(dir) -> subject | nil, err: what to review or bless in it.
function M.subject_at(dir)
  local snap, err = M.snapshot(dir)
  if not snap then return nil, err end
  return snap.subject
end

-- Installed versions of id, oldest first.
function M.installed(id)
  local out = {}
  for _, f in ipairs(sys.listdir(M.root() .. "/" .. id) or {}) do
    if M.parse_version(f) and not f:match("^%.") then out[#out + 1] = f end
  end
  table.sort(out, function(a, b) return M.compare(a, b) < 0 end)
  return out
end

-- locate(id, root?) -> dir, version | nil: the installed directory of the
-- active version, else of the newest installed one.
function M.locate(id, root)
  root = root or M.root()
  local version = active[id]
  if not version then
    local list = {}
    for _, f in ipairs(sys.listdir(root .. "/" .. id) or {}) do
      if M.parse_version(f) and sys.stat(root .. "/" .. id .. "/" .. f .. "/pack.lua") == "file" then list[#list + 1] = f end
    end
    table.sort(list, function(a, b) return M.compare(a, b) < 0 end)
    version = list[#list]
  end
  if not version then return nil end
  return root .. "/" .. id .. "/" .. version, version
end

-- ---- staging ---------------------------------------------------------------------

-- Build everything a version registers without registering any of it.
local function build(id, version, pack)
  if pack.art then return pack.art end
  local m, tools = pack.manifest, require("tools")
  local tag = id .. "@" .. version
  local subject = subject_of(id, version, pack)
  local art = { tools = {}, skills = {}, workflows = {}, hooks = {}, subject = subject }
  for _, name in ipairs(sorted_keys(m.tools)) do
    local rel = m.tools[name]
    local def, derr = data_chunk(pack.files[rel].text, "@pack:" .. tag .. "/" .. rel)
    if derr or type(def) ~= "table" or type(def.body) ~= "string" then
      return E("stage_failed", tag .. " tool " .. name .. ": not a tool file (" .. tostring(derr or "needs a body string") .. ")")
    end
    local ok, built = pcall(tools.build_def, name, def.description or name, def.input_schema, def.body)
    if not ok then return E("stage_failed", tag .. " tool " .. name .. ": " .. tostring(built)) end
    built.scope, built.project = "pack", ""
    built.pack = { id = id, version = version, hash = pack.files[rel].hash }
    -- The invocation descriptor's version, so evidence names the revision a
    -- call ran rather than a constant.
    built.version = id .. "@" .. version
    built.subject = subject
    built.cpu = def.cpu == true or nil
    art.tools[name] = built
  end
  local skills = require("skills")
  for _, name in ipairs(sorted_keys(m.skills)) do
    local rel = m.skills[name]
    local s, serr = data_chunk(pack.files[rel].text, "@pack:" .. tag .. "/" .. rel)
    if serr then return E("stage_failed", tag .. " skill " .. name .. ": " .. serr) end
    local why = skills.validate(s)
    if why then return E("stage_failed", tag .. " skill " .. name .. ": " .. why) end
    -- A skill's `provides` registers tools outside the staged set, where a
    -- refused activation could not take them back. A pack lists its tools in
    -- the manifest instead.
    if s.provides ~= nil then return E("stage_failed", tag .. " skill " .. name .. ": packs list tools in the manifest, not in provides") end
    -- Components are lifecycle code, which a data file cannot hold; `origin`
    -- says which shared pack a stored skill came from, and is not a pack's to say.
    for _, f in ipairs({ "components", "origin" }) do
      if s[f] ~= nil then return E("stage_failed", tag .. " skill " .. name .. ": a pack's skill cannot have '" .. f .. "'") end
    end
    art.skills[name] = { skill = s, hash = pack.files[rel].hash }
  end
  do
    local by_name = {}
    for name, a in pairs(art.skills) do by_name[name] = a.skill end
    local why = M.check_capabilities(m, by_name)
    if why then return E("capability_exceeded", tag .. ": " .. why) end
  end
  for _, wid in ipairs(sorted_keys(m.workflows)) do
    local rel = m.workflows[wid]
    local src = pack.files[rel].text
    if #src > 1024 * 1024 then return E("stage_failed", tag .. " workflow " .. wid .. ": source over 1 MiB") end
    local chunk, cerr = load(src, "@workflow:" .. wid .. ":" .. version, "t", {})
    if not chunk then return E("stage_failed", tag .. " workflow " .. wid .. ": " .. tostring(cerr)) end
    art.workflows[wid] = { source = src, hash = pack.files[rel].hash }
  end
  for i, h in ipairs(m.hooks or {}) do
    local def, derr = data_chunk(pack.files[h.file].text, "@pack:" .. tag .. "/" .. h.file)
    if derr or type(def) ~= "table" or type(def.body) ~= "string" then
      return E("stage_failed", tag .. " hook " .. i .. ": not a hook file (" .. tostring(derr or "needs a body string") .. ")")
    end
    local ok, built = pcall(tools.build_def, "hook_" .. i, "pack hook", nil, def.body)
    if not ok then return E("stage_failed", tag .. " hook " .. i .. ": " .. tostring(built)) end
    art.hooks[i] = { on = h.on, run = built.run, file = h.file }
  end
  pack.art = art
  return art
end

-- Why this version's skills may not be used at the trust it has now, or nil.
-- Not part of build(): the art is kept, while a blessing comes and goes.
local function untrusted(pack, art)
  local by_name = {}
  for name, a in pairs(art.skills) do by_name[name] = a.skill end
  return require("packtrust").skills_refusal(art.subject, by_name, pack.manifest.tools)
end

-- Who owns a skill name now, outside the packs in `plan`.
local function local_skill_exists(name)
  if package.searchpath and package.searchpath("skills." .. name, package.path) then return true end
  local names = rawget(_G, "boggart") and boggart.embedded_names and boggart.embedded_names() or {}
  for _, mod in ipairs(names) do if mod == "skills/" .. name then return true end end
  local ok, src = pcall(function() return bog.store and bog.store.kv_get and bog.store.kv_get("skill:" .. name) end)
  return ok and type(src) == "string" and src ~= ""
end

local function owner_of(kind, name, skip)
  for id, version in pairs(active) do
    if not skip[id] then
      local m = versions[id][version].manifest
      if m[kind] and m[kind][name] then return id end
    end
  end
end

-- plan(id, version) -> ordered list of { id, version, pack } (dependencies
-- first), or nil, err. Picks, for each dependency, the active version when it
-- satisfies the range, else the newest installed one that does.
local function plan_for(id, version)
  local order, chosen, stack, path = {}, {}, {}, {}
  local function visit(pid, pver)
    if stack[pid] then
      path[#path + 1] = pid
      return E("dependency_cycle", table.concat(path, " -> "))
    end
    if chosen[pid] then
      if chosen[pid] ~= pver then return E("dependency_conflict", pid .. " needed at " .. chosen[pid] .. " and " .. pver) end
      return true
    end
    local pack, err = load_installed(pid, pver)
    if not pack then return nil, err end
    local m = pack.manifest
    if not M.satisfies(M.HOST_API, m.host) then
      return E("host_unsupported", pid .. "@" .. pver .. " needs host API " .. m.host .. "; this host is " .. M.HOST_API)
    end
    local why = M.core_refusal(m)
    if why then return E("host_unsupported", why) end
    stack[pid] = true; path[#path + 1] = pid
    for _, dep in ipairs(sorted_keys(m.depends)) do
      local range = m.depends[dep]
      local pick = chosen[dep] or (active[dep] and M.satisfies(active[dep], range) and active[dep])
      if not pick then
        local list = M.installed(dep)
        for i = #list, 1, -1 do if M.satisfies(list[i], range) then pick = list[i]; break end end
      end
      if not pick then
        return E("dependency_missing", pid .. "@" .. pver .. " needs " .. dep .. " " .. range .. " and no installed version fits")
      end
      if not M.satisfies(pick, range) then
        return E("dependency_conflict", pid .. "@" .. pver .. " needs " .. dep .. " " .. range .. ", have " .. pick)
      end
      local ok, verr = visit(dep, pick)
      if not ok then return nil, verr end
    end
    stack[pid] = nil; path[#path] = nil
    chosen[pid] = pver
    order[#order + 1] = { id = pid, version = pver, pack = pack }
    return true
  end
  local ok, err = visit(id, version)
  if not ok then return nil, err end
  -- An active pack outside the plan that depends on one inside it must still
  -- be satisfied by the version the plan picks.
  for aid, aver in pairs(active) do
    if not chosen[aid] then
      for dep, range in pairs(versions[aid][aver].manifest.depends or {}) do
        if chosen[dep] and not M.satisfies(chosen[dep], range) then
          return E("dependents_active", aid .. "@" .. aver .. " needs " .. dep .. " " .. range .. ", not " .. chosen[dep])
        end
      end
    end
  end
  return order, chosen
end

-- Name checks for everything the plan registers, against what is live now
-- and against each other.
local function check_names(order, in_plan)
  local tools, workflow = require("tools"), require("workflow")
  local claimed = { tools = {}, skills = {}, workflows = {} }
  for _, p in ipairs(order) do
    local m, tag = p.pack.manifest, p.id .. "@" .. p.version
    for name in pairs(m.tools or {}) do
      local cur = tools.registry[name]
      if claimed.tools[name] then return E("name_conflict", "tool " .. name .. " is in " .. claimed.tools[name] .. " and " .. tag) end
      if cur and not (cur.pack and cur.pack.id == p.id) and not (cur.pack and in_plan[cur.pack.id]) then
        return E("name_conflict", tag .. " tool " .. name .. " is already registered" .. (cur.pack and (" by " .. cur.pack.id) or ""))
      end
      claimed.tools[name] = tag
    end
    for name in pairs(m.skills or {}) do
      if claimed.skills[name] then return E("name_conflict", "skill " .. name .. " is in " .. claimed.skills[name] .. " and " .. tag) end
      local other = owner_of("skills", name, in_plan)
      if other then return E("name_conflict", tag .. " skill " .. name .. " belongs to pack " .. other) end
      if local_skill_exists(name) then return E("name_conflict", tag .. " skill " .. name .. " already exists outside any pack") end
      claimed.skills[name] = tag
    end
    for wid, rel in pairs(m.workflows or {}) do
      if claimed.workflows[wid] then return E("name_conflict", "workflow " .. wid .. " is in " .. claimed.workflows[wid] .. " and " .. tag) end
      local other = owner_of("workflows", wid, in_plan)
      if other then return E("name_conflict", tag .. " workflow " .. wid .. " belongs to pack " .. other) end
      -- Workflow versions are immutable. The same bytes (a rollback, or a
      -- re-activation) are fine; other bytes under this version are not ours.
      local have = workflow.resolve(wid, p.version)
      if have and have.source_hash ~= p.pack.files[rel].hash then
        return E("name_conflict", tag .. " workflow " .. wid .. "@" .. p.version .. " is registered with other source")
      end
      claimed.workflows[wid] = tag
    end
  end
  return true
end

local plain_copy
-- ---- registration ------------------------------------------------------------------

local function unregister(id)
  local r = registered[id]
  if not r then return end
  local tools, events = require("tools"), require("events")
  for _, name in ipairs(r.tools) do
    local cur = tools.registry[name]
    if cur and cur.pack and cur.pack.id == id then tools.registry[name] = nil end
  end
  for _, h in ipairs(r.hooks) do events.off(h) end
  -- No new run starts on a workflow whose pack is gone; runs already started
  -- hold their version and finish on it.
  local workflow = require("workflow")
  for _, wid in ipairs(r.workflows) do workflow.deactivate(wid) end
  registered[id] = nil
end

-- Strings, numbers and booleans in tables, eight deep; the rest is left out.
function plain_copy(v, depth)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then return v end
  if t ~= "table" or (depth or 0) >= 8 then return nil end
  local out = {}
  for k, x in next, v do
    if type(k) == "string" or type(k) == "number" then out[k] = plain_copy(x, (depth or 0) + 1) end
  end
  return out
end

local function register(id, version, art)
  local tools, events, workflow = require("tools"), require("events"), require("workflow")
  local r = { version = version, tools = {}, hooks = {}, workflows = {} }
  registered[id] = r
  for name, def in pairs(art.tools) do
    tools.registry[name] = def
    r.tools[#r.tools + 1] = name
  end
  for i, h in ipairs(art.hooks) do
    local run, label = h.run, "pack:" .. id .. "@" .. version
    local trust = require("packtrust")
    r.hooks[#r.hooks + 1] = events.on(h.on, function(name, data)
      -- An event's data can be the emitter's own table. An unblessed hook gets
      -- a copy, so it can watch an event but not change it.
      if trust.authority(art.subject) ~= "full" then data = plain_copy(data) end
      -- A hook is pack code on the host's event path: it runs bounded, and a
      -- failure is logged, never raised into whoever emitted the event.
      local ok, a, b = pcall(trust.run, art.subject, tools.bounded_call, run, nil, { event = name, data = data })
      if not ok or a == false then
        local log = bog and bog.log
        if log then log(label .. " hook " .. i .. " failed: " .. tostring(ok and b or a)) end
      end
    end, { source = label, desc = label .. " " .. h.file })
  end
  for wid, w in pairs(art.workflows) do
    if not workflow.resolve(wid, version) then
      assert(workflow.register({ id = wid, version = version, source = w.source, source_hash = w.hash, inactive = true }))
    end
    assert(workflow.activate(wid, version))
    r.workflows[#r.workflows + 1] = wid
  end
  active[id] = version
end

local function state_path() return M.root() .. "/active.json" end
local function saved_state()
  local ok, saved = pcall(json.decode, util.read_file(state_path()) or "")
  return ok and type(saved) == "table" and saved or nil
end
-- save_state(ids): write what this change made of the packs in `ids`. The rest of
-- the file stays as it is: another process (a shell beside an open Studio) may
-- have switched those since this one read it.
local function save_state(ids)
  sys.mkdir_p(M.root())
  local saved = saved_state() or M.active()
  for id in pairs(ids) do saved[id] = active[id] end
  util.write_file(state_path(), next(saved) and json.encode(saved) or "{}")
end

-- plan(id, version) -> { { id, version, active, trust }, ... } | nil, err: every
-- pack activating this version switches on, the ones it depends on first, for
-- showing what that would be before doing it.
function M.plan(id, version)
  local order, err = plan_for(id, version)
  if not order then return nil, err end
  local out = {}
  for _, p in ipairs(order) do
    local s = subject_of(p.id, p.version, p.pack)
    out[#out + 1] = { id = p.id, version = p.version, active = active[p.id] == p.version,
                      capabilities = s.capabilities, trust = require("packtrust").status(s) }
  end
  return out
end

-- activate(id, version) -> record | nil, err. Activates the dependencies the
-- version needs in the same step. All or nothing.
function M.activate(id, version)
  if type(id) ~= "string" then return E("not_installed", tostring(id)) end
  if version == nil then
    local list = M.installed(id)
    version = list[#list]
    if not version then return E("not_installed", id) end
  end
  local order, chosen = plan_for(id, version)
  if not order then return nil, chosen end
  local in_plan = {}
  for _, p in ipairs(order) do in_plan[p.id] = true end
  for _, p in ipairs(order) do
    local art, err = build(p.id, p.version, p.pack)
    if not art then return nil, err end
    local why = untrusted(p.pack, art)
    if why then
      return E("capability_exceeded", p.id .. "@" .. p.version .. ": " .. why .. " (see: boggart pack review " .. p.id .. ")")
    end
    p.art = art
  end
  local ok, nerr = check_names(order, in_plan)
  if not ok then return nil, nerr end
  -- Commit. Everything that can be refused was refused above; if registration
  -- still raises, put back what was live so the refusal stays all-or-nothing.
  local before = {}
  for _, p in ipairs(order) do before[p.id] = active[p.id] end
  local cok, cerr = pcall(function()
    for _, p in ipairs(order) do
      if active[p.id] ~= p.version or not registered[p.id] then
        unregister(p.id)
        register(p.id, p.version, p.art)
      end
    end
  end)
  if not cok then
    for _, p in ipairs(order) do
      unregister(p.id)
      active[p.id] = nil
      local prev = before[p.id]
      if prev then pcall(register, p.id, prev, versions[p.id][prev].art) end
    end
    return E("activate_failed", tostring(cerr))
  end
  save_state(in_plan)
  return record_of(id, version, versions[id][version])
end

-- disable(id) -> true | nil, err. Its versions stay installed and runs that
-- pinned it keep their workflow versions.
function M.disable(id)
  if not active[id] then
    -- on for the next start, but refused at this one: switching it off stops that
    if (saved_state() or {})[id] then save_state({ [id] = true }); return true end
    return E("not_active", tostring(id))
  end
  for aid, aver in pairs(active) do
    if aid ~= id and (versions[aid][aver].manifest.depends or {})[id] then
      return E("dependents_active", aid .. "@" .. aver .. " depends on " .. id)
    end
  end
  unregister(id)
  active[id] = nil
  save_state({ [id] = true })
  return true
end

-- remove(id, version) -> true | nil, err. Refused while active or pinned.
function M.remove(id, version)
  if active[id] == version then return E("in_use", id .. "@" .. version .. " is active") end
  for _, h in pairs(held) do
    local p = h.pin.packs[id]
    if p and p.version == version then return E("in_use", id .. "@" .. version .. " is pinned by " .. h.label) end
  end
  local dir = M.root() .. "/" .. id .. "/" .. version
  if sys.stat(dir) ~= "dir" then return E("not_installed", id .. "@" .. version) end
  sys.rmtree(dir)
  if versions[id] then versions[id][version] = nil end
  if (saved_state() or {})[id] == version then save_state({ [id] = true }) end
  return true
end

function M.active()
  local out = {}
  for id, v in pairs(active) do out[id] = v end
  return out
end

-- profile(id, pin?) -> profile, version | nil, err: the profile (model,
-- policy, mcp) of the version the pin holds, else of the active version.
-- A pack with no profile gives an empty one.
function M.profile(id, pin)
  local p = pin and pin.packs and pin.packs[id]
  local v = p and p.version or active[id]
  if not v then return E("not_active", tostring(id)) end
  local pack = (versions[id] and versions[id][v]) or load_installed(id, v)
  if not pack then return E("not_installed", id .. "@" .. v) end
  return copy(pack.manifest.profile) or {}, v
end

-- Re-activate what was active when the process last saved, oldest
-- dependencies first by way of activate's own planning. Returns failures.
function M.restore()
  local text = util.read_file(state_path())
  if not text then return {} end
  local ok, want = pcall(json.decode, text)
  if not ok or type(want) ~= "table" then return { { error = "active.json unreadable" } } end
  local failures = {}
  for _, id in ipairs(sorted_keys(want)) do
    if active[id] ~= want[id] then
      local rec, err = M.activate(id, want[id])
      if not rec then failures[#failures + 1] = { id = id, version = want[id], error = err } end
    end
  end
  return failures
end

-- ---- pins --------------------------------------------------------------------------

-- pin() -> { packs = { [id] = { version, hash } } }: the active set right now.
-- In a worker thread that was handed a pin (inherit), that pin instead: a
-- worker has no active set of its own, and an agent it runs must start on the
-- revisions the agent that spawned it was on.
function M.pin()
  if inherited then return copy(inherited) end
  local packs = {}
  for id, v in pairs(active) do packs[id] = { version = v, hash = versions[id][v].hash } end
  return { packs = packs }
end

-- retain(pin, label) -> ref. While held, remove() refuses the pinned versions.
function M.retain(pin, label)
  held_serial = held_serial + 1
  held[held_serial] = { pin = pin, label = label or ("run " .. held_serial) }
  return held_serial
end
function M.release(ref) held[ref] = nil end
function M.held()
  local out = {}
  for ref, h in pairs(held) do out[#out + 1] = { ref = ref, label = h.label, pin = copy(h.pin) } end
  return out
end

-- ---- tools pinned per call -----------------------------------------------------
-- A run's pin covers its tool calls as well as its skills and workflows: a
-- pack tool an in-flight agent calls by name is the version its pin holds,
-- even after a newer one went live. The pin is set for the calling coroutine
-- (with_pin), because that is where the tool registry resolves and dispatches
-- a call (lua/tools.lua lookup).
local current_pins = setmetatable({}, { __mode = "k" })

-- with_pin(pin, fn, ...) -> fn(...): calls inside fn resolve pack tools at pin.
function M.with_pin(pin, fn, ...)
  local co = coroutine.running()
  local prev = current_pins[co]
  current_pins[co] = pin
  local res = table.pack(pcall(fn, ...))
  current_pins[co] = prev
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

function M.current_pin() return current_pins[coroutine.running()] end

-- pinned_tool(name, live) -> def | false, reason | nil. nil: no pin applies,
-- use the live registry entry. A def: the tool at the pinned version. false:
-- the pinned version has no such tool, or is no longer installed. That fails
-- closed rather than falling through to a version the run never started on.
function M.pinned_tool(name, live)
  local pin = current_pins[coroutine.running()] or inherited
  if not (pin and pin.packs) then return nil end
  for id, p in pairs(pin.packs) do
    local pack = load_installed(id, p.version, pin.root)
    if not pack or (p.hash and pack.hash ~= p.hash) then
      if live and live.pack and live.pack.id == id then
        return false, id .. "@" .. p.version .. ", which this run is pinned to, is no longer installed"
      end
    elseif (pack.manifest.tools or {})[name] then
      local art, err = build(id, p.version, pack)
      if not art then return false, err end
      return art.tools[name]
    end
  end
  if live and live.pack and pin.packs[live.pack.id] then
    return false, live.pack.id .. "@" .. pin.packs[live.pack.id].version .. ", which this run is pinned to, has no tool " .. name
  end
  return nil
end

-- skill(name, pin?) -> skill table, provenance | nil[, err]. With a pin, the
-- version the pin holds; without, the active one.
--
-- A pinned version is read from the store when this interpreter has not
-- loaded it -- a worker thread, or a version since deactivated -- and must
-- still hash to what the pin recorded. Only the packs the pin names are
-- looked in: the pin is the grant, so whoever holds it gets exactly those
-- revisions and nothing else installed in the store. When the skill is not
-- found and a pinned version could not be loaded or no longer matches, the
-- reason is returned rather than a silent nil, so a bad revision is refused
-- by name and never replaced by whatever is active.
function M.skill(name, pin)
  pin = pin or inherited
  local packs = pin and pin.packs
  if packs then
    local refusal
    for _, id in ipairs(sorted_keys(packs)) do
      local p = packs[id]
      local pack, err = load_installed(id, p.version, pin.root)
      if not pack then
        refusal = refusal or err
      elseif p.hash and pack.hash ~= p.hash then
        refusal = refusal or select(2, E("hash_mismatch", id .. "@" .. p.version
          .. " is not the revision this run was pinned to"))
      elseif (pack.manifest.skills or {})[name] then
        local art, berr = build(id, p.version, pack)
        if not art then return nil, berr end
        local why = untrusted(pack, art)
        if why then return E("capability_exceeded", why) end
        local s = art.skills[name]
        return s.skill, { source = "pack", pack = id, version = p.version, hash = s.hash, pack_hash = pack.hash }
      end
    end
    return nil, refusal
  end
  for id, ver in pairs(active) do
    local art = versions[id][ver].art
    local s = art and art.skills[name]
    -- A blessing taken back takes the skill with it, not only its next activation.
    local why = s and untrusted(versions[id][ver], art)
    if why then return E("capability_exceeded", why) end
    if s then return s.skill, { source = "pack", pack = id, version = ver, hash = s.hash } end
  end
  return nil
end

-- ---- sharing a pin with another interpreter ----------------------------------
-- A worker thread (src/lworker.c) is a separate Lua state: it has no loaded
-- packs and does not restore the active set. share() turns a pin into text
-- that crosses the thread boundary (worker.spawn's opts.arg), carrying the
-- store it refers to; adopt() reads it back on the other side. A worker that
-- resolves skills through the adopted pin gets the same revisions, checked
-- against the same hashes, as the agent that handed it over, however the
-- active set changes in between.

-- share(pin?) -> text. The current pin when none is given.
function M.share(pin)
  pin = pin or M.pin()
  local packs = {}
  for id, p in pairs(pin.packs or {}) do
    -- Whether the pack has full authority crosses too: a worker may have no
    -- store open to look up the keys and blessings that say so.
    local pack = load_installed(id, p.version, pin.root)
    local full = pack and pack.hash == p.hash
      and require("packtrust").authority(subject_of(id, p.version, pack)) == "full"
    packs[id] = { version = p.version, hash = p.hash, full = full or nil }
  end
  return json.encode({ root = pin.root or M.root(), packs = packs, team = pin.team })
end

-- adopt(text) -> pin | nil, err. Refuses anything that is not a pin, so a
-- worker never treats a malformed hand-over as "no pin" (which would mean
-- whatever is active) or reads outside a packs store.
function M.adopt(text)
  local ok, t = pcall(json.decode, text)
  if not ok or type(t) ~= "table" or type(t.packs) ~= "table" then
    return E("pin_invalid", "not a shared pin")
  end
  if type(t.root) ~= "string" or not t.root:match("/packs$") then
    return E("pin_invalid", "a shared pin names its packs store")
  end
  local packs = {}
  for id, p in pairs(t.packs) do
    if type(id) ~= "string" or not id:match(PACK_ID) or type(p) ~= "table"
       or not M.parse_version(p.version) or type(p.hash) ~= "string" or not p.hash:match("^%x+$") then
      return E("pin_invalid", "bad pin entry " .. tostring(id))
    end
    packs[id] = { version = p.version, hash = p.hash }
    if p.full == true then require("packtrust").hand_over(p.hash) end
  end
  local team
  if t.team ~= nil then
    local moot = require("moot")
    if type(t.team) ~= "table" then return E("pin_invalid", "bad team skills") end
    team = {}
    for n, p in pairs(t.team) do
      if not moot.valid_id(n) or type(p) ~= "table" or type(p.root) ~= "string" or not moot.valid_scope(p.scope)
         or type(p.version) ~= "string" or not p.version:match("^%d+%.%d+%-%x+$")
         or type(p.hash) ~= "string" or not p.hash:match("^%x+$") then
        return E("pin_invalid", "bad team skill " .. tostring(n))
      end
      team[n] = { root = p.root, scope = p.scope, version = p.version, hash = p.hash }
    end
  end
  return { root = t.root, packs = packs, team = team }
end

-- inherit(text) -> pin | nil, err. Called first thing in a worker thread that
-- an agent spawned (lua/workers.lua does it for every bog.worker.spawn and
-- workers.map made under a pin): adopts the hand-over and makes it this
-- state's default, so skill(), skills.resolve, pinned tools and pin() all
-- answer at the parent's revisions without the worker's code passing a pin.
function M.inherit(text)
  local pin, err = M.adopt(text)
  if not pin then return nil, err end
  inherited = pin
  return pin
end
function M.inherited() return inherited and copy(inherited) or nil end

-- run_pin() -> the pin of the run this code is part of, or nil: that of the
-- agent whose tool call is running (with_pin), else the agent record of the
-- agent the scheduler is running. nil outside any agent.
function M.run_pin()
  local pin = current_pins[coroutine.running()]
  if not pin then
    local th = package.loaded["thread"]
    local id = rawget(_G, "bog") and bog.current_agent
    local rec = id and th and type(th.live_recs) == "table" and th.live_recs[id]
    pin = rec and rec.skill_pin
  end
  return pin or nil
end

-- handover() -> text | nil: what a worker spawned here should inherit, the
-- run's pin. A plain script's worker gets none and sees the active set.
function M.handover()
  local pin = M.run_pin()
  if not (pin and (pin.packs or pin.team)) then return nil end
  return M.share(pin)
end

-- Skill names the active packs provide, with their pack, for listings.
function M.skill_names()
  local out = {}
  for id, ver in pairs(active) do
    for name in pairs(versions[id][ver].manifest.skills or {}) do
      out[#out + 1] = { name = name, pack = id, version = ver }
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

local TERMINAL_OPEN = { created = true, suspended = true, running = true }

-- start_workflow(wid, opts) -> handle | nil, err. Runs the workflow version of
-- the pack that provides it in the pin (opts.pin, else the active set now),
-- holds that pin until the run ends, and records it as handle.dependencies.
function M.start_workflow(wid, opts)
  opts = copy(opts or {})
  local pin = opts.pin or M.pin()
  opts.pin = nil
  local owner, ver
  for id, p in pairs(pin.packs) do
    local v = versions[id] and versions[id][p.version]
    if v and (v.manifest.workflows or {})[wid] then owner, ver = id, p.version end
  end
  if not owner then return E("not_found", "no pack in the pin provides workflow " .. tostring(wid)) end
  local ref = M.retain(pin, "workflow " .. wid .. "@" .. ver)
  local user_terminal = opts.on_terminal
  opts.version = ver
  opts.on_terminal = function(state)
    M.release(ref)
    if user_terminal then return user_terminal(state) end
  end
  local handle, err = require("workflow").start(wid, opts)
  if not handle then M.release(ref); return nil, err end
  handle.dependencies = { pack_id = owner, pack_version = ver, pack_hash = pin.packs[owner].hash,
                          packs = copy(pin.packs) }
  local snap = handle:snapshot()
  if not TERMINAL_OPEN[snap.status] then M.release(ref) end
  return handle
end

-- Test seam: forget in-memory state (not what is on disk).
function M._reset()
  for id in pairs(registered) do unregister(id) end
  versions, active, registered, held = {}, {}, {}, {}
end

return M
