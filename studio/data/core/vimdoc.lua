-- vimdoc.lua -- the DocView buffer adapter for the shared modal grammar
-- (lua/vim.lua; docs/vim-unify.md section 2, "Studio DocView").
--
-- It presents one editor DocView -- lite's Doc, its selection and its undo
-- stack -- through the adapter interface lua/vim.lua is written against, so
-- the grammar the cTUI and studio composers already run can drive the code
-- editor too. Every edit goes through doc:insert / doc:remove, never
-- raw_insert, so whatever a plugin hangs off those (dirty state, highlighter
-- invalidation) still fires.
--
-- Columns. Doc addresses a line by 1-based BYTE column; the grammar wants
-- one position per user-perceived character, or `x` on "é" would cut it in
-- half. The adapter speaks grapheme indices (lua/grapheme.lua, the same
-- boundaries the composers use) and converts at the Doc boundary.
--
-- Undo. Doc merges edits closer together than config.undo_merge_timeout,
-- which is wall-clock luck, not a command boundary: a slow `dd` could undo
-- in two steps and a fast `x` could fold into the previous one. begin_undo /
-- end_undo bracket one vim command, stamping every entry it pushed with one
-- time and pushing older entries out of merge range, so `u` undoes exactly
-- that command.
--
-- Registers are core.vim's (the unnamed register plus a-z, mirrored to the
-- clipboard). So are the editor-only extensions the grammar reaches through
-- the adapter's optional hooks: dot-repeat, visual-block, the ex line and the
-- command-view prompt, and the mode-change bookkeeping (block inserts,
-- dot-repeat recording) in core.vim's mode_changed.
local grapheme = require "grapheme"
local config = require "core.config"

local M = {}
local A = {}
A.__index = A

-- The adapter for `dv`, created once and kept on the view so the grammar's
-- pending state (a._vs) and its macros, marks and jumps (a._vp) persist
-- across keys. `host` is the studio vim module (core.vim): it owns the mode
-- (dv.vim.mode) and the registers.
function M.get(dv, host)
  local a = rawget(dv, "_vimdoc")
  if not a then
    a = setmetatable({ dv = dv, host = host }, A)
    dv._vimdoc = a
  end
  return a
end

-- A line's text without its trailing newline (every Doc line carries one).
local function text(doc, y)
  local s = doc.lines[y] or ""
  if s:sub(-1) == "\n" then s = s:sub(1, -2) end
  return s
end
local function to_byte(doc, y, x) return grapheme.byte(text(doc, y), x) end
local function to_index(doc, y, b) return grapheme.index(text(doc, y), b) end

-- ---- reading -----------------------------------------------------------------
function A:line_count() return #self.dv.doc.lines end
function A:get_line(y) return text(self.dv.doc, y) end
function A:line_len(y) return grapheme.count(text(self.dv.doc, y)) end
function A:first_nonblank(y)
  local s = text(self.dv.doc, y)
  local b = s:find("[^ \t]")
  return b and grapheme.index(s, b) or 1
end
function A:get_char(y, x)
  local s = text(self.dv.doc, y)
  if x < 1 or x > grapheme.count(s) then return "" end
  return grapheme.char(s, x)
end
function A:next_pos(y, x)
  if x <= self:line_len(y) then return y, x + 1 end
  if y < self:line_count() then return y + 1, 1 end
  return nil
end
function A:prev_pos(y, x)
  if x > 1 then return y, x - 1 end
  if y > 1 then return y - 1, self:line_len(y - 1) + 1 end
  return nil
end
function A:get_text(y1, x1, y2, x2)
  local doc = self.dv.doc
  return doc:get_text(y1, to_byte(doc, y1, x1), y2, to_byte(doc, y2, x2))
end
function A:pattern_units(pat) return grapheme.units(pat) end

-- ---- cursor and mode ---------------------------------------------------------
-- Doc's selection is (a = caret, b = anchor). In visual modes the grammar
-- moves the caret and the anchor must stay put; otherwise a move collapses it.
local VISUAL = { visual = true, vline = true, vblock = true }
function A:get_cursor()
  local doc = self.dv.doc
  local l, c = doc:get_selection()
  return l, to_index(doc, l, c)
