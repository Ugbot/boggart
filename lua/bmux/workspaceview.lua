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
--   M.model(snapshot, meta[, agent]) -> { rows = { row... }, selected = index? }
--     meta(terminal_id) -> { cwd=, git=state|false|nil, ports={n...}, pr=? } | nil
--       pr: the pull request of the thread working in that checkout
--       (M.thread_pr over GET /threads, a bmux.threadview pr_of table)
--     agent(agent_id) -> a Fleet record (bmux.fleetsnapshot) | nil
--   row = { id=, index=, title=, selected=, panes=, terminals=, cwd=,
--           branch=?, detached=, dirty=, files=, ahead=, behind=, added=,
--           removed=, ports={n...}, pr=?, attention=n, note=text? }
--
-- An agent view counts as the terminal its Fleet record runs in, so its cwd,
-- branch and ports show like a plain pane's. attention is how many of the
-- workspace's agents need you; note is the last OS notification one of them
-- posted (one that needs you wins), which is what tells two busy workspaces
-- apart at a glance.
--
-- Status is a glyph AND a word or number, never colour alone, so the text
-- survives a monochrome terminal and copy/paste.
local M = {}

M.GLYPH = { selected = '▸', branch = '⎇', dirty = '●', ahead = '↑', behind = '↓', ports = '⇄',
            attention = '!', note = '✉' }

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

-- the terminal a layout view shows: its own, or for an agent view the one
-- its Fleet record runs in (nil while the record is unknown)
local function terminal_of(v, agent)
  if v.kind == 'terminal' then return v.terminal_id end
  if v.kind == 'agent' and agent then
    local rec = agent(v.agent_id)
    return type(rec) == 'table' and rec.terminal_id or nil
  end
end

local function active_terminal(leaf, agent)
  for _, v in ipairs(leaf.views or {}) do
    if v.id == leaf.active_view_id then
      local t = terminal_of(v, agent); if t then return t end
    end
  end
  for _, v in ipairs(leaf.views or {}) do
    local t = terminal_of(v, agent); if t then return t end
  end
end

local function note_text(n)
  if type(n) ~= 'table' then return nil end
  local title, body = clean(n.title), clean(n.body)
  local text = title ~= '' and body ~= '' and (title .. ': ' .. body) or (title ~= '' and title or body)
  return text ~= '' and text or nil
end

function M.model(snapshot, meta, agent)
  meta = meta or function() return nil end
  local model = { rows = {} }
  if type(snapshot) ~= 'table' then return model end
  for i, ws in ipairs(snapshot.workspaces or {}) do
    local row = { id = ws.id, index = i, title = clean(ws.title), selected = ws.id == snapshot.selected_workspace_id,
                  panes = 0, terminals = 0, ports = {}, attention = 0 }
    local urgent_note
    -- the pane the user looks at speaks for the workspace: its surface's
    -- focused pane, else the first terminal anywhere in it
    local lead, first
    local ports = {}
    for _, surface in ipairs(ws.surfaces or {}) do
      for _, leaf in ipairs(leaves(surface.tree, {})) do
        row.panes = row.panes + 1
        for _, v in ipairs(leaf.views or {}) do
          local t = terminal_of(v, agent)
          if t then
            row.terminals = row.terminals + 1
            local m = meta(t)
            for _, p in ipairs(m and m.ports or {}) do ports[p] = true end
          end
          local rec = v.kind == 'agent' and agent and agent(v.agent_id)
          if type(rec) == 'table' then
            local text = note_text(rec.notification)
            if rec.attention == true then
              row.attention = row.attention + 1
              urgent_note = urgent_note or text
            end
            row.note = row.note or text
          end
        end
        local t = active_terminal(leaf, agent)
        if t then
          first = first or t
          if surface.id == ws.selected_surface_id and leaf.id == surface.focused_pane_id then lead = t end
        end
      end
    end
    row.note = urgent_note or row.note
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
      if type(m.pr) == 'table' and math.type(m.pr.number) == 'integer' then row.pr = m.pr end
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

