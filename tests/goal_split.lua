-- goal_split: one goal run as independent tasks (BSWARM-11, lua/goaltasks.lua)
-- over real HTTP against `boggart serve` and the stand-in Messages API.
--
--   * two agents are in flight at once, each in a worktree and on a branch of
--     its own (neither is answered until both have asked);
--   * each result is reviewed by an agent that can only read; a rejected one is
--     continued with the findings, and only accepted work is merged;
--   * the verify command runs on the merged tree, and the goal keeps its
--     command, output and commit; the thread's own branch does not move;
--   * one task is stopped while the other goes on, and tried again later; a
--     failed verify leaves the goal unmet, with the output for the next try;
--   * a serve stopped part way, or killed, takes the goal up again without
--     redoing work;
--   * a thread that asks before a call asks before an agent starts, and one
--     whose mode allows no agents starts none;
--   * a deadline stops the goal and the agents at work on it;
--   * a reviewer, which can change nothing, is not held to the project's
--     declared tests: they judge the worker, and the merged tree is verified;
--   * the REPL runs one with no serve and no thread (/goal split).
--
-- No service but the model's stand-in runs here: no tracker, no forge, no
-- station, no other machine.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("goal_split")
local ck, eq = F.ck, F.eq
F.model_life = 1800   -- seconds: it answers for every serve below, and ends with the suite

local GO, NEVER = F.root .. "/go", F.root .. "/never"
local BROKEN = F.root .. "/broken"   -- while it is there, the declared test of one repository fails
local function write_file(id, path, content, more)
  local r = { tool_use = { id = id, name = "write", input = { path = path, content = content } } }
  for k, v in pairs(more or {}) do r[k] = v end
  return r
end
local function verdict(accept, summary, findings)
  return { text = "Looked at it.\n" .. json.encode({ accept = accept, summary = summary, findings = findings or json.array }) }
end

-- A worker is told the other tasks by name, so "- beta: " is alpha's prompt.
F.start_model({ routes = {
  { match = "Review one task's work: alpha", replies = { verdict(true, "alpha is right") } },
  { match = "Review one task's work: beta", replies = {
    verdict(false, "beta is missing its second line", { "beta.txt:1 add the line FIXED" }), verdict(true, "beta is right now") } },
  { match = "Review one task's work: gamma", replies = { verdict(true, "gamma is right") } },
  { match = "Review one task's work: delta", replies = { verdict(true, "delta will do"), verdict(true, "delta is final") } },
  { match = "Review one task's work: epsilon", replies = { verdict(true, "epsilon is right") } },
  { match = "Review one task's work: zeta", replies = { verdict(true, "zeta is right") } },
  { match = "Review one task's work: omega", replies = { { wait_file = BROKEN, text = verdict(true, "omega is right").text } } },
  { match = "write omega.txt", replies = { write_file("toolu_o", "omega.txt", "omega\n"), { text = "omega done" } } },
  { match = "Review one task's work: task-1", replies = { verdict(true, "one is right") } },
  { match = "Review one task's work: task-2", replies = { verdict(true, "two is right") } },
  { match = "write late.txt", replies = { { wait_file = NEVER, text = "never" } }, ["repeat"] = true },
  { match = "- task-2: ", replies = { write_file("toolu_1", "one.txt", "one\n"), { text = "one done" } } },
  { match = "- task-1: ", replies = { write_file("toolu_2", "two.txt", "two\n"), { text = "two done" } } },
  { match = "- beta: ", replies = { write_file("toolu_a", "alpha.txt", "alpha\n", { wait_file = GO }), { text = "alpha done" } } },
  { match = "- alpha: ", replies = {
    write_file("toolu_b1", "beta.txt", "beta\n", { wait_file = GO }), { text = "beta done" },
    write_file("toolu_b2", "beta.txt", "beta\nFIXED\n"), { text = "beta done again" } } },
  { match = "- delta: ", replies = {
    { wait_file = NEVER, text = "never" },
    write_file("toolu_g", "gamma.txt", "gamma\n"), { text = "gamma done" } } },
  { match = "- gamma: ", replies = {
    write_file("toolu_d1", "delta.txt", "draft\n"), { text = "delta done" },
    write_file("toolu_d2", "delta.txt", "final\n"), { text = "delta done again" } } },
  { match = "- zeta: ", replies = { write_file("toolu_e", "epsilon.txt", "epsilon\n"), { text = "epsilon done" } } },
  { match = "- epsilon: ", replies = {
    { wait_file = NEVER, text = "never" }, { wait_file = NEVER, text = "never" },
    write_file("toolu_z", "zeta.txt", "zeta\n"), { text = "zeta done" } } },
} })

