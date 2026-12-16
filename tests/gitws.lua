-- gitws.lua -- the `git` C capability (src/lgit.c) against a REAL repository.
--
-- tests/gitcmd.lua stubs sys.exec, so nothing else runs lgit against git itself.
-- This suite builds a throwaway repo (committed file, untracked file, ignored
-- file, a linked worktree) and checks the snapshot/checkpoint paths end to end:
-- the tree they write, that they leave the user's index and status alone, and
-- that they leave no temp index behind in the temp directory.
--
-- The fixture builder is shared shape for later git-workspace suites; keep it
-- argv-only (git.run) and give every commit an explicit identity, since CI has
-- none configured. Exits 77 (ctest SKIP_RETURN_CODE) when git is not on PATH.

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local SEP = package.config:sub(1, 1)
local function join(a, b) return a .. SEP .. b end

-- ---- skip when git is absent --------------------------------------------------
do
  local out, code = git.run(".", { "--version" })
  if not out or code ~= 0 then
    io.write("gitws: git not available (", tostring(code or out), "), skipping\n")
    os.exit(77)
  end
end

local function must(dir, args, what)
  local out, code = git.run(dir, args)
  if not out or code ~= 0 then
    error(string.format("fixture: %s failed (%s): %s", what or args[1], tostring(code), tostring(out)))
  end
  return out
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

-- ---- fixture ------------------------------------------------------------------
-- root/repo : main.txt committed, .gitignore committed (ignores *.log),
--             new.txt untracked, debug.log ignored
-- root/wt   : linked worktree of repo, wtnew.txt untracked
local TMP = sys.tmpdir()
math.randomseed(os.time() + (sys.pid and sys.pid() or 0))
local root = join(TMP, string.format("gitws-%d-%06d", sys.pid and sys.pid() or 0, math.random(0, 999999)))
local repo = join(root, "repo")
local wt = join(root, "wt")
local bare = join(root, "plain")
assert(sys.mkdir_p(repo))
assert(sys.mkdir_p(bare))

local function commit(dir, msg)
  must(dir, { "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false",
              "commit", "-q", "-m", msg }, "commit")
end

must(repo, { "init", "-q" }, "init")
write(join(repo, "main.txt"), "committed\n")
write(join(repo, ".gitignore"), "*.log\n")
must(repo, { "add", "main.txt", ".gitignore" }, "add")
commit(repo, "initial")
write(join(repo, "new.txt"), "untracked\n")
write(join(repo, "debug.log"), "ignored\n")
must(repo, { "worktree", "add", "-q", "../wt" }, "worktree add")
write(join(wt, "wtnew.txt"), "worktree untracked\n")

-- ---- helpers ------------------------------------------------------------------
local function count_temp()
  local n = 0
  for _, name in ipairs(sys.listdir(TMP) or {}) do
    if name:sub(1, 8) == "bog-idx-" or name:sub(1, 9) == "bog-snap-" then n = n + 1 end
  end
  return n
end

local function count_snap()
  local n = 0
  for _, name in ipairs(sys.listdir(TMP) or {}) do
    if name:sub(1, 9) == "bog-snap-" then n = n + 1 end
  end
  return n
end

local function tree_files(dir, tree)
  local out = must(dir, { "ls-tree", "-r", "--name-only", tree }, "ls-tree")
  local set = {}
  for line in out:gmatch("[^\n]+") do set[line] = true end
  return set
end

local function index_state(dir)
  return must(dir, { "diff", "--cached", "--name-only" }, "diff --cached"),
         must(dir, { "status", "--porcelain" }, "status")
end

local has_snapshot = type(git.snapshot) == "function"
ok(has_snapshot, "git.snapshot is exported")

-- ---- no temp index is left behind ----------------------------------------------
local before = count_temp()
local cached0, status0 = index_state(repo)
for i = 1, 3 do
  local sha, err = git.checkpoint(repo, "refs/boggart/gitws/" .. i)
  ok(sha and #sha == 40, "checkpoint " .. i .. " returns a commit sha (" .. tostring(err) .. ")")
end
if has_snapshot then
  for i = 1, 3 do
    local tree, err = git.snapshot(repo)
    ok(tree and #tree == 40, "snapshot " .. i .. " returns a tree sha (" .. tostring(err) .. ")")
  end
end
eq(count_temp(), before, "bog-idx-*/bog-snap-* count unchanged after 3 checkpoints and 3 snapshots")

-- ---- user index and status untouched -------------------------------------------
local cached1, status1 = index_state(repo)
eq(cached1, cached0, "git diff --cached --name-only unchanged by snapshot/checkpoint")
eq(status1, status0, "git status --porcelain unchanged by snapshot/checkpoint")
ok(status0:find("new.txt", 1, true) ~= nil, "fixture: new.txt shows as untracked")

-- ---- snapshot contents ------------------------------------------------------------
if has_snapshot then
  local tree = git.snapshot(repo)
  ok(type(tree) == "string" and tree:match("^%x+$") ~= nil and #tree == 40, "snapshot is 40-hex")
  local files = tree and tree_files(repo, tree) or {}
  ok(files["main.txt"], "snapshot lists the committed file")
  ok(files[".gitignore"], "snapshot lists .gitignore")
  ok(files["new.txt"], "snapshot lists the untracked file")
  ok(not files["debug.log"], "snapshot omits the ignored file")

  -- checkpoint commits the same tree
  local sha = git.checkpoint(repo, "refs/boggart/gitws/same")
  local ctree = sha and must(repo, { "rev-parse", sha .. "^{tree}" }, "rev-parse tree")
  eq(ctree, tree, "checkpoint commits the snapshot tree")

  -- a non-repo fails cleanly and leaves nothing behind
  -- The temp dir may sit inside some repo (ctest's lives in the build tree);
  -- CMake sets GIT_CEILING_DIRECTORIES to it so discovery stops there.
  ok(not git.is_repo(bare), "fixture: the plain dir is not inside any work tree")
  local snaps = count_snap()
  local t2, err = git.snapshot(bare)
  ok(t2 == nil and type(err) == "string" and #err > 0, "snapshot on a non-repo returns nil, err")
  eq(count_snap(), snaps, "snapshot on a non-repo leaves no bog-snap-* entry")

  -- inside a linked worktree: its own untracked file, its own index
  local wcached0, wstatus0 = index_state(wt)
  local wtree, werr = git.snapshot(wt)
  ok(wtree and #wtree == 40, "snapshot in a linked worktree succeeds (" .. tostring(werr) .. ")")
  local wfiles = wtree and tree_files(wt, wtree) or {}
  ok(wfiles["wtnew.txt"], "worktree snapshot includes the worktree's untracked file")
  ok(wfiles["main.txt"], "worktree snapshot includes the committed file")
  ok(not wfiles["new.txt"], "worktree snapshot does not see the main tree's untracked file")
  local wcached1, wstatus1 = index_state(wt)
  eq(wcached1, wcached0, "worktree index unchanged by snapshot")
  eq(wstatus1, wstatus0, "worktree status unchanged by snapshot")
  eq(count_temp(), before, "no temp entries left after the worktree and non-repo snapshots")
end

-- ---- teardown -----------------------------------------------------------------
git.worktree_remove(repo, wt)
sys.rmtree(root)

io.write(string.format("gitws: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
