-- bmux/tuiworkspaces.lua -- what the cTUI's workspace sidebar knows about
-- each terminal: its working directory, git state and listening ports
-- (BMUX-43, BMUX-44, BMUX-45), and through the Fleet client what each agent
-- view runs in and last notified. bmux.workspaceview turns it into rows.
--
-- The server owns the terminals; GET /terminals gives each one's pid and
-- spawn cwd. The client shares the server's machine (the control socket is
-- local), so it reads the rest from the kernel: sys.proc_tree gives the
-- shell's current cwd (after `cd`) and the TCP ports its process tree listens
-- on, gitwatch the git state of that cwd, GET /threads the pull request of
-- the thread whose worktree that is. A pid this client cannot see
-- (another pid namespace) keeps the spawn cwd and shows no ports.
--
-- Nothing here runs on a timer of its own. A refresh is asked for when the
-- sidebar draws, which happens when a pane has output, the layout changes or
-- git reports a change; it is rate-limited (REFRESH_MS), so a flooding pane
-- costs one process-table walk a second, and 100 idle panes cost nothing.
local uv = require('uv')
local GitWatch = require('gitwatch')
local M = {}
M.REFRESH_MS = 1000
M.RETRY_MS = 2000
M.PAGE = 64
M.MAX_PAGES = 8

local S = {}
S.__index = S

function M.new(app, opts)
  opts = opts or {}
  local self = setmetatable({ app = app, opts = opts, records = {}, procs = {} }, S)
  self:_git()
  return self
end

function S:_git()
  self.git = GitWatch.new{ poll_ms = self.opts.poll_ms,
    on_change = function() if not self.closed then self.app.dirty = true end end }
end

-- the sidebar closed: drop every watch and the poll fallback with it, so a
-- closed sidebar costs nothing; opening it again reads everything afresh
function S:suspend()
  if self.closed then return end
  self.git:close(); self:_git()
  self.records, self.procs, self.last, self.revision, self.threads = {}, {}, nil, nil, nil
  self.fetching, self.epoch = false, (self.epoch or 0) + 1
  -- closed after a look and before the draw it asked for: left set, this made
  -- the reopened sidebar skip its only look, and an idle one showed no branch
  -- until something else drew
  self.drawn_own = false
  self:_later_stop()
end

-- one draw, `ms` from now; asking again while one is due changes nothing
function S:_later(ms)
  if self.trailing or self.closed then return end
  self.trailing = uv.new_timer()
  uv.timer_start(self.trailing, ms, 0, function()
    self:_later_stop()
    if not self.closed then self.app.dirty = true end
  end)
end

function S:_later_stop()
  if self.trailing and not uv.is_closing(self.trailing) then uv.close(self.trailing) end
  self.trailing = nil
end

-- meta(terminal_id) for bmux.workspaceview
function S:meta(id)
  local rec = self.records[id]
  if not rec then return nil end
  local proc = rec.pid and self.procs[rec.pid]
  local cwd = proc and proc.cwd or rec.cwd
  local ports = {}
  for _, l in ipairs(proc and proc.listen or {}) do ports[#ports + 1] = l.port end
  local g = cwd and self.git:get(cwd)
  local pr = cwd and require('bmux.workspaceview').thread_pr(self.threads, cwd, type(g) == 'table' and g.branch or nil)
  return { cwd = cwd, git = g, ports = ports, state = rec.state, pr = pr }
end

-- agent(id) -> the Fleet record for an agent view: app.fleet.client is the
-- Fleet client both the cTUI and the studio keep for the joined server, and
-- it redraws on every change, so a new notification shows without a poll
function S:agent(id)
  local fleet = self.app.fleet
  local client = fleet and fleet.client
  return client and client.find and client:find(id) or nil
end

function S:model()
  local View = require('bmux.workspaceview')
  return View.model(self.app.client:view(), function(id) return self:meta(id) end,
    function(id) return self:agent(id) end)
end

-- fetch the terminal list (paged), then scan the process trees
function S:_fetch(offset, acc, pages)
  local transport = self.app.client and self.app.client.transport
  if not transport then self.fetching = false; return end
  local epoch = self.epoch
  transport:request('GET', '/terminals?offset=' .. offset .. '&limit=' .. M.PAGE, nil, function(why, page)
    if self.closed or self.epoch ~= epoch then return end
    if why or type(page) ~= 'table' then
      -- a busy server can miss the request's deadline; an idle screen would
      -- never ask again by itself
      self.fetching, self.last = false, nil
      self:_later(self.opts.retry_ms or M.RETRY_MS)
      return
    end
    for _, rec in ipairs(page.terminals or {}) do if type(rec) == 'table' and rec.id then acc[rec.id] = rec end end
    local nxt = page.next_offset
    if type(nxt) == 'number' and pages < M.MAX_PAGES then self:_fetch(nxt, acc, pages + 1); return end
    self:_threads(epoch, function()
      self.fetching = false
      self.records = acc
      self:_scan()
      -- the draw this asks for must not schedule another look, or the
      -- sidebar would poll itself once a second forever
      self.drawn_own = true
      self.app.dirty = true
    end)
  end)
end

-- the threads and their pull requests, in the same look (one draw for
-- both); a server without threads, or an error, leaves the PR field empty
function S:_threads(epoch, done)
  local transport = self.app.client and self.app.client.transport
  transport:request('GET', '/threads?view=active', nil, function(why, list)
    if self.closed or self.epoch ~= epoch then return end
    local threads = not why and type(list) == 'table' and (list.threads or list) or nil
    self.threads = type(threads) == 'table' and require('bmux.threadview').rows(threads) or {}
    done()
  end)
end

function S:_scan()
  local pids, seen = {}, {}
  for _, rec in pairs(self.records) do
    if math.type(rec.pid) == 'integer' and rec.state == 'alive' and not seen[rec.pid] then
      seen[rec.pid] = true; pids[#pids + 1] = rec.pid
    end
  end
  self.procs = (sys.proc_tree and #pids > 0) and sys.proc_tree(pids) or {}
  -- stop watching repos no terminal sits in any more
  local live = {}
  for id in pairs(self.records) do local m = self:meta(id); if m and m.cwd then live[m.cwd] = true end end
  for _, cwd in ipairs(self.git:tracked()) do if not live[cwd] then self.git:forget(cwd) end end
end

-- called from the draw while the sidebar is open
function S:tick()
  if self.closed or self.fetching then return end
  if self.drawn_own then self.drawn_own = false; return end
  local now = uv.now()
  local revision = self.app.client and self.app.client.revision
  if self.last and now - self.last < M.REFRESH_MS and revision == self.revision then
    -- the trailing edge: one later look, so the last burst's result shows
    -- even when nothing draws after it
    self:_later(M.REFRESH_MS - (now - self.last))
    return
  end
  if self.app.client.status ~= 'live' then return end
  self.last, self.revision, self.fetching = now, revision, true
  self:_fetch(0, {}, 1)
end

function S:close()
  if self.closed then return end
  self.closed = true
  self:_later_stop()
  self.git:close()
end

return M
