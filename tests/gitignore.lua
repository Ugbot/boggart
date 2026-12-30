-- gitignore.lua -- the ignore rules read without git agree with git's
-- (lua/gitignore.lua, BSWARM-118).
--
-- One tree of awkward names and nested ignore files is listed by git and by the
-- walk the code index falls back on when git cannot be asked; the two lists
-- have to be the same. Then the index itself: a file whose name is not ASCII is
-- in it, and with git gone nothing git ignores is.
-- Run: boggart --eval tests/gitignore.lua
local uv, GI = require("uv"), require("gitignore")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

-- ---- one pattern -----------------------------------------------------------------
for _, t in ipairs({
  { "*.o", "a.o", true }, { "*.o", "a/b.o", false }, { "a?c", "abc", true }, { "a?c", "a/c", false },
  { "[a-c]x", "bx", true }, { "[!a-c]x", "bx", false }, { "[^a-c]x", "dx", true }, { "[]]x", "]x", true },
  { "[ab", "[ab", false }, { "\\*x", "*x", true }, { "\\*x", "ax", false },
  { "**/x", "x", true }, { "**/x", "a/b/x", true }, { "**/x", "a/yx", false },
  { "a/**", "a/b/c", true }, { "a/**", "a", false }, { "a/**/b", "a/b", true }, { "a/**/b", "a/x/y/b", true },
  { "a**b", "axxb", true }, { "a**b", "ax/xb", false }, { "*", "", true }, { "x", "xy", false }, { "xy", "x", false },
}) do
  ok(GI.wild(t[1], t[2]) == t[3], t[1] .. (t[3] and " matches " or " does not match ") .. t[2])
end
-- a repository's pattern cannot hold the loop
local t0 = uv.hrtime()
ok(GI.wild(("*a"):rep(40) .. "b", ("a"):rep(250)) == false, "a pattern of many stars does not match")
ok(uv.hrtime() - t0 < 5e9, "and is soon done with")

-- ---- against git -------------------------------------------------------------------
if os.execute("git --version >/dev/null 2>&1") ~= true then
  io.write("gitignore: no git, the comparison is left out\n")
  io.write(string.format("gitignore: %d passed, %d failed\n", passed, failed))
  os.exit(failed > 0 and 1 or 0)
end
local original = assert(uv.cwd())
local tmp = os.tmpname(); os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_gi")); tmp = assert(uv.fs_realpath(tmp .. "_gi"))
local repo = tmp .. "/repo"
local function write(path, text)
  assert(sys.mkdir_p((repo .. "/" .. path):match("^(.*)/")))
  local f = assert(io.open(repo .. "/" .. path, "wb")); f:write(text or "walkmarker\n"); f:close()
end
assert(sys.mkdir_p(repo))
assert(os.execute("cd '" .. repo .. "' && git init -q ."))
for _, p in ipairs({ "a.c", "a.tpl", "keep.tpl", "sub/a.tpl", "sub/keep.tpl", "sub/deep/x.log", "sub/deep/y.log", "top.txt",
  "sub/top.txt", "out/one", "sub/out/two", "only/dir/f", "sub/only", "docs/a/b/c.tmp", "docs/c.tmp", "docs/x/c.txt",
  "sp ace.txt", "sp ace /f", "trail ", "#hash", "!bang", "caf\195\169.txt", "sub/\230\151\165\230\156\172.md", "br[1].txt",
  "br1.txt", "priv/a", "priv/keep", "priv2/a", "priv2/keep", "excl.me", "sub/excl.me", "home.junk", "q1x", "q22x",
  "nested/inside.c", "sub/loc/a.gen", "sub/loc/b.gen", "a.gen", "crlf.txt" }) do write(p) end
write(".gitignore", "# a comment\n\n*.tpl\n!keep.tpl\n/top.txt\nout/\nonly/dir\ndocs/**/c.tmp\n\\#hash\n\\!bang\nbr[[]1].txt\n"
  .. "priv/\n!priv/keep\npriv2/*\n!priv2/keep\nq?x\ntrail\\ \n   \ncrlf.txt\r\n*.gen\n")
