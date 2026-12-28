-- fleetops.lua -- diff, commit, push and pr for a Fleet agent, executed by the
-- server against the agent's own working directory (BMUX-158).
--
-- A Fleet row (lua/fleet.lua) is any agent the server knows: a Boggart pane,
-- a wrapped claude/codex terminal, a structured claude/codex adapter. Each has
-- a cwd. These verbs act on that cwd and nothing else: the server never picks
-- a checkout of its own, so the person's checkout is touched only when that
-- is where the agent works.
--
--   start(registry, b, opts) -> op | nil, status, message
--     b = {agent_id, generation, action = diff|commit|push|pr, message?, title?,
--          remote?, mode? = branch|uncommitted, confirm?}
--     opts.scoped: the caller holds a scoped serve token (BMUX-217); commit,
--     push and pr are refused for it
--   get(op_id) -> op | nil
--
-- Rules:
--   * every git call is a proc child with a deadline on a background actor
--     (ship.run_git / gitdiff), so the serve loop keeps serving; the op's
--     result is read with get() (every wait has a deadline: ben-2026-11-25-1)
--   * commit, push and pr are refused while the agent is busy (running, starting,
--     waiting on an approval or an answer): "agent busy"
--   * pr (BTEAM-54) is a thread's pull request path (threadops.pr_here): push,
--     then `gh pr create`, linked to the thread the cwd belongs to, if any
--   * commit, push and pr pass the same perm gate as a thread's
--     (threadops.gate): a deny refuses, an ask needs confirm = true from the
--     person pressing the key. No approval is parked: the person is the one
--     asking, and no model call is made
--   * commit stages everything in the cwd and adds Boggart-Agent (the Fleet
--     agent id) and Boggart-Session trailers; push never goes to a default
--     branch (ship.push's own guard, with the agent id set)
local M = {}

M.OPS_KEPT = 50
M.PUSH_TIMEOUT = 120
M.MAX_MESSAGE = 16384

local BUSY = { starting = true, running = true, waiting_for_approval = true, waiting_for_answer = true }
local ACTIONS = { diff = true, commit = true, push = true, pr = true }

local ops, order, seq = {}, {}, 0
local inflight = {}        -- agent id -> op while a commit or push runs

local function view(o)
  return { id = o.id, kind = o.kind, agent_id = o.agent_id, state = o.state, started_at = o.started_at,
    ended_at = o.ended_at, code = o.code, error = o.error, result = o.result }
end
M.view = view

function M.get(id) return ops[id] end

local function keep(o)
  ops[o.id] = o
  order[#order + 1] = o.id
  while #order > M.OPS_KEPT do ops[table.remove(order, 1)] = nil end
end

-- git(cwd, args, timeout) -> trimmed out | nil, why: a proc child (yields
-- inside an actor), with a deadline
local function git(cwd, args, timeout)
  local out, code = require("ship").run_git(cwd, args, timeout)
  if out == nil then return nil, tostring(code) end
  if code ~= 0 then return nil, (out ~= "" and out or ("git exited " .. tostring(code))) end
  return (out:gsub("%s+$", ""))
end

local function gate(commands, confirmed)
  return require("threadops").gate(commands, confirmed)
end

local function label_ok(s, n) return type(s) == "string" and #s > 0 and #s <= n and not s:find("[%z\1-\31\127]") end

-- validate(b) -> true | nil, message
function M.validate(b)
  if type(b) ~= "table" then return nil, "body must be a JSON object" end
  if not ACTIONS[b.action] then return nil, "action must be diff, commit, push or pr" end
  if not label_ok(b.agent_id, 256) then return nil, "agent_id required" end
  if type(b.generation) ~= "number" or b.generation % 1 ~= 0 or b.generation < 1 then return nil, "generation required" end
  local allowed = { agent_id = true, generation = true, action = true, confirm = true }
  if b.action == "diff" then allowed.mode = true; allowed.format = true end
  if b.action == "commit" then allowed.message = true end
  if b.action == "push" or b.action == "pr" then allowed.remote = true end
  if b.action == "pr" then allowed.title = true end
  for k in pairs(b) do if not allowed[k] then return nil, "unsupported field `" .. tostring(k) .. "`" end end
  if b.confirm ~= nil and type(b.confirm) ~= "boolean" then return nil, "confirm must be a boolean" end
  if b.mode ~= nil and b.mode ~= "branch" and b.mode ~= "uncommitted" then return nil, "mode must be branch or uncommitted" end
  if b.format ~= nil and b.format ~= "stat" and b.format ~= "patch" then return nil, "format must be stat or patch" end
  if b.action == "commit" then
    if type(b.message) ~= "string" or not b.message:find("%S") then return nil, "a commit needs a `message`" end
    if #b.message > M.MAX_MESSAGE then return nil, "commit message too long" end
  end
  if b.title ~= nil and not (type(b.title) == "string" and #b.title <= 256) then return nil, "title must be a string of at most 256 bytes" end
  if b.remote ~= nil and not (type(b.remote) == "string" and b.remote:match("^[%w][%w._-]*$") and #b.remote <= 128) then
    return nil, "remote must be a remote name"
  end
  return true
end

-- The default branch of cwd's repo, as threadops decides it, but through proc
-- children (this runs on an actor).
local function default_branch(cwd, remote)
  local ref = git(cwd, { "symbolic-ref", "--quiet", "refs/remotes/" .. remote .. "/HEAD" })
  if ref then
    local name = ref:match("^refs/remotes/" .. remote:gsub("%p", "%%%0") .. "/(.+)$")
    if name then return name end
  end
  local cfg = git(cwd, { "config", "--get", "init.defaultBranch" })
  if cfg and cfg ~= "" then return cfg end
  return nil
end

local function run_diff(rec, b)
  local gd = require("gitdiff")
  local top, why = git(rec.cwd, { "rev-parse", "--show-toplevel" })
  if not top then return nil, "conflict", "the agent's directory is not a git work tree: " .. tostring(why) end
  local t = { cwd = top, base = "HEAD", id = rec.id }
  local o = { stat_only = b.format == "stat" }
  local res, err
  if (b.mode or "uncommitted") == "uncommitted" then
    res, err = gd.uncommitted(t, o)
  else
    local def = default_branch(top, "origin")
    t.base = def and ("refs/remotes/origin/" .. def) or "HEAD"
    if def and not git(top, { "rev-parse", "--verify", "-q", t.base }) then t.base = def end
    res, err = gd.thread(t, o)
  end
  if not res then return nil, "internal", tostring(err) end
  res.thread_id = nil
  res.agent_id, res.mode = rec.id, b.mode or "uncommitted"
  return res
end

local function run_commit(rec, b)
  local top, why = git(rec.cwd, { "rev-parse", "--show-toplevel" })
  if not top then return nil, "conflict", "the agent's directory is not a git work tree: " .. tostring(why) end
  local branch = git(top, { "symbolic-ref", "-q", "--short", "HEAD" })
  if not branch then return nil, "conflict", "the agent's work tree is not on a branch (detached HEAD)" end
  local okg, gcode, gwhy = gate({ "git add -A", "git commit -m <message>  # agent " .. rec.id .. " on " .. branch },
    b.confirm == true)
  if not okg then return nil, gcode, gwhy end
  local trailers = {}
  -- the Boggart co-author line names a Boggart model; a claude, codex or
  -- custom agent's commit does not get one
  local boggart = rec.provider == "boggart"
  local spec = { cwd = top, message = (b.message:gsub("%s+$", "")), agent_id = rec.id,
    session_id = rec.session_id, trailers = trailers }
  if boggart then spec.model = rec.model else spec.coauthor = false end
  local r, err = require("ship").commit(spec)
  if not r then
    err = tostring(err)
    return nil, err == "nothing to commit" and "conflict" or "internal", err
  end
  return { agent_id = rec.id, sha = r.sha, branch = r.branch, files = r.files or {}, message = b.message,
    trailers = r.trailers, thread_id = r.thread_id }
end

local function run_push(rec, b)
  local remote = b.remote or "origin"
  local top, why = git(rec.cwd, { "rev-parse", "--show-toplevel" })
  if not top then return nil, "conflict", "the agent's directory is not a git work tree: " .. tostring(why) end
  local branch = git(top, { "symbolic-ref", "-q", "--short", "HEAD" })
  if not branch then return nil, "conflict", "the agent's work tree is not on a branch (detached HEAD)" end
  for _, p in ipairs({ "main", "master" }) do
    if branch == p then return nil, "forbidden", "a Fleet push never pushes the protected branch " .. p end
  end
  local def = default_branch(top, remote)
  if def and def == branch then return nil, "forbidden", "a Fleet push never pushes the default branch (" .. def .. ")" end
  if not git(top, { "remote", "get-url", remote }) then return nil, "not_found", "no remote " .. remote end
  local okg, gcode, gwhy = gate({ "git push -u " .. remote .. " " .. branch, "git push " .. remote .. " " .. branch },
    b.confirm == true)
  if not okg then return nil, gcode, gwhy end
  local r, err = require("ship").push{ cwd = top, remote = remote, branch = branch, agent_id = rec.id,
    timeout_s = M.PUSH_TIMEOUT, tag = "fleetops:push:" .. rec.id }
  if not r then
    err = tostring(err)
    local c = ((err:find("timed out", 1, true) or err:find("did not answer", 1, true)) and "internal")
      or (err:find("rejected", 1, true) and "conflict") or (err:find("^refusing") and "forbidden") or "internal"
    return nil, c, "git push: " .. err
  end
  return { agent_id = rec.id, remote = remote, branch = branch, sha = r.pushed_sha }
end

local function run_pr(rec, b)
  local title = b.title and b.title:find("%S") and b.title or nil
  -- threadops reads git through ship: off the loop, as the other verbs here
  local r, code, why = require("ship").offloop(require("threadops").pr_here,
    { cwd = rec.cwd, title = title, remote = b.remote, confirmed = b.confirm == true, agent_id = rec.id })
  if not r then return nil, code, why end
  r.agent_id = rec.id
  return r
end

local RUN = { diff = run_diff, commit = run_commit, push = run_push, pr = run_pr }

-- start(registry, b, opts) -> op | nil, http status, message
function M.start(registry, b, opts)
  opts = opts or {}
  local okv, why = M.validate(b)
  if not okv then return nil, 400, why end
  if b.action ~= "diff" and opts.scoped then
    return nil, 403, "a scoped token cannot " .. b.action .. " for a Fleet agent"
  end
  -- only the server's own Fleet records: a roster source row (the serve
  -- session, a scheduler actor, a remote row) has no cwd of its own here
  local rec = registry.agents and registry.agents[b.agent_id]
  if not rec or rec.fleet_remote then return nil, 404, "unknown Fleet agent" end
  if rec.generation ~= b.generation then return nil, 409, "stale agent runtime" end
  if type(rec.cwd) ~= "string" or rec.cwd == "" or sys.stat(rec.cwd) ~= "dir" then
    return nil, 409, "the agent has no working directory on this host"
  end
  if b.action ~= "diff" then
    if BUSY[rec.state] then return nil, 409, "agent busy (" .. tostring(rec.state) .. ")" end
    if inflight[rec.id] then return nil, 409, "a " .. inflight[rec.id].kind .. " is already running for this agent" end
  end
  seq = seq + 1
  -- the tag keeps an id from before a restart from naming another op
  local o = { id = "fop_" .. require("perm").process_tag() .. "_" .. seq, kind = b.action, agent_id = rec.id, state = "running", started_at = os.time() }
  keep(o)
  if b.action ~= "diff" then inflight[rec.id] = o end
  -- a copy of what the verb needs: the row may change while git runs
  local snap = { id = rec.id, cwd = rec.cwd, session_id = rec.session_id, provider = rec.provider,
    model = type(rec.model) == "string" and rec.model or nil }
  local body = {}
  for k, v in pairs(b) do body[k] = v end
  local sched = (bog and bog.sched) or require("sched")
  local function finish(res, code, msg)
    if inflight[snap.id] == o then inflight[snap.id] = nil end
    o.ended_at = os.time()
    if res then o.state, o.result = "done", res
    else o.state, o.code, o.error = "failed", code or "internal", tostring(msg or code) end
    if bog and bog.events then
      pcall(bog.events.emit, "fleet:" .. o.kind, { op = view(o) })
    end
    if opts.on_done then pcall(opts.on_done, o) end
  end
  sched.add("fleetops:" .. b.action .. ":" .. seq, coroutine.create(function()
    local okr, res, code, msg = pcall(RUN[b.action], snap, body)
    if not okr then res, code, msg = nil, "internal", tostring(res) end
    finish(res, code, msg)
  end), { background = true })
  return o
end

-- Stop a push still talking to its remote when the server stops.
function M.shutdown()
  require("proc").kill_tagged("fleetops:push:")
  inflight = {}
end

return M
