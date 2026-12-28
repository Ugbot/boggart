-- gitwatch.lua -- branch, dirty, ahead/behind and diff size for a directory,
-- kept current by file-system events (BMUX-44), for the bmux workspace
-- sidebar and anything else that shows "where is this pane in git".
--
--   local w = require('gitwatch').new{ on_change = function(cwd, state) end }
--   w:get(cwd, wrap?) -> state | false (not a repository) | nil (still reading)
--                      wrap: a command (a jail) this repository's git runs
--                      through from now on
--   w:refresh(cwd)  -- read it again now (a turn ended, a pane exited)
--   w:forget(cwd)   -- stop tracking; the repo's watches close with its last cwd
--   w:close()
--
-- state = { repo=, branch=?, head=?, detached=, upstream=?, ahead=, behind=,
--           files=, untracked=, conflicts=, dirty=, added=, removed= }
--
-- Why events and not a poll of `git status`: a sidebar of many panes would
-- otherwise run git for every pane on a timer forever. Each repository (not
-- each cwd: panes in one checkout share it) is read once, then again when its
-- git directory changes (HEAD, the index, refs: a switch, a commit, a stage),
-- when its common directory changes (a commit from a linked worktree moves a
-- branch there) or when its working tree does. The poll is only a fallback
-- for what the platform's watch cannot see (inotify is not recursive), and
-- can be turned off with poll_ms = 0.
--
-- git runs on libuv's threadpool (git.start), never on the loop, and through
-- git.read, which does not rewrite the index (that would wake our own watch
-- and loop forever) and starts nothing the repository's config names: the
-- reads happen by themselves, in directories agents write. At most one read
-- per repository is in flight; a change during it queues exactly one more.
local uv = require('uv')

local M = {}
M.POLL_MS = 5000
M.TICK_MS = 10
-- a HEAD write is one rename; a short wait still folds the lock file's events
M.HEAD_DEBOUNCE_MS = 10

-- parse(`git status --porcelain=v2 --branch` output) -> state (no diff size)
function M.parse(text)
  local s = { ahead = 0, behind = 0, files = 0, untracked = 0, conflicts = 0, detached = false }
  for line in (text or ''):gmatch('[^\n]+') do
    local key, value = line:match('^# branch%.(%S+) (.*)$')
    if key == 'oid' then
      if value ~= '(initial)' then s.head = value end
    elseif key == 'head' then
      if value == '(detached)' then s.detached = true else s.branch = value end
    elseif key == 'upstream' then s.upstream = value
    elseif key == 'ab' then
      local a, b = value:match('^%+(%d+) %-(%d+)$')
      s.ahead, s.behind = tonumber(a) or 0, tonumber(b) or 0
    elseif not key then
      local kind = line:sub(1, 1)
      if kind == '1' or kind == '2' then s.files = s.files + 1
      elseif kind == 'u' then s.files = s.files + 1; s.conflicts = s.conflicts + 1
      elseif kind == '?' then s.files = s.files + 1; s.untracked = s.untracked + 1 end
    end
  end
  s.dirty = s.files > 0
  return s
end

-- sum of `git diff --numstat` lines; binary files ("-") count as zero
function M.numstat(text)
  local added, removed = 0, 0
  for a, r in (text or ''):gmatch('([%d%-]+)\t([%d%-]+)\t[^\n]*') do
    added = added + (tonumber(a) or 0); removed = removed + (tonumber(r) or 0)
  end
  return added, removed
end

local function absolute(base, p)
  if not p or p == '' then return nil end
  if p:sub(1, 1) == '/' or p:match('^%a:[/\\]') then return p end
  return base .. '/' .. p
end

local W = {}
W.__index = W

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({
    on_change = opts.on_change, poll_ms = opts.poll_ms or M.POLL_MS,
    git = opts.git or git, watch = opts.watch or (sys and sys.watch),
    cwds = {},   -- cwd -> { repo = top | false | nil, resolving = bool }
    repos = {},  -- top -> { state, cwds = {cwd=true}, watches, busy, again }
    jobs = {},   -- in flight: { job, done = fn }
    reads = 0,   -- status reads started (tests: an idle repo stays idle)
  }, W)
  return self
