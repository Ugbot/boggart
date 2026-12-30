-- Server-side attention for Fleet agents (BMUX-42): which agent the person is
-- looking at, so a pane that is already in front of them neither rings nor
-- pops an OS notification, and an agent that needed them stops needing them
-- once its view becomes the focused pane.
--
-- "Looking at" is the layout's own answer: the active view of the focused
-- pane on the selected surface of the selected workspace, and only while a
-- layout client is attached whose window may be in front: a client that
-- reported its window unfocused (POST /layout/focus, lua/bmux/viewers.lua)
-- does not count. With no such client, nobody is looking.
local M = {}
local A = {}; A.__index = A

local function find(items, id)
  for _, item in ipairs(items or {}) do if item.id == id then return item end end
end
local function node(tree, id)
  if not tree then return nil end
  if tree.id == id then return tree end
  return node(tree.a, id) or node(tree.b, id)
end

-- focused_view(snapshot) -> the layout view in front of the person, or nil
function M.focused_view(snapshot)
  if type(snapshot) ~= 'table' then return nil end
  local w = find(snapshot.workspaces, snapshot.selected_workspace_id)
  local s = w and find(w.surfaces, w.selected_surface_id)
  local leaf = s and node(s.tree, s.focused_pane_id)
  return leaf and find(leaf.views, leaf.active_view_id)
end

-- install(control, {sink=}) -> attention. control carries layout, server,
-- fleet (lua/control.lua); layout may be replaced by a restore, so it is
-- read on every question rather than captured.
function M.install(control, opts)
  opts = opts or {}
  local self = setmetatable({ control = control, registry = control.fleet.registry }, A)
  self.notifier = require('notifier').new { sink = opts.sink, debounce = opts.debounce, clock = opts.clock,
    focused = function(rec) return self:is_focused(rec) end }
  -- clear what is already in front of the person before notifying: observers
  -- run in no set order, so the notifier also asks is_focused itself
  self.registry:watch('attention', function() self:clear_focused() end)
  self.notifier:observe(self.registry)
  -- an inbox ask nobody has answered after a while: the desktop, and every
  -- client of GET /events (a browser page shows it with its own Notification)
  if bog and bog.events then
    self.inbox = require('notifier').inbox { sink = opts.sink, after = opts.inbox_after,
      emit = function(n) bog.events.emit('inbox:waiting', n) end }:observe(bog.events)
  end
  require('bmux.server').on_changed = function() self:clear_focused() end
  return self
end

function A:viewer_attached()
  local c = self.control
  return c.layout and c.server and require('bmux.viewers').of(c.server):viewing(c.layout.host_id)
end

function A:focused_view()
  if not self:viewer_attached() then return nil end
  return M.focused_view(self.control.layout:snapshot())
end

function A:is_focused(rec, view)
  view = view or self:focused_view()
  if not view or not rec then return false end
  if view.kind == 'agent' then return view.agent_id == rec.id end
  -- the agent's own terminal opened as a plain terminal view
  local s = self.control.fleet.sessions and self.control.fleet.sessions[rec.id]
  return view.kind == 'terminal' and s ~= nil and s.entry ~= nil and s.entry.id == view.terminal_id
end

function A:clear_focused()
  if self.clearing then return end
  -- Fleet changes on every chunk of agent output; only build a layout
  -- snapshot when something is actually flagged
  local any = false
  for _, id in ipairs(self.registry.order) do
    local rec = self.registry.agents[id]
    if rec and (rec.attention == true or rec.unread == true) then any = true; break end
  end
  if not any then return end
  local view = self:focused_view()
  if not view then return end
  -- seen() notifies observers, this one included: do not recurse
  self.clearing = true
  local ok, why = pcall(function()
    for _, id in ipairs(self.registry.order) do
      local rec = self.registry.agents[id]
      if rec and (rec.attention == true or rec.unread == true) and self:is_focused(rec, view) then self.registry:seen(id) end
    end
  end)
  self.clearing = false
  if not ok then error(why, 0) end
end

function A:close()
  self.registry:watch('attention', nil); self.notifier:close()
  if self.inbox then self.inbox:close(); self.inbox = nil end
  local server = require('bmux.server')
  if server.on_changed then server.on_changed = nil end
end
return M
