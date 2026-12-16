-- runjob.lua -- one headless coding job on a managed thread.
--
-- The generic machinery behind "run an agent on this repo and hand back the
-- change": an embedder (a job queue, a CI hook, a remote worker) asks for a
-- prompt to be worked on a repo, and gets back structured JSON it can review
-- and land, without a human in the loop and without touching the source
-- checkout.
--
--   local job = runjob.start{ repo = <resolved path>, base = "HEAD", prompt = ...,
--                             agent = { model, skills, effort, budget, perms, perm_base },
--                             setup = { module = "x", ... }, on_event = fn }
--   job:cancel("why")         -- stop the agent's whole process tree
--   job:wait()                -- yields (scheduler) or drives the loop until it exits
--   local res = runjob.finish(job, { verify = { cmd = "make test" }, commit = "pass" })
--   -- or all three:  runjob.run(o)
--   -- o.deadline_ms = runjob.now_ms() + ms bounds the job end to end: the
--   -- agent turn, then verify (given only the time left); a job cancelled or
--   -- past its deadline is never committed.
--
-- What a job is:
--
--   1. a MANAGED THREAD (lua/threadstore.lua create_worktree): a git worktree
--      on a new branch under $BOGGART_HOME/worktrees, a thread row, a turn-0
--      checkpoint. The source checkout is never written to.
--   2. the agent turn in a CHILD PROCESS, `boggart --eval <runner>`, whose cwd
--      is the worktree. Every tool resolves paths against the process cwd, so a
--      child is what gives each job its own checkout while several run at once,
--      and its process group is what a timeout or a cancel kills. The child
--      runs one agent (thread.new_agent) under a fixed per-agent permission
--      base (perm_base, default {mode="smart", headless="deny"}): nobody can
--      be asked, and the machine's interactive approval mode never applies.
--      Progress comes back as JSON lines on the child's stdout (on_event).
--   3. VERIFY by exit code: verify = "cmd" | {cmd, timeout_s}, run in the
--      worktree with verify_cmd.exec (hermetic env). Exit 0 is PASS, anything
--      else FAIL. No verify command is UNVERIFIED -- not green.
--   4. COLLECT with lua/review.lua: diff stat and the patch against the base,
--      untracked files included. A patch over max_patch bytes is written to
--      the job's run directory and returned as patch_ref {name, bytes, sha256}.
--   5. COMMIT on PASS (commit = "pass", the default; "always"; "never") with
--      Boggart-Thread and Boggart-Task trailers, on the thread's own branch.
--
-- Repos: resolve_repo(spec, policy) admits a local path only when its real
-- path is inside one of policy.roots, and a URL only when it starts with one
-- of policy.urls and its path has no dot segment, empty segment, '%', '?',
-- '#' or backslash (a prefix check alone lets "<prefix>/../other" or
-- "<prefix>/%2e%2e/other" reach outside it; git and curl resolve those). A
-- file:// URL must also stay inside the prefix after symlinks are resolved. A
-- URL is cloned once into $BOGGART_HOME/repos and fetched on later jobs.
-- Nothing else is accepted.
--
-- The child process: child_main(spec_path) is the runner's body. A setup
-- module named in the spec (spec.setup.module) is required in the child and
-- its runjob_child(spec) may return { on_agent = fn(rec) } -- the hook an
-- overlay uses to install its own guard for the run.
local json = require("json")
local uv = require("uv")

local M = {}

M.MAX_PATCH = 262144                 -- bytes of patch returned inline
M.FULL_PATCH = 64 * 1024 * 1024      -- cap on the patch written to patch_ref
M.TAIL = 4096                        -- bytes of verify output kept
M.GRACE_MS = 1500                    -- TERM -> KILL for a cancelled child
M.VERIFY_TIMEOUT = 900
M.LOG_CAP = 1024 * 1024
M.EVENT_MARK = "\30runjob "          -- prefix of a progress line on the child's stdout
M.TEXT_FLUSH_MS = 250
M.TEXT_FLUSH_BYTES = 2048
M.DEFAULT_PERM_BASE = { mode = "smart", headless = "deny" }
M.BRANCH_TRIES = 50                  -- <branch>-2 .. -50 under branch_fallback

-- A monotonic clock in milliseconds, for o.deadline_ms.
function M.now_ms() return uv.hrtime() / 1e6 end

local function home() return bog.userdir or "." end

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function write_file(p, s)
  local f, err = io.open(p, "wb")
  if not f then return nil, err end
  f:write(s)
  f:close()
  return true
end

local function sha256(s)
  local ok, h = pcall(require, "hash_c")
  if ok and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return nil
