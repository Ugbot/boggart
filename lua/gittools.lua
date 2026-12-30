-- gittools.lua -- the model-facing tools over the C `git` capability.
--
-- The git tooling itself is C (src/lgit.c, the `git` global): spawning git,
-- the refs/boggart/ ref policy, the untracked-safe checkpoint. These are the
-- thin Lua wrappers that put that capability in front of the MODEL as ordinary
-- tools (the model calls tools, not C functions), gated by the git_worktree
-- skill. Keep them thin: the policy lives in C, on purpose, where the agent
-- cannot rewrite the safety net.
local M = {}

-- The repository the tools work on: the calling agent's own directory when it
-- has one (a worktree child), so its checkpoint and restore are never of
-- another agent's tree. Otherwise boggart runs in the project directory and
-- "." is the repo.
local function repo()
  local dir = require("tools").agent_workdir()
  return dir and sys.stat(dir) == "dir" and dir or "."
end

local function have_git()
  return type(_G.git) == "table" and type(_G.git.checkpoint) == "function"
end

-- Which checkpoint backend this root uses (lua/snapshot.lua): git refs in a
-- work tree, the file store elsewhere. checkpoint / restore / history /
-- git_diff and the per-turn checkpoint all go through it, so a folder with no
-- repo still gets undo.
local function backend(cwd)
  local b, why = require("snapshot").backend(cwd or repo())
  if b == "git" and not have_git() then return nil, "git capability unavailable" end
  return b, why
end
M.backend = backend

local function sanitize(label)
  if type(label) ~= "string" or label == "" then return tostring(os.time()) end
  return (label:gsub("[^%w_%-%.]", "_"))
end

-- The default branch for a worktree at `path`: boggart/<its directory name>,
-- made ref-safe (no leading dots, no "..", no ".lock" suffix). git still has
-- the last word through check-ref-format in the C capability.
local function task_branch(path)
  local name = sanitize(tostring(path):gsub("/+$", ""):match("([^/]*)$"))
  name = name:gsub("%.%.+", "_"):gsub("^%.+", ""):gsub("%.lock$", "_lock"):gsub("%.$", "_")
  if name == "" then name = tostring(os.time()) end
  return "boggart/" .. name
end

-- ---- per-turn checkpoints for plain sessions (BPROJ-24) ----------------------
-- A thread's turns are checkpointed by threadops (refs/boggart/<thread>/turn-N,
-- with a thread_turns row). A plain REPL or headless session has no thread, so
-- without this its turns had no undo point unless the model remembered to call
-- `checkpoint`. Each top-level turn end in a git work tree writes
-- refs/boggart/sessions/<sid>/turn-<n>. The refs ARE the record: they survive a
-- restart, need no store schema, and `history` and `restore` read them like any
-- other checkpoint.

M.SESSION_PREFIX = "refs/boggart/sessions/"
-- Turn refs kept per session. Older ones are deleted as new ones land, so a
-- long session does not grow the ref namespace without bound; their commits
-- become unreachable and git's own gc collects them.
M.SESSION_KEEP = 200

local function trim(s) return (tostring(s or ""):gsub("%s+$", "")) end

local function rev(cwd, what)
  local out, code = git.run(cwd, { "rev-parse", "--verify", "-q", what })
  if out and code == 0 then return trim(out) end
  return nil
end

-- What the model calls a checkpoint, as git knows it: a label it gave one, or a
-- ref under refs/boggart/, wins over a branch or an abbreviated sha of the same
-- name, as in the file store (snapshot.resolve). Anything else is git's to read.
local function checkpoint_ref(cwd, what)
  if type(what) ~= "string" or what == "" or what == "HEAD" or #what == 40 and what:match("^%x+$") then return what end
  for _, ref in ipairs({ "refs/boggart/" .. what, "refs/boggart/checkpoints/" .. sanitize(what) }) do
    if rev(cwd, ref .. "^{commit}") then return ref end
  end
  return what
end

