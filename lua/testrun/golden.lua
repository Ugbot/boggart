-- testrun/golden.lua -- golden mode: a gate verdict comes from Boggart's own
-- code and nothing else (docs/testrun.md, "Golden mode").
--
--   golden.digest()        -- sha256 of the version and every baked-in module
--   golden.overlay()       -- the Lua files that change this Boggart, or {}
--   golden.run(fn)         -- fn(), with self-modification refused meanwhile
--   golden.refusal(name)   -- why a tool may not run now, or nil
--
-- A step's processes already start with a private HOME and no BOGGART_HOME
-- (testrun.env), so a Boggart a test starts has a fresh home. What is left is
-- the runner itself: an overlay module (<home>/lua) could change how a verdict
-- is reached, and an agent could write one, or define a tool, while the gate
-- runs. The first is found and reported, the second refused.
local hash = require("hash_c")

local M = {}

-- The tools that change what this Boggart runs next.
M.SELFMOD = { define_tool = true, publish_tool = true, remove_tool = true, load_tools = true,
  reload_tools = true, reload = true, define_skill = true, import_skill = true, on_event = true }

local digest
-- The same for every run of one build; a rebuild with any other Lua differs.
function M.digest()
  if digest then return digest end
  local names = boggart.embedded_names()
  table.sort(names)
  local parts = { "version " .. tostring(boggart.version) }
  for _, n in ipairs(names) do parts[#parts + 1] = n .. " " .. hash.sha256(boggart.embedded(n) or "") end
  digest = hash.sha256(table.concat(parts, "\n"))
  return digest
end

local function walk(dir, rel, out, depth)
  for _, name in ipairs(sys.listdir(dir) or {}) do
    local p, r = dir .. "/" .. name, rel .. name
    local kind = sys.stat(p)
    -- a dot directory is never on a load path (tools/.revisions is history)
    if kind == "dir" and depth < 16 and name:sub(1, 1) ~= "." then walk(p, r .. "/", out, depth + 1)
    elseif kind == "file" and name:match("%.lua$") then out[#out + 1] = { path = p, module = r:gsub("%.lua$", "") } end
  end
  return out
end

-- Is `src` data and nothing else: a chunk that reads no global and returns a
-- value with no function in it? Such a file does nothing when it is loaded and
-- leaves nothing to call: a tool define_tool saved (its body is a string, run
-- in the tool sandbox), a prose skill, permissions.lua, mcp_servers.lua. A
-- chunk that reads what its loader passes it (`...`) can be one thing here and
-- another when it is required, so it is code.
local DATA_STEPS = 1000000
local function data_only(src)
  local function no() error("not data", 0) end
  local f = load(src, "=overlay", "t", setmetatable({}, { __index = no, __newindex = no }))
  -- `...` does not compile inside a function that takes no arguments
  if not f or not load("return function() " .. src .. "\nend", "=overlay", "t") then return false end
  local seen = {}
  local function plain(v)
    if type(v) ~= "table" then return type(v) ~= "function" end
    if seen[v] then return true end
    seen[v] = true
    for k, x in pairs(v) do if not plain(k) or not plain(x) then return false end end
    return true
  end
  local co = coroutine.create(f)
  debug.sethook(co, no, "", DATA_STEPS)
  local ok, v = coroutine.resume(co)
  return ok and coroutine.status(co) == "dead" and plain(v)
end

-- The baked-in source a file at `module` is loaded instead of, or nil: the
-- load path has ?.lua and ?/init.lua, and a package is baked in as x/init.
local function baked(module)
  return boggart.embedded(module) or boggart.embedded(module .. "/init")
    or (module:match("^(.+)/init$") and boggart.embedded(module:match("^(.+)/init$")))
end

-- Can this file change what the runner does? Data cannot, unless it takes the
-- place of a module that is code; a skill is only ever read by lua/skills.lua.
local function changes(src, module)
  if src == boggart.embedded(module) then return false end
  if not data_only(src) then return true end
  local b = baked(module)
  return b ~= nil and not module:find("^skills/") and not data_only(b)
end

-- The Lua under <home>/lua that can change this Boggart, sorted by path:
-- modules, extensions, event handlers. Data files and a copy nobody edited of a
-- baked-in module change nothing and are left out, as is everything in safe
-- mode, which loads none of it.
function M.overlay()
  if bog.safe_mode or not bog.userdir then return {} end
  local out, dir, life = {}, bog.userdir .. "/lua", require("lifecycle")
  local base = life.read_overlay_base(dir)
  for _, f in ipairs(walk(dir, "", {}, 0)) do
    local h = io.open(f.path, "rb")
    local src = h and h:read("a")
    if h then h:close() end
    if src == nil or (changes(src, f.module) and not life.untouched(dir, f.module, base)) then out[#out + 1] = f.path end
  end
  table.sort(out)
  return out
end

-- Each run going on, with the scheduler actor it is in (none: false). A killed
-- actor's coroutine is never unwound (sched.kill), so its run never gets to
-- the line that ends it: a run counts only while its actor is alive.
local running = {}
function M.run(fn)
  local run = { actor = require("sched").current() or false }
  running[run] = true
  local r = table.pack(pcall(fn))
  running[run] = nil
  if not r[1] then error(r[2], 0) end
  return table.unpack(r, 2, r.n)
end

function M.refusal(name)
  if not M.SELFMOD[name] then return nil end
  local alive = require("sched").alive
  for run in pairs(running) do
    if not run.actor or alive(run.actor) then
      return tostring(name) .. " is not available while a gate test run is going: its verdict must come from unchanged code"
    end
    running[run] = nil
  end
  return nil
end

return M
