-- goal_conflict: two tasks of one goal change the same file (lua/goaltasks.lua)
-- over real HTTP against `boggart serve` and the stand-in Messages API.
--
--   * the next attempt gets the merge laid out in its worktree: its earlier
--     work is there, with conflict markers only where the two meet;
--   * work that no longer merges is not reviewed until it does;
--   * an answer that leaves the markers in goes back without a review, and the
--     attempt after that goes on from it;
--   * work that stopped merging while it was with the reviewer goes the same way;
--   * the reviewer is told which files were settled.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("goal_conflict")
local ck, eq = F.ck, F.eq
F.model_life = 160

local LATE, FIRST, SECOND = F.root .. "/late", F.root .. "/first", F.root .. "/second"
local function sh(id, command, more)
  local r = { tool_use = { id = id, name = "bash", input = { command = command } } }
  for k, v in pairs(more or {}) do r[k] = v end
  return r
end
local function yes(more)
  local r = { text = json.encode({ accept = true, summary = "it is right", findings = json.array }) }
  for k, v in pairs(more or {}) do r[k] = v end
  return r
end
-- what an agent does that keeps both sides
local SETTLE = "grep -v -e '^<<<<<<< ' -e '^=======$' -e '^>>>>>>> ' list.txt > l && mv l list.txt"
local done = { text = "done" }

-- A worker is told the other tasks by name, so "- beta: " is alpha's prompt.
F.start_model({ routes = {
  { match = "Review one task's work: alpha", replies = { yes() } },
  { match = "Review one task's work: beta", replies = { yes() } },
  { match = "Review one task's work: gamma", replies = { yes({ wait_file = FIRST }) } },
  { match = "Review one task's work: delta", replies = { yes({ wait_file = SECOND }), yes() } },
  { match = "- beta: ", replies = { sh("toolu_a", "echo alpha >> list.txt"), done } },
  { match = "- alpha: ", replies = {
    sh("toolu_b1", "echo beta >> list.txt; echo beta > beta.txt", { wait_file = LATE }), done,
    sh("toolu_b2", "cat list.txt beta.txt"), done,
    sh("toolu_b3", SETTLE), done } },
  { match = "- delta: ", replies = { sh("toolu_g", "echo gamma >> list.txt"), done } },
  { match = "- gamma: ", replies = {
    sh("toolu_d1", "echo delta >> list.txt; echo delta > delta.txt"), done,
    sh("toolu_d2", SETTLE), done } },
} })

-- every request the model got, as text
local function asked(...)
  local n = 0
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local all = true
    for _, what in ipairs({ ... }) do all = all and l:find((json.encode(what):sub(2, -2)), 1, true) ~= nil end
    if all then n = n + 1 end
  end
  return n
end
local function goal(id) local s, b = F.http("GET", "/goals/" .. id); return s == 200 and b.goal or nil end
local function task(g, name) for _, t in ipairs(g and g.tasks or {}) do if t.name == name then return t end end return {} end
local function states(g)
  local out = {}
  for _, t in ipairs(g and g.tasks or {}) do out[#out + 1] = t.name .. "=" .. tostring(t.state) .. (t.why and " (" .. t.why .. ")" or "") end
  return table.concat(out, ", ") .. "; " .. tostring(g and g.detail)
end
local function start(thread, a, b)
  local s, r = F.http("POST", "/goals", { thread = thread, task = "the list", verify = "! grep -e '<<<<' -e '>>>>' list.txt",
    tasks = { { name = a, task = "add " .. a }, { name = b, task = "add " .. b } } })
  eq(s, 202, "start the goal: " .. F.oneline(json.encode(r)))
  return r.goal_id
end
local function merged(id, name) return F.wait_for(function() return task(goal(id), name).integrated end, 600) end
local function ended(id)
  return F.wait_for(function() local g = goal(id); return g and g.status ~= "running" and g end, 900)
end

F.finish(xpcall(function()
  F.write(F.repo .. "/list.txt", "start\n")
  F.git(F.repo, "add list.txt"); F.git(F.repo, "commit -qm list")
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "the work" })
  eq(s, 201, "open a thread")
  local P = b.thread
  eq((F.http("POST", "/threads/" .. P.id .. "/mode", { mode = "auto" })), 200, "auto mode")

  -- ---- beta is done after alpha is in ----
  local G = start(P.id, "alpha", "beta")
  if not ck(merged(G, "alpha"), "alpha is merged: " .. states(goal(G))) then return end
  F.write(LATE, "go")
  local g = ended(G)
  if not eq(g and g.status, "met", "the goal is met: " .. states(g)) then return end
  local B, I = task(g, "beta"), g.integration
  local function show(path) return F.git(F.repo, "show " .. F.q(I.branch .. ":" .. path)) end
  eq(show("list.txt"), "start\nalpha\nbeta", "both lines are in")
  eq(show("beta.txt"), "beta", "and the file only the first attempt wrote")
  eq(B.attempt, 3, "one attempt did it, one left the markers, one settled them")
  eq(asked("Review one task's work: beta"), 1, "and only the last was reviewed")
  ck(asked("This task is already done.", "which have conflict markers in them:\n- list.txt") > 0, "the second was told what to do")
  ck(asked("<<<<<<< ", "\nalpha\n", "\nbeta\n", "This task is already done.") > 0, "and found the merge in its worktree")
  ck(asked("which left conflict markers in these files.", "- list.txt") > 0, "the third was told what was left")
  ck(asked("Review one task's work: beta", "It met other tasks' work that was merged first in these files", "- list.txt") == 1,
    "and the reviewer where the two met")
  eq(asked("Review one task's work: alpha", "It met other tasks' work"), 0, "which alpha's was not told")

  -- ---- delta stops merging while it is with the reviewer ----
  F.wait_for(function()
    local st, t = F.http("GET", "/threads/" .. P.id)
    return st == 200 and t.thread.active_turn == json.null
  end, 400)
  G = start(P.id, "gamma", "delta")
  ck(F.wait_for(function() return asked("Review one task's work: delta") > 0 and asked("Review one task's work: gamma") > 0 end, 600),
    "both are with a reviewer: " .. states(goal(G)))
  F.write(FIRST, "go")
  ck(merged(G, "gamma"), "gamma is merged: " .. states(goal(G)))
  F.write(SECOND, "go")
  g = ended(G)
  if not eq(g and g.status, "met", "the goal is met: " .. states(g)) then return end
  I = g.integration
  eq(show("list.txt"), "start\ngamma\ndelta", "both lines are in")
  eq(show("delta.txt"), "delta", "with the file the first attempt wrote")
  eq(task(g, "delta").attempt, 2, "the second attempt settled it")
  eq(asked("Review one task's work: delta"), 2, "and was reviewed as the first was")
end, debug.traceback))
