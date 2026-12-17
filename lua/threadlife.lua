-- threadlife.lua -- the end of a managed thread's life: how it goes away
-- once the work has landed (lifecycle and gc, BMUX-151). Safe removal itself
-- is threadstore.remove (BMUX-139); everything here deletes through it, so
-- the same refusals (in_use, outside, dirty, unpushed) and the final
-- checkpoint apply to every path.
--
-- What may be deleted, ever: a worktree under $BOGGART_HOME/worktrees, the
-- thread's own branch, and refs under refs/boggart/<id>/. Nothing else.
--
-- ---- landed --------------------------------------------------------------
-- A thread has LANDED when its branch has commits past its base and every one
-- of them is in the default branch, by one of:
--   merged   the branch head is an ancestor of origin/<default> or <default>
--   picked   `git cherry` finds every commit's patch upstream (a rebase or a
--            cherry-pick landed it)
--   pr       gh reports its pull request MERGED (a squash merge is only
--            visible this way); asked only when the thread has a PR link or
--            the caller passes gh=true
-- A branch with no commits past its base never counts as landed.
--
local json = require("json")
local uv = require("uv")
local M = {}

M.GC_OLDER_THAN_DAYS = 7
M.GH_TIMEOUT = 30
M.FETCH_TIMEOUT = 60

local function TS() return require("threadstore") end
local function proc() return require("proc") end

local function emit(name, data)
  if bog.events and bog.events.emit then pcall(bog.events.emit, name, data) end
end

local function gitrun(dir, args)
  local out, code = git.run(dir, args)
  if type(out) == "string" then out = out:gsub("%s+$", "") end
  return out, code
end

local function default_branch(dir)
  local ok, b = pcall(function() return require("threadops").default_branch(dir) end)
  return ok and b or nil
end

local function sha_of(dir, ref)
  local out, code = gitrun(dir, { "rev-parse", "--verify", "--quiet", ref .. "^{commit}" })
  if code == 0 and type(out) == "string" and out:match("^%x+$") then return out end
  return nil
end

-- Run argv or a shell command: yields under a coroutine, blocks otherwise.
local function run(spec) return proc().run(spec) end

