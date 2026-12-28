-- ship.lua -- the core ship verbs (lua/ship.lua): commit and push with argv-only
-- git and a dry-run plan. Every case runs against a real temp repository and a
-- `git init --bare` remote, so what is asserted is what git actually did.
local ship = require("ship")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local r = sys.exec(cmd, 60)
  if r.code ~= 0 then error("setup failed: " .. cmd .. "\n" .. tostring(r.out)) end
  return (tostring(r.out):gsub("%s+$", ""))
end
-- what git itself says, argv-only
local function g(dir, args)
  local out, code = git.run(dir, args)
  return (tostring(out or ""):gsub("%s+$", "")), code
end

local base = (os.getenv("HOME") or "/tmp") .. string.format("/ship-%d-%d", os.time(), math.random(1, 1e9))
local repo, bare = base .. "/repo", base .. "/remote.git"
sh("mkdir -p " .. shq(repo) .. " " .. shq(bare))
sh("git init -q --bare " .. shq(bare))
sh("cd " .. shq(repo) .. " && git init -q && git symbolic-ref HEAD refs/heads/main"
  .. " && git config user.name ship-test && git config user.email ship@test.invalid"
  .. " && git config commit.gpgsign false && git remote add origin " .. shq(bare))

-- ---- commit ------------------------------------------------------------------
local f = io.open(repo .. "/one.txt", "w"); f:write("one\n"); f:close()

