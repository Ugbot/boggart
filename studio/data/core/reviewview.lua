-- reviewview.lua -- one place to review every unreviewed edit across the whole
-- project, not one buffer at a time.
--
-- Marks live per buffer (core/marks.lua): each agent edit lays a "hunk" group on
-- the file it touched. Until now the only way to review them was to open each
-- file and walk its marks -- so a fleet that edited ten files gave you ten
-- places to remember to look. This view reads marks.review() (every saved file
-- carrying marks, with its hunk groups) and turns it into a single list: "N
-- hunks in M files", walk to any of them, or accept them all at once. Accepting
-- keeps whatever the buffer now says and just clears the marks; reverting (per
-- hunk, in the buffer) is still the way to undo.
--
-- "/" finds (BSTUD-96): type a file name or some text, and every hunk whose
-- file path or text (what it says now, or what it replaced) contains it is a
-- match. Enter takes the query and selects the first match; n / N step to the
-- next / previous match across files, scrolling it into view; Enter again
-- opens the selected hunk in its buffer. Escape drops the search.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local widgets = require "core.widgets"
local marks = require "core.marks"

local ReviewView = View:extend()
local walk_to   -- below; open_selected uses it

function ReviewView:new()
  ReviewView.super.new(self)
  self.scrollable = true
  self.hits = {}
  self.hover = nil
  self:refresh()
end

function ReviewView:get_name() return "Review" end

function ReviewView:refresh()
  self.files = marks.review()
  self.total_hunks = 0
  for _, f in ipairs(self.files) do self.total_hunks = self.total_hunks + f.hunks end
  self.lines_cache = {}
  if self.find then self.find.matches = nil end
  core.redraw = true
end

-- ---- find (BSTUD-96) -----------------------------------------------------------

