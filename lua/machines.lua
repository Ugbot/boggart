-- machines.lua -- a child agent on another machine (BBONE-221).
--
-- spawn{placement = {machine = "attic"}} starts a child on the serve of
-- another computer the user has listed in <BOGGART_HOME>/config.json:
--
--   { "machines": {
--       "attic": { "socket": "/home/me/.boggart/remote/attic.sock",
--                  "repos": { "/home/me/src/app": "/home/me/src/app" } },
--       "lab":   { "url": "http://127.0.0.1:7790", "token_file": "/home/me/lab.token",
--                  "repos": { "git@example.com:me/app.git": "/srv/app" }, "max": 2 } } }
--
-- `repos` maps a repository here (its path, or its origin's URL) to the clone
-- on that machine. Only this file says so: neither a repository nor a model can
-- add a machine or name a directory on one.
--
-- To the agent that spawned it the child is like any other: an id at once, one
-- result message at the end, its work on a branch of this repository. In
-- between, one actor here (this file) does what a person with two terminals
-- would, over the other serve's ordinary /threads routes:
--
--   1. sends the parent's last commit as a move bundle (threadmove.pack) and
--      imports it there as a thread with a worktree and branch of its own;
--   2. prompts that thread with the task and follows the turn;
--   3. brings each approval the child asks for to whoever answers the parent's
--      approvals, and sends the answer back. With nobody to ask it is refused;
--   4. fetches the finished work, checks it by hash, makes it a branch here
--      (threadmove.take_branch) and only then removes the thread there.
--
-- Limits. The child runs at most at the parent's permission mode, under the
-- other machine's own rules, and its commands in a sandbox at least as strict as
-- the parent's: that is the child's thread's own there (lua/threadmode.lua), and
-- it is not prompted until that serve says so. A parent held to anything else (a
-- tool or path rule that denies, an allow list, a budget) cannot place a child:
-- another process would not enforce it (invoke.elsewhere).
--
-- Lifetime. The child lives inside its parent's work, like a local one. When
-- the parent's turn ends or is stopped, the turn there is cancelled, and what
-- it had done is still brought back. If this process dies first, the child's
-- turn runs to its end there and its thread stays: a record of it is kept here
-- (PREFIX), `boggart connect machines` lists it and `boggart connect machines
-- recover` fetches it.
local json = require("json")
local uv = require("uv")
local M = {}

M.ASK = "machine_call"          -- the name an approval from another machine is asked under
M.PREFIX = "machine:child:"     -- kv: children whose thread there is not removed yet
M.MAX = 4                       -- children on one machine at a time, unless it says otherwise
M.POLL_MIN_S, M.POLL_MAX_S = 0.25, 1.5
M.OP_WAIT_S = 300               -- an import, an export
M.LOST_S = 300                  -- how long an unreachable machine is waited for
M.STOP_WAIT_S = 60              -- a cancelled turn's end
M.jobs = {}                     -- agent id -> job
M.cancels = 0                   -- cancel requests on their way out (flush)

local function now() return uv.hrtime() / 1e9 end
local function isnull(v) return v == nil or v == json.null end
local function clean(s) return require("threadsource").clean(tostring(s or "")) end
local function line(s, n) return (clean(s):gsub("%s+", " "):sub(1, n or 300)) end
local function log(s) if bog and bog.log then pcall(bog.log, "machines: " .. s) end end
local function sleep(s) require("proc").sleep(s) end
local function TM() return require("threadmove") end
local function git1(dir, args)
  local out, code = require("ship").git_any(dir, args, 60)
  if code ~= 0 then return nil end
  return (tostring(out or ""):gsub("%s+$", ""))
end

-- ---- the list of machines ------------------------------------------------------

local function home_path(p)
  if type(p) ~= "string" then return nil end
  p = p:gsub("^~", (sys.home and sys.home()) or os.getenv("HOME") or "~")
  return p:sub(1, 1) == "/" and p or nil
end

local function check(name, m)
  if type(name) ~= "string" or #name > 40 or not name:match("^%w[%w._-]*$") then
    return nil, "a machine's name is letters, digits, dots, dashes and underscores"
  end
  if type(m) ~= "table" then return nil, "not an object" end
  if m.token ~= nil then return nil, "keep the token in a file and name it as token_file" end
  local out = { name = name, repos = {}, max = M.MAX }
  if m.socket ~= nil then
    out.socket = home_path(m.socket)
    if not out.socket then return nil, "socket must be an absolute path" end
    if #out.socket > 91 then return nil, "socket path too long (91 bytes at most)" end
  end
  if m.url ~= nil then
    local host, port = require("threadcli").parse_url(tostring(m.url))
    if not host then return nil, "url must look like http://127.0.0.1:PORT" end
    out.url, out.tcp = m.url, { host = host, port = port }
  end
  if (out.socket == nil) == (out.url == nil) then return nil, "give either socket or url" end
  if m.token_file ~= nil then
    out.token_file = home_path(m.token_file)
    if not out.token_file then return nil, "token_file must be an absolute path" end
  end
  if m.max ~= nil then
    out.max = math.tointeger(tonumber(m.max))
    if not out.max or out.max < 1 or out.max > 32 then return nil, "max is a number from 1 to 32" end
  end
  if m.model ~= nil then
    if type(m.model) ~= "string" or m.model == "" then return nil, "model must be a model id" end
    out.model = m.model
  end
  for from, to in pairs(type(m.repos) == "table" and m.repos or {}) do
    local key = type(from) == "string" and (home_path(from) or from) or nil
    if not key or type(to) ~= "string" or to:sub(1, 1) ~= "/" then
      return nil, "repos maps a path or origin URL here to an absolute path there"
    end
    key = key:gsub("(.)/+$", "%1")
    -- by its real path: git names a checkout so, whatever link led to it
    out.repos[home_path(from) and uv.fs_realpath(key) or key] = to
  end
  return out
end

-- load() -> { name = machine }, { "name: why", ... }. Read on each use, so an
-- edit counts from the next spawn on.
function M.load()
  local cfg, err = require("userconfig").read()
  local out, bad = {}, {}
  if err then return out, { err } end
  for name, m in pairs(type(cfg.machines) == "table" and cfg.machines or {}) do
    local ok, why = check(name, m)
    if ok then out[name] = ok else bad[#bad + 1] = tostring(name) .. ": " .. why end
  end
  table.sort(bad)
  return out, bad
end

local function names_of(list)
  local names = {}
  for name in pairs(list) do names[#names + 1] = name end
  table.sort(names)
  return names
end

-- open(machine) -> connection | nil, why
function M.open(m)
  local token
  if m.token_file then
    local f = io.open(m.token_file, "r")
    if not f then return nil, "cannot read the token file " .. m.token_file end
    token = (f:read("l") or ""):match("^%s*(%S+)%s*$"); f:close()
    if not token then return nil, "the token file " .. m.token_file .. " holds no token" end
  elseif m.tcp then
    token = require("threadcli").url_token(m.tcp.host, m.tcp.port) -- from `boggart connect --pair`
  end
  return require("threadcli").new_conn({ socket = m.socket, tcp = m.tcp, token = token, where = m.name })
end

-- ---- requests --------------------------------------------------------------------

local function esc(s) return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end)) end

-- -> body | nil, why, status (nil when the machine did not answer), code
local function call(job, method, path, body, timeout_ms)
  local status, dec = job.conn:call(method, path, body, timeout_ms or 30000)
  if not status then
    return nil, "cannot reach " .. job.machine .. ": " .. line(type(dec) == "table" and dec.message or dec)
  end
  if status >= 200 and status < 300 then return dec end
  if status == 401 then return nil, job.machine .. " refused the token", 401, "unauthorized" end
  local why = type(dec) == "table" and dec.error or ("HTTP " .. status)
  return nil, job.machine .. ": " .. line(why, 600), status, type(dec) == "table" and dec.code or nil
end

local function tpath(job, rest) return "/threads/" .. esc(job.remote) .. (rest or "") end

-- An import or export runs there as an operation -> op | nil, why, code (only
-- when the operation itself failed). A few failed looks in a row are the
-- network, not the operation.
local function wait_op(job, path)
  local till, wait = now() + M.OP_WAIT_S, M.POLL_MIN_S
  while true do
    local b, why, status = call(job, "GET", path)
    if b and type(b.op) == "table" and b.op.state ~= "running" then
      if b.op.state == "done" then return b.op end
      return nil, job.machine .. ": " .. line(b.op.error or b.op.code or "failed", 600), b.op.code or "failed"
    end
    if not b and status then return nil, why end
    if now() > till then return nil, why or (job.machine .. " did not finish in " .. M.OP_WAIT_S .. " s") end
    sleep(wait)
    wait = math.min(wait * 1.5, M.POLL_MAX_S)
  end
end

-- ---- what is left there ------------------------------------------------------------

-- Written before the import is asked for (no thread id yet: the branch, which
-- is this child's alone, finds it) and again once the thread is known.
local function record(job)
  if not (bog.store and bog.store.kv_set) then return end
  local pid = sys.pid()
  pcall(bog.store.kv_set, M.PREFIX .. job.id, json.encode({ id = job.id, machine = job.machine, thread = job.remote,
    name = job.name, title = job.title, repo = job.repo, head = job.head, branch = job.branch, pid = pid,
    pid_started = require("threadstore").pid_started(pid) or nil, started = job.started }))
end
local function forget(job)
  if bog.store and bog.store.kv_del then pcall(bog.store.kv_del, M.PREFIX .. job.id) end
end

-- Is the process that followed this child still doing it? A pid alone would
-- not say: a serve in a container has the same one after every restart.
local function followed(rec)
  local TS = require("threadstore")
  local pid = math.tointeger(rec.pid)
  if M.jobs[rec.id] then return true end
  if not pid or pid == sys.pid() or not TS.pid_alive(pid) then return false end
  local token = TS.pid_started(pid)
  return not (token and rec.pid_started and token ~= rec.pid_started)
end

-- leftovers() -> records of children whose thread there was never removed and
-- whose follower is gone, oldest first
function M.leftovers()
  local out = {}
  local okl, rows = pcall(function() return bog.store.kv_list(M.PREFIX) end)
  for _, r in ipairs(okl and type(rows) == "table" and rows or {}) do
    local okj, rec = pcall(json.decode, r.value or "")
    if okj and type(rec) == "table" and type(rec.branch) == "string" and type(rec.machine) == "string"
      and not followed(rec) then out[#out + 1] = rec end
  end
  table.sort(out, function(a, b) return (tonumber(a.started) or 0) < (tonumber(b.started) or 0) end)
  return out
end

-- ---- 1. the thread there --------------------------------------------------------------

local function send_bundle(job, pack)
  local names = {}
  for name in pairs(pack.manifest.files) do names[#names + 1] = name end
  table.sort(names)
  table.insert(names, 1, "manifest.json")
  for _, name in ipairs(names) do
    local offset = 0
    repeat
      local data, eof = TM().pack_chunk(pack, name, offset)
      if not data then return nil, eof end
      local up, why = call(job, "POST", "/threads/import/upload", { sha256 = pack.sha256, file = name, offset = offset,
        data_base64 = require("b64").encode(data) }, 60000)
      if not up then return nil, why end
      if up.bytes ~= offset + #data then return nil, job.machine .. " kept a different number of bytes of " .. name end
      offset = offset + #data
    until eof
  end
  return true
end

-- open_there(job) -> true | nil, why. Sets job.remote.
local function open_there(job)
  local have
  while true do
    local pack, code, why = TM().pack({ cwd = job.repo, head = job.head, branch = job.branch, title = job.title,
      model = job.model, mode = job.mode, sandbox = job.sandbox, have = have })
    if not pack then return nil, tostring(why or code) end
    local ok, swhy = send_bundle(job, pack)
    TM().drop_bundle(pack)
    if not ok then return nil, swhy end
    if job.stopped then return nil, "stopped" end
    job.asked = true
    record(job)
    local b, iwhy, status = call(job, "POST", "/threads/import", { staged = true, sha256 = pack.sha256, repo = job.there,
      title = job.title, branch = job.branch })
    if status then forget(job) end -- refused: there is nothing there to come back for
    if not b then return nil, iwhy end
    local op, owhy, ocode = wait_op(job, "/threads/open/" .. esc(b.op.id))
    if op then
      local th = type(op.result) == "table" and op.result.thread or {}
      if type(th.id) ~= "string" then return nil, job.machine .. " made no thread" end
      job.remote = th.id
      record(job)
      -- it may not run at more than the parent's mode, whatever that serve's is
      local rank = require("perm").MODE_RANK
      local got = rank[th.effective_mode or ""]
      if not got or got > rank[job.mode] then
        return nil, job.machine .. " would run the child in mode " .. line(th.effective_mode, 40) .. ", above " .. job.mode
      end
      -- nor in a looser sandbox; a boggart from before this one does not say
      local jail, sb = require("jail"), th.effective_sandbox
      if job.sandbox and not jail.at_least(sb, job.sandbox) then
        return nil, job.machine .. (type(sb) == "table" and (" would run the child's commands in the sandbox "
          .. line(jail.text(sb), 80)) or " does not say which sandbox the child's commands would run in (update boggart there)")
          .. "; yours is " .. jail.text(job.sandbox)
      end
      if job.sandbox and sb.refused then
        return nil, job.machine .. " cannot run the child's commands in a sandbox: " .. line(sb.refused, 200)
      end
      return true
    end
    if ocode then forget(job) end
    -- the clone there is behind: start again from the commit it does have
    local at = ocode == "conflict" and tostring(owhy):match("its HEAD is (%x+)") or nil
    if have or not at then return nil, owhy end
    if not git1(job.repo, { "cat-file", "-e", at .. "^{commit}" }) then
      return nil, job.machine .. "'s clone " .. job.there .. " and this repository have moved apart: neither has the "
        .. "other's commits. Fetch origin in both"
    end
    have = at
  end
end

-- ---- 3. approvals ------------------------------------------------------------------------

-- A diff made on the other machine, checked before anything here draws it.
local function own_diff(d)
  if type(d) ~= "table" or type(d.hunk) ~= "table" then return nil end
  local hunk = {}
  for i, l in ipairs(d.hunk) do
    if i > 2000 then hunk[#hunk + 1] = { " ", "(cut here)" }; break end
    if type(l) ~= "table" or type(l[2]) ~= "string" or not (l[1] == "+" or l[1] == "-" or l[1] == " ") then return nil end
    hunk[#hunk + 1] = { l[1], clean(l[2]) }
  end
  local function n(v) return math.max(0, math.tointeger(tonumber(v)) or 0) end
  return { added = n(d.added), removed = n(d.removed), start_line = math.max(1, n(d.start_line)), hunk = hunk }
end

-- Ask here -> yes, reason. The parent's approver when it has one, else an
-- approval provider, else the headless policy: the order invoke.call uses.
local function ask_here(job, input, why)
  local perm = require("perm")
  if job.approver then
    local ok, yes, reason = pcall(job.approver, M.ASK, input, why)
    return ok and yes == true, ok and reason or nil
  end
  local yes, reason = perm.ask_providers(M.ASK, input, why)
  if yes ~= perm.NO_PROVIDER then return yes == true, reason end
  return perm.headless_decision(M.ASK) == "allow", "nobody here could answer"
end

-- request(input) -> the fields an approval card shows for a call on another
-- machine (perm.request). `keep`: what "always" or "block" does to it: the rule
-- is kept there, on the child's own thread, never here.
function M.request(input)
  return { diff = input.diff, keep = function(d) input.grant = d; return true end }
end

local function start_ask(job, ask)
  local rid = tostring(ask.request_id)
  local a = { input = { machine = job.machine, tool = line(ask.tool, 80), summary = clean(ask.summary):sub(1, 4000),
    child = job.id, request = rid, diff = own_diff(ask.diff) } }
  job.asks[rid] = a
  -- an actor of its own, so that the follower keeps looking while a person
  -- thinks; it is the follower's child, so a stop takes both
  a.actor = "machine:ask:" .. job.id .. ":" .. rid
  local co = coroutine.create(function()
    local yes, reason = ask_here(job, a.input, not isnull(ask.why) and line(ask.why, 600) or nil)
    require("threadkids").by_agent[a.actor] = nil
    if a.gone then return end
    a.answered = true
    local d = a.input.grant or (yes and "approve" or "deny")
    local ok, err, status = call(job, "POST", tpath(job, "/approvals/" .. esc(rid)), { decision = d })
    if not ok and status ~= 409 then log("agent " .. job.id .. ": the answer did not arrive: " .. tostring(err)) end
    if not yes then job.refused = (job.refused or 0) + 1; job.refusal = reason end
  end)
  -- the ask is listed under the child's own name and thread (BMUX-206)
  require("threadkids").by_agent[a.actor] = job.kid
  bog.sched.add(a.actor, co)
end

local function sync_asks(job, waiting)
  if not waiting and next(job.asks) == nil then return end
  local b = call(job, "GET", tpath(job, "/approvals"))
  if not b then return end
  local there = {}
  for _, ask in ipairs(type(b.approvals) == "table" and b.approvals or {}) do
    if type(ask) == "table" and ask.request_id ~= nil then
      there[tostring(ask.request_id)] = true
      if not job.asks[tostring(ask.request_id)] then start_ask(job, ask) end
    end
  end
  -- answered on that machine, or its deadline passed: nobody needs to answer here
  for rid, a in pairs(job.asks) do
    if not there[rid] and not a.answered and not a.gone then
      a.gone = true
      local perm = require("perm")
      for _, rec in pairs(perm.pending) do
        if rec.input == a.input and rec.decision == nil then perm.expire(rec, "answered on " .. job.machine) end
      end
    end
  end
end

-- A question has nobody to answer it: the task came from an agent.
local function answer_questions(job)
  local b = call(job, "GET", tpath(job, "/questions"))
  for _, qn in ipairs(b and type(b.questions) == "table" and b.questions or {}) do
    local id = type(qn) == "table" and qn.id
    if id and not call(job, "POST", tpath(job, "/questions/" .. esc(id)), { text = "Nobody is here to answer: another "
        .. "agent gave you this task. Decide yourself, and say in your answer what you assumed." }) then
      call(job, "POST", tpath(job, "/questions/" .. esc(id)), { cancel = true })
    end
  end
end

-- ---- 2. the turn ----------------------------------------------------------------------------

local ENDED = { done = true, failed = true, cancelled = true, interrupted = true }
local function ended_turn(th, id)
  for _, t in ipairs(type(th.recent_turns) == "table" and th.recent_turns or {}) do
    if type(t) == "table" and tostring(t.id) == tostring(id) and ENDED[t.state] then return t end
  end
end

-- follow(job) -> "done" | "failed" | "cancelled" | "interrupted" | "lost", why
local function follow(job)
  local wait, lost, idle, cancelled = M.POLL_MIN_S, nil, 0, nil
  while true do
    if job.deadline and not cancelled and now() > job.deadline then
      cancelled = now()
      call(job, "POST", tpath(job, "/cancel"), {})
    end
    local b, why, status = call(job, "GET", tpath(job))
    if b then
      lost = nil
      local th = type(b.thread) == "table" and b.thread or {}
      local t = ended_turn(th, job.turn)
      if t then
        if cancelled then return "failed", "stopped: it passed its deadline of " .. job.deadline_s .. " s" end
        return t.state, not isnull(t.error) and line(t.error, 600) or nil
      end
      -- no turn and no record of one: that serve was restarted
      idle = isnull(th.active_turn) and idle + 1 or 0
      if idle >= 5 then return "interrupted", job.machine .. " has no record of how the turn ended" end
      sync_asks(job, (tonumber(th.pending_approvals) or 0) > 0)
      if (tonumber(th.pending_questions) or 0) > 0 then answer_questions(job) end
      local mark = tostring(th.last_activity) .. ":" .. tostring(th.pending_approvals)
      if mark ~= job.mark then job.mark = mark; wait = M.POLL_MIN_S; bog.sched.progress(job.id) end
    else
      if status == 404 then return "lost", "its thread is gone from " .. job.machine end
      if status == 401 then return "lost", why end
      lost = lost or now()
      if now() - lost > M.LOST_S then
        return "lost", "no answer from " .. job.machine .. " for " .. M.LOST_S .. " s"
      end
    end
    if cancelled and now() - cancelled > M.STOP_WAIT_S then
      return "lost", "it passed its deadline of " .. job.deadline_s .. " s and did not stop"
    end
    sleep(wait)
    wait = math.min(wait * 1.3, M.POLL_MAX_S)
  end
end

-- ---- 4. the work ----------------------------------------------------------------------------

local function answer_text(msgs)
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if type(m) == "table" and m.role == "assistant" then
      if type(m.content) == "string" then return clean(m.content) end
      local parts = {}
      for _, p in ipairs(type(m.content) == "table" and m.content or {}) do
        if type(p) == "table" and p.type == "text" and type(p.text) == "string" then parts[#parts + 1] = p.text end
      end
      if #parts > 0 then return clean(table.concat(parts)) end
    end
  end
  return nil
end

-- collect(job) -> { commits, branch?, stat?, text? } | nil, why. The finished
-- work there becomes a branch here; then the thread there is removed.
local function collect(job)
  local b, why = call(job, "POST", tpath(job, "/move"), {})
  if not b then return nil, why end
  local op, owhy = wait_op(job, tpath(job, "/ops/" .. esc(b.op.id)))
  if not op then return nil, owhy end
  local ex = type(op.result) == "table" and op.result or {}
  local files = type(ex.manifest) == "table" and type(ex.manifest.files) == "table" and ex.manifest.files or {}
  local names = { "manifest.json" }
  for name in pairs(files) do names[#names + 1] = tostring(name) end
  local r, code
  local okc, cwhy = pcall(function()
    for _, name in ipairs(names) do
      local offset, eof = 0, false
      repeat
        local ch, chwhy = call(job, "GET", tpath(job, "/move/bundle?sha256=" .. esc(ex.sha256) .. "&file=" .. esc(name)
          .. "&offset=" .. offset), nil, 60000)
        if not ch then error({ why = chwhy }) end
        local n, _, swhy = TM().stage_chunk(ex.sha256, name, offset, require("b64").decode(ch.data_base64 or ""))
        if not n then error({ why = swhy }) end
        eof = ch.eof == true
        if n <= offset and not eof then error({ why = job.machine .. " sent nothing of " .. name }) end
        offset = n
      until eof
    end
    r, code, why = TM().take_branch({ sha256 = ex.sha256, repo = job.repo, branch = job.branch, head = job.head,
      agent_id = job.id, message = job.title .. "\n\nWork of a child agent (agent " .. job.id .. ")." })
  end)
  pcall(TM().drop_staged, ex.sha256)
  if not okc then return nil, tostring(type(cwhy) == "table" and cwhy.why or cwhy) end
  if not r then return nil, tostring(why or code) end
  r.text = answer_text(r.messages)
  -- what the child spent, before its thread goes
  local u = call(job, "GET", "/usage?range=30d")
  for _, t in ipairs(u and type(u.by_thread) == "table" and u.by_thread or {}) do
    if t.thread_id == job.remote then
      r.usage = { input = tonumber(t.input_tokens), output = tonumber(t.output_tokens), cost_usd = tonumber(t.estimated_cost_usd) }
    end
  end
  local gone, gwhy = call(job, "DELETE", tpath(job, "?discard=1&force=1&delete_branch=1"))
  if gone then forget(job)
  else log("agent " .. job.id .. ": thread " .. job.remote .. " stays on " .. job.machine .. ": " .. tostring(gwhy)) end
  return r
end

-- The child's own row (threadkids): where it ran and what came of it.
local function note_kid(job, r)
  if not job.kid then return end
  local TS = require("threadstore")
  local row = TS.get(job.kid.thread_id)
  if not row then return end
  local meta = type(row.meta) == "table" and row.meta or {}
  meta.child = meta.child or {}
  local c = meta.child
  c.machine = job.machine
  if r then c.branch, c.commits, c.diff_stat, c.commit = r.branch, r.commits, r.stat, r.branch and r.head or nil end
  pcall(TS.set, row.id, { meta = meta })
end

local function finish(job, ok, text, r, outcome)
  if job.ended then return end
  job.ended = true
  M.jobs[job.id] = nil
  note_kid(job, r)
  local usage = r and r.usage or nil
  if usage and usage.cost_usd and job.parent_session then
    -- in the parent's /cost, under the child's name
    local limits = require("limits")
    local sess = {}
    limits.adopt(sess, job.parent_session, job.id, job.name)
    limits.charge(sess, usage.cost_usd)
  end
  if r and #r.messages > 0 then
    pcall(bog.store.thread_save, job.id, { messages = r.messages, status = ok and "done" or "error" })
  end
  if job.kid then
    pcall(require("threadkids").finished, job.id, outcome or (ok and "ok" or "failed"), not ok and text or nil,
      { usage = usage })
  end
  local where = "[ran on " .. job.machine
    .. (r and (r.branch and ("; its changes are on branch " .. r.branch .. " here:" .. tostring(r.stat)) or "; it changed no files") or "")
    .. "]"
  job.report(ok, where .. "\n" .. text, { thread = job.kid and job.kid.thread_id or nil, branch = r and r.branch or nil,
    diff_stat = r and r.stat or nil, machine = job.machine, usage = usage })
end

local function run(job)
  local ok, why = open_there(job)
  local state
  if ok then
    local b
    b, why = call(job, "POST", tpath(job, "/prompt"), { text = job.task, approvals = "park" })
    ok = b ~= nil
    if b then
      job.turn = b.turn and b.turn.id or b.id
      state, why = follow(job)
      ok = state == "done"
    end
  end
  if not job.remote then return finish(job, false, "The child did not start: " .. tostring(why)) end
  local kept = "Its thread " .. job.remote .. " is still on " .. job.machine
    .. "; `boggart connect machines recover` fetches it."
  if state == "lost" then return finish(job, false, "Lost the child: " .. tostring(why) .. ". " .. kept) end
  local r, cwhy = collect(job)
  if not r then
    return finish(job, false, (ok and "The child finished, but its work" or ("The child failed (" .. tostring(why)
      .. "), and what it had done")) .. " could not be brought back: " .. tostring(cwhy) .. ". " .. kept)
  end
  local text = r.text or "(no answer)"
  if (job.refused or 0) > 0 then
    text = text .. "\n(" .. job.refused .. " of its calls were refused here" .. (job.refusal and ": " .. line(job.refusal) or "") .. ")"
  end
  if not ok then text = "The child ended " .. (state or "before it started") .. (why and (": " .. why) or "") .. "\n" .. text end
  finish(job, ok, text, r)
end

-- ---- stopping --------------------------------------------------------------------------------

-- find_there(job): the child's thread by its branch, for a child whose import
-- was asked for and whose answer never came. An import still running is given
-- time to finish. -> true | nil, why
local function find_there(job)
  local till = now() + M.STOP_WAIT_S
  while true do
    local b, why = call(job, "GET", "/threads?view=all")
    for _, th in ipairs(b and type(b.threads) == "table" and b.threads or {}) do
      if type(th) == "table" and th.branch == job.branch and type(th.id) == "string" then
        job.remote = th.id
        record(job)
        return true
      end
    end
    if now() > till then
      if not b then return nil, why end
      forget(job)
      return nil, "it never started on " .. job.machine
    end
    sleep(M.POLL_MAX_S)
  end
end

-- tidy(job): after a stop. Waits for the turn there to end, then fetches what
-- it had done and removes its thread. -> collect's result | nil, why
local function tidy(job)
  if not job.remote then
    if not job.asked then return nil, "not started" end
    local ok, why = find_there(job)
    if not ok then return nil, why end
  end
  local till = now() + M.STOP_WAIT_S
  while true do
    local b, why, status = call(job, "GET", tpath(job))
    if status == 404 then forget(job); return nil, "its thread is gone from " .. job.machine end
    if b and isnull(b.thread and b.thread.active_turn) then break end
    if b then call(job, "POST", tpath(job, "/cancel"), {}) end
    if now() > till then return nil, why or "its turn did not stop" end
    sleep(M.POLL_MAX_S / 2)
  end
  return collect(job)
end

-- The actor that followed the child is being dropped and is never resumed, so
-- nothing here may wait: the cancel goes out as a plain request, and the rest
-- is done by an actor that belongs to nobody.
local function stop(job)
  if job.ended then return end
  job.stopped, job.ended = true, true
  M.jobs[job.id] = nil
  if job.remote then
    M.cancels = M.cancels + 1
    local done = false
    local function over() if not done then done = true; M.cancels = M.cancels - 1 end end
    local okr = pcall(require("terminal.transport").request, { socket = job.conn.socket, tcp = job.conn.tcp,
      token = job.conn.token, method = "POST", path = tpath(job, "/cancel"), body = "{}", timeout_ms = 5000 }, over)
    if not okr then over() end
  end
  note_kid(job)
  pcall(bog.store.thread_set_status, job.id, "killed")
  if job.kid then pcall(require("threadkids").finished, job.id, "cancelled", "stopped with the work that asked for it") end
  local a = bog.sched.add("machine:tidy:" .. job.id, coroutine.create(function()
    local r, why = require("ship").offloop(tidy, job)
    if r then note_kid(job, r)
    elseif job.remote then log("agent " .. job.id .. ": " .. tostring(why) .. "; thread " .. job.remote .. " stays on " .. job.machine) end
  end), { background = true })
  a.parent = nil
end

local hooked
local function hook()
  if hooked then return end
  hooked = true
  bog.sched.on_kill(function(id)
    local kids = require("threadkids")
    if type(id) == "string" and id:sub(1, 12) == "machine:ask:" then kids.by_agent[id] = nil; return end
    local job = M.jobs[id]
    if job then stop(job) end
  end)
end

-- flush(ms): let cancels already on their way leave, for a process about to
-- exit. Not for use inside a loop callback.
function M.flush(ms)
  if M.cancels <= 0 then return end
  local till = now() + (ms or 3000) / 1000
  local tick = uv.new_timer()
  tick:start(50, 50, function() end)
  while M.cancels > 0 and now() < till do uv.run("once") end
  tick:stop(); tick:close()
end

-- ---- the placer ---------------------------------------------------------------------------------

local TAKES = { task = true, name = true, model = true, deadline_s = true, timeout_s = true, worktree = true,
  sandbox = true }

-- The repository of the checkout at dir -> main checkout, origin url | nil
local function repo_of(dir)
  local common = git1(dir, { "rev-parse", "--git-common-dir" })
  if not common then return nil end
  if common:sub(1, 1) ~= "/" then common = dir .. "/" .. common end
  common = uv.fs_realpath(common) or common
  return (common:gsub("/%.git$", "")), git1(dir, { "config", "--get", "remote.origin.url" })
end

local function slug(s)
  s = tostring(s or ""):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):sub(1, 30):gsub("%-+$", "")
  return s ~= "" and s or "child"
end

function M.accepts(placement) return type(placement) == "table" and placement.machine ~= nil end

-- spawn(ctx) (tools_swarm.add_placer) -> extra fields of the answer | nil, why
function M.spawn(ctx)
  local list = M.load()
  local name = ctx.placement.machine
  local m = type(name) == "string" and list[name] or nil
  if not m then
    return nil, "no machine " .. line(name, 60) .. " is set up (there is: " .. table.concat(names_of(list), ", ") .. ")"
  end
  if type(ctx.task) ~= "string" or not ctx.task:find("%S") then return nil, "a child needs a task" end
  for k, v in pairs(ctx.args) do
    if not TAKES[k] and v ~= nil then
      return nil, "`" .. line(k, 40) .. "` cannot be kept on another machine; leave it out, or run the child here"
    end
  end
  local invoke = require("invoke")
  local context = invoke.current()
  local lim = invoke.elsewhere(context)
  local live = bog.thread and bog.thread.live_recs and bog.thread.live_recs[ctx.parent_id]
  local session = live and live.session or (bog.active_session and bog.active_session()) or nil
  -- a dollar budget set on this agent or on one above it
  local node = session and session.spend or nil
  if session and session.budget_usd then lim.held = lim.held or "a budget" end
  while node do
    if node.budget then lim.held = lim.held or "a budget" end
    node = node.parent
  end
  if lim.held then
    return nil, "you are held to " .. lim.held .. ", which another machine would not enforce; run the child here"
  end
  -- the sandbox this work runs in, the serve's own included, goes with the child
  local jail = require("jail")
  if ctx.args.sandbox ~= nil and not jail.MODES[ctx.args.sandbox] then
    return nil, "unknown sandbox " .. line(ctx.args.sandbox, 40) .. " (off, workspace-write or read-only)"
  end
  local sb, sbwhy = jail.settings()
  if not sb then return nil, sbwhy end
  sb = jail.held(sb, ctx.args.sandbox, "agent")
  local busy = 0
  for _, j in pairs(M.jobs) do if j.machine == m.name then busy = busy + 1 end end
  if busy >= m.max then
    return nil, string.format("%s already runs %d of your children (its limit); await one first, or use another machine", m.name, busy)
  end
  local dir = require("tools").bash_dir() or uv.cwd()
  local repo, origin = repo_of(dir)
  if not repo then return nil, "a child on another machine needs a git repository, and " .. dir .. " is not in one" end
  local there = m.repos[repo] or (origin and m.repos[origin])
  if not there then
    return nil, "config.json does not say where " .. repo .. " is on " .. m.name .. " (machines." .. m.name .. ".repos)"
  end
  local head = ctx.base or git1(dir, { "rev-parse", "--verify", "-q", "HEAD" })
  if not head then return nil, "the repository has no commit yet" end
  local conn, cwhy = M.open(m)
  if not conn then return nil, cwhy end

  local title = line(type(ctx.args.name) == "string" and ctx.args.name ~= "" and ctx.args.name or ctx.task:match("[^\n]+"), 60)
  local job = { id = ctx.id, machine = m.name, conn = conn, there = there, repo = repo, head = head,
    name = type(ctx.args.name) == "string" and line(ctx.args.name, 60) or m.name, title = title, task = ctx.task,
    branch = string.format("boggart/%s-%s-%04x", slug(title), ctx.id, math.random(0, 0xffff)),
    model = ctx.args.model or m.model, mode = lim.mode,
    sandbox = sb.mode ~= "off" and { mode = sb.mode, network = sb.network } or nil, approver = invoke.approver(context), report = ctx.report,
    parent_session = session, asks = {}, started = os.time() }
  local limits = require("limits")
  local at = limits.deadline_for(ctx.args.deadline_s or ctx.args.timeout_s, session)
  if at then
    job.deadline_s = math.max(1, math.floor((at - limits.now_ms()) / 1000 + 0.5))
    job.deadline = now() + job.deadline_s
  end
  local kids = require("threadkids")
  job.kid = kids.prepare({ parent_id = ctx.parent_id, parent_thread = ctx.parent_thread, name = ctx.args.name or m.name, task = ctx.task, model = job.model,
    sandbox = ctx.args.sandbox })
  if job.kid then kids.started(job.kid, { id = ctx.id }) end
  note_kid(job)
  M.jobs[job.id] = job
  hook()
  bog.sched.add(job.id, coroutine.create(function()
    local okr, err = pcall(require("ship").offloop, run, job)
    if not okr then
      log("agent " .. job.id .. ": " .. tostring(err))
      finish(job, false, "The child failed here: " .. line(err, 600))
    end
  end))
  local dirty = git1(dir, { "status", "--porcelain", "--untracked-files=normal" })
  return { machine = m.name, thread = job.kid and job.kid.thread_id or nil, branch = job.branch, starts_from = head:sub(1, 12),
    sandbox = job.sandbox and job.sandbox.mode or nil,
    note = dirty ~= nil and dirty ~= "" and "it starts from your last commit; your uncommitted changes are not sent" or nil }
end

-- install(): the placer exists only while a machine is set up, so that with
-- none the spawn tool is as it always was.
function M.install()
  local list, bad = M.load()
  for _, why in ipairs(bad) do log("config.json machines: " .. why) end
  local swarm_api = rawget(_G, "swarm")
  if not (swarm_api and swarm_api.add_placer) then return false end
  if next(list) == nil then swarm_api.remove_placer("machine"); return false end
  swarm_api.add_placer("machine", { accepts = M.accepts, spawn = M.spawn,
    description = "{\"machine\": NAME} runs the child on another of the user's computers: " .. table.concat(names_of(list), ", ")
      .. ". It works in its own checkout of this repository, from your last commit, and its changes come back as a branch here" })
  return true
end

-- ---- boggart connect machines ----------------------------------------------------------------------

-- status() -> { {name, where, state, version?, threads?, why?}, ... }, bad entries
function M.status()
  local list, bad = M.load()
  local out = {}
  for _, name in ipairs(names_of(list)) do
    local m = list[name]
    local row = { name = name, where = m.socket or m.url, state = "unreachable", repos = m.repos }
    local conn, why = M.open(m)
    if conn then
      local b, cwhy = call({ conn = conn, machine = name }, "GET", "/health", nil, 5000)
      if b then row.state, row.version = "up", not isnull(b.version) and line(b.version, 60) or nil else why = cwhy end
    end
    row.why = why
    out[#out + 1] = row
  end
  return out, bad
end

-- recover() -> { {id, machine, thread, branch?, stat?, why?}, ... }: fetch what
-- children left behind on machines when this side went away
function M.recover()
  local list = M.load()
  local out = {}
  for _, rec in ipairs(M.leftovers()) do
    local row = { id = rec.id, machine = rec.machine, thread = rec.thread, name = rec.name }
    local m = list[rec.machine]
    local conn, why
    if m then conn, why = M.open(m) else why = "no machine " .. line(rec.machine, 60) .. " is set up" end
    if conn then
      local job = { id = rec.id, machine = m.name, conn = conn, remote = rec.thread, repo = rec.repo, head = rec.head,
        branch = rec.branch, title = line(rec.title, 60), name = rec.name, started = rec.started }
      local r, twhy = require("ship").offloop(tidy, job)
      if r then row.branch, row.stat, row.text = r.branch, r.stat, r.text else why = twhy end
    end
    row.why = why
    out[#out + 1] = row
  end
  return out
end

return M
