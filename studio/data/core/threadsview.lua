-- threadsview.lua -- the serve's threads in Studio: list, review, timeline.
--
--   BSTUD-81  New thread (POST /threads), the thread list, Remove that asks
--             before it discards uncommitted work (DELETE ?discard=1)
--   BSTUD-82  Review reads the thread's git diff on the server (GET
--             /threads/:id/diff: any agent, its own worktree, untracked files
--             included) with Commit (a plan dialog first), Push, Open PR
--   BSTUD-85  Timeline: the thread's per-turn checkpoints, the diff of a turn,
--             Restore to a turn (POST /threads/:id/revert)
--   BMUX-160  Discard the file or hunk under the cursor (POST .../reject)
--   BMUX-211  Comment on the cursor's line, send the comments to the agent
--   BMUX-167  Start a thread from a tracker ticket (GET /tracker/tasks)
--   BMUX-206  Child threads listed under their parent (GET /threads?children=1)
--             and Cancel, which stops the turn and its running children
--   BMUX-196  Prompt a thread; while its turn runs, Queue a follow-up for the
--             next turn or Steer it into the running one; the Queue tab
--             lists what waits, with Send now / Edit / Remove
--   BMUX-206  The Asks tab: the thread's parked approvals and its child
--             threads' (GET /approvals), each labelled with whose it is,
--             answered with Allow or Deny (POST /approvals/:id). "Always" is
--             not offered here: it widens a tool for the whole serve, which
--             the cTUI guards with a second keypress
--   BSTUD-97  Most-recently-used switching: Cmd/Ctrl+1..9 in this view go to
--             the Nth most recently focused thread (1 is the one shown, so
--             Cmd+2 flips between the last two); each row shows its number
--   BSTUD-100 Pop out: the selected thread in its own OS window
--             (core/popout.lua), the same view pinned to that one thread with
--             no list. The main view shows that the thread is out there;
--             closing the window (or Bring back) returns it to the main view
--
-- Every call goes to the serve routes the bmux cTUI uses
-- (lua/bmux/threadclient.lua) and every line is shaped by
-- lua/bmux/threadview.lua, so the two surfaces show the same thing. Nothing
-- runs git here and nothing blocks a frame: requests are answered by
-- callbacks, rows follow the serve's thread event feed (core/threadstore.lua),
-- and an op is followed by polling it until a deadline. Text from
-- the server (titles, paths, diff lines, errors) is stripped of control bytes
-- before it is drawn. Anything that throws work away asks first.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local widgets = require "core.widgets"
local store = require "core.threadstore"
local TV = require "bmux.threadview"

local ThreadsView = View:extend()

ThreadsView.OP_DEADLINE = 120   -- seconds an op is followed before giving up
ThreadsView.MAX_DIFF = 262144

-- ThreadsView(pinned_id): the view a pop-out window holds (BSTUD-100). It shows
-- only that thread and never selects another.
function ThreadsView:new(pinned)
  ThreadsView.super.new(self)
  self.pinned = pinned
  self.scrollable = true
  self.hits = {}
  self.tab = "review"
  self.diffs = {}      -- [id] = {lines, index, data, loading, error, key}
  self.turns = {}      -- [id] = {list, loading, error}
  self.diff_at = {}     -- [id] = diff line index
  self.turn_pick = {}  -- [id] = turn n shown in the timeline diff
  self.queues = {}     -- [id] = {items, loading, error, stamp} (BMUX-196)
  self.asks = {}       -- [id] = {items, loading, error, stamp} (BMUX-206)
  self.ops = {}
  -- the shown queue and asks follow the event feed too (BSTUD-86)
  store.listen(self, function(e) self:on_thread_event(e) end)
  store.refresh()
  if pinned then self.selected_id = pinned; self:load_tab(pinned) end
end

function ThreadsView:get_name()
  if not self.pinned then return "Threads" end
  local row = store.find(self.pinned)
  return "Thread: " .. (row and store.clean(row.title) or self.pinned) .. " - boggart"
end

function ThreadsView:note(text, bad)
  self.message = { text = store.clean(text), bad = bad }
  core.redraw = true
end

function ThreadsView:selected() return self.selected_id and store.find(self.selected_id) end

function ThreadsView:load_tab(id)
  if self.tab == "timeline" then self:load_turns(id)
  elseif self.tab == "queue" then self:load_queue(id)
  elseif self.tab == "asks" then self:load_asks(id)
  else self:load_diff(id) end
end

function ThreadsView:select(id)
  if self.pinned and id ~= self.pinned then return end
  self.selected_id = id
  store.touch(id)
  self.confirm = nil
  if id then self:load_tab(id) end
  core.redraw = true
end

function ThreadsView:set_tab(tab)
  self.tab = tab
  local row = self:selected()
  if row then self:load_tab(row.id) end
  core.redraw = true
end

