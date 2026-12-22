-- thread_worktree_modes.lua -- checkout modes of a managed thread's worktree
-- (BSWARM-89): a copy-on-write clone of the source checkout (APFS
-- clonefile) with a normal checkout as the fallback, a cone-mode sparse
-- checkout, and submodules initialized on open.
--
-- Runs against real throwaway repos; skips (77) when git is not on PATH.
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function write(path, text) local f = assert(io.open(path, "w")); f:write(text); f:close() end
local function read(path) local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s end

if select(2, sh("git --version")) ~= 0 then
  io.write("thread_worktree_modes: git not on PATH, skipping\n")
  os.exit(77)
end

local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))
bog.userdir = real .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

-- A submodule cloned from a local path needs file:// allowed; this is the
-- test's own HOME, so the setting reaches the git children submodule spawns.
local home = os.getenv("HOME")
if home and home:find("/testhome/", 1, true) then
  sh("git config --global protocol.file.allow always")
end

local function init(dir)
  assert(sys.mkdir_p(dir))
  local G = "git -C " .. q(dir) .. " "
  assert(select(2, sh(G .. "init -q")) == 0)
  sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
  sh(G .. "config commit.gpgsign false")
  return G
end

-- the main fixture: two directories, a top-level file, an ignored build folder
local repo = real .. "/repo"
local G = init(repo)
assert(sys.mkdir_p(repo .. "/a")); assert(sys.mkdir_p(repo .. "/b")); assert(sys.mkdir_p(repo .. "/build"))
write(repo .. "/a/x.txt", "x\n"); write(repo .. "/b/y.txt", "y\n"); write(repo .. "/top.txt", "top\n")
write(repo .. "/.gitignore", "build/\n")
assert(select(2, sh(G .. "add -A")) == 0)
assert(select(2, sh(G .. "commit -q -m init")) == 0)
local base_sha = sh(G .. "rev-parse HEAD")
-- the source checkout as it would be mid-work: a build output, an edit, a
-- deleted file and a new file
write(repo .. "/build/out.bin", "built\n")
write(repo .. "/top.txt", "edited\n")
os.remove(repo .. "/b/y.txt")
write(repo .. "/new.txt", "untracked\n")

local ts = require("threadstore")
local ship = require("ship")
local made = {}

