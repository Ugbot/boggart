-- thread_lifehard.lua -- the thread lifecycle's hard edges (slice 2 review
-- follow-ups), against real throwaway repos with a bare origin, an
-- in-process serve on a unix socket and a fake gh:
--   BMUX-248  a commit made after landed() judged a thread and before the
--             removal: cleanup and gc refuse (head_moved), worktree and
--             branch kept at the new commit; remove{expect_head} refuses;
--             a move at the very delete keeps the branch (compare-and-
--             delete), and a branch checked out elsewhere is never deleted
--   BMUX-249  POST /threads/gc keeps the thread the serve is bound to
--             (reason "bound") even when it has landed
--   BMUX-265  POST /threads/:id/cleanup on that thread is refused 409 bound
--             unless forced
--   BMUX-255  plan/accept whose execute turn cannot be queued answers an
--             error, the plan stays proposed and the mode unchanged; a later
--             accept succeeds
--   BMUX-252  with GIT_DIR / GIT_WORK_TREE pointing at another repo, gh (pr
--             create, pr view) runs without either and for the thread's branch
--   BMUX-250  a revert whose git steps are slow keeps the thread's lease live
--             the whole time; another process is refused all along
--   BMUX-251  a pre-revert ref that is the only copy of unpushed work is
--             archived, not lost, when pruned; redundant ones are just pruned;
--             collapse_refs keeps it reachable from refs/boggart/archive/<id>
--   BMUX-253  a run job's child_pid that now names an unrelated process (pid
--             reuse) does not keep the row running at serve start; clear_child
--   BMUX-258  threads.auto_cleanup off: nothing cleaned; on: a landed thread is
--             cleaned without gc; a dirty, bound, unpushed, leased-elsewhere
--             or busy one kept (#6311)
--   BMUX-237  gc and the auto pass hold the thread while they remove it: a
--             prompt or resume sent mid-removal is refused 409 busy, another
--             process cannot take its lease, the cleanup finishes
--   BMUX-261  a removed or cleaned thread's "always" grants go with it: the
--             table does not grow over open/remove cycles
--   BMUX-263  the op a gc, auto cleanup or DELETE removal shows on the thread
--             is found at GET ops/:op, running and then done or failed
--   BMUX-264  a removal that fails after it took the lease leaves `updated`
--             alone (the idle clock of gc); another live process that takes
--             the lease while the checks run stops the removal
--   BMUX-292  a child stopped from a route or an event handler has its tree
--             settled off the loop, and stays busy until that is done
-- Skips (77) when git is not on PATH; needs curl and a POSIX system.
local uv = require("uv")
if package.config:sub(1, 1) ~= "/" then io.write("thread_lifehard: POSIX only, skipping\n"); os.exit(77) end
local F = dofile("tests/thread_fixture.lua")("thread_lifehard")
local ok, eq, sh, q, write = F.ok, F.eq, F.sh, F.q, F.write
if not F.have("curl") then io.write("thread_lifehard: curl not on PATH, skipping\n"); os.exit(77) end
local ts = require("threadstore")
local life = require("threadlife")
local T = require("threadops")
local TM = require("threadmode")
local json = require("json")
local proc = require("proc")
local sched = (bog and bog.sched) or require("sched")

-- a unix socket path must stay short: a private dir of scratch_guard.lua, removed at
-- the end (pass or fail) together with anything this test started
local sdir = dofile("tests/scratch_guard.lua").dir("lh")
local sock = sdir .. "/s"
local started = {}       -- pids this test started
local control_up = false
local function teardown()
  if control_up then pcall(function() require("control").stop() end); pcall(uv.run, "nowait") end
  for _, pid in ipairs(started) do pcall(uv.kill, pid, "sigkill") end
  sh("rm -rf " .. q(sdir))
end

local function drive(limit_ms, until_fn)
  uv.update_time()
  local t0 = uv.now()
  -- return the answer that ended the wait: asked again, a state that flickers says no
  while true do
    local got = until_fn()
    if got or uv.now() - t0 >= limit_ms then return got end
    if sched.count() > 0 then sched.step(true) else uv.run("once") end
    uv.update_time()
  end
end
local function pause(ms)
  uv.update_time()
  local t0 = uv.now()
  drive(ms, function() return uv.now() - t0 >= ms end)
end

local function http(method, path, body)
  local data = body ~= nil and (" -H 'content-type: application/json' --data-binary "
    .. q(type(body) == "string" and body or json.encode(body))) or ""
  local r = proc.run("curl -sS --max-time 10 --unix-socket " .. q(sock) .. " -X " .. method .. data
    .. " -w '\\n%{http_code}' " .. q("http://localhost" .. path), 15)
  local text, code = tostring(r.out or ""):match("^(.*)\n(%d%d%d)%s*$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end

local function head_of(G, branch) return (sh(G .. "rev-parse --verify --quiet refs/heads/" .. q(branch))) end
local function kept_entry(rep, id)
  for _, k in ipairs(rep and rep.kept or {}) do if k.id == id then return k end end
  return nil
end

local result_ok, result_err = xpcall(function()
  local repo, G = F.new_repo("lh")
  local function push_main() return sh(G .. "push -q origin main") end
  -- landed(T): its branch pushed, fast-forwarded into main, main pushed
  local function land(t, file)
    F.commit_in(t, file, file .. "\n", "work " .. file)
    sh("git -C " .. q(t.cwd) .. " push -q origin " .. q(t.branch))
    sh(G .. "merge -q --ff-only " .. q(t.branch)); push_main()
  end

  -- ---- BMUX-248: head moved between landed() and remove() -----------------------
  local A = assert(ts.create_worktree{ repo = repo, title = "moved after judging" })
  land(A, "a1.txt")
  local la = life.landed(ts.get(A.id))
  eq(la.landed, true, "A has landed")
  F.commit_in(A, "a2.txt", "a2\n", "A follow-up, made while landed() waited")
  local a_new = head_of(G, A.branch)
  local ca, ccode = life.cleanup(A.id, { landed_result = la })
  eq(ca, nil, "cleanup with a stale landed judgement is refused")
  eq(ccode, "head_moved", "... code head_moved")
  eq(sys.stat(A.cwd), "dir", "... A's worktree is kept")
  eq(head_of(G, A.branch), a_new, "... and its branch still holds the new commit")
  local r0, rcode = ts.remove(A.id, { landed = true, delete_branch = true, expect_head = la.head })
  eq(r0, nil, "remove with expect_head refuses a moved branch")
  eq(rcode, "head_moved", "... code head_moved")
  eq(sys.stat(A.cwd), "dir", "... nothing removed")

  -- gc: the commit lands between gc's landed() and its cleanup
  local B = assert(ts.create_worktree{ repo = repo, title = "moved during gc", base = "main" })
  land(B, "b1.txt")
  local real_landed, moved = life.landed, false
  life.landed = function(row, o)
    local r = real_landed(row, o)
    if row.id == B.id and r.landed and not moved then
      moved = true
      F.commit_in(B, "b2.txt", "b2\n", "B follow-up during gc")
    end
    return r
  end
  local grep_ = life.gc({})
  life.landed = real_landed
  ok(moved, "the gc pass judged B landed")
  local kb = kept_entry(grep_, B.id)
  ok(kb ~= nil and kb.reason == "head_moved", "gc keeps B with reason head_moved ("
    .. tostring(kb and kb.why) .. ")")
  eq(sys.stat(B.cwd), "dir", "... B's worktree is kept")
  eq(head_of(G, B.branch), (sh("git -C " .. q(B.cwd) .. " rev-parse HEAD")), "... and its branch is at the new commit")

  -- the last window: the branch moves after remove's final head check, right
  -- before the delete (the worktree is gone by then, so the commit comes from
  -- elsewhere). Compare-and-delete keeps the branch at the late commit; a
  -- plain `git branch -D` lost it from every branch.
  local D = assert(ts.create_worktree{ repo = repo, title = "moved at the delete", base = "main" })
  land(D, "d1.txt")
  local ld = life.landed(ts.get(D.id))
  eq(ld.landed, true, "D has landed")
  local d_late
  ts.hooks.before_branch_delete = function(r, br, head)
    if br ~= D.branch or d_late then return end
    local tree = sh("git -C " .. q(r) .. " rev-parse " .. head .. "^{tree}")
    d_late = sh("git -C " .. q(r) .. " commit-tree " .. tree .. " -p " .. head .. " -m late")
    sh("git -C " .. q(r) .. " update-ref refs/heads/" .. br .. " " .. d_late)
  end
  local cd, crep = life.cleanup(D.id, { landed_result = ld })
  ts.hooks.before_branch_delete = nil
  ok(d_late ~= nil and d_late:match("^%x+$") ~= nil, "a late commit was made at the delete")
  ok(cd ~= nil, "D's cleanup ran (its worktree went before the branch moved)")
  eq(type(crep) == "table" and crep.branch_deleted, false, "... the moved branch is not deleted")
  ok(type(crep) == "table" and type(crep.branch_kept) == "string", "... and the report says why ("
    .. tostring(type(crep) == "table" and crep.branch_kept) .. ")")
  eq(head_of(G, D.branch), d_late, "... the branch still holds the late commit")

  -- a person checks the branch out in a worktree of their own at that moment:
  -- the branch is never deleted from under a checkout (update-ref -d alone
  -- would have)
  local E = assert(ts.create_worktree{ repo = repo, title = "checked out at the delete", base = "main" })
  land(E, "e1.txt")
  local le = life.landed(ts.get(E.id))
  local own = F.real .. "/lh-own-" .. E.id
  ts.hooks.before_branch_delete = function(r, br)
    if br == E.branch and not sys.stat(own) then sh("git -C " .. q(r) .. " worktree add -q " .. q(own) .. " " .. q(br)) end
  end
  local ce, cerep = life.cleanup(E.id, { landed_result = le })
  ts.hooks.before_branch_delete = nil
  ok(ce ~= nil, "E's cleanup ran")
  eq(type(cerep) == "table" and cerep.branch_deleted, false, "... a branch checked out elsewhere is kept")
  eq(head_of(G, E.branch), le.head, "... at the judged head")
  eq((sh("git -C " .. q(own) .. " symbolic-ref HEAD")), "refs/heads/" .. E.branch, "... the person's checkout is intact")
  sh(G .. "worktree remove --force " .. q(own))

  -- a checkout in the middle of a rebase or a bisect of the branch shows as
  -- detached in `git worktree list`; `git branch -D` refuses it and so does
  -- the delete (BMUX-302)
  for _, st in ipairs({
    { "rebase", "GIT_SEQUENCE_EDITOR=true git -C %s rebase -q -i --exec false HEAD~1" },
    { "bisect", "git -C %s bisect start HEAD HEAD~2" },
  }) do
    local br = "mid-" .. st[1]
    local dir = F.real .. "/lh-" .. br
    sh(G .. "worktree add -q -b " .. br .. " " .. q(dir) .. " main")
    sh(st[2]:format(q(dir)))
    local list = sh("git -C " .. q(dir) .. " worktree list --porcelain")
    ok(not list:find("branch refs/heads/" .. br, 1, true), st[1] .. ": the worktree shows no branch")
    local head = head_of(G, br)
    local okd, whyd = ts.delete_judged_branch(repo, br, head)
    ok(not okd and tostring(whyd):find(dir, 1, true) ~= nil, st[1] .. ": the branch is refused as checked out ("
      .. tostring(whyd) .. ")")
    eq(head_of(G, br), head, "... and kept")
    sh("git -C " .. q(dir) .. " " .. (st[1] == "rebase" and "rebase --abort" or "bisect reset"))
    sh(G .. "worktree remove --force " .. q(dir))
    eq(ts.delete_judged_branch(repo, br, head), true, "... once the worktree is gone it deletes")
  end

  -- nothing in the way: compare-and-delete deletes the judged branch
  local H = assert(ts.create_worktree{ repo = repo, title = "plain landed", base = "main" })
  land(H, "h1.txt")
  sh(G .. "config branch." .. H.branch .. ".remote origin")
  local ch, chrep = life.cleanup(H.id, { landed_result = life.landed(ts.get(H.id)) })
  ok(ch ~= nil and type(chrep) == "table" and chrep.branch_deleted == true, "a landed branch nobody moved is deleted")
  ok(not F.branch_exists(G, H.branch), "... it is gone")
  eq(select(2, sh(G .. "config --get branch." .. H.branch .. ".remote")), 1, "... with its config section")

  -- ---- an in-process serve ---------------------------------------------------------
  local api = require("threadapi")
  api.AUTO_CLEANUP_INTERVAL_S = 0.2
  local control = require("control")
  assert(control.start{ socket = sock })
  control_up = true

  -- ---- BMUX-249: gc keeps the serve's bound thread ---------------------------------
  local C = assert(ts.create_worktree{ repo = repo, title = "bound and landed", base = "main" })
  land(C, "c1.txt")
  eq(real_landed(ts.get(C.id)).landed, true, "C has landed")
  assert(T.bind(C.id))
  eq(T.current(), C.id, "the serve is bound to C")
  local s, b = http("POST", "/threads/gc", {})
  eq(s, 202, "POST /threads/gc is accepted")
  local op = type(b) == "table" and b.op and b.op.id
  local rep
  -- a gc pass is dozens of git children; at load 100 one took over 30 s, so
  -- the wait only bounds a failure (it ends as soon as the op does)
  drive(120000, function()
    local s2, b2 = http("GET", "/threads/gc/" .. tostring(op))
    if s2 == 200 and type(b2) == "table" and b2.op and b2.op.state ~= "running" then rep = b2.op.result; return true end
    return false
  end)
  ok(rep ~= nil, "the gc op finished")
  local kc = kept_entry(rep, C.id)
  ok(kc ~= nil and kc.reason == "bound", "gc keeps the bound thread C with reason bound ("
    .. tostring(kc and kc.why) .. ")")
  eq(sys.stat(C.cwd), "dir", "... C's worktree remains")
  ok(F.branch_exists(G, C.branch), "... and its branch")
  eq(ts.get(C.id).state ~= "landed", true, "... and C is not marked landed")
  -- naming it is refused too, unless forced (BMUX-265)
  s, b = http("POST", "/threads/" .. C.id .. "/cleanup", {})
  eq(s, 409, "cleanup of the bound thread is refused")
  eq(type(b) == "table" and b.code, "bound", "... code bound")
  eq(sys.stat(C.cwd), "dir", "... its worktree remains")
  eq(T.current(), C.id, "... and the serve is still bound to it")
  eq((http("POST", "/threads/" .. C.id .. "/cleanup", { force = "yes" })), 400, "force must be a boolean")
  s, b = http("POST", "/threads/" .. C.id .. "/cleanup", { force = true })
  eq(s, 202, "with force it is accepted")
  local cop
  drive(120000, function()
    local s2, b2 = http("GET", "/threads/" .. C.id .. "/ops/" .. tostring(type(b) == "table" and b.op and b.op.id))
    if s2 == 200 and type(b2) == "table" and b2.op and b2.op.state ~= "running" then cop = b2.op; return true end
    return false
  end)
  eq(cop and cop.state, "done", "... and done (" .. tostring(cop and cop.error) .. ")")
  eq(sys.stat(C.cwd), nil, "... the worktree is gone")
  eq(T.current(), nil, "... and the serve is unbound")

  -- ---- BMUX-261: a thread's grants end with the thread --------------------------------
  local function held()
    local n = 0
    for _, t in ipairs({ TM.grants, TM.live }) do for _ in pairs(t) do n = n + 1 end end
    return n
  end
  local held0 = held()
  for i = 1, 4 do
    local t = assert(ts.create_worktree{ repo = repo, title = "granted " .. i, base = "main" })
    TM.hooks_for({ thread_id = t.id })
    ok(TM.grant(t.id, "write"), "an always given in thread " .. i)
    ok(held() > held0, "... is held while the thread lives")
    if i % 2 == 0 then
      ok(ts.remove(t.id, { force = true, delete_branch = true }) ~= nil, "removal of thread " .. i)
    else
      land(t, "granted" .. i .. ".txt")
      ok(life.cleanup(t.id, {}) ~= nil, "cleanup of thread " .. i)
    end
    eq(held(), held0, "... and gone once the thread is")
  end

  -- ---- BMUX-255: plan accept that cannot queue ---------------------------------------
  local P = assert(ts.create_worktree{ repo = repo, title = "plan", base = "main" })
  assert(TM.set(P.id, "edits"))
  assert(TM.set(P.id, "plan"))
  assert(TM.store_plan(P.id, "PLAN: do it", "job_x"))
  local away = P.cwd .. ".away"
  assert(os.rename(P.cwd, away))
  s, b = http("POST", "/threads/" .. P.id .. "/plan/accept", {})
  ok(s ~= 200 and s ~= 202 and s >= 400, "accept whose turn cannot be queued answers an error (" .. tostring(s) .. ")")
  local prow = ts.get(P.id)
  eq(TM.plan(prow) and TM.plan(prow).state, "proposed", "... the plan stays proposed")
  eq(TM.get(prow), "plan", "... and the thread is still in plan mode")
  local s_plan, b_plan = http("GET", "/threads/" .. P.id .. "/plan")
  eq(s_plan == 200 and type(b_plan) == "table" and (b_plan.plan or b_plan).state, "proposed",
    "GET /plan says proposed")
  assert(os.rename(away, P.cwd))
  s, b = http("POST", "/threads/" .. P.id .. "/plan/accept", {})
  eq(s, 202, "a later accept succeeds")
  prow = ts.get(P.id)
  eq(TM.plan(prow) and TM.plan(prow).state, "accepted", "... and consumes the plan")
  eq(TM.get(prow), "edits", "... and puts the thread back in edits")

  -- ---- BMUX-252: gh never sees GIT_DIR / GIT_WORK_TREE --------------------------------
  local other = F.new_repo("other")
  local ghlog = F.real .. "/gh.env"
  local fakegh = F.real .. "/gh"
  write(fakegh, "#!/bin/sh\n"
    .. "{ echo \"ARGS $*\"; echo \"GIT_DIR=${GIT_DIR-unset}\"; echo \"GIT_WORK_TREE=${GIT_WORK_TREE-unset}\"; "
    .. "echo \"PWD=$(pwd -P)\"; } >> " .. q(ghlog) .. "\n"
    .. "case \"$2\" in\n"
    .. "  create) echo https://example.invalid/o/r/pull/41 ;;\n"
    .. "  view) echo '{\"state\":\"OPEN\",\"url\":\"https://example.invalid/o/r/pull/41\"}' ;;\n"
    .. "esac\n")
  sh("chmod +x " .. q(fakegh))
  uv.os_setenv("BOGGART_GH", fakegh)
  local R = assert(ts.create_worktree{ repo = repo, title = "pr env", base = "main" })
  F.commit_in(R, "r1.txt", "r1\n", "R work")
  uv.os_setenv("GIT_DIR", other .. "/.git")
  uv.os_setenv("GIT_WORK_TREE", other)
  local pr, pcode, pwhy = T.pr(R.id, { confirmed = true })
  local lr = life.landed(ts.get(R.id), { gh = true })
  uv.os_unsetenv("GIT_DIR"); uv.os_unsetenv("GIT_WORK_TREE")
  ok(pr ~= nil, "thread pr opened the PR (" .. tostring(pcode) .. " " .. tostring(pwhy) .. ")")
  eq(pr and pr.head, R.branch, "... for the thread's branch")
  eq(lr.pr_state, "OPEN", "landed() asked gh pr view")
  local log = F.read(ghlog) or ""
  ok(log:find("ARGS pr create --head " .. R.branch, 1, true) ~= nil, "gh pr create got the thread's branch")
  ok(log:find("ARGS pr view", 1, true) ~= nil, "gh pr view ran")
  ok(not log:find("GIT_DIR=/", 1, true), "GIT_DIR is unset for every gh call [" .. log:gsub("\n", " | ") .. "]")
  ok(not log:find("GIT_WORK_TREE=/", 1, true), "GIT_WORK_TREE is unset for every gh call")

  -- ---- BMUX-250: the revert lease outlives slow steps ----------------------------------
  local V = assert(ts.create_worktree{ repo = repo, title = "slow revert", base = "main" })
  write(V.cwd .. "/v.txt", "uncommitted\n")
  local realgit = (sh("command -v git"))
  local bindir = F.real .. "/slowbin"
  sys.mkdir_p(bindir)
  write(bindir .. "/git", "#!/bin/sh\nsleep \"${SLOWGIT_S:-0.4}\"\nexec " .. q(realgit) .. " \"$@\"\n")
  sh("chmod +x " .. q(bindir .. "/git"))
  local oldpath = os.getenv("PATH")
  local saved_t, saved_s = T.REVERT_GIT_TIMEOUT_S, T.REVERT_LEASE_SLACK_S
  -- a lease per step of 3 s. Each git step is the shim's 0.4 s plus real git,
  -- which on a loaded machine can take over a second, so the step deadline is
  -- 2 s, not 1: the revert must outlast one step's lease, not race it.
  T.REVERT_GIT_TIMEOUT_S, T.REVERT_LEASE_SLACK_S = 2, 1
  -- another live process on this host that would like the thread
  local sleeper_h, sleeper = uv.spawn("sleep", { args = { "60" } }, function() end)
  if sleeper then started[#started + 1] = sleeper end
  uv.os_setenv("PATH", bindir .. ":" .. oldpath)
  local done, refused_all, live_all, polls = nil, true, true, 0
  uv.update_time()
  local t0 = uv.now()
  local pend = T.revert(V.id, 0, { force = true, discard_foreign = true, on_done = function(r, c, w) done = { r = r, c = c, w = w } end })
  eq(pend and pend.pending, true, "revert with on_done is pending")
  drive(60000, function()
    if done then return true end
    polls = polls + 1
    if not ts.lease_live(V.id) then live_all = false end
    local took = ts.lease(V.id, sleeper, 30)
    if took then refused_all = false; ts.release(V.id, sleeper) end
    pause(50)
    return done ~= nil
  end)
  uv.update_time()
  local took_ms = uv.now() - t0
  uv.os_setenv("PATH", oldpath)
  T.REVERT_GIT_TIMEOUT_S, T.REVERT_LEASE_SLACK_S = saved_t, saved_s
  if sleeper_h then pcall(uv.process_kill, sleeper_h, "sigkill") end
  ok(done and done.r ~= nil, "the slow revert finished (" .. tostring(done and done.c) .. " " .. tostring(done and done.w) .. ")")
  io.write(string.format("thread_lifehard: slow revert took %d ms, %d lease probes\n", took_ms, polls))
  ok(took_ms > 3000, "it ran longer than one step's lease (" .. took_ms .. " ms)")
  ok(polls > 5, "the lease was probed while it ran (" .. polls .. " probes)")
  ok(live_all, "the thread's lease stayed live for the whole revert")
  ok(refused_all, "another process trying to take the thread mid-revert was refused every time")
  eq(sys.stat(V.cwd .. "/v.txt"), nil, "the revert removed the uncommitted file")

  -- ---- BMUX-251: pruning never drops the only copy -------------------------------------
  local W = assert(ts.create_worktree{ repo = repo, title = "many reverts", base = "main" })
  F.commit_in(W, "w1.txt", "only here\n", "W unpushed work")
  local wsha = (sh("git -C " .. q(W.cwd) .. " rev-parse HEAD"))
  local r1, c1, w1 = T.revert(W.id, 0, { force = true, discard_foreign = true })
  ok(r1 ~= nil, "revert 1 drops the unpushed commit (" .. tostring(c1) .. " " .. tostring(w1) .. ")")
  local first_ref = r1 and r1.safety_ref
  local second_sha
  for i = 2, 7 do
    local ri = T.revert(W.id, 0, { force = true, discard_foreign = true })
    ok(ri ~= nil, "revert " .. i)
    if i == 2 and ri then second_sha = ri.safety_sha end
  end
  local prefs = sh(G .. "for-each-ref --format='%(refname)' refs/boggart/" .. W.id .. "/")
  local npre = 0
  for _ in prefs:gmatch("/pre%-revert%-%d+") do npre = npre + 1 end
  eq(npre, 5, "pre-revert refs are pruned to the newest 5")
  ok(not prefs:find(first_ref, 1, true), "the oldest one's own ref is gone")
  local aref = "refs/boggart/" .. W.id .. "/pre-revert-archive"
  eq(select(2, sh(G .. "merge-base --is-ancestor " .. wsha .. " " .. aref)), 0,
    "the unpushed commit is reachable from " .. aref)
  eq((sh(G .. "show " .. wsha .. ":w1.txt")), "only here", "and git show returns it")
  ok(second_sha ~= nil and select(2, sh(G .. "merge-base --is-ancestor " .. second_sha .. " " .. aref)) ~= 0,
    "a pre-revert ref whose content is elsewhere is pruned, not archived")
  -- removal and gc's collapse keep it too
  local n = ts.collapse_refs(repo, W.id)
  ok(n > 0, "collapse_refs dropped the per-thread refs")
  eq(select(2, sh(G .. "merge-base --is-ancestor " .. wsha .. " refs/boggart/archive/" .. W.id)), 0,
    "after collapse_refs the unpushed commit is reachable from refs/boggart/archive/<id>")

  -- ---- BMUX-237 item 3: gc's git runs off the serve loop ------------------------------
  -- every git call of a gc pass is a proc child with a deadline that yields:
  -- with each one slowed down, a 20 ms timer on the loop keeps ticking
  uv.os_setenv("SLOWGIT_S", "0.1")
  uv.os_setenv("PATH", bindir .. ":" .. oldpath)
  local gdone
  local ticks, last_tick, max_gap = 0, uv.now(), 0
  local ticker = uv.new_timer()
  uv.timer_start(ticker, 20, 20, function()
    uv.update_time()
    local now = uv.now()
    if now - last_tick > max_gap then max_gap = now - last_tick end
    last_tick, ticks = now, ticks + 1
  end)
  uv.update_time()
  local g0 = uv.now()
  life.async(function() return life.gc({ dry_run = true }) end, function(r) gdone = r or false end, "lh-gc")
  drive(120000, function() return gdone ~= nil end)
  uv.update_time()
  local g_ms = uv.now() - g0
  uv.timer_stop(ticker); uv.close(ticker)
  uv.os_setenv("PATH", oldpath); uv.os_unsetenv("SLOWGIT_S")
  ok(type(gdone) == "table", "the gc pass finished")
  ok(g_ms > 1000, "with slow git it took a while (" .. g_ms .. " ms)")
  io.write(string.format("thread_lifehard: gc with slow git took %d ms; %d loop ticks, longest gap %d ms\n",
    g_ms, ticks, max_gap))
  -- with the C git.run the whole pass is one gap; off the loop the longest
  -- gap is one scheduler turn. The bound is relative to the pass: on a loaded
  -- machine (load 200+) one turn can exceed a second, while a blocking pass
  -- would still be a single gap about as long as g_ms (BMUX-280). One stall
  -- of the whole machine can also be a third of the pass (2.8 of 6.2 s, with
  -- 284 of 308 ticks run: BTEST-40), so a pass that ticked for at least half
  -- its length kept turning too; a blocking one ticks for none of it.
  ok(ticks >= 20 and (max_gap * 3 < g_ms or ticks * 20 * 2 >= g_ms), string.format(
    "the loop kept turning meanwhile: %d ticks, longest gap %d ms of %d ms", ticks, max_gap, g_ms))

  -- ---- BMUX-237/258: nothing starts in a thread while gc removes it -------------------
  -- The removal yields on every git call. A prompt, a resume or another
  -- process's lease arriving then is refused, and the cleanup finishes; a
  -- turn never gets queued in a worktree that is being removed.
  -- mid_cleanup(t): hook the removal of t (its git status, the first yielding
  -- step) and its lease take; returns the probe results table and an unhook
  local function mid_cleanup(t)
    local seen = {}
    local real_dirty, real_lease, real_remove = ts.dirty_files, ts.lease, ts.remove
    local removing = false
    ts.remove = function(id, ...)
      if id ~= t.id then return real_remove(id, ...) end
      removing = true
      local res = table.pack(pcall(real_remove, id, ...))
      removing = false
      if not res[1] then error(res[2], 0) end
      return table.unpack(res, 2, res.n)
    end
    local sleeper_h, sleeper = uv.spawn("sleep", { args = { "60" } }, function() end)
    if sleeper then started[#started + 1] = sleeper end
    ts.dirty_files = function(cwd, ...)
      if removing and cwd == t.cwd and coroutine.isyieldable() and not seen.fired then
        seen.fired = true
        local sv, bv = http("GET", "/threads/" .. t.id)
        seen.view_op = type(bv) == "table" and type(bv.thread or bv) == "table" and (bv.thread or bv).op or nil
        if type(seen.view_op) == "table" then
          local so, bo = http("GET", "/threads/" .. t.id .. "/ops/" .. tostring(seen.view_op.id))
          seen.op_status, seen.op_body = so, type(bo) == "table" and bo.op or {}
        end
        seen.prompt, seen.prompt_body = http("POST", "/threads/" .. t.id .. "/prompt", { text = "keep working" })
        seen.active_after_prompt = api.active(t.id)
        seen.resume = { api.resume_thread(t.id) }
        seen.prompt2 = http("POST", "/threads/" .. t.id .. "/prompt", { text = "and again" })
      end
      return real_dirty(cwd, ...)
    end
    ts.lease = function(id, pid, ttl, ...)
      local r, e = real_lease(id, pid, ttl, ...)
      if removing and id == t.id and r and sleeper and pid ~= sleeper and not seen.lease_probe then
        local other = real_lease(id, sleeper, 30)
        seen.lease_probe = other == nil and "refused" or "taken"
        if other then ts.release(id, sleeper) end
      end
      return r, e
    end
    return seen, function()
      ts.dirty_files, ts.lease, ts.remove = real_dirty, real_lease, real_remove
      if sleeper_h then pcall(uv.process_kill, sleeper_h, "sigkill") end
    end
  end
  local function check_mid(seen, t, what)
    eq(seen.prompt, 409, what .. ": a prompt sent while the removal runs is refused 409 ("
      .. tostring(type(seen.prompt_body) == "table" and seen.prompt_body.error or seen.prompt_body) .. ")")
    eq(type(seen.prompt_body) == "table" and seen.prompt_body.code, "busy", "... code busy")
    eq(seen.active_after_prompt, nil, "... and no turn was queued")
    eq(seen.resume[1], nil, what .. ": resuming the thread is refused")
    eq(seen.resume[2], "busy", "... code busy")
    eq(seen.prompt2, 409, "... a second prompt too")
    eq(type(seen.view_op) == "table" and seen.view_op.kind, "cleanup",
      "... GET /threads/:id shows the cleanup op")
    eq(seen.op_status, 200, "... and its id is found at GET ops/:op")
    eq(seen.op_body and seen.op_body.state, "running", "... running")
    local so, bo = http("GET", "/threads/" .. t.id .. "/ops/" .. tostring(seen.view_op and seen.view_op.id))
    eq(so == 200 and bo.op and bo.op.state, "done", "... and done once the removal ended")
    eq(seen.lease_probe, "refused", what .. ": another process cannot take the thread's lease mid-removal")
    eq(ts.get(t.id).state, "landed", what .. ": the cleanup finished")
    eq(sys.stat(t.cwd), nil, "... the worktree is gone")
    local s3, b3 = http("POST", "/threads/" .. t.id .. "/prompt", { text = "after" })
    eq(s3, 409, "... a prompt afterwards is refused as landed")
    local _, bv = http("GET", "/threads/" .. t.id)
    local v = type(bv) == "table" and (bv.thread or bv) or {}
    ok(v.op == nil or v.op == json.null, "... and the claim was released")
  end
  local K = assert(ts.create_worktree{ repo = repo, title = "prompted mid-gc", base = "main" })
  land(K, "k1.txt")
  local seenk, unhook = mid_cleanup(K)
  s, b = http("POST", "/threads/gc", {})
  eq(s, 202, "POST /threads/gc for the mid-cleanup check")
  local kop = type(b) == "table" and b.op and b.op.id
  local krep
  drive(120000, function()
    local s2, b2 = http("GET", "/threads/gc/" .. tostring(kop))
    if s2 == 200 and type(b2) == "table" and b2.op and b2.op.state ~= "running" then krep = b2.op.result; return true end
    return false
  end)
  unhook()
  ok(krep ~= nil, "the gc op finished")
  ok(seenk.prompt ~= nil, "the prompt was sent while gc was removing K")
  check_mid(seenk, K, "gc")

  -- ---- BMUX-264: a failed removal is not use; a lease taken meanwhile stops it ---------
  local Q1 = assert(ts.create_worktree{ repo = repo, title = "removal fails", base = "main" })
  local old = os.time() - 30 * 86400
  assert(bog.db:run("UPDATE threads SET updated=? WHERE id=?", { old, Q1.id }))
  -- the branch moves while the checks run: refused after the lease was taken
  local q_head, lease_seen = head_of(G, Q1.branch), nil
  local real_dirty, real_lease = ts.dirty_files, ts.lease
  ts.lease = function(id, ...)
    local r, e = real_lease(id, ...)
    if id == Q1.id and r then
      lease_seen = ts.lease_live(Q1.id) and true or false
      F.commit_in(Q1, "q1.txt", "q1\n", "Q1 moves under the removal")
    end
    return r, e
  end
  local q1, q1code = ts.remove(Q1.id, { landed = true, expect_head = q_head })
  ts.lease = real_lease
  eq(lease_seen, true, "the removal had taken the lease")
  eq(q1, nil, "a removal whose branch moved is refused")
  eq(q1code, "head_moved", "... code head_moved")
  eq(ts.get(Q1.id).updated, old, "... and `updated` is what it was")
  ok(not ts.lease_live(Q1.id), "... and the lease is let go")
  -- another live process takes the lease while the checks run
  local q_h, q_pid = uv.spawn("sleep", { args = { "600" } }, function() end)
  assert(q_pid, "spawned a stand-in process")
  started[#started + 1] = q_pid
  local taken
  ts.dirty_files = function(cwd, ...)
    if cwd == Q1.cwd and not taken then taken = real_lease(Q1.id, q_pid, 600) and true or false end
    return real_dirty(cwd, ...)
  end
  local q2, q2code, q2why = ts.remove(Q1.id, { force = true, discard = true })
  ts.dirty_files = real_dirty
  eq(taken, true, "the other process took the lease during the checks")
  eq(q2, nil, "the removal is refused")
  eq(q2code, "in_use", "... code in_use (" .. tostring(q2why) .. ")")
  eq(sys.stat(Q1.cwd), "dir", "... the worktree is intact")
  eq(F.read(Q1.cwd .. "/q1.txt"), "q1\n", "... with its files")
  eq(ts.get(Q1.id).owner_pid, q_pid, "... and the lease is still the other process's")
  ts.release(Q1.id, q_pid)
  if q_h then pcall(uv.process_kill, q_h, "sigkill") end
  -- gone, so the passes below have no more threads to judge than they need
  ok(ts.remove(Q1.id, { force = true, discard = true, delete_branch = true }) ~= nil, "with the lease let go it is removed")

  -- ---- BMUX-292: a stopped child's git work is off the loop ----------------------------
  local K, ship = require("threadkids"), require("ship")
  local KP = assert(ts.create_worktree{ repo = repo, title = "has a child", base = "main" })
  K.by_agent[990001] = { thread_id = KP.id, agent_id = 990001 }
  local kid = assert(K.prepare{ parent_id = 990001, name = "stopped", task = "write", worktree = true })
  K.started(kid, { id = 990002 })
  write(kid.workdir .. "/half.txt", "half\n")
  local off_loop
  ts.dirty_files = function(cwd, ...)
    if cwd == kid.workdir and off_loop == nil then off_loop = ship.is_offloop() end
    return real_dirty(cwd, ...)
  end
  K.finished(990002, "stopped", "the parent's turn ended")
  local kr = ts.get(kid.thread_id)
  eq(kr.meta.child.outcome, "stopped", "the child's row says stopped at once")
  ok(K.busy(kid.thread_id) ~= nil, "... and the child is busy until its tree is settled")
  eq(api.claim(kid.thread_id, "test"), nil, "... so nothing removes it meanwhile")
  drive(60000, function() return K.busy(kid.thread_id) == nil end)
  ts.dirty_files = real_dirty
  K.by_agent[990001] = nil
  eq(off_loop, true, "its git ran off the loop")
  kr = ts.get(kid.thread_id)
  eq(kr.state, "idle", "a stopped child with edits ends idle")
  eq(kr.meta.child.uncommitted, 1, "... its uncommitted edit counted")
  eq(sys.stat(kid.workdir .. "/half.txt"), "file", "... and kept")
  for _, id in ipairs({ kid.thread_id, KP.id }) do
    ok(ts.remove(id, { force = true, discard = true, delete_branch = true }) ~= nil, "settled, " .. id .. " is removed")
  end

  -- ---- BMUX-253: a reused pid does not keep a job's row running ---------------------
  local okh, host = pcall(uv.os_gethostname)
  local h2, other_pid = uv.spawn("sleep", { args = { "60" } }, function() end)
  assert(other_pid, "spawned a stand-in unrelated process")
  started[#started + 1] = other_pid
  local function job_row(title, started_tok)
    local t = assert(ts.create_worktree{ repo = repo, title = title, base = "main" })
    local m = type(t.meta) == "table" and t.meta or {}
    m.runjob = { task = "x", child_pid = other_pid, child_host = okh and host or nil, child_started = started_tok }
    ts.set(t.id, { state = "running", meta = m })
    return t
  end
  local reused = job_row("reused pid", "lstart:Mon Jan  1 00:00:00 2001")
  local same = job_row("same child", ts.pid_started(other_pid))
  ok(ts.pid_started(other_pid) ~= nil, "pid_started reads a live process's start time")
  local tok = ts.pid_started(other_pid) or ""
  ok(tok:match("^ticks:%d+$") or tok:match("^bsd:%d+%.%d+$"), "... from the kernel, not ps (" .. tok .. ")")
  eq(ts.pid_started(other_pid), tok, "... the same answer each time")
  -- the in-process serve of a `boggart thread` command runs no auto cleanup
  -- timer; `boggart serve` does
  pcall(api.stop)
  api.start({ auto_cleanup = false })
  eq(api.auto_timer_on(), false, "a serve started with auto_cleanup=false (the thread CLI) has no auto cleanup timer")
  local cli_src = F.read("lua/threadcli.lua") or ""
  ok(cli_src:find("control.start({ socket = sock, auto_cleanup = false })", 1, true) ~= nil,
    "... and threadcli starts its serve that way")
  pcall(api.stop)
  api.start()
  eq(api.auto_timer_on(), true, "a default serve start has the timer")
  local rr = ts.get(reused.id)
  eq(rr.state, "idle", "a row whose child pid now names another process is recovered at start")
  eq(type(rr.meta.runjob) == "table" and rr.meta.runjob.child_pid, nil, "... and its child_pid is cleared")
  eq(ts.get(same.id).state, "running", "a row whose child is the same live process stays running")
  ok(require("runjob").clear_child(same.id, other_pid), "clear_child forgets an exited child")
  eq(ts.get(same.id).meta.runjob.child_pid, nil, "... child_pid is gone from the row")
  if h2 then pcall(uv.process_kill, h2, "sigkill") end
  ts.set(same.id, { state = "idle" })

  -- ---- BMUX-258: auto cleanup on landing ------------------------------------------------
  local L1 = assert(ts.create_worktree{ repo = repo, title = "lands", base = "main" })
  land(L1, "l1.txt")
  assert(git.checkpoint(L1.cwd, "refs/boggart/" .. L1.id .. "/turn-1"))
  local L2 = assert(ts.create_worktree{ repo = repo, title = "lands dirty", base = "main" })
  land(L2, "l2.txt")
  write(L2.cwd .. "/scratch.txt", "not committed\n")
  local L3 = assert(ts.create_worktree{ repo = repo, title = "lands bound", base = "main" })
  land(L3, "l3.txt")
  -- #6311: unpushed, leased by another process, busy in this serve
  local L4 = assert(ts.create_worktree{ repo = repo, title = "lands, then a local commit", base = "main" })
  land(L4, "l4.txt")
  F.commit_in(L4, "l4b.txt", "after landing\n", "L4 follow-up, never pushed")
  local l4_head = head_of(G, L4.branch)
  local L5 = assert(ts.create_worktree{ repo = repo, title = "lands, leased elsewhere", base = "main" })
  land(L5, "l5.txt")
  local l5_holder = uv.os_getppid and uv.os_getppid() or 1   -- a live process that is not this one
  assert(ts.lease(L5.id, l5_holder, 600))
  local L6 = assert(ts.create_worktree{ repo = repo, title = "lands, busy here", base = "main" })
  land(L6, "l6.txt")
  local free6, op6 = api.claim(L6.id, "test")
  assert(free6)
  eq(api.auto_cleanup_on(), false, "auto cleanup is off by default")
  pause(1000)   -- five timer periods
  eq(sys.stat(L1.cwd), "dir", "with auto cleanup off, a landed thread is not cleaned")
  s, b = http("POST", "/threads/auto_cleanup", { on = true })
  eq(s, 200, "POST /threads/auto_cleanup {on:true}")
  eq(type(b) == "table" and b.on, true, "... it is on")
  assert(T.bind(L3.id))
  local seenl, unhookl = mid_cleanup(L1)
  local cleaned = drive(120000, function() return ts.get(L1.id).state == "landed" end)
  ok(cleaned, "with auto cleanup on, the landed thread is cleaned without gc")
  -- L1 turns "landed" mid-pass, so the pass that cleaned it may still be
  -- running. Wait for the next pass to finish, not for a fixed time: on a
  -- loaded machine a pass of slow git calls outlasts any sleep, and
  -- last_auto would still be nil or an earlier pass.
  local pass_then = api.last_auto
  ok(drive(120000, function() return api.last_auto ~= nil and api.last_auto ~= pass_then end),
    "an auto cleanup pass finished after L1 was cleaned")
  unhookl()
  ok(seenl.prompt ~= nil, "a prompt was sent while the auto pass was removing L1")
  check_mid(seenl, L1, "auto cleanup")
  eq(sys.stat(L1.cwd), nil, "... its worktree is gone")
  ok(not F.branch_exists(G, L1.branch), "... its branch is gone")
  eq((sh(G .. "for-each-ref --format='%(refname)' refs/boggart/" .. L1.id .. "/")), "", "... its per-turn refs are gone")
  eq(select(2, sh(G .. "rev-parse --verify --quiet refs/boggart/archive/" .. L1.id)), 0, "... the archive ref exists")
  eq(sys.stat(L2.cwd), "dir", "a dirty landed thread is kept")
  eq(F.read(L2.cwd .. "/scratch.txt"), "not committed\n", "... with its uncommitted file")
  eq(sys.stat(L3.cwd), "dir", "the bound landed thread is kept")
  local la2 = api.last_auto
  ok(la2 and la2.result and kept_entry(la2.result, L3.id) and kept_entry(la2.result, L3.id).reason == "bound",
    "... reported as kept, reason bound")
  ok(la2 and la2.result and kept_entry(la2.result, L2.id) ~= nil, "... and the dirty one as kept")
  eq(sys.stat(L4.cwd), "dir", "a landed thread with an unpushed commit after it is kept")
  eq(head_of(G, L4.branch), l4_head, "... its branch still holds the unpushed commit")
  ok(la2 and la2.result and kept_entry(la2.result, L4.id) ~= nil, "... reported as kept ("
    .. tostring(la2 and la2.result and kept_entry(la2.result, L4.id) and kept_entry(la2.result, L4.id).why) .. ")")
  eq(sys.stat(L5.cwd), "dir", "a landed thread another live process holds is kept")
  ok(F.branch_exists(G, L5.branch), "... with its branch")
  ok(la2 and la2.result and kept_entry(la2.result, L5.id) ~= nil, "... reported as kept")
  eq(sys.stat(L6.cwd), "dir", "a landed thread busy in this serve is kept")
  ok(F.branch_exists(G, L6.branch), "... with its branch")
  ok(la2 and la2.result and kept_entry(la2.result, L6.id) ~= nil, "... reported as kept")
  free6("dirty", "it has an uncommitted change")
  s, b = http("GET", "/threads/" .. L6.id .. "/ops/" .. op6.id)
  ok(s == 200 and b.op.state == "failed" and b.op.code == "dirty" and b.op.error == "it has an uncommitted change",
    "a removal that was refused ends as a failed op (" .. tostring(s) .. ")")
  ts.release(L5.id, l5_holder)
  s, b = http("POST", "/threads/auto_cleanup", { on = false })
  eq(type(b) == "table" and b.on, false, "auto cleanup switched off again")
  assert(T.unbind())
  uv.os_unsetenv("BOGGART_GH")
end, debug.traceback)

teardown()
F.finish(result_ok, result_err)
