-- ship.lua -- the core ship verbs: commit and push, argv-only.
--
-- One place every surface calls to ship work: the REPL's /commit and /push
-- (lua/gitcmd.lua), the model's `commit` and `push` tools (lua/tools.lua), and
-- later the serve routes a remote surface drives. Every git call is an argv
-- child on the event loop (lua/proc.lua): no shell, so a commit message or a
-- branch name is data, never a command; and never the C git.run, which waits
-- on a private loop with no timeout. Under the cooperative scheduler a git
-- call yields "proc" while it runs, so a push to a slow or silent remote does
-- not freeze every other agent, and each call has a timeout after which the
-- child's process group is killed (TIMEOUT_S for local git, NET_TIMEOUT_S for
-- push and ls-remote; a caller may pass timeout_s for the network ones).
--
-- Policy lives here, not in the callers:
--   - a commit needs a branch: a detached HEAD is refused, so work is never
--     committed somewhere nobody can find it;
--   - an empty commit is refused with nil, "nothing to commit";
--   - an agent (agent_id or thread_id set) may not push to the remote's
--     default branch unless the caller says allow_default. A human at the
--     REPL does; a model tool never can. The destination is resolved from
--     the refspec first (see ship.push), so "refs/heads/main", "HEAD:main"
--     or "+main" do not get around it;
--   - plan=true returns the exact argv that would run, and runs nothing
--     that changes the repository.
--
-- Permission is the CALLER's business. These functions never ask: the model
-- tools are gated by perm (perm.GATED.commit/push), and a human-started call
-- is the human's own action.
--
-- Both verbs return a result table, or nil and a reason.
local M = {}

M.TIMEOUT_S = 60       -- local git: add, commit, rev-parse, status
M.NET_TIMEOUT_S = 120  -- git push and ls-remote (the old /push used 120 too)

-- half_made(out, code): git died because it listed the worktrees while another
-- `git worktree add` had made its entry and not yet filled it (src/lgit.c,
-- half_made_worktree, has the whole story). Two agents that start at once do
-- this to each other; a moment later the same command works. An add that makes
-- a branch may have made it before it died: add_worktree below sees to that.
M.HALF_MADE_TRIES = 6
local function half_made(out, code)
  if code == 0 or type(out) ~= "string" then return false end
  for l in out:gmatch("[^\n]+") do if l:find("/worktrees/[^\n]*/commondir: ") then return true end end
  return false
end
function M.half_made_wait(tries)
  local ms = 5 << tries   -- 310 ms in all
  if coroutine.isyieldable() then require("proc").sleep(ms / 1000) else require("uv").sleep(ms) end
end
local function adds_branch(args)
  if args[1] ~= "worktree" or args[2] ~= "add" then return false end
  for i = 3, #args do if args[i] == "-b" or args[i] == "-B" then return true end end
  return false
end

