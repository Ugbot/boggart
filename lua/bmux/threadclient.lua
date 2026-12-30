-- threads/1 client over the native private-UDS transport (BMUX-149, BMUX-158).
-- One thin call per route of docs/serve-threads-api.md, plus the all-threads
-- event feed with ?since= replay. Thread work stays on the server: this only
-- asks for it. Callbacks are callback(problem|nil, value, status), where a
-- problem is {message, code?, status?, kind}.
local Native = require 'terminal.client'
local M = {}; local Client = {}; Client.__index = Client

local function valid_id(id) return type(id) == 'string' and #id <= 40 and id:match('^t_[2-7a-z]+$') ~= nil end
M.valid_id = valid_id

function M.new(opts)
  return setmetatable({ transport = Native.new { socket = opts.socket, token = opts.token, timeout_ms = opts.timeout_ms or 15000 },
    since = 0, epoch = nil, status = 'new' }, Client)
end

-- The server's {error, code} replaces the transport's generic refusal text.
local function wrap(callback)
  return function(why, value, status)
    if why then
      local r = type(why.response) == 'table' and why.response or nil
      if r and type(r.error) == 'string' then why.message = r.error:sub(1, 1024) end
      if r and type(r.code) == 'string' then why.code = r.code end
      why.status = why.status or status
    end
    callback(why, value, status)
  end
end

function Client:request(method, path, body, callback)
  callback = callback or function() end
  if self.closed then callback({ kind = 'closed', message = 'thread client closed' }); return end
  return self.transport:request(method, path, body, wrap(callback))
end

local function need(id, callback)
  if valid_id(id) then return true end
  callback({ kind = 'request', message = 'invalid thread id' }); return false
end

-- q searches title, branch, linked PR number and message text (BMUX-210)
local qesc
function Client:list(callback, view, q, children)
  local path = '/threads?view=' .. (view or 'active')
  if type(q) == 'string' and q:find('%S') then path = path .. '&q=' .. qesc(q) end
  -- child threads (BMUX-206) come with the rest, to be shown under their parent
  if children then path = path .. '&children=1' end
  return self:request('GET', path, nil, callback)
