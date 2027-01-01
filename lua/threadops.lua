-- threadops.lua -- the thread loop every surface drives: open a thread (a
-- managed worktree on its own branch), make it the one turns run in, show what
-- it changed, commit it, push it, and read its transcript back.
--
-- threadstore.lua holds the row and makes the worktree; review.lua reads the
-- diff. This module is the verbs on top, so `boggart serve`, a console, bmux or
-- a script all get the same behaviour:
--
--   threadops.open{repo, title?, base?, branch?, model?}  -> row, warning | nil, why
--   threadops.bind(id)            make the thread current: resume (or start) its
--                                 session, chdir into its worktree, take its lease
--   threadops.bind_session(sid)   the same, starting from a session id (a queued
--                                 prompt carries one); a session with no thread
--                                 runs in the directory the process started in
--   threadops.diff(id, opts)      review.thread against the thread's base sha
--   threadops.commit(id, message, opts)   git add -A + commit, Boggart-Thread trailer
--   threadops.push(id, opts)              push the thread's branch, never the default
--   threadops.pr(id, opts)                push, then open a pull request with gh;
--                                         the link is kept on the row (meta.prs)
--     (both through lua/ship.lua; opts.on_done runs them as a background actor
--     and answers later, the form for anything on the serve loop)
--   threadops.turns(id)           the per-turn checkpoints (BMUX-140), turn 0 first
--   threadops.revert(id, n, opts) files and conversation back to turn n (BMUX-145)
--   threadops.resume(id)          unarchive if needed, then bind (or, while
--                                 another thread's turn runs, leave that to its next turn)
--   threadops.history(sid, opts)  a stored transcript as flat, JSON-able items
--   threadops.list(filter)        rows with their session id, newest first
--
-- One process has one working directory. The serve loop runs one queued turn at
-- a time, so the directory belongs to the turn in flight: bind refuses while a
-- turn runs (busy), and the serve loop binds each job's session before its turn
-- starts (begin_turn/end_turn). Agents a turn spawns run inside that turn.
-- Known limits of one directory per process: a job that names no session (an
-- HTTP /prompt without sid, a trigger, a webhook) runs in whatever session and
-- directory were bound last, which may be a thread's worktree; and a
-- background agent left running from an earlier turn sees the directory move
-- when the next turn binds another thread. Sources that must not run in a
-- thread pass a thread-less session's sid. The lease is renewed on bind and at
-- each turn start, so a thread bound but idle past LEASE_TTL can be taken by
-- another process.
--
-- Commit and push are decided by perm.lua, the one enforcement point: they are
-- asked as the bash commands they amount to, so a rule such as
-- bash = { ["git push*"] = "deny" } refuses them here too. A deny refuses. An
-- ask needs opts.confirmed: the caller's surface showed the change to a person
-- and that person said yes. The default-branch guard is not a policy: a thread
-- never commits onto, or pushes to, the repository's default branch.
--
-- Every return is a value, or nil, code, message. Codes: bad_request,
-- not_found, busy, forbidden, confirm_required, conflict, unpushed, internal.
local json = require("json")
local uv = require("uv")
local M = {}

M.LEASE_TTL = 6 * 3600        -- seconds; renewed on every bind and turn
M.HISTORY_LIMIT = 200         -- messages per history page
M.PREVIEW_MAX = 2048          -- bytes of a tool result shown in history
M.INPUT_MAX = 32 * 1024       -- a tool input larger than this is summarised

local home = uv.cwd()         -- where the process started: thread-less sessions run here
local current                 -- id of the bound thread, or nil
local busy = false            -- a turn is in flight (set by the serve loop)

local function ts() return require("threadstore") end
local git_out                 -- defined with the ship verbs below; open uses it

local function emit(name, data)
  if bog and bog.events and bog.events.emit then pcall(bog.events.emit, name, data) end
end

local function pid()
  local ok, p = pcall(uv.os_getpid)
  return ok and p or nil
end

function M.home() return home end
function M.set_home(dir) home = dir end
function M.current() return current end
-- The bound thread's worktree, or nil: where its turn's commands run and the
-- workspace its permission guard judges against (BMUX-244).
function M.current_cwd()
  if not current then return nil end
  local ok, row = pcall(function() return ts().get(current) end)
  if ok and type(row) == "table" and type(row.cwd) == "string" and row.cwd ~= "" then return row.cwd end
  return nil
end
function M.busy() return busy end

-- The row as surfaces show it. Owner columns stay out (host names are not a
-- client's business); `leased` says whether some live process holds it.
function M.public(row)
  if type(row) ~= "table" then return nil end
  return {
    id = row.id, title = row.title, state = row.state, repo = row.repo, cwd = row.cwd,
    branch = row.branch, base = row.base, base_sha = row.base_sha,
    model = (row.model ~= "" and row.model) or nil, provider = (row.provider ~= "" and row.provider) or nil,
    managed = row.managed == true or row.managed == 1,
    parent_thread = (row.parent_thread ~= "" and row.parent_thread) or nil,
    forked_from = type(row.meta) == "table" and type(row.meta.forked_from) == "table"
      and { thread = row.meta.forked_from.thread, turn = row.meta.forked_from.turn } or nil,
    sid = row.session_id ~= nil and tostring(row.session_id) or nil,
    perm_mode = type(row.meta) == "table" and row.meta.perm_mode or nil,
    perm_mode_source = type(row.meta) == "table" and row.meta.perm_mode ~= nil
      and row.meta.perm_mode_source or nil,
    task_key = type(row.meta) == "table" and row.meta.task_key or nil,
    worktree_of = type(row.meta) == "table" and row.meta.worktree_of or nil,
    issue = type(row.meta) == "table" and type(row.meta.issue) == "table"
      and { number = row.meta.issue.number, url = row.meta.issue.url } or nil,
    -- how the worktree was made (BSWARM-89); absent for a plain checkout
    checkout = type(row.meta) == "table" and type(row.meta.checkout) == "table"
      and row.meta.checkout.mode ~= nil
      and (row.meta.checkout.mode ~= "worktree" or row.meta.checkout.fallback or row.meta.checkout.sparse
        or row.meta.checkout.submodules) and row.meta.checkout or nil,
    created = row.created, updated = row.updated,
    current = row.id == current or nil,
    repos = M.public_repos(row),
  }
end

-- the repositories of a multi-repo thread (BMUX-221), primary first; nil for
-- a single-repo thread, whose row is unchanged
function M.public_repos(row)
  if not ts().multi_repo(row) then return nil end
  local out = {}
  for _, e in ipairs(ts().repos(row)) do
    out[#out + 1] = { name = e.name, repo = e.repo, cwd = e.cwd, branch = e.branch, base = e.base,
      base_sha = e.base_sha, primary = e.primary or nil }
  end
  return out
end

local function changed(row)
  if row then emit("thread:updated", { thread = M.public(row) }) end
  return row
end

local function get(id)
  if type(id) ~= "string" or id == "" or #id > 64 then return nil, "bad_request", "thread id required" end
  local row = ts().get(id)
  if not row then return nil, "not_found", "no thread " .. id end
  return row
end

-- list{state=, repo=, limit=} -> public rows, newest first. Removed threads are
-- left out unless asked for by state.
function M.list(filter)
  filter = filter or {}
  local rows = ts().list({ state = filter.state, repo = filter.repo })
  local out = {}
  for i = #rows, 1, -1 do
    local r = rows[i]
    if filter.state or r.state ~= "removed" then out[#out + 1] = M.public(r) end
    if filter.limit and #out >= filter.limit then break end
  end
  return out
end

-- open{repo, title?, base?, branch?, model?, perm_mode?, sandbox?, pr? | issue? |
--   task_key?, cow?, sparse?, submodules?} -> public row, warning | nil, code, why
-- A managed thread: worktree + branch + row + turn-0 checkpoint, all or
-- nothing (threadstore.create_worktree). It is not bound; bind it to run turns
-- in it. Its permission mode is perm_mode, else the repository's
-- .boggart/project.json `perm_mode`, else none: it follows the process
-- (lua/threadmode.lua, BMUX-194). sandbox is its own sandbox, stricter than
-- the process's (threadmode.valid_sandbox).
--
-- At most one source (lua/threadsource.lua):
--   pr = N        work on an open pull request (BMUX-200): the worktree is on
--                 the PR's head branch, fetched from the remote at its head
--                 sha; base_sha is the merge base with origin/<base>, so the
--                 diff is the PR's whole change; the PR is linked, and a push
--                 updates it. Refused: a PR from a fork, a merged or closed
--                 PR, a head that is the default branch, a local branch of
--                 that name (conflict). Needs a coroutine (gh and git fetch
--                 are network calls): run it in an actor.
--   issue = N     a GitHub issue (BMUX-202): its title names the thread, its
--                 text seeds the first prompt (meta.seed_prompt), and the PR
--                 the thread opens says "Fixes #N". Needs a coroutine.
--   task_key = K  a tracker ticket (BMUX-167): branch <key>-<slug>, first
--                 prompt from the title, description and criteria, meta.task_key;
--                 a GitHub issue linked to the ticket gives "Fixes #N".
function M.open(o)
  o = o or {}
  if o.reuse_worktree_of ~= nil then return M.open_in(o) end
  if type(o.repo) ~= "string" or o.repo == "" then return nil, "bad_request", "repo required" end
  if sys.stat(o.repo) ~= "dir" then return nil, "not_found", "no directory " .. o.repo end
  local nsrc = (o.pr ~= nil and 1 or 0) + (o.issue ~= nil and 1 or 0) + (o.task_key ~= nil and 1 or 0)
  if nsrc > 1 then return nil, "bad_request", "a thread starts from one of pr, issue or task_key" end
  local TM = require("threadmode")
  if o.perm_mode ~= nil and not require("perm").valid_mode(o.perm_mode, true) then
    return nil, "bad_request", "unknown mode " .. tostring(o.perm_mode)
  end
  -- a mode nobody knows in the repository's or the user's settings is not
  -- passed over: the thread would open looser than somebody meant it to
  local mwrong = o.perm_mode == nil and require("threadconfig").mode_problem(o.repo) or nil
  if mwrong then return nil, "bad_request", mwrong end
  local sandbox, sbwhy
  if o.sandbox ~= nil then
    sandbox, sbwhy = TM.valid_sandbox(o.sandbox)
    if not sandbox then return nil, "bad_request", sbwhy end
  end
  if (o.pr ~= nil or o.issue ~= nil) and not coroutine.isyieldable() and uv.loop_mode() ~= nil then
    return nil, "internal", "threadops.open from a pull request or issue runs gh: call it from an actor"
  end
  if o.provider ~= nil and o.provider ~= "" and not require("threadmodel").known_provider(o.provider) then
    return nil, "bad_request", "unknown provider " .. tostring(o.provider) .. " (a preset or a catalog provider)"
  end
  local S = require("threadsource")
  -- the defaults a new thread opens with, by layer: the repository's
  -- project.json over the user's settings over the built-in (BMUX-215)
  local C = require("threadconfig")
  local model, provider = o.model, o.provider
  if model == nil or model == "" then
    local layer
    model, layer = C.resolve("thread.model", o.repo)
    -- the model last chosen in this repository, unless project.json names
    -- one (BMUX-336); a provider the client named stays the client's
    local last = layer ~= "project" and C.last(o.repo, "model") or nil
    if last then
      model = last.model
      if provider == nil or provider == "" then provider = last.provider end
    end
  end
  if o.repos == "project" then
    local list, pw = M.project_repos(o.project, o.repo)
    if not list then return nil, "bad_request", pw end
    o.repos = #list > 0 and list or nil
  end
  local spec = { repo = o.repo, title = o.title, base = o.base, branch = o.branch, model = model,
    provider = provider, branch_prefix = C.resolve("thread.branch_prefix", o.repo), repos = o.repos,
    cow = o.cow, sparse = o.sparse, submodules = o.submodules, sandbox = sandbox }
  if o.repos ~= nil and (o.pr ~= nil or o.issue ~= nil) then
    return nil, "bad_request", "a thread from a pull request or an issue works in one repository; drop repos"
  end
  local meta, after = { principal = o.principal }, nil
  -- one prompt fanned out over several models (BMUX-207): the siblings share
  -- this id, so GET /threads?fanout= lists them together for comparison
  if type(o.fanout) == "string" and o.fanout ~= "" then meta.fanout = o.fanout end
  if o.pr ~= nil then
    if o.base ~= nil or o.branch ~= nil then
      return nil, "bad_request", "a pull request thread takes the PR's head and base; drop base and branch"
    end
    local remote = o.remote or "origin"
    if type(remote) ~= "string" or not remote:match("^[%w][%w._-]*$") or #remote > 128 then
      return nil, "bad_request", "remote must be a remote name"
    end
    local info, c, w = S.pr_info(o.repo, o.pr)
    if not info then return nil, c == "gh_failed" and "internal" or c, w end
    if info.cross then
      return nil, "forbidden", "pull request #" .. info.number .. " comes from a fork; forks are not supported"
    end
    if info.state ~= "OPEN" then
      return nil, "conflict", "pull request #" .. info.number .. " is " .. info.state:lower()
    end
    local head, hw = S.valid_branch(info.head)
    if not head then return nil, "bad_request", "pull request #" .. info.number .. ": head " .. tostring(hw) end
    local basename, bw = S.valid_branch(info.base)
    if not basename then return nil, "bad_request", "pull request #" .. info.number .. ": base " .. tostring(bw) end
    local def = M.default_branch(o.repo, remote)
    if head == def or head == "main" or head == "master" or head == basename then
      return nil, "forbidden", "pull request #" .. info.number .. " has the protected branch " .. head .. " as its head"
    end
    if not git_out(o.repo, { "remote", "get-url", remote }) then return nil, "not_found", "no remote " .. remote end
    local rhead, rbase = "refs/remotes/" .. remote .. "/" .. head, "refs/remotes/" .. remote .. "/" .. basename
    local out, code = require("ship").run_git(o.repo, { "fetch", "--no-tags", "--quiet", remote,
      "+refs/heads/" .. head .. ":" .. rhead, "+refs/heads/" .. basename .. ":" .. rbase },
      M.PUSH_TIMEOUT, { tag = "threadops:open:" .. tostring(info.number) })
    if out == nil or code ~= 0 then
      return nil, "internal", "git fetch " .. remote .. " " .. head .. ": "
        .. S.clean(tostring(out or code), 500)
    end
    local sha = git_out(o.repo, { "rev-parse", "--verify", "--quiet", rhead .. "^{commit}" })
    if not sha or not sha:match("^%x+$") then return nil, "internal", "the fetched head " .. rhead .. " does not resolve" end
    local mb = git_out(o.repo, { "merge-base", sha, rbase })
    if not mb or not mb:match("^%x+$") then
      return nil, "conflict", "pull request #" .. info.number .. ": " .. head .. " shares no history with " .. basename
    end
    spec.branch, spec.base = head, sha
    spec.title = o.title or ("PR #" .. info.number .. (info.title and (": " .. info.title) or ""))
    meta.pr_source = { number = info.number, url = info.url, head = head, base = basename, head_sha = sha }
    after = function(row)
      git_out(row.cwd, { "branch", "--set-upstream-to=" .. remote .. "/" .. head })
      return { base = basename, base_sha = mb },
        { number = info.number, url = info.url, state = "open", head = head, base = basename, at = os.time() }
    end
  elseif o.issue ~= nil then
    local info, c, w = S.issue_info(o.repo, o.issue)
    if not info then return nil, c == "gh_failed" and "internal" or c, w end
    spec.title = o.title or info.title
    meta.issue = { number = info.number, url = info.url, title = info.title, state = info.state:lower() }
    meta.seed_prompt = S.issue_seed(info)
  elseif o.task_key ~= nil then
    local task, c, w = S.task_info(o.task_key)
    if not task then return nil, c, w end
    spec.title = o.title or task.title
    spec.branch = o.branch or S.task_branch(task.key, task.title)
    meta.task_key = task.key
    if task.issue and task.issue.number then
      meta.issue = { number = task.issue.number, url = task.issue.url, repo = task.issue.repo }
    end
    meta.seed_prompt = S.task_seed(task)
  end
  -- a mode from project.json is capped at the process mode and marked, so it
  -- only ever narrows (threadmode.project_default, hooks_for)
  local mode, source = o.perm_mode, nil
  if mode == nil then
    mode = TM.project_default(o.repo)
    source = mode and "project" or nil
  end
  -- no client mode and none from the repository: the user's default, capped
  -- at the process mode. It is stored config, and a serve, trigger or Task
  -- Engine run does not take a persisted mode (BSWARM-29), so it may narrow a
  -- thread but never widen one past the process (BMUX-284)
  -- then the mode last chosen in this repository (BMUX-336), capped the same
  -- way as the user's default below: remembered, so it only narrows
  if mode == nil then
    local last = C.last(o.repo, "perm_mode")
    if last ~= nil then
      local P = require("perm")
      mode = P.cap_mode(last, P.state().mode or "smart")
    end
  end
  if mode == nil then
    local u = C.user("thread.perm_mode")
    if u ~= nil then
      local P = require("perm")
      mode = P.cap_mode(u, P.state().mode or "smart")
    end
  end
  local row, warn = ts().create_worktree(spec)
  if not row then
    warn = tostring(warn)
    local code = (warn:find("^invalid branch name:") or warn:find("^base does not resolve:")
      or warn:find("^not a git repository:") or warn:find("^repos%[") or warn:find("^sparse")
      or warn:find("^cow ") or warn:find("^submodules must")) and "bad_request"
      or (warn:find("^branch exists:") or warn:find("^path exists:")) and "conflict" or "internal"
    return nil, code, warn
  end
  if next(meta) ~= nil or after then
    local fields, link = {}, nil
    if after then fields, link = after(row) end
    local cur = ts().get(row.id) or row
    local m = type(cur.meta) == "table" and cur.meta or {}
    for k, v in pairs(meta) do m[k] = v end
    fields.meta = m
    row = ts().set(row.id, fields) or row
    if link then row = M.link_pr(row.id, link) or row end
  end
  if mode then row = TM.set(row.id, mode, { quiet = true, source = source }) or row end
  changed(row)
  return M.public(row), warn
end

-- open_in{reuse_worktree_of = id, title?, model?, provider?, perm_mode?, sandbox?}
--   -> public row | nil, code, why
-- A new thread in an existing thread's worktree (BMUX-208): a second
-- conversation on the same checkout and branch, say a review beside the work,
-- or a fresh context once the first has grown long. It is unmanaged: it owns
-- neither the worktree nor the branch, so removing it never touches them
-- (the source thread's removal still does). Its base is the source's, so its
-- diff and its per-turn checkpoints read against the same point. Refused
-- while the source thread is running a turn: two agents editing one checkout
-- at once would each see the other's half-made changes.
function M.open_in(o)
  local src_id = o.reuse_worktree_of
  if type(src_id) ~= "string" or src_id == "" then return nil, "bad_request", "reuse_worktree_of must be a thread id" end
  if o.pr ~= nil or o.issue ~= nil or o.task_key ~= nil or o.repos ~= nil or o.base ~= nil or o.branch ~= nil then
    return nil, "bad_request", "a thread in another thread's worktree takes its branch and base: "
      .. "drop pr, issue, task_key, repos, base and branch"
  end
  local src, code, why = get(src_id)
  if not src then return nil, code, why end
  if src.state == "removed" or src.state == "archived" or src.state == "landed" or src.state == "moved" then
    return nil, "conflict", "thread " .. src.id .. " is " .. src.state
  end
  if type(src.cwd) ~= "string" or sys.stat(src.cwd) ~= "dir" then
    return nil, "conflict", "thread " .. src.id .. " has no worktree"
  end
  if ts().multi_repo(src) then
    return nil, "bad_request", "thread " .. src.id .. " works in several repositories; open a new thread for them"
  end
  if src.state == "running" or (busy and current == src.id) then
    return nil, "busy", "thread " .. src.id .. " is running a turn in that worktree"
  end
  if o.perm_mode ~= nil and not require("perm").valid_mode(o.perm_mode, true) then
    return nil, "bad_request", "unknown mode " .. tostring(o.perm_mode)
  end
  if o.model ~= nil and (type(o.model) ~= "string" or #o.model > 200) then
    return nil, "bad_request", "model must be a string"
  end
  if o.provider ~= nil and o.provider ~= "" and not require("threadmodel").known_provider(o.provider) then
    return nil, "bad_request", "unknown provider " .. tostring(o.provider) .. " (a preset or a catalog provider)"
  end
  -- its own sandbox: the client's, else the source thread's
  local TM = require("threadmode")
  local sandbox, sbwhy = TM.sandbox(src), nil
  if o.sandbox ~= nil then
    sandbox, sbwhy = TM.valid_sandbox(o.sandbox)
    if not sandbox then return nil, "bad_request", sbwhy end
  end
  local C = require("threadconfig")
  local repo = src.repo or src.cwd
  -- the model as for any new thread in this repository (BMUX-215, BMUX-336)
  local model, provider = o.model, o.provider
  if model == nil or model == "" then
    local layer
    model, layer = C.resolve("thread.model", repo)
    local last = layer ~= "project" and C.last(repo, "model") or nil
    if last then
      model = last.model
      if provider == nil or provider == "" then provider = last.provider end
    end
  end
  local title = (type(o.title) == "string" and o.title ~= "") and o.title:sub(1, 200)
    or ((src.title or "thread") .. " (2)"):sub(1, 200)
  local row, cwhy = ts().create({ title = title, repo = src.repo, cwd = src.cwd, branch = src.branch,
    base = src.base, base_sha = src.base_sha, managed = false, state = "idle", model = model,
    provider = provider, meta = { worktree_of = src.id, principal = o.principal, sandbox = sandbox } })
  if not row then return nil, "internal", tostring(cwhy) end
  -- the mode: the client's, else the source thread's own (the same checkout
  -- keeps the same rules), capped at the process mode as any stored mode is
  local mode, source = o.perm_mode, nil
  if mode == nil then
    local sm = TM.get(src)
    if sm ~= nil and sm ~= "plan" then
      local P = require("perm")
      mode = P.cap_mode(sm, P.state().mode or "smart")
      source = TM.source(src) == "project" and "project" or nil
    end
  end
  if mode then row = TM.set(row.id, mode, { quiet = true, source = source }) or row end
  changed(row)
  return M.public(row)
end

-- project_repos(name, primary) -> {path...} | nil, why: the git repositories
-- among a project's roots other than primary (BMUX-221), for a thread that
-- works in all of them. A root that is a linked worktree (a thread's own
-- worktree registers as a root, BPROJ-4) or lies under the worktrees
-- directory is not a repository of the project and is left out; so is a root
-- that is not the top of a git checkout.
function M.project_repos(name, primary)
  if type(name) ~= "string" then return nil, "repos \"project\" needs a project" end
  local p = require("project").get(name)
  if not p then return nil, "no project " .. name end
  local seen, out = {}, {}
  local ptop = primary and git_out(primary, { "rev-parse", "--show-toplevel" })
  if ptop then seen[ts().canon(ptop)] = true end
  for _, root in ipairs(type(p.roots) == "table" and p.roots or {}) do
    if type(root) == "string" and sys.stat(root) == "dir" and not ts().inside_worktrees(root) then
      local top = git_out(root, { "rev-parse", "--show-toplevel" })
      local gd = git_out(root, { "rev-parse", "--absolute-git-dir" })
      local cd = git_out(root, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
      if top and gd and cd and ts().canon(gd) == ts().canon(cd) then
        local c = ts().canon(top)
        if not seen[c] then seen[c] = true; out[#out + 1] = c end
      end
    end
  end
  return out
end

-- attach{cwd, title?, model?, source?} -> public row | nil, code, why
-- An unmanaged thread that works in a directory someone else owns: no
-- worktree and no branch of its own (an ACP client such as t3code has already
-- made the worktree, and Zed hands over the project it has open). Its turns
-- run through the same serve loop, session binding and permission state as
-- any thread's, with `cwd` as the workspace its guards judge against
-- (lua/threadmode.lua). `cwd` must be an absolute path to an existing
-- directory; it is stored resolved (links followed), and the filesystem root
-- is refused, since a workspace of / would put every path inside it. In a git
-- checkout base_sha is HEAD as it was at attach, so the thread's diff and its
-- per-turn checkpoints cover what its turns changed.
function M.attach(o)
  o = o or {}
  local cwd = o.cwd
  if type(cwd) ~= "string" or cwd == "" then return nil, "bad_request", "cwd required" end
  if cwd:sub(1, 1) ~= "/" then return nil, "bad_request", "cwd must be an absolute path" end
  if #cwd > 4096 or cwd:find("%z") then return nil, "bad_request", "invalid cwd" end
  if sys.stat(cwd) ~= "dir" then return nil, "not_found", "no directory " .. cwd end
  local real = uv.fs_realpath(cwd)
  if type(real) ~= "string" or real == "" then return nil, "not_found", "cannot resolve " .. cwd end
  if real == "/" then return nil, "forbidden", "the filesystem root cannot be a thread's workspace" end
  if o.model ~= nil and (type(o.model) ~= "string" or #o.model > 200) then
    return nil, "bad_request", "model must be a string"
  end
  local fields = { title = (type(o.title) == "string" and o.title ~= "") and o.title:sub(1, 200) or "thread",
    cwd = real, managed = false, state = "idle", model = o.model,
    meta = { source = type(o.source) == "string" and o.source or nil, sandbox = o.sandbox } }
  if git_out(real, { "rev-parse", "--is-inside-work-tree" }) == "true" then
    fields.repo = git_out(real, { "rev-parse", "--show-toplevel" })
    local head = git_out(real, { "rev-parse", "--verify", "-q", "HEAD" })
    if head and head:match("^%x+$") then fields.base_sha = head end
    local br = git_out(real, { "symbolic-ref", "--short", "-q", "HEAD" })
    if br and br ~= "" then fields.base = br end
  end
  local mwrong = fields.repo and require("threadconfig").mode_problem(fields.repo) or nil
  if mwrong then return nil, "bad_request", mwrong end
  local row, why = ts().create(fields)
  if not row then return nil, "internal", tostring(why) end
  -- a mode from project.json narrows, exactly as for an opened thread
  local TM = require("threadmode")
  local mode = fields.repo and TM.project_default(fields.repo) or nil
  if mode then row = TM.set(row.id, mode, { quiet = true, source = "project" }) or row end
  changed(row)
  return M.public(row)
end

local function chdir(dir)
  if not dir or dir == "" then return true end
  if uv.cwd() == dir then return true end
  local ok, err = uv.chdir(dir)
  if not ok then return nil, "internal", "cannot enter " .. dir .. ": " .. tostring(err) end
  local tools = package.loaded.tools
  if type(tools) == "table" and tools.forget_project then tools.forget_project() end
  return true
end

local function release_current(keep)
  if current and current ~= keep then
    pcall(ts().release, current, pid())
    current = nil
  end
end

-- Resume `sid` into the active session unless it already is.
local function resume(sid)
  local S = bog.active_session()
  if S and S.id ~= nil and tostring(S.id) == tostring(sid) then return true end
  local id = tonumber(sid) or sid
  if not (bog.resume_session and bog.resume_session(id)) then return nil end
  return true
end

-- bind(id) -> public row, session id | nil, code, why
-- The thread becomes the one turns run in: its session is resumed (or a new one
-- started and recorded on the row), the process enters its worktree, and this
-- process takes the thread's lease. Refused while a turn is running, while the
-- thread is leased by another live process, or once its worktree is gone.
function M.bind(id, opts)
  opts = opts or {}
  if busy and not opts.from_turn then return nil, "busy", "a turn is running" end
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if row.state == "removed" or row.state == "archived" then
    return nil, "conflict", "thread " .. id .. " is " .. row.state
  end
  if row.cwd and sys.stat(row.cwd) ~= "dir" then
    return nil, "conflict", "the thread's worktree is gone: " .. row.cwd
  end
  local leased, lerr = ts().lease(id, pid(), M.LEASE_TTL)
  if not leased then return nil, "conflict", lerr end

  local sid = row.session_id
  if not (sid and resume(sid)) then
    bog.new_session()
    local S = bog.active_session()
    -- the thread's model, else the serve's: never the model the previous
    -- thread left on the process session (BMUX-204)
    local okm, eff = pcall(function() return require("threadmodel").effective(row) end)
    if okm and eff then S.model = eff end
    S.title = row.title
    sid = require("principals").with(type(row.meta) == "table" and row.meta.principal or nil, bog.ensure_session, S)
    if not sid then
      pcall(ts().release, id, pid())
      return nil, "internal", "the thread's session could not be created"
    end
    row = ts().set(id, { session_id = sid }) or row
  end
  local ok, ccode, cwhy = chdir(row.cwd)
  if not ok then
    pcall(ts().release, id, pid())
    return nil, ccode, cwhy
  end
  release_current(id)
  current = id
  if row.state == "draft" or row.state == "running" then row = ts().set(id, { state = "idle" }) or row end
  changed(row)
  return M.public(row), tostring(sid)
end

-- bind_session(sid) -> public row | false | nil, code, why
-- Make `sid` the active session (resume it when it is not) and enter the
-- directory it works in: its thread's worktree, or the process's home.
function M.bind_session(sid, opts)
  opts = opts or {}
  if busy and not opts.from_turn then return nil, "busy", "a turn is running" end
  if sid == nil then return nil, "bad_request", "session id required" end
  local n = tonumber(sid) or sid
  local row = ts().by_session(n)
  if row and row.state ~= "removed" and row.state ~= "archived" then
    return M.bind(row.id, opts)
  end
  if not resume(sid) then return nil, "not_found", "no session " .. tostring(sid) end
  local ok, code, why = chdir(home)
  if not ok then return nil, code, why end
  release_current(nil)
  return false
end

-- Leave any thread: the next new session runs in the home directory.
function M.unbind(opts)
  opts = opts or {}
  if busy and not opts.from_turn then return nil, "busy", "a turn is running" end
  local ok, code, why = chdir(home)
  if not ok then return nil, code, why end
  release_current(nil)
  return true
end

-- The serve loop brackets each queued turn with these. begin_turn binds the
-- job's session (when it names one) and marks the thread running; end_turn
-- takes the turn's checkpoint (refs/boggart/<id>/turn-N) and marks it idle.
-- Both run with no off-loop yields (work.atomic): they flip `busy` and
-- `current` around git and store calls, and another turn beginning while an
-- end_turn's checkpoint waited would be marked idle under it.
function M.begin_turn(sid, opts)
  return require("work").atomic(M._begin_turn, sid, opts)
end

function M._begin_turn(sid, opts)
  opts = opts or {}
  if opts.thread ~= nil then
    -- a job from the /threads API names its thread: bind it (its session is
    -- started here on its first turn)
    local r, code, why = M.bind(opts.thread, { from_turn = true })
    if r == nil then return nil, code, why end
  elseif sid ~= nil then
    local r, code, why = M.bind_session(sid, { from_turn = true })
    if r == nil then return nil, code, why end
  end
  busy = true
  if current then
    local row = ts().set(current, { state = "running" })
    pcall(ts().lease, current, pid(), M.LEASE_TTL)
    changed(row)
  end
  return true
end

function M.end_turn()
  return require("work").atomic(M._end_turn)
end

function M._end_turn()
  if not busy then return end
  busy = false
  if not current then return end
  local row = ts().get(current)
  if not row then current = nil; return end
  local meta = type(row.meta) == "table" and row.meta or {}
  local cp = M.checkpoint_turn(row)
  if cp then meta.turns = cp.n end
  -- the checkpoint ran git: re-read meta so a field written meanwhile (the
  -- turn summaries threadapi stores, a PR link) is not overwritten
  local fresh = ts().get(row.id)
  local m2 = fresh and type(fresh.meta) == "table" and fresh.meta or meta
  m2.turns = meta.turns
  -- a turn that suspended itself on a waitpoint (wait_for) leaves its thread
  -- waiting, live in every list, until the answer re-enters it (BSWARM-42)
  local okw, parked = pcall(function() return require("waitpoint").parked(row.id) end)
  changed(ts().set(row.id, { state = (okw and parked) and "waiting" or "idle", meta = m2 }))
end

-- ---- per-turn checkpoints (BMUX-140) ------------------------------------------
-- At every turn end the thread's worktree is checkpointed to
-- refs/boggart/<id>/turn-<n> and a thread_turns row records the commit, the
-- branch HEAD it was taken on and the transcript anchor (how many messages the
-- session held). A turn that changed nothing reuses the previous turn's commit,
-- so its turn diff is empty, not a new commit with the same tree.

-- The lease a revert holds is renewed before every git step (BMUX-250): a
-- revert is a dozen or more steps, each bounded by REVERT_GIT_TIMEOUT_S, so
-- no fixed lease covers the worst case. Each renewal runs to one step's
-- deadline plus slack, so the lease stays live for as long as the revert
-- works and expires soon after a revert that died. Keyed by the coroutine
-- (two threads can revert at once, each on its own actor); "main" when the
-- revert runs on the caller's stack.
local keepalive = {}
local function keep_lease()
  local f = keepalive[coroutine.running() or "main"]
  if f then f() end
end

-- git through ship.git_any: off the loop with a deadline inside an offloop
-- actor (a revert under on_done), the C git.run elsewhere (BMUX-237)
local function git1(cwd, args)
  keep_lease()
  local out, code = require("ship").git_any(cwd, args)
  if out == nil or code ~= 0 then return nil, tostring(out ~= nil and out ~= "" and out or code) end
  return (out:gsub("%s+$", ""))
end

-- The thread's session messages: the live session when it is the thread's
-- (the serve loop saved it just before end_turn), else the store.
local function session_messages(row)
  local sid = row.session_id
  if sid == nil then return {} end
  local S = bog.active_session and bog.active_session()
  if S and S.id ~= nil and tostring(S.id) == tostring(sid) then return S.messages or {} end
  local okl, s = pcall(bog.store.sess_load, sid)
  return (okl and s and s.messages) or {}
end
local function message_count(row) return #session_messages(row) end

-- msg_digest(msgs, n) -> digest of a transcript anchor: the first message and
-- message n. Compaction rewrites the first message into a summary, so a revert
-- can tell that the n it would cut to no longer means what it did (BMUX-141).
local function msg_digest(msgs, n)
  if type(msgs) ~= "table" or not n or n < 1 or #msgs < n then return nil end
  -- the role and the blocks' identities and text, not the table as stored:
  -- a live message and its saved copy may differ in bookkeeping fields
  local function canon(m)
    if type(m) ~= "table" then return "" end
    local c = m.content
    if type(c) == "string" then return tostring(m.role) .. ":" .. c end
    local parts = { tostring(m.role) }
    for _, b in ipairs(type(c) == "table" and c or {}) do
      if type(b) == "table" then
        parts[#parts + 1] = tostring(b.type) .. ":" .. tostring(b.text or b.id or b.tool_use_id or b.name or "")
      end
    end
    return table.concat(parts, "\1")
  end
  local s = tostring(n) .. "\0" .. canon(msgs[1]) .. "\0" .. canon(msgs[n])
  local okh, h = pcall(require, "hash_c")
  if okh and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return nil
end
M._msg_digest = msg_digest

-- anchor_lost(msgs, turn, kept) -> code, why | nil. Do the first `kept`
-- messages still read as they did when the turn counted them? "compacted": a
-- compaction replaced them (fewer are left, or the first is its summary).
-- "rewritten": they changed some other way; a prompt after a failed turn, for
-- one, is merged into the user message that turn left unanswered (BMUX-268).
local COMPACTED = "[Earlier conversation compacted"   -- api.lua and ctxgraph.lua open a summary so
local function anchor_lost(msgs, turn, kept)
  local fewer = #msgs < kept
  if not fewer and not (kept > 0 and turn.msg_hash and msg_digest(msgs, kept) ~= turn.msg_hash) then return nil end
  local c = type(msgs[1]) == "table" and msgs[1].content
  if type(c) == "table" then c = type(c[1]) == "table" and c[1].text end
  if fewer or (type(c) == "string" and c:sub(1, #COMPACTED) == COMPACTED) then
    return "compacted", "the conversation was compacted since turn " .. turn.n
  end
  return "rewritten", "the messages up to turn " .. turn.n
    .. " were changed since it ended (not by a compaction: a message was edited, or a later prompt merged into one)"
end

-- ---- the other repositories' turn checkpoints, off the loop (BMUX-237) ----------
-- The first repository's checkpoint is taken where the turn ends, as before
-- (a revert and the timeline need it at once). The other repositories of a
-- multi-repo thread are checkpointed by a background actor with git as proc
-- children (ship.offloop), each git call under its deadline
-- (BOGGART_GIT_TIMEOUT_S), so a turn ending in a thread across several large
-- repositories does not hold the serve loop for each one. Outside a running
-- loop (a CLI, a test's main chunk) or already off the loop, they run inline.
-- A revert waits for a thread's pending extras, up to EXTRA_WAIT_S, before it
-- reads their refs, and a removal before it drops them. thread:checkpoint_repos reports each repository.
M.EXTRA_WAIT_S = 120
local extra_pending = {}   -- thread id -> extra checkpoint runs in flight
local extra_seq = 0
function M.extra_checkpoints_pending(id) return extra_pending[id] or 0 end

local function extras_inline(id, n, ref, extras)
  local out = {}
  for _, e in ipairs(extras) do
    local okx, xsha, xerr = pcall(require("ship").checkpoint_any, e.cwd, ref)
    if okx and xsha then out[#out + 1] = { name = e.name, sha = xsha }
    else
      local why = tostring(okx and xerr or xsha)
      out[#out + 1] = { name = e.name, error = why }
      if bog.log then bog.log("threadops: turn " .. n .. " checkpoint in " .. e.name .. " failed: " .. why) end
    end
  end
  emit("thread:checkpoint_repos", { thread_id = id, turn = n, repos = out })
  return out
end

function M.checkpoint_extras(id, n, ref, extras)
  local ship = require("ship")
  local sched = (bog and bog.sched) or require("sched")
  if ship.is_offloop() or uv.loop_mode() == nil or not (sched and sched.add) then
    return extras_inline(id, n, ref, extras)
  end
  extra_pending[id] = (extra_pending[id] or 0) + 1
  extra_seq = extra_seq + 1
  sched.add("threadops:checkpoint:" .. id .. ":" .. n .. ":" .. extra_seq, coroutine.create(function()
    local okr, err = pcall(ship.offloop, extras_inline, id, n, ref, extras)
    extra_pending[id] = (extra_pending[id] or 1) - 1
    if extra_pending[id] <= 0 then extra_pending[id] = nil end
    if not okr and bog.log then bog.log("threadops: extra checkpoints for " .. id .. " failed: " .. tostring(err)) end
  end), { background = true })
  return nil
end

-- wait_extras(id) -> true | nil, why: the thread's extra checkpoints are done
-- (or none are running), waited for with a deadline when the caller can yield
function M.wait_extras(id)
  if not extra_pending[id] then return true end
  if not coroutine.isyieldable() then return nil, "the other repositories' checkpoints are still being taken" end
  local deadline = uv.hrtime() + M.EXTRA_WAIT_S * 1e9
  while extra_pending[id] do
    if uv.hrtime() > deadline then
      return nil, "the other repositories' checkpoints did not finish within " .. M.EXTRA_WAIT_S .. "s"
    end
    require("proc").sleep(0.05)
  end
  return true
end

-- checkpoint_turn(row[, opts]) -> {n, sha, reused} | nil, why. Never raises.
-- A turn that should have a checkpoint and could not get one is logged and
-- reported (thread:checkpoint_failed): it cannot be reverted to, and its
-- changes show in the next turn's diff.
-- opts.foreign (a provider name): the turn was a foreign agent's (Claude
-- Code, Codex) in the thread's worktree, reported by its Stop hook
-- (BMUX-153). Boggart holds none of its conversation, so the turn records no
-- message count, session or digest: a revert to it moves files only.
function M.checkpoint_turn(row, opts)
  opts = opts or {}
  if not (row and row.cwd and type(_G.git) == "table" and git.checkpoint) then return nil, "no git" end
  if sys.stat(row.cwd) ~= "dir" then return nil, "no worktree" end
  if not git1(row.cwd, { "rev-parse", "--is-inside-work-tree" }) then return nil, "not a git work tree" end
  local last = ts().last_turn(row.id)
  local meta = type(row.meta) == "table" and row.meta or {}
  local n = last and (last.n + 1) or ((math.tointeger(meta.turns) or 0) + 1)
  local ref = "refs/boggart/" .. row.id .. "/turn-" .. n
  local head = git1(row.cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  local function lost(why)
    why = tostring(why)
    if bog.log then bog.log("threadops: turn " .. n .. " of " .. row.id .. " has no checkpoint: " .. why) end
    emit("thread:checkpoint_failed", { thread_id = row.id, turn = n, error = why, foreign = opts.foreign })
    return nil, why
  end
  local sha, reused
  if last and head and last.head == head then
    local tree = git.snapshot(row.cwd)
    local last_tree = git1(row.cwd, { "rev-parse", "--verify", "-q", last.sha .. "^{tree}" })
    if tree and last_tree and tree == last_tree then
      if git1(row.cwd, { "update-ref", ref, last.sha }) then sha, reused = last.sha, true end
    end
  end
  if not sha then
    local okc, cp, cerr = pcall(git.checkpoint, row.cwd, ref)
    if not okc or not cp then return lost(okc and cerr or cp) end
    sha = cp
  end
  local rec
  if opts.foreign then
    rec = { sha = sha, ref = ref, head = head, foreign = true }
  else
    local msgs = session_messages(row)
    rec = { sha = sha, ref = ref, head = head,
      msg_count = #msgs, session_id = row.session_id, msg_hash = msg_digest(msgs, #msgs) }
  end
  local okr, rerr = ts().turn_record(row.id, n, rec)
  if not okr then return lost(rerr) end
  -- a multi-repo thread checkpoints every repository at the same ref name
  -- (BMUX-221); one that fails is left without turn n, and a revert to n
  -- reports it as skipped
  local extras = {}
  for _, e in ipairs(ts().repos(row)) do
    if not e.primary and e.cwd and sys.stat(e.cwd) == "dir" then extras[#extras + 1] = e end
  end
  if #extras > 0 then M.checkpoint_extras(row.id, n, ref, extras) end
  emit("thread:checkpoint", { thread_id = row.id, turn = n, sha = sha, reused = reused or nil,
    foreign = opts.foreign })
  return { n = n, sha = sha, reused = reused }
end

-- foreign_agent(row) -> the provider whose turns this thread records, or nil
function M.foreign_agent(row)
  local meta = row and type(row.meta) == "table" and row.meta or {}
  return type(meta.foreign_agent) == "string" and meta.foreign_agent or nil
end

-- foreign_stop(id, provider[, session_id]) -> {n, sha, reused} | nil, code, why
-- A foreign agent working in the thread's worktree ended a turn (its
-- provider's Stop hook, reported through `ctl notify`): checkpoint it as the
-- thread's next turn, the same refs and rows a Boggart turn gets, so the
-- timeline, the turn diff and a files-only revert work for it (BMUX-153).
-- The thread is marked as driven by that provider.
M.FOREIGN_PROVIDERS = { claude = true, codex = true }
function M.foreign_stop(id, provider, session_id)
  if not M.FOREIGN_PROVIDERS[provider] then return nil, "bad_request", "unsupported provider " .. tostring(provider) end
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if row.state == "removed" or row.state == "archived" then
    return nil, "conflict", "thread " .. row.id .. " is " .. row.state
  end
  -- a Boggart turn in flight here owns the next checkpoint
  if busy and current == row.id then return nil, "busy", "a turn is running in this thread" end
  local meta = type(row.meta) == "table" and row.meta or {}
  if meta.foreign_agent ~= provider or (session_id and meta.foreign_session ~= session_id) then
    meta.foreign_agent = provider
    if type(session_id) == "string" and #session_id <= 128 then meta.foreign_session = session_id end
    row = ts().set(row.id, { meta = meta }) or row
  end
  local r, cwhy = M.checkpoint_turn(row, { foreign = provider })
  if not r then return nil, "conflict", tostring(cwhy) end
  return r
end

local function turn_public(r)
  return { n = r.n, sha = r.sha, ref = r.ref, head = r.head, messages = r.msg_count, created = r.created,
    foreign = r.foreign }
end

-- turns(id) -> {turn...} oldest first (n = 0 is the thread's start) | nil, code, why
function M.turns(id)
  local row, code, why = get(id)
  if not row then return nil, code, why end
  local out = {}
  for _, r in ipairs(ts().turns(row.id)) do out[#out + 1] = turn_public(r) end
  return out
end

-- ---- revert (BMUX-145, BMUX-237) --------------------------------------------------
-- The checks are store reads plus four read-only git calls; the work that
-- moves files (the safety checkpoint, reset, clean, restore, the exact check)
-- runs as proc children through ship.run_git, each with a deadline, and under
-- opts.on_done it runs on a background actor, so the serve loop keeps serving
-- (every wait has a deadline: ben-2026-11-25-1).
M.REVERT_GIT_TIMEOUT_S = 120  -- per git command of a revert
M.REVERT_LEASE_SLACK_S = 60   -- lease time past one git step's deadline
M.PRE_REVERT_KEEP = 5         -- pre-revert-<k> refs kept per thread; older ones are pruned

local run_verb                -- defined with commit and push below

-- every revert git step gets a scrubbed environment (ship.quiet_env: no
-- GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, ...), or a serve started with one of
-- them set would reset and clean another directory (BMUX-237, BMUX-130)
local function rgit(cwd, args, env)
  keep_lease()
  local argv = { "git" }
  for _, v in ipairs(args) do argv[#argv + 1] = v end
  env = env or require("ship").quiet_env()
  local okp, r = pcall(require("proc").run, { argv = argv, cwd = cwd, env = env, timeout_s = M.REVERT_GIT_TIMEOUT_S })
  if not okp then return nil, "git could not start: " .. tostring(r) end
  if r.timed_out then return nil, "git " .. tostring(args[1]) .. " timed out (killed)" end
  if r.code ~= 0 then return nil, ((r.out or "") ~= "" and r.out or ("git exited " .. tostring(r.code))) end
  return ((r.out or ""):gsub("%s+$", ""))
end

-- in_the_way(cwd, tree, dest, only?) -> files | nil, why, code
-- What `tree` (a snapshot of the worktree) lacks, being ignored, but moving the
-- worktree to dest would destroy (BMUX-353; restore_tree in src/lgit.c does the
-- same): the files and links standing at one of dest's paths, or at a parent
-- of one, to be put in the snapshot; a directory of ignored files standing at
-- one refuses the move ("conflict"). A file the snapshot has under another
-- name is a case-only rename on a disk that ignores case. only = these paths.
local function in_the_way(cwd, tree, dest, only)
  -- a dest that cannot be read moves nothing: the step that uses it says so
  if not rgit(cwd, { "rev-parse", "--verify", "-q", tostring(dest) .. "^{tree}" }) then return {} end
  local args = { "--literal-pathspecs", "diff-tree", "-r", "-z", "--name-status", "--no-renames", "--diff-filter=AD",
    dest .. "^{tree}", tree }
  if only then args[#args + 1] = "--"; for _, p in ipairs(only) do args[#args + 1] = p end end
  local list, lerr = rgit(cwd, args)
  if not list then return nil, "listing the changed paths failed: " .. tostring(lerr) end
  local function id_of(p) local s = uv.fs_lstat(cwd .. "/" .. p); return s and s.type ~= "directory" and s.dev .. ":" .. s.ino end
  local held, files, dirs, seen = {}, {}, {}, {}
  for st, p in list:gmatch("(%a)%z([^%z]+)") do if st == "A" then held[id_of(p) or ""] = true end end
  for st, p in list:gmatch("(%a)%z([^%z]+)") do
    if st == "D" then
      local at, kind = nil, nil
      for seg in p:gmatch("[^/]+") do
        at = at and at .. "/" .. seg or seg
        kind = sys.lstat(cwd .. "/" .. at)
        if kind ~= "dir" then break end
      end
      if kind == "dir" then dirs[#dirs + 1] = ":(literal,icase)" .. p
      elseif kind and not seen[at] and not held[id_of(at) or ""] then seen[at] = true; files[#files + 1] = at end
    end
  end
  for i = 1, #dirs, 200 do
    local largs = { "-c", "core.quotePath=false", "ls-files", "-o", "-i", "--exclude-standard", "--", table.unpack(dirs, i, math.min(i + 199, #dirs)) }
    local found, ferr = rgit(cwd, largs)
    if not found then return nil, "listing the ignored files failed: " .. tostring(ferr) end
    if found ~= "" then return nil, "ignored files are in the way: " .. found:sub(1, 500):gsub("\n", ", "), "conflict" end
  end
  return files
end

-- The worktree (tracked and untracked, minus ignored) as a tree object,
-- through a throwaway index next to the worktree's own; nothing else touched.
-- dests = the commits the worktree is about to be moved to: ignored files that
-- would be lost in it are in the tree too, or refuse it (in_the_way).
local snap_seq = 0
local function snapshot_async(cwd, dests, only)
  local gitpath, gerr = rgit(cwd, { "rev-parse", "--git-path", "boggart-snap" })
  if not gitpath then return nil, gerr end
  if gitpath:sub(1, 1) ~= "/" and not gitpath:match("^%a:[/\\]") then gitpath = cwd .. "/" .. gitpath end
  snap_seq = snap_seq + 1
  local idx = gitpath .. "-" .. tostring(uv.os_getpid()) .. "-" .. snap_seq
  os.remove(idx)
  local env = require("ship").quiet_env()
  env.GIT_INDEX_FILE = idx
  local tree, why
  local head = rgit(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  local okr, rerr = true, nil
  if head then okr, rerr = rgit(cwd, { "read-tree", head }, env) end
  if not okr then why = rerr
  else
    local oka, aerr = rgit(cwd, { "add", "-A", "--", "." }, env)
    if not oka then why = aerr else tree, why = rgit(cwd, { "write-tree" }, env) end
  end
  local wcode
  for _, dest in ipairs(tree and dests or {}) do
    local files
    files, why, wcode = in_the_way(cwd, tree, dest, only)
    for i = 1, files and #files or 0, 200 do
      local okf, ferr = rgit(cwd, { "--literal-pathspecs", "update-index", "--add", "--",
        table.unpack(files, i, math.min(i + 199, #files)) }, env)
      if not okf then files, why = nil, ferr; break end
    end
    if files and #files > 0 then tree, why = rgit(cwd, { "write-tree" }, env) end
    if not files or not tree then tree = nil; break end
  end
  os.remove(idx); os.remove(idx .. ".lock")
  if not tree or not tree:match("^%x+$") then return nil, "snapshot failed: " .. tostring(why), wcode end
  return tree
end

-- checkpoint_async(cwd, ref, dests?, only?) -> commit sha | nil, why, code:
-- git.checkpoint's work (the worktree as a commit with HEAD as parent, at ref)
-- as proc children; dests and only as snapshot_async's.
local function checkpoint_async(cwd, ref, dests, only)
  if type(ref) ~= "string" or ref:sub(1, 13) ~= "refs/boggart/" then
    return nil, "checkpoint ref must live under refs/boggart/"
  end
  local tree, why, wcode = snapshot_async(cwd, dests, only)
  if not tree then return nil, why, wcode end
  local head = rgit(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  local args = { "commit-tree", tree, "-m", "boggart checkpoint" }
  if head then args[#args + 1] = "-p"; args[#args + 1] = head end
  local sha, cerr = rgit(cwd, args)
  if not sha then sha, cerr = rgit(cwd, require("ship").as_boggart(args)) end
  if not sha then return nil, "commit-tree failed: " .. tostring(cerr) end
  local okr, uerr = rgit(cwd, { "update-ref", ref, sha })
  if not okr then return nil, "update-ref failed: " .. tostring(uerr) end
  return sha
end

-- checkpoint_any(cwd, ref) -> sha | nil, why: the worktree checkpointed at
-- ref, as proc children with deadlines under an actor, the C git.checkpoint
-- elsewhere (threadstore.remove's final checkpoint uses this, BMUX-237).
function M.checkpoint_any(cwd, ref)
  if require("ship").is_offloop() then return checkpoint_async(cwd, ref) end
  return git.checkpoint(cwd, ref)
end

-- A pre-revert checkpoint holds two things: its parent (the HEAD the revert
-- moved away from, with any commits only it had) and its tree (the files,
-- uncommitted ones included). It is safe to drop only when both are found
-- elsewhere (BMUX-251): every commit behind its parent is on a branch, a
-- remote-tracking ref, a tag, or a ref this pruning keeps, and its tree is
-- its parent's tree or the tree of a kept ref. `others` are the refs kept.
local function pre_revert_redundant(cwd, sha, others)
  local args = { "rev-list", "--count", sha .. "^@", "--not", "--branches", "--remotes", "--tags" }
  for _, r in ipairs(others) do args[#args + 1] = r end
  local n = git1(cwd, args)
  if n == nil or tonumber(n) ~= 0 then return false end
  local tree = git1(cwd, { "rev-parse", "--verify", "-q", sha .. "^{tree}" })
  if not tree then return false end
  local ptree = git1(cwd, { "rev-parse", "--verify", "-q", sha .. "^^{tree}" })
  if ptree == tree then return true end
  if #others > 0 then
    local largs = { "log", "--no-walk", "--format=%T" }
    for _, r in ipairs(others) do largs[#largs + 1] = r end
    local trees = git1(cwd, largs) or ""
    for t in trees:gmatch("%x+") do if t == tree then return true end end
  end
  return false
end

-- Fold a checkpoint into refs/boggart/<id>/pre-revert-archive: one commit
-- whose parents are the previous archive and the checkpoint, so the
-- checkpoint (and its parent's commits) stay reachable after its own ref
-- goes. -> true | nil, why
local function archive_pre_revert(cwd, id, sha)
  local aref = "refs/boggart/" .. id .. "/pre-revert-archive"
  local prev = git1(cwd, { "rev-parse", "--verify", "-q", aref })
  local tree = git1(cwd, { "rev-parse", "--verify", "-q", sha .. "^{tree}" })
  if not tree then return nil, "no tree for " .. sha end
  local args = { "commit-tree", tree }
  if prev then args[#args + 1] = "-p"; args[#args + 1] = prev end
  args[#args + 1] = "-p"; args[#args + 1] = sha
  args[#args + 1] = "-m"; args[#args + 1] = "boggart pre-revert archive " .. id
  local c, cerr = git1(cwd, args)
  if not c then c, cerr = git1(cwd, require("ship").as_boggart(args)) end
  if not c or not c:match("^%x+$") then return nil, cerr end
  local uargs = { "update-ref", aref, c }
  if prev then uargs[#uargs + 1] = prev end
  local okc, uerr = git1(cwd, uargs)
  if okc == nil then return nil, uerr end
  return true
end

-- prune_pre_revert(cwd, id, keep) -> dropped, archived: all but the newest
-- `keep` pre-revert refs go. One whose content is found nowhere else is
-- folded into refs/boggart/<id>/pre-revert-archive first; one that cannot be
-- archived stays.
function M.prune_pre_revert(cwd, id, keep)
  keep = math.tointeger(keep) or M.PRE_REVERT_KEEP
  local out = git1(cwd, { "for-each-ref", "--format=%(refname) %(objectname)", "refs/boggart/" .. id .. "/" }) or ""
  local ks, sha_of, others = {}, {}, {}
  for ref, sha in out:gmatch("(%S+) (%x+)") do
    local k = tonumber(ref:match("/pre%-revert%-(%d+)$"))
    if k then ks[#ks + 1] = k; sha_of[k] = sha
    else others[#others + 1] = ref end
  end
  table.sort(ks)
  if #ks <= keep then return 0, 0 end
  for i = #ks - keep + 1, #ks do others[#others + 1] = "refs/boggart/" .. id .. "/pre-revert-" .. ks[i] end
  local dropped, archived = 0, 0
  for i = 1, #ks - keep do
    local ref = "refs/boggart/" .. id .. "/pre-revert-" .. ks[i]
    local okd = true
    if not pre_revert_redundant(cwd, sha_of[ks[i]], others) then
      okd = archive_pre_revert(cwd, id, sha_of[ks[i]]) ~= nil
      if okd then
        archived = archived + 1
        local aref = "refs/boggart/" .. id .. "/pre-revert-archive"
        local seen = false
        for _, r in ipairs(others) do if r == aref then seen = true end end
        if not seen then others[#others + 1] = aref end
      end
    end
    if okd and git1(cwd, { "update-ref", "-d", ref, sha_of[ks[i]] }) then dropped = dropped + 1 end
  end
  return dropped, archived
end

-- drop_refs(repo, id, {keep_pre_revert?}): the refs/boggart/<id>/ refs of a
-- thread that is removed. The turn-N refs always go. The pre-revert-<k> refs
-- are the only way back to what a revert dropped (unpushed commits,
-- uncommitted files), so with keep_pre_revert they stay; only an explicit
-- discard drops them. keep_final keeps refs/boggart/<id>/final, the removal's
-- checkpoint (BMUX-139); gc collapses it into refs/boggart/archive/<id>.
function M.drop_refs(repo, id, opts)
  if type(id) ~= "string" or not id:match("^[%w][%w._-]*$") then return 0 end
  local keep = type(opts) == "table" and opts.keep_pre_revert
  local keep_final = type(opts) == "table" and opts.keep_final
  local out = git1(repo, { "for-each-ref", "--format=%(refname)", "refs/boggart/" .. id .. "/" }) or ""
  local n = 0
  for ref in out:gmatch("[^\n]+") do
    local saved = ref:match("/pre%-revert%-%d+$") or ref:match("/pre%-revert%-archive$")
    if not (keep and saved) and not (keep_final and ref:match("/final$")) then
      if git1(repo, { "update-ref", "-d", ref }) then n = n + 1 end
    end
  end
  return n
end

-- revert(id, n, {force?, discard_foreign?, files_only?, on_done?}) -> result | {pending=true} | nil, code, why[, extra]
-- Refused (tree_changed) when the worktree differs from the newest turn's
-- checkpoint, unless discard_foreign (BMUX-269: a separate yes from force,
-- which covers unpushed commits only; two kinds of loss, two answers); refused
-- (compacted, rewritten) when the conversation up to turn n is not what it was
-- when the turn ended, unless files_only (files only, messages kept).
-- Restores the worktree to turn n's checkpoint and cuts the conversation back
-- to that turn's anchor, together. The branch is reset to the HEAD the turn
-- ended on; commits made since that are on no remote are refused
-- (code unpushed) unless opts.force. Before anything moves, the current state
-- (uncommitted work included, the old HEAD as parent) is checkpointed to
-- refs/boggart/<id>/pre-revert-<k>, so a revert can itself be undone; only the
-- newest PRE_REVERT_KEEP of those are kept. Turns after n are forgotten: their
-- refs and rows go, and the next turn is n+1. A git step failing partway puts
-- the files back from the safety checkpoint (and says so). The thread's lease
-- is held while it works. Refused (busy) while the row is running -- a turn
-- here or elsewhere, or a run job -- and (leased) while another live process
-- holds the thread's lease. With opts.on_done the work runs on a background
-- actor and on_done(result | nil, code, why) hears the end.
function M.revert(id, n, opts)
  opts = opts or {}
  local row, code, why = get(id)
  if not row then return nil, code, why end
  n = math.tointeger(n)
  if not n or n < 0 then return nil, "bad_request", "turn must be an integer >= 0" end
  if busy and current == row.id then return nil, "busy", "a turn is running in this thread" end
  -- A running row means something is working in the worktree right now: a
  -- turn here or in another process, or a run job's child, which marks the
  -- row running without taking a lease. Resetting under it would delete its
  -- work, so the state alone refuses, whatever the lease says. (A row left
  -- running by a process that died is set idle again when serve starts.)
  if row.state == "running" then
    return nil, "busy", "thread " .. row.id .. " is running (a turn or a run job is working in "
      .. "its worktree); revert once it has finished"
  end
  -- Another live process holding the lease keeps the whole conversation in
  -- memory; its next save would bring back the messages cut here. bind()
  -- refuses this case too. Force does not override it: stop that process.
  local holder = ts().lease_other(row.id, pid())
  if holder then
    return nil, "leased", string.format("thread %s is leased by pid %s on %s; stop that process "
      .. "(or let its lease expire) before reverting", row.id, tostring(holder.owner_pid),
      tostring(holder.owner_host))
  end
  if row.state == "removed" or row.state == "archived" then
    return nil, "conflict", "thread " .. row.id .. " is " .. row.state
  end
  if not row.cwd or sys.stat(row.cwd) ~= "dir" then return nil, "conflict", "the thread has no worktree" end
  -- a foreign agent's conversation is not Boggart's to cut (BMUX-153)
  if M.foreign_agent(row) and not opts.files_only then
    return nil, "conflict", "files_only required (foreign agent)"
  end
  local turn = ts().turn(row.id, n)
  if not turn then return nil, "not_found", "thread " .. row.id .. " has no recorded turn " .. n end
  local cwd = row.cwd
  local target = turn.head or git1(cwd, { "rev-parse", "--verify", "-q", turn.sha .. "^" })
  if not target then return nil, "conflict", "turn " .. n .. " has no recorded HEAD" end
  local head = git1(cwd, { "rev-parse", "--verify", "-q", "HEAD" })
  local dropped, unpushed = {}, {}
  if head and head ~= target then
    local d = git1(cwd, { "rev-list", target .. ".." .. head }) or ""
    for sha in d:gmatch("%x+") do dropped[#dropped + 1] = sha end
    local u = git1(cwd, { "rev-list", head, "--not", target, "--remotes" }) or ""
    for sha in u:gmatch("%x+") do unpushed[#unpushed + 1] = sha end
  end
  if #unpushed > 0 and not opts.force then
    return nil, "unpushed", string.format("reverting to turn %d would drop %d unpushed commit%s; "
      .. "push them first or force", n, #unpushed, #unpushed == 1 and "" or "s"), { commits = unpushed }
  end
  -- the other repositories of a multi-repo thread (BMUX-221): each goes back
  -- to its own turn-n checkpoint. One without that checkpoint or without a
  -- worktree is skipped and named in the result; unpushed commits in any of
  -- them refuse the whole revert, as in the first.
  local multi = ts().multi_repo(row)
  local others, skipped = {}, {}
  local tref = "refs/boggart/" .. row.id .. "/turn-" .. n
  -- their turn checkpoints are taken off the loop: wait for any in flight
  -- (with a deadline) so a revert never reads a ref that is about to land
  if multi then
    local okw, wwhy = M.wait_extras(row.id)
    if not okw then return nil, "busy", wwhy end
  end
  for _, e in ipairs(multi and ts().repos(row) or {}) do
    if not e.primary then
      if not e.cwd or sys.stat(e.cwd) ~= "dir" then
        skipped[#skipped + 1] = { name = e.name, code = "no_worktree", why = "no worktree" }
      else
        local xsha = git1(e.cwd, { "rev-parse", "--verify", "-q", tref })
        local xtarget = xsha and git1(e.cwd, { "rev-parse", "--verify", "-q", xsha .. "^" })
        if not xsha or not xtarget then
          skipped[#skipped + 1] = { name = e.name, code = "no_checkpoint",
            why = "no checkpoint for turn " .. n .. " in " .. e.name }
        else
          local xhead = git1(e.cwd, { "rev-parse", "--verify", "-q", "HEAD" })
          if xhead and xhead ~= xtarget then
            local u = git1(e.cwd, { "rev-list", xhead, "--not", xtarget, "--remotes" }) or ""
            local xu = {}
            for sha in u:gmatch("%x+") do xu[#xu + 1] = sha end
            if #xu > 0 and not opts.force then
              return nil, "unpushed", string.format("reverting to turn %d would drop %d unpushed commit%s in %s; "
                .. "push them first or force", n, #xu, #xu == 1 and "" or "s", e.name), { commits = xu }
            end
            local d = git1(e.cwd, { "rev-list", xtarget .. ".." .. xhead }) or ""
            for sha in d:gmatch("%x+") do dropped[#dropped + 1] = sha end
          end
          others[#others + 1] = { e = e, sha = xsha, target = xtarget, head = xhead }
        end
      end
    end
  end
  -- the lease: no other process binds the thread while its files move
  local took_lease = false
  local function step_ttl() return M.REVERT_GIT_TIMEOUT_S + M.REVERT_LEASE_SLACK_S end
  if not (current == row.id) then
    local l, lerr = ts().lease(row.id, pid(), step_ttl())
    if not l then return nil, "leased", tostring(lerr) end
    took_lease = true
  end
  local function renew()
    if took_lease and current ~= row.id then pcall(ts().lease, row.id, pid(), step_ttl()) end
  end
  local function work_steps()
    -- the worktree must be as the newest turn left it: an edit no turn made
    -- (by hand, a discard, a tool outside a turn) is refused unless
    -- discard_foreign, and kept in the pre-revert ref then (BMUX-141). force
    -- does not cover it: it answers for unpushed commits only (BMUX-269)
    if not opts.discard_foreign then
      local last = ts().last_turn(row.id)
      if last and last.sha then
        local now_tree = snapshot_async(cwd)
        local last_tree = rgit(cwd, { "rev-parse", "--verify", "-q", last.sha .. "^{tree}" })
        -- a tree that cannot be read cannot be called unchanged (BMUX-268)
        if not (now_tree and last_tree) then
          return nil, "tree_changed", string.format("the tree could not be compared with turn %d's (%s cannot be read), "
            .. "so edits no turn made may be in it; discard_foreign reverts anyway", last.n,
            now_tree and "its checkpoint" or "the worktree")
        end
        if now_tree ~= last_tree then
          return nil, "tree_changed", string.format("the tree changed since turn %d (edits no turn made); "
            .. "discard_foreign reverts anyway, and the pre-revert ref keeps them", last.n)
        end
        for _, x in ipairs(others) do
          local xtree = require("gitdiff").snapshot(x.e.cwd)
          local xlast = rgit(x.e.cwd, { "rev-parse", "--verify", "-q",
            "refs/boggart/" .. row.id .. "/turn-" .. last.n .. "^{tree}" })
          if not (xtree and xlast) then
            return nil, "tree_changed", string.format("%s could not be compared with its turn %d (%s cannot be read), "
              .. "so edits no turn made may be in it; discard_foreign reverts anyway", x.e.name, last.n,
              xtree and "its checkpoint" or "its worktree")
          end
          if xtree ~= xlast then
            return nil, "tree_changed", string.format("%s changed since turn %d (edits no turn made); "
              .. "discard_foreign reverts anyway, and the pre-revert ref keeps them", x.e.name, last.n)
          end
        end
      end
    end
    -- the conversation must still be the one the turn's anchor counted: a
    -- compaction since then rewrote it, and cutting it at that count would
    -- keep the wrong messages. files_only restores the files and leaves the
    -- conversation alone.
    local kept0 = turn.msg_count or 0
    if row.session_id ~= nil and kept0 > 0 and not opts.files_only then
      local lost, lwhy = anchor_lost(session_messages(row), turn, kept0)
      if lost then
        return nil, lost, lwhy .. "; revert with files_only to restore the files and keep the conversation"
      end
    end
    -- the way back: everything as it is now
    -- the next k after the highest one there: pruning frees low numbers, and
    -- the newest revert must keep the highest
    local k = 0
    local have = git1(cwd, { "for-each-ref", "--format=%(refname)", "refs/boggart/" .. row.id .. "/" }) or ""
    for n2 in have:gmatch("/pre%-revert%-(%d+)") do k = math.max(k, tonumber(n2)) end
    k = k + 1
    local safety_ref = "refs/boggart/" .. row.id .. "/pre-revert-" .. k
    local safety, serr, scode = checkpoint_async(cwd, safety_ref, { target, turn.sha })
    if not safety then
      return nil, scode or "internal", "could not checkpoint the current state: " .. tostring(serr)
    end

    -- files: the branch back to the turn's HEAD, untracked files cleared, then
    -- the checkpoint's tree written over the worktree (the index stays at HEAD,
    -- so files that were untracked at the turn are untracked again)
    local steps = {
      { "reset", "-q", "--hard", target },
      { "clean", "-fdq" },
      { "restore", "--source=" .. turn.sha, "--worktree", "--", "." },
    }
    for i, a in ipairs(steps) do
      local okg, gerr = rgit(cwd, a)
      if not okg then
        -- put the files back as they were (HEAD, untracked files, the rest)
        local back = true
        if i > 1 or head then
          back = (head == nil or rgit(cwd, { "reset", "-q", "--hard", head }) ~= nil)
            and rgit(cwd, { "clean", "-fdq" }) ~= nil
            and rgit(cwd, { "restore", "--source=" .. safety, "--worktree", "--", "." }) ~= nil
        end
        return nil, "internal", "revert failed at git " .. a[1] .. ": " .. tostring(gerr)
          .. (back and "; the files were put back as they were" or "; restoring the files failed too")
          .. " (the previous state is at " .. safety_ref .. ")"
      end
    end
    local tree = snapshot_async(cwd)
    local want = git1(cwd, { "rev-parse", "--verify", "-q", turn.sha .. "^{tree}" })
    local exact = tree ~= nil and tree == want

    -- the other repositories, each the same way; one that fails is put back
    -- and reported as skipped, the others still go back
    local repos_done = {}
    for _, x in ipairs(others) do
      local xc = x.e.cwd
      local xk = 0
      local xhave = git1(xc, { "for-each-ref", "--format=%(refname)", "refs/boggart/" .. row.id .. "/" }) or ""
      for n2 in xhave:gmatch("/pre%-revert%-(%d+)") do xk = math.max(xk, tonumber(n2)) end
      local xref = "refs/boggart/" .. row.id .. "/pre-revert-" .. (xk + 1)
      local xsafe, xserr, xcode = checkpoint_async(xc, xref, { x.target, x.sha })
      if not xsafe then
        skipped[#skipped + 1] = { name = x.e.name, code = xcode or "internal",
          why = "could not checkpoint the current state: " .. tostring(xserr) }
      else
        local failed
        for _, a in ipairs({ { "reset", "-q", "--hard", x.target }, { "clean", "-fdq" },
            { "restore", "--source=" .. x.sha, "--worktree", "--", "." } }) do
          local okg, gerr = rgit(xc, a)
          if not okg then failed = "git " .. a[1] .. ": " .. tostring(gerr); break end
        end
        if failed then
          local back = (x.head == nil or rgit(xc, { "reset", "-q", "--hard", x.head }) ~= nil)
            and rgit(xc, { "clean", "-fdq" }) ~= nil
            and rgit(xc, { "restore", "--source=" .. xsafe, "--worktree", "--", "." }) ~= nil
          skipped[#skipped + 1] = { name = x.e.name, code = "internal", safety_ref = xref,
            why = "revert failed at " .. failed .. (back and "; its files were put back as they were"
              or "; restoring its files failed too") }
        else
          local xtree = snapshot_async(xc)
          local xwant = git1(xc, { "rev-parse", "--verify", "-q", x.sha .. "^{tree}" })
          repos_done[#repos_done + 1] = { name = x.e.name, sha = x.sha, head = x.target, safety_ref = xref,
            safety_sha = xsafe, exact = xtree ~= nil and xtree == xwant }
        end
      end
    end

    -- conversation: cut back to the anchor, in the store and in memory
    local kept = turn.msg_count or 0
    local sid = row.session_id
    if opts.files_only then kept = message_count(row) end
    if sid ~= nil and not opts.files_only then
      local function cut(list)
        local outl = {}
        for i = 1, math.min(kept, #(list or {})) do outl[i] = list[i] end
        return outl
      end
      local S = bog.active_session and bog.active_session()
      local live = S and S.id ~= nil and tostring(S.id) == tostring(sid)
      local okl, stored = pcall(bog.store.sess_load, sid)
      local msgs = cut(live and S.messages or (okl and stored and stored.messages) or {})
      if live then
        S.messages = msgs
        if bog.session and bog.session ~= S and tostring(bog.session.id) == tostring(sid) then bog.session.messages = msgs end
      end
      if okl and stored then
        pcall(bog.store.sess_save, sid, (live and S.title) or stored.title, (live and S.model) or stored.model, msgs)
        -- the session log too: left longer than the cut blob, a resume would
        -- take it as the newer transcript and bring the reverted turns back
        if bog.sessionlog then pcall(bog.sessionlog.sync, sid, sid, msgs) end
      end
    end

    -- turns after n are gone
    local last = ts().last_turn(row.id)
    local removed = 0
    for m = n + 1, (last and last.n or n) do
      pcall(git1, cwd, { "update-ref", "-d", "refs/boggart/" .. row.id .. "/turn-" .. m })
      for _, x in ipairs(others) do
        pcall(git1, x.e.cwd, { "update-ref", "-d", "refs/boggart/" .. row.id .. "/turn-" .. m })
      end
      removed = removed + 1
    end
    for _, x in ipairs(others) do pcall(M.prune_pre_revert, x.e.cwd, row.id, M.PRE_REVERT_KEEP) end
    ts().turns_truncate(row.id, n)
    local pruned, archived_refs = M.prune_pre_revert(cwd, row.id, M.PRE_REVERT_KEEP)
    -- meta re-read: the git work yielded, and a field written meanwhile (a PR
    -- link, settled, a title) must not be overwritten
    local fresh = ts().get(row.id) or row
    local meta = type(fresh.meta) == "table" and fresh.meta or {}
    meta.turns = n
    -- a finished thread stays done; anything else is idle again
    local state = (fresh.state == "done" or fresh.state == "archived") and fresh.state or "idle"
    local new = ts().set(row.id, { state = state, meta = meta }) or fresh
    local res = { thread_id = row.id, turn = n, sha = turn.sha, head = target, messages = kept,
      dropped_commits = dropped, removed_turns = removed, safety_ref = safety_ref, safety_sha = safety,
      exact = exact, pruned_refs = pruned, archived_refs = archived_refs,
      files_only = opts.files_only and true or nil }
    if multi then
      local first = ts().repos(row)[1]
      table.insert(repos_done, 1, { name = first.name, sha = turn.sha, head = target, safety_ref = safety_ref,
        safety_sha = safety, exact = exact })
      res.repos, res.skipped = repos_done, skipped
      if #skipped > 0 then
        local names = {}
        for _, k in ipairs(skipped) do names[#names + 1] = k.name .. " (" .. k.why .. ")" end
        res.warning = "not reverted: " .. table.concat(names, ", ")
        emit("thread:warning", { id = row.id, warning = res.warning })
      end
    end
    emit("thread:reverted", res)
    changed(new)
    return res
  end
  local function work()
    local key = coroutine.running() or "main"
    keepalive[key] = renew
    -- under on_done this is its own actor: its git goes off the loop too
    local okw, r, c, w, x = pcall(require("ship").offloop, work_steps)
    keepalive[key] = nil
    if not okw then error(r, 0) end
    return r, c, w, x
  end
  local function release()
    if took_lease and current ~= row.id then pcall(ts().release, row.id, pid()) end
  end
  if opts.on_done ~= nil then
    local on_done = opts.on_done
    local r, c, w = run_verb(row.id, "revert", { on_done = function(res, c2, w2)
      release(); return on_done(res, c2, w2)
    end }, work)
    if not r then release() end
    return r, c, w
  end
  local r, c, w = run_verb(row.id, "revert", {}, work)
  release()
  return r, c, w
end

-- ---- fork (BMUX-205) -----------------------------------------------------------------
-- fork(id, n, {title?, branch?}) -> public row, info | nil, code, why
-- A new managed thread that starts where thread `id` stood at the end of turn
-- n: its own worktree and branch, made at the turn's HEAD, with the turn's
-- checkpoint written over the files (tracked, untracked, uncommitted: the
-- index stays at HEAD, so what was uncommitted is uncommitted again), and its
-- own session holding a copy of the transcript cut at the turn's anchor.
-- parent_thread names the source; meta.forked_from {thread, turn, sha}.
-- The fork's turn-0 is the fork point, so reverting it to 0 goes back there.
--
-- The source is only read: no git command runs in its worktree, its branch
-- and refs are not written, its session is not saved. The fork shares no
-- mutable ref with it (refs/boggart/<fork id>/..., its own branch); the
-- commits both point at are immutable objects.
-- Refused (compacted, rewritten) when the transcript up to turn n is not what
-- it was: the anchor then no longer counts the messages it did.
M.FORK_TITLE_MAX = 200

-- An attached thread (unmanaged, BTEAM-79) has no worktree or branch of its
-- own to copy: its files are the directory's, shared with whoever else works
-- there. Its fork is a conversation fork: a new thread attached to the same
-- cwd, with its own session holding a copy of the transcript, cut at turn n's
-- anchor when n is given and whole otherwise. ACP's session/fork is this.
local function fork_attached(row, n, opts)
  if type(row.cwd) ~= "string" or sys.stat(row.cwd) ~= "dir" then
    return nil, "conflict", "the thread's directory is gone: " .. tostring(row.cwd)
  end
  local msgs = session_messages(row)
  local kept = #msgs
  if n ~= nil then
    local turn = ts().turn(row.id, n)
    if not turn then return nil, "not_found", "thread " .. row.id .. " has no recorded turn " .. n end
    kept = math.tointeger(turn.msg_count) or 0
    local lost, lwhy = anchor_lost(msgs, turn, kept)
    if lost then return nil, lost, lwhy .. "; its messages no longer exist as they were" end
  end
  local cut = {}
  for i = 1, kept do cut[i] = msgs[i] end
  local okc, copy = pcall(function() return json.decode(json.encode(cut)) end)
  if not okc or type(copy) ~= "table" then return nil, "internal", "the transcript could not be copied" end
  local smeta = type(row.meta) == "table" and row.meta or {}
  local title = opts.title or (string.format("%s (fork)", tostring(row.title or row.id))):sub(1, M.FORK_TITLE_MAX)
  local new, code, why = M.attach({ cwd = row.cwd, title = title, model = row.model, source = smeta.source,
    sandbox = require("threadmode").sandbox(row) })
  if not new then return nil, code, why end
  local sid
  if kept > 0 then
    local okl, src = pcall(bog.store.sess_load, row.session_id)
    local project = okl and type(src) == "table" and src.project or nil
    local model = require("threadmodel").effective(new)
    local oks, s2 = pcall(bog.store.sess_create, title, model, project)
    if not oks or not s2 then pcall(ts().remove, new.id, {}); return nil, "internal", "fork: the session could not be created" end
    sid = s2
    if not pcall(bog.store.sess_save, sid, title, model, copy) then
      pcall(ts().remove, new.id, {})
      return nil, "internal", "fork: the transcript could not be saved"
    end
  end
  local cur = ts().get(new.id) or new
  local m = type(cur.meta) == "table" and cur.meta or {}
  m.forked_from = { thread = row.id, turn = n }
  -- the source's own mode goes with it; a mode the project set was already
  -- applied by attach
  if smeta.perm_mode ~= nil and smeta.perm_mode_source ~= "project" then
    m.perm_mode, m.perm_mode_source = smeta.perm_mode, smeta.perm_mode_source
  end
  local fields = { meta = m, parent_thread = row.id }
  if sid then fields.session_id = sid end
  local final = ts().set(new.id, fields) or cur
  emit("thread:forked", { thread_id = final.id, from = row.id, turn = n, exact = true })
  changed(final)
  return M.public(final), { from = row.id, turn = n, messages = kept, exact = true }
end

function M.fork(id, n, opts)
  opts = opts or {}
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if n ~= nil then
    n = math.tointeger(n)
    if not n or n < 0 then return nil, "bad_request", "turn must be an integer >= 0" end
  end
  if opts.title ~= nil and (type(opts.title) ~= "string" or not opts.title:find("%S")
    or #opts.title > M.FORK_TITLE_MAX) then
    return nil, "bad_request", "title must be 1.." .. M.FORK_TITLE_MAX .. " characters"
  end
  if not row.managed then return fork_attached(row, n, opts) end
  if not n then return nil, "bad_request", "turn must be an integer >= 0" end
  if type(row.repo) ~= "string" or row.repo == "" then
    return nil, "conflict", "only a managed thread (its own worktree and branch) or an attached one can be forked"
  end
  if sys.stat(row.repo) ~= "dir" then return nil, "conflict", "the thread's repository is gone: " .. row.repo end
  if opts.title ~= nil and (type(opts.title) ~= "string" or not opts.title:find("%S")
    or #opts.title > M.FORK_TITLE_MAX) then
    return nil, "bad_request", "title must be 1.." .. M.FORK_TITLE_MAX .. " characters"
  end
  local turn = ts().turn(row.id, n)
  if not turn then return nil, "not_found", "thread " .. row.id .. " has no recorded turn " .. n end
  local repo = row.repo
  if not git1(repo, { "cat-file", "-e", turn.sha .. "^{commit}" }) then
    return nil, "conflict", "turn " .. n .. "'s checkpoint " .. turn.sha .. " is gone"
  end
  local base = turn.head
  if not base then
    base = git1(repo, { "rev-parse", "--verify", "-q", turn.sha .. "^" })
    if not base then return nil, "conflict", "turn " .. n .. " has no recorded HEAD" end
  end

  -- the transcript up to the turn's anchor, copied (never the live tables)
  local kept = math.tointeger(turn.msg_count) or 0
  local msgs = session_messages(row)
  local lost, lwhy = anchor_lost(msgs, turn, kept)
  if lost then return nil, lost, lwhy .. "; its messages no longer exist as they were" end
  local cut = {}
  for i = 1, kept do cut[i] = msgs[i] end
  local okc, copy = pcall(function() return json.decode(json.encode(cut)) end)
  if not okc or type(copy) ~= "table" then return nil, "internal", "the transcript could not be copied" end

  local title = opts.title or (string.format("%s (fork @ turn %d)", tostring(row.title or row.id), n)):sub(1, M.FORK_TITLE_MAX)
  local prefix = require("threadconfig").resolve("thread.branch_prefix", repo)
  local new, warn = ts().create_worktree({ repo = repo, title = title, base = base, branch = opts.branch,
    branch_prefix = prefix, model = row.model, provider = row.provider, parent_thread = row.id,
    sandbox = require("threadmode").sandbox(row) })
  if not new then
    warn = tostring(warn)
    local c = (warn:find("^invalid branch name:") or warn:find("^base does not resolve:")) and "bad_request"
      or (warn:find("^branch exists:") or warn:find("^path exists:")) and "conflict" or "internal"
    return nil, c, warn
  end
  local function undo(c, w)
    pcall(ts().discard, new.id)
    return nil, c, w
  end

  -- files: the checkpoint's tree over the new worktree; the index stays at
  -- HEAD (as revert leaves it), so files untracked at the turn are untracked
  local cwd = new.cwd
  local okr, rerr = git1(cwd, { "restore", "--source=" .. turn.sha, "--worktree", "--", "." })
  if not okr then return undo("internal", "fork: restoring turn " .. n .. "'s files failed: " .. tostring(rerr)) end
  local tree
  if require("ship").is_offloop() then tree = snapshot_async(cwd)
  else local okt, t = pcall(git.snapshot, cwd); tree = okt and t or nil end
  local want = git1(cwd, { "rev-parse", "--verify", "-q", turn.sha .. "^{tree}" })
  local exact = tree ~= nil and tree == want

  -- the fork's turn-0 is the fork point (create_worktree took it before the
  -- files moved)
  local ref0 = "refs/boggart/" .. new.id .. "/turn-0"
  if not git1(repo, { "update-ref", ref0, turn.sha }) then
    return undo("internal", "fork: could not point " .. ref0 .. " at the checkpoint")
  end

  -- the transcript: a session of its own
  local okl, src = pcall(bog.store.sess_load, row.session_id)
  local project = okl and type(src) == "table" and src.project or nil
  local model = require("threadmodel").effective(new)
  local sid
  if kept > 0 or row.session_id ~= nil then
    local oks, s2 = pcall(bog.store.sess_create, title, model, project)
    if not oks or not s2 then return undo("internal", "fork: the session could not be created") end
    sid = s2
    local okv = pcall(bog.store.sess_save, sid, title, model, copy)
    if not okv then return undo("internal", "fork: the transcript could not be saved") end
  end
  local okt, terr = ts().turn_record(new.id, 0, { sha = turn.sha, ref = ref0, head = base, msg_count = kept,
    session_id = sid, msg_hash = kept > 0 and msg_digest(copy, kept) or nil })
  if not okt then return undo("internal", "fork: turn-0 record: " .. tostring(terr)) end

  local cur = ts().get(new.id) or new
  local m = type(cur.meta) == "table" and cur.meta or {}
  local smeta = type(row.meta) == "table" and row.meta or {}
  m.forked_from = { thread = row.id, turn = n, sha = turn.sha }
  -- the source's mode goes with it, with its source: a repository's mode
  -- stays one that only narrows
  if smeta.perm_mode ~= nil then
    m.perm_mode, m.perm_mode_source = smeta.perm_mode, smeta.perm_mode_source
  end
  -- a model switch before the fork point keeps its handoff view
  if type(smeta.handoff) == "table" and (math.tointeger(smeta.handoff.at) or 0) <= kept then
    local okh, h = pcall(function() return json.decode(json.encode(smeta.handoff)) end)
    if okh then m.handoff = h end
  end
  m.turns = 0
  local fields = { meta = m, state = "idle" }
  if sid then fields.session_id = sid end
  local final = ts().set(new.id, fields) or cur
  local info = { from = row.id, turn = n, sha = turn.sha, head = base, messages = kept, exact = exact,
    warning = warn }
  emit("thread:forked", { thread_id = final.id, from = row.id, turn = n, sha = turn.sha, exact = exact })
  changed(final)
  return M.public(final), info
end

-- ---- reject a file or a hunk (BMUX-160) --------------------------------------------
-- reject(id, {paths?, hunks?, to?, force?, on_done?}) -> result | {pending=true} | nil, code, why
-- Puts single files, or single hunks of a file, back to what they were at the
-- thread's base (to = "base", the merge-base with the base branch: what the
-- thread diff shows them against) or at the end of a turn (to = "turn:N").
--   paths = { "a.txt", ... }               each file as it was there; a file
--                                          that did not exist there is deleted
--   hunks = { {path = "a.txt", hunk = 2} } hunk k (from 1) of that file's diff
--                                          from the target to the worktree,
--                                          applied in reverse to the worktree;
--                                          expect = its review.hunk_digest as
--                                          the person saw it: another text
--                                          there by now is refused, before
--                                          anything moves (hunk_changed)
-- Only files that differ between the target and the worktree (the safety
-- checkpoint below) are touched; any other named path -- a directory, an
-- ignored file, a path through a symlinked directory -- is reported
-- "unchanged", and nothing is ever unlinked through a symlinked parent.
-- Hunk numbers follow the target: for turn:N they count in the diff against
-- turn N's content, not the branch diff.
-- Only the worktree changes: the index, HEAD and the branch do not, and the
-- conversation is not touched. Before anything moves the current state is
-- checkpointed to refs/boggart/<id>/pre-reject-<k> (the newest
-- PRE_REVERT_KEEP are kept), so a reject can be undone. Refused (busy) while a
-- turn or a run job works in the worktree unless opts.force, and (leased)
-- while another live process holds the thread, force or not (stop it first). The git work
-- runs as proc children with deadlines; with opts.on_done on a background
-- actor (as revert).
M.REJECT_MAX = 200            -- paths + hunks in one reject

local function parse_hunks(patch)
  -- header lines (diff --git .. +++), then each "@@" hunk with its lines
  local header, hunks, cur = {}, {}, nil
  for line in (patch .. (patch:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do
    if line:sub(1, 2) == "@@" then
      cur = { line }
      hunks[#hunks + 1] = cur
    elseif cur then
      cur[#cur + 1] = line
    else
      header[#header + 1] = line
    end
  end
  return header, hunks
end
M._parse_hunks = parse_hunks

function M.reject(id, opts)
  opts = opts or {}
  local row, code, why = get(id)
  if not row then return nil, code, why end
  local review = require("review")
  local paths, hunks = {}, {}
  for _, p in ipairs(type(opts.paths) == "table" and opts.paths or {}) do
    local sp, perr = review.safe_path(p)
    if not sp then return nil, "bad_request", "path " .. string.format("%q", tostring(p)) .. ": " .. tostring(perr) end
    paths[#paths + 1] = sp
  end
  for _, h in ipairs(type(opts.hunks) == "table" and opts.hunks or {}) do
    local sp, perr = review.safe_path(type(h) == "table" and h.path or nil)
    if not sp then return nil, "bad_request", "hunk path: " .. tostring(perr) end
    local k = type(h) == "table" and math.tointeger(h.hunk) or nil
    if not k or k < 1 then return nil, "bad_request", "hunk must be an integer >= 1" end
    if h.expect ~= nil and type(h.expect) ~= "string" then return nil, "bad_request", "`expect` must be a string" end
    hunks[#hunks + 1] = { path = sp, hunk = k, expect = h.expect }
  end
  if #paths + #hunks == 0 then return nil, "bad_request", "name at least one path or hunk" end
  if #paths + #hunks > M.REJECT_MAX then return nil, "bad_request", "at most " .. M.REJECT_MAX .. " paths and hunks" end
  local to = opts.to or "base"
  local turn_n
  if to ~= "base" then
    turn_n = math.tointeger(tonumber(tostring(to):match("^turn:(%d+)$")))
    if not turn_n then return nil, "bad_request", "to must be base or turn:N" end
  end
  if row.state == "removed" or row.state == "archived" then
    return nil, "conflict", "thread " .. row.id .. " is " .. row.state
  end
  if not row.cwd or sys.stat(row.cwd) ~= "dir" then return nil, "conflict", "the thread has no worktree" end
  if not opts.force then
    if busy and current == row.id then return nil, "busy", "a turn is running in this thread (force to reject anyway)" end
    if row.state == "running" then
      return nil, "busy", "thread " .. row.id .. " is running (a turn or a run job is working in its worktree); "
        .. "reject once it has finished, or force"
    end
  end
  local holder = ts().lease_other(row.id, pid())
  if holder then
    return nil, "leased", string.format("thread %s is leased by pid %s on %s", row.id,
      tostring(holder.owner_pid), tostring(holder.owner_host))
  end
  local cwd = row.cwd
  -- the target commit: a turn's checkpoint (from the store, so a 404 is
  -- synchronous), or the merge-base the thread diff uses (resolved in work(),
  -- through proc children, so no git runs on the serve loop)
  local turn_sha
  if turn_n then
    local turn = ts().turn(row.id, turn_n)
    if not turn then return nil, "not_found", "thread " .. row.id .. " has no recorded turn " .. turn_n end
    turn_sha = turn.sha
  end
  local base_rev = row.base_sha or row.base or "HEAD"

  -- every git step of a reject: a proc child with a deadline and a scrubbed
  -- environment, the user's diff-prefix settings overridden (diff.noprefix=true
  -- makes a patch `git apply` cannot read). raw keeps the output byte for byte
  -- (a patch whose last line is a blank context line must keep it).
  local function g(args, raw)
    local argv = { "git", "--literal-pathspecs", "-c", "core.quotepath=false",
      "-c", "diff.noprefix=false", "-c", "diff.mnemonicprefix=false" }
    for _, v in ipairs(args) do argv[#argv + 1] = v end
    local okp, r = pcall(require("proc").run, { argv = argv, cwd = cwd, env = require("ship").quiet_env(),
      timeout_s = M.REVERT_GIT_TIMEOUT_S })
    if not okp then return nil, "git could not start: " .. tostring(r) end
    if r.timed_out then return nil, "git " .. tostring(args[1]) .. " timed out (killed)" end
    if r.code ~= 0 then return nil, ((r.out or "") ~= "" and r.out or ("git exited " .. tostring(r.code))) end
    if raw then return r.out or "" end
    return ((r.out or ""):gsub("%s+$", ""))
  end

  -- inside(p): nothing done to p can land outside the tree or in .git. Every
  -- parent of p that exists under the worktree is a real directory, not a
  -- symlink or a file, and no segment is .git (any case). The walk stops at
  -- the first parent that does not exist: the agent may have deleted a whole
  -- directory, nothing below a missing directory can be a link, and git
  -- restore / git apply create the missing directories themselves (neither
  -- writes through a symlink). The separator is the platform's: on POSIX a
  -- backslash is part of a name.
  local SEP = package.config:sub(1, 1) == "\\" and "[^/\\]+" or "[^/]+"
  local function inside(p)
    local cur, segs = cwd, {}
    for seg in p:gmatch(SEP) do
      if seg:lower() == ".git" then return false end
      segs[#segs + 1] = seg
    end
    for i = 1, #segs - 1 do
      cur = cur .. "/" .. segs[i]
      local kind = sys.lstat(cur)
      if kind == nil then return true end
      if kind ~= "dir" then return false end
    end
    return true
  end
  -- remove(p): unlink a file or a symlink (never what it points at) under the
  -- worktree; a directory or anything reached through a symlink is left alone
  local function remove(p)
    if not inside(p) then return nil, "a parent of " .. p .. " is not a directory in the worktree" end
    local kind = sys.lstat(cwd .. "/" .. p)
    if kind == nil then return true end
    if kind ~= "file" and kind ~= "link" then return nil, p .. " is not a file" end
    return os.remove(cwd .. "/" .. p)
  end

  local function work()
    local target = turn_sha
    if not target then
      local b = tostring(base_rev)
      if b:sub(1, 1) == "-" or b:find("[%c%s]") then return nil, "conflict", "the thread's base is not a usable revision" end
      local base = g({ "rev-parse", "--verify", "-q", "--end-of-options", b .. "^{commit}" })
      if not base or not base:match("^%x+$") then return nil, "conflict", "base " .. string.format("%q", b) .. " is not a commit" end
      target = g({ "merge-base", base, "HEAD" })
      if not target or not target:match("^%x+$") then return nil, "conflict", "no merge-base of the thread's base and HEAD" end
    end
    local k = 0
    local have = g({ "for-each-ref", "--format=%(refname)", "refs/boggart/" .. row.id .. "/" }) or ""
    for n2 in have:gmatch("/pre%-reject%-(%d+)") do k = math.max(k, tonumber(n2)) end
    k = k + 1
    local safety_ref = "refs/boggart/" .. row.id .. "/pre-reject-" .. k
    local named = {}
    for _, p in ipairs(paths) do named[#named + 1] = p end
    for _, h in ipairs(hunks) do named[#named + 1] = h.path end
    local safety, serr, scode = checkpoint_async(cwd, safety_ref, { target }, named)
    if not safety then return nil, scode or "internal", "could not checkpoint the current state: " .. tostring(serr) end
    -- The only paths a reject may touch: those that differ between the target
    -- and the worktree as it is now (the safety checkpoint). git records no
    -- path below a symlink, nothing ignored and nothing in .git, so a name the
    -- diff lacks -- a path through a symlinked directory, an ignored file, a
    -- directory -- is reported unchanged and never deleted (BMUX-160).
    local names, nerr = g({ "diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", target, safety }, true)
    if not names then return nil, "internal", "listing the changed paths failed: " .. tostring(nerr) end
    local differs = {}
    for n in names:gmatch("([^\0]+)") do differs[n] = true end
    -- p's hunks, numbered in the diff from the target to the worktree as it is
    -- before this reject touches it (the safety checkpoint's tree)
    local function hunks_of(p)
      local patch, perr = g({ "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames",
        "--src-prefix=a/", "--dst-prefix=b/", target, safety, "--", p }, true)
      if not patch then return nil, "diff of " .. p .. " failed: " .. tostring(perr) end
      if patch:find("\nBinary files ", 1, true) or patch:find("^Binary files ") then
        return nil, p .. " is binary; reject the whole file"
      end
      return parse_hunks(patch)
    end
    -- renamed_hunks_of(p): the same for a file the diffs show as renamed (they
    -- are made with -M), against its old name's content, or nil when p is no
    -- rename. The header names p on both sides, so a hunk is taken back in p
    -- and the rename itself stays.
    local function renamed_hunks_of(p)
      if g({ "cat-file", "-e", target .. ":" .. p }) then return nil end
      local list = g({ "diff", "--name-status", "-z", "--no-ext-diff", "-M", "--diff-filter=R", target, safety }, true)
      local old
      for o, n in (list or ""):gmatch("R%d*%z([^%z]+)%z([^%z]+)%z") do if n == p then old = o end end
      if not old then return nil end
      local patch = g({ "diff", "--no-color", "--no-ext-diff", "--no-textconv", "-M",
        "--src-prefix=a/", "--dst-prefix=b/", target, safety, "--", old, p }, true)
      local header, hs = parse_hunks(patch or "")
      for _, l in ipairs(header) do
        if l:sub(1, 4) == "+++ " then return { "--- " .. l:sub(5):gsub("b/", "a/", 1), l }, hs end
      end
      return nil   -- no text hunks (a pure rename, a binary file)
    end
    -- a hunk is named by its number in the diff the person saw: the thread's
    -- or a turn's (a rename shown as one), or one file's own, where a renamed
    -- file is all new. The agent may have edited since: the ones that say what
    -- they expect must still be it.
    local shown = {}
    local function wrong_hunk(p, hs)
      for _, h in ipairs(hunks) do
        if h.path == p and h.expect then
          local cur = type(hs) == "table" and hs[h.hunk]
          if not cur or review.hunk_digest(table.concat(cur, "\n")) ~= h.expect:lower() then return h.hunk end
        end
      end
    end
    for _, h in ipairs(hunks) do
      local p = h.path
      if not shown[p] and differs[p] then
        local header, hs = renamed_hunks_of(p)
        if not header or wrong_hunk(p, hs) then header, hs = hunks_of(p) end
        shown[p] = { header, hs }
      end
      local bad = wrong_hunk(p, shown[p] and shown[p][2])
      if bad then
        g({ "update-ref", "-d", safety_ref })
        return nil, "hunk_changed", string.format("hunk %d of %s is not the one that was shown any more "
          .. "(the file was edited since); nothing was discarded, load the diff again", bad, p)
      end
    end
    local touched = {}
    local function undo(msg)
      -- every file the reject touched back as it was; one that cannot be (its
      -- directory is a symlink now) is named, never reported as put back
      local left = {}
      for _, p in ipairs(touched) do
        local back
        if g({ "cat-file", "-e", safety .. ":" .. p }) then
          back = inside(p) and g({ "restore", "--source=" .. safety, "--worktree", "--", p }) and inside(p)
        else
          back = remove(p)
        end
        if not back then left[#left + 1] = p end
      end
      if #left > 0 then
        return nil, "internal", msg .. " (not put back: " .. table.concat(left, ", ")
          .. "; the previous content is at " .. safety_ref .. ")"
      end
      return nil, "internal", msg .. " (the files were put back; the previous state is at " .. safety_ref .. ")"
    end
    -- inside(p) and the git step after it are two steps, and the worktree is
    -- live (force allows a running turn): a parent swapped for a symlink
    -- between them is not written through, git replaces the link (restore) or
    -- refuses the path (apply). Looked at again after the step, so a reject
    -- never reports a file it put back somewhere p no longer names (BMUX-270).
    local function swapped(p)
      return "a parent of " .. p .. " stopped being a directory in the worktree while it was put back"
    end
    local done_paths, done_hunks = {}, {}
    for _, p in ipairs(paths) do
      if not differs[p] then
        done_paths[#done_paths + 1] = { path = p, action = "unchanged",
          why = "not a file that differs from the target" }
      elseif not inside(p) then
        return undo("a parent of " .. p .. " is not a directory in the worktree")
      elseif g({ "cat-file", "-e", target .. ":" .. p }) then
        touched[#touched + 1] = p
        local okr, rerr = g({ "restore", "--source=" .. target, "--worktree", "--", p })
        if not okr then return undo("restoring " .. p .. " failed: " .. tostring(rerr)) end
        if not inside(p) then return undo(swapped(p)) end
        done_paths[#done_paths + 1] = { path = p, action = "restored" }
      else
        touched[#touched + 1] = p
        local okd, derr = remove(p)
        if not okd then return undo("deleting " .. p .. " failed: " .. tostring(derr)) end
        done_paths[#done_paths + 1] = { path = p, action = "deleted" }
      end
    end
    if #hunks > 0 then
      local by_path, order = {}, {}
      for _, h in ipairs(hunks) do
        if not by_path[h.path] then by_path[h.path] = {}; order[#order + 1] = h.path end
        by_path[h.path][h.hunk] = true
      end
      for _, p in ipairs(order) do
        if not differs[p] then return undo(p .. " does not differ from the target; it has no hunks") end
        if not inside(p) then return undo("a parent of " .. p .. " is not a directory in the worktree") end
        local header, hs = shown[p][1], shown[p][2]
        if not header then return undo(hs) end
        local pick = {}
        for kk in pairs(by_path[p]) do
          if not hs[kk] then return undo(p .. " has no hunk " .. kk .. " (it has " .. #hs .. ")") end
        end
        for kk, h in ipairs(hs) do
          if by_path[p][kk] then for _, l in ipairs(h) do pick[#pick + 1] = l end end
        end
        local text = table.concat(header, "\n") .. "\n" .. table.concat(pick, "\n") .. "\n"
        local gp = g({ "rev-parse", "--git-path", "boggart-reject.patch" })
        if not gp then return undo("no git directory") end
        if gp:sub(1, 1) ~= "/" and not gp:match("^%a:[/\\]") then gp = cwd .. "/" .. gp end
        gp = gp .. "-" .. tostring(uv.os_getpid())
        local f = io.open(gp, "wb")
        if not f then return undo("cannot write " .. gp) end
        f:write(text); f:close()
        touched[#touched + 1] = p
        local oka, aerr = g({ "apply", "-R", "--whitespace=nowarn", gp })
        os.remove(gp)
        if not oka then return undo("reverse-applying " .. p .. " failed: " .. tostring(aerr)) end
        if not inside(p) then return undo(swapped(p)) end
        local ks = {}
        for kk in pairs(by_path[p]) do ks[#ks + 1] = kk end
        table.sort(ks)
        done_hunks[#done_hunks + 1] = { path = p, hunks = ks }
      end
    end
    local pruned = 0
    do
      local out = g({ "for-each-ref", "--format=%(refname)", "refs/boggart/" .. row.id .. "/" }) or ""
      local ks = {}
      for ref in out:gmatch("[^\n]+") do
        local n3 = tonumber(ref:match("/pre%-reject%-(%d+)$"))
        if n3 then ks[#ks + 1] = n3 end
      end
      table.sort(ks)
      for i = 1, #ks - M.PRE_REVERT_KEEP do
        if g({ "update-ref", "-d", "refs/boggart/" .. row.id .. "/pre-reject-" .. ks[i] }) then pruned = pruned + 1 end
      end
    end
    local res = { thread_id = row.id, to = to, target = target, paths = done_paths, hunks = done_hunks,
      safety_ref = safety_ref, safety_sha = safety, pruned_refs = pruned }
    emit("thread:rejected", res)
    changed(ts().get(row.id))
    return res
  end
  local r, c, w = run_verb(row.id, "reject", { on_done = opts.on_done }, work)
  return r, c, w
end

-- resume(id) -> public row, session id | nil, code, why
-- Pick a thread back up (after a restart, or from the archive): an archived
-- thread is unarchived, then bound -- its session resumed, its worktree
-- entered, its lease taken -- so the next prompt continues where it stopped.
-- While another thread's turn runs, the active session and the directory are
-- that turn's: the thread is made ready, and its own next turn binds it.
function M.resume(id)
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if busy and current == row.id then return nil, "busy", "a turn is running in this thread" end
  if row.state == "removed" then return nil, "conflict", "thread " .. row.id .. " is removed" end
  if busy then
    if row.cwd and sys.stat(row.cwd) ~= "dir" then
      return nil, "conflict", "the thread's worktree is gone: " .. row.cwd
    end
    local held = ts().lease_other(row.id, pid())
    if held then
      return nil, "conflict", string.format("thread %s is leased by pid %s on %s", row.id,
        tostring(held.owner_pid), tostring(held.owner_host))
    end
  end
  if row.state == "archived" then
    row = ts().set(row.id, { state = "idle" }) or row
    emit("thread:unarchived", { thread_id = row.id })
  end
  if not busy then return M.bind(row.id) end
  if row.state == "draft" or row.state == "running" then row = ts().set(row.id, { state = "idle" }) or row end
  changed(row)
  return M.public(row), row.session_id and tostring(row.session_id) or nil
end

-- diff(id, {path?, mode?, commit?, limit?, max_bytes?, stat_only?}) -> review result | nil, code, why
-- mode: branch (default: the worktree against the merge-base), uncommitted
-- (against HEAD) or commits (the list); commit = one of the thread's commits.
-- Against base_sha, the commit the thread forked from: `base` may be a name
-- such as HEAD that means something else inside the worktree.
function M.diff(id, opts)
  opts = opts or {}
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if not row.cwd or sys.stat(row.cwd) ~= "dir" then return nil, "conflict", "the thread has no worktree" end
  local review = require("review")
  local entry = ts().repo_entry(row, opts.repo)
  if not entry then return nil, "not_found", "thread " .. row.id .. " has no repository " .. tostring(opts.repo) end
  if not entry.cwd or sys.stat(entry.cwd) ~= "dir" then return nil, "conflict", "no worktree for " .. entry.name end
  local t = { cwd = entry.cwd, base = entry.base_sha or entry.base or "HEAD", id = row.id }
  -- to = "turn:N": against the end of turn N, the diff a reject to it counts
  -- its hunks in (BMUX-348); the first repository's, as reject is
  if opts.to ~= nil and opts.to ~= "base" then
    local n = math.tointeger(tonumber(tostring(opts.to):match("^turn:(%d+)$")))
    if not n then return nil, "bad_request", "to must be base or turn:N" end
    if entry.cwd ~= row.cwd then return nil, "bad_request", "to is for the thread's first repository" end
    local turn = ts().turn(row.id, n)
    if not turn then return nil, "not_found", "thread " .. row.id .. " has no recorded turn " .. n end
    t.from = turn.sha
  end
  local res, err, code2
  local o = { max_bytes = opts.max_bytes, stat_only = opts.stat_only }
  if opts.path then
    res, err = review.file(t, opts.path, { max_bytes = opts.max_bytes })
  elseif opts.commit then
    res, err, code2 = review.commit(t, opts.commit, o)
  elseif opts.mode == "uncommitted" then
    res, err = review.uncommitted(t, o)
  elseif opts.mode == "commits" then
    res, err = review.commits(t, { limit = opts.limit })
  else
    res, err = review.thread(t, o)
  end
  if not res then return nil, code2 or "internal", tostring(err) end
  res.thread_id = row.id
  res.mode = opts.commit and "commit" or opts.path and "file" or opts.mode or "branch"
  if ts().multi_repo(row) then
    res.repo = entry.name
    res.repos = {}
    for _, e in ipairs(ts().repos(row)) do res.repos[#res.repos + 1] = e.name end
  end
  return res
end

-- ---- commit and push ---------------------------------------------------------
git_out = function(cwd, args)
  local out, code = require("ship").git_any(cwd, args)   -- off the loop inside an offloop actor
  if out == nil then return nil, tostring(code) end
  if code ~= 0 then return nil, (out ~= "" and out or ("git exited " .. tostring(code))) end
  return (out:gsub("%s+$", ""))
end

-- The repository's default branch: the remote's HEAD when there is one, else
-- init.defaultBranch, else whichever of main/master exists.
function M.default_branch(cwd, remote)
  remote = remote or "origin"
  local ref = git_out(cwd, { "symbolic-ref", "--quiet", "refs/remotes/" .. remote .. "/HEAD" })
  if ref then
    local name = ref:match("^refs/remotes/" .. remote:gsub("%p", "%%%0") .. "/(.+)$")
    if name then return name end
  end
  local cfg = git_out(cwd, { "config", "--get", "init.defaultBranch" })
  if cfg and cfg ~= "" then return cfg end
  for _, b in ipairs({ "main", "master" }) do
    if git_out(cwd, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. b }) then return b end
  end
  return nil
end

-- The default branch and every name the base goes by are off limits.
local function guarded(row, branch, remote)
  local def = M.default_branch(row.cwd, remote)
  if def and branch == def then return "the default branch (" .. def .. ")" end
  for _, b in ipairs({ "main", "master" }) do
    if branch == b then return "the protected branch " .. b end
  end
  if row.base and branch == row.base and row.base ~= "HEAD" then return "the thread's base branch (" .. row.base .. ")" end
  return nil
end

-- perm.decide over the command this amounts to, on a copy of the state so the
-- repeat-call guard's history is left alone.
local function decide(command)
  local perm = require("perm")
  local st = {}
  for k, v in pairs(perm.state()) do st[k] = v end
  st.recent = {}
  return perm.decide("bash", { command = command }, st)
end

-- gate(command | {commands...}, confirmed): every command is decided; any deny
-- refuses, any ask needs confirmed. A compound op lists each command it runs,
-- so a rule written against any one of them holds.
-- shown, optional: what a confirm names, one entry per step the yes covers
-- (the pr verb checks two spellings of its push, but the person confirms one
-- push and one `gh pr create`, BMUX-238). Without it, every asked command.
local function gate(commands, confirmed, shown)
  if type(commands) == "string" then commands = { commands } end
  local asked, why1 = {}, nil
  for _, command in ipairs(commands) do
    local verdict, why = decide(command)
    if verdict == "deny" then
      return nil, "forbidden", "permission denied: " .. command .. (why and (" (" .. why .. ")") or "")
    end
    if verdict == "ask" then asked[#asked + 1] = command; why1 = why1 or why end
  end
  if #asked > 0 and not confirmed then
    local list = shown or asked
    return nil, "confirm_required", "confirm to run: " .. table.concat(list, ", then ")
      .. (why1 and (" (" .. why1 .. ")") or "")
  end
  return true
end
-- the same gate for a verb that runs elsewhere (the merge, BMUX-201)
M.gate = gate

local function live_branch(row)
  local branch = require("ship").current_branch_any(row.cwd)
  if not branch then return nil, "conflict", "the worktree is not on a branch (detached HEAD)" end
  if row.branch and branch ~= row.branch then
    return nil, "conflict", "the worktree is on " .. branch .. ", not the thread's branch " .. row.branch
  end
  return branch
end

local function usable(id, needs_idle)
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if not row.cwd or sys.stat(row.cwd) ~= "dir" then return nil, "conflict", "the thread has no worktree" end
  if needs_idle and busy and current == id then return nil, "busy", "a turn is running in this thread" end
  if type(_G.git) ~= "table" or not git.run then return nil, "internal", "git capability unavailable" end
  return row
end

-- ---- running the ship verbs ----------------------------------------------------
-- Commit and push run through lua/ship.lua, whose git calls are proc.lua
-- children: under a coroutine they yield "proc" while git runs, off one they
-- block on the loop, and every call has a timeout that kills the child's
-- process group. A push talks to the network, so on the serve loop it must
-- never run on the caller's stack: with opts.on_done the verb is started as a
-- background scheduler actor and on_done(result | nil, code, why) runs when it
-- is finished; the call itself returns {pending=true}. A refusal found before
-- git starts (validation, perm, the guard) is returned directly either way,
-- and on_done is not called. Without on_done the verb runs in place: right
-- under a coroutine (it yields) and on the main thread of a script; inside a
-- loop callback it would deadlock the loop, so it is refused there.
M.PUSH_TIMEOUT = 120          -- seconds before an unfinished push is killed
local inflight = {}           -- thread id -> {kind, actor, on_done} while a verb runs
local seq = 0

function M.pushing(id) return inflight[id] ~= nil and inflight[id].kind == "push" end
function M.inflight(id) return inflight[id] and inflight[id].kind end

local function busy_why(id) return "a " .. inflight[id].kind .. " is already running for this thread" end

-- Stop every push still in flight (serve calls this on its way out): the
-- actor is dropped, so the push goes no further, its git and ssh children are
-- killed with their process groups (they would otherwise outlive the daemon),
-- and on_done hears it was stopped. Returns how many were stopped.
function M.shutdown()
  local sched = (bog and bog.sched) or require("sched")
  local n = 0
  for id, job in pairs(inflight) do
    if job.kind == "push" or job.kind == "pr" then
      inflight[id] = nil
      if job.actor then pcall(sched.kill, job.actor) end
      n = n + 1
      if job.on_done then pcall(job.on_done, nil, "internal", "git push: stopped, the host is shutting down") end
    end
  end
  require("proc").kill_tagged("threadops:push:")
  return n
end

run_verb = function(id, kind, opts, work)
  if inflight[id] then return nil, "busy", busy_why(id) end
  if opts.on_done ~= nil then
    if type(opts.on_done) ~= "function" then return nil, "bad_request", "on_done must be a function" end
    local sched = (bog and bog.sched) or require("sched")
    seq = seq + 1
    local job = { kind = kind, actor = "threadops:" .. kind .. ":" .. id .. ":" .. seq, on_done = opts.on_done }
    inflight[id] = job
    sched.add(job.actor, coroutine.create(function()
      local okw, r, c, w = pcall(work)
      if inflight[id] ~= job then return end     -- stopped meanwhile: already answered
      inflight[id] = nil
      if not okw then r, c, w = nil, "internal", tostring(r) end
      local okc, cerr = pcall(job.on_done, r, c, w)
      if not okc and bog.log then bog.log("threadops: " .. kind .. " on_done failed: " .. tostring(cerr)) end
    end), { background = true })
    return { pending = true }
  end
  if not coroutine.isyieldable() and uv.loop_mode() ~= nil then
    return nil, "internal", "threadops." .. kind .. " inside a loop callback needs opts.on_done"
  end
  local job = { kind = kind }
  inflight[id] = job
  local okw, r, c, w = pcall(work)
  if inflight[id] == job then inflight[id] = nil end
  if not okw then return nil, "internal", tostring(r) end
  return r, c, w
end

-- write_commit_message(cwd) -> message, generated | nil, why: the utility
-- model's message for the worktree's change, else one made from the file
-- list (a model that is down never blocks a commit). Runs inside the verb's
-- work, so the model call yields there and not on a caller's stack.
function M.write_commit_message(cwd)
  local TMSG = require("threadmsg")
  local msg, meta = TMSG.commit_message(cwd)
  if msg then return msg, (type(meta) == "table" and meta.model) or "model" end
  if meta == "nothing to commit" then return nil, "nothing to commit" end
  if bog and bog.log then pcall(bog.log, "threadops: commit message by fallback: " .. tostring(meta)) end
  return TMSG.fallback_commit(cwd), "fallback"
end

-- commit(id, message?, {confirmed, on_done}) -> {sha, branch, files, message, generated?} | nil, code, why
-- Stages everything in the worktree (untracked included) and commits it with a
-- `Boggart-Thread: <id>` trailer, which review.commits_for_thread finds. With
-- no message the utility model writes one from the diff (lua/threadmsg.lua,
-- BMUX-193); `generated` then names the model, or "fallback" when none
-- answered and the subject was made from the file list.
function M.commit(id, message, opts)
  opts = opts or {}
  if message ~= nil and type(message) ~= "string" then return nil, "bad_request", "the commit message must be a string" end
  if message ~= nil and not message:find("%S") then message = nil end
  if message and #message > 16384 then return nil, "bad_request", "commit message too long" end
  local row, code, why = usable(id, true)
  if not row then return nil, code, why end
  if ts().multi_repo(row) then return M.commit_repos(row, message, opts) end
  if opts.repo ~= nil and ts().repo_entry(row, opts.repo) == nil then
    return nil, "not_found", "thread " .. row.id .. " has no repository " .. tostring(opts.repo)
  end
  local branch, bcode, bwhy = live_branch(row)
  if not branch then return nil, bcode, bwhy end
  local g = guarded(row, branch)
  if g then return nil, "forbidden", "a thread never commits onto " .. g end
  -- Asked as each command it runs, so a rule on either holds.
  local okg, gcode, gwhy = gate({ "git add -A",
    "git commit -m <message>  # thread " .. row.id .. " on " .. branch }, opts.confirmed)
  if not okg then return nil, gcode, gwhy end
  return run_verb(row.id, "commit", opts, function()
    local msg, generated = message, nil
    if not msg then
      msg, generated = M.write_commit_message(row.cwd)
      if not msg then return nil, "conflict", generated end
    end
    local r, err = require("ship").commit{ cwd = row.cwd, message = (msg:gsub("%s+$", "")),
      thread_id = row.id, session_id = row.session_id, model = row.model }
    if not r then
      err = tostring(err)
      return nil, err == "nothing to commit" and "conflict" or "internal", err
    end
    emit("thread:commit", { id = row.id, sha = r.sha, branch = r.branch, files = #(r.files or {}) })
    changed(ts().get(row.id))
    return { sha = r.sha, branch = r.branch, files = r.files or {}, message = msg, generated = generated }
  end)
end

-- commit_repos(row, message, opts) -> result | nil, code, why: commit in a
-- multi-repo thread (BMUX-221). opts.repo names one repository; without it
-- every repository with changes is committed, one after another. Every
-- repository's guards (on the thread's branch, never the default or base
-- branch) are checked before the first commit, so a refusal commits nothing.
-- A commit that fails after another succeeded is not hidden: the result says
-- partial = true, names what was committed and what was not (`committed`,
-- `failed`, `warning`), and thread:warning carries the same sentence.
function M.commit_repos(row, message, opts)
  local targets
  if opts.repo ~= nil then
    local e = ts().repo_entry(row, opts.repo)
    if not e then return nil, "not_found", "thread " .. row.id .. " has no repository " .. tostring(opts.repo) end
    targets = { e }
  else
    targets = ts().repos(row)
  end
  local checked = {}
  for _, e in ipairs(targets) do
    if not e.cwd or sys.stat(e.cwd) ~= "dir" then return nil, "conflict", "no worktree for " .. e.name end
    local erow = { id = row.id, cwd = e.cwd, branch = e.branch, base = e.base }
    local branch, bcode, bwhy = live_branch(erow)
    if not branch then return nil, bcode, e.name .. ": " .. tostring(bwhy) end
    local g = guarded(erow, branch)
    if g then return nil, "forbidden", "a thread never commits onto " .. g .. " (" .. e.name .. ")" end
    checked[#checked + 1] = { e = e, branch = branch }
  end
  local okg, gcode, gwhy = gate({ "git add -A",
    "git commit -m <message>  # thread " .. row.id .. " on " .. checked[1].branch }, opts.confirmed)
  if not okg then return nil, gcode, gwhy end
  return run_verb(row.id, "commit", opts, function()
    local repos, committed, failed, files = {}, {}, {}, {}
    local first
    for _, c in ipairs(checked) do
      -- no message: each repository's own change gets its own (BMUX-193)
      local msg = message
      if not msg then msg = M.write_commit_message(c.e.cwd) or "Update files" end
      local r, err = require("ship").commit{ cwd = c.e.cwd, message = (msg:gsub("%s+$", "")), thread_id = row.id,
        session_id = row.session_id, model = row.model }
      if r then
        first = first or r
        committed[#committed + 1] = c.e.name
        repos[#repos + 1] = { name = c.e.name, sha = r.sha, branch = r.branch, files = r.files or {},
          message = message == nil and msg or nil }
        for _, f in ipairs(r.files or {}) do files[#files + 1] = c.e.name .. "/" .. tostring(f) end
        emit("thread:commit", { id = row.id, repo = c.e.name, sha = r.sha, branch = r.branch, files = #(r.files or {}) })
      elseif tostring(err) == "nothing to commit" then
        repos[#repos + 1] = { name = c.e.name, nothing = true }
      else
        failed[#failed + 1] = { name = c.e.name, error = tostring(err) }
        repos[#repos + 1] = { name = c.e.name, error = tostring(err) }
      end
    end
    changed(ts().get(row.id))
    if #committed == 0 then
      if #failed == 0 then return nil, "conflict", "nothing to commit" end
      local parts = {}
      for _, f in ipairs(failed) do parts[#parts + 1] = f.name .. ": " .. f.error end
      return nil, "internal", "commit failed: " .. table.concat(parts, "; ")
    end
    local res = { sha = first.sha, branch = first.branch, files = files, message = message, repos = repos,
      committed = committed }
    if #failed > 0 then
      local names = {}
      for _, f in ipairs(failed) do names[#names + 1] = f.name .. " (" .. f.error:gsub("%s+$", "") .. ")" end
      res.partial, res.failed = true, failed
      res.warning = "committed in " .. table.concat(committed, ", ") .. "; NOT committed in "
        .. table.concat(names, ", ")
      emit("thread:warning", { id = row.id, warning = res.warning })
    end
    return res
  end)
end

-- push_code(err) -> the machine code of a ship.push failure, for push and
-- every pull request path. A remote that did not answer in time is a failure,
-- not a policy refusal, even when ship reports it as one (its default branch
-- is unknown, so it will not push past it).
local function push_code(err)
  return ((err:find("timed out", 1, true) or err:find("did not answer", 1, true)) and "internal")
    or (err:find("rejected", 1, true) and "conflict")
    or (err:find("^refusing") and "forbidden") or "internal"
end

-- push(id, {remote='origin', confirmed, on_done}) -> {remote, branch, sha} | nil, code, why
-- Pushes the thread's branch to the same name on the remote and sets the
-- upstream. Never forced, never to the default branch (this module's guard,
-- then ship's, which also asks the remote for its HEAD). The push cannot
-- prompt (ship.net_env) and is killed after PUSH_TIMEOUT seconds.
function M.push(id, opts)
  opts = opts or {}
  local remote = opts.remote or "origin"
  if type(remote) ~= "string" or not remote:match("^[%w][%w._-]*$") or #remote > 128 then
    return nil, "bad_request", "remote must be a remote name"
  end
  local row, code, why = usable(id, true)
  if not row then return nil, code, why end
  if inflight[row.id] then return nil, "busy", busy_why(row.id) end
  if ts().multi_repo(row) then return M.push_repos(row, remote, opts) end
  if opts.repo ~= nil and ts().repo_entry(row, opts.repo) == nil then
    return nil, "not_found", "thread " .. row.id .. " has no repository " .. tostring(opts.repo)
  end
  local branch, bcode, bwhy = live_branch(row)
  if not branch then return nil, bcode, bwhy end
  local g = guarded(row, branch, remote)
  if g then return nil, "forbidden", "a thread never pushes " .. g end
  if not git_out(row.cwd, { "remote", "get-url", remote }) then
    return nil, "not_found", "no remote " .. remote
  end
  -- Asked in both spellings a rule may be written in: `git push -u origin x`
  -- and `git push origin x`. Either one denied refuses.
  local okg, gcode, gwhy = gate({ "git push -u " .. remote .. " " .. branch,
                                  "git push " .. remote .. " " .. branch }, opts.confirmed)
  if not okg then return nil, gcode, gwhy end
  return run_verb(row.id, "push", opts, function()
    local r, err = require("ship").push{ cwd = row.cwd, remote = remote, branch = branch,
      thread_id = row.id, timeout_s = M.PUSH_TIMEOUT, tag = "threadops:push:" .. row.id }
    if not r then
      err = tostring(err)
      return nil, push_code(err), "git push: " .. err
    end
    emit("thread:push", { id = row.id, remote = remote, branch = branch, sha = r.pushed_sha })
    changed(ts().get(row.id))
    return { remote = remote, branch = branch, sha = r.pushed_sha }
  end)
end

-- ---- pull requests (BTEAM-54, BMUX-198) ----------------------------------------
-- pr(id, {title?, body?, base?, remote='origin', confirmed, on_done})
--   -> {url, number, head, base, sha, title} | nil, code, why
-- Pushes the thread's branch (as push does, never the default branch) and
-- opens a pull request from it with the gh CLI. gh owns GitHub auth (keyring,
-- GH_TOKEN, Enterprise hosts); it runs as a proc child with an argv (no
-- shell), stdin closed, and a timeout. The PR is recorded on the thread row
-- (meta.prs, newest last), so every surface lists it. The head is never the
-- default branch or the thread's base, and there must be commits to propose.
M.PR_TIMEOUT = 60             -- seconds before an unfinished gh is killed
M.PRS_KEPT = 20               -- PR links kept per thread
function M.gh_bin() return os.getenv("BOGGART_GH") or "gh" end

-- The PR links on a row, oldest first (a copy).
function M.prs(row)
  local meta = type(row) == "table" and type(row.meta) == "table" and row.meta or {}
  local out = {}
  for _, p in ipairs(type(meta.prs) == "table" and meta.prs or {}) do
    if type(p) == "table" and type(p.url) == "string" then
      out[#out + 1] = { number = math.tointeger(p.number), url = p.url, state = p.state or "open",
        head = p.head, base = p.base, at = p.at, repo = p.repo }
    end
  end
  return out
end

-- Record a PR link on the thread, replacing one with the same url.
function M.link_pr(id, link)
  local row = ts().get(id)
  if not row then return nil, "not_found", "no thread " .. tostring(id) end
  local meta = type(row.meta) == "table" and row.meta or {}
  local list = {}
  for _, p in ipairs(type(meta.prs) == "table" and meta.prs or {}) do
    if type(p) == "table" and p.url ~= link.url then list[#list + 1] = p end
  end
  list[#list + 1] = link
  while #list > M.PRS_KEPT do table.remove(list, 1) end
  meta.prs = list
  -- linked on purpose: no longer one the thread was unlinked from
  if type(meta.prs_unlinked) == "table" then
    local un = {}
    for _, u in ipairs(meta.prs_unlinked) do if u ~= link.url then un[#un + 1] = u end end
    meta.prs_unlinked = #un > 0 and un or nil
  end
  local new, why = ts().set(id, { meta = meta })
  if not new then return nil, "internal", tostring(why) end
  return changed(new)
end

local function pr_base(row, remote, base)
  if base ~= nil then
    if type(base) ~= "string" or base == "" or #base > 200 or base:find("[%s%z~^:?*%[\\]") or base:sub(1, 1) == "-" then
      return nil, "bad_request", "base must be a branch name"
    end
    return base
  end
  local def = M.default_branch(row.cwd, remote)
  if def then return def end
  if row.base and row.base ~= "HEAD" then return row.base end
  return nil, "bad_request", "no base branch: pass `base`"
end

-- pr_create(row, branch, remote, opts) -> work | nil, code, why: everything
-- `gh pr create` needs, checked and gated now; work() pushes and opens it.
-- row.id is nil for a checkout that is no thread's (pr_here).
local function pr_create(row, branch, remote, opts)
  local base, becode, bewhy = pr_base(row, remote, opts.base)
  if not base then return nil, becode, bewhy end
  if base == branch then return nil, "forbidden", "the head and base of a pull request must differ" end
  -- what there is to propose: commits on the branch since it left the base
  local since = row.base_sha or base
  local count = git_out(row.cwd, { "rev-list", "--count", since .. "..HEAD" })
  if not count or (tonumber(count) or 0) < 1 then
    return nil, "conflict", "nothing to propose: " .. branch .. " has no commits since " .. tostring(since):sub(1, 12)
  end
  local fixes = require("threadsource").fixes_line(row.meta)
  local given_title = opts.title and opts.title:find("%S") and opts.title or nil
  local given_body = opts.body and opts.body:find("%S") and opts.body or nil
  if given_body and fixes and not require("threadsource").closes(given_body, fixes:match("%d+"))
    and #given_body + #fixes + 2 > 65536 then
    return nil, "bad_request", "body too long"
  end
  -- texts() -> title, body, generated: what the caller gave; what it left
  -- out the utility model writes from the branch's commits and diff
  -- (lua/threadmsg.lua, BMUX-193), else the first commit subject and the
  -- stat. Called inside the verb's work: the model call yields there.
  local function texts()
    local title, body, generated = given_title, given_body, nil
    if not title or not body then
      local t, meta = require("threadmsg").pr_text(row.cwd, since, { title = title, thread_title = row.title })
      if t then
        title = title or t.title
        if not body and t.body ~= "" then
          body = t.body .. (row.id and ("\n\nBoggart-Thread: " .. row.id) or "")
        end
        generated = type(meta) == "table" and meta.model or "model"
      elseif bog and bog.log then
        pcall(bog.log, "threadops: pr text by fallback: " .. tostring(meta))
      end
    end
    if not title then
      title = git_out(row.cwd, { "log", "--reverse", "--format=%s", since .. "..HEAD" })
      title = title and title:match("^[^\n]+") or row.title or branch
      generated = generated or "fallback"
    end
    if not body then
      local stat = git_out(row.cwd, { "diff", "--stat", since .. "..HEAD" }) or ""
      body = (row.title and (row.title .. "\n\n") or "") .. (stat ~= "" and ("```\n" .. stat .. "\n```\n\n") or "")
        .. (row.id and ("Boggart-Thread: " .. row.id) or "")
      generated = generated or "fallback"
    end
    if #title > 256 then title = title:sub(1, 256) end
    if #body > 60000 then body = body:sub(1, 60000) end
    -- a thread started from an issue (or a ticket linked to one) closes it
    if fixes and not require("threadsource").closes(body, fixes:match("%d+")) then
      body = body:gsub("%s+$", "") .. "\n\n" .. fixes
    end
    return title, body, generated
  end
  local gh = M.gh_bin()
  local okg, gcode, gwhy = gate({ "git push -u " .. remote .. " " .. branch,
    "git push " .. remote .. " " .. branch,
    "gh pr create --head " .. branch .. " --base " .. base }, opts.confirmed,
    { "git push -u " .. remote .. " " .. branch, gh .. " pr create --head " .. branch .. " --base " .. base })
  if not okg then return nil, gcode, gwhy end
  local tag = "threadops:push:" .. (row.id or branch)
  return function()
    local p, perr = require("ship").push{ cwd = row.cwd, remote = remote, branch = branch,
      thread_id = row.id, agent_id = opts.agent_id, guard_default = true, timeout_s = M.PUSH_TIMEOUT, tag = tag }
    if not p then return nil, push_code(tostring(perr)), "git push: " .. tostring(perr) end
    local title, body, generated = texts()
    local okp, r = pcall(require("proc").run, { argv = { gh, "pr", "create", "--head", branch,
      "--base", base, "--title", title, "--body", body }, cwd = row.cwd,
      env = require("ship").net_env(row.cwd), timeout_s = M.PR_TIMEOUT, tag = tag })
    if not okp then return nil, "internal", "gh could not start: " .. tostring(r) end
    if r.timed_out then return nil, "internal", "gh pr create timed out after " .. M.PR_TIMEOUT .. "s (killed)" end
    -- gh colours what it prints; the link is stored and shown, so only URL
    -- characters are taken from it
    local out = require("threadsource").clean(tostring(r.out or "")):gsub("%s+$", "")
    local url = out:match("(https?://[%w%.%-:]+/[%w%._%-/]+/pull/%d+)")
    -- gh refuses a second pull request from a branch and names the first (one
    -- opened elsewhere, or a retry after gh failed): the push updated it
    local existing = r.code ~= 0 and url ~= nil and out:find("already exists", 1, true) ~= nil
    if r.code ~= 0 and not existing then return nil, "internal", "gh pr create failed: " .. (out ~= "" and out:sub(1, 2000) or ("exit " .. tostring(r.code))) end
    if not url then return nil, "internal", "gh pr create printed no pull request URL: " .. out:sub(1, 500) end
    local link = { number = math.tointeger(tonumber(url:match("/pull/(%d+)$"))), url = url, state = "open",
      head = branch, base = base, at = os.time(), repo = opts.repo_name }
    if row.id then
      M.link_pr(row.id, link)
      emit("thread:pr", { id = row.id, url = url, number = link.number, repo = opts.repo_name })
    end
    if existing then
      return { url = url, number = link.number, head = branch, base = base, sha = p.pushed_sha, existing = true }
    end
    return { url = url, number = link.number, head = branch, base = base, sha = p.pushed_sha, title = title,
      generated = generated }
  end
end

M._pr_create = function(...) return pr_create(...) end

function M.pr(id, opts)
  opts = opts or {}
  local remote = opts.remote or "origin"
  if type(remote) ~= "string" or not remote:match("^[%w][%w._-]*$") or #remote > 128 then
    return nil, "bad_request", "remote must be a remote name"
  end
  for _, k in ipairs({ "title", "body" }) do
    if opts[k] ~= nil and type(opts[k]) ~= "string" then return nil, "bad_request", k .. " must be a string" end
  end
  if opts.title and #opts.title > 256 then return nil, "bad_request", "title too long" end
  if opts.body and #opts.body > 65536 then return nil, "bad_request", "body too long" end
  local row, code, why = usable(id, true)
  if not row then return nil, code, why end
  if inflight[row.id] then return nil, "busy", busy_why(row.id) end
  if ts().multi_repo(row) then return M.pr_repos(row, remote, opts) end
  if opts.repo ~= nil and ts().repo_entry(row, opts.repo) == nil then
    return nil, "not_found", "thread " .. row.id .. " has no repository " .. tostring(opts.repo)
  end
  local branch, bcode, bwhy = live_branch(row)
  if not branch then return nil, bcode, bwhy end
  local g = guarded(row, branch, remote)
  if g then return nil, "forbidden", "a thread never opens a pull request from " .. g end
  if not git_out(row.cwd, { "remote", "get-url", remote }) then
    return nil, "not_found", "no remote " .. remote
  end
  -- a thread already linked to a pull request on this branch that it believes
  -- open (opened here, or a thread started from the PR, BMUX-200): the PR's
  -- state is read again first (gh pr view, with its deadline). Still open:
  -- the push updates that PR and the answer is its link (gh pr create would
  -- only refuse). Merged or closed meanwhile: the new state is kept and a new
  -- pull request is opened as for any thread. A PR gh cannot find is not
  -- taken as closed: gh says the same under the wrong account, and a second
  -- PR for the branch would follow (BMUX-282), so nothing is pushed.
  local linked
  for _, p in ipairs(M.prs(row)) do
    if p.state == "open" and (p.head == nil or p.head == branch) then linked = p end
  end
  if linked then
    local okg, gcode, gwhy = gate({ "git push -u " .. remote .. " " .. branch,
      "git push " .. remote .. " " .. branch }, opts.confirmed)
    if not okg then return nil, gcode, gwhy end
    return run_verb(row.id, "pr", opts, function()
      local TP = require("threadpr")
      local st, scode, swhy = TP.status(row, { target = linked.url or tostring(linked.number) })
      if scode == "not_found" then
        return nil, "conflict", "gh does not find the linked pull request #" .. tostring(linked.number) .. " (" .. linked.url
          .. "): nothing was pushed or opened. Check gh's account; if the pull request is gone, unlink it from the thread and try again"
      end
      if not st then
        return nil, scode == "timeout" and "timeout" or "internal",
          "could not read pull request #" .. tostring(linked.number) .. " before pushing: " .. tostring(swhy)
      end
      if st and st.state == "open" and (st.head == nil or st.head == branch) then
        local p, perr = require("ship").push{ cwd = row.cwd, remote = remote, branch = branch,
          thread_id = row.id, timeout_s = M.PUSH_TIMEOUT, tag = "threadops:push:" .. row.id }
        if not p then return nil, push_code(tostring(perr)), "git push: " .. tostring(perr) end
        emit("thread:push", { id = row.id, remote = remote, branch = branch, sha = p.pushed_sha })
        changed(ts().get(row.id))
        return { url = linked.url, number = linked.number, head = branch, base = linked.base, sha = p.pushed_sha,
          existing = true }
      end
      -- no longer open: record that, then open a new one
      TP.save(row.id, st)
      local fresh = ts().get(row.id) or row
      local work, wcode, wwhy = pr_create(fresh, branch, remote, opts)
      if not work then return nil, wcode, wwhy end
      return work()
    end)
  end
  local work, wcode, wwhy = pr_create(row, branch, remote, opts)
  if not work then return nil, wcode, wwhy end
  return run_verb(row.id, "pr", opts, work)
end

-- pr_here({cwd, title?, remote = 'origin', confirmed, agent_id?}) -> as pr():
-- a pull request from the branch checked out in cwd, for /pr and the Fleet
-- (BTEAM-54). In a thread's worktree it is that thread's pr(), so the link is
-- kept on the thread; anywhere else the same guards, gate, push and gh call
-- run and nothing is recorded. It waits on git and gh: call it in an actor.
function M.pr_here(o)
  local remote = o.remote or "origin"
  if o.title and #o.title > 256 then return nil, "bad_request", "title too long" end
  local top = git_out(o.cwd or ".", { "rev-parse", "--show-toplevel" })
  if not top or top == "" then return nil, "conflict", "not a git work tree" end
  local ship = require("ship")
  local tid = ship.resolve_thread(top)
  if tid then return M.pr(tid, { title = o.title, remote = remote, confirmed = o.confirmed }) end
  local branch = ship.current_branch_any(top)
  if not branch then return nil, "conflict", "the work tree is not on a branch (detached HEAD)" end
  local row = { cwd = top, branch = branch }
  local g = guarded(row, branch, remote)
  if g then return nil, "forbidden", "a pull request is never opened from " .. g end
  if not git_out(top, { "remote", "get-url", remote }) then return nil, "not_found", "no remote " .. remote end
  local base, bcode, bwhy = pr_base(row, remote)
  if not base then return nil, bcode, bwhy end
  -- the remote's base when it is known: the local one may be behind or absent
  row.base_sha = git_out(top, { "merge-base", "HEAD", "refs/remotes/" .. remote .. "/" .. base })
    or git_out(top, { "merge-base", "HEAD", base })
  if not row.base_sha then return nil, "conflict", "no " .. base .. " to compare " .. branch .. " with" end
  local work, wcode, wwhy = pr_create(row, branch, remote, { title = o.title, base = base, confirmed = o.confirmed,
    agent_id = o.agent_id })
  if not work then return nil, wcode, wwhy end
  return work()
end

-- ---- several repositories: push and pull requests per repository (BMUX-221) ----
-- A multi-repo thread pushes, and opens a pull request, in `opts.repo` alone
-- or in every repository with commits since its base. Every repository's
-- guards (its branch, never the default or base branch; its remote) are
-- checked, and the commands gated, before the first push, so a refusal pushes
-- nothing. A push or gh that fails in one repository after another succeeded
-- is not hidden: the result is partial = true with `done`, `failed` and a
-- `warning` sentence naming both, and thread:warning carries it. Nothing
-- succeeding at all is an error naming each repository's failure.

-- the targets: {e, row (an entry as a row), branch} for each repository asked
-- for, or every repository with commits since its base | nil, code, why
local function repo_targets(row, remote, opts, verb)
  local list
  if opts.repo ~= nil then
    local e = ts().repo_entry(row, opts.repo)
    if not e then return nil, "not_found", "thread " .. row.id .. " has no repository " .. tostring(opts.repo) end
    list = { e }
  else
    list = ts().repos(row)
  end
  local out, idle = {}, {}
  for _, e in ipairs(list) do
    if not e.cwd or sys.stat(e.cwd) ~= "dir" then return nil, "conflict", "no worktree for " .. e.name end
    local erow = { id = row.id, cwd = e.cwd, branch = e.branch, base = e.base, base_sha = e.base_sha,
      title = row.title, meta = e.primary and row.meta or nil }
    local branch, bcode, bwhy = live_branch(erow)
    if not branch then return nil, bcode, e.name .. ": " .. tostring(bwhy) end
    local g = guarded(erow, branch, remote)
    if g then return nil, "forbidden", "a thread never " .. verb .. " " .. g .. " (" .. e.name .. ")" end
    if not git_out(e.cwd, { "remote", "get-url", remote }) then
      return nil, "not_found", "no remote " .. remote .. " in " .. e.name
    end
    local since = e.base_sha or e.base or "HEAD"
    local count = tonumber(git_out(e.cwd, { "rev-list", "--count", since .. "..HEAD" }) or "") or 0
    if count < 1 and opts.repo == nil then idle[#idle + 1] = e.name
    else out[#out + 1] = { e = e, row = erow, branch = branch } end
  end
  if #out == 0 then
    return nil, "conflict", "nothing to " .. (verb == "pushes" and "push" or "propose")
      .. ": no repository has commits since its base"
  end
  return out, idle
end

-- the result of a per-repository run: {repos, done, failed?, partial?, warning?}
-- | nil, code, why when nothing succeeded
local function repo_report(row, repos, done, failed, what)
  if #done == 0 then
    local parts = {}
    for _, f in ipairs(failed) do parts[#parts + 1] = f.name .. ": " .. f.error end
    return nil, "internal", (what == "pushed" and "push" or what) .. " failed in every repository: " .. table.concat(parts, "; ")
  end
  local res = { repos = repos, done = done }
  if #failed > 0 then
    local names = {}
    for _, f in ipairs(failed) do names[#names + 1] = f.name .. " (" .. f.error:gsub("%s+$", "") .. ")" end
    res.partial, res.failed = true, failed
    res.warning = what .. " in " .. table.concat(done, ", ") .. "; NOT in " .. table.concat(names, ", ")
    emit("thread:warning", { id = row.id, warning = res.warning })
  end
  return res
end

function M.push_repos(row, remote, opts)
  local targets, tcode, twhy = repo_targets(row, remote, opts, "pushes")
  if not targets then return nil, tcode, twhy end
  local idle = tcode
  local branch = targets[1].branch
  -- every branch that will be pushed: repositories may be on different ones
  local commands, named = {}, {}
  for _, t in ipairs(targets) do
    if not named[t.branch] then
      named[t.branch] = true
      commands[#commands + 1] = "git push -u " .. remote .. " " .. t.branch
      commands[#commands + 1] = "git push " .. remote .. " " .. t.branch
    end
  end
  local okg, gcode, gwhy = gate(commands, opts.confirmed)
  if not okg then return nil, gcode, gwhy end
  return run_verb(row.id, "push", opts, function()
    local repos, done, failed = {}, {}, {}
    for _, t in ipairs(targets) do
      local r, err = require("ship").push{ cwd = t.e.cwd, remote = remote, branch = t.branch,
        thread_id = row.id, timeout_s = M.PUSH_TIMEOUT, tag = "threadops:push:" .. row.id }
      if r then
        done[#done + 1] = t.e.name
        repos[#repos + 1] = { name = t.e.name, remote = remote, branch = t.branch, sha = r.pushed_sha }
        emit("thread:push", { id = row.id, repo = t.e.name, remote = remote, branch = t.branch, sha = r.pushed_sha })
      else
        failed[#failed + 1] = { name = t.e.name, error = "git push: " .. tostring(err) }
        repos[#repos + 1] = { name = t.e.name, error = "git push: " .. tostring(err) }
      end
    end
    for _, n in ipairs(idle) do repos[#repos + 1] = { name = n, nothing = true } end
    changed(ts().get(row.id))
    local res, c, w = repo_report(row, repos, done, failed, "pushed")
    if not res then return nil, c, w end
    local first = repos[1]
    res.remote, res.branch, res.sha, res.pushed = remote, branch, first and first.sha, done
    return res
  end)
end

function M.pr_repos(row, remote, opts)
  local targets, tcode, twhy = repo_targets(row, remote, opts, "opens a pull request from")
  if not targets then return nil, tcode, twhy end
  local idle = tcode
  -- an open pull request already linked for a repository: its push updates it
  local linked = {}
  for _, p in ipairs(type(row.meta) == "table" and type(row.meta.prs) == "table" and row.meta.prs or {}) do
    if type(p) == "table" and p.state == "open" and type(p.url) == "string" then
      linked[p.repo or ts().repos(row)[1].name] = p
    end
  end
  -- every work is built (checked and gated) before any runs
  local works = {}
  for _, t in ipairs(targets) do
    local l = linked[t.e.name]
    if l and (l.head == nil or l.head == t.branch) then
      local okg, gcode, gwhy = gate({ "git push -u " .. remote .. " " .. t.branch,
        "git push " .. remote .. " " .. t.branch }, opts.confirmed)
      if not okg then return nil, gcode, gwhy end
      works[#works + 1] = { t = t, work = function()
        -- its state is read again first, as for one repository (M.pr)
        local TP = require("threadpr")
        local st, scode, swhy = TP.status(t.row, { target = l.url })
        if scode == "not_found" then
          return nil, "conflict", "gh does not find the linked pull request #" .. tostring(l.number) .. " (" .. l.url
            .. "): nothing was pushed or opened. If it is gone, unlink it from the thread and try again"
        end
        if not st then
          return nil, scode, "could not read pull request #" .. tostring(l.number) .. " before pushing: " .. tostring(swhy)
        end
        if st.state ~= "open" or (st.head ~= nil and st.head ~= t.branch) then
          TP.save(row.id, st)
          local work, wcode, wwhy = M._pr_create(t.row, t.branch, remote, { title = opts.title, body = opts.body,
            base = opts.repo and opts.base or nil, confirmed = opts.confirmed, repo_name = t.e.name })
          if not work then return nil, wcode, wwhy end
          return work()
        end
        local p, perr = require("ship").push{ cwd = t.e.cwd, remote = remote, branch = t.branch,
          thread_id = row.id, timeout_s = M.PUSH_TIMEOUT, tag = "threadops:push:" .. row.id }
        if not p then return nil, push_code(tostring(perr)), "git push: " .. tostring(perr) end
        return { url = l.url, number = l.number, head = t.branch, base = l.base, sha = p.pushed_sha, existing = true }
      end }
    else
      local o = { title = opts.title, body = opts.body, base = opts.repo and opts.base or nil, confirmed = opts.confirmed,
        repo_name = t.e.name }
      local work, wcode, wwhy = M._pr_create(t.row, t.branch, remote, o)
      if not work then return nil, wcode, t.e.name .. ": " .. tostring(wwhy) end
      works[#works + 1] = { t = t, work = work }
    end
  end
  return run_verb(row.id, "pr", opts, function()
    local repos, done, failed = {}, {}, {}
    for _, w in ipairs(works) do
      local okw, r, c, why = pcall(w.work)
      if not okw then r, why = nil, tostring(r) end
      if r then
        done[#done + 1] = w.t.e.name
        r.name = w.t.e.name
        repos[#repos + 1] = r
      else
        failed[#failed + 1] = { name = w.t.e.name, error = tostring(why or c) }
        repos[#repos + 1] = { name = w.t.e.name, error = tostring(why or c) }
      end
    end
    for _, n in ipairs(idle) do repos[#repos + 1] = { name = n, nothing = true } end
    local res, c, w = repo_report(row, repos, done, failed, "pull request opened or updated")
    if not res then return nil, c, w end
    local first
    for _, r in ipairs(repos) do if r.url then first = r; break end end
    if first then res.url, res.number, res.head, res.base = first.url, first.number, first.head, first.base end
    return res
  end)
end

-- ---- history -----------------------------------------------------------------
local function cap_input(input)
  if type(input) ~= "table" then return input == nil and {} or { value = tostring(input) } end
  local ok, enc = pcall(json.encode, input)
  if not ok then return { unencodable = true } end
  if #enc > M.INPUT_MAX then return { truncated = true, bytes = #enc } end
  return input
end

local function result_text(content)
  if type(content) == "string" then return content end
  local parts = {}
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if type(b) == "table" and b.type == "text" then parts[#parts + 1] = tostring(b.text or "") end
  end
  return table.concat(parts, "\n")
end

-- One stored message -> its items. Anthropic block shapes (the transcript is
-- always Anthropic blocks, whatever wire the model used).
local function items_of(msg, index, out)
  local role = msg.role
  local content = msg.content
  if type(content) == "string" then
    if content ~= "" then
      out[#out + 1] = { index = index, kind = role == "user" and "user" or "text", text = content }
    end
    return
  end
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if type(b) == "table" then
      if b.type == "text" and b.text and b.text ~= "" then
        out[#out + 1] = { index = index, kind = role == "user" and "user" or "text", text = b.text }
      elseif b.type == "thinking" and b.thinking and b.thinking ~= "" then
        out[#out + 1] = { index = index, kind = "thinking", text = b.thinking }
      elseif b.type == "tool_use" then
        out[#out + 1] = { index = index, kind = "tool", id = b.id, name = b.name, input = cap_input(b.input) }
      elseif b.type == "tool_result" then
        local text = result_text(b.content)
        out[#out + 1] = { index = index, kind = "tool_result", id = b.tool_use_id,
          ok = b.is_error ~= true, preview = text:sub(1, M.PREVIEW_MAX), bytes = #text,
          truncated = #text > M.PREVIEW_MAX }
      end
    end
  end
end

-- history(sid, {before?, limit?}) -> {sid, items, first, last, total, more} | nil, code, why
-- Messages are numbered from 1; a page is the `limit` messages before message
-- `before` (default: the end), so a client pages backwards with before=first.
function M.history(sid, opts)
  opts = opts or {}
  local n = tonumber(sid)
  if not n then return nil, "bad_request", "session id required" end
  if not (bog.store and bog.store.sess_load) then return nil, "unsupported", "no session store" end
  local s = bog.store.sess_load(n)
  local msgs
  local S = bog.active_session()
  if S and S.id ~= nil and tostring(S.id) == tostring(sid) and S.messages then
    msgs = S.messages      -- the live copy is newer than the last save
  elseif s then
    msgs = s.messages or {}
  else
    return nil, "not_found", "no session " .. tostring(sid)
  end
  local total = #msgs
  local limit = math.max(1, math.min(tonumber(opts.limit) or M.HISTORY_LIMIT, 1000))
  local last = math.min(total, (tonumber(opts.before) or (total + 1)) - 1)
  local first = math.max(1, last - limit + 1)
  local items = {}
  for i = first, last do
    if type(msgs[i]) == "table" then items_of(msgs[i], i, items) end
  end
  return { sid = tostring(sid), items = items, first = first, last = last, total = total,
           more = first > 1, title = s and s.title or (S and S.title) }
end

return M
