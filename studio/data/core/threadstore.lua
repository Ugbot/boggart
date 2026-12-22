-- threadstore.lua -- Studio's view of the serve's threads (BSTUD-81).
--
-- One threads/1 client (lua/bmux/threadclient.lua, the one the bmux cTUI
-- uses) over the joined bmux server's private socket, and the rows of GET
-- /threads shaped by lua/bmux/threadview.lua, so Studio and the cTUI paint
-- the same rows. Nothing here blocks a frame: every call is a request on the
-- native transport with a deadline (timeout_ms), answered by a callback.
--
--   M.client()        the client for the joined server, or nil (not joined)
--   M.refresh(cb)     GET /threads now; cb(problem|nil)
--   M.tick()          called from update(): keeps the event feed open and
--                     re-reads when it cannot
--   M.listen(o, fn)   fn(event) for every thread event while o lives
--   M.feed            the feed's state: "connecting", "live", "disconnected"
--
-- The rows follow the serve's all-threads SSE feed (GET /threads/events, the
-- one the cTUI watches): a thread event re-reads GET /threads, so a change
-- shows as it happens and nothing is fetched while nothing changes. Polling
-- every POLL seconds is only the fallback while the feed is down, and a slow
-- RESYNC re-read covers anything an event does not name.
--   M.rows, M.error   the last answer (rows cleaned of control bytes)
--   M.find(id)        one row
--   M.touch(id)       a thread was focused: it becomes the most recent
--   M.recent()        thread ids, most recently focused first (BSTUD-97)
local core = require "core"
local View = require "bmux.threadview"

local M = { rows = {}, error = nil, stamp = -math.huge, revision = 0, mru = {} }
M.MRU_MAX = 64
M.POLL = 2.0
M.RESYNC = 30.0
M.RETRY = 5.0
M.TIMEOUT_MS = 10000
M.listeners = setmetatable({}, { __mode = "k" })

function M.clean(s) return View.clean_text(tostring(s or "")):sub(1, 400) end

local function session()
  local ws = package.loaded["shell.workspaces.bmux"]
  local s = ws and ws.session
  if s and not s.closed and s.socket then return s end
end
M.session = session

function M.client()
  local s = session()
  if M._for ~= s then
    if M._client then M._client:close() end
    M._client, M._for, M.rows, M.error = nil, nil, {}, nil
    M.stamp, M.feed, M.watch_stamp, M.again = -math.huge, nil, -math.huge, nil
    if s then
      M._client = require("bmux.threadclient").new { socket = s.socket, token = s.token, timeout_ms = M.TIMEOUT_MS }
      M._for = s
    end
    M.revision = M.revision + 1
  end
  return M._client
end

function M.problem(why)
  if type(why) ~= "table" then return M.clean(why) end
  return M.clean(why.message or why.code or "request failed")
end

function M.refresh(cb)
  local c = M.client()
  if not c then
    if cb then cb({ message = "Join a bmux server (Bmux workspace) to use threads" }) end
    return
  end
  if M.loading then
    if cb then M.waiters = M.waiters or {}; M.waiters[#M.waiters + 1] = cb end
    -- an event during a read may describe a change that read missed
    M.again = true
    return
  end
  M.loading = true
  -- child threads come with the rest and are drawn under their parent (BMUX-206)
  c:list(function(why, value)
    M.loading = false
    M.stamp = system.get_time()
    if c ~= M._client then
      -- The server changed under the read: its answer describes the old one.
      -- Everyone waiting still gets an answer -- a read of the new server, or
      -- the reason there is none -- rather than hanging until some later
      -- refresh happens to drain them (the resume picker waits on this).
      local waiting = M.waiters or {}; M.waiters = nil; M.again = nil
      if cb then table.insert(waiting, 1, cb) end
      if #waiting == 0 then return end
      for _, w in ipairs(waiting) do M.refresh(w) end
      return
    end
    if why then M.error = M.problem(why)
    else
      M.error = nil
      M.rows = View.rows(type(value) == "table" and value.threads or {})
      M.revision = M.revision + 1
    end
    local waiters = M.waiters; M.waiters = nil
    if cb then cb(why) end
    for _, w in ipairs(waiters or {}) do w(why) end
    if M.again then M.again = nil; M.refresh() end
    core.redraw = true
  end, nil, nil, true)
end

-- Events that change what a row shows without a thread:* name (the cTUI
-- re-reads on the same set, lua/bmux/tuithreads.lua).
local REFRESH = { ["permission:ask"] = true, ["permission:resolved"] = true, ["tool:result"] = true,
  ["file:write"] = true, ["file:edit"] = true, ["question:asked"] = true, ["question:answered"] = true,
  ["question:expired"] = true, ["question:resolved"] = true }

function M.listen(owner, fn) M.listeners[owner] = fn end

local function on_event(e)
  local name = type(e) == "table" and tostring(e.event or "") or ""
  if name:find("^thread:") or REFRESH[name] then M.refresh() end
  for _, fn in pairs(M.listeners) do pcall(fn, e) end
end

-- A client with no feed to offer (a stand-in) is simply polled.
local function watch(c)
  if c.feed or c.closed or not c.watch then return end
  M.feed, M.watch_stamp = "connecting", system.get_time()
  c:watch {
    on_event = function(e) if c == M._client then on_event(e) end end,
    -- the server restarted or the replay had a gap: what we hold may be stale
    on_reset = function() if c == M._client then M.refresh() end end,
    on_status = function(status)
      if c ~= M._client then return end
      M.feed = status
      core.redraw = true
    end,
  }
end

function M.tick()
  local c = M.client()
  if not c then return end
  local now = system.get_time()
  if not c.feed and not c.closed and now - (M.watch_stamp or -math.huge) > M.RETRY then watch(c) end
  if M.loading then return end
  local every = c.feed and M.RESYNC or M.POLL
  if now - M.stamp > every then M.refresh() end
end

function M.find(id)
  for _, r in ipairs(M.rows) do if r.id == id then return r end end
end

-- Most-recently-used order (BSTUD-97). Kept as ids, not rows, because rows are
-- replaced on every poll; a thread the serve no longer lists simply drops out
-- of recent() without being forgotten here, so it keeps its place if it comes
-- back (a restarted serve lists the same ids).
function M.touch(id)
  if id == nil then return end
  local mru = M.mru
  if mru[1] == id then return end
  for i = #mru, 1, -1 do if mru[i] == id then table.remove(mru, i) end end
  table.insert(mru, 1, id)
  while #mru > M.MRU_MAX do table.remove(mru) end
end

-- Thread ids, most recently focused first; threads never focused follow in
-- list order, so every listed thread has a place and mod+N reaches it.
function M.recent()
  local listed, out, seen = {}, {}, {}
  for _, r in ipairs(M.rows) do listed[r.id] = true end
  for _, id in ipairs(M.mru) do
    if listed[id] and not seen[id] then out[#out + 1] = id; seen[id] = true end
  end
  for _, r in ipairs(M.rows) do
    if not seen[r.id] then out[#out + 1] = r.id; seen[r.id] = true end
  end
  return out
end

return M
