-- Find in a pane's scrollback for the native Bmux cTUI (BMUX-27, find half).
--
-- Searches the replicated history the client already holds (the attached
-- tail plus the visible screen) and nothing else: no request, no server
-- state. Lines are numbered oldest first across history then screen, the
-- order canvas.lua paints them. Matching is plain text and case-insensitive
-- for ASCII; a match never spans two rows.
local M = {}

-- every row of a snapshot, oldest first: history rows then the screen
function M.lines(snapshot)
  local out = {}
  if type(snapshot) ~= 'table' then return out end
  local history = snapshot.scrollback and snapshot.scrollback.rows or {}
  for _, row in ipairs(history) do out[#out + 1] = row end
  for _, row in ipairs(snapshot.screen or {}) do out[#out + 1] = row end
  return out, #history
end

-- a row's text and, per cell index, the byte where that cell's text starts
function M.row_text(row)
  local parts, starts, at = {}, {}, 1
  for i, c in ipairs(type(row) == 'table' and row.cells or {}) do
    starts[i] = at
    local t = (type(c) == 'table' and type(c.text) == 'string' and c.text ~= '') and c.text or ' '
    if type(c) == 'table' and c.width == 0 then t = '' end
    parts[#parts + 1] = t; at = at + #t
  end
  return table.concat(parts), starts
end

local function cell_of(starts, byte)
  local found = 1
  for i, s in ipairs(starts) do if s <= byte then found = i else break end end
  return found
end

-- search(snapshot, needle, from, direction) -> {line, first, last} | nil
-- direction -1 walks to older lines (up), +1 to newer; from is the line the
-- previous match was on (nil: start past the newest line going up, before
-- the oldest going down). Wraps around once.
function M.search(snapshot, needle, from, direction)
  if type(needle) ~= 'string' or needle == '' then return nil end
  direction = direction == 1 and 1 or -1
  local lines = M.lines(snapshot)
  local n = #lines
  if n == 0 then return nil end
  local want = needle:lower()
  local start = from and (from + direction) or (direction == -1 and n or 1)
  for k = 0, n - 1 do
    local line = ((start - 1 + direction * k) % n) + 1
    local text, starts = M.row_text(lines[line])
    local a, b = text:lower():find(want, 1, true)
    if a then return { line = line, first = cell_of(starts, a), last = cell_of(starts, b), text = text } end
  end
  return nil
end

-- revalidate(snapshot, match) -> match | nil (BMUX-289). Output that arrives
-- after a match was found moves rows: a new line pushes the history up, and a
-- full history drops its oldest row, so the line number a match was found on
-- may now hold a different row. The match keeps its row's text; when the row
-- at its line no longer has that text, the nearest row that does (older rows
-- first, since output pushes rows towards the start) is where it went. nil
-- when the row has left the replicated history, so the caller starts over
-- rather than stepping from a row that is not the match.
function M.revalidate(snapshot, match)
  if type(match) ~= 'table' or type(match.text) ~= 'string' then return nil end
  local lines = M.lines(snapshot)
  local function same(i) return lines[i] ~= nil and (M.row_text(lines[i])) == match.text end
  if same(match.line) then return match end
  for k = 1, #lines do
    for _, i in ipairs({ match.line - k, match.line + k }) do
      if same(i) then
        return { line = i, first = match.first, last = match.last, text = match.text }
      end
    end
  end
  return nil
end

-- prompt(snapshot, from, direction) -> {line, text, shown} | nil (BMUX-27, prompt
-- jumps): the next row an OSC 133 prompt mark starts (the replica row's
-- mark == 'prompt'), next to line `from` (exclusive; nil: past the newest
-- going up, before the oldest going down). No wrap: the ends are the ends.
function M.prompt(snapshot, from, direction)
  direction = direction == 1 and 1 or -1
  local lines = M.lines(snapshot)
  local n = #lines
  local at = (from or (direction == -1 and n + 1 or 0)) + direction
  while at >= 1 and at <= n do
    local row = lines[at]
    if type(row) == 'table' and row.mark == 'prompt' then
      local text = M.row_text(row)
      -- text is the row as revalidate compares it; shown drops the padding
      return { line = at, text = text, shown = (text:gsub('%s+$', '')) }
    end
    at = at + direction
  end
  return nil
end

-- top_line(snapshot, offset) -> the line at the top of a pane scrolled
-- `offset` rows back from the live screen (the inverse of offset_for)
function M.top_line(snapshot, offset)
  local _, count = M.lines(snapshot)
  return math.max(1, count + 1 - (offset or 0))
end

-- server-sent row text for the find line: no control bytes reach the terminal
function M.clean(text)
  return (tostring(text or ''):gsub('[%z\1-\31\127]', '?'):sub(1, 400))
end

-- the scroll offset (rows back from the live screen, as tui.lua keeps it)
-- that shows `line` near the top third of a pane `visible` rows high
function M.offset_for(snapshot, line, visible)
  local _, count = M.lines(snapshot)
  local top = math.max(1, line - math.floor((visible or 1) / 3))
  return math.max(0, math.min(count, count + 1 - top))
end

return M
