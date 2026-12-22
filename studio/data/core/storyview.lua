-- storyview.lua -- the book you are writing, as a studio tab (story model M6).
--
-- Draws lua/story/view.lua's views -- the books, the chapter navigator, the
-- bible, a character as of a story time, the timeline, scenes and beats, the
-- detectors' findings and the pending proposals -- through the same models and
-- renderers /story prints in the TUI, so a book reads the same in the window
-- and the terminal. Text is laid out at the tab's width in the code font.
-- Keyboard: [ and ] (or tab) switch view, j/k and the wheel scroll, p picks a
-- book, t sets the story time, r refreshes, escape leaves a character for the
-- bible. Everything is also a click: a name in the bible opens its character.
local core = require "core"
local common = require "core.common"
local style = require "core.style"
local command = require "core.command"
local View = require "core.view"

local sv = require "story.view"
local sb = require "story.book"

local M = {}
local StoryView = View:extend()

M.LAST_BOOK_KEY = "studio.story.book"
-- The findings view replays the whole model through every detector: re-read
-- on a timer slow enough to stay out of the way, and at once when asked.
local REFRESH_S = 3.0
M.TABS = { { "books", "Books" }, { "chapters", "Chapters" }, { "bible", "Bible" }, { "timeline", "Timeline" },
           { "scenes", "Scenes" }, { "findings", "Findings" }, { "proposals", "Proposals" } }

local function kv_get(k) return bog and bog.store and bog.store.kv_get and bog.store.kv_get(k) end
local function kv_set(k, v) if bog and bog.store and bog.store.kv_set then pcall(bog.store.kv_set, k, v) end end

-- ---- state ---------------------------------------------------------------------
function StoryView:new(book, view)
  StoryView.super.new(self)
  self.scrollable = true
  self.book = book or kv_get(M.LAST_BOOK_KEY)
  self.view_name = view or "bible"
  self.at, self.char = nil, nil
  self.lines, self.hits, self.scroll_y = {}, {}, 0
  self.cols = 80
  self.next_refresh = 0
  self:refresh(true)
end

function StoryView:get_name()
  return "Story" .. (self.title and (" · " .. self.title) or "")
end

-- The book this tab shows: the one it was opened on, else the first known.
function StoryView:resolve_book()
  if self.book then
    local b = sb.resolve(self.book)
    if b then return b end
  end
  local ok, list = pcall(sb.list)
  local b = ok and list[1] or nil
  if b then self.book = b.root end
  return b
end

