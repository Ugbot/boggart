-- sidebarview.lua -- the session list that lives in the one sidebar slot.
--
-- Used by the default workspaces attach and by the legacy studio composition
-- (core.studio.attach_legacy / BOGGART_STUDIO_LEGACY=1). The experimental
-- shell does not reuse this view as a Chat/Code control: sessions live in the
-- Agent menu when it is docked as a recents rail (`shell_rail`).
--
-- Chat puts this view in the locked leaf. Files swaps the file tree into
-- the same leaf. More is the rail popover, not a second list here. The
-- legacy attach (BOGGART_STUDIO_LEGACY) still draws the Chat/Code
-- segmented control this file grew up with.
local core = require "core"
local common = require "core.common"
local ui = require "core.ui"
local command = require "core.command"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local widgets = require "core.widgets"

config.sidebar_size = 210 * SCALE
config.sidebar_min  = 120 * SCALE

local SidebarView = View:extend()

function SidebarView:new()
  SidebarView.super.new(self)
  self.scrollable = true
  self.visible = true
  self.init_size = true
  self.tab = "chat"           -- legacy Chat/Code segmented control
  self.sessions = {}
  self.hits = {}
  self.last_refresh = 0
  self.confirm_delete = nil   -- the session id armed for deletion, if any
  self.search = ""            -- the search box text; "" shows plain recents
  self.results = {}           -- store.sess_search rows for the current query
  self.searching = false      -- the box has focus and is taking keystrokes
  self.projects = {}          -- { name, label, sessions } groups for the rail
  self.expanded = {}          -- [project] = true/false; nil = "current only"
end

function SidebarView:get_name() return "Sidebar" end

-- The rail computed content_height every frame and nobody asked for it. The
-- base View answers math.huge, which get_scrollbar_rect reads as "no bar" and
-- clamp_scroll_position reads as "no bottom" -- so the scrollbar was a
-- zero-sized rect that never appeared, and the wheel could push every session
-- off the top with nothing on screen to say where you were or how to get back.
function SidebarView:get_scrollable_size()
  return self.content_height or math.huge
end

-- A rail wider than a third of the window is no longer a rail, and below the
-- minimum the labels are unreadable. One function owns both ends so the drag,
-- the animation and the frame-by-frame ceiling cannot disagree about them.
function SidebarView:allowed_size(value)
  local max = math.max(config.sidebar_min, core.root_view.size.x / 3)
  return common.clamp(value, config.sidebar_min, max)
end

-- Dragging the edge. Dragging a collapsed sidebar back open is deliberate --
-- if you can grab the edge at all, pulling it should work.
function SidebarView:set_target_size(axis, value)
  if axis ~= "x" then return false end
  -- Reopening by drag restores the width the rail had, rather than starting
  -- again from zero. RootView drags against get_target_size, which answers 0
  -- while collapsed and must -- the rail really does occupy nothing -- so a
  -- single pixel of mouse movement with the button still held after ctrl+b had
  -- hidden the rail both undid the collapse and threw the user's width away,
  -- snapping to the minimum with the animation skipped. The first drag pixel
  -- now reopens it at the width it had; the ones after it resize as usual.
  if not self.visible then
    self.visible = true
    self.init_size = true
    return true
  end
  config.sidebar_size = self:allowed_size(value)
  self.visible = true
  self.init_size = true       -- take the new width immediately, do not glide
  return true
end

-- Where the rail is heading, which is not where it is during a collapse or an
-- expand. RootView drags against this so that grabbing the edge mid-animation
-- adjusts the width you asked for rather than the width you happen to see.
function SidebarView:get_target_size(axis)
  if axis ~= "x" then return nil end
  return self.visible and self:allowed_size(config.sidebar_size) or 0
end

function SidebarView:toggle()
  self.visible = not self.visible
  core.redraw = true
  return self.visible
end

