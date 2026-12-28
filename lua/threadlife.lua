-- threadlife.lua -- the ends of a managed thread's life: how its worktree is
-- made ready to work in (bootstrap, BMUX-152) and how it goes away once the
-- work has landed (lifecycle and gc, BMUX-151). Safe removal itself is
-- threadstore.remove (BMUX-139); everything here deletes through it, so the
-- same refusals (in_use, outside, dirty, unpushed) and the final checkpoint
-- apply to every path.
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
--            visible this way) AND the branch head is the PR's merged head
--            (headRefOid) or an ancestor of it; a commit made after the PR's
--            head is never counted as landed. Asked only when the thread has
--            a PR link or the caller passes gh=true
-- A branch with no commits past its base never counts as landed.
--
-- ---- bootstrap -------------------------------------------------------------
-- The SOURCE checkout's .boggart/project.json may carry a "worktree" object:
--   copy         ["<path or dir/glob*>", ...] ignored files from the source
--                checkout copied into each new worktree (.env, local config).
--                Relative paths only; a symlink whose target leaves the
--                source checkout is never followed; an existing file in the
--                worktree is never overwritten.
--   setup        "<shell command>" run once in the worktree.
--   setup_timeout seconds (default 1800)
--   ccache       true: setup runs with CCACHE_BASEDIR=<worktree>,
--                CCACHE_NOHASHDIR and CMAKE_<LANG>_COMPILER_LAUNCHER=ccache,
--                so a second thread's compile hits the first one's cache.
-- Build trees are never copied between checkouts (BMUX-239). A copied tree
-- keeps the dependency records of the tree it came from: CMake's Makefile
-- depfiles and Ninja's .ninja_deps name the source checkout's headers by
-- absolute path, so a header edited in the thread does not rebuild the
-- objects that include it, and the build is silently stale. Every thread
-- configures its own build directory and its own dependency tracking; what
-- is reused is the compiler's output through ccache, which keys each object
-- on the content of the source and every header it reads, so a reused
-- object is never stale. A "build_seed" key is ignored and reported.
-- The copy step runs inside create_worktree (it is small and synchronous).
-- The setup runs as an operation (run_bootstrap) because a build may take
-- minutes. setup is a command from a file in the repo, so it only runs
-- once a person has said yes: either for this run (confirmed) or remembered
-- for this repo and this exact command (trust, keyed by its sha256). An
-- untrusted setup is reported, never run (lua/project.lua: a repo that could
-- add executable behaviour by being cloned has taken a decision away from you).
local json = require("json")
local uv = require("uv")
local M = {}

M.GC_OLDER_THAN_DAYS = 7
M.SETUP_TIMEOUT = 1800
M.GH_TIMEOUT = 30
M.FETCH_TIMEOUT = 60
M.COPY_MAX_BYTES = 256 * 1024 * 1024
M.COPY_MAX_FILES = 10000

local function TS() return require("threadstore") end
local function proc() return require("proc") end

local function emit(name, data)
  if bog.events and bog.events.emit then pcall(bog.events.emit, name, data) end
end

