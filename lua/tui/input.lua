-- tui/input.lua -- multiline composer for the full-screen cTUI (Contract C).
-- Events are tc.poll / tests: ev.key, ev.char, shift/alt/ctrl, type="paste".
-- Pure state. Lua 5.5: never table.insert(t, 1, x) on an empty table.
local M = {}
local grapheme=require('grapheme')
local Input = {}
Input.__index = Input

local PROMPT = "> "
local HISTORY_MAX, VISUAL_MAX = 200, 8
local STYLE_FG = {
  ["bog-cmd"]  = "#7fb77e",
  ["bog-bad"]  = "#f77483",
  ["bog-file"] = "#93ddfa",
}
local MENU_FG, MENU_BG, DIM = "e1e1e6", "252529", "525257"

-- Brace matching (docs/tui-quality.md 8.7): the bracket at or just before the
-- caret and its partner are drawn bold + underlined, and on a coloured
-- terminal over a band. The attributes alone carry it under NO_COLOR.
local OPENS = { ["("] = ")", ["["] = "]", ["{"] = "}" }
local CLOSES = { [")"] = "(", ["]"] = "[", ["}"] = "{" }
local BRACE_ATTR = { bold = true, underline = true }
local BRACE_BG = require("termtheme").adapt({ bg = "3a3a42" }, { bg = "bg" }).bg
local function colour_on()
  local nc = os.getenv("NO_COLOR")
  return nc == nil or nc == ""
end

local function ulen(s)
  return (utf8 and utf8.len(s)) or #s
