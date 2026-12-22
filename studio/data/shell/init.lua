-- shell/init.lua -- the studio shell (default window composition).
--
-- Ground-up redesign that SUPERSEDES the legacy composition (core/studio.lua +
-- sidebarview + the everything-is-a-tab primary node). It reuses the proven
-- engine (the agent turn loop, the scheduler pump, the Node split layout, marks)
-- and rebuilds the shell on top: a menu bar, switchable full-screen workspaces
-- (AGENT / EDIT / FLEET / BMUX), and an app-wide neovim spine.
--
-- Restore the legacy window with BOGGART_STUDIO_LEGACY=1.
local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local MenuBar = require "shell.menubar"

local shell = {}
shell.workspaces = { "agent", "edit", "fleet", "bmux" }
shell.current = nil -- set by the first shell.switch(); nil means "nothing entered
                    -- yet", so the first switch doesn't stash a phantom workspace.

local function primary() return core.root_view:get_primary_node() end

shell._stash = {} -- workspace name -> { views, active, tree? (BMUX), shape? (split) }

-- Every NON-LOCKED leaf under the tree, in a/b traversal order. Locked leaves
-- (the menu bar, the file tree) are docks -- excluded here so the walk sees only
-- the content leaves a workspace owns. `get_primary_node()` returns just the
-- FIRST of these; the whole point of this helper is to see the rest too.
local function each_content_leaf(node, t)
  if node.type == "leaf" then
    if not node.locked then t[#t + 1] = node end
  else
    each_content_leaf(node.a, t)
    each_content_leaf(node.b, t)
  end
  return t
end

-- Merge the content sub-tree back down to a SINGLE content leaf after the user
-- has split it (Ctrl-w s / v). We reuse the exact tree-merge close_active_view
-- performs: consume the split node's OTHER child into the split node, which
-- drops one content leaf per pass. `get_locked_size()` is truthy only for a
-- fully-locked subtree, so a dock is never swallowed -- its sibling (the content
-- block) always stays put. Content has already been stashed by the caller, so
-- which leaf survives doesn't matter; the caller re-fetches primary() after.
local function collapse_content_leaves(root)
  while true do
    local leaves = each_content_leaf(root, {})
    if #leaves <= 1 then return end
    local merged = false
    for _, leaf in ipairs(leaves) do
      local parent = leaf:get_parent_node(root)
      if parent then
        local other = (parent.a == leaf) and parent.b or parent.a
        if not other:get_locked_size() then
          parent:consume(other)
          merged = true
          break
        end
      end
    end
    -- Only dock-adjacent leaves left (structurally unreachable in this shell):
    -- bail instead of looping forever rather than risk swallowing a dock.
    if not merged then return end
  end
end

-- Switch workspace WITH content isolation: each workspace keeps its own set of
-- views in the content area, so EDIT is a clean editor and AGENT is a clean
-- conversation -- not everything piled into one tab strip. The file tree and
-- other docks are toggled by each workspace's enter()/leave().
--
-- Split geometry survives the round trip. BMUX keeps its live Node subtree
-- (dividers, zoom, and the per-node state its terminals hang off). Every other
-- workspace records the content subtree's SHAPE with its live views as tabs
-- (shell/layout.lua, the same serializer per-project persistence uses) and is
-- rebuilt from it on return. Either way the window is then collapsed to one
-- content leaf, so the leaving workspace's panes cannot render stale content
-- into the next one.
function shell.switch(name)
  local ok, ws = pcall(require, "shell.workspaces." .. name)
  if not ok or type(ws) ~= "table" then return end
  local EmptyView = require("core.rootview").EmptyView
  local layout = require "shell.layout"
  local node = primary()
  if not node then return end

  -- Already here: don't stash/restore self (that churns the leaf and can strand
  -- views). Just re-run enter() so the workspace re-docks/re-focuses. This is the
  -- path agent commands take when they route through the AGENT workspace.
  if name == shell.current then
    if ws.enter then pcall(ws.enter) end
    core.redraw = true
    return
  end

  -- stash the current workspace's views, run its leave (hide its docks)
  if shell.current then
    local root = core.root_view.root_node
    local preserve = shell.current_ws and shell.current_ws.preserve_layout
    -- Zoom is a way of looking at the layout, not part of it: a recorded shape
    -- is the full layout, so unzoom first (BMUX keeps its zoom in its tree).
    if not preserve then
      node:get_content_root(root):unzoom()
      node = primary()
    end
    local leaves = each_content_leaf(root, {})
    -- Every content leaf's views (in tree order, deduped, splash placeholders
    -- dropped): the flat list the focus fallback below and the persistence
    -- code read.
    local views, seen = {}, {}
    for _, leaf in ipairs(leaves) do
      for _, v in ipairs(leaf.views) do
        if not seen[v] and not v:is(EmptyView) then
          seen[v] = true
          views[#views + 1] = v
        end
      end
    end
    -- Keep the focused view as the restored active. Prefer the globally focused
    -- view (it may live in a split pane other than the first leaf), fall back to
    -- the primary leaf's, then to the last tab. `seen` excludes EmptyView and any
    -- dropped view, so whatever we pick is a real, surviving content view.
    local active = core.active_view
    if not active or not seen[active] then active = node.active_view end
    if not active or not seen[active] then active = views[#views] end
    shell._stash[shell.current] = { views = views, active = active }

    if preserve then
      -- BMUX keeps its live Node subtree, including dividers and zoom state.
      -- Detach it before collapsing so the live tree cannot mutate the stash.
      local content = node:get_content_root(root)
      local Node = getmetatable(content)
      local saved = Node._blank('leaf')
      saved:consume(content)
      shell._stash[shell.current].tree = saved
      local Base=getmetatable(root);Base=Base.local_class or Base
      content:consume(Base());setmetatable(content,Base)
      node = primary()
      leaves = each_content_leaf(root, {})
    elseif #leaves > 1 then
      shell._stash[shell.current].shape = layout.capture(node:get_content_root(root))
    end

    -- Collapse the extra split panes back to one leaf so the sibling can't
    -- render stale content into the next workspace. Nothing is lost: the
    -- views and the shape are in the stash.
    if #leaves > 1 then
      collapse_content_leaves(root)
      node = primary() -- the tree changed under us; re-fetch the surviving leaf
      if not node then return end
    end

    if shell.current_ws and shell.current_ws.leave then pcall(shell.current_ws.leave) end
  end

  -- reset the leaf to the target's stashed views (or the splash placeholder)
  node.views = {}
  local st = shell._stash[name]
  local rebuilt = st and (st.tree or st.shape)
  if st and st.tree then
    node:consume(st.tree)
    setmetatable(node,getmetatable(st.tree))
    if st.active and node:get_node_for_view(st.active) then
      core.set_active_view(st.active)
    end
    node = primary()
  elseif st and st.shape then
    layout.build(node, st.shape)
    local root = core.root_view.root_node
    local owner = st.active and root:get_node_for_view(st.active)
    if owner then
      owner:set_active_view(st.active)
    else
      node = primary()
      if node and node.active_view then core.set_active_view(node.active_view) end
    end
    node = primary()
  elseif st and #st.views > 0 then
    for _, v in ipairs(st.views) do node.views[#node.views + 1] = v end
    node.active_view = st.active or node.views[#node.views]
  else
    node.views = { EmptyView() }
    node.active_view = node.views[1]
  end
  if not rebuilt and node.active_view then core.set_active_view(node.active_view) end

  shell.current, shell.current_ws = name, ws
  if ws.enter then pcall(ws.enter) end
  pcall(function() core.root_view.root_node:update_layout() end)
  core.redraw = true
end

-- Replace the CURRENT workspace's content with a live shape (tabs are views):
-- how a loaded per-project layout reaches the window. Whatever the window held
-- is collapsed away; the caller has already decided which views to carry over.
function shell.replace_content(shape)
  local layout = require "shell.layout"
  local root = core.root_view.root_node
  local node = primary()
  if not node then return end
  node:get_content_root(root):unzoom()
  collapse_content_leaves(root)
  node = primary()
  if not node then return end
  node.views = {}
  layout.build(node, shape)
  node = primary()
  if node and node.active_view then core.set_active_view(node.active_view) end
  if shell.current_ws and shell.current_ws.enter then pcall(shell.current_ws.enter) end
  pcall(function() root:update_layout() end)
  core.redraw = true
end

-- A menu title opens that menu's grouped chooser (fuzzy-filterable, with key
-- hints) from the shared registry. The chooser is also what leader/which-key
-- uses; anchored dropdowns are the P6 visual pass.
function shell.open_menu(name)
  local choices = require("shell.registry").choices(name)
  if not choices or #choices == 0 then return command.perform("core:find-command") end
  require("shell.modal").chooser(name, choices, function(pick)
    command.perform(pick.cmd)
  end)
end

-- Draw the menu dropdown ON TOP of the content and route global mouse to it, by
-- wrapping RootView (the dropdown is an overlay, not a docked view).
function shell.install_menu_overlay()
  if shell.menu_overlay_installed then return end
  shell.menu_overlay_installed = true
  local RootView = require "core.rootview"
  local odraw = RootView.draw
  function RootView:draw(...)
    odraw(self, ...)
    if shell.menubar and shell.menubar.open then shell.menubar:draw_dropdown() end
  end
  local omp = RootView.on_mouse_pressed
  function RootView:on_mouse_pressed(button, x, y, clicks)
    if shell.menubar and shell.menubar:handle_press(x, y) then return end
    return omp(self, button, x, y, clicks)
  end
  local omm = RootView.on_mouse_moved
  function RootView:on_mouse_moved(x, y, dx, dy)
    if shell.menubar then shell.menubar:handle_move(x, y) end
    return omm(self, x, y, dx, dy)
  end
end

-- Cycle AGENT -> EDIT -> FLEET -> BMUX (nvim `gt`/`gT`, leader `t`).
function shell.cycle_workspace(dir)
  local order, i = shell.workspaces, 1
  for j, w in ipairs(order) do if w == shell.current then i = j end end
  shell.switch(order[((i - 1 + (dir or 1)) % #order) + 1])
end

-- Docks that belong to one workspace. AGENT gets the session list (the same
-- recents rail the legacy sidebar was), EDIT gets the file tree, FLEET gets
-- neither. Called from each workspace's enter() so a Files-button toggle in
-- AGENT cannot leak the tree into FLEET, and leaving AGENT hides the recents.
function shell.set_docks(which)
  local studio = package.loaded["core.studio"]
  if studio and studio.sidebar then
    studio.sidebar.visible = (which == "agent")
  end
  local ok, tree = pcall(require, "plugins.treeview")
  if ok and type(tree) == "table" and tree.visible ~= nil then
    tree.visible = (which == "edit")
  end
end

-- Compose the window: reuse the agent engine, drop the legacy chrome, dock the
-- menu bar, and open the AGENT workspace. Called from core.init in place of
-- the legacy core.studio.attach().
function shell.attach()
  if shell.attached then return end
  shell.attached = true

  local studio = require "core.studio"
  local AgentView = require "core.agentview"

  -- ---- reconcile studio's invariant with workspace isolation ---------------
  --
  -- studio.lua was written around "the AgentView lives in the primary node" and
  -- locates it with get_node_for_view. Workspace isolation stashes the view OUT
  -- of the live tree when you leave AGENT, so from EDIT/FLEET that lookup returns
  -- nil -- and open_agent then builds a SECOND AgentView, orphaning the real
  -- conversation and polluting the other workspace. Fix at the source: studio.view
  -- is the single source of truth (it always exists after attach), and reaching
  -- the conversation means switching to the AGENT workspace -- which re-docks the
  -- one view -- never constructing another.
  studio.agent_view = function() return studio.view end
  studio.open_agent = function()
    shell.switch("agent")
    return studio.view
  end

  -- visual identity first, so the first frame is already the ember theme
  core.try(function() require("shell.theme").apply("dark") end)

  -- engine + look, without the old composition
  core.try(function() require("core.uitools").register(studio) end)
  core.try(function() require("core.agentpanes").register() end)
  core.try(function()
    local problems = require("core.fonts").apply()
    for _, p2 in ipairs(problems or {}) do core.log("%s", p2) end
  end)

  -- menu bar across the top of the content area (locked dock) + its dropdown overlay
  shell.menubar = MenuBar()
  primary():split("up", shell.menubar, true)
  shell.install_menu_overlay()

  -- Recents rail, the same SidebarView the legacy layout used, minus the
  -- Chat/Code control (workspaces replace that). Docked left of the content
  -- leaf so AGENT has conversations on the left the way EDIT has files.
  -- Visibility is owned by shell.set_docks, called from each workspace enter.
  core.try(function()
    local SidebarView = require "core.sidebarview"
    local rail = SidebarView()
    rail.shell_rail = true
    studio.sidebar = rail
    primary():split("left", rail, true)
  end)

  -- AGENT is the default workspace: build its AgentView, then enter it (which
  -- docks the sessions rail and shows the conversation).
  local view = AgentView()
  studio.view = view
  studio.attached = true -- keep the old attach from also firing

  core.try(studio.setup_swarm)

  -- Land the user back in their last conversation on every launch after the
  -- first (like Claude/ChatGPT desktop). The welcome screen owns the first run
  -- and must start empty, so defer to it by asking the same question. core.try:
  -- a store that cannot be read must still leave a usable chat window. (The old
  -- studio.attach does this too, but the shell suppresses that path, so the
  -- behaviour has to be reproduced here.)
  -- (studio.resume_last: the studio's OWN last conversation, not the store's
  -- most recent -- that one is often live in the TUI; see core/studio.lua.)
  core.try(function() studio.resume_last(view) end)

  -- the app-wide neovim spine: Ctrl-w panes, g/gt, leader, normal-mode nav
  core.try(function() require("shell.modal").install() end)
  -- swarm approval gate: spawned sub-agents honour the coordinator's mode
  core.try(function() require("shell.agent.approval").install() end)
  -- FLEET is the swarm surface. `agent:swarm` / `swarm:open` used to add a
  -- second roster as a tab in whichever workspace you were in; they now switch
  -- here so there is one view on one scheduler.
  core.try(function()
    local SwarmView = require "core.swarmview"
    function SwarmView.open()
      shell.switch("fleet")
      return SwarmView.current()
    end
  end)
  -- The anchored dropdown (core/menu.lua). It was written, wired to the model
  -- and permission-mode chips, and never installed -- so `menu.show` set a flag
  -- that nothing drew and nothing routed clicks to, and clicking either chip
  -- did nothing at all. Installed AFTER the modal spine so its Escape and
  -- arrow keys are seen first: an open dropdown owns those keys while it is up.
  core.try(function() require("core.menu").install() end)

  shell.switch("agent")
  -- The project's saved layout, now the docks are attached; then keep saving
  -- it. Before the welcome screen, which must stay on top on a first run.
  -- Not for a scripted run: test suites keep their HOME between runs and must
  -- start from the same window every time (tests/studio_layout.lua drives
  -- load/install itself).
  if not os.getenv("BOGGART_STUDIO_SCRIPT") then
    core.try(function()
      local layout = require "shell.layout"
      layout.load()
      layout.install()
    end)
  end
  core.try(function() require("core.welcomeview").maybe_open() end)
  -- The shell suppresses studio.attach, which is otherwise the only MCP start.
  core.try(studio.start_mcp)
end

-- Workspace switching: Ctrl-1/2/3 now; `gt`/leader added with the modal spine
-- in P1.
command.add(nil, {
  ["shell:workspace-agent"] = function() shell.switch("agent") end,
  ["shell:workspace-edit"]  = function() shell.switch("edit") end,
  ["shell:workspace-fleet"] = function() shell.switch("fleet") end,
  ["shell:workspace-bmux"]  = function() if shell.current~="bmux"then shell.switch("bmux")end end,
  ["shell:toggle-theme"]    = function() require("shell.theme").toggle() end,

  -- Automations: one saved-prompt concept (Run menu), superseding the old
  -- recipes / workflows / schedule split. The pickers live in shell.automations
  -- so the toolbar/sidebar agent:* entry points (and the legacy composition)
  -- share exactly this flow.
  ["automations:run"]      = function() require("shell.automations").run_picker() end,
  ["automations:new"]      = function() require("shell.automations").new_prompt() end,
  ["automations:manage"]   = function() require("shell.automations").edit_picker() end,
  ["automations:schedule"] = function() require("shell.automations").schedule_picker() end,
  ["automations:stop-schedule"] = function()
    if require("shell.automations").stop_schedule() then core.log("schedule stopped")
    else core.log("nothing scheduled") end
  end,

  -- ---- the model catalog, from the desktop --------------------------------
  --
  -- Picking a model is the one configuration act people do repeatedly, and it
  -- was previously "know the id, type it into /model". The picker lists what
  -- the catalog knows, says which providers actually have a key, and shows the
  -- context window -- the three things you weigh when choosing.
  ["agent:models"] = function()
    local catalog = require "catalog"
    local items = {}
    for _, m in ipairs(catalog.models{}) do
      local p = m.provider and catalog.provider(m.provider)
      local keyed = p and auth.has_key and auth.has_key(p.key_slot or p.name)
      items[#items + 1] = {
        text = m.id,
        info = string.format("%s%s  %s", m.provider or "?",
          keyed and "" or " (no key)",
          m.context and (math.floor(m.context / 1000) .. "k") or ""),
        model = m.id,
      }
    end
    table.sort(items, function(x, y) return x.text < y.text end)
    if #items == 0 then core.log("no models catalogued"); return end
    require("shell.modal").chooser("Model:", items, function(pick)
      command.perform("agent:set-model", pick.model)
      core.log("model: %s", pick.model)
    end)
  end,
  ["agent:roles"] = function()
    local catalog = require "catalog"
    local roles = catalog.roles()
    local items = {}
    for name, chain in pairs(roles) do
      items[#items + 1] = { text = name, info = table.concat(chain, " -> ") }
    end
    table.sort(items, function(x, y) return x.text < y.text end)
    if #items == 0 then core.log("no roles bound yet"); return end
    require("shell.modal").chooser("Role:", items, function(pick)
      core.log("%s -> %s", pick.text, pick.info)
    end)
  end,

  -- ---- projects, from the desktop -----------------------------------------
  --
  -- The unit of context (docs/projects.md), on the same anchored dropdown the
  -- model and mode chips use, so switching a project is the same gesture as
  -- switching a model rather than a fourth kind of picker.
  ["project:switch"] = function()
    local proj = require "project"
    local menu = require "core.menu"
    local items, cur = {}, proj.current()
    for _, p in ipairs(proj.list()) do
      items[#items + 1] = {
        label = p.name, checked = (p.name == cur),
        hint = (#(p.roots or {}) > 0) and (#p.roots .. " root" .. (#p.roots == 1 and "" or "s"))
          or (p.name == proj.GLOBAL and "loose chat" or ""),
        action = function()
          proj.switch(p.name)
          core.log("project: %s", p.name)
          local sv = package.loaded["core.studio"]
          if sv and sv.sidebar and sv.sidebar.refresh then pcall(sv.sidebar.refresh, sv.sidebar) end
        end,
      }
    end
    items[#items + 1] = { heading = "" }
    items[#items + 1] = { label = "New project…", hint = "names a body of work",
      action = function() command.perform("project:new") end }
    -- Anchored to the status bar when we can find it; otherwise the chooser.
    local v = require("core.studio").view
    local anchor = v and (v.model_hit or v.mode_hit)
    if anchor then menu.show(anchor, items); return end
    require("shell.modal").chooser("Project:", items, function(pick)
      if pick.action then pick.action() end
    end)
  end,
  ["project:new"] = function()
    core.command_view:enter("New project:", function(name)
      if not name or name == "" then return end
      local proj = require "project"
      local p, why = proj.create(name, { sys.cwd() })
      if not p then core.error("%s", tostring(why)); return end
      proj.switch(p.name)
      core.log("project: %s  (root %s)", p.name, p.roots[1] or "-")
    end)
  end,
  ["project:manifest"] = function()
    local proj = require "project"
    local path, why = proj.write_manifest()
    if not path then core.error("%s", tostring(why)); return end
    core.log("wrote %s", path)
  end,
  ["project:check"] = function()
    local rep, why = require("project").reconcile_report()
    core.log("%s", rep or ("no manifest: " .. tostring(why)))
  end,

  -- ---- the control plane, from the desktop --------------------------------
  --
  -- Same door the CLI's `boggart serve` opens: the C listener (src/lserve.c)
  -- with the Lua routes (lua/control.lua) on top. Exposed here because a
  -- feature nobody can find is a feature nobody has -- the studio is where
  -- most people will want to turn this on, hand the URL to a phone or a
  -- webhook, and turn it off again.
  ["service:start"] = function()
    local control = require "control"
    if control.server then core.log("service already on: %s", control.url()); return end
    local srv, url = control.start{}
    if not srv then core.error("service: %s", tostring(url)); return end
    core.log("service on: %s  (routes: %s/routes)", url, url)
  end,
  ["service:stop"] = function()
    if require("control").stop() then core.log("service off")
    else core.log("service was not running") end
  end,
  ["service:status"] = function()
    local control = require "control"
    if not control.server then core.log("service: off"); return end
    core.log("service: %s  %d event client(s)%s", control.url(),
      control.server:clients(), control.client_token and control.client_token() ~= nil and "  [token set]" or "")
  end,
  -- A bare URL is useless to a client: every route but the public ones wants
  -- the listener's token. The console link carries it in the fragment, which
  -- a browser never sends to the server, so it stays out of request logs --
  -- the same link `boggart serve` prints. The log line names the link without
  -- the token, so the secret only ever lands on the clipboard.
  ["service:copy-url"] = function()
    local control = require "control"
    local url = control.url()
    if not url then core.log("service is off"); return end
    local tok = control.client_token()
    if tok then
      system.set_clipboard(url .. "/console/#token=" .. tok)
      core.log("copied %s/console/ with its token", url)
    else
      -- no token (a trusted-local listener): the bare URL is the whole key
      system.set_clipboard(url)
      core.log("copied %s", url)
    end
  end,
  -- the token alone, for a client that takes it as a bearer header
  ["service:copy-token"] = function()
    local control = require "control"
    if not control.url() then core.log("service is off"); return end
    local tok = control.client_token()
    if not tok then core.log("service has no token"); return end
    system.set_clipboard(tok)
    core.log("copied the service token")
  end,
})
-- Register BMUX commands without spawning a shell; menu actions must exist
-- before the first visit to the workspace.
require "shell.workspaces.bmux"
keymap.add {
  ["ctrl+1"] = "shell:workspace-agent",
  ["ctrl+2"] = "shell:workspace-edit",
  ["ctrl+3"] = "shell:workspace-fleet",
  ["cmd+alt+1"] = "shell:workspace-agent",
  ["cmd+alt+2"] = "shell:workspace-edit",
  ["cmd+alt+3"] = "shell:workspace-fleet",
  ["cmd+alt+4"] = "shell:workspace-bmux",
  ["ctrl+alt+1"] = "shell:workspace-agent",
  ["ctrl+alt+2"] = "shell:workspace-edit",
  ["ctrl+alt+3"] = "shell:workspace-fleet",
  ["ctrl+alt+4"] = "shell:workspace-bmux",
  ["ctrl+shift+r"] = "agent:review",   -- cross-file review of the agent's edits
}

return shell