-- Recents. Re-read on a timer rather than on every frame: it is a SQLite
-- query, and the list changes when a session is created or renamed, which is
-- not sixty times a second.
function SidebarView:refresh(force)
  local now = os.time()
  if not force and now - self.last_refresh < 3 then return end
  self.last_refresh = now
  local ok, rows = pcall(bog.store.sess_list, 40)
  self.sessions = (ok and rows) or {}
  -- Projects, each with strictly its own chats; global is the loose list.
  local okp, plist = pcall(function() return require("project").list() end)
  local groups = {}
  for _, pr in ipairs((okp and plist) or {}) do
    if pr.name ~= "global" then
      local oks, srows = pcall(bog.store.sess_list_in, pr.name, 20)
      groups[#groups + 1] = {
        name = pr.name, label = pr.label,
        sessions = (oks and srows) or {},
      }
    end
  end
  self.projects = groups
end

-- Run the FTS query behind the box. Kept off the draw path -- it is a SQLite
-- query, so it runs when the text changes, not once per frame. An empty query
-- means "show recents", so results is emptied and draw falls back to sessions.
function SidebarView:set_search(text)
  self.search = text or ""
  self.confirm_delete = nil
  if self.search == "" then
    self.results = {}
  else
    local ok, rows = pcall(bog.store.sess_search, self.search, 40)
    self.results = (ok and rows) or {}
  end
  core.redraw = true
end

-- Put the caret in the search box. The command routes here, and so does a click
-- on the field. Search is a chat-tab thing, so switch there first; then take
-- focus so on_text_input/on_key_pressed start arriving.
function SidebarView:focus_search()
  if (core.studio and core.studio.legacy) and self.tab ~= "chat" then
    self:set_tab("chat")
  end
  self.searching = true
  core.set_active_view(self)
  core.redraw = true
end

-- Typed characters land here only while the box holds focus; every other key
-- (backspace, escape, return) is a stroke and arrives via on_key_pressed.
-- Search-box edits go through the shared field (core/ui.lua) -- paste, UTF-8
-- backspace and word-delete in one place -- then re-run the query. The caret sits
-- at the end here (the box takes no arrow keys), so a transient field per edit is
-- enough and self.search stays the source of truth the query reads.
function SidebarView:edit_search(fn)
  local f = ui.textfield(self.search)
  fn(f)
  self:set_search(f.text)
end

-- For shell/modal.lua, which otherwise takes g, j, k and space as its own keys.
function SidebarView:is_text_input() return self.searching end

function SidebarView:on_text_input(text)
  if not self.searching then return end
  self:edit_search(function(f) f:input(text) end)
end

-- Editing keys for the search box. keymap hands a view the strokes no command
-- claimed (see keymap.on_key_pressed), and none of the doc:* editing commands
-- match while the rail -- not a DocView -- is focused, so backspace/escape/
-- return fall through to here. The full stroke is passed, so plain keys are
-- distinguishable from chords.
function SidebarView:on_key_pressed(stroke)
  if not self.searching then return false end
  if stroke == "escape" then
    self.searching = false
    if self.search ~= "" then self:set_search("") end
    if core.last_active_view then core.set_active_view(core.last_active_view) end
    core.redraw = true
    return true
  elseif stroke == "backspace" or stroke == "ctrl+backspace"
      or stroke == "ctrl+v" or stroke == "cmd+v" then
    -- Backspace / word-delete / paste, all through the shared field.
    if self.search ~= "" or stroke == "ctrl+v" or stroke == "cmd+v" then
      self:edit_search(function(f) f:key(stroke) end)
    end
    return true
  elseif stroke == "return" or stroke == "keypad enter" then
    -- Open the top hit, the same way clicking its row would.
    local rows = (self.search ~= "" and self.results) or self.sessions
    local s = rows and rows[1]
    if s then
      self.searching = false
      require("core.studio").open_session(s.id)
    end
    return true
  end
  return false
end

