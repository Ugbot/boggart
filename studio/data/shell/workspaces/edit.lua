-- shell/workspaces/edit.lua -- the EDIT workspace: file tree (left) + the editor
-- (buffers) in the centre. With per-workspace content isolation (shell.switch),
-- this leaf holds ONLY editor buffers -- no conversation tab -- so it reads as a
-- real code editor. Open files from the tree or Ctrl-P.
local core = require "core"
local DocView = require "core.docview"

local M = {}

function M.enter()
  require("shell").set_docks("edit")
  -- activate a buffer if one is open; otherwise the leaf shows the splash and
  -- you open a file from the tree or Ctrl-P.
  -- A restored split has already focused the pane that had focus when EDIT
  -- was left; keep it rather than pulling focus back to the first pane.
  local owner = core.root_view.root_node:get_node_for_view(core.active_view)
  if owner and not owner.locked and core.active_view:is(DocView) then return end
  local node = core.root_view:get_primary_node()
  local doc
  for _, v in ipairs(node.views) do
    if getmetatable(v) == DocView then doc = v end
  end
  if doc then
    node:set_active_view(doc)
    core.set_active_view(doc)
  end
end

function M.leave()
  require("shell").set_docks(nil)
end

return M
