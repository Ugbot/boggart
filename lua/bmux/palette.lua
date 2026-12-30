-- bmux command palette and editable keybindings (BMUX-53).
--
-- Ctrl-B : lists every Ctrl-B action by name and key (inside Threads, every
-- Threads action); typing filters it (case-insensitive subsequence), Enter
-- runs the chosen item exactly as its key would, Escape closes.
--
-- Keybindings: BOGGART_HOME/bmux/keys.json maps a Ctrl-B key to an action
-- name, {"g": "threads", "T": "none"}. "none" unbinds a key. An unknown
-- action, a key that is not one printable character, or a reserved key (":"
-- opens this palette, so it always can be reached) is refused with a message
-- naming it, and that entry keeps its default. A file that does not parse
-- keeps the previous bindings. The palette's "Reload config" and opening the
-- palette re-read it when it changed: no restart.
local M = {}

-- Every Ctrl-B action: its name, its default key and what it does.
M.ACTIONS = {
  { id = 'threads', key = 'T', text = 'Threads: sidebar, turn, diff, approvals, commit/push/PR' },
  { id = 'tracker', key = 'K', text = 'Tracker: projects, tickets, criteria (read-only)' },
  { id = 'goals', key = 'G', text = 'Goals: a goal\'s workers, the input they need, their review evidence' },
  { id = 'fleet', key = 'f', text = 'Fleet: focus, prompt, interrupt, approvals' },
  { id = 'agent', key = 'a', text = 'Launch a server agent' },
  { id = 'attention_next', key = 'A', text = 'Jump to the next agent that needs you (bell, notification, ask)' },
  { id = 'sessions', key = 'e', text = 'Sessions: status, export/import, saved sessions' },
  { id = 'find', key = '/', text = "Find in the pane's history" },
  { id = 'prompt_prev', key = '{', text = 'Jump to the previous shell prompt (OSC 133 marks)' },
  { id = 'prompt_next', key = '}', text = 'Jump to the next shell prompt (OSC 133 marks)' },
  { id = 'clear_history', key = 'C', text = "Clear the pane's scrollback (needs control)" },
  { id = 'terminal', key = 't', text = 'New server terminal' },
  { id = 'split_right', key = '%', text = 'Split right with a new terminal' },
  { id = 'split_down', key = '"', text = 'Split down with a new terminal' },
  { id = 'browser', key = 'U', text = 'Browser pane: open an address beside this pane' },
  { id = 'control', key = 'c', text = 'Take input control' },
  { id = 'takeover', key = '!', text = 'Explicitly take over control' },
  { id = 'view_only', key = 'v', text = 'Read-only: give control back' },
  { id = 'retry', key = 'u', text = 'Retry an uncertain terminal command' },
  { id = 'zoom', key = 'z', text = 'Zoom the focused pane' },
  { id = 'balance', key = '=', text = 'Balance the panes' },
  { id = 'follow', key = 'F', text = 'Read along: open a #follow link, a shared session live (read-only)' },
  { id = 'close_tab', key = 'x', text = 'Close the tab reference (the terminal keeps running)' },
  { id = 'pane_next', key = 'n', text = 'Next pane' },
  { id = 'pane_prev', key = 'p', text = 'Previous pane' },
  { id = 'tab_prev', key = '[', text = 'Previous tab' },
  { id = 'tab_next', key = ']', text = 'Next tab' },
  { id = 'focus_left', key = 'h', text = 'Focus the pane to the left' },
  { id = 'focus_down', key = 'j', text = 'Focus the pane below' },
  { id = 'focus_up', key = 'k', text = 'Focus the pane above' },
  { id = 'focus_right', key = 'l', text = 'Focus the pane to the right' },
  { id = 'workspace_next', key = 'w', text = 'Next workspace' },
  { id = 'sidebar', key = 'b', text = 'Workspace sidebar: branch, dirty, ports, notifications per workspace' },
  { id = 'tabs', key = 'B', text = 'Workspace tabs: one line across the top, a click selects' },
  { id = 'workspace_new', key = 'W', text = 'New workspace' },
  { id = 'surface_next', key = 's', text = 'Next surface' },
  { id = 'surface_new', key = 'S', text = 'New surface' },
  { id = 'refresh', key = 'r', text = 'Refresh and reconnect' },
  { id = 'help', key = '?', text = 'Help' },
  { id = 'detach', key = 'q', text = 'Detach (server terminals keep running)' },
  { id = 'copy_mode', key = 'y', text = "Copy mode: select the pane's history and yank it" },
  { id = 'paste_buffer', key = 'P', text = 'Paste the last yank into the pane' },
  { id = 'rename_tab', key = ',', text = 'Rename the focused tab' },
  { id = 'rename_surface', key = '.', text = 'Rename the surface' },
  { id = 'rename_workspace', key = '$', text = 'Rename the workspace' },
  { id = 'remove_surface', key = '&', text = 'Remove the surface (asks first)' },
  { id = 'remove_workspace', text = 'Remove the workspace (asks first)' },
  { id = 'swap_next', key = 'o', text = 'Swap the pane with the next one' },
  { id = 'swap_prev', key = 'O', text = 'Swap the pane with the previous one' },
  { id = 'resize_left', key = '<', text = 'Move the divider left (resize)' },
  { id = 'resize_right', key = '>', text = 'Move the divider right (resize)' },
  { id = 'resize_up', key = '-', text = 'Move the divider up (resize)' },
  { id = 'resize_down', key = '+', text = 'Move the divider down (resize)' },
  { id = 'kill_pane', key = 'X', text = "Kill the pane's terminal or browser session (asks first)" },
  { id = 'detach_pane', key = 'D', text = 'Detach this pane only (others keep streaming); again reattaches' },
  { id = 'runs', key = 'R', text = 'Runs: code-mode programs running on the server, their output, cancel' },
  { id = 'trace', key = 'Y', text = 'Trace: the tool calls agents and programs made, with what went in and out' },
  { id = 'saved_tools', key = 'L', text = 'Saved tools: private and shared, revisions and their diff, ask to publish' },
  { id = 'reload_config', text = 'Reload config (keybindings)' },
}
M.BY_ID = {}
for _, a in ipairs(M.ACTIONS) do M.BY_ID[a.id] = a end
M.RESERVED = { [':'] = 'opens the palette' }

