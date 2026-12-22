-- claudeskills.lua -- Claude Code skills the user already has, offered as
-- boggart skills (BPROJ-19).
--
-- Roots, read in this order (the first to use a name keeps it):
--   ~/.claude/skills/<dir>/SKILL.md              (home)
--   <project root>/.claude/skills/<dir>/SKILL.md (project)
--   <installPath>/skills/<dir>/SKILL.md for each installed, enabled plugin in
--   ~/.claude/plugins/installed_plugins.json      (plugin <name>)
--
-- Only those directories' direct children are read: never a glob over
-- ~/.claude/plugins, which would pick up .trash/ and marketplaces that are
-- not installed. Discovery reads the frontmatter only (the head of each
-- SKILL.md); a skill is compiled (skills.parse_markdown -> to_lua, as
-- import_skill does) the first time it is loaded, and again only when the file
-- changes (mtime and size). A Claude skill is prose: read-only, no provided
-- tools. Its allowed-tools becomes a boggart allow-list through
-- skills.map_allowed_tools (BCALL-6): Read -> read, Bash(git:*) -> bash, and
-- so on. A list naming any tool boggart has no counterpart for grants no
-- allow-list at all, since narrowing an agent to part of what the skill
-- asked for would leave it without a tool it needs.
--
-- A name a native skill already has is listed as claude:<name>.
-- `boggart config set skills.import_claude off` (or
-- BOGGART_SKILLS_IMPORT_CLAUDE=off) turns discovery off.
local json = require("json")
local M = { compiles = 0, cache = {} }

local HEAD_MAX = 8192

local function home() return os.getenv("HOME") or os.getenv("USERPROFILE") or "" end

local function read_json(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("a"); f:close()
  local ok, v = pcall(json.decode, d)
  return ok and type(v) == "table" and v or nil
end

local function clean(s, max)
  s = tostring(s or ""):gsub("[%c\127]", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  max = max or 300
  if #s > max then s = s:sub(1, max) .. "..." end
  return s
end

function M.enabled()
  local v = os.getenv("BOGGART_SKILLS_IMPORT_CLAUDE")
  if (v == nil or v == "") and rawget(_G, "bog") and bog.store and bog.store.kv_get then
    local ok, kv = pcall(bog.store.kv_get, "config.skills.import_claude")
    if ok then v = kv end
  end
  if v == nil or v == "" then return true end
  return not ({ off = true, ["0"] = true, ["false"] = true, no = true })[tostring(v):lower()]
end

-- The frontmatter of a SKILL.md, from its head only. -> {name=, description=, ...}
local function frontmatter(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local head = f:read(HEAD_MAX) or ""
  f:close()
  local fm = head:match("^%-%-%-%s*\n(.-)\n%-%-%-")
  local meta = {}
  if not fm then return meta end
  for line in (fm .. "\n"):gmatch("(.-)\n") do
    local k, v = line:match("^([%w_%-]+)%s*:%s*(.-)%s*$")
    if k then meta[k:lower()] = require("skills").unquote(v) end
  end
  return meta
end

local function stamp(path)
  local kind, mt, size = sys.stat(path)
  if kind ~= "file" then return nil end
  return tostring(mt) .. ":" .. tostring(size)
end

local function scan(dir, origin, out, seen)
  if sys.stat(dir) ~= "dir" then return end
  local names = sys.listdir(dir) or {}
  table.sort(names)
  for _, d in ipairs(names) do
    if d:sub(1, 1) ~= "." then
      local path = dir .. "/" .. d .. "/SKILL.md"
      if sys.stat(path) == "file" then
        local meta = frontmatter(path) or {}
        local norm = require("skills").normalize_name(meta.name ~= nil and meta.name ~= "" and meta.name or d)
        if norm and not seen[norm] then
          seen[norm] = true
          local inv = "model"
          local dmi = meta["disable-model-invocation"]
          if dmi == "true" or dmi == "yes" then inv = "user" end
          out[#out + 1] = { name = norm, path = path, origin = origin,
            description = clean(meta.description ~= nil and meta.description ~= "" and meta.description or d),
            invocation = inv }
        end
      end
    end
  end
end

local function root_of(dir)
  local ok, C = pcall(require, "mcpconfig")
  if ok and C.root_of then return C.root_of(dir) end
  return dir
end

-- discover{home=, root=} -> { {name, path, origin, description, invocation} }
-- Frontmatter only; compiles nothing.
function M.discover(opts)
  opts = opts or {}
  local out, seen = {}, {}
  if opts.enabled == false or (opts.enabled == nil and not M.enabled()) then return out end
  local h = opts.home or home()
  local cdir = (not opts.home and os.getenv("CLAUDE_CONFIG_DIR") ~= nil and os.getenv("CLAUDE_CONFIG_DIR") ~= "")
    and os.getenv("CLAUDE_CONFIG_DIR") or (h .. "/.claude")
  scan(cdir .. "/skills", "home", out, seen)
  local root = opts.root
  if root == nil and sys and sys.cwd then
    local ok, d = pcall(sys.cwd)
    if ok and d then root = root_of(d) end
  end
  if root and root ~= h then scan(root .. "/.claude/skills", "project", out, seen) end
  local inst = read_json(cdir .. "/plugins/installed_plugins.json")
  local settings = read_json(cdir .. "/settings.json") or {}
  local enabled = type(settings.enabledPlugins) == "table" and settings.enabledPlugins or {}
  if inst and type(inst.plugins) == "table" then
    local ids = {}
    for id in pairs(inst.plugins) do if type(id) == "string" then ids[#ids + 1] = id end end
    table.sort(ids)
    for _, id in ipairs(ids) do
      local list = inst.plugins[id]
      if type(list) == "table" and list.installPath then list = { list } end
      local pick
      for _, ent in ipairs(type(list) == "table" and list or {}) do
        if type(ent) == "table" and type(ent.installPath) == "string" then
          local scope = ent.scope or "user"
          if scope == "user" or (root and ent.projectPath == root) then pick = ent end
        end
      end
      if pick and enabled[id] ~= false then
        scan(pick.installPath .. "/skills", "plugin " .. clean(id:match("^([^@]+)") or id, 64), out, seen)
      end
    end
  end
  return out
end

-- compile(entry) -> skill table | nil, err. Cached by path and the file's
-- mtime+size: activation compiles once, an edit compiles again.
function M.compile(e)
  local st = stamp(e.path)
  if not st then return nil, "gone: " .. e.path end
  local c = M.cache[e.path]
  if c and c.stamp == st then return c.skill end
  local f = io.open(e.path, "rb")
  if not f then return nil, "cannot read " .. e.path end
  local text = f:read("a"); f:close()
  local S = require("skills")
  local skill, err = S.parse_markdown(text)
  if not skill then return nil, err end
  -- prose only: no provided code. tools is already mapped to boggart names.
  skill.provides, skill.verify = {}, nil
  local src = S.to_lua(e.name, skill, "claude " .. clean(e.origin, 64) .. ": " .. clean(e.path, 1024))
  local chunk, cerr = load(src, "@claude-skill:" .. e.name, "t", {})
  if not chunk then return nil, "does not compile: " .. tostring(cerr) end
  local ok, res = pcall(chunk)
  if not ok or type(res) ~= "table" then return nil, "does not load: " .. tostring(res) end
  res.source = "claude"
  res.origin = e.origin
  res.path = e.path
  res.unmapped_tools = skill.unmapped_tools
  M.compiles = M.compiles + 1
  M.cache[e.path] = { stamp = st, skill = res }
  return res
end

return M
