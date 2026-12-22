-- agentpanes.lua -- the agent and the pane layout, both directions
-- (docs/studio-panels.md section 6, phases 5 and 6).
--
-- Pull: what the agent produces that is pane-shaped lands in a pane beside
-- the chat instead of only inline in the transcript. A file it writes or edits
-- opens there, scrolled to the first changed line; a shell command's output
-- lands in one read-only "agent shell" terminal pane that accumulates the run.
--
-- Drive: the `workspace` tool hands the agent the operations a person uses to
-- arrange panes -- split, open, focus, close, a terminal running a command, a
-- workspace switch -- with the same primitives (RootView:open_view_in,
-- RootView:open_doc, Node:close_view, shell.switch). Nothing here is a second
-- layout model to keep correct. Every action that changes the layout goes
-- through the approval gate (perm.gate), so "the agent rearranged my panes" is
-- a reviewable request, not a surprise; list and read only look.
local core = require "core"
local config = require "core.config"

local M = {}

-- Pull is on by default: the point of the panes is that the agent's work is
-- visible in them. Either half can be switched off in the user config.
if config.agent_pull_files == nil then config.agent_pull_files = true end
if config.agent_pull_shell == nil then config.agent_pull_shell = true end

local function root() return core.root_view.root_node end

local function agent_view()
  local studio = package.loaded["core.studio"]
  return studio and studio.agent_view and studio.agent_view() or nil
end

-- Pane ids the agent can name in focus/close/read. Stored on the view, not the
-- node: Node:split and close rebuild nodes in place (Node:consume), so a node
-- reference does not survive a layout change, but the view it holds does.
local serial = 0
local function pane_id(view)
  if not view.agent_pane_id then
    serial = serial + 1
    view.agent_pane_id = serial
  end
  return view.agent_pane_id
end

local function kind_of(view)
  local ok, TerminalView = pcall(require, "core.terminalview")
  if ok and view:is(TerminalView) then return "terminal" end
  if view.doc then
    local okm, MarkdownView = pcall(require, "core.markdownview")
    if okm and view:is(MarkdownView) then return "markdown" end
    return "file"
  end
  if view == agent_view() then return "agent" end
  local okp, PanelView = pcall(require, "core.panelview")
  if okp and view:is(PanelView) then return "panel" end
  local EmptyView = require("core.rootview").EmptyView
  if view:is(EmptyView) then return "empty" end
  return "view"
end

-- Focus belongs to the person. A pull happens mid-turn while they may be
-- typing the next message, so the chat keeps the keyboard whatever lands.
local function keeping_focus(fn)
  local prev = core.active_view
  local ok, a, b = pcall(fn)
  if prev and root():get_node_for_view(prev) then core.set_active_view(prev) end
  if not ok then error(a, 0) end
  return a, b
end

-- The pane pulled results land in. Prefer the one the last pull used, so a run
-- of edits stays in one place; then any content pane that is not the chat's;
-- only when the chat is alone is the chat's pane split, once, to the right.
local last_pulled = setmetatable({}, { __mode = "v" })
local function pull_node()
  local tree = root()
  local agent = agent_view()
  local agent_node = agent and tree:get_node_for_view(agent)
  local prev = last_pulled[1] and tree:get_node_for_view(last_pulled[1])
  if prev and prev ~= agent_node and not prev.locked then return prev end
  for _, leaf in ipairs(tree:get_leaves()) do
    if leaf ~= agent_node and not leaf.locked and not leaf.bmux_owner then return leaf end
  end
  return nil, agent_node
end

-- Put `view` in the pull pane (splitting beside the chat if there is none).
local function land(view)
  local node, agent_node = pull_node()
  if node then
    if not node:get_view_idx(view) then node:add_view(view) else node:set_active_view(view) end
  else
    local base = agent_node or core.root_view:get_active_node()
    if not base or base.locked then base = core.root_view:get_primary_node() end
    base:split("right", view)
  end
  last_pulled[1] = view
  pcall(function() root():update_layout() end)
  core.redraw = true
  return view
end

-- The view for a doc in the pull pane: the one there already showing it, or a
-- new one of the class open_doc would choose (Markdown renders, everything else
-- edits). A view of the same doc elsewhere is left alone: reusing one that sits
-- in the chat's own pane would hide the chat behind it.
local function view_for_doc(node, doc)
  for _, v in ipairs(node and node.views or {}) do
    if v.doc == doc then return v end
  end
  return require("core.rootview").view_class_for(doc)(doc)
end

