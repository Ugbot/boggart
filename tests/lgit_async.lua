-- lgit_async.lua -- git off the loop thread (BSWARM-48; src/lgit.c git.start,
-- lua/work.lua): on a scheduler actor a git call runs on libuv's threadpool
-- and the actor yields, so with a git that takes a second a 50 ms timer keeps
-- firing; every op gives the same results and errors as the inline call, which
-- is what the top level still gets.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local uv = require("uv")
local sched = require("sched")
local work = require("work")

local function which(prog)
  for d in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    if sys.stat(d .. "/" .. prog) == "file" then return d .. "/" .. prog end
  end
end
local real_git = which("git")
if not real_git then io.write("lgit_async: skipped (no git)\n"); os.exit(0) end

local root = os.getenv("HOME") .. "/lga-" .. tostring(os.time())
local repo = root .. "/repo"
sys.mkdir_p(repo)
local function w(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
local function g(args)
  local out, code = git.run(repo, args)
  assert(code == 0, table.concat(args, " ") .. ": " .. tostring(out))
  return out
end
g({ "init", "-q" })
g({ "config", "user.email", "t@example.invalid" })
g({ "config", "user.name", "t" })
g({ "config", "commit.gpgsign", "false" })
w(repo .. "/a.txt", "one\ntwo\n")
g({ "add", "a.txt" })
g({ "commit", "-q", "-m", "first" })
w(repo .. "/a.txt", "one\nTWO\nthree\n")
w(repo .. "/new.txt", "fresh\n")

local function on_actor(fn, period)
  local ticks, res = 0, nil
  local t = uv.new_timer()
  uv.timer_start(t, period or 50, period or 50, function() ticks = ticks + 1 end)
  local id = "lgit_async:" .. tostring({})
  local t0 = uv.hrtime()
  sched.add(id, coroutine.create(function() res = table.pack(fn()) end))
  sched.run({ should_stop = function() return not sched.alive(id) end })
  local ms = (uv.hrtime() - t0) / 1e6
  uv.timer_stop(t); uv.close(t)
  return res, ticks, ms
end

ok(type(git.start) == "function", "git.start exists")
ok(type(git._sync) == "table", "the git ops are wrapped for actors")

-- every op: same results inline and on an actor
local function same(label, fn)
  local a = table.pack(fn())
  local r = on_actor(fn, 10)
  local b = r or { n = 0 }
  local eq = a.n == b.n
  for i = 1, math.max(a.n, b.n) do
    local x, y = a[i], b[i]
    if type(x) == "table" and type(y) == "table" then
      eq = eq and require("json").encode(x) == require("json").encode(y)
    else
      eq = eq and x == y
    end
  end
  ok(eq, label .. ": inline and on an actor agree -- " .. tostring(a[1]) .. " vs " .. tostring(b[1]))
  return a
end
same("run status", function() return git.run(repo, { "status", "--porcelain" }) end)
same("run, a failing command", function() return git.run(repo, { "rev-parse", "--verify", "-q", "nope" }) end)
local snap = same("snapshot", function() return git.snapshot(repo) end)
ok(type(snap[1]) == "string" and snap[1]:match("^%x+$"), "snapshot is a tree id")
same("diff", function() return git.diff(repo) end)
same("diff with paths", function() return git.diff(repo, "HEAD", { "a.txt" }) end)
same("diff, a bad ref", function() return git.diff(repo, "no-such-ref") end)
same("diff, an option as a ref", function() return git.diff(repo, "-x") end)
same("diff_stat", function() return git.diff_stat(repo) end)
same("diff_stat numstat", function() return git.diff_stat(repo, "HEAD", { numstat = true }) end)
-- HOME is in this checkout's build tree, where a snapshot is one of the checkout and
-- changes with what the suites beside this one write
local outside = sys.tmpdir() .. "/lga-outside-" .. tostring(uv.hrtime())
sys.mkdir_p(outside)
local none = same("snapshot outside a repo", function() return git.snapshot(outside) end)
ok(type(none[1]) ~= "string", "which there is none of: " .. tostring(none[1]))
sys.rmtree(outside)

same("is_repo", function() return git.is_repo(repo) end)
same("is_repo outside a repo", function() return git.is_repo(root) end)
same("current_branch", function() return git.current_branch(repo) end)
same("current_branch outside a repo", function() return git.current_branch(root) end)
same("worktree_list", function() return git.worktree_list(repo) end)
same("worktree_add, an invalid branch", function() return git.worktree_add(repo, root .. "/wt-bad", "HEAD", "-x") end)
same("worktree_add, an existing branch", function()
  return git.worktree_add(repo, root .. "/wt-dup", "HEAD", git._sync.current_branch(repo)) end)
same("worktree_remove of no worktree", function() return git.worktree_remove(repo, root .. "/wt-none") end)
local wr = on_actor(function()
  local a, ae = git.worktree_add(repo, root .. "/wt-a", "HEAD", "wt-a-branch")
  local list = git.worktree_list(repo)
  local br = git.current_branch(root .. "/wt-a")
  local rm, re = git.worktree_remove(repo, root .. "/wt-a")
  return a, ae, list, br, rm, re
end, 10)
ok(wr and wr[1] == true, "worktree_add on an actor -- " .. tostring(wr and wr[2]))
ok(wr and tostring(wr[3]):find("wt-a", 1, true), "worktree_list on an actor sees it")
ok(wr and wr[4] == "wt-a-branch", "current_branch on an actor in the new worktree -- " .. tostring(wr and wr[4]))
ok(wr and wr[5] == true and sys.stat(root .. "/wt-a") == nil, "worktree_remove on an actor -- " .. tostring(wr and wr[6]))

local r = on_actor(function() return git.checkpoint(repo, "refs/boggart/t/turn-1") end, 10)
ok(r and type(r[1]) == "string" and r[1]:match("^%x+$"), "checkpoint on an actor returns a commit")
ok(r and g({ "rev-parse", "refs/boggart/t/turn-1" }) == r[1], "and the ref points at it")
ok(r and g({ "rev-parse", "refs/boggart/t/turn-1^{tree}" }) == snap[1], "with the snapshot's tree")
r = on_actor(function() return pcall(git.checkpoint, repo, "refs/heads/main") end, 10)
ok(r and r[1] == false and tostring(r[2]):find("refs/boggart/", 1, true), "a checkpoint outside refs/boggart/ still raises")
w(repo .. "/a.txt", "clobbered\n")
r = on_actor(function() return git.restore(repo, "refs/boggart/t/turn-1") end, 10)
ok(r and type(r[1]) == "table" and r[1].written == 1, "restore on an actor")
local f = io.open(repo .. "/a.txt", "rb"); local back = f:read("a"); f:close()
ok(back == "one\nTWO\nthree\n", "and the file is back")

-- three threads checkpointing in a loop at once: the shared loop is never
-- held for 100 ms (the /perf "worst lag" figure is the same measurement,
-- lua/looplag.lua's probe, at a finer period)
do
  local repos = {}
  for i = 1, 3 do
    local d = root .. "/cp" .. i
    sys.mkdir_p(d)
    assert(git.run(d, { "init", "-q" }))
    for k = 1, 40 do w(string.format("%s/f%02d.txt", d, k), string.rep("line " .. k .. "\n", 200)) end
    repos[i] = d
  end
  local ids, done, cps = {}, 0, 0
  local maxgap, last = 0, uv.hrtime()
  local t = uv.new_timer()
  uv.timer_start(t, 10, 10, function()
    local now = uv.hrtime()
    local gap = (now - last) / 1e6 - 10
    if gap > maxgap then maxgap = gap end
    last = now
  end)
  for i = 1, 3 do
    ids[i] = "lgit_cp:" .. i
    sched.add(ids[i], coroutine.create(function()
      for n = 1, 8 do
        w(repos[i] .. "/f01.txt", "turn " .. n .. "\n")
        if git.checkpoint(repos[i], "refs/boggart/t/turn-" .. n) then cps = cps + 1 end
      end
      done = done + 1
    end))
  end
  sched.run({ should_stop = function() return done == 3 end })
  uv.timer_stop(t); uv.close(t)
  ok(cps == 24, "24 checkpoints across three threads -- " .. cps)
  -- 100 ms is the qualification bound, checked when asked for. By default the
  -- bound is 500 ms: a loaded machine (ctest -j8 beside an outside VM) stretched
  -- a healthy run past 100 ms (BTEST-40), while checkpoints that held the loop
  -- hold it for a whole thread's run, 8 checkpoints of ~200 ms each at that
  -- load, so they still fail.
  local bound = os.getenv("BOGGART_PERF_BOUNDS") == "1" and 100 or 500
  ok(maxgap < bound, string.format("loop lag stayed under %d ms during them (worst %.1f ms)", bound, maxgap))
  io.write(string.format("  3-thread checkpoint loop: worst loop lag %.1f ms\n", maxgap))
end

-- a git that takes a second: the loop keeps turning while it runs
local fake = root .. "/fakebin"
sys.mkdir_p(fake)
w(fake .. "/git", "#!/bin/sh\nsleep 1\nexec '" .. real_git .. "' \"$@\"\n")
sys.chmod(fake .. "/git", 493)   -- 0755
local old_path = os.getenv("PATH")
uv.os_setenv("PATH", fake .. ":" .. old_path)
local res, ticks, ms = on_actor(function() return git.run(repo, { "status", "--porcelain" }) end, 50)
ok(res and res[2] == 0, "git status through the slow git")
ok(ms >= 900, string.format("the slow git took its second (%.0f ms)", ms))
-- A loop held by the git fires the timer at most once (the work.atomic case
-- below), so a handful of ticks is the proof; asking for 15 of a possible 20
-- failed when load delayed the timer itself (BTEST-40).
ok(ticks >= 5, string.format("a 50 ms timer fired %d times during the %.0f ms git status", ticks, ms))

-- the worktree and query ops leave the loop too
res, ticks, ms = on_actor(function() return git.current_branch(repo), git.is_repo(repo) end, 50)
ok(res and res[2] == true, "current_branch and is_repo through the slow git")
ok(ticks >= 10, string.format("a 50 ms timer fired %d times during current_branch + is_repo (%.0f ms)", ticks, ms))
res, ticks, ms = on_actor(function() return git.worktree_list(repo) end, 50)
ok(res and res[2] == 0 and ticks >= 5, string.format("worktree_list: %d ticks in %.0f ms", ticks, ms))

-- inside work.atomic the call stays inline: nothing else runs meanwhile
res, ticks = on_actor(function() return work.atomic(git.run, repo, { "status", "--porcelain" }) end, 50)
ok(res and res[2] == 0 and ticks <= 1, "work.atomic keeps git inline -- ticks " .. tostring(ticks))
uv.os_setenv("PATH", old_path)

sys.rmtree(root)
io.write(string.format("lgit_async: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
