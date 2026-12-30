-- thread_multirepo.lua -- BMUX-221: one thread working in several
-- repositories, against throwaway repos with bare origins and an in-process
-- serve on a unix socket.
--   #6265  POST /threads {repo, repos} opens one thread with a worktree on the
--          same branch in each repository; GET /threads/:id/diff?repo= returns
--          that repository's changes; commit acts per repository ({repo}), or
--          on every repository with changes, and a commit that fails in one
--          after another succeeded is reported (partial, committed, failed)
--          push and PR act per repository ({repo}) or on every repository with
--          commits; one failing after another succeeded is reported (partial,
--          done, failed, warning) and all failing names each repository
--   #6266  reverting a turn restores every repository and reports any it
--          skipped (no checkpoint for that turn)
--   a single-repo thread is unchanged (no `repos` on the row or the diff);
--   removal judges every repository (unpushed commits in the second keep the
--   thread unless forced) and removes every worktree; {repos: "project"}
--   takes the project's other git roots and leaves its worktree roots out
-- Skips (77) when git or curl is missing; POSIX only.
local uv = require("uv")
if package.config:sub(1, 1) ~= "/" then io.write("thread_multirepo: POSIX only, skipping\n"); os.exit(77) end
local F = dofile("tests/thread_fixture.lua")("thread_multirepo")
local ok, eq, sh, q, write = F.ok, F.eq, F.sh, F.q, F.write
if not F.have("curl") then io.write("thread_multirepo: curl not on PATH, skipping\n"); os.exit(77) end
local ts = require("threadstore")
local T = require("threadops")
local json = require("json")
local sched = (bog and bog.sched) or require("sched")

local sdir = dofile("tests/scratch_guard.lua").dir("mr")
local sock = sdir .. "/s"
local control_up = false
local children = {}
local function teardown()
  if control_up then pcall(function() require("control").stop() end); pcall(uv.run, "nowait") end
  for _, h in ipairs(children) do pcall(uv.process_kill, h, "sigkill") end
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

