-- agentpanes.lua -- the agent and the pane layout, both directions
-- (docs/studio-panels.md section 6, phases 5 and 6).
--
-- Pull: what the agent produces that is pane-shaped lands in a pane beside
-- the chat instead of only inline in the transcript. A file it writes or edits
-- opens there, scrolled to the first changed line; a shell command's output
-- lands in one read-only "agent shell" terminal pane that accumulates the run;
-- a turn that edited ends on the cross-file review; a command that needs a
-- terminal runs in a live PTY pane rather than hanging captured.
--
-- Drive: the `workspace` tool hands the agent the operations a person uses to
-- arrange panes -- split, open, focus, close, a terminal running a command, a
-- workspace switch, a named layout saved or put back -- with the same
-- primitives (RootView:open_view_in, RootView:open_doc, Node:close_view,
-- shell.switch, shell/layout.lua). Nothing here is a second layout model to
-- keep correct. Every action that changes the layout goes
-- through the approval gate (perm.gate), so "the agent rearranged my panes" is
-- a reviewable request, not a surprise; list and read only look.
local core = require "core"
local config = require "core.config"

local M = {}

-- Pull is on by default: the point of the panes is that the agent's work is
-- visible in them. Either half can be switched off in the user config.
if config.agent_pull_files == nil then config.agent_pull_files = true end
if config.agent_pull_shell == nil then config.agent_pull_shell = true end
if config.agent_pull_review == nil then config.agent_pull_review = true end
if config.agent_pty_handoff == nil then config.agent_pty_handoff = true end

local function root() return core.root_view.root_node end
local make_view -- below, with the drive actions; the handoff builds its pane with it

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

-- A turn that edited files ends with the cross-file review (core/reviewview.lua)
-- in the pull pane: every unreviewed hunk the turn left, walkable and
-- acceptable in one place, rather than one marked buffer per file to remember.
-- The view is the studio's one Review singleton, moved here if it lives
-- elsewhere, so there is never a second list to keep in step.
function M.show_review()
  local ok, marks = pcall(require, "core.marks")
  if not ok or #marks.review() == 0 then return nil end
  local studio = package.loaded["core.studio"]
  if not studio then return nil end
  return keeping_focus(function()
    studio.review = studio.review or require("core.reviewview")()
    local view = studio.review
    local node = root():get_node_for_view(view)
    local agent = agent_view()
    -- in the chat's own pane it would cover the chat: move it out
    if node and agent and node == root():get_node_for_view(agent) then
      node:_remove_view(view, root(), false)
      node = nil
    end
    view:refresh()
    if node then node:set_active_view(view) else land(view) end
    return view
  end)
end

-- ---------------------------------------------------------------- handoff
--
-- A command that needs a terminal -- a pager, an editor, a REPL, a monitor, a
-- `tail -f` -- cannot run captured: it waits on a tty that is not there, or
-- never exits, and the turn sits until the bash timeout kills it with nothing
-- to show. In the studio such a command is handed to a live PTY pane instead:
-- the person sees it and can type to it, the model gets the pane id back and
-- reads it with workspace action=read. Only after the approval gate said yes
-- (AgentView wraps the runner, not the gate), so a handoff never skips an ask.

-- Programs that take over a terminal whatever their arguments.
local TTY_PROGRAMS = {
  vi = true, vim = true, nvim = true, nano = true, emacs = true, micro = true, helix = true, hx = true,
  less = true, more = true, most = true, man = true,
  top = true, htop = true, btop = true, atop = true, nvtop = true,
  tmux = true, screen = true, watch = true, tig = true, lazygit = true, ranger = true, nnn = true,
}
-- Interpreters that are a REPL when given nothing to run.
local REPLS = { python = true, python3 = true, node = true, irb = true, lua = true, ghci = true,
  psql = true, mysql = true, sqlite3 = true, redis_cli = true }

