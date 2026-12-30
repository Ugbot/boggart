-- shell/registry.lua -- the grouped command registry: the ONE source that drives
-- the menu bar, the grouped choosers (menus + which-key), and key hints. Each
-- menu is an ordered list of { title, command } rows (or the SEP marker). The
-- commands themselves are the existing core/agent/root verbs -- this layer only
-- gives them structure, names, and a home.
local keymap = require "core.keymap"
local config = require "core.config"

local M = {}
M.SEP = { sep = true }

M.tree = {
  boggart = {
    { "Command palette\u{2026}", "core:find-command" },
    M.SEP,
    { "Welcome (set up a model)", "agent:welcome" },
    { "Settings\u{2026}",        "agent:settings" },
    { "Font\u{2026}",            "studio:set-font" },
    { "Font size\u{2026}",       "studio:font-size" },
    { "Reset fonts",         "studio:reset-fonts" },
    { "Reload harness",         "core:reload-module" },
    M.SEP,
    { "Quit",                   "core:quit" },
  },
  File = {
    { "New file",       "core:new-doc" },
    { "Open file\u{2026}",   "core:open-file" },
    { "Find file\u{2026}",   "core:find-file" },
    { "Open folder\u{2026}", "studio:open-folder" },
    { "Add folder\u{2026}",  "studio:add-folder" },
    { "Remove folder\u{2026}", "studio:remove-folder" },
    M.SEP,
    { "Save",           "doc:save" },
    { "Save as\u{2026}",     "doc:save-as" },
  },
  Edit = {
    { "Undo",  "doc:undo" }, { "Redo",  "doc:redo" }, M.SEP,
    { "Cut",   "doc:cut" },  { "Copy",  "doc:copy" }, { "Paste", "doc:paste" }, M.SEP,
    { "Find / replace\u{2026}", "find-replace:find" },
    M.SEP,
    { "Next conflict",            "conflicts:next" },
    { "Previous conflict",        "conflicts:previous" },
    { "Conflict: keep current",   "conflicts:accept-current" },
    { "Conflict: keep incoming",  "conflicts:accept-incoming" },
    { "Conflict: keep both",      "conflicts:accept-both" },
    M.SEP,
    { "Select all",  "doc:select-all" },
    { "Select word", "doc:select-word" },
    { "Select line", "doc:select-lines" },
    { "Cursors at all matches", "doc:cursors-at-all-matches" },
  },

  -- Toggle rows carry `state`, drawn as on/off in the dropdown: a switch you
  -- cannot read is a guess, not a control.
  View = {
    { "Workspace: Agent", "shell:workspace-agent" },
    { "Workspace: Edit",  "shell:workspace-edit" },
    { "Workspace: Fleet", "shell:workspace-fleet" },
    { "Workspace: Bmux",  "shell:workspace-bmux" },
    M.SEP,
    { "Theme (dark/light)", "shell:toggle-theme" },
    { "Session list", "studio:toggle-sidebar" },
    { "File tree",   "studio:toggle-files" },
    { "Fullscreen", "core:toggle-fullscreen" },
    M.SEP,
    { "Git gutter",  "git:toggle-gutter",
      state = function() return config.git_gutter end },
    { "Git blame",   "git:toggle-blame",
      state = function() return config.git_blame end },
    { "Minimap",     "minimap:toggle",
      state = function() return config.minimap end },
    { "Station completions", "station-complete:toggle",
      state = function() return config.station_complete end },
    { "Station diagnostics", "station-diagnostics:toggle",
      state = function() return config.station_diagnostics end },
    { "Ghost text", "ghost-text:toggle",
      state = function() return config.ghost_text end },
    { "Vim mode", "vim:toggle",
      state = function() return require("vimmode").enabled() end },
    M.SEP,
    { "Fold at caret", "fold:toggle" },
    { "Fold all",   "fold:fold-all" },
    { "Unfold all", "fold:unfold-all" },
    M.SEP,
    { "Open log",          "core:open-log" },
  },
  Go = {
    { "Go to line\u{2026}",    "doc:go-to-line" },
    { "Bookmarks\u{2026}",     "bookmarks:list" },
    { "Search the project\u{2026}", "project-search:find" },
    { "Next tab",         "root:switch-to-next-tab" },
    { "Previous tab",     "root:switch-to-previous-tab" },
    M.SEP,
    { "Split right",      "root:split-right" },
    { "Split down",       "root:split-down" },
    { "Close pane",       "root:close" },
  },
  Bmux = {
    { "Open Bmux",        "shell:workspace-bmux" },
    { "Join server layout", "bmux:join-layout" },
    { "Server workspaces", "bmux:server-workspaces" },
    { "Server surfaces", "bmux:server-surfaces" },
    { "Sessions / import / export", "bmux:sessions" },
    { "Refresh layout", "bmux:refresh-layout" },
    { "Disconnect layout", "bmux:disconnect-layout" },
    { "Retry project server", "bmux:retry-local" },
    M.SEP,
    { "New terminal",     "bmux:new-terminal" },
    { "New agent",        "bmux:new-agent" },
    { "New local agent\u{2026}", "bmux:new-local-agent" },
    { "Split right",      "bmux:split-right" },
    { "Split down",       "bmux:split-down" },
    { "Close terminal",   "bmux:close-terminal" },
    { "Zoom pane",        "bmux:zoom" },
    { "Next pane",        "bmux:next-pane" },
  },
  Agent = {
    { "New session",      "agent:new-session" },
    { "Resume session\u{2026}", "agent:resume-session" },
    { "Rename session\u{2026}", "agent:rename-session" },
    { "Delete session\u{2026}", "agent:delete-session" },
    M.SEP,
    { "Attach file\u{2026}",   "agent:attach-file" },
    { "Search chats\u{2026}",  "agent:search-sessions" },
    { "Set model\u{2026}",     "agent:set-model" },
    { "Models\u{2026}",        "agent:models" },
    { "Roles\u{2026}",         "agent:roles" },
    { "Run as role\u{2026}",   "agent:set-role" },
    { "Set endpoint\u{2026}",  "agent:set-endpoint" },
    { "Set API key\u{2026}",   "agent:set-api-key" },
    { "Approval mode\u{2026}", "agent:set-mode" },
    { "All settings\u{2026}",   "agent:settings-list" },
    { "Per-tool permissions\u{2026}", "agent:tool-permission" },
    { "Permissions",      "agent:show-permissions" },
    M.SEP,
    { "Explain selection", "agent:explain-selection" },
    { "Review selection",  "agent:review-selection" },
    { "Write tests for selection", "agent:test-selection" },
    M.SEP,
    { "Search history\u{2026}", "agent:history-search" },
    { "Toggle approvals",     "agent:toggle-approval" },
    { "Approve pending tool", "agent:approve" },
    { "Reject pending tool",  "agent:reject" },
    M.SEP,
    { "Compact now",      "agent:compact-now" },
    { "Usage",            "agent:show-usage" },
    { "Context",          "agent:show-context" },
    { "Edit message\u{2026}", "agent:edit-message" },
    { "Cancel turn",      "agent:cancel" },
  },
  Run = {
    { "Open fleet",        "shell:workspace-fleet" },
    { "Swarm dashboard",   "agent:swarm" },
    { "Review changes\u{2026}", "agent:review" },
    { "Open the swarm view",  "swarm:open" },
    { "Start the fleet",      "swarm:start" },
    { "Stop the fleet",       "swarm:stop" },
    M.SEP,
    { "Run automation\u{2026}",    "automations:run" },
    { "New automation\u{2026}",    "automations:new" },
    { "Manage automations\u{2026}", "automations:manage" },
    { "Workflows\u{2026}",          "agent:workflows" },
    M.SEP,
    { "Schedule automation\u{2026}", "automations:schedule" },
    { "Stop schedule",             "automations:stop-schedule" },
    M.SEP,
    -- Recipes: saved prompts you run again. These existed and were reachable
    -- only from the toolbar, which is why nobody found them.
    { "Run recipe\u{2026}",        "agent:run-recipe" },
    { "Save as recipe\u{2026}",    "agent:save-recipe" },
    { "Edit recipe\u{2026}",       "agent:edit-recipe" },
    { "Schedule recipe\u{2026}",   "agent:schedule-recipe" },
    { "Stop scheduled recipe",  "agent:stop-schedule" },
    M.SEP,
    { "ReAct until goal\u{2026}",  "agent:react" },
  },
  -- The inbound control plane: the C listener (src/lserve.c) plus the Lua
  -- routes (lua/control.lua). Its own menu because "boggart is a service you
  -- can talk to" is a different idea from "boggart is an app you are using",
  -- and burying it under Tools would hide the whole point.
  Project = {
    { "Switch project\u{2026}", "project:switch" },
    { "New project\u{2026}",    "project:new" },
    M.SEP,
    { "Write manifest",      "project:manifest" },
    { "Check manifest",      "project:check" },
    M.SEP,
    -- The built-in tracker (core/trackerview.lua over lua/tracker_view.lua).
    { "Tracker",                 "tracker:open" },
    { "Tracker: switch project\u{2026}", "tracker:pick-project" },
    { "Tracker: list / board",   "tracker:toggle-board" },
    M.SEP,
    -- The book you are writing (core/storyview.lua over lua/story/view.lua).
    { "Story",                   "story:open" },
    { "Story: switch book\u{2026}",   "story:pick-book" },
    { "Story: next view",        "story:next-view" },
    { "Story: as of story time\u{2026}", "story:set-time" },
    M.SEP,
    -- The control plane: boggart as a service you can talk to (src/lserve.c
    -- + lua/control.lua).
    { "Start control plane",   "service:start" },
    { "Stop control plane",    "service:stop" },
    { "Control plane status",  "service:status" },
    { "Copy service URL",      "service:copy-url" },
    { "Copy service token",    "service:copy-token" },
  },

  Tools = {
    { "Library\u{2026}",     "agent:library" },
    { "Tools",          "agent:show-tools" },
    { "MCP servers",    "agent:list-mcp-servers" },
    { "Add MCP server\u{2026}", "agent:add-mcp-server" },
    { "Edit mcp_servers.lua", "agent:edit-mcp-servers" },
    { "Event handlers", "agent:show-event-handlers" },
    { "Panels\u{2026}",      "studio:open-panel" },
    -- agent:open-panel / agent:toggle-panel are the CHAT panel, not an
    -- agent-written drawing panel; the old label here claimed otherwise and
    -- sent people to the wrong feature.
    { "Open the chat panel", "agent:open-panel" },
    { "Toggle the chat panel", "agent:toggle-panel" },
    { "Edit panel\u{2026}",     "studio:edit-panel" },
    M.SEP,
    { "Voice input (toggle)", "agent:voice-toggle" },
    { "Talk (speak, and hear the answer)", "agent:talk-toggle",
      state = function() return require("core").talking ~= nil end },
    -- Read aloud is per project (lua/speak.lua); the row shows its state.
    { "Read replies aloud", "agent:speak-toggle",
      state = function()
        local ok, spk = pcall(require, "speak")
        return ok and spk.settings().enabled or false
      end },
    { "Stop reading", "agent:speak-stop" },
    { "Inline edit\u{2026}",    "agent:inline-edit" },
    { "Run command\u{2026}", "agent:run-command" },
  },
  Help = {
    { "Keyboard shortcuts\u{2026}", "help:shortcuts" },
    M.SEP,
    { "Show config",        "agent:show-config" },
  },
}

-- Turn a menu into command_view chooser items ({ text, cmd, info=keybinding }).
function M.choices(menu)
  local rows = M.tree[menu]
  if not rows then return nil end
  local out = {}
  for _, r in ipairs(rows) do
    if not r.sep then
      local info = keymap.get_binding(r[2])
      if not info and r.state then
        local v = r.state()
        info = v == true and "on" or v == false and "off" or tostring(v)
      end
      out[#out + 1] = { text = r[1], cmd = r[2], info = info or "" }
    end
  end
  return out
end

-- Load the shortcuts surface so `help:shortcuts` and its bindings (F1 / ?) are
-- registered -- registry is required early (by the menu bar at attach).
require "shell.shortcuts"

return M
