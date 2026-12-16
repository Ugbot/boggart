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
--   threadops.history(sid, opts)  a stored transcript as flat, JSON-able items
--   threadops.list(filter)        rows with their session id, newest first
--
-- One process has one working directory. The serve loop runs one queued turn at
-- a time, so the directory belongs to the turn in flight: bind refuses while a
-- turn runs (busy), and the serve loop binds each job's session before its turn
-- starts (begin_turn/end_turn). Agents a turn spawns run inside that turn.
--
-- Commit and push are decided by perm.lua, the one enforcement point: they are
-- asked as the bash commands they amount to, so a rule such as
-- bash = { ["git push*"] = "deny" } refuses them here too. A deny refuses. An
-- ask needs opts.confirmed: the caller's surface showed the change to a person
-- and that person said yes. The default-branch guard is not a policy: a thread
-- never commits onto, or pushes to, the repository's default branch.
--
-- Every return is a value, or nil, code, message. Codes: bad_request,
-- not_found, busy, forbidden, confirm_required, conflict, internal.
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
function M.busy() return busy end

-- The row as surfaces show it. Owner columns stay out (host names are not a
-- client's business); `leased` says whether some live process holds it.
function M.public(row)
  if type(row) ~= "table" then return nil end
  return {
    id = row.id, title = row.title, state = row.state, repo = row.repo, cwd = row.cwd,
    branch = row.branch, base = row.base, base_sha = row.base_sha, model = row.model,
    managed = row.managed == true or row.managed == 1, parent_thread = row.parent_thread,
    sid = row.session_id ~= nil and tostring(row.session_id) or nil,
    created = row.created, updated = row.updated,
    current = row.id == current or nil,
  }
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

-- open{repo, title?, base?, branch?, model?} -> public row, warning | nil, code, why
-- A managed thread: worktree + branch + row + turn-0 checkpoint, all or nothing
-- (threadstore.create_worktree). It is not bound; bind it to run turns in it.
function M.open(o)
  o = o or {}
  if type(o.repo) ~= "string" or o.repo == "" then return nil, "bad_request", "repo required" end
  if sys.stat(o.repo) ~= "dir" then return nil, "not_found", "no directory " .. o.repo end
  local row, warn = ts().create_worktree{ repo = o.repo, title = o.title, base = o.base,
    branch = o.branch, model = o.model }
  if not row then
    warn = tostring(warn)
    local code = (warn:find("^invalid branch name:") or warn:find("^base does not resolve:")
      or warn:find("^not a git repository:")) and "bad_request"
      or (warn:find("^branch exists:") or warn:find("^path exists:")) and "conflict" or "internal"
    return nil, code, warn
  end
  changed(row)
  return M.public(row), warn
end

local function chdir(dir)
  if not dir or dir == "" then return true end
  if uv.cwd() == dir then return true end
  local ok, err = uv.chdir(dir)
  if not ok then return nil, "internal", "cannot enter " .. dir .. ": " .. tostring(err) end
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
    if row.model and row.model ~= "" then S.model = row.model end
    S.title = row.title
    sid = bog.ensure_session(S)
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
function M.begin_turn(sid)
  if sid ~= nil then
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
  if not busy then return end
  busy = false
  if not current then return end
  local row = ts().get(current)
  if not row then current = nil; return end
  local meta = type(row.meta) == "table" and row.meta or {}
  local n = (math.tointeger(meta.turns) or 0) + 1
  if row.cwd and type(_G.git) == "table" and git.checkpoint then
    local okc, sha = pcall(git.checkpoint, row.cwd, "refs/boggart/" .. row.id .. "/turn-" .. n)
    if okc and sha then meta.turns = n end
  end
  changed(ts().set(row.id, { state = "idle", meta = meta }))
end

-- diff(id, {path?, max_bytes?, stat_only?}) -> review result | nil, code, why
-- Against base_sha, the commit the thread forked from: `base` may be a name
-- such as HEAD that means something else inside the worktree.
function M.diff(id, opts)
  opts = opts or {}
  local row, code, why = get(id)
  if not row then return nil, code, why end
  if not row.cwd or sys.stat(row.cwd) ~= "dir" then return nil, "conflict", "the thread has no worktree" end
  local review = require("review")
  local t = { cwd = row.cwd, base = row.base_sha or row.base or "HEAD", id = row.id }
  local res, err
  if opts.path then
    res, err = review.file(t, opts.path, { max_bytes = opts.max_bytes })
  else
    res, err = review.thread(t, { max_bytes = opts.max_bytes, stat_only = opts.stat_only })
  end
  if not res then return nil, "internal", tostring(err) end
  res.thread_id = row.id
  return res
end

-- ---- commit and push ---------------------------------------------------------
local function git_out(cwd, args)
  local out, code = git.run(cwd, args)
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

local function gate(command, confirmed)
  local verdict, why = decide(command)
  if verdict == "deny" then
    return nil, "forbidden", "permission denied: " .. command .. (why and (" (" .. why .. ")") or "")
  end
  if verdict == "ask" and not confirmed then
    return nil, "confirm_required", "confirm to run: " .. command .. (why and (" (" .. why .. ")") or "")
  end
  return true
end

local function live_branch(row)
  local branch = git.current_branch(row.cwd)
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

-- commit(id, message, {confirmed}) -> {sha, branch, files, message} | nil, code, why
-- Stages everything in the worktree (untracked included) and commits it with a
-- `Boggart-Thread: <id>` trailer, which review.commits_for_thread finds.
function M.commit(id, message, opts)
  opts = opts or {}
  if type(message) ~= "string" or not message:find("%S") then return nil, "bad_request", "a commit message is required" end
  if #message > 16384 then return nil, "bad_request", "commit message too long" end
  local row, code, why = usable(id, true)
  if not row then return nil, code, why end
  local branch, bcode, bwhy = live_branch(row)
  if not branch then return nil, bcode, bwhy end
  local g = guarded(row, branch)
  if g then return nil, "forbidden", "a thread never commits onto " .. g end
  local okg, gcode, gwhy = gate("git commit -m <message>  # thread " .. row.id .. " on " .. branch, opts.confirmed)
  if not okg then return nil, gcode, gwhy end

  local _, aerr = git_out(row.cwd, { "add", "-A" })
  if aerr then return nil, "internal", "git add: " .. aerr end
  local staged = git_out(row.cwd, { "diff", "--cached", "--name-only", "-z" })
  if not staged or staged == "" then return nil, "conflict", "nothing to commit" end
  local files = {}
  for f in (staged .. "\0"):gmatch("([^%z]+)%z") do files[#files + 1] = f end
  local body = message:gsub("%s+$", "") .. "\n\nBoggart-Thread: " .. row.id .. "\n"
  local _, cerr = git_out(row.cwd, { "commit", "-q", "-m", body })
  if cerr then return nil, "internal", "git commit: " .. cerr end
  local sha = git_out(row.cwd, { "rev-parse", "HEAD" })
  emit("thread:commit", { id = row.id, sha = sha, branch = branch, files = #files })
  changed(ts().get(row.id))
  return { sha = sha, branch = branch, files = files, message = message }
end

-- push(id, {remote='origin', confirmed}) -> {remote, branch, sha} | nil, code, why
-- Pushes the thread's branch to the same name on the remote and sets the
-- upstream. Never forced, never to the default branch.
function M.push(id, opts)
  opts = opts or {}
  local remote = opts.remote or "origin"
  if type(remote) ~= "string" or not remote:match("^[%w][%w._-]*$") or #remote > 128 then
    return nil, "bad_request", "remote must be a remote name"
  end
  local row, code, why = usable(id, true)
  if not row then return nil, code, why end
  local branch, bcode, bwhy = live_branch(row)
  if not branch then return nil, bcode, bwhy end
  local g = guarded(row, branch, remote)
  if g then return nil, "forbidden", "a thread never pushes " .. g end
  if not git_out(row.cwd, { "remote", "get-url", remote }) then
    return nil, "not_found", "no remote " .. remote
  end
  local okg, gcode, gwhy = gate("git push -u " .. remote .. " " .. branch, opts.confirmed)
  if not okg then return nil, gcode, gwhy end
  -- No terminal to answer a credential prompt: fail instead of hanging.
  local prev = os.getenv("GIT_TERMINAL_PROMPT")
  pcall(uv.os_setenv, "GIT_TERMINAL_PROMPT", "0")
  local _, perr = git_out(row.cwd, { "push", "--porcelain", "-u", remote,
    "refs/heads/" .. branch .. ":refs/heads/" .. branch })
  if prev then pcall(uv.os_setenv, "GIT_TERMINAL_PROMPT", prev) else pcall(uv.os_unsetenv, "GIT_TERMINAL_PROMPT") end
  if perr then
    local c = perr:find("rejected", 1, true) and "conflict" or "internal"
    return nil, c, "git push: " .. perr
  end
  local sha = git_out(row.cwd, { "rev-parse", "HEAD" })
  emit("thread:push", { id = row.id, remote = remote, branch = branch, sha = sha })
  changed(ts().get(row.id))
  return { remote = remote, branch = branch, sha = sha }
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