-- A thread event re-reads what the shown tab holds: the queue drains as
-- turns end, asks come and go with the turns (a child thread's included, so
-- any approval event counts, whoever's it is).
function ThreadsView:on_thread_event(e)
  local id = self.selected_id
  if not id or type(e) ~= "table" then return end
  local name = tostring(e.event or "")
  if self.tab == "queue" and e.thread_id == id and name:find("^thread:") then
    local q = self.queues[id]
    if q and not q.loading then self:load_queue(id) end
  elseif self.tab == "asks" and (name:find("^permission:") or name:find("^approval:")
      or name:find("^thread:approval") or name:find("^question:")) then
    local a = self.asks[id]
    if a and not a.loading then self:load_asks(id) end
  end
end

function ThreadsView:update()
  store.tick()
  if not self.pinned and self.selected_id == nil and store.rows[1] then self:select(store.rows[1].id) end
  -- without a live feed nothing says when they change: re-read the shown
  -- queue and asks every POLL seconds instead
  if store.feed ~= "live" and self.tab == "queue" and self.selected_id then
    local q = self.queues[self.selected_id]
    if q and not q.loading and system.get_time() - (q.stamp or 0) > store.POLL then self:load_queue(self.selected_id) end
  end
  if store.feed ~= "live" and self.tab == "asks" and self.selected_id then
    local a = self.asks[self.selected_id]
    if a and not a.loading and system.get_time() - (a.stamp or 0) > store.POLL then self:load_asks(self.selected_id) end
  end
  ThreadsView.super.update(self)
end

-- ---- reads --------------------------------------------------------------------
-- the branch diff (the review) or, on the timeline, one turn's change
function ThreadsView:load_diff(id, after)
  local c = store.client(); if not c then return end
  local d = self.diffs[id] or {}; self.diffs[id] = d
  if d.loading then d.again = true; return end
  d.loading = true
  local function done(why, value)
    d.loading = false
    if why then d.error = store.problem(why)
    else
      local was = d.lines
      d.error, d.data = nil, value
      d.lines, d.index = TV.diff_lines(value)
      self.diff_at[id] = ThreadsView.reanchor(was, d.lines, self.diff_at[id])
    end
    if d.again then d.again = false; return self:load_diff(id, after) end
    if after then after(why, value) end
    core.redraw = true
  end
  c:diff(id, done, ThreadsView.MAX_DIFF, "branch")
end

-- The cursor is an index into the diff's lines, and a reload (a discard, a
-- turn's edits) shifts them: the same index can name another hunk, and the
-- next Discard would act on what the person never pointed at. Keep it only
-- where the same file, hunk or line is still in the new diff; otherwise drop
-- it, so an action asks for a fresh click rather than guessing.
function ThreadsView.reanchor(was, now, i)
  if not i or not was or not now then return nil end
  local old = TV.line_at(was, i)
  if not old then return nil end
  local text = was[i].text
  for k, l in ipairs(now) do
    if l.text == text and l.kind == was[i].kind then
      local at = TV.line_at(now, k)
      if at and at.path == old.path and at.kind == old.kind and at.side == old.side and at.line == old.line then
        return k
      end
    end
  end
  return nil
end

function ThreadsView:load_turns(id, after)
  local c = store.client(); if not c then return end
  local t = self.turns[id] or {}; self.turns[id] = t
  t.loading = true
  c:turns(id, function(why, value)
    t.loading = false
    if why then t.error = store.problem(why); t.list = nil
    else
      t.error = nil
      t.list = type(value) == "table" and type(value.turns) == "table" and value.turns or {}
    end
    if after then after(why) end
    core.redraw = true
  end)
end

-- the timeline's entries: one per turn that ran (turn 0 is the start)
function ThreadsView:timeline(id)
  local t = self.turns[id]
  local out = {}
  for _, turn in ipairs(t and t.list or {}) do
    local n = math.tointeger(tonumber(turn.n))
    if n and n >= 1 then
      out[#out + 1] = { n = n, sha = store.clean(turn.sha or "?"):sub(1, 12),
        messages = math.tointeger(tonumber(turn.messages) or 0) or 0 }
    end
  end
  return out
end

-- the diff of turn n: checkpoint turn-(n-1) .. turn-n
function ThreadsView:turn_diff(id, n, after)
  local c = store.client(); if not c then return end
  self.turn_pick[id] = n
  local d = { loading = true }
  self.turn_view = { id = id, n = n, d = d }
  c:turn_diff(id, n, function(why, value)
    d.loading = false
    if why then d.error = store.problem(why) else d.data = value; d.lines = TV.diff_lines(value) end
    if after then after(why, value) end
    core.redraw = true
  end, ThreadsView.MAX_DIFF)
end

-- ---- ops --------------------------------------------------------------------
-- A 202 {op} is followed until it is done or the deadline passes; every
-- wait has a deadline.
function ThreadsView:follow(id, value, what, after)
  local op = type(value) == "table" and type(value.op) == "table" and value.op.id
  if not op then
    self:note(what .. " done"); store.refresh(); if after then after(nil, value) end; return
  end
  self.ops[op] = { id = id, what = what, state = "running" }
  self:note(what .. " started (" .. store.clean(op) .. ")")
  local deadline = system.get_time() + ThreadsView.OP_DEADLINE
  core.add_thread(function()
    local rec = self.ops[op]
    while rec.state == "running" do
      if system.get_time() > deadline then
        rec.state = "timeout"
        self:note(what .. " still running after " .. ThreadsView.OP_DEADLINE .. " s; see the thread", true)
        return
      end
      local c = store.client()
      if not c then rec.state = "lost"; return end
      local answered = false
      c:op(id, op, function(why, v)
        answered = true
        local o = type(v) == "table" and type(v.op) == "table" and v.op or nil
        if why then rec.state, rec.error = "failed", store.problem(why)
        elseif o and o.state ~= "running" then
          rec.state, rec.error, rec.result = tostring(o.state), o.error, o.result
          rec.code = type(o.code) == "string" and o.code or nil
        end
      end)
      local wait_until = system.get_time() + 15
      while not answered and system.get_time() < wait_until do coroutine.yield(0.05) end
      if rec.state == "running" then coroutine.yield(0.2) end
    end
    if rec.state == "done" then self:note(what .. " done")
    else self:note(what .. " " .. rec.state .. (rec.error and (": " .. store.clean(rec.error)) or ""), true) end
    store.refresh()
    if self.diffs[id] then self:load_diff(id) end
    if self.turns[id] then self:load_turns(id) end
    if after then after(rec.state ~= "done" and rec or nil, rec) end
  end)
end

local function accepted(self, id, what, after)
  return function(why, value)
    if why then self:note(what .. " refused: " .. store.problem(why), true); if after then after(why) end; return end
    self:follow(id, value, what, after)
  end
end

-- ---- confirmations and text -------------------------------------------------
-- ask(text, yes, no?): a bar with Yes / No; nothing runs until Yes.
function ThreadsView:ask(text, yes, no)
  self.confirm = { text = store.clean(text), yes = yes, no = no }
  core.set_active_view(self)
  core.redraw = true
end
function ThreadsView:answer(ok)
  local c = self.confirm; self.confirm = nil
  if not c then return end
  if ok then c.yes() elseif c.no then c.no() end
  core.redraw = true
end
-- one line of text from the person
function ThreadsView:enter(label, submit, initial)
  core.command_view:enter(label, function(text) submit(text or "") end)
  if initial and initial ~= "" then core.command_view:set_text(initial) end
end

-- ---- BSTUD-81: new, from ticket, remove ---------------------------------------
function ThreadsView:create(fields, what, after)
  local c = store.client()
  if not c then self:note("Join a bmux server to open threads", true); return end
  self:note("Opening " .. what .. "...")
  c:create(fields, function(why, value)
    if why then self:note(what .. " refused: " .. store.problem(why), true); if after then after(why) end; return end
    local t = type(value) == "table" and type(value.thread) == "table" and value.thread or {}
    self.last_repo = fields.repo
    self:note("Thread " .. store.clean(t.title) .. " on " .. store.clean(t.branch)
      .. (value.warning and ("; " .. store.clean(value.warning)) or ""))
    store.refresh(function() if t.id then self:select(t.id) end; if after then after(nil, value) end end)
  end)
end

function ThreadsView:new_thread()
  local row = self:selected()
  self:enter("New thread title", function(title)
    if not title:find("%S") then self:note("A thread needs a title", true); return end
    self:enter("Repository (absolute path)", function(repo)
      repo = repo:match("^%s*(.-)%s*$")
      if repo == "" then self:note("A thread needs a repository", true); return end
      self:create({ title = title, repo = repo }, "thread " .. title)
    end, self.last_repo or (row and row.repo) or core.project_dir)
  end)
end

-- the tracker's open tickets, then the same POST /threads {task_key, repo,
-- run} the cTUI ticket picker sends (BMUX-167)
function ThreadsView:from_ticket()
  local c = store.client()
  if not c then self:note("Join a bmux server to open threads", true); return end
  c:tasks({}, function(why, value)
    if why then self:note("Tickets: " .. store.problem(why), true); return end
    local choices = {}
    for _, t in ipairs(type(value) == "table" and type(value.tasks) == "table" and value.tasks or {}) do
      if type(t.key) == "string" and t.key:match("^[%w]+%-%d+$") then
        choices[#choices + 1] = { text = t.key .. "  " .. TV.clean_text(t.title):sub(1, 120), key = t.key }
      end
    end
    if #choices == 0 then self:note("No open tickets"); return end
    self:pick_ticket(choices)
  end)
end

function ThreadsView:pick_ticket(choices)
  local modal = require "shell.modal"
  modal.chooser("Thread from ticket", choices, function(pick)
    modal.chooser("Thread for " .. pick.key, {
      { text = "Open the thread", run = false },
      { text = "Open and send the ticket as the first prompt", run = true },
    }, function(how)
      local row = self:selected()
      self:enter("Repository for " .. pick.key .. " (absolute path)", function(repo)
        repo = repo:match("^%s*(.-)%s*$")
        if repo == "" then self:note("A thread needs a repository", true); return end
        self:create(ThreadsView.ticket_fields(pick.key, repo, how.run), "a thread for " .. pick.key)
      end, self.last_repo or (row and row.repo) or core.project_dir)
    end)
  end)
end

-- the body the bmux ticket picker sends (lua/bmux/tuithreads.lua thread_from_ticket)
function ThreadsView.ticket_fields(key, repo, run)
  return { task_key = key, repo = repo, run = run or nil }
end

-- Remove: asked first; uncommitted work or commits no remote has are each
-- asked again by name before they are dropped (they stay at
-- refs/boggart/<id>/final).
function ThreadsView:remove(row, after)
  row = row or self:selected(); if not row then return end
  local c = store.client(); if not c then return end
  local function attempt(discard, force)
    c:remove(row.id, discard, function(why)
      local code = why and why.code
      if (code == "dirty" and not discard) or (code == "unpushed" and not force) then
        local what = code == "dirty" and "has uncommitted changes" or "has commits no remote has"
        self:ask(row.title .. " " .. what .. ". Discard them and remove? (kept at refs/boggart/" .. row.id .. "/final)",
          function() if code == "dirty" then attempt(true, force) else attempt(discard, true) end end,
          function() self:note("Kept " .. row.title); if after then after("kept") end end)
        return
      end
      if why then self:note("Remove refused: " .. store.problem(why), true)
      else
        self:note("Removed " .. row.title .. " (saved at refs/boggart/" .. row.id .. "/final)")
        if self.selected_id == row.id then self.selected_id = nil end
      end
      store.refresh()
      if after then after(why) end
    end, force)
  end
  self:ask("Remove thread " .. row.title .. "? The worktree is removed, the branch kept.", function() attempt(false, false) end)
end

-- ---- BSTUD-82: commit, push, PR ---------------------------------------------
-- the plan: what a commit takes. `diff` is the uncommitted diff (against
-- HEAD) read just before asking: the review shows the branch diff, which also
-- names files earlier commits already took, and may be stale besides.
function ThreadsView:plan_text(row, message, diff)
  local files = type(diff) == "table" and type(diff.files) == "table" and diff.files or {}
  local names = {}
  for i, f in ipairs(files) do
    if i > 6 then names[#names + 1] = "+" .. (#files - 6) .. " more"; break end
    names[#names + 1] = store.clean(f.status) .. " " .. store.clean(f.path)
  end
  return "Commit \"" .. message .. "\" on " .. row.branch .. ": "
    .. (#names > 0 and table.concat(names, ", ") or "every uncommitted change") .. "?"
end

function ThreadsView:commit(message, after)
  local row = self:selected(); if not row then return end
  local function go(text)
    if not text:find("%S") then self:note("A commit needs a message", true); return end
    local c = store.client(); if not c then return end
    self:note("Reading the uncommitted changes...")
    c:diff(row.id, function(why, value)
      if why then
        self:note("Commit refused: could not list the uncommitted changes: " .. store.problem(why), true)
        if after then after(why) end
        return
      end
      self.message = nil
      self:ask(self:plan_text(row, store.clean(text), value), function()
        store.client():commit(row.id, text, accepted(self, row.id, "Commit", after))
      end)
    end, ThreadsView.MAX_DIFF, "uncommitted")
  end
  if message then go(message) else self:enter("Commit message for " .. row.branch, go) end
end

function ThreadsView:push(after)
  local row = self:selected(); if not row then return end
  self:ask("Push " .. row.branch .. " to origin?", function()
    store.client():push(row.id, accepted(self, row.id, "Push", after))
  end)
end

function ThreadsView:open_pr(title, after)
  local row = self:selected(); if not row then return end
  local function go(t)
    self:ask("Push " .. row.branch .. " and open a pull request?", function()
      local fields = {}
      if t and t:find("%S") then fields.title = t end
      store.client():pr(row.id, fields, accepted(self, row.id, "Pull request", after))
    end)
  end
  if title then go(title) else self:enter("Pull request title (blank: first commit subject)", go) end
end

-- ---- BMUX-196 / BMUX-206: prompt, queue, steer, cancel ------------------------
-- prompt(delivery?): nil starts a turn; while one runs, "queue" holds the text
-- for the next turn and "steer" folds it into the running one. The thread's
-- one queue is the server's (GET /threads/:id/queue): the bmux composer, the
-- CLI and this view all see and edit the same items.
function ThreadsView:prompt(delivery, after)
  local row = self:selected()
  if not row then return end
  local c = store.client()
  if not c then self:note("Join a bmux server to prompt threads", true); return end
  local id, title = row.id, row.title
  local label = delivery == "steer" and ("Steer the running turn of " .. title)
    or delivery == "queue" and ("Queue a follow-up for " .. title) or ("Prompt " .. title)
  self:enter(label, function(text)
    if not text:find("%S") then return end
    c:prompt(id, text, function(why, value)
      if why then self:note("Prompt refused: " .. store.problem(why), true); if after then after(why) end; return end
      local how = type(value) == "table" and value.delivery or delivery
      if how == "steer" then self:note("Steered into the running turn of " .. title)
      elseif how == "queue" then self:note("Queued for the next turn of " .. title .. "; the Queue tab lists it")
      else self:note("Turn started in " .. title) end
      store.refresh()
      if self.queues[id] then self:load_queue(id) end
      if after then after(nil, value) end
    end, "park", nil, delivery)
  end)
end

function ThreadsView:load_queue(id, after)
  local c = store.client()
  if not c then return end
  local q = self.queues[id] or { items = {} }
  self.queues[id] = q
  q.loading = true
  c:queue(id, function(why, value)
    q.loading, q.stamp = false, system.get_time()
    if why then q.error = store.problem(why)
    else
      q.error = nil
      q.items = {}
      for _, it in ipairs(type(value) == "table" and type(value.items) == "table" and value.items or {}) do
        q.items[#q.items + 1] = { id = tostring(it.id), text = tostring(it.text or "") }
      end
    end
    core.redraw = true
    if after then after(why) end
  end)
end

-- ---- asks (BMUX-206) ------------------------------------------------------------
-- The one inbox (GET /approvals) narrowed to this thread: its own asks and its
-- child threads' (thread_id is the parent, child_thread_id the child).
function ThreadsView.ask_who(item)
  if type(item.child_thread_id) == "string" then
    return "child " .. store.clean(item.agent or item.child_name or item.child_thread_id)
  end
  return "this thread"
end

function ThreadsView:load_asks(id, after)
  local c = store.client()
  if not c then return end
  local a = self.asks[id] or { items = {} }
  self.asks[id] = a
  a.loading = true
  c:inbox(function(why, value)
    a.loading, a.stamp = false, system.get_time()
    if why then a.error = store.problem(why)
    else
      a.error = nil
      a.items = {}
      for _, it in ipairs(type(value) == "table" and type(value.approvals) == "table" and value.approvals or {}) do
        if type(it) == "table" and it.thread_id == id and type(it.id) == "string" then a.items[#a.items + 1] = it end
      end
    end
    core.redraw = true
    if after then after(why) end
  end)
end

function ThreadsView:decide(id, item, decision)
  local c = store.client(); if not c then return end
  c:decide_inbox(item.id, decision, function(why)
    if why then self:note("Approval refused: " .. store.problem(why), true)
    else
      self:note((decision == "allow" and "Allowed " or "Denied ") .. store.clean(item.tool or "")
        .. " for " .. ThreadsView.ask_who(item))
    end
    store.refresh(); self:load_asks(id)
  end)
end

local function queue_done(self, id, what)
  return function(why, value)
    if why then self:note(what .. " refused: " .. store.problem(why), true)
    else
      local how = type(value) == "table" and value.delivery
      self:note(how == "steer" and "Steered into the running turn"
        or what == "Send now" and "Sent as the next turn" or (what .. " done"))
    end
    store.refresh(); self:load_queue(id)
  end
end

function ThreadsView:queue_send_now(id, item)
  local c = store.client(); if not c then return end
  c:queue_send_now(id, item.id, queue_done(self, id, "Send now"))
end

function ThreadsView:queue_edit(id, item)
  local c = store.client(); if not c then return end
  self:enter("Edit the queued follow-up", function(text)
    if not text:find("%S") then self:note("A follow-up cannot be empty; Remove drops it", true); return end
    c:queue_edit(id, item.id, text, queue_done(self, id, "Edit"))
  end, item.text)
end

function ThreadsView:queue_remove(id, item)
  local c = store.client(); if not c then return end
  c:queue_remove(id, item.id, queue_done(self, id, "Remove"))
end

-- Cancel stops the thread's turn, queued or running; the serve stops its
-- running child threads with it (BMUX-206). Queued follow-ups stay.
function ThreadsView:cancel(row)
  local c = store.client(); if not c or not row then return end
  local title = row.title
  c:cancel(row.id, function(why)
    if why then self:note("Cancel refused: " .. store.problem(why), true)
    else self:note("Cancelled the turn in " .. title .. " and its running child threads") end
    store.refresh()
  end)
end

-- Resume a turn a shutdown or a crash cut off (BSWARM-45): the serve repairs
-- the calls it was in the middle of and continues it.
function ThreadsView:resume(row)
  local c = store.client(); if not c or not row then return end
  c:resume(row.id, function(why, value)
    if why then self:note("Resume refused: " .. store.problem(why), true)
    elseif type(value) == "table" and value.continued == true then self:note("Continuing the interrupted turn in " .. row.title)
    else self:note("Not continued: " .. store.clean(tostring(type(value) == "table" and value.waiting or "unknown reason")), true) end
    store.refresh()
  end)
end

-- ---- BMUX-160 / BMUX-211: the cursor's file, hunk or line ---------------------
function ThreadsView:set_cursor(i)
  local id = self.selected_id; if not id then return end
  self.diff_at[id] = i
  core.redraw = true
end

function ThreadsView:at_cursor()
  local id = self.selected_id
  local d = id and self.diffs[id]
  if not d or not d.lines then return nil, "Load the diff first" end
  local at = TV.line_at(d.lines, self.diff_at[id] or 0)
  if not at then return nil, "Click a file, a hunk or a line of the diff first" end
  -- which hunk was on the screen: the agent may edit before the Yes (BMUX-298)
  at.expect = at.hunk and TV.hunk_expect(d.lines, self.diff_at[id]) or nil
  return at
end

function ThreadsView:comment(text, after)
  local row = self:selected(); if not row then return end
  local at, why = self:at_cursor()
  if not at then self:note(why, true); return end
  if not at.line then self:note("Click a diff line to comment on it", true); return end
  local where = at.path .. ":" .. at.line .. (at.side == "old" and " (old)" or "")
  local function go(t)
    if not t:find("%S") then self:note("No comment added"); return end
    store.client():comment(row.id, { path = at.path, line = at.line, side = at.side, text = t }, function(e, v)
      if e then self:note("Comment refused: " .. store.problem(e), true)
      else
        self.pending_comments = type(v) == "table" and math.tointeger(tonumber(v.pending)) or nil
        self:note("Comment on " .. where .. " added (" .. tostring(self.pending_comments or "?") .. " pending)")
      end
      if after then after(e, v) end
    end)
  end
  if text then go(text) else self:enter("Comment on " .. where, go) end
end

function ThreadsView:send_comments(after)
  local row = self:selected(); if not row then return end
  store.client():send_comments(row.id, nil, function(why, v)
    if why then self:note("Send refused: " .. store.problem(why), true)
    else
      self.pending_comments = 0
      self:note("Sent " .. tostring(type(v) == "table" and v.sent or "?") .. " comment(s) to the agent")
      store.refresh()
    end
    if after then after(why, v) end
  end)
end

function ThreadsView:discard(after)
  local row = self:selected(); if not row then return end
  local at, why = self:at_cursor()
  if not at then self:note(why, true); return end
  local body, what
  if at.hunk and at.hunk > 0 then
    body, what = { hunks = { { path = at.path, hunk = at.hunk, expect = at.expect } } }, "hunk " .. at.hunk .. " of " .. at.path
  else
    body, what = { paths = { at.path } }, at.path
  end
  self:ask("Discard " .. what .. " back to the base? (a pre-reject ref keeps it)", function()
    store.client():reject(row.id, body, accepted(self, row.id, "Discard", after))
  end)
end

-- ---- BSTUD-85: restore to a turn ----------------------------------------------
-- Files and the conversation after turn n are dropped, so it asks first;
-- commits no remote has in the way are named and asked about again.
-- Restore asks first; each further loss is its own yes (BMUX-269): unpushed
-- commits (force), then edits no turn made (discard_foreign).
function ThreadsView:restore(n, after)
  local row = self:selected(); if not row then return end
  local c = store.client()
  local force = false
  local run
  local function finished(fail, rec)
    if fail and type(rec) == "table" and rec.code == "tree_changed" then
      self:ask("Edits no turn made would be dropped (a pre-revert ref keeps them). Restore to turn " .. n .. " anyway?",
        function() run(true) end)
      return
    end
    if after then after(fail, rec) end
  end
  local function done(why, value)
    if why and why.code == "unpushed_commits" then
      local r = type(why.response) == "table" and why.response or {}
      local count = type(r.commits) == "table" and #r.commits or 0
      self:ask(count .. " unpushed commit(s) would be dropped. Restore to turn " .. n .. " anyway?", function()
        force = true
        run(false)
      end)
      return
    end
    accepted(self, row.id, "Restore", finished)(why, value)
  end
  run = function(discard)
    c:revert(row.id, n, force, force and accepted(self, row.id, "Restore", finished) or done, nil, discard)
  end
  self:ask("Restore " .. row.title .. " to turn " .. n .. "? Files and conversation after it are dropped.", function()
    run(false)
  end)
end

-- ---- drawing ----------------------------------------------------------------
local KIND_COLOR = { add = "good", del = "error", hunk = "accent", file = "text", meta = "dim", note = "dim", ctx = "text" }

function ThreadsView:actions(row)
  local items = {}
  if not self.pinned then
    items[#items + 1] = { label = "New thread", action = function() self:new_thread() end }
    items[#items + 1] = { label = "From ticket", action = function() self:from_ticket() end }
  end
  items[#items + 1] = { label = "Refresh", action = function() store.refresh(); if row then self:select(row.id) end end }
  if row and not self.pinned and ThreadsView.popouts[row.id] then
    -- the thread's controls are in its own window; here only the way back
    items[#items + 1] = { label = "Bring back", action = function() ThreadsView.bring_back(row.id) end }
    return items
  end
  if row and not self.pinned then
    items[#items + 1] = { label = "Pop out", action = function() ThreadsView.pop_out(row.id) end }
  end
  if row then
    if row.turn then
      -- a turn is queued or running: a prompt is a follow-up (BMUX-196)
      items[#items + 1] = { label = "Queue follow-up", action = function() self:prompt("queue") end }
      items[#items + 1] = { label = "Steer", action = function() self:prompt("steer") end }
      items[#items + 1] = { label = "Cancel", tone = style.error, action = function() self:cancel(row) end }
    else
      items[#items + 1] = { label = "Prompt", action = function() self:prompt() end }
    end
    if row.wait and row.wait.kind == "interrupted" then
      items[#items + 1] = { label = "Resume", action = function() self:resume(row) end }
    end
    items[#items + 1] = { label = "Review", active = self.tab == "review", action = function() self:set_tab("review") end }
    items[#items + 1] = { label = "Timeline", active = self.tab == "timeline", action = function() self:set_tab("timeline") end }
    local n = math.tointeger(row.queued or 0) or 0
    items[#items + 1] = { label = n > 0 and ("Queue (" .. n .. ")") or "Queue", tab = "queue", active = self.tab == "queue",
      action = function() self:set_tab("queue") end }
    local na = self.asks[row.id] and #self.asks[row.id].items or 0
    items[#items + 1] = { label = na > 0 and ("Asks (" .. na .. ")") or "Asks", tab = "asks", active = self.tab == "asks",
      action = function() self:set_tab("asks") end }
    items[#items + 1] = { label = "Remove", tone = style.error, action = function() self:remove(row) end }
  end
  return items
end

function ThreadsView:review_actions()
  return {
    { label = "Commit", action = function() self:commit() end },
    { label = "Push", action = function() self:push() end },
    { label = "Open PR", action = function() self:open_pr() end },
    { label = "Comment", action = function() self:comment() end },
    { label = "Send comments", action = function() self:send_comments() end },
    { label = "Discard", tone = style.error, action = function() self:discard() end },
  }
end

-- The header (actions, the Yes/No bar, the last message) stays put; the
-- thread list and the diff or timeline scroll beneath it.
function ThreadsView:draw()
  self:draw_background(style.background)
  self.hits = {}
  local font, code = style.font, style.code_font
  local lh = code:get_height() * config.line_height
  local pad, vpad = style.padding.x, style.padding.y
  local _, oy = self:get_content_offset()
  local x0 = self.position.x + pad
  local right = self.position.x + self.size.x - pad
  local y = self.position.y + vpad
  local function add(rect, item) rect.item = item; self.hits[#self.hits + 1] = rect end
  local function row_hits(hits) for _, h in ipairs(hits) do self.hits[#self.hits + 1] = h end end

  local row = self:selected()
  local items = self:actions(row)
  if row and self.tab == "review" then
    for _, it in ipairs(self:review_actions()) do items[#items + 1] = it end
  end
  local hits, bottom = widgets.wrap_row(font, items, x0, y, self.mouse, right)
  row_hits(hits); y = bottom + vpad

  if self.confirm then
    renderer.draw_rect(self.position.x, y, self.size.x, lh * 2 + vpad * 2, style.background2)
    common.draw_text(font, style.warn or style.accent, self.confirm.text, "left", x0, y + vpad / 2, right - x0, lh)
    row_hits(widgets.row(font, {
      { label = "Yes", tone = style.error, action = function() self:answer(true) end },
      { label = "No", action = function() self:answer(false) end } }, x0, y + lh + vpad / 2, self.mouse, right))
    y = y + lh * 2 + vpad * 2.5
  end
  if self.message then
    common.draw_text(font, self.message.bad and style.error or style.dim, self.message.text, "left", x0, y, right - x0, lh)
    y = y + lh
  end
  if store.error and store.client() then
    common.draw_text(font, style.error, "Threads: " .. store.error, "left", x0, y, right - x0, lh); y = y + lh
  end
  renderer.draw_rect(self.position.x, y, self.size.x, 1, style.divider)
  y = y + vpad
  local head = y - self.position.y
  self.content_top = y
  if not store.client() then
    common.draw_text(font, style.dim, "Join a bmux server (the Bmux workspace) to see its threads.", "left", x0, y, right - x0, lh)
    self.scroll_h = head + lh; return
  end

  core.push_clip_rect(self.position.x, y, self.size.x, math.max(0, self.position.y + self.size.y - y))
  -- the thread list: the same rows the bmux cTUI paints. A pinned view (a
  -- pop-out window) has none: the window is the one thread.
  local listw = self.pinned and -pad or math.max(160 * SCALE, math.floor((right - x0) * 0.32))
  local top = oy + head
  local ly = top
  local charw = code:get_width("m")
  local rows = self.pinned and {} or store.rows
  if #rows == 0 and not self.pinned then
    common.draw_text(code, style.dim, "No threads. New thread opens one.", "left", x0, ly, listw, lh); ly = ly + lh
  end
  -- each row's place in the recent order: the N of Cmd/Ctrl+N (BSTUD-97)
  local rank = {}
  for i, id in ipairs(store.recent()) do if i <= 9 then rank[id] = i end end
  for _, r in ipairs(rows) do
    local sel = r.id == self.selected_id
    if sel then renderer.draw_rect(x0, ly, listw, lh * 2, style.selection) end
    local cols = math.max(8, math.floor(listw / charw))
    if rank[r.id] then
      common.draw_text(code, style.dim, tostring(rank[r.id]), "right", x0, ly + lh, listw - charw, lh)
    end
    common.draw_text(code, style.text, TV.clean_text(TV.row_text(r, cols)), "left", x0, ly, listw, lh)
    common.draw_text(code, style.dim, TV.clean_text(TV.detail_text(r, cols)), "left", x0, ly + lh, listw, lh)
    local id = r.id
    if ly + lh * 2 > y then
      add({ x = x0, y = ly, w = listw, h = lh * 2 }, { id = "thread:" .. id, label = r.title, thread = id,
        depth = r.depth, parent = r.parent, action = function() self:select(id) end })
    end
    ly = ly + lh * 2
  end

  -- the selected thread
  local rx = x0 + listw + pad
  local rw = right - rx
  local ry = top
  if self.pinned and not row then
    common.draw_text(code, style.dim, "This thread is no longer listed by the server.", "left", rx, ry, rw, lh)
    ry = ry + lh
  elseif row and not self.pinned and ThreadsView.popouts[row.id] then
    common.draw_text(code, style.dim, "This thread is open in its own window. Bring back returns it here.", "left", rx, ry, rw, lh)
    ry = ry + lh
  elseif row then
    if self.tab == "review" then ry = self:draw_diff(self.diffs[row.id], rx, ry, rw, lh, row.id, true)
    elseif self.tab == "queue" then ry = self:draw_queue(row, rx, ry, rw, lh)
    elseif self.tab == "asks" then ry = self:draw_asks(row, rx, ry, rw, lh)
    else ry = self:draw_timeline(row, rx, ry, rw, lh) end
  end
  core.pop_clip_rect()
  self.scroll_h = math.max(ly, ry) - oy + vpad
end

function ThreadsView:draw_diff(d, rx, ry, rw, lh, id, cursor)
  local code = style.code_font
  if not d or (d.loading and not d.lines) then
    common.draw_text(code, style.dim, "Loading the diff...", "left", rx, ry, rw, lh); return ry + lh
  end
  if d.error then common.draw_text(code, style.error, d.error, "left", rx, ry, rw, lh); ry = ry + lh end
  local cur = cursor and self.diff_at[id]
  for i, l in ipairs(d.lines or {}) do
    if cur == i then renderer.draw_rect(rx, ry, rw, lh, style.line_highlight) end
    local col = style[KIND_COLOR[l.kind] or "text"] or style.text
    common.draw_text(code, col, l.text, "left", rx, ry, rw, lh)
    if cursor and ry + lh > (self.content_top or 0) then
      local index = i
      self.hits[#self.hits + 1] = { x = rx, y = ry, w = rw, h = lh, item = { id = "line:" .. i, line = i,
        action = function() self:set_cursor(index) end } }
    end
    ry = ry + lh
  end
  return ry
end

function ThreadsView:draw_timeline(row, rx, ry, rw, lh)
  local code, font = style.code_font, style.font
  local t = self.turns[row.id]
  if not t or (t.loading and not t.list) then
    common.draw_text(code, style.dim, "Loading checkpoints...", "left", rx, ry, rw, lh); return ry + lh
  end
  if t.error then common.draw_text(code, style.error, t.error, "left", rx, ry, rw, lh); return ry + lh end
  local entries = self:timeline(row.id)
  if #entries == 0 then common.draw_text(code, style.dim, "No turns yet.", "left", rx, ry, rw, lh); return ry + lh end
  local bh = widgets.height(font)
  for _, e in ipairs(entries) do
    local picked = self.turn_pick[row.id] == e.n
    if picked then renderer.draw_rect(rx, ry, rw, bh, style.selection) end
    common.draw_text(code, style.text, string.format("turn %d  %s  %d messages", e.n, e.sha, e.messages),
      "left", rx, ry, rw, bh)
    local n = e.n
    local h = widgets.row(font, {
      { label = "Diff", turn = n, action = function() self:turn_diff(row.id, n) end },
      { label = "Restore", turn = n, tone = style.error, action = function() self:restore(n) end },
    }, rx + rw - widgets.width(font, "Diff") - widgets.width(font, "Restore") - style.padding.x, ry, self.mouse, rx + rw)
    if ry + bh > (self.content_top or 0) then for _, x in ipairs(h) do self.hits[#self.hits + 1] = x end end
    ry = ry + bh + style.padding.y / 2
  end
  local tv = self.turn_view
  if tv and tv.id == row.id then
    ry = ry + style.padding.y
    ry = self:draw_diff(tv.d, rx, ry, rw, lh, row.id, false)
  end
  return ry
end

-- the Queue tab: what waits for the thread's next turns, oldest first
function ThreadsView:draw_asks(row, rx, ry, rw, lh)
  local code, font = style.code_font, style.font
  local a = self.asks[row.id]
  if not a or (a.loading and not a.stamp) then
    common.draw_text(code, style.dim, "Loading the asks...", "left", rx, ry, rw, lh); return ry + lh
  end
  if a.error then common.draw_text(code, style.error, a.error, "left", rx, ry, rw, lh); return ry + lh end
  if #a.items == 0 then
    common.draw_text(code, style.dim, "Nothing is waiting for an answer.", "left", rx, ry, rw, lh); return ry + lh
  end
  local bh = widgets.height(font)
  local bw = widgets.width(font, "Allow") + widgets.width(font, "Deny") + style.padding.x * 2
  for _, it in ipairs(a.items) do
    local text = ThreadsView.ask_who(it) .. ": " .. TV.clean_text(tostring(it.tool or "?") .. " "
      .. tostring(it.summary or "")):gsub("%s+", " ")
    common.draw_text(code, style.text, text, "left", rx, ry, math.max(0, rw - bw), bh)
    local item, id = it, row.id
    local h = widgets.row(font, {
      { label = "Allow", ask = item.id, action = function() self:decide(id, item, "allow") end },
      { label = "Deny", ask = item.id, tone = style.error, action = function() self:decide(id, item, "deny") end },
    }, rx + rw - bw, ry, self.mouse, rx + rw)
    if ry + bh > (self.content_top or 0) then for _, x in ipairs(h) do self.hits[#self.hits + 1] = x end end
    ry = ry + bh + style.padding.y / 2
  end
  return ry
end

function ThreadsView:draw_queue(row, rx, ry, rw, lh)
  local code, font = style.code_font, style.font
  local q = self.queues[row.id]
  if not q or (q.loading and not q.stamp) then
    common.draw_text(code, style.dim, "Loading the queue...", "left", rx, ry, rw, lh); return ry + lh
  end
  if q.error then common.draw_text(code, style.error, q.error, "left", rx, ry, rw, lh); return ry + lh end
  if #q.items == 0 then
    common.draw_text(code, style.dim, row.turn and "Nothing queued. Queue follow-up adds one for the next turn."
      or "Nothing queued.", "left", rx, ry, rw, lh)
    return ry + lh
  end
  local bh = widgets.height(font)
  local bw = widgets.width(font, "Send now") + widgets.width(font, "Edit") + widgets.width(font, "Remove")
    + style.padding.x * 2
  for i, it in ipairs(q.items) do
    local text = TV.clean_text(it.text):gsub("%s+", " ")
    common.draw_text(code, style.text, i .. ". " .. text, "left", rx, ry, math.max(0, rw - bw), bh)
    local item, id = it, row.id
    local h = widgets.row(font, {
      { label = "Send now", queued = item.id, action = function() self:queue_send_now(id, item) end },
      { label = "Edit", queued = item.id, action = function() self:queue_edit(id, item) end },
      { label = "Remove", queued = item.id, tone = style.error, action = function() self:queue_remove(id, item) end },
    }, rx + rw - bw, ry, self.mouse, rx + rw)
    if ry + bh > (self.content_top or 0) then for _, x in ipairs(h) do self.hits[#self.hits + 1] = x end end
    ry = ry + bh + style.padding.y / 2
  end
  return ry
end

function ThreadsView:get_scrollable_size() return self.scroll_h or self.size.y end

function ThreadsView:on_mouse_moved(x, y, dx, dy)
  ThreadsView.super.on_mouse_moved(self, x, y, dx, dy)
  self.mouse = { x = x, y = y }
  core.redraw = true
end

function ThreadsView:on_mouse_pressed(button, x, y, clicks)
  if ThreadsView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local item = widgets.hit(self.hits, x, y)
  if item and item.action then item.action() end
  core.redraw = true
  return true
end

-- find(label) -> the hit whose item has that label (tests and the palette)
function ThreadsView:hit_for(pred)
  for _, h in ipairs(self.hits) do if pred(h.item) then return h end end
end

-- the singleton, opened as a tab like Review
function ThreadsView.open(id)
  local v = ThreadsView.instance
  if v then
    local node = core.root_view.root_node:get_node_for_view(v)
    if node then node:set_active_view(v) else core.root_view:get_primary_node():add_view(v) end
  else
    v = ThreadsView()
    ThreadsView.instance = v
    core.root_view:get_primary_node():add_view(v)
  end
  core.set_active_view(v)
  if id then v:select(id) end
  return v
end

-- ---- BSTUD-100: pop out ------------------------------------------------------
ThreadsView.popouts = {}   -- [thread id] = window id

-- pop_out(id) -> window id | nil, err. A thread already out is raised, not
-- opened twice.
function ThreadsView.pop_out(id)
  local popout = require "core.popout"
  local wid = ThreadsView.popouts[id]
  if wid and popout.owns(wid) then system.raise_window(wid); return wid end
  local v = ThreadsView(id)
  local err
  wid, err = popout.open(v, { on_close = function(view)
    ThreadsView.popouts[id] = nil
    store.listeners[view] = nil
    -- back where it came from: the main Threads view, showing that thread
    ThreadsView.open(id)
  end, place = "thread" })
  if not wid then
    store.listeners[v] = nil
    local main = ThreadsView.instance
    if main then main:note("Pop out failed: " .. tostring(err), true) end
    return nil, err
  end
  ThreadsView.popouts[id] = wid
  return wid
end

function ThreadsView.bring_back(id)
  local wid = ThreadsView.popouts[id]
  if wid then require("core.popout").close(wid) end
end

function ThreadsView:try_close(do_close)
  if ThreadsView.instance == self then ThreadsView.instance = nil end
  return ThreadsView.super.try_close(self, do_close)
end

-- Switch to the Nth most recently focused thread. Returns the id, or nil
-- when there are fewer than n threads.
function ThreadsView:switch_recent(n)
  local id = store.recent()[n]
  if not id then return nil end
  if id ~= self.selected_id then self:select(id) end
  return id
end

local command = require "core.command"
command.add(nil, {
  ["threads:open"] = function() ThreadsView.open() end,
  ["threads:new"] = function() ThreadsView.open():new_thread() end,
  ["threads:from-ticket"] = function() ThreadsView.open():from_ticket() end,
})
-- the thread shown, into a window of its own (BSTUD-100); in a pop-out, the
-- same command puts it back
command.add(function() return core.active_view:is(ThreadsView) and core.active_view.selected_id end, {
  ["threads:pop-out"] = function()
    local v = core.active_view
    if v.pinned then ThreadsView.bring_back(v.pinned) else ThreadsView.pop_out(v.selected_id) end
  end,
})

-- mod+1..9 (BSTUD-97). Scoped to this view: elsewhere the same chords jump to
-- bookmarks (plugins/bookmarks.lua), and a thread list is where "the Nth
-- thread" means something. keymap.add puts these in front, so here they win.
local keymap = require "core.keymap"
local recent_cmds, recent_keys = {}, {}
for i = 1, 9 do
  recent_cmds["threads:switch-to-recent-" .. i] = function() core.active_view:switch_recent(i) end
  recent_keys["cmd+" .. i] = "threads:switch-to-recent-" .. i
  recent_keys["ctrl+" .. i] = "threads:switch-to-recent-" .. i
end
command.add(ThreadsView, recent_cmds)
keymap.add(recent_keys)

return ThreadsView