end
function Client:get(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id, nil, callback) end end
function Client:create(fields, callback) return self:request('POST', '/threads', fields, callback) end
-- the tracker's tickets for the ticket picker (BMUX-167, read-only); a POST
-- /threads {pr|issue} answers with an op, read at GET /threads/open/<op>
function qesc(s) return (tostring(s):gsub('[^%w%-%._~]', function(c) return string.format('%%%02X', c:byte()) end)) end
function Client:tasks(filter, callback)
  local parts = { 'open=1' }
  if type(filter) == 'table' then
    if type(filter.q) == 'string' and filter.q ~= '' then parts[#parts + 1] = 'q=' .. qesc(filter.q) end
    if type(filter.project) == 'string' and filter.project ~= '' then parts[#parts + 1] = 'project=' .. qesc(filter.project) end
  end
  return self:request('GET', '/tracker/tasks?' .. table.concat(parts, '&') .. '&limit=200', nil, callback)
end
-- the tracker pane (BMUX-166, read-only): projects, a project's tickets in
-- any status, and one ticket with its criteria
function Client:tracker_projects(callback) return self:request('GET', '/tracker/projects', nil, callback) end
function Client:tracker_tasks(project, status, callback)
  local parts = { 'limit=200' }
  if type(project) == 'string' and project ~= '' then parts[#parts + 1] = 'project=' .. qesc(project) end
  if type(status) == 'string' and status ~= '' then
    if status == 'open' then parts[#parts + 1] = 'open=1' else parts[#parts + 1] = 'status=' .. qesc(status) end
  end
  return self:request('GET', '/tracker/tasks?' .. table.concat(parts, '&'), nil, callback)
end
function Client:tracker_task(key, callback)
  if type(key) ~= 'string' or not key:match('^[%w]+%-%d+$') or #key > 64 then
    callback({ kind = 'request', message = 'invalid ticket key' }); return
  end
  return self:request('GET', '/tracker/tasks/' .. key, nil, callback)
end
-- goals (BSWARM-15): the stored goals, and the one selection over a goal
-- that every surface shares (GET/POST /goals/:id/nav)
function Client:goals(callback) return self:request('GET', '/goals', nil, callback) end
function Client:goal_nav(id, callback)
  if need(id, callback) then return self:request('GET', '/goals/' .. id .. '/nav', nil, callback) end
end
function Client:goal_nav_op(id, op, callback)
  if not need(id, callback) then return end
  if type(op) ~= 'table' or type(op.op) ~= 'string' then callback({ kind = 'request', message = 'invalid nav op' }); return end
  return self:request('POST', '/goals/' .. id .. '/nav', op, callback)
end
-- code-mode runs (BBONE-174): the list, one with a page of its output, cancel
local function need_run(id, callback)
  if type(id) == 'string' and #id <= 64 and id:match('^[%w%-]+$') then return true end
  callback({ kind = 'request', message = 'invalid run id' }); return false
end
function Client:runs(status, callback)
  return self:request('GET', '/runs' .. (status and '?status=' .. qesc(status) or ''), nil, callback)
end
function Client:run(id, cursor, page_bytes, callback)
  if not need_run(id, callback) then return end
  return self:request('GET', '/runs/' .. id .. '?page_bytes=' .. math.tointeger(page_bytes)
    .. (cursor and '&cursor=' .. qesc(cursor) or ''), nil, callback)
end
function Client:run_cancel(id, callback)
  if need_run(id, callback) then return self:request('POST', '/runs/' .. id .. '/cancel', {}, callback) end
end
-- recorded calls (BBONE-181): a page narrowed by `query`, and one with its values
function Client:trace(query, callback)
  local parts = {}
  for _, k in ipairs { 'thread', 'session', 'run', 'name', 'caller', 'status', 'before', 'limit' } do
    if query[k] ~= nil then parts[#parts + 1] = k .. '=' .. qesc(tostring(query[k])) end
  end
  return self:request('GET', '/trace?' .. table.concat(parts, '&'), nil, callback)
end
function Client:trace_call(id, callback)
  if type(id) ~= 'string' or #id > 128 or not id:match('^[%w_%-%.:]+$') then
    callback({ kind = 'request', message = 'invalid call id' }); return
  end
  return self:request('GET', '/trace/' .. qesc(id), nil, callback)
end
function Client:open_op(op, callback)
  if type(op) ~= 'string' or not op:match('^[%w_]+$') then callback({ kind = 'request', message = 'invalid op id' }); return end
  return self:request('GET', '/threads/open/' .. op, nil, callback)
end
-- attachments: {{name, content}} stored under the thread (BMUX-219)
-- delivery: 'queue' or 'steer' while a turn runs (BMUX-196); nil starts a turn
function Client:prompt(id, text, callback, approvals, attachments, delivery)
  if not need(id, callback) then return end
  local body = { text = text, approvals = approvals or 'park' }
  if type(attachments) == 'table' and #attachments > 0 then body.attachments = attachments end
  if delivery == 'queue' or delivery == 'steer' then body.delivery = delivery end
  return self:request('POST', '/threads/' .. id .. '/prompt', body, callback)
end
-- a server terminal in the thread's worktree (BMUX-203)
-- queued follow-ups (BMUX-196): list, drop one, send one now
local function valid_qid(qid) return type(qid) == 'string' and #qid <= 64 and qid:match('^[%w_]+$') ~= nil end
function Client:queue(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/queue', nil, callback) end end
function Client:queue_remove(id, qid, callback)
  if not need(id, callback) then return end
  if not valid_qid(qid) then callback({ kind = 'request', message = 'invalid follow-up id' }); return end
  return self:request('DELETE', '/threads/' .. id .. '/queue/' .. qid, nil, callback)
end
-- edit a queued follow-up's text before it is sent (PATCH, BMUX-196)
function Client:queue_edit(id, qid, text, callback)
  if not need(id, callback) then return end
  if not valid_qid(qid) then callback({ kind = 'request', message = 'invalid follow-up id' }); return end
  if type(text) ~= 'string' or not text:find('%S') then callback({ kind = 'request', message = 'empty follow-up' }); return end
  return self:request('PATCH', '/threads/' .. id .. '/queue/' .. qid, { text = text }, callback)
end
function Client:queue_send_now(id, qid, callback)
  if not need(id, callback) then return end
  if not valid_qid(qid) then callback({ kind = 'request', message = 'invalid follow-up id' }); return end
  return self:request('POST', '/threads/' .. id .. '/queue/' .. qid .. '/send-now', {}, callback)
end
function Client:terminal(id, callback, cols, rows)
  if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/terminals', { cols = cols, rows = rows }, callback) end
end
function Client:cancel(id, callback) if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/cancel', {}, callback) end end
-- mode: branch (default: the worktree against the base) | uncommitted (against HEAD)
-- repo: one repository of a multi-repo thread by name (BMUX-221); nil the first
local function valid_repo(r) return r == nil or (type(r) == 'string' and #r <= 80 and r:match('^[%w._-]+$') ~= nil) end
local function repo_q(r) return r and ('&repo=' .. r) or '' end
function Client:diff(id, callback, max_bytes, mode, repo)
  if not need(id, callback) then return end
  if mode ~= nil and mode ~= 'branch' and mode ~= 'uncommitted' then callback({ kind = 'request', message = 'invalid diff mode' }); return end
  if not valid_repo(repo) then callback({ kind = 'request', message = 'invalid repository name' }); return end
  return self:request('GET', '/threads/' .. id .. '/diff?format=patch&max_bytes=' .. math.tointeger(max_bytes or 262144)
    .. (mode and ('&mode=' .. mode) or '') .. repo_q(repo), nil, callback)
end
-- one turn's change: checkpoint turn-(n-1) .. turn-n (BMUX-140)
function Client:turn_diff(id, n, callback, max_bytes, repo)
  if not need(id, callback) then return end
  if math.type(n) ~= 'integer' or n < 1 then callback({ kind = 'request', message = 'invalid turn' }); return end
  if not valid_repo(repo) then callback({ kind = 'request', message = 'invalid repository name' }); return end
  return self:request('GET', '/threads/' .. id .. '/turns/' .. n .. '/diff?format=patch&max_bytes='
    .. math.tointeger(max_bytes or 262144) .. repo_q(repo), nil, callback)
end
-- the thread's own commits, newest first, and one commit's change
function Client:commits(id, callback, repo)
  if not need(id, callback) then return end
  if not valid_repo(repo) then callback({ kind = 'request', message = 'invalid repository name' }); return end
  return self:request('GET', '/threads/' .. id .. '/commits' .. (repo and ('?repo=' .. repo) or ''), nil, callback)
end
function Client:commit_diff(id, sha, callback, max_bytes, repo)
  if not need(id, callback) then return end
  if type(sha) ~= 'string' or not sha:match('^%x+$') or #sha < 4 or #sha > 64 then callback({ kind = 'request', message = 'invalid commit' }); return end
  if not valid_repo(repo) then callback({ kind = 'request', message = 'invalid repository name' }); return end
  return self:request('GET', '/threads/' .. id .. '/commits/' .. sha .. '/diff?format=patch&max_bytes='
    .. math.tointeger(max_bytes or 262144) .. repo_q(repo), nil, callback)
end
-- The transcript, newest last: the last `limit` messages (before `before`).
function Client:history(id, callback, limit, before)
  if not need(id, callback) then return end
  local q = '?limit=' .. math.tointeger(limit or 200)
  if before then q = q .. '&before=' .. math.tointeger(before) end
  return self:request('GET', '/threads/' .. id .. '/history' .. q, nil, callback)
end
function Client:approvals(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/approvals', nil, callback) end end
function Client:decide(id, request_id, decision, callback)
  if not need(id, callback) then return end
  if type(request_id) ~= 'string' or #request_id > 128 or not request_id:match('^[%w_%-:%.]+$') then
    callback({ kind = 'request', message = 'invalid approval request id' }); return
  end
  local rid = request_id:gsub(':', '%%3A')
  return self:request('POST', '/threads/' .. id .. '/approvals/' .. rid, { decision = decision }, callback)
end
-- The one approval inbox (BMUX-163): every pending ask across threads, serve
-- jobs and Fleet agents. decision is allow | deny | always | block; scope,
-- with the last two, is where the rule is kept (one of the item's `scopes`).
function Client:inbox(callback) return self:request('GET', '/approvals', nil, callback) end
-- The tools agents saved (lua/savedtools.lua): the private and shared lists,
-- one tool's revisions, what changed between two, and asking to publish one.
local function saved_path(scope, name, callback)
  if type(scope) == 'string' and scope:match('^%l+$') and type(name) == 'string' and name:match('^[%a_][%w_]*$') then
    return '/tools/saved/' .. scope .. '/' .. name
  end
  callback({ kind = 'request', message = 'invalid tool name' })
end
function Client:saved_tools(callback) return self:request('GET', '/tools/saved', nil, callback) end
function Client:saved_tool(scope, name, callback)
  local p = saved_path(scope, name, callback)
  return p and self:request('GET', p, nil, callback)
end
function Client:saved_diff(scope, name, to, callback)
  local p = saved_path(scope, name, callback)
  if p and not tostring(to):match('^%x+$') then callback({ kind = 'request', message = 'invalid revision' }); return end
  return p and self:request('GET', p .. '/diff?to=' .. to, nil, callback)
end
function Client:saved_publish(scope, name, body, callback)
  local p = saved_path(scope, name, callback)
  return p and self:request('POST', p .. '/publish', body, callback)
end
-- every open agent question: {id, thread_id, prompt, ...}
function Client:open_questions(callback) return self:request('GET', '/questions', nil, callback) end
function Client:decide_inbox(item_id, decision, callback, scope)
  if type(item_id) ~= 'string' or #item_id > 128 or not item_id:match('^[%w_%-:%.]+$') then
    callback({ kind = 'request', message = 'invalid approval id' }); return
  end
  return self:request('POST', '/approvals/' .. item_id:gsub(':', '%%3A'), { decision = decision, scope = scope }, callback)
end
-- The persisted per-tool Allow/Ask/Block table (BBONE-177): both answer with
-- the whole table as `entries`. A verdict of 'default' clears the entry.
function Client:tool_rules(callback) return self:request('GET', '/permissions/tools', nil, callback) end
function Client:set_tool_rule(entry, callback) return self:request('POST', '/permissions/tools', entry, callback) end
-- BMUX-194/195/197: mode, plan, questions.
function Client:mode(id, mode, callback)
  if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/mode', { mode = mode }, callback) end
end
function Client:plan(id, text, callback)
  if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/plan', { text = text, approvals = 'park' }, callback) end
end
function Client:get_plan(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/plan', nil, callback) end end
function Client:decide_plan(id, accept, callback)
  if need(id, callback) then
    return self:request('POST', '/threads/' .. id .. '/plan/' .. (accept and 'accept' or 'reject'), { approvals = 'park' }, callback)
  end
end
function Client:questions(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/questions', nil, callback) end end
function Client:answer(id, question_id, answer, callback)
  if not need(id, callback) then return end
  if type(question_id) ~= 'string' or #question_id > 128 or not question_id:match('^[%w_%-:%.]+$') then
    callback({ kind = 'request', message = 'invalid question id' }); return
  end
  return self:request('POST', '/threads/' .. id .. '/questions/' .. question_id:gsub(':', '%%3A'), answer, callback)
end
-- repo: commit / push in that repository of a multi-repo thread; nil acts
-- on every repository with changes (BMUX-221)
function Client:commit(id, message, callback, repo)
  if not need(id, callback) then return end
  if not valid_repo(repo) then callback({ kind = 'request', message = 'invalid repository name' }); return end
  return self:request('POST', '/threads/' .. id .. '/commit', { message = message, confirm = true, repo = repo }, callback)
end
function Client:push(id, callback, repo)
  if not need(id, callback) then return end
  if not valid_repo(repo) then callback({ kind = 'request', message = 'invalid repository name' }); return end
  return self:request('POST', '/threads/' .. id .. '/push', { confirm = true, repo = repo }, callback)
end
function Client:pr(id, fields, callback)
  if not need(id, callback) then return end
  local body = { confirm = true }
  for k, v in pairs(fields or {}) do body[k] = v end
  return self:request('POST', '/threads/' .. id .. '/pr', body, callback)
end
-- the PR after it is opened (BMUX-46, BMUX-199, BMUX-201)
function Client:pr_status(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/pr', nil, callback) end end
function Client:pr_refresh(id, callback) if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/pr/refresh', {}, callback) end end
function Client:pr_watch(id, on, callback)
  if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/pr/watch', { on = on == true }, callback) end
end
function Client:pr_fix(id, callback) if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/pr/fix', {}, callback) end end
function Client:merge(id, fields, callback)
  if not need(id, callback) then return end
  local body = { confirm = true }
  for k, v in pairs(fields or {}) do body[k] = v end
  return self:request('POST', '/threads/' .. id .. '/merge', body, callback)
end
function Client:op(id, op, callback)
  if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/ops/' .. tostring(op):gsub('[^%w_]', ''), nil, callback) end
end
function Client:turns(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/turns', nil, callback) end end
-- force: drop unpushed commits; discard_foreign: drop edits no turn made
-- (BMUX-269: each is its own yes)
function Client:revert(id, turn, force, callback, files_only, discard_foreign)
  if not need(id, callback) then return end
  if math.type(turn) ~= 'integer' or turn < 0 then callback({ kind = 'request', message = 'invalid turn' }); return end
  -- bmux asked the person first (y); the revert runs as an op (202 {op})
  return self:request('POST', '/threads/' .. id .. '/revert', { turn = turn, force = force and true or nil,
    discard_foreign = discard_foreign and true or nil, files_only = files_only and true or nil, confirm = true }, callback)
end
-- reject(id, {paths?, hunks?, to?, force?}): files or hunks back to the base
-- (BMUX-160). bmux asked the person first, so it sends confirm; 202 {op}.
function Client:reject(id, body, callback)
  if not need(id, callback) then return end
  local b = { paths = body.paths, hunks = body.hunks, to = body.to, force = body.force and true or nil, confirm = true }
  return self:request('POST', '/threads/' .. id .. '/reject', b, callback)
end
-- review comments (BMUX-211)
function Client:comments(id, callback) if need(id, callback) then return self:request('GET', '/threads/' .. id .. '/comments', nil, callback) end end
function Client:comment(id, c, callback)
  if not need(id, callback) then return end
  return self:request('POST', '/threads/' .. id .. '/comments', { path = c.path, line = c.line, side = c.side, text = c.text }, callback)
end
function Client:send_comments(id, text, callback)
  if not need(id, callback) then return end
  return self:request('POST', '/threads/' .. id .. '/comments/send', { text = text }, callback)
end
function Client:resume(id, callback) if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/resume', {}, callback) end end
-- remove(id, discard, callback, force): force also drops commits no remote has
-- (they stay readable at refs/boggart/<id>/final).
function Client:remove(id, discard, callback, force)
  if not need(id, callback) then return end
  local q = {}
  if discard then q[#q + 1] = 'discard=1' end
  if force then q[#q + 1] = 'force=1' end
  return self:request('DELETE', '/threads/' .. id .. (#q > 0 and ('?' .. table.concat(q, '&')) or ''), nil, callback)
end
function Client:cleanup(id, callback, force)
  if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/cleanup', { force = force or nil }, callback) end
end
function Client:setup(id, confirm, callback)
  if need(id, callback) then return self:request('POST', '/threads/' .. id .. '/setup', { confirm = confirm or nil }, callback) end
end
function Client:gc(fields, callback) return self:request('POST', '/threads/gc', fields or {}, callback) end
function Client:gc_op(op, callback)
  return self:request('GET', '/threads/gc/' .. tostring(op):gsub('[^%w_]', ''), nil, callback)
end

-- watch(on_event, on_status): the all-threads SSE feed. on_event(envelope)
-- for every event newer than what was seen; on_reset() when the server's
-- epoch changed or the replay had a gap (refetch state). Reconnect is
-- explicit (watch again); nothing is replayed twice.
function Client:watch(handlers)
  if self.closed or self.feed then return end
  self.status = 'connecting'
  local json = require 'json'
  local feed
  feed = self.transport:request('GET', '/threads/events?since=' .. math.tointeger(self.since), nil, function(why)
    if self.feed == feed then self.feed = nil end
    self.status = 'disconnected'; self.error = why
    if handlers.on_status then handlers.on_status(self.status, why) end
  end, function(event, raw)
    local okj, v = pcall(json.decode, raw)
    if not okj or type(v) ~= 'table' then return end
    if v.type == 'replay' then
      local reset = (self.epoch and self.epoch ~= v.epoch) or v.gap == true
      if self.epoch ~= v.epoch then self.since = 0 end
      self.epoch = v.epoch
      self.status = 'live'
      if handlers.on_status then handlers.on_status(self.status) end
      if reset and handlers.on_reset then handlers.on_reset() end
      for _, e in ipairs(type(v.events) == 'table' and v.events or {}) do
        if type(e) == 'table' and type(e.seq) == 'number' and e.seq > self.since then
          self.since = e.seq; handlers.on_event(e)
        end
      end
      if type(v.last_seq) == 'number' and v.last_seq > self.since then self.since = v.last_seq end
      return
    end
    if type(v.seq) == 'number' and v.seq <= self.since then return end
    if type(v.seq) == 'number' then self.since = v.seq end
    handlers.on_event(v)
  end)
  if not feed.done then self.feed = feed end
  return feed
end

function Client:close()
  if self.closed then return end
  self.closed = true
  if self.feed then self.feed:cancel(); self.feed = nil end
  self.transport:close()
end

return M