end

-- run git off the loop; done(out, code) on the loop when it finishes
function W:_run(dir, args, done, wrap)
  local okj, job = pcall(self.git.start, 'read', dir, args, { wrap = wrap })
  if not okj or not job then done(nil, -1); return end
  self.jobs[#self.jobs + 1] = { job = job, done = done }
  if not self.ticker then
    self.ticker = uv.new_timer()
    uv.timer_start(self.ticker, M.TICK_MS, M.TICK_MS, function() self:_tick() end)
  end
end

function W:_tick()
  local still, finished = {}, {}
  for _, j in ipairs(self.jobs) do
    if j.job:done() then finished[#finished + 1] = j else still[#still + 1] = j end
  end
  self.jobs = still
  if #still == 0 and self.ticker then
    uv.timer_stop(self.ticker); uv.close(self.ticker); self.ticker = nil
  end
  for _, j in ipairs(finished) do
    if not self.closed then j.done(j.job:result()) end
  end
end

function W:_emit(cwd, state)
  if self.on_change then
    local ok, why = pcall(self.on_change, cwd, state)
    if not ok and bog and bog.log then bog.log('gitwatch: ' .. tostring(why)) end
  end
end

function W:_emit_repo(top)
  local r = self.repos[top]
  if not r then return end
  for cwd in pairs(r.cwds) do self:_emit(cwd, r.state) end
end

function W:get(cwd, wrap)
  if self.closed or type(cwd) ~= 'string' or cwd == '' then return nil end
  local c = self.cwds[cwd]
  if c and wrap then
    c.wrap = wrap
    if c.repo then self.repos[c.repo].wrap = wrap end
  end
  if not c then
    c = { resolving = true, wrap = wrap }
    self.cwds[cwd] = c
    self:_resolve(cwd)
    return nil
  end
  if c.repo == false then return false end
  local r = c.repo and self.repos[c.repo]
  return r and r.state or nil
end

function W:_resolve(cwd)
  self:_run(cwd, { 'rev-parse', '--absolute-git-dir', '--git-common-dir', '--show-toplevel' }, function(out, code)
    local c = self.cwds[cwd]
    if not c then return end
    c.resolving = false
    local gitdir, common, top
    if out and code == 0 then gitdir, common, top = out:match('^([^\n]+)\n([^\n]+)\n([^\n]+)') end
    if not top then
      c.repo = false
      self:_emit(cwd, false)
      return
    end
    common = absolute(cwd, common)
    c.repo = top
    local r = self.repos[top]
    if not r then
      r = { cwds = {}, gitdir = gitdir, common = common }
      self.repos[top] = r
      self:_watch(top, r)
      self:_poll_start()
    end
    r.cwds[cwd] = true
    r.wrap = c.wrap or r.wrap
    if r.state then self:_emit(cwd, r.state) else self:_read(top) end
  end)
end

function W:_watch(top, r)
  r.watches = {}
  if not self.watch then return end
  local dirs, seen = { r.gitdir, r.common, r.common and r.common .. '/refs/heads', top }, {}
  for _, d in ipairs(dirs) do
    if d and not seen[d] and sys.stat(d) == 'dir' then
      seen[d] = true
      -- the git directory holds HEAD: a switch shows in the sidebar from the
      -- file itself, well inside 100 ms, without waiting for git status
      local gitdir = d == r.gitdir
      local w = self.watch(d, function()
        if gitdir then self:_head(top) end
        self:_read(top)
      end, { debounce_ms = gitdir and M.HEAD_DEBOUNCE_MS or 50 })
      if w then r.watches[#r.watches + 1] = w end
    end
  end
end

-- head(text of .git/HEAD) -> branch, detached, oid: "ref: refs/heads/x" is
-- branch x; a bare object id is a detached head
function M.head(text)
  text = (text or ''):gsub('%s+$', '')
  local ref = text:match('^ref:%s*(%S+)$')
  if ref then return (ref:gsub('^refs/heads/', '')), false, nil end
  if text:match('^%x+$') and #text >= 40 then return nil, true, text end
end

-- HEAD moved: show the new branch now. git status takes tens of ms more (a
-- process on the threadpool) and its full read follows and corrects the
-- rest; until then the old branch's upstream and ahead/behind would be a
-- lie under the new name, so they are dropped rather than shown.
function W:_head(top)
  local r = self.repos[top]
  if not (r and r.state and r.gitdir) or self.closed then return end
  local f = io.open(r.gitdir .. '/HEAD', 'rb')
  if not f then return end
  local branch, detached, oid = M.head(f:read('a'))
  f:close()
  if branch == nil and not detached then return end
  local old = r.state
  if old.branch == branch and old.detached == detached and (not detached or old.head == oid) then return end
  local s = {}
  for k, v in pairs(old) do s[k] = v end
  s.branch, s.detached = branch, detached
  if detached then s.head = oid end
  s.upstream, s.ahead, s.behind = nil, 0, 0
  r.state = s
  self:_emit_repo(top)
end

function W:_poll_start()
  if self.poller or self.poll_ms <= 0 then return end
  self.poller = uv.new_timer()
  uv.timer_start(self.poller, self.poll_ms, self.poll_ms, function()
    for top in pairs(self.repos) do self:_read(top) end
  end)
  -- the fallback never keeps a process alive on its own
  uv.unref(self.poller)
end

-- read the repository's status and diff size; one in flight, one queued
function W:_read(top)
  local r = self.repos[top]
  if not r or self.closed then return end
  if r.busy then r.again = true; return end
  r.busy = true
  self.reads = self.reads + 1
  local function finish(state)
    r.busy = false
    if self.repos[top] ~= r then return end
    local changed = not r.state
    if state then
      for k, v in pairs(state) do if r.state == nil or r.state[k] ~= v then changed = true end end
      for k in pairs(r.state or {}) do if state[k] == nil then changed = true end end
      r.state = state
    end
    if changed and r.state then self:_emit_repo(top) end
    if r.again then r.again = false; self:_read(top) end
  end
  self:_run(top, { 'status', '--porcelain=v2', '--branch' }, function(out, code)
    if not out or code ~= 0 then finish(nil); return end
    local state = M.parse(out)
    state.repo = top
    if not state.head then state.added, state.removed = 0, 0; finish(state); return end
    self:_run(top, { 'diff', '--numstat', 'HEAD' }, function(dout, dcode)
      if dout and dcode == 0 then state.added, state.removed = M.numstat(dout)
      else state.added, state.removed = 0, 0 end
      finish(state)
    end, r.wrap)
  end, r.wrap)
end

function W:refresh(cwd)
  local c = self.cwds[cwd]
  if not c then self:get(cwd); return end
  if c.repo then self:_read(c.repo) end
end

function W:forget(cwd)
  local c = self.cwds[cwd]
  if not c then return end
  self.cwds[cwd] = nil
  local r = c.repo and self.repos[c.repo]
  if not r then return end
  r.cwds[cwd] = nil
  if next(r.cwds) == nil then
    for _, w in ipairs(r.watches or {}) do w:close() end
    self.repos[c.repo] = nil
  end
end

-- the cwds tracked now (a caller drops the ones its panes left)
function W:tracked()
  local out = {}
  for cwd in pairs(self.cwds) do out[#out + 1] = cwd end
  table.sort(out)
  return out
end

function W:close()
  if self.closed then return end
  self.closed = true
  for _, r in pairs(self.repos) do for _, w in ipairs(r.watches or {}) do w:close() end end
  self.repos, self.cwds, self.jobs = {}, {}, {}
  for _, h in ipairs({ self.ticker, self.poller }) do
    if h and not uv.is_closing(h) then uv.close(h) end
  end
  self.ticker, self.poller = nil, nil
end

return M