function SidebarView:update()
  -- The same ceiling the drag honours, applied every frame. Only the drag
  -- enforced it, so a window made narrow after the fact kept the width it was
  -- dragged to: at 840px the rail took 420 of them and the conversation -- the
  -- thing this application is -- got the other half.
  local dest = self:get_target_size("x")
  if self.init_size then
    self.size.x = dest
    self.init_size = false
  else
    self:move_towards(self.size, "x", dest)
  end
  self:refresh()
  require("core.threadstore").tick()

  -- Focus is single-owner: once anything else takes it (a session opened, the
  -- composer clicked) the box stops swallowing keystrokes. The query text is
  -- left intact, so the results stay on screen until cleared with escape or ×.
  if self.searching and core.active_view ~= self then self.searching = false end

  -- Follow Chat/Code only for the legacy segmented rail, not a shell recents
  -- dock (self.shell_rail). The interim workspaces sidebar is gone.
  if not self.shell_rail then
    local active = core.active_view
    if active then
      if active.doc then self.tab = "code"
      elseif active == (core.studio and core.studio.view) then self.tab = "chat" end
    end
  end

  SidebarView.super.update(self)
end

function SidebarView:set_tab(tab)
  if self.tab == tab then return end
  self.tab = tab
  local studio = require "core.studio"
  studio.show_surface(tab)
  core.redraw = true
end

function SidebarView:on_mouse_moved(x, y, dx, dy)
  SidebarView.super.on_mouse_moved(self, x, y, dx, dy)
  local was = self.hover
  self.mouse = { x = x, y = y }
  local item = widgets.hit(self.hits, x, y)
  self.hover = item and (item.label or item.id) or nil
  if self.hover ~= was then core.redraw = true end
  self.cursor = item and "arrow" or "arrow"
end

function SidebarView:on_mouse_pressed(button, x, y, clicks)
  if SidebarView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local item = widgets.hit(self.hits, x, y)
  if item and item.action then item.action(); return true end
  return true
end

