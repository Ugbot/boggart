-- Threads home for native Bmux (BMUX-149, BMUX-43, BMUX-192, BMUX-158,
-- BTEAM-54): a thread sidebar, the selected thread's live turn pane, a diff
-- panel, approvals answered inline, commit / push / pull request with a
-- confirmation, and a turn list (the per-turn checkpoints) with revert
-- (BMUX-140, BMUX-145), the thread's permission mode, plan mode with accept
-- and reject, and the agent's questions answered inline (BMUX-194, BMUX-195,
-- BMUX-197). Every action is one threads/1 route on the server
-- (bmux.threadclient); rows and lines come from bmux.threadview, which Studio
-- can paint as well. Keys are listed in docs/bmux-ctui.md.
local Client = require 'bmux.threadclient'
local View = require 'bmux.threadview'
local Input = require 'tui.input'
local M = {}; local UI = {}; UI.__index = UI

M.LOG_MAX = 2000               -- events kept per thread in this client
M.INPUT_MAX = 16384            -- bytes typed into a dialog
M.PROMPT_INLINE_MAX = 32768    -- a paste over this in the prompt composer becomes an attachment (BMUX-219)
M.ATTACH_MAX = 1024 * 1024     -- bytes in one pasted attachment
M.HISTORY_MAX = 100            -- prompts Up recalls in the composer (BMUX-220)
local COLORS = { text = 'e1e1e6', prompt = '93ddfa', meta = '6b6b72', tool = 'b4b4be', error = 'ff6b6b',
  ask = 'ffa94d', git = '8ce99a', add = '8ce99a', del = 'ff8787', hunk = '74c0fc', file = 'ffd43b',
  note = '6b6b72', ctx = 'c8c8d0' }

local function label(tc, x, y, text, width, fg, bg, attrs)
  if width > 0 then tc.puts(x, y, sys.cell_take(text, width), fg or 'e1e1e6', bg, attrs) end
end

