-- core/workspacetabs.lua -- the studio's horizontal variant of the workspace
-- sidebar (BMUX-43): one row over the panes, "▸1 Checkout ⎇side/x● !1  2
-- Docs", a click on a tab selects that workspace on the server. It is the
-- cTUI's Ctrl-B B line: bmux.workspaceview's tabs, drawn unchanged, so the
-- two cannot drift. It shares the sidebar's metadata source.
local core = require "core"
local View = require "core.view"
local style = require "core.style"
local common = require "core.common"
local WV = require "bmux.workspaceview"
local Sidebar = require "core.workspacesidebar"

local Tabs = Sidebar:extend()

function Tabs:get_name() return "Workspace tabs" end

-- layout(cols) -> line, spans: workspaceview's tabs at that width
function Tabs:layout(cols)
  local model = self:model()
  if not model then return WV.take("No terminals: open one, or join a server layout", cols), {} end
  return WV.tabs(model, cols)
end

function Tabs:update()
  local _, lh = self:cell()
  local want = self.visible and (lh + style.padding.y * 2) or 0
  if self.size.y ~= want then self.size.y = want; core.redraw = true end
  View.update(self)
end

function Tabs:draw()
  if not self.visible or self.size.y <= 0 then return end
  self:draw_background(style.background2 or style.background)
  local s = self.workspace.session
  if s and s.client and s.client.status == "live" then self.meta:tick() end
  local cols = self:cols()
  self.line, self.spans = self:layout(cols)
  local cw, lh = self:cell()
  local x, y = self.position.x + style.padding.x, self.position.y + style.padding.y
  local model = self:model()
  for _, span in ipairs(self.spans) do
    local row = model and model.rows[span.row]
    if row and row.selected then
      renderer.draw_rect(x + span.from * cw, y, (span.to - span.from) * cw, lh, style.line_highlight or style.selection)
    end
  end
  common.draw_text(style.code_font, style.text, self.line, "left", x, y, self.size.x - style.padding.x * 2, lh)
end

-- the workspace row under an x coordinate, nil between tabs
function Tabs:tab_at(x)
  local cw = self:cell()
  local col = math.floor((x - self.position.x - style.padding.x) / cw)
  return col >= 0 and WV.tab_at(self.spans, col) or nil
end

function Tabs:on_mouse_pressed(button, x, y)
  if button ~= "left" or not self.visible then return end
  local row = self:tab_at(x)
  local model = row and self:model()
  local target = model and model.rows[row]
  local s = self.workspace.session
  if target and s and not target.selected then
    s:command("workspace_select", { workspace_id = target.id })
  end
  return true
end

return Tabs
