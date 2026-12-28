-- tests/thread_pr_routes.lua -- a thread's PR, CI checks and merge over real
-- HTTP (BMUX-46, BMUX-199, BMUX-201): `boggart serve` on TCP, a scratch
-- repository with a bare origin, the stand-in Messages API and a fake gh
-- (tests/fixtures/fake_gh.sh).
--
--   * POST /threads/:id/pr opens PR #7; the poll reads it (a failing lint
--     check) without being asked: GET /threads/:id/pr and the thread row carry
--     it, and thread:pr_status is in the event log
--   * a slow gh never blocks the serve: /health answers while it runs
--   * watch on: the failing check reaches the agent as a turn naming the check
--     with its log tail (a token in the log is redacted), once per failure
--   * POST /threads/:id/pr/fix sends it on request (op result names the turn)
--   * the CLI: `thread pr status` and `thread pr checks` (exit 1: a check fails)
--   * POST /threads/:id/merge: refused with failing checks; force with a wrong
--     sha is head_moved and gh pr merge never runs; green, it merges with
--     --match-head-commit, thread:pr_merged is logged and cleanup removes the
--     worktree and branch (state landed)
--   * a thread with no PR: GET /pr has pr null, merge is 404
--   * review feedback (BMUX-333): a comment on the PR appears in the thread's
--     events once and on GET /pr; with the watch on a new review goes to the
--     agent as a turn
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
local json = require("json")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix) then
  io.write("thread_pr_routes: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL thread_pr_routes: " .. tool .. " is required and was not found on PATH\n")
    os.exit(1)
  end
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function shc(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\""); local s = p:read("a"); p:close()
  local body, code = s:match("^(.-)::(%d+)%s*$")
  return body or s, tonumber(code)
