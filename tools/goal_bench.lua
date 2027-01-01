-- goal_bench.lua -- does splitting a goal between agents help, and by how much?
--
--   BOGGART_HOME=DIR [GOAL_BENCH_OUT=DIR] [GOAL_BENCH_ROUNDS=N] [GOAL_BENCH_USD=N] \
--     [GOAL_BENCH_ARMS=whole,serial,parallel] [GOAL_BENCH_GOALS=software,knowledge] \
--     [GOAL_BENCH_WORKERS=N] boggart --eval tools/goal_bench.lua
--
-- Each goal is run three ways by the same code (lua/goaltasks.lua), with the
-- same reviewer, the same verify command and the same skill:
--   whole      one agent is given all of it as one task: the baseline
--   serial     the goal's tasks, one agent at a time
--   parallel   the same tasks, several agents at once
-- serial against parallel is what working at the same time gives; whole
-- against both is what splitting costs. The arms run in turn, and in the
-- opposite order every other round, so a slow hour does not count for one arm.
--
-- The result is scored by checks no agent sees (tools/goal_bench/*.lua). What a
-- run did is read from the goal's own events and the model calls on record, so
-- nothing is timed by guess. docs/goal-benchmark.md explains the numbers.
--
-- It uses the model this home is set up for and stops before a run that would
-- start with GOAL_BENCH_USD (1.00) spent. Every goal is held to what is left.
-- Agents work in BOGGART_PERM_MODE (auto) and, with BOGGART_SANDBOX set, in that
-- sandbox. Give it a BOGGART_HOME of its own: it leaves threads and worktrees.
local M = {}
local json, uv = require("json"), require("uv")

M.ARMS = { "whole", "serial", "parallel" }
M.GOALS = { "software", "knowledge" }
M.SKILL = "goal_bench_check"
M.DEADLINE_S = 3600

local function now() return uv.hrtime() / 1e9 end
local function round(n, places) local p = 10 ^ (places or 0); return math.floor(n * p + 0.5) / p end
local function write(path, text)
  sys.mkdir_p((path:gsub("/[^/]+$", "")))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

-- The one skill both goals use: read the brief, stay with the task, and the
-- project's own check has to pass, which is looked at here and not believed.
local function install_skill()
  package.loaded["skills." .. M.SKILL] = nil
  package.preload["skills." .. M.SKILL] = function()
    return {
      description = "Do one part of a goal to a written brief, and pass the project's own check.",
      tools = { "read", "write", "edit", "list", "bash", "code_search" },
      instructions = "BRIEF.md says what is wanted: read all of it before you start, and follow it to the letter. Look only "
        .. "at files in your working directory. Run `python3 check.py` before you finish. It has examples only, so also "
        .. "go through BRIEF.md once more and compare.",
      verify = function()
        local ok, out = require("verify_cmd").run("python3 check.py", 120)
        return ok == true or "python3 check.py: " .. tostring(out)
      end,
    }
  end
end

-- ---- what happened, from the goal's events ---------------------------------------

-- timeline(events, workers, t0, t1) -> numbers. events: { at, task, from, to, why }
-- in order; tasks: { [name] = {after...} } of every task. An agent is at work
-- while its task is running or reviewing. The time of an attempt whose work was
-- thrown away (it failed, or never got in) is lost, and so is the time spent on
-- work that did not merge, from then until it was accepted again; an attempt
-- that a review sent back is continued, so it is not.
local AGENT = { running = true, reviewing = true }
function M.timeline(events, tasks, workers, t0, t1)
  local state, since, attempt = {}, {}, {}
  local kept = {}   -- the time of work that did not merge, which the next attempt goes on with
  local r = { agent_s = 0, lost_s = 0, blocked_s = 0, alone_s = 0, conflicts = 0, sent_back = 0, failed = 0, peak = 0 }
  local names = {}
  for name in pairs(tasks) do names[#names + 1] = name; state[name], attempt[name] = "pending", 0 end
  local last = t0
  -- the time from `last` to `at`, in which nothing changed
  local function pass(at)
    local span = at - last
    local busy, open, held = 0, 0, 0
    for _, n in ipairs(names) do
      if AGENT[state[n]] then busy = busy + 1 end
      if state[n] ~= "accepted" then open = open + 1 end
      if state[n] == "pending" then
        for _, d in ipairs(tasks[n]) do if state[d] ~= "accepted" then held = held + 1; break end end
      end
    end
    r.agent_s = r.agent_s + busy * span
    if busy == 1 then r.alone_s = r.alone_s + span end
    -- room for another agent, and a task that has to wait for another one
    if busy < workers and held > 0 then r.blocked_s = r.blocked_s + span end
    if busy > r.peak then r.peak = busy end
    last = at
  end
  for _, e in ipairs(events) do
    if state[e.task] then
      pass(e.at)
      local why = tostring(e.why or "")
      if AGENT[e.from] then attempt[e.task] = attempt[e.task] + (e.at - (since[e.task] or t0)) end
      if e.from == "reviewing" and e.to ~= "accepted" and why:find("^review:") then
        r.sent_back = r.sent_back + 1
      elseif e.from == "accepted" or (AGENT[e.from] and e.to ~= "accepted" and e.to ~= "reviewing") then
        if why:find("does not merge", 1, true) then
          r.conflicts = r.conflicts + 1
          if kept[e.task] then r.lost_s = r.lost_s + attempt[e.task] else kept[e.task] = attempt[e.task] end
        else
          r.failed = r.failed + 1
          r.lost_s = r.lost_s + attempt[e.task]
        end
        attempt[e.task] = 0
      elseif e.to == "accepted" and kept[e.task] then
        r.lost_s = r.lost_s + attempt[e.task]
        attempt[e.task] = 0
      end
      state[e.task], since[e.task] = e.to, e.at
    end
  end
  pass(t1)
  -- nor was what never got in of any use
  for _, n in ipairs(names) do
    if AGENT[state[n]] then attempt[n] = attempt[n] + (t1 - (since[n] or t0)) end
    if state[n] ~= "accepted" then r.lost_s = r.lost_s + attempt[n] + (kept[n] or 0) end
  end
  r.wall_s = t1 - t0
  r.useful = r.wall_s > 0 and (r.agent_s - r.lost_s) / r.wall_s or 0
  for k, v in pairs(r) do r[k] = math.type(v) == "float" and round(v, 2) or v end
  return r
end

-- ---- one run ----------------------------------------------------------------------

local function last_record()
  local rows = bog.db:query("SELECT coalesce(max(id),0) AS id FROM records", {})
  return rows[1].id
end
local function spent_since(id)
  local U = require("usage")
  local s = { calls = 0, input_tokens = 0, output_tokens = 0, cache_read_tokens = 0, usd = 0, models = {} }
  for _, row in ipairs(bog.db:query("SELECT payload FROM records WHERE kind='span:turn' AND id>?", { id })) do
    local okd, d = pcall(json.decode, row.payload)
    if okd and type(d) == "table" then
      s.calls = s.calls + 1
      s.input_tokens = s.input_tokens + (tonumber(d.in_tokens) or 0)
      s.output_tokens = s.output_tokens + (tonumber(d.out_tokens) or 0)
      s.cache_read_tokens = s.cache_read_tokens + (tonumber(d.cache_read) or 0)
      s.usd = s.usd + U.call_cost(d)
      s.models[tostring(d.model)] = true
    end
  end
  local names = {}
  for n in pairs(s.models) do names[#names + 1] = n end
  table.sort(names)
  s.models, s.usd = names, round(s.usd, 4)
  return s
end

local function sh(argv, cwd)
  local r = require("proc").run{ argv = argv, cwd = cwd, timeout_s = 120, env = require("ship").git_env() }
  return r.code == 0, r.out or ""
end

-- run{ goal = scenario, arm, workers, dir, usd } -> the record of one run
function M.run(o)
  local S, arm = o.goal, o.arm
  local repo = o.dir .. "/repo"
  for path, text in pairs(S.files) do write(repo .. "/" .. path, text) end
  for _, args in ipairs({ { "init", "-q", "-b", "main", "." }, { "add", "-A" },
    { "-c", "user.name=goal bench", "-c", "user.email=bench@example.invalid", "commit", "-qm", "the brief" } }) do
    assert(sh({ "git", table.unpack(args) }, repo))
  end
  local tasks, after = {}, {}
  if arm == "whole" then
    local all = {}
    for i, t in ipairs(S.tasks) do all[i] = i .. ". " .. t.task end
    tasks[1] = { name = "all", task = table.concat(all, "\n"), skills = { M.SKILL } }
  else
    for i, t in ipairs(S.tasks) do tasks[i] = { name = t.name, task = t.task, after = t.after, skills = { M.SKILL } } end
  end
  for _, t in ipairs(tasks) do after[t.name] = t.after or {} end
  local workers = arm == "parallel" and o.workers or 1

  local events, asks, from = {}, 0, last_record()
  local heard = bog.events.on("goal:transition", function(_, e)
    if e.task then events[#events + 1] = { at = now(), task = e.task, from = e.from, to = e.to, why = e.why } end
  end)
  -- nobody is there to answer: an ask is counted and refused
  local approve = bog.approve
  bog.approve = function() asks = asks + 1; return false end
  -- a person starts a goal in its repository, and the permission guard goes by
  -- that: from any other folder the agents' own trees are outside the workspace
  local home = assert(uv.cwd())
  assert(uv.chdir(repo))
  local t0 = now()
  local okr, r = pcall(require("goal").run, { task = S.goal, tasks = tasks, verify = S.verify, workers = workers,
    repo = repo, cwd = repo, deadline_s = M.DEADLINE_S, budget_usd = o.usd })
  local t1 = now()
  assert(uv.chdir(home))
  bog.approve = approve
  bog.events.off(heard)

  local rec = M.timeline(events, after, workers, t0, t1)
  rec.goal, rec.arm, rec.workers, rec.round, rec.asks = S.name, arm, workers, o.round, asks
  rec.spent = spent_since(from)
  if not okr then rec.error = tostring(r); r = {} end
  rec.met, rec.detail, rec.stop, rec.id = r.met == true, r.detail, r.stop, r.goal_id
  local g = r.goal_id and require("goalstore").get(r.goal_id)
  rec.need_person = 0
  for _, t in ipairs(g and g.split.tasks or {}) do if not t.integrated then rec.need_person = rec.need_person + 1 end end
  -- the score is of what was merged, whether or not the goal was met
  local ig = g and g.split.integration
  write(o.dir .. "/hidden.py", S.hidden)
  local _, out = sh({ "python3", o.dir .. "/hidden.py", ig and ig.cwd or repo }, o.dir)
  local got, of = out:match("SCORE (%d+) (%d+)")
  rec.score, rec.of = tonumber(got) or 0, tonumber(of) or 0
  rec.missed = {}
  for l in out:gmatch("%- ([^\n]+)") do if #rec.missed < 40 then rec.missed[#rec.missed + 1] = l end end
  rec.events = {}
  for i, e in ipairs(events) do
    rec.events[i] = { at = round(e.at - t0, 1), task = e.task, from = e.from, to = e.to, why = e.why }
  end
  return rec
end

-- ---- the report ---------------------------------------------------------------------

local function median(list)
  table.sort(list)
  local n = #list
  if n == 0 then return 0 end
  return n % 2 == 1 and list[(n + 1) // 2] or (list[n // 2] + list[n // 2 + 1]) / 2
end

function M.report(runs)
  local L = { "| Goal | Arm | Runs | Met | Score | Wall s | Useful agents at once | Most at once | Agent s lost | Blocked s "
    .. "| Conflicts | Sent back | Asks | Needs a person | Calls | Tokens in / out | USD |",
    "|" .. ("---|"):rep(17) }
  local wall = {}
  for _, goal in ipairs(M.GOALS) do
    for _, arm in ipairs(M.ARMS) do
      local of = {}
      for _, r in ipairs(runs) do if r.goal == goal and r.arm == arm then of[#of + 1] = r end end
      if #of > 0 then
        local function mid(f) local v = {}; for i, r in ipairs(of) do v[i] = f(r) end; return median(v) end
        local function sum(f) local n = 0; for _, r in ipairs(of) do n = n + f(r) end; return n end
        wall[goal] = wall[goal] or {}
        wall[goal][arm] = mid(function(r) return r.wall_s end)
        L[#L + 1] = string.format("| %s | %s | %d | %d | %.0f%% | %.0f | %.2f | %d | %.0f | %.0f | %d | %d | %d | %d | %.0f | %.0fk / %.0fk | %.3f |",
          goal, arm, #of, sum(function(r) return r.met and 1 or 0 end),
          100 * sum(function(r) return r.score end) / math.max(1, sum(function(r) return r.of end)), wall[goal][arm],
          mid(function(r) return r.useful end), mid(function(r) return r.peak end),
          mid(function(r) return r.lost_s end), mid(function(r) return r.blocked_s end),
          sum(function(r) return r.conflicts end), sum(function(r) return r.sent_back end), sum(function(r) return r.asks end),
          sum(function(r) return r.need_person end), mid(function(r) return r.spent.calls end),
          mid(function(r) return (r.spent.input_tokens + r.spent.cache_read_tokens) / 1000 end),
          mid(function(r) return r.spent.output_tokens / 1000 end), mid(function(r) return r.spent.usd end))
      end
    end
  end
  L[#L + 1] = ""
  for _, goal in ipairs(M.GOALS) do
    local w = wall[goal] or {}
    for _, against in ipairs({ "serial", "whole" }) do
      if w.parallel and w[against] and w.parallel > 0 then
        L[#L + 1] = string.format("- %s: parallel took %.2f of the time of %s (%.0f s against %.0f s).", goal,
          w.parallel / w[against], against, w.parallel, w[against])
      end
    end
  end
  return table.concat(L, "\n") .. "\n"
end

-- ---- all of them -----------------------------------------------------------------------

local function listed(name, known)
  local v = os.getenv(name)
  if not v or v == "" then return known end
  local out, ok = {}, {}
  for _, k in ipairs(known) do ok[k] = true end
  for w in v:gmatch("[^,%s]+") do
    if not ok[w] then error(name .. ": " .. w .. " is not one of " .. table.concat(known, ", "), 0) end
    out[#out + 1] = w
  end
  return out
end

function M.main(say)
  local rounds = math.tointeger(tonumber(os.getenv("GOAL_BENCH_ROUNDS") or 1)) or 1
  local cap = tonumber(os.getenv("GOAL_BENCH_USD") or 1) or 1
  local workers = math.tointeger(tonumber(os.getenv("GOAL_BENCH_WORKERS") or 3)) or 3
  local arms, goals = listed("GOAL_BENCH_ARMS", M.ARMS), listed("GOAL_BENCH_GOALS", M.GOALS)
  local out = os.getenv("GOAL_BENCH_OUT")
  local work = assert(uv.fs_realpath(assert(uv.fs_mkdtemp(sys.tmpdir() .. "/goal-bench-XXXXXX"))))
  install_skill()
  local runs, spent = {}, 0
  local function save()
    if not out then return end
    write(out .. "/runs.json", json.encode({ workers = workers, rounds = rounds, version = bog.version, spent_usd = round(spent, 4), runs = runs }))
    write(out .. "/report.md", M.report(runs))
  end
  for n = 1, rounds do
    for _, goal in ipairs(goals) do
      local S = dofile("tools/goal_bench/" .. goal .. ".lua")
      for i = 1, #arms do
        local arm = arms[n % 2 == 1 and i or #arms + 1 - i]
        if spent >= cap then say(string.format("stopped: $%.3f of $%.2f spent", spent, cap)); save(); return runs end
        local r = M.run{ goal = S, arm = arm, workers = workers, round = n, usd = cap - spent,
          dir = string.format("%s/%d-%s-%s", work, n, goal, arm) }
        runs[#runs + 1] = r
        spent = spent + r.spent.usd
        say(string.format("%d %s %s: %s, %d of %d, %.0f s, %.2f useful agents, %d conflicts, $%.4f%s", n, goal, arm,
          r.met and "met" or "not met", r.score, r.of, r.wall_s, r.useful, r.conflicts, r.spent.usd,
          r.met and "" or "  (" .. tostring(r.error or r.detail) .. ")"))
        save()
      end
    end
  end
  return runs
end

-- its test loads it with GOAL_BENCH_LIBRARY set
if not rawget(_G, "GOAL_BENCH_LIBRARY") then
  io.stdout:setvbuf("line")
  if not bog.db then bog.store.open() end
  bog.activate_agents()   -- as the REPL and a serve do
  -- a run with nobody at the terminal: its mode is its own, and auto unless said
  bog.perm_noninteractive = true
  local mode = require("perm").PERM_ENV
  if not os.getenv(mode) then uv.os_setenv(mode, "auto") end
  local okm, runs
  bog.sched.drive(function()
    okm, runs = pcall(M.main, function(s) io.write(s, "\n") end)
  end)
  if not okm then io.stderr:write("goal_bench: ", tostring(runs), "\n"); os.exit(1) end
  io.write("\n", M.report(runs))
  os.exit(0)
end
return M