-- The session's existing turn numbers, highest last.
local function session_turns(cwd, prefix)
  local out, code = git.run(cwd, { "for-each-ref", "--format=%(refname)", prefix })
  local ns = {}
  if out and code == 0 then
    for ref in out:gmatch("[^\n]+") do
      local n = tonumber(ref:match("/turn%-(%d+)$"))
      if n then ns[#ns + 1] = math.tointeger(n) end
    end
  end
  table.sort(ns)
  return ns
end

-- checkpoint_session_turn(cwd, sid) -> {n, sha, ref, reused} | nil, why
-- Never raises. A turn that changed nothing (same tree, same HEAD) points its
-- ref at the previous turn's commit, so a no-op turn has an empty diff rather
-- than a new commit with the same tree -- the rule threadops uses too.
function M.checkpoint_session_turn(cwd, sid)
  if sid == nil then return nil, "no session" end
  cwd = cwd or repo()
  local b, why = backend(cwd)
  if b == "files" then return require("snapshot").checkpoint_session_turn(cwd, sid, M.SESSION_KEEP) end
  if b ~= "git" then return nil, why end
  local prefix = M.SESSION_PREFIX .. sanitize(tostring(sid)) .. "/"
  local ns = session_turns(cwd, prefix)
  local last = ns[#ns]
  local n = (last or 0) + 1
  local ref = prefix .. "turn-" .. n
  local sha, reused
  if last then
    local last_ref = prefix .. "turn-" .. last
    local tree = git.snapshot(cwd)
    if tree and trim(tree) == rev(cwd, last_ref .. "^{tree}")
      and rev(cwd, "HEAD") == rev(cwd, last_ref .. "^1") then
      local prev = rev(cwd, last_ref)
      local _, code = git.run(cwd, { "update-ref", ref, prev })
      if prev and code == 0 then sha, reused = prev, true end
    end
  end
  if not sha then
    local okc, cp, err = pcall(git.checkpoint, cwd, ref)
    if not okc or not cp then return nil, tostring(okc and err or cp) end
    sha = trim(cp)
  end
  -- prune: keep the newest SESSION_KEEP turns
  local drop = #ns + 1 - M.SESSION_KEEP
  for i = 1, drop do pcall(git.run, cwd, { "update-ref", "-d", prefix .. "turn-" .. ns[i] }) end
  return { n = n, sha = sha, ref = ref, reused = reused }
end

-- Whether BOGGART_AUTO_CHECKPOINT turns the per-turn checkpoint off.
function M.auto_checkpoint_enabled()
  local v = os.getenv("BOGGART_AUTO_CHECKPOINT")
  return not (v == "0" or v == "off" or v == "false")
end

-- on_turn_end(data) -> the checkpoint record | nil, why. The turn:end handler,
-- split out so it can be driven directly.
function M.on_turn_end(d)
  if not M.auto_checkpoint_enabled() then return nil, "disabled" end
  -- a thread turn under serve is checkpointed by threadops.end_turn
  local tops = package.loaded.threadops
  if type(tops) == "table" and tops.busy and tops.busy() then return nil, "thread turn" end
  -- only the session the user is talking to: a spawned agent's turns run on
  -- their own sessions, and checkpointing every one of them would snapshot the
  -- tree many times per user turn
  local S = bog and bog.active_session and bog.active_session()
  local sid = d and d.session
  if not (S and S.id ~= nil and sid ~= nil and tostring(S.id) == tostring(sid)) then
    return nil, "not the active session"
  end
  local cp, why = M.checkpoint_session_turn(repo(), sid)
  if cp and bog.events and bog.events.emit then
    pcall(bog.events.emit, "session:checkpoint",
      { session = sid, turn = cp.n, sha = cp.sha, ref = cp.ref, reused = cp.reused })
  end
  return cp, why
end

-- install_auto_checkpoint() -- subscribe on_turn_end to turn:end. Idempotent:
-- event handlers outlive a module reload, so the previous handle is dropped
-- first rather than checkpointing twice per turn.
function M.install_auto_checkpoint()
  local ev = bog and bog.events
  if not (ev and ev.on) then return nil end
  if bog.__auto_checkpoint then pcall(ev.off, bog.__auto_checkpoint) end
  bog.__auto_checkpoint = ev.on("turn:end", function(_, d)
    local ok, cp, why = pcall(M.on_turn_end, d)
    if not ok and bog.log then bog.log("auto-checkpoint failed: " .. tostring(cp)) end
    return cp, why
  end, { desc = "checkpoint the working tree at each top-level turn end", source = "gittools" })
  return bog.__auto_checkpoint
end

-- ---- history (BPROJ-25) --------------------------------------------------------
M.HISTORY_DEFAULT = 20
M.HISTORY_MAX = 100
M.HISTORY_FILES = 20   -- files listed per entry before "+N more"

-- Which series a checkpoint ref belongs to, and its turn number if it has one
-- (shared with the file backend so both histories read alike).
local function series_of(ref) return require("snapshot").series_of(ref) end

-- history(opts) -> entries | nil, why. opts: cwd, session, path, limit.
-- Entries newest first: { ref, sha, time, series, turn, files = {...}, more }.
-- files are what changed against the previous entry of the same series (a
-- session's previous turn, say); the oldest of a series is compared with the
-- commit it was taken on, so it lists what was uncommitted at that point.
function M.history(opts)
  opts = opts or {}
  local cwd = opts.cwd or repo()
  local b, why = backend(cwd)
  if b == "files" then
    return require("snapshot").history({ cwd = cwd, session = opts.session, path = opts.path,
      limit = opts.limit, max = M.HISTORY_MAX, files = M.HISTORY_FILES })
  end
  if b ~= "git" then return nil, why end
  local limit = math.tointeger(tonumber(opts.limit) or M.HISTORY_DEFAULT) or M.HISTORY_DEFAULT
  limit = math.max(1, math.min(M.HISTORY_MAX, limit))
  local scope = "refs/boggart/"
  if opts.session ~= nil and opts.session ~= "" then
    scope = M.SESSION_PREFIX .. sanitize(tostring(opts.session)) .. "/"
  end
  local out, code = git.run(cwd, { "for-each-ref", "--sort=-creatordate",
    "--format=%(refname)%09%(objectname)%09%(creatordate:unix)", scope })
  if not out or code ~= 0 then return nil, trim(out or code) end
  local all = {}
  for line in out:gmatch("[^\n]+") do
    local ref, sha, t = line:match("^(%S+)\t(%x+)\t(%d+)$")
    if ref then
      local series, turn, key = series_of(ref)
      all[#all + 1] = { ref = ref, sha = sha, time = tonumber(t), series = series, turn = turn, key = key }
    end
  end
  -- creatordate ties (several turns in one second) are broken by turn number
  table.sort(all, function(a, b)
    if a.time ~= b.time then return a.time > b.time end
    if a.key == b.key and a.turn and b.turn then return a.turn > b.turn end
    return a.ref > b.ref
  end)
  -- the entry before each one in its own series (the list is newest first)
  local prev_in = {}
  for i = #all, 1, -1 do
    local e = all[i]
    e.prev = prev_in[e.key]
    prev_in[e.key] = e.sha
  end
  local path = opts.path
  if type(path) == "string" then path = path:gsub("^%./", ""):gsub("/+$", "") end
  if path == "" then path = nil end
  local res = {}
  -- bound the git calls too: a path filter over a long history stops after
  -- scanning a few pages' worth of entries
  local scanned, scan_max = 0, limit * 5
  for _, e in ipairs(all) do
    if #res >= limit or scanned >= scan_max then break end
    scanned = scanned + 1
    local base = e.prev
    if not base then base = rev(cwd, e.sha .. "^1") end
    local args
    if base then args = { "diff", "--name-only", "--no-renames", base, e.sha }
    else args = { "show", "--name-only", "--format=", e.sha } end
    if path then args[#args + 1] = "--"; args[#args + 1] = path end
    local names = git.run(cwd, args) or ""
    local files = {}
    for f in names:gmatch("[^\n]+") do files[#files + 1] = f end
    if not path or #files > 0 then
      local more = 0
      if #files > M.HISTORY_FILES then
        more = #files - M.HISTORY_FILES
        for i = #files, M.HISTORY_FILES + 1, -1 do files[i] = nil end
      end
      res[#res + 1] = { ref = e.ref, sha = e.sha, time = e.time, series = e.series,
        turn = e.turn, files = files, more = more }
    end
  end
  return res
end

M.tools = {
  checkpoint = {
    description = "Snapshot the whole working tree (including new files) so this point is "
      .. "restorable. In a git repo it is a hidden git ref and touches nothing else -- not "
      .. "HEAD, not your branch, not the index; in a folder with no repo it goes to "
      .. "boggart's own snapshot store. Returns a sha. Take one before a risky edit and "
      .. "at the end of a turn.",
    input_schema = { type = "object",
      properties = { label = { type = "string", description = "a name for this checkpoint" } } },
    run = function(a)
      local b, why = backend()
      if not b then return "Tool error: [host_capability_error] " .. tostring(why) end
      local ref = "refs/boggart/checkpoints/" .. sanitize(a.label)
      local sha, err
      if b == "files" then sha, err = require("snapshot").checkpoint(repo(), ref)
      else sha, err = git.checkpoint(repo(), ref) end
      if not sha then return "Tool error: [host_capability_error] " .. tostring(err) end
      return string.format("checkpoint '%s' -> %s (%s)", sanitize(a.label), sha:sub(1, 12), ref)
    end,
  },

  restore = {
    description = "Undo: return the working tree to a checkpoint sha (or ref, or checkpoint "
      .. "label) without rewriting history, moving your branch or touching the index. Files "
      .. "added since are removed (ignored files are kept). The tree before is checkpointed "
      .. "first and named in the reply, so this can be undone; git_diff shows what would change.",
    input_schema = { type = "object",
      properties = { sha = { type = "string", description = "a checkpoint sha, ref or label" } },
      required = { "sha" } },
    run = function(a)
      local b, why = backend()
      if not b then return "Tool error: [host_capability_error] " .. tostring(why) end
      if type(a.sha) ~= "string" then return "Tool error: [validation_error] restore requires 'sha'" end
      local r, err
      local what = a.sha
      if b == "files" then r, err = require("snapshot").restore(repo(), what)
      else what = checkpoint_ref(repo(), what); r, err = git.restore(repo(), what) end
      if not r then return "Tool error: [host_capability_error] " .. tostring(err) end
      -- a sha is shortened for reading; a ref is named in full
      local to = r.id or what
      if to:match("^%x+$") then to = to:sub(1, 12) end
      return string.format("restored working tree to %s (%d file%s written, %d removed; "
        .. "the tree before is %s)", to, r.written, r.written == 1 and "" or "s",
        r.removed, r.safety)
    end,
  },

  history = {
    description = "List checkpoints, newest first: the per-turn ones taken automatically "
      .. "(this session's and threads'), and ones made with `checkpoint`. Each entry gives "
      .. "the sha (pass it to `restore` or `git_diff ref=`), when it was taken, its turn, and "
      .. "the files that changed since the previous checkpoint in its series. path=<file> "
      .. "keeps only checkpoints that changed it; session=<id> keeps one session's turns.",
    input_schema = { type = "object",
      properties = {
        path = { type = "string", description = "only checkpoints that changed this file or directory" },
        session = { type = "string", description = "only this session's per-turn checkpoints" },
        limit = { type = "integer", description = "entries to return (default 20, max 100)" },
      } },
    run = function(a)
      if a.path ~= nil and type(a.path) ~= "string" then
        return "Tool error: [validation_error] 'path' must be a string"
      end
      local rows, err = M.history({ path = a.path, session = a.session, limit = a.limit })
      if not rows then return "Tool error: [host_capability_error] " .. tostring(err) end
      if #rows == 0 then
        return a.path and ("(no checkpoint changed " .. a.path .. ")") or "(no checkpoints)"
      end
      local out = {}
      for _, r in ipairs(rows) do
        local when = os.date("%Y-%m-%d %H:%M:%S", r.time or 0)
        local files = #r.files > 0 and table.concat(r.files, ", ") or "(no changes)"
        if r.more > 0 then files = files .. string.format(" (+%d more)", r.more) end
        out[#out + 1] = string.format("%s  %s  %s%s  %s", r.sha:sub(1, 12), when, r.series,
          r.turn and (" turn " .. r.turn) or "", files)
      end
      return table.concat(out, "\n")
    end,
  },

  git_diff = {
    description = "Show what changed in the working tree versus a checkpoint sha, a "
      .. "ref, or HEAD (the default; in a folder with no repo, the newest checkpoint).",
    input_schema = { type = "object",
      properties = { ref = { type = "string", description = "sha, ref or checkpoint label to diff against (default HEAD)" } } },
    run = function(a)
      local b, why = backend()
      if not b then return "Tool error: [host_capability_error] " .. tostring(why) end
      local out, code
      if b == "files" then out, code = require("snapshot").diff(repo(), a.ref)
      else out, code = git.diff(repo(), checkpoint_ref(repo(), a.ref)) end
      if out == nil then return "Tool error: [host_capability_error] " .. tostring(code) end
      return out ~= "" and out or "(no differences)"
    end,
  },

  worktree = {
    description = "Isolate parallel work: op=add makes a separate checkout at 'path' "
      .. "(from 'ref', default HEAD) that cannot collide with other agents, on a NEW "
      .. "task branch ('branch', default boggart/<directory name>) so its commits can "
      .. "be pushed and reviewed as they are; an existing branch is refused, never "
      .. "reset. detach=true creates no branch (a plain checkout of ref, detached at "
      .. "HEAD by default) for read-only looks. "
      .. "op=remove tears one down (always remove what you add; the branch stays); "
      .. "op=list shows current worktrees.",
    input_schema = { type = "object",
      properties = {
        op = { type = "string", description = "add | remove | list" },
        path = { type = "string" },
        ref = { type = "string", description = "start point (default HEAD)" },
        branch = { type = "string",
          description = "add: the new branch to create (default boggart/<basename of path>)" },
        detach = { type = "boolean",
          description = "add: create no branch; a plain checkout of ref (detached for HEAD or a sha)" },
      }, required = { "op" } },
    run = function(a)
      if not have_git() then return "Tool error: [host_capability_error] git capability unavailable" end
      if a.op == "list" then
        local out, code = git.worktree_list(repo())
        if out == nil then return "Tool error: [host_capability_error] " .. tostring(code) end
        return out ~= "" and out or "(no worktrees)"
      elseif a.op == "add" then
        if type(a.path) ~= "string" then return "Tool error: [validation_error] add needs 'path'" end
        if a.branch ~= nil and type(a.branch) ~= "string" then
          return "Tool error: [validation_error] 'branch' must be a string"
        end
        if a.detach and a.branch then
          return "Tool error: [validation_error] give 'branch' or detach=true, not both"
        end
        local okp, proj = pcall(require, "project")
        if not (okp and type(proj) == "table") then proj = nil end
        local function root_note(path)
          if proj and proj.is_global and not proj.is_global() and proj.owns
            and proj.owns(path) then
            return "  (now a root of project '" .. proj.current() .. "')"
          end
          return ""
        end
        if not a.detach then
          -- A branch worktree is a managed thread: a new branch, a thread row,
          -- a turn-0 checkpoint and a project root, made (or rolled back)
          -- together by threadstore, which also stores the path canonical.
          local name = a.path:gsub("/+$", ""):match("([^/]+)$") or a.path
          local branch = a.branch or task_branch(a.path)
          local t, err = require("threadstore").create_worktree{
            repo = repo(), path = a.path, base = a.ref or "HEAD", branch = branch, title = name,
          }
          if not t then
            err = tostring(err)
            -- policy refusals are the caller's to fix
            if err:find("^invalid branch name:") or err:find("^branch exists:")
              or err:find("^base does not resolve:") or err:find("^path exists:") then
              return "Tool error: [validation_error] " .. err
            end
            return "Tool error: [host_capability_error] " .. err
          end
          local note = root_note(t.cwd)
          if err then note = note .. "\nwarning: " .. tostring(err) end
          return "worktree added at " .. a.path .. " on branch " .. t.branch
            .. " (thread " .. t.id .. ")" .. note
        end
        local ok, err = git.worktree_add(repo(), a.path, a.ref or "HEAD", nil)
        if not ok then return "Tool error: [host_capability_error] " .. tostring(err) end
        -- A detached checkout is no thread, but it is still a directory this
        -- project works in, so it joins the project's roots the same way.
        if proj and proj.attach_root then pcall(proj.attach_root, a.path) end
        return "worktree added at " .. a.path .. " (detached at " .. (a.ref or "HEAD") .. ")"
          .. root_note(a.path)
      elseif a.op == "remove" then
        if type(a.path) ~= "string" then return "Tool error: [validation_error] remove needs 'path'" end
        -- Resolve the path while it still exists: roots and thread rows are
        -- stored canonical (project.canon), so /tmp/x and /private/tmp/x, or
        -- a path through a symlink, all name the same worktree.
        local okp, proj = pcall(require, "project")
        if not (okp and type(proj) == "table") then proj = nil end
        local path = (proj and proj.canon and proj.canon(a.path)) or a.path
        -- a thread's worktree is checkpointed first (BMUX-139): whatever the
        -- tree held, untracked files too, stays at refs/boggart/<id>/final
        pcall(function()
          for _, t in ipairs(require("threadstore").by_cwd(path)) do
            if t.managed and t.state ~= "removed" then
              git.checkpoint(path, "refs/boggart/" .. t.id .. "/final")
            end
          end
        end)
        local ok, err = git.worktree_remove(repo(), a.path)
        if not ok then return "Tool error: [host_capability_error] " .. tostring(err) end
        -- ...and stops being a root when it is torn down, so a project's roots
        -- never point at a directory that is no longer there.
        if proj and proj.detach_root then pcall(proj.detach_root, path) end
        pcall(function() require("threadstore").mark_removed(path) end)
        return "worktree removed at " .. a.path
      end
      return "Tool error: [validation_error] op must be add | remove | list"
    end,
  },
}

return M
