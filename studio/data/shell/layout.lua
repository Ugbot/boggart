-- shell/layout.lua -- the content subtree's shape, captured and rebuilt.
--
-- A workspace switch keeps the split geometry of the workspace it leaves:
-- capture() records the shape with the LIVE view objects as tabs, so an unsaved
-- buffer or a running view comes back as itself, not a copy. Per-project
-- persistence (docs/studio-panels.md section 5) is meant to map this same shape
-- to plain data rather than grow a second serializer.
--
-- A shape mirrors the Node tree, docks excluded (they re-attach on their own):
--
--   { type = "hsplit", divider = 0.5,
--     a = { type = "leaf", active = 1, tabs = { <tab>, ... } },
--     b = { type = "leaf", active = 1, tabs = {} } }
--
-- An empty leaf is kept, not pruned: a pane the user split off and left on the
-- splash is part of the geometry, and a pane whose file has gone degrades to an
-- empty pane rather than reshaping the layout around the hole.
local core = require "core"

local M = {}

M.VERSION = 1

local function is_empty_view(v)
  local EmptyView = require("core.rootview").EmptyView
  return v:is(EmptyView)
end

-- Shape of `node` (a content subtree). tab(view) -> tab | nil; the default
-- keeps the view itself. EmptyView placeholders never become tabs.
function M.capture(node, tab)
  if node.type == "leaf" then
    local tabs, active = {}, nil
    for _, v in ipairs(node.views) do
      if not is_empty_view(v) then
        local t = tab and tab(v) or (not tab and v) or nil
        if t ~= nil then
          tabs[#tabs + 1] = t
          if v == node.active_view then active = #tabs end
        end
      end
    end
    return { type = "leaf", active = active or (#tabs > 0 and #tabs or nil), tabs = tabs }
  end
  return { type = node.type, divider = node.divider,
           a = M.capture(node.a, tab), b = M.capture(node.b, tab) }
end

-- The same shape with every tab passed through fn (nil drops the tab, and the
-- leaf's active index follows the surviving tab it pointed at).
function M.map(shape, fn)
  if type(shape) ~= "table" then return nil end
  if shape.type == "leaf" then
    local tabs, active = {}, nil
    for i, t in ipairs(shape.tabs or {}) do
      local out = fn(t)
      if out ~= nil then
        tabs[#tabs + 1] = out
        if i == shape.active then active = #tabs end
      end
    end
    return { type = "leaf", active = active or (#tabs > 0 and 1 or nil), tabs = tabs }
  end
  if shape.type ~= "hsplit" and shape.type ~= "vsplit" then return nil end
  local a, b = M.map(shape.a, fn), M.map(shape.b, fn)
  if not a then return b end
  if not b then return a end
  return { type = shape.type, divider = tonumber(shape.divider) or 0.5, a = a, b = b }
end

-- Every tab in tree order.
function M.tabs(shape, out)
  out = out or {}
  if type(shape) ~= "table" then return out end
  if shape.type == "leaf" then
    for _, t in ipairs(shape.tabs or {}) do out[#out + 1] = t end
  else
    M.tabs(shape.a, out); M.tabs(shape.b, out)
  end
  return out
end

-- Number of leaves: how many panes the shape has.
function M.leaf_count(shape)
  if type(shape) ~= "table" then return 0 end
  if shape.type == "leaf" then return 1 end
  return M.leaf_count(shape.a) + M.leaf_count(shape.b)
end

-- Rebuild a live shape (tabs are views) into `leaf`, a single content leaf the
-- caller has already emptied. Splits go through Node:split so the tree stays a
-- tree the shared bmux model built; only the ratio is set by hand.
function M.build(leaf, shape)
  local EmptyView = require("core.rootview").EmptyView
  if shape.type == "leaf" then
    leaf.views = {}
    for _, v in ipairs(shape.tabs or {}) do leaf.views[#leaf.views + 1] = v end
    if #leaf.views == 0 then leaf.views = { EmptyView() } end
    leaf.active_view = leaf.views[shape.active or 1] or leaf.views[1]
    return
  end
  -- right/down keep the existing content in `a` and the new leaf in `b`,
  -- which is the order the shape records.
  leaf:split(shape.type == "hsplit" and "right" or "down")
  leaf:set_divider(tonumber(shape.divider) or 0.5)
  M.build(leaf.a, shape.a)
  M.build(leaf.b, shape.b)
end

return M
