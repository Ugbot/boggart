require "core.strict"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local command
local keymap
local RootView
local StatusView
local CommandView
local Doc

local core = {}


-- ---- the project file list --------------------------------------------------
--
-- lite rebuilt this list from scratch on a timer: one system.list_dir per
-- directory and one system.get_file_info per entry, every
-- config.project_scan_rate seconds, forever. On this repository that is ~800
-- directories and ~4,100 entries -- about 20ms of syscalls every five seconds
-- to usually discover that nothing had changed, and up to five seconds of the
-- window disagreeing with the disk when something had.
--
-- What replaces it is a kernel filesystem watcher (system.dirmonitor, see
-- studio/src/api/dirmonitor.c) feeding a tree that is patched rather than
-- rebuilt. A change always arrives as "this directory needs re-reading", so the
-- work is one list_dir plus one get_file_info per entry of that one directory,
-- and the flat list every consumer iterates is spliced in place. Adding one
-- file does not touch the other four thousand entries.
--
-- The polling scan is still here and still correct. It is what runs where the
-- platform has no watcher, where the watcher refuses to start, and where the
-- kernel's watch limit is exhausted -- inotify's is a per-user sysctl, commonly
-- 8192, shared with everything else the user is running. Which of the two is
-- active is readable from core.project_scan_mode and core.project_scan_status(),
-- because the first question to ask about a stale file list is which mode it
-- was in.

-- These describe this mechanism and nothing outside it has an opinion about
-- them, so they are set here rather than in core.config -- which still gets the
-- final word, since `user` loads after this file.
config.project_watch_rate = 0.25   -- how often to drain the watcher when quiet
config.project_settle_time = 0.1   -- quiet period before acting on a burst
config.project_settle_max  = 1.0   -- ...but never stall a burst longer than this

local project = {
  roots = {},        -- root nodes, in the order their entries appear in the list
  nodes = {},        -- path -> directory node, for every directory tracked
  owned = nil,       -- the core.project_files table this module built
  monitor = nil,
  recursive = false, -- one watch covers a whole tree (FSEvents, win32)
  exhausted = false, -- the kernel refused another watch
  version = 0,
}


local function compare_file(a, b)
  return a.filename < b.filename
end


