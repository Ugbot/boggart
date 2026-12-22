-- shell/workspaces/agent.lua -- the AGENT workspace: the conversation plus the
-- recents rail (legacy SidebarView, Chat/Code stripped). Sessions are also in
-- the Agent menu; the rail is the same list you can click without a picker.
local core = require "core"

local M = {}

function M.enter()
  require("shell").set_docks("agent")
  local studio = package.loaded["core.studio"]
  local view = studio and studio.view
  if not view then return end
  -- The view may sit in any pane of a restored split, not only the first;
  -- adding it to the first as well would put one view in two panes.
  local node = core.root_view.root_node:get_node_for_view(view)
  if not node then
    node = core.root_view:get_primary_node()
    node:add_view(view)
  end
  node:set_active_view(view)
  core.set_active_view(view)
end

function M.leave()
  require("shell").set_docks(nil)
end

return M
