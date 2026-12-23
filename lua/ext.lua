-- ext.lua -- boot-time extension loading (the bog.ext host contract).
--
-- Before this, nothing loaded code at boot, so anything that wanted to be
-- there from the first turn (register a tool, a mode, a memory backend) had
-- to patch lua/boot.lua. An extension is now an ordinary Lua module named in
-- one of four places, loaded once, after the harness is wired and before the
-- mode is dispatched:
--
--   1. default  names baked into the build (-DBOGGART_DEFAULT_EXTENSIONS=...);
--               the env var of the same name, even empty, replaces them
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
--
-- Lifecycle. Every tool, event handler, control route, mode and global flag
-- an init adds is recorded against the extension, so M.unload(name) can take
-- all of them back and M.reload(name) can load a new copy without the old
-- one's handlers still firing. The record is made by diffing the registries
-- around init rather than by asking extensions to use a special API: an init
-- written before this existed is covered too. Anything registered later (from
-- a handler, a timer) goes through ctx.own(disposer); init is called as
-- init(bog, ctx), and a module's optional dispose(bog) runs first on unload.
--
-- Safe mode (`boggart --safe`, BOGGART_SAFE=1) loads no extensions at all; see
-- M.safe and lua/boot.lua for the rest of what it turns off.
local M = {}

local function truthy(v) return v ~= nil and v ~= "" and v ~= "0" end

-- Is this run in safe mode? C sets boggart.safe for --safe; the env var is for
-- a launcher (a desktop app, a service unit) that cannot change the argv.
function M.safe(env)
  env = env or os.getenv
  local b = rawget(_G, "boggart")
  return (type(b) == "table" and b.safe == true) or truthy(env("BOGGART_SAFE"))
end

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
  if opts.safe == nil and M.safe(env) or opts.safe then
    return {}, { "disabled by safe mode (--safe / BOGGART_SAFE)" }
  end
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
    -- BOGGART_DEFAULT_EXTENSIONS (even empty) replaces the list baked into the
    -- build, so a suite can test the bare core inside a build that ships defaults.
    if default == nil then default = env("BOGGART_DEFAULT_EXTENSIONS") end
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

-- ---- ownership ---------------------------------------------------------------
-- Each registry an init can write to: snap() before, added(before) after (what
-- is new or replaced, with what it replaced), dispose(item) to take one back.
-- A replaced entry is restored on dispose, and only if it is still the one the
-- extension put there: a later registration by someone else is not undone.
local REG = {}

