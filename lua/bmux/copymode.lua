-- Copy mode for the native Bmux cTUI (BMUX-323).
--
-- Ctrl-B y (tmux: Ctrl-B [) puts a cursor on the focused pane's replicated
-- history and screen. Keys move it, v / V start a character or line
-- selection, y or Enter yanks it and Escape / q leave. The yank goes to the
-- outer terminal's clipboard (OSC 52) and to the cTUI's own paste buffer, which
-- Ctrl-B P types into the focused pane. Nothing here asks the server: the rows
-- are the ones bmux.scrollfind numbers (history then screen, oldest first).
local Find = require 'bmux.scrollfind'
local M = {}

local function clamp(n, lo, hi) return math.max(lo, math.min(hi, n)) end

-- width of a row in cells (the last cell index)
local function row_cells(row) return type(row) == 'table' and type(row.cells) == 'table' and #row.cells or 0 end

-- start(snapshot, offset, rows) -> state. The cursor starts on the terminal
-- cursor when the pane is live, else on the top row in view.
function M.start(snapshot, offset, rows)
  local lines, count = Find.lines(snapshot)
  local line, col
  offset = offset or 0
  if offset == 0 and snapshot.state and snapshot.state.row then
    line, col = count + snapshot.state.row, snapshot.state.col or 1
  else
    line, col = Find.top_line(snapshot, offset), 1
  end
  line = clamp(line, 1, math.max(1, #lines))
  return { line = line, col = clamp(col, 1, math.max(1, row_cells(lines[line]))), rows = math.max(1, rows or 1) }
end

-- the last non-blank cell of a row, so $ lands on text, not padding
local function last_text(row)
  local text, starts = Find.row_text(row)
  local trimmed = text:gsub('%s+$', '')
  local last = 1
  for i, s in ipairs(starts) do if s <= #trimmed then last = i end end
  return last
end

-- key(state, snapshot, event) -> 'yank' | 'exit' | nil. Moves the cursor and
-- the selection; the caller yanks on 'yank'.
function M.key(state, snapshot, e)
  local lines = Find.lines(snapshot)
  local n = math.max(1, #lines)
  local k, c = e.key, e.char
  local function width() return math.max(1, row_cells(lines[state.line])) end
  local half = math.max(1, state.rows // 2)
  if k == 'esc' or c == 'q' or (k == 'ctrl' and c == 'c') then return 'exit' end
  if k == 'enter' or c == 'y' then return 'yank' end
  if k == 'up' or c == 'k' then state.line = state.line - 1
  elseif k == 'down' or c == 'j' then state.line = state.line + 1
  elseif k == 'left' or c == 'h' then state.col = state.col - 1
  elseif k == 'right' or c == 'l' then state.col = state.col + 1
  elseif c == '0' or k == 'home' then state.col = 1
  elseif c == '$' or k == 'end' then state.col = last_text(lines[state.line])
  elseif c == 'g' then state.line, state.col = 1, 1
  elseif c == 'G' then state.line = n
  elseif k == 'pageup' or (k == 'ctrl' and c == 'u') then state.line = state.line - half
  elseif k == 'pagedown' or (k == 'ctrl' and c == 'd') then state.line = state.line + half
  elseif c == 'v' or c == 'V' then
    local mode = c == 'V' and 'line' or 'char'
    if state.anchor and state.mode == mode then state.anchor = nil
    else state.anchor = state.anchor or { line = state.line, col = state.col }; state.mode = mode end
  end
  state.line = clamp(state.line, 1, n)
  state.col = clamp(state.col, 1, width())
  return nil
end

-- range(state) -> first {line,col}, last {line,col}, mode | nil
function M.range(state)
  local a = state.anchor
  if not a then return nil end
  local b = { line = state.line, col = state.col }
  if b.line < a.line or (b.line == a.line and b.col < a.col) then a, b = b, a end
  return a, b, state.mode
end

-- selected(state, line, col) -> true when that cell is in the selection
function M.selected(state, line, col)
  local a, b, mode = M.range(state)
  if not a or line < a.line or line > b.line then return false end
  if mode == 'line' then return true end
  if line == a.line and col < a.col then return false end
  if line == b.line and col > b.col then return false end
  return true
end

-- the text of cells first..last of a row (last nil: to the end)
local function cells_text(row, first, last)
  local parts = {}
  local cells = type(row) == 'table' and row.cells or {}
  for i = first, math.min(last or #cells, #cells) do
    local cell = cells[i]
    if type(cell) == 'table' and cell.width ~= 0 then
      parts[#parts + 1] = (type(cell.text) == 'string' and cell.text ~= '') and cell.text or ' '
    end
  end
  return table.concat(parts)
end

-- text(state, snapshot) -> the selection as text (the cursor's line when
-- nothing is selected), trailing blanks dropped from every line
function M.text(state, snapshot)
  local lines = Find.lines(snapshot)
  local a, b, mode = M.range(state)
  if not a then a, b, mode = { line = state.line, col = 1 }, { line = state.line }, 'line' end
  local out = {}
  for line = a.line, b.line do
    local row = lines[line]
    local first = (mode == 'char' and line == a.line) and a.col or 1
    local last = (mode == 'char' and line == b.line) and b.col or nil
    out[#out + 1] = (cells_text(row, first, last):gsub('%s+$', ''))
  end
  return table.concat(out, '\n')
end

-- offset(state, snapshot, current) -> the scroll offset (rows back from the
-- live screen) that keeps the cursor in a pane of state.rows rows
function M.offset(state, snapshot, current)
  local _, count = Find.lines(snapshot)
  local top = count + 1 - (current or 0)
  if state.line < top then top = state.line
  elseif state.line > top + state.rows - 1 then top = state.line - state.rows + 1 end
  return clamp(count + 1 - top, 0, count)
end

return M