write("sub/.gitignore", "*.log\n!y.log\n/loc/*\n!/loc/b.gen\n!a.tpl\n")
write(".git/info/exclude", "excl.me\n")
assert(os.execute("cd '" .. repo .. "/nested' && git init -q ."))
assert(uv.fs_symlink("sub", repo .. "/linked"))
-- the user's own ignore file, where git looks for it by default
local home = uv.os_getenv("HOME")
local xdg = uv.os_getenv("XDG_CONFIG_HOME")
assert(sys.mkdir_p(tmp .. "/config/git"))
do local f = assert(io.open(tmp .. "/config/git/ignore", "w")); f:write("*.junk\n"); f:close() end
uv.os_setenv("XDG_CONFIG_HOME", tmp .. "/config")

local proc = require("proc")
local real = proc.run
local function indexed()
  bog.store.code_reindex({ rebuild = true })
  local out = {}
  for _, r in ipairs(bog.db:query("SELECT path FROM code_files WHERE root=? ORDER BY path", { uv.cwd() })) do
    out[#out + 1] = r.path
  end
  return out
end
local function compare(dir)
  assert(uv.chdir(dir))
  proc.run = real
  local by_git = indexed()
  proc.run = function() return { code = 127, out = "" } end
  local by_walk = indexed()
  proc.run = real
  local where = dir:sub(#repo + 1) == "" and "the top" or dir:sub(#repo + 2)
  local g, w = {}, {}
  for _, p in ipairs(by_git) do g[p] = true end
  for _, p in ipairs(by_walk) do
    w[p] = true
    ok(g[p], where .. ": the walk indexes " .. p .. ", which git does not list")
  end
  for _, p in ipairs(by_git) do ok(w[p], where .. ": git lists " .. p .. ", which the walk leaves out") end
  return by_git, g, w
end
local list, g, w = compare(repo)
ok(#list > 15 and #list < 35, "some of the tree is ignored and some is not (" .. table.concat(list, ", ") .. ")")
ok(g["caf\195\169.txt"] and g["sub/\230\151\165\230\156\172.md"], "a file whose name is not ASCII is indexed")
ok(#bog.store.code_search("walkmarker", 100) == #list - 2, "and found (all but the two ignore files)")
ok(not w["a.tpl"] and w["keep.tpl"] and not w["home.junk"] and not w["excl.me"], "the walk reads each ignore file")
compare(repo .. "/sub")
compare(repo .. "/sub/deep")
-- in a directory that is itself ignored there is nothing to index
assert(uv.chdir(repo .. "/out"))
proc.run = function() return { code = 127, out = "" } end
ok(#indexed() == 0, "an ignored directory has no files to index")
-- outside a repository an ignore file means nothing
assert(sys.mkdir_p(tmp .. "/plain"))
for _, p in ipairs({ ".gitignore", "x.tpl" }) do
  local f = assert(io.open(tmp .. "/plain/" .. p, "w")); f:write("*.x\n"); f:close()
end
do local f = assert(io.open(tmp .. "/plain/y.x", "w")); f:write("z\n"); f:close() end
assert(uv.chdir(tmp .. "/plain"))
ok(#indexed() == 3, "outside a repository nothing is left out")
proc.run = real
-- every file ignored: git's empty list is a list
assert(uv.chdir(repo))
write(".gitignore", "*\n")
ok(#indexed() == 0, "a repository that ignores everything has nothing indexed")
-- a linked worktree reads the repository's exclude file
write(".gitignore", "*.tpl\n")
if os.execute("cd '" .. repo .. "' && git add a.c && git -c user.name=t -c user.email=t@localhost commit -q -m x"
    .. " && git worktree add -q ../tree >/dev/null 2>&1") then
  for _, p in ipairs({ "excl.me", "seen.c" }) do
    local f = assert(io.open(tmp .. "/tree/" .. p, "w")); f:write("z\n"); f:close()
  end
  local _, tg = compare(tmp .. "/tree")
  ok(tg["seen.c"] and not tg["excl.me"], "a linked worktree is held to the repository's exclude file")
end

assert(uv.chdir(original))
if xdg then uv.os_setenv("XDG_CONFIG_HOME", xdg) else uv.os_unsetenv("XDG_CONFIG_HOME") end
ok(uv.os_getenv("HOME") == home, "the home was left alone")
sys.rmtree(tmp)
io.write(string.format("gitignore: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