-- Remove `remove` entries at `at` and put `insert` there instead, in one move.
-- The source range deliberately runs past the end of the table so the tail is
-- cleared with nils by the same operation; this is lite-xl's common.splice.
local function splice(t, at, remove, insert)
  insert = insert or {}
  local n = #insert
  if remove ~= n then table.move(t, at + remove, #t + remove, at + n) end
  table.move(insert, 1, n, at, t)
end


-- Read one directory. This is the only place that touches the filesystem, and
-- the whole point of the rewrite is that it is called for the directories that
-- changed rather than for all of them.
local function read_dir(path, scan)
  local all = system.list_dir(path)
  if not all then return nil end
  local size_limit = config.file_size_limit * 10e5
  local dirs, files = {}, {}
  for _, file in ipairs(all) do
    if scan then scan.checkpoint() end
    if not common.match_pattern(file, config.ignore_files) then
      local filename = (path ~= "." and path .. PATHSEP or "") .. file
      local info = system.get_file_info(filename)
      if info and info.size < size_limit then
        info.filename = filename
        table.insert(info.type == "dir" and dirs or files, info)
      end
    end
  end
  table.sort(dirs, compare_file)
  table.sort(files, compare_file)
  return dirs, files
end


local function touch(structural)
  core.redraw = true
  if structural then
    -- Consumers that cache anything derived from the *shape* of the list (the
    -- tree view's collapsed-subtree skips) key off this. The list table itself
    -- no longer changes identity on every scan, so identity is no longer a
    -- usable signal that it changed.
    project.version = project.version + 1
    core.project_files_version = project.version
  end
end


-- A node's subtree occupies `span` consecutive entries of core.project_files,
-- laid out exactly as lite's depth-first walk laid them out: the directory's own
-- entry, then each subdirectory's whole subtree in name order, then the
-- directory's files in name order. Keeping the span lets any entry's index be
-- computed without searching the flat list.
local function own_span(node)
  local n = node.info and 1 or 0
  for _, d in ipairs(node.dirs) do n = n + d.span end
  return n + #node.files
end


local function adjust_span(node, delta)
  while node do
    node.span = node.span + delta
    node = node.parent
  end
end


local function build_node(path, parent, info, scan)
  local node = { path = path, parent = parent, info = info,
                 dirs = {}, files = {}, span = 0 }
  local nodes = scan and scan.nodes or project.nodes
  nodes[path] = node
  if scan then scan.checkpoint() end
  local dirs, files = read_dir(path, scan)
  if dirs then
    for _, di in ipairs(dirs) do
      node.dirs[#node.dirs + 1] = build_node(di.filename, node, di, scan)
    end
    node.files = files
  end
  node.span = own_span(node)
  return node
end


local function flatten(node, out, scan)
  if scan then scan.checkpoint() end
  if node.info then out[#out + 1] = node.info end
  for _, d in ipairs(node.dirs) do flatten(d, out, scan) end
  for _, f in ipairs(node.files) do
    if scan then scan.checkpoint() end
    out[#out + 1] = f
  end
  return out
end


local function forget_node(node)
  if node.watch_id and project.monitor then
    project.monitor:unwatch(node.watch_id)
    node.watch_id = nil
  end
  project.nodes[node.path] = nil
  for _, d in ipairs(node.dirs) do forget_node(d) end
end


local function watch_subtree(node)
  local m = project.monitor
  if not m or project.exhausted then return end
  if project.recursive and node.parent then return end
  if not node.watch_id then
    local id, err = m:watch(node.path)
    if id then
      node.watch_id = id
    else
      -- ENOSPC here is inotify's per-user watch limit. Stop asking -- every
      -- refusal costs a syscall -- say so once, and let the periodic scan cover
      -- what is not watched. A watcher that quietly stops noticing changes is
      -- worse than the polling it replaced.
      project.exhausted = true
      project.watch_error = err
      core.log_quiet("dirmonitor: %s after %d watches; polling the rest every %gs",
        tostring(err), m:count(), config.project_scan_rate)
      return
    end
  end
  if not project.recursive then
    for _, d in ipairs(node.dirs) do watch_subtree(d) end
  end
end


-- Index of the first flat entry belonging to this node's subtree.
local function node_start(node)
  local parent = node.parent
  if not parent then
    local i = 1
    for _, r in ipairs(project.roots) do
      if r == node then return i end
      i = i + r.span
    end
    return i
  end
  local i = node_start(parent) + (parent.info and 1 or 0)
  for _, d in ipairs(parent.dirs) do
    if d == node then return i end
    i = i + d.span
  end
  return i
end


local function child_dir_start(node, idx)
  local i = node_start(node) + (node.info and 1 or 0)
  for k = 1, idx - 1 do i = i + node.dirs[k].span end
  return i
end


local function files_start(node)
  local i = node_start(node) + (node.info and 1 or 0)
  for _, d in ipairs(node.dirs) do i = i + d.span end
  return i
end


local function remove_child_dir(node, idx)
  local child = node.dirs[idx]
  local pos = child_dir_start(node, idx)
  splice(core.project_files, pos, child.span, nil)
  table.remove(node.dirs, idx)
  adjust_span(node, -child.span)
  forget_node(child)
  touch(true)
end


local function add_child_dir(node, info, idx)
  local pos = child_dir_start(node, idx)
  local child = build_node(info.filename, node, info)
  table.insert(node.dirs, idx, child)
  adjust_span(node, child.span)
  splice(core.project_files, pos, 0, flatten(child, {}))
  watch_subtree(child)
  touch(true)
end


local function remove_file(node, idx)
  splice(core.project_files, files_start(node) + idx - 1, 1, nil)
  table.remove(node.files, idx)
  adjust_span(node, -1)
  touch(true)
end


local function add_file(node, info, idx)
  splice(core.project_files, files_start(node) + idx - 1, 0, { info })
  table.insert(node.files, idx, info)
  adjust_span(node, 1)
  touch(true)
end


-- Re-read one directory and patch the difference into the flat list. Returns
-- the node that should be refreshed next -- the parent, when this directory has
-- gone away and only the parent can say so -- or nil when there is nothing more
-- to do.
local function refresh_dir(node)
  local dirs, files = read_dir(node.path)
  if not dirs then
    if node.parent then return node.parent end
    -- A root that has gone away (unmounted, deleted, unplugged) must not take
    -- the scanner down with it; it contributes nothing until it comes back.
    while #node.dirs > 0 do remove_child_dir(node, 1) end
    while #node.files > 0 do remove_file(node, 1) end
    return nil
  end

  -- Both lists are sorted by the same key, so one merge walk finds exactly what
  -- appeared, what went away, and what merely changed on disk. A rename shows up
  -- as one of each, which is the honest reading: an editor saving a file writes
  -- a temporary and renames over the target, so "the file moved" would be a
  -- guess where "this directory changed" is a fact.
  local oi, ni = 1, 1
  while oi <= #node.dirs or ni <= #dirs do
    local o, n = node.dirs[oi], dirs[ni]
    if o and (not n or o.path < n.filename) then
      remove_child_dir(node, oi)
    elseif n and (not o or n.filename < o.path) then
      add_child_dir(node, n, oi)
      oi, ni = oi + 1, ni + 1
    else
      if o.info and o.info.modified ~= n.modified then
        o.info.modified = n.modified
        touch(false)
      end
      oi, ni = oi + 1, ni + 1
    end
  end

  oi, ni = 1, 1
  while oi <= #node.files or ni <= #files do
    local o, n = node.files[oi], files[ni]
    if o and (not n or o.filename < n.filename) then
      remove_file(node, oi)
    elseif n and (not o or n.filename < o.filename) then
      add_file(node, n, oi)
      oi, ni = oi + 1, ni + 1
    else
      if o.modified ~= n.modified or o.size ~= n.size then
        o.modified, o.size = n.modified, n.size
        touch(false)
      end
      oi, ni = oi + 1, ni + 1
    end
  end
  return nil
end


local function rebuild()
  -- Every root, not just the one the process started in.
  --
  -- The project used to be exactly the directory boggart was launched from,
  -- with no way to add another -- so working across two checkouts meant two
  -- windows. Roots are relative "." plus any absolute paths added at runtime;
  -- entries from an added root carry their absolute path, which is what makes
  -- them openable and what tells them apart in the tree.
  local paths = { "." }
  for _, r in ipairs(core.project_roots or {}) do paths[#paths + 1] = r end

  -- A full scan must not monopolize the UI coroutine. Stage its graph/list
  -- privately so a yield never exposes an incomplete tree to consumers.
  local owner, cwd = core.project_files, system.absolute_path(".")
  local cancelled = {}
  local scan = { nodes = {} }
  local operations, slice_start = 0, system.get_time()
  local function validate()
    local roots = core.project_roots or {}
    if core.project_files ~= owner or system.absolute_path(".") ~= cwd
    or #roots ~= #paths - 1 then error(cancelled, 0) end
    for i, root in ipairs(roots) do
      if root ~= paths[i + 1] then error(cancelled, 0) end
    end
  end
  scan.checkpoint = function()
    operations = operations + 1
    if operations % 32 == 0
    and (operations >= 128 or system.get_time() - slice_start >= 0.002) then
      coroutine.yield(0)
      validate()
      operations, slice_start = 0, system.get_time()
    end
  end
  local list, roots = {}, {}
  local ok, why = pcall(function()
    for _, path in ipairs(paths) do
      local node = build_node(path, nil, nil, scan)
      if path ~= "." and #node.dirs == 0 and #node.files == 0
      and not system.get_file_info(path) then
        core.log_quiet("project root is unreadable: %s", path)
      end
      roots[#roots + 1] = node
      flatten(node, list, scan)
    end
    validate()
  end)
  if not ok then
    if why == cancelled then return false end
    error(why, 0)
  end

  -- No yields during watcher transition/publication: the previous graph and
  -- its watches remain valid until the complete replacement is ready.
  for _, r in ipairs(project.roots) do forget_node(r) end
  project.roots, project.nodes = roots, scan.nodes
  project.exhausted, project.watch_error = false, nil
  for _, r in ipairs(project.roots) do watch_subtree(r) end

  core.project_files = list
  project.owned = list
  project.cwd = cwd
  -- Counted because a full rescan is the expensive path and the one that means
  -- something went wrong -- a burst too large to coalesce, a root swapped out.
  -- A number that climbs while nothing is happening is the bug report.
  core.project_rescans = (core.project_rescans or 0) + 1
  touch(true)
  return true
end


local function roots_changed()
  local want = core.project_roots or {}
  if #project.roots ~= #want + 1 then return true end
  for i, path in ipairs(want) do
    if project.roots[i + 1].path ~= path then return true end
  end
  return false
end


-- The watcher reports paths built from the string it was handed at watch time,
-- so the root comes back as "." and its children as "./src". The tree calls that
-- directory "src".
local function normalise(path)
  if path == "." or path == "" then return "." end
  return (path:gsub("^%./", ""))
end


-- Drop events for anything the project does not contain. On a recursive backend
-- this matters a lot: FSEvents reports the whole subtree, so a `git` operation
-- delivers hundreds of paths under .git that the file list has never held and
-- must not be made to rescan for.
local function is_ignored(path)
  local rel = path
  for _, r in ipairs(project.roots) do
    if r.path ~= "." and path:sub(1, #r.path) == r.path then
      rel = path:sub(#r.path + 1)
      break
    end
  end
  for name in rel:gmatch("[^/\\]+") do
    if name ~= "." and common.match_pattern(name, config.ignore_files) then
      return true
    end
  end
  return false
end


local function nearest_node(path)
  local p = path
  while p and p ~= "" do
    local node = project.nodes[p]
    if node then return node end
    local up = p:match("^(.*)[/\\][^/\\]+$")
    if up == p then return nil end
    if not up then return project.nodes["."] end  -- a bare relative name
    p = up
  end
  return nil
end


local function refresh_paths(pending)
  local paths = {}
  for p in pairs(pending) do paths[#paths + 1] = p end
  -- Shortest first: refreshing a parent can create or destroy the very node a
  -- longer path names, and a file created in a brand new subdirectory is only
  -- reachable once the parent has been told the subdirectory exists.
  table.sort(paths, function(a, b) return #a < #b end)
  for i, p in ipairs(paths) do
    local node = project.nodes[p] or nearest_node(p)
    while node do node = refresh_dir(node) end
    -- Spread a burst over frames rather than dropping one; run_threads stops us
    -- at the frame budget anyway, this just gives it the chance.
    if i % 8 == 0 then coroutine.yield() end
  end
end


local function poll_all()
  local owner, cwd = core.project_files, system.absolute_path(".")
  local paths = {}
  for p in pairs(project.nodes) do paths[#paths + 1] = p end
  table.sort(paths, function(a, b) return #a < #b end)
  for i, p in ipairs(paths) do
    local node = project.nodes[p]   -- may have been dropped earlier in this pass
    while node do node = refresh_dir(node) end
    if i % 16 == 0 then
      coroutine.yield()
      if core.project_files ~= owner or system.absolute_path(".") ~= cwd then return false end
    end
  end
  return true
end


local function open_monitor()
  -- The escape hatch for the first question a stale file list raises. Running
  -- with this set forces the periodic scan, so "does it go away without the
  -- watcher" can be answered without a rebuild.
  if os.getenv("BOGGART_STUDIO_NO_WATCH") then
    core.log_quiet("BOGGART_STUDIO_NO_WATCH set; polling every %gs",
      config.project_scan_rate)
    return
  end
  if not system.dirmonitor_caps then return end
  local caps = system.dirmonitor_caps()
  if not caps.available then
    core.log_quiet("no filesystem watcher on this platform; polling every %gs",
      config.project_scan_rate)
    return
  end
  local m, err = system.dirmonitor()
  if not m then
    core.log_quiet("dirmonitor unavailable (%s); polling every %gs",
      tostring(err), config.project_scan_rate)
    return
  end
  project.monitor = m
  project.caps = caps
  project.recursive = caps.recursive and true or false
end


local function update_mode()
  local m = project.monitor
  core.project_watch_count = m and m:count() or 0
  core.project_scan_mode =
    (not m and "polling") or (project.exhausted and "partial") or "watching"
end


-- One line for the status bar and for `boggart doctor`: if someone reports a
-- file list that disagrees with the disk, this is the first thing to ask for.
function core.project_scan_status()
  local n = core.project_watch_count or 0
  local backend = project.caps and project.caps.backend or "none"
  if core.project_scan_mode == "watching" then
    return string.format("watching %d %s via %s",
      n, n == 1 and "directory" or "directories", backend)
  elseif core.project_scan_mode == "partial" then
    return string.format("watching %d via %s, polling the rest every %gs (%s)",
      n, backend, config.project_scan_rate, tostring(project.watch_error))
  end
  return string.format("polling every %gs, no watcher", config.project_scan_rate)
end


local function project_scan_thread()
  local pending, dirty_since, last_event, overflowed
  local next_poll = 0
  local function clear()
    pending, dirty_since, last_event, overflowed = {}, nil, 0, false
  end
  clear()

  while true do
    ::retry::
    if core.project_files ~= project.owned or roots_changed()
    or project.cwd ~= system.absolute_path(".") then
      -- Someone replaced the list or changed the roots underneath us --
      -- studio.work_in chdirs and resets both. Every path held here is relative
      -- to a directory we may no longer be in, so start again.
      if not rebuild() then clear(); coroutine.yield(0); goto retry end
      clear()
      -- The staged traversal yielded before the new watches were installed.
      -- Reconcile once with those watches active, so changes during the build
      -- are not lost on a fully watched project that otherwise never polls.
      if not poll_all() then clear(); coroutine.yield(0); goto retry end
      next_poll = system.get_time() + config.project_scan_rate
    end

    local now = system.get_time()
    local wait = config.project_scan_rate

    if project.monitor then
      local dirs, of = project.monitor:check()
      local accepted = false
      if of then overflowed, accepted = true, true end
      for _, path in ipairs(dirs or {}) do
        local p = normalise(path)
        if not pending[p] and not is_ignored(p) then
          pending[p], accepted = true, true
        end
      end
      if accepted then
        last_event = now
        dirty_since = dirty_since or now
      end

      if dirty_since
      and (now - last_event >= config.project_settle_time
           or now - dirty_since >= config.project_settle_max) then
        if overflowed then
          -- More distinct directories changed than the coalescer will hold,
          -- which means a checkout or a build ran. One bounded full rescan
          -- cannot miss anything; an unbounded list of directory rescans is
          -- neither bounded nor obviously complete.
          if not rebuild() then clear(); coroutine.yield(0); goto retry end
          if not poll_all() then clear(); coroutine.yield(0); goto retry end
        else
          refresh_paths(pending)
        end
        clear()
        next_poll = system.get_time() + config.project_scan_rate
      end

      -- Draining a burst is the only time this thread is worth waking often.
      -- Quiet, it runs at the same cadence the frame loop already idles at, so
      -- watching costs no more wakeups than not watching did.
      wait = dirty_since and (config.project_settle_time / 2)
        or config.project_watch_rate
    end

    -- Anything not covered by a watch still has to be noticed, so the periodic
    -- scan keeps running whenever the watcher is absent or incomplete.
    if (not project.monitor or project.exhausted) and now >= next_poll then
      if not poll_all() then clear(); coroutine.yield(0); goto retry end
      next_poll = system.get_time() + config.project_scan_rate
    end

    update_mode()
    coroutine.yield(wait)
  end
end


function core.init()
  command = require "core.command"
  keymap = require "core.keymap"
  RootView = require "core.rootview"
  StatusView = require "core.statusview"
  CommandView = require "core.commandview"
  Doc = require "core.doc"

  local project_dir = EXEDIR
  local files = {}
  local link
  for i = 2, #ARGS do
    local info = system.get_file_info(ARGS[i]) or {}
    if ARGS[i]:find("^bmux:") then
      link = ARGS[i]
    elseif info.type == "file" then
      table.insert(files, system.absolute_path(ARGS[i]))
    elseif info.type == "dir" then
      project_dir = ARGS[i]
    end
  end

  system.chdir(project_dir)

  core.frame_start = 0
  core.clip_rect_stack = {{ 0,0,0,0 }}
  core.log_items = {}
  core.docs = {}
  core.threads = setmetatable({}, { __mode = "k" })
  core.project_files = {}
  core.project_files_version = 0
  core.project_roots = {}
  core.project_scan_mode = "polling"
  core.project_watch_count = 0
  core.project_rescans = 0
  core.redraw = true

  core.root_view = RootView()
  core.command_view = CommandView()
  core.status_view = StatusView()

  core.root_view.root_node:split("down", core.command_view, true)
  core.root_view.root_node.b:split("down", core.status_view, true)

  open_monitor()
  core.add_thread(project_scan_thread)
  command.add_defaults()
  -- Markdown preview view: load it so its commands/keymap register even before a
  -- .md file is opened. Best-effort -- a failure must not stop the editor.
  pcall(require, "core.markdownview")

  -- boggart-studio: the agent panel, its commands and its configuration
  -- surfaces. Loaded before plugins and the user module so both can override
  -- anything it sets, which is the same courtesy lite extends to its own
  -- defaults. Failing to load must not stop the editor coming up -- an editor
  -- that cannot reach a model is still an editor.
  if bog then
    -- The shell (menu bar + AGENT/EDIT/FLEET workspaces, studio/data/shell) is
    -- the window. The engine -- commands, AgentView, the swarm -- still lives in
    -- core.studio; the shell only supplies the chrome. The old "everything is a
    -- tab" composition is kept one release behind BOGGART_STUDIO_LEGACY=1; the
    -- interim activity-rail composition has been removed.
    core.studio = core.try(require, "core.studio") and require "core.studio" or nil
    core.try(require, "core.workflows")
    core.try(require, "core.trackerview")
    -- story:open, the book you are writing (story model M6, lua/story/view.lua)
    core.try(require, "core.storyview")
    -- inbox:open, the cross-agent approval inbox (BMUX-164)
    core.try(require, "core.inboxview")
    -- goals:open, a goal's workers, asks and review evidence (BSWARM-15)
    core.try(require, "core.goalsview")
    -- team:read-along, a session someone shared, followed live (BTEAM-32)
    core.try(require, "core.readalongview")
    local function attach_legacy()
      if core.studio then core.try(core.studio.attach_legacy) end
    end
    if os.getenv("BOGGART_STUDIO_LEGACY") then
      attach_legacy()
    else
      core.shell = core.try(require, "shell") and require "shell" or nil
      if core.shell then core.try(core.shell.attach) end
      -- If the shell cannot come up, fall back to legacy so the editor still does.
      if not (core.shell and core.shell.attached) then attach_legacy() end
    end
  end
  -- Modal (neovim-style) editing. Loaded unconditionally so its commands and
  -- the `vim:toggle` binding always exist; it stays dormant until
  -- config.vim_mode is true. Loaded before plugins so a plugin can override it.
  core.try(require, "core.vim")
  local got_plugin_error = not core.load_plugins()
  -- The user's key bindings (docs/keybindings.md, lua/keyfile.lua): after the
  -- plugins so they win over plugin defaults, before the user module so that
  -- still has the last word. A bad entry or file is logged and skipped; the
  -- defaults stay. Re-read on demand by core:reload-keybindings.
  if bog then
    local function apply_keybindings()
      local kf = require "keyfile"
      local spec, problems = kf.load()
      for _, p in ipairs(kf.apply_studio(spec, keymap, command)) do problems[#problems + 1] = p end
      for _, p in ipairs(problems) do core.error("keybindings: %s", p) end
    end
    core.try(apply_keybindings)
    command.add(nil, { ["core:reload-keybindings"] = function()
      core.try(apply_keybindings)
      core.try(function() require("keyslist").write_snapshot(keymap) end)
    end })
  end
  local got_user_error = not core.try(require, "user")
  local got_project_error = not core.load_project_module()
  -- `boggart keys list` (lua/keyslist.lua) cannot build the studio's keymap
  -- without a window, so record the finished one: after the user and project
  -- modules, which can still bind keys.
  if bog then core.try(function() require("keyslist").write_snapshot(keymap) end) end

  -- A scripted entry point, for driving the GUI without a human at the
  -- keyboard. The panel-attachment bug this exists to catch was invisible to
  -- every headless test of the view -- the view was fine; it was never added
  -- to the node tree -- and only a rendered frame showed it. Deliberately an
  -- environment variable rather than a flag: it must not clobber the user
  -- module, which is the file a person keeps their own config in.
  local script = os.getenv("BOGGART_STUDIO_SCRIPT")
  if script then core.try(dofile, script) end

  -- MCP is started from studio.attach (studio.start_mcp), after the first
  -- present. Starting it here as well spawned a second llm-station child
  -- that abort()ed on a ZMQ bind race about two seconds after launch.

  for _, filename in ipairs(files) do
    core.root_view:open_doc(core.open_doc(filename))
  end
  -- a desktop that opens links by running the program with one (Linux)
  if link then core.try(function() require("core.inboxview").open_link(link) end) end

  if got_plugin_error or got_user_error or got_project_error then
    command.perform("core:open-log")
  end
end


-- math.floor: Lua 5.3+ rejects a float for %d, where 5.2 truncated silently.
local temp_uid = math.floor((system.get_time() * 1000) % 0xffffffff)
local temp_file_prefix = string.format(".lite_temp_%08x", temp_uid)
local temp_file_counter = 0

local function delete_temp_files()
  for _, filename in ipairs(system.list_dir(EXEDIR)) do
    if filename:find(temp_file_prefix, 1, true) == 1 then
      os.remove(EXEDIR .. PATHSEP .. filename)
    end
  end
end

function core.temp_filename(ext)
  temp_file_counter = temp_file_counter + 1
  return EXEDIR .. PATHSEP .. temp_file_prefix
      .. string.format("%06x", temp_file_counter) .. (ext or "")
end


function core.quit(force)
  if force then
    delete_temp_files()
    core.quit_requested=true
    return
  end
  local dirty_count = 0
  local dirty_name
  for _, doc in ipairs(core.docs) do
    if doc:is_dirty() then
      dirty_count = dirty_count + 1
      dirty_name = doc:get_name()
    end
  end
  if dirty_count > 0 then
    local text
    if dirty_count == 1 then
      text = string.format("\"%s\" has unsaved changes. Quit anyway?", dirty_name)
    else
      text = string.format("%d docs have unsaved changes. Quit anyway?", dirty_count)
    end
    local confirm = system.show_confirm_dialog("Unsaved Changes", text)
    if not confirm then return end
  end
  core.quit(true)
end


function core.load_plugins()
  local no_errors = true
  local files = system.list_dir(DATADIR .. "/plugins") or {}
  for _, filename in ipairs(files) do
    local modname = "plugins." .. filename:gsub(".lua$", "")
    local ok = core.try(require, modname)
    if ok then
      core.log_quiet("Loaded plugin %q", modname)
    else
      no_errors = false
    end
  end
  return no_errors
end


function core.load_project_module()
  local filename = ".lite_project.lua"
  if system.get_file_info(filename) then
    return core.try(function()
      local fn, err = loadfile(filename)
      if not fn then error("Error when loading project module:\n\t" .. err) end
      fn()
      core.log_quiet("Loaded project module")
    end)
  end
  return true
end


function core.reload_module(name)
  local old = package.loaded[name]
  package.loaded[name] = nil
  local new = require(name)
  if type(old) == "table" then
    for k, v in pairs(new) do old[k] = v end
    package.loaded[name] = old
  end
end


function core.set_active_view(view)
  assert(view, "Tried to set active view to nil")
  if view ~= core.active_view then
    if core.active_view and core.active_view.on_focus_lost then core.active_view:on_focus_lost() end
    core.last_active_view = core.active_view
    core.active_view = view
    if view.on_focus_gained then view:on_focus_gained() end
  end
end


-- Anonymous threads used to be keyed by #core.threads + 1 and removed with
-- table.remove, which renumbered every later thread -- so a thread finishing
-- silently handed its key, and its wake time, to the one after it. Keys are
-- handed out from a counter now and cleared by key, never shifted.
local thread_counter = 0

function core.add_thread(f, weak_ref)
  local key = weak_ref
  if not key then
    thread_counter = thread_counter + 1
    key = thread_counter
  end
  local fn = function() return core.try(f) end
  core.threads[key] = { cr = coroutine.create(fn), wake = 0 }
  return key   -- a truthy handle: callers use it to tell "scheduled" from a no-op stub
end


function core.push_clip_rect(x, y, w, h)
  local x2, y2, w2, h2 = table.unpack(core.clip_rect_stack[#core.clip_rect_stack])
  local r, b, r2, b2 = x+w, y+h, x2+w2, y2+h2
  x, y = math.max(x, x2), math.max(y, y2)
  b, r = math.min(b, b2), math.min(r, r2)
  w, h = r-x, b-y
  table.insert(core.clip_rect_stack, { x, y, w, h })
  renderer.set_clip_rect(x, y, w, h)
end


function core.pop_clip_rect()
  table.remove(core.clip_rect_stack)
  local x, y, w, h = table.unpack(core.clip_rect_stack[#core.clip_rect_stack])
  renderer.set_clip_rect(x, y, w, h)
end


function core.open_doc(filename)
  if filename then
    -- try to find existing doc for filename
    local abs_filename = system.absolute_path(filename)
    for _, doc in ipairs(core.docs) do
      if doc.filename
      and abs_filename == system.absolute_path(doc.filename) then
        return doc
      end
    end
  end
  -- no existing doc for filename; create new
  local doc = Doc(filename)
  table.insert(core.docs, doc)
  core.log_quiet(filename and "Opened doc \"%s\"" or "Opened new doc", filename)
  return doc
end


function core.get_views_referencing_doc(doc)
  local res = {}
  local views = core.root_view.root_node:get_children()
  for _, view in ipairs(views) do
    if view.doc == doc then table.insert(res, view) end
  end
  return res
end


local function log(icon, icon_color, fmt, ...)
  local text = string.format(fmt, ...)
  if icon then
    core.status_view:show_message(icon, icon_color, text)
  end

  local info = debug.getinfo(2, "Sl")
  local at = string.format("%s:%d", info.short_src, info.currentline)
  local item = { text = text, time = os.time(), at = at }
  table.insert(core.log_items, item)
  if #core.log_items > config.max_log_items then
    table.remove(core.log_items, 1)
  end
  return item
end


function core.log(...)
  return log("i", style.text, ...)
end


function core.log_quiet(...)
  return log(nil, nil, ...)
end


function core.error(...)
  return log("!", style.accent, ...)
end


function core.try(fn, ...)
  local err
  local ok, res = xpcall(fn, function(msg)
    local item = core.error("%s", msg)
    item.info = debug.traceback(nil, 2):gsub("\t", "")
    err = msg
  end, ...)
  if ok then
    return true, res
  end
  return false, err
end


function core.on_event(type, ...)
  local did_keymap = false
  -- talk mode: a key or a click, wherever it goes, stops the reply being read
  local hush = core.talking and core.talking:before_input(type, ...)
  if type == "textinput" then
    core.root_view:on_text_input(...)
  elseif type == "keypressed" then
    local handled,suppress_text=keymap.on_key_pressed(...)
    did_keymap=suppress_text==nil and handled or suppress_text
  elseif type == "keyreleased" then
    keymap.on_key_released(...)
  elseif type == 'textediting' then
    if core.active_view.on_text_editing then core.active_view:on_text_editing(...) end
  elseif type == 'focus' then
    local focused=...; core.window_focused=focused
    if not focused then keymap.clear_modifiers() end
    if core.active_view.on_window_focus then core.active_view:on_window_focus(focused) end
  elseif type == "mousemoved" then
    core.root_view:on_mouse_moved(...)
  elseif type == "mousepressed" then
    core.root_view:on_mouse_pressed(...)
  elseif type == "mousereleased" then
    core.root_view:on_mouse_released(...)
  elseif type == "mousewheel" then
    core.root_view:on_mouse_wheel(...)
  elseif type == "filedropped" then
    local filename, mx, my = ...
    -- macOS hands a bmux:// link to the app the way it hands it a file (SDL's
    -- drop event). A dropped file always has an absolute path.
    if filename:find("^bmux:") then
      core.try(function() require("core.inboxview").open_link(filename) end)
      return did_keymap
    end
    local info = system.get_file_info(filename)
    -- The view under the pointer may take the file itself: the chat attaches
    -- it to the next prompt rather than opening it in an editor tab.
    local target = core.root_view.root_node:get_child_overlapping_point(mx, my)
    local tview = target and target.active_view
    if info and info.type == "file" and tview and tview.on_file_dropped
       and tview:on_file_dropped(filename) then
      core.redraw = true
    elseif info and info.type == "dir" then
      system.exec(string.format("%q %q", EXEFILE, filename))
    else
      local ok, doc = core.try(core.open_doc, filename)
      if ok then
        local node = core.root_view.root_node:get_child_overlapping_point(mx, my)
        node:set_active_view(node.active_view)
        core.root_view:open_doc(doc)
      end
    end
  elseif type == "quit" then
    core.quit()
  end
  if hush then hush() end
  return did_keymap
end


-- A discrete event (menu open, font reload, theme switch) needs a few
-- settled frames after it. request_frames(n) keeps the loop drawing for n
-- frames; the counter is consumed in core.step, never backwards mid-burst.
core.frames_to_render = 0

function core.request_frames(n)
  core.frames_to_render = math.max(core.frames_to_render, n or 2)
  core.redraw = true
end

function core.step()
  if system.pump_uv then system.pump_uv() end
  -- handle events
  local did_keymap = false
  local mouse_moved = false
  local mouse = { x = 0, y = 0, dx = 0, dy = 0 }
  local function flush_mouse()
    if not mouse_moved then return end
    core.try(core.on_event,"mousemoved",mouse.x,mouse.y,mouse.dx,mouse.dy)
    mouse_moved=false;mouse.dx,mouse.dy=0,0
  end

  local popout = require "core.popout"
  for type, a,b,c,d in system.poll_event do
    -- An event of a pop-out window goes to that window's view (BSTUD-100);
    -- its pointer is in that window's coordinates, so it is never coalesced
    -- with the main window's motion.
    local wid = system.event_window()
    local pop = popout.owns(wid) and wid or nil
    -- Coalesce adjacent motions without moving them past a release or key.
    if type~="mousemoved" or pop then flush_mouse()end
    if type == "mousemoved" and not pop then
      mouse_moved = true
      mouse.x, mouse.y = a, b
      mouse.dx, mouse.dy = mouse.dx + c, mouse.dy + d
    elseif type == "textinput" and did_keymap then
      did_keymap = false
    else
      local _, res
      if pop then _, res = core.try(popout.on_event, pop, type, a, b, c, d)
      else _, res = core.try(core.on_event, type, a, b, c, d) end
      if type=='keypressed' then did_keymap=res or false
      elseif type=='textinput' then did_keymap=false end
    end
    if type~='uv' then core.redraw=true; core.last_event=core.frame_start end
  end
  if core.frames_to_render > 0 then
    core.frames_to_render = core.frames_to_render - 1
    core.redraw = true
  end
  flush_mouse()
  if core.active_view.flush_input then core.active_view:flush_input() end

  local width, height = renderer.get_size()

  -- update
  core.root_view.size.x, core.root_view.size.y = width, height
  core.root_view:update()
  popout.update()
  if not core.redraw then return false end
  core.redraw = false

  -- close unreferenced docs
  for i = #core.docs, 1, -1 do
    local doc = core.docs[i]
    if #core.get_views_referencing_doc(doc) == 0 then
      table.remove(core.docs, i)
      core.log_quiet("Closed doc \"%s\"", doc:get_name())
    end
  end

  -- update window title
  local name = core.active_view:get_name()
  local title = (name ~= "---") and (name .. " - boggart") or "boggart studio"
  -- A turn or thread waiting on a person, or running, marks the title so it
  -- reads from the dock, the app switcher and a window behind others
  -- (BMUX-223: "Needs approval" / "Working", core/titlestatus.lua).
  local okts, ts = pcall(require, "core.titlestatus")
  if okts then title = ts.title(title, ts.current()) end
  if title ~= core.window_title then
    system.set_window_title(title)
    core.window_title = title
  end

  -- draw
  renderer.begin_frame()
  core.clip_rect_stack[1] = { 0, 0, width, height }
  renderer.set_clip_rect(table.unpack(core.clip_rect_stack[1]))
  core.root_view:draw()
  renderer.end_frame()
  popout.draw()
  return true
end


-- Returns how long the frame loop may wait before some thread wants to run
-- again, which is lite-xl's scheduling and the reason an idle editor can be
-- idle: with nothing due, the loop blocks on an event instead of waking at the
-- frame rate to rediscover that there is nothing to do.
--
-- The table is snapshotted before iterating because a thread may add or remove
-- threads while it runs, and pairs() over a table being mutated during the
-- traversal is undefined.
local run_threads = coroutine.wrap(function()
  while true do
    local max_time = 1 / config.fps - 0.004
    local minimal_time_to_wake = math.huge

    local threads = {}
    for k, thread in pairs(core.threads) do threads[k] = thread end

    for k, thread in pairs(threads) do
      -- ...and re-checked here, since a thread run earlier in this same pass
      -- may have removed this one.
      if core.threads[k] and thread.wake < system.get_time() then
        local _, wait = assert(coroutine.resume(thread.cr))
        if coroutine.status(thread.cr) == "dead" then
          core.threads[k] = nil
        else
          -- MCP's C client yields ("io", handle), compact and git yield
          -- ("proc", handle), the same protocol as the swarm scheduler. Only
          -- a number is a sleep; anything else means "run me again after the
          -- next frame", and we drain the uv loop so those handles actually
          -- progress instead of spinning until the next SDL tick.
          wait = tonumber(wait)
          if wait then
            thread.wake = system.get_time() + wait
            minimal_time_to_wake = math.min(minimal_time_to_wake, wait)
          else
            pcall(function()
              local okuv, uv = pcall(require, "uv")
              if okuv and uv and uv.run then uv.run("nowait") end
            end)
            pcall(function()
              local h = rawget(_G, "http")
              if h and h.pump then h.pump(0) end
            end)
            minimal_time_to_wake = 0
          end
        end
      else
        minimal_time_to_wake =
          math.min(minimal_time_to_wake, thread.wake - system.get_time())
      end

      -- stop running threads if we're about to hit the end of frame
      if system.get_time() - core.frame_start > max_time then
        coroutine.yield(0)
      end
    end

    coroutine.yield(minimal_time_to_wake)
  end
end)


local blink_period = 0.8   -- caret on/off cycle; kept in sync with docview.lua

function core.run()
  while not core.quit_requested do
    core.frame_start = system.get_time()
    local did_redraw = core.step()
    local time_to_wake = run_threads()
    if not did_redraw then
      -- Nothing changed: block until an event or the earliest thread is due.
      -- The cap tiers by how alive the window is: input in the last half
      -- second, one frame period; focused but quiet, the blink half-period;
      -- unfocused, wait long (threads still wake via time_to_wake; the old
      -- 0.25s unfocused cap woke MORE often than focused, backwards). A real
      -- event interrupts the wait.
      local cap
      if not system.window_has_focus() then
        cap = 2.0
      elseif core.last_event and core.frame_start - core.last_event < 0.5 then
        cap = 1 / config.fps
      else
        cap = blink_period / 2
      end
      system.wait_event(math.max(0, math.min(cap, time_to_wake)))
    end
    local elapsed = system.get_time() - core.frame_start
    system.wait_event(math.max(0, 1 / config.fps - elapsed))
  end
  core.try(require("core.popout").remember_all)
  -- Quitting the app ends the conversation on screen, as the TUI's and REPL's
  -- exits do (lua/sessionend.lua). Guarded: a failing finisher must not turn
  -- a clean quit into a crash, and the editor can run without bog.
  if rawget(_G, "bog") then pcall(function() require("sessionend").leave("studio") end) end
end


function core.on_error(err)
  -- write error to file
  local fp = io.open(EXEDIR .. "/error.txt", "wb")
  fp:write("Error: " .. tostring(err) .. "\n")
  fp:write(debug.traceback(nil, 4))
  fp:close()
  -- save copy of all unsaved documents
  for _, doc in ipairs(core.docs) do
    if doc:is_dirty() and doc.filename then
      doc:save(doc.filename .. "~")
    end
  end
end


return core