-- A title cut to fit a pixel width, on character boundaries, by bisection.
--
-- The previous loop shortened the string two BYTES at a time and measured
-- again, which cut an accented or CJK title part-way through a character and
-- then measured the invalid result -- and cost one font measurement per two
-- bytes per row per frame, so a session auto-titled from a pasted log ran that
-- loop thousands of times, forty rows deep, sixty times a second. The ellipsis
-- is part of what is fitted rather than appended afterwards, which is how the
-- finished label used to come out wider than the space it had just been fitted
-- to. A title that is not valid UTF-8 -- nothing stops one reaching the
-- database -- falls back to walking off continuation bytes, because
-- utf8.offset raises on one.
local function fit(font, text, room)
  if room <= 0 then return "" end
  if font:get_width(text) <= room then return text end
  local n = utf8.len(text)
  local function upto(chars)
    if n then
      return text:sub(1, (utf8.offset(text, chars + 1) or (#text + 1)) - 1)
    end
    local i = math.min(chars, #text)
    while i > 0 and common.is_utf8_cont(text:sub(i + 1, i + 1)) do i = i - 1 end
    return text:sub(1, i)
  end
  local lo, hi = 0, n or #text
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if font:get_width(upto(mid) .. "…") <= room then lo = mid else hi = mid - 1 end
  end
  return upto(lo) .. "…"
end

function SidebarView:draw()
  self:draw_background(style.background2)
  -- Cleared before the early return, not after it. Once the collapsing rail
  -- narrowed past this the draw bailed while self.hits still held the last
  -- full-width layout, so for the ten frames of the animation a click near the
  -- left edge opened a session in a rail that was no longer on screen.
  self.hits = {}
  if self.size.x < 20 then return end

  local font = style.font
  local lh = font:get_height() * config.line_height
  local pad = style.padding.x * 0.6
  local vpad = style.padding.y
  local x = self.position.x + pad
  local w = self.size.x - pad * 2
  local y = self.position.y + vpad - self.scroll.y

  local function add(hit, item) hit.item = item; self.hits[#self.hits + 1] = hit end

  local bh = widgets.height(font)
  local legacy = core.studio and core.studio.legacy

  -- ---- Chat / Code (legacy attach only) -----------------------------------
  if legacy then
    local halfw = (w - style.padding.x * widgets.GAP) / 2
    for i, tab in ipairs { { "chat", "Chat" }, { "code", "Code" } } do
      local bx = x + (i - 1) * (halfw + style.padding.x * widgets.GAP)
      local hovered = self.mouse and widgets.inside(
        { x = bx, y = y, w = halfw, h = bh }, self.mouse.x, self.mouse.y)
      local r = widgets.button(font, tab[2], bx, y,
        { w = halfw, active = self.tab == tab[1], hover = hovered })
      add(r, { label = tab[2], action = function() self:set_tab(tab[1]) end })
    end
    y = y + bh + vpad
  end

  if legacy and self.tab == "code" then
    local hov = self.mouse and widgets.inside(
      { x = x, y = y, w = w, h = bh }, self.mouse.x, self.mouse.y)
    add(widgets.button(font, "Open a file...", x, y,
          { w = w, hover = hov, align = "left" }),
        { label = "open", action = function() command.perform("core:find-file") end })
    y = y + bh + vpad
    common.draw_text(font, style.dim, "The tree is on the left.",
      "left", x + pad / 2, y, w, lh)
    self.content_height = (y + lh + self.scroll.y) - self.position.y
    self:draw_scrollbar()
    return
  end

  -- ---- New / Automations ---------------------------------------------------
  local gap = style.padding.x * widgets.GAP
  local halfw = (w - gap) / 2
  local hovered = self.mouse and widgets.inside(
    { x = x, y = y, w = halfw, h = bh }, self.mouse.x, self.mouse.y)
  add(widgets.button(font, "+  New", x, y,
        { w = halfw, hover = hovered, align = "left" }),
      { label = "New", action = function() command.perform("agent:new-session") end })
  local rx = x + halfw + gap
  local rhov = self.mouse and widgets.inside(
    { x = rx, y = y, w = halfw, h = bh }, self.mouse.x, self.mouse.y)
  -- "Automations", not "Prompts": that is what the store calls them and what
  -- the Run menu's pickers say (shell/automations.lua). "Prompts" read as the
  -- system prompt or a history, and nobody could say which.
  add(widgets.button(font, "Automations", rx, y,
        { w = halfw, hover = rhov }),
      { label = "Automations", command = "agent:run-recipe",
        action = function() command.perform("agent:run-recipe") end })
  y = y + bh + vpad * 1.5

  -- ---- Search -------------------------------------------------------------
  -- One flat field, the height of the buttons but recessed. Typing swaps
  -- Recents for live FTS results; an empty box falls back to Recents. The whole
  -- field is a hit that takes focus; the × clears the query. Registering the ×
  -- hit BEFORE the field's is what lets a click on it win the overlap, the same
  -- rule the row delete relies on -- widgets.hit answers with the first rect.
  local sh = bh
  local focused = self.searching and core.active_view == self
  renderer.draw_rect(x, y, w, sh, style.background)
  renderer.draw_rect(x, y + sh - 1, w, 1, focused and style.accent or style.divider)
  local q = self.search or ""
  local placeholder = (q == "")
  local cxw = font:get_width("×") + pad
  local shown = fit(font, placeholder and "Search chats" or q, w - pad * 2 - cxw)
  common.draw_text(font, placeholder and style.dim or style.text, shown,
    "left", x + pad / 2, y, w, sh)
  -- A still caret -- the rail keeps no per-frame timer and does not want one --
  -- sitting just after the query while the box is focused.
  if focused then
    local cx = x + pad / 2 + (placeholder and 0 or font:get_width(shown))
    renderer.draw_rect(cx, y + (sh - lh) / 2 + 2, math.max(1, SCALE), lh - 4,
      style.caret or style.text)
  end
  if not placeholder then
    local chov = self.mouse and widgets.inside(
      { x = x + w - cxw, y = y, w = cxw, h = sh }, self.mouse.x, self.mouse.y)
    common.draw_text(font, chov and style.text or style.dim, "×",
      "left", x + w - cxw + pad / 2, y, cxw, sh)
    add({ x = x + w - cxw, y = y, w = cxw, h = sh },
        { id = "search-clear",
          action = function() self:set_search(""); self:focus_search() end })
  end
  add({ x = x, y = y, w = w, h = sh },
      { id = "search", action = function() self:focus_search() end })
  y = y + sh + vpad * 1.5

  -- ---- Projects / Recents / Results ---------------------------------------
  -- One virtualized list over typed rows. Project rows carry a disclosure
  -- triangle, accent name, chat count, and a dot on the current one; their
  -- chats expand beneath, indented, otherwise identical to loose rows.
  -- Search flattens everything into plain results.
  local proj_mod = require "project"
  local cur_proj = proj_mod.current()
  local items = {}
  if self.search ~= "" then
    items[#items + 1] = { kind = "head", text = "Results" }
    for _, sess in ipairs(self.results) do
      items[#items + 1] = { kind = "sess", s = sess }
    end
    if #self.results == 0 then
      items[#items + 1] = { kind = "empty", text = "No matches" }
    end
  else
    if #self.projects > 0 then
      items[#items + 1] = { kind = "head", text = "Projects" }
      for _, g in ipairs(self.projects) do
        local open = self.expanded[g.name]
        if open == nil then open = (g.name == cur_proj) end
        items[#items + 1] = { kind = "proj", g = g, open = open }
        if open then
          for _, sess in ipairs(g.sessions) do
            items[#items + 1] = { kind = "sess", s = sess, indent = true }
          end
          if #g.sessions == 0 then
            items[#items + 1] = { kind = "empty", text = "(no chats yet)", indent = true }
          end
        end
      end
    end
    items[#items + 1] = { kind = "head",
      text = #self.projects > 0 and "Loose chats" or "Recents" }
    for _, sess in ipairs(self.sessions) do
      items[#items + 1] = { kind = "sess", s = sess }
    end
    if #self.sessions == 0 then
      items[#items + 1] = { kind = "empty", text = "No chats yet" }
    end
    -- The joined server's threads (BSTUD-81): the rows GET /threads gives,
    -- shaped and cleaned by lua/bmux/threadview.lua like the bmux cTUI's.
    local tstore = require "core.threadstore"
    if tstore.client() then
      items[#items + 1] = { kind = "head", text = "Threads" }
      for _, r in ipairs(tstore.rows) do items[#items + 1] = { kind = "thread", r = r } end
      items[#items + 1] = { kind = "newthread", text = "+  New thread" }
    end
  end

  -- Rows stop above the footer, or their rects swallow its click.
  local footer_top = self.position.y + self.size.y - lh - vpad * 2

  local list_top = y
  local n = #items
  local first = math.max(1, math.floor(self.scroll.y / lh) + 1)
  local current = bog.session and bog.session.id
  for i = first, n do
    local it = items[i]
    y = list_top + (i - first) * lh
    if y + lh > footer_top then break end
    local ind = it.indent and math.floor(lh * 0.8) or 0

    if it.kind == "head" then
      common.draw_text(font, style.dim, it.text, "left", x, y, w, lh)

    elseif it.kind == "empty" then
      common.draw_text(font, style.dim, it.text, "left", x + ind + pad / 2, y, w, lh)

    elseif it.kind == "thread" or it.kind == "newthread" then
      local r = it.r
      local hov = self.mouse and widgets.inside(
        { x = x, y = y, w = w, h = lh }, self.mouse.x, self.mouse.y)
      if hov then renderer.draw_rect(x, y, w, lh, style.line_highlight) end
      local text = r and require("core.threadstore").clean((r.glyph or " ") .. " " .. r.title
        .. (#(r.badges or {}) > 0 and ("  " .. table.concat(r.badges, " ")) or "")) or it.text
      common.draw_text(font, r and style.text or style.dim, fit(font, text, math.max(0, w - pad)),
        "left", x + pad / 2, y, w, lh)
      local tid = r and r.id
      add({ x = x, y = y, w = w, h = lh }, {
        id = tid and ("thread" .. tid) or "newthread", thread = tid,
        action = function()
          local tv = require("core.threadsview").open(tid)
          if not tid then tv:new_thread() end
        end,
      })

    elseif it.kind == "proj" then
      local g = it.g
      local hov = self.mouse and widgets.inside(
        { x = x, y = y, w = w, h = lh }, self.mouse.x, self.mouse.y)
      -- Recessed band: a project is a place, not a chat.
      renderer.draw_rect(x, y, w, lh, style.background)
      if hov then renderer.draw_rect(x, y, w, lh, style.line_highlight) end
      local tri = it.open and "\u{25be}" or "\u{25b8}"
      local cx0 = x + pad / 2
      common.draw_text(font, style.dim, tri, "left", cx0, y, lh, lh)
      cx0 = cx0 + font:get_width(tri) + pad / 2
      local is_cur = (g.name == cur_proj)
      if is_cur then
        common.draw_text(font, style.accent, "\u{25cf} ", "left", cx0, y, lh, lh)
        cx0 = cx0 + font:get_width("\u{25cf} ")
      end
      -- Count on the right; "+" (new chat here) claims the spot on hover.
      local count = tostring(#g.sessions)
      local cw = math.max(lh, widgets.width(font, "+"))
      if hov then
        local bx = x + w - cw
        local phov = self.mouse and widgets.inside(
          { x = bx, y = y, w = cw, h = lh }, self.mouse.x, self.mouse.y)
        local r = widgets.button(font, "+", bx, y, { w = cw, h = lh, hover = phov })
        add(r, { id = "pnew" .. g.name, action = function()
          proj_mod.switch(g.name)
          command.perform("agent:new-session")
          -- Name it now, while the thread is empty and you know what it is for.
          command.perform("agent:name-session")
        end })
      else
        common.draw_text(font, style.dim, count, "left",
          x + w - pad / 2 - font:get_width(count), y, w, lh)
      end
      -- label is TEXT NOT NULL DEFAULT '' in the store, so an unlabelled
      -- project has "" -- which is truthy in Lua, so `label or name` showed a
      -- blank row. Prefer a real label, fall back to the name, and never hand
      -- fit() a negative width on a narrow rail.
      local text = (g.label and g.label ~= "" and g.label) or g.name
      local label = fit(font, text, math.max(0, w - (cx0 - x) - cw - pad))
      common.draw_text(font, is_cur and style.accent or style.text, label,
        "left", cx0, y, w, lh)
      add({ x = x, y = y, w = w, h = lh }, {
        id = "proj" .. g.name,
        project = g,
        action = function()
          self.expanded[g.name] = not it.open
          core.redraw = true
        end,
      })

    else -- session row, loose or inside a project
      local sess = it.s
      local title = tostring(sess.title or "")
      if title == "" then title = "(untitled)" end
      local active = (sess.id == current)
      local hov = self.mouse and widgets.inside(
        { x = x, y = y, w = w, h = lh }, self.mouse.x, self.mouse.y)
      if active or hov then
        renderer.draw_rect(x, y, w, lh, active and style.selection or style.line_highlight)
      end
      if it.indent then
        -- Thread line tying a chat to its group.
        renderer.draw_rect(x + math.floor(ind / 2), y, math.max(1, math.floor(SCALE)),
          lh, style.divider)
      end
      local dw = math.max(lh, widgets.width(font, "Yes"))
      local label = fit(font, title, w - ind - pad * 2 - dw)
      common.draw_text(font, active and style.text or style.dim, label,
        "left", x + ind + pad / 2, y, w, lh)

      local armed = (self.confirm_delete == sess.id)
      if hov or armed then
        local bx = x + w - dw
        local dhov = self.mouse and widgets.inside(
          { x = bx, y = y, w = dw, h = lh }, self.mouse.x, self.mouse.y)
        local r = widgets.button(font, armed and "Yes" or "Del", bx, y, {
          w = dw, h = lh, hover = dhov, active = armed,
          tone = armed and (style.error or style.text) or nil,
        })
        add(r, {
          id = "del" .. tostring(sess.id),
          action = function()
            if self.confirm_delete == sess.id then
              self.confirm_delete = nil
              require("core.studio").delete_session(sess.id)
            else
              self.confirm_delete = sess.id
            end
            core.redraw = true
          end,
        })
      end
      add({ x = x, y = y, w = w, h = lh }, {
        id = "sess" .. tostring(sess.id),
        session = sess,
        action = function()
          self.confirm_delete = nil
          require("core.studio").open_session(sess.id)
        end,
      })
    end
    y = y + lh
  end

  self.content_height = (list_top + self.scroll.y - self.position.y)
    + n * lh + lh + vpad * 3

  -- ---- footer: who and what -----------------------------------------------
  local fy = self.position.y + self.size.y - lh - vpad
  renderer.draw_rect(self.position.x, fy - vpad, self.size.x, 1, style.divider)
  -- The model already shows in the composer (where it can be changed) and the
  -- status bar; a third copy here only made the screen busier. The footer is
  -- the way into settings, and says so.
  local hovf = self.mouse and widgets.inside(
    { x = x, y = fy, w = w, h = lh }, self.mouse.x, self.mouse.y)
  if hovf then renderer.draw_rect(x, fy, w, lh, style.line_highlight) end
  common.draw_text(font, hovf and style.text or style.dim, "Settings", "left", x + pad / 2, fy, w, lh)
  add({ x = x, y = fy, w = w, h = lh },
      { id = "model", action = function() command.perform("agent:settings") end })

  self:draw_scrollbar()
end

-- Move a chat between projects. The active chat drags its context with it,
-- the resume rule in reverse.
function SidebarView:move_session(s, project)
  pcall(bog.store.sess_set_project, s.id, project)
  if bog.session and bog.session.id == s.id then
    local proj = require "project"
    local target = project or proj.GLOBAL
    if not proj.switch(target) then proj.switch(proj.GLOBAL) end
  end
  s.project = project
  self:refresh(true)
  core.redraw = true
end

-- Right-click: chats move between projects, projects act on themselves,
-- the background offers the new-things.
require("core.contextmenu").add(SidebarView, function(self, x, y)
  local proj_mod = require "project"
  local item
  for _, h in ipairs(self.hits) do
    if widgets.inside(h, x, y) then item = h.item break end
  end
  local items = {}
  if item and item.session then
    local s = item.session
    local title = tostring(s.title or "")
    if title == "" then title = "(untitled)" end
    if #title > 30 then title = title:sub(1, 29) .. "\u{2026}" end
    items[#items + 1] = { heading = title }
    items[#items + 1] = { label = "Open", action = function()
      require("core.studio").open_session(s.id)
    end }
    items[#items + 1] = { heading = "Move to" }
    for _, g in ipairs(self.projects or {}) do
      local label = (g.label and g.label ~= "" and g.label) or g.name
      items[#items + 1] = { label = label, checked = s.project == g.name,
        action = function() self:move_session(s, g.name) end }
    end
    items[#items + 1] = { label = "Loose chats",
      checked = not s.project or s.project == "",
      action = function() self:move_session(s, nil) end }
    items[#items + 1] = { heading = "" }
    items[#items + 1] = { label = "Delete\u{2026}", action = function()
      self.confirm_delete = s.id
      core.log("click Yes on the row to confirm")
      core.redraw = true
    end }
  elseif item and item.project then
    local g = item.project
    items[#items + 1] = { heading = (g.label and g.label ~= "" and g.label) or g.name }
    items[#items + 1] = { label = "New chat here", action = function()
      proj_mod.switch(g.name)
      command.perform("agent:new-session")
    end }
    items[#items + 1] = { label = "Switch to this project",
      checked = proj_mod.current() == g.name,
      action = function()
        proj_mod.switch(g.name)
        core.log("project: %s", g.name)
      end }
  else
    items[#items + 1] = { label = "New chat", command = "agent:new-session" }
    items[#items + 1] = { label = "New project\u{2026}", command = "project:new" }
  end
  return items
end)

-- Registered from here, not studio.lua, so the rail owns its own command. The
-- sidebar instance is built later (studio.setup), so it is looked up at call
-- time rather than captured now.
command.add(nil, {
  ["agent:search-sessions"] = function()
    local sh = package.loaded["shell"]
    if sh and sh.attached then sh.switch("agent") end
    local sb = core.studio and core.studio.sidebar
    if sb then sb:focus_search() end
  end,
})

return SidebarView
