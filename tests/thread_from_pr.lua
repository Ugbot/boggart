-- tests/thread_from_pr.lua -- a thread on an existing pull request (BMUX-200)
-- over real HTTP and the CLI, with a fake gh and a bare origin
-- (tests/serve_fixture.lua).
--
--   * `boggart thread start --pr 42` opens a worktree on PR 42's head branch
--     at its fetched head sha and links PR 42 (#6223); base_sha is the merge
--     base with origin/main, so the thread's diff is the PR's change
--   * a commit there, then POST /threads/:id/pr: the push updates the PR's
--     branch on the remote (#6224), the op answers with PR 42's link and gh
--     pr create never runs
--   * refused: a PR from a fork (403), a merged PR (409), a head whose local
--     branch already exists (409), a PR with main as its head (403), the same
--     PR opened twice at once (409 busy) or with base/branch given (400)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_from_pr")
local ck, eq, q, git = F.ck, F.eq, F.q, F.git

local result_ok, err = xpcall(function()
  -- the PR's head: a branch on origin only
  F.sh(F.G .. "checkout -q -b feat/pr-42")
  F.write(F.repo .. "/b.txt", "pr work\n")
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m 'pr work'")
  F.sh(F.G .. "push -q origin feat/pr-42")
  local head = git(F.repo, "rev-parse HEAD")
  F.sh(F.G .. "checkout -q main"); F.sh(F.G .. "branch -q -D feat/pr-42")
  -- main moves on after the PR branched: base_sha must be the merge base
  local mb = git(F.repo, "rev-parse main")
  F.write(F.repo .. "/c.txt", "main moved\n")
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m 'main moved'"); F.sh(F.G .. "push -q origin main")

  local function view(t)
    local v = { number = 42, url = "https://github.com/o/r/pull/42", state = "OPEN", title = "Add b",
      headRefName = "feat/pr-42", headRefOid = head, baseRefName = "main", isCrossRepository = false }
    for k, x in pairs(t or {}) do v[k] = x end
    F.write(F.D .. "/view.json", json.encode(v))
  end
  view()

  F.start_model()
  if not F.start_serve() then return end

  -- ---- #6223: thread start --pr 42 ----
  local o, c = F.cli("start --pr 42 --json")
  eq(c, 0, "thread start --pr 42 exits 0 [" .. F.oneline(o) .. "]")
  local okj, body = pcall(json.decode, o)
  local t = okj and type(body) == "table" and body.thread or {}
  eq(t.branch, "feat/pr-42", "the thread is on the PR's head branch")
  eq(git(t.cwd or "/nonexistent", "rev-parse HEAD"), head, "its worktree is at the PR head sha")
  eq(t.base, "main", "its base is the PR's base branch")
  eq(t.base_sha, mb, "base_sha is the merge base with origin/main")
  local prs = type(t.prs) == "table" and t.prs or {}
  eq(#prs, 1, "one PR linked")
  eq(prs[1] and prs[1].number, 42, "PR 42 is linked")
  eq(prs[1] and prs[1].head, "feat/pr-42", "the link names the head")
  eq(git(t.cwd or "/nonexistent", "rev-parse --abbrev-ref @{upstream}"), "origin/feat/pr-42",
    "the branch tracks origin/feat/pr-42")
  ck((F.read(F.D .. "/calls.log") or ""):find("pr view 42 --json", 1, true), "gh pr view 42 --json ran")

  -- the row as GET /threads lists it
  local s, b = F.http("GET", "/threads")
  local row
  for _, r in ipairs(s == 200 and b.threads or {}) do if r.id == t.id then row = r end end
  ck(row ~= nil, "GET /threads lists the PR thread")
  eq(row and row.prs and row.prs[1] and row.prs[1].number, 42, "the row carries PR 42")

  -- the diff against base_sha is the PR's change (b.txt), not main's c.txt
  local ds, d = F.http("GET", "/threads/" .. t.id .. "/diff?format=stat")
  local dtext = F.oneline(json.encode(d))
  ck(ds == 200 and dtext:find("b.txt", 1, true) and not dtext:find("c.txt", 1, true),
    "the thread diff is the PR's change [" .. dtext:sub(1, 300) .. "]")

  -- ---- #6224: a push from the thread updates the PR ----
  F.write(t.cwd .. "/b.txt", "pr work, revised\n")
  s, b = F.http("POST", "/threads/" .. t.id .. "/commit", { message = "revise b", confirm = true })
  eq(s, 202, "commit accepted")
  local op = F.wait_op("/threads/" .. t.id .. "/ops/" .. (b.op and b.op.id or "x"))
  eq(op and op.state, "done", "commit done [" .. F.oneline(op and op.error) .. "]")
  local new = git(t.cwd, "rev-parse HEAD")
  s, b = F.http("POST", "/threads/" .. t.id .. "/pr", { confirm = true })
  eq(s, 202, "POST /pr accepted")
  op = F.wait_op("/threads/" .. t.id .. "/ops/" .. (b.op and b.op.id or "x"))
  eq(op and op.state, "done", "pr op done [" .. F.oneline(op and op.error) .. "]")
  local r = op and op.result or {}
  eq(r.url, "https://github.com/o/r/pull/42", "the op answers with PR 42's link")
  eq(r.existing, true, "an existing PR")
  eq(git(F.origin, "rev-parse refs/heads/feat/pr-42"), new, "origin's feat/pr-42 is the new commit")
  ck(not (F.read(F.D .. "/calls.log") or ""):find("pr create", 1, true), "gh pr create never ran")
  eq(git(F.origin, "for-each-ref --format='%(refname)' refs/heads/boggart"), "", "no new branch on origin")
  local function views()
    local n = 0
    for _ in ((F.read(F.D .. "/calls.log") or "") .. "\n"):gmatch("pr view [^\n]*\n") do n = n + 1 end
    return n
  end
  ck(views() >= 2, "the PR's state was read again before the push")

  -- PR 42 merged upstream with no poll in between: the next PR from the
  -- thread reads that, keeps it, and opens a new pull request
  view({ state = "MERGED" })
  F.write(F.D .. "/create.url", "https://github.com/o/r/pull/43\n")
  F.write(t.cwd .. "/b.txt", "after the merge\n")
  s, b = F.http("POST", "/threads/" .. t.id .. "/commit", { message = "after merge", confirm = true })
  op = F.wait_op("/threads/" .. t.id .. "/ops/" .. (b.op and b.op.id or "x"))
  eq(op and op.state, "done", "commit after the merge [" .. F.oneline(op and op.error) .. "]")
  s, b = F.http("POST", "/threads/" .. t.id .. "/pr", { confirm = true })
  eq(s, 202, "POST /pr after the merge accepted")
  op = F.wait_op("/threads/" .. t.id .. "/ops/" .. (b.op and b.op.id or "x"))
  eq(op and op.state, "done", "pr op after the merge done [" .. F.oneline(op and op.error) .. "]")
  r = op and op.result or {}
  eq(r.url, "https://github.com/o/r/pull/43", "a new PR is opened")
  eq(r.existing, nil, "not reported as existing")
  ck((F.read(F.D .. "/calls.log") or ""):find("pr create", 1, true), "gh pr create ran")
  s, b = F.http("GET", "/threads/" .. t.id)
  local states = {}
  for _, p in ipairs(s == 200 and b.thread and b.thread.prs or {}) do states[p.number] = p.state end
  eq(states[42], "merged", "PR 42 is kept as merged")
  eq(states[43], "open", "PR 43 is linked open")
  F.write(F.D .. "/create.url", "https://github.com/o/r/pull/7\n")  -- the default again

  -- ---- refusals ----
  local function open_pr(n)
    local s2, b2 = F.http("POST", "/threads", { repo = F.repo, pr = n })
    if s2 ~= 202 then return nil, s2, b2 end
    return F.wait_op("/threads/open/" .. b2.op.id), s2, b2
  end
  view({ isCrossRepository = true })
  local op2 = open_pr(42)
  eq(op2 and op2.code, "forbidden", "a PR from a fork is refused")
  o, c = F.cli("start --pr 42")
  eq(c, 4, "the CLI exits 4 (refused) for a fork")
  view({ state = "MERGED" })
  op2 = open_pr(42)
  eq(op2 and op2.code, "conflict", "a merged PR is refused")
  ck(op2 and tostring(op2.error):find("merged", 1, true), "the refusal says merged")
  view()
  op2 = open_pr(42)
  eq(op2 and op2.code, "conflict", "the head's local branch exists (the first thread): conflict")
  view({ headRefName = "main", headRefOid = mb })
  op2 = open_pr(42)
  eq(op2 and op2.code, "forbidden", "a PR with main as its head is refused")
  view({ headRefName = "-x" })
  op2 = open_pr(42)
  eq(op2 and op2.code, "bad_request", "a head that reads as an option is refused")
  s = F.http("POST", "/threads", { repo = F.repo, pr = 42, base = "main" })
  eq(s, 400, "pr with base is 400")
  s = F.http("POST", "/threads", { repo = F.repo, pr = 42, issue = 7 })
  eq(s, 400, "pr and issue together is 400")
  s = F.http("POST", "/threads", { repo = F.repo, pr = "42" })
  eq(s, 400, "pr must be a number")
  -- the same PR twice at once: the second is busy while gh is slow
  view()
  F.write(F.D .. "/view.sleep", "1")
  local sa, ba = F.http("POST", "/threads", { repo = F.repo, pr = 42 })
  local sb, bb = F.http("POST", "/threads", { repo = F.repo, pr = 42 })
  eq(sa, 202, "first open accepted")
  eq(sb, 409, "the same PR opened again meanwhile is busy")
  local hs = F.http("GET", "/health")
  eq(hs, 200, "the serve answers while gh is slow")
  if sa == 202 then F.wait_op("/threads/open/" .. ba.op.id) end
  F.sh("rm -f " .. q(F.D .. "/view.sleep"))
end, debug.traceback)

F.finish(result_ok, err)
