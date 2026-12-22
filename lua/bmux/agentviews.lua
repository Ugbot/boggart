-- Find an existing presentation of a runtime, including a worker's parent TUI.
local M={}
local function find(tree,agent,client)
  if tree.type=='leaf'then
    for _,view in ipairs(tree.views)do
      local other=view.kind=='agent'and client:find(view.agent_id)
      -- A worker shares its parent's terminal, so a team pane showing one
      -- worker must not count as the presentation of the parent or a sibling.
      if other and other.worker_incarnation~=nil then other=nil end
      if view.kind=='agent'and view.agent_id==agent.id
        or other and other.terminal_id==agent.terminal_id and other.terminal_generation==agent.terminal_generation
        or view.kind=='terminal'and view.terminal_id==agent.terminal_id and view.generation==agent.terminal_generation then
        return tree.id,view.id
      end
    end
  else local pane,view=find(tree.a,agent,client);if pane then return pane,view end;return find(tree.b,agent,client)end
end
function M.find(snapshot,agent,client)
  for _,workspace in ipairs(snapshot.workspaces)do for _,surface in ipairs(workspace.surfaces)do
    local pane,view=find(surface.tree,agent,client)
    if pane then return workspace,surface,pane,view end
  end end
end
-- Whether a surface tree still has a leaf with this pane id.
function M.has_leaf(tree,pane_id)
  if type(tree)~='table'then return false end
  if tree.type=='leaf'then return tree.id==pane_id end
  return M.has_leaf(tree.a,pane_id)or M.has_leaf(tree.b,pane_id)
end
-- The pane holding a view of exactly this agent id in one surface tree.
function M.exact(tree,agent_id)
  if tree.type=='leaf'then
    for _,view in ipairs(tree.views)do
      if view.kind=='agent'and view.agent_id==agent_id then return tree.id,view.id end
    end
    return
  end
  local pane,view=M.exact(tree.a,agent_id);if pane then return pane,view end
  return M.exact(tree.b,agent_id)
end
return M