function StoryView:refresh(force)
  local now = system.get_time()
  if not force and now < self.next_refresh then return end
  self.next_refresh = now + REFRESH_S
  local b = self:resolve_book()
  self.title = b and (b.m.title or b.name) or nil
  if not b and self.view_name ~= "books" then
    self.lines = { "No book yet. In a book's directory: /story book init  (or Story: switch book\u{2026})" }
    return
  end
  local name, arg = self.view_name, nil
  if name == "char" then arg = self.char end
  local ok, text, err = pcall(sv.render_view, name, b and b.root, arg, self.at, self.cols)
  if not ok then text, err = nil, text end
  local lines = {}
  for l in ((text or ("story: " .. tostring(err))) .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
  self.lines = lines
  -- bible rows ("  Vera  (vera)  aka ...") open their character when clicked
  self.entity_at = {}
  if name == "bible" then
    for i, l in ipairs(lines) do
      local id = l:match("^  %S.-  %(([%w_%-]+)%)")
      if id then self.entity_at[i] = id end
    end
  end
end

function StoryView:set_view(name)
  self.view_name = name
  self.scroll_y = 0
  self:refresh(true)
  core.redraw = true
end

function StoryView:cycle(d)
  local i = 1
  for k, t in ipairs(M.TABS) do if t[1] == self.view_name then i = k end end
  if self.view_name == "char" then i = 3 end
  self:set_view(M.TABS[(i - 1 + d) % #M.TABS + 1][1])
end

function StoryView:open_char(name)
  self.char = name
  self:set_view("char")
end

function StoryView:set_time(t)
  self.at = tonumber(t)
  self:refresh(true)
  core.redraw = true
end

function StoryView:set_book(spec)
  self.book = spec
  kv_set(M.LAST_BOOK_KEY, spec)
  self.char, self.scroll_y = nil, 0
  if self.view_name == "char" then self.view_name = "bible" end
  self:refresh(true)
  core.redraw = true
end

function StoryView:pick_book()
  local ok, books = pcall(sb.list)
  books = ok and books or {}
  core.command_view:enter("Story book", function(text, item)
    local spec = item and item.root or text
    if spec and spec ~= "" then self:set_book(spec) end
  end, function(text)
    local out, needle = {}, (text or ""):lower()
    for _, b in ipairs(books) do
      local hay = (b.name .. " " .. tostring(b.m.title or "")):lower()
      if needle == "" or hay:find(needle, 1, true) then
        out[#out + 1] = { text = b.name, info = b.m.title or b.root, root = b.root }
      end
    end
    return out
  end)
end

function StoryView:ask_time()
  core.command_view:enter("Story time (blank for now)", function(text)
    self:set_time(text ~= "" and text or nil)
  end)
end

function StoryView:update()
  StoryView.super.update(self)
  self:refresh(false)
end

-- ---- input ------------------------------------------------------------------------
function StoryView:scroll_lines(n)
  local lh = style.code_font:get_height()
  self.scroll_y = math.max(0, self.scroll_y + n * lh)
  core.redraw = true
end

function StoryView:on_mouse_wheel(y) self:scroll_lines(-y * 3) end

function StoryView:on_mouse_pressed(button, x, y, clicks)
  if button ~= "left" then return end
  for i = #self.hits, 1, -1 do
    local h = self.hits[i]
    if x >= h.x and x < h.x + h.w and y >= h.y and y < h.y + h.h then h.action(); return true end
  end
end

local function key_action(self, key)
  if key == "]" or key == "tab" then self:cycle(1) return true end
  if key == "[" then self:cycle(-1) return true end
  if key == "p" then self:pick_book() return true end
  if key == "t" then self:ask_time() return true end
  if key == "r" then self:refresh(true); core.redraw = true return true end
  if key == "j" or key == "down" then self:scroll_lines(1) return true end
  if key == "k" or key == "up" then self:scroll_lines(-1) return true end
  if key == "escape" and self.view_name == "char" then self:set_view("bible") return true end
end
function StoryView:on_key_pressed(key) return key_action(self, key) end
function StoryView:on_text_input(text) return key_action(self, text) end

-- ---- drawing -----------------------------------------------------------------------
local function hit(self, x, y, w, h, action) self.hits[#self.hits + 1] = { x = x, y = y, w = w, h = h, action = action } end

function StoryView:draw_toolbar(x, y, w)
  local font, lh = style.font, style.font:get_height()
  local pad = style.padding.x
  local bh = lh + style.padding.y
  local cx = x
  local label = (self.title or "no book") .. "  \u{25BE}"
  local lw = font:get_width(label) + pad * 2
  renderer.draw_rect(cx, y, lw, bh, style.background3 or style.background2)
  common.draw_text(font, style.accent, label, "center", cx, y, lw, bh)
  hit(self, cx, y, lw, bh, function() self:pick_book() end)
  cx = cx + lw + pad
  local tabs = {}
  for _, t in ipairs(M.TABS) do tabs[#tabs + 1] = t end
  if self.char then tabs[#tabs + 1] = { "char", self.char } end
  for _, t in ipairs(tabs) do
    local tw = font:get_width(t[2]) + pad * 2
    local on = self.view_name == t[1]
    renderer.draw_rect(cx, y, tw, bh, on and style.selection or style.background2)
    common.draw_text(font, on and style.text or style.dim, t[2], "center", cx, y, tw, bh)
    local name = t[1]
    hit(self, cx, y, tw, bh, function() self:set_view(name) end)
    cx = cx + tw
  end
  local tl = self.at and ("t=" .. tostring(self.at)) or "t=now"
  local tw = font:get_width(tl) + pad * 2
  renderer.draw_rect(x + w - tw, y, tw, bh, style.background2)
  common.draw_text(font, style.dim, tl, "center", x + w - tw, y, tw, bh)
  hit(self, x + w - tw, y, tw, bh, function() self:ask_time() end)
  return bh + style.padding.y
end

function StoryView:draw()
  self:draw_background(style.background)
  self.hits = {}
  local x, y = self.position.x + style.padding.x, self.position.y + style.padding.y
  local w, h = self.size.x - style.padding.x * 2, self.size.y - style.padding.y * 2
  local th = self:draw_toolbar(x, y, w)
  y, h = y + th, h - th
  local font = style.code_font
  local lh = font:get_height()
  -- lay the text out at the tab's width: re-render when it changes
  local cols = math.max(40, math.floor(w / math.max(1, font:get_width("M"))))
  if cols ~= self.cols then self.cols = cols; self:refresh(true) end
  self.scroll_y = common.clamp(self.scroll_y, 0, math.max(0, #self.lines * lh - h))
  core.push_clip_rect(x, y, w, h)
  for i, l in ipairs(self.lines) do
    local ly = y + (i - 1) * lh - self.scroll_y
    if ly + lh >= y and ly <= y + h then
      local id = self.entity_at and self.entity_at[i]
      local colour = (i == 1) and style.accent or style.text
      -- a finding's head line: the colour comes with its glyph, never alone
      if l:sub(1, #"✗ ") == "✗ " or l:sub(1, 2) == "! " then colour = style.warn or style.accent end
      renderer.draw_text(font, l, x, ly, colour)
      if id then
        hit(self, x, ly, w, lh, function() self:open_char(id) end)
        self.hits[#self.hits].entity = id
      end
    end
  end
  core.pop_clip_rect()
end

-- ---- opening ------------------------------------------------------------------------
function M.open(book, view)
  for _, v in ipairs(core.root_view.root_node:get_children()) do
    if v:is(StoryView) then
      if book then v:set_book(book) end
      if view then v:set_view(view) end
      local node = core.root_view.root_node:get_node_for_view(v)
      if node then node:set_active_view(v) else core.set_active_view(v) end
      return v
    end
  end
  local view_ = StoryView(book, view)
  M.view = view_
  core.root_view:get_primary_node():add_view(view_)
  core.set_active_view(view_)
  return view_
end

local function in_story() return core.active_view and core.active_view.is and core.active_view:is(StoryView) end

if not command.map["story:open"] then
  command.add(nil, { ["story:open"] = function() M.open() end })
  command.add(in_story, {
    ["story:next-view"] = function() core.active_view:cycle(1) end,
    ["story:previous-view"] = function() core.active_view:cycle(-1) end,
    ["story:pick-book"] = function() core.active_view:pick_book() end,
    ["story:set-time"] = function() core.active_view:ask_time() end,
    ["story:refresh"] = function() core.active_view:refresh(true); core.redraw = true end,
  })
end

M.View = StoryView
return M