local result_ok, err = xpcall(function()
  -- ---- can this filesystem clone at all? ---------------------------------
  write(real .. "/probe", "p")
  local can_clone, _, ccode = sys.clonefile(real .. "/probe", real .. "/probe2")
  ok(can_clone or ccode == "unsupported", "clonefile either works or says unsupported: " .. tostring(ccode))

  -- ---- cow: the base commit exactly, ignored files shared ----------------
  local t, warn = ts.create_worktree{ repo = repo, title = "cow", cow = true }
  ok(t ~= nil, "a cow thread opens: " .. tostring(warn))
  if not t then error("no cow thread") end
  made[#made + 1] = t
  local co = t.meta.checkout
  eq(sh("git -C " .. q(t.cwd) .. " rev-parse HEAD"), base_sha, "cow: HEAD is the base")
  eq(sh("git -C " .. q(t.cwd) .. " status --porcelain"), "", "cow: the source's edit, deletion and new file are not carried")
  eq(read(t.cwd .. "/top.txt"), "top\n", "cow: an edited file is the base version")
  eq(read(t.cwd .. "/b/y.txt"), "y\n", "cow: a file the source deleted is restored")
  eq(read(t.cwd .. "/new.txt"), nil, "cow: an untracked file is not carried")
  eq(read(repo .. "/top.txt"), "edited\n", "cow: the source checkout is untouched")
  if can_clone then
    eq(co.mode, "clone", "cow on a cloning filesystem is a clone")
    eq(read(t.cwd .. "/build/out.bin"), "built\n", "cow: ignored build output comes along (proof it was cloned)")
  else
    eq(co.mode, "worktree", "cow where cloning is unsupported falls back to a checkout")
    ok(type(co.fallback) == "string", "... and says why")
  end
  local refs = sh(G .. "for-each-ref --format='%(refname)' refs/boggart/" .. t.id .. "/")
  eq(refs, "refs/boggart/" .. t.id .. "/turn-0", "cow: the turn-0 checkpoint exists")
  eq(sh(G .. "rev-parse refs/boggart/" .. t.id .. "/turn-0^{tree}"), sh(G .. "rev-parse HEAD^{tree}"),
    "cow: the turn-0 checkpoint is the base tree (ignored files are not in it)")
  eq(require("threadops").public(t).checkout.mode, co.mode, "the public row reports the checkout mode")

  -- ---- cow fallback: clonefile refusing gives a normal checkout ----------
  local real_clone = sys.clonefile
  sys.clonefile = function() return nil, "clonefile: Operation not supported", "unsupported" end
  local f = ts.create_worktree{ repo = repo, title = "fallback", cow = true }
  sys.clonefile = real_clone
  ok(f ~= nil, "a cow thread opens where cloning is unsupported")
  if f then
    made[#made + 1] = f
    eq(f.meta.checkout.mode, "worktree", "fallback: a plain checkout")
    ok(tostring(f.meta.checkout.fallback):find("not supported", 1, true) ~= nil, "fallback: the reason is kept")
    eq(sh("git -C " .. q(f.cwd) .. " status --porcelain"), "", "fallback: clean at the base")
    eq(read(f.cwd .. "/b/y.txt"), "y\n", "fallback: tracked files are checked out")
    eq(read(f.cwd .. "/build/out.bin"), nil, "fallback: no ignored files")
  end

  -- ---- a plain thread records nothing new and gets no ignored files ------
  local p = ts.create_worktree{ repo = repo, title = "plain" }
  ok(p ~= nil, "a plain thread still opens")
  if p then
    made[#made + 1] = p
    eq(p.meta.checkout.mode, "worktree", "plain: a checkout")
    eq(require("threadops").public(p).checkout, nil, "plain: the public row is unchanged")
  end

  -- ---- sparse: only the cone is on disk ----------------------------------
  local s = ts.create_worktree{ repo = repo, title = "sparse", sparse = { "a" } }
  ok(s ~= nil, "a sparse thread opens")
  if s then
    made[#made + 1] = s
    eq(read(s.cwd .. "/a/x.txt"), "x\n", "sparse: the named directory is checked out")
    eq(read(s.cwd .. "/top.txt"), "top\n", "sparse: top-level files are in the cone")
    eq(sys.stat(s.cwd .. "/b"), nil, "sparse: other directories are not")
    eq(sh("git -C " .. q(s.cwd) .. " status --porcelain"), "", "sparse: clean (absent files are not deletions)")
    eq(sh("git -C " .. q(s.cwd) .. " sparse-checkout list"), "a", "sparse: the cone is recorded")
    eq(s.meta.checkout.sparse and s.meta.checkout.sparse[1], "a", "sparse: the row records the dirs")
    eq(sh(G .. "rev-parse refs/boggart/" .. s.id .. "/turn-0^{tree}"), sh(G .. "rev-parse HEAD^{tree}"),
      "sparse: the turn-0 checkpoint does not record the absent files as deleted")
    -- the source checkout is not sparse
    local _, sc = sh(G .. "sparse-checkout list")
    ok(sc ~= 0 or sh(G .. "config --worktree --get core.sparseCheckout") ~= "true", "sparse: the source is not sparse")
    ok(sys.stat(repo .. "/b") == "dir", "sparse: the source still has every directory")
  end

  -- ---- bad modes are refused before git runs ------------------------------
  local wt0 = sh(G .. "worktree list")
  for _, case in ipairs({
    { { sparse = { "../out" } }, "sparse%[1%]" },
    { { sparse = { "-x" } }, "sparse%[1%]" },
    { { sparse = {} }, "sparse must be" },
    { { sparse = { "a" }, cow = true }, "cow and sparse" },
    { { cow = "yes" }, "cow must be" },
  }) do
    local spec = case[1]; spec.repo = repo; spec.title = "bad"
    local r, why = ts.create_worktree(spec)
    ok(r == nil and tostring(why):find(case[2]) ~= nil, "refused: " .. tostring(why))
  end
  eq(sh(G .. "worktree list"), wt0, "refusals add no worktree")

  -- ---- submodules ---------------------------------------------------------
  local lib = real .. "/lib"
  local L = init(lib)
  write(lib .. "/lib.txt", "lib\n")
  assert(select(2, sh(L .. "add -A")) == 0 and select(2, sh(L .. "commit -q -m lib")) == 0)
  local app = real .. "/app"
  local A = init(app)
  write(app .. "/app.txt", "app\n")
  assert(select(2, sh(A .. "add -A")) == 0)
  local _, subc = sh(A .. "submodule add -q " .. q(lib) .. " vendor/lib")
  assert(subc == 0, "fixture submodule add")
  assert(select(2, sh(A .. "commit -q -m app")) == 0)
  local without = ts.create_worktree{ repo = app, title = "no subs" }
  ok(without ~= nil, "a thread without the submodule option opens")
  if without then
    made[#made + 1] = without
    eq(read(without.cwd .. "/vendor/lib/lib.txt"), nil, "without submodules: the submodule is not checked out")
  end
  local with = ts.create_worktree{ repo = app, title = "subs", submodules = true }
  ok(with ~= nil, "a thread with submodules opens")
  if with then
    made[#made + 1] = with
    eq(read(with.cwd .. "/vendor/lib/lib.txt"), "lib\n", "submodules: checked out at the recorded commit")
    eq(with.meta.checkout.submodules, true, "submodules: recorded on the row")
    eq(sh("git -C " .. q(with.cwd) .. " status --porcelain"), "", "submodules: clean")
  end
  -- cow over a source with a checked-out submodule: the copy would point at
  -- the source's .git/modules, so it is dropped and re-initialized
  local cs = ts.create_worktree{ repo = app, title = "cow subs", cow = true, submodules = true }
  ok(cs ~= nil, "cow with submodules opens")
  if cs then
    made[#made + 1] = cs
    eq(read(cs.cwd .. "/vendor/lib/lib.txt"), "lib\n", "cow+submodules: the submodule is checked out")
    eq(sh("git -C " .. q(cs.cwd .. "/vendor/lib") .. " rev-parse --git-dir"):find(repo, 1, true), nil,
      "cow+submodules: the submodule is not the source's")
    eq(sh("git -C " .. q(cs.cwd) .. " status --porcelain"), "", "cow+submodules: clean")
  end

  -- ---- ship.worktree_open undoes its worktree when a later step fails -----
  local bad = real .. "/bad-sparse"
  local before = sh(G .. "worktree list")
  local real_ok = ship.git_any
  ship.git_any = function(dir, args, t)
    if args[1] == "sparse-checkout" then return "fixture: sparse refused", 1 end
    return real_ok(dir, args, t)
  end
  local r, why = ship.worktree_open(repo, bad, base_sha, "modes/bad", { sparse = { "a" } })
  ship.git_any = real_ok
  ok(r == nil and tostring(why):find("fixture: sparse refused", 1, true) ~= nil, "a failed step fails the open: " .. tostring(why))
  eq(sh(G .. "worktree list"), before, "... the worktree is removed")
  local _, bc = sh(G .. "show-ref --verify --quiet refs/heads/modes/bad")
  ok(bc ~= 0, "... and the new branch")
end, debug.traceback)

for _, w in ipairs(made) do pcall(git.worktree_remove, w.repo, w.cwd) end
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end
io.write(string.format("thread_worktree_modes: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
