-- Studio's terminal-pane attention (BMUX-42): a bell or an OSC 9/777
-- notification from a pane the person is not looking at lights a ring round
-- the pane and its tab, and lands unread in the notification panel. Looking
-- at the pane (it is the active view of a focused window) marks it read.
--
-- The state is lua/terminal/attention.lua; this file is the Studio surface:
-- the ring, the tab hook, the panel and the commands.
--   attention:notifications       open the panel
--   attention:jump-to-unread      focus the pane of the newest unread one
--   attention:mark-all-read
local core = require 'core'
local common = require 'core.common'
local command = require 'core.command'
local keymap = require 'core.keymap'
local style = require 'core.style'
local View = require 'core.view'

local M = {}
M.state = require('terminal.attention').new()

local function ring_color() return style.attention or style.caret end

-- Is the person looking at this view? The active view, in a focused window.
local function looking(view)
  if core.active_view ~= view then return false end
  local focused = core.window_focused
  if focused == nil then focused = system.window_has_focus() end
  return focused ~= false
end
M.looking = looking

-- signal(view, event): a terminal event from view's pane. Only bells and
-- notifications ask for attention, and never from the pane in front of you.
function M.signal(view, event)
  local kind = event and event.type
  if kind ~= 'bell' and kind ~= 'notification' then return end
  if looking(view) then return end
  M.state:raise(view, { kind = kind, title = kind == 'notification' and event.title or nil,
    body = kind == 'notification' and event.body or nil })
  core.redraw = true
end

-- seen(view): called every frame by a pane; clears it while it is looked at
function M.seen(view)
  if looking(view) and M.state:mark_read(view) > 0 then core.redraw = true end
end

function M.unread(view) return M.state:unread(view) > 0 end

-- The ring: drawn inside the pane's edge so it never paints a neighbour.
function M.draw_ring(view)
  if not M.unread(view) then return end
  local x, y, w, h = view.position.x, view.position.y, view.size.x, view.size.y
  local t = math.max(2, math.floor(2 * SCALE + 0.5)); local c = ring_color()
  renderer.draw_rect(x, y, w, t, c); renderer.draw_rect(x, y + h - t, w, t, c)
  renderer.draw_rect(x, y, t, h, c); renderer.draw_rect(x + w - t, y, t, h, c)
end

-- focus(view): bring a pane forward in whichever node holds it
function M.focus(view)
  local node = view and core.root_view.root_node:get_node_for_view(view)
  if not node then return false end
  node:set_active_view(view); core.set_active_view(view)
  M.state:mark_read(view); core.redraw = true
  return true
end

function M.jump_to_unread()
  local item = M.state:latest_unread()
  return item ~= nil and M.focus(M.state:pane(item))
end

function M.mark_all_read()
  if M.state:mark_all_read() > 0 then core.redraw = true end
end

local function label(item)
  local pane = M.state:pane(item)
  local name = pane and pane.get_name and pane:get_name() or 'terminal'
  if item.kind == 'bell' then return name, 'rang the bell' end
  local text = item.title or ''
  if item.body and item.body ~= '' then text = text ~= '' and (text .. ': ' .. item.body) or item.body end
  return name, text ~= '' and text or 'notification'
end
M.label = label

-- The notification panel: newest first, a dot for unread. Click a row to go
-- to its pane; click its dot to toggle read/unread. Keys: up/down, return to
-- go, space to toggle; attention:mark-all-read from the palette.
local Panel = View:extend()
M.Panel = Panel
function Panel:new()
  Panel.super.new(self); self.scrollable = true; self.selected = 1
end
function Panel:get_name()
  local n = M.state:unread()
  return n > 0 and ('Notifications (' .. n .. ')') or 'Notifications'
