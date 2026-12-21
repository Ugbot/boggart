-- ext.lua -- boot-time extension loading (the bog.ext host contract).
--
-- Before this, nothing loaded code at boot, so anything that wanted to be
-- there from the first turn (register a tool, a mode, a memory backend) had
-- to patch lua/boot.lua. An extension is now an ordinary Lua module named in
-- one of four places, loaded once, after the harness is wired and before the
-- mode is dispatched:
--
--   1. default  names baked into the build (-DBOGGART_DEFAULT_EXTENSIONS=...)
--   2. config   "extensions": [...] in <BOGGART_HOME>/config.json
--   3. env      BOGGART_EXTENSIONS=name,name,/path/to/file.lua
--   4. dir      every <BOGGART_HOME>/lua/ext/*.lua, by file name
--
-- BOGGART_NO_EXTENSIONS=1 loads none of them. A test (eval mode) loads only
-- what BOGGART_EXTENSIONS names, so a developer's own extensions never leak
-- into a suite. A worker thread's interpreter loads none.
--
-- The contract: the module may return a function, called as fn(bog), or a
-- table with init(bog); either may register tools, modes (bog.modes) and flags
-- (bog.flags). In the --help pass (bog.mode == "help") only the mode and flag
-- registries are meant to be touched. A failure is one line on stderr and a
-- record with ok=false in bog.extensions; boot carries on without it.
local M = {}

local function truthy(v) return v ~= nil and v ~= "" and v ~= "0" end

local function split(s)
  local out = {}
  for word in tostring(s or ""):gmatch("[^,;]+") do
    local w = word:match("^%s*(.-)%s*$")
    if w ~= "" then out[#out + 1] = w end
  end
  return out
end

local function is_path(name) return name:find("/", 1, true) or name:find("\\", 1, true) or name:match("%.lua$") end

-- sources(opts) -> { {name=, source=, path=}, ... }, notes
--   opts.mode     the run's mode ("eval" and "worker" narrow the list)
--   opts.env      getenv-like function (default os.getenv)
--   opts.default  the build's default list (default boggart.default_extensions)
--   opts.userdir  the data directory (default bog.userdir)
--   opts.config   a parsed config.json (default: read it)
function M.sources(opts)
  opts = opts or {}
  local env = opts.env or os.getenv
  local notes = {}
  if truthy(env("BOGGART_NO_EXTENSIONS")) then return {}, { "disabled by BOGGART_NO_EXTENSIONS" } end
  if opts.mode == "worker" then return {}, notes end
  local out, seen = {}, {}
  local function add(name, source, path)
    if seen[name] then return end
    seen[name] = true
    out[#out + 1] = { name = name, source = source, path = path }
  end
  local explicit_only = opts.mode == "eval"
  if not explicit_only then
    local default = opts.default
    if default == nil then default = (rawget(_G, "boggart") or {}).default_extensions end
    for _, n in ipairs(split(default)) do add(n, "default") end
    local cfg = opts.config
    if cfg == nil then
      local err
      cfg, err = require("userconfig").read(opts.userdir)
      if err then notes[#notes + 1] = err end
    end
    local list = cfg.extensions
    if type(list) == "string" then list = split(list) end
    if type(list) == "table" then
      for _, n in ipairs(list) do
        if type(n) == "string" and n ~= "" then add(n, "config") end
      end
    elseif list ~= nil then
      notes[#notes + 1] = "config.json: \"extensions\" must be a list of module names"
    end
  end
  for _, n in ipairs(split(env("BOGGART_EXTENSIONS"))) do add(n, "env") end
  if not explicit_only then
    local userdir = opts.userdir or (bog and bog.userdir)
    local dir = userdir and (userdir .. "/lua/ext")
    local names = dir and sys and sys.listdir and sys.listdir(dir)
    if type(names) == "table" then
      table.sort(names)
      for _, f in ipairs(names) do
        local base = f:match("^([%w_%-]+)%.lua$")
        -- required as ext.<base>: the overlay path (<home>/lua/?.lua) finds
        -- it. Not init.lua: <home>/lua/ext/init.lua is what require("ext")
        -- itself would find, so it can only be this loader's overlay.
        if base and base ~= "init" then add("ext." .. base, "dir", dir .. "/" .. f) end
      end
    end
  end
  return out, notes
end

local function first_line(e)
  return (tostring(e):match("^[^\n]*") or tostring(e))
end

-- Load one entry. Returns ok, err.
local function load_one(bog, e)
  local mod
  if is_path(e.name) then
    e.path = e.path or e.name
    local chunk, err = loadfile(e.name)
    if not chunk then return false, err end
    local ok, res = xpcall(chunk, debug.traceback, e.name)
    if not ok then return false, res end
    mod = res
  else
    local ok, res = xpcall(require, debug.traceback, e.name)
    if not ok then return false, res end
    mod = res
  end
  local init = (type(mod) == "function" and mod) or (type(mod) == "table" and type(mod.init) == "function" and mod.init)
  if type(mod) == "table" then e.version = mod.version end
  if init then
    local ok, err = xpcall(init, debug.traceback, bog)
    if not ok then return false, err end
  end
  return true
end

-- load(bog, opts) -> records; also sets bog.extensions. opts as sources(),
-- plus opts.quiet (no stderr lines; the --help pass uses it).
function M.load(bog, opts)
  opts = opts or {}
  local list, notes = M.sources(opts)
  local records = {}
  for _, n in ipairs(notes) do
    if not opts.quiet and not n:match("^disabled") then io.stderr:write("boggart: ", n, "\n") end
  end
  for _, e in ipairs(list) do
    local ok, err = load_one(bog, e)
    local rec = { name = e.name, source = e.source, path = e.path, version = e.version, ok = ok }
    if not ok then
      rec.error = first_line(err)
      rec.trace = tostring(err)
      if not opts.quiet then
        io.stderr:write("boggart: extension ", e.name, " (", e.source, ") failed: ", rec.error, "\n")
      end
    end
    records[#records + 1] = rec
  end
  if bog then
    bog.extensions = records
    bog.extension_notes = notes
  end
  return records
end

return M