REG.tool = {
  snap = function()
    local t = package.loaded.tools
    if not t then return nil end
    local s = {}
    for k, v in pairs(t.registry) do s[k] = v end
    return s
  end,
  added = function(before)
    local t = package.loaded.tools
    if not t then return {} end
    before = before or {}
    local out = {}
    for k, v in pairs(t.registry) do
      if before[k] ~= v then out[#out + 1] = { key = k, cur = v, prev = before[k] } end
    end
    table.sort(out, function(a, b) return a.key < b.key end)
    return out
  end,
  dispose = function(it)
    local t = package.loaded.tools
    if t and t.registry[it.key] == it.cur then t.registry[it.key] = it.prev end
  end,
}

REG.event = {
  snap = function()
    local e = package.loaded.events
    if not e then return nil end
    local s = {}
    for _, h in ipairs(e.list()) do s[h.id] = true end
    return s
  end,
  added = function(before)
    local e = package.loaded.events
    if not e then return {} end
    before = before or {}
    local out = {}
    for _, h in ipairs(e.list()) do
      if not before[h.id] then out[#out + 1] = { key = h.pattern, id = h.id } end
    end
    return out
  end,
  dispose = function(it)
    local e = package.loaded.events
    if e then e.off(it.id) end
  end,
}

REG.route = {
  snap = function()
    local c = package.loaded.control
    if not c then return nil end
    local s = {}
    for _, r in ipairs(c.routes) do s[r] = true end
    return s
  end,
  added = function(before)
    local c = package.loaded.control
    if not c then return {} end
    before = before or {}
    local out = {}
    for _, r in ipairs(c.routes) do
      if not before[r] then out[#out + 1] = { key = r.method .. " " .. r.pattern:sub(2, -2), cur = r } end
    end
    return out
  end,
  dispose = function(it)
    local c = package.loaded.control
    if not c then return end
    for i = #c.routes, 1, -1 do
      if c.routes[i] == it.cur then table.remove(c.routes, i) end
    end
  end,
}

REG.mode = {
  snap = function()
    local m = package.loaded.modes
    if not m then return nil end
    local s = {}
    for _, spec in ipairs(m.list()) do s[spec.name] = spec end
    return s
  end,
  added = function(before)
    local m = package.loaded.modes
    if not m then return {} end
    before = before or {}
    local out = {}
    for _, spec in ipairs(m.list()) do
      if before[spec.name] ~= spec then out[#out + 1] = { key = spec.name, cur = spec, prev = before[spec.name] } end
    end
    return out
  end,
  dispose = function(it)
    local m = package.loaded.modes
    if not m or m.get(it.key) ~= it.cur then return end
    m.unregister(it.key)
    if it.prev then
      local p = it.prev
      m.register(it.key, { run = p.run, help = p.help, usage = p.usage, flags = p.flags, mcp = p.mcp })
    end
  end,
}

REG.flag = {
  snap = function()
    local m = package.loaded.modes
    if not m then return nil end
    local s = {}
    for k, v in pairs(m.flags.declared()) do s[k] = v end
    return s
  end,
  added = function(before)
    local m = package.loaded.modes
    if not m then return {} end
    before = before or {}
    local out = {}
    for k, v in pairs(m.flags.declared()) do
      if before[k] ~= v then out[#out + 1] = { key = k, cur = v, prev = before[k] } end
    end
    table.sort(out, function(a, b) return a.key < b.key end)
    return out
  end,
  dispose = function(it)
    local m = package.loaded.modes
    if not m then return end
    local d = m.flags.declared()
    if d[it.key] == it.cur then d[it.key] = it.prev end
  end,
}

local KINDS = { "tool", "event", "route", "mode", "flag" }

-- Live extensions by name: { name, path, source, generation, mod, owned }.
-- owned is a list of { kind, key, ... } in registration order; unload walks it
-- backwards so a later registration that replaced an earlier one is undone
-- first.
M.live = {}
local generations = {}

local function snapshot()
  -- Routes are defined at control.lua's load. If an init's own require of
  -- control were the first, every core route would look like the
  -- extension's, and unload would take the control plane's routes away.
  -- Not in the --help pass, where nothing is wired and only modes and flags
  -- are meant to be registered.
  local b = rawget(_G, "bog")
  if not package.loaded.control and not (b and b.mode == "help") then pcall(require, "control") end
  local s = {}
  for _, k in ipairs(KINDS) do s[k] = REG[k].snap() end
  return s
end

local function collect(before, owned)
  for _, k in ipairs(KINDS) do
    for _, it in ipairs(REG[k].added(before[k])) do
      it.kind = k
      owned[#owned + 1] = it
    end
  end
end

local function dispose_all(owned)
  local errs = {}
  for i = #owned, 1, -1 do
    local it = owned[i]
    local ok, err
    if it.kind == "own" then ok, err = pcall(it.fn)
    else ok, err = pcall(REG[it.kind].dispose, it) end
    if not ok then errs[#errs + 1] = tostring(err) end
    owned[i] = nil
  end
  return errs
end

-- What an init gets as its second argument.
local function make_ctx(e, owned)
  return {
    name = e.name,
    generation = e.generation,
    -- own(fn [, what]): run fn when this extension is unloaded. For anything
    -- registered after init returns, which the registry diff cannot see.
    own = function(fn, what)
      if type(fn) ~= "function" then error("ctx.own: needs a function", 2) end
      owned[#owned + 1] = { kind = "own", key = what or "disposer", fn = fn }
      return fn
    end,
  }
end

-- ---- packs ---------------------------------------------------------------------
-- A pack is the one versioned unit of Lua (docs/extensions.md); the manifest
-- format, the loader and the directory layout are lua/extensions/loader.lua's:
--
--   <dir>/pack.lua   return { format = 1, id = "codemode", version = "0.1.0",
--                             host = "^1.0",         -- host API range
--                             core = "0.2.0",        -- oldest boggart it runs on
--                             entry = "init",        -- <dir>/init.lua: an extension
--                             files = { "util.lua" },-- modules the entry requires
--                             tools = {...}, skills = {...}, ... }
--
-- Named like any extension, as "pack:<id>" or as the pack directory's path,
-- a pack is found in BOGGART_PACK_PATH (source trees, for development), then
-- among the installed versions under <BOGGART_HOME>/packs/<id>/<version>/
-- (the active one, else the newest). What it declares (tools, skills,
-- workflows, hooks) is installed and activated through the loader, staged and
-- all-or-nothing, so its tools are pinned per run like any pack's; unload puts
-- back whatever version was active before. Its `entry`, if any, then runs as
-- this extension's init with ctx.pack. The manifest is data, run with no
-- globals, so a pack is checked before any of its code runs, and one that
-- needs a newer core is refused with both versions named.

local function packs() return require("extensions.loader") end

local function pack_dirs(env, userdir)
  local out = {}
  -- ':'-separated like PATH; ';' on Windows, where ':' is in every drive path.
  local sep = package.config:sub(1, 1) == "\\" and "[^;]+" or "[^:;]+"
  for d in tostring(env("BOGGART_PACK_PATH") or ""):gmatch(sep) do out[#out + 1] = d end
  return out
end

local function home_packs(userdir)
  userdir = userdir or (rawget(_G, "bog") and bog.userdir)
  return userdir and (userdir .. "/packs") or nil
end

-- Which entries are packs: "pack:<id>", or a path to a directory.
local function pack_name(name)
  local n = name:match("^pack:([%l%d_%-%.]+)$")
  if n then return n end
  if is_path(name) and sys and sys.stat and sys.stat(name) == "dir" then return name end
end
M.pack_name = pack_name

-- Kept for callers of the old name; the comparison is the loader's.
function M.version_cmp(a, b) return packs().core_cmp(a, b) end

-- Does `path` lead into the installed packs, by whatever spelling? Compared by
-- what the directories are, not by their names: a symlink, another case on a
-- case-insensitive disk and an unnormalised name all reach the same place. A
-- path that cannot be resolved is taken to be inside, which only asks more of it.
local function in_home_packs(path, userdir)
  local uv = require("uv")
  local packs_dir = home_packs(userdir)
  local root = packs_dir and uv.fs_stat(packs_dir)
  if not root then return false end
  local p = uv.fs_realpath(path)
  if not p then return true end
  while p and p ~= "" do
    local st = uv.fs_stat(p)
    if st and st.dev == root.dev and st.ino == root.ino then return true end
    p = p:match("^(.*)[/\\][^/\\]+[/\\]?$")
  end
  return false
end

-- find_pack(name, opts) -> dir, manifest, installed, subject | nil, err. The
-- manifest and the subject (lua/packtrust.lua) are one read of the directory.
function M.find_pack(name, opts)
  opts = opts or {}
  local env = opts.env or os.getenv
  local dir, installed
  local short = name:match("^pack:(.+)$")
  if short then
    local looked = {}
    for _, d in ipairs(pack_dirs(env, opts.userdir)) do
      looked[#looked + 1] = d
      if sys.stat(d .. "/" .. short .. "/pack.lua") == "file" then dir = d .. "/" .. short; break end
    end
    local root = home_packs(opts.userdir)
    if not dir and root then
      looked[#looked + 1] = root
      dir = packs().locate(short, root)
      installed = dir ~= nil
      -- The layout before there was one: <home>/packs/<id>/pack.lua. Name it,
      -- rather than say the pack is missing when it is right there.
      if not dir and sys.stat(root .. "/" .. short .. "/pack.lua") == "file" then
        return nil, string.format("pack '%s': %s/%s is the old layout; packs live under %s/<id>/<version>/ "
          .. "(install it: require('extensions.loader').install(dir))", short, root, short, root)
      end
    end
    if not dir then
      return nil, "no pack '" .. short .. "' in " .. table.concat(looked, ", ")
    end
  else
    dir = name:gsub("[/\\]+$", "")
  end
  local snap, err = packs().snapshot(dir)
  if not snap then return nil, "pack manifest: " .. tostring(err) end
  local m = snap.manifest
  if short and m.id ~= short then
    return nil, dir .. "/pack.lua: id '" .. m.id .. "' does not match its directory"
  end
  local why = packs().core_refusal(m, opts.core)
  if why then return nil, why end
  return dir, m, installed, snap.subject
end

-- Install (from a source tree) and activate what a pack declares, owned by
-- the extension: disposing it puts back the version that was active before,
-- or disables the pack if none was. Before the registry snapshot, so the
-- loader's registrations are never mistaken for the init's.
local function activate_declared(dir, m, installed, owned)
  local loader = packs()
  if not loader.declares(m) then return true end
  if not installed then
    local rec, err = loader.install(dir)
    if not rec then return false, err end
  end
  local was = loader.active()[m.id]
  local rec, err = loader.activate(m.id, m.version)
  if not rec then return false, err end
  if was ~= m.version then
    owned[#owned + 1] = { kind = "own", key = "pack " .. m.id .. "@" .. m.version, fn = function()
      if was then assert(loader.activate(m.id, was)) else assert(loader.disable(m.id)) end
    end }
  end
  return true
end

-- A pack's own modules: ctx.pack.require("util") loads <dir>/util.lua once per
-- load of the pack, so a reload reads them again and two packs' "util" are
-- not the same module.
-- `held`: the subject of a pack that runs on its signature or blessing. Those
-- cover the files its manifest names and no others, so no other file is run for
-- it, and what runs is the text that was judged: the file on disk may have
-- changed since, and a module can be required long after the entry ran.
local function held_chunk(held, dir, rel)
  return load(held.files[rel], "@" .. dir .. "/" .. rel, "t")
end
local function pack_require(dir, m, held)
  local cache = {}
  local named = held and {}
  for _, rel in ipairs(held and m.files or {}) do named[rel] = true end
  return function(mod)
    if cache[mod] ~= nil then return cache[mod] end
    if not tostring(mod):match("^[%w_%-%.]+$") then error("pack require: bad module name " .. tostring(mod), 2) end
    local rel = mod:gsub("%.", "/") .. ".lua"
    if named and not named[rel] then error("pack require: " .. rel .. " is not in the manifest's files", 2) end
    local chunk, err
    if held then chunk, err = held_chunk(held, dir, rel) else chunk, err = loadfile(dir .. "/" .. rel) end
    if not chunk then error(err, 2) end
    local v = chunk(mod)
    if v == nil then v = true end
    cache[mod] = v
    return v
  end
end

-- May this pack's entry run? An entry has the host's own authority, so an
-- installed pack, or a source tree somebody signed, needs full authority for it
-- (lua/packtrust.lua). An unsigned source tree the user names by its path is
-- the user's own working copy, the same as naming any extension file.
--
-- Installed is where the directory is, not how it was named, and a tree that was
-- signed or installed once is not a working copy because pack.sig is gone: its
-- manifest may name its signer, and an installed copy has its .pack-hash.
-- Returns allowed, err, and whether the pack was held to its trust.
local function entry_allowed(dir, m, installed, s)
  if not m.entry then return true end
  local copy_of_theirs = s.signature or m.signer or sys.stat(dir .. "/" .. packs().SIG_FILE) ~= nil
    or sys.stat(dir .. "/.pack-hash") ~= nil
  if not (installed or copy_of_theirs or in_home_packs(dir)) then return true end
  local authority, why = require("packtrust").authority(s)
  if authority == "full" then return true, nil, true end
  return false, string.format("pack %s@%s has an entry, which runs with boggart's own authority, and is %s; "
    .. "read it and bless it: boggart pack review %s", s.id, s.version, why, installed and s.id or dir)
end

-- Load one entry. Returns ok, err; on success e.mod and e.owned are set. A
-- failed init has what it registered so far disposed, so a half-initialised
-- extension does not leave handlers behind.
local function load_one(bog, e)
  local mod, pack
  local owned = {}
  if pack_name(e.name) then
    local dir, m, installed, subject = M.find_pack(e.name, { env = e.env })
    if not dir then return false, m end
    e.path, e.version, e.pack = dir, m.version, m.id
    local allowed, why, judged = entry_allowed(dir, m, installed, subject)
    if not allowed then return false, why end
    local held = judged and subject or nil
    e.held = held
    pack = { dir = dir, manifest = m, require = pack_require(dir, m, held), installed = installed }
    local aok, aerr = activate_declared(dir, m, installed, owned)
    if not aok then return false, aerr end
    if m.entry then
      local rel = m.entry .. ".lua"
      local chunk, err
      if held then chunk, err = held_chunk(held, dir, rel) else chunk, err = loadfile(dir .. "/" .. rel) end
      if not chunk then dispose_all(owned); return false, err end
      local ok, res = xpcall(chunk, debug.traceback, m.id)
      if not ok then dispose_all(owned); return false, res end
      mod = res
    end
  elseif is_path(e.name) then
    e.path = e.path or e.name
    -- One file of an installed pack is still that pack.
    if sys.stat(e.name) ~= nil and in_home_packs(e.name) then
      return false, e.name .. " is inside an installed pack; name the pack instead (pack:<id>)"
    end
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
  if type(mod) == "table" and not pack then e.version = mod.version end
  generations[e.name] = (generations[e.name] or 0) + 1
  e.generation = generations[e.name]
  if init then
    local before = snapshot()
    local ctx = make_ctx(e, owned)
    ctx.pack = pack
    local ok, err = xpcall(init, debug.traceback, bog, ctx)
    collect(before, owned)
    if not ok then
      dispose_all(owned)
      return false, err
    end
  end
  e.mod, e.owned, e.packctx = mod, owned, pack
  return true
end

local function record_of(e, ok, err)
  local rec = { name = e.name, source = e.source, path = e.path, version = e.version, ok = ok,
                generation = e.generation, pack = e.pack }
  if not ok then
    rec.error = first_line(err)
    rec.trace = tostring(err)
  end
  return rec
end

local function set_record(bog, rec)
  if not bog then return end
  bog.extensions = bog.extensions or {}
  for i, r in ipairs(bog.extensions) do
    if r.name == rec.name then bog.extensions[i] = rec; return end
  end
  bog.extensions[#bog.extensions + 1] = rec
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
    e.env = opts.env
    local ok, err = load_one(bog, e)
    local rec = record_of(e, ok, err)
    if ok then M.live[e.name] = e end
    if not ok and not opts.quiet then
      io.stderr:write("boggart: extension ", e.name, " (", e.source, ") failed: ", rec.error, "\n")
    end
    records[#records + 1] = rec
  end
  if bog then
    bog.extensions = records
    bog.extension_notes = notes
    bog.safe_mode = M.safe(opts.env) or nil
  end
  return records
end

-- owned(name) -> { {kind=, key=}, ... } for a live extension, nil otherwise.
function M.owned(name)
  local e = M.live[name]
  if not e then return nil end
  local out = {}
  for _, it in ipairs(e.owned) do out[#out + 1] = { kind = it.kind, key = it.key } end
  return out
end

-- Counts by kind, for doctor: "2 tools, 1 route".
function M.summary(name)
  local e = M.live[name]
  if not e or #e.owned == 0 then return nil end
  local n = {}
  for _, it in ipairs(e.owned) do n[it.kind] = (n[it.kind] or 0) + 1 end
  local words = { tool = "tool", event = "event handler", route = "route", mode = "mode",
                  flag = "flag", own = "disposer" }
  local parts = {}
  for _, k in ipairs({ "tool", "event", "route", "mode", "flag", "own" }) do
    if n[k] then parts[#parts + 1] = n[k] .. " " .. words[k] .. (n[k] == 1 and "" or "s") end
  end
  return table.concat(parts, ", ")
end

-- unload(name) -> true, nil | false, err
-- Runs the module's dispose(bog), then takes back everything it registered,
-- newest first, and forgets the module so the next require reads it again.
-- Errors from individual disposers are collected, not raised: one bad
-- disposer must not leave the rest of the extension's handlers live.
function M.unload(name, bog)
  bog = bog or rawget(_G, "bog")
  local e = M.live[name]
  if not e then return false, "extension " .. tostring(name) .. " is not loaded" end
  M.live[name] = nil
  local errs = {}
  if type(e.mod) == "table" and type(e.mod.dispose) == "function" then
    local ok, err = pcall(e.mod.dispose, bog)
    if not ok then errs[#errs + 1] = tostring(err) end
  end
  for _, x in ipairs(dispose_all(e.owned)) do errs[#errs + 1] = x end
  if not is_path(name) and not pack_name(name) then package.loaded[name] = nil end
  if bog and bog.extensions then
    for _, r in ipairs(bog.extensions) do
      if r.name == name then r.unloaded = true end
    end
  end
  if #errs > 0 then return false, table.concat(errs, "; ") end
  return true
end

-- reload(name) -> true, nil | false, err
-- Unload, then load the module again from disk. If the new copy fails, the
-- old module is activated again from the copy still in memory, so a broken
-- edit costs the edit and not the extension. (Its init runs a second time;
-- an init with external effects has to be safe to repeat, the same as boot.)
function M.reload(name, bog)
  bog = bog or rawget(_G, "bog")
  local old = M.live[name]
  if not old then return false, "extension " .. tostring(name) .. " is not loaded" end
  local uok, uerr = M.unload(name, bog)
  local e = { name = old.name, source = old.source, path = old.path, env = old.env }
  if pack_name(name) then e.path = nil end -- found again: the pack may have moved
  local ok, err = load_one(bog, e)
  if ok then
    M.live[name] = e
    set_record(bog, record_of(e, true))
    if not uok then return true, "unloaded with errors: " .. tostring(uerr) end
    return true
  end
  -- Retain the previous generation.
  local back = { name = old.name, source = old.source, path = old.path, env = old.env }
  local init = (type(old.mod) == "function" and old.mod)
    or (type(old.mod) == "table" and type(old.mod.init) == "function" and old.mod.init)
  generations[name] = (generations[name] or 0) + 1
  back.generation, back.version = generations[name], old.version
  local owned = {}
  -- The old version's declared parts went with the unload. It was installed
  -- when it first loaded, so it activates again from the installed copy.
  local op = old.packctx
  -- The old entry would run again now, so it needs its authority now: a blessing
  -- taken back while it was loaded is not outlived by a reload that fails.
  if old.held and require("packtrust").authority(old.held) ~= "full" then
    return false, "reload failed, and the previous version is no longer trusted, so it was not kept: " .. first_line(err)
  end
  if op and not activate_declared(op.dir, op.manifest, true, owned) then owned = nil end
  if owned and init then
    local before = snapshot()
    local ctx = make_ctx(back, owned)
    ctx.pack = old.packctx
    local rok = xpcall(init, debug.traceback, bog, ctx)
    collect(before, owned)
    if not rok then dispose_all(owned); owned = nil end
  end
  if owned then
    back.mod, back.owned, back.packctx, back.pack, back.held = old.mod, owned, old.packctx, old.pack, old.held
    M.live[name] = back
    if not is_path(name) and not pack_name(name) then package.loaded[name] = old.mod end
  end
  return false, "reload failed, kept the previous version: " .. first_line(err)
end

return M
