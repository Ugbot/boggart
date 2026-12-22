-- keyfile.lua -- reads the user's key bindings (lua/keybindings.lua, normally
-- overridden by ~/.boggart/lua/keybindings.lua) and applies them to the studio
-- keymap and the bmux Ctrl-B map. docs/keybindings.md.
--
-- The bindings are a Lua overlay file rather than a separate JSON format so
-- there is one configuration model: the overlay directory already overrides
-- any module, and this is a module that returns a table.
local M = {}

M.MAX_BYTES = 64 * 1024

-- Where the bindings come from: the first `keybindings` on package.path, which
-- puts the overlay directory ahead of the shipped default. A path argument
-- (tests) skips the search.
function M.path(path)
  if path then return path end
  return package.searchpath and package.searchpath("keybindings", package.path) or nil
end

-- load(path) -> spec, problems, stamp. Read afresh every call (not require'd)
-- so a reload sees an edit. A file that does not load, or does not return a
-- table, yields an empty spec and one problem: nothing changes, defaults stay.
-- stamp is the file's text, for a caller that reloads only on change.
function M.load(path)
  path = M.path(path)
  if not path then return { studio = {}, bmux = {} }, {}, "none" end
  local f = io.open(path, "rb")
  if not f then return { studio = {}, bmux = {} }, {}, "none" end
  local text = f:read("a") or ""
  f:close()
  if #text > M.MAX_BYTES then
    return { studio = {}, bmux = {} }, { path .. ": over 64 KB, ignored" }, text
  end
  local chunk, err = load(text, "@" .. path, "t")
  local ok, spec = false, err
  if chunk then ok, spec = pcall(chunk) end
  if not ok then
    return { studio = {}, bmux = {} }, { path .. ": " .. tostring(spec) }, text
  end
  if type(spec) ~= "table" then
    return { studio = {}, bmux = {} }, { path .. ": must return a table" }, text
  end
  local problems = {}
  for _, k in ipairs({ "studio", "bmux" }) do
    if spec[k] ~= nil and type(spec[k]) ~= "table" then
      problems[#problems + 1] = path .. ": " .. k .. " must be a table"
      spec[k] = nil
    end
    spec[k] = spec[k] or {}
  end
  return spec, problems, text
end

-- ---- studio ------------------------------------------------------------------
local MODS = { "cmd", "ctrl", "alt", "altgr", "shift" }
local MOD_RANK = {}
for i, m in ipairs(MODS) do MOD_RANK[m] = i end

-- A stroke the studio's keymap could ever produce: known modifiers, each at
-- most once and in key_to_stroke's order, then a non-empty key. A stroke in
-- any other order would never match a key press, so it is refused rather than
-- silently dead.
function M.valid_stroke(s)
  if type(s) ~= "string" or s == "" then return false end
  local parts = {}
  for p in (s .. "+"):gmatch("(.-)%+") do parts[#parts + 1] = p end
  local key = table.remove(parts)
  if not key or key == "" then return false end
  local last = 0
  for _, m in ipairs(parts) do
    local r = MOD_RANK[m]
    if not r or r <= last then return false end
    last = r
  end
  return true
end

-- apply_studio(spec, keymap, command) -> problems. keymap/command are the
-- studio's core.keymap / core.command (passed in so this file needs no GUI).
-- Each valid entry overwrites the stroke's binding; false removes it.
function M.apply_studio(spec, keymap, command)
  local problems = {}
  local strokes = {}
  for k in pairs(spec.studio or {}) do strokes[#strokes + 1] = k end
  table.sort(strokes, function(a, b) return tostring(a) < tostring(b) end)
  for _, stroke in ipairs(strokes) do
    local v = spec.studio[stroke]
    local list = type(v) == "string" and { v } or v
    if not M.valid_stroke(stroke) then
      problems[#problems + 1] = 'studio: "' .. tostring(stroke) .. '" is not a key stroke'
    elseif v == false then
      local old = keymap.map[stroke]
      keymap.map[stroke] = nil
      for _, cmd in ipairs(old or {}) do
        if keymap.reverse_map[cmd] == stroke then keymap.reverse_map[cmd] = nil end
      end
    elseif type(list) ~= "table" or #list == 0 then
      problems[#problems + 1] = 'studio: "' .. stroke .. '" must map to a command name, a list, or false'
    else
      local bad
      for _, cmd in ipairs(list) do
        if type(cmd) ~= "string" or not command.map[cmd] then bad = tostring(cmd); break end
      end
      if bad then
        problems[#problems + 1] = 'studio: "' .. stroke .. '": unknown command "' .. bad .. '"'
      else
        keymap.add({ [stroke] = list }, true)
      end
    end
  end
  return problems
end

-- bmux_overrides(spec) -> the table bmux/palette.lua's apply() takes, the
-- same shape as BOGGART_HOME/bmux/keys.json.
function M.bmux_overrides(spec)
  return spec and spec.bmux or {}
end

return M