-- The argv runner, a seam for tests: run(dir, {args...}, timeout_s) ->
-- output, exit_code (output is stdout and stderr merged), or nil, reason when
-- git timed out (and was killed) or could not start. proc.run yields between
-- polls under a coroutine and blocks on the loop off one; either way the
-- timeout bounds it.
--
-- net (push, ls-remote) adds the network child's environment and an optional
-- tag: net = { tag = "..." }. See M.net_env. raw keeps stderr out of the
-- output of a git that succeeded.
function M.run_git(dir, args, timeout_s, net, raw)
  local argv = { "git" }
  for _, v in ipairs(args) do argv[#argv + 1] = v end
  local timeout = tonumber(timeout_s) or M.TIMEOUT_S
  -- never the serve's GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE: a child that
  -- inherits them acts on another repository (BMUX-130, BMUX-237)
  local spec = { argv = argv, cwd = dir, timeout_s = timeout, env = M.git_env(), split_err = raw or nil }
  if net then spec.env, spec.tag = M.net_env(dir), net.tag end
  local okp, r
  for tries = 1, M.HALF_MADE_TRIES do
    okp, r = pcall(require("proc").run, spec)
    if not okp then return nil, "git could not start: " .. tostring(r) end
    if tries == M.HALF_MADE_TRIES or adds_branch(args) or not half_made(r.out, r.code) then break end
    M.half_made_wait(tries)
  end
  if r.timed_out then
    return nil, string.format("git %s timed out after %gs (killed)", tostring(args[1]), timeout)
  end
  if r.code == -1 and (r.out or "") == "" then return nil, "git could not start" end
  return r.out or "", r.code
end

-- git_any(dir, args, timeout_s, raw) -> out, code: the shape of the C git.run
-- (output, exit code). Inside an actor that asked for it (offloop: gc,
-- cleanup, the auto cleanup, a revert) the call is a proc child through
-- run_git, so it yields while git runs and is killed at its deadline, and the
-- serve loop keeps serving (every wait has a deadline: ben-2026-11-25-1,
-- BMUX-237). Anywhere else it is the C git.run: inline in a route handler (a
-- loop callback cannot yield), on the threadpool from a scheduler actor
-- (lua/work.lua), and inline again inside work.atomic, which a turn's
-- begin/end use because they must not let another turn in between.
-- A git that did not finish comes back as (reason, -1). raw keeps the output's
-- last line ends, which a patch needs, and leaves git's warnings out of it.
local offloop = setmetatable({}, { __mode = "k" })

-- offloop(fn, ...) -> fn's results. Runs fn with git_any off the loop for
-- the current coroutine (and nested calls in it).
function M.offloop(fn, ...)
  local co, main = coroutine.running()
  if main or not coroutine.isyieldable() then return fn(...) end
  local was = offloop[co]
  offloop[co] = true
  local res = table.pack(pcall(fn, ...))
  offloop[co] = was
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

function M.is_offloop()
  local co, main = coroutine.running()
  return not main and offloop[co] == true and coroutine.isyieldable()
end

function M.git_any(dir, args, timeout_s, raw)
  if M.is_offloop() then
    local out, code = M.run_git(dir, args, timeout_s, nil, raw)
    if out == nil then return tostring(code or "git did not finish"), -1 end
    -- the C git.run's shape exactly: trailing newlines dropped
    return raw and out or (out:gsub("[\r\n]+$", "")), code
  end
  return git.run(dir, args, raw and { raw = true } or nil)
end

local function trim(s) return (tostring(s or ""):gsub("%s+$", "")) end

-- The C git capability's compound calls, the same way: proc children with a
-- deadline inside an offloop actor, the C call anywhere else (BMUX-237).
-- snapshot_any(dir) -> tree | nil, why (the worktree, untracked included, as
-- a tree; neither the index nor a ref touched)
function M.snapshot_any(dir)
  if M.is_offloop() then return require("gitdiff").snapshot(dir) end
  return git.snapshot(dir)
end

-- current_branch_any(dir) -> name | nil (detached or not a repository)
function M.current_branch_any(dir)
  if M.is_offloop() then
    local out, code = M.run_git(dir, { "branch", "--show-current" })
    out = out and trim(out)
    if code ~= 0 or not out or out == "" then return nil end
    return out
  end
  return git.current_branch(dir)
end

-- drop_partial_add(dir, path, branch?): what a `git worktree add` killed at
-- its deadline may leave, the worktree (locked while git still fills it, so
-- forced twice) and the new branch; no thread row names them, so no gc would
-- find them. Only for a path where nothing stood before the add. No hooks: a
-- hook may be what hung.
local function drop_partial_add(dir, path, branch)
  local nohooks = "core.hooksPath=/dev/null"
  pcall(M.git_any, dir, { "-c", nohooks, "worktree", "remove", "--force", "--force", path })
  if branch then pcall(M.git_any, dir, { "-c", nohooks, "branch", "-D", branch }) end
end

-- add_worktree(dir, flags, path, ref, branch?) -> out, code. The caller has
-- checked that the branch is new, so one that is there after a half-made
-- failure is this add's own, and is checked out instead of made again.
local function add_worktree(dir, flags, path, ref, branch)
  local made, out, code = false, nil, nil
  local function branch_there()
    local _, c = M.git_any(dir, { "show-ref", "--verify", "--quiet", "refs/heads/" .. branch })
    return c == 0
  end
  for tries = 1, M.HALF_MADE_TRIES do
    local args = { "worktree", "add", table.unpack(flags) }
    if branch and not made then args[#args + 1] = "-b"; args[#args + 1] = branch end
    args[#args + 1] = path
    args[#args + 1] = made and branch or ref
    out, code = M.git_any(dir, args)
    if made or not branch or not half_made(out, code) then break end
    made = branch_there()
    if tries < M.HALF_MADE_TRIES then M.half_made_wait(tries) end
  end
  if made and code ~= 0 then pcall(M.git_any, dir, { "update-ref", "-d", "refs/heads/" .. branch }) end
  return out, code
end

-- worktree_add_any(dir, path, ref, branch?) -> true | nil, why: git.worktree_add's
-- policy (a valid, new branch; refused before git touches the filesystem, with
-- the same "invalid branch name:" / "branch exists:" messages)
function M.worktree_add_any(dir, path, ref, branch)
  if not M.is_offloop() then return git.worktree_add(dir, path, ref, branch) end
  ref = ref or "HEAD"
  if branch then
    local _, c1 = M.run_git(dir, { "check-ref-format", "--branch", branch })
    if branch == "" or branch:sub(1, 1) == "-" or c1 ~= 0 then return nil, "invalid branch name: " .. branch end
    local _, c2 = M.run_git(dir, { "show-ref", "--verify", "--quiet", "refs/heads/" .. branch })
    if c2 == 0 then return nil, "branch exists: " .. branch end
  end
  local fresh = sys.lstat(path) == nil
  local out, code = add_worktree(dir, {}, path, ref, branch)
  if code == -1 and fresh then drop_partial_add(dir, path, branch) end   -- git did not finish
  if code ~= 0 then return nil, "worktree add failed: " .. tostring(out) end
  return true
end

-- ---- checkout modes for a new worktree (BSWARM-89) --------------------------

-- check_worktree_modes(opts) -> true | nil, why: the shape of {cow, sparse,
-- submodules}, before anything touches the filesystem.
function M.check_worktree_modes(o)
  if o.cow ~= nil and type(o.cow) ~= "boolean" then return nil, "cow must be true or false" end
  if o.submodules ~= nil and type(o.submodules) ~= "boolean" then return nil, "submodules must be true or false" end
  if o.sparse ~= nil then
    if type(o.sparse) ~= "table" or #o.sparse == 0 or #o.sparse > 256 then
      return nil, "sparse must be a list of 1 to 256 directories"
    end
    for i, d in ipairs(o.sparse) do
      -- cone mode takes directories relative to the top; a leading '-' would
      -- read as an option, '..' or '/' would leave the tree
      if type(d) ~= "string" or d == "" or d:sub(1, 1) == "-" or d:sub(1, 1) == "/"
        or d:find("%.%.") or d:find("[%z\n\r\\]") then
        return nil, "sparse[" .. i .. "] must be a directory relative to the repository top"
      end
    end
    -- a sparse tree wants fewer files; cloning the whole checkout is the opposite
    if o.cow then return nil, "cow and sparse cannot be combined" end
  end
  return true
end

local function git_ok(dir, args, timeout_s)
  local out, code = M.git_any(dir, args, timeout_s)
  if code ~= 0 then return nil, "git " .. args[1] .. " failed: " .. tostring(out) end
  return out
end

-- Fill a --no-checkout worktree by cloning the source checkout's files
-- (copy-on-write: no file data is written) and then making it exactly the
-- base commit: tracked files the source changed or deleted are restored from
-- the index, untracked files are removed. Ignored files (build outputs,
-- dependency folders) are kept: they are why a clone is worth having.
local function clone_fill(source, path)
  if type(sys) ~= "table" or type(sys.clonefile) ~= "function" then
    return nil, "clonefile unavailable", "unsupported"
  end
  local names, lerr = sys.listdir(source)
  if not names then return nil, "list " .. source .. ": " .. tostring(lerr), "failed" end
  local made = {}
  for _, name in ipairs(names) do
    if name ~= ".git" then
      -- clonefile is one syscall per entry however deep the tree; it blocks
      -- for that call only, as the C git calls on this path already do
      local ok, why, code = sys.clonefile(source .. "/" .. name, path .. "/" .. name)
      if not ok then
        for _, m in ipairs(made) do pcall(sys.rmtree, m) end
        return nil, why, code
      end
      made[#made + 1] = path .. "/" .. name
    end
  end
  -- A submodule's checkout in the source points at the source's .git/modules;
  -- cloned here it would be a broken repository, so it goes. The submodules
  -- option initializes it properly.
  local tree = git_ok(path, { "ls-tree", "-r", "-z", "HEAD" })
  if not tree then return nil, "list the base tree", "failed" end
  for entry in tree:gmatch("[^%z]+") do
    local mode, p = entry:match("^(%d+) %a+ %x+\t(.+)$")
    if mode == "160000" and p then
      pcall(sys.rmtree, path .. "/" .. p)
      sys.mkdir_p(path .. "/" .. p)
    end
  end
  local ok, why = git_ok(path, { "read-tree", "HEAD" })
  if not ok then return nil, why, "failed" end
  -- exit 1 just means files differ from the base; checkout below fixes them
  M.git_any(path, { "update-index", "-q", "--refresh" })
  -- path checkout writes only entries whose stat does not match the index,
  -- so the cloned files stay shared
  ok, why = git_ok(path, { "checkout", "-q", "--", "." })
  if not ok then return nil, why, "failed" end
  -- -ff: an untracked nested repository the source held goes too
  ok, why = git_ok(path, { "clean", "-ffdq" })
  if not ok then return nil, why, "failed" end
  return true
end

-- worktree_open(dir, path, ref, branch?, opts?) -> info | nil, why
-- worktree_add_any with checkout modes. opts:
--   cow = true         clone the source checkout (opts.source, its top) copy-on-write
--                      (APFS); where cloning is unsupported, a normal checkout,
--                      with the reason in info.fallback
--   sparse = {dirs}    a cone-mode sparse checkout of those directories (the
--                      setting is this worktree's own; the source is untouched)
--   submodules = true  submodules initialized and checked out, recursively
-- info = {checkout = "clone"|"worktree", fallback?, sparse?, submodules?}.
-- On failure after git made the worktree, it and the new branch are removed.
function M.worktree_open(dir, path, ref, branch, opts)
  opts = opts or {}
  local okm, mwhy = M.check_worktree_modes(opts)
  if not okm then return nil, mwhy end
  local info = { checkout = "worktree" }
  local no_checkout = opts.cow or opts.sparse ~= nil
  if not no_checkout then
    local added, aerr = M.worktree_add_any(dir, path, ref, branch)
    if not added then return nil, aerr end
  else
    -- the same branch policy as git.worktree_add, then --no-checkout, which
    -- the C call does not offer
    ref = ref or "HEAD"
    if branch then
      local _, c1 = M.git_any(dir, { "check-ref-format", "--branch", branch })
      if branch == "" or branch:sub(1, 1) == "-" or c1 ~= 0 then return nil, "invalid branch name: " .. branch end
      local _, c2 = M.git_any(dir, { "show-ref", "--verify", "--quiet", "refs/heads/" .. branch })
      if c2 == 0 then return nil, "branch exists: " .. branch end
    end
    local fresh = sys.lstat(path) == nil
    local out, code = add_worktree(dir, { "--no-checkout" }, path, ref, branch)
    -- -1: off the loop, git did not finish; 124: the C call's deadline
    if (code == -1 or code == 124) and fresh then drop_partial_add(dir, path, branch) end
    if code ~= 0 then return nil, "worktree add failed: " .. tostring(out) end
  end
  local function undo(why)
    pcall(M.worktree_remove_any, dir, path)
    pcall(M.git_any, dir, { "worktree", "prune" })
    if branch then pcall(M.git_any, dir, { "branch", "-D", branch }) end
    return nil, why
  end
  if opts.cow then
    local ok, why = clone_fill(opts.source or dir, path)
    if ok then info.checkout = "clone"
    else
      info.fallback = tostring(why)
      local filled, ferr = git_ok(path, { "read-tree", "-mu", "HEAD" })
      if not filled then return undo(ferr) end
    end
  elseif opts.sparse then
    local args = { "sparse-checkout", "set", "--cone" }
    for _, d in ipairs(opts.sparse) do args[#args + 1] = d end
    local ok, why = git_ok(path, args)
    if not ok then return undo(why) end
    -- one-way merge into the empty index: writes only what the cone holds
    ok, why = git_ok(path, { "read-tree", "-mu", "HEAD" })
    if not ok then return undo(why) end
    info.sparse = opts.sparse
  end
  if opts.submodules then
    -- may fetch: the network deadline off the loop, as push does
    local out, code
    if M.is_offloop() then
      out, code = M.run_git(path, { "submodule", "update", "--init", "--recursive" }, M.NET_TIMEOUT_S, {})
    else
      out, code = git.run(path, { "submodule", "update", "--init", "--recursive" })
    end
    if code ~= 0 then return undo("submodule update failed: " .. tostring(out)) end
    info.submodules = true
  end
  return info
end

-- worktree_remove_any(dir, path) -> true | nil, why (forced, as git.worktree_remove)
function M.worktree_remove_any(dir, path)
  if not M.is_offloop() then return git.worktree_remove(dir, path) end
  local out, code = M.run_git(dir, { "worktree", "remove", "--force", path })
  if out == nil or code ~= 0 then return nil, "worktree remove failed: " .. tostring(out or code) end
  return true
end

-- as_boggart(args) -> args under boggart's own git identity. A checkpoint or
-- an archive is boggart's commit on a hidden ref, so it must not need the user
-- to have told git who they are: where git has no identity and cannot guess
-- one (a container, a CI runner), commit-tree is run again with this. A
-- configured identity is never overridden, so it is only for the second try.
function M.as_boggart(args)
  local out = { "-c", "user.name=boggart", "-c", "user.email=boggart@localhost" }
  for _, a in ipairs(args) do out[#out + 1] = a end
  return out
end

-- checkpoint_any(dir, ref) -> commit sha | nil, why: git.checkpoint (the
-- worktree, untracked included, as a commit on HEAD at a refs/boggart/ ref)
function M.checkpoint_any(dir, ref)
  if not M.is_offloop() then return git.checkpoint(dir, ref) end
  if type(ref) ~= "string" or ref:sub(1, 13) ~= "refs/boggart/" then
    return nil, "checkpoint ref must live under refs/boggart/"
  end
  local tree, why = M.snapshot_any(dir)
  if not tree then return nil, "checkpoint " .. tostring(why) end
  local head, hc = M.run_git(dir, { "rev-parse", "--verify", "-q", "HEAD" })
  head = hc == 0 and head and trim(head) or nil
  local args = { "commit-tree", tree, "-m", "boggart checkpoint" }
  if head and head ~= "" then args[#args + 1] = "-p"; args[#args + 1] = head end
  local sha, sc = M.run_git(dir, args)
  if sha ~= nil and sc ~= 0 then sha, sc = M.run_git(dir, M.as_boggart(args)) end
  if sha == nil or sc ~= 0 then return nil, "checkpoint commit-tree failed: " .. tostring(sha or sc) end
  sha = trim(sha)
  local out, uc = M.run_git(dir, { "-c", "core.hooksPath=/dev/null", "update-ref", ref, sha })
  if out == nil or uc ~= 0 then return nil, "checkpoint update-ref failed: " .. tostring(out or uc) end
  return sha
end

-- Variables that point git at another repository or index; a child inherits
-- them from a hook or a shell and would act on the wrong repo (as lgit.c
-- scrubs them for git.run, BMUX-130).
M.REDIRECT_VARS = { "GIT_INDEX_FILE", "GIT_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE" }
M.SSH_CONNECT_TIMEOUT_S = 15

-- The environment every local git child gets: ours, minus the redirecting
-- variables, plus config that outranks the repository's: a sandboxed agent can
-- write .git/config, and git started here would run the fsmonitor it names
-- outside the sandbox. proc.run with an env passes exactly this, nothing
-- inherited.
local function set_config(env, key, value)
  local n = math.tointeger(tonumber(env.GIT_CONFIG_COUNT)) or 0
  env["GIT_CONFIG_KEY_" .. n], env["GIT_CONFIG_VALUE_" .. n] = key, value
  env.GIT_CONFIG_COUNT = tostring(n + 1)
end
function M.git_env()
  local env = {}
  local okuv, t = pcall(require("uv").os_environ)
  if okuv and type(t) == "table" then
    for k, v in pairs(t) do
      if type(k) == "string" and k ~= "" and not k:find("[=%z]") then env[k] = tostring(v) end
    end
  end
  for _, k in ipairs(M.REDIRECT_VARS) do env[k] = nil end
  set_config(env, "core.fsmonitor", "false")
  return env
end

-- git_env for git that is boggart's own business (a snapshot, a diff, a
-- checkpoint, a revert) and not a commit or push somebody asked for: the
-- repository's hooks do not run either.
function M.quiet_env()
  local env = M.git_env()
  set_config(env, "core.hooksPath", "/dev/null")
  return env
end

-- The environment a network git child gets: ours, minus the redirecting
-- variables, and unable to prompt. proc already starts it in its own session
-- with stdin closed, so there is no terminal to ask on; on top of that git
-- may not prompt for HTTPS credentials (GIT_TERMINAL_PROMPT=0) and ssh runs in
-- BatchMode with a connect timeout, unless the user chose an ssh command
-- (GIT_SSH_COMMAND, GIT_SSH or core.sshCommand), which is then left alone.
function M.net_env(dir)
  local env = M.git_env()
  env.GIT_TERMINAL_PROMPT = "0"
  local chosen = (env.GIT_SSH_COMMAND or "") ~= "" or (env.GIT_SSH or "") ~= ""
  if not chosen and dir then
    local out, code = M.run_git(dir, { "config", "--get", "core.sshCommand" })
    chosen = code == 0 and trim(out) ~= ""
  end
  if not chosen then
    env.GIT_SSH_COMMAND = "ssh -o BatchMode=yes -o ConnectTimeout=" .. tostring(math.floor(M.SSH_CONNECT_TIMEOUT_S))
  end
  return env
end

-- -> trimmed output, exit code; or nil, -1, reason when git did not finish.
local function g(dir, args, timeout_s, net)
  local out, code = M.run_git(dir, args, timeout_s, net)
  if out == nil then return nil, -1, code end
  return trim(out), code
end

-- The timeout a network call gets: the caller's, else NET_TIMEOUT_S.
local function net_timeout(o)
  local t = tonumber(o and o.timeout_s)
  if t and t > 0 then return t end
  return M.NET_TIMEOUT_S
end

local function argv_of(args)
  local a = { "git" }
  for _, v in ipairs(args) do a[#a + 1] = v end
  return a
end

-- A ref or remote name that git would read as an option is refused outright.
local function bad_name(s)
  return type(s) ~= "string" or s == "" or s:sub(1, 1) == "-" or s:find("[%z\1-\31\127]")
end

local function current_branch(cwd)
  local out, code = g(cwd, { "symbolic-ref", "-q", "--short", "HEAD" })
  if code ~= 0 or not out or out == "" then return nil end
  return out
end

local DETACHED = "detached HEAD: create a branch first"

-- Paths from `git status --porcelain -z` / `diff-tree -z`: NUL-separated. A
-- rename in status output carries a second (source) path, which is skipped.
local function status_files(cwd, paths)
  local args = { "status", "--porcelain=v1", "-z", "--untracked-files=all", "--" }
  for _, p in ipairs(paths) do args[#args + 1] = p end
  local out, code = M.run_git(cwd, args)
  if out == nil or code ~= 0 then return nil, trim(out or code) end
  local files, skip = {}, false
  for entry in tostring(out):gmatch("([^%z]+)") do
    if skip then skip = false
    else
      local xy, path = entry:sub(1, 2), entry:sub(4)
      if path ~= "" then files[#files + 1] = path end
      if xy:find("[RC]") then skip = true end
    end
  end
  return files
end

local function commit_files(cwd)
  local out, code = M.run_git(cwd, { "diff-tree", "--no-commit-id", "--name-only", "-r", "-z", "--root", "HEAD" })
  local files = {}
  if out and code == 0 then
    for p in tostring(out):gmatch("([^%z]+)") do files[#files + 1] = p end
  end
  return files
end

-- ship.commit{cwd, message, paths?, trailers?, thread_id?, agent_id?,
--             session_id?, model?, coauthor?, plan?, timeout_s?}
--   -> {sha, files, branch, trailers, thread_id} | plan | nil, reason
-- Stages `paths` (default: everything under cwd) with `git add -A -- <paths>`,
-- then `git commit -m <message>`.
--
-- Traceability (lua/trailers.lua): every commit gets --trailer entries
--   Co-Authored-By: Boggart (<model>) <noreply@boggart.invalid>
--     (model = o.model or the active session's; setting commit.coauthor
--      overrides the identity, '' or o.coauthor=false leaves it out)
--   Boggart-Thread: <thread_id>    when thread_id is set, or resolved (below)
--   Boggart-Agent: <agent_id>      when agent_id is set
--   Boggart-Session: <session_id>  when session_id is set
-- followed by any extra single-line "Key: value" strings in `trailers`.
--
-- Authorship (BTEAM-10): when the commit is an agent principal's -- o.principal,
-- else the principal bound to agent_id on the `agent` surface, else the
-- principal of the agent's or the session's row (lua/principals.lua) -- the
-- agent is the author (--author) and the human who sponsors it is added as
--   Co-Authored-By: <sponsor name> <sponsor email>
--   Boggart-Principal: agent:<name>
-- so `git log` says which agent wrote it and who answers for it without
-- boggart. The committer stays the repository's identity, and a human
-- principal's commit is left exactly as the repository would make it.
-- A git that rejects --trailer (older than 2.32) gets the same lines as a
-- trailer block appended to the message instead (result.trailer_fallback).
--
-- The thread is resolved here when the caller does not name one, so no
-- surface has to know it (BTEAM-53): see resolve_thread. thread_id=false
-- turns the lookup off.
local function unknown_trailer_flag(out)
  out = tostring(out or "")
  return out:find("unknown option", 1, true) ~= nil and out:find("trailer", 1, true) ~= nil
end

-- The thread a commit belongs to when the caller did not say which (BTEAM-53),
-- from the thread records (lua/threadstore.lua):
--   1. the newest live managed thread whose worktree is this checkout (the
--      repository top level of cwd, canonical): any commit made in a thread's
--      worktree, by a model tool, /commit or a serve route, is that thread's;
--   2. else the thread of session_id (threadstore.by_session), when this
--      checkout is that thread's worktree or its source repository: a thread's
--      session committing in the thread's repo. The same session committing in
--      an unrelated repository claims no thread.
-- A removed thread is never named. With no open store (bog.db) nothing is
-- looked up, so ship opens no database as a side effect; a lookup that fails
-- leaves the trailer off rather than failing the commit.
function M.resolve_thread(cwd, session_id)
  if not (bog and bog.db) then return nil end
  local okts, ts = pcall(require, "threadstore")
  if not (okts and type(ts) == "table") then return nil end
  local top, code = g(cwd, { "rev-parse", "--show-toplevel" })
  if code ~= 0 or not top or top == "" then return nil end
  local canon = (ts.canon and ts.canon(top)) or top
  local okc, rows = pcall(ts.by_cwd, canon)
  if okc and type(rows) == "table" then
    for i = #rows, 1, -1 do
      local r = rows[i]
      if r.managed and r.state ~= "removed" then return r.id end
    end
  end
  local sid = math.tointeger(tonumber(session_id))
  if sid then
    local oks, row = pcall(ts.by_session, sid)
    if oks and type(row) == "table" and row.state ~= "removed"
      and (row.cwd == canon or row.repo == canon) then
      return row.id
    end
  end
  return nil
end

-- commit_identity(cwd, o) -> principals.commit_identity(...) | nil: the agent
-- this commit is authored as, if any. Nothing is looked up without an open
-- store, and a failed lookup leaves the commit as the repository would make it.
function M.commit_identity(cwd, o)
  if not (bog and bog.db) then return nil end
  local okp, P = pcall(require, "principals")
  if not okp then return nil end
  local ok, who = pcall(function()
    local id = o.principal and P.normalize(o.principal, "agent")
      or (o.agent_id ~= nil and P.resolve("agent", o.agent_id))
      or P.of_session(o.agent_id) or P.of_session(o.session_id)
    if P.kind_of(id) ~= "agent" then return nil end
    local email = g(cwd, { "config", "user.email" })
    return P.commit_identity(id, type(email) == "string" and email:match("^%s*(.-)%s*$") or nil)
  end)
  return ok and who or nil
end

function M.commit(o)
  o = o or {}
  local cwd = o.cwd or "."
  local message = o.message
  if type(message) ~= "string" or message:match("^%s*$") then
    return nil, "a commit needs a message"
  end
  local paths = {}
  if type(o.paths) == "table" then
    for _, p in ipairs(o.paths) do
      if type(p) ~= "string" or p == "" then return nil, "paths must be non-empty strings" end
      paths[#paths + 1] = p
    end
  elseif o.paths ~= nil then
    return nil, "paths must be a list"
  end
  if #paths == 0 then paths = { "." } end

  local _, inside = g(cwd, { "rev-parse", "--is-inside-work-tree" })
  if inside ~= 0 then return nil, "not a git repository: " .. tostring(cwd) end
  local branch = current_branch(cwd)
  if not branch then return nil, DETACHED end

  local add = { "add", "-A", "--" }
  for _, p in ipairs(paths) do add[#add + 1] = p end
  local trailers = require("trailers")
  local trace = {}
  for k, v in pairs(o) do trace[k] = v end
  if o.thread_id == false then
    trace.thread_id = nil
  elseif o.thread_id == nil then
    trace.thread_id = M.resolve_thread(cwd, o.session_id)
  end
  local lines = trailers.for_commit(trace)
  local who = M.commit_identity(cwd, o)
  if who then
    if who.coauthor then lines[#lines + 1] = trailers.KEYS.coauthor .. ": " .. who.coauthor end
    lines[#lines + 1] = trailers.KEYS.principal .. ": " .. who.principal
  end
  local seen = {}
  for _, l in ipairs(lines) do seen[l] = true end
  -- which thread, agent and session made the commit is ship's to say
  -- (o.thread_id, o.agent_id, o.session_id): a caller's own line for one of
  -- those keys would name a second, different one
  local own = { [trailers.KEYS.thread:lower()] = true, [trailers.KEYS.agent:lower()] = true,
    [trailers.KEYS.session:lower()] = true }
  for _, t in ipairs(type(o.trailers) == "table" and o.trailers or {}) do
    if type(t) == "string" and t ~= "" and not t:find("[%c]") and not seen[t]
      and not own[(t:match("^%s*([^%s:=]+)") or ""):lower()] then
      seen[t] = true
      lines[#lines + 1] = t
    end
  end
  local commit = { "commit", "-m", message }
  if who then commit[#commit + 1] = "--author=" .. who.author end
  for _, a in ipairs(trailers.argv(lines)) do commit[#commit + 1] = a end

  if o.plan then
    local files, err = status_files(cwd, paths)
    if not files then return nil, err end
    return { action = "commit", cwd = cwd, branch = branch, files = files,
             trailers = lines, thread_id = trace.thread_id,
             argv = { argv_of(add), argv_of(commit) } }
  end

  local out, code, why = g(cwd, add)
  if code ~= 0 then return nil, "git add failed: " .. tostring(out or why) end
  -- Anything staged? (exit 0 = no difference = nothing to commit; works on an
  -- unborn branch too, where HEAD does not exist yet.)
  local _, quiet = g(cwd, { "diff", "--cached", "--quiet" })
  if quiet == 0 then return nil, "nothing to commit" end
  -- hooks run here, so this one gets the longer timeout
  out, code, why = g(cwd, commit, net_timeout(o))
  local fallback = false
  if out ~= nil and code ~= 0 and #lines > 0 and unknown_trailer_flag(out) then
    -- git < 2.32: no --trailer. Same lines, as a block at the message's end.
    fallback = true
    local again = { "commit", "-m", trailers.append_block(message, lines) }
    if who then again[#again + 1] = "--author=" .. who.author end
    out, code, why = g(cwd, again, net_timeout(o))
  end
  if out == nil then return nil, "git commit failed: " .. tostring(why) end
  if code ~= 0 then return nil, out ~= "" and out or "git commit failed" end
  local sha = g(cwd, { "rev-parse", "HEAD" })
  return { sha = sha, files = commit_files(cwd), branch = branch, output = out,
           trailers = lines, thread_id = trace.thread_id, trailer_fallback = fallback or nil,
           author = who and who.author or nil, principal = who and who.principal or nil }
end

-- ---- push: the destination is resolved, never compared as typed -----------
--
-- `branch` is what a caller (or a model) typed, so it may be any of the forms
-- git accepts on the command line: "main", "refs/heads/main", "HEAD:main",
-- "+main", "work:refs/heads/main", ":main" (a delete), "heads/main". Comparing
-- that string with "main" is not a guard. Instead ship.push:
--
--   1. parses it as a refspec: an optional leading "+" (force) is refused, a
--      "src:dst" pair is split, an empty source (a delete) is refused, and a
--      glob is refused;
--   2. resolves the source to a full local branch ref (refs/heads/<name>),
--      through `git rev-parse --symbolic-full-name` for HEAD, @ and qualified
--      forms; anything that is not a local branch is refused;
--   3. fully qualifies the destination (refs/heads/<name>) and checks it with
--      `git check-ref-format`; a destination outside refs/heads/ is refused;
--   4. compares that destination ref with the remote's default branch: the
--      locally known refs/remotes/<remote>/HEAD, what the remote itself
--      reports (`git ls-remote --symref <remote> HEAD`), and always main and
--      master. The comparison ignores case, since a case-insensitive remote
--      filesystem stores refs/heads/Main and refs/heads/main in one file;
--   5. pushes exactly `refs/heads/<src>:refs/heads/<dst>`, so git does no DWIM
--      of its own on what reaches the remote.

local function lower(s) return tostring(s or ""):lower() end

-- The branch names an agent may not push: a set keyed by lower-cased short
-- name, plus a human-readable list for the refusal.
function M.default_branches(cwd, remote, timeout_s, net)
  local set, names = {}, {}
  local function add(name)
    if name and name ~= "" and not set[lower(name)] then
      set[lower(name)] = true; names[#names + 1] = name
    end
  end
  local esc = remote:gsub("%p", "%%%0")
  local out, code = g(cwd, { "symbolic-ref", "-q", "refs/remotes/" .. remote .. "/HEAD" })
  if code == 0 and out then add(out:match("^refs/remotes/" .. esc .. "/(.+)$")) end
  -- What the remote says its HEAD is. Best effort: a remote that refuses or
  -- cannot be reached leaves the local view and main/master, which still
  -- guard. One that takes the connection and never answers is bounded by the
  -- timeout, and then the answer is unknown: nil, reason (the caller refuses).
  local why
  out, code, why = g(cwd, { "ls-remote", "--symref", "--", remote, "HEAD" }, timeout_s or M.NET_TIMEOUT_S, net or {})
  if out == nil and tostring(why):find("timed out", 1, true) then
    return nil, string.format("remote %s did not answer (%s)", remote, why)
  end
  if code == 0 and out then
    for line in (out .. "\n"):gmatch("([^\n]*)\n") do
      add(line:match("^ref:%s*refs/heads/(%S+)%s+HEAD$"))
    end
  end
  add("main"); add("master")
  return set, names
end

-- Is `dst` (a full refs/heads/ ref or a short name) a default branch?
-- -> is_default, the names; or nil, reason when the remote did not answer.
function M.is_default_branch(cwd, remote, dst, timeout_s, net)
  local short = tostring(dst or ""):gsub("^refs/heads/", "")
  local set, names = M.default_branches(cwd, remote, timeout_s, net)
  if not set then return nil, names end
  return set[lower(short)] == true, table.concat(names, ", ")
end

-- The source side of a refspec -> "refs/heads/<name>" or nil, reason.
local function resolve_src(cwd, src)
  if src:sub(1, 5) ~= "refs/" and src ~= "HEAD" and src ~= "@" then
    -- a plain name means the local branch of that name, even when a tag of
    -- the same name exists (git's own DWIM would pick the tag)
    local _, code = g(cwd, { "check-ref-format", "refs/heads/" .. src })
    if code == 0 then
      local _, have = g(cwd, { "rev-parse", "--verify", "-q", "refs/heads/" .. src .. "^{commit}" })
      if have == 0 then return "refs/heads/" .. src end
    end
  end
  local full, code = g(cwd, { "rev-parse", "--verify", "-q", "--symbolic-full-name", src })
  if code ~= 0 or not full or full == "" then
    if src == "HEAD" or src == "@" then return nil, DETACHED end
    return nil, "no such local branch: " .. src
  end
  if full == "HEAD" then return nil, DETACHED end
  if full:sub(1, 11) ~= "refs/heads/" or full == "refs/heads/" then
    return nil, "not a local branch: " .. src .. " (" .. full .. ")"
  end
  return full
end

-- Parse what the caller typed into a resolved {src, dst} pair of full refs.
function M.resolve_refspec(cwd, spec)
  if bad_name(spec) then return nil, "refusing branch name: " .. tostring(spec) end
  if spec:sub(1, 1) == "+" then return nil, "refusing a force push: " .. spec end
  if spec:find("[%*%s]") then return nil, "refusing branch name: " .. spec end
  local src, dst = spec, nil
  local colon = spec:find(":", 1, true)
  if colon then
    src, dst = spec:sub(1, colon - 1), spec:sub(colon + 1)
    if src == "" then return nil, "refusing to delete a remote branch: " .. spec end
    if dst == "" or dst:find(":", 1, true) then return nil, "refusing branch name: " .. spec end
    if dst:sub(1, 1) == "-" or dst:sub(1, 1) == "+" then return nil, "refusing branch name: " .. spec end
  end
  local full_src, err = resolve_src(cwd, src)
  if not full_src then return nil, err end
  local full_dst
  if dst == nil then
    full_dst = full_src
  elseif dst:sub(1, 5) == "refs/" then
    if dst:sub(1, 11) ~= "refs/heads/" then
      return nil, "refusing to push outside refs/heads/: " .. dst
    end
    full_dst = dst
  else
    full_dst = "refs/heads/" .. dst
  end
  local _, ok = g(cwd, { "check-ref-format", full_dst })
  if ok ~= 0 or full_dst == "refs/heads/" then return nil, "refusing branch name: " .. tostring(dst) end
  -- HEAD and @ name "the current commit" to git; a remote branch called that
  -- shadows them for everyone who fetches it. No path component may be
  -- either (HEAD compared without case, as the default-branch guard is).
  for comp in full_dst:sub(12):gmatch("[^/]+") do
    if comp == "@" or comp:upper() == "HEAD" then
      return nil, "refusing branch name: " .. tostring(dst or full_dst:sub(12))
    end
  end
  return { src = full_src, dst = full_dst,
           branch = full_src:sub(12), dest = full_dst:sub(12) }
end

-- ship.push{cwd, remote='origin', branch=<current>, set_upstream=true,
--           allow_default?, agent_id?, thread_id?, guard_default?, plan?,
--           timeout_s?, tag?}
-- An agent's or a thread's push is refused on the remote's default branch;
-- guard_default asks for the same with neither (a person's /pr).
-- The network children (ls-remote, push) run with M.net_env and carry `tag`
-- (proc.kill_tagged), so an owner can stop a push it started.
--   -> {remote, branch, dest, refspec, pushed_sha} | plan | nil, reason
-- `branch` may be a name or a refspec ("src:dst"); see the notes above.
function M.push(o)
  o = o or {}
  local cwd = o.cwd or "."
  local remote = o.remote or "origin"
  if bad_name(remote) or remote:find("[:%s]") then
    return nil, "refusing remote name: " .. tostring(remote)
  end
  local spec = o.branch
  if spec == nil then
    if not current_branch(cwd) then return nil, DETACHED end
    spec = "HEAD"
  end
  if type(spec) ~= "string" then return nil, "refusing branch name: " .. tostring(spec) end

  local _, has_remote = g(cwd, { "remote", "get-url", remote })
  if has_remote ~= 0 then return nil, "no such remote: " .. remote end

  local ref, rerr = M.resolve_refspec(cwd, spec)
  if not ref then return nil, rerr end

  if (o.agent_id or o.thread_id or o.guard_default) and not o.allow_default then
    local is_default, which = M.is_default_branch(cwd, remote, ref.dst, net_timeout(o), { tag = o.tag })
    if is_default == nil then
      return nil, "refusing to push: " .. tostring(which) .. "; its default branch is unknown"
    end
    if is_default then
      return nil, string.format("refusing to push %s to %s: it is a default branch of %s (%s); "
        .. "push a work branch, or have a human push it", ref.branch, ref.dest, remote, which)
    end
  end

  local sha, code = g(cwd, { "rev-parse", "--verify", "-q", ref.src .. "^{commit}" })
  if code ~= 0 then return nil, "no such local branch: " .. ref.branch end

  local refspec = ref.src .. ":" .. ref.dst
  local args = { "push" }
  if o.set_upstream ~= false then args[#args + 1] = "-u" end
  args[#args + 1] = "--"
  args[#args + 1] = remote
  args[#args + 1] = refspec

  if o.plan then
    return { action = "push", cwd = cwd, remote = remote, branch = ref.branch, dest = ref.dest,
             refspec = refspec, sha = sha, argv = argv_of(args) }
  end

  local out, why
  out, code, why = g(cwd, args, net_timeout(o), { tag = o.tag })
  if out == nil then return nil, "git push failed: " .. tostring(why) end
  if code ~= 0 then return nil, out ~= "" and out or "git push failed" end
  return { remote = remote, branch = ref.branch, dest = ref.dest, refspec = refspec,
           pushed_sha = sha, output = out }
end

return M
