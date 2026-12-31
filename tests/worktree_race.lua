-- worktree_race.lua -- two agents that start at once in one repository.
-- `git worktree add` makes its entry under .git/worktrees and then fills it. A
-- git that lists the worktrees in between dies on the empty commondir file, and
-- the agent it was for never started. Such a git is run again (src/lgit.c,
-- half_made_worktree; lua/ship.lua, half_made).
--
-- The entry is made by hand here, so real git fails on it every time, and is
-- filled in while Boggart waits to try again. Everything is made in the scratch
-- folder that ctest gives the suite, inside the build tree.
local uv = require("uv")
local ship = require("ship")

local fails, passed = 0, 0
local function ok(c, m) if c then passed = passed + 1 else fails = fails + 1; io.write("  FAIL: ", m, "\n") end; return c end
local function eq(a, b, m) return ok(a == b, m .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")") end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

local root = assert(uv.fs_realpath(assert(uv.fs_mkdtemp(sys.tmpdir() .. "/wtrace-XXXXXX"))))
local repo, ghost = root .. "/repo", root .. "/repo/.git/worktrees/ghost"
for k, v in pairs({ HOME = root, GIT_CONFIG_NOSYSTEM = "1", GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@example.invalid",
  GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@example.invalid" }) do uv.os_setenv(k, v) end
sys.mkdir_p(repo .. "/d")
local function G(dir, ...)
  local out, code = git.run(dir, { ... })
  return tostring(out), code
end
G(repo, "init", "-q", "-b", "main", ".")
write(repo .. "/a.txt", "one\n"); write(repo .. "/d/b.txt", "two\n")
G(repo, "add", "-A"); G(repo, "commit", "-qm", "init")
local head = G(repo, "rev-parse", "main")
if not ok(head:match("^%x+$"), "a repository to work in: " .. head) then os.exit(1) end

-- an entry as `git worktree add` leaves it for a moment, and the same one whole
local function half()
  sys.mkdir_p(ghost)
  write(ghost .. "/locked", "initializing"); write(ghost .. "/gitdir", root .. "/ghost/.git\n")
  write(ghost .. "/HEAD", ("0"):rep(40) .. "\n"); write(ghost .. "/commondir", "")
end
local function whole() write(ghost .. "/commondir", "../..\n") end

local wait, waits = ship.half_made_wait, 0
local function heal_after(n)
  waits = 0
  ship.half_made_wait = function() waits = waits + 1; if waits == n then whole() end end
end
local function on_actor(fn)
  local res
  require("sched").drive(function() res = table.pack(pcall(fn)) end)
  if not (res and res[1]) then error(res and res[2] or "the actor did not run", 0) end
  return table.unpack(res, 2, res.n)
end
local n = 0
local function fresh() n = n + 1; return root .. "/w" .. n, "task/" .. n end

local function made_well(name, path, branch, r, why)
  if not ok(r, name .. ": the worktree is made: " .. tostring(why)) then return end
  eq(G(path, "branch", "--show-current"), branch, name .. ": it is on the new branch")
  eq(G(path, "rev-parse", "HEAD"), head, name .. ": at the commit asked for")
  eq(G(path, "status", "--porcelain"), "", name .. ": and clean")
end
-- an entry that stays half made (git was killed there): an error with git's own
-- words, after a few tries, and nothing left behind
local function stays(name, add)
  half()
  local path, branch = fresh()
  local r, why = add(path, branch)
  ok(not r and tostring(why):find("commondir", 1, true), name .. ": one that stays half made is an error: " .. tostring(why))
  eq(sys.stat(path), nil, name .. ": with no directory")
  whole()
  local _, code = G(repo, "show-ref", "--verify", "--quiet", "refs/heads/" .. branch)
  ok(code ~= 0, name .. ": and no branch")
end

-- ---- lua/ship.lua: each wait is seen, so the number of tries is known ----
local function off_loop(p, b) return on_actor(function() return ship.offloop(ship.worktree_add_any, repo, p, "main", b) end) end
for _, times in ipairs({ 1, 3 }) do
  half(); heal_after(times)
  local path, branch = fresh()
  made_well("off the loop, " .. times, path, branch, off_loop(path, branch))
  eq(waits, times, "it waited as often as git failed")
end
heal_after(-1); stays("off the loop", off_loop)
ok(waits >= 3 and waits <= 12, "it gave up in the end (" .. waits .. " waits)")

half(); heal_after(2)
local out, code = on_actor(function() return ship.run_git(repo, { "worktree", "add", "--detach", root .. "/det", "main" }) end)
eq(code, 0, "an add without a branch is run again: " .. tostring(out)); eq(waits, 2, "after two failures")
G(repo, "branch", "gone", "main")
half(); heal_after(2)
out, code = on_actor(function() return ship.run_git(repo, { "branch", "-D", "gone" }) end)
eq(code, 0, "so is any other git that lists the worktrees: " .. tostring(out)); eq(waits, 2, "after two failures")

heal_after(-1); whole()
out, code = on_actor(function() return ship.run_git(repo, { "worktree", "add", root .. "/det", "main" }) end)
ok(code ~= 0 and waits == 0, "another failure is not repeated: " .. tostring(out))
ship.half_made_wait = wait

-- ---- src/lgit.c: it waits by itself, so a timer fills the entry in ----
local function in_c(p, b) return on_actor(function() return git.worktree_add(repo, p, "main", b) end) end
local path, branch, r, why
for _ = 1, 5 do   -- a machine that stalls longer than all the waits gets another go
  half()
  path, branch = fresh()
  local timer = uv.new_timer()
  timer:start(40, 0, function() timer:close(); whole() end)
  r, why = in_c(path, branch)
  if not timer:is_closing() then timer:close() end
  if r then break end
end
made_well("git.worktree_add", path, branch, r, why)
stays("git.worktree_add", in_c)
stays("git.worktree_add, no actor", function(p, b) return git.worktree_add(repo, p, "main", b) end)
stays("a sparse checkout", function(p, b) return ship.worktree_open(repo, p, "main", b, { sparse = { "d" } }) end)

-- ---- many at once, as a swarm starts ----
local failed = {}
on_actor(function()
  local sched, left = require("sched"), 24
  for i = 1, 24 do
    local p, b = fresh()
    sched.add("wt" .. i, coroutine.create(function()
      local okc, a, e = pcall(git.worktree_add, repo, p, "main", b)
      if not (okc and a) then failed[#failed + 1] = tostring(e or a) end
      left = left - 1
    end))
  end
  while left > 0 do require("proc").sleep(0.02) end
end)
eq(#failed, 0, "24 at once are all made: " .. table.concat(failed, " | "))

if fails > 0 then io.write(string.format("FAIL worktree_race: %d of %d (in %s)\n", fails, passed + fails, root)); os.exit(1) end
io.write("ok  worktree_race: ", passed, " checks\n")
