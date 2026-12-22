-- shell/layout.lua -- the content subtree's shape, captured and rebuilt.
--
-- One serializer with two callers (docs/studio-panels.md sections 2 and 5):
--
--   * a workspace switch keeps the split geometry of the workspace it leaves.
--     capture() records the shape with the LIVE view objects as tabs, so an
--     unsaved buffer or a running view comes back as itself, not a copy.
--   * per-project persistence maps that same shape through describe() into
--     plain data, stores it, and maps it back through restore() on load.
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

-- ---------------------------------------------------------------------------
-- persistence: views <-> plain data
-- ---------------------------------------------------------------------------

-- What a view becomes on disk, or nil when it cannot be brought back. Only
-- views with a stable way back are saved: a file by its path, and the one
-- conversation view. Terminals live in BMUX, whose own persistence is separate.
function M.describe(view)
  local studio = package.loaded["core.studio"]
  if studio and view == studio.view then return { view = "agent" } end
  -- A buffer view (editor or Markdown preview) with a file behind it. An
  -- unnamed buffer has nowhere to come back from, so it is not saved.
  local doc = view.doc
  local okm, MarkdownView = pcall(require, "core.markdownview")
  if doc and doc.filename and (view:is(require "core.docview")
      or (okm and MarkdownView and view:is(MarkdownView))) then
    return { view = "doc", path = system.absolute_path(doc.filename) or doc.filename }
  end
  return nil
end

-- A tab's live view, or nil. A file that has gone is noted, never an error.
function M.restore(tab)
  if type(tab) ~= "table" then return nil end
  if tab.view == "agent" then
    local studio = package.loaded["core.studio"]
    return studio and studio.view or nil
  end
  if tab.view == "doc" and type(tab.path) == "string" then
    if not system.get_file_info(tab.path) then
      core.log("layout: %s is gone; its pane opens empty", tab.path)
      return nil
    end
    local ok, doc = pcall(core.open_doc, tab.path)
    if not ok or not doc then return nil end
    -- core.open_doc returns the buffer already open for this path, so a file
    -- shown in two panes is still one buffer with two views.
    local RootView = require "core.rootview"
    return RootView.view_class_for(doc)(doc)
  end
  return nil
end

function M.encode(t) return bog.json.encode(t) end

function M.decode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, t = pcall(bog.json.decode, s)
  if not ok or type(t) ~= "table" or t.version ~= M.VERSION then return nil end
  return t
end

-- ---------------------------------------------------------------------------
-- per-project layouts
-- ---------------------------------------------------------------------------
--
-- Stored in the key/value store under studio.layout.<project>, one entry per
-- project (global included, so someone who never names a project still gets
-- their layout back). Every workspace except BMUX is saved: BMUX keeps its own
-- live tree and its persistence is the BMUX layout's job.

M.SAVE_INTERVAL = 2 -- seconds between change checks; a save happens only on change

M._saved = {} -- project -> last encoded layout written (or read) for it

function M.key(project) return "studio.layout." .. tostring(project) end

local function current_project()
  local ok, proj = pcall(require, "project")
  return ok and proj.current() or "global"
end

-- The live shape of one workspace, wherever it currently is: the window for the
-- current workspace, the stash for the others. nil for a workspace that keeps
-- its own live tree (BMUX).
local function keeps_own_tree(name)
  local ok, ws = pcall(require, "shell.workspaces." .. name)
  return ok and type(ws) == "table" and ws.preserve_layout
end

local function live_shape(shell, name)
  if keeps_own_tree(name) then return nil end
  if name == shell.current then
    local root = core.root_view.root_node
    local content = core.root_view:get_primary_node():get_content_root(root)
    -- A zoomed subtree holds the full layout aside; save that, not the zoom.
    return M.capture(content.zoomed or content)
  end
  local st = shell._stash[name]
  -- Not visited yet: an empty window, which a loaded layout can still fill.
  if not st then return { type = "leaf", tabs = {} } end
  if st.tree then return nil end
  if st.shape then return st.shape end
  local active
  for i, v in ipairs(st.views or {}) do if v == st.active then active = i end end
  return { type = "leaf", active = active, tabs = st.views or {} }
end