end
function Panel:row_height() return style.font:get_height() + style.padding.y * 2 end
function Panel:rows() return M.state:list() end
function Panel:get_scrollable_size() return #self:rows() * self:row_height() + style.padding.y * 2 end
function Panel:row_at(x, y)
  local ox, oy = self:get_content_offset()
  local i = math.floor((y - oy - style.padding.y) / self:row_height()) + 1
  local rows = self:rows()
  if i < 1 or i > #rows then return nil end
  return i, rows[i], x - ox < style.padding.x + style.font:get_height()
end
function Panel:open(i)
  local item = self:rows()[i]; if not item then return false end
  return M.focus(M.state:pane(item))
end
function Panel:toggle(i)
  local item = self:rows()[i]; if not item then return end
  M.state:toggle(item.id); core.redraw = true
end
function Panel:on_mouse_pressed(button, x, y, clicks)
  if Panel.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local i, _, on_dot = self:row_at(x, y)
  if not i then return end
  self.selected = i
  if on_dot then self:toggle(i) else self:open(i) end
  return true
end
function Panel:draw()
  self:draw_background(style.background)
  local ox, oy = self:get_content_offset()
  local h, dot = self:row_height(), style.font:get_height()
  local rows = self:rows()
  if #rows == 0 then
    common.draw_text(style.font, style.dim, 'No notifications', 'left',
      ox + style.padding.x, oy + style.padding.y, self.size.x, h)
  end
  for i, item in ipairs(rows) do
    local y = oy + style.padding.y + (i - 1) * h
    if i == self.selected then renderer.draw_rect(self.position.x, y, self.size.x, h, style.line_highlight) end
    local d = math.max(4, math.floor(dot / 3))
    local dx, dy = ox + style.padding.x + (dot - d) / 2, y + (h - d) / 2
    if item.read then
      renderer.draw_rect(dx, dy, d, 1, style.dim); renderer.draw_rect(dx, dy + d - 1, d, 1, style.dim)
      renderer.draw_rect(dx, dy, 1, d, style.dim); renderer.draw_rect(dx + d - 1, dy, 1, d, style.dim)
    else
      renderer.draw_rect(dx, dy, d, d, ring_color())
    end
    local name, text = label(item)
    local x = ox + style.padding.x * 2 + dot
    x = common.draw_text(style.font, item.read and style.dim or style.accent, name, 'left', x, y, 0, h)
    common.draw_text(style.font, item.read and style.dim or style.text, '  ' .. text, 'left', x, y, 0, h)
  end
  self:draw_scrollbar()
end

function M.open_panel()
  for _, view in ipairs(core.root_view.root_node:get_children()) do
    if view:is(Panel) then return M.focus(view) and view end
  end
  local panel = Panel()
  core.root_view:get_primary_node():add_view(panel)
  core.set_active_view(panel)
  return panel
end

command.add(nil, {
  ['attention:notifications'] = function() M.open_panel() end,
  ['attention:jump-to-unread'] = function() M.jump_to_unread() end,
  ['attention:mark-all-read'] = function() M.mark_all_read() end,
})
command.add(Panel, {
  ['attention:panel-open'] = function() local v = core.active_view; v:open(v.selected) end,
  ['attention:panel-toggle'] = function() local v = core.active_view; v:toggle(v.selected) end,
  ['attention:panel-up'] = function() local v = core.active_view; v.selected = math.max(1, v.selected - 1) end,
  ['attention:panel-down'] = function()
    local v = core.active_view; v.selected = math.min(math.max(1, #v:rows()), v.selected + 1)
  end,
  ['attention:panel-mark-all-read'] = function() M.mark_all_read() end,
})
-- cmd+shift+u jumps to the newest unread pane, as in other terminal multiplexers.
keymap.add {
  ['cmd+shift+u'] = 'attention:jump-to-unread',
  ['cmd+shift+i'] = 'attention:notifications',
  ['return'] = 'attention:panel-open', ['space'] = 'attention:panel-toggle',
  ['up'] = 'attention:panel-up', ['down'] = 'attention:panel-down',
}
return M