local function request(method, path, body)
  local out = F.real .. "/curl-" .. tostring(uv.hrtime()) .. ".out"
  local args = { "-sS", "--max-time", "60", "--unix-socket", sock, "-X", method, "-o", out, "-w", "%{http_code}" }
  if body ~= nil then
    args[#args + 1] = "-H"; args[#args + 1] = "content-type: application/json"
    args[#args + 1] = "--data-binary"; args[#args + 1] = json.encode(body)
  end
  args[#args + 1] = "http://localhost" .. path
  local pipe = uv.new_pipe(false)
  local code_text, done = "", false
  local h = assert(uv.spawn("curl", { args = args, stdio = { nil, pipe, nil } }, function() done = true end))
  children[#children + 1] = h
  uv.read_start(pipe, function(_, data) if data then code_text = code_text .. data end end)
  drive(60000, function() return done end)
  pcall(uv.read_stop, pipe); pcall(uv.close, pipe)
  drive(100, function() return false end)
  local text = F.read(out) or ""
  os.remove(out)
  local okj, dec = pcall(json.decode, text)
  return tonumber(code_text), okj and dec or text
end

-- `boggart thread --socket <sock> ...` as a child, the loop turning meanwhile
local function cli(args, cwd)
  local argv = { "thread", "--socket", sock }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local outp, errp = uv.new_pipe(false), uv.new_pipe(false)
  local so, se, done, rc = "", "", false, nil
  local h = assert(uv.spawn(uv.exepath(), { args = argv, cwd = cwd, stdio = { nil, outp, errp } },
    function(code) done = true; rc = code end))
  children[#children + 1] = h
  uv.read_start(outp, function(_, d) if d then so = so .. d end end)
  uv.read_start(errp, function(_, d) if d then se = se .. d end end)
  drive(60000, function() return done end)
  drive(100, function() return false end)
  for _, p in ipairs({ outp, errp }) do pcall(uv.read_stop, p); pcall(uv.close, p) end
  return so, se, rc
end

local function wait_op(id, op)
  local res
  drive(60000, function()
    local s, b = request("GET", "/threads/" .. id .. "/ops/" .. op)
    if s == 200 and type(b) == "table" and b.op and b.op.state ~= "running" then res = b.op; return true end
    return false
  end)
  return res
end

local function paths(files)
  local out = {}
  for _, f in ipairs(files or {}) do out[#out + 1] = f.path end
  table.sort(out)
  return table.concat(out, ",")
end

local result_ok, result_err = xpcall(function()
  local A, GA = F.new_repo("app")
  local B, GB = F.new_repo("lib")
  local C = F.new_repo("docs")
  local control = require("control")
  assert(control.start{ socket = sock })
  control_up = true
  -- a project whose roots are the two repositories: thread worktrees join it
  local P = require("project")
  assert(P.create("mr", { A, B }))
  assert(P.switch("mr"))

  -- ---- #6265: one thread, a worktree in each repository --------------------------
  local s, b = request("POST", "/threads", { repo = A, repos = { B }, title = "two repos", base = "main" })
  eq(s, 201, "POST /threads with repos answers 201 (" .. (type(b) == "table" and tostring(b.error) or tostring(b)) .. ")")
  local th = type(b) == "table" and b.thread or {}
  local id = th.id
  ok(type(th.repos) == "table" and #th.repos == 2, "the thread lists two repositories")
  local ra, rb = th.repos and th.repos[1] or {}, th.repos and th.repos[2] or {}
  eq(ra.name, "app", "the first is app")
  eq(ra.primary, true, "... and primary")
  eq(rb.name, "lib", "the second is lib")
  eq(ra.cwd, th.cwd, "the primary worktree is the thread's cwd")
  eq(sys.stat(rb.cwd or "/nope"), "dir", "lib has its own worktree")
  eq((sh("git -C " .. q(rb.cwd) .. " branch --show-current")), th.branch, "... on the thread's branch")
  eq(select(2, sh(GB .. "rev-parse --verify -q refs/boggart/" .. id .. "/turn-0")), 0, "... with its turn-0 checkpoint")
  local proj_roots = P.roots("mr")
  local rooted = false
  for _, r in ipairs(proj_roots) do if r == rb.cwd then rooted = true end end
  ok(rooted, "lib's worktree is a project root")

  -- turn 1: a file in each
  write(th.cwd .. "/a1.txt", "app turn 1\n")
  write(rb.cwd .. "/b1.txt", "lib turn 1\n")
  assert(T.checkpoint_turn(ts.get(id)))
  eq(select(2, sh(GB .. "rev-parse --verify -q refs/boggart/" .. id .. "/turn-1")), 0, "turn 1 is checkpointed in lib too")

  s, b = request("GET", "/threads/" .. id .. "/diff?repo=app")
  eq(s, 200, "GET diff?repo=app")
  eq(type(b) == "table" and paths(b.files), "a1.txt", "... app's change alone")
  eq(type(b) == "table" and b.repo, "app", "... named")
  s, b = request("GET", "/threads/" .. id .. "/diff?repo=lib")
  eq(s, 200, "GET diff?repo=lib")
  eq(type(b) == "table" and paths(b.files), "b1.txt", "... lib's change alone")
  s, b = request("GET", "/threads/" .. id .. "/diff")
  eq(type(b) == "table" and paths(b.files), "a1.txt", "without repo the diff is the primary's, as before")
  ok(type(b) == "table" and type(b.repos) == "table" and #b.repos == 2, "... and names both repositories")
  s = request("GET", "/threads/" .. id .. "/diff?repo=nope")
  eq(s, 404, "an unknown repository is 404")
  s, b = request("POST", "/threads/" .. id .. "/diff", { repo = "lib", format = "stat" })
  eq(s, 202, "POST diff {repo} is accepted")
  local dop = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(dop and dop.result and paths(dop.result.files), "b1.txt", "... and computes lib's diff")
  -- a turn's diff per repository: lib's turn 1 reads lib's own turn refs
  s, b = request("GET", "/threads/" .. id .. "/turns/1/diff?repo=lib")
  eq(s, 200, "GET turns/1/diff?repo=lib")
  eq(type(b) == "table" and paths(b.files), "b1.txt", "... lib's turn 1 alone")
  s, b = request("GET", "/threads/" .. id .. "/turns/1/diff?repo=app")
  eq(type(b) == "table" and paths(b.files), "a1.txt", "turns/1/diff?repo=app is the primary's turn")
  s, b = request("GET", "/threads/" .. id .. "/turns/1/diff")
  eq(type(b) == "table" and paths(b.files), "a1.txt", "without repo the turn diff is the primary's, as before")
  s = request("GET", "/threads/" .. id .. "/turns/1/diff?repo=nope")
  eq(s, 404, "a turn diff for an unknown repository is 404")

  -- commit one repository
  s, b = request("POST", "/threads/" .. id .. "/commit", { message = "lib only", repo = "lib", confirm = true })
  eq(s, 202, "POST commit {repo: lib}")
  local op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "done", "... done (" .. tostring(op and op.error) .. ")")
  eq((sh("git -C " .. q(rb.cwd) .. " log -1 --format=%s")), "lib only", "lib has the commit")
  eq((sh("git -C " .. q(th.cwd) .. " log -1 --format=%s")), "init", "app does not")
  eq((sh("git -C " .. q(th.cwd) .. " status --porcelain")), "?? a1.txt", "... its change still uncommitted")

  -- commit every repository with changes
  write(rb.cwd .. "/b2.txt", "lib more\n")
  s, b = request("POST", "/threads/" .. id .. "/commit", { message = "both", confirm = true })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "done", "a commit without repo commits every repository (" .. tostring(op and op.error) .. ")")
  local res = op and op.result or {}
  eq(type(res.committed) == "table" and table.concat(res.committed, ","), "app,lib", "... app and lib")
  eq(res.partial, nil, "... not partial")
  eq((sh("git -C " .. q(th.cwd) .. " log -1 --format=%s")), "both", "app has it")
  eq((sh("git -C " .. q(rb.cwd) .. " log -1 --format=%s")), "both", "lib has it")

  -- ---- push and pull requests per repository -------------------------------------
  -- push one repository
  s, b = request("POST", "/threads/" .. id .. "/push", { repo = "lib", confirm = true })
  eq(s, 202, "POST push {repo: lib}")
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "done", "... done (" .. tostring(op and op.error) .. ")")
  eq(select(2, sh("git -C " .. q(F.real .. "/lib.git") .. " rev-parse --verify -q refs/heads/" .. q(th.branch))), 0,
    "lib's origin has the thread's branch")
  ok(select(2, sh("git -C " .. q(F.real .. "/app.git") .. " rev-parse --verify -q refs/heads/" .. q(th.branch))) ~= 0,
    "app's origin does not")
  s = request("POST", "/threads/" .. id .. "/push", { repo = "nope", confirm = true })
  eq(s, 404, "POST push {repo: nope} is 404")
  -- every repository with commits; app's push fails (a pre-push hook), lib's goes: reported
  local phooks = F.real .. "/pushhooks"
  sys.mkdir_p(phooks)
  write(phooks .. "/pre-push", "#!/bin/sh\necho push refused by hook >&2\nexit 1\n")
  sh("chmod +x " .. q(phooks .. "/pre-push"))
  sh(GA .. "config core.hooksPath " .. q(phooks))
  F.commit_in({ cwd = rb.cwd }, "b2b.txt", "more lib\n", "lib again")
  s, b = request("POST", "/threads/" .. id .. "/push", { confirm = true })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  res = op and op.result or {}
  eq(op and op.state, "done", "a push that fails in one repository is still reported (" .. tostring(op and op.error) .. ")")
  eq(res.partial, true, "... partial")
  eq(type(res.done) == "table" and table.concat(res.done, ","), "lib", "... pushed in lib")
  ok(type(res.failed) == "table" and res.failed[1] and res.failed[1].name == "app", "... failed in app")
  ok(type(res.warning) == "string" and res.warning:find("NOT in app", 1, true) ~= nil,
    "... the warning names app (" .. tostring(res.warning) .. ")")
  eq((sh("git -C " .. q(F.real .. "/lib.git") .. " log -1 --format=%s " .. q(th.branch))), "lib again",
    "lib's origin has the new commit")
  -- every push failing is an error naming each repository
  sh(GB .. "config core.hooksPath " .. q(phooks))
  F.commit_in({ cwd = rb.cwd }, "b2c.txt", "and more\n", "lib third")
  s, b = request("POST", "/threads/" .. id .. "/push", { confirm = true })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "failed", "a push failing everywhere fails")
  ok(tostring(op and op.error):find("app:", 1, true) and tostring(op and op.error):find("lib:", 1, true),
    "... naming each repository (" .. tostring(op and op.error) .. ")")
  ok(tostring(op and op.error):find("^push failed in every repository") ~= nil, "... in words that read")
  -- the hook's text on a terminal is the CLI's to clean (BMUX-314)
  write(phooks .. "/pre-push", "#!/bin/sh\nprintf 'no \\033]0;owned\\007\\033[2Jway\\n' >&2\nexit 1\n")
  sh(GB .. "config --unset core.hooksPath")
  do
    local so, se, rc = cli({ "push", id, "--yes" }, A)
    eq(rc, 1, "thread push that fails in app exits 1 (" .. se .. ")")
    ok(so:find("app%s+FAILED") ~= nil and so:find("no way", 1, true) ~= nil and not so:find("[\27\7]"),
      "... its line carries no escapes: " .. string.format("%q", so))
    ok(se:find("warning: ", 1, true) ~= nil and not se:find("[\27\7]"), "... nor the warning: " .. string.format("%q", se))
  end
  -- every branch that would be pushed is asked for, not the first one's only
  do
    local row = ts.get(id)
    local meta = row.meta
    sh("git -C " .. q(rb.cwd) .. " checkout -q -b lib-own")
    meta.repos[1].branch = "lib-own"
    row = assert(ts.set(id, { meta = meta }))
    F.commit_in({ cwd = rb.cwd }, "b2d.txt", "own\n", "lib own branch")
    local perm = require("perm")
    local decide0 = perm.decide
    perm.decide = function(_, i) return i.command:find("git push", 1, true) and "ask" or "allow" end
    local pr, pcode, pwhy = T.push_repos(row, "origin", {})
    perm.decide = function(_, i) return i.command:find("lib-own", 1, true) and "deny" or "allow" end
    local dr, dcode = T.push_repos(row, "origin", { confirmed = true })
    perm.decide = decide0
    ok(pr == nil and pcode == "confirm_required" and tostring(pwhy):find(th.branch, 1, true) ~= nil
      and tostring(pwhy):find("lib-own", 1, true) ~= nil, "the question names both branches: " .. tostring(pwhy))
    ok(dr == nil and dcode == "forbidden", "a rule against the second branch refuses the push (" .. tostring(dcode) .. ")")
    sh("git -C " .. q(rb.cwd) .. " checkout -q " .. q(th.branch) .. "; git -C " .. q(rb.cwd) .. " merge -q --ff-only lib-own; "
      .. "git -C " .. q(rb.cwd) .. " branch -q -D lib-own")
    meta.repos[1].branch = th.branch
    assert(ts.set(id, { meta = meta }))
  end
  sh(GA .. "config --unset core.hooksPath"); sh(GB .. "config --unset core.hooksPath")
  -- pull requests: one per repository; gh fails for lib, app's opens: reported
  local gh = F.real .. "/gh"
  write(gh, "#!/bin/sh\n"
    .. "case \"$(pwd)\" in *lib*) echo 'gh: lib refused' >&2; exit 1;; esac\n"
    .. "echo https://github.com/o/app/pull/7\n")
  sh("chmod +x " .. q(gh))
  local saved_gh = T.gh_bin
  T.gh_bin = function() return gh end
  s, b = request("POST", "/threads/" .. id .. "/pr", { confirm = true, title = "both repos" })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  T.gh_bin = saved_gh
  res = op and op.result or {}
  eq(op and op.state, "done", "a PR that opens in one repository and fails in the other is reported ("
    .. tostring(op and op.error) .. ")")
  eq(res.partial, true, "... partial")
  eq(type(res.done) == "table" and table.concat(res.done, ","), "app", "... opened in app")
  eq(res.url, "https://github.com/o/app/pull/7", "... with app's URL")
  ok(type(res.failed) == "table" and res.failed[1] and res.failed[1].name == "lib"
    and tostring(res.failed[1].error):find("lib refused", 1, true), "... failed in lib with gh's words")
  local prs = T.prs(ts.get(id))
  eq(#prs, 1, "one PR linked on the thread")
  eq(prs[1] and prs[1].repo, "app", "... recorded for app")
  eq(select(2, sh("git -C " .. q(F.real .. "/app.git") .. " rev-parse --verify -q refs/heads/" .. q(th.branch))), 0,
    "app's branch was pushed for its PR")
  -- app's pull request was merged elsewhere: its state is read again before
  -- the push, and a new one is opened instead of "updating" it (BMUX-314)
  write(gh, "#!/bin/sh\n"
    .. "case \"$(pwd)\" in *lib*) echo https://github.com/o/lib/pull/3; exit 0;; esac\n"
    .. "if [ \"$1 $2\" = 'pr view' ]; then echo '{\"number\":7,\"url\":\"https://github.com/o/app/pull/7\",\"state\":\"MERGED\","
    .. "\"headRefName\":\"" .. th.branch .. "\"}'; exit 0; fi\n"
    .. "echo https://github.com/o/app/pull/8\n")
  T.gh_bin = function() return gh end
  F.commit_in({ cwd = th.cwd }, "a2b.txt", "after the merge\n", "app again")
  s, b = request("POST", "/threads/" .. id .. "/pr", { repo = "app", confirm = true, title = "app again" })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  res = op and op.result or {}
  eq(op and op.state, "done", "a second PR from app (" .. tostring(op and op.error) .. ")")
  eq(res.url, "https://github.com/o/app/pull/8", "... is a new pull request: the first is merged")
  local by = {}
  for _, p in ipairs(T.prs(ts.get(id))) do by[p.url] = p.state end
  eq(by["https://github.com/o/app/pull/7"], "merged", "... and the thread knows that")
  -- one gh cannot read is not pushed to
  write(gh, "#!/bin/sh\necho 'could not connect' >&2; exit 1\n")
  F.commit_in({ cwd = th.cwd }, "a2c.txt", "third\n", "app third")
  s, b = request("POST", "/threads/" .. id .. "/pr", { repo = "app", confirm = true })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "failed", "a linked PR that cannot be read fails the verb")
  ok(sh("git -C " .. q(F.real .. "/app.git") .. " log -1 --format=%s " .. q(th.branch)) ~= "app third", "... with nothing pushed")
  T.gh_bin = saved_gh

  -- one repository's commit fails after the other's succeeded: said, not hidden
  local hooks = F.real .. "/failhooks"
  sys.mkdir_p(hooks)
  write(hooks .. "/pre-commit", "#!/bin/sh\necho refused by hook >&2\nexit 1\n")
  sh("chmod +x " .. q(hooks .. "/pre-commit"))
  sh(GB .. "config core.hooksPath " .. q(hooks))
  write(th.cwd .. "/a3.txt", "x\n")
  write(rb.cwd .. "/b3.txt", "y\n")
  s, b = request("POST", "/threads/" .. id .. "/commit", { message = "half", confirm = true })
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  res = op and op.result or {}
  eq(op and op.state, "done", "a commit that fails in one repository after the other is still reported")
  eq(res.partial, true, "... partial")
  eq(type(res.committed) == "table" and table.concat(res.committed, ","), "app", "... committed in app")
  ok(type(res.failed) == "table" and res.failed[1] and res.failed[1].name == "lib", "... failed in lib")
  ok(type(res.warning) == "string" and res.warning:find("NOT committed in lib", 1, true) ~= nil,
    "... and the warning says so (" .. tostring(res.warning) .. ")")
  sh(GB .. "config --unset core.hooksPath")
  sh("git -C " .. q(rb.cwd) .. " add -A && git -C " .. q(rb.cwd) .. " commit -q -m b3")

  -- ---- #6266: a revert restores both ----------------------------------------------
  -- turn 2: more files, uncommitted
  assert(T.checkpoint_turn(ts.get(id)))
  write(th.cwd .. "/a4.txt", "late app\n")
  write(rb.cwd .. "/b4.txt", "late lib\n")
  assert(T.checkpoint_turn(ts.get(id)))
  local r, c, w = T.revert(id, 1, { force = true, files_only = true })
  ok(r ~= nil, "revert to turn 1 (" .. tostring(c) .. " " .. tostring(w) .. ")")
  r = r or {}
  eq(type(r.repos) == "table" and #r.repos, 2, "... both repositories reverted")
  eq(type(r.skipped) == "table" and #r.skipped, 0, "... none skipped")
  eq(sys.stat(th.cwd .. "/a4.txt"), nil, "app's later file is gone")
  eq(sys.stat(rb.cwd .. "/b4.txt"), nil, "lib's later file is gone")
  eq(sys.stat(rb.cwd .. "/b2.txt"), nil, "lib's committed-after file is gone too")
  eq(F.read(rb.cwd .. "/b1.txt"), "lib turn 1\n", "lib is as turn 1 left it")
  eq(F.read(th.cwd .. "/a1.txt"), "app turn 1\n", "app is as turn 1 left it")
  ok(r.repos and r.repos[2] and r.repos[2].exact == true, "lib's tree is exactly turn 1's")

  -- a repository without that turn's checkpoint is skipped and named
  sh(GB .. "update-ref -d refs/boggart/" .. id .. "/turn-0")
  r, c, w = T.revert(id, 0, { force = true, files_only = true })
  ok(r ~= nil, "revert to turn 0 with lib's checkpoint gone (" .. tostring(c) .. " " .. tostring(w) .. ")")
  r = r or {}
  eq(type(r.skipped) == "table" and #r.skipped, 1, "... one repository skipped")
  eq(r.skipped and r.skipped[1] and r.skipped[1].name, "lib", "... lib")
  eq(r.skipped and r.skipped[1] and r.skipped[1].code, "no_checkpoint", "... no_checkpoint")
  ok(type(r.warning) == "string" and r.warning:find("lib", 1, true) ~= nil, "... the warning names it")
  eq(sys.stat(th.cwd .. "/a1.txt"), nil, "app went back to turn 0")
  eq(F.read(rb.cwd .. "/b1.txt"), "lib turn 1\n", "lib was left alone")

  -- ---- a single-repo thread is unchanged ------------------------------------------
  s, b = request("POST", "/threads", { repo = C, title = "one repo", base = "main" })
  eq(s, 201, "a single-repo thread opens as before")
  local one = type(b) == "table" and b.thread or {}
  eq(one.repos, nil, "... with no repos field")
  s, b = request("GET", "/threads/" .. tostring(one.id) .. "/diff")
  eq(s, 200, "... its diff answers")
  eq(type(b) == "table" and b.repo, nil, "... with no repo field")

  -- ---- refusals --------------------------------------------------------------------
  local mv, mcode, mwhy = require("threadmove").export(id)
  eq(mv, nil, "a multi-repo thread cannot be moved to another serve")
  ok(mcode == "conflict" and tostring(mwhy):find("several repositories", 1, true) ~= nil, "... said so (" .. tostring(mwhy) .. ")")
  s = request("POST", "/threads", { repo = A, repos = { A }, title = "self" })
  eq(s, 400, "a thread cannot name its own repository twice")
  s = request("POST", "/threads", { repo = A, repos = { "relative/path" } })
  eq(s, 400, "repos must be absolute paths")
  local before = #ts.list({})
  s = request("POST", "/threads", { repo = A, repos = { F.real .. "/not-a-repo" }, title = "bad" })
  eq(s, 400, "a path that is no repository refuses the whole thread")
  eq(#ts.list({}), before, "... and leaves no thread behind")

  -- ---- removal judges every repository -------------------------------------------
  F.commit_in({ cwd = rb.cwd }, "b5.txt", "unpushed\n", "lib unpushed")
  local rm, rcode = ts.remove(id, { discard = true })
  eq(rm, nil, "remove refuses while lib has commits on no remote")
  eq(rcode, "unpushed", "... unpushed")
  eq(sys.stat(rb.cwd), "dir", "... nothing removed")
  rm, rcode = ts.remove(id, { discard = true, force = true })
  ok(rm ~= nil, "forced, the thread is removed (" .. tostring(rcode) .. ")")
  eq(sys.stat(th.cwd), nil, "app's worktree is gone")
  eq(sys.stat(rb.cwd), nil, "lib's worktree is gone")
  eq(select(2, sh(GB .. "rev-parse --verify -q refs/boggart/" .. id .. "/final")), 0, "lib's final checkpoint is kept")
  ok(F.branch_exists(GB, th.branch), "lib's branch is kept")

  -- ---- repos: "project" -------------------------------------------------------------
  s, b = request("POST", "/threads", { project = "mr", repos = "project", title = "from project", base = "main" })
  eq(s, 201, "POST /threads {project, repos: project} (" .. (type(b) == "table" and tostring(b.error) or "") .. ")")
  local pt = type(b) == "table" and b.thread or {}
  eq(type(pt.repos) == "table" and #pt.repos, 2, "... a worktree in both of the project's repositories")
  -- the new worktrees are project roots now; a second thread still takes the two repositories only
  s, b = request("POST", "/threads", { project = "mr", repos = "project", title = "again", base = "main" })
  local pt2 = type(b) == "table" and b.thread or {}
  eq(type(pt2.repos) == "table" and #pt2.repos, 2, "... and thread worktrees among the roots are left out")
  -- a removal right after a turn waits for the other repositories' checkpoints
  do
    s, b = request("POST", "/threads", { project = "mr", repos = "project", title = "removed at once", base = "main" })
    local pq = type(b) == "table" and b.thread or {}
    write(pq.repos[2].cwd .. "/late.txt", "late\n")
    local ship = require("ship")
    local real_cp, gone, held, late = ship.checkpoint_any, false, false, nil
    ship.checkpoint_any = function(dir, ref)
      if dir == pq.repos[2].cwd and ref:find("/turn-1", 1, true) and not held then
        held = true
        -- the removal below answers only once this is done: a bound, not a wait
        local t0 = uv.hrtime()
        while not gone and (uv.hrtime() - t0) / 1e9 < 3 do require("proc").sleep(0.05) end
        late = { real_cp(dir, ref) }
        return table.unpack(late)
      end
      return real_cp(dir, ref)
    end
    local cp
    local tm = uv.new_timer()
    uv.timer_start(tm, 0, 0, function() cp = T.checkpoint_turn(ts.get(pq.id)) end)
    drive(30000, function() return cp ~= nil and held end)
    uv.close(tm)
    eq(T.extra_checkpoints_pending(pq.id), 1, "lib's checkpoint is still being taken")
    s, b = request("DELETE", "/threads/" .. pq.id .. "?discard=1&force=1")
    gone = true
    eq(s, 200, "DELETE meanwhile (" .. (type(b) == "table" and tostring(b.error) or tostring(b)) .. ")")
    drive(30000, function() return T.extra_checkpoints_pending(pq.id) == 0 end)
    ship.checkpoint_any = real_cp
    ok(late and late[1] ~= nil, "... waited: the checkpoint was taken in a worktree still there ("
      .. tostring(late and late[2]) .. ")")
    eq((sh(GB .. "for-each-ref --format='%(refname)' refs/boggart/" .. pq.id .. "/turn-1")), "", "leaves no turn ref in lib")
  end
  F.commit_in({ cwd = pt.repos[2].cwd }, "p.txt", "p\n", "unpushed in lib")
  s, b = request("DELETE", "/threads/" .. pt.id .. "?discard=1")
  eq(s, 409, "DELETE refuses while the second repository has unpushed commits")
  eq(type(b) == "table" and b.code, "unpushed", "... unpushed")
  s, b = request("DELETE", "/threads/" .. pt.id .. "?discard=1&force=1")
  eq(s, 200, "DELETE ?force=1 removes the multi-repo thread")
  ok(type(b) == "table" and type(b.repos) == "table" and b.repos[1] and b.repos[1].worktree_removed == true,
    "... and reports the second repository's worktree removed")
  eq(sys.stat(pt.repos[2].cwd), nil, "... it is gone")
  ok(F.branch_exists(GB, pt.branch), "... lib's branch with commits is kept (no ?delete_branch)")
  -- a repository the thread never committed in leaves no branch behind
  local rm2, rep2 = ts.remove(pt2.id, { discard = true })
  ok(rm2 ~= nil, "a clean multi-repo thread is removed (" .. tostring(rep2) .. ")")
  ok(not F.branch_exists(GB, pt2.branch), "... and lib's branch, with no commits past its base, goes with it")
  local lr = type(rep2) == "table" and type(rep2.repos) == "table" and rep2.repos[1] or {}
  eq(lr.branch_deleted, true, "... reported as deleted")
  -- ?delete_branch is honoured for the other repositories too
  s, b = request("POST", "/threads", { project = "mr", repos = "project", title = "third", base = "main" })
  local pt3 = type(b) == "table" and b.thread or {}
  F.commit_in({ cwd = pt3.repos[2].cwd }, "p3.txt", "p3\n", "work in lib")
  s, b = request("DELETE", "/threads/" .. tostring(pt3.id) .. "?discard=1&force=1&delete_branch=1")
  eq(s, 200, "DELETE ?force=1&delete_branch=1 removes it")
  ok(not F.branch_exists(GB, pt3.branch), "... and deletes lib's branch with its commits too")
  ok(type(b) == "table" and b.repos and b.repos[1] and b.repos[1].branch_deleted == true, "... reported")
  -- commits left on the thread's branch count even when the agent checked out
  -- another branch in that worktree (BMUX-310): -d, so git keeps the branch
  s, b = request("POST", "/threads", { project = "mr", repos = "project", title = "switched", base = "main" })
  local pt4 = type(b) == "table" and b.thread or {}
  local lib4 = pt4.repos[2].cwd
  F.commit_in({ cwd = lib4 }, "p4.txt", "p4\n", "only on the thread branch")
  sh("git -C " .. F.q(lib4) .. " checkout -q -b elsewhere main")
  s, b = request("DELETE", "/threads/" .. tostring(pt4.id) .. "?discard=1&delete_branch=1")
  eq(s, 200, "DELETE ?delete_branch=1 with lib's worktree on another branch")
  ok(F.branch_exists(GB, pt4.branch), "... keeps lib's thread branch: its commit is on no remote")
  local r4 = type(b) == "table" and b.repos and b.repos[1] or {}
  eq(r4.branch_kept, true, "... and says so")
  assert(ts.remove(one.id, { force = true, discard = true }))

  -- ---- the CLI: thread new --repos, per-repository commit report ------------------
  local so, se, rc = cli({ "new", "--repos", "../lib", "--title", "from the cli", "--base", "main", "--json" }, A)
  eq(rc, 0, "thread new --repos ../lib (" .. tostring(se) .. ")")
  local okj, nb = pcall(json.decode, so)
  local ct = okj and type(nb) == "table" and nb.thread or {}
  eq(type(ct.repos) == "table" and #ct.repos, 2, "... opens a thread with a worktree in both")
  eq(ct.repos and ct.repos[2] and ct.repos[2].name, "lib", "... the relative path resolved to lib")
  so, se, rc = cli({ "new", "--repos", "project", "--title", "x" }, A)
  eq(rc, 2, "--repos project without --project is a usage error")
  write(ct.cwd .. "/c1.txt", "app\n"); write(ct.repos[2].cwd .. "/c2.txt", "lib\n")
  so, se, rc = cli({ "commit", ct.id, "-m", "cli both", "--yes" }, A)
  eq(rc, 0, "thread commit in both (" .. tostring(se) .. ")")
  ok(so:find("app%s+committed %x+") and so:find("lib%s+committed %x+"), "... one line per repository: " .. so)
  write(ct.repos[2].cwd .. "/c3.txt", "lib only\n")
  so, se, rc = cli({ "commit", ct.id, "-m", "cli lib", "--repo", "lib", "--yes" }, A)
  eq(rc, 0, "thread commit --repo lib (" .. tostring(se) .. ")")
  eq((sh("git -C " .. q(ct.repos[2].cwd) .. " log -1 --format=%s")), "cli lib", "... lib has it")
  sh(GB .. "config core.hooksPath " .. q(F.real .. "/failhooks"))
  write(ct.cwd .. "/c4.txt", "a\n"); write(ct.repos[2].cwd .. "/c5.txt", "b\n")
  so, se, rc = cli({ "commit", ct.id, "-m", "cli half", "--yes" }, A)
  sh(GB .. "config --unset core.hooksPath")
  eq(rc, 1, "a commit that failed in one repository exits 1")
  ok(so:find("lib%s+FAILED") ~= nil, "... the line for lib says FAILED: " .. so)
  ok(se:find("NOT committed in lib", 1, true) ~= nil, "... and the warning says so: " .. se)
  assert(ts.remove(ct.id, { force = true, discard = true }))
end, debug.traceback)

teardown()
F.finish(result_ok, result_err)
