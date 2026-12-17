-- integrate.lua -- the integrate step (BSWARM-22): merge finished thread
-- branches onto a base in a scratch worktree, report what conflicts, and only
-- on an explicit approve move the base to the result.
--
--   plan{repo, base, branches, strategy="merge", keep?}  -> report | nil, code, why
--   apply{repo, base, branches, approve, confirmed, strategy?} -> report | nil, code, why
--   cleanup(path)                                        -> true | nil, code, why
--
-- report = { repo, base, base_sha, strategy, worktree (nil once removed),
--            branches = { {name, sha, state = merged|up_to_date|conflict|missing|skipped,
--                          conflicts = {paths}} },
--            merged, conflicted, clean, result_sha, timed_out?, applied? }
--
-- How it runs:
--   * every git call is a proc child through ship.run_git: an argv (a branch
--     name is data), a deadline, and under a coroutine it yields, so the serve
--     keeps answering while a merge runs. Call plan and apply from an actor
--     (threadlife.async, or the CLI's scheduler actor).
--   * the scratch worktree is detached at the base's sha under
--     $BOGGART_HOME/worktrees/integrate/, never the user's checkout. Each
--     branch is merged in turn (--no-ff, one merge commit per branch); a
--     conflicting branch is listed with its conflicting paths, the merge is
--     aborted, and the next branch goes on from where the last clean merge left
--     the tree. The worktree is removed at the end (keep=true leaves it for a
--     look, cleanup(path) removes it later).
--   * apply integrates again from scratch (nothing stale from an earlier
--     plan), and changes the base only when approve is true, every branch
--     merged clean and the base has not moved since the run began. When the
--     base is checked out somewhere, that checkout is fast-forwarded only if
--     it has no uncommitted changes; otherwise it is refused, naming the
--     worktree. When it is not checked out, the ref moves with update-ref and
--     the old sha as a guard.
--   * the base move is decided by perm as the git commands it amounts to
--     (threadops.gate): a deny refuses, an ask needs confirmed.
--
-- Codes: bad_request, not_found, forbidden, confirm_required, conflict,
-- internal.
local M = {}

M.STRATEGIES = { merge = true }
M.MAX_BRANCHES = 50
M.MERGE_TIMEOUT = 300         -- seconds for one merge
-- seconds for the whole run (every wait has a deadline): branches not reached
-- by then are reported `skipped` and the run is not clean, so nothing moves
M.DEADLINE = 1800
M.IDENT_NAME, M.IDENT_EMAIL = "Boggart integrate", "integrate@boggart.invalid"

local function TS() return require("threadstore") end
local function ship() return require("ship") end

local function trim(s) return (tostring(s or ""):gsub("%s+$", "")) end

-- git(dir, args, timeout) -> trimmed out, code | nil, -1, why
local function git(dir, args, timeout)
  local out, code = ship().run_git(dir, args, timeout)
  if out == nil then return nil, -1, tostring(code) end
  return trim(out), code
end

local function sha_of(dir, ref)
  local out, code = git(dir, { "rev-parse", "--verify", "--quiet", ref .. "^{commit}" })
  if code == 0 and out and out:match("^%x+$") then return out end
  return nil
end

function M.root() return TS().worktrees_root() .. "/integrate" end

local function inside_root(path)
  local root = TS().canon(M.root())
  local c = type(path) == "string" and TS().canon(path) or ""
  return c:sub(1, #root + 1) == root .. "/" and not c:find("/%.%./") and not c:find("/%.%.$")
end

local function valid(o)
  if type(o) ~= "table" then return nil, "bad_request", "integrate needs {repo, base, branches}" end
  if type(o.repo) ~= "string" or o.repo == "" then return nil, "bad_request", "`repo` required" end
  if sys.stat(o.repo) ~= "dir" then return nil, "not_found", "no directory " .. o.repo end
  local S = require("threadsource")
  if not S.valid_branch(o.base) then return nil, "bad_request", "`base` must be a branch name" end
  if type(o.branches) ~= "table" or #o.branches == 0 then return nil, "bad_request", "`branches` must list at least one branch" end
  if #o.branches > M.MAX_BRANCHES then return nil, "bad_request", "at most " .. M.MAX_BRANCHES .. " branches" end
  local seen = {}
  for _, b in ipairs(o.branches) do
    if not S.valid_branch(b) then return nil, "bad_request", "not a branch name: " .. tostring(b) end
    if b == o.base then return nil, "bad_request", "the base " .. b .. " cannot be one of the branches" end
    if seen[b] then return nil, "bad_request", "branch listed twice: " .. b end
    seen[b] = true
  end
  local strategy = o.strategy or "merge"
  if not M.STRATEGIES[strategy] then return nil, "bad_request", "`strategy` must be merge" end
  return strategy
end

-- remove a scratch worktree (and prune git's record of it)
local function remove_worktree(repo, path)
  local out, code = git(repo, { "worktree", "remove", "--force", path })
  if code ~= 0 and sys.stat(path) then return nil, "git worktree remove: " .. tostring(out) end
  git(repo, { "worktree", "prune" })
  return true
end

-- run(o) -> report (worktree still there) | nil, code, why
local function run(o)
  local strategy, c0, w0 = valid(o)
  if not strategy then return nil, c0, w0 end
  local top, tcode = git(o.repo, { "rev-parse", "--show-toplevel" })
  if tcode ~= 0 or not top or top == "" then return nil, "bad_request", "not a git repository: " .. o.repo end
  local repo = TS().canon(top)
  local base_sha = sha_of(repo, "refs/heads/" .. o.base)
  if not base_sha then return nil, "not_found", "no branch " .. o.base end
  local report = { repo = repo, base = o.base, base_sha = base_sha, strategy = strategy, branches = {},
    merged = 0, conflicted = 0 }
  local stamp = os.date("!%Y%m%dT%H%M%S") .. "-" .. string.format("%06x", math.random(0, 0xffffff))
  local path = M.root() .. "/" .. (repo:match("([^/]+)$") or "repo") .. "-" .. stamp
  sys.mkdir_p(M.root())
  local out, code = git(repo, { "worktree", "add", "--detach", "--quiet", path, base_sha })
  if code ~= 0 then return nil, "internal", "git worktree add: " .. tostring(out) end
  report.worktree = TS().canon(path)
  -- an identity for the merge commits only when the repo has none
  local ident = {}
  local email = git(repo, { "config", "--get", "user.email" })
  if not email or email == "" then
    ident = { "-c", "user.name=" .. M.IDENT_NAME, "-c", "user.email=" .. M.IDENT_EMAIL }
  end
  local t0 = os.time()
  for _, b in ipairs(o.branches) do
    local e = { name = b, conflicts = {} }
    report.branches[#report.branches + 1] = e
    e.sha = sha_of(repo, "refs/heads/" .. b)
    local left = M.DEADLINE - (os.time() - t0)
    if left <= 0 then
      e.state, e.error = "skipped", "the integrate deadline (" .. M.DEADLINE .. "s) passed first"
      report.timed_out = true
    elseif not e.sha then
      e.state = "missing"
    else
      local _, anc = git(path, { "merge-base", "--is-ancestor", e.sha, "HEAD" })
      if anc == 0 then
        e.state = "up_to_date"
      else
        local args = {}
        for _, a in ipairs(ident) do args[#args + 1] = a end
        for _, a in ipairs({ "merge", "--no-ff", "--no-edit", "-m", "Integrate " .. b .. " into " .. o.base, e.sha }) do
          args[#args + 1] = a
        end
        local mout, mcode = git(path, args, math.min(M.MERGE_TIMEOUT, left))
        if mcode == 0 then
          e.state = "merged"
          report.merged = report.merged + 1
        else
          e.state = "conflict"
          report.conflicted = report.conflicted + 1
          local files = git(path, { "diff", "--name-only", "--diff-filter=U" })
          for f in tostring(files or ""):gmatch("[^\n]+") do e.conflicts[#e.conflicts + 1] = f end
          if #e.conflicts == 0 then e.error = require("threadsource").clean(tostring(mout), 500) end
          git(path, { "merge", "--abort" })
          git(path, { "reset", "--hard", "--quiet", "HEAD" })
        end
      end
    end
  end
  report.result_sha = sha_of(path, "HEAD")
  local missing = 0
  for _, e in ipairs(report.branches) do
    if e.state == "missing" or e.state == "skipped" then missing = missing + 1 end
  end
  report.clean = report.conflicted == 0 and missing == 0
  return report
end

local function finish(report, keep)
  if report.worktree and not keep then
    local okr, why = remove_worktree(report.repo, report.worktree)
    if okr then report.worktree = nil else report.cleanup_error = why end
  end
  return report
end

-- plan(o): the integration, reported; nothing outside the scratch worktree
-- changes (the user's refs, index and files stay as they were)
function M.plan(o)
  local report, c, w = run(o)
  if not report then return nil, c, w end
  return finish(report, o.keep == true)
end

-- where `branch` is checked out: the worktree path, or nil
local function checked_out(repo, branch)
  local out, code = git(repo, { "worktree", "list", "--porcelain" })
  if code ~= 0 then return nil end
  local cur
  for l in tostring(out):gmatch("[^\n]+") do
    local p = l:match("^worktree (.+)$")
    if p then cur = p end
    if l == "branch refs/heads/" .. branch then return cur end
  end
  return nil
end

-- the perm commands an apply amounts to
function M.apply_commands(o)
  return { "git merge --ff-only  # integrate " .. table.concat(o.branches or {}, " ") .. " into " .. tostring(o.base),
    "git update-ref refs/heads/" .. tostring(o.base) }
end

function M.apply(o)
  o = o or {}
  if o.approve ~= true then
    -- without approve an apply is a plan: the report, nothing moved
    local report, c, w = M.plan(o)
    if not report then return nil, c, w end
    report.applied = false
    report.note = "not applied: pass approve to move " .. tostring(o.base)
    return report
  end
  local strategy, c0, w0 = valid(o)
  if not strategy then return nil, c0, w0 end
  local okg, gcode, gwhy = require("threadops").gate(M.apply_commands(o), o.confirmed == true)
  if not okg then return nil, gcode, gwhy end
  local report, c, w = run(o)
  if not report then return nil, c, w end
  local function refuse(code, why)
    finish(report, false)
    report.applied = false
    return nil, code, why, report
  end
  if not report.clean then
    local names = {}
    for _, e in ipairs(report.branches) do
      if e.state == "conflict" or e.state == "missing" or e.state == "skipped" then names[#names + 1] = e.name .. " (" .. e.state .. ")" end
    end
    return refuse("conflict", "not applied: " .. table.concat(names, ", "))
  end
  if report.merged == 0 then
    finish(report, false)
    report.applied = false
    report.note = "nothing to apply: every branch is already in " .. o.base
    return report
  end
  local now = sha_of(report.repo, "refs/heads/" .. o.base)
  if now ~= report.base_sha then
    return refuse("conflict", o.base .. " moved while integrating (" .. tostring(report.base_sha):sub(1, 12)
      .. " -> " .. tostring(now):sub(1, 12) .. ")")
  end
  local wt = checked_out(report.repo, o.base)
  if wt then
    local dirty = git(wt, { "status", "--porcelain", "--untracked-files=no" })
    if dirty == nil or dirty ~= "" then
      return refuse("conflict", o.base .. " is checked out with uncommitted changes in " .. wt
        .. "; commit or stash them, or check out another branch there")
    end
    local out, code = git(wt, { "merge", "--ff-only", "--quiet", report.result_sha })
    if code ~= 0 then return refuse("conflict", "git merge --ff-only in " .. wt .. ": " .. tostring(out)) end
    report.applied = { how = "ff", worktree = wt, from = report.base_sha, to = report.result_sha }
  else
    local out, code = git(report.repo, { "update-ref", "-m", "boggart integrate", "refs/heads/" .. o.base,
      report.result_sha, report.base_sha })
    if code ~= 0 then return refuse("conflict", "git update-ref: " .. tostring(out)) end
    report.applied = { how = "update-ref", from = report.base_sha, to = report.result_sha }
  end
  if bog and bog.events and bog.events.emit then
    pcall(bog.events.emit, "integrate:applied", { repo = report.repo, base = o.base,
      from = report.base_sha, to = report.result_sha, branches = o.branches })
  end
  return finish(report, false)
end

-- cleanup(path): remove a worktree a plan kept (keep=true)
function M.cleanup(path, repo)
  if not inside_root(path) then return nil, "forbidden", "not an integrate worktree: " .. tostring(path) end
  if not sys.stat(path) then return true end
  local common = repo
  if not common then
    local out, code = git(path, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
    if code ~= 0 then return nil, "internal", "not a worktree: " .. tostring(out) end
    common = out:gsub("/%.git/?$", "")
  end
  local okr, why = remove_worktree(common, path)
  if not okr then return nil, "internal", why end
  return true
end

return M
