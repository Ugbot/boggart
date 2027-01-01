-- thread_pr.lua -- a thread's PR after it is opened (lua/threadpr.lua), against
-- a throwaway repo with a bare origin and a fake gh (tests/fixtures/fake_gh.sh):
--   checks    gh's statusCheckRollup (check runs and commit statuses) becomes
--             pass|fail|pending|skipped with a summary (BMUX-46)
--   status    PR #7 with a failing check reads as open with checks failure;
--             no PR, or no gh at all, is an error code and never a crash
--   poll      two refreshes inside the interval make one gh call; 100 rows make
--             at most CALLS_PER_MIN calls in a minute; backoff doubles while
--             nothing changes and resets on a change; a merged PR stops; an idle
--             one expires at the deadline (BMUX-46 #5744/#5745, BMUX-199 #6222)
--   fix       the failing check's log tail, tokens redacted, names the check in
--             the follow-up prompt (BMUX-199 #6221)
--   merge     refusals (failing/pending checks, draft, conflicts, changes
--             requested; force past the soft ones), the head guard refuses
--             without calling gh pr merge, a merge passes --match-head-commit;
--             perm decides `gh pr merge` (deny refuses, ask needs confirm)
--             (BMUX-201 #6225/#6226)
--   feedback  gh pr view's comments and reviews become the status's feedback
--             (redacted, the agent's own replies left out); ingest returns each
--             once; pr_comments reads the line comments too and pr_reply posts
--             (a PR comment, or a reply in a line comment's thread), behind perm
--             (BMUX-333)
-- Skips (77) when git is not on PATH.
local uv = require("uv")
local F = dofile("tests/thread_fixture.lua")("thread_pr")
local ok, eq, sh, q, write, read = F.ok, F.eq, F.sh, F.q, F.write, F.read
local ts = require("threadstore")
local P = require("threadpr")
local T = require("threadops")
local json = require("json")

F.finish(xpcall(function()
  -- ---- checks and normalising ------------------------------------------------------------
  local rollup = {
    { __typename = "CheckRun", name = "build", status = "COMPLETED", conclusion = "SUCCESS",
      detailsUrl = "https://github.com/o/r/actions/runs/11/job/111", workflowName = "ci" },
    { __typename = "CheckRun", name = "lint", status = "COMPLETED", conclusion = "FAILURE",
      detailsUrl = "https://github.com/o/r/actions/runs/11/job/112", workflowName = "ci" },
    { __typename = "CheckRun", name = "docs", status = "COMPLETED", conclusion = "SKIPPED" },
    { __typename = "CheckRun", name = "e2e", status = "IN_PROGRESS", conclusion = "" },
    { __typename = "StatusContext", context = "ext/deploy", state = "ERROR", targetUrl = "https://ci.example/1" },
    { __typename = "StatusContext", context = "ext/ok", state = "SUCCESS" },
  }
  local checks, s = P.checks_of(rollup)
  eq(#checks, 6, "six checks")
  eq(s.passed, 2, "two passed"); eq(s.failed, 2, "two failed"); eq(s.pending, 1, "one pending")
  eq(s.skipped, 1, "one skipped"); eq(s.state, "failure", "a failure wins")
  eq(table.concat(s.failing, ","), "lint,ext/deploy", "failing names in order")
  local _, s2 = P.checks_of({}); eq(s2.state, "none", "no checks: none")
  local _, s3 = P.checks_of({ rollup[1], rollup[4] }); eq(s3.state, "pending", "pass + running: pending")

  -- ---- redaction -------------------------------------------------------------------------
  local r = P.redact("x ghp_ABCDEF123456 y github_pat_11AA_bb z Authorization: Bearer abc.def "
    .. "https://u:p4ss@github.com/o/r GH_TOKEN=s3cret API_SECRET: hunter2")
  ok(not r:find("ghp_ABC") and not r:find("github_pat_11") and not r:find("abc%.def")
    and not r:find("p4ss") and not r:find("s3cret") and not r:find("hunter2"), "tokens redacted: " .. r)

  -- ---- terminal control bytes gh passes on (BMUX-273) --------------------------------------
  -- CSI, an OSC ended by BEL, one ended by ST, a UTF-8 C1 CSI, a newline
  local EVIL = "\27[2J\27]52;c;cHduZWQ=\7\27]8;;https://evil.example/\27\\\xC2\x9B\n"
  local function dirty(s) return s:find("[%z\1-\31\127]") or s:find("\xC2[\x80-\x9F]") or s:find("cHduZWQ=", 1, true) end
  local ev = P.normalize({ number = 7, url = "https://github.com/o/r/pull/7" .. EVIL, state = "OPEN",
    headRefName = "feat" .. EVIL .. "x", baseRefName = "ma" .. EVIL .. "in", mergeable = "CONFLICTING",
    statusCheckRollup = {
      { name = "li" .. EVIL .. "nt", status = "COMPLETED", conclusion = "FAILURE" .. EVIL, workflowName = "c" .. EVIL .. "i",
        detailsUrl = "https://ci.example/1" .. EVIL },
      { context = "ext" .. EVIL, state = "ERROR", targetUrl = "https://ci.example/2" .. EVIL } } })
  for _, v in ipairs({ ev.url, ev.head, ev.base, ev.checks[1].name, ev.checks[1].conclusion, ev.checks[1].url,
      ev.checks[1].workflow, ev.checks[2].name, ev.checks[2].url, ev.summary.failing[1] or "\27" }) do
    ok(not dirty(v), "#273 no control bytes in a PR field: " .. string.format("%q", v))
  end
  eq(ev.checks[1].state, "fail", "#273 a failing check whose conclusion carries an escape still fails")
  local _, rwhy = P.merge_refusal(ev, {})
  ok(not dirty(rwhy), "#273 the refusal names a clean base branch")
  local etext = P.fix_prompt(ev, P.failed_logs({ id = "t_x" }, ev))
  ok(etext:find("https://ci.example/1", 1, true) and not dirty((etext:gsub("\n", ""))), "#273 the fix prompt has no control bytes")

  -- ---- a thread with a pushed branch and a fake gh ----------------------------------------
  local repo = F.new_repo("r1")
  local A = assert(ts.create_worktree{ repo = repo, title = "pr thread", base = "main" })
  F.commit_in(A, "f.txt", "f\n", "A work")
  sh("git -C " .. q(A.cwd) .. " push -q origin " .. q(A.branch))
  local head = sh("git -C " .. q(A.cwd) .. " rev-parse HEAD")
  local D = F.real .. "/gh"
  assert(sys.mkdir_p(D))
  uv.os_setenv("FAKEGH_DIR", D)
  uv.os_setenv("BOGGART_GH", F.original .. "/tests/fixtures/fake_gh.sh")
  local url = "https://github.com/o/r/pull/7"
  local function view(o)
    o = o or {}
    write(D .. "/view.json", json.encode({ number = 7, url = url, state = o.state or "OPEN", isDraft = o.draft == true,
      reviewDecision = o.review or "APPROVED", mergeable = o.mergeable or "MERGEABLE",
      mergeStateStatus = "CLEAN", headRefName = A.branch, headRefOid = o.head or head, baseRefName = "main",
      statusCheckRollup = o.checks or { rollup[1], rollup[2] } }))
  end
  local function calls()
    local n = 0
    for _ in ((read(D .. "/calls.log") or "") .. ""):gmatch("[^\n]+") do n = n + 1 end
    return n
  end
  T.link_pr(A.id, { number = 7, url = url, state = "open", head = A.branch, base = "main", at = os.time() })
  A = ts.get(A.id)

  view()
  local st, code, why = P.status(A)
  ok(st ~= nil, "status read: " .. tostring(why))
  st = st or {}
  eq(st.number, 7, "#5744 PR number"); eq(st.state, "open", "#5744 pr.state open")
  eq(st.summary and st.summary.state, "failure", "#5744 checks failure")
  eq(st.review, "approved", "review decision"); eq(st.mergeable, "mergeable", "mergeable")
  eq(st.head_sha, head, "head sha")
  P.save(A.id, st)
  A = ts.get(A.id)
  eq(P.saved(A).summary.failed, 1, "the status is kept on the row")
  eq(P.brief(P.saved(A)).checks.failed, 1, "brief carries the failed count")

  -- no PR on gh, and no gh: an error code, no crash
  write(D .. "/view.json", "no pull requests found for branch \"x\"\n"); write(D .. "/view.exit", "1")
  local st2, c2 = P.status(A)
  ok(st2 == nil and c2 == "not_found", "no PR found -> not_found (" .. tostring(c2) .. ")")
  sh("rm -f " .. q(D .. "/view.exit"))
  uv.os_setenv("BOGGART_GH", F.real .. "/no-such-gh")
  local st3, c3 = P.status(A)
  ok(st3 == nil and type(c3) == "string", "#5745 no gh -> an error code, no crash (" .. tostring(c3) .. ")")
  uv.os_setenv("BOGGART_GH", F.original .. "/tests/fixtures/fake_gh.sh")

  -- ---- the poll --------------------------------------------------------------------------
  local now = 1000
  local reads = 0
  local next_status = st
  local seen = {}
  local rows = { A }
  local p = P.Poller.new({
    list = function() return rows end, now = function() return now end,
    spawn = function(work, done) reads = reads + 1; done(next_status) end,
    on_status = function(id, s4, prev, changed) seen[#seen + 1] = { id = id, changed = changed } end,
  })
  -- the row's saved status primes the poll; the first read is due now
  eq(p:tick(), 1, "first tick reads once")
  eq(p:tick(), 0, "#5744 a second refresh inside the interval makes no call")
  eq(reads, 1, "#5744 one call for two refreshes")
  eq(seen[1] and seen[1].changed, false, "same as the saved status: no change")
  local e = p.w[A.id]
  eq(e.interval, P.POLL_MIN_S * 2, "unchanged: the interval doubles")
  now = now + e.interval
  p:tick(); now = now + p.w[A.id].interval; p:tick()
  ok(p.w[A.id].interval <= P.POLL_MAX_S, "the interval is capped")
  -- a change resets the interval
  view({ checks = { rollup[1] } })
  next_status = P.normalize(json.decode(read(D .. "/view.json")))
  now = now + p.w[A.id].interval
  p:tick()
  eq(seen[#seen].changed, true, "a fixed check is a change")
  eq(p.w[A.id].interval, P.POLL_MIN_S, "a change resets the interval")
  -- merged: polling stops (and the thread goes to the landed lifecycle, in threadapi)
  next_status = P.normalize(json.decode(read(D .. "/view.json")))
  next_status.state = "merged"
  now = now + p.w[A.id].interval
  p:tick()
  eq(p.w[A.id].state, "stopped", "#6222 a merged PR is no longer polled")
  local before = reads
  now = now + 10000; p:tick()
  eq(reads, before, "#6222 no call after the merge")
  -- deadline: an idle PR expires
  local q2 = P.Poller.new({ list = function() return { { id = "t_x" } } end, now = function() return now end,
    spawn = function(work, done) done(st) end })
  q2:tick()
  for _ = 1, 400 do now = now + q2.w.t_x.interval; q2:tick() end
  eq(q2.w.t_x.state, "expired", "an idle PR expires at the deadline")
  -- a thread with no PR yet has no such deadline: one opened days later is found
  local opened
  local real_lookup = P.lookup
  P.lookup = function() if opened then return st end; return nil, "not_found", "none" end
  local qrow = { id = "t_l", pr_lookup = true }
  local q7 = P.Poller.new({ list = function() return { qrow } end, now = function() return now end,
    spawn = function(work, done) done(work()) end, on_status = function() qrow.pr_lookup = nil end })
  local until_at = now + 3 * P.WATCH_DEADLINE_S
  while now < until_at do q7:tick(); now = now + P.POLL_MAX_S end
  eq(q7.w.t_l.state, "polling", "a lookup that finds nothing goes on past the deadline")
  eq(q7.w.t_l.interval, P.POLL_MAX_S, "at the longest interval")
  opened = true
  q7:tick()
  eq(q7.w.t_l.last, st, "a PR opened outside three days on is found")
  P.lookup = real_lookup
  -- the budget: 100 rows, one minute, at most CALLS_PER_MIN calls
  local many = {}
  for i = 1, 100 do many[i] = { id = "t_m" .. i } end
  local n100 = 0
  local q3 = P.Poller.new({ list = function() return many end, now = function() return now end,
    spawn = function(work, done) n100 = n100 + 1; done(st) end })
  for _ = 1, 12 do q3:tick(); now = now + 5 end
  ok(n100 <= P.CALLS_PER_MIN, "#5745 100 rows -> " .. n100 .. " calls in a minute (cap " .. P.CALLS_PER_MIN .. ")")
  ok(n100 > 0, "the budget still lets some through")
  -- error: backs off, does not crash
  local q4 = P.Poller.new({ list = function() return { { id = "t_e" } } end, now = function() return now end,
    spawn = function(work, done) done(nil, "unavailable", "gh could not start") end })
  q4:tick()
  eq(q4.w.t_e.error and q4.w.t_e.error.code, "unavailable", "an error is kept on the poll")
  eq(q4.w.t_e.interval, P.POLL_MIN_S * 2, "an error backs off")

  -- ---- a manual refresh is a call too (BMUX-276) ------------------------------------------
  local q5 = P.Poller.new({ list = function() return { { id = "t_r" } } end, now = function() return now end,
    spawn = function(work, done) done(st) end })
  eq(q5:fresh("t_r"), nil, "nothing read yet: a refresh calls gh")
  q5:observe("t_r", st)
  eq(q5:fresh("t_r"), st, "a second refresh inside the TTL answers from the last read")
  q5:wake("t_r")
  eq(q5:fresh("t_r"), nil, "after a push the last read is out of date")
  q5:observe("t_r", st)
  now = now + P.REFRESH_TTL_S
  eq(q5:fresh("t_r"), nil, "past the TTL a refresh calls gh again")
  local taken = 0
  while taken <= P.CALLS_PER_MIN and q5:take() do taken = taken + 1 end
  eq(taken, P.CALLS_PER_MIN, "manual refreshes stop at the per-minute budget")
  now = now + 120
  eq(q5:take(), true, "and go on a minute later")
  now = now + 120
  -- a wake while a read is in flight is not lost to that read's answer
  local later
  local q6 = P.Poller.new({ list = function() return { { id = "t_w" } } end, now = function() return now end,
    spawn = function(work, done) later = done end })
  q6:tick(); q6:wake("t_w"); later(st)
  eq(q6:tick(), 1, "a push during a read: read again on the next tick")
  -- a PR unlinked while it is being read: that read's answer is dropped, so no
  -- refresh answers from it and a PR opened on the branch later is still found
  local merged = {}
  for k, v in pairs(st) do merged[k] = v end
  merged.state = "merged"
  local told = 0
  local q8 = P.Poller.new({ list = function() return { { id = "t_u" } } end, now = function() return now end,
    spawn = function(work, done) later = done end, on_status = function() told = told + 1 end })
  q8:tick(); q8:forget("t_u"); later(merged)
  eq(q8:fresh("t_u"), nil, "unlinked during a read: a refresh does not answer from that read")
  eq(told, 0, "and nobody is told of it")
  eq(q8:tick(), 1, "and the branch is looked up again")

  -- ---- failing checks -> the agent ---------------------------------------------------------
  view()
  st = assert(P.status(A))
  write(D .. "/runlog.txt", ("noise\n"):rep(200) .. "lint\tsrc/x.lua:3: unused variable 'y'\n"
    .. "lint\tGH_TOKEN=ghp_LEAKED999 in env\n" .. "lint\t\27[31mError: Process completed with exit code 1.\27[0m\n")
  local logs = P.failed_logs(A, st)
  eq(#logs, 1, "one failing check's log")
  local ex = logs[1] and logs[1].excerpt or ""
  ok(ex:find("unused variable", 1, true) ~= nil, "the excerpt has the tail of the log")
  ok(not ex:find("ghp_LEAKED999", 1, true), "#6221 a token in the log is redacted")
  ok(not ex:find("\27", 1, true), "escape sequences stripped")
  local lines = 0
  for _ in ex:gmatch("[^\n]+") do lines = lines + 1 end
  ok(lines <= P.EXCERPT_LINES and #ex <= P.EXCERPT_MAX, "the excerpt is bounded")
  ok((read(D .. "/calls.log") or ""):find("run view --job 112 --log-failed", 1, true) ~= nil,
    "the log comes from the failing job")
  local text = P.fix_prompt(st, logs)
  ok(text:find("lint", 1, true) and text:find("#7", 1, true) and text:find("unused variable", 1, true),
    "#6221 the prompt names the failing check and carries its log")
  ok(P.fail_sig(st) == head .. ":lint", "the failure signature is head + names")

  -- ---- merge refusals ------------------------------------------------------------------------
  local function refusal(o, force)
    local v = P.normalize(json.decode(json.encode({ number = 7, url = url, state = o.state or "OPEN",
      isDraft = o.draft == true, reviewDecision = o.review or "APPROVED", mergeable = o.mergeable or "MERGEABLE",
      headRefOid = head, statusCheckRollup = o.checks or { rollup[1] } })))
    return (P.merge_refusal(v, { force = force }))
  end
  eq(refusal({}), nil, "green, approved, mergeable: no refusal")
  eq(refusal({ checks = { rollup[1], rollup[2] } }), "checks_failed", "failing checks refuse")
  eq(refusal({ checks = { rollup[1], rollup[2] } }, true), nil, "force merges past failing checks")
  eq(refusal({ checks = { rollup[4] } }), "checks_pending", "pending checks refuse")
  eq(refusal({ draft = true }), "not_mergeable", "a draft refuses")
  eq(refusal({ review = "CHANGES_REQUESTED" }), "changes_requested", "changes requested refuse")
  eq(refusal({ mergeable = "CONFLICTING" }, true), "not_mergeable", "a conflict refuses even with force")
  eq(refusal({ mergeable = "UNKNOWN" }), "not_mergeable", "unknown mergeability refuses")
  eq(refusal({ state = "MERGED" }, true), "conflict", "an already merged PR refuses")
  eq(refusal({ state = "CLOSED" }, true), "conflict", "a closed PR refuses")

  -- ---- merge through gh: the head guard and --match-head-commit ----------------------------------
  view({ checks = { rollup[1] }, head = ("b"):rep(40) })
  local m1, mc1 = P.merge(A, { method = "squash" })
  ok(m1 == nil and mc1 == "head_moved", "#6225 the remote head differs from the reviewed sha: head_moved ("
    .. tostring(mc1) .. ")")
  ok(read(D .. "/merge.log") == nil, "#6225 gh pr merge never ran")
  view({ checks = { rollup[1] } })
  local m2, mc2, mw2 = P.merge(A, { method = "rebase", sha = head:sub(1, 12) })
  ok(m2 ~= nil, "merge with the reviewed sha: " .. tostring(mw2))
  local ml = read(D .. "/merge.log") or ""
  ok(ml:find("--rebase", 1, true) and ml:find("--match-head-commit " .. head, 1, true),
    "#6225 gh pr merge --rebase --match-head-commit <sha>: " .. ml)
  eq(m2 and m2.merged, true, "merged per gh")
  eq(m2 and m2.status.state, "merged", "the status after says merged")
  local bad = P.merge(A, { method = "octopus" })
  eq(bad, nil, "an unknown method is refused")
  -- a merge queue: gh exits 0 and the PR is still open, or the read after the
  -- merge fails (BMUX-277). Neither is a merge.
  write(D .. "/merge.queue", "")
  view({ checks = { rollup[1] } })
  local mq, _, _, fq = P.merge(A, {})
  ok(mq ~= nil and mq.merged == false and mq.queued == true, "#277 exit 0 and still OPEN: queued, not merged")
  eq(fq and fq.state, "open", "#277 the status says open"); eq(fq and fq.merge, "queued", "#277 and queued")
  eq(P.brief(fq or {}).merge, "queued", "#277 the row says queued")
  write(D .. "/merge.queue", "fail the read")
  local mu, _, _, fu = P.merge(A, {})
  ok(mu ~= nil and mu.merged == false and mu.queued == nil and mu.unknown == true,
    "#277 exit 0 and no read after it: unknown, not merged")
  eq(fu and fu.state, "open", "#277 the state is as last read"); eq(fu and fu.merge, "unknown", "#277 marked unknown")
  local merged_events = 0
  local hm = bog.events.on("thread:pr_merged", function() merged_events = merged_events + 1 end,
    { desc = "test", source = "thread_pr.lua" })
  local api = require("threadapi")
  if fu then api.apply_pr_status(A.id, fu) end
  eq(merged_events, 0, "#277 no thread:pr_merged for an unknown outcome")
  eq((P.brief(P.saved(ts.get(A.id))) or {}).merge, "unknown", "#277 the row shows it")
  os.remove(D .. "/merge.queue"); os.remove(D .. "/view.exit")
  view({ checks = { rollup[1] }, state = "MERGED" })
  api.apply_pr_status(A.id, assert(P.status(A)))
  eq(merged_events, 1, "#277 the next read that says merged resolves it")
  bog.events.off(hm)
  ts.set(A.id, { state = "idle" })

  -- gh refuses (the head moved on GitHub between the read and the merge)
  view({ checks = { rollup[1] } })
  write(D .. "/merge.fail", "GraphQL: Head branch was modified. Review and try the merge again.\n")
  local m3, mc3 = P.merge(A, {})
  ok(m3 == nil and mc3 == "head_moved", "gh's head-moved refusal maps to head_moved (" .. tostring(mc3) .. ")")

  -- ---- perm decides the merge as the command it amounts to (#6226) ----------------------------
  local perm = require("perm")
  local cmd = P.merge_command(7, "squash")
  eq(cmd, "gh pr merge 7 --squash", "the merge's command")
  perm.rules = { bash = { ["gh pr merge*"] = "deny" } }
  local g1, gc1 = T.gate({ cmd }, true)
  ok(g1 == nil and gc1 == "forbidden", "#6226 a bash deny on gh pr merge* refuses even confirmed")
  perm.rules = { bash = { ["gh pr merge*"] = "ask" } }
  local g2, gc2 = T.gate({ cmd }, false)
  ok(g2 == nil and gc2 == "confirm_required", "#6226 ask without confirm -> confirm_required")
  local g3 = T.gate({ cmd }, true)
  eq(g3, true, "ask with confirm passes")
  perm.rules = {}

  -- ---- watch flag ------------------------------------------------------------------------------
  ok(P.set_watch(A.id, true) and P.watching(ts.get(A.id)), "watch on")
  ok(P.set_watch(A.id, false) and not P.watching(ts.get(A.id)), "watch off")

  -- ---- review feedback: ingest, the agent's tools (BMUX-333) -----------------------------
  local fb = P.feedback_of(
    { { id = "IC_1", author = { login = "rev" }, body = "Please rename y to count", createdAt = "2026-12-20T10:00:00Z",
        url = url .. "#issuecomment-1" },
      { id = "IC_own", author = { login = "bot" }, body = "Done.\n\n" .. P.REPLY_MARK, createdAt = "2026-12-20T10:05:00Z" },
      { id = "IC_blank", author = { login = "rev" }, body = "  ", createdAt = "2026-12-20T10:06:00Z" } },
    { { id = "PRR_1", author = { login = "rev" }, body = "", state = "APPROVED", submittedAt = "2026-12-20T09:00:00Z" },
      { id = "PRR_2", author = { login = "lead" }, body = "token ghp_SECRET123 leaked; add a test",
        state = "CHANGES_REQUESTED", submittedAt = "2026-12-20T11:00:00Z" } })
  eq(#fb, 2, "the comment and the changes-requested review; not the agent's own, a blank one or an empty approval")
  eq(fb[1] and fb[1].id, "IC_1", "oldest first"); eq(fb[2] and fb[2].state, "changes_requested", "review state")
  ok(fb[2] and not fb[2].body:find("ghp_SECRET", 1, true), "a token in a review is redacted")
  local vjson = { number = 7, url = url, state = "OPEN", isDraft = false, reviewDecision = "CHANGES_REQUESTED",
    mergeable = "MERGEABLE", mergeStateStatus = "CLEAN", headRefName = A.branch, headRefOid = head,
    baseRefName = "main", statusCheckRollup = { rollup[1] },
    comments = { { id = "IC_1", author = { login = "rev" }, body = "Please rename y to count",
      createdAt = "2026-12-20T10:00:00Z", url = url .. "#issuecomment-1" } } }
  write(D .. "/view.json", json.encode(vjson))
  local fs = assert(P.status(A))
  eq(#fs.feedback, 1, "gh pr view's comments become the status's feedback")
  ok(P.fingerprint(fs) ~= P.fingerprint(st), "new feedback is a change")
  local n1 = P.ingest(A.id, fs)
  eq(#n1, 1, "ingest: the comment is new"); eq(n1[1] and n1[1].author, "rev", "and names its author")
  eq(#P.ingest(A.id, fs), 0, "ingest again: nothing new")
  local fp = P.feedback_prompt(fs, n1)
  ok(fp:find("Please rename y to count", 1, true) and fp:find("pr_reply", 1, true), "the feedback prompt names the comment and the tool")

  -- the line comments, and replies
  write(D .. "/inline.json", json.encode({
    { id = 555, user = { login = "rev" }, body = "this loop is off by one", path = "f.txt", line = 1,
      created_at = "2026-12-20T10:01:00Z", html_url = url .. "#discussion_r555" },
    { id = 556, user = { login = "bot" }, body = "fixed\n\n" .. P.REPLY_MARK, path = "f.txt", line = 1, in_reply_to_id = 555 } }))
  local cm = assert(P.comments(ts.get(A.id)))
  eq(#cm.feedback, 1, "comments(): the conversation")
  eq(#cm.inline, 1, "comments(): the line comments, without the agent's own reply")
  eq(cm.inline[1] and cm.inline[1].id, 555, "a line comment's id"); eq(cm.inline[1] and cm.inline[1].path, "f.txt", "its path")
  ok((read(D .. "/calls.log") or ""):find("api repos/{owner}/{repo}/pulls/7/comments", 1, true), "read with gh api")
  local rp = assert(P.reply(ts.get(A.id), { body = "Renamed, thanks." }))
  eq(rp.url, "https://github.com/o/r/pull/7#issuecomment-900", "a PR comment's URL")
  local clog = read(D .. "/comment.log") or ""
  ok(clog:find("pr comment " .. url .. " --body Renamed, thanks.", 1, true) and clog:find(P.REPLY_MARK, 1, true),
    "gh pr comment got the body, marked as the agent's [" .. clog .. "]")
  local ri = assert(P.reply(ts.get(A.id), { body = "Fixed the bound.", to = 555 }))
  eq(ri.to, 555, "a reply in a line comment's thread"); eq(ri.id, 901, "the reply's id")
  ok((read(D .. "/reply.log") or ""):find("--method POST repos/{owner}/{repo}/pulls/7/comments/555/replies -f body=Fixed the bound.", 1, true),
    "the reply goes to that comment's replies")
  eq(select(2, P.reply(ts.get(A.id), { body = " " })), "bad_request", "an empty reply is refused")
  eq(select(2, P.reply(ts.get(A.id), { body = "x", to = "abc" })), "bad_request", "`to` must be an id")

  -- the agent's tools, in the thread this turn runs in
  local tools = require("tools")
  ok(tools.registry.pr_comments and tools.registry.pr_reply, "pr_comments and pr_reply are tools")
  eq(tools.registry.pr_comments.effect, "read", "reading the review is a read")
  eq(tools.registry.pr_reply.effect, "write", "replying is a write (smart mode asks)")
  local real_current = T.current
  T.current = function() return nil end
  ok(tostring(tools.registry.pr_comments.run({})):find("in a thread", 1, true), "outside a thread the tool says so")
  T.current = function() return A.id end
  local tj = json.decode(tools.registry.pr_comments.run({}))
  eq(tj.number, 7, "pr_comments: the PR"); eq(#tj.inline, 1, "pr_comments: its line comment")
  eq(tj.feedback[1] and tj.feedback[1].body, "Please rename y to count", "pr_comments: the conversation")
  local perm = require("perm")
  perm.state().mode = "auto"
  perm.rules = { bash = { ["gh pr comment*"] = "deny" } }
  ok(tostring(tools.registry.pr_reply.run({ body = "no" })):find("permission denied", 1, true),
    "a deny rule on gh pr comment refuses the tool")
  perm.rules = {}
  local function posted() return select(2, (read(D .. "/comment.log") or ""):gsub("pr comment ", "")) end
  local before = posted()
  local rj = json.decode(tools.registry.pr_reply.run({ body = "All done." }))
  eq(rj.url, "https://github.com/o/r/pull/7#issuecomment-900", "pr_reply posts and answers with the URL")
  eq(posted(), before + 1, "one comment posted")
  T.current = real_current

  -- ---- opening the pull request (BTEAM-54, BTEAM-61, BMUX-282) --------------------------------
  local repo2 = F.new_repo("r2")
  local function creates() return select(2, (read(D .. "/create.log") or ""):gsub("pr create ", "")) end
  local function remote_sha(b) return (sh("git -C " .. q(F.real .. "/r2.git") .. " rev-parse -q --verify refs/heads/" .. q(b))) end
  local C = assert(ts.create_worktree{ repo = repo2, title = "open a pr", base = "main" })
  F.commit_in(C, "c.txt", "c\n", "C work")
  -- a deny rule on gh pr create refuses even confirmed, before the push and gh
  perm.rules = { bash = { ["gh pr create*"] = "deny" } }
  local before_c = creates()
  local dp, dcode = T.pr(C.id, { confirmed = true })
  ok(dp == nil and dcode == "forbidden", "#61 deny `gh pr create*` -> forbidden (" .. tostring(dcode) .. ")")
  eq(creates(), before_c, "#61 gh never ran"); eq(remote_sha(C.branch), "", "#61 and nothing was pushed")
  perm.rules = {}
  -- a push the remote rejects keeps push()'s code
  local ship = require("ship")
  local real_push = ship.push
  ship.push = function() return nil, "! [rejected] x -> x (fetch first)" end
  eq(select(2, T.pr(C.id, { confirmed = true })), "conflict", "#61 a rejected push is a conflict")
  ship.push = function() return nil, "refusing to push the default branch" end
  eq(select(2, T.pr(C.id, { confirmed = true })), "forbidden", "#61 a refused push is forbidden")
  ship.push = real_push
  -- gh colours its output: the stored link is the URL alone
  write(D .. "/create.url", "\27[1m\27]8;;x\7https://github.com/o/r/pull/21\27[0m\7\n")
  local o1, _, owhy = T.pr(C.id, { confirmed = true, title = "T" })
  eq(o1 and o1.url, "https://github.com/o/r/pull/21", "#61 the URL without gh's escapes " .. tostring(owhy))
  eq(T.prs(ts.get(C.id))[1].url, "https://github.com/o/r/pull/21", "#61 stored clean")
  -- gh does not find the linked, open PR: nothing is pushed or created
  F.commit_in(C, "c2.txt", "c\n", "C more")
  local pushed, made = remote_sha(C.branch), creates()
  write(D .. "/view.json", "GraphQL: Could not resolve to a PullRequest\n"); write(D .. "/view.exit", "1")
  local nf, nfcode, nfwhy = T.pr(C.id, { confirmed = true })
  ok(nf == nil and nfcode == "conflict", "#282 not_found on the linked PR refuses (" .. tostring(nfcode) .. ")")
  ok(tostring(nfwhy):find("#21", 1, true) and tostring(nfwhy):find("unlink", 1, true), "#282 and says why: " .. tostring(nfwhy))
  eq(creates(), made, "#282 no gh pr create"); eq(remote_sha(C.branch), pushed, "#282 no push")
  eq(T.prs(ts.get(C.id))[1].state, "open", "#282 the link is kept as it was")
  os.remove(D .. "/view.exit")
  -- unlinked, the thread opens again; gh says the branch has a PR: that one is linked
  assert(P.unlink(C.id, { number = 21 }))
  ok(P.unlinked(ts.get(C.id), "https://github.com/o/r/pull/21"), "unlink is remembered")
  write(D .. "/create.fail", "a pull request for branch \"x\" into branch \"main\" already exists:\n\27[36mhttps://github.com/o/r/pull/21\27[0m\n")
  local ex, _, exwhy = T.pr(C.id, { confirmed = true, title = "T" })
  eq(ex and ex.url, "https://github.com/o/r/pull/21", "#61 the existing PR is linked " .. tostring(exwhy))
  eq(ex and ex.existing, true, "#61 as an existing one")
  eq(#T.prs(ts.get(C.id)), 1, "#61 it is on the thread"); ok(not P.unlinked(ts.get(C.id), ex and ex.url), "and no longer unlinked")
  write(D .. "/create.fail", "GraphQL: No commits between main and x\n")
  local C2 = assert(ts.create_worktree{ repo = repo2, title = "gh fails", base = "main" })
  F.commit_in(C2, "e.txt", "e\n", "E work")
  eq(select(2, T.pr(C2.id, { confirmed = true, title = "T" })), "internal", "any other gh failure is still a failure")
  os.remove(D .. "/create.fail"); os.remove(D .. "/create.url")

  -- /pr [title]: in a thread's worktree the link is the thread's; in a plain
  -- checkout the PR is opened and nothing is recorded (BTEAM-54 #5738/#5739)
  local gitcmd = require("gitcmd")
  local function slash(dir, arg)
    assert(uv.chdir(dir))
    local r = gitcmd.run("pr", arg)
    assert(uv.chdir(F.original))
    return r or {}
  end
  local r1 = slash(C2.cwd, "My title")
  ok(tostring(r1.text):find("opened https://github.com/o/r/pull/7", 1, true), "/pr opens it: " .. tostring(r1.text or r1.run))
  local cl = read(D .. "/create.log") or ""
  ok(cl:find("pr create --head " .. C2.branch .. " --base main --title My title --body", 1, true), "#5739 /pr 'My title' passes the title: " .. cl)
  eq(remote_sha(C2.branch), sh("git -C " .. q(C2.cwd) .. " rev-parse HEAD"), "#5738 the branch was pushed first")
  eq((T.prs(ts.get(C2.id))[1] or {}).url, "https://github.com/o/r/pull/7", "#5738 the link is on the thread")
  local G2 = "git -C " .. q(repo2) .. " "
  ok(tostring(slash(repo2, "").text):find("never opened from the default branch", 1, true), "/pr on main is refused")
  sh(G2 .. "checkout -q -b feat/plain")
  ok(tostring(slash(repo2, "").text):find("nothing to propose", 1, true), "#5739 0 commits ahead: nothing to propose")
  write(repo2 .. "/p.txt", "p\n"); sh(G2 .. "add p.txt"); sh(G2 .. "commit -q -m 'plain work'")
  local r3 = slash(repo2, "")
  ok(tostring(r3.text):find("(feat/plain -> main)", 1, true), "/pr in a plain checkout: " .. tostring(r3.text or r3.run))
  ok((read(D .. "/create.log") or ""):find("--head feat/plain --base main --title plain work", 1, true), "titled from its commit")
  perm.rules = { bash = { ["gh pr create*"] = "deny" } }
  ok(tostring(slash(repo2, "").text):find("permission denied", 1, true), "a deny rule holds for /pr too")
  perm.rules = {}
  -- a remote whose default branch is neither main nor known here: only the
  -- remote can say so, and nothing reaches it
  local repo3, G3 = F.new_repo("rdev")
  sh(G3 .. "checkout -q -b develop"); sh(G3 .. "push -q origin develop")
  sh("git --git-dir=" .. q(repo3 .. ".git") .. " symbolic-ref HEAD refs/heads/develop")
  sh(G3 .. "remote set-head origin -d")
  local function remote3() return (sh("git --git-dir=" .. q(repo3 .. ".git") .. " rev-parse develop")) end
  local dev0 = remote3()
  write(repo3 .. "/d.txt", "d\n"); sh(G3 .. "add d.txt"); sh(G3 .. "commit -q -m 'on develop'")
  local r4 = slash(repo3, "")
  ok(tostring(r4.text):find("it is a default branch of origin", 1, true),
    "/pr on the remote's default branch is refused: " .. tostring(r4.text or r4.run))
  eq(remote3(), dev0, "and nothing was pushed to it")
  sh(G3 .. "checkout -q -b feat/dev")
  r4 = slash(repo3, "")
  ok(tostring(r4.text):find("(feat/dev -> main)", 1, true), "a work branch there still opens one: " .. tostring(r4.text or r4.run))

  -- ---- the serve's poll is woken by a new PR and by a push (BMUX-275, BMUX-276) -------------
  -- tick 0: the poller without its timer, so this test is its clock
  uv.os_setenv("BOGGART_PR_POLL_TICK_S", "0")
  api.start({})
  local sp = api.pr_poller()
  ok(sp ~= nil, "the serve's poller is up")
  for _, name in ipairs({ "thread:pr_opened", "thread:pushed" }) do
    for _, state in ipairs({ "polling", "expired", "stopped" }) do
      local e2 = sp:entry(A.id)
      e2.state, e2.interval, e2.next_at, e2.inflight = state, P.POLL_MAX_S, os.time() + P.POLL_MAX_S, nil
      e2.last, e2.read_at = st, os.time()
      bog.events.emit(name, { thread_id = A.id, op = "op_1", result = {} })
      ok(e2.state == "polling" and e2.next_at <= os.time(), name .. ": a poll that was " .. state .. " is due on the next tick")
      eq(sp:fresh(A.id), nil, name .. ": a refresh reads again")
    end
  end
  -- ---- a PR unlinked while a refresh reads it, or just after one did ---------------------
  local function call(method, path)
    for _, r in ipairs(require("control").routes) do
      local cap = r.method == method and path:match(r.pattern)
      if cap then
        local code, body = r.fn({ method = method, path = path, body = "{}", authenticated = true }, path:match(r.pattern))
        return code, json.decode(body)
      end
    end
  end
  local life = require("threadlife")
  local real_async, answer = life.async, nil
  life.async = function(_, on_done) answer = on_done; return { pending = true } end
  local url = "https://github.com/o/r/pull/77"
  local read77 = {}
  for k, v in pairs(st) do read77[k] = v end
  read77.number, read77.url, read77.state = 77, url, "open"
  local function link77()
    local m = ts.get(A.id).meta
    m.prs, m.prs_unlinked = { { number = 77, url = url, state = "open" } }, nil
    ts.set(A.id, { meta = m })
  end
  local function refresh()
    local code, b = call("POST", "/threads/" .. A.id .. "/pr/refresh")
    eq(code, 202, "the refresh is accepted")
    return b.op and b.op.id
  end
  local function op_of(id) return select(2, call("GET", "/threads/" .. A.id .. "/ops/" .. tostring(id))).op or {} end
  link77(); sp:forget(A.id)
  local id = refresh()
  assert(P.unlink(A.id, { number = 77 })); sp:forget(A.id)
  answer(read77)
  eq(op_of(id).code, "not_found", "unlinked while a refresh reads it: the refresh does not report it")
  eq(sp:fresh(A.id), nil, "nor does the next one")
  link77(); sp:observe(A.id, read77)
  eq((op_of(refresh()).result or {}).cached, true, "a linked PR read just now is answered from that read")
  assert(P.unlink(A.id, { number = 77 }))
  answer = nil
  refresh()
  ok(answer ~= nil, "unlinked since that read: the refresh asks gh")
  if answer then answer(nil, "not_found", "none") end
  life.async = real_async
  api.stop()
  uv.os_unsetenv("BOGGART_PR_POLL_TICK_S")

  uv.os_unsetenv("BOGGART_GH"); uv.os_unsetenv("FAKEGH_DIR")
end, debug.traceback))
