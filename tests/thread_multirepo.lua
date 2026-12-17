-- thread_multirepo.lua -- BMUX-221: one thread working in several
-- repositories, against throwaway repos with bare origins and an in-process
-- serve on a unix socket.
--   #6265  POST /threads {repo, repos} opens one thread with a worktree on the
--          same branch in each repository; GET /threads/:id/diff?repo= returns
--          that repository's changes; commit acts per repository ({repo}), or
--          on every repository with changes, and a commit that fails in one
--          after another succeeded is reported (partial, committed, failed)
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

local sdir = assert(uv.fs_mkdtemp("/tmp/bog-mr-XXXXXX"))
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
  while not until_fn() and uv.now() - t0 < limit_ms do
    if sched.count() > 0 then sched.step(true) else uv.run("once") end
    uv.update_time()
  end
  return until_fn()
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
  assert(ts.remove(one.id, { force = true, discard = true }))
end, debug.traceback)

teardown()
F.finish(result_ok, result_err)
