-- tui/edit.lua -- the cTUI's scratch/file buffer (docs/tui-vim.md phase 5).
--
-- A full-screen modal editor over the same grammar the composer uses
-- (lua/vim.lua through tui/vim.lua's adapter): the buffer is the same
-- {lines, cy, cx, edit_mode} shape, so motions, operators, text objects,
-- visual modes, search, undo and the unnamed register all come for free and
-- behave exactly as they do in the composer. This file adds only what a file
-- needs and a composer does not:
--
--   * insert-mode typing that never sends (Enter is a newline here),
--   * ex meanings for a file: :w [PATH] saves, :q closes (refused while there
--     are unsaved changes, :q! forces), :wq / :x save and close,
--   * loading and saving, keeping the file's line endings and final newline,
--   * a view: a line-number gutter, a status row and a message/ex row.
--
-- Pure state + rendering to styled runs; it does no terminal control, so
-- tests drive it headlessly (tests/tui_edit.lua). tui.lua owns the screen.
local grapheme = require("grapheme")
local tvim = require("tui.vim")

local M = {}

-- Bigger than any prompt draft or diff this is for; a cap keeps a mistaken
-- `/edit` of a log or a binary from pinning the whole thing in memory.
M.MAX_BYTES = 4 * 1024 * 1024
local TAB = 4

local Editor = {}
Editor.__index = Editor

local function split(text)
  local lines = {}
  for ln in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = ln end
  if #lines == 0 then lines[1] = "" end
  return lines
end

local function ulen(s) return utf8.len(s) or #s end

-- Returns the file's text, false when it does not exist, or nil, err.
local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return false end
  local data, err = f:read(M.MAX_BYTES + 1)
  f:close()
  if data == nil and err then return nil, path .. ": " .. tostring(err) end
  data = data or ""
  if #data > M.MAX_BYTES then return nil, path .. ": larger than 4 MiB" end
  if data:find("\0", 1, true) then return nil, path .. ": binary file" end
  -- Every column helper walks UTF-8; a Latin-1 file would corrupt on save.
  if not utf8.len(data) then return nil, path .. ": not UTF-8 text" end
  return data
end

-- Open PATH (nil or "" for a scratch buffer). A missing file opens empty and
-- is created by the first :w. Returns the editor, or nil, err.
function M.open(path)
  local self = setmetatable({
    lines = { "" }, cy = 1, cx = 1, edit_mode = "normal", vim = true,
    path = nil, eol = true, crlf = false, top = 1, left = 0, msg = nil,
  }, Editor)
  if path and path ~= "" then
    self.path = path
    local data, err = read_file(path)
    if data == nil then return nil, err end
    if data then
      local size = #data
      self.crlf = data:find("\r\n", 1, true) ~= nil
      if self.crlf then data = data:gsub("\r\n", "\n") end
      self.eol = data == "" or data:sub(-1) == "\n"
      if data:sub(-1) == "\n" then data = data:sub(1, -2) end
      self.lines = split(data)
      self.msg = string.format('"%s" %dL, %dB', path, size == 0 and 0 or #self.lines, size)
    else
      self.msg = '"' .. path .. '" [New]'
    end
  else
    self.msg = "scratch buffer: :w PATH saves it, :q! drops it"
  end
  self.saved = self:text()
  return self
end

-- The bytes a save would write. An untouched empty buffer is an empty file,
-- not a lone newline.
function Editor:text()
  if #self.lines == 1 and self.lines[1] == "" then return "" end
  local nl = self.crlf and "\r\n" or "\n"
  return table.concat(self.lines, nl) .. (self.eol and nl or "")
end

function Editor:dirty() return self:text() ~= self.saved end

-- Same rule as the composer's (tui/input.lua): normal and visual modes never
-- sit past the last character, insert may sit one past it to append.
function Editor:clamp_caret()
  self.cy = math.max(1, math.min(self.cy, #self.lines))
  local line = self.lines[self.cy] or ""
  local n = ulen(line)
  local em = self.edit_mode
  local tight = em == "normal" or em == "visual" or em == "vline"
  local maxcx = tight and math.max(1, n) or (n + 1)
  self.cx = math.max(1, math.min(self.cx, maxcx))
  self.cx = grapheme.snap_cp(line, self.cx - 1) + 1
end

-- Write to PATH (default: the buffer's own). Saving a scratch buffer, or with
-- no path yet, adopts PATH; writing elsewhere when the buffer has a path is a
-- copy and leaves the buffer's file and modified flag alone, as in vim.
function Editor:save(path)
  if path == "" then path = nil end
  local target = path or self.path
  if not target then self.msg = "E32: No file name"; return false end
  local data = self:text()
  local f, err = io.open(target, "wb")
  if not f then self.msg = "cannot write: " .. tostring(err); return false end
  local ok, werr = f:write(data)
  local cok, cerr = f:close()
  if not ok or not cok then
    self.msg = "write failed: " .. tostring(werr or cerr)
    return false
  end
  if not self.path or target == self.path then
    self.path = target
    self.saved = data
  end
  self.msg = string.format('"%s" %dL, %dB written', target, data == "" and 0 or #self.lines, #data)
  return true
end

-- The ex hook tui/vim.lua's adapter hands every ":" line to before the shared
-- grammar sees it. Returns handled, action ("close" to shut the editor).
-- Unhandled lines (":{N}") fall through to the grammar.
function Editor:ex(line)
  local cmd, arg = line:match("^(%S+)%s*(.-)$")
  if not cmd then return false end
  if cmd == "w" or cmd == "w!" then self:save(arg); return true end
  if cmd == "wq" or cmd == "wq!" or cmd == "x" or cmd == "x!" then
    -- :x writes only when there is something to write; :wq always writes
    local need = cmd:sub(1, 1) == "w" or self:dirty() or arg ~= ""
    if need and not self:save(arg) then return true end
    return true, "close"
  end
  if cmd == "q" then
    if self:dirty() then
      self.msg = "E37: No write since last change (add ! to override)"
      return true
    end
    return true, "close"
  end
  if cmd == "q!" then return true, "close" end
  if cmd == "set" then
    -- vim on/off is the composer's switch; this editor is always modal
    self.msg = "the editor is always modal; :set changes nothing here"
    return true
  end
  if not cmd:match("^%d+$") then
    self.msg = "not an editor command: " .. line
    return true
  end
  return false
end

-- ---- editing outside the grammar --------------------------------------------
-- Through the shared adapter, so columns are graphemes (as the grammar sees
-- them) and the change sits inside the insert session's undo point.
local function adapter(self) return tvim.adapter(self) end

function Editor:insert(text)
  local a = adapter(self)
  local y, x = a:get_cursor()
  local ny, nx = a:insert_at(y, x, text)
  a:set_cursor(ny, nx)
end

function Editor:backspace()
  local a = adapter(self)
  local y, x = a:get_cursor()
  if x > 1 then
    a:delete_range(y, x - 1, y, x); a:set_cursor(y, x - 1)
  elseif y > 1 then
    local px = a:line_len(y - 1) + 1
    a:delete_range(y - 1, px, y, 1); a:set_cursor(y - 1, px)
  end
end

function Editor:delete()
  local a = adapter(self)
  local y, x = a:get_cursor()
  if x <= a:line_len(y) then a:delete_range(y, x, y, x + 1)
  elseif y < a:line_count() then a:delete_range(y, x, y + 1, 1) end
  self:clamp_caret()
end

-- A paste lands as text at the caret in any mode, as one undo step; terminal
-- pastes carry CR line ends that would otherwise show up as stray controls.
function Editor:paste(text)
  text = (text or ""):gsub("\r\n?", "\n")
  if text == "" then return end
  adapter(self):begin_undo()
  self:insert(text)
  self:clamp_caret()
end

local function move(self, dy, dx)
  local a = adapter(self)
  local y, x = a:get_cursor()
  if dy ~= 0 then
    self.cy = math.max(1, math.min(#self.lines, self.cy + dy))
  elseif dx ~= 0 then
    a:set_cursor(y, math.max(1, x + dx))
  end
  self:clamp_caret()
end

-- One key event. Returns "close" when the editor should go away, else nil.
function Editor:key(ev)
  if ev.type == nil then
    local copy = { type = "key" }
    for k, v in pairs(ev) do copy[k] = v end
    ev = copy
  end
  local k = ev.key
  if k == "ctrl" then
    local c = (ev.char or ""):lower()
    if c == "s" then self:save(); return nil end
    -- Ctrl-Q quits the whole cTUI elsewhere; here it is :q, so a quit key
    -- cannot throw away unsaved edits.
    if c == "q" then local _, act = self:ex("q"); return act end
  end
  local handled, action = tvim.key(self, ev)
  if handled then
    if action == "submit" then action = nil end -- no composer to send to
    return action
  end
  local insert = self.edit_mode == "insert"
  if k == "char" and insert and ev.char then self:insert(ev.char)
  elseif k == "enter" and insert then self:insert("\n")
  elseif k == "tab" and insert then self:insert("\t")
  elseif k == "backspace" and insert then self:backspace()
  elseif k == "delete" or k == "del" then self:delete()
  elseif k == "left" or (k == "backspace" and not insert) then move(self, 0, -1)
  elseif k == "right" then move(self, 0, 1)
  elseif k == "up" then move(self, -1, 0)
  elseif k == "down" then move(self, 1, 0)
  elseif k == "enter" then
    -- vim's normal-mode Enter: down a line, to its first non-blank
    move(self, 1, 0)
    local a = adapter(self)
    a:set_cursor(self.cy, a:first_nonblank(self.cy))
  elseif k == "home" then self.cx = 1
  elseif k == "end" then self.cx = ulen(self.lines[self.cy] or "") + 1
  elseif k == "pageup" then move(self, -(self.page or 10), 0)
  elseif k == "pagedown" then move(self, self.page or 10, 0)
  end
  self:clamp_caret()
  return nil
end

-- ---- view --------------------------------------------------------------------
local function cell_w(ch)
  if sys and sys.cell_width then
    local ok, w = pcall(sys.cell_width, ch)
    if ok and type(w) == "number" then return w end
  end
  return ulen(ch)
end

-- The display cells of a line: each grapheme with its column and width. Tabs
-- expand to the next TAB stop; other controls show as "?" so a stray CR or
-- escape cannot reach the terminal.
local function cells(line)
  local out, col = {}, 0
  for i = 1, grapheme.count(line) do
    local ch = grapheme.char(line, i)
    local w, shown
    if ch == "\t" then w = TAB - (col % TAB); shown = string.rep(" ", w)
    elseif ch:byte(1) < 32 or ch == "\127" then w = 1; shown = "?"
    else w = math.max(1, cell_w(ch)); shown = ch end
    out[i] = { col = col, w = w, text = shown }
    col = col + w
  end
  return out, col
end

local function name(self) return self.path or "[scratch]" end

-- Lay the editor out in a w x h cell box. Returns { rows = { runs... } (h of
-- them), cursor = { x, y, ch } } with 0-based cursor cells; colours come from
-- the cTUI palette when given.
function Editor:view(w, h, C)
  C = C or {}
  local DIM, TEXT, ACCENT = C.dim or "525257", C.accent or "e1e1e6", C.amber or "ffa94d"
  w, h = math.max(8, w), math.max(3, h)
  local text_h = h - 2
  self.page = math.max(1, text_h - 1)
  self:clamp_caret()
  if self.cy < self.top then self.top = self.cy end
  if self.cy >= self.top + text_h then self.top = self.cy - text_h + 1 end
  local gw = #tostring(#self.lines) + 1
  local tw = math.max(1, w - gw)

  local a = adapter(self)
  local _, gx = a:get_cursor()
  local cur_cells, cur_end = cells(self.lines[self.cy] or "")
  local cc = cur_cells[gx]
  local ccol = cc and cc.col or cur_end
  local cwid = cc and cc.w or 1
  if ccol < self.left then self.left = ccol end
  if ccol + cwid > self.left + tw then self.left = ccol + cwid - tw end

  local rows = {}
  for r = 0, text_h - 1 do
    local y = self.top + r
    local line = self.lines[y]
    if line then
      local parts = {}
      for _, c in ipairs((cells(line))) do
        local s, e = c.col, c.col + c.w
        if e > self.left and s < self.left + tw then
          -- a wide cell cut by either edge shows as blanks, never half a glyph
          if s < self.left or e > self.left + tw then
            parts[#parts + 1] = string.rep(" ", math.min(e, self.left + tw) - math.max(s, self.left))
          else
            parts[#parts + 1] = c.text
          end
        end
      end
      rows[#rows + 1] = {
        { text = string.format("%" .. (gw - 1) .. "d ", y), fg = DIM },
        { text = table.concat(parts), fg = TEXT },
      }
    else
      rows[#rows + 1] = { { text = "~", fg = DIM } }
    end
  end

  local MODES = { insert = "INSERT", normal = "NORMAL", visual = "VISUAL", vline = "V-LINE" }
  local left = " " .. name(self) .. (self:dirty() and " [+]" or "")
  local right = string.format("%s  %d:%d ", MODES[self.edit_mode] or "", self.cy, self.cx)
  -- a long path gives way from its front, so the mode and position stay
  local room = w - ulen(right) - 1
  if ulen(left) > room and room > 2 then
    left = " \u{2026}" .. left:sub(utf8.offset(left, ulen(left) - room + 3) or 1)
  end
  local pad = math.max(1, w - ulen(left) - ulen(right))
  rows[#rows + 1] = {
    { text = left, fg = ACCENT, bg = C.bar_bg, attr = { bold = true } },
    { text = string.rep(" ", pad), bg = C.bar_bg },
    { text = right, fg = TEXT, bg = C.bar_bg },
  }

  local vs = self._va and self._va._vs
  local p = vs and vs.prompt
  local cursor
  if p then
    local prefix = (p.kind == "ex") and ":" or (p.kind == "bwd") and "?" or "/"
    local line = prefix .. p.text
    rows[#rows + 1] = { { text = line, fg = TEXT } }
    cursor = { x = math.min(w - 1, cell_w(line)), y = h - 1, ch = " " }
  else
    rows[#rows + 1] = { { text = self.msg or "", fg = DIM } }
    -- the glyph under the caret, redrawn in the caret colour (a tab or the
    -- append position is a blank cell)
    local ch = (cc and cc.text ~= "" and not cc.text:find("^ +$")) and cc.text or " "
    cursor = { x = math.min(w - 1, gw + ccol - self.left), y = self.cy - self.top, ch = ch }
  end
  return { rows = rows, cursor = cursor }
end

return M