local function words(command)
  local out = {}
  for w in command:gmatch("%S+") do out[#out + 1] = w end
  return out
end

-- Does `command` need a live terminal? Judged on the first program of a
-- plain command line only: a pipeline (`less x | cat`), a redirect or a list
-- (`a && b`) has its stdout taken already, so it is left to run captured.
function M.needs_terminal(command)
  if type(command) ~= "string" then return false end
  if command:find("[|;&<>`]") or command:find("$(", 1, true) then return false end
  local w = words(command)
  local i = 1
  -- env assignments and wrappers that do not change what runs
  while w[i] and (w[i]:find("^[%w_]+=") or w[i] == "sudo" or w[i] == "env" or w[i] == "exec"
      or w[i] == "command" or w[i] == "nice") do i = i + 1 end
  local prog = w[i] and w[i]:match("([^/]+)$")
  if not prog then return false end
  local key = prog:gsub("-", "_")
  if TTY_PROGRAMS[prog] then return true end
  if REPLS[key] then
    -- a REPL only with no script, no -c/-e and nothing piped in (checked above)
    return w[i + 1] == nil or w[i + 1] == "-i"
  end
  if prog == "tail" or prog == "journalctl" then
    for k = i + 1, #w do
      if w[k] == "-F" or w[k]:find("^%-%-follow") or w[k]:find("^%-%a*f") then return true end
    end
  end
  return false
end

-- How a handoff's result starts, so pull() can tell it from captured output
-- and not echo it into the agent-shell pane (the approval wrapper may pass a
-- copy of the input, so the result is the one thing both sides share).
M.HANDOFF_PREFIX = "This command needs a terminal, so it is running live in pane "

-- Run `command` in a live PTY pane beside the chat. Returns the tool result
-- the model sees (the pane id and how to read it), or nil, why when no pane
-- could start, in which case the caller runs it captured as usual.
function M.handoff(command, cwd)
  local view, err = keeping_focus(function()
    local v, why = make_view({ kind = "terminal", command = command, cwd = cwd })
    if not v then return nil, why end
    land(v)
    return v
  end)
  if not view then return nil, err end
  return string.format(M.HANDOFF_PREFIX .. "%d (%s) beside the chat; " ..
    "the person can see and type to it. Read its screen with the workspace tool: action=read pane=%d. " ..
    "Close it with action=close when done.", pane_id(view), view:get_name(), pane_id(view))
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
    if type(out) == "string" and out:sub(1, #M.HANDOFF_PREFIX) == M.HANDOFF_PREFIX then return end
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
function make_view(a)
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

-- Layouts by name: the shell's own serializer (shell/layout.lua), so a layout
-- the agent saves is the same plain data the per-project save writes, and
-- loading one goes through the same apply() a project switch uses (unsaved
-- buffers and views a layout cannot describe are kept, not dropped). Without a
-- name both act on the current project's layout, the one the window reopens
-- with.
local function layout_mod()
  local ok, layout = pcall(require, "shell.layout")
  local shell = package.loaded["shell"]
  if not ok or not (shell and shell.attached) then return nil end
  if not (bog and bog.store and bog.store.kv_get and bog.store.kv_set and bog.json) then return nil end
  return layout
end

local function layout_name(a)
  if a.name == nil or a.name == "" then return nil end
  local n = tostring(a.name)
  if not n:match("^[%w_.%-]+$") or #n > 64 then
    return nil, "name must be letters, digits, '.', '_' or '-' (at most 64)"
  end
  return n
end

function M.layout_key(name) return "studio.layout.named." .. name end

function ACTIONS.layout_save(a)
  local layout = layout_mod()
  if not layout then return "Tool error: [unavailable] no saved layouts in this window" end
  local name, err = layout_name(a)
  if err then return "Tool error: [bad_request] " .. err end
  local snap = layout.snapshot()
  local count = 0
  for _ in pairs(snap.workspaces) do count = count + 1 end
  if not name then
    local proj = package.loaded["project"]
    local project = proj and proj.current and proj.current() or "global"
    -- save() skips an unchanged layout; the agent asked, so write it now
    layout._saved[project] = nil
    layout.save(project)
    return string.format("saved the layout of %d workspace(s) as project %s's layout", count, project)
  end
  local wrote, why = bog.store.kv_set(M.layout_key(name), layout.encode(snap))
  if wrote == nil and why then return "Tool error: [io] " .. tostring(why) end
  return string.format("saved the layout of %d workspace(s) as '%s'", count, name)
end

function ACTIONS.layout_load(a)
  local layout = layout_mod()
  if not layout then return "Tool error: [unavailable] no saved layouts in this window" end
  local name, err = layout_name(a)
  if err then return "Tool error: [bad_request] " .. err end
  if not name then
    if not layout.load(nil, false) then return "Tool error: [not_found] this project has no saved layout" end
    return "loaded this project's saved layout"
  end
  local saved = layout.decode(bog.store.kv_get(M.layout_key(name)))
  if not saved then return "Tool error: [not_found] no saved layout '" .. name .. "'" end
  layout.apply(saved)
  return "loaded layout '" .. name .. "'"
end

-- Looking never asks; everything else rearranges the person's window.
M.READ_ACTIONS = { list = true, read = true }

function M.run(a)
  a = type(a) == "table" and a or {}
  local fn = ACTIONS[a.action]
  if not fn then
    return "Tool error: [bad_request] action must be one of list, split, open, focus, close, read, terminal, workspace, layout_save, layout_load"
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
      "layout_save stores every workspace's panes under name (or as this project's layout " ..
      "when name is omitted); layout_load puts a saved layout back. " ..
      "Anything but list and read asks the person first under the approval modes.",
    input_schema = {
      type = "object",
      properties = {
        action = { type = "string", enum = { "list", "split", "open", "focus", "close", "read", "terminal", "workspace",
          "layout_save", "layout_load" } },
        dir = { type = "string", enum = { "left", "right", "up", "down" } },
        kind = { type = "string", enum = { "file", "terminal", "empty" } },
        path = { type = "string" },
        line = { type = "integer" },
        command = { type = "string" },
        cwd = { type = "string" },
        pane = { type = "string", description = "pane id from list, or a path/name fragment" },
        lines = { type = "integer" },
        name = { type = "string", description = "workspace name, or a saved layout's name" },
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