end

local function trim(s) return (tostring(s or ""):gsub("%s+$", "")) end

-- git through the C capability (argv, no shell)
local function git_run(dir, args)
  local out, code = _G.git.run(dir, args)
  if type(out) == "string" then out = trim(out) end
  return out, code
end

-- ---- repos ----------------------------------------------------------------

-- A clone URL: scheme://... or scp-like user@host:path. Never an option.
function M.is_url(s)
  if type(s) ~= "string" then return false end
  if s:match("^%a[%w+.-]*://") then return true end
  if s:match("^[%w._-]+@[%w._-]+:") then return true end
  return false
end

local function canon(p)
  local okp, proj = pcall(require, "project")
  if okp and type(proj) == "table" and proj.canon then return proj.canon(p) end
  return uv.fs_realpath(p) or p
end

-- is path equal to root or below it (segment boundary)?
local function inside(path, root)
  if path == root then return true end
  local r = root:sub(-1) == "/" and root or (root .. "/")
  return path:sub(1, #r) == r
end

-- The path part of a clone URL: after scheme://authority, or after the ':'
-- of an scp-like user@host:path.
local function url_path(s)
  local rest = s:match("^%a[%w+.-]*://[^/]*(.*)$")
  if rest then return rest end
  return s:match("^[%w._-]+@[%w._-]+:(.*)$")
end

-- nil when the URL path is plain, else why it is refused. Every '.' or '..'
-- segment, raw or percent-encoded, is refused, and so is any '%' at all:
-- no decoding is attempted, so nothing encoded can slip through.
function M.url_path_problem(s)
  local path = url_path(s)
  if not path then return "not a URL" end
  if path:find("%", 1, true) then return "percent-encoding in the path" end
  if path:find("[?#\\]") then return "'?', '#' or '\\' in the path" end
  local body = path:gsub("^/", ""):gsub("/$", "")
  if body == "" then return nil end
  for seg in (body .. "/"):gmatch("([^/]*)/") do
    if seg == "" then return "empty path segment" end
    if seg == "." or seg == ".." then return "dot segment in the path" end
  end
  return nil
end

local function file_url_path(s)
  local p = s:match("^[Ff][Ii][Ll][Ee]://[^/]*(/.*)$")
  return p
end

local function list_of(v)
  if type(v) == "string" then return { v } end
  if type(v) ~= "table" or v == json.array then return {} end
  local out = {}
  for _, s in ipairs(v) do if type(s) == "string" and s ~= "" then out[#out + 1] = s end end
  return out
end

-- Where a URL repo is cloned: $BOGGART_HOME/repos/<name>-<8 hex of the URL>.
function M.clone_path(url, policy)
  local name = url:gsub("%.git/*$", ""):match("([^/:]+)/*$") or "repo"
  name = name:gsub("[^%w._-]", "-")
  local h = sha256(url)
  local dir = (policy and policy.clone_dir) or (home() .. "/repos")
  return dir .. "/" .. name .. "-" .. (h and h:sub(1, 8) or string.format("%08x", #url))
end

-- git over the network or a big repo: a child process, so the loop keeps
-- turning. Transports are limited to the ordinary ones (no ext::).
local function git_proc(args, cwd)
  local argv = { "git" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local okp, r = pcall(require("proc").run, { argv = argv, cwd = cwd, timeout_s = 600,
    env = M.git_env() })
  if not okp then return nil, tostring(r) end
  if r.code ~= 0 then return nil, trim(r.out) end
  return true
end

-- The parent's environment plus a transport allow-list for git.
function M.git_env()
  local env = {}
  local okenv, all = pcall(uv.os_environ)
  if okenv and type(all) == "table" then for k, v in pairs(all) do env[k] = v end end
  env.GIT_ALLOW_PROTOCOL = "file:git:http:https:ssh"
  env.GIT_TERMINAL_PROMPT = "0"
  return env
end

-- resolve_repo(spec, policy) -> { path, url?, base_default } | nil, why
--   spec   a local path or a URL
--   policy { roots = {dir...}, urls = {prefix...}, clone_dir? }
function M.resolve_repo(spec, policy)
  policy = policy or {}
  if type(spec) ~= "string" or spec == "" then return nil, "repo must be a non-empty string" end
  if spec:sub(1, 1) == "-" or spec:find("[%c]") then return nil, "repo is not a path or URL: " .. spec end
  if M.is_url(spec) then
    if spec:find("%s") or spec:match("^ext::") then return nil, "repo URL refused: " .. spec end
    local why = M.url_path_problem(spec)
    if why then return nil, "repo URL refused (" .. why .. "): " .. spec end
    local allowed
    for _, p in ipairs(list_of(policy.urls)) do
      if spec == p or (spec:sub(1, #p) == p and (p:sub(-1) == "/" or p:sub(-1) == ":")) then
        allowed = p
        break
      end
    end
    if not allowed then return nil, "repo URL not in the allowed list: " .. spec end
    -- a symlink under a file:// prefix must not lead out of it
    local fpath, fprefix = file_url_path(spec), file_url_path(allowed)
    if fpath and fprefix then
      local real, rroot = uv.fs_realpath(fpath), uv.fs_realpath(fprefix)
      if not real then return nil, "repo does not exist: " .. spec end
      if not (rroot and inside(real, rroot)) then
        return nil, "repo URL not in the allowed list (resolves outside it): " .. spec
      end
    end
    local path = M.clone_path(spec, policy)
    if sys.stat(path .. "/.git") or sys.stat(path .. "/HEAD") then
      local ok, err = git_proc({ "-C", path, "fetch", "--quiet", "--prune", "origin" })
      if not ok then return nil, "fetch " .. spec .. ": " .. tostring(err) end
    else
      local parent = path:match("^(.*)/[^/]+$")
      if parent then sys.mkdir_p(parent) end
      local ok, err = git_proc({ "clone", "--quiet", "--", spec, path })
      if not ok then return nil, "clone " .. spec .. ": " .. tostring(err) end
    end
    local _, code = git_run(path, { "rev-parse", "--verify", "--quiet", "origin/HEAD^{commit}" })
    return { path = canon(path), url = spec, base_default = code == 0 and "origin/HEAD" or "HEAD" }
  end
  if spec:sub(1, 1) ~= "/" then return nil, "repo must be an absolute path or a URL: " .. spec end
  local real = uv.fs_realpath(spec)
  if not real then return nil, "repo does not exist: " .. spec end
  local roots = list_of(policy.roots)
  for _, root in ipairs(roots) do
    local r = uv.fs_realpath(root)
    if r and inside(real, r) then return { path = real, base_default = "HEAD" } end
  end
  return nil, "repo not in the allowed roots: " .. spec
end

-- ---- the child ------------------------------------------------------------

local Job = {}
Job.__index = Job

local function rundir(thread_id) return home() .. "/runs/" .. thread_id end

local function lua_quote(s) return string.format("%q", s) end

-- The environment of the child: the parent's, with BOGGART_HOME pinned to
-- this store (so the thread row and the session land in one place) and no
-- headless policy (the child's agent has its own perm_base).
local function child_env(extra)
  local env = {}
  local okenv, all = pcall(uv.os_environ)
  if okenv and type(all) == "table" then for k, v in pairs(all) do env[k] = v end end
  env.BOGGART_HOME = home()
  env.BOGGART_HEADLESS_POLICY = nil
  for k, v in pairs(extra or {}) do env[k] = v end
  return env
end

local function env_list(env)
  local names = {}
  for k in pairs(env) do if type(k) == "string" and not k:find("[=%z]") and k ~= "" then names[#names + 1] = k end end
  table.sort(names)
  local out = {}
  for i, k in ipairs(names) do out[i] = k .. "=" .. tostring(env[k]) end
  return out
end

-- start(o) -> job | nil, why
--   o.repo      a path resolve_repo returned (required)
--   o.prompt    the task (required)
--   o.base      rev to branch from (default "HEAD"); o.branch, o.title
--   o.branch_fallback  when o.branch exists already (a retry of a run that
--               kept its branch), use <branch>-2, -3, ... instead of failing
--   o.agent     { model, skills, effort, budget, agent, perms, perm_base }, or
--               fn(thread_row) -> that table | nil, why
--   o.setup     { module = name, ... } run in the child (see the header)
--   o.task_id   recorded on the thread and in the commit trailer
--   o.on_event  fn(ev) for each progress record from the child
--   o.bin       the boggart executable (default: this one)
--   o.env       extra environment for the child (tests)
function M.start(o)
  o = o or {}
  if type(o.prompt) ~= "string" or o.prompt == "" then return nil, "runjob: prompt is required" end
  if type(o.repo) ~= "string" or o.repo == "" then return nil, "runjob: repo is required" end
  local ts = require("threadstore")
  local title = o.title or o.prompt:gsub("%s+", " "):sub(1, 48)
  local wt = { repo = o.repo, base = o.base or "HEAD", branch = o.branch,
               title = title, model = type(o.agent) == "table" and o.agent.model or nil }
  local row, werr = ts.create_worktree(wt)
  if not row and o.branch and o.branch_fallback then
    for n = 2, M.BRANCH_TRIES do
      if not tostring(werr):find("^branch exists") then break end
      wt.branch = o.branch .. "-" .. n
      row, werr = ts.create_worktree(wt)
      if row then break end
    end
  end
  if not row then return nil, "runjob: " .. tostring(werr) end
  -- o.agent may be a function of the new thread row (a profile that names
  -- the worktree, such as "write under W only"). A refusal takes the thread
  -- back, so nothing is left behind and the branch name stays free.
  local src = o.agent
  if type(src) == "function" then
    local oka, a, aerr = pcall(src, row)
    if not oka or type(a) ~= "table" then
      pcall(ts.discard, row.id)
      return nil, "runjob: agent settings: " .. tostring(oka and aerr or a)
    end
    src = a
  end
  local meta = row.meta or {}
  meta.runjob = { task_id = o.task_id, started = os.time() }
  ts.set(row.id, { state = "running", meta = meta })
  local dir = rundir(row.id)
  sys.mkdir_p(dir)
  local agent = {}
  for k, v in pairs(src or {}) do agent[k] = v end
  if type(agent.perm_base) ~= "table" then agent.perm_base = M.DEFAULT_PERM_BASE end
  local spec = {
    prompt = o.prompt, title = title, thread_id = row.id, task_id = o.task_id,
    worktree = row.cwd, agent = agent, setup = o.setup,
    result_path = dir .. "/result.json",
  }
  local spec_path = dir .. "/spec.json"
  assert(write_file(spec_path, json.encode(spec)))
  local runner = dir .. "/runner.lua"
  assert(write_file(runner, "return require('runjob').child_main(" .. lua_quote(spec_path) .. ")\n"))

  local job = setmetatable({
    thread = row, thread_id = row.id, worktree = row.cwd, dir = dir, spec = spec,
    on_event = o.on_event, done = false, events = 0, log_bytes = 0, opts = o,
  }, Job)
  job.log = io.open(dir .. "/child.log", "wb")
  local stdout, stderr = uv.new_pipe(false), uv.new_pipe(false)
  job.stdout, job.stderr = stdout, stderr
  local bin = o.bin or uv.exepath()
  local caps = sys.caps()
  local handle, pid = uv.spawn(bin, {
    args = { "--eval", runner }, cwd = row.cwd, env = env_list(child_env(o.env)),
    stdio = { nil, stdout, stderr }, detached = caps.process_groups,
  }, function(code, signal)
    job.code = (signal and signal ~= 0) and (128 + signal) or code
    job.exited = true
  end)
  if not handle then
    pcall(uv.close, stdout); pcall(uv.close, stderr)
    if job.log then job.log:close(); job.log = nil end
    pcall(ts.discard, row.id)
    return nil, "runjob: cannot start the agent process: " .. tostring(pid)
  end
  job.handle, job.pid = handle, pid
  job.eofs = 0
  local buf = ""
  local function logw(s)
    if job.log and job.log_bytes < M.LOG_CAP then
      job.log:write(s:sub(1, M.LOG_CAP - job.log_bytes))
      job.log_bytes = job.log_bytes + #s
    end
  end
  uv.read_start(stdout, function(err, chunk)
    if err or not chunk then job.eofs = job.eofs + 1; return end
    buf = buf .. chunk
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then break end
      local line = buf:sub(1, nl - 1)
      buf = buf:sub(nl + 1)
      if line:sub(1, #M.EVENT_MARK) == M.EVENT_MARK then
        local okd, ev = pcall(json.decode, line:sub(#M.EVENT_MARK + 1))
        if okd and type(ev) == "table" then
          job.events = job.events + 1
          if ev.kind == "start" and ev.session_id then job.session_id = ev.session_id end
          if job.on_event then pcall(job.on_event, ev) end
        end
      else
        logw(line .. "\n")
      end
    end
  end)
  uv.read_start(stderr, function(err, chunk)
    if err or not chunk then job.eofs = job.eofs + 1; return end
    logw(chunk)
  end)
  return job
end

function Job:finished() return self.exited == true and self.eofs >= 2 end

-- Stop the agent: TERM to its process group (the child kills its own tool
-- processes on TERM), KILL after GRACE_MS for anything left. After the agent
-- has exited the job is still marked aborted: a running verify is killed and
-- finish neither verifies nor commits.
function Job:cancel(reason)
  self.aborted = self.aborted or tostring(reason or "cancelled")
  if self.exited then
    if self.verify_proc then pcall(self.verify_proc.kill, self.verify_proc) end
    return false
  end
  self.cancelled = self.cancelled or tostring(reason or "cancelled")
  local caps = sys.caps()
  if self.pid then pcall(sys.kill_tree, self.pid, caps.SIGTERM) end
  if not self.hard then
    self.hard = uv.new_timer()
    self.hard:start(M.GRACE_MS, 0, function()
      if self.pid then pcall(sys.kill_tree, self.pid, caps.SIGKILL) end
      if self.handle and not self.exited then pcall(uv.process_kill, self.handle, "sigkill") end
    end)
  end
  return true
end

function Job:_close()
  if self.closed then return end
  self.closed = true
  for _, h in ipairs({ self.stdout, self.stderr, self.handle, self.hard }) do
    if h and not uv.is_closing(h) then pcall(uv.close, h) end
  end
  if self.log then self.log:close(); self.log = nil end
end

-- wait() -> child result {ok, text, why, stop, session_id} | nil, why
-- Under the scheduler this yields "proc" until the child is gone; off a
-- coroutine it drives the loop.
function Job:wait()
  while not self:finished() do
    -- A pipe still open after the exit is held by a descendant (a tool
    -- process the child left behind); do not wait on it for long.
    if self.exited and not self.exit_seen then self.exit_seen = uv.now() end
    if self.exit_seen and uv.now() - self.exit_seen > 500 then break end
    if coroutine.isyieldable() then coroutine.yield("proc", self)
    elseif self.exited then uv.sleep(5); uv.run("nowait")
    else uv.run("once") end
  end
  self:_close()
  local raw = read_file(self.spec.result_path)
  local okd, res = pcall(json.decode, raw or "")
  if self.cancelled then
    return nil, self.cancelled, res
  end
  if not (okd and type(res) == "table") then
    return nil, "agent process exited " .. tostring(self.code) .. " without a result (see run log)"
  end
  self.session_id = self.session_id or res.session_id
  return res
end

-- poll for the scheduler's "proc" protocol
function Job:poll()
  if not self:finished() then uv.run("nowait") end
  return self:finished() and "done" or "running"
end

-- ---- verify -----------------------------------------------------------------

-- verify(cwd, v, opts) -> { verdict = PASS|FAIL|UNVERIFIED, cmd?, exit?, timed_out?, tail? }
-- opts.max_s caps the command's timeout; opts.on_start(h) sees its process.
function M.verify(cwd, v, opts)
  opts = opts or {}
  if v == json.null then v = nil end
  local cmd, timeout = nil, M.VERIFY_TIMEOUT
  if type(v) == "string" then cmd = v
  elseif type(v) == "table" then
    cmd = v.cmd
    timeout = tonumber(v.timeout_s) or timeout
  end
  if type(cmd) ~= "string" or cmd == "" then
    return { verdict = "UNVERIFIED", reason = "no verify command given" }
  end
  if opts.max_s and opts.max_s < timeout then timeout = math.max(opts.max_s, 0.1) end
  local out, info = require("verify_cmd").exec(cmd, timeout, { cwd = cwd, on_start = opts.on_start })
  local code = info and info.code
  if code == nil then code = tonumber(tostring(out):match("^%[exit=(%-?%d+)")) end
  local body = tostring(out or ""):gsub("^%[exit=[^%]]*%]%s*\n?", "")
  local tail = #body > M.TAIL and body:sub(-M.TAIL) or body
  return {
    verdict = (code == 0 and not (info and info.timed_out)) and "PASS" or "FAIL",
    cmd = cmd, exit = code or -1, timed_out = (info and info.timed_out) or false, tail = tail,
  }
end

-- ---- collect and commit -----------------------------------------------------

local function diff_stat(r)
  local list = {}
  for i, f in ipairs(r.files or {}) do
    list[i] = { path = f.path, old_path = f.old_path, status = f.status,
                added = f.added, removed = f.removed, binary = f.binary }
  end
  return { files = #list, added = r.added or 0, removed = r.removed or 0,
           list = #list > 0 and list or json.array }
end

-- collect(job_or_thread, opts) -> { diff_stat, patch?, patch_truncated, patch_ref? } | nil, why
function M.collect(t, opts)
  opts = opts or {}
  local review = require("review")
  local max = opts.max_patch or M.MAX_PATCH
  local view = { cwd = t.cwd or t.worktree, base = t.base_sha or t.base, id = t.id or t.thread_id }
  local r, err = review.thread(view, { max_bytes = max })
  if not r then return nil, err end
  local out = { diff_stat = diff_stat(r), patch_truncated = false, head_before = r.head_sha }
  if not r.truncated then
    out.patch = r.patch or ""
    return out
  end
  local full, ferr = review.thread(view, { max_bytes = M.FULL_PATCH })
  if not full then return nil, ferr end
  local dir = opts.dir or rundir(view.id)
  sys.mkdir_p(dir)
  local path = dir .. "/patch.diff"
  local okw, werr = write_file(path, full.patch or "")
  if not okw then return nil, "cannot write patch: " .. tostring(werr) end
  out.patch_truncated = true
  out.patch_ref = { name = "patch.diff", bytes = #(full.patch or ""), sha256 = sha256(full.patch or ""),
                    truncated = full.truncated or false }
  return out
end

-- The patch artifact of a job, a chunk at a time: read_artifact(thread_id,
-- name, offset, length) -> { data, offset, bytes, eof } | nil, why. Only the
-- names collect writes are served.
M.ARTIFACTS = { ["patch.diff"] = true }
function M.read_artifact(thread_id, name, offset, length)
  if type(thread_id) ~= "string" or not thread_id:match("^t_[2-7a-z]+$") then return nil, "bad thread id" end
  name = name or "patch.diff"
  if not M.ARTIFACTS[name] then return nil, "no such artifact: " .. tostring(name) end
  local s = read_file(rundir(thread_id) .. "/" .. name)
  if not s then return nil, "no " .. name .. " for " .. thread_id end
  offset = math.max(0, math.tointeger(tonumber(offset) or 0) or 0)
  length = math.min(math.max(1, math.tointeger(tonumber(length) or M.MAX_PATCH) or M.MAX_PATCH), M.MAX_PATCH)
  local data = s:sub(offset + 1, offset + length)
  return { data = data, offset = offset, bytes = #s, eof = offset + #data >= #s, sha256 = sha256(s) }
end

local function has_identity(cwd)
  local name, c1 = git_run(cwd, { "config", "user.name" })
  local mail, c2 = git_run(cwd, { "config", "user.email" })
  return c1 == 0 and c2 == 0 and name ~= "" and mail ~= ""
end

-- commit(t, o) -> sha | nil, why. Everything in the worktree (untracked
-- included) on the thread's branch, with the Boggart trailers.
function M.commit(t, o)
  o = o or {}
  local cwd = t.cwd or t.worktree
  local id = t.id or t.thread_id
  local _, acode = git_run(cwd, { "add", "-A" })
  if acode ~= 0 then return nil, "git add failed" end
  local subject = trim((o.message or "boggart: " .. (t.title or "work")):gsub("\n.*", ""))
  if #subject > 72 then subject = subject:sub(1, 69) .. "..." end
  local lines = { subject, "" }
  if o.body and o.body ~= "" then lines[#lines + 1] = o.body; lines[#lines + 1] = "" end
  lines[#lines + 1] = "Boggart-Thread: " .. id
  if o.task_id then
    -- one trailer line, whatever the caller's id holds
    local tid = tostring(o.task_id):gsub("%c", "")
    lines[#lines + 1] = "Boggart-Task: " .. tid
  end
  local args = { "-c", "commit.gpgsign=false" }
  if not has_identity(cwd) then
    args[#args + 1] = "-c"; args[#args + 1] = "user.name=" .. (o.author_name or "boggart")
    args[#args + 1] = "-c"; args[#args + 1] = "user.email=" .. (o.author_email or "boggart@localhost")
  end
  for _, a in ipairs({ "commit", "--quiet", "--no-verify", "-m", table.concat(lines, "\n") }) do
    args[#args + 1] = a
  end
  local out, code = git_run(cwd, args)
  if code ~= 0 then return nil, "git commit failed: " .. tostring(out) end
  local sha, scode = git_run(cwd, { "rev-parse", "--verify", "HEAD" })
  if scode ~= 0 then return nil, "no HEAD after commit" end
  return sha
end

-- finish(job, o) -> result. o.verify, o.commit ("pass"|"always"|"never"),
-- o.max_patch, o.child (the child result from job:wait, else waited here).
-- o.deadline_ms (on the now_ms clock) bounds the whole job: verify gets only
-- the time left, and a job past it, or cancelled (job.aborted), is neither
-- verified nor committed; res.aborted then names why.
function M.finish(job, o)
  o = o or {}
  local ts = require("threadstore")
  local row = ts.get(job.thread_id) or job.thread
  local child, why = o.child, o.child_why
  if child == nil and why == nil then child, why = job:wait() end
  local agent_ok = type(child) == "table" and child.ok == true
  local res = {
    thread_id = row.id, worktree = row.cwd, repo = o.repo_url or row.repo, branch = row.branch,
    base = row.base, base_sha = row.base_sha,
    answer = type(child) == "table" and child.text or "",
    why = (type(child) == "table" and child.why) or why,
    stop = type(child) == "table" and child.stop or nil,
    transcript = { session_id = (type(child) == "table" and child.session_id) or job.session_id },
    commit_sha = json.null, commits = json.array,
  }
  if res.transcript.session_id then pcall(ts.set, row.id, { session_id = res.transcript.session_id }) end
  local function left_s() return o.deadline_ms and (o.deadline_ms - M.now_ms()) / 1000 or nil end
  local function stop_now()
    if job.aborted then return job.aborted end
    local l = left_s()
    if l and l <= 0 then job.aborted = "timeout"; return job.aborted end
  end
  if agent_ok and stop_now() then
    res.verify = { verdict = "FAIL", reason = "aborted before verify: " .. tostring(job.aborted) }
  elseif agent_ok then
    local max_s = left_s()
    res.verify = M.verify(row.cwd, o.verify, { max_s = max_s,
      on_start = function(h) job.verify_proc = h end })
    job.verify_proc = nil
    stop_now()
    if job.aborted and res.verify.verdict == "PASS" then res.verify.verdict = "FAIL" end
    if job.aborted then res.verify.reason = "aborted during verify: " .. tostring(job.aborted) end
  else
    res.verify = { verdict = "FAIL", reason = "the agent did not finish: " .. tostring(res.why) }
  end
  res.verdict = res.verify.verdict
  local col, cerr = M.collect(row, { max_patch = o.max_patch })
  if col then
    res.diff_stat, res.patch, res.patch_truncated, res.patch_ref =
      col.diff_stat, col.patch, col.patch_truncated, col.patch_ref
  else
    res.collect_error = cerr
  end
  local policy = o.commit or "pass"
  local want = policy == "always" or (policy == "pass" and res.verdict == "PASS")
  if want and col and col.diff_stat.files > 0 and not stop_now() then
    local sha, err = M.commit(row, { task_id = job.spec.task_id, message = o.message or ("boggart: " .. (row.title or "")),
                                     author_name = o.author_name, author_email = o.author_email })
    if sha then res.commit_sha = sha else res.commit_error = err end
  end
  local head = git_run(row.cwd, { "rev-parse", "--verify", "HEAD" })
  res.head = head
  local review = require("review")
  local shas = review.commits_for_thread(row.id, row.cwd)
  if #shas > 0 then res.commits = shas end
  res.aborted = job.aborted
  res.ok = agent_ok and res.verdict == "PASS" and not job.aborted
  pcall(ts.set, row.id, { state = res.ok and "done" or "idle" })
  return res
end

-- run(o) -> result | nil, why. start + wait + finish; o.on_job(job) sees the
-- job first (to wire a cancel). A cancelled job (during the agent turn or
-- verify, or past o.deadline_ms) returns nil, reason, partial; it made no
-- commit.
function M.run(o)
  local job, err = M.start(o)
  if not job then return nil, err end
  if o.on_job then pcall(o.on_job, job) end
  local deadline_timer
  if o.deadline_ms then
    deadline_timer = uv.new_timer()
    deadline_timer:start(math.max(1, math.floor(o.deadline_ms - M.now_ms())), 0, function()
      job:cancel("timeout")
    end)
  end
  local function stop_timer()
    if deadline_timer and not uv.is_closing(deadline_timer) then
      pcall(deadline_timer.stop, deadline_timer); pcall(uv.close, deadline_timer)
    end
  end
  local child, why = job:wait()
  if job.cancelled then
    stop_timer()
    pcall(require("threadstore").set, job.thread_id, { state = "idle" })
    return nil, job.cancelled, { thread_id = job.thread_id, branch = job.thread.branch, worktree = job.worktree }
  end
  local res = M.finish(job, { child = child or false, child_why = why, verify = o.verify, commit = o.commit,
                              max_patch = o.max_patch, repo_url = o.repo_url, message = o.message,
                              deadline_ms = o.deadline_ms })
  stop_timer()
  if job.aborted then
    return nil, job.aborted, { thread_id = job.thread_id, branch = res.branch, worktree = job.worktree,
                               result = res }
  end
  return res
end

-- ---- the child's body --------------------------------------------------------

local function emit(ev)
  io.stdout:write(M.EVENT_MARK, json.encode(ev), "\n")
  io.stdout:flush()
end

local function preview(v)
  local ok, s = pcall(json.encode, v)
  s = ok and s or tostring(v)
  if #s > 2048 then s = s:sub(1, 2048) .. "..." end
  return s
end

-- child_main(spec_path) -> exit code. Runs one agent in this process's cwd
-- (the worktree) and writes {ok, text, why, stop, session_id} to the spec's
-- result_path.
function M.child_main(spec_path)
  local raw = read_file(spec_path)
  local okd, spec = pcall(json.decode, raw or "")
  if not (okd and type(spec) == "table") then
    io.stderr:write("runjob: unreadable spec ", tostring(spec_path), "\n")
    return 2
  end
  local function result(t) write_file(spec.result_path, json.encode(t)) end
  -- TERM / INT / HUP: take the tool processes down with us (each runs in its
  -- own process group, out of reach of a signal to ours).
  local function die(name)
    pcall(require("proc").kill_all, "sigkill")
    result({ ok = false, why = "agent process stopped by " .. name })
    io.stdout:flush()
    os.exit(143, true)
  end
  local sigs = {}
  for _, name in ipairs({ "sigterm", "sigint", "sighup" }) do
    local okn, h = pcall(uv.new_signal)
    if okn and h then
      h:start(name, function() die(name) end)
      h:unref()
      sigs[#sigs + 1] = h
    end
  end
  local hooks = {}
  if type(spec.setup) == "table" and type(spec.setup.module) == "string" then
    local okm, mod = pcall(require, spec.setup.module)
    if not okm or type(mod) ~= "table" or type(mod.runjob_child) ~= "function" then
      result({ ok = false, why = "setup module " .. spec.setup.module .. " unavailable: " .. tostring(mod) })
      return 3
    end
    local okh, h = pcall(mod.runjob_child, spec)
    if not okh then result({ ok = false, why = "setup failed: " .. tostring(h) }); return 3 end
    hooks = type(h) == "table" and h or {}
  end
  if bog.activate_agents then pcall(bog.activate_agents) end
  local a = spec.agent or {}
  local function strs(v)
    if type(v) ~= "table" then return nil end
    local out = {}
    for _, s in ipairs(v) do if type(s) == "string" then out[#out + 1] = s end end
    return #out > 0 and out or nil
  end
  local okn, rec = pcall(bog.thread.new_agent, {
    agent = type(a.agent) == "string" and a.agent or nil,
    skills = strs(a.skills), model = type(a.model) == "string" and a.model or nil,
    effort = type(a.effort) == "string" and a.effort or nil,
    title = "job: " .. tostring(spec.title or ""):sub(1, 48),
    budget = tonumber(a.budget), perms = type(a.perms) == "table" and a.perms or nil,
    perm_base = type(a.perm_base) == "table" and a.perm_base or M.DEFAULT_PERM_BASE,
  })
  if not okn then result({ ok = false, why = "agent: " .. tostring(rec) }); return 4 end
  if rec.perm_base == nil then
    result({ ok = false, why = "this core cannot fix the agent's permissions (no perm_base); refusing" })
    return 4
  end
  if hooks.on_agent then pcall(hooks.on_agent, rec) end
  -- progress: text batched, tool calls as they happen
  local pending, pending_n = {}, 0
  local function flush()
    if pending_n == 0 then return end
    emit({ kind = "text", text = table.concat(pending) })
    pending, pending_n = {}, 0
  end
  rec.on_text = function(s)
    pending[#pending + 1] = s
    pending_n = pending_n + #s
    if pending_n >= M.TEXT_FLUSH_BYTES then flush() end
  end
  local orig = rec.opts.on_tool
  rec.opts.on_tool = function(name, input)
    flush()
    emit({ kind = "tool_call", name = name, input = preview(input) })
    if orig then return orig(name, input) end
  end
  local timer = uv.new_timer()
  timer:start(M.TEXT_FLUSH_MS, M.TEXT_FLUSH_MS, flush)
  timer:unref()
  emit({ kind = "start", session_id = rec.id, thread_id = spec.thread_id })
  local box = {}
  bog.sched.add(rec.id, coroutine.create(function()
    local r = table.pack(pcall(bog.thread._run, rec, spec.prompt))
    box.r = r
  end), { background = true })
  bog.sched.run({ should_stop = function() return box.r ~= nil end })
  timer:stop(); timer:close()
  flush()
  local r = box.r or { true, false, "", "the agent never finished", "stopped" }
  local ok, text, why, stop
  if r[1] then ok, text, why, stop = r[2], r[3], r[4], r[5]
  else ok, text, why = false, "", "agent crashed: " .. tostring(r[2]) end
  result({ ok = ok == true, text = text or "", why = why, stop = stop, session_id = rec.id })
  emit({ kind = "end", ok = ok == true, why = why })
  for _, h in ipairs(sigs) do pcall(h.close, h) end
  return 0
end

return M