end
local function byteat(s, i)
  if i <= 0 then return 1 end
  if not utf8 then return math.min(i, #s) + 1 end
  return utf8.offset(s, i + 1) or (#s + 1)
end
local function utf8_trim(s)
  if not utf8 then return s end
  while #s > 0 and not utf8.len(s) do s = s:sub(1, #s - 1) end
  return s
end
local function cp_at(s, i)
  if i < 0 or i >= ulen(s) then return 0 end
  local a, b = byteat(s, i), byteat(s, i + 1)
  local ok, cp = pcall(utf8.codepoint, s:sub(a, b - 1))
  return (ok and cp) or 0
end
local function is_word(cp)
  return (cp >= 48 and cp <= 57) or (cp >= 65 and cp <= 90)
      or (cp >= 97 and cp <= 122) or cp == 95
end
local function vis_w(s)
  if sys and sys.cell_width then return sys.cell_width(s) end
  return ulen(s)
end
local function safe(fn, arg)
  if type(fn) ~= "function" then return nil end
  local ok, v = pcall(fn, arg)
  return ok and v or nil
end
local function item_text(it)
  if type(it) == "table" then return it.text or "" end
  return tostring(it or "")
end

function M.new(opts)
  opts = opts or {}
  local hist = {}
  if opts.history then
    for _, h in ipairs(opts.history) do hist[#hist + 1] = tostring(h) end
  elseif opts.history_file then
    local f = io.open(opts.history_file, "r")
    if f then
      for line in f:lines() do if line ~= "" then hist[#hist + 1] = line end end
      f:close()
    end
  end
  return setmetatable({
    line = "", cursor = 0, history = hist, prompt = opts.prompt or PROMPT,
    _hpos = nil, _draft = nil, kill = "", stash = nil,
    _menu = nil, _search = nil, _hist_file = opts.history_file, completion = opts.completion ~= false,
    -- vim layer (docs/tui-vim.md): off by default. edit_mode/lines/cy/cx are
    -- the buffer the tui.vim engine drives; kept in sync with line/cursor (the
    -- source of truth for everything else) only while vim is on, see :key.
    vim = opts.vim == true, edit_mode = "insert", lines = { "" }, cy = 1, cx = 1,
  }, Input)
end

function Input:_insert(str)
  if str == nil or str == "" then return end
  self.cursor=grapheme.snap_cp(self.line,self.cursor)
  local bp = byteat(self.line, self.cursor)
  self.line = self.line:sub(1, bp - 1) .. str .. self.line:sub(bp)
  self.cursor = self.cursor + ulen(str)
  self.cursor = grapheme.snap_cp(self.line,self.cursor,true)
  self:_refresh_menu()
end
function Input:_backspace()
  self.cursor=grapheme.snap_cp(self.line,self.cursor)
  if self.cursor <= 0 then return end
  local previous=grapheme.prev_cp(self.line,self.cursor)
  local a, b = byteat(self.line,previous), byteat(self.line,self.cursor)
  self.line = self.line:sub(1, a - 1) .. self.line:sub(b)
  self.cursor = grapheme.snap_cp(self.line,previous)
  self:_refresh_menu()
end
function Input:_delete()
  self.cursor=grapheme.snap_cp(self.line,self.cursor)
  if self.cursor >= ulen(self.line) then return end
  local a, b = byteat(self.line,self.cursor),byteat(self.line,grapheme.next_cp(self.line,self.cursor))
  self.line = self.line:sub(1, a - 1) .. self.line:sub(b)
  self.cursor = grapheme.snap_cp(self.line,self.cursor)
  self:_refresh_menu()
end
function Input:_set(text)
  self.line = text or ""; self.cursor = ulen(self.line); self._menu = nil
end
function Input:paste(text) self:_insert(text or "") end

-- The vim engine's buffer view: {lines, cy, cx}, rebuilt from line/cursor (the
-- real source of truth) at the top of every key event, and flattened back after
-- the engine mutates it. A cheap O(n) split -- the composer is short -- so the
-- line-array model tui-vim.md asks for costs nothing on the hot path when vim
-- is off, and every other method here (history, kill ring, completion, voice's
-- replace_span) keeps working on line/cursor untouched.
function Input:_sync_lines()
  self.cursor=grapheme.snap_cp(self.line,self.cursor)
  local lines = {}
  for ln in (self.line .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = ln end
  if #lines == 0 then lines[1] = "" end
  self.lines = lines
  local cursor, consumed = self.cursor, 0
  for i, ln in ipairs(lines) do
    local n = ulen(ln)
    if cursor <= consumed + n then self.cy, self.cx = i, (cursor - consumed) + 1; return end
    consumed = consumed + n + 1 -- +1 for the newline joining this line to the next
  end
  self.cy, self.cx = #lines, ulen(lines[#lines]) + 1
end
function Input:_sync_from_lines()
  self.line = table.concat(self.lines, "\n")
  local total = 0
  for i = 1, self.cy - 1 do total = total + ulen(self.lines[i] or "") + 1 end
  self.cursor = total + (self.cx - 1)
  self.cursor=grapheme.snap_cp(self.line,self.cursor)
  self._menu = nil -- a line may have been split/joined (o/O); any menu offset is stale
end

-- Keep cx on a boundary inside the current line. Normal and visual/vline modes
-- never sit past the last character (vim's rule); insert mode may sit one past
-- it (append).
function Input:clamp_caret()
  local n = ulen(self.lines[self.cy] or "")
  local em = self.edit_mode
  local tight = em == "normal" or em == "visual" or em == "vline"
  local maxcx = tight and math.max(1, n) or (n + 1)
  self.cx = math.max(1, math.min(self.cx, maxcx))
  self.cx = grapheme.snap_cp(self.lines[self.cy] or '',self.cx-1)+1
end

-- Replace the codepoint span [start, start+len) with `str`, leaving the cursor
-- at the end of the inserted text; returns the codepoint length of `str`. This
-- is how voice dictation composes with typing ("speak and/or type"): the growing
-- transcript is rewritten in place at its anchor while everything typed before
-- and after the span stays put -- unlike :_set, which would clobber the line.
function Input:replace_span(start, len, str)
  str = str or ""
  local n = ulen(self.line)
  start = math.max(0, math.min(start or 0, n))
  local stop = math.max(start, math.min(start + (len or 0), n))
  local a, b = byteat(self.line, start), byteat(self.line, stop)
  self.line = self.line:sub(1, a - 1) .. str .. self.line:sub(b)
  self.cursor = start + ulen(str)
  self.cursor = grapheme.snap_cp(self.line,self.cursor,true)
  self._menu = nil
  return ulen(str)
end

function Input:_bol()
  local i = self.cursor
  while i > 0 and cp_at(self.line, i - 1) ~= 10 do i = i - 1 end
  return i
end
function Input:_eol()
  local i, n = self.cursor, ulen(self.line)
  while i < n and cp_at(self.line, i) ~= 10 do i = i + 1 end
  return i
end
-- Word motions stop on UAX #29 word segments (sys.word_bounds), so
-- "naïve", "can't", "3.5", 日本 and Cyrillic words move as words instead of
-- splitting at every non-ASCII letter. Spaces, punctuation and emoji are
-- skipped over, as the ASCII scan here did before.
function Input:_word_left()
  local b = byteat(self.line, self.cursor)
  local offsets, words = sys.word_bounds(self.line)
  for i = #words, 1, -1 do
    if words[i] and offsets[i] < b then
      return grapheme.snap_cp(self.line, grapheme.cp_at(self.line, offsets[i]))
    end
  end
  return 0
end
function Input:_word_right()
  local b = byteat(self.line, self.cursor)
  local offsets, words = sys.word_bounds(self.line)
  for i = 1, #words do
    if words[i] and offsets[i + 1] > b then
      return grapheme.snap_cp(self.line, grapheme.cp_at(self.line, offsets[i + 1]), true)
    end
  end
  return ulen(self.line)
end
function Input:_kill(from, to)
  if to <= from then return end
  local a, b = byteat(self.line, from), byteat(self.line, to)
  self.kill = self.line:sub(a, b - 1)
  self.line = self.line:sub(1, a - 1) .. self.line:sub(b)
  self.cursor = from
end

function Input:_history_up()
  local n = #self.history
  if n == 0 then return end
  if self._hpos == nil then self._draft = self.line; self._hpos = n
  elseif self._hpos > 1 then self._hpos = self._hpos - 1 end
  self:_set(self.history[self._hpos])
end
function Input:_history_down()
  if self._hpos == nil then return end
  if self._hpos < #self.history then
    self._hpos = self._hpos + 1; self:_set(self.history[self._hpos])
  else
    self._hpos = nil; self:_set(self._draft or ""); self._draft = nil
  end
end
function Input:_reset_history() self._hpos, self._draft = nil, nil end
function Input:_prev_line()
  local bol, col = self:_bol(), self.cursor - self:_bol()
  if bol <= 0 then self:_history_up(); return end
  local p_end = bol - 1
  local p_bol = p_end
  while p_bol > 0 and cp_at(self.line, p_bol - 1) ~= 10 do p_bol = p_bol - 1 end
  self.cursor = math.min(p_bol + col, p_end)
  self.cursor = grapheme.snap_cp(self.line,self.cursor)
end
function Input:_next_line()
  local n = ulen(self.line)
  if self:_eol() >= n then self:_history_down(); return end
  local col = self.cursor - self:_bol()
  local nbol = self:_eol() + 1
  self.cursor = nbol
  self.cursor = math.min(nbol + col, self:_eol())
  self.cursor = grapheme.snap_cp(self.line,self.cursor)
end
function Input:_save_hist(value)
  if value == "" then return end
  local h = self.history
  if h[#h] ~= value then h[#h + 1] = value end
  while #h > HISTORY_MAX do table.remove(h, 1) end
  if self._hist_file then
    local f = io.open(self._hist_file, "w")
    if f then f:write(table.concat(h, "\n")); if #h > 0 then f:write("\n") end; f:close() end
  end
end

local function common_prefix(items)
  local first = item_text(items[1])
  local n = #first
  for i = 2, #items do
    local t = item_text(items[i])
    local m, k = math.min(n, #t), 0
    while k < m and first:byte(k + 1) == t:byte(k + 1) do k = k + 1 end
    n = k
    if n == 0 then break end
  end
  return utf8_trim(first:sub(1, n))
end

function Input:_apply_item(item)
  local bp = byteat(self.line, self.cursor)
  local head, tail = self.line:sub(1, bp - 1), self.line:sub(bp)
  local word = head:match("(%S*)$") or ""
  local newhead = head:sub(1, #head - #word) .. item_text(item)
  self.line = newhead .. tail
  self.cursor = ulen(newhead)
  self.cursor = grapheme.snap_cp(self.line,self.cursor,true)
end

function Input:_complete(opts)
  if not self.completion then self._menu=nil;return end
  opts = opts or {}
  local apply = opts.apply_unique ~= false
  local hops = opts.hops or 0
  local bp = byteat(self.line, self.cursor)
  local head, tail = self.line:sub(1, bp - 1), self.line:sub(bp)
  local items = safe(bog.complete, head)
  if type(items) ~= "table" or #items == 0 then self._menu = nil; return end
  local word = head:match("(%S*)$") or ""
  if #items == 1 and apply then
    self:_apply_item(items[1])
    if item_text(items[1]):sub(-1) == "/" and hops < 8 then
      return self:_complete({ hops = hops + 1 })
    end
    self._menu = nil
    return
  end
  if apply and #items > 1 and hops < 8 then
    local lcp = common_prefix(items)
    if #lcp > #word and lcp:sub(1, #word) == word then
      local newhead = head:sub(1, #head - #word) .. lcp
      self.line = newhead .. tail
      self.cursor = ulen(newhead)
      self.cursor = grapheme.snap_cp(self.line,self.cursor,true)
      return self:_complete({ hops = hops + 1 })
    end
  end
  self._menu = { items = items, sel = 1 }
end
function Input:_pick_menu()
  local m = self._menu
  if not m then return end
  local item = m.items[m.sel]
  self._menu = nil
  if not item then return end
  self:_apply_item(item)
  if item_text(item):sub(-1) == "/" then self:_complete() end
end
function Input:_refresh_menu()
  local bp = byteat(self.line, self.cursor)
  local word = self.line:sub(1, bp - 1):match("(%S*)$") or ""
  if word:sub(1, 1) == "@" or self._menu then
    self:_complete({ apply_unique = false })
  else
    self._menu = nil
  end
end

function Input:_ctrl(ch)
  ch = (ch or ""):lower()
  if ch == "a" then self.cursor = self:_bol()
  elseif ch == "e" then self.cursor = self:_eol()
  elseif ch == "b" then self.cursor=grapheme.prev_cp(self.line,self.cursor)
  elseif ch == "f" then self.cursor=grapheme.next_cp(self.line,self.cursor)
  elseif ch == "k" then self:_kill(self.cursor, self:_eol())
  elseif ch == "u" then self:_kill(self:_bol(), self.cursor)
  elseif ch == "w" then self:_kill(self:_word_left(), self.cursor)
  elseif ch == "y" then self:_insert(self.kill)
  elseif ch == "l" then return "redraw"
  elseif ch == "r" then self._search = { q = "", sel = 1 }; self._menu = nil; return "search"
  elseif ch == "s" then self.stash = self.line; self:_set(""); return "stash"
  elseif ch == "g" then return "editor"
  elseif ch == "d" then
    if self.line == "" then return "eof" end
    self:_delete()
  elseif ch == "c" then return "cancel"
  elseif ch == "n" then self:_history_down()
  elseif ch == "p" then self:_history_up()
  elseif ch == "j" then self:_insert("\n")
  end
end

function Input:_search_hits()
  local q = (self._search and self._search.q or ""):lower()
  local hits = {}
  for i = #self.history, 1, -1 do
    if q == "" or self.history[i]:lower():find(q, 1, true) then
      hits[#hits + 1] = self.history[i]
      if #hits >= 8 then break end
    end
  end
  return hits
end

function Input:key(ev)
  if type(ev) ~= "table" then return nil end
  self.cursor=grapheme.snap_cp(self.line,self.cursor)
  if ev.type == "paste" then self:_insert(ev.text or ""); return nil end

  if self._search then
    local k = ev.key
    if k == "esc" or k == "escape" then self._search = nil; return nil end
    if k == "enter" then
      local hits = self:_search_hits()
      local pick = hits[self._search.sel]
      self._search = nil
      if pick then self:_set(pick) end
      return nil
    end
    if k == "up" then self._search.sel = math.max(1, self._search.sel - 1); return nil end
    if k == "down" then
      local n = #self:_search_hits()
      self._search.sel = math.min(n, self._search.sel + 1); return nil
    end
    if k == "backspace" then
      local q = self._search.q
      self._search.q = q:sub(1,grapheme.prev(q,#q+1)-1); return nil
    end
    if k == "char" and ev.char then self._search.q = self._search.q .. ev.char end
    return nil
  end

  if self._menu then
    local k = ev.key
    if k == "esc" or k == "escape" then self._menu = nil; return nil end
    if k == "up" then self._menu.sel = math.max(1, self._menu.sel - 1); return nil end
    if k == "down" then self._menu.sel = math.min(#self._menu.items, self._menu.sel + 1); return nil
    end
    if k == "tab" and ev.shift then
      self._menu.sel = math.max(1, self._menu.sel - 1); return nil
    end
    if k == "tab" or k == "enter" then self:_pick_menu(); return nil end
  end

  -- The vim layer only ever claims Esc, Ctrl-R and, in normal/visual/vline
  -- mode, plain char keys -- Enter reaches the dispatch below untouched UNLESS
  -- a ":"/"/"/"?" prompt is live, in which case the vim layer claims that
  -- Enter too and may ask for "submit" (":w" etc), handled exactly like a real
  -- Enter below. Otherwise Enter always sends (see docs/tui-vim.md section 7:
  -- "Enter must never break").
  if self.vim then
    self:_sync_lines()
    local handled, action = require("tui.vim").key(self, ev)
    if handled then
      self:_sync_from_lines()
      if action == "submit" then
        local value = self.line
        self:_save_hist(value)
        self.line, self.cursor = "", 0
        self:_reset_history()
        self._menu = nil
        require("tui.vim").after_submit(self)   -- back to the starting mode
        return "submit", value
      end
      return nil
    end
  end

  local k = ev.key
  if k == "char" then
    if ev.alt then
      local c = (ev.char or ""):lower()
      if c == "b" then self.cursor = self:_word_left()
      elseif c == "f" then self.cursor = self:_word_right()
      elseif c == "d" then self:_kill(self.cursor, self:_word_right())
      else self:_insert(ev.char) end
    else
      self:_insert(ev.char)
    end
  elseif k == "backspace" then self:_backspace()
  elseif k == "delete" or k == "del" then self:_delete()
  elseif k == "left" then
    self.cursor = ev.alt and self:_word_left() or grapheme.prev_cp(self.line,self.cursor)
  elseif k == "right" then
    self.cursor = ev.alt and self:_word_right() or grapheme.next_cp(self.line,self.cursor)
  elseif k == "home" then self.cursor = self:_bol()
  elseif k == "end" then self.cursor = self:_eol()
  elseif k == "up" then
    if self.line:find("\n", 1, true) then self:_prev_line() else self:_history_up() end
  elseif k == "down" then
    if self.line:find("\n", 1, true) then self:_next_line() else self:_history_down() end
  elseif k == "tab" then
    if not ev.shift then self:_complete() end
  elseif k == "enter" then
    if ev.shift or ev.alt or ev.ctrl then self:_insert("\n"); return nil end
    local value = self.line
    self:_save_hist(value)
    self.line, self.cursor = "", 0
    self:_reset_history()
    self._menu = nil
    if self.vim then require("tui.vim").after_submit(self) end
    return "submit", value
  elseif k == "ctrl" then
    return self:_ctrl(ev.char)
  elseif k == "esc" or k == "escape" then
    if self.line == "" then return "cancel", nil end
    self.line, self.cursor = "", 0
    self:_reset_history()
    self._menu = nil
  end
  return nil
end

function Input:_cells()
  local line = self.line
  local spans = safe(bog.repl_style, line) or {}
  local function fg_at(b)
    for _, sp in ipairs(spans) do
      local pos, len = sp.pos, sp.len
      if pos and len and b >= pos and b < pos + len then return STYLE_FG[sp.style] end
    end
    return nil
  end
  local cells = {}
  local offsets=grapheme.boundaries(line);local cp=0
  for i=1,#offsets-1 do
    local bytepos=offsets[i];local text=line:sub(bytepos,offsets[i+1]-1)
    local count=ulen(text)
    cells[#cells+1]={ch=text,fg=fg_at(bytepos-1),cp0=cp,cp1=cp+count}
    cp=cp+count
  end
  local i, j = M.brace_pair(cells, self.cursor)
  if i then cells[i].brace, cells[j].brace = true, true end
  return cells
end

-- The bracket the caret is on (the cell starting at `cursor`), else the one
-- just behind it (the one just typed), and its partner across the whole
-- buffer, newlines included. Returns the two cell indexes, or nil when the
-- caret is not by a bracket or the bracket is unbalanced. Brackets inside
-- quotes count like any other: the composer holds prose, not one language.
function M.brace_pair(cells, cursor)
  local at
  for k, c in ipairs(cells) do
    if c.cp0 == cursor and (OPENS[c.ch] or CLOSES[c.ch]) then at = k; break end
  end
  if not at then
    for k, c in ipairs(cells) do
      if c.cp1 == cursor and (OPENS[c.ch] or CLOSES[c.ch]) then at = k; break end
    end
  end
  if not at then return nil end
  local ch = cells[at].ch
  local same, other, step = ch, OPENS[ch], 1
  if not other then other, step = CLOSES[ch], -1 end
  local depth, k = 0, at
  while cells[k] do
    local c = cells[k].ch
    if c == same then depth = depth + 1
    elseif c == other then
      depth = depth - 1
      if depth == 0 then return at, k end
    end
    k = k + step
  end
  return nil
end

local function coalesce(cells, from, to)
  local runs, i = {}, from
  while i <= to do
    local fg, hl, buf = cells[i].fg, cells[i].brace, { cells[i].ch }
    i = i + 1
    while i <= to and cells[i].fg == fg and cells[i].brace == hl do
      buf[#buf + 1] = cells[i].ch; i = i + 1
    end
    runs[#runs + 1] = { text = table.concat(buf), fg = fg,
      bg = hl and colour_on() and BRACE_BG or nil, attr = hl and BRACE_ATTR or nil }
  end
  return runs
end

-- Single-row view used by tests: prompt + coloured text, horizontally scrolled
-- so the cursor stays visible. Newlines render as the glyph the tests never see.
function Input:runs(width)
  local cells = self:_cells()
  local total, pw = #cells, vis_w(self.prompt)
  local avail = (width and width > pw) and (width - pw) or nil
  local start,cursor_width=0,0
  for _,cell in ipairs(cells) do
    if cell.cp1<=self.cursor then cursor_width=cursor_width+vis_w(cell.ch) end
  end
  while avail and cursor_width>avail and start<total do
    start=start+1;cursor_width=cursor_width-vis_w(cells[start].ch)
  end
  local last,used=start,0
  for i=start+1,total do
    local cw=vis_w(cells[i].ch)
    if avail and used+cw>avail then break end
    used=used+cw;last=i
  end
  local runs = { { text = self.prompt, fg = nil, bg = nil, attr = nil } }
  for _, r in ipairs(coalesce(cells, start + 1, last)) do runs[#runs + 1] = r end
  return runs, pw + cursor_width
end

-- Wrapped visual rows for the frame. First return is a list of Contract-B lines.
function Input:visual(width)
  width = math.max(8, width or 80)
  local cells = self:_cells()
  local pw = vis_w(self.prompt)
  local inner = math.max(4, width - pw)
  local phys, cur = { {} }, 1
  for _, c in ipairs(cells) do
    if c.ch == "\n" then phys[#phys + 1] = {}; cur = #phys
    else
      local row = phys[cur]
      row[#row + 1] = c
    end
  end
  -- Map cursor (codepoint index) onto a physical line + column.
  local cpi, p_i, p_col = 0, 1, 0
  for pi, row in ipairs(phys) do
    local n=0;for _,cell in ipairs(row) do n=n+cell.cp1-cell.cp0 end
    if self.cursor <= cpi + n then
      p_i,p_col=pi,0
      for i,cell in ipairs(row) do if cell.cp1<=self.cursor then p_col=i else break end end
      break
    end
    cpi = cpi + n + 1 -- the newline
    p_i, p_col = pi, #row
  end
  local vis, cursor_row, cursor_col = {}, 1, pw
  for pi, row in ipairs(phys) do
    local chunks, i = {}, 1
    if #row == 0 then
      chunks[1] = { from = 1, to = 0, cells = {} }
    else
      while i <= #row do
        local w, j = 0, i
        while j <= #row do
          local cw = vis_w(row[j].ch)
          if w + cw > inner and w > 0 then break end
          w = w + cw; j = j + 1
        end
        chunks[#chunks + 1] = { from = i, to = j - 1,width=w }
        i = j
      end
      -- A caret after a full row belongs on the next visual row. Leaving its
      -- column at `width` makes the frame clamp onto the last glyph's cell.
      if pi==p_i and p_col==#row and chunks[#chunks].width==inner then
        chunks[#chunks+1]={from=#row+1,to=#row,width=0}
      end
    end
    for ci, ch in ipairs(chunks) do
      local prefix = (#vis == 0) and self.prompt or string.rep(" ", pw)
      local line = { { text = prefix } }
      if ch.to >= ch.from then
        for _, r in ipairs(coalesce(row, ch.from, ch.to)) do line[#line + 1] = r end
      end
      vis[#vis + 1] = line
      if pi == p_i and p_col >= (ch.from - 1) and p_col <= ch.to then
        local col_w = 0
        for k = ch.from, p_col do
          if row[k] then col_w = col_w + vis_w(row[k].ch) end
        end
        cursor_row, cursor_col = #vis, pw + col_w
      end
    end
  end
  if #vis == 0 then vis[1] = { { text = self.prompt } } end
  if #vis > VISUAL_MAX then
    local drop = #vis - VISUAL_MAX
    local kept = {}
    for i = drop + 1, #vis do kept[#kept + 1] = vis[i] end
    vis = kept
    cursor_row = math.max(1, cursor_row - drop)
  end
  cursor_row = math.max(1, math.min(#vis, cursor_row))
  return vis, cursor_row, cursor_col
end

function Input:menu_runs(width)
  local m = self._menu
  if not m then return {} end
  local maxn = math.min(#m.items, 8)
  m.offset = math.max(0, math.min(m.sel - 1, #m.items - maxn))
  local out = {}
  for i = 1, maxn do
    local idx = m.offset + i
    local it = m.items[idx]
    if not it then break end
    local sel = idx == m.sel
    local mark = sel and "▸ " or "  "
    local help = (type(it) == "table" and it.help) and ("  " .. it.help) or ""
    out[#out + 1] = {
      { text = mark .. item_text(it), fg = MENU_FG, bg = sel and MENU_BG or nil,
        attr = sel and { bold = true } or nil },
      { text = help, fg = DIM, bg = sel and MENU_BG or nil },
    }
  end
  return out
end

function Input:search_runs(width)
  if not self._search then return {} end
  local hits = self:_search_hits()
  if self._search.sel > #hits then self._search.sel = math.max(1, #hits) end
  local out = { { { text = "search: " .. self._search.q, fg = MENU_FG } } }
  for i, h in ipairs(hits) do
    local sel = i == self._search.sel
    out[#out + 1] = { { text = (sel and "▸ " or "  ") .. h, fg = MENU_FG,
      bg = sel and MENU_BG or nil } }
  end
  return out
end

-- The vim layer's ":" / "/" / "?" command line (docs/tui-vim.md section 5-6):
-- a single row, same rendering family as search_runs/menu_runs above. The
-- prompt text lives off to the side (on the vim adapter's pending state,
-- self._va._vs.prompt -- see tui/vim.lua), never in self.line, so this is the
-- only place it is ever shown.
function Input:vprompt_runs(width)
  local vs = self._va and self._va._vs
  local p = vs and vs.prompt
  if not p then return {} end
  local prefix = (p.kind == "ex") and ":" or (p.kind == "bwd") and "?" or "/"
  return { { { text = prefix .. p.text, fg = MENU_FG } } }
end

function Input:overlay_runs(width)
  if self._va and self._va._vs and self._va._vs.prompt then return self:vprompt_runs(width) end
  if self._search then return self:search_runs(width) end
  if self._menu then return self:menu_runs(width) end
  return {}
end

-- UTF-8-safe codepoint helpers. cp_at/ulen are exported so tui/vim.lua's
-- buffer adapter (docs/vim-unify.md) can walk the same {lines,cy,cx} shape
-- without a second copy of this arithmetic. is_word is the ASCII class the
-- vim adapter still uses; Alt-b/Alt-f here use sys.word_bounds.
M.is_word = is_word
M.cp_at = cp_at
M.ulen = ulen

return M
