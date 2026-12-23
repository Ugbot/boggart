-- popout.lua -- a view in its own OS window (BSTUD-100).
--
--   local popout = require "core.popout"
--   local id = popout.open(view, { on_close = function(view) ... end, place = "threads" })
--   popout.close(id)
--
-- A pop-out window holds one view, not a second RootView: no splits, tabs,
-- status bar or command line of its own. The view is the same object type it
-- would be in the main window, it runs on the same frame loop and reads the
-- same stores, so it stays live without any syncing of its own.
--
-- The C side draws every window through the main window's renderer
-- (studio/src/renderer.h); renderer.select_window(id) points a frame at a
-- pop-out. core.step routes an event here when system.event_window() names a
-- pop-out, and calls M.update and M.draw after the main window's own.
--
-- core.active_view stays a view of the main window. Code across the studio
-- looks the active view up in core.root_view's node tree, and a view that is in
-- no node would make those lookups fail. So a pop-out's view is made active
-- only for the length of one event it receives -- long enough for the keymap
-- and the view's own handlers to see it -- and the main window's view is put
-- back afterwards, unless the handler moved focus somewhere else on purpose.
local core = require "core"

local M = { windows = {}, places = {} }   -- windows[id] = { id, view, on_close, title, place }

-- Where a kind of pop-out was last left. A window that reopened at the default
-- spot every time would have to be dragged back to the second monitor each
-- time. Kept in memory and, when a store is open, under studio.popout.<place>
-- so it survives a restart. C refuses a place that is no longer on any display.
local function place_key(place) return "studio.popout." .. place end

function M.saved_place(place)
  if not place then return nil end
  local g = M.places[place]
  if not g and bog and bog.store and bog.store.kv_get then
    local raw = bog.store.kv_get(place_key(place))
    local x, y, w, h = tostring(raw or ""):match("^(%-?%d+),(%-?%d+),(%d+),(%d+)$")
    if x then g = { tonumber(x), tonumber(y), tonumber(w), tonumber(h) }; M.places[place] = g end
  end
  return g
end

local function remember_place(w)
  if not w.place then return end
  local x, y, width, height = system.window_geometry(w.id)
  if not x then return end
  M.places[w.place] = { x, y, width, height }
  if bog and bog.store and bog.store.kv_set then
    pcall(bog.store.kv_set, place_key(w.place), string.format("%d,%d,%d,%d", x, y, width, height))
  end
end

function M.owns(id) return id ~= nil and M.windows[id] ~= nil end

function M.count()
  local n = 0
  for _ in pairs(M.windows) do n = n + 1 end
  return n
end

-- The window that holds `view`, or nil.
function M.window_of(view)
  for id, w in pairs(M.windows) do if w.view == view then return id end end
end

-- open(view, opts) -> window id | nil, err. opts.on_close(view) runs once,
-- after the window is gone, however it was closed. opts.place names the kind
-- of pop-out whose last place and size this one opens with.
function M.open(view, opts)
  opts = opts or {}
  local title = view.get_name and view:get_name() or ""
  local g = M.saved_place(opts.place)
  local id, err
  if g then id, err = system.open_window(title, g[1], g[2], g[3], g[4])
  else id, err = system.open_window(title) end
  if not id then return nil, err end
  M.windows[id] = { id = id, view = view, on_close = opts.on_close, title = title, place = opts.place }
  core.redraw = true
  return id
end

-- At quit the windows go with the process and M.close never runs for them,
-- so their places are taken here.
function M.remember_all()
  for _, w in pairs(M.windows) do remember_place(w) end
end

function M.close(id)
  local w = M.windows[id]
  if not w then return false end
  remember_place(w)
  M.windows[id] = nil
  system.close_window(id)
  core.redraw = true
  if w.on_close then core.try(w.on_close, w.view) end
  return true
end

local function dispatch(view, type, ...)
  local keymap = require "core.keymap"
  if type == "keypressed" then
    local handled, suppress_text = keymap.on_key_pressed(...)
    if suppress_text == nil then return handled end
    return suppress_text
  elseif type == "keyreleased" then keymap.on_key_released(...)
  elseif type == "textinput" then view:on_text_input(...)
  elseif type == "textediting" then if view.on_text_editing then view:on_text_editing(...) end
  elseif type == "mousemoved" then view:on_mouse_moved(...)
  elseif type == "mousepressed" then view:on_mouse_pressed(...)
  elseif type == "mousereleased" then view:on_mouse_released(...)
  elseif type == "mousewheel" then view:on_mouse_wheel(...)
  elseif type == "focus" then
    local focused = ...
    -- The window losing focus reports before the one gaining it, so moving
    -- between our own windows still ends focused; leaving the app does not.
    core.window_focused = focused
    if not focused then keymap.clear_modifiers() end
  end
  return false
end

-- on_event(id, type, ...) -> what core.on_event returns: whether a keypress
-- was consumed by a binding (so the text it would type is dropped).
function M.on_event(id, type, ...)
  local w = M.windows[id]
  if not w then return false end
  if type == "windowclosed" then M.close(id); return false end
  local view, prev = w.view, core.active_view
  core.active_view = view
  local ok, res = pcall(dispatch, view, type, ...)
  if core.active_view == view then core.active_view = prev end
  if not ok then error(res, 0) end
  return res
end

-- Every frame, like core.root_view:update(): views animate and poll in update.
function M.update()
  for id, w in pairs(M.windows) do
    local ok = renderer.select_window(id)
    if ok then
      local width, height = renderer.get_size()
      local v = w.view
      v.position.x, v.position.y = 0, 0
      v.size.x, v.size.y = width, height
      core.try(v.update, v)
      local title = v.get_name and v:get_name() or ""
      if title ~= w.title then system.set_window_title(title, id); w.title = title end
    end
  end
  renderer.select_window(0)
end

-- Draws each pop-out in a frame of its own. The damage cache is per window, so
-- a pop-out whose view drew the same as last time presents nothing.
function M.draw()
  for id, w in pairs(M.windows) do
    if renderer.select_window(id) then
      local width, height = renderer.get_size()
      renderer.begin_frame()
      core.clip_rect_stack[1] = { 0, 0, width, height }
      renderer.set_clip_rect(0, 0, width, height)
      core.try(w.view.draw, w.view)
      renderer.end_frame()
    end
  end
  renderer.select_window(0)
end

return M
