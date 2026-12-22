-- shell/workspaces/fleet.lua -- the FLEET workspace: the swarm roster.
-- Uses SwarmView.ensure() so this workspace and `agent:swarm` / `swarm:open`
-- are one view on one scheduler, not two rosters over the same fleet.
local core = require "core"

local M = {}

function M.enter()
  require("shell").set_docks("fleet")
  local ok, SwarmView = pcall(require, "core.swarmview")
  if not ok then return end
  local view = SwarmView.ensure()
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