end
function A:set_cursor(y, x)
  local doc = self.dv.doc
  y = math.max(1, math.min(y, #doc.lines))
  local b = to_byte(doc, y, x)
  local v = self.dv.vim
  if v and v.mode == "vblock" and v.block then
    -- A motion in visual-block moves the block's caret corner.
    v.block.cl, v.block.cc = y, b
    doc:set_selection(y, b)
  elseif VISUAL[self:mode()] then
    local _, _, bl, bc = doc:get_selection()
    doc:set_selection(y, b, bl, bc)
  else
    doc:set_selection(y, b)
  end
end
-- Normal and visual carets sit ON a character, never past the last one;
-- insert may sit after it.
function A:clamp_caret()
  local y, x = self:get_cursor()
  local n = self:line_len(y)
  local max = (self:mode() == "insert") and n + 1 or math.max(1, n)
  if x > max then self:set_cursor(y, max) end
end
function A:mode() local v = self.dv.vim; return v and v.mode or "normal" end
function A:set_mode(m)
  local v = self.host.state(self.dv)
  if not v then return end
  local old = v.mode
  v.mode = m
  if old ~= m and self.host.mode_changed then self.host.mode_changed(self.dv, old, m) end
end
function A:set_selection(ay, ax, cy, cx)
  local doc = self.dv.doc
  doc:set_selection(cy, to_byte(doc, cy, cx), ay, to_byte(doc, ay, ax))
end
function A:clear_selection()
  local doc = self.dv.doc
  local l, c = doc:get_selection()
  doc:set_selection(l, c)
end

-- ---- mutation (ranges half-open [start, end)) ----------------------------------
function A:delete_range(y1, x1, y2, x2)
  local doc = self.dv.doc
  doc:remove(y1, to_byte(doc, y1, x1), y2, to_byte(doc, y2, x2))
end
-- Returns the position just after the inserted text, as the composers do.
function A:insert_at(y, x, s)
  local doc = self.dv.doc
  local b = to_byte(doc, y, x)
  doc:insert(y, b, s)
  local last = s:match("([^\n]*)$")
  local ny = y + select(2, s:gsub("\n", ""))
  local nb = (ny == y) and (b + #s) or (#last + 1)
  return ny, to_index(doc, ny, nb)
end
-- Replace whole lines y1..y2 (inclusive) with `list`; y2 < y1 inserts the
-- list before y1. The last line has no newline after it to take, so ranges
-- touching it borrow the one before instead.
function A:set_lines(y1, y2, list)
  local doc = self.dv.doc
  local n = #doc.lines
  local body = table.concat(list, "\n")
  local function eol(y) return #text(doc, y) + 1 end
  if y2 < y1 then
    if y1 <= n then
      if #list > 0 then doc:insert(y1, 1, body .. "\n") end
    elseif #list > 0 then
      doc:insert(n, eol(n), "\n" .. body)
    end
    return
  end
  y2 = math.min(y2, n)
  if y2 < n then
    doc:remove(y1, 1, y2 + 1, 1)
    if #list > 0 then doc:insert(y1, 1, body .. "\n") end
  elseif y1 > 1 then
    doc:remove(y1 - 1, eol(y1 - 1), n, eol(n))
    if #list > 0 then doc:insert(y1 - 1, eol(y1 - 1), "\n" .. body) end
  else
    doc:remove(1, 1, n, eol(n))
    if #list > 0 then doc:insert(1, 1, body) end
  end
end

-- ---- undo ----------------------------------------------------------------------
function A:begin_undo()
  self._undo_depth = (self._undo_depth or 0) + 1
  if self._undo_depth > 1 then return end
  local doc = self.dv.doc
  doc:commit_undo() -- nothing before this command merges into it
  self._undo_from = doc.undo_stack.idx
end
function A:end_undo()
  if not self._undo_depth then return end
  self._undo_depth = self._undo_depth - 1
  if self._undo_depth > 0 then return end
  self._undo_depth = nil
  local stack = self.dv.doc.undo_stack
  local first = stack[self._undo_from]
  if not first then return end
  for i = self._undo_from, stack.idx - 1 do
    if stack[i] then stack[i].time = first.time end
  end
  -- ...and nothing typed after it merges in either.
  self.dv.doc:commit_undo()
end
-- Doc's undo also restores the selection it had; in normal mode that is a
-- caret, not a range.
local function after_history(a)
  if not VISUAL[a:mode()] then a:clear_selection() end
  a:clamp_caret()
end
function A:undo() self.dv.doc:undo(); after_history(self) end
function A:redo() self.dv.doc:redo(); after_history(self) end

-- ---- registers -------------------------------------------------------------------
-- name is the "{reg} typed before the command, nil for the unnamed register.
function A:get_register(name) return self.host.get_register(name) end
function A:set_register(name, s, linewise) self.host.set_register(s, linewise, name) end

-- ---- editor extensions (lua/vim.lua's optional hooks) ------------------------------
-- > and < shift by the editor's own indent, the one Tab inserts.
function A:indent_unit()
  return config.tab_type == "hard" and "\t" or string.rep(" ", config.indent_size)
end
-- o / O keep the indent of the line they open from.
A.autoindent = true
function A:dot_repeat(n) self.host.dot_repeat(self.dv, n) end
function A:prompt(kind) self.host.prompt(self.dv, kind) end
function A:ex(line) self.host.run_ex(self.dv, line); return true end
function A:block_key(c) return self.host.block_action(self.dv, c) end
function A:on_command_done() self.host.command_done(self.dv) end

return M