-- every git call here goes through ship.git_any: gc, cleanup and the auto
-- cleanup run through M.async (ship.offloop), where that is a proc child
-- with a deadline that yields, so the serve loop keeps serving (BMUX-237)
local function gitrun(dir, args)
  local out, code = require("ship").git_any(dir, args)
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
    -- the scrubbed environment: a serve started with GIT_DIR/GIT_WORK_TREE
    -- set must not make gh read another repository's remote (BMUX-252)
    local okr, r = pcall(run, { argv = { gh, "pr", "view", target, "--json", "state,mergedAt,url,headRefOid" },
      cwd = repo, timeout_s = M.GH_TIMEOUT, env = require("ship").git_env() })
    if okr and type(r) == "table" and r.code == 0 then
      local okj, v = pcall(json.decode, r.out or "")
      if okj and type(v) == "table" then
        res.pr_state = v.state
        if v.state == "MERGED" then
          -- MERGED says the PR's head went in, not this branch: commits made
          -- after the PR's head (or never pushed to it) are on no remote and
          -- not in the default branch. Landed only when the branch head IS
          -- the merged head or an ancestor of it; anything else would let
          -- cleanup delete unpushed work.
          local oid = type(v.headRefOid) == "string" and v.headRefOid:match("^%x+$") and v.headRefOid or nil
          local contained = false
          if oid then
            if oid == head then contained = true
            else
              local _, c = gitrun(repo, { "merge-base", "--is-ancestor", head, oid })
              contained = c == 0
            end
          end
          if contained then
            res.landed, res.how, res.into, res.pr = true, "pr", v.url, v.url
            res.pr_head = oid
            return res
          end
          res.pr, res.pr_head = v.url, oid
          res.why = oid and ("its PR merged at " .. oid:sub(1, 12) .. " but the branch has commits past it")
            or "gh did not report the merged PR's head commit"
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
-- has not landed is refused ("not_landed") -- nothing about it changes. The
-- removal is pinned to the head landed() judged (expect_head, BMUX-248): a
-- commit made after that, while landed() waited on gh or a fetch, refuses
-- with head_moved and keeps the worktree and the branch.
function M.cleanup(id, opts)
  opts = opts or {}
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local l = opts.landed_result or M.landed(row, opts)
  if not l.landed then return nil, "not_landed", "thread " .. id .. " has not landed: " .. tostring(l.why), l end
  local ropts = { landed = true, delete_branch = true, collapse_refs = true, state = "landed",
    discard = opts.discard, pid = opts.pid, expect_head = l.head }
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

