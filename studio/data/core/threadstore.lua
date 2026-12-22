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
--   M.tick()          called from update(): re-read every POLL seconds
--   M.rows, M.error   the last answer (rows cleaned of control bytes)
--   M.find(id)        one row
--   M.touch(id)       a thread was focused: it becomes the most recent
--   M.recent()        thread ids, most recently focused first (BSTUD-97)
local core = require "core"
local View = require "bmux.threadview"

local M = { rows = {}, error = nil, stamp = -math.huge, revision = 0, mru = {} }
M.MRU_MAX = 64
M.POLL = 2.0
M.TIMEOUT_MS = 10000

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
    M.stamp = -math.huge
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
    return
  end
  M.loading = true
  -- child threads come with the rest and are drawn under their parent (BMUX-206)
  c:list(function(why, value)
    M.loading = false
    M.stamp = system.get_time()
    if c ~= M._client then return end
    if why then M.error = M.problem(why)
    else
      M.error = nil
      M.rows = View.rows(type(value) == "table" and value.threads or {})
      M.revision = M.revision + 1
    end
    local waiters = M.waiters; M.waiters = nil
    if cb then cb(why) end
    for _, w in ipairs(waiters or {}) do w(why) end
    core.redraw = true
  end, nil, nil, true)
end

function M.tick()
  if not M.client() then return end
  if not M.loading and system.get_time() - M.stamp > M.POLL then M.refresh() end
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
