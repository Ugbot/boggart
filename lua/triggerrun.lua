-- triggerrun.lua -- a trigger that starts `boggart review` or `boggart build`
-- when GitHub sends a signed webhook, on the running serve.
--
-- A trigger's `run` is a prompt (lua/triggers.lua) or this table:
--
--   { command = "review",               -- or "build"
--     repo    = "/abs/clone",           -- where the command runs
--     github  = "owner/name",           -- the only repository it answers to
--     args    = { "--swarm" },          -- the command's own options
--     label   = "boggart-build",        -- build: the label that starts one
--     forks   = false,                  -- review: pull requests from forks too
--     timeout_s = 1800 }
--
-- bound to {on = "hook:github.pull_request"} (review) or
-- {on = "hook:github.issues"} (build). With no such trigger nothing here runs.
--
-- What a delivery can decide is which pull request or issue, by number, and
-- nothing else: the command, its options and its directory are the trigger's.
-- It must carry a valid signature and name the trigger's repository.
--
-- Permissions: a trigger is not a grant. The command is admitted as the `bash`
-- call an agent would make for it, in the serve's present mode, under the
-- operator's rules and tool table and the authority the trigger was made
-- with. Chat mode refuses it; a rule or autonomous mode lets it start
-- unattended; otherwise it waits in the approval inbox, and is refused when
-- nobody answers in time or BOGGART_HEADLESS_POLICY says deny. What a build's
-- agent may do inside is lua/runjob.lua's fixed base, as from a terminal.
--
-- Bounds: MAX_RUNNING commands at once, QUEUE_MAX waiting, one per pull
-- request or issue, a time limit each, the last RUNS_MAX kept (kv
-- "trigger_runs"). A delivery whose review or build is queued, running or
-- done starts no other; one that failed is started again by GitHub's
-- "Redeliver". A run cut off by a stopping serve is "interrupted", and is not
-- taken up again by itself.
local json = require("json")
local M = {}

M.KV_KEY = "trigger_runs"
M.MAX_RUNNING = 2
M.QUEUE_MAX = 16
M.RUNS_MAX = 50
M.TIMEOUT_S = { review = 1800, build = 7200 }
M.TIMEOUT_MAX_S = 6 * 3600
M.GRACE_S = 10                 -- between TERM and KILL once the time is up
M.ASK_S = 600                  -- how long a start waits for a person
M.TAIL = 2000                  -- bytes of the command's output kept
M.LABEL = "boggart-build"
M.EVENT = { review = "hook:github.pull_request", build = "hook:github.issues" }
local ACTIONS = { opened = true, reopened = true, synchronize = true, ready_for_review = true }
local FIELDS = { command = true, repo = true, github = true, args = true, label = true,
                 forks = true, timeout_s = true }
-- the serve's own secrets: a build runs code written for somebody's issue
local WITHHELD = { "BOGGART_HOOK_SECRET", "BOGGART_HOOK_SECRET_FILE", "BOGGART_SERVE_TOKEN",
                   "BOGGART_SERVE_TOKEN_FILE", "BOGGART_SERVE_PRINT_TOKEN", "BOGGART_HEADLESS_POLICY" }

local runs                     -- oldest first; nil until read from the store
local live = {}                -- run id -> { spec, env, handle, stop }
local LIVE = { queued = true, asking = true, running = true }

local function parser(command) return require(command == "review" and "prreview" or "build") end
local function quote(s)
  if s:find("^[%w_%-%./:=@,+]+$") then return s end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- ---- what a trigger may say --------------------------------------------------