-- thread_pr(threads, cwd, branch) -> the pull request shown for a pane in
-- cwd on branch: that of the thread whose worktree holds cwd (the deepest,
-- when worktrees nest), only while the checkout is still on the thread's
-- branch, since a pane that switched away is no longer that PR's work.
-- threads are bmux.threadview rows ({cwd=, branch=, pr=}).
function M.thread_pr(threads, cwd, branch)
  if type(cwd) ~= 'string' or cwd == '' then return nil end
  local best, depth
  for _, t in ipairs(type(threads) == 'table' and threads or {}) do
    local root = type(t) == 'table' and type(t.cwd) == 'string' and t.cwd:gsub('/+$', '') or nil
    if root and root ~= '' and t.pr and (cwd == root or cwd:sub(1, #root + 1) == root .. '/')
      and (not branch or not t.branch or t.branch == '' or t.branch == branch)
      and (not depth or #root > depth) then
      best, depth = t.pr, #root
    end
  end
  return best
end

-- the pull request line: "PR #7 ok", "PR #7 x2" (two checks failing),
-- "PR #7 merged": bmux.threadview's badge, so the thread list and the
-- sidebar say the same thing about one PR
function M.pr_text(row)
  if not row.pr then return nil end
  return 'PR ' .. require('bmux.threadview').pr_badge(row.pr)
end

function M.ports_text(row)
  if #row.ports == 0 then return nil end
  local p = {}
  for _, n in ipairs(row.ports) do p[#p + 1] = ':' .. n end
  return M.GLYPH.ports .. ' ' .. table.concat(p, ' ')
end

-- the attention line: "! 2 need you: Build done" or "✉ Build done"
function M.note_text(row)
  local n = row.attention or 0
  if n > 0 then
    return M.GLYPH.attention .. ' ' .. n .. (n == 1 and ' needs you' or ' need you') .. (row.note and (': ' .. row.note) or '')
  end
  if row.note then return M.GLYPH.note .. ' ' .. row.note end
end

-- lines(model, width[, opts]) -> { {text=, row=index, kind='title'|'note'|'git'|'pr'|'cwd'|'ports', selected=} }
-- The vertical sidebar: a title line per workspace, then its branch, pull
-- request, path and ports indented under it. opts.home overrides $HOME (tests).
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
    local n = M.note_text(row)
    if n then add('   ' .. n, row, 'note') end
    local g = M.git_text(row)
    if g then add('   ' .. g, row, 'git') end
    local pr = M.pr_text(row)
    if pr then add('   ' .. pr, row, 'pr') end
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

-- tabs(model, width) -> line, spans: one line, "▸1 Build ⎇main● !2  2 Docs";
-- each tab keeps its number and as much title as fits, the selected one is
-- never dropped. spans[i] = {row=, from=, to=} are the display cells (0-based,
-- to exclusive) tab i covers in the line, for a click.
function M.tabs(model, width)
  if width <= 0 then return '', {} end
  local items = {}
  for _, row in ipairs(model.rows) do
    local t = (row.selected and M.GLYPH.selected or ' ') .. row.index .. ' ' .. row.title
    if row.branch then t = t .. ' ' .. M.GLYPH.branch .. clean(row.branch) .. (row.dirty and M.GLYPH.dirty or '') end
    if (row.attention or 0) > 0 then t = t .. ' ' .. M.GLYPH.attention .. row.attention end
    items[#items + 1] = { text = t, row = row.index }
  end
  local first = 1
  local function joined(from)
    local parts = {}
    for i = from, #items do parts[#parts + 1] = items[i].text end
    return table.concat(parts, '  ')
  end
  -- too wide: start at the selected tab so it stays visible
  if dw(joined(1)) > width and model.selected then first = model.selected end
  local line = take(joined(first), width)
  local spans, x, limit = {}, 0, dw(line)
  for i = first, #items do
    if x >= limit then break end
    local w = dw(items[i].text)
    spans[#spans + 1] = { row = items[i].row, from = x, to = math.min(x + w, limit) }
    x = x + w + 2
  end
  return line, spans
end

-- which workspace a tabs cell belongs to (x is 0-based), nil between tabs
function M.tab_at(spans, x)
  for _, s in ipairs(spans or {}) do if x >= s.from and x < s.to then return s.row end end
end

-- which workspace a sidebar line belongs to (a click on line y, 1-based)
function M.row_at(lines, y)
  local l = lines[y]
  return l and l.row
end

return M
