-- watch.lua -- sys.watch(path, fn): call fn when a file or directory changes
-- (BSWARM-51), from the loop's file-system events (inotify, FSEvents,
-- kqueue, ReadDirectoryChangesW through libuv) instead of a timer that stats.
--
--   local w, err = sys.watch(path, function(path, events) ... end)
--   w:close()
--
-- events is { change = true?, rename = true? }, merged over a short burst:
-- one save is often several kernel events (truncate, write, rename), and fn
-- runs once for them, DEBOUNCE_MS after the last.
--
-- A file is watched through its parent directory, filtered to its name. A
-- watch on the file itself follows the inode, and the usual way to save a file
-- -- write a temp file, rename it over the old one (editors, presets.save) --
-- leaves that inode behind, so every later change would be missed. Watching
-- the directory also sees a file that does not exist yet being created.
--
-- Events alone are not enough: a busy fseventsd loses them without a word (44
-- of 150 changes, at the same moments in four streams, under a load of 60 to
-- 110). A watch on a file therefore also stats it every POLL_MS and calls fn
-- for a change no event announced. A directory watch has no such backstop: its
-- mtime does not show an edit in place, so a caller that must not miss one
-- polls for itself (lua/gitwatch.lua does). When macOS does say it dropped
-- events, fn runs with { change = true }, for a directory and a file alike
-- (a patch to the vendored libuv, tests/c/fsevents_drop.c): fn is told that
-- something changed, never what, so it reads again.
--
-- The handles are unref'd: a watcher never keeps the loop, or the process,
-- alive on its own. fn runs from a loop callback, so it must not yield; an
-- error in it is logged, not raised into whatever turned the loop.
local uv = require("uv")

local M = {}

M.DEBOUNCE_MS = 30
M.POLL_MS = 2000

local open = setmetatable({}, { __mode = "k" })

local function split(path)
  local p = path:gsub("[/\\]+$", "")
  local dir, name = p:match("^(.*)[/\\]([^/\\]+)$")
  if not dir then return ".", p end
  if dir == "" then dir = "/" end
  return dir, name
end

local function basename(p) return (p:match("([^/\\]+)[/\\]*$")) or p end

-- What a change to a file alters; false when there is no file.
local function signature(st)
  if not st then return false end
  local m = st.mtime or {}
  return table.concat({ m.sec or 0, m.nsec or 0, st.size or 0, st.ino or 0 }, ":")
end

local W = {}
W.__index = W

function W:close()
  if self.closed then return end
  self.closed = true
  open[self] = nil
  for _, h in pairs({ ev = self._ev, timer = self._timer, poll = self._poll }) do
    if h and not uv.is_closing(h) then pcall(uv.close, h) end
  end
end

function M.watch(path, fn, opts)
  if type(path) ~= "string" or path == "" then error("sys.watch: path required", 2) end
  if type(fn) ~= "function" then error("sys.watch: fn required", 2) end
  opts = opts or {}
  local dir, name
  if sys.stat(path) == "dir" then dir = path else dir, name = split(path) end
  if sys.stat(dir) ~= "dir" then return nil, "sys.watch: no such directory: " .. dir end

  local ev, eerr = uv.new_fs_event()
  if not ev then return nil, "sys.watch: " .. tostring(eerr) end
  local timer = uv.new_timer()
  local w = setmetatable({ path = path, closed = false, _ev = ev, _timer = timer }, W)
  local pending
  local known = name and signature(uv.fs_stat(path))

  local function fire()
    if w.closed or not pending then return end
    local events = pending
    pending = nil
    if name then known = signature(uv.fs_stat(path)) end
    local ok, err = pcall(fn, path, events)
    if not ok then
      local msg = "sys.watch " .. path .. ": " .. tostring(err)
      if bog and bog.log then bog.log(msg) else io.stderr:write(msg, "\n") end
    end
  end

  local ok, serr = uv.fs_event_start(ev, dir, {}, function(err, fname, events)
    if w.closed or err then return end
    -- a directory watch reports names relative to it (FSEvents may add a
    -- subdirectory part); a nil name means "something here changed"
    if name and fname and basename(fname) ~= name then return end
    pending = pending or {}
    for k, v in pairs(events or {}) do if v then pending[k] = true end end
    uv.timer_start(timer, opts.debounce_ms or M.DEBOUNCE_MS, 0, fire)
  end)
  if not ok then
    w:close()
    return nil, "sys.watch: " .. tostring(serr)
  end
  if name then
    local poll = uv.new_timer()
    w._poll = poll
    local every = opts.poll_ms or M.POLL_MS
    uv.timer_start(poll, every, every, function()
      if w.closed or pending then return end
      uv.fs_stat(path, function(_, st)
        if w.closed or pending then return end
        local now = signature(st)
        if now == known then return end
        pending = (now and known) and { change = true } or { rename = true }
        fire()
      end)
    end)
    uv.unref(poll)
  end
  uv.unref(ev)
  uv.unref(timer)
  open[w] = true
  return w
end

-- How many watchers are open (tests; a shutdown check).
function M.count()
  local n = 0
  for _ in pairs(open) do n = n + 1 end
  return n
end

function M.close_all()
  local ws = {}
  for w in pairs(open) do ws[#ws + 1] = w end
  for _, w in ipairs(ws) do w:close() end
end

return M