-- check(run, when) -> a clean copy | nil, why
function M.check(run, when)
  if type(run) ~= "table" then return nil, "`run` must be a prompt or a command table" end
  for k in pairs(run) do
    if not FIELDS[k] then return nil, "run." .. tostring(k) .. " is not a field of a command trigger" end
  end
  local command = run.command
  if command ~= "review" and command ~= "build" then return nil, "run.command must be review or build" end
  if type(when) ~= "table" or when.on ~= M.EVENT[command] then
    return nil, "a " .. command .. " trigger is bound with when = {on=\"" .. M.EVENT[command] .. "\"}"
  end
  if type(run.repo) ~= "string" or run.repo:sub(1, 1) ~= "/" or run.repo:find("%c") then
    return nil, "run.repo must be the absolute path of a clone"
  end
  if type(run.github) ~= "string" or #run.github > 200 or not run.github:find("^[%w_%-%.]+/[%w_%-%.]+$") then
    return nil, "run.github must be the repository's owner/name"
  end
  local args = {}
  if run.args ~= nil then
    if type(run.args) ~= "table" or #run.args > 32 then return nil, "run.args must be a list of at most 32 strings" end
    for i, a in ipairs(run.args) do
      if type(a) ~= "string" or a == "" or #a > 1000 or a:find("%c") then
        return nil, "run.args[" .. i .. "] must be one line of at most 1000 bytes"
      end
      args[i] = a
    end
  end
  -- the command's own parser reads them, so a wrong option is refused now and
  -- not at the first delivery; the number stays the delivery's to give
  local o, why = parser(command).parse({ "1", table.unpack(args) })
  if not o then return nil, "run.args: " .. tostring(why) end
  if o.help or tostring(o.pr or o.issue) ~= "1" then return nil, "run.args takes options only" end
  if command == "build" and not o.verify then
    return nil, "a build trigger needs --verify CMD in run.args: nothing is pushed that was not tested"
  end
  local out = { command = command, repo = run.repo, github = run.github, args = args }
  if #args == 0 then out.args = nil end
  if run.label ~= nil then
    if command ~= "build" or type(run.label) ~= "string" or run.label == "" or #run.label > 100 then
      return nil, "run.label is the name of the label that starts a build"
    end
    out.label = run.label
  end
  if run.forks ~= nil then
    if command ~= "review" or type(run.forks) ~= "boolean" then return nil, "run.forks is true or false, for a review" end
    out.forks = run.forks
  end
  if run.timeout_s ~= nil then
    local s = math.tointeger(run.timeout_s)
    if not s or s < 60 or s > M.TIMEOUT_MAX_S then
      return nil, "run.timeout_s must be 60 to " .. M.TIMEOUT_MAX_S .. " seconds"
    end
    out.timeout_s = s
  end
  return out
end