end
-- stdout only: anything logged on stderr (a connected extension's banner)
-- must not reach a JSON parse
local function shout(cmd)
  local p = io.popen(cmd .. " 2>/dev/null; echo \"::$?\""); local s = p:read("a"); p:close()
  local body, code = s:match("^(.-)::(%d+)%s*$")
  return body or s, tonumber(code)
end
local function sleep(s) os.execute("sleep " .. s) end

local cwd = (io.popen("pwd"):read("l"))
math.randomseed(os.time())
local root = string.format("/tmp/t15-pr-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh"); sys.mkdir_p(root .. "/gh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local D = root .. "/gh"
local env = string.format("env -u BOGGART_SERVE_TOKEN HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=deny ANTHROPIC_API_KEY=test-key "
  .. "BOGGART_GH=%q FAKEGH_DIR=%q BOGGART_PR_POLL_TICK_S=0.2 BOGGART_PR_POLL_MIN_S=1",
  root .. "/home", root .. "/bh", cwd .. "/tests/fixtures/fake_gh.sh", D)

local origin, repo = root .. "/origin.git", root .. "/repo"
sh("git init -q --bare -b main " .. q(origin))
sh("git init -q -b main " .. q(repo))
local G = "git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
write_file(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")
sh(G .. "remote add origin " .. q(origin)); sh(G .. "push -q -u origin main"); sh(G .. "remote set-head origin main")

local reqlog = root .. "/requests.jsonl"
-- the commit's message and the PR's title and body are written by the model
-- when the caller gives none (BMUX-193). Each reply is keyed by the prompt it
-- answers, not by arrival order: under a loaded ctest another call (a retry,
-- a turn) can reach the stand-in first and took the commit's reply (BTEST-35).
-- The commit prompt opens with the repository's recent subjects, the PR
-- prompt with the thread; anything else (the CI and review turns) is default.
write_file(root .. "/script.json", json.encode({
  routes = {
    { match = "RECENT SUBJECTS IN THIS REPOSITORY:", ["repeat"] = true,
      replies = { { text = "Add b so the thing is fixed" } } },
    { match = "THREAD: fix the thing", ["repeat"] = true,
      replies = { { text = "Fix the thing by adding b\n\nThe thing needed a b file; this adds one." } } },
  },
  default = { { text = "looking at the lint failure" } } }))
local srv = io.popen(string.format("python3 %q %q 150 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", reqlog, root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local pid, base, token, out
local function stop_serve()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 80 and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) do sleep(0.1); waited = waited + 1 end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  pid = nil
end

local function start_serve()
  out = root .. "/serve.log"
  local p = io.popen(string.format("(cd %q && exec %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, bin, out), "r")
  pid = tonumber(p:read("l")); p:close()
  local waited = 0
  while waited < 600 do
    local log = read_file(out) or ""
    base = log:match("serving on (http://127%.0%.0%.1:%d+)")
    token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
    if base and token then break end
    sleep(0.1); waited = waited + 1
  end
  return ck(base and token, "serve came up [" .. oneline(read_file(out)) .. "]")
end

local function http(method, path, body, maxt)
  local auth = "-H " .. q("Authorization: Bearer " .. token)
  local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(body))) or ""
  local raw = sh(string.format("curl -s --max-time %d -X %s %s %s -w '\\n%%{http_code}' %s",
    maxt or 60, method, auth, data, q(base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end

-- Waits and curls are sized for a loaded machine (ctest -j8 beside an outside
-- VM): a 10 s curl or 20 s of polls ran out there with nothing wrong, and a
-- DELETE that checkpoints, removes a worktree and drops refs needs more
-- (BTEST-40). They bound only a failure; a passing run is no slower.
local function wait_for(pred, tries)
  for _ = 1, math.max(tries or 600, 600) do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
  return nil
end

local function wait_op(id, op)
  return wait_for(function()
    local s, b = http("GET", "/threads/" .. id .. "/ops/" .. op.id)
    return s == 200 and b.op.state ~= "running" and b.op
  end, 300)
end

local function events(id)
  local s, b = http("GET", "/threads/" .. id .. "/events/log?since=0")
  local names = {}
  for _, e in ipairs(s == 200 and b.events or {}) do names[#names + 1] = e end
  return names
end
local function count_event(id, name)
  local n = 0
  for _, e in ipairs(events(id)) do if e.event == name then n = n + 1 end end
  return n
end
local function git(dir, args) return (sh("git -C " .. q(dir) .. " " .. args):gsub("%s+$", "")) end

local LINT = { __typename = "CheckRun", name = "lint", status = "COMPLETED", conclusion = "FAILURE",
  detailsUrl = "https://github.com/o/r/actions/runs/11/job/112", workflowName = "ci" }
local BUILD = { __typename = "CheckRun", name = "build", status = "COMPLETED", conclusion = "SUCCESS",
  detailsUrl = "https://github.com/o/r/actions/runs/11/job/111", workflowName = "ci" }

local result_ok, err = xpcall(function()
  if not start_serve() then return end

  -- a thread with one commit, PR opened through the fake gh
  local s, b = http("POST", "/threads", { repo = repo, title = "fix the thing", base = "main" })
  eq(s, 201, "POST /threads")
  local A = type(b) == "table" and b.thread or {}
  write_file(A.cwd .. "/b.txt", "b\n")
  -- another conversation's call reaches the model first, as one can under
  -- load: the commit and the PR must still get their own replies (BTEST-35)
  sh(string.format("curl -s --max-time 60 -X POST -H 'content-type: application/json' --data-binary %s "
    .. "http://127.0.0.1:%d/v1/messages >/dev/null",
    q(json.encode({ model = "claude-test-local", max_tokens = 16, stream = true,
      messages = { { role = "user", content = "another thread's turn, arriving first" } } })), mport or 0))
  -- no message: the model writes it from the diff (BMUX-193 #6209)
  s, b = http("POST", "/threads/" .. A.id .. "/commit", { confirm = true })
  eq(s, 202, "commit accepted")
  local op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.state, "done", "commit done [" .. oneline(op and op.error) .. "]")
  eq(git(A.cwd, "log -1 --format=%s"), "Add b so the thing is fixed", "#6209 the commit subject is the model's")
  ck((read_file(reqlog) or ""):find("b.txt", 1, true), "#6209 the model was shown the diff")
  local head = git(A.cwd, "rev-parse HEAD")
  local function view(o)
    o = o or {}
    write_file(D .. "/view.json", json.encode({ number = 7, url = "https://github.com/o/r/pull/7",
      state = o.state or "OPEN", isDraft = false, reviewDecision = "APPROVED", mergeable = "MERGEABLE",
      mergeStateStatus = "CLEAN", headRefName = A.branch, headRefOid = head, baseRefName = "main",
      statusCheckRollup = o.checks or { BUILD, LINT }, comments = o.comments, reviews = o.reviews }))
  end
  view()
  write_file(D .. "/runlog.txt", "lint\tsrc/x.lua:3: unused variable 'y'\nlint\tGH_TOKEN=ghp_LEAKED999\n"
    .. "lint\tError: Process completed with exit code 1.\n")
  s, b = http("POST", "/threads/" .. A.id .. "/pr", { confirm = true })
  eq(s, 202, "POST /pr accepted")
  op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.state, "done", "PR opened [" .. oneline(op and op.error) .. "]")
  -- no title or body: the model's go to gh (BMUX-193 #6210)
  local create = (read_file(D .. "/calls.log") or ""):match("pr create[^\n]*\n?[^\n]*") or ""
  ck(create:find("--title Fix the thing by adding b --body", 1, true),
    "#6210 gh pr create got the generated title [" .. oneline(create) .. "]")
  ck(create:find("The thing needed a b file; this adds one.", 1, true), "#6210 and the generated body")
  eq(op and type(op.result) == "table" and op.result.title, "Fix the thing by adding b", "the op names the title")

  -- ---- the poll reads the PR without being asked (BMUX-46) ----
  local pr = wait_for(function()
    local s2, b2 = http("GET", "/threads/" .. A.id .. "/pr")
    return s2 == 200 and type(b2.pr) == "table" and b2.pr.summary and b2.pr.summary.failed == 1 and b2
  end, 100)
  ck(pr, "the poll read PR #7 with its failing check")
  if pr then
    eq(pr.pr.number, 7, "GET /pr number"); eq(pr.pr.state, "open", "GET /pr state")
    eq(pr.pr.summary.state, "failure", "GET /pr checks failure")
    eq(pr.pr.summary.failing[1], "lint", "the failing check is named")
    eq(pr.watch, false, "watch is off by default")
    ck(type(pr.poll) == "table" and pr.poll.state == "polling", "the poll is scheduled")
  end
  s, b = http("GET", "/threads/" .. A.id)
  local t = s == 200 and b.thread or {}
  eq(type(t.pr) == "table" and t.pr.checks.failed, 1, "the thread row carries the PR's checks")
  ck(count_event(A.id, "thread:pr_status") >= 1, "thread:pr_status is in the event log")

  -- ---- a slow gh never blocks the serve ----
  write_file(D .. "/view.sleep", "3")
  s, b = http("POST", "/threads/" .. A.id .. "/pr/refresh", {})
  eq(s, 202, "refresh accepted while gh is slow")
  local t0 = os.time()
  local hs = http("GET", "/health", nil, 2)
  eq(hs, 200, "/health answers while gh runs")
  ck(os.time() - t0 <= 2, "and answers at once")
  if s == 202 then wait_op(A.id, b.op) end
  os.remove(D .. "/view.sleep")

  -- ---- the CLI ----
  local cli = string.format("%s %q thread --url %s --token %s ", env, bin, base, token)
  local o1, c1 = shc(cli .. "pr status " .. A.id)
  eq(c1, 0, "thread pr status exits 0 [" .. oneline(o1) .. "]")
  ck(o1:find("#7 open", 1, true) and o1:find("lint", 1, true) and o1:find("1 failed", 1, true),
    "pr status names the PR and the failing check: " .. oneline(o1))
  local o2, c2 = shc(cli .. "pr checks " .. A.id)
  eq(c2, 1, "thread pr checks exits 1 when a check fails")
  ck(o2:find("fail%s+lint") and o2:find("pass%s+build"), "pr checks lists each check: " .. oneline(o2))
  local o3, c3 = shout(cli .. "--json pr status --cached " .. A.id)
  eq(c3, 0, "pr status --cached --json")
  local okj, j3 = pcall(json.decode, o3)
  eq(okj and type(j3) == "table" and type(j3.pr) == "table" and j3.pr.number, 7, "--json carries the status")

  -- ---- watch: the failure goes to the agent once (BMUX-199 #6221) ----
  s, b = http("POST", "/threads/" .. A.id .. "/pr/watch", { on = true })
  eq(s, 200, "watch on")
  local sent = wait_for(function() return count_event(A.id, "thread:pr_fix_sent") >= 1 end, 100)
  ck(sent, "the watch sent the failing check to the agent")
  local got = wait_for(function()
    local log = read_file(reqlog) or ""
    return log:find("CI failed on pull request #7", 1, true) and log
  end, 100)
  ck(got and got:find("lint", 1, true) and got:find("unused variable", 1, true),
    "the turn's prompt names the check and carries its log")
  ck(got and not got:find("ghp_LEAKED999", 1, true), "the token in the log never reaches the model")
  wait_for(function()
    local s2, b2 = http("GET", "/threads/" .. A.id)
    return s2 == 200 and b2.thread.active_turn == json.null
  end, 200)
  sleep(2.5)
  eq(count_event(A.id, "thread:pr_fix_sent"), 1, "the same failure at the same head is sent once")
  http("POST", "/threads/" .. A.id .. "/pr/watch", { on = false })

  -- ---- fix on request ----
  s, b = http("POST", "/threads/" .. A.id .. "/pr/fix", { checks = { "lint" } })
  eq(s, 202, "POST /pr/fix accepted")
  op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.state, "done", "fix op done [" .. oneline(op and op.error) .. "]")
  ck(op and type(op.result) == "table" and type(op.result.turn) == "table", "the fix op names its turn")
  wait_for(function()
    local s2, b2 = http("GET", "/threads/" .. A.id)
    return s2 == 200 and b2.thread.active_turn == json.null
  end, 200)

  -- ---- review feedback reaches the thread, and watched, the agent (BMUX-333) ----
  local C1 = { id = "IC_1", author = { login = "rev" }, body = "Please rename y to count",
    createdAt = "2026-12-20T10:00:00Z", url = "https://github.com/o/r/pull/7#issuecomment-1" }
  view({ comments = { C1 } })
  s, b = http("POST", "/threads/" .. A.id .. "/pr/refresh")
  op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.state, "done", "refresh with a review comment")
  local function comment_events()
    local out = {}
    for _, e in ipairs(events(A.id)) do if e.event == "thread:pr_comment" then out[#out + 1] = e end end
    return out
  end
  local ce = wait_for(function() local c = comment_events(); return #c >= 1 and c end, 50) or {}
  eq(#ce, 1, "the review comment appears in the thread's events")
  local cdata = ce[1] and ce[1].data or {}
  eq(type(cdata.comment) == "table" and cdata.comment.body, "Please rename y to count", "with its text")
  eq(type(cdata.comment) == "table" and cdata.comment.author, "rev", "and its author")
  s, b = http("GET", "/threads/" .. A.id .. "/pr")
  ck(s == 200 and type(b.pr) == "table" and type(b.pr.feedback) == "table" and b.pr.feedback[1]
    and b.pr.feedback[1].id == "IC_1", "GET /pr carries the feedback")
  s, b = http("POST", "/threads/" .. A.id .. "/pr/refresh")
  op = s == 202 and wait_op(A.id, b.op)
  sleep(0.5)
  eq(#comment_events(), 1, "the same comment is shown once")
  -- watched: a new review goes to the agent as a turn
  s = http("POST", "/threads/" .. A.id .. "/pr/watch", { on = true })
  eq(s, 200, "watch on for feedback")
  view({ comments = { C1 }, reviews = { { id = "PRR_2", author = { login = "lead" }, body = "Also add a test",
    state = "CHANGES_REQUESTED", submittedAt = "2026-12-20T11:00:00Z" } } })
  s, b = http("POST", "/threads/" .. A.id .. "/pr/refresh")
  op = s == 202 and wait_op(A.id, b.op)
  local fed = wait_for(function()
    local log = read_file(reqlog) or ""
    return log:find("New review feedback on pull request #7", 1, true) and log
  end, 100)
  ck(fed and fed:find("Also add a test", 1, true), "the new review reached the agent as a turn")
  ck(fed and select(2, fed:gsub("Please rename y to count", "")) == 0 or false,
    "the comment shown before the watch is not sent again")
  ck(wait_for(function() return count_event(A.id, "thread:pr_feedback_sent") == 1 end, 50),
    "thread:pr_feedback_sent once")
  wait_for(function()
    local s2, b2 = http("GET", "/threads/" .. A.id)
    return s2 == 200 and b2.thread.active_turn == json.null
  end, 200)
  http("POST", "/threads/" .. A.id .. "/pr/watch", { on = false })

  -- ---- perm decides the merge route (BMUX-201 #6226, BMUX-274, BMUX-275) ----
  -- the serve reads its rules at start, so each rule is a restart
  local function with_rule(verdict)
    stop_serve()
    sys.mkdir_p(root .. "/bh/lua/events")
    write_file(root .. "/bh/lua/events/rules.lua",
      string.format("require('perm').rules = { bash = { ['gh pr merge*'] = '%s' } }\n", verdict))
    write_file(out, "")
    return start_serve()
  end
  if not with_rule("deny") then return end
  s, b = http("POST", "/threads/" .. A.id .. "/merge", { confirm = true })
  eq(s, 403, "a bash deny on gh pr merge* refuses the merge route even with confirm")
  if not with_rule("ask") then return end
  s, b = http("POST", "/threads/" .. A.id .. "/merge", {})
  eq(s, 428, "under ask, a merge without confirm is 428"); eq(type(b) == "table" and b.code, "confirm_required", "and says so")
  if not with_rule("allow") then return end
  s, b = http("POST", "/threads/" .. A.id .. "/merge", { force = true })
  eq(s, 428, "with gh pr merge* allowed, a forced merge past failing checks still asks")
  ck(type(b) == "table" and tostring(b.error):find("force", 1, true), "and says it is the force")
  ck(read_file(D .. "/merge.log") == nil, "no merge ran for any of them")
  cli = string.format("%s %q thread --url %s --token %s ", env, bin, base, token)

  -- ---- merge (BMUX-201) ----
  s, b = http("POST", "/threads/" .. A.id .. "/merge", { method = "octopus", confirm = true })
  eq(s, 400, "an unknown method is 400")
  s, b = http("POST", "/threads/" .. A.id .. "/merge", { confirm = true })
  eq(s, 202, "merge accepted")
  op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.code, "checks_failed", "failing checks refuse the merge")
  s, b = http("POST", "/threads/" .. A.id .. "/merge", { confirm = true, force = true, sha = "deadbeef12" })
  op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.code, "head_moved", "a reviewed sha that is not the PR head is head_moved")
  ck(read_file(D .. "/merge.log") == nil, "gh pr merge never ran")
  local o4, c4 = shc(cli .. "merge " .. A.id .. " --yes")
  eq(c4, 5, "thread merge with failing checks exits 5 (conflict) [" .. oneline(o4) .. "]")
  ck(o4:find("--force", 1, true), "and says how to merge anyway")
  view({ checks = { BUILD } })
  s, b = http("POST", "/threads/" .. A.id .. "/merge", { cleanup = true })
  eq(s, 202, "green merge accepted, with no confirm under the allow rule")
  op = s == 202 and wait_op(A.id, b.op)
  eq(op and op.state, "done", "merged [" .. oneline(op and op.error) .. "]")
  local r = op and type(op.result) == "table" and op.result or {}
  eq(r.merged, true, "the result says merged")
  ck((read_file(D .. "/merge.log") or ""):find("--squash --match-head-commit " .. head, 1, true),
    "gh pr merge --squash --match-head-commit <head>: " .. oneline(read_file(D .. "/merge.log")))
  ck(type(r.cleanup) == "table" and r.cleanup.state == "landed", "cleanup ran after the merge: "
    .. oneline(json.encode(r.cleanup or {})))
  eq(sys.stat(A.cwd), nil, "the worktree is gone")
  eq(git(repo, "rev-parse --verify -q refs/heads/" .. A.branch), "", "the branch is deleted")
  eq(count_event(A.id, "thread:pr_merged"), 1, "thread:pr_merged is logged once")
  s, b = http("GET", "/threads/" .. A.id .. "/pr")
  eq(s == 200 and b.pr.state, "merged", "GET /pr says merged")

  -- ---- a thread with no PR ----
  s, b = http("POST", "/threads", { repo = repo, title = "no pr", base = "main" })
  local B = type(b) == "table" and b.thread or {}
  s, b = http("GET", "/threads/" .. B.id .. "/pr")
  eq(s, 200, "GET /pr with no PR"); eq(b.pr, json.null, "pr is null")
  s, b = http("POST", "/threads/" .. B.id .. "/merge", { confirm = true })
  eq(s, 404, "merge with no PR is 404")
  s, b = http("POST", "/threads/" .. B.id .. "/pr/fix", {})
  eq(s, 404, "fix with no PR is 404")

  -- ---- a PR opened outside Boggart on the thread's branch (BMUX-198 #6220) ----
  write_file(B.cwd .. "/c.txt", "c\n")
  s, b = http("POST", "/threads/" .. B.id .. "/commit", { message = "add c", confirm = true })
  if s == 202 then wait_op(B.id, b.op) end
  write_file(D .. "/view.json", json.encode({ number = 8, url = "https://github.com/o/r/pull/8", state = "OPEN",
    isDraft = false, reviewDecision = "", mergeable = "MERGEABLE", headRefName = B.branch,
    headRefOid = git(B.cwd, "rev-parse HEAD"), baseRefName = "main", statusCheckRollup = { BUILD } }))
  git(B.cwd, "push -q origin " .. q(B.branch))      -- not through the serve
  local function row_of(id)
    local s2, b2 = http("GET", "/threads")
    for _, r2 in ipairs(s2 == 200 and b2.threads or {}) do if r2.id == id then return r2 end end
  end
  local found = wait_for(function() local r2 = row_of(B.id); return r2 and r2.prs[1] and r2 end)
  eq(found and found.prs[1].number, 8, "#6220 the poll links the PR opened outside; GET /threads shows its number")
  s, b = http("POST", "/threads/" .. B.id .. "/links/unlink", {})
  eq(s, 400, "unlink names a PR")
  s, b = http("POST", "/threads/" .. B.id .. "/links/unlink", { number = 9 })
  eq(s, 404, "a PR that is not linked is 404")
  s, b = http("POST", "/threads/" .. B.id .. "/links/unlink", { number = 8 })
  eq(s, 200, "#6220 unlink"); eq(type(b) == "table" and type(b.prs) == "table" and #b.prs, 0, "no PR left on the thread")
  -- a read by branch finds PR 8 again and leaves it off
  s, b = http("POST", "/threads/" .. B.id .. "/pr/refresh")
  op = s == 202 and wait_op(B.id, b.op)
  eq(op and op.code, "not_found", "a refresh does not link it again [" .. oneline(op and op.error) .. "]")
  local rb = row_of(B.id)
  ck(rb and #rb.prs == 0 and rb.pr == json.null, "#6220 the row has no PR")
  eq(count_event(B.id, "thread:pr_unlinked"), 1, "thread:pr_unlinked is logged")
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  sh("rm -rf " .. q(root))
  io.write("ok  thread_pr_routes: PR status poll, slow gh, watch and fix, CLI, merge guards, merge + cleanup\n")
  os.exit(0)
end
io.write(string.format("FAIL thread_pr_routes: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
