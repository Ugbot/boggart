-- bmux/workspaceview.lua -- the workspace sidebar: one view model, renderers
-- that only draw it (BMUX-43), the tracker_view pattern.
--
-- A sidebar shown by the cTUI and another by the studio drift as soon as each
-- computes its own rows: a branch one forgets, a port the other sorts
-- differently. So the rows are computed once here, from the layout snapshot
-- and what is known about each terminal (its cwd, git state, listening
-- ports), and every surface draws M.model's output. M.lines is the vertical
-- sidebar and M.tabs the one-line horizontal variant; both fit any width
-- they are given (every line's display width <= width), which the tests
-- check over a range of widths.
--
--   M.model(snapshot, meta) -> { rows = { row... }, selected = index? }
--     meta(terminal_id) -> { cwd=, git=state|false|nil, ports={n...} } | nil
--   row = { id=, index=, title=, selected=, panes=, terminals=, cwd=,
--           branch=?, detached=, dirty=, files=, ahead=, behind=, added=,
--           removed=, ports={n...} }
--
-- Status is a glyph AND a word or number, never colour alone, so the text
-- survives a monochrome terminal and copy/paste.
local M = {}

M.GLYPH = { selected = '▸', branch = '⎇', dirty = '●', ahead = '↑', behind = '↓', ports = '⇄' }

local function dw(s) return (sys and sys.width and sys.width(s)) or #s end
local function take(s, w)
  if w <= 0 then return '' end
  if dw(s) <= w then return s end
  if sys and sys.cell_take then return (sys.cell_take(s, w)) end
  return s:sub(1, w)
end
-- the END of a path is what tells two checkouts apart; cut from the left
local function take_tail(s, w)
  if w <= 0 then return '' end
  if dw(s) <= w then return s end
  if w == 1 then return '…' end
  local chars = {}
  for _, c in utf8.codes(s) do chars[#chars + 1] = utf8.char(c) end
  local out, used = {}, 1
  for i = #chars, 1, -1 do
    local cw = dw(chars[i])
    if used + cw > w then break end
    table.insert(out, 1, chars[i]); used = used + cw
  end
  return '…' .. table.concat(out)
end
M.take, M.take_tail, M.display_width = take, take_tail, dw

-- one line, no control bytes: titles and paths come from the server and git
local function clean(s)
  return (tostring(s or ''):gsub('[%z\1-\31\127]', '?'):gsub('\xC2[\x80-\x9F]', '?'))
end

local function leaves(node, out)
  if type(node) ~= 'table' then return out end
  if node.type == 'leaf' then out[#out + 1] = node
  else leaves(node.a, out); leaves(node.b, out) end
  return out
end

local function active_terminal(leaf)
  for _, v in ipairs(leaf.views or {}) do
    if v.id == leaf.active_view_id and v.kind == 'terminal' then return v.terminal_id end
  end
  for _, v in ipairs(leaf.views or {}) do if v.kind == 'terminal' then return v.terminal_id end end
end

function M.model(snapshot, meta)
  meta = meta or function() return nil end
  local model = { rows = {} }
  if type(snapshot) ~= 'table' then return model end
  for i, ws in ipairs(snapshot.workspaces or {}) do
    local row = { id = ws.id, index = i, title = clean(ws.title), selected = ws.id == snapshot.selected_workspace_id,
                  panes = 0, terminals = 0, ports = {} }
    -- the pane the user looks at speaks for the workspace: its surface's
    -- focused pane, else the first terminal anywhere in it
    local lead, first
    local ports = {}
    for _, surface in ipairs(ws.surfaces or {}) do
      for _, leaf in ipairs(leaves(surface.tree, {})) do
        row.panes = row.panes + 1
        for _, v in ipairs(leaf.views or {}) do
          if v.kind == 'terminal' then
            row.terminals = row.terminals + 1
            local m = meta(v.terminal_id)
            for _, p in ipairs(m and m.ports or {}) do ports[p] = true end
          end
        end
        local t = active_terminal(leaf)
        if t then
          first = first or t
          if surface.id == ws.selected_surface_id and leaf.id == surface.focused_pane_id then lead = t end
        end
      end
    end
    for p in pairs(ports) do row.ports[#row.ports + 1] = p end
    table.sort(row.ports)
    local m = meta(lead or first)
    if m then
      row.cwd = m.cwd
      local g = m.git
      if type(g) == 'table' then
        row.branch, row.detached = g.branch, g.detached == true
        if row.detached and g.head then row.branch = g.head:sub(1, 8) end
        row.dirty, row.files = g.dirty == true, g.files or 0
        row.ahead, row.behind = g.ahead or 0, g.behind or 0
        row.added, row.removed = g.added or 0, g.removed or 0
      end
    end
    if row.selected then model.selected = i end
    model.rows[#model.rows + 1] = row
  end
  return model
end

-- home shortened to ~, so the part that differs is what is shown
function M.short_path(p, home)
  if not p then return nil end
  home = home or os.getenv('HOME')
  if home and home ~= '' and home ~= '/' then
    if p == home then return '~' end
    if p:sub(1, #home + 1) == home .. '/' then return '~' .. p:sub(#home + 1) end
  end
  return p
end

-- the git summary: "⎇ main ● 3 ↑1 ↓2 +12 -3"
function M.git_text(row)
  if not row.branch then return nil end
  local parts = { M.GLYPH.branch .. ' ' .. clean(row.branch) .. (row.detached and ' (detached)' or '') }
  if row.dirty then parts[#parts + 1] = M.GLYPH.dirty .. ' ' .. row.files end
  if (row.ahead or 0) > 0 then parts[#parts + 1] = M.GLYPH.ahead .. row.ahead end
  if (row.behind or 0) > 0 then parts[#parts + 1] = M.GLYPH.behind .. row.behind end
  if (row.added or 0) > 0 or (row.removed or 0) > 0 then parts[#parts + 1] = '+' .. row.added .. ' -' .. row.removed end
  return table.concat(parts, ' ')
end

function M.ports_text(row)
  if #row.ports == 0 then return nil end
  local p = {}
  for _, n in ipairs(row.ports) do p[#p + 1] = ':' .. n end
  return M.GLYPH.ports .. ' ' .. table.concat(p, ' ')
end

-- lines(model, width[, opts]) -> { {text=, row=index, kind='title'|'git'|'cwd'|'ports', selected=} }
-- The vertical sidebar: a title line per workspace, then its branch, path
-- and ports indented under it. opts.home overrides $HOME (tests).
function M.lines(model, width, opts)
  opts = opts or {}
  local out = {}
  if width <= 0 then return out end
  local function add(text, row, kind)
    out[#out + 1] = { text = take(text, width), row = row.index, kind = kind,
                      selected = row.selected }
  end
  for _, row in ipairs(model.rows) do
    add((row.selected and M.GLYPH.selected or ' ') .. ' ' .. row.index .. ' ' .. row.title, row, 'title')
    local g = M.git_text(row)
    if g then add('   ' .. g, row, 'git') end
    if row.cwd then
      local p = M.short_path(row.cwd, opts.home)
      if dw(p) + 3 <= width then add('   ' .. p, row, 'cwd')
      else
        local indent = width > 6 and '   ' or ''
        out[#out + 1] = { text = indent .. take_tail(p, width - #indent), row = row.index, kind = 'cwd', selected = row.selected }
      end
    end
    local p = M.ports_text(row)
    if p then add('   ' .. p, row, 'ports') end
  end
  if #out == 0 then out[1] = { text = take('No workspaces: Ctrl-B W', width), kind = 'empty' } end
  return out
end

-- tabs(model, width) -> one line: "▸1 Build ⎇main●  2 Docs"; each tab keeps
-- its number and as much title as fits, the selected one is never dropped
function M.tabs(model, width)
  if width <= 0 then return '' end
  local items = {}
  for _, row in ipairs(model.rows) do
    local t = (row.selected and M.GLYPH.selected or ' ') .. row.index .. ' ' .. row.title
    if row.branch then t = t .. ' ' .. M.GLYPH.branch .. clean(row.branch) .. (row.dirty and M.GLYPH.dirty or '') end
    items[#items + 1] = t
  end
  local line = table.concat(items, '  ')
  if dw(line) <= width or not model.selected then return take(line, width) end
  -- too wide: start at the selected tab so it stays visible
  local from = {}
  for i = model.selected, #items do from[#from + 1] = items[i] end
  return take(table.concat(from, '  '), width)
end

-- which workspace a sidebar line belongs to (a click on line y, 1-based)
function M.row_at(lines, y)
  local l = lines[y]
  return l and l.row
end

return M
