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

-- The Lua under <home>/lua this process may have loaded, sorted by path. A
-- copy equal to the baked-in module changes nothing and is left out, as is
-- everything in safe mode, which loads none of it.
function M.overlay()
  if bog.safe_mode or not bog.userdir then return {} end
  local out = {}
  for _, f in ipairs(walk(bog.userdir .. "/lua", "", {}, 0)) do
    local h = io.open(f.path, "rb")
    local src = h and h:read("a")
    if h then h:close() end
    if src == nil or src ~= boggart.embedded(f.module) then out[#out + 1] = f.path end
  end
  table.sort(out)
  return out
end

local running = 0
function M.run(fn)
  running = running + 1
  local r = table.pack(pcall(fn))
  running = running - 1
  if not r[1] then error(r[2], 0) end
  return table.unpack(r, 2, r.n)
end

function M.refusal(name)
  if running > 0 and M.SELFMOD[name] then
    return tostring(name) .. " is not available while a gate test run is going: its verdict must come from unchanged code"
  end
end

return M