-- every request the model got: first user message and the tools offered
local function requests()
  local out = {}
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, l)
    if okj and type(r.messages) == "table" and r.messages[1] then
      local c = r.messages[1].content
      if type(c) == "table" then
        local t = {}
        for _, b in ipairs(c) do t[#t + 1] = b.text or "" end
        c = table.concat(t, "\n")
      end
      out[#out + 1] = { text = tostring(c), tools = r.tools or {} }
    end
  end
  return out
end
local function asked(what)
  local n = 0
  for _, r in ipairs(requests()) do if r.text:find(what, 1, true) then n = n + 1 end end
  return n
end

local function goal(id) local s, b = F.http("GET", "/goals/" .. id); return s == 200 and b.goal or nil end
local function task(g, name) for _, t in ipairs(g and g.tasks or {}) do if t.name == name then return t end end end
local function ended(id)
  return F.wait_for(function()
    local g = goal(id)
    return g and g.status ~= "running" and g
  end, 3000)
end
local function states(g)
  local out = {}
  for _, t in ipairs(g and g.tasks or {}) do out[#out + 1] = t.name .. "=" .. tostring(t.state) .. (t.why and " (" .. t.why .. ")" or "") end
  return table.concat(out, ", ") .. "; " .. tostring(g and g.detail)
end
local function idle(id)
  return F.wait_for(function()
    local s, b = F.http("GET", "/threads/" .. id)
    return s == 200 and b.thread.active_turn == json.null and b.thread
  end, 400)
end
local function open_thread(title, mode)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = title })
  eq(s, 201, "open a thread")
  local th = type(b) == "table" and b.thread or {}
  eq((F.http("POST", "/threads/" .. tostring(th.id) .. "/mode", { mode = mode })), 200, mode .. " mode")
  return th
end

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local P = open_thread("the work", "auto")
  local start = F.git(P.cwd, "rev-parse HEAD")

  -- ---- refused before anything starts ----
  local two = { { name = "alpha", task = "write alpha.txt" }, { name = "beta", task = "write beta.txt" } }
  eq((F.http("POST", "/goals", { thread = P.id, task = "x", tasks = {}, verify = "true" })), 400, "a goal with no tasks")
  eq((F.http("POST", "/goals", { task = "x", tasks = two, verify = "true" })), 400, "a goal with no thread")
  eq((F.http("POST", "/goals", { thread = P.id, task = "x", tasks = two })), 400, "a goal with nothing to verify it")
  eq((F.http("POST", "/goals", { thread = P.id, task = "x", verify = "true",
    tasks = { { name = "a", task = "a", after = { "b" } }, { name = "b", task = "b", after = { "a" } } } })), 400,
    "tasks that wait for each other")
  for _, skills in ipairs({ {}, "tdd", { "../x" }, { 1 } }) do
    eq((F.http("POST", "/goals", { thread = P.id, task = "x", verify = "true", tasks = { { task = "a", skills = skills } } })), 400,
      "skills that are no list of names: " .. json.encode(skills))
  end
  local s, b = F.http("GET", "/goals")
  eq(s == 200 and #b.goals, 0, "a refused goal is not stored")

  -- ---- two at once, review, integrate, verify ----
  s, b = F.http("POST", "/goals", { thread = P.id, task = "both files", tasks = two,
    verify = "test -f alpha.txt && grep -q FIXED beta.txt && echo VERIFIED-HERE" })
  if not eq(s, 202, "start the goal: " .. F.oneline(json.encode(b))) then return end
  local G = b.goal_id
  eq(b.turn and b.turn.goal_id, G, "the thread's turn names the goal")
  local both = F.wait_for(function() return asked("- beta: ") > 0 and asked("- alpha: ") > 0 end, 600)
  ck(both, "both agents asked the model while neither was answered")
  local g = goal(G)
  eq(g and g.status, "running", "the goal runs")
  local A, B = task(g, "alpha"), task(g, "beta")
  eq(A and A.state, "running", "alpha is being worked on"); eq(B and B.state, "running", "and beta with it")
  ck(A and B and A.branch and B.branch and A.branch ~= B.branch, "each on a branch of its own")
  eq((F.http("POST", "/threads/" .. P.id .. "/prompt", { text = "in between" })), 409, "the goal is the thread's turn")
  eq((F.http("POST", "/goals/" .. G .. "/retry", {})), 409, "a running goal is not retried whole")
  F.write(GO, "go")

  g = ended(G)
  if not eq(g and g.status, "met", "the goal is met: " .. states(g)) then return end
  A, B = task(g, "alpha"), task(g, "beta")
  ck(A.integrated and B.integrated, "both tasks are merged")
  eq(A.attempt, 1, "alpha took one attempt"); eq(B.attempt, 2, "beta was tried again after its review")
  eq(A.review and A.review.verdict, "accepted", "alpha's review is kept")
  eq(A.review and A.review.commit, A.commit, "and names the commit it judged")
  ck(asked("beta.txt:1 add the line FIXED") > 0, "beta's second agent was given the findings")
  local I = g.integration or {}
  eq(F.git(F.repo, "show " .. F.q(tostring(I.branch) .. ":alpha.txt")), "alpha", "the goal's branch has alpha's work")
  eq(F.git(F.repo, "show " .. F.q(tostring(I.branch) .. ":beta.txt")), "beta\nFIXED", "and beta's accepted work")
  local V = I.verify or {}
  eq(V.ok, true, "the verify command passed"); eq(V.code, 0, "with its exit code")
  ck(tostring(V.output):find("VERIFIED-HERE", 1, true), "its output is kept (" .. F.oneline(V.output) .. ")")
  eq(V.commit, F.git(F.repo, "rev-parse " .. F.q(tostring(I.branch))), "and the commit it ran on is the branch's head")
  eq(F.git(P.cwd, "rev-parse HEAD"), start, "the thread's own branch did not move")
  eq(F.git(P.cwd, "status --porcelain"), "", "nor its files")

  -- the reviewers could only read
  local seen = 0
  local may = { read = true, list = true, code_search = true, symbol_search = true, find_references = true }
  for _, r in ipairs(requests()) do
    if r.text:find("Review one task's work", 1, true) then
      seen = seen + 1
      for _, t in ipairs(r.tools) do ck(may[t.name], "a reviewer is not offered " .. tostring(t.name)) end
      ck(r.text:find("+alpha", 1, true) or r.text:find("+beta", 1, true), "a reviewer is given the change")
    end
  end
  eq(seen, 3, "three reviews")

  -- the views that draw any goal have it
  s, b = F.http("GET", "/goals/" .. G .. "/nav")
  local rows = {}
  for _, r in ipairs(s == 200 and b.nav.rows or {}) do rows[r.key] = r.text end
  ck(tostring(rows.integration):find("merged 2 of 2", 1, true) and rows.integration:find("passed", 1, true),
    "the merged branch is a row (" .. tostring(rows.integration) .. ")")
  ck(tostring(rows["evidence:" .. tostring(A.thread)]):find("accepted: alpha is right", 1, true),
    "a worker's evidence has its review (" .. tostring(rows["evidence:" .. tostring(A.thread)]) .. ")")
  s, b = F.http("GET", "/threads/" .. tostring(I.thread))
  eq(s, 200, "the merged branch is a thread, with its routes")
  local th = idle(P.id)
  ck(th, "the thread's turn is over")
  s, b = F.http("GET", "/threads/" .. P.id .. "/history")
  ck(json.encode(s == 200 and b.items or {}):find("merged 2 of 2", 1, true), "and its transcript says what came of it")

  -- ---- stop one task, then try it again ----
  s, b = F.http("POST", "/goals", { thread = P.id, task = "two more",
    tasks = { { name = "gamma", task = "write gamma.txt" }, { name = "delta", task = "write delta.txt" } },
    verify = "test -f gamma.txt && cat delta.txt && grep -q final delta.txt" })
  eq(s, 202, "start the second goal")
  local H = b.goal_id
  ck(F.wait_for(function() return asked("- delta: ") > 0 end, 600), "gamma is under way")
  eq((F.http("POST", "/goals/" .. H .. "/stop", { task = "nobody" })), 404, "stopping a task it does not have")
  eq((F.http("POST", "/goals/" .. H .. "/stop", { task = "gamma" })), 202, "stop gamma")
  g = ended(H)
  eq(g and g.status, "unmet", "the goal ends without gamma: " .. states(g))
  eq(task(g, "gamma").state, "stopped", "gamma is stopped")
  ck(task(g, "delta").integrated, "delta went on and was merged: " .. states(g))
  ck(g.integration.verify == nil, "nothing was verified without gamma")
  idle(P.id)
  eq((F.http("POST", "/goals/" .. H .. "/retry", { task = "gamma" })), 202, "try gamma again")
  g = ended(H)
  ck(task(g, "gamma").integrated, "gamma is merged now: " .. states(g))
  eq(task(g, "delta").attempt, 1, "delta was not done again")
  eq(g.status, "unmet", "but the verify command fails")
  V = g.integration.verify or {}
  eq(V.ok, false, "which is recorded"); eq(V.code, 1, "with its exit code")
  ck(tostring(V.output):find("draft", 1, true), "and its output")
  idle(P.id)
  eq((F.http("POST", "/goals/" .. H .. "/retry", { task = "delta" })), 202, "try delta again")
  g = ended(H)
  eq(g and g.status, "met", "the goal is met: " .. states(g))
  ck(asked("failed. The end of its output") > 0, "delta's new agent was given the failure")
  eq((F.http("POST", "/goals/" .. H .. "/retry", {})), 409, "a goal that is met is not run again")
  idle(P.id)

  -- ---- a serve stopped part way ----
  s, b = F.http("POST", "/goals", { thread = P.id, task = "over a restart",
    tasks = { { name = "epsilon", task = "write epsilon.txt" }, { name = "zeta", task = "write zeta.txt" } },
    verify = "test -f epsilon.txt && test -f zeta.txt" })
  eq(s, 202, "start the third goal")
  local R = b.goal_id
  ck(F.wait_for(function() local x = task(goal(R), "epsilon"); return x and x.integrated and asked("- epsilon: ") > 0 end, 600),
    "epsilon is merged and zeta under way")
  F.stop_serve()
  if not F.start_serve() then return end
  g = goal(R)
  eq(g and g.status, "interrupted", "the goal reads interrupted")
  eq(task(g, "zeta") and task(g, "zeta").state, "interrupted", "and so does zeta")
  local zetas = asked("- epsilon: ")   -- before the resume: its agent may ask before the answer is back here
  eq((F.http("POST", "/threads/" .. P.id .. "/resume", {})), 200, "resume the thread")
  -- and one that died without a word
  ck(F.wait_for(function() return asked("- epsilon: ") > zetas end, 600), "zeta is tried again")
  os.execute(string.format("kill -KILL %d", F.pid))
  F.stop_serve()
  if not F.start_serve() then return end
  eq((goal(R) or {}).status, "interrupted", "the goal reads interrupted after a crash")
  eq((F.http("POST", "/threads/" .. P.id .. "/resume", {})), 200, "resume the thread again")
  g = ended(R)
  eq(g and g.status, "met", "the goal goes on to its end: " .. states(g))
  eq(task(g, "epsilon").attempt, 1, "epsilon was not done again")
  idle(P.id)

  -- ---- a thread that asks ----
  local M = open_thread("asks first", "manual")
  s, b = F.http("POST", "/goals", { thread = M.id, task = "asked for", tasks = two, verify = "true" })
  eq(s, 202, "start a goal in a thread that asks")
  local function asks()
    local s2, b2 = F.http("GET", "/approvals")
    return s2 == 200 and b2.approvals or {}
  end
  ck(F.wait_for(function() return #asks() == 2 end), "each task's agent is asked for")
  local ask = asks()[1] or {}
  eq(ask.tool, "spawn", "as the spawn it is"); eq(ask.thread_id, M.id, "in the thread")
  eq(#(goal(b.goal_id) or { workers = {} }).workers, 0, "and none started meanwhile")
  eq((F.http("POST", "/goals/" .. b.goal_id .. "/stop", { task = "alpha" })), 202, "stop one of them")
  ck(F.wait_for(function() return #asks() == 1 end), "its question goes with it")
  eq((F.http("POST", "/threads/" .. M.id .. "/approvals/" .. tostring((asks()[1] or {}).id), { decision = "reject" })), 200,
    "refuse the other")
  g = ended(b.goal_id)
  eq(g and g.status, "unmet", "the goal ends: " .. states(g))
  eq(task(g, "alpha").state, "stopped", "alpha stopped"); eq(task(g, "beta").state, "failed", "beta refused")
  eq(#g.workers, 0, "no agent was started")

  -- ---- no agents where the thread allows none ----
  local Q = open_thread("only plans", "plan")
  s, b = F.http("POST", "/goals", { thread = Q.id, task = "not allowed", tasks = two, verify = "true" })
  eq(s, 202, "the goal is taken")
  g = ended(b.goal_id)
  eq(g and g.status, "unmet", "but does nothing")
  eq(task(g, "alpha").state, "failed", "its tasks failed: " .. states(g))
  eq(#g.workers, 0, "no agent was started")

  -- ---- a project that declares its tests ----
  local declared = F.root .. "/declared"
  sys.mkdir_p(declared)
  F.write(declared .. "/boggart.tests.lua", string.format('suite "unit" { adapter = "exit", cmd = { "sh", "-c", %q }, labels = { "s" } }\n'
    .. 'profile "quick" { labels = { "s" } }\nprofile "gate" { labels = { "s" } }\n', "test ! -e " .. F.q(BROKEN)))
  F.git(declared, "init -q -b main"); F.git(declared, "add -A")
  F.git(declared, "-c user.name=t -c user.email=t@example.invalid commit -q -m start")
  s, b = F.http("POST", "/threads", { repo = declared, title = "declares tests", mode = "auto" })
  eq(s, 201, "open a thread in it: " .. F.oneline(json.encode(b)))
  s, b = F.http("POST", "/goals", { thread = b.thread.id, task = "one file", tasks = { { name = "omega", task = "write omega.txt" } }, verify = "test -f omega.txt" })
  eq(s, 202, "start a goal in it")
  -- the worker has passed them; they fail from the moment the review is asked for
  ck(F.wait_for(function() return asked("Review one task's work: omega") > 0 end, 400), "its work is reviewed")
  F.write(BROKEN, "")
  g = ended(b.goal_id)
  eq(g and g.status, "met", "the review counts, whatever they say by then: " .. states(g))
  eq(asked("Review one task's work: omega"), 1, "and the reviewer is not sent back to work")

  -- ---- a deadline ----
  s, b = F.http("POST", "/goals", { thread = P.id, task = "in time", tasks = { "write late.txt" }, verify = "true", deadline_s = 3 })
  eq(s, 202, "start a goal with a deadline")
  g = ended(b.goal_id)
  eq(g and g.status, "stopped", "it is stopped at its deadline: " .. states(g))
  eq(g and g.stop, "deadline", "and says so")
  ck(F.wait_for(function()
    for _, w in ipairs((goal(b.goal_id) or {}).workers or { { live = true } }) do if w.live then return false end end
    return true
  end), "its agent is gone")
  F.stop_serve()

  -- ---- the REPL ----
  F.write(F.root .. "/typed", "/mode auto\n/goal split two files; write one.txt; write two.txt; "
    .. "verify test -f one.txt && test -f two.txt && echo BOTH-HERE\n/goal\n/exit\n")
  local said, code = F.shc(string.format("cd %q && %s %q --model claude-test-local <%q", F.repo, F.env, F.bin, F.root .. "/typed"))
  eq(code, 0, "the REPL ends")
  local gid = said:match("goal (t_%w+)  met")
  ck(gid and said:find("merged 2 of 2 on branch", 1, true), "/goal split runs the goal: " .. F.oneline(said:sub(-1500)))
  local branch = tostring(said:match("merged 2 of 2 on branch (%S-),"))
  eq(F.git(F.repo, "show " .. F.q(branch .. ":one.txt")) .. F.git(F.repo, "show " .. F.q(branch .. ":two.txt")), "onetwo",
    "both files are on its branch")
  eq(F.git(F.repo, "status --porcelain"), "", "and not in the checkout")
end, debug.traceback))
