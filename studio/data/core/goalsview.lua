-- goalsview.lua -- a stored goal in a Studio tab (BSWARM-15): its workers,
-- the input they need from a person and their review evidence.
--
-- The selection is the goal's own, kept on the serve (GET/POST
-- /goals/:id/nav), and this tab draws and moves it through the same
-- controller the bmux cTUI uses (lua/bmux/goalpane.lua). A worker selected in
-- bmux is the one selected here, and "back" after answering an ask lands on
-- the same review evidence wherever it is pressed.
--
-- Keyboard: j/k (or Up/Down) move, a jumps to the next input needed, b goes
-- back to the review evidence the jump left, Enter opens the row's thread.
-- Pointer: a click selects the row under it.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local store = require "core.threadstore"
local TV = require "bmux.threadview"
local Pane = require "bmux.goalpane"

local GoalsView = View:extend()

function GoalsView:new()
  GoalsView.super.new(self)
  self.scrollable = true
  self.row_hits = {}
  self.gindex = 1
  self.pane = Pane.new { surface = "studio", on_change = function() core.redraw = true end }
end

function GoalsView:get_name()
  return self.pane.goal_id and ("Goal " .. store.clean(self.pane.goal_id)) or "Goals"
end

-- The joined serve's client: the one core.threadstore keeps (nil when not joined).
function GoalsView:client()
  local c = store.client()
  self.pane.client = c
  return c
end

function GoalsView:load()
  if not self:client() then self.pane.error = "Join a bmux server (Bmux workspace) to see its goals"; return end
  if self.pane.goal_id then self.pane:refresh(nil, system.get_time()) else self.pane:load_goals() end
end

function GoalsView:open_goal(id)
  if not self:client() then return end
  self.pane:open(id)
end

-- the row's thread, where its ask is answered and its diff read
function GoalsView:open_row()
  local r = self.pane:selected()
  if r and type(r.thread_id) == "string" then require("core.threadsview").open(r.thread_id); return true end
  return false
end

function GoalsView:key(name)
  if not self:client() then return false end
  if not self.pane.goal_id then
    local goals = self.pane.goals
    if name == "j" or name == "down" then self.gindex = math.min(math.max(1, #goals), self.gindex + 1)
    elseif name == "k" or name == "up" then self.gindex = math.max(1, self.gindex - 1)
    elseif name == "return" and goals[self.gindex] then self:open_goal(goals[self.gindex].id)
    elseif name == "R" then self.pane:load_goals()
    else return false end
    core.redraw = true
    return true
  end
  if name == "return" then return self:open_row() end
  if name == "escape" then self.pane.goal_id, self.pane.nav = nil, nil; self.pane:load_goals(); return true end
  return self.pane:key(name)
end

-- j and k reach a view that is not a text field through shell/modal.lua, as this.
function GoalsView:on_spine_scroll(lines) self:key(lines > 0 and "j" or "k") end

function GoalsView:on_text_input(text)
  if self:key(text) then core.redraw = true end
end

function GoalsView:update()
  if self.pane.goal_id and self.pane.client then self.pane:tick(system.get_time()) end
  GoalsView.super.update(self)
end

local KIND_COLOR = { goal = "accent", worker = "text", attention = "warn", evidence = "good" }

function GoalsView:draw()
  self:draw_background(style.background)
  self.row_hits = {}
  local code = style.code_font
  local lh = code:get_height() * config.line_height
  local pad, vpad = style.padding.x, style.padding.y
  local _, oy = self:get_content_offset()
  local x0 = self.position.x + pad
  local right = self.position.x + self.size.x - pad
  local y = oy + vpad
  local function line(text, color, sel, back, index)
    if sel then renderer.draw_rect(self.position.x, y, self.size.x, lh, style.selection) end
    local mark = sel and "> " or (back and "< " or "  ")
    common.draw_text(code, color, mark .. TV.clean_text(text), "left", x0, y, right - x0, lh)
    if index then self.row_hits[#self.row_hits + 1] = { y = y, h = lh, index = index } end
    y = y + lh
  end
  if self.pane.error then line(self.pane.error, style.error) end
  if not self.pane.goal_id then
    local goals = self.pane.goals
    if #goals == 0 then line("No stored goals (/until <task> starts one).", style.dim) end
    for i, g in ipairs(goals) do
      line(string.format("%s  %-12s %s", tostring(g.id), tostring(g.status), tostring(g.title)), style.text, i == self.gindex, false, i)
    end
  else
    local nav = self.pane.nav
    if not nav then line("Loading...", style.dim)
    else
      for i, r in ipairs(nav.rows or {}) do
        line(string.rep("  ", tonumber(r.depth) or 0) .. tostring(r.text),
          style[KIND_COLOR[r.kind] or "text"] or style.text, r.key == nav.selected, r.key == nav.return_to, i)
      end
      y = y + vpad
      common.draw_text(style.font, style.dim, "j/k move  a next input needed  b back to review  Enter open thread  Esc goals",
        "left", x0, y, right - x0, lh)
      y = y + lh
    end
  end
  self.scroll_h = y - oy + vpad
end

function GoalsView:get_scrollable_size() return self.scroll_h or self.size.y end

-- index_at(y) -> the row drawn at y, or nil
function GoalsView:index_at(y)
  for _, h in ipairs(self.row_hits) do if y >= h.y and y < h.y + h.h then return h.index end end
end

function GoalsView:on_mouse_pressed(button, x, y, clicks)
  if GoalsView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local i = self:index_at(y)
  if not i then return true end
  if self.pane.goal_id then
    self.pane:click(i)
  else
    self.gindex = i
    if clicks and clicks > 1 and self.pane.goals[i] then self:open_goal(self.pane.goals[i].id) end
  end
  core.redraw = true
  return true
end

function GoalsView.open(goal_id)
  local v = GoalsView.instance
  if v then
    local node = core.root_view.root_node:get_node_for_view(v)
    if node then node:set_active_view(v) else core.root_view:get_primary_node():add_view(v) end
  else
    v = GoalsView()
    GoalsView.instance = v
    core.root_view:get_primary_node():add_view(v)
  end
  core.set_active_view(v)
  if goal_id then v:open_goal(goal_id) else v:load() end
  return v
end

function GoalsView:try_close(do_close)
  if GoalsView.instance == self then GoalsView.instance = nil end
  return GoalsView.super.try_close(self, do_close)
end

local command = require "core.command"
local keymap = require "core.keymap"
command.add(nil, { ["goals:open"] = function() GoalsView.open() end })
-- lite routes non-text keys through the keymap to commands only
command.add(GoalsView, {
  ["goals:next"] = function() core.active_view:key("down") end,
  ["goals:previous"] = function() core.active_view:key("up") end,
  ["goals:open-row"] = function() core.active_view:key("return") end,
  ["goals:back-to-list"] = function() core.active_view:key("escape") end,
})
keymap.add {
  ["down"] = "goals:next", ["up"] = "goals:previous",
  ["return"] = "goals:open-row", ["escape"] = "goals:back-to-list",
}

return GoalsView