-- Plain-data layout of every saveable workspace.
function M.snapshot()
  local shell = require "shell"
  local out = { version = M.VERSION, workspaces = {} }
  for _, name in ipairs(shell.workspaces) do
    local live = live_shape(shell, name)
    if live then
      local saved = M.map(live, M.describe)
      if saved and #M.tabs(saved) > 0 then out.workspaces[name] = saved end
    end
  end
  return out
end

-- Write the layout for `project` if it changed since the last write. Returns
-- true when something was written.
function M.save(project)
  project = project or current_project()
  if not (bog and bog.store and bog.store.kv_set and bog.json) then return false end
  local ok, enc = pcall(function() return M.encode(M.snapshot()) end)
  if not ok or not enc or M._saved[project] == enc then return false end
  local wrote, why = bog.store.kv_set(M.key(project), enc)
  if wrote == nil and why then return false end
  M._saved[project] = enc
  return true
end

-- A view that must survive replacing the layout: anything a saved layout could
-- not bring back, and any buffer with unsaved edits.
local function must_keep(v)
  if M.describe(v) == nil then return true end
  return v.doc ~= nil and v.doc.is_dirty ~= nil and v.doc:is_dirty()
end

-- Put a live shape into workspace `name`, keeping the views must_keep() says
-- cannot be dropped (appended to the first pane, unless the new layout already
-- shows that buffer).
local function install(shell, name, live, current_views)
  local present, docs = {}, {}
  for _, v in ipairs(M.tabs(live)) do present[v] = true; if v.doc then docs[v.doc] = true end end
  local first = live
  while first.type ~= "leaf" do first = first.a end
  for _, v in ipairs(current_views) do
    if not present[v] and must_keep(v) and not (v.doc and docs[v.doc]) then
      first.tabs[#first.tabs + 1] = v
      present[v] = true
    end
  end
  first.active = first.active or (#first.tabs > 0 and 1 or nil)
  if name ~= shell.current then
    local tabs = M.tabs(live)
    shell._stash[name] = { shape = live, views = tabs, active = first.tabs[first.active or 0] }
    return
  end
  shell.replace_content(live)
end

-- Replace every saveable workspace's layout with `saved` (decoded data). A
-- workspace the saved layout does not mention is emptied, apart from the views
-- it must keep: this is a different project's window.
function M.apply(saved)
  local shell = require "shell"
  local spaces = (saved and saved.workspaces) or {}
  for _, name in ipairs(shell.workspaces) do
    local live = live_shape(shell, name)
    if live then
      local next_live = spaces[name] and M.map(spaces[name], M.restore)
        or { type = "leaf", tabs = {} }
      install(shell, name, next_live, M.tabs(live))
    end
  end
  pcall(function() core.root_view.root_node:update_layout() end)
  core.redraw = true
end

-- Load `project`'s saved layout. With replace = false (launch) a project with
-- nothing saved leaves the window alone; with replace = true (project switch)
-- it gets an empty window, since the old project's files are not its own.
function M.load(project, replace)
  project = project or current_project()
  local raw = bog and bog.store and bog.store.kv_get and bog.store.kv_get(M.key(project))
  local saved = M.decode(raw)
  if not saved and not replace then return false end
  M.apply(saved)
  -- What is now on screen is what was saved; do not write it straight back.
  local ok, enc = pcall(function() return M.encode(M.snapshot()) end)
  if ok then M._saved[project] = enc end
  return saved ~= nil
end

-- Save on change (polled, so a burst of splits is one write), on quit, and on
-- leaving a project; load on entering one.
function M.install()
  if M.installed then return end
  M.installed = true
  if bog and bog.events and bog.events.on then
    bog.events.on("project:switched", function(_, d)
      if not d or d.from == d.to then return end
      core.try(M.save, d.from)
      core.try(M.load, d.to, true)
    end, { desc = "studio: per-project layout", source = "studio" })
  end
  local quit = core.quit
  core.quit = function(force, ...)
    if force then pcall(M.save) end
    return quit(force, ...)
  end
  core.add_thread(function()
    while true do
      coroutine.yield(M.SAVE_INTERVAL)
      pcall(M.save)
    end
  end)
end

return M