-- A file's lines as they are now: the open buffer when there is one (it may
-- hold the agent's edit unsaved), else the file on disk. Cached per refresh.
function ReviewView:file_lines(path)
  local c = self.lines_cache and self.lines_cache[path]
  if c then return c end
  local lines
  for _, doc in ipairs(core.docs or {}) do
    if doc.abs_filename == path or doc.filename == path then lines = doc.lines; break end
  end
  if not lines then
    lines = {}
    local f = io.open(path, "rb")
    if f then
      for l in f:lines() do lines[#lines + 1] = l end
      f:close()
    end
  end
  self.lines_cache = self.lines_cache or {}
  self.lines_cache[path] = lines
  return lines
end

-- Does hunk g of file f match the (lowered) needle? The path first, so a
-- file name finds every hunk in that file; then the hunk's own text.
function ReviewView:hunk_matches(f, g, needle)
  if f.path:lower():find(needle, 1, true) then return true end
  if g.kind ~= "removed" then
    local lines = self:file_lines(f.path)
    for i = g.line, g.last or g.line do
      local l = lines[i]
      if l and l:lower():find(needle, 1, true) then return true end
    end
  end
  for _, l in ipairs(g.old or {}) do
    if tostring(l):lower():find(needle, 1, true) then return true end
  end
  return false
end

-- Matching hunks in list order: { { path=, group=, line= }, ... }.
function ReviewView:find_matches()
  local fd = self.find
  if not fd or fd.query == "" then return {} end
  if fd.matches and fd.matched == fd.query then return fd.matches end
  local needle, out = fd.query:lower(), {}
  for _, f in ipairs(self.files or {}) do
    for _, g in ipairs(f.groups) do
      if self:hunk_matches(f, g, needle) then
        out[#out + 1] = { path = f.path, group = g.group, line = g.line }
      end
    end
  end
  fd.matches, fd.matched = out, fd.query
  return out
end

-- Select match i (wrapping) and scroll its row into view.
function ReviewView:find_select(i)
  local ms = self:find_matches()
  if #ms == 0 then self.find.i = nil; self.selected = nil; core.redraw = true; return false end
  i = (i - 1) % #ms + 1
  self.find.i = i
  local m = ms[i]
  self.selected = m.group .. m.path
  local y = self.row_y and self.row_y[self.selected]
  if y then
    local lh = style.code_font:get_height() * config.line_height
    if y < self.scroll.to.y or y + lh > self.scroll.to.y + self.size.y then
      self.scroll.to.y = math.max(0, y - self.size.y / 3)
    end
  end
  core.redraw = true
  return true
end

function ReviewView:find_step(dir)
  local fd = self.find
  if not fd or fd.query == "" then return false end
  return self:find_select(fd.i and (fd.i + dir) or (dir > 0 and 1 or 0))
end

-- Open the selected hunk in its buffer.
function ReviewView:open_selected()
  for _, f in ipairs(self.files or {}) do
    for _, g in ipairs(f.groups) do
      if g.group .. f.path == self.selected then walk_to(f.path, g.line); return true end
    end
  end
  return false
end

-- For shell/modal.lua, which otherwise takes g, j, k and space as its own keys.
function ReviewView:is_text_input()
  return self.find ~= nil and self.find.editing == true
end

function ReviewView:on_text_input(text)
  local fd = self.find
  if fd and fd.editing then
    fd.query = fd.query .. text
    fd.i = nil
    -- incremental: the first match follows the query as it is typed
    self:find_select(1)
    return
  end
  if text == "/" then
    self.find = { query = "", editing = true }
    core.redraw = true
  elseif text == "n" then self:find_step(1)
  elseif text == "N" then self:find_step(-1)
  end
end

function ReviewView:on_key_pressed(key)
  local fd = self.find
  if fd and fd.editing then
    if key == "escape" then self.find = nil; core.redraw = true; return true end
    if key == "return" or key == "keypad enter" then
      fd.editing = false
      if fd.query == "" then self.find = nil end
      core.redraw = true
      return true
    end
    if key == "backspace" then
      fd.query = fd.query:gsub("[%z\1-\127\194-\253][\128-\191]*$", "")
      fd.i = nil
      if fd.query ~= "" then self:find_select(1) end
      core.redraw = true
      return true
    end
    -- any other key may be text, which claiming it here would stop
    return key:match("^ctrl%+") ~= nil or key:match("^cmd%+") ~= nil
  end
  if key == "escape" and fd then self.find = nil; core.redraw = true; return true end
  if (key == "return" or key == "keypad enter") and self.selected then
    return self:open_selected()
  end
  return false
end

-- update() runs every frame; keep the list live as the agent edits or hunks are
-- accepted elsewhere, but only rebuild when the mark count actually changed.
function ReviewView:update()
  ReviewView.super.update(self)
  local n = 0
  for _, f in ipairs(marks.review()) do n = n + f.hunks end
  if n ~= (self.total_hunks or -1) then self:refresh() end
end

-- Open `path` and put the caret on `line` so the hunk is on screen for review.
walk_to = function(path, line)
  local ok, doc = pcall(core.open_doc, path)
  if not ok or not doc then core.error("can't open %s", path); return end
  core.root_view:open_doc(doc)
  pcall(function() doc:set_selection(math.max(1, line or 1), 1) end)
end

-- Accept every hunk in every file: open each buffer and clear its marks (accept
-- preserves the text, so this commits the edits as they stand).
function ReviewView:accept_all()
  local n = 0
  for _, f in ipairs(self.files) do
    local ok, doc = pcall(core.open_doc, f.path)
    if ok and doc then
      local gone = marks.accept_all(doc)
      n = n + (tonumber(gone) or 0)
    end
  end
  self:refresh()
  core.log("accepted %d hunk(s) across %d file(s)", n, #self.files)
end

local KIND_MARK = { added = "+", changed = "~", removed = "-", info = "\u{2022}", error = "!" }

function ReviewView:draw()
  self:draw_background(style.background)
  local font = style.code_font
  local lh = font:get_height() * config.line_height
  local pad, vpad = style.padding.x, style.padding.y
  local bh = widgets.height(font)
  self.hits = {}
  self.row_y = {}
  local ox, oy = self:get_content_offset()
  local x = self.position.x + pad
  local y = oy + vpad

  local function add(hit, id, action)
    hit.item = { id = id, action = action }
    self.hits[#self.hits + 1] = hit
  end

  -- Header + the one global control.
  local files = self.files or {}
  local head = (#files == 0) and "No unreviewed edits"
    or string.format("%d hunk%s in %d file%s", self.total_hunks,
      self.total_hunks == 1 and "" or "s", #files, #files == 1 and "" or "s")
  common.draw_text(font, style.accent, head, "left", x, y, self.size.x - pad * 2, lh)
  if self.find then
    local ms = self:find_matches()
    local q = "/" .. self.find.query .. (self.find.editing and "\u{2502}" or "")
    local count = (self.find.query == "" and "") or (#ms == 0 and "  no matches")
      or string.format("  %d of %d", self.find.i or 0, #ms)
    common.draw_text(font, (#ms == 0 and self.find.query ~= "") and (style.error or style.text) or style.text,
      q .. count, "left", x + font:get_width(head .. "    "), y, self.size.x, lh)
  end
  -- a thread's whole git diff (any agent, its own worktree) is reviewed in
  -- the Threads view (BSTUD-82); these marks are this window's edits only
  local tw = widgets.width(font, "Threads")
  local thit = widgets.button(font, "Threads", self.position.x + self.size.x - pad - 120 - tw - pad, y,
    { w = tw, hover = self.hover == "threads" })
  add(thit, "threads", function() require("core.threadsview").open() end)
  if #files > 0 then
    local hit = widgets.button(font, "Accept all", self.position.x + self.size.x - pad - 120, y,
      { w = 120, hover = self.hover == "accept_all" })
    add(hit, "accept_all", function() self:accept_all() end)
  end
  y = y + lh + vpad

  -- One block per file: its name, then a row per hunk (kind + line), each a
  -- click target that walks you to it.
  for _, f in ipairs(files) do
    local name = f.path:match("[^/\\]+$") or f.path
    common.draw_text(font, style.text, name .. "  ", "left", x, y, self.size.x, lh)
    common.draw_text(font, style.dim, f.path, "left",
      x + font:get_width(name .. "   "), y, self.size.x, lh)
    y = y + lh
    for _, g in ipairs(f.groups) do
      local mk = KIND_MARK[g.kind] or "\u{2022}"
      local col = marks.color(g.kind) or style.dim
      local label = string.format("   %s  line %d", mk, g.line)
      local hovered = self.hover == g.group .. f.path
      self.row_y[g.group .. f.path] = y - oy
      if self.selected == g.group .. f.path then
        renderer.draw_rect(self.position.x, y, self.size.x, lh, style.selection)
      elseif hovered then
        renderer.draw_rect(self.position.x, y, self.size.x, lh, style.line_highlight)
      end
      common.draw_text(font, col, label, "left", x, y, self.size.x - pad * 2, lh)
      local path, line = f.path, g.line
      add({ x = self.position.x, y = y, w = self.size.x, h = lh },
        g.group .. f.path, function() walk_to(path, line) end)
      y = y + lh
    end
    y = y + vpad
  end
  self.scroll_h = (y - oy) + vpad
end

function ReviewView:get_scrollable_size() return self.scroll_h or self.size.y end

function ReviewView:on_mouse_moved(x, y, dx, dy)
  ReviewView.super.on_mouse_moved(self, x, y, dx, dy)
  local item = widgets.hit(self.hits, x, y)
  local was = self.hover
  self.hover = item and item.id or nil
  if was ~= self.hover then core.redraw = true end
end

function ReviewView:on_mouse_pressed(button, x, y, clicks)
  if ReviewView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local item = widgets.hit(self.hits, x, y)
  if item and item.action then item.action() end
  core.redraw = true
  return true
end

return ReviewView