-- plan: the exact argv, the files, and nothing run
local plan, perr = ship.commit{ cwd = repo, message = "feat: one", plan = true }
ok(plan, "commit plan returns a plan (" .. tostring(perr) .. ")")
plan = plan or {}
eq(plan.action, "commit", "plan.action is commit")
ok(type(plan.files) == "table" and plan.files[1] == "one.txt", "plan lists the new file")
ok(type(plan.argv) == "table" and plan.argv[1] and plan.argv[1][2] == "add"
   and plan.argv[#plan.argv][2] == "commit", "plan carries the add and commit argv")
local _, head_code = g(repo, { "rev-parse", "-q", "--verify", "HEAD" })
ok(head_code ~= 0, "plan=true leaves HEAD unchanged (still unborn)")
local st = g(repo, { "status", "--porcelain" })
ok(st:find("^%?%? one.txt"), "plan=true staged nothing")

-- the real commit
local c, cerr = ship.commit{ cwd = repo, message = "feat: one" }
ok(c, "commit succeeds (" .. tostring(cerr) .. ")")
c = c or {}
eq(c.sha, (g(repo, { "rev-parse", "HEAD" })), "commit sha == git rev-parse HEAD")
ok(type(c.files) == "table" and c.files[1] == "one.txt", "commit reports its files")
eq((g(repo, { "log", "-1", "--format=%s" })), "feat: one", "the message is the subject")

-- nothing left: an empty commit is refused
local e, eerr = ship.commit{ cwd = repo, message = "empty" }
eq(e, nil, "an empty commit is refused")
eq(eerr, "nothing to commit", "with the reason")

-- a hostile message is data, not shell
f = io.open(repo .. "/two.txt", "w"); f:write("two\n"); f:close()
local evil = "fix: $(touch pwned) `id`; rm -rf x"
local c2 = ship.commit{ cwd = repo, message = evil, paths = { "two.txt" } }
ok(c2 and c2.files[1] == "two.txt", "commit restricted to the given paths")
eq((g(repo, { "log", "-1", "--format=%s" })), evil, "message is passed verbatim")
local pf = io.open(repo .. "/pwned"); ok(pf == nil, "no shell expansion happened"); if pf then pf:close() end

-- missing message
local m, merr = ship.commit{ cwd = repo, message = "" }
ok(m == nil and tostring(merr):find("message"), "a commit needs a message")

-- ---- push --------------------------------------------------------------------
-- an agent may not push the remote's default branch (main, no remote HEAD yet)
local ap, aperr = ship.push{ cwd = repo, agent_id = "a1" }
eq(ap, nil, "agent push to main without allow_default is refused")
ok(tostring(aperr):find("default branch"), "and says why: " .. tostring(aperr))
local tp = ship.push{ cwd = repo, thread_id = "t1" }
eq(tp, nil, "a thread push to main is refused too")

-- plan for push: argv, nothing pushed
local pp = ship.push{ cwd = repo, allow_default = true, plan = true }
ok(pp and pp.action == "push", "push plan returns action=push")
ok(pp and pp.argv and table.concat(pp.argv, " ") == "git push -u -- origin refs/heads/main:refs/heads/main", "push plan argv: "
   .. tostring(pp and pp.argv and table.concat(pp.argv, " ")))
local _, rcode = g(bare, { "rev-parse", "-q", "--verify", "refs/heads/main" })
ok(rcode ~= 0, "push plan pushed nothing")

-- the REPL path: a human push to main is allowed
local p, perr2 = ship.push{ cwd = repo, allow_default = true }
ok(p, "human push to main succeeds (" .. tostring(perr2) .. ")")
p = p or {}
eq(p.remote, "origin", "push reports the remote")
eq(p.branch, "main", "push reports the branch")
eq(p.pushed_sha, (g(repo, { "rev-parse", "origin/main" })), "origin/main == pushed_sha")
eq(p.pushed_sha, (g(bare, { "rev-parse", "refs/heads/main" })), "the bare remote has the commit")
eq((g(repo, { "rev-parse", "--abbrev-ref", "main@{upstream}" })), "origin/main", "upstream is set")

-- an agent on a work branch may push; upstream gets set there too
sh("cd " .. shq(repo) .. " && git checkout -q -b work/a1")
f = io.open(repo .. "/three.txt", "w"); f:write("three\n"); f:close()
ok(ship.commit{ cwd = repo, message = "feat: three", agent_id = "a1" }, "agent commit on a work branch")
local wp, wperr = ship.push{ cwd = repo, agent_id = "a1" }
ok(wp and wp.branch == "work/a1", "agent push of a work branch succeeds (" .. tostring(wperr) .. ")")
eq(wp and wp.pushed_sha, (g(repo, { "rev-parse", "origin/work/a1" })), "origin/work/a1 == pushed_sha")

-- the remote's HEAD names the default branch when it is known
sh("cd " .. shq(repo) .. " && git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/work/a1")
local dp, dperr = ship.push{ cwd = repo, agent_id = "a1", plan = true }
ok(dp == nil and tostring(dperr):find("default branch"), "remote HEAD decides the default branch")
sh("cd " .. shq(repo) .. " && git symbolic-ref -d refs/remotes/origin/HEAD")

-- ---- the default-branch guard resolves the destination ----------------------
-- Every spelling git accepts for "the remote's main" must be refused for an
-- agent, in plan mode and for real, and the bare remote's main must not move.
local main_before = (g(bare, { "rev-parse", "refs/heads/main" }))
local bypasses = {
  "main", "refs/heads/main", "HEAD:main", "+main", "+HEAD:main", "work/a1:main",
  "work/a1:refs/heads/main", "HEAD:refs/heads/main", "@:main", "heads/main",
  "work/a1:Main", "work/a1:MAIN", "refs/heads/work/a1:refs/heads/main", ":main",
  "work/a1:master", "+work/a1:refs/heads/main",
}
for _, spec in ipairs(bypasses) do
  local r1, e1 = ship.push{ cwd = repo, agent_id = "a1", branch = spec, plan = true }
  ok(r1 == nil, "agent plan refuses branch=" .. spec .. " (" .. tostring(r1 and r1.refspec) .. ")")
  local r2, e2 = ship.push{ cwd = repo, thread_id = "t1", branch = spec }
  ok(r2 == nil, "thread push refuses branch=" .. spec .. " (" .. tostring(e2) .. ")")
end
eq((g(bare, { "rev-parse", "refs/heads/main" })), main_before, "no bypass moved the remote's main")
-- the refusal names why: default branch, force, or delete
local _, why = ship.push{ cwd = repo, agent_id = "a1", branch = "HEAD:main" }
ok(tostring(why):find("default branch"), "HEAD:main refused as the default branch: " .. tostring(why))
_, why = ship.push{ cwd = repo, agent_id = "a1", branch = "+work/a1" }
ok(tostring(why):find("force"), "a force refspec is refused: " .. tostring(why))
_, why = ship.push{ cwd = repo, agent_id = "a1", branch = ":work/a1" }
ok(tostring(why):find("delete"), "a delete refspec is refused: " .. tostring(why))
_, why = ship.push{ cwd = repo, agent_id = "a1", branch = "work/a1:refs/tags/v1" }
ok(tostring(why):find("refs/heads"), "a destination outside refs/heads is refused: " .. tostring(why))
_, why = ship.push{ cwd = repo, agent_id = "a1", branch = "refs/remotes/origin/main:work/x" }
ok(tostring(why):find("local branch"), "a non-branch source is refused: " .. tostring(why))
_, why = ship.push{ cwd = repo, agent_id = "a1", branch = "work/*:work/*" }
ok(why ~= nil, "a glob refspec is refused")

-- a tag named like the branch does not change what "main" means
sh("cd " .. shq(repo) .. " && git tag work/a1 HEAD~1")
local tg = ship.push{ cwd = repo, agent_id = "a1", branch = "work/a1", plan = true }
eq(tg and tg.refspec, "refs/heads/work/a1:refs/heads/work/a1", "a branch name resolves to the branch, not the tag")
sh("cd " .. shq(repo) .. " && git tag -d work/a1")

-- the remote's own HEAD is a default branch even when nothing local knows it
local bare2 = base .. "/remote2.git"
sh("git init -q --bare " .. shq(bare2) .. " && git -C " .. shq(bare2) .. " symbolic-ref HEAD refs/heads/trunk")
sh("cd " .. shq(repo) .. " && git remote add other " .. shq(bare2)
  .. " && git push -q other work/a1:refs/heads/trunk")
local tr, trerr = ship.push{ cwd = repo, remote = "other", agent_id = "a1", branch = "HEAD:trunk", plan = true }
ok(tr == nil and tostring(trerr):find("default branch"), "the remote's reported HEAD is guarded: " .. tostring(trerr))
-- an allowed refspec push: a work branch under a new name, upstream set
local rp, rperr = ship.push{ cwd = repo, agent_id = "a1", branch = "HEAD:work/renamed" }
ok(rp and rp.dest == "work/renamed" and rp.branch == "work/a1", "agent may push HEAD:work/renamed (" .. tostring(rperr) .. ")")
eq((g(bare, { "rev-parse", "refs/heads/work/renamed" })), rp and rp.pushed_sha, "the remote has work/renamed")

-- a human (allow_default) may push a refspec to main
local hp, hperr = ship.push{ cwd = repo, branch = "HEAD:main", allow_default = true, plan = true }
ok(hp and hp.refspec == "refs/heads/work/a1:refs/heads/main", "human plan for HEAD:main (" .. tostring(hperr) .. ")")

-- argv injection: a remote or branch that looks like an option is refused
local ip, iperr = ship.push{ cwd = repo, remote = "--upload-pack=touch pwned", allow_default = true }
ok(ip == nil and tostring(iperr):find("remote"), "an option-like remote is refused")

-- HEAD and @ are not branch names a push may create, for anyone
for _, spec in ipairs({ "work/a1:HEAD", "work/a1:refs/heads/HEAD", "work/a1:head", "work/a1:@",
                        "work/a1:refs/heads/@", "HEAD:@", "work/a1:x/@", "work/a1:x/HEAD" }) do
  local r1, e1 = ship.push{ cwd = repo, agent_id = "a1", branch = spec, plan = true }
  ok(r1 == nil, "agent plan refuses destination " .. spec .. " (" .. tostring(r1 and r1.refspec) .. ")")
  local r2, e2 = ship.push{ cwd = repo, allow_default = true, branch = spec, plan = true }
  ok(r2 == nil and tostring(e2):find("branch name"), "a human push refuses destination " .. spec .. " (" .. tostring(e2) .. ")")
end

-- ship never reaches the blocking C git.run: every git call is a child on the
-- event loop (lua/proc.lua), so a push cannot freeze the scheduler.
do
  local real = git.run
  git.run = function() error("ship must not call the blocking git.run") end
  local okc, r1, e1 = pcall(ship.push, { cwd = repo, agent_id = "a1", branch = "HEAD:work/noblock" })
  local okp, r2 = pcall(ship.commit, { cwd = repo, message = "x", plan = true })
  git.run = real
  ok(okc and r1 and r1.dest == "work/noblock", "push runs without git.run (" .. tostring(okc and e1 or r1) .. ")")
  ok(okp, "commit plan runs without git.run (" .. tostring(okp or r2) .. ")")
end

-- ---- a remote that accepts the connection and never answers -----------------
-- The push is bounded: it times out, its git child is killed, and while it
-- waits the calling coroutine yields, so other coroutines keep running.
do
  local uv = require("uv")
  local server = uv.new_tcp()
  ok(uv.tcp_bind(server, "127.0.0.1", 0), "hang server binds")
  local accepted, closed = 0, 0
  local clients = {}
  uv.listen(server, 16, function(err)
    if err then return end
    local c = uv.new_tcp()
    uv.accept(server, c)
    accepted = accepted + 1
    clients[#clients + 1] = c
    -- read and discard the request; never write a byte back
    uv.read_start(c, function(rerr, chunk)
      if rerr or not chunk then closed = closed + 1; uv.read_stop(c) end
    end)
  end)
  local port = uv.tcp_getsockname(server).port
  sh("cd " .. shq(repo) .. " && git remote add hang git://127.0.0.1:" .. port .. "/never.git")

  -- drive a push in a coroutine next to a ticker, like lua/sched.lua does
  local function drive(opts)
    local ticks, yields, res, err = 0, {}, nil, nil
    local co = coroutine.create(function() return ship.push(opts) end)
    local ticker = coroutine.wrap(function() while true do ticks = ticks + 1; coroutine.yield() end end)
    local t0 = uv.hrtime()
    while true do
      local okr, a, b = coroutine.resume(co)
      if not okr then err = "error: " .. tostring(a); break end
      if coroutine.status(co) == "dead" then res, err = a, b; break end
      yields[tostring(a)] = true
      ticker()
      if (uv.hrtime() - t0) / 1e9 > 30 then err = "test cap: push still running after 30s"; break end
    end
    return res, err, (uv.hrtime() - t0) / 1e9, ticks, yields
  end

  -- a human push: no ls-remote first, so the push itself hangs
  local r, err, secs, ticks, yields = drive{ cwd = repo, remote = "hang", branch = "work/a1",
                                             allow_default = true, timeout_s = 2 }
  eq(r, nil, "a push to a silent remote fails")
  ok(tostring(err):find("timed out"), "and says it timed out: " .. tostring(err))
  ok(secs >= 1.5 and secs < 10, string.format("the push gave up near its 2s timeout (%.2fs)", secs))
  ok(accepted >= 1, "the silent remote did receive the connection")
  ok(yields.proc, "the push yielded \"proc\" to the scheduler while it waited")
  ok(ticks >= 20, "another coroutine kept running during the push (" .. ticks .. " ticks)")
  -- the git child was killed: its connection closes
  local t0 = uv.hrtime()
  while closed < accepted and (uv.hrtime() - t0) / 1e9 < 5 do uv.run("nowait"); uv.sleep(10) end
  eq(closed, accepted, "the killed git child dropped its connection")

  -- an agent push asks the remote for its HEAD first; that is bounded too and
  -- a silent remote is refused rather than guessed past
  local before = accepted
  r, err, secs, ticks = drive{ cwd = repo, remote = "hang", branch = "work/a1", agent_id = "a1",
                               plan = true, timeout_s = 2 }
  eq(r, nil, "an agent push to a silent remote is refused")
  ok(tostring(err):find("did not answer"), "because the remote did not answer: " .. tostring(err))
  ok(secs < 10, string.format("within its timeout (%.2fs)", secs))
  ok(accepted > before and ticks >= 20, "ls-remote reached the remote and other coroutines kept running")

  t0 = uv.hrtime()
  while closed < accepted and (uv.hrtime() - t0) / 1e9 < 5 do uv.run("nowait"); uv.sleep(10) end
  for _, c in ipairs(clients) do if not uv.is_closing(c) then uv.close(c) end end
  uv.close(server)
  uv.run("nowait")
  sh("cd " .. shq(repo) .. " && git remote remove hang")
end

-- ---- detached HEAD -----------------------------------------------------------
sh("cd " .. shq(repo) .. " && git checkout -q --detach HEAD")
f = io.open(repo .. "/four.txt", "w"); f:write("four\n"); f:close()
local d, derr = ship.commit{ cwd = repo, message = "detached" }
eq(d, nil, "commit on a detached HEAD is refused")
eq(derr, "detached HEAD: create a branch first", "with the documented reason")
local dpp, dpperr = ship.push{ cwd = repo, allow_default = true }
ok(dpp == nil and tostring(dpperr):find("detached"), "push on a detached HEAD is refused")

-- ---- the trailers hook ------------------------------------------------------
sh("cd " .. shq(repo) .. " && git checkout -q work/a1")
local tplan = ship.commit{ cwd = repo, message = "x", trailers = { "Agent: a1" }, plan = true }
local targv = tplan and table.concat(tplan.argv[#tplan.argv], " ") or ""
ok(targv:find("--trailer Agent: a1", 1, true), "trailers become --trailer argv: " .. targv)

-- ---- traceability trailers (BTEAM-53) ---------------------------------------
-- Every ship.commit carries Co-Authored-By (the model) plus Boggart-Thread /
-- Boggart-Agent / Boggart-Session; author and committer stay the repo's own.
-- These exact keys are read back by review.commits_for_thread and by external
-- consumers. The settings store is stubbed in memory (kv config.commit.coauthor).
local trailers = require("trailers")
local review = require("review")
local kv = {}
local real_kv_get = bog.store and bog.store.kv_get
bog.store = bog.store or {}
bog.store.kv_get = function(k) return kv[k] end

local function lines_of(text)
  local set = {}
  for l in (tostring(text) .. "\n"):gmatch("([^\n]*)\n") do set[l] = true end
  return set
end
local trepo = base .. "/trace"
sh("mkdir -p " .. shq(trepo) .. " && cd " .. shq(trepo) .. " && git init -q && git symbolic-ref HEAD refs/heads/work"
  .. " && git config user.name 'Repo Human' && git config user.email human@example.invalid"
  .. " && git config commit.gpgsign false")
local function put(name) local h = io.open(trepo .. "/" .. name, "w"); h:write(name, "\n"); h:close() end
local function last_trailers() return (g(trepo, { "log", "-1", "--format=%(trailers)" })) end

-- the pure builder
local tl = trailers.for_commit{ model = "m-1", thread_id = "t-9", agent_id = "a-2", session_id = 7 }
eq(tl[1], "Co-Authored-By: Boggart (m-1) <noreply@boggart.invalid>", "co-author first, naming the model")
local tset = lines_of(table.concat(tl, "\n"))
ok(tset["Boggart-Thread: t-9"] and tset["Boggart-Agent: a-2"] and tset["Boggart-Session: 7"],
   "thread, agent and session trailers built")
ok(not table.concat(trailers.for_commit{ model = "m", thread_id = "x\nForged: y" }, "|"):find("\n"),
   "a newline in an id cannot forge a second trailer")
eq(trailers.append_block("feat: y\n", { "Boggart-Thread: t-2" }), "feat: y\n\nBoggart-Thread: t-2",
   "fallback block follows a blank line")

-- exactly one line per key in what ship asks git for: git itself collapses
-- identical neighbours, so the finished commit proves nothing. A caller's own
-- thread, agent or session line is dropped, whatever it says (BTEAM-62)
put("dup.txt")
local dplan = ship.commit{ cwd = trepo, message = "x", thread_id = "t-1", agent_id = "a-1", session_id = 4, plan = true,
  trailers = { "Boggart-Thread: t-1", "boggart-thread: t-2", "Boggart-Agent: a-9", "Boggart-Session=9", "Fixes: #3" } }
local dargv = dplan and dplan.argv[#dplan.argv] or {}
local function asked(key)
  local n = 0
  for i, a in ipairs(dargv) do if a == "--trailer" and dargv[i + 1]:lower():find("^" .. key .. "[:=]") then n = n + 1 end end
  return n
end
for _, k in ipairs({ "boggart%-thread", "boggart%-agent", "boggart%-session", "fixes" }) do
  eq(asked(k), 1, "one " .. k:gsub("%%", "") .. " trailer in the argv")
end
ok(table.concat(dargv, "\n"):find("Boggart-Thread: t-1", 1, true), "and it is the resolved thread")
os.remove(trepo .. "/dup.txt")

-- acceptance 1: thread + session + a Co-Authored-By line
put("a.txt")
local t1, t1err = ship.commit{ cwd = trepo, message = "feat: x", thread_id = "t-1", session_id = 4 }
ok(t1, "traced commit succeeds (" .. tostring(t1err) .. ")")
local tr1 = lines_of(last_trailers())
ok(tr1["Boggart-Thread: t-1"], "trailers carry Boggart-Thread: t-1")
ok(tr1["Boggart-Session: 4"], "trailers carry Boggart-Session: 4")
local co_line = last_trailers():match("Co%-Authored%-By: Boggart %([^)]+%) <noreply@boggart%.invalid>")
ok(co_line, "trailers carry a Co-Authored-By line: " .. last_trailers())
ok(not last_trailers():find("Boggart-Agent", 1, true), "no Boggart-Agent without agent_id")
local sha_t1 = t1 and t1.sha

-- acceptance 4: author and committer are the identity git itself would use --
-- the repo config, or GIT_AUTHOR_*/GIT_COMMITTER_* when the caller's
-- environment sets them (the landing gate does) -- never one ship injects.
local function ident(var)
  local v = g(trepo, { "var", var })
  local name, email = v:match("^(.-) <([^>]*)>")
  return name, email
end
local an, ae = ident("GIT_AUTHOR_IDENT")
local cn, ce = ident("GIT_COMMITTER_IDENT")
eq((g(trepo, { "log", "-1", "--format=%an|%ae" })), tostring(an) .. "|" .. tostring(ae), "author is git's own identity")
eq((g(trepo, { "log", "-1", "--format=%cn|%ce" })), tostring(cn) .. "|" .. tostring(ce), "committer is git's own identity")
ok(not (g(trepo, { "log", "-1", "--format=%an%ae%cn%ce" })):lower():find("boggart", 1, true)
   or (os.getenv("GIT_AUTHOR_NAME") or ""):lower():find("boggart", 1, true),
   "ship injects no identity of its own")

-- model: explicit, else the active session's
put("m.txt")
ship.commit{ cwd = trepo, message = "feat: m", model = "test-model" }
ok(lines_of(last_trailers())["Co-Authored-By: Boggart (test-model) <noreply@boggart.invalid>"],
   "opts.model names the co-author")
local saved_active = bog.active_session
bog.active_session = function() return { model = "session-model" } end
eq(trailers.for_commit{}[1], "Co-Authored-By: Boggart (session-model) <noreply@boggart.invalid>",
   "model defaults to the active session's")
bog.active_session = saved_active

-- acceptance 2: agent without thread
put("b.txt")
local t2, t2err = ship.commit{ cwd = trepo, message = "fix: y", agent_id = "fa-3" }
ok(t2, "agent commit succeeds (" .. tostring(t2err) .. ")")
ok(lines_of(last_trailers())["Boggart-Agent: fa-3"], "agent commit carries Boggart-Agent: fa-3")
ok(not last_trailers():find("Boggart-Thread", 1, true), "and no Boggart-Thread line")

-- acceptance 3: commit.coauthor = '' drops only the co-author
kv["config.commit.coauthor"] = ""
put("c.txt")
local t3, t3err = ship.commit{ cwd = trepo, message = "chore: z", thread_id = "t-3", session_id = 5 }
ok(t3, "commit with the co-author disabled succeeds (" .. tostring(t3err) .. ")")
ok(not last_trailers():lower():find("co-authored-by", 1, true), "commit.coauthor='' -> no Co-Authored-By")
local tr3 = lines_of(last_trailers())
ok(tr3["Boggart-Thread: t-3"] and tr3["Boggart-Session: 5"], "Boggart-* trailers remain")
kv["config.commit.coauthor"] = "Bot {model} <bot@example.invalid>"
eq(trailers.for_commit{ model = "mm" }[1], "Co-Authored-By: Bot mm <bot@example.invalid>",
   "commit.coauthor is a template over {model}")
kv["config.commit.coauthor"] = nil
eq(#trailers.for_commit{ model = "mm", coauthor = false }, 0, "coauthor=false leaves nothing without ids")

-- plan shows the trailers as --trailer argv
put("p.txt")
local tp2 = ship.commit{ cwd = trepo, message = "x", thread_id = "t-p", plan = true }
local pargv = tp2 and table.concat(tp2.argv[#tp2.argv], " ") or ""
ok(pargv:find("--trailer Boggart-Thread: t-p", 1, true), "plan argv carries the thread trailer: " .. pargv)

-- a git without --trailer: the same lines become a trailer block
local real_run = ship.run_git
local saw_flag = false
ship.run_git = function(dir, args, timeout_s)
  for _, a in ipairs(args) do
    if a == "--trailer" then saw_flag = true; return "error: unknown option `trailer'", 129 end
  end
  return real_run(dir, args, timeout_s)
end
local t4, t4err = ship.commit{ cwd = trepo, message = "feat: old git", thread_id = "t-4", model = "test-model" }
ship.run_git = real_run
ok(saw_flag and t4 and t4.trailer_fallback, "falls back when --trailer is rejected (" .. tostring(t4err) .. ")")
local tr4 = lines_of(last_trailers())
ok(tr4["Boggart-Thread: t-4"] and tr4["Co-Authored-By: Boggart (test-model) <noreply@boggart.invalid>"],
   "fallback lines parse as git trailers")
eq((g(trepo, { "log", "-1", "--format=%s" })), "feat: old git", "fallback keeps the subject")

-- acceptance 5: review.commits_for_thread finds the commit again
local found = review.commits_for_thread("t-1", trepo)
eq(#found, 1, "exactly one commit for t-1")
eq(found[1], sha_t1, "commits_for_thread('t-1') returns that commit's sha")
eq(#review.commits_for_thread("t-", trepo), 0, "the thread match is exact, not a prefix")
eq(review.commits_for_thread("t-4", trepo)[1], t4 and t4.sha, "a fallback commit is found too")

bog.store.kv_get = real_kv_get

io.write(string.format("ship: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