-- The diff panel's modes (BMUX-192): branch (the worktree against the base),
-- uncommitted (against HEAD), turn (one turn's checkpoints) and commits (one
-- of the thread's commits at a time). m cycles them; < and > step the turn or
-- the commit.
M.DIFF_MODES = { 'branch', 'uncommitted', 'turn', 'commits' }

function M.new(app) return setmetatable({ app = app, index = 1, logs = {}, diffs = {}, asks = {}, histories = {},
  scroll = {}, pane = 'turn', threads = {}, rows = {}, inbox = {}, inbox_index = 1, turns = {},
  dmode = 'branch', turn_pick = {}, commit_lists = {}, prompt_history = {}, filter = nil, repo_pick = {},
  waiting = {} }, UI) end
require('bmux.tuipolicy').install(UI)   -- the tool rules screen

function UI:note(text) self.message = text; self.app.dirty = true end
function UI:dirty() self.app.dirty = true end
local function problem_text(why) return (why and (why.message or why.kind)) or 'request failed' end

function UI:start()
  if self.client or self.closed then return end
  local opts = self.app.opts
  local okc, client = pcall(Client.new, { socket = opts.socket, token = opts.token })
  if not okc then self:note('Threads unavailable: ' .. tostring(client)); return end
  self.client = client
  self:watch()
  self:refresh()
end

function UI:watch()
  if not self.client or self.client.feed then return end
  self.client:watch {
    on_event = function(e) self:event(e) end,
    on_reset = function() self.logs = {}; self.diffs = {}; self.histories = {}; self:refresh() end,
    on_status = function(status, why)
      self.feed_status = status
      if status == 'disconnected' and not self.closed then self:note('Thread feed ended (' .. problem_text(why) .. '); R reconnects') end
      self:dirty()
    end,
  }
end

function UI:open()
  self.mode = 'threads'; self.editor = nil; self.confirm = nil; self.message = nil
  self.app.prefix = false; self.app.help = false
  self:start(); self:watch(); self:refresh(); self:dirty()
end

-- ---- state from the server --------------------------------------------------------
function UI:refresh()
  if not self.client then return end
  if self.listing then self.again = true; return end
  self.listing = true
  local filter = self.filter
  self.client:list(function(why, value)
    self.listing = false
    if self.closed then return end
    if why then self:note('Threads: ' .. problem_text(why))
    else
      self.threads = type(value) == 'table' and type(value.threads) == 'table' and value.threads or {}
      self.rows = View.rows(self.threads)
      local row = self:selected()
      if row and row.pending > 0 then self:load_asks(row.id) elseif row then self.asks[row.id] = nil end
    end
    if self.again then self.again = false; self:refresh() end
    self:dirty()
  end, nil, filter, true)
end

-- / in the list: search threads by title, branch, PR number and message
-- text (BMUX-210); the server answers, so the CLI's --q finds the same ids
function UI:set_filter()
  self:edit('Filter threads (title, branch, #PR, message text; "a phrase" exact; blank clears)', function(text)
    self.editor = nil
    text = tostring(text or ''):match('^%s*(.-)%s*$')
    self.filter = text ~= '' and text or nil
    self.index = 1; self.selected_id = nil
    self:note(self.filter and ('Filter: ' .. self.filter) or 'Filter cleared'); self:refresh()
  end, self.filter)
end

function UI:load_asks(id)
  self.client:approvals(id, function(why, value)
    if self.closed or why then return end
    self.asks[id] = type(value) == 'table' and type(value.approvals) == 'table' and value.approvals or {}
    self:dirty()
  end)
end

-- the subject of the diff panel for thread id in the current mode:
-- key, subject | nil, what has to load (or is missing) first
function UI:diff_subject(id)
  local mode = self.dmode
  if mode == 'turn' then
    local t = self.turns[id]
    if not t or not t.list then return nil, 'turns' end
    local n = self.turn_pick[id]
    if not n then local last = t.list[#t.list]; n = last and math.tointeger(last.n) end
    if not n or n < 1 then return nil, 'no_turn' end
    return 'turn:' .. n, n
  elseif mode == 'commits' then
    local c = self.commit_lists[id]
    if not c or not c.list then return nil, 'commits' end
    local item = c.list[c.cursor or 1]
    if not item then return nil, 'no_commit' end
    return 'commit:' .. item.sha, item.sha
  end
  return mode
end

function UI:load_commits(id, after)
  if not id or not self.client then return end
  local c = self.commit_lists[id] or {}; self.commit_lists[id] = c
  if after then c.after = after end
  if c.loading then return end
  c.loading = true
  self.client:commits(id, function(why, value)
    c.loading = false
    if self.closed then return end
    if why then c.error = problem_text(why); c.list = nil
    else
      c.error = nil
      local was = c.list and c.cursor and c.list[c.cursor] and c.list[c.cursor].sha
      c.list = type(value) == 'table' and type(value.commits) == 'table' and value.commits or {}
      c.cursor = 1
      for i, item in ipairs(c.list) do if item.sha == was then c.cursor = i end end
    end
    local f = c.after; c.after = nil
    if f then f() end
    self:dirty()
  end, self.repo_pick[id])
end

local function note_lines(d, text, kind)
  d.lines = { { text = text, kind = kind or 'note' } }; d.index = { files = {}, list = {} }; d.key = nil
end

function UI:load_diff(id)
  if not id or not self.client then return end
  local d = self.diffs[id] or {}; self.diffs[id] = d
  if d.loading then d.again = true; return end
  local key, subject = self:diff_subject(id)
  if not key then
    local function again() if self.pane == 'diff' and self.selected_id == id then self:load_diff(id) end end
    if subject == 'turns' then
      local t = self.turns[id]
      if t and t.error then note_lines(d, 'Turns unavailable: ' .. t.error, 'error')
      else note_lines(d, 'Loading turns...'); self:load_turns(id, again) end
    elseif subject == 'commits' then
      local c = self.commit_lists[id]
      if c and c.error then note_lines(d, 'Commits unavailable: ' .. c.error, 'error'); self.commit_lists[id] = nil
      else note_lines(d, 'Loading commits...'); self:load_commits(id, again) end
    elseif subject == 'no_turn' then note_lines(d, 'No finished turn yet: turn 0 is the start of the thread.')
    else note_lines(d, 'No commits on this thread yet.') end
    self:dirty(); return
  end
  d.loading = true
  local function done(why, value)
    d.loading = false
    if self.closed then return end
    d.key = key
    if why then d.error = problem_text(why); d.lines = { { text = 'Diff unavailable: ' .. d.error, kind = 'error' } }; d.index = { files = {}, list = {} }
    else
      d.error = nil; d.data = value; d.lines, d.index = View.diff_lines(value)
      -- where the commit sits among the thread's commits (newest is 1)
      local c = self.dmode == 'commits' and self.commit_lists[id]
      if c and c.list and d.lines[1] then
        d.lines[1].text = d.lines[1].text .. string.format('  [%d of %d, < older > newer]', #c.list - (c.cursor or 1) + 1, #c.list)
      end
    end
    if d.again then d.again = false; self:load_diff(id) end
    self:dirty()
  end
  local repo = self.repo_pick[id]
  if self.dmode == 'turn' then self.client:turn_diff(id, subject, done, nil, repo)
  elseif self.dmode == 'commits' then self.client:commit_diff(id, subject, done, nil, repo)
  else self.client:diff(id, done, nil, self.dmode, repo) end
end

-- ---- several repositories (BMUX-221) ---------------------------------------------
-- b on a multi-repo thread steps through its repositories, then back to all.
-- A picked repository scopes the diff panel (branch, uncommitted and commits
-- modes) and commit, push and pull request; with none picked the diff is the
-- first repository's and commit, push and PR act on every repository, each
-- reporting per repository.
function UI:repo_label(row)
  local r = row and self.repo_pick[row.id]
  return r or 'all'
end
function UI:cycle_repo(row)
  if not (row and row.repos) then self:note('One repository: nothing to switch'); return end
  local cur, at = self.repo_pick[row.id], 0
  for i, n in ipairs(row.repos) do if n == cur then at = i end end
  local nxt = row.repos[at + 1]
  self.repo_pick[row.id] = nxt
  self.commit_lists[row.id] = nil
  self.scroll[row.id .. ':diff'] = 0
  if self.pane == 'diff' then self:load_diff(row.id) end
  self:note(nxt and ('Repository ' .. nxt .. ': the diff, commit, push and PR act here')
    or ('All repositories: the diff shows ' .. row.repos[1] .. '; commit, push and PR act on each'))
end

-- set_diff_mode(mode): the diff panel in mode (one of M.DIFF_MODES)
function UI:set_diff_mode(mode)
  self.dmode = mode
  local row = self:selected()
  self.pane = 'diff'
  if row then self.scroll[row.id .. ':diff'] = 0; self:load_diff(row.id) end
  self:note('Diff: ' .. mode .. (mode == 'turn' and ' (< > step turns)' or mode == 'commits' and ' (< > step commits)' or ''))
end

function UI:cycle_diff_mode()
  local at = 1
  for i, m in ipairs(M.DIFF_MODES) do if m == self.dmode then at = i end end
  self:set_diff_mode(M.DIFF_MODES[at % #M.DIFF_MODES + 1])
end

-- diff_step(row, delta): the next (>) or previous (<) turn or commit
function UI:diff_step(row, delta)
  if self.dmode == 'turn' then
    local t = self.turns[row.id]
    if not t or not t.list or #t.list < 2 then return end
    local hi = math.tointeger(t.list[#t.list].n)
    local cur = self.turn_pick[row.id] or hi
    local n = math.max(math.tointeger(t.list[2].n), math.min(hi, cur + delta))
    self.turn_pick[row.id] = n < hi and n or nil
    for i, item in ipairs(t.list) do if item.n == n then t.cursor = i; t.follow = n == hi end end
  elseif self.dmode == 'commits' then
    local c = self.commit_lists[row.id]
    if not c or not c.list or #c.list == 0 then return end
    -- the list is newest first: > moves to a newer commit
    c.cursor = math.max(1, math.min(#c.list, (c.cursor or 1) - delta))
  else return end
  self.scroll[row.id .. ':diff'] = 0
  self:load_diff(row.id)
end

-- The stored transcript of a thread this client has seen no turn of (after a
-- serve or bmux restart the live feed starts empty, BMUX-234): history plus
-- the thread's recent_turns for the last turn's state. Loaded once per thread
-- and feed epoch; live events then append below it.
M.HISTORY_LIMIT = 200
function UI:load_history(id)
  if not id or not self.client then return end
  local hs = self.histories[id]
  if hs then return end
  hs = { loading = true }; self.histories[id] = hs
  local pending = 2
  local function done()
    pending = pending - 1
    if pending > 0 or self.closed then return end
    hs.loading = false
    self:dirty()
  end
  self.client:history(id, function(why, value)
    if why then hs.error = problem_text(why) else hs.history = value end
    done()
  end, M.HISTORY_LIMIT)
  self.client:get(id, function(why, value)
    if not why and type(value) == 'table' and type(value.thread) == 'table' then hs.turns = value.thread.recent_turns end
    done()
  end)
end

local TURN_EVENTS = { ['local:prompt'] = true, ['thread:turn_queued'] = true, ['thread:turn_start'] = true, ['turn:text'] = true }
local function saw_turn(log)
  for _, e in ipairs(log or {}) do if TURN_EVENTS[e.event] then return true end end
  return false
end

-- the turn list: GET /threads/:id/turns; the cursor starts on the newest turn
function UI:load_turns(id, after)
  if not id or not self.client then return end
  local t = self.turns[id] or {}; self.turns[id] = t
  if after then t.after = after end
  if t.loading then t.again = true; return end
  t.loading = true
  self.client:turns(id, function(why, value)
    t.loading = false
    if self.closed then return end
    if why then t.error = problem_text(why); t.list = nil
    else
      t.error = nil
      t.list = type(value) == 'table' and type(value.turns) == 'table' and value.turns or {}
      if not t.cursor or t.cursor > #t.list or t.follow then t.cursor = #t.list; t.follow = true end
      -- a picked turn that a revert removed falls back to the newest
      local pick = self.turn_pick[id]
      if pick then
        local seen = false
        for _, item in ipairs(t.list) do if item.n == pick then seen = true end end
        if not seen then self.turn_pick[id] = nil end
      end
    end
    if t.again then t.again = false; self:load_turns(id); return end
    local f = t.after; t.after = nil
    if f then f() end
    self:dirty()
  end)
end

function UI:show_turns()
  local row = self:selected(); if not row then return end
  self.pane = 'turns'
  local t = self.turns[row.id]
  if not t or t.stale or not t.list then if t then t.stale = nil end; self:load_turns(row.id) end
end

function UI:move_turn(row, delta)
  local t = row and self.turns[row.id]
  if not t or not t.list or #t.list == 0 then return end
  t.cursor = math.max(1, math.min(#t.list, (t.cursor or #t.list) + delta))
  t.follow = t.cursor == #t.list
end

-- events that end an op and leave a note about it
local ENDED = { ['thread:committed'] = true, ['thread:pushed'] = true, ['thread:pr_opened'] = true,
  ['thread:cleaned'] = true, ['thread:rejected'] = true, ['thread:reverted'] = true, ['thread:op_failed'] = true }
local REFRESH = { ['permission:ask'] = true, ['permission:resolved'] = true, ['tool:result'] = true,
  ['file:write'] = true, ['file:edit'] = true, ['question:asked'] = true, ['question:answered'] = true,
  ['question:expired'] = true, ['question:resolved'] = true }
function UI:event(e)
  local id = type(e) == 'table' and e.thread_id
  if type(id) ~= 'string' then
    -- an ask of no thread (a code-mode run's, a Fleet agent's) is only in the inbox
    if self.inbox_open and type(e) == 'table' and tostring(e.event or ''):find('^approval:') then self:load_inbox() end
    return
  end
  local log = self.logs[id] or {}; self.logs[id] = log
  log[#log + 1] = e
  if #log > M.LOG_MAX then table.remove(log, 1) end
  local name = tostring(e.event or '')
  if name:find('^thread:') or REFRESH[name] then self:refresh() end
  if self.inbox_open and (name:find('^approval:') or REFRESH[name] or name:find('^thread:approval')) then self:load_inbox() end
  if name == 'thread:committed' or name == 'thread:reverted' then self.commit_lists[id] = nil end
  if (name == 'thread:checkpoint' or name == 'thread:reverted') and self.turns[id] and self.dmode == 'turn'
    and self.pane == 'diff' and self.selected_id == id then
    -- the turn panel follows the newest turn: its list must be read again first
    self.turns[id].list = nil
  end
  if self.diffs[id] and (name == 'thread:turn_end' or name == 'thread:committed' or name == 'file:write'
    or name == 'file:edit' or name == 'thread:updated' or name == 'thread:checkpoint') then
    if self.pane == 'diff' and self.selected_id == id then self:load_diff(id) else self.diffs[id].stale = true end
  end
  if self.turns[id] and (name == 'thread:checkpoint' or name == 'thread:reverted') then
    if self.pane == 'turns' and self.selected_id == id then self:load_turns(id) else self.turns[id].stale = true end
  end
  if name == 'thread:reverted' and self.diffs[id] then self.diffs[id].stale = true end
  -- a revert cut the transcript back: drop the live turns and reload the
  -- stored history, keeping only the revert marker
  if name == 'thread:reverted' then self.logs[id] = { e }; self.histories[id] = nil end
  local d = type(e.data) == 'table' and e.data or {}
  local r = type(d.result) == 'table' and d.result or {}
  if ENDED[name] and self.waiting[id] then self.waiting[id].ended = type(d.op) == 'string' and d.op or true end
  if name == 'thread:rejected' then
    local ps, hs = type(d.paths) == 'table' and #d.paths or 0, type(d.hunks) == 'table' and #d.hunks or 0
    local n = 0
    for i = 1, hs do n = n + (type(d.hunks[i]) == 'table' and type(d.hunks[i].hunks) == 'table' and #d.hunks[i].hunks or 0) end
    self:note('Discarded ' .. (ps > 0 and (ps .. ' file(s)') or '') .. (ps > 0 and hs > 0 and ', ' or '')
      .. (hs > 0 and (n .. ' hunk(s) in ' .. hs .. ' file(s)') or '') .. '; previous state at ' .. tostring(d.safety_ref or '?'))
  elseif name == 'thread:committed' or name == 'thread:pushed' or name == 'thread:pr_opened' then
    -- per repository in a multi-repo thread, and what failed said (BMUX-221)
    local text = View.ship_text(name, r)
    self:note(text:sub(1, 1):upper() .. text:sub(2) .. (type(r.warning) == 'string' and ('; ' .. View.clean_text(r.warning)) or ''))
  elseif name == 'thread:op_failed' and d.kind == 'revert' and (d.code == 'tree_changed' or d.code == 'compacted'
    or d.code == 'rewritten')
    and self.pending_revert and self.pending_revert.id == id then
    -- BMUX-141: a revert over edits no turn made needs discard_foreign (its
    -- own yes, not force: BMUX-269); over a compacted or rewritten conversation it can
    -- restore the files alone. Asked, typed.
    local pr = self.pending_revert; self.pending_revert = nil
    local files = d.code ~= 'tree_changed'
    self:edit(tostring(d.error or d.code) .. (files and ': type files to restore the files alone'
      or ': type yes to revert anyway'), function(text)
      self.editor = nil
      if text ~= (files and 'files' or 'yes') then self:note('Not reverted'); return end
      local news = self:expect(id)
      self.client:revert(id, pr.n, pr.force, function(e2, v2)
        if self.closed then return end
        if e2 then self:note('Revert refused: ' .. problem_text(e2)) else self:reverted(pr.row, v2, news) end
      end, files, not files)
    end)
  elseif name == 'thread:op_failed' then self:note(tostring(d.kind or 'op') .. ' failed: ' .. tostring(d.error or d.code or ''))
  elseif name == 'thread:cleaned' then self:note('Cleaned up landed thread (' .. tostring(r.landed and r.landed.how or '') .. ')')
  elseif name == 'thread:landed' then self:note('Landed: ' .. tostring(d.branch or '') .. ' (' .. tostring(d.how or '') .. ')')
  elseif name == 'thread:setup_done' then self:note('Bootstrap done' .. (type(r.setup) == 'table' and (': setup ' .. tostring(r.setup.state)) or ''))
  elseif name == 'thread:setup_failed' then self:note('Setup failed; see ' .. tostring(type(r.setup) == 'table' and r.setup.log or 'setup.log'))
  elseif name == 'thread:approval_expired' then self:note('Approval expired: ' .. tostring(d.reason or ''))
  elseif name == 'thread:reverted' then self:revert_done(id, d)
  end
  self:dirty()
end

-- ---- the approval inbox (BMUX-164) ------------------------------------------------
-- Every pending approval across threads, serve jobs and Fleet agents, one row
-- each, with the selected one's hunk. a approves, r denies, A approves and
-- stops asking for that tool, B denies and blocks it; both of those are pressed
-- twice, with Tab in between to choose where the rule is kept. Enter jumps to
-- the item's thread. It is a client
-- of GET /approvals and POST /approvals/:id; the thread feed and its own
-- refresh after each decision keep it current.
function UI:load_inbox()
  if not self.client then return end
  if self.inbox_loading then self.inbox_again = true; return end
  self.inbox_loading = true
  self.client:inbox(function(why, value)
    self.inbox_loading = false
    if self.closed then return end
    if why then self:note('Inbox: ' .. problem_text(why))
    else
      local held = self.inbox[self.inbox_index]
      self.inbox = type(value) == 'table' and type(value.approvals) == 'table' and value.approvals or {}
      self:place_inbox(self.inbox_want or held and held.id)
    end
    if self.inbox_again then self.inbox_again = false; self:load_inbox() end
    self:dirty()
  end)
end

-- The selection follows its ask when the list changes under it. One a link
-- named (inbox_want) and the list does not have leaves nothing selected: a or
-- r would otherwise answer whichever ask happened to be first.
function UI:place_inbox(id)
  local at
  for i, item in ipairs(self.inbox) do if id and item.id == id then at = i end end
  if self.inbox_want and not at then
    self.inbox_index = 0
    if not self.inbox_again then self:note('That ask no longer waits on this server') end
  end
  if at or not self.inbox_again then self.inbox_want = nil end
  -- 0, nothing selected, lasts until a key moves it
  local least = self.inbox_index == 0 and 0 or 1
  self.inbox_index = at or math.max(least, math.min(self.inbox_index, #self.inbox))
end

function UI:open_inbox()
  self.inbox_open = true; self.message = nil; self.always_armed = nil
  self.inbox_index = math.max(1, self.inbox_index)
  self:start(); self:load_inbox(); self:dirty()
end

-- open_ask(id?): what following bmux://inbox/<id> does (lua/inboxlink.lua):
-- the inbox on that ask, or the thread an open question belongs to. It shows;
-- the answer is still a key somebody presses.
function UI:open_ask(id)
  self:open()
  if not id or id:sub(1, 2) ~= 'q:' then
    self.inbox_want = id
    return self:open_inbox()
  end
  if not self.client then return end
  self.client:open_questions(function(why, value)
    if self.closed then return end
    if why then self:note('Questions: ' .. problem_text(why)); return end
    for _, q in ipairs(type(value) == 'table' and type(value.questions) == 'table' and value.questions or {}) do
      if q.id == id and type(q.thread_id) == 'string' then
        self.selected_id = q.thread_id; self.pane = 'turn'
        self:note('This thread waits for an answer: ? opens the question')
        return
      end
    end
    self:note('That question no longer waits on this server')
  end)
end

local DECIDED = { allow = 'Approved ', deny = 'Denied ', always = 'Always allowed ', block = 'Blocked ' }
local SCOPES = { thread = 'in this thread', process = 'in this serve', project = 'in this project', ['global'] = 'everywhere' }
function UI:decide_item(decision, scope)
  local item = self.inbox[self.inbox_index]
  if not item then self:note('No pending approval'); return end
  if type(item.decisions) == 'table' and #item.decisions > 0 then
    local offered = false
    for _, d in ipairs(item.decisions) do if d == decision then offered = true end end
    if not offered then self:note('This approval takes: ' .. table.concat(item.decisions, ', ')); return end
  end
  self.client:decide_inbox(item.id, decision, function(why, value)
    if self.closed then return end
    if why then self:note('Approval refused: ' .. problem_text(why))
    elseif type(value) == 'table' and type(value.rule_error) == 'string' then
      self:note('Answered, but the rule was not kept: ' .. value.rule_error)
    else
      self:note(DECIDED[decision] .. tostring(item.tool or '') .. (scope and ' ' .. SCOPES[scope] or '')
        .. ' ' .. tostring(item.summary or ''))
    end
    self:load_inbox(); self:refresh()
  end, scope)
end

local function inbox_who(item)
  local tid = type(item.thread_id) == 'string' and item.thread_id or nil
  -- a child thread's ask (BMUX-206): the child's name, then whose child it is
  if tid and type(item.child_thread_id) == 'string' then
    return 'child ' .. View.clean_text(tostring(item.agent or item.child_thread_id)) .. ' of ' .. tid
  end
  if tid then return tid end
  -- a JSON null decodes to a table, which is true: a plain serve job's ask has one
  if type(item.agent_id) == 'string' then return type(item.agent) == 'string' and item.agent or item.agent_id end
  return type(item.source) == 'string' and item.source or ''
end

function UI:arm_rule(rule)
  self.always_armed = rule
  local where = SCOPES[rule.scopes[rule.at]]
  self:note('Press ' .. rule.key .. ' again to ' .. (rule.key == 'A' and 'allow every ' or 'block every ') .. rule.tool
    .. ' call' .. (rule.key == 'A' and ' inside the workspace' or '') .. (where and ', ' .. where or '')
    .. (#rule.scopes > 1 and ' (Tab: elsewhere)' or ''))
end

function UI:inbox_input(e)
  if e.type ~= 'key' then return end
  -- 'always' and 'block' outlive the one call, so each takes a second press
  -- on the same item, as the very next key, to confirm. The note says where
  -- the rule will be kept, and Tab changes that. Any other key disarms it
  -- first, navigation and leaving the inbox included (BMUX-236).
  local armed = self.always_armed
  self.always_armed = nil
  local selected = self.inbox[self.inbox_index]
  if armed and not (selected and selected.id == armed.id) then armed = nil end
  if armed and e.key == 'tab' and #armed.scopes > 0 then
    armed.at = armed.at % #armed.scopes + 1
    return self:arm_rule(armed)
  end
  if e.key == 'esc' or e.char == 'q' then self.inbox_open = false; self:dirty(); return end
  if e.key == 'up' or e.char == 'k' then self.inbox_index = math.max(1, self.inbox_index - 1); return end
  if e.key == 'down' or e.char == 'j' then self.inbox_index = math.min(math.max(1, #self.inbox), self.inbox_index + 1); return end
  if e.char == 'a' then self:decide_item('allow'); return end
  if e.char == 'r' then self:decide_item('deny'); return end
  if e.char == 'A' or e.char == 'B' then
    local decision = e.char == 'A' and 'always' or 'block'
    if armed and armed.key == e.char then self:decide_item(decision, armed.scopes[armed.at]); return end
    if selected then
      self:arm_rule({ id = selected.id, key = e.char, at = 1, tool = tostring(selected.tool or '?'),
        scopes = type(selected.scopes) == 'table' and selected.scopes or {} })
    end
    return
  end
  if e.char == 'R' then self:load_inbox(); return end
  if e.char == 'Y' and selected then
    -- the asking thread's calls so far (a child's own); a Fleet agent in no
    -- thread has its session
    local tid = type(selected.child_thread_id) == 'string' and selected.child_thread_id
      or type(selected.thread_id) == 'string' and selected.thread_id
    local sid = (type(selected.session) == 'number' or type(selected.session) == 'string') and selected.session
    if tid then self.app.trace:open('thread ' .. tid, { thread = tid })
    elseif sid then self.app.trace:open('session ' .. tostring(sid), { session = sid })
    else self:note('That ask has no trace: it names neither a thread nor a session') end
    return
  end
  if e.key == 'enter' then
    local item = self.inbox[self.inbox_index]
    if item and type(item.thread_id) == 'string' then
      -- a child's ask opens the child's thread when the sidebar lists it
      local target = item.thread_id
      if type(item.child_thread_id) == 'string' then
        for _, r in ipairs(self.rows) do if r.id == item.child_thread_id then target = r.id end end
      end
      self.selected_id = target; self.pane = 'turn'; self.inbox_open = false
    else self:note('That approval belongs to no thread') end
  end
end

function UI:draw_inbox(tc, w, h)
  label(tc, 0, 0, ' Bmux | Inbox | ' .. #self.inbox .. ' pending', w, '93ddfa', nil, { bold = true })
  label(tc, 0, h - 1, self.message or 'j/k select | a approve | r deny | A A always | B B block | Enter thread | Y trace | R refresh | q back', w, COLORS.ask)
  if #self.inbox == 0 then label(tc, 0, 2, 'Nothing needs you.', w, COLORS.meta); return end
  local listh = math.max(1, math.min(#self.inbox, math.floor((h - 3) / 2)))
  local first = math.max(1, self.inbox_index - listh + 1)
  for i = first, math.min(#self.inbox, first + listh - 1) do
    local item, y = self.inbox[i], 1 + i - first
    local sel = i == self.inbox_index
    local text = (sel and '>' or ' ') .. '[' .. tostring(item.source or '?') .. '] ' .. tostring(item.tool or '?')
      .. ' ' .. tostring(item.summary or '') .. '  ' .. inbox_who(item) .. (item.orphaned and '  (parked before a restart)' or '')
    label(tc, 0, y, text, w, sel and '93ddfa' or COLORS.ask, sel and '1c2b36' or nil, sel and { bold = true } or nil)
  end
  local item = self.inbox[self.inbox_index]
  local y = 2 + listh
  label(tc, 0, y, string.rep('-', w), w, '3a3a44'); y = y + 1
  if type(item.why) == 'string' then label(tc, 0, y, 'why: ' .. item.why, w, COLORS.meta); y = y + 1 end
  for _, text in ipairs(View.call_lines(item, w)) do
    if y >= h - 1 then break end
    label(tc, 0, y, text, w, COLORS.tool); y = y + 1
  end
  local diff = type(item.diff) == 'table' and item.diff or nil
  if y >= h - 1 then return end
  if diff and type(diff.path) == 'string' then label(tc, 0, y, diff.path, w, COLORS.file); y = y + 1 end
  for _, row in ipairs(diff and type(diff.hunk) == 'table' and diff.hunk or {}) do
    if y >= h - 1 then break end
    local kind = tostring(row[1] or ' ')
    label(tc, 0, y, (kind == ' ' and '  ' or kind .. ' ') .. tostring(row[2] or ''), w,
      kind == '+' and COLORS.add or kind == '-' and COLORS.del or COLORS.ctx)
    y = y + 1
  end
  if not diff then label(tc, 0, y, tostring(item.summary or ''), w, COLORS.tool) end
end

-- ---- selection ----------------------------------------------------------------------
function UI:selected()
  local rows = self.rows
  for i, row in ipairs(rows) do if row.id == self.selected_id then self.index = i; return row end end
  self.index = math.max(1, math.min(self.index, #rows)); local row = rows[self.index]
  self.selected_id = row and row.id; return row
end
function UI:move(delta)
  local n = #self.rows
  if n == 0 then return end
  self.index = (self:selected() and self.index or 1) + delta
  self.index = (self.index - 1) % n + 1
  self.selected_id = self.rows[self.index].id
  local row = self.rows[self.index]
  if row.pending > 0 then self:load_asks(row.id) end
  if self.pane == 'diff' then self:show_diff() elseif self.pane == 'turns' then self:show_turns() end
end
function UI:show_diff()
  local row = self:selected(); if not row then return end
  self.pane = 'diff'
  local d = self.diffs[row.id]
  local t = self.turns[row.id]
  if self.dmode == 'turn' and t and t.stale then t.stale = nil; t.list = nil end
  if not d or d.stale or not d.lines or d.key ~= self:diff_subject(row.id) then
    if d then d.stale = nil end; self:load_diff(row.id)
  end
end

-- open_turn_diff(row): the turn under the turns pane's cursor, in turn mode
function UI:open_turn_diff(row)
  local t = self.turns[row.id]
  local turn = t and t.list and t.list[t.cursor or #t.list]
  if not turn then return end
  local n = math.tointeger(turn.n)
  if n == 0 then self:note('Turn 0 is the start of the thread; pick turn 1 or later'); return end
  local last = t.list[#t.list]
  self.turn_pick[row.id] = (last and last.n ~= n) and n or nil
  self:set_diff_mode('turn')
end

-- ---- editors and confirmations --------------------------------------------------------
-- opts.history: lines Up recalls in an empty box; opts.attachments: a list a
-- paste over PROMPT_INLINE_MAX joins as a file instead of inline text
function UI:edit(title, submit, initial, opts)
  opts = opts or {}
  local input = Input.new { completion = false, history = opts.history }
  if initial and initial ~= '' then input:_set(initial) end
  self.editor = { title = title, input = input, submit = submit, attachments = opts.attachments,
    max = opts.max or M.INPUT_MAX, delivery = opts.delivery }
  self.confirm = nil; self:dirty()
end
-- detail: text the yes is about, shown whole above the question; y counts only
-- once its last line has been on screen (BMUX-304)
function UI:ask_confirm(text, run, detail)
  self.confirm = { text = text .. ' (y confirms, Escape cancels)', run = run, detail = detail, top = 1 }; self:dirty()
end

-- ---- actions ---------------------------------------------------------------------------
-- The reply that an op started and the event that it ended come over two
-- connections, so the event can be first: "started" would then replace what
-- became of it, for good. UI:expect(id) is called as the request goes out;
-- what it returns says whether the reply is still news, and the op's id.
function UI:expect(id)
  local wait = {}; self.waiting[id] = wait
  return function(value)
    local op = type(value) == 'table' and type(value.op) == 'table' and value.op.id or nil
    return not (wait.ended == true or (op and wait.ended == op)), op
  end
end

local function accepted(self, what, id)
  local news = self:expect(id)
  return function(why, value)
    if self.closed then return end
    if why then self:note(what .. ' refused: ' .. problem_text(why))
    else
      local new, op = news(value)
      if new then self:note(what .. ' started' .. (op and (' (' .. op .. ')') or '')) end
    end
    self:refresh()
  end
end

-- new_thread_fields(line) -> { base=?, branch=?, model=?, provider=? } | nil, why
-- The base line of the New thread form: a ref, then any of branch=NAME,
-- model=ID and provider=NAME, each left to the server when not given.
function M.new_thread_fields(line)
  local out = {}
  for word in (line or ''):gmatch('%S+') do
    local key, value = word:match('^(%l+)=(.*)$')
    if key == 'branch' or key == 'model' or key == 'provider' then
      if value == '' then return nil, key .. '= needs a value' end
      out[key] = value
    elseif out.base then return nil, 'expected branch=, model= or provider=, not ' .. word
    else out.base = word end
  end
  return out
end

function UI:new_thread()
  local sel = self:selected()
  local title, repo
  local function last(line)
    local fields, bad = M.new_thread_fields(line)
    if not fields then self:ask_base(last, line); self:note('New thread: ' .. bad); return end
    fields.title, fields.repo = title, repo
    self.editor = nil; self:note('Opening thread ' .. title .. '...')
    self.client:create(fields, function(why, value)
      if self.closed then return end
      if why then self:note('New thread refused: ' .. problem_text(why)); return end
      local t = type(value) == 'table' and value.thread or {}
      self.last_repo = repo
      self.selected_id = t.id; self.pane = 'turn'
      self:note('Thread ' .. tostring(t.title) .. ' on ' .. tostring(t.branch) .. (value.warning and ('; ' .. tostring(value.warning)) or ''))
      self:refresh()
    end)
  end
  self:edit('New thread: title', function(text)
    if not text:find('%S') then self:note('A thread needs a title'); return end
    title = text
    self:edit('New thread: repository (absolute path)', function(path)
      repo = path; self:ask_base(last)
    end, self.last_repo or (sel and sel.repo) or '')
  end)
end
function UI:ask_base(submit, line)
  self:edit('New thread: base (blank: HEAD of the repository), then branch= model= provider= if wanted', submit, line)
end

-- ---- start a thread from a ticket (BMUX-167) -----------------------------------------
-- T lists the tracker's open tickets (GET /tracker/tasks, read-only); j/k
-- pick, / filters by title, Enter asks for the repository and opens the
-- thread with POST /threads {task_key, repo}: its branch is <key>-<slug> and
-- its first prompt the ticket (sent with p, or s here to send it at once).
function UI:load_tickets()
  if not self.client then return end
  local pk = self.picker
  pk.loading = true
  self.client:tasks({ q = pk.filter }, function(why, value)
    if self.closed or self.picker ~= pk then return end
    pk.loading = false
    if why then pk.error = problem_text(why); pk.tasks = {}
    else
      pk.error = nil
      pk.tasks = type(value) == 'table' and type(value.tasks) == 'table' and value.tasks or {}
      pk.index = math.max(1, math.min(pk.index, #pk.tasks))
    end
    self:dirty()
  end)
end

function UI:ticket_picker()
  self:start()
  self.picker = { tasks = {}, index = 1, filter = '' }
  self.message = nil
  self:load_tickets(); self:dirty()
end

function UI:thread_from_ticket(task, run)
  local sel = self:selected()
  self:edit('Thread for ' .. tostring(task.key) .. ': repository (absolute path)', function(repo)
    if not repo:find('%S') then self:note('A thread needs a repository'); return end
    repo = repo:match('^%s*(.-)%s*$')
    self.editor = nil; self.picker = nil
    self:note('Opening a thread for ' .. tostring(task.key) .. '...')
    self.client:create({ task_key = task.key, repo = repo, run = run or nil }, function(why, value)
      if self.closed then return end
      if why then self:note('Thread for ' .. tostring(task.key) .. ' refused: ' .. problem_text(why)); return end
      local t = type(value) == 'table' and value.thread or {}
      self.last_repo = repo
      self.selected_id = t.id; self.pane = 'turn'
      self:note('Thread ' .. tostring(t.title) .. ' on ' .. tostring(t.branch)
        .. (run and '; the ticket went as the first prompt' or '; p sends a prompt')
        .. (value.warning and ('; ' .. tostring(value.warning)) or ''))
      self:refresh()
    end)
  end, self.last_repo or (sel and sel.repo) or '')
end

function UI:picker_input(e)
  if e.type ~= 'key' then return end
  local pk = self.picker
  if e.key == 'esc' or e.char == 'q' then self.picker = nil; self:dirty(); return end
  if e.key == 'up' or e.char == 'k' then pk.index = math.max(1, pk.index - 1); return end
  if e.key == 'down' or e.char == 'j' then pk.index = math.min(math.max(1, #pk.tasks), pk.index + 1); return end
  if e.char == 'R' then self:load_tickets(); return end
  if e.char == '/' then
    self:edit('Tickets: title contains (blank: all open)', function(text)
      self.editor = nil
      pk.filter = text:match('^%s*(.-)%s*$'); pk.index = 1
      self:load_tickets()
    end, pk.filter)
    return
  end
  local task = pk.tasks[pk.index]
  if (e.key == 'enter' or e.char == 's') and task then self:thread_from_ticket(task, e.char == 's') end
end

-- ---- queued follow-ups (BMUX-196) ------------------------------------------------
-- Q on a thread lists what waits for its next turns; S sends the selected one
-- now (steered into the running turn, or the next turn when none runs), e
-- edits its text in place (PATCH .../queue/:id), x removes it.
function UI:open_queue(row)
  self:start()
  self.queue = { thread_id = row.id, title = row.title, items = {}, index = 1, loading = true }
  self:load_queue(); self:dirty()
end

function UI:load_queue()
  local qv = self.queue
  if not (qv and self.client) then return end
  qv.loading = true
  self.client:queue(qv.thread_id, function(why, value)
    if self.closed or self.queue ~= qv then return end
    qv.loading = false
    if why then qv.error = problem_text(why); qv.items = {}
    else
      qv.error = nil
      qv.items = type(value) == 'table' and type(value.items) == 'table' and value.items or {}
      qv.running = type(value) == 'table' and type(value.turn) == 'table' and value.turn.state or nil
      qv.index = math.max(1, math.min(qv.index, #qv.items))
    end
    self:dirty()
  end)
end

function UI:queue_input(e)
  if e.type ~= 'key' then return end
  local qv = self.queue
  if e.key == 'esc' or e.char == 'q' then self.queue = nil; self:refresh(); self:dirty(); return end
  if e.key == 'up' or e.char == 'k' then qv.index = math.max(1, qv.index - 1); return end
  if e.key == 'down' or e.char == 'j' then qv.index = math.min(math.max(1, #qv.items), qv.index + 1); return end
  if e.char == 'R' then self:load_queue(); return end
  local it = qv.items[qv.index]
  if not it then return end
  if e.char == 'S' then
    self.client:queue_send_now(qv.thread_id, it.id, function(why, value)
      if self.closed then return end
      if why then self:note('Send now refused: ' .. problem_text(why))
      else
        self:note((type(value) == 'table' and value.delivery == 'steer') and 'Steered into the running turn'
          or 'Sent as the next turn')
      end
      self:load_queue(); self:refresh()
    end)
  elseif e.char == 'e' then
    local qid = it.id
    self:edit('Edit the queued follow-up', function(text)
      self.editor = nil
      if not text:find('%S') then self:note('A follow-up cannot be empty; x removes it'); return end
      self.client:queue_edit(qv.thread_id, qid, text, function(why)
        if self.closed then return end
        if why then self:note('Edit refused: ' .. problem_text(why)) else self:note('Edited the queued follow-up') end
        self:load_queue()
      end)
    end, tostring(it.text or ''))
  elseif e.char == 'x' or e.key == 'delete' then
    self.client:queue_remove(qv.thread_id, it.id, function(why)
      if self.closed then return end
      if why then self:note('Remove refused: ' .. problem_text(why)) else self:note('Removed the queued follow-up') end
      self:load_queue(); self:refresh()
    end)
  end
end

function UI:draw_queue(tc, w, h)
  local qv = self.queue
  label(tc, 0, 0, ' Bmux | Queue | ' .. tostring(qv.title) .. ' | ' .. #qv.items .. ' waiting'
    .. (qv.running and (' | turn ' .. tostring(qv.running)) or ''), w, '93ddfa', nil, { bold = true })
  label(tc, 0, h - 1, self.message or 'j/k select | S send now | e edit | x remove | R reload | q back', w, COLORS.ask)
  if qv.loading and #qv.items == 0 then label(tc, 0, 2, 'Loading...', w, COLORS.meta); return end
  if qv.error then label(tc, 0, 2, 'Queue unavailable: ' .. qv.error, w, COLORS.error); return end
  if #qv.items == 0 then label(tc, 0, 2, 'Nothing queued.', w, COLORS.meta); return end
  local listh = math.max(1, h - 3)
  local first = math.max(1, qv.index - listh + 1)
  for i = first, math.min(#qv.items, first + listh - 1) do
    local it, y = qv.items[i], 1 + i - first
    local sel = i == qv.index
    local text = (sel and '>' or ' ') .. (View.clean_text(tostring(it.text or '')):gsub('%s+', ' '))
    label(tc, 0, y, text, w, sel and '93ddfa' or COLORS.text, sel and '1c2b36' or nil, sel and { bold = true } or nil)
  end
end

function UI:draw_picker(tc, w, h)
  local pk = self.picker
  label(tc, 0, 0, ' Bmux | Start a thread from a ticket' .. (pk.filter ~= '' and (' | /' .. pk.filter) or ''),
    w, '93ddfa', nil, { bold = true })
  label(tc, 0, h - 1, self.message or 'j/k select | Enter open | s open and send the ticket | / filter | R reload | q back', w, COLORS.ask)
  if pk.loading then label(tc, 0, 2, 'Loading tickets...', w, COLORS.meta); return end
  if pk.error then label(tc, 0, 2, 'Tickets unavailable: ' .. pk.error, w, COLORS.error); return end
  if #pk.tasks == 0 then label(tc, 0, 2, 'No open tickets' .. (pk.filter ~= '' and ' match' or '') .. '.', w, COLORS.meta); return end
  local listh = math.max(1, h - 3)
  local first = math.max(1, pk.index - listh + 1)
  for i = first, math.min(#pk.tasks, first + listh - 1) do
    local t, y = pk.tasks[i], 1 + i - first
    local sel = i == pk.index
    local text = (sel and '>' or ' ') .. string.format('%-10s %-11s %s', View.clean_text(t.key), View.clean_text(t.status),
      View.clean_text(t.title))
    label(tc, 0, y, text, w, sel and '93ddfa' or COLORS.text, sel and '1c2b36' or nil, sel and { bold = true } or nil)
  end
end

function UI:remember_prompt(text)
  local h = self.prompt_history
  if h[#h] ~= text then h[#h + 1] = text end
  while #h > M.HISTORY_MAX do table.remove(h, 1) end
end

function UI:prompt(row)
  local attachments = {}
  -- while a turn is running or queued the prompt is a follow-up: queued for
  -- the next turn, or steered into the running one (BMUX-196). The row may
  -- be a moment behind the server; a follow-up sent after the turn ended
  -- simply starts the next turn.
  local follow = row.turn ~= nil
  self:edit('Prompt ' .. row.title, function(text)
    if not text:find('%S') then
      if #attachments == 0 then return end
      text = 'See the attached paste.'
    end
    local delivery = self.editor and self.editor.delivery or nil
    self.editor = nil
    self:remember_prompt(text)
    self.client:prompt(row.id, text, function(why, value)
      if self.closed then return end
      if why then self:note('Prompt refused: ' .. problem_text(why)); return end
      -- also without a delivery: the thread may hold an older prompt
      local how = type(value) == 'table' and value.delivery or delivery
      if how then
        self:note(how == 'steer' and ('Steered into the running turn of ' .. row.title)
          or ('Queued for the next turn of ' .. row.title .. '; Q lists the queue'))
        self:refresh(); return
      end
      local log = self.logs[row.id] or {}; self.logs[row.id] = log
      log[#log + 1] = { event = 'local:prompt', data = { text = text } }
      self.pane = 'turn'; self.scroll[row.id .. ':turn'] = nil
      self:note('Turn queued in ' .. row.title .. (#attachments > 0 and (' with ' .. #attachments .. ' attachment'
        .. (#attachments == 1 and '' or 's')) or '')); self:refresh()
    end, nil, attachments, delivery)
  end, nil, { history = self.prompt_history, attachments = attachments, max = M.PROMPT_INLINE_MAX,
    delivery = follow and 'queue' or nil })
end

function UI:decide(row, decision)
  local asks = self.asks[row.id]
  local ask = asks and asks[1]
  if not ask then
    if row.pending > 0 then self:load_asks(row.id); self:note('Loading the approval request; press again') else self:note('No pending approval') end
    return
  end
  self.client:decide(row.id, ask.request_id, decision, function(why)
    if self.closed then return end
    if why then self:note('Approval refused: ' .. problem_text(why))
    else self:note((decision == 'approve' and 'Approved ' or 'Denied ') .. tostring(ask.tool or '') .. ' ' .. tostring(ask.summary or '')) end
    self.asks[row.id] = nil; self:refresh()
  end)
end

-- ---- mode, plan, questions (BMUX-194, BMUX-195, BMUX-197) ------------------------
local MODES = 'auto, edits, smart, manual, chat, plan, process'
function UI:set_mode(row)
  self:edit('Mode for ' .. row.title .. ' (' .. MODES .. ')', function(text)
    local mode = text:match('^%s*(%S+)%s*$')
    self.editor = nil
    if not mode then return end
    self.client:mode(row.id, mode, function(why, value)
      if self.closed then return end
      if why then self:note('Mode refused: ' .. problem_text(why)); return end
      local m = type(value) == 'table' and value.mode
      self:note('Mode ' .. (type(m) == 'string' and m or ('serve ' .. tostring(value and value.effective))))
      self:refresh()
    end)
  end, row.mode or 'process')
end

function UI:plan(row)
  self:edit('Plan in ' .. row.title .. ' (a read-only turn that ends in a plan)', function(text)
    if not text:find('%S') then return end
    self.editor = nil
    self.client:plan(row.id, text, function(why)
      if self.closed then return end
      if why then self:note('Plan refused: ' .. problem_text(why)); return end
      local log = self.logs[row.id] or {}; self.logs[row.id] = log
      log[#log + 1] = { event = 'local:prompt', data = { text = '[plan] ' .. text } }
      self.pane = 'turn'; self.scroll[row.id .. ':turn'] = nil
      self:note('Plan turn queued in ' .. row.title); self:refresh()
    end)
  end)
end

function UI:decide_plan(row, accept)
  self.client:decide_plan(row.id, accept, function(why, value)
    if self.closed then return end
    if why then self:note((accept and 'Accept' or 'Reject') .. ' refused: ' .. problem_text(why)); return end
    local m = type(value) == 'table' and value.mode
    self:note((accept and 'Plan accepted; running it in ' or 'Plan rejected; back to ')
      .. (type(m) == 'string' and m or ('serve ' .. tostring(value and value.effective))))
    self.pane = 'turn'; self:refresh()
  end)
end

local function answer_body(text)
  text = tostring(text or ''):match('^%s*(.-)%s*$')
  if text == '' then return { cancel = true } end
  if #text == 1 and text:match('^%w$') then return { key = text:lower() } end
  return { text = text }
end
M.answer_body = answer_body

function UI:answer(row)
  self.client:questions(row.id, function(why, value)
    if self.closed then return end
    if why then self:note('Questions: ' .. problem_text(why)); return end
    local qn = type(value) == 'table' and type(value.questions) == 'table' and value.questions[1]
    if not qn then self:note('No open question'); self:refresh(); return end
    local opts = {}
    for _, o in ipairs(type(qn.options) == 'table' and qn.options or {}) do
      opts[#opts + 1] = tostring(o.key) .. ') ' .. tostring(o.label)
    end
    self:edit('? ' .. tostring(qn.prompt or '') .. '   ' .. table.concat(opts, '  ')
      .. (qn.allow_input and '   (a letter, or your own words)' or ''), function(text)
      self.editor = nil
      self.client:answer(row.id, qn.id, answer_body(text), function(e2, v2)
        if self.closed then return end
        if e2 then self:note('Answer refused: ' .. problem_text(e2)); return end
        local a = type(v2) == 'table' and type(v2.answer) == 'table' and (v2.answer.key .. ') ' .. tostring(v2.answer.label))
          or (type(v2) == 'table' and v2.text) or 'dismissed'
        self:note('Answered: ' .. tostring(a)); self:refresh()
      end)
    end)
  end)
end

-- in a multi-repo thread: " in <repo>" or " in every repository"
local function where(self, row)
  if not row.repos then return '' end
  local r = self.repo_pick[row.id]
  return r and (' in ' .. r) or ' in every repository'
end

function UI:commit(row)
  self:edit('Commit message for ' .. row.branch .. where(self, row), function(message)
    if not message:find('%S') then self:note('A commit needs a message'); return end
    self.editor = nil
    local files = row.dirty and 'every uncommitted change' or 'the worktree'
    self:ask_confirm('Commit ' .. files .. ' on ' .. row.branch .. where(self, row) .. '?', function()
      self.confirm = nil
      self.client:commit(row.id, message, accepted(self, 'Commit', row.id), self.repo_pick[row.id])
    end)
  end)
end

function UI:push(row)
  self:ask_confirm('Push ' .. row.branch .. ' to origin' .. where(self, row) .. '?', function()
    self.confirm = nil
    self.client:push(row.id, accepted(self, 'Push', row.id), self.repo_pick[row.id])
  end)
end

function UI:pull_request(row)
  self:edit('Pull request title (blank: first commit subject)', function(title)
    self.editor = nil
    self:ask_confirm('Push ' .. row.branch .. ' and open a pull request' .. where(self, row) .. '?', function()
      self.confirm = nil
      local fields = { repo = self.repo_pick[row.id] }
      if title:find('%S') then fields.title = title end
      self.client:pr(row.id, fields, accepted(self, 'Pull request', row.id))
    end)
  end)
end

-- revert(row): the turn under the cursor, after a confirmation. Unpushed
-- commits in the way are named, and dropping them takes a typed yes.
function UI:revert(row)
  local t = self.turns[row.id]
  local turn = t and t.list and t.list[t.cursor or #t.list]
  if not turn then self:load_turns(row.id); self:note('Loading turns; press R again'); return end
  local n = math.tointeger(turn.n)
  if not n then return end
  local news
  local function done(why, value)
    if self.closed then return end
    if why and why.code == 'unpushed_commits' then
      local r = type(why.response) == 'table' and why.response or {}
      local count = type(r.commits) == 'table' and #r.commits or 0
      self:edit(count .. ' unpushed commit' .. (count == 1 and '' or 's') .. ' would be dropped: type yes to revert anyway', function(text)
        self.editor = nil
        if text ~= 'yes' then self:note('Not reverted'); return end
        self.pending_revert = { id = row.id, n = n, row = row, force = true }
        news = self:expect(row.id)
        self.client:revert(row.id, n, true, function(e2, v2)
          if self.closed then return end
          if e2 then self:note('Revert refused: ' .. problem_text(e2)) else self:reverted(row, v2, news) end
        end)
      end)
      return
    end
    if why then self:note('Revert refused: ' .. problem_text(why)) else self:reverted(row, value, news) end
  end
  self:ask_confirm('Revert ' .. row.title .. ' to turn ' .. n .. '? Files and conversation after it are dropped', function()
    self.confirm = nil
    self.pending_revert = { id = row.id, n = n, row = row }
    news = self:expect(row.id)
    self.client:revert(row.id, n, false, done)
  end)
end

-- the revert runs as an op on the server (BMUX-237); thread:reverted says
-- when it is done (see UI:event), thread:op_failed when it failed
function UI:reverted(row, value, news)
  local new, op = news(value)
  if new then self:note('Reverting ' .. row.title .. (op and (' (' .. op .. ')') or '') .. '...') end
  self:refresh()
end

function UI:revert_done(id, r)
  local row
  for _, x in ipairs(self.rows) do if x.id == id then row = x end end
  self:note('Reverted ' .. (row and row.title or id) .. ' to turn ' .. tostring(r.turn) .. ' (' .. tostring(r.messages or 0)
    .. ' messages kept; previous state at ' .. tostring(r.safety_ref or '?') .. ')')
  local t = self.turns[id]; if t then t.follow = true end
  if self.pane == 'turns' and self.selected_id == id then self:load_turns(id) elseif t then t.stale = true end
  if self.diffs[id] then self.diffs[id].stale = true end
end

function UI:remove(row)
  self:ask_confirm('Remove thread ' .. row.title .. ' (worktree removed, branch kept)?', function()
    self.confirm = nil
    local function done(why)
      if self.closed then return end
      self:note(why and ('Remove refused: ' .. problem_text(why)) or ('Removed ' .. row.title .. ' (saved at refs/boggart/' .. row.id .. '/final)')); self:refresh()
    end
    -- Each refusal that a person can override (dirty, then unpushed) gets its
    -- own prompt; the overrides granted so far are carried into the next try,
    -- so a thread that is both dirty and unpushed can still be removed here.
    local function attempt(discard, force)
      self.client:remove(row.id, discard, function(why)
        if self.closed then return end
        local code = why and why.code
        if (code == 'dirty' and not discard) or (code == 'unpushed' and not force) then
          local what = code == 'dirty' and 'Uncommitted changes' or 'Commits on no remote'
          self:edit(what .. ' in ' .. row.title .. ': type yes to remove anyway (kept at refs/boggart/'
            .. row.id .. '/final)', function(text)
            self.editor = nil
            if text ~= 'yes' then self:note('Kept ' .. row.title); return end
            if code == 'dirty' then attempt(true, force) else attempt(discard, true) end
          end)
          return
        end
        done(why)
      end, force)
    end
    attempt(false, false)
  end)
end

function UI:cleanup(row)
  self:ask_confirm('Clean up ' .. row.title .. ' if it has landed (worktree and branch removed)?', function()
    self.confirm = nil
    local done = accepted(self, 'Clean up', row.id)
    self.client:cleanup(row.id, function(why, value)
      if self.closed then return end
      -- the serve stays bound to the thread its last turn ran in; leaving it
      -- for the cleanup takes a yes of its own
      if why and why.code == 'bound' then
        self:edit(row.title .. ' is the thread the server is in: type yes to clean it up anyway', function(text)
          self.editor = nil
          if text ~= 'yes' then self:note('Kept ' .. row.title); return end
          self.client:cleanup(row.id, done, true)
        end)
        return
      end
      done(why, value)
    end)
  end)
end

-- ---- the PR after it is opened (BMUX-46, BMUX-199, BMUX-201) ----
function UI:pr_refresh(row) self.client:pr_refresh(row.id, accepted(self, 'PR status', row.id)) end

function UI:pr_fix(row)
  self:ask_confirm('Send the failing checks of PR #' .. tostring(row.pr.number) .. ' to the agent?', function()
    self.confirm = nil
    self.client:pr_fix(row.id, accepted(self, 'Send failing checks', row.id))
  end)
end

function UI:pr_watch(row)
  local on = not row.watch
  self.client:pr_watch(row.id, on, function(why)
    if self.closed then return end
    if why then self:note('Watch refused: ' .. problem_text(why))
    else self:note(on and 'Watching PR #' .. tostring(row.pr.number) .. ': a failing check goes to the agent'
      or 'Stopped watching PR #' .. tostring(row.pr.number)) end
    self:refresh()
  end)
end

-- merge(row): squash by default; a refusal (failing checks, head moved) is
-- shown, and merging past failing or pending checks takes a typed yes.
function UI:merge(row)
  local c = row.pr.checks
  local warn = c and (c.failed > 0 and (c.failed .. ' check(s) failing') or c.pending > 0 and (c.pending .. ' check(s) pending')) or nil
  local function go(force)
    self.client:merge(row.id, { method = 'squash', force = force or nil }, accepted(self, 'Merge', row.id))
  end
  if warn then
    self:edit('Merge PR #' .. tostring(row.pr.number) .. ' with ' .. warn .. '? Type yes to merge anyway', function(text)
      self.editor = nil
      if text == 'yes' then go(true) else self:note('Merge cancelled') end
    end)
    return
  end
  self:ask_confirm('Squash-merge PR #' .. tostring(row.pr.number) .. ' into ' .. tostring(row.base or 'its base') .. '?', function()
    self.confirm = nil
    go(false)
  end)
end

function UI:gc()
  self:ask_confirm('Clean up every landed thread and old job worktree?', function()
    self.confirm = nil
    self.client:gc({}, function(why, value)
      if self.closed then return end
      if why then self:note('GC refused: ' .. problem_text(why)); return end
      local op = type(value) == 'table' and type(value.op) == 'table' and value.op.id
      self:note('GC started' .. (op and (' (' .. op .. ')') or ''))
      self.gc_op = op
    end)
  end)
end

-- ---- review depth (BMUX-160, BMUX-211) -------------------------------------------
-- The diff panel's cursor is its top line (ctrl-e / ctrl-y move it a line,
-- { and } a hunk, [ and ] a file, J and K a page).
function UI:diff_cursor(row)
  local d = self.diffs[row.id]
  if not d or not d.lines then return nil, 'Load the diff first (d)' end
  local i = (self.scroll[row.id .. ':diff'] or 0) + 1
  local at = View.line_at(d.lines, i)
  if not at then return nil, 'Move the top line onto a file or a hunk ({ } [ ] ctrl-e ctrl-y)' end
  -- which hunk was on the screen: the agent may edit before the yes (BMUX-298)
  at.expect = at.hunk and View.hunk_expect(d.lines, i) or nil
  return at
end

-- C: a pending review comment on the cursor's line
function UI:comment(row)
  local at, why = self:diff_cursor(row)
  if not at then self:note(why); return end
  if not at.line then self:note('Move the top line onto a diff line to comment on it (ctrl-e, ctrl-y)'); return end
  if self.dmode ~= 'branch' and self.dmode ~= nil then
    self:note('Comments anchor to the branch diff: press m until it shows the branch diff'); return
  end
  local where = at.path .. ':' .. at.line .. (at.side == 'old' and ' (old)' or '')
  self:edit('Comment on ' .. where, function(text)
    self.editor = nil
    if not text:find('%S') then self:note('No comment added'); return end
    self.client:comment(row.id, { path = at.path, line = at.line, side = at.side, text = text }, function(e2, v)
      if self.closed then return end
      if e2 then self:note('Comment refused: ' .. problem_text(e2)); return end
      local n = type(v) == 'table' and v.pending or '?'
      self:note('Comment on ' .. where .. ' added (' .. tostring(n) .. ' pending; S sends them)')
    end)
  end)
end

-- S: send every pending comment to the agent as one turn
function UI:send_comments(row)
  self.client:send_comments(row.id, nil, function(why, v)
    if self.closed then return end
    if why then self:note('Send refused: ' .. problem_text(why)); return end
    self:note('Sent ' .. tostring(type(v) == 'table' and v.sent or '?') .. ' comment(s) to ' .. row.title)
    self:refresh()
  end)
end

-- D: discard the cursor's hunk, or its whole file, back to the base
function UI:discard(row)
  local at, why = self:diff_cursor(row)
  if not at then self:note(why); return end
  if self.dmode ~= 'branch' and self.dmode ~= nil then
    self:note('Discard works on the branch diff: press m until it shows the branch diff'); return
  end
  local body, what
  if at.hunk and at.hunk > 0 then
    body, what = { hunks = { { path = at.path, hunk = at.hunk, expect = at.expect } } }, 'hunk ' .. at.hunk .. ' of ' .. at.path
  else
    body, what = { paths = { at.path } }, at.path
  end
  self:ask_confirm('Discard ' .. what .. ' back to the base? (a pre-reject ref keeps it)', function()
    self.confirm = nil
    self.client:reject(row.id, body, accepted(self, 'Discard', row.id))
  end)
end

-- s on a thread row: its terminal pane (BMUX-203). An open terminal of the
-- thread is focused (or shown, if no pane has it); otherwise the server opens
-- one in the thread's worktree. The thread home closes so the pane is seen.
function UI:terminal(row)
  local app = self.app
  if not app.show_terminal then self:note('Terminal panes need the bmux layout'); return end
  local function show(rec)
    self.mode = nil
    app:show_terminal(rec, function(why)
      if why then app.message = 'Terminal ' .. rec.id .. ': ' .. problem_text(why) end
      app.dirty = true
    end)
  end
  local list = row.terminals or {}
  if #list > 0 then show(list[#list]); return end
  if not self.client then return end
  self:note('Opening a terminal in ' .. row.title .. '...')
  self.client:terminal(row.id, function(why, value)
    if self.closed then return end
    if why then self:note('Terminal refused: ' .. problem_text(why)); return end
    local t = type(value) == 'table' and value.terminal or nil
    local rec = t and View.terminals_of({ t })[1]
    if not rec then self:note('Terminal: the server answered without a terminal'); return end
    self:refresh()
    show(rec)
  end)
end

function UI:actions(row)
  local out = { { key = 'n', text = 'New thread', run = function() self:new_thread() end },
    { key = 'R', text = 'Refresh', run = function()
      if self.client then self.client:close() end
      self.client = nil; self.logs = {}; self.diffs = {}; self.asks = {}; self:start()
    end },
    { key = 'G', text = 'GC', run = function() self:gc() end } }
  out[#out + 1] = { key = 'I', text = 'Inbox', run = function() self:open_inbox() end }
  out[#out + 1] = { key = 'A', text = 'Tool rules', run = function() self:open_rules() end }
  out[#out + 1] = { key = 'T', text = 'From ticket', run = function() self:ticket_picker() end }
  if not row then return out end
  local function add(key, text, run) out[#out + 1] = { key = key, text = text, run = run } end
  add('p', 'Prompt', function() self:prompt(row) end)
  if row.turn or (row.queued or 0) > 0 then
    add('Q', 'Queue' .. ((row.queued or 0) > 0 and (' (' .. row.queued .. ')') or ''), function() self:open_queue(row) end)
  end
  if row.turn then add('i', 'Cancel turn', function() self.client:cancel(row.id, accepted(self, 'Cancel', row.id)) end) end
  if row.wait and row.wait.kind == 'interrupted' then
    add('E', 'Resume', function()
      self.client:resume(row.id, function(why, value)
        if self.closed then return end
        if why then self:note('Resume refused: ' .. problem_text(why))
        elseif type(value) == 'table' and value.continued == true then self:note('Continuing the interrupted turn')
        else self:note('Not continued: ' .. View.clean_text(tostring(type(value) == 'table' and value.waiting or 'unknown reason'))) end
        self:refresh()
      end)
    end)
  end
  if row.pending > 0 then
    add('a', 'Approve', function() self:decide(row, 'approve') end)
    add('r', 'Deny', function() self:decide(row, 'deny') end)
  end
  if row.questions and row.questions > 0 then add('?', 'Answer', function() self:answer(row) end) end
  if row.plan == 'proposed' and not row.turn then
    add('y', 'Accept plan', function() self:decide_plan(row, true) end)
    add('N', 'Reject plan', function() self:decide_plan(row, false) end)
  end
  add('s', #(row.terminals or {}) > 0 and 'Terminal' or 'New terminal', function() self:terminal(row) end)
  add('m', 'Mode', function() self:set_mode(row) end)
  add('L', 'Plan', function() self:plan(row) end)
  add('Tab', self.pane == 'turn' and 'Diff' or self.pane == 'diff' and 'Turns' or 'Turn', function() self:next_pane() end)
  if self.pane == 'diff' then
    add('C', 'Comment', function() self:comment(row) end)
    add('D', 'Discard', function() self:discard(row) end)
    add('S', 'Send comments', function() self:send_comments(row) end)
  end
  if self.pane == 'turns' then
    out[2] = { key = 'R', text = 'Revert', run = function() self:revert(row) end }
  end
  if row.repos then add('b', 'Repo: ' .. self:repo_label(row), function() self:cycle_repo(row) end) end
  add('c', 'Commit', function() self:commit(row) end)
  add('P', 'Push', function() self:push(row) end)
  add('o', 'Pull request', function() self:pull_request(row) end)
  if row.pr and row.pr.number then
    add('K', 'Checks', function() self:pr_refresh(row) end)
    if row.pr.state == 'open' then
      add('M', 'Merge', function() self:merge(row) end)
      if row.pr.checks and row.pr.checks.failed > 0 then add('F', 'Send failing checks', function() self:pr_fix(row) end) end
      add('W', row.watch and 'Unwatch PR' or 'Watch PR', function() self:pr_watch(row) end)
    end
  end
  add('x', 'Remove', function() self:remove(row) end)
  add('Y', 'Trace', function() self.app.trace:open('thread ' .. row.id, { thread = row.id }) end)
  -- X, not L: L is Plan (BMUX-195)
  add('X', 'Clean up landed', function() self:cleanup(row) end)
  return out
end

-- a project command (BMUX-53): the server runs it in a terminal in the
-- worktree, but only once a person trusted its exact text (shown here first,
-- whole, and sent back with the yes) and perm allowed it; a 428 asks for this
-- person's confirm
function UI:run_command(row, c, flags)
  flags = flags or {}
  if not self.client then return end
  local name = View.clean_text(c.name)
  self:note('Running ' .. name .. '...')
  self.client:request('POST', '/threads/' .. row.id .. '/commands/run',
    { name = c.name, trust = flags.trust or nil, run = flags.trust and c.run or nil, confirm = flags.confirm or nil }, function(why, value)
    if self.closed then return end
    if why and (why.code == 'untrusted' or why.code == 'changed') then
      -- the text the server would run now, which the listing may predate
      local now = type(why.response) == 'table' and type(why.response.command) == 'table' and why.response.command.run
      local shown = { name = c.name, run = type(now) == 'string' and now or c.run }
      self:ask_confirm((why.code == 'changed' and 'It changed. ' or '') .. 'Trust the repository\'s command ' .. name .. '?', function()
        self:run_command(row, shown, { trust = true, confirm = flags.confirm })
      end, shown.run); return
    end
    if why and why.code == 'confirm_required' then
      self:ask_confirm(View.clean_text(why.message), function()
        self:run_command(row, c, { trust = flags.trust, confirm = true })
      end); return
    end
    if why then self:note(name .. ' refused: ' .. View.clean_text(problem_text(why))); return end
    local t = type(value) == 'table' and value.terminal or nil
    local rec = t and View.terminals_of({ t })[1]
    if not rec then self:note(name .. ': the server answered without a terminal'); return end
    self:refresh()
    self.mode = nil
    self.app:show_terminal(rec, function(e2)
      if e2 then self.app.message = name .. ': ' .. problem_text(e2) end
      self.app.dirty = true
    end)
  end)
end

function UI:palette(row)
  if row and self.client and not self.palette_loading then
    -- the repository's commands join the list once the server named them
    self.palette_loading = true
    self.client:request('GET', '/threads/' .. row.id .. '/commands', nil, function(why, value)
      self.palette_loading = nil
      if self.closed then return end
      local cmds = (not why and type(value) == 'table' and type(value.commands) == 'table') and value.commands or {}
      self:palette_with(row, cmds, why and ('Project commands unavailable: ' .. problem_text(why)) or nil)
    end)
    return
  end
  self:palette_with(row, {})
end

function UI:palette_with(row, cmds, problem)
  local items = {}
  for _, c in ipairs(cmds) do
    if type(c) == 'table' and type(c.name) == 'string' and type(c.run) == 'string' then
      local cmd = c
      items[#items + 1] = { label = 'Run ' .. View.clean_text(c.name) .. ': ' .. View.clean_text(c.run)
        .. (c.trusted and '' or '  (untrusted: asks first)'), run = function() self:run_command(row, cmd) end }
    end
  end
  for _, it in ipairs(self:actions(row)) do
    local item = it
    items[#items + 1] = { label = item.text, key = item.key, run = function() item.run() end }
  end
  local function key(k, label, fn) items[#items + 1] = { label = label, key = k, run = fn } end
  if row then
    key('Enter', 'Open the turn pane', function() self.pane = 'turn'; self.narrow_pane = true end)
    key('d', 'Diff pane', function() self:show_diff(); self:load_diff(row.id) end)
    key('t', 'Turns (checkpoints)', function() self:show_turns(); self:load_turns(row.id) end)
    key('v', 'Tool calls: cycle show all / hide successful / hide tool calls', function() self:cycle_tool_filter() end)
    key(']', 'Select the next tool call', function() self:select_tool(row, 1) end)
    key('[', 'Select the previous tool call', function() self:select_tool(row, -1) end)
    key('e', 'Expand or collapse the selected tool call', function() self:toggle_tool(row) end)
  end
  key('q', 'Close Threads', function() self.mode = nil end)
  self.app:open_palette('Threads actions', items)
  if problem then self:note(problem) end
end

function UI:next_pane()
  if self.pane == 'turn' then self:show_diff()
  elseif self.pane == 'diff' then self:show_turns()
  else self.pane = 'turn' end
end

-- ---- input -------------------------------------------------------------------------------
function UI:scroll_by(row, delta)
  if not row then return end
  local key = row.id .. ':' .. self.pane
  self.scroll[key] = math.max(0, (self.scroll[key] or 0) + delta)
end

function UI:input(e)
  if e.type == 'resize' then return end
  if self.editor then
    if e.type == 'key' and (e.key == 'esc' or e.key == 'ctrl' and e.char == 'c') then self.editor = nil; return end
    if e.type ~= 'key' and e.type ~= 'paste' then return end
    if e.type == 'key' and e.key == 'enter' and not (e.shift or e.alt or e.ctrl) then
      local ed = self.editor; ed.submit(ed.input.line)
      if self.editor == ed then self.editor = nil end
      return
    end
    local box = self.editor.input
    local ed = self.editor
    if e.type == 'paste' and ed.attachments and #(e.text or '') > M.PROMPT_INLINE_MAX then
      -- a large paste is a file on the thread, not composer text (BMUX-219)
      if #e.text > M.ATTACH_MAX then self:note('Paste exceeds ' .. M.ATTACH_MAX .. ' bytes'); return end
      local n = #ed.attachments + 1
      ed.attachments[n] = { name = 'paste-' .. n .. '.txt', content = e.text }
      self:note('Paste attached as paste-' .. n .. '.txt (' .. math.ceil(#e.text / 1024) .. ' KiB)')
      return
    end
    if #(e.text or e.char or '') + #box.line > ed.max then self:note('Input exceeds ' .. ed.max .. ' bytes'); return end
    -- Tab flips a follow-up between queue and steer (BMUX-196)
    if e.key == 'tab' and ed.delivery then
      ed.delivery = ed.delivery == 'queue' and 'steer' or 'queue'; self:dirty(); return
    end
    if e.key == 'tab' or e.key == 'ctrl' and (e.char == 'g' or e.char == 'r') then return end
    if e.type == 'paste' then box:paste(e.text) else box:key(e) end
    return
  end
  if self.inbox_open then return self:inbox_input(e) end
  if self.picker then return self:picker_input(e) end
  if self.queue then return self:queue_input(e) end
  if self.confirm then
    local c = self.confirm
    if c.detail and e.type == 'key' and (e.key == 'down' or e.char == 'j' or e.char == ' ' or e.key == 'pagedown') then
      if not c.seen then c.top = c.top + ((e.key == 'down' or e.char == 'j') and 1 or c.page or 1); self:dirty() end
    elseif c.detail and e.type == 'key' and (e.key == 'up' or e.char == 'k' or e.key == 'pageup') then
      c.top = math.max(1, c.top - (e.key == 'pageup' and c.page or 1)); self:dirty()
    elseif e.type == 'key' and e.char == 'y' and c.detail and not c.seen then
      self:note('Read the whole command first (Space for more)')
    elseif e.type == 'key' and e.char == 'y' then self.confirm.run()
    elseif e.type == 'key' and (e.key == 'esc' or e.char == 'n' or e.char == 'q') then self.confirm = nil; self:note('Cancelled') end
    return
  end
  if self.rules then return self:rules_input(e) end
  if e.type == 'mouse' then
    if e.button & 64 ~= 0 then self:scroll_by(self:selected(), e.button & 1 == 0 and -3 or 3); return end
    if e.button & 3 ~= 0 then return end
    for _, hit in ipairs(self.hits or {}) do
      if e.mx >= hit.x and e.mx < hit.x + hit.w and e.my == hit.y then hit.run(); return end
    end
    return
  end
  if e.type ~= 'key' then return end
  local row = self:selected()
  if e.key == 'esc' or e.char == 'q' then
    if self.narrow and self.narrow_pane then self.narrow_pane = nil else self.mode = nil end
    return
  end
  if e.key == 'up' or e.char == 'k' then self:move(-1); return end
  if e.key == 'down' or e.char == 'j' then self:move(1); return end
  if e.key == 'pageup' or e.char == 'K' then self:scroll_by(row, self.pane == 'diff' and -10 or 10); return end
  if e.key == 'pagedown' or e.char == 'J' then self:scroll_by(row, self.pane == 'diff' and 10 or -10); return end
  if self.pane == 'turns' and row and (e.key == 'enter' or e.char == 'd') then self:open_turn_diff(row); return end
  if e.key == 'enter' then if row then self.pane = 'turn'; self.scroll[row.id .. ':turn'] = nil; self.narrow_pane = true end; return end
  if self.pane == 'diff' and e.char == 'm' then self:cycle_diff_mode(); return end
  if row and row.repos and e.char == 'b' then self:cycle_repo(row); return end
  if self.pane == 'diff' and row and (e.char == '<' or e.char == '>' or e.char == ',' or e.char == '.') then
    self:diff_step(row, (e.char == '>' or e.char == '.') and 1 or -1); return
  end
  if e.key == 'tab' then self:next_pane(); return end
  -- every Threads action by name (BMUX-53)
  if e.char == ':' and self.app.open_palette then self:palette(row); return end
  if self.pane == 'turn' and e.char == 'v' then self:cycle_tool_filter(); return end
  if self.pane == 'turn' and row and (e.char == '[' or e.char == ']') then self:select_tool(row, e.char == ']' and 1 or -1); return end
  if self.pane == 'turn' and row and e.char == 'e' then self:toggle_tool(row); return end
  if e.char == 't' then self:show_turns(); if row then self:load_turns(row.id) end; return end
  if self.pane == 'turns' and row and (e.char == '[' or e.char == ']') then self:move_turn(row, e.char == ']' and 1 or -1); return end
  if e.char == 'd' then self:show_diff(); if row then self:load_diff(row.id) end; return end
  if self.pane == 'diff' and row and (e.char == '[' or e.char == ']') then
    local d = self.diffs[row.id]; local starts = d and d.index and d.index.files or {}
    local cur = (self.scroll[row.id .. ':diff'] or 0) + 1; local target
    if e.char == ']' then for _, s in ipairs(starts) do if s > cur then target = s; break end end
    else for i = #starts, 1, -1 do if starts[i] < cur then target = starts[i]; break end end end
    if target then self.scroll[row.id .. ':diff'] = target - 1 end
    return
  end
  if self.pane == 'diff' and row and e.key == 'ctrl' and (e.char == 'e' or e.char == 'y') then
    self:scroll_by(row, e.char == 'e' and 1 or -1); return
  end
  if self.pane == 'diff' and row and (e.char == '{' or e.char == '}') then
    local d = self.diffs[row.id]; local lines = d and d.lines or {}
    local cur = (self.scroll[row.id .. ':diff'] or 0) + 1
    local step = e.char == '}' and 1 or -1
    local k = cur + step
    while lines[k] and lines[k].kind ~= 'hunk' do k = k + step end
    if lines[k] then self.scroll[row.id .. ':diff'] = k - 1 end
    return
  end
  if self.pane ~= 'diff' and e.char == '/' then self:set_filter(); return end
  if self.pane == 'diff' and row and e.char == '/' then
    self:edit('Find in diff', function(text)
      self.editor = nil
      local d = self.diffs[row.id]
      local at = d and d.lines and View.find(d.lines, text, (self.scroll[row.id .. ':diff'] or 0) + 1)
      self.find = text
      if at then
        local path, hunk, hat = View.hunk_at(d.lines, at)
        -- the hunk's header on top when the match is near it, so the match
        -- is read in its hunk
        self.scroll[row.id .. ':diff'] = ((hat and at - hat <= 8) and hat or at) - 1
        self:note('Found in ' .. (path or 'the file list') .. (hunk and ('  ' .. hunk) or '') .. '  (/ Enter: next)')
      else self:note('Not found: ' .. text) end
    end, self.find)
    return
  end
  for _, item in ipairs(self:actions(row)) do
    if item.key == (e.key == 'tab' and 'Tab' or e.char) then item.run(); return end
  end
end

-- ---- drawing --------------------------------------------------------------------------
function UI:draw_editor(tc, w, h)
  local title = self.editor.title
  if self.editor.delivery then
    title = title .. '  [' .. (self.editor.delivery == 'steer' and 'steer: into the running turn' or 'queue: after this turn')
      .. ' | Tab switches]'
  end
  for _, a in ipairs(self.editor.attachments or {}) do
    title = title .. '  [' .. a.name .. ' ' .. math.ceil(#a.content / 1024) .. ' KiB]'
  end
  label(tc, 0, 1, title, w, nil, nil, { bold = true })
  local lines, cy, cx = self.editor.input:visual(w)
  local from = math.max(1, cy - (h - 5)); local y = 2
  for i = from, math.min(#lines, from + h - 5) do
    local text = {}; for _, run in ipairs(lines[i]) do text[#text + 1] = run.text end
    local body = table.concat(text); label(tc, 0, y, body, w)
    if i == cy and cx < w then
      local tail = body:sub(#sys.cell_take(body, cx) + 1)
      local cluster = tail:sub(1, require('grapheme').next(tail, 1) - 1)
      tc.puts(cx, y, cluster ~= '' and cluster or ' ', nil, nil, { reverse = true })
    end
    y = y + 1
  end
  if h > 4 then label(tc, 0, h - 2, 'Enter submits | Escape cancels', w, COLORS.meta) end
end

-- per thread: which tool call is selected and which are expanded (BMUX-223)
function UI:tool_view(id)
  self.tool_views = self.tool_views or {}
  local tv = self.tool_views[id]
  if not tv then tv = { expanded = {} }; self.tool_views[id] = tv end
  return tv
end
function UI:cycle_tool_filter()
  local cur = self.tool_filter or 'all'
  for i, f in ipairs(View.TOOL_FILTERS) do
    if f == cur then self.tool_filter = View.TOOL_FILTERS[i % #View.TOOL_FILTERS + 1]; break end
  end
  self:note('Tool calls: ' .. View.TOOL_FILTER_TEXT[self.tool_filter])
end
-- [ and ] select the previous or next tool call in the turn pane and bring it
-- into view; e expands or collapses the selected one
function UI:select_tool(row, step)
  local lines = self:pane_lines(row)
  local keys = View.tool_keys(lines)
  if #keys == 0 then self:note('No tool calls shown'); return end
  local tv = self:tool_view(row.id)
  local at
  for i, k in ipairs(keys) do if k.key == tv.selected then at = i end end
  if not at then at = step > 0 and 1 or #keys else at = math.max(1, math.min(#keys, at + step)) end
  tv.selected = keys[at].key
  -- the turn pane counts its scroll back from the end
  local height = math.max(1, (self.pane_height or 10))
  local line = keys[at].line
  local back = #lines - line - math.floor(height / 2)
  self.scroll[row.id .. ':turn'] = math.max(0, back)
end
function UI:toggle_tool(row)
  local tv = self:tool_view(row.id)
  if not tv.selected then self:select_tool(row, -1) end
  if not tv.selected then return end
  tv.expanded[tv.selected] = not tv.expanded[tv.selected] or nil
end

function UI:pane_lines(row)
  if not row then return {} end
  if self.pane == 'diff' then
    local d = self.diffs[row.id]
    if not d or not d.lines then return { { text = d and d.loading and 'Loading diff...' or 'Press d to load the diff', kind = 'note' } } end
    return d.lines
  end
  if self.pane == 'turns' then
    local t = self.turns[row.id]
    if not t or not t.list then
      return { { text = t and t.error and ('Turns unavailable: ' .. t.error) or (t and t.loading and 'Loading turns...' or 'Press t to load the turns'), kind = t and t.error and 'error' or 'note' } }
    end
    return View.turn_list_lines(t.list, t.cursor)
  end
  local log = self.logs[row.id]
  -- the tool-call filter and the expanded calls (BMUX-223)
  local tv = self:tool_view(row.id)
  local opts = { filter = self.tool_filter or 'all', expanded = tv.expanded, selected = tv.selected }
  local lines = View.turn_lines(log, opts)
  local hs = self.histories[row.id]
  if not hs and not saw_turn(log) then self:load_history(row.id); hs = self.histories[row.id] end
  if hs then
    if hs.loading then
      if #lines == 0 then return { { text = 'Loading transcript...', kind = 'note' } } end
    else
      -- cut what the live log shows too (BMUX-238 (4)); computed again when
      -- the log changes, since a turn_start may arrive after the history did.
      -- A full log drops its oldest event for each new one: its length stays
      -- and its last event tells, and a cut already made stays when the start
      -- it was made for has been dropped.
      local newest = log and log[#log]
      if hs.lines_for ~= newest or not hs.lines then
        local h, trimmed = View.history_trim(hs.history, log)
        if not (hs.trimmed and not trimmed and #log >= M.LOG_MAX) then
          hs.view_h, hs.view_turns, hs.trimmed = h, not trimmed and hs.turns or nil, trimmed
          hs.lines = View.history_lines(hs.view_h, hs.view_turns)
        end
        hs.lines_for = newest
      end
    end
    if hs and not hs.loading and hs.lines and #hs.lines > 0 then
      local all = {}
      for _, l in ipairs(View.history_lines(hs.view_h or hs.history, hs.view_h and hs.view_turns or hs.turns, opts)) do all[#all + 1] = l end
      for _, l in ipairs(lines) do all[#all + 1] = l end
      lines = all
    end
  end
  if #lines == 0 then lines = { { text = 'No turn yet. Press p to prompt this thread.', kind = 'note' } } end
  return lines
end

-- the text a confirm is about, wrapped and never cut: a multi-line command
-- keeps its lines, so no part of it can hide past the edge
function UI:draw_detail(tc, w, h)
  local c = self.confirm
  local lines = {}
  for line in (c.detail .. '\n'):gmatch('([^\n]*)\n') do
    local rest, lead = View.clean_text(line), '| '
    repeat
      local part = sys.cell_take(rest, math.max(2, w - 2))
      if part == '' then part = rest end
      lines[#lines + 1] = lead .. part; rest = rest:sub(#part + 1); lead = '  '
    until rest == ''
  end
  local page = math.max(1, h - 3)
  c.page = page
  c.top = math.max(1, math.min(c.top, #lines - page + 1))
  local last = math.min(#lines, c.top + page - 1)
  label(tc, 0, 1, 'The command (' .. #lines .. ' line' .. (#lines == 1 and '' or 's') .. ')'
    .. (last < #lines and ', Space for more' or ''), w, COLORS.meta)
  for i = c.top, last do label(tc, 0, 2 + i - c.top, lines[i], w) end
  if last == #lines then c.seen = true end
end

function UI:draw(tc, w, h)
  self.hits = {}; tc.clear()
  if w < 1 or h < 1 then return end
  local status = self.client and (self.feed_status or self.client.status) or 'connecting'
  label(tc, 0, 0, ' Bmux | Threads | ' .. status .. ' | ' .. #self.rows .. ' thread' .. (#self.rows == 1 and '' or 's')
    .. (self.filter and (' | /' .. self.filter) or ''), w, '93ddfa', nil, { bold = true })
  if h < 5 then label(tc, 0, h - 1, 'Escape closes', w); return end
  local row = self:selected()
  label(tc, 0, h - 1, self.confirm and self.confirm.text or self.message
    or (self.pane == 'turns' and '[ ] pick a turn | Enter/d its diff | R revert to it | Tab turn | j/k thread | q close'
    or self.pane == 'diff' and 'm mode (' .. self.dmode .. ') | < > step turn/commit | [ ] file | / find | Tab turns | j/k thread | q close'
    or ('j/k select | / filter | Enter turn | v tools: ' .. View.TOOL_FILTER_TEXT[self.tool_filter or 'all'] .. ' | [ ] tool | e expand | Tab diff | t turns | p prompt | L plan | m mode | a/r approve/deny | ? answer | I inbox | A tool rules | c commit | P push | o PR | X clean up | n new | q close')), w, COLORS.ask)
  if self.editor then self:draw_editor(tc, w, h); return end
  if self.confirm and self.confirm.detail then self:draw_detail(tc, w, h); return end
  if self.inbox_open then tc.clear(); self:draw_inbox(tc, w, h); return end
  if self.picker then tc.clear(); self:draw_picker(tc, w, h); return end
  if self.queue then tc.clear(); self:draw_queue(tc, w, h); return end
  if self.rules then tc.clear(); self:draw_rules(tc, w, h); return end
  -- actions line
  local x, ay = 0, h - 2
  for _, item in ipairs(self:actions(row)) do
    local text = item.key .. ' ' .. item.text .. '  '; local width = sys.cell_width(text)
    if x + width > w then break end
    label(tc, x, ay, text, width, '93ddfa'); self.hits[#self.hits + 1] = { x = x, y = ay, w = width, run = item.run }
    x = x + width
  end
  local body_top, body_bottom = 1, h - 3
  -- the approval bar
  if row and row.pending > 0 then
    local ask = self.asks[row.id] and self.asks[row.id][1]
    local text = '! ' .. row.pending .. ' approval' .. (row.pending == 1 and '' or 's') .. ': '
      .. (ask and (tostring(ask.tool or '?') .. ' ' .. tostring(ask.summary or '')) or 'loading...') .. '  a approve  r deny'
    label(tc, 0, body_bottom, string.rep(' ', w), w, nil, '3b2a14')
    label(tc, 0, body_bottom, text, w, COLORS.ask, '3b2a14', { bold = true })
    body_bottom = body_bottom - 1
  end
  -- the question bar (BMUX-197)
  if row and row.questions and row.questions > 0 then
    local text = '? ' .. row.questions .. ' question' .. (row.questions == 1 and '' or 's') .. ' from the agent  ? answer'
    label(tc, 0, body_bottom, string.rep(' ', w), w, nil, '14283b')
    label(tc, 0, body_bottom, text, w, COLORS.prompt, '14283b', { bold = true })
    body_bottom = body_bottom - 1
  end
  -- narrow: the list alone, or (after Enter) the pane alone
  local narrow = w < 60; self.narrow = narrow
  local sw = narrow and (self.narrow_pane and 0 or w) or math.max(22, math.min(44, math.floor(w * 0.34)))
  if sw > 0 then
    local per = 2; local capacity = math.max(1, math.floor((body_bottom - body_top + 1) / per))
    local first = math.max(1, (self.index or 1) - capacity + 1)
    if #self.rows == 0 then label(tc, 0, body_top, self.filter and 'No thread matches the filter (/ changes it).' or 'No threads. n opens one.', sw, COLORS.meta) end
    for i = first, math.min(#self.rows, first + capacity - 1) do
      local r = self.rows[i]; local y = body_top + (i - first) * per; local sel = r == row
      local text = (sel and '>' or ' ') .. View.row_text(r, sw - 2)
      label(tc, 0, y, text, sw - 1, sel and '93ddfa' or 'e1e1e6', sel and '1c2b36' or nil, sel and { bold = true } or nil)
      if y + 1 <= body_bottom then label(tc, 0, y + 1, View.detail_text(r, sw - 1), sw - 1, COLORS.meta) end
      local index = i
      self.hits[#self.hits + 1] = { x = 0, y = y, w = sw, run = function() self.index = index; self.selected_id = self.rows[index].id end }
    end
    if narrow then return end
    for y = body_top, body_bottom do label(tc, sw - 1, y, '|', 1, '3a3a44') end
  end
  -- the pane
  local px, pw = sw, w - sw
  if sw == 0 then px, pw = -1, w + 1 end
  if not row then label(tc, px + 1, body_top, 'Select or open a thread.', pw - 1, COLORS.meta); return end
  local tabs = (self.pane == 'turn' and '[turn]  diff   turns' or self.pane == 'diff' and (' turn  [diff:' .. self.dmode .. (row and row.repos and (' @' .. self:repo_label(row)) or '') .. ']  turns')
    or ' turn   diff  [turns]') .. '   ' .. row.title .. '  ' .. row.branch
  label(tc, px + 1, body_top, tabs, pw - 1, '93ddfa', nil, { bold = true })
  local lines = self:pane_lines(row)
  local top, height = body_top + 1, body_bottom - body_top
  self.pane_height = height
  local key = row.id .. ':' .. self.pane
  local first
  if self.pane == 'turn' then
    -- the turn pane follows the tail; scroll counts lines back from the end
    local back = math.min(self.scroll[key] or 0, math.max(0, #lines - height))
    self.scroll[key] = back
    first = math.max(1, #lines - height + 1 - back)
  else
    local off = math.min(self.scroll[key] or 0, math.max(0, #lines - 1))
    self.scroll[key] = off
    first = off + 1
    -- the turn list keeps its cursor on screen (line 1 is the header)
    local t = self.pane == 'turns' and self.turns[row.id]
    if t and t.list and t.cursor and height > 0 then
      local at = t.cursor + 1
      if at < first then first = at elseif at > first + height - 1 then first = at - height + 1 end
      self.scroll[key] = first - 1
    end
  end
  for i = first, math.min(#lines, first + height - 1) do
    local l = lines[i]
    -- in the diff panel the top line is the cursor: C comments on it, D
    -- discards its hunk or file (BMUX-211, BMUX-160)
    local cursor = self.pane == 'diff' and i == first and self.diffs[row.id] and self.diffs[row.id].lines == lines
    label(tc, px + 1, top + i - first, l.text, pw - 1, COLORS[l.kind] or COLORS.text, nil, cursor and { reverse = true } or nil)
  end
end

function UI:close()
  if self.closed then return end
  self.closed = true
  if self.client then self.client:close() end
end

return M