local function first_changed_line(was, now)
  if not was or not now then return 1 end
  local i = 1
  local a, b = {}, {}
  for l in (was .. "\n"):gmatch("([^\n]*)\n") do a[#a + 1] = l end
  for l in (now .. "\n"):gmatch("([^\n]*)\n") do b[#b + 1] = l end
  while i <= #a and i <= #b and a[i] == b[i] do i = i + 1 end
  return math.min(i, math.max(1, #b))
end

local function scroll_to(view, line)
  if not (view.scroll_to_line and view.doc and view.doc.set_selection) then return end
  line = math.max(1, math.min(line or 1, #view.doc.lines))
  view.doc:set_selection(line, 1)
  view:scroll_to_line(line, false, true)
end

-- Show `path` in the pull pane at `line`. The doc is re-read from disk when it
-- is open and clean, so a pull right after a write shows the written text, not
-- the buffer from before it.
function M.show_file(path, line)
  if type(path) ~= "string" or path == "" then return nil, "path required" end
  return keeping_focus(function()
    local doc = core.open_doc(path)
    if doc.filename and not doc:is_dirty() then pcall(function() doc:reload() end) end
    local view = land(view_for_doc(pull_node(), doc))
    scroll_to(view, line)
    return view
  end)
end

-- The one shell pane pulled command output accumulates in. A parser-only
-- terminal (terminal.new, no child process): the output is already captured,
-- the pane renders it with the terminal's own colours and scrollback, and the
-- person scrolls and copies it like any other terminal. Keys go nowhere --
-- there is nothing behind it to type to.
local shell_view
function M.shell_view()
  if shell_view and shell_view.terminal and root():get_node_for_view(shell_view) then
    return shell_view
  end
  local TerminalView = require "core.terminalview"
  local terminal = require "terminal"
  shell_view = TerminalView {
    terminal = terminal.new(100, 24, 5000), title = "agent shell",
    send = function() return false end,
  }
  shell_view.owns_terminal = true
  shell_view.agent_shell = true
  return shell_view
end

local function crlf(s) return (tostring(s or ""):gsub("\r?\n", "\r\n")) end

function M.show_shell(command, output, failed)
  return keeping_focus(function()
    local view = M.shell_view()
    local t = view.terminal
    t:feed("\27[1;36m$ " .. crlf(command) .. "\27[0m\r\n")
    local body = crlf(output)
    if body ~= "" then t:feed(body .. (body:sub(-2) == "\r\n" and "" or "\r\n")) end
    if failed then t:feed("\27[31m[failed]\27[0m\r\n") end
    t:feed("\r\n")
    if not root():get_node_for_view(view) then land(view) else
      root():get_node_for_view(view):set_active_view(view)
    end
    pcall(function() view:sync(true); view:scroll_to_bottom() end)
    core.redraw = true
    return view
  end)
end

-- Called from AgentView's run_tool once a coordinator tool has returned. `was`
-- is the file's text before a write/edit. Pull is presentation only: it must
-- never turn a successful tool into a failed turn, so the caller pcalls it.
function M.pull(name, input, out, was)
  if type(input) ~= "table" then return end
  local failed = type(out) == "string" and out:find("^Tool error:") ~= nil
  if (name == "write" or name == "edit" or name == "multi_edit") and type(input.path) == "string" then
    if failed or not config.agent_pull_files then return end
    local now = bog and bog.util and bog.util.read_file(input.path)
    return M.show_file(input.path, first_changed_line(was, now))
  end
  if name == "bash" and type(input.command) == "string" then
    if not config.agent_pull_shell then return end
    return M.show_shell(input.command, type(out) == "string" and out or tostring(out), failed)
  end
end

-- ---------------------------------------------------------------- drive

local DIRS = { left = true, right = true, up = true, down = true }

function M.panes()
  local out = {}
  local active = core.active_view
  for _, leaf in ipairs(root():get_leaves()) do
    for _, v in ipairs(leaf.views) do
      local p = { id = pane_id(v), kind = kind_of(v), name = v:get_name(),
        visible = leaf.active_view == v, focused = v == active }
      if v.doc and v.doc.filename then p.path = v.doc.filename end
      out[#out + 1] = p
    end
  end
  return out
end

-- A pane by id, or by a path/name fragment when the agent did not list first.
local function find_view(sel)
  local by_id = tonumber(sel)
  local fragment = type(sel) == "string" and sel ~= "" and sel or nil
  for _, leaf in ipairs(root():get_leaves()) do
    for _, v in ipairs(leaf.views) do
      if by_id and v.agent_pane_id == by_id then return v, leaf end
    end
  end
  if fragment then
    for _, leaf in ipairs(root():get_leaves()) do
      for _, v in ipairs(leaf.views) do
        local p = v.doc and v.doc.filename or ""
        if p:find(fragment, 1, true) or v:get_name():find(fragment, 1, true) then return v, leaf end
      end
    end
  end
end

-- A view from a view spec: {kind="file"|"terminal"|"panel"|"empty", ...}.
local function make_view(a)
  local kind = a.kind or (a.path and "file") or (a.command and "terminal") or "empty"
  if kind == "file" or kind == "markdown" then
    if type(a.path) ~= "string" or a.path == "" then return nil, "path required for a file pane" end
    -- always a new view: a split shows the doc a second time, it does not
    -- move a view that already sits in another pane
    local doc = core.open_doc(a.path)
    return require("core.rootview").view_class_for(doc)(doc)
  elseif kind == "terminal" then
    local TerminalView = require "core.terminalview"
    local opts = { cwd = type(a.cwd) == "string" and a.cwd or nil }
    if type(a.command) == "string" and a.command ~= "" then
      -- through the user's shell, so the command line means what it would at a
      -- prompt; the pane stays after it exits so its output can be read back
      opts.cmd = os.getenv("SHELL") or "/bin/sh"
      opts.args = { "-c", a.command }
      opts.title = a.command:sub(1, 40)
    end
    local view = TerminalView(opts)
    if view.dead then return nil, "terminal did not start: " .. tostring(view.spawn_error) end
    return view
  elseif kind == "panel" then
    return nil, "use draw_panel to open a panel"
  elseif kind == "empty" then
    return require("core.rootview").EmptyView()
  end
  return nil, "unknown pane kind '" .. tostring(kind) .. "'"
end

local function describe(view)
  return string.format("pane %d (%s: %s)", pane_id(view), kind_of(view), view:get_name())
end

local ACTIONS = {}

function ACTIONS.list()
  local lines = {}
  for _, p in ipairs(M.panes()) do
    lines[#lines + 1] = string.format("%d\t%s\t%s%s%s", p.id, p.kind, p.path or p.name,
      p.visible and "\tvisible" or "", p.focused and "\tfocused" or "")
  end
  local shell = package.loaded["shell"]
  local ws = shell and shell.current and ("workspace: " .. shell.current .. "\n") or ""
  return ws .. "id\tkind\tpath/name\n" .. table.concat(lines, "\n")
end

function ACTIONS.split(a)
  local dir = a.dir or "right"
  if not DIRS[dir] then return "Tool error: [bad_request] dir must be left, right, up or down" end
  local view, err = make_view(a)
  if not view then return "Tool error: [bad_request] " .. err end
  if a.pane ~= nil then
    local target = find_view(a.pane)
    if not target then return "Tool error: [not_found] no pane '" .. tostring(a.pane) .. "'" end
    core.set_active_view(target)
  end
  if not core.root_view:open_view_in(dir, view) then
    return "Tool error: [bad_request] no pane to split"
  end
  if a.line then scroll_to(view, tonumber(a.line)) end
  return "opened " .. describe(view) .. " " .. dir .. " of the active pane"
end

function ACTIONS.open(a)
  local kind = a.kind or (a.path and "file") or (a.command and "terminal") or "empty"
  local view
  if kind == "file" or kind == "markdown" then
    if type(a.path) ~= "string" or a.path == "" then return "Tool error: [bad_request] path required" end
    -- the file tree's own call: reuses the tab when the doc is already open
    view = core.root_view:open_doc(core.open_doc(a.path))
  else
    local err
    view, err = make_view(a)
    if not view then return "Tool error: [bad_request] " .. err end
    local node = core.root_view:get_active_node()
    if not node or node.locked then node = core.root_view:get_primary_node() end
    node:add_view(view)
  end
  core.set_active_view(view)
  if a.line then scroll_to(view, tonumber(a.line)) end
  return "opened " .. describe(view)
end

function ACTIONS.focus(a)
  local view, leaf = find_view(a.pane)
  if not view then return "Tool error: [not_found] no pane '" .. tostring(a.pane) .. "'" end
  leaf:set_active_view(view)
  core.set_active_view(view)
  return "focused " .. describe(view)
end

function ACTIONS.close(a)
  local view, leaf
  if a.pane ~= nil then view, leaf = find_view(a.pane) else
    view = core.active_view; leaf = view and root():get_node_for_view(view)
  end
  if not view or not leaf then return "Tool error: [not_found] no pane '" .. tostring(a.pane) .. "'" end
  if view == agent_view() then return "Tool error: [bad_request] the chat pane is not closed by the agent" end
  if view.doc and view.doc:is_dirty() then
    return "Tool error: [conflict] " .. view:get_name() .. " has unsaved changes; the person closes it"
  end
  local what = describe(view)
  leaf:close_view(view, root())
  return "closed " .. what
end

-- Read a pane's text back: a terminal's screen and scrollback (the drive side
-- of the bash tool), or a file pane's buffer as it is now, saved or not.
function ACTIONS.read(a)
  local view = find_view(a.pane)
  if not view then return "Tool error: [not_found] no pane '" .. tostring(a.pane) .. "'" end
  local lines = tonumber(a.lines) or 200
  if view.tail_text then
    pcall(function() view:sync(true) end)
    return view:tail_text(lines) or "(empty)"
  end
  if view.doc then
    local d = view.doc.lines
    local first = math.max(1, #d - lines + 1)
    return table.concat(d, "", first, #d)
  end
  return "Tool error: [bad_request] pane " .. pane_id(view) .. " has no text to read"
end

function ACTIONS.terminal(a)
  if type(a.command) ~= "string" or a.command == "" then
    return "Tool error: [bad_request] command required"
  end
  local b = { kind = "terminal", command = a.command, cwd = a.cwd, dir = a.dir or "down", pane = a.pane }
  local out = ACTIONS.split(b)
  if out:find("^Tool error:") then return out end
  return out .. ". It runs on its own; read it back with action=read and that pane id."
end

function ACTIONS.workspace(a)
  local shell = package.loaded["shell"]
  if not (shell and shell.switch) then return "Tool error: [unavailable] no workspaces in this window" end
  local names = {}
  for _, n in ipairs(shell.workspaces or {}) do names[n] = true end
  if not names[a.name] then
    return "Tool error: [bad_request] workspace must be one of " .. table.concat(shell.workspaces or {}, ", ")
  end
  shell.switch(a.name)
  return "switched to the " .. a.name .. " workspace"
end

-- Looking never asks; everything else rearranges the person's window.
M.READ_ACTIONS = { list = true, read = true }

function M.run(a)
  a = type(a) == "table" and a or {}
  local fn = ACTIONS[a.action]
  if not fn then
    return "Tool error: [bad_request] action must be one of list, split, open, focus, close, read, terminal, workspace"
  end
  local ok, out = pcall(fn, a)
  if not ok then return "Tool error: " .. tostring(out) end
  core.redraw = true
  return out
end

function M.register()
  if not (bog and bog.tools and bog.tools.register) then return false end
  bog.tools.register("workspace", {
    description =
      "Arrange the studio window's panes, the way the person does with splits and tabs. " ..
      "action=list shows panes (id, kind, path/name). " ..
      "split opens a view in a new pane: dir left|right|up|down, kind file (path, line) or " ..
      "terminal (command, cwd) or empty; pane picks which pane to split (default the focused one). " ..
      "open shows a file in the focused pane (path, line). focus/close take pane (an id from list, " ..
      "or a path/name fragment). read returns a pane's text (a terminal's output, a file's buffer); " ..
      "lines limits it. terminal runs command in a new terminal pane (dir default down) you read " ..
      "back with read. workspace switches to name (agent, edit, fleet, bmux). " ..
      "Anything but list and read asks the person first under the approval modes.",
    input_schema = {
      type = "object",
      properties = {
        action = { type = "string", enum = { "list", "split", "open", "focus", "close", "read", "terminal", "workspace" } },
        dir = { type = "string", enum = { "left", "right", "up", "down" } },
        kind = { type = "string", enum = { "file", "terminal", "empty" } },
        path = { type = "string" },
        line = { type = "integer" },
        command = { type = "string" },
        cwd = { type = "string" },
        pane = { type = "string", description = "pane id from list, or a path/name fragment" },
        lines = { type = "integer" },
        name = { type = "string", description = "workspace name" },
      },
      required = { "action" },
    },
    -- the layout is the person's; a change to it is a write they can review
    effect = "write",
    run = M.run,
  })
  local okp, perm = pcall(require, "perm")
  if okp and perm.gate then
    perm.gate("workspace", { when = function(input)
      return not M.READ_ACTIONS[type(input) == "table" and input.action or ""]
    end })
  end
  return true
end

return M
