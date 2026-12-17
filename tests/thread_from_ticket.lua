-- tests/thread_from_ticket.lua -- a thread from a tracker ticket (BMUX-167)
-- over real HTTP and the CLI (tests/serve_fixture.lua).
--
--   * POST /threads {task_key: 'T-1'} -> 201, a worktree on t-1-<slug>, the
--     row carries task_key on GET /threads (#5876)
--   * the seed (the first prompt) has the title, the description and every
--     criterion; {run: true} sends it, and the model receives it (#5877, the
--     cTUI half: the same route the bmux ticket picker calls)
--   * a ticket linked to GitHub issue 12 (trk_issues) gives "Fixes #12" on the
--     PR it opens
--   * GET /tracker/tasks lists tickets for the picker (read-only), ?open=1
--     leaves closed ones out
--   * an unknown key is 404, a malformed one 400; `thread start --task T-2`
--     works from the CLI
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_from_ticket")
local ck, eq, git = F.ck, F.eq, F.git

local result_ok, err = xpcall(function()
  -- the tracker lives in the serve's store: seed it before the serve starts
  local out, code = F.eval([[
    if not bog.db then bog.store.open() end
    local tc = require("tracker_core")
    local function T(a) local r = tc.native(a); assert(not tostring(r):find("^Error"), r); return r end
    T{ noun = "project", action = "create", key = "T", name = "Test" }
    T{ noun = "task", action = "create", project = "T", title = "Fix the login flow",
       description = "The login button does nothing on Safari." }
    T{ noun = "criteria", action = "add", key = "T-1", text = "clicking login opens the form" }
    T{ noun = "criteria", action = "add", key = "T-1", text = "a test covers the Safari path" }
    T{ noun = "task", action = "create", project = "T", title = "Second ticket" }
    T{ noun = "task", action = "create", project = "T", title = "Closed one" }
    T{ noun = "status", key = "T-3", status = "done" }
    local t1 = bog.db:query("SELECT id FROM trk_tasks WHERE key = 'T-1'")[1]
    bog.db:run("INSERT INTO trk_issues(task_id,repo,number,url,state,remote_title,synced_at) VALUES(?,?,?,?,?,?,?)",
      { t1.id, "o/r", 12, "https://github.com/o/r/issues/12", "OPEN", "[T-1] Fix the login flow", os.time() })
    print("seeded")
  ]])
  ck(code == 0 and out:find("seeded", 1, true), "tracker seeded [" .. F.oneline(out) .. "]")
  F.start_model({ { text = "on it" } })
  if not F.start_serve() then return end

  -- ---- the picker's list ----
  local s, b = F.http("GET", "/tracker/tasks?project=T")
  eq(s, 200, "GET /tracker/tasks")
  eq(#(b.tasks or {}), 3, "three tickets")
  s, b = F.http("GET", "/tracker/tasks?project=T&open=1")
  eq(#(b.tasks or {}), 2, "?open=1 leaves the closed one out")
  eq(b.tasks and b.tasks[1] and b.tasks[1].key, "T-1", "T-1 first")
  s = F.http("GET", "/tracker/tasks?status=nonsense")
  eq(s, 400, "an unknown status is 400")

  -- ---- #5876: POST /threads {task_key} ----
  s, b = F.http("POST", "/threads", { repo = F.repo, task_key = "T-1", run = true, approvals = "headless" })
  eq(s, 201, "POST /threads {task_key} is 201 [" .. F.oneline(json.encode(b)) .. "]")
  local t = type(b) == "table" and b.thread or {}
  eq(t.branch, "t-1-fix-the-login-flow", "the branch is t-1-<slug>")
  eq(t.task_key, "T-1", "the row carries task_key")
  eq(t.title, "Fix the login flow", "the thread is named after the ticket")
  eq(t.issue and t.issue.number, 12, "the ticket's GitHub issue is linked")
  ck(t.cwd and git(t.cwd, "rev-parse --abbrev-ref HEAD") == "t-1-fix-the-login-flow", "the worktree is on that branch")
  local seed = type(b.seed) == "string" and b.seed or ""
  ck(seed:find("Fix the login flow", 1, true), "the seed has the title")
  ck(seed:find("Safari", 1, true), "the seed has the description")
  ck(seed:find("clicking login opens the form", 1, true) and seed:find("a test covers the Safari path", 1, true),
    "the seed has every criterion")
  ck(b.turn ~= nil, "run: the seed went as the first turn")
  s, b = F.http("GET", "/threads")
  local row
  for _, r in ipairs(s == 200 and b.threads or {}) do if r.id == t.id then row = r end end
  eq(row and row.task_key, "T-1", "GET /threads rows carry task_key")
  -- the model got the criteria
  local got = F.wait_for(function()
    local sent = F.read(F.reqlog) or ""
    return sent:find("a test covers the Safari path", 1, true) and sent
  end, 200)
  ck(got, "the first prompt reached the model with the criteria")

  -- ---- Fixes #12 on its PR ----
  F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. t.id)
    return s2 == 200 and b2.thread.active_turn == json.null
  end, 200)
  F.write(t.cwd .. "/login.txt", "fixed\n")
  s, b = F.http("POST", "/threads/" .. t.id .. "/commit", { message = "fix login", confirm = true })
  local op = F.wait_op("/threads/" .. t.id .. "/ops/" .. (b.op and b.op.id or "x"))
  eq(op and op.state, "done", "commit done [" .. F.oneline(op and op.error) .. "]")
  s, b = F.http("POST", "/threads/" .. t.id .. "/pr", { confirm = true })
  op = F.wait_op("/threads/" .. t.id .. "/ops/" .. (b.op and b.op.id or "x"))
  eq(op and op.state, "done", "pr opened [" .. F.oneline(op and op.error) .. "]")
  ck((F.read(F.D .. "/calls.log") or ""):find("Fixes #12", 1, true), "the PR body says Fixes #12")

  -- ---- refusals and the CLI ----
  s = F.http("POST", "/threads", { repo = F.repo, task_key = "T-99" })
  eq(s, 404, "an unknown ticket is 404")
  s = F.http("POST", "/threads", { repo = F.repo, task_key = "not a key; rm" })
  eq(s, 400, "a malformed key is 400")
  s = F.http("POST", "/threads", { repo = F.repo, task_key = "T-1" })
  eq(s, 409, "T-1's branch exists: 409")
  local o, c = F.cli("start --task T-2 --json")
  eq(c, 0, "thread start --task T-2 exits 0 [" .. F.oneline(o) .. "]")
  local okj, cb = pcall(json.decode, o)
  eq(okj and cb.thread and cb.thread.branch, "t-2-second-ticket", "the CLI thread is on t-2-second-ticket")
  eq(okj and cb.thread and cb.thread.task_key, "T-2", "and carries T-2")
end, debug.traceback)

F.finish(result_ok, err)
