-- ghosttyimport.lua -- apply a Ghostty config to the studio terminal (BMUX-54).
--
-- lua/ghosttyconfig.lua reads and translates; this applies the plan: the code
-- font (face and size) through core.fonts, terminal colors and keybinds into
-- the store, where they are applied again at every start. The import is a
-- one-shot copy, not a live link: editing the Ghostty file later changes
-- nothing until the command runs again, so a half-written file never lands.
local core = require "core"
local common = require "core.common"
local keymap = require "core.keymap"
local ghostty = require "ghosttyconfig"

local M = {}
local COLORS, KEYBINDS = "config.terminal_colors", "config.terminal_keybinds"

local function kv_get(key)
  local raw = bog.store and bog.store.kv_get and bog.store.kv_get(key)
  if not raw then return nil end
  local ok, t = pcall(bog.json.decode, raw)
  return ok and type(t) == "table" and t or nil
end
local function kv_set(key, value)
  if bog.store and bog.store.kv_set then pcall(bog.store.kv_set, key, bog.json.encode(value)) end
end

local function rgba(hex)
  local ok, r, g, b, a = pcall(common.color, hex)
  return ok and { r, g, b, a } or nil
end

-- Stored hex strings -> the RGBA tables TerminalView draws with. JSON keys
-- are strings, so palette indices come back as "0".."15".
local function resolve(stored)
  local out = { palette = {} }
  for _, k in ipairs { "foreground", "background", "cursor", "selection_background" } do
    if type(stored[k]) == "string" then out[k] = rgba(stored[k]) end
  end
  for i = 0, 15 do
    local hex = stored.palette and (stored.palette[tostring(i)] or stored.palette[i])
    if type(hex) == "string" then out.palette[i] = rgba(hex) end
  end
  return out
end

-- Added in front of, not instead of, what a stroke already does: Cmd-C must
-- still copy in an editor once Ghostty's Cmd-C means terminal:copy. Commands
-- whose predicate fails fall through to the next one on the stroke.
local function bind(binds)
  for _, b in ipairs(binds or {}) do
    if type(b.stroke) == "string" and type(b.command) == "string" then
      local present = false
      for _, c in ipairs(keymap.map[b.stroke] or {}) do if c == b.command then present = true end end
      if not present then keymap.add { [b.stroke] = b.command } end
    end
  end
end

-- Called once at start: what an earlier import stored.
function M.apply_stored()
  local colors = kv_get(COLORS)
  if colors then require("core.terminalview").set_colors(resolve(colors)) end
  bind(kv_get(KEYBINDS))
end

local function font_dirs()
  local ok, fonts = pcall(require, "core.fonts")
  return ok and fonts.search_paths() or {}
end
local function list(dir) return system.list_dir(dir) end

-- import{paths=} -> lines describing what happened, for the log. paths
-- defaults to where Ghostty itself looks.
function M.import(opts)
  local macos = sys and sys.caps and sys.caps().name == "macos"
  local paths = opts and opts.paths or ghostty.default_paths(os.getenv, macos)
  local plan = ghostty.import { paths = paths }
  if not plan.found then return { "No Ghostty config found (looked in " .. table.concat(paths, ", ") .. ")" } end
  local lines = {}
  if plan.font.family or plan.font.size then
    local path
    if plan.font.family then
      path = ghostty.find_font(plan.font.family, font_dirs(), list)
      if not path then
        lines[#lines + 1] = "font-family = " .. plan.font.family .. ": no font file with that name in the font folders; choose it in Settings"
      end
    end
    if path or plan.font.size then
      local ok, err = require("core.fonts").set("code", path, plan.font.size)
      if not ok and err then lines[#lines + 1] = "font: " .. err end
    end
  end
  local stored, count = { palette = {} }, 0
  for k, v in pairs(plan.colors) do if k ~= "palette" then stored[k] = v; count = count + 1 end end
  for i, v in pairs(plan.colors.palette) do stored.palette[tostring(i)] = v; count = count + 1 end
  kv_set(COLORS, stored)
  require("core.terminalview").set_colors(resolve(stored))
  kv_set(KEYBINDS, plan.keybinds)
  bind(plan.keybinds)
  for _, l in ipairs(ghostty.report(plan)) do lines[#lines + 1] = l end
  table.insert(lines, 1, string.format("Imported Ghostty config: %d colors, %d keybinds, %d settings not taken",
    count, #plan.keybinds, #plan.unsupported))
  core.redraw = true
  return lines
end

return M
