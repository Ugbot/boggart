-- core/workspacesidebar.lua -- the studio's workspace sidebar (BMUX-43): for
-- a joined server layout each server workspace with its git branch, dirty
-- count, path and listening ports, the selected one marked, a click selects;
-- without one, this window's own terminals as one workspace.
--
-- It draws bmux.workspaceview's lines and computes nothing of its own: the
-- rows come from the same view model the cTUI's Ctrl-B b sidebar draws, fed
-- by the same terminal metadata source (bmux.tuiworkspaces: GET /terminals,
-- sys.proc_tree, gitwatch), so the two cannot drift. The text is laid out in
-- cells of the code font, which is how workspaceview measures widths.
--
-- Idle costs nothing: the metadata source refreshes only when the sidebar
-- draws (rate-limited inside it), and the studio draws only on a change.
local core = require "core"
local View = require "core.view"
local style = require "core.style"
local common = require "core.common"
local WV = require "bmux.workspaceview"
local Meta = require "bmux.tuiworkspaces"

local Sidebar = View:extend()

Sidebar.WIDTH = 34 -- cells

-- meta: a metadata source to share (the horizontal tabs take the sidebar's,
-- so both shown cost one process scan and one set of git watches)
function Sidebar:new(workspace, meta)
  Sidebar.super.new(self)
  self.workspace = workspace
  self.visible = false
  self.lines = {}
  -- bmux.tuiworkspaces reads app.client (the joined session's layout client,
  -- which changes on every join) and sets app.dirty when there is news
  local app = setmetatable({}, {
    __index = function(_, k)
      local s = workspace.session
      if k == "client" then return s and s.client end
      -- the joined server's Fleet client (core/bmuxagents.lua), for agent rows
      if k == "fleet" then return s and s.agents end
    end,
    __newindex = function(_, k, v) if k == "dirty" and v then core.redraw = true end end,
  })
  self.meta = meta or Meta.new(app)
end

function Sidebar:get_name() return "Workspaces" end

function Sidebar:cell()
  local font = style.code_font
  return font:get_width("M"), font:get_height() + math.floor(2 * SCALE)
end

-- cols: how many cells of text fit, padding taken off
function Sidebar:cols()
  local cw = self:cell()
  return math.max(0, math.floor((self.size.x - style.padding.x * 2) / cw))
end

Sidebar.LOCAL_SCAN_MS = 1000

-- the studio's own terminals when no server layout is joined (the project
-- server is off or unreachable): one workspace, this window, with a pane per
-- terminal. Its cwd is the shell's, from the kernel; git comes from the same
-- watcher the server rows use; ports from the process tree, scanned at most
-- once a second and only while the sidebar draws, as for the server rows.
function Sidebar:local_snapshot()
  local TerminalView = require "core.terminalview"
  local leaves, views, focused = {}, {}, nil
  local active = self.workspace.focused or core.active_view
  for _, node in ipairs(core.root_view.root_node:get_leaves()) do
    for _, view in ipairs(node.views) do
      if view:is(TerminalView) and view.terminal and not view.remote and not view.dead then
        local n = #leaves + 1
        views[view.pane_id] = view
        leaves[n] = { id = "pane-" .. n, type = "leaf", active_view_id = "view-" .. n,
                      views = { { id = "view-" .. n, kind = "terminal", terminal_id = view.pane_id } } }
        if view == active then focused = leaves[n].id end
      end
    end
  end
  if #leaves == 0 then return nil end
  local tree = leaves[#leaves]
  for i = #leaves - 1, 1, -1 do tree = { id = "split-" .. i, type = "hsplit", a = leaves[i], b = tree } end
  return { selected_workspace_id = "local", workspaces = { { id = "local", title = "This window",
    selected_surface_id = "local", surfaces = { { id = "local", focused_pane_id = focused, tree = tree } } } } }, views
end

function Sidebar:local_meta(views)
  local now = system.get_time()
  if not self.local_scanned or now - self.local_scanned >= self.LOCAL_SCAN_MS / 1000 then
    self.local_scanned = now
    local pids = {}
    for _, view in pairs(views) do
      local st = view.terminal:process_state()
      if st and not st.exited and st.pid then pids[#pids + 1] = st.pid end
    end
    self.local_procs = (sys.proc_tree and #pids > 0) and sys.proc_tree(pids) or {}
  end
  return function(id)
    local view = views[id]
    if not view then return nil end
    local st = view.terminal:process_state()
    local proc = st and st.pid and self.local_procs[st.pid]
    local cwd = (proc and proc.cwd) or view.terminal:working_directory() or view.bmux_cwd
    local ports = {}
    for _, l in ipairs(proc and proc.listen or {}) do ports[#ports + 1] = l.port end
    return { cwd = cwd, git = cwd and self.meta.git:get(cwd), ports = ports }
  end
end

-- model() -> the workspaceview model: the joined server layout's, else this
-- window's own terminals, else nil
function Sidebar:model()
  local s = self.workspace.session
  if s and s.client and s.client:view() then return self.meta:model() end
  if s then return nil end
  local snapshot, views = self:local_snapshot()
  if not snapshot then return nil end
  return WV.model(snapshot, self:local_meta(views))
end

-- layout(cols) -> the lines drawn at that width: workspaceview's, unchanged
function Sidebar:layout(cols)
  local model = self:model()
  if not model then
    return { { text = WV.take("No terminals: open one, or join a server layout", cols), kind = "empty" } }
  end
  return WV.lines(model, cols)
end

function Sidebar:toggle(on)
  if on == nil then on = not self.visible end
  self.visible = on
  -- the source is shared with the other variant: it sleeps only when
  -- neither is shown
  if not on and not (self.partner and self.partner.visible) then self.meta:suspend() end
  core.redraw = true
end

function Sidebar:update()
  local want = self.visible and math.floor(self.WIDTH * (self:cell()) + style.padding.x * 2) or 0
  if self.size.x ~= want then self.size.x = want; core.redraw = true end
  Sidebar.super.update(self)
end

function Sidebar:draw()
  if not self.visible or self.size.x <= 0 then return end
  self:draw_background(style.background2 or style.background)
  local s = self.workspace.session
  if s and s.client and s.client.status == "live" then self.meta:tick() end
  local cols = self:cols()
  self.lines = self:layout(cols)
  local _, lh = self:cell()
  local x, y = self.position.x + style.padding.x, self.position.y + style.padding.y
  for _, line in ipairs(self.lines) do
    if y > self.position.y + self.size.y then break end
    if line.selected then
      renderer.draw_rect(self.position.x, y, self.size.x, lh, style.line_highlight or style.selection)
    end
    local color = (line.kind == "title" and style.text) or (line.kind == "git" and style.accent)
      or (line.kind == "note" and (style.warn or style.accent)) or style.dim
    common.draw_text(style.code_font, color, line.text, "left", x, y, self.size.x - style.padding.x * 2, lh)
    y = y + lh
  end
end

-- the line under a y coordinate (1-based), as the cTUI's click test uses
function Sidebar:line_at(y)
  local _, lh = self:cell()
  local i = math.floor((y - self.position.y - style.padding.y) / lh) + 1
  return i >= 1 and i or nil
end

function Sidebar:on_mouse_pressed(button, x, y)
  if button ~= "left" or not self.visible then return end
  local i = self:line_at(y)
  local row = i and WV.row_at(self.lines, i)
  local model = row and self:model()
  local target = model and model.rows[row]
  local s = self.workspace.session
  if target and s and not target.selected then
    s:command("workspace_select", { workspace_id = target.id })
  end
  return true
end

return Sidebar
