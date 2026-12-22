-- ghosttyconfig.lua -- read a Ghostty config and say what boggart can use (BMUX-54).
--
-- People arrive with a Ghostty setup they have tuned for years. Importing it
-- means the terminal pane looks and responds the way they expect on day one,
-- and saying plainly which keys were not taken means nobody is left guessing
-- why a setting "did nothing".
--
-- This module only reads and translates; it changes nothing. The studio
-- (core/ghosttyimport.lua) applies the plan it returns. The file format is
-- Ghostty's: `key = value` lines, `#` comment lines, repeatable keys
-- (palette, keybind, font-family), `config-file` includes (a leading `?`
-- marks one optional) and `theme`, whose file is applied beneath the config.
local M = {}

-- Includes deeper than this are a loop or a mistake, not a configuration.
local MAX_DEPTH = 8
local MAX_BYTES = 1024 * 1024

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- parse(text, file) -> { {key=, value=, file=, line=}, ... }
function M.parse(text, file)
  local out, n = {}, 0
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local line = trim((raw:gsub("\r$", "")))
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local key, value = line:match("^([^=]-)%s*=%s*(.*)$")
      if not key then key, value = line, "" end
      key = trim(key)
      -- Ghostty allows a value in double quotes, e.g. font-family = "Iosevka Term".
      if #value >= 2 and value:sub(1, 1) == '"' and value:sub(-1) == '"' then value = value:sub(2, -2) end
      out[#out + 1] = { key = key, value = value, file = file, line = n }
    end
  end
  return out
end

local function dirname(path) return path:match("^(.*)/[^/]*$") or "." end
-- Fold "." and ".." so one file reached two ways is still seen once.
local function normalize(path)
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then if #parts > 0 and parts[#parts] ~= ".." then parts[#parts] = nil end
    elseif part ~= "." then parts[#parts + 1] = part end
  end
  return (path:sub(1, 1) == "/" and "/" or "") .. table.concat(parts, "/")
end
local function expand(path, base, home)
  if path:sub(1, 2) == "~/" and home then path = home .. path:sub(2)
  elseif path:sub(1, 1) ~= "/" then path = base .. "/" .. path end
  return normalize(path)
end
local function default_read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read(MAX_BYTES + 1); f:close()
  if s and #s > MAX_BYTES then return nil, "larger than 1 MiB" end
  return s or ""
end

-- Where Ghostty looks, in the order it loads them: the XDG file, then on
-- macOS the Application Support one, whose values win.
function M.default_paths(env, macos)
  env = env or os.getenv
  local home = env("HOME") or ""
  local xdg = env("XDG_CONFIG_HOME")
  if not xdg or xdg == "" then xdg = home .. "/.config" end
  local paths = { xdg .. "/ghostty/config" }
  if macos then paths[#paths + 1] = home .. "/Library/Application Support/com.mitchellh.ghostty/config" end
  return paths
end

-- load{paths=, home=, read=, theme_dirs=} -> entries, problems
-- Reads every existing file in paths with its includes expanded in place.
-- `read(path)` returns the text or nil (missing); it is injectable so tests
-- and hosts with their own file access need not touch the real home.
function M.load(opts)
  opts = opts or {}
  local read, home = opts.read or default_read, opts.home or os.getenv("HOME")
  local entries, problems, seen, found = {}, {}, {}, false
  local function load_file(path, depth, optional, from)
    if depth > MAX_DEPTH then
      problems[#problems + 1] = { key = "config-file", value = path, reason = "includes nested too deeply", file = from }
      return
    end
    if seen[path] then return end
    local text, err = read(path)
    if not text then
      if err or not optional then
        problems[#problems + 1] = { key = "config-file", value = path, reason = err or "not found", file = from }
      end
      return
    end
    seen[path] = true; found = true
    for _, e in ipairs(M.parse(text, path)) do
      if e.key == "config-file" and e.value ~= "" then
        local opt, target = false, e.value
        if target:sub(1, 1) == "?" then opt, target = true, target:sub(2) end
        load_file(expand(target, dirname(path), home), depth + 1, opt, path)
      else
        entries[#entries + 1] = e
      end
    end
  end
  for _, path in ipairs(opts.paths or M.default_paths()) do load_file(path, 0, true, nil) end
  return entries, problems, found
end

-- Colors: #rrggbb, rrggbb or #rgb. X11 names are not resolved.
local function color(value)
  local hex = value:match("^#?(%x%x%x%x%x%x)$")
  if hex then return "#" .. hex:lower() end
  local r, g, b = value:match("^#?(%x)(%x)(%x)$")
  if r then return ("#" .. r .. r .. g .. g .. b .. b):lower() end
  return nil
end

local COLOR_KEYS = {
  foreground = "foreground", background = "background", ["cursor-color"] = "cursor",
  ["selection-background"] = "selection_background",
}

-- Ghostty key names that differ from the studio's (SDL, lower-cased) names.
local KEYS = {
  equal = "=", minus = "-", plus = "+", comma = ",", period = ".", slash = "/", semicolon = ";",
  apostrophe = "'", grave_accent = "`", backslash = "\\", bracket_left = "[", bracket_right = "]",
  arrow_up = "up", arrow_down = "down", arrow_left = "left", arrow_right = "right",
  enter = "return", page_up = "pageup", page_down = "pagedown",
}
for i = 0, 9 do KEYS["digit_" .. i] = tostring(i) end
local MODS = { super = "cmd", cmd = "cmd", command = "cmd", ctrl = "ctrl", control = "ctrl",
  alt = "alt", opt = "alt", option = "alt", shift = "shift" }
local MOD_ORDER = { "cmd", "ctrl", "alt", "shift" } -- the studio keymap's stroke order

-- trigger -> studio stroke, or nil and why.
local function stroke(trigger)
  if trigger:find(">", 1, true) then return nil, "key sequences are not supported" end
  trigger = trigger:gsub("^physical:", "")
  -- "super++" binds the plus key itself.
  local modstr, key
  if trigger == "+" or trigger:sub(-2) == "++" then modstr, key = trigger:sub(1, -3), "+"
  else
    modstr, key = trigger:match("^(.*)%+([^+]+)$")
    if not key then modstr, key = "", trigger end
  end
  if key == "" then return nil, "no key in trigger" end
  key = key:lower()
  local mods = {}
  for m in modstr:lower():gmatch("[^+]+") do
    if not MODS[m] then return nil, "unknown modifier " .. m end
    mods[MODS[m]] = true
  end
  key = KEYS[key] or key:gsub("^key_", "")
  local out = ""
  for _, m in ipairs(MOD_ORDER) do if mods[m] then out = out .. m .. "+" end end
  return out .. key
end

-- Ghostty actions with a studio command that does the same job.
local function command_for(action)
  local name, param = action:match("^([%w_]+):?(.*)$")
  if not name then return nil end
  local simple = {
    copy_to_clipboard = "terminal:copy", increase_font_size = "terminal:zoom-in",
    decrease_font_size = "terminal:zoom-out", reset_font_size = "terminal:zoom-reset",
    start_search = "terminal:find",
  }
  if simple[name] then return simple[name] end
  if name == "jump_to_prompt" then
    local n = tonumber(param)
    if n and n < 0 then return "terminal:previous-prompt" elseif n and n > 0 then return "terminal:next-prompt" end
  elseif name == "navigate_search" then
    if param == "next" then return "terminal:find-next" elseif param == "previous" then return "terminal:find-previous" end
  elseif name == "new_split" then
    if param == "right" or param == "left" or param == "up" or param == "down" then return "root:split-" .. param end
  end
  return nil
end

-- keybind value -> {stroke=, command=} or nil, reason. "clear" is handled by translate.
local function keybind(value)
  local scoped = value
  while true do
    local prefix, rest = scoped:match("^(%a+):(.*)$")
    if not prefix or not (prefix == "global" or prefix == "all" or prefix == "unconsumed" or prefix == "performable") then break end
    if prefix == "global" or prefix == "all" then return nil, prefix .. ": bindings act outside one pane" end
    scoped = rest
  end
  -- The trigger ends at the first '=' that is not itself the key ("super+=").
  local split
  for i = 2, #scoped do
    if scoped:sub(i, i) == "=" and scoped:sub(i - 1, i - 1) ~= "+" then split = i; break end
  end
  if not split then return nil, "not trigger=action" end
  local trigger, action = scoped:sub(1, split - 1), scoped:sub(split + 1)
  local s, why = stroke(trigger)
  if not s then return nil, why end
  local cmd = command_for(action)
  if not cmd then return nil, "no studio command for " .. action end
  return { stroke = s, command = cmd, action = action }
end

-- translate(entries, theme_entries) -> plan
--   plan.font = {family=, size=}
--   plan.colors = {foreground=, background=, cursor=, selection_background=,
--                  palette={[0..15]="#rrggbb"}}
--   plan.keybinds = { {stroke=, command=, action=, file=, line=}, ... }
--   plan.theme = the theme name that was asked for, if any
--   plan.unsupported = { {key=, value=, reason=, file=, line=}, ... }
function M.translate(entries, theme_entries)
  local plan = { font = {}, colors = { palette = {} }, keybinds = {}, unsupported = {} }
  local function skip(e, reason)
    plan.unsupported[#plan.unsupported + 1] = { key = e.key, value = e.value, reason = reason, file = e.file, line = e.line }
  end
  local families = nil
  local function apply(e)
    local k, v = e.key, e.value
    if k == "font-family" then
      -- Repeats add fallbacks; an empty value starts the list again.
      if v == "" then families = nil elseif not families then families = { v } end
    elseif k == "font-size" then
      local n = tonumber(v)
      if n and n > 0 and n <= 200 then plan.font.size = n else skip(e, "not a font size") end
    elseif COLOR_KEYS[k] then
      local c = color(v)
      if c then plan.colors[COLOR_KEYS[k]] = c else skip(e, "only hex colors are understood") end
    elseif k == "palette" then
      local i, c = v:match("^%s*(%d+)%s*=%s*(.-)%s*$")
      i, c = tonumber(i), c and color(c)
      if not i or not c then skip(e, "not N=#rrggbb")
      elseif i > 15 then skip(e, "only palette entries 0-15 are themable")
      else plan.colors.palette[i] = c end
    elseif k == "keybind" then
      if v == "clear" then plan.keybinds = {}
      else
        local bind, why = keybind(v)
        if bind then
          bind.file, bind.line = e.file, e.line
          plan.keybinds[#plan.keybinds + 1] = bind
        else skip(e, why) end
      end
    elseif k == "theme" then
      plan.theme = v
    else
      skip(e, "no boggart equivalent")
    end
  end
  -- The theme sits beneath the config: anything the config sets wins.
  for _, e in ipairs(theme_entries or {}) do apply(e) end
  for _, e in ipairs(entries) do apply(e) end
  if families then plan.font.family = families[1] end
  return plan
end

-- The theme to load for a `theme` value: "name", "/abs/path" or
-- "light:A,dark:B" (the dark one, as the studio is dark).
function M.theme_name(value)
  if not value or value == "" then return nil end
  local dark = value:match("dark:([^,]+)")
  if dark then return trim(dark) end
  if value:find("light:", 1, true) then return trim(value:match("light:([^,]+)")) end
  return trim(value)
end

-- Ghostty's own theme collection ships inside the app; user themes live
-- beside the config. Absolute names are taken as they are.
function M.theme_paths(name, opts)
  opts = opts or {}
  if name:sub(1, 1) == "/" then return { name } end
  local out = {}
  for _, cfg in ipairs(opts.paths or M.default_paths()) do out[#out + 1] = dirname(cfg) .. "/themes/" .. name end
  for _, dir in ipairs(opts.theme_dirs or { "/Applications/Ghostty.app/Contents/Resources/ghostty/themes",
    "/usr/share/ghostty/themes", "/usr/local/share/ghostty/themes" }) do
    out[#out + 1] = dir .. "/" .. name
  end
  return out
end

-- A font file for a family name, from file names alone: "JetBrains Mono"
-- matches JetBrainsMono-Regular.ttf. Font metadata is not read, so a family
-- whose files are named otherwise is reported rather than guessed at.
-- list(dir) returns the file names in dir (or nil).
function M.find_font(family, dirs, list)
  local want = family:lower():gsub("[%s%-_]", "")
  local best, best_rank
  for _, dir in ipairs(dirs) do
    for _, name in ipairs(list(dir) or {}) do
      local base, ext = name:match("^(.-)%.(%w+)$")
      ext = ext and ext:lower()
      if base and (ext == "ttf" or ext == "otf" or ext == "ttc") then
        local fam, style = base:match("^(.-)[%-_ ](.*)$")
        fam, style = fam or base, (style or ""):lower()
        if fam:lower():gsub("[%s%-_]", "") == want then
          -- Prefer the plain face over bold/italic/etc.
          local rank = (style == "" or style == "regular") and 0 or (style:find("italic") or style:find("bold")) and 2 or 1
          if not best_rank or rank < best_rank then best, best_rank = dir .. "/" .. name, rank end
        end
      end
    end
  end
  return best
end

-- import(opts) -> plan with plan.found (any config read) and plan.unsupported
-- including unreadable includes and an unresolved theme.
function M.import(opts)
  opts = opts or {}
  local entries, problems, found = M.load(opts)
  local theme_value
  for _, e in ipairs(entries) do if e.key == "theme" then theme_value = e.value end end
  local theme_entries, theme_problem = nil, nil
  local name = M.theme_name(theme_value)
  if name then
    local read = opts.read or default_read
    for _, path in ipairs(M.theme_paths(name, opts)) do
      local text = read(path)
      if text then theme_entries = M.parse(text, path); break end
    end
    if not theme_entries then theme_problem = { key = "theme", value = theme_value, reason = "theme file not found" } end
  end
  local plan = M.translate(entries, theme_entries)
  plan.found = found
  for _, p in ipairs(problems) do table.insert(plan.unsupported, p) end
  if theme_problem then table.insert(plan.unsupported, theme_problem) end
  return plan
end

-- One line per setting that was not taken, for the user to read.
function M.report(plan)
  local lines = {}
  for _, u in ipairs(plan.unsupported) do
    local where = u.file and (u.file .. (u.line and (":" .. u.line) or "")) or ""
    lines[#lines + 1] = string.format("%s = %s: %s%s", u.key, u.value or "", u.reason, where ~= "" and (" (" .. where .. ")") or "")
  end
  return lines
end

return M
