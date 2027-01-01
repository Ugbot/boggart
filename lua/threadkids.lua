-- threadkids.lua -- child threads: what a thread turn spawns (BMUX-206, BMUX-148).
--
-- A sub-agent spawned while a thread's turn runs is a thread of its own: a
-- row in threadstore with parent_thread set to the spawning thread (or, for a
-- grandchild, to its parent agent's child thread), its session_id the agent's
-- conversation, and meta.child saying who it is and how it ended. Every
-- surface lists it from the parent (GET /threads/:id/children) and its events,
-- history and approvals go to it by its own id.
--
-- spawn{worktree = true} gives the child a managed worktree and branch of its
-- own, cut from the parent's HEAD (BMUX-148). The child's file tools and bash
-- then work in that root (thread.agent_opts), its permission state's
-- workspace is that root, and the parent thread's workspace is widened by
-- that root alone, so the parent's guard does not ask about a child writing
-- in its own tree. When the child finishes its changes are committed on its
-- branch; a child that changed nothing gives its worktree and branch back.
--
-- Lifetime. A child lives inside its parent's turn: when the turn ends,
-- is cancelled or the serve stops, every child still running is stopped
-- (serveloop.kill_turn) and its row says so. A child never outlives the work
-- that asked for it, so no worktree is left without a row and no process
-- without an owner. A row whose agent is not alive in this process (a serve
-- that died mid-turn) reads as "interrupted".
local M = {}

M.by_agent = {}       -- agent id -> kid {agent_id, thread_id, parent_thread, name, workdir}
M.by_thread = {}      -- child thread id -> kid
M.settling = {}       -- child thread id -> kid whose tree is being settled
-- True while a serve runs (threadapi.start): a child stopped from a route or
-- an event handler has its tree settled by a scheduler actor of its own, so
-- the git work does not hold the loop. False, and on a serve that is
-- stopping, it is settled in place: nobody would run the actor.
M.detached = false

local function TS() return require("threadstore") end
local function emit(name, data)
  if bog and bog.events and bog.events.emit then pcall(bog.events.emit, name, data) end
end
local function log(s) if bog and bog.log then pcall(bog.log, s) end end

-- Model text as a one-line label: no control bytes or escape sequences, at
-- most 60 bytes, cut on a UTF-8 boundary. It goes into a row title, the
-- approvals' `agent` and every list of children.
local function label(s)
  s = require("threadsource").clean(s):gsub("[\t\n]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #s > 60 then
    local cut = 57
    while cut > 0 and (s:byte(cut + 1) or 0) >= 0x80 and s:byte(cut + 1) < 0xC0 do cut = cut - 1 end
    s = s:sub(1, cut) .. "..."
  end
  return s
end

-- The first line of a task, short enough for a title.
local function headline(s)
  return label(tostring(s or ""):match("^%s*([^\n]*)") or "")
end

-- The thread a spawn from `parent_agent` belongs under: that agent's own child
-- thread when it is a child, else the thread the running turn is bound to.
function M.parent_thread_for(parent_agent)
  local k = parent_agent ~= nil and M.by_agent[parent_agent]
  if k then return k.thread_id end
  -- A spawn while a persisted goal runs is that goal's worker (BSWARM-15):
  -- the goal row sits under the bound thread, so the work stays reachable
  -- from the thread and is attributable to the goal.
  local gs = package.loaded.goalstore
  if type(gs) == "table" and type(gs.active) == "function" then
    local okg, gid = pcall(gs.active)
    if okg and type(gid) == "string" then return gid end
  end
  local tops = package.loaded.threadops
  if type(tops) == "table" and type(tops.current) == "function" then
    local ok, id = pcall(tops.current)
    if ok and type(id) == "string" and id ~= "" then return id end
  end
  return nil
end

local function git1(dir, args)
  local okg, out, code = pcall(function()
    return require("ship").git_any(dir, args)
  end)
  if not okg then return nil end
  if code ~= 0 or type(out) ~= "string" then return nil end
  return (out:gsub("%s+$", ""))
end

-- prepare(p) -> kid | nil (no thread: not a child thread) | nil, why
-- Called by thread.spawn before the agent exists. p.worktree asks for a tree
-- of its own; that needs a parent thread with a repository.
-- parent_thread (the row it goes under) and base (the commit its tree is cut
-- from, instead of the parent's HEAD) are for a host that starts children
-- itself (lua/goaltasks.lua); no tool passes them on. So is tree: a git tree
-- its files are then set to, as changes it finds and its commit takes in.
function M.prepare(p)
  p = p or {}
  local parent = p.parent_thread or M.parent_thread_for(p.parent_id)
  if not parent then
    if p.worktree then return nil, "worktree = true needs a thread: spawn it from a thread's turn" end
    return nil
  end
  local okg, prow = pcall(TS().get, parent)
  if not okg or not prow then
    if p.worktree then return nil, "the parent thread " .. tostring(parent) .. " is gone" end
    return nil
  end
  local name = type(p.name) == "string" and label(p.name) or ""
  if name == "" then name = p.agent or "agent" end
  local title = name .. ": " .. headline(p.task)
  local meta = { child = { name = name, agent = p.agent, task = tostring(p.task or ""):sub(1, 2000),
    parent_agent = p.parent_id ~= nil and tostring(p.parent_id) or nil, started = os.time(),
    outcome = "running", worktree = p.worktree == true or nil,
    backend = type(p.foreign) == "table" and p.foreign.backend or nil } }
  -- the sandbox it was spawned with is its thread's own, so a person who later
  -- prompts that thread does not run it in a looser one (threadstore adds the
  -- spawning work's)
  if p.sandbox ~= nil and p.sandbox ~= "off" then meta.sandbox = require("jail").limit(p.sandbox) end
  local row, why
  if p.worktree then
    local src = prow.cwd or prow.repo
    if not (prow.repo and src and sys.stat(src) == "dir") then
      return nil, "worktree = true needs the parent thread's repository; " .. tostring(parent) .. " has none"
    end
    -- the parent's HEAD: its committed work, not its uncommitted edits
    local head = p.base or git1(src, { "rev-parse", "--verify", "-q", "HEAD" })
    if not head then return nil, "the parent thread's checkout has no HEAD" end
    meta.child.base_note = p.base and "cut from " .. tostring(p.base):sub(1, 12)
      or "cut from the parent's HEAD; its uncommitted changes are not in the child's tree"
    row, why = TS().create_worktree{ repo = prow.repo, title = title, base = head,
      parent_thread = parent, model = p.model, sandbox = meta.sandbox }
    if not row then return nil, "child worktree: " .. tostring(why) end
    if p.tree then
      local out, code = require("ship").run_git(row.cwd, { "read-tree", "--reset", "-u", p.tree })
      if code ~= 0 then
        pcall(TS().discard, row.id)
        return nil, "child worktree: git read-tree: " .. tostring(out or code)
      end
    end
    local merged = type(row.meta) == "table" and row.meta or {}
    for k, v in pairs(meta) do merged[k] = v end
    row = TS().set(row.id, { state = "running", meta = merged }) or row
  else
    row, why = TS().create{ title = title, parent_thread = parent, state = "running",
      repo = prow.repo, model = p.model, managed = false, meta = meta }
    if not row then
      log("threadkids: child row not created: " .. tostring(why))
      return nil
    end
  end
  local kid = { thread_id = row.id, parent_thread = parent, name = name,
    workdir = p.worktree and row.cwd or nil, branch = p.worktree and row.branch or nil,
    base_sha = row.base_sha }
  M.by_thread[row.id] = kid
  return kid
end

-- tree_dir(parent_agent) -> a path like the one prepare() would give a
-- worktree = true child of that agent, for asking the permission rules about
-- it before there is one (perm.foreign_spawn).
function M.tree_dir(parent_agent)
  local parent = M.parent_thread_for(parent_agent)
  local okg, row = pcall(function() return parent and TS().get(parent) end)
  local repo = okg and row and row.repo
  return TS().canon(type(repo) == "string" and TS().default_path(repo, "child") or TS().worktrees_root() .. "/child")
end

-- busy(tid) -> why | nil: an agent of this process works in the child thread
-- tid. Nothing may remove its worktree, archive it or run an op in it then:
-- the agent's next write would make the removed directory again, in no git
-- repository and with no row (BMUX-285).
function M.busy(tid)
  if M.by_thread[tid] then return "its agent is still running; cancel it first" end
  if M.settling[tid] then return "its worktree is still being settled; try again shortly" end
  return nil
end

-- The child thread for an agent id, or nil.
function M.of_agent(id) return id ~= nil and M.by_agent[id] or nil end

-- started(kid, rec): the agent exists; tie the row to its conversation.
function M.started(kid, rec)
  if not (kid and rec) then return end
  kid.agent_id = rec.id
  M.by_agent[rec.id] = kid
  rec.child_thread = kid.thread_id
  local row = TS().get(kid.thread_id)
  local meta = row and type(row.meta) == "table" and row.meta or {}
  meta.child = meta.child or {}
  meta.child.agent_id = rec.id
  local sid = math.tointeger(rec.id)
  pcall(TS().set, kid.thread_id, { session_id = sid, meta = meta })
  row = TS().get(kid.thread_id)
  emit("thread:child_started", { thread_id = kid.parent_thread, child = M.view(row) })
  emit("thread:updated", { thread = require("threadops").public(row) })
end

-- A prepared child whose agent never started (spawn refused it): its row and
-- any worktree go, so nothing is left behind.
function M.abandon(kid, why)
  if not kid then return end
  M.by_thread[kid.thread_id] = nil
  if kid.workdir then
    pcall(TS().discard, kid.thread_id)
  else
    local row = TS().get(kid.thread_id)
    local meta = row and type(row.meta) == "table" and row.meta or {}
    meta.child = meta.child or {}
    meta.child.outcome, meta.child.error, meta.child.ended = "failed", tostring(why or "not started"), os.time()
    pcall(TS().set, kid.thread_id, { state = "done", meta = meta })
  end
end

-- Commit what a worktree child changed on its branch; a child that changed
-- nothing gives its worktree and branch back. -> info table
local function settle_tree(kid, row, outcome)
  local info = {}
  if not (kid.workdir and sys.stat(kid.workdir) == "dir") then return info end
  local n = TS().dirty_files(kid.workdir) or 0
  if n > 0 and outcome == "ok" then
    local r, err = require("ship").commit{ cwd = kid.workdir, thread_id = kid.thread_id,
      agent_id = kid.agent_id,   -- the child's principal is the author (BTEAM-10)
      message = row.title .. "\n\nWork of a child thread of " .. tostring(kid.parent_thread)
        .. " (agent " .. tostring(kid.agent_id) .. ")." }
    -- not committed (a hook refused it, say): the edits stay in the tree, and
    -- so does the tree
    if r then info.commit = r.sha else info.commit_error, info.uncommitted = tostring(err), n end
  elseif n > 0 then
    -- stopped part way: the edits stay in the tree, uncommitted, for a person
    -- to look at (the row keeps the worktree; DELETE /threads/:id removes it)
    info.uncommitted = n
  end
  local base = kid.base_sha or row.base_sha
  if base then
    local stat = git1(kid.workdir, { "diff", "--shortstat", base })
    info.diff_stat = stat ~= "" and stat or nil
    local count = tonumber(git1(kid.workdir, { "rev-list", "--count", base .. "..HEAD" }) or "")
    info.commits = count
  end
  if (info.commits or 0) == 0 and not info.uncommitted then
    -- nothing to keep: hand the tree and the branch back
    local okr, gone = pcall(TS().remove, kid.thread_id, { delete_branch = true, force = true, state = "done" })
    info.released = okr and gone ~= nil or nil
  end
  return info
end

-- The second half of an ending: the tree is settled (git), then the row gets
-- what came of it. -> info
local function settle(kid, outcome)
  local info = {}
  local row = TS().get(kid.thread_id)
  if row then
    local okt, r = pcall(settle_tree, kid, row, outcome)
    if okt then info = r
    else log("threadkids: settling child " .. kid.thread_id .. " failed: " .. tostring(r)) end
  end
  M.settling[kid.thread_id] = nil
  row = TS().get(kid.thread_id)
  if not row then return info end
  if kid.workdir then
    local meta = type(row.meta) == "table" and row.meta or {}
    meta.child = meta.child or {}
    for k, v in pairs(info) do meta.child[k] = v end
    pcall(TS().set, kid.thread_id, { state = info.uncommitted and "idle" or row.state, meta = meta })
    row = TS().get(kid.thread_id) or row
  end
  emit("thread:child_ended", { thread_id = kid.parent_thread, child = M.view(row) })
  emit("thread:updated", { thread = require("threadops").public(row) })
  return info
end
local function settle_detached(kid, outcome)
  if not (kid.workdir and M.detached) then return settle(kid, outcome) end
  kid.settler = nil
  require("threadlife").async(function() return settle(kid, outcome) end, function() end, "child_settle")
  return {}
end

-- finished(agent_id, outcome, why, extra, own) -> info | nil. outcome: ok | failed |
-- cancelled | stopped. Called once per child, from thread._run (ok/failed)
-- or the actor-stopped handler (cancelled/stopped). extra: a foreign child's
-- { usage = {input, output, cost_usd}, stop }, kept on the row. own: called
-- in the child's own actor (thread._run), which settles the tree itself and
-- gets the commit and diff stat back; for any other caller a worktree child
-- of a serve is settled by an actor of its own (M.detached), after this
-- returns. The row's outcome is written before either.
function M.finished(agent_id, outcome, why, extra, own)
  local kid = M.by_agent[agent_id]
  if not kid then
    -- stopped while its own actor was settling the tree: settled again
    for _, k in pairs(M.settling) do
      if not own and k.settler ~= nil and k.settler == agent_id then settle_detached(k, k.outcome); break end
    end
    return nil
  end
  if kid.ended then return nil end
  kid.ended, kid.outcome = true, outcome
  M.by_agent[agent_id] = nil
  M.by_thread[kid.thread_id] = nil
  M.release_root(kid)
  local row = TS().get(kid.thread_id)
  if not row then return nil end
  local meta = type(row.meta) == "table" and row.meta or {}
  meta.child = meta.child or {}
  meta.child.outcome, meta.child.ended = outcome, os.time()
  meta.child.error = why and tostring(why):sub(1, 2000) or nil
  if type(extra) == "table" then
    meta.child.usage = type(extra.usage) == "table" and extra.usage or nil
    meta.child.stop = extra.stop
  end
  if kid.workdir then M.settling[kid.thread_id] = kid end
  pcall(TS().set, kid.thread_id, { state = row.state == "running" and "done" or row.state, meta = meta })
  local info
  if own then
    kid.settler = agent_id
    info = settle(kid, outcome)
  else
    info = settle_detached(kid, outcome)
  end
  info.thread_id, info.branch = kid.thread_id, kid.branch
  return info
end

-- ---- the workspace of a worktree child (BMUX-148) --------------------------
-- The parent thread's guard judges every call its children make (its state
-- is in their chain). A child's own tree is registered under the parent's
-- worktree, so a write there is inside the parent's workspace too; nothing
-- else is.
-- dir: a tree the child only works in, not its own (a reviewer's: the tree of
-- the work it reviews).
function M.claim_root(kid, dir)
  dir = kid and kid.workdir or dir
  if not (kid and dir) then return end
  local prow = TS().get(kid.parent_thread)
  local pws = prow and prow.cwd
  if not pws then
    local tops = package.loaded.threadops
    pws = tops and tops.current_cwd and tops.current_cwd()
  end
  if not pws then return end
  kid.parent_ws, kid.root = pws, dir
  require("perm").add_child_root(pws, dir)
end
function M.release_root(kid)
  if kid and kid.parent_ws and kid.root then
    pcall(require("perm").remove_child_root, kid.parent_ws, kid.root)
  end
end

-- ---- views -------------------------------------------------------------------
-- The child as a client sees it. state is the row's; a running row whose
-- agent is not alive here reads "interrupted".
function M.view(row)
  if type(row) ~= "table" then return nil end
  local meta = type(row.meta) == "table" and row.meta or {}
  local c = type(meta.child) == "table" and meta.child or {}
  local live = M.by_thread[row.id] ~= nil and M.by_thread[row.id].agent_id ~= nil
  local state = row.state
  if state == "running" and not live then state = "interrupted" end
  return { id = row.id, title = row.title, state = state, parent_thread = row.parent_thread,
    name = c.name, agent = c.agent, agent_id = c.agent_id, task = c.task, outcome = c.outcome,
    error = c.error, live = live, worktree = row.managed == true or nil, cwd = row.cwd,
    -- a child on another machine has no worktree here: its branch and where it ran
    branch = row.managed and row.branch or c.branch, machine = c.machine, commit = c.commit, commits = c.commits,
    diff_stat = c.diff_stat, uncommitted = c.uncommitted, started = c.started, ended = c.ended,
    backend = c.backend, usage = c.usage, stop = c.stop,
    cost_usd = type(c.usage) == "table" and tonumber(c.usage.cost_usd) or nil,
    sid = row.session_id ~= nil and tostring(row.session_id) or nil }
end

-- children(thread_id) -> views, oldest first
-- A goal row under the thread is not a child itself; its workers are listed
-- with the thread's own children, each naming its goal_id, so a thread view
-- does not lose work a goal spawned.
function M.children(tid)
  local out = {}
  for _, r in ipairs(TS().list({ parent_thread = tid })) do
    if type(r.meta) == "table" and type(r.meta.child) == "table" then
      out[#out + 1] = M.view(r)
    elseif type(r.meta) == "table" and type(r.meta.goal) == "table" then
      for _, w in ipairs(M.children(r.id)) do
        w.goal_id = w.goal_id or r.id
        out[#out + 1] = w
      end
    end
  end
  return out
end

-- Is this row a child thread (made by a spawn)?
function M.is_child(row)
  return type(row) == "table" and row.parent_thread ~= nil and type(row.meta) == "table"
    and type(row.meta.child) == "table"
end

-- The child whose actor is running now (an ask from it is labelled with its
-- name, BMUX-206).
function M.current()
  local sched = bog and bog.sched
  local id = sched and sched.current and sched.current()
  return id ~= nil and M.by_agent[id] or nil
end

-- drop_asks(agent_id, reason) -> n: every ask the agent, or an agent it
-- started, still has parked is rejected: nobody will run its call, so it must
-- not wait in the inbox until its deadline (BMUX-286). For a child stopped on
-- its own; when the whole turn is cancelled the serve loop answers the asks
-- (and keeps a durable one when the process is stopping).
-- only: just the agent's own, for a kill that leaves what it started running.
function M.drop_asks(agent_id, reason, only)
  local perm = package.loaded.perm
  if not perm or agent_id == nil then return 0 end
  local ids = { [agent_id] = true }
  local sched = not only and bog and bog.sched
  for _, id in ipairs(sched and sched.descendants and sched.descendants(agent_id) or {}) do ids[id] = true end
  local mine = {}
  for _, rec in pairs(perm.pending) do
    if rec.decision == nil and rec.agent_id ~= nil and ids[rec.agent_id] then mine[#mine + 1] = rec end
  end
  for _, rec in ipairs(mine) do
    rec.decision, rec.reason = "reject", reason
    pcall(perm.settle, rec)
  end
  return #mine
end

-- Stop one child (POST /threads/<child>/cancel): its actor and everything it
-- started. -> true | nil, why
function M.cancel(tid)
  local kid = M.by_thread[tid]
  if not (kid and kid.agent_id) then return nil, "the child thread is not running here" end
  -- the parent may be in await: it gets a failed result now, not at its
  -- deadline (thread.kill does the same for an operator's kill)
  local th = package.loaded.thread
  local rec = th and th.live_recs and th.live_recs[kid.agent_id]
  if rec and rec.mailbox ~= false and (rec.mailbox or rec.parent_id) ~= nil and rawget(_G, "swarm") and swarm.send then
    pcall(swarm.send, kid.agent_id, rec.mailbox or rec.parent_id, require("json").encode{
      kind = "result", from = kid.agent_id, agent = rec.spec_name or "agent", ok = false,
      text = "(child thread " .. tid .. " cancelled)" })
  end
  M.drop_asks(kid.agent_id, "cancelled")
  local ok, err = pcall(require("serveloop").kill_turn, kid.agent_id)
  if not ok then return nil, tostring(err) end
  -- the actor-stopped handler records it; make sure, in case the handler is
  -- not installed (a host that never spawned through thread.spawn)
  M.finished(kid.agent_id, "cancelled", "cancelled")
  return true
end

return M