-- gc{older_than_days=7, dry_run, gh, fetch, discard, orphans, busy, bound,
--    claim, landed_only} -> report
-- claim(id) -> release(code?, why?) | nil: the serve takes the thread for the length of
-- each removal (no turn or op can start in it meanwhile); nil keeps it.
-- Every managed thread that is not removed:
--   bound to this process (bound(id,row)
--   is true: the serve's current thread
--   or its cwd, BMUX-249)                kept, reason "bound"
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
-- landed_only (the auto cleanup, BMUX-258) cleans landed threads and does
-- nothing else: no job worktrees, no ref collapsing, no prune, no orphans.
-- The report carries disk use of $BOGGART_HOME/worktrees before and after (KiB).
function M.gc(opts)
  opts = opts or {}
  local days = tonumber(opts.older_than_days) or M.GC_OLDER_THAN_DAYS
  local cutoff = os.time() - math.floor(days * 86400)
  local dry = opts.dry_run == true
  local only = opts.landed_only == true
  local root = TS().worktrees_root()
  local rep = { dry_run = dry, older_than_days = days, cleaned = {}, removed = {}, kept = {},
    refs_collapsed = 0, pruned = {}, orphans = {}, orphans_removed = {}, landed_only = only or nil }
  if not only then rep.disk_before_kb = du_kb(root) end
  local repos, live_cwds = {}, {}
  local me = opts.pid or uv.os_getpid()
  -- fetch each repository once per pass, not once per thread
  local fetched = {}
  -- claimed(id, fn): run a removal with the thread taken (opts.claim, the
  -- serve's op slot), so no turn or op can start in it while the removal
  -- yields on git. Refused when the serve has a turn or op in it by now.
  local function claimed(id, fn)
    if not opts.claim then return fn() end
    local release = opts.claim(id)
    if not release then
      return nil, "in_use", "a turn or op started in this serve while gc was checking it"
    end
    local okf, a, b, c = pcall(fn)
    if not okf then release("internal", a)
    elseif not a then release(b or "internal", c)
    else release() end
    if not okf then error(a, 0) end
    return a, b, c
  end
  local function judge(row)
    local o = setmetatable({ fetch = opts.fetch and not fetched[row.repo] or false }, { __index = opts })
    if opts.fetch and row.repo then fetched[row.repo] = true end
    return M.landed(row, o)
  end
  for _, row in ipairs(TS().list({})) do
    if row.managed and row.repo then repos[row.repo] = true end
    local gone = row.state == "removed" or row.state == "landed"
    if not gone and row.cwd then live_cwds[TS().canon(row.cwd)] = true end
    if row.state == "removed" and row.managed and row.branch and row.repo and sys.stat(row.repo)
        and sha_of(row.repo, "refs/heads/" .. row.branch) then
      -- removed earlier with its branch kept; once that branch lands it goes too
      local l = judge(row)
      local new = l.landed and claimed(row.id, function()
        return M.cleanup(row.id, { dry_run = dry, pid = me, landed_result = l })
      end)
      if new then
        rep.cleaned[#rep.cleaned + 1] = { id = row.id, branch = row.branch, how = l.how }
      elseif (tonumber(row.updated) or 0) <= cutoff and not dry and not only then
        local okc, n = pcall(TS().collapse_refs, row.repo, row.id)
        if okc then rep.refs_collapsed = rep.refs_collapsed + (n or 0) end
      end
    elseif gone then
      if (tonumber(row.updated) or 0) <= cutoff and row.repo and sys.stat(row.repo) and not dry and not only then
        local okc, n = pcall(TS().collapse_refs, row.repo, row.id)
        if okc then rep.refs_collapsed = rep.refs_collapsed + (n or 0) end
      end
    elseif row.managed then
      local function keep(why, reason)
        rep.kept[#rep.kept + 1] = { id = row.id, branch = row.branch, why = why, reason = reason }
      end
      local function bound()
        return opts.bound ~= nil and opts.bound(row.id, row) == true
      end
      if bound() then
        keep("bound: this process is working in it", "bound")
      elseif TS().lease_live(row.id) and not (row.owner_pid == me) then
        keep("in use")
      elseif opts.busy and opts.busy(row.id) then
        keep("in use: a turn or op is running in this serve")
      else
        local l = judge(row)
        -- landed() can yield (gh, fetch): a turn may have started meanwhile
        local fresh = TS().get(row.id) or row
        local now_busy = (opts.busy and opts.busy(row.id))
          or (TS().lease_live(row.id) and not (fresh.owner_pid == me))
        if bound() then
          keep("bound: this process is working in it", "bound")
        elseif now_busy then
          keep("in use: became busy while gc was checking it")
        elseif l.landed then
          local new, r, why = claimed(row.id, function()
            return M.cleanup(row.id, { dry_run = dry, discard = opts.discard, pid = me, landed_result = l })
          end)
          if new then rep.cleaned[#rep.cleaned + 1] = { id = row.id, branch = row.branch, how = l.how }
          else keep(tostring(r) .. ": " .. tostring(why), r) end
        elseif opts.landed_only then
          keep(l.why or "not landed")
        elseif type(row.meta) == "table" and type(row.meta.runjob) == "table"
            and (tonumber(row.updated) or 0) <= cutoff and row.state ~= "running" then
          local empty = row.base_sha and sha_of(row.repo, "refs/heads/" .. tostring(row.branch)) == row.base_sha
          local new, r, why = claimed(row.id, function()
            return TS().remove(row.id, { dry_run = dry, delete_branch = empty, collapse_refs = true,
              discard = opts.discard, pid = me })
          end)
          if new then rep.removed[#rep.removed + 1] = { id = row.id, branch = row.branch, branch_deleted = empty == true }
          else keep(tostring(r) .. ": " .. tostring(why), r) end
        else
          keep(l.why or "not landed")
        end
      end
    end
  end
  if only then
    emit("threads:auto_cleanup", { cleaned = #rep.cleaned, kept = #rep.kept })
    return rep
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

-- ---- bootstrap ---------------------------------------------------------------
-- config(repo) -> the bootstrap settings | nil: the source checkout's
-- project.json "worktree" object, with the setup command resolved by layer
-- (lua/threadconfig.lua, BMUX-215): the project's thread.setup (else
-- worktree.setup), else the user's thread.setup. A setup from the user is
-- the user's own (setup_source = "user") and needs no trust; one from the
-- repository runs only once trusted.
function M.config(repo)
  if type(repo) ~= "string" then return nil end
  local C = require("threadconfig")
  local doc = C.manifest(repo)
  local cfg = {}
  if doc and type(doc.worktree) == "table" then
    for k, v in pairs(doc.worktree) do cfg[k] = v end
  end
  local setup, layer = C.resolve("thread.setup", repo)
  if layer == "project" or layer == "user" then
    cfg.setup, cfg.setup_source = setup, layer
  else
    cfg.setup = nil
  end
  if next(cfg) == nil then return nil end
  return cfg
end

local function setup_trusted(repo, cfg)
  if cfg.setup_source == "user" then return true end
  return M.trusted(repo, cfg.setup)
end
M.setup_trusted = setup_trusted

local function safe_rel(rel)
  if type(rel) ~= "string" or rel == "" or rel:sub(1, 1) == "/" or rel:find("\\", 1, true) then return nil end
  for part in rel:gmatch("[^/]+") do
    if part == ".." then return nil end
  end
  return (rel:gsub("/+$", ""):gsub("^%./", ""))
end

local function inside(root, path)
  return path == root or path:sub(1, #root + 1) == root .. "/"
end

-- dst_parent(wt_real, dst) -> parent dir | nil, why. The parent directory of a
-- destination file, created if missing, refused when any existing component of
-- it resolves outside the worktree (a tracked or planted symlink such as
-- `cfg -> /elsewhere`). Checked before mkdir_p, so nothing is created out
-- there, and again after it.
local function dst_parent(wt_real, dst)
  local parent = dst:match("^(.*)/[^/]+$")
  if not parent or not wt_real then return nil, "worktree is missing" end
  local p = parent
  while p and p ~= "" and not uv.fs_lstat(p) do p = p:match("^(.*)/[^/]+$") end
  local real = p and p ~= "" and uv.fs_realpath(p)
  if not real or not inside(wt_real, real) then return nil, "destination leaves the worktree through a symlink" end
  if not sys.stat(parent) then sys.mkdir_p(parent) end
  real = uv.fs_realpath(parent)
  if not real or not inside(wt_real, real) then return nil, "destination leaves the worktree through a symlink" end
  return real
end

-- Copy one source path into the worktree. The source must resolve inside the
-- source checkout through every component, not only the last (`link/id_rsa`
-- with `link -> /elsewhere` is refused), and the destination must resolve
-- inside the worktree.
local function copy_path(src_root, dst_root, rel, acc)
  local src = src_root .. "/" .. rel
  local st = uv.fs_lstat(src)
  if not st then acc.skipped[#acc.skipped + 1] = { path = rel, why = "missing" }; return end
  local real = uv.fs_realpath(src)
  if not real then acc.skipped[#acc.skipped + 1] = { path = rel, why = "dangling symlink" }; return end
  if not inside(src_root, real) then
    acc.skipped[#acc.skipped + 1] = { path = rel, why = "symlink leaves the source checkout" }
    return
  end
  if st.type == "link" or real ~= src then
    st = uv.fs_stat(real)
    src = real
    if not st then acc.skipped[#acc.skipped + 1] = { path = rel, why = "dangling symlink" }; return end
  end
  local dst = dst_root .. "/" .. rel
  if st.type == "directory" then
    local h = uv.fs_scandir(src)
    while h do
      local name = uv.fs_scandir_next(h)
      if not name then break end
      if name ~= ".git" then copy_path(src_root, dst_root, rel .. "/" .. name, acc) end
    end
    return
  end
  if st.type ~= "file" then acc.skipped[#acc.skipped + 1] = { path = rel, why = "not a regular file" }; return end
  if uv.fs_lstat(dst) then acc.skipped[#acc.skipped + 1] = { path = rel, why = "exists in the worktree" }; return end
  if acc.files >= M.COPY_MAX_FILES or acc.bytes + st.size > M.COPY_MAX_BYTES then
    acc.skipped[#acc.skipped + 1] = { path = rel, why = "copy limit reached" }; return
  end
  local parent, why = dst_parent(acc.wt_real, dst)
  if not parent then acc.skipped[#acc.skipped + 1] = { path = rel, why = why }; return end
  local ok, e = uv.fs_copyfile(src, parent .. "/" .. dst:match("([^/]+)$"), { excl = true, ficlone = true })
  if not ok then acc.skipped[#acc.skipped + 1] = { path = rel, why = tostring(e) }; return end
  acc.files, acc.bytes = acc.files + 1, acc.bytes + st.size
  acc.copied[#acc.copied + 1] = rel
end

-- Expand a trailing-component glob (`config/*.json`) against the source.
local function expand(src_root, rel)
  if not rel:find("[*?]") then return { rel } end
  local dir, pat = rel:match("^(.*)/([^/]+)$")
  if not dir then dir, pat = "", rel end
  if dir:find("[*?]") then return {} end
  local lpat = "^" .. pat:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".") .. "$"
  local out = {}
  local h = uv.fs_scandir(dir == "" and src_root or (src_root .. "/" .. dir))
  while h do
    local name = uv.fs_scandir_next(h)
    if not name then break end
    if name:match(lpat) then out[#out + 1] = (dir == "" and name) or (dir .. "/" .. name) end
  end
  table.sort(out)
  return out
end

-- copy_ignored(src_repo, worktree, list) -> {copied={rel...}, skipped={{path,why}...}}
function M.copy_ignored(src_repo, worktree, list)
  local acc = { copied = {}, skipped = {}, files = 0, bytes = 0, wt_real = uv.fs_realpath(worktree) }
  local src_root = TS().canon(src_repo)
  for _, entry in ipairs(type(list) == "table" and list or {}) do
    local rel = safe_rel(entry)
    if not rel then
      acc.skipped[#acc.skipped + 1] = { path = tostring(entry), why = "not a relative path inside the repo" }
    else
      for _, r in ipairs(expand(src_root, rel)) do copy_path(src_root, worktree, r, acc) end
    end
  end
  return { copied = acc.copied, skipped = acc.skipped, bytes = acc.bytes }
end

-- prepare(row) -> meta.bootstrap table | nil. The synchronous part, called by
-- threadstore.create_worktree: ignored files copied, what is left recorded.
function M.prepare(row)
  local cfg = M.config(row.repo)
  if not cfg then return nil end
  local b = { at = os.time() }
  if cfg.copy then b.copy = M.copy_ignored(row.repo, row.cwd, cfg.copy) end
  if cfg.build_seed ~= nil then
    b.ignored = { build_seed = "build trees are never copied (stale dependency records); use ccache" }
  end
  if type(cfg.setup) == "string" then b.pending = true end
  if type(cfg.setup) == "string" then
    b.setup = { state = setup_trusted(row.repo, cfg) and "trusted" or "untrusted", cmd = cfg.setup }
  end
  return b
end

-- ---- trust ---------------------------------------------------------------------
local function digest(s)
  local okh, h = pcall(require, "hash_c")
  if okh and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return tostring(#s) .. ":" .. s
end
local function trust_key(repo) return "threads.setup_trust:" .. TS().canon(repo) end

function M.trusted(repo, cmd)
  local ok, v = pcall(bog.store.kv_get, trust_key(repo))
  return ok and v ~= nil and v == digest(cmd)
end

function M.trust(repo, cmd)
  return bog.store.kv_set(trust_key(repo), digest(cmd))
end

-- ---- setup ---------------------------------------------------------------------
-- on_path(name) -> absolute path | nil
local function on_path(name)
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    local p = dir .. "/" .. name
    local st = uv.fs_stat(p)
    if st and st.type == "file" and uv.fs_access(p, "X") then return p end
  end
  return nil
end

-- setup_env(row, cfg) -> env, ccache_state ("on" | "missing" | nil)
local function setup_env(row, cfg)
  local env = {}
  local okuv, t = pcall(uv.os_environ)
  if okuv and type(t) == "table" then for k, v in pairs(t) do env[k] = tostring(v) end end
  env.BOGGART_THREAD_ID = row.id
  env.BOGGART_SOURCE_REPO = row.repo
  env.BOGGART_WORKTREE = row.cwd
  -- without ccache on PATH a launcher would break the configure: the build
  -- runs cold instead, and the result says so
  if cfg.ccache == true and not on_path("ccache") then return env, "missing" end
  if cfg.ccache == true then
    env.CCACHE_BASEDIR = row.cwd
    env.CCACHE_NOHASHDIR = "true"
    env.CMAKE_C_COMPILER_LAUNCHER = env.CMAKE_C_COMPILER_LAUNCHER or "ccache"
    env.CMAKE_CXX_COMPILER_LAUNCHER = env.CMAKE_CXX_COMPILER_LAUNCHER or "ccache"
    return env, "on"
  end
  return env
end

function M.log_path(id) return (bog.userdir or ".") .. "/threads/" .. id .. "/setup.log" end

-- run_bootstrap(id, {confirmed, trust, retry, on_done}) -> result | nil, code, why
-- Runs setup (once). With on_done the work runs
-- as a background scheduler actor and on_done(result | nil, code, why) gets
-- the answer; the call returns {pending=true}. A failed setup leaves the
-- thread in state setup_failed with the output in setup.log.
function M.run_bootstrap(id, opts)
  opts = opts or {}
  local row = TS().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  if not row.cwd or sys.stat(row.cwd) ~= "dir" then return nil, "conflict", "the thread has no worktree" end
  local cfg = M.config(row.repo)
  if not cfg then return { nothing = true } end
  local meta = type(row.meta) == "table" and row.meta or {}
  local b = type(meta.bootstrap) == "table" and meta.bootstrap or {}
  local want_setup = type(cfg.setup) == "string" and cfg.setup:find("%S") ~= nil
  local trusted = want_setup and (opts.confirmed or setup_trusted(row.repo, cfg))
  if want_setup and opts.trust and opts.confirmed then M.trust(row.repo, cfg.setup) end
  local function work()
    local res = {}
    if cfg.build_seed ~= nil then
      res.ignored = { build_seed = "build trees are never copied (stale dependency records); use ccache" }
    end
    local ok_all = true
    if want_setup and b.setup_done then
      res.setup = { state = "done_before" }
    elseif want_setup and not trusted then
      res.setup = { state = "untrusted", cmd = cfg.setup }
      emit("thread:setup_untrusted", { thread_id = row.id, cmd = cfg.setup })
    elseif want_setup then
      local log = M.log_path(row.id)
      sys.mkdir_p(log:match("^(.*)/[^/]+$"))
      local t0 = uv.hrtime()
      local env, cc = setup_env(row, cfg)
      res.ccache = cc
      local okr, r = pcall(run, { cmd = cfg.setup, cwd = row.cwd, env = env,
        timeout_s = tonumber(cfg.setup_timeout) or M.SETUP_TIMEOUT, out_path = log,
        tag = "threadlife:setup:" .. row.id })
      local secs = (uv.hrtime() - t0) / 1e9
      local code = okr and type(r) == "table" and r.code or -1
      local okrun = okr and type(r) == "table" and r.code == 0 and not r.timed_out
      res.setup = { state = okrun and "ok" or "failed", code = code, secs = secs, log = log,
        timed_out = okr and type(r) == "table" and r.timed_out or nil }
      if not okrun then
        ok_all = false
        local f = io.open(log, "rb")
        local text = f and f:read("a") or tostring(r)
        if f then f:close() end
        res.setup.tail = text:sub(-2000)
      end
      b.setup_done = true     -- runs once, pass or fail; a retry is explicit
    end
    b.pending, b.last = false, res
    local cur = TS().get(row.id) or row
    local m = type(cur.meta) == "table" and cur.meta or {}
    m.bootstrap = b
    local fields = { meta = m }
    if not ok_all then fields.state = "setup_failed" end
    TS().set(row.id, fields)
    emit(ok_all and "thread:bootstrapped" or "thread:setup_failed", { thread_id = row.id, result = res })
    if not ok_all then return nil, "internal", "setup failed (exit " .. tostring(res.setup.code) .. "); see "
      .. tostring(res.setup.log) end
    return res
  end
  if opts.retry then b.setup_done = nil end
  if opts.on_done then
    local sched = (bog and bog.sched) or require("sched")
    sched.add("threadlife:bootstrap:" .. row.id .. ":" .. tostring(uv.hrtime()), coroutine.create(function()
      local okw, r, c, w = pcall(work)
      if not okw then r, c, w = nil, "internal", tostring(r) end
      pcall(opts.on_done, r, c, w)
    end), { background = true })
    return { pending = true }
  end
  return work()
end

-- Same async shape for gc and cleanup on the serve loop.
function M.async(fn, on_done, name)
  local sched = (bog and bog.sched) or require("sched")
  sched.add("threadlife:" .. (name or "op") .. ":" .. tostring(uv.hrtime()), coroutine.create(function()
    local okw, r, c, w = pcall(require("ship").offloop, fn)
    if not okw then r, c, w = nil, "internal", tostring(r) end
    pcall(on_done, r, c, w)
  end), { background = true })
  return { pending = true }
end

return M