-- The command as a person would type it: what the ask shows and what a rule
-- for bash matches. The number comes first, so options a rule names are last.
function M.command_line(spec, number)
  local words = { "boggart", spec.command, tostring(number) }
  for _, a in ipairs(spec.args or {}) do words[#words + 1] = quote(a) end
  return table.concat(words, " ")
end

function M.describe(spec)
  return M.command_line(spec, "<n>") .. " for " .. spec.github
end

-- ---- what a delivery asks for --------------------------------------------------
local function tbl(v) return type(v) == "table" and v or {} end
local function number_of(v)
  local n = type(v) == "number" and math.tointeger(v)
  return n and n > 0 and n < 2 ^ 31 and n or nil
end

-- match(spec, data) -> { number, subject, key } | nil, why it starts nothing.
-- data is hook:github.<event>'s payload (lua/control.lua). Everything the key
-- is made of is under the signature; the delivery id is a header and is not.
function M.match(spec, data)
  if type(data) ~= "table" or data.verified ~= true then
    return nil, "it starts from a signed GitHub delivery"
  end
  if "hook:github." .. tostring(data.event) ~= M.EVENT[spec.command] then return nil, "another event" end
  local function same(name) return type(name) == "string" and name:lower() == spec.github:lower() end
  if not same(data.repository) then return nil, "a delivery for another repository" end
  local body = tbl(data.body)
  if spec.command == "review" then
    local pr = tbl(body.pull_request)
    local n, head = number_of(pr.number), tbl(pr.head)
    if not ACTIONS[data.action] then return nil, "nothing to review in this action" end
    if not n or type(head.sha) ~= "string" or not head.sha:find("^%x+$") or #head.sha > 64 then
      return nil, "the delivery names no pull request"
    end
    if pr.state ~= "open" then return nil, "#" .. n .. " is not open" end
    if pr.draft == true then return nil, "#" .. n .. " is a draft" end
    if not spec.forks and not same(tbl(head.repo).full_name) then
      return nil, "#" .. n .. " is from a fork (run.forks = true reviews those)"
    end
    local subject = "review:" .. spec.github:lower() .. "#" .. n
    return { number = n, subject = subject, key = subject .. "@" .. head.sha:lower() }
  end
  local issue = tbl(body.issue)
  local n = number_of(issue.number)
  if data.action ~= "labeled" or tbl(body.label).name ~= (spec.label or M.LABEL) then
    return nil, "not the label " .. (spec.label or M.LABEL)
  end
  if not n or type(issue.pull_request) == "table" then return nil, "the delivery names no issue" end
  if issue.state ~= "open" then return nil, "#" .. n .. " is not open" end
  local at = type(issue.updated_at) == "string" and issue.updated_at:match("^[%d%-T:Z]+$") or ""
  local subject = "build:" .. spec.github:lower() .. "#" .. n
  return { number = n, subject = subject, key = subject .. "@" .. at:sub(1, 40) }
end

-- ---- the record ------------------------------------------------------------------
local function save()
  while #runs > M.RUNS_MAX do
    -- the oldest that is over; what is live is bounded by the queue
    local at
    for i, r in ipairs(runs) do if not LIVE[r.state] then at = i; break end end
    if not at then break end
    table.remove(runs, at)
  end
  if bog and bog.db then pcall(function() bog.store.kv_set(M.KV_KEY, json.encode(runs)) end) end
end

local function load()
  if runs then return runs end
  runs = {}
  local okr, raw = pcall(function() return bog.db and bog.store.kv_get(M.KV_KEY) end)
  local okj, list = pcall(json.decode, okr and type(raw) == "string" and raw or "[]")
  for _, r in ipairs(okj and type(list) == "table" and list or {}) do
    if type(r) == "table" and type(r.id) == "string" and type(r.state) == "string" then
      -- the process that had it is gone, and its command with it
      if LIVE[r.state] then r.state, r.why, r.ended = "interrupted", "the serve stopped", os.time() end
      runs[#runs + 1] = r
    end
  end
  return runs
end

-- forget what was read, for a test that opens another store
function M.reset() runs, live, M.stopping = nil, {}, nil end

local function view(r)
  return { id = r.id, command = r.command, number = r.number, state = r.state, why = r.why, exit = r.exit,
           created = r.created, started = r.started, ended = r.ended, output = r.output }
end

-- list(name) -> the trigger's last runs, newest first
function M.list(name)
  local out = {}
  load()
  for i = #runs, 1, -1 do
    if runs[i].trigger == name and #out < 10 then out[#out + 1] = view(runs[i]) end
  end
  return out
end

local function trigger_of(r)
  local T = package.loaded.triggers
  return T and T.list[r.trigger] or nil
end

local pump
local function finish(r, state, why)
  r.state, r.why, r.ended = state, why, os.time()
  live[r.id] = nil
  save()
  local t = trigger_of(r)
  if t and state ~= "superseded" then t.last_error = state ~= "done" and (state .. ": " .. tostring(why)) or nil end
  bog.events.emit("trigger:done", { name = r.trigger, run = r.id, command = r.command, number = r.number,
    ok = state == "done", state = state, why = why, exit = r.exit })
  pump()
end

-- ---- running one -----------------------------------------------------------------
local function clean(s)
  s = tostring(s or ""):gsub("\27%[[%d;?]*[%a]", ""):gsub("[%z\1-\8\11-\31\127]", "")
  s = require("threadpr").redact(s):gsub("%s+$", "")
  if #s <= M.TAIL then return s end
  s = s:sub(-M.TAIL)
  return "[...]\n" .. (s:gsub("^[\128-\191]+", ""))
end

local function child_env()
  local env = {}
  for k, v in pairs(require("uv").os_environ()) do env[k] = v end
  for _, k in ipairs(WITHHELD) do env[k] = nil end
  env.BOGGART_HOME = bog.userdir
  return env
end

-- the child, once the call is admitted -> what the invocation log keeps
local function execute(r, L)
  local spec = L.spec
  if L.stop then return "stopped before it started" end
  if sys.stat(spec.repo) ~= "dir" then
    r.exit, L.why = 127, "no such directory: " .. spec.repo
    return L.why
  end
  local argv = { require("uv").exepath(), spec.command, tostring(r.number) }
  for _, a in ipairs(spec.args or {}) do argv[#argv + 1] = a end
  local limit = spec.timeout_s or M.TIMEOUT_S[spec.command]
  local res = require("proc").run({ argv = argv, cwd = spec.repo, env = child_env(), timeout_s = limit,
    grace_s = M.GRACE_S, on_start = function(h) L.handle = h end })
  L.handle = nil
  r.exit, r.output = res.code, clean(res.out)
  if res.timed_out then L.why = "timed out after " .. limit .. " s"
  elseif res.code ~= 0 then L.why = "exit " .. tostring(res.code) end
  return "[exit=" .. tostring(res.code) .. "] " .. r.output
end

local function work(r, L)
  local perm, proc = require("perm"), require("proc")
  local st = perm.thread_state(perm.state().mode, { workspace = L.spec.repo })
  local hooks = { owns_mode = true, follow = function() st.mode = perm.state().mode; return st end }
  local policy = perm.headless_policy()
  if policy == nil or policy == "inbox" then
    local wait = tonumber(os.getenv("BOGGART_SERVE_PARK_TIMEOUT") or "") or M.ASK_S
    hooks.before_track = function(rec)
      rec.serve_job, rec.deadline = "trigger:" .. r.id, os.time() + math.ceil(wait)
      rec.why = "trigger " .. r.trigger .. ": a signed GitHub delivery for " .. L.spec.github .. " #" .. r.number
      -- "always" would be a grant for every command; "block" turns this off
      rec.keep = function(d)
        if d == "block" then return require("triggers").enable(r.trigger, false) end
        return nil, "allowed this once; a rule for bash allows it every time (docs/control-surfaces.md)"
      end
    end
    hooks.on_ask = function(rec)
      r.state = "asking"; save()
      local t0 = perm.clock()
      while rec.decision == nil do
        if L.stop then rec.decision, rec.reason = "reject", "stopped"
        elseif perm.clock() - t0 >= wait then perm.expire(rec, "timeout")
        else proc.sleep(0.1) end
      end
      r.state = "running"; save()
    end
  end
  local ran = false
  local call = perm.wrap_run(function() ran = true; return execute(r, L) end, st, hooks)
  local said = require("trigger_authority").execute(L.env, function()
    return call("bash", { command = M.command_line(L.spec, r.number), cwd = L.spec.repo })
  end)
  if L.stop then return "stopped", L.stop end
  if not ran then return "refused", (tostring(said):gsub("^Tool error: %[[%w_]+%] ", ""):sub(1, 300)) end
  if r.exit == 0 and not L.why then return "done" end
  return "failed", L.why or "it did not finish"
end

pump = function()
  if M.stopping then return end
  local sched = (bog and bog.sched) or package.loaded.sched
  local n, busy = 0, {}
  for _, r in ipairs(load()) do
    if r.state == "asking" or r.state == "running" then n = n + 1; busy[r.subject] = true end
  end
  for _, r in ipairs(runs) do
    if n >= M.MAX_RUNNING then return end
    local L = live[r.id]
    if r.state == "queued" and L and not busy[r.subject] then
      n = n + 1; busy[r.subject] = true
      r.state, r.started = "running", os.time()
      save()
      sched.add("trigger:run:" .. r.id, coroutine.create(function()
        local okw, state, why = pcall(work, r, L)
        if not okw then state, why = "failed", require("threadpr").redact(tostring(state)):sub(1, 300) end
        if LIVE[r.state] then finish(r, state, why) end
      end), { background = true })
    end
  end
end

-- fire(t, ctx) -> run | nil, why, code. code "skipped": the delivery asks for
-- nothing this trigger does; anything else is an error to show. Never blocks:
-- it is called from the webhook's handler.
function M.fire(t, ctx)
  local job, why = M.match(t.run, type(ctx) == "table" and ctx.data or nil)
  if not job then return nil, why, "skipped" end
  local sched = (bog and bog.sched) or package.loaded.sched
  if M.stopping or not (sched and sched.add) then return nil, "no serve is running it", "unavailable" end
  local waiting = 0
  for _, r in ipairs(load()) do
    if r.trigger == t.name and r.key == job.key and (LIVE[r.state] or r.state == "done") then
      return nil, "#" .. job.number .. " is already " .. r.state, "skipped"
    end
  end
  -- a newer push takes the place of a review still waiting for its turn
  for _, r in ipairs({ table.unpack(runs) }) do
    if r.trigger == t.name and r.subject == job.subject and r.state == "queued" then
      finish(r, "superseded", "a newer delivery came")
    end
  end
  for _, r in ipairs(runs) do if r.state == "queued" then waiting = waiting + 1 end end
  if waiting >= M.QUEUE_MAX then return nil, "the queue is full (" .. M.QUEUE_MAX .. ")", "full" end
  local A = require("trigger_authority")
  local env = {}
  if t.authority_binding then A.attach(env, t.authority_binding, t.restrictions) end
  A.propagate(ctx, env)
  local r = { id = require("evidence").id("trigger-run"), trigger = t.name, command = t.run.command,
              number = job.number, subject = job.subject, key = job.key, state = "queued", created = os.time() }
  runs[#runs + 1] = r
  live[r.id] = { spec = t.run, env = env }
  save()
  bog.events.emit("trigger:delivered", { name = t.name, run = r.id, command = r.command, number = r.number })
  pump()
  return r
end

-- stop(name, why): what the trigger has queued and running ends; without a
-- name, everything does (the serve is stopping). The child is sent TERM, and
-- takes its own children down (proc.stop_with_children).
function M.stop(name, why)
  if name == nil then M.stopping = true end
  if not runs then return 0 end
  local n = 0
  for _, r in ipairs({ table.unpack(runs) }) do
    local L = live[r.id]
    if L and LIVE[r.state] and (name == nil or r.trigger == name) then
      n = n + 1
      L.stop = why or "stopped"
      if L.handle then L.handle:kill("sigterm") end
      if name == nil then
        r.state, r.why, r.ended = "interrupted", "the serve stopped", os.time()
      elseif r.state == "queued" then finish(r, "stopped", L.stop) end
    end
  end
  if name == nil and n > 0 then save() end
  return n
end

return M