-- ---- landed detection ------------------------------------------------------
-- landed(row, {gh=, fetch=, remote=}) -> {landed=bool, how=, into=, head=, why=}
function M.landed(row, opts)
  opts = opts or {}
  local res = { landed = false }
  if type(_G.git) ~= "table" then res.why = "git capability unavailable"; return res end
  if not row or not row.managed or not row.branch or row.branch == "" then
    res.why = "not a managed thread on a branch"; return res
  end
  local repo = row.repo
  if not repo or not sys.stat(repo) then res.why = "source repo is gone"; return res end
  local head = sha_of(repo, "refs/heads/" .. row.branch)
  if not head then res.why = "branch " .. row.branch .. " is gone"; return res end
  res.head = head
  if row.base_sha and head == row.base_sha then res.why = "no commits past its base"; return res end
  local remote = opts.remote or "origin"
  if opts.fetch then
    local okf, env = pcall(function() return require("ship").net_env(repo) end)
    pcall(run, { argv = { "git", "-C", repo, "fetch", "--quiet", remote }, timeout_s = M.FETCH_TIMEOUT,
      env = okf and env or nil })
  end
  local def = default_branch(repo)
  local targets = {}
  if def then
    for _, ref in ipairs({ "refs/remotes/" .. remote .. "/" .. def, "refs/heads/" .. def }) do
      local s = sha_of(repo, ref)
      if s then targets[#targets + 1] = { ref = ref, sha = s } end
    end
  end
  for _, t in ipairs(targets) do
    local _, c = gitrun(repo, { "merge-base", "--is-ancestor", head, t.sha })
    if c == 0 then res.landed, res.how, res.into = true, "merged", t.ref; return res end
  end
  for _, t in ipairs(targets) do
    local args = { "cherry", t.sha, head }
    if row.base_sha and row.base_sha:match("^%x+$") then args[#args + 1] = row.base_sha end
    local out, c = gitrun(repo, args)
    if c == 0 and type(out) == "string" and out:find("%S") and not out:find("^%+") and not out:find("\n%+") then
      res.landed, res.how, res.into = true, "picked", t.ref; return res
    end
  end
  local prs = require("threadops").prs(row)
  if opts.gh == true or (opts.gh ~= false and #prs > 0) then
    local gh = require("threadops").gh_bin()
    local target = (#prs > 0 and prs[#prs].url) or row.branch
    local okr, r = pcall(run, { argv = { gh, "pr", "view", target, "--json", "state,mergedAt,url" },
      cwd = repo, timeout_s = M.GH_TIMEOUT })
    if okr and type(r) == "table" and r.code == 0 then
      local okj, v = pcall(json.decode, r.out or "")
      if okj and type(v) == "table" then
        res.pr_state = v.state
        if v.state == "MERGED" then
          res.landed, res.how, res.into, res.pr = true, "pr", v.url, v.url
          return res
        end
      end
    elseif okr and type(r) == "table" then
      res.gh_error = tostring(r.out or ""):sub(1, 300)
    end
  end
  res.why = "not in " .. (def or "the default branch")
  return res
end

-- cleanup(id, opts) -> row, report | nil, code, why
-- A landed thread: final checkpoint, worktree removed, branch deleted, per-turn
-- refs collapsed to refs/boggart/archive/<id>, state `landed`. A thread that
-- has not landed is refused ("not_landed") -- nothing about it changes.
function M.cleanup(id, opts)
  opts = opts or {}
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local l = opts.landed_result or M.landed(row, opts)
  if not l.landed then return nil, "not_landed", "thread " .. id .. " has not landed: " .. tostring(l.why), l end
  local ropts = { landed = true, delete_branch = true, collapse_refs = true, state = "landed",
    discard = opts.discard, pid = opts.pid }
  if opts.dry_run then
    -- the same refusals as the real run (in_use, dirty, outside), nothing changed
    ropts.dry_run = true
    local okr, rcode, rwhy = TS().remove(id, ropts)
    if not okr then return nil, rcode, rwhy, l end
    return row, { would = "cleanup", landed = l }
  end
  local new, report, why = TS().remove(id, ropts)
  if not new then return nil, report, why, l end
  local meta = type(new.meta) == "table" and new.meta or {}
  meta.landed = { how = l.how, into = l.into, head = l.head, pr = l.pr, at = os.time() }
  new = TS().set(id, { meta = meta }) or new
  report = type(report) == "table" and report or {}
  report.landed = l
  emit("thread:landed", { thread_id = id, how = l.how, into = l.into, branch = row.branch })
  return new, report
end

-- ---- gc --------------------------------------------------------------------
local function du_kb(path)
  if not path or not sys.stat(path) then return 0 end
  local okr, r = pcall(run, { argv = { "du", "-sk", path }, timeout_s = 120 })
  if okr and type(r) == "table" and r.code == 0 then return tonumber((r.out or ""):match("^(%d+)")) or 0 end
  return nil
end

-- Directories two levels under $BOGGART_HOME/worktrees (<repo-hash>/<id>)
-- that no live thread row claims.
local function orphans(live_cwds)
  local root = TS().worktrees_root()
  local out = {}
  local h1 = uv.fs_scandir(root)
  if not h1 then return out end
  while true do
    local g, t = uv.fs_scandir_next(h1)
    if not g then break end
    if t == "directory" then
      local gdir = root .. "/" .. g
      local h2 = uv.fs_scandir(gdir)
      while h2 do
        local name, t2 = uv.fs_scandir_next(h2)
        if not name then break end
        local p = gdir .. "/" .. name
        if t2 == "directory" and not live_cwds[p] then
          -- a registered worktree whose admin dir still exists is git's,
          -- even without a row: report it, never delete it
          local registered = false
          local f = io.open(p .. "/.git", "r")
          if f then
            local line = f:read("l") or ""
            f:close()
            local gd = line:match("^gitdir:%s*(.-)%s*$")
            registered = gd ~= nil and sys.stat(gd) ~= nil
          end
          out[#out + 1] = { path = p, registered = registered }
        end
      end
    end
  end
  return out
end

-- gc{older_than_days=7, dry_run, gh, fetch, discard, orphans, busy} -> report
-- Every managed thread that is not removed:
--   in use (live lease of another
--   process, or busy(id) is true)        kept
--   landed                               cleanup (above)
--   a job's thread (meta.runjob), idle
--   for older_than_days                  removed through threadstore.remove:
--                                        refused (kept) while dirty or holding
--                                        unpushed commits; its branch is
--                                        deleted only when it has no commits
--   anything else                        kept: an unlanded thread is never
--                                        cleaned up by gc
-- Removed and landed threads older than the cutoff have their per-turn refs
-- collapsed to refs/boggart/archive/<id>. Each repo seen gets `git worktree
-- prune`. Orphan directories (no thread row, no live git registration) are
-- reported; with orphans=true they are deleted. dry_run changes nothing.
-- The report carries disk use of $BOGGART_HOME/worktrees before and after (KiB).
function M.gc(opts)
  opts = opts or {}
  local days = tonumber(opts.older_than_days) or M.GC_OLDER_THAN_DAYS
  local cutoff = os.time() - math.floor(days * 86400)
  local dry = opts.dry_run == true
  local root = TS().worktrees_root()
  local rep = { dry_run = dry, older_than_days = days, cleaned = {}, removed = {}, kept = {},
    refs_collapsed = 0, pruned = {}, orphans = {}, orphans_removed = {} }
  rep.disk_before_kb = du_kb(root)
  local repos, live_cwds = {}, {}
  local me = opts.pid or uv.os_getpid()
  for _, row in ipairs(TS().list({})) do
    if row.managed and row.repo then repos[row.repo] = true end
    local gone = row.state == "removed" or row.state == "landed"
    if not gone and row.cwd then live_cwds[TS().canon(row.cwd)] = true end
    if row.state == "removed" and row.managed and row.branch and row.repo and sys.stat(row.repo)
        and sha_of(row.repo, "refs/heads/" .. row.branch) then
      -- removed earlier with its branch kept; once that branch lands it goes too
      local l = M.landed(row, opts)
      local new = l.landed and M.cleanup(row.id, { dry_run = dry, pid = me, landed_result = l })
      if new then
        rep.cleaned[#rep.cleaned + 1] = { id = row.id, branch = row.branch, how = l.how }
      elseif (tonumber(row.updated) or 0) <= cutoff and not dry then
        local okc, n = pcall(TS().collapse_refs, row.repo, row.id)
        if okc then rep.refs_collapsed = rep.refs_collapsed + (n or 0) end
      end
    elseif gone then
      if (tonumber(row.updated) or 0) <= cutoff and row.repo and sys.stat(row.repo) and not dry then
        local okc, n = pcall(TS().collapse_refs, row.repo, row.id)
        if okc then rep.refs_collapsed = rep.refs_collapsed + (n or 0) end
      end
    elseif row.managed then
      local function keep(why) rep.kept[#rep.kept + 1] = { id = row.id, branch = row.branch, why = why } end
      if TS().lease_live(row.id) and not (row.owner_pid == me) then
        keep("in use")
      elseif opts.busy and opts.busy(row.id) then
        keep("in use: a turn or op is running in this serve")
      else
        local l = M.landed(row, opts)
        if l.landed then
          local new, r, why = M.cleanup(row.id, { dry_run = dry, discard = opts.discard, pid = me,
            landed_result = l })
          if new then rep.cleaned[#rep.cleaned + 1] = { id = row.id, branch = row.branch, how = l.how }
          else keep(tostring(r) .. ": " .. tostring(why)) end
        elseif type(row.meta) == "table" and type(row.meta.runjob) == "table"
            and (tonumber(row.updated) or 0) <= cutoff and row.state ~= "running" then
          local empty = row.base_sha and sha_of(row.repo, "refs/heads/" .. tostring(row.branch)) == row.base_sha
          local new, r, why = TS().remove(row.id, { dry_run = dry, delete_branch = empty, collapse_refs = true,
            discard = opts.discard, pid = me })
          if new then rep.removed[#rep.removed + 1] = { id = row.id, branch = row.branch, branch_deleted = empty == true }
          else keep(tostring(r) .. ": " .. tostring(why)) end
        else
          keep(l.why or "not landed")
        end
      end
    end
  end
  for repo in pairs(repos) do
    if sys.stat(repo) then
      if dry then
        local out = gitrun(repo, { "worktree", "prune", "--dry-run", "-v" })
        if type(out) == "string" and out:find("%S") then rep.pruned[#rep.pruned + 1] = repo end
      else
        local out = gitrun(repo, { "worktree", "prune", "-v" })
        if type(out) == "string" and out:find("%S") then rep.pruned[#rep.pruned + 1] = repo end
      end
    end
  end
  for _, o in ipairs(orphans(live_cwds)) do
    o.kb = du_kb(o.path)
    rep.orphans[#rep.orphans + 1] = o
    if opts.orphans and not dry and not o.registered and TS().inside_worktrees(o.path) then
      local okr, r = pcall(run, { argv = { "rm", "-rf", "--", o.path }, timeout_s = 600 })
      if okr and type(r) == "table" and r.code == 0 then rep.orphans_removed[#rep.orphans_removed + 1] = o.path end
    end
  end
  rep.disk_after_kb = du_kb(root)
  emit("threads:gc", { dry_run = dry, cleaned = #rep.cleaned, removed = #rep.removed, kept = #rep.kept,
    disk_before_kb = rep.disk_before_kb, disk_after_kb = rep.disk_after_kb })
  return rep
end

-- Same async shape for gc and cleanup on the serve loop.
function M.async(fn, on_done, name)
  local sched = (bog and bog.sched) or require("sched")
  sched.add("threadlife:" .. (name or "op") .. ":" .. tostring(uv.hrtime()), coroutine.create(function()
    local okw, r, c, w = pcall(fn)
    if not okw then r, c, w = nil, "internal", tostring(r) end
    pcall(on_done, r, c, w)
  end), { background = true })
  return { pending = true }
end

return M