-- the text painted for server- or file-sourced strings: one line, no control
-- bytes (C0, DEL, C1 as UTF-8)
function M.clean(s)
  return (tostring(s or ''):gsub('[%z\1-\31\127]', '?'):gsub('\xC2[\x80-\x9F]', '?'))
end

-- defaults() -> {key = action id}
function M.defaults()
  local out = {}
  for _, a in ipairs(M.ACTIONS) do if a.key then out[a.key] = a.id end end
  return out
end

-- apply(map, overrides) -> map, problems. overrides is the decoded keys file.
function M.apply(map, overrides)
  local out, problems = {}, {}
  for k, v in pairs(map) do out[k] = v end
  if type(overrides) ~= 'table' then return out, { 'the keys file must be a JSON object' } end
  local keys = {}
  for k in pairs(overrides) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local id = overrides[key]
    if type(key) ~= 'string' or #key ~= 1 or not key:match('^[%g]$') then
      problems[#problems + 1] = 'key "' .. M.clean(key):sub(1, 20) .. '" is not one printable character'
    elseif M.RESERVED[key] then
      problems[#problems + 1] = 'key "' .. key .. '" is reserved (' .. M.RESERVED[key] .. ')'
    elseif id == 'none' then
      out[key] = nil
    elseif type(id) ~= 'string' or not M.BY_ID[id] then
      problems[#problems + 1] = 'key "' .. key .. '": unknown action "' .. M.clean(id):sub(1, 40) .. '"'
    else
      -- the action moves: its old key no longer runs it
      for k, v in pairs(out) do if v == id and k ~= key then out[k] = nil end end
      out[key] = id
    end
  end
  return out, problems
end

function M.keys_path()
  local home = os.getenv('BOGGART_HOME')
  if not home or home == '' then home = (os.getenv('HOME') or '.') .. '/.boggart' end
  return home .. '/bmux/keys.json'
end

-- load(path, previous) -> map, problems, stamp. A missing file is the
-- defaults; a file that does not parse keeps `previous` (or the defaults).
function M.load(path, previous)
  path = path or M.keys_path()
  local f = io.open(path, 'rb')
  if not f then return M.defaults(), {}, 'none' end
  local text = f:read('a') or ''; f:close()
  local stamp = text
  if #text > 64 * 1024 then return previous or M.defaults(), { 'the keys file is over 64 KB' }, stamp end
  local ok, decoded = pcall(require('json').decode, text)
  if not ok or type(decoded) ~= 'table' then
    return previous or M.defaults(), { 'the keys file does not parse: ' .. M.clean(tostring(decoded)):sub(1, 120) }, stamp
  end
  local map, problems = M.apply(M.defaults(), decoded)
  return map, problems, stamp
end

-- load_all(path, previous, keyfile_path) -> map, problems, stamp: keys.json,
-- then the bmux table of the keybindings overlay file (lua/keyfile.lua,
-- docs/keybindings.md) on top. The stamp covers both, so an edit to either
-- is picked up by the same reload-on-change check.
function M.load_all(path, previous, keyfile_path)
  local map, problems, stamp = M.load(path, previous)
  local kf = require('keyfile')
  local spec, kproblems, kstamp = kf.load(keyfile_path)
  local over = kf.bmux_overrides(spec)
  if next(over) then
    local p2
    map, p2 = M.apply(map, over)
    for _, p in ipairs(p2) do kproblems[#kproblems + 1] = 'keybindings.lua: ' .. p end
  end
  for _, p in ipairs(kproblems) do problems[#problems + 1] = p end
  return map, problems, stamp .. '\0' .. kstamp
end

-- key_of(map, id) -> the key bound to an action, or nil
function M.key_of(map, id)
  local best
  for k, v in pairs(map) do if v == id and (not best or k < best) then best = k end end
  return best
end

-- match(text, query) -> score | nil: case-insensitive subsequence; earlier
-- and tighter matches score higher
function M.match(text, query)
  if query == nil or query == '' then return 0 end
  local t, q = text:lower(), query:lower()
  local pos, score, last = 1, 0, 0
  for i = 1, #q do
    local c = q:sub(i, i)
    local at = t:find(c, pos, true)
    if not at then return nil end
    score = score - (at - last - 1) - (i == 1 and at or 0) * 0.1
    last, pos = at, at + 1
  end
  return score
end

-- filter(items, query) -> items ordered by score ({label, key?, ...})
function M.filter(items, query)
  local out = {}
  for i, it in ipairs(items) do
    local s = M.match(it.label .. ' ' .. (it.key or ''), query)
    if s then out[#out + 1] = { item = it, score = s, i = i } end
  end
  table.sort(out, function(a, b) if a.score ~= b.score then return a.score > b.score end return a.i < b.i end)
  local r = {}
  for _, o in ipairs(out) do r[#r + 1] = o.item end
  return r
end

-- ---- the overlay ------------------------------------------------------------------
local Palette = {}; Palette.__index = Palette

-- new(title, items, on_close) -> overlay. items = {{label, key?, run}}
function M.new(title, items, on_close)
  return setmetatable({ mode = true, title = title, items = items, query = '', index = 1,
    on_close = on_close }, Palette)
end
function Palette:shown() return M.filter(self.items, self.query) end
function Palette:close() self.mode = nil; if self.on_close then self.on_close() end end
function Palette:input(e)
  if e.type ~= 'key' then return end
  local shown = self:shown()
  if e.key == 'esc' or (e.key == 'ctrl' and e.char == 'c') then self:close(); return end
  if e.key == 'enter' then
    local it = shown[self.index]
    self:close()
    if it and it.run then it.run() end
    return
  end
  if e.key == 'up' or (e.key == 'ctrl' and e.char == 'p') then self.index = math.max(1, self.index - 1); return end
  if e.key == 'down' or (e.key == 'ctrl' and e.char == 'n') then self.index = math.min(math.max(1, #shown), self.index + 1); return end
  if e.key == 'backspace' then
    self.query = self.query:gsub('[%z\1-\127\194-\244][\128-\191]*$', ''); self.index = 1; return
  end
  if e.key == 'char' and e.char and #self.query + #e.char <= 80 and not e.char:find('[%z\1-\31\127]') then
    self.query = self.query .. e.char; self.index = 1
  end
end
function Palette:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  local function put(x, y, text, width, fg, bg, attrs)
    if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or 'e1e1e6', bg, attrs) end
  end
  put(0, 0, ' Bmux | ' .. M.clean(self.title), w, '93ddfa', nil, { bold = true })
  put(0, 1, ': ' .. M.clean(self.query) .. '_', w, 'ffd43b')
  local shown = self:shown()
  if #shown == 0 then put(2, 3, 'No match', w - 2, '6b6b72') end
  local rows = math.max(1, h - 4)
  local first = math.max(1, self.index - rows + 1)
  for i = first, math.min(#shown, first + rows - 1) do
    local it = shown[i]
    local y = 2 + i - first
    local sel = i == self.index
    local key = it.key and ('[' .. M.clean(it.key) .. '] ') or '    '
    put(0, y, (sel and '> ' or '  ') .. key .. M.clean(it.label), w, sel and 'ffffff' or 'c8c8d0', sel and '2a3b4c' or nil)
  end
  put(0, h - 1, 'type to filter | Up/Down select | Enter runs | Escape closes', w, '6b6b72')
end

-- ---- one-line prompt and yes/no confirmation (BMUX-323) -----------------------
-- Rename asks for a title; remove and kill ask before they act. Both are
-- overlays like the palette: input goes to them until they close.
local Prompt = {}; Prompt.__index = Prompt

-- prompt(title, initial, submit, on_close) -> overlay. submit(text) runs on
-- Enter with a non-empty line; Escape runs nothing.
function M.prompt(title, initial, submit, on_close)
  return setmetatable({ mode = true, title = title, text = initial or '', submit = submit, on_close = on_close }, Prompt)
end
-- confirm(question, yes, on_close) -> overlay: y runs yes, anything else cancels
function M.confirm(question, yes, on_close)
  return setmetatable({ mode = true, title = question, confirm = true, submit = yes, on_close = on_close }, Prompt)
end
function Prompt:close() self.mode = nil; if self.on_close then self.on_close() end end
function Prompt:input(e)
  if e.type ~= 'key' then return end
  if self.confirm then
    local yes = e.char == 'y' or e.char == 'Y'
    self:close()
    if yes then self.submit() end
    return
  end
  if e.key == 'esc' or (e.key == 'ctrl' and e.char == 'c') then self:close(); return end
  if e.key == 'enter' then
    local text = self.text
    if text == '' then return end
    self:close(); self.submit(text); return
  end
  if e.key == 'backspace' then self.text = self.text:gsub('[%z\1-\127\194-\244][\128-\191]*$', ''); return end
  if e.key == 'char' and e.char and #self.text + #e.char <= 256 and not e.char:find('[%z\1-\31\127]') then
    self.text = self.text .. e.char
  end
end
function Prompt:draw(tc, w, h)
  tc.clear()
  if w < 1 or h < 1 then return end
  local function put(y, text, fg, attrs) tc.puts(0, y, sys.cell_take(text, w), fg, nil, attrs) end
  put(0, ' Bmux | ' .. M.clean(self.title), '93ddfa', { bold = true })
  if self.confirm then put(2, 'y confirms; any other key cancels', 'ffd43b')
  else
    put(2, '> ' .. M.clean(self.text) .. '_', 'ffd43b')
    if h > 4 then put(h - 1, 'Enter saves | Escape cancels', '6b6b72') end
  end
end

return M
