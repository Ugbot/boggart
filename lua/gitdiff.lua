-- gitdiff.lua -- thread diffs as proc children, for callers on the serve loop.
--
-- review.lua answers the same questions through lgit (src/lgit.c), which runs
-- git on its own private loop: a caller on the serve loop blocks until git
-- answers. Here every git step is a proc child (lua/proc.lua) with a deadline,
-- so inside a scheduler actor the loop keeps serving while git works
-- (BMUX-130 #5598; every wait has a deadline: ben-2026-11-25-1).
--
--   gitdiff.snapshot(cwd)               the worktree (untracked included, ignored
--                                       not) as a tree, via a throwaway index
--   gitdiff.thread(t, opts)             review.thread's result: the worktree vs
--                                       the merge-base of t.base and HEAD
--   gitdiff.uncommitted(t, opts)        review.uncommitted's result
--   gitdiff.start(fn, on_done, name)    run fn() on a background actor;
--                                       on_done(res | nil, why) hears the end
--
-- The shapes are review.lua's (files, added, removed, patch, truncated), so a
-- client cannot tell which path answered. Every child gets ship.quiet_env(): no
-- inherited GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE.
local M = {}

M.TIMEOUT_S = 60          -- per git command
M.DEFAULT_MAX_BYTES = 262144

local GLOBAL = { "--no-pager", "--literal-pathspecs", "-c", "core.quotepath=false",
                 "-c", "diff.noprefix=false", "-c", "diff.mnemonicprefix=false" }
local DIFF = { "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "-M" }

-- git(cwd, args, env?) -> out | nil, why
local function git(cwd, args, env)
  local argv = { "git" }
  for _, a in ipairs(GLOBAL) do argv[#argv + 1] = a end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local okp, r = pcall(require("proc").run, { argv = argv, cwd = cwd, timeout_s = M.TIMEOUT_S,
    env = env or require("ship").quiet_env() })
  if not okp then return nil, "git could not start: " .. tostring(r) end
  if r.timed_out then return nil, "git " .. tostring(args[1]) .. " timed out after " .. M.TIMEOUT_S .. "s (killed)" end
  if r.code ~= 0 then return nil, ((r.out or "") ~= "" and r.out or ("git exited " .. tostring(r.code))) end
  return r.out or ""
end
M.git = git

local function trim(s) return (tostring(s or ""):gsub("%s+$", "")) end

local function diff_args(extra)
  local a = {}
  for _, x in ipairs(DIFF) do a[#a + 1] = x end
  for _, x in ipairs(extra) do a[#a + 1] = x end
  return a
end

-- snapshot(cwd) -> tree sha | nil, why. Touches neither the index nor a ref.
local snap_seq = 0
function M.snapshot(cwd)
  local gitpath, gerr = git(cwd, { "rev-parse", "--git-path", "boggart-snap" })
  if not gitpath then return nil, gerr end
  gitpath = trim(gitpath)
  if gitpath:sub(1, 1) ~= "/" and not gitpath:match("^%a:[/\\]") then gitpath = cwd .. "/" .. gitpath end
  snap_seq = snap_seq + 1
  local idx = gitpath .. "-" .. tostring(require("uv").os_getpid()) .. "-d" .. snap_seq
  os.remove(idx)
  local env = require("ship").quiet_env()
  env.GIT_INDEX_FILE = idx
  local tree, why
  local head = git(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  local okr, rerr = true, nil
  if head then okr, rerr = git(cwd, { "read-tree", trim(head) }, env) end
  if not okr then why = rerr
  else
    local oka, aerr = git(cwd, { "add", "-A", "--", "." }, env)
    if not oka then why = aerr else tree, why = git(cwd, { "write-tree" }, env) end
  end
  os.remove(idx); os.remove(idx .. ".lock")
  tree = tree and trim(tree)
  if not tree or not tree:match("^%x+$") then return nil, "snapshot failed: " .. tostring(why) end
  return tree
end

-- files + totals between two tree-ish revs (review.lua's parsers)
local function stat_between(cwd, from, to)
  local review = require("review")
  local ns, err = git(cwd, diff_args({ "--numstat", "-z", from, to }))
  if not ns then return nil, "numstat failed: " .. tostring(err) end
  local st, err2 = git(cwd, diff_args({ "--name-status", "-z", from, to }))
  if not st then return nil, "name-status failed: " .. tostring(err2) end
  local status_of = review.parse_name_status(st)
  local files, added, removed = {}, 0, 0
  for _, e in ipairs(review.parse_numstat(ns)) do
    local s = status_of[e.path]
    files[#files + 1] = { path = e.path, old_path = e.old_path or (s and s.old_path),
      status = s and s.status or "M", added = e.added, removed = e.removed, binary = e.binary }
    added, removed = added + e.added, removed + e.removed
  end
  return files, added, removed
end

local function with_patch(res, cwd, from, to, opts)
  if opts.stat_only then return res end
  local patch, err = git(cwd, diff_args({ from, to }))
  if not patch then return nil, "diff failed: " .. tostring(err) end
  res.patch, res.truncated = require("review").cut(patch, opts.max_bytes or M.DEFAULT_MAX_BYTES)
  return res
end

-- a caller's base: one commit-ish that cannot be read as an option
local function resolve(cwd, rev)
  if type(rev) ~= "string" or rev == "" or rev:sub(1, 1) == "-" or rev:find("[%c%s]") then
    return nil, "base " .. string.format("%q", tostring(rev)) .. " is not a usable revision"
  end
  local sha = git(cwd, { "rev-parse", "--verify", "-q", "--end-of-options", rev .. "^{commit}" })
  sha = sha and trim(sha)
  if not sha or not sha:match("^%x+$") then return nil, "base " .. string.format("%q", rev) .. " is not a commit" end
  return sha
end

-- thread(t, opts) -> review.thread's shape | nil, why
function M.thread(t, opts)
  opts = opts or {}
  if type(t) ~= "table" or type(t.base) ~= "string" then return nil, "review: thread has no base" end
  local cwd = t.cwd or "."
  local base, eb = resolve(cwd, t.base)
  if not base then return nil, "review: " .. eb end
  local head, eh = git(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  if not head then return nil, "review: no HEAD: " .. tostring(eh) end
  head = trim(head)
  local mb, em = git(cwd, { "merge-base", base, head })
  if not mb then return nil, "review: no merge-base of " .. t.base .. " and HEAD: " .. tostring(em) end
  mb = trim(mb)
  local tree, et = M.snapshot(cwd)
  if not tree then return nil, "review: " .. tostring(et) end
  local files, added, removed = stat_between(cwd, mb, tree)
  if not files then return nil, "review: " .. tostring(added) end
  local br = git(cwd, { "symbolic-ref", "-q", "--short", "HEAD" })
  local res = { thread_id = t.id, cwd = cwd, base = t.base, merge_base = mb, head_sha = head,
    branch = br and trim(br) or nil, files = files, added = added, removed = removed }
  local r, err = with_patch(res, cwd, mb, tree, opts)
  if not r then return nil, "review: " .. tostring(err) end
  return r
end

-- uncommitted(t, opts) -> review.uncommitted's shape | nil, why
function M.uncommitted(t, opts)
  opts = opts or {}
  local cwd = (type(t) == "table" and t.cwd) or "."
  local head, eh = git(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  if not head then return nil, "review: no HEAD: " .. tostring(eh) end
  head = trim(head)
  local tree, et = M.snapshot(cwd)
  if not tree then return nil, "review: " .. tostring(et) end
  local files, added, removed = stat_between(cwd, head, tree)
  if not files then return nil, "review: " .. tostring(added) end
  local br = git(cwd, { "symbolic-ref", "-q", "--short", "HEAD" })
  local res = { thread_id = t.id, cwd = cwd, base = "HEAD", head_sha = head, branch = br and trim(br) or nil,
    files = files, added = added, removed = removed }
  local r, err = with_patch(res, cwd, head, tree, opts)
  if not r then return nil, "review: " .. tostring(err) end
  return r
end

-- start(fn, on_done, name) -> true. fn runs on a scheduler actor, where each
-- proc child yields to the loop; on_done(res | nil, why) runs when it ends.
-- Off a scheduler (a plain script) fn simply runs now.
local seq = 0
function M.start(fn, on_done, name)
  local sched = (bog and bog.sched) or require("sched")
  seq = seq + 1
  local function body()
    local okc, res, why = pcall(fn)
    if not okc then res, why = nil, tostring(res) end
    if on_done then pcall(on_done, res, why) end
  end
  if not (sched and sched.add) then body(); return true end
  sched.add("gitdiff:" .. tostring(name or "diff") .. ":" .. seq, coroutine.create(body), { background = true })
  return true
end

return M
