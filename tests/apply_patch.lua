-- tests/apply_patch.lua -- the apply_patch tool (BBENCH-28): a git unified
-- diff or a Codex envelope over several files, all or nothing.
--
--   * a 2-file unified diff applies; so does a Codex envelope that updates,
--     adds, deletes and moves
--   * a stale hunk in the second file leaves BOTH files unchanged
--   * a failure while renaming into place restores what had already changed
--   * every path in the patch is judged as an edit's path: outside the
--     workspace asks, credentials deny, an edit rule's deny covers it, and a
--     `path` argument cannot stand in for the patch's own paths
--   * smart mode asks once, and that ask holds every file's hunks
--
-- Fully offline. Run: boggart --eval tests/apply_patch.lua
local fails, passes = 0, 0
local function ck(cond, msg)
  if cond then passes = passes + 1
  else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local perm = require("perm")
local P = require("patch")
local uv = require("uv")
local util = bog.util

local base = uv.fs_realpath(sys.tmpdir()) .. "/applypatch-" .. tostring(sys.pid and sys.pid() or os.time())
local W, OUT = base .. "/ws", base .. "/outside"
sys.mkdir_p(W .. "/src"); sys.mkdir_p(OUT)
W, OUT = uv.fs_realpath(W), uv.fs_realpath(OUT)
local home_cwd = uv.cwd()
uv.chdir(W)
local function exists(p) return sys.stat(p) ~= nil end
-- Direct tool runs below go through the process's permission state: run
-- them in auto mode (a ctest has no one to answer an ask). The cases about
-- asking pass a state of their own.
bog.perm_state = { mode = "auto", approve_all = false, tool_policy = {}, hydrated = true }

local function denied(out)
  return type(out) == "string" and out:find("^Tool error: %[permission_error%]") ~= nil
end

local A = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
local B = "alpha\nbeta\ngamma\n"

local UNIFIED = [[
diff --git a/src/a.txt b/src/a.txt
index 1111111..2222222 100644
--- a/src/a.txt
+++ b/src/a.txt
@@ -1,4 +1,4 @@
 one
-two
+TWO
 three
 four
@@ -7,4 +7,5 @@
 seven
 eight
-nine
+NINE
+nine and a half
 ten
diff --git a/src/b.txt b/src/b.txt
--- a/src/b.txt
+++ b/src/b.txt
@@ -1,3 +1,3 @@
 alpha
--- beta
+beta
 gamma
]]

-- ---- unified: two files apply -----------------------------------------------
do
  util.write_file("src/a.txt", A)
  util.write_file("src/b.txt", "alpha\n-- beta\ngamma\n")
  local out = bog.tools.run("apply_patch", { patch = UNIFIED })
  ck(tostring(out):find("^Applied patch to 2 file") ~= nil, "a 2-file unified diff applies (" .. tostring(out) .. ")")
  eq(util.read_file("src/a.txt"), "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nNINE\nnine and a half\nten\n",
    "both hunks of a.txt landed")
  eq(util.read_file("src/b.txt"), B, "b.txt landed (a removed line starting '--' is not a header)")
end

-- ---- unified details: no newline at EOF, a pure insertion ------------------
do
  local f = assert(P.parse("--- a/x\n+++ b/x\n@@ -2,0 +3,1 @@\n+inserted\n@@ -3 +4 @@\n-c\n\\ No newline at end of file\n+C\n"))
  eq(P.apply_chunks("a\nb\nc", f[1].chunks, "x"), "a\nb\ninserted\nC\n",
    "an insertion lands after its line, and the new last line gains its newline")
end

-- ---- a stale hunk changes nothing ------------------------------------------
do
  util.write_file("src/a.txt", A)
  util.write_file("src/b.txt", "alpha\nBETA (changed since the diff)\ngamma\n")
  local out = bog.tools.run("apply_patch", { patch = UNIFIED })
  ck(tostring(out):find("^Tool error") ~= nil, "a stale hunk is an error")
  ck(tostring(out):find("b.txt", 1, true) and tostring(out):find("nothing was applied", 1, true),
    "...naming the file and saying nothing applied (" .. tostring(out) .. ")")
  eq(util.read_file("src/a.txt"), A, "a.txt, whose hunks were fine, is unchanged")
  eq(util.read_file("src/b.txt"), "alpha\nBETA (changed since the diff)\ngamma\n", "b.txt is unchanged")
end

-- ---- the Codex envelope: update, add, delete, move -------------------------
do
  util.write_file("src/a.txt", A)
  util.write_file("src/b.txt", B)
  util.write_file("old.txt", "x\ny\n")
  local env = table.concat({
    "*** Begin Patch",
    "*** Update File: src/a.txt",
    "@@ four",
    " five",
    "-six",
    "+SIX",
    " seven",
    "*** Update File: src/b.txt",
    "*** Move to: src/b2.txt",
    "@@",
    " alpha",
    "-beta",
    "+BETA",
    "*** Add File: src/new/c.txt",
    "+hello",
    "+world",
    "*** Delete File: old.txt",
    "*** End Patch",
  }, "\n")
  local files = P.parse(env)
  eq(files and #files, 4, "the envelope parses into four file operations")
  local out = bog.tools.run("apply_patch", { patch = env })
  ck(tostring(out):find("^Applied patch to 4 file") ~= nil, "the envelope applies (" .. tostring(out) .. ")")
  eq(util.read_file("src/a.txt"), (A:gsub("six", "SIX")), "update landed after its anchor")
  ck(not exists("src/b.txt"), "the moved file's old name is gone")
  eq(util.read_file("src/b2.txt"), "alpha\nBETA\ngamma\n", "the move carried its edit")
  eq(util.read_file("src/new/c.txt"), "hello\nworld\n", "the added file exists, parent made")
  ck(not exists("old.txt"), "the deleted file is gone")

  local cut = env:gsub("\n%*%*%* End Patch$", "")
  local t = bog.tools.run("apply_patch", { patch = cut })
  ck(tostring(t):find("End Patch", 1, true) ~= nil, "a truncated envelope is refused (" .. tostring(t) .. ")")
end

-- ---- a stale envelope hunk changes nothing either --------------------------
do
  util.write_file("src/a.txt", A)
  local env = "*** Begin Patch\n*** Add File: src/d.txt\n+d\n*** Update File: src/a.txt\n@@\n-eleven\n+ELEVEN\n*** End Patch\n"
  local out = bog.tools.run("apply_patch", { patch = env })
  ck(tostring(out):find("^Tool error") ~= nil, "a missing hunk fails the envelope")
  ck(not exists("src/d.txt"), "...and the file it would have added was not created")
end

-- ---- a failure during the swap puts back what changed -----------------------
do
  util.write_file("src/a.txt", A)
  sys.mkdir_p(W .. "/blocker/inner")
  util.write_file("blocker/inner/keep", "k")
  local ok, err = P.commit({
    { kind = "update", path = W .. "/src/a.txt", dest = W .. "/src/a.txt", old = A, new = "changed\n" },
    -- a non-empty directory where a file should land: the rename fails
    { kind = "add", path = W .. "/blocker", dest = W .. "/blocker", new = "file\n" },
  })
  ck(not ok and tostring(err):find("restored", 1, true), "the failed swap reports a restore (" .. tostring(err) .. ")")
  eq(util.read_file("src/a.txt"), A, "the first file was put back")
  local leftovers = 0
  for _, d in ipairs({ W .. "/src", W }) do
    local p = io.popen(string.format("ls -a %q", d))
    for name in p:lines() do if name:find("boggart%-patch") then leftovers = leftovers + 1 end end
    p:close()
  end
  eq(leftovers, 0, "no temp files are left behind")
end

-- ---- every path is judged as an edit ---------------------------------------
do
  local st = { mode = "edits", tool_policy = {}, workspace = W }
  local inside = "*** Begin Patch\n*** Add File: src/e.txt\n+e\n*** End Patch\n"
  eq((perm.decide("apply_patch", { patch = inside }, st)), "allow", "edits mode runs an in-workspace patch")
  local mixed = "*** Begin Patch\n*** Add File: src/e.txt\n+e\n*** Add File: " .. OUT
    .. "/e.txt\n+e\n*** End Patch\n"
  local v, why = perm.decide("apply_patch", { patch = mixed }, st)
  eq(v, "ask", "a patch with one path outside the workspace asks")
  ck(tostring(why):find("outside the workspace", 1, true) ~= nil, "...and says why")
  eq((perm.decide("apply_patch", { patch = mixed, path = "src/e.txt" }, st)), "ask",
    "a `path` argument does not stand in for the patch's paths")
  local cred = "*** Begin Patch\n*** Add File: .env\n+K=v\n*** End Patch\n"
  eq((perm.decide("apply_patch", { patch = cred }, st)), "deny", "a credentials path in a patch is denied")
  local mv = "*** Begin Patch\n*** Update File: src/a.txt\n*** Move to: " .. OUT .. "/moved.txt\n*** End Patch\n"
  eq((perm.decide("apply_patch", { patch = mv }, st)), "ask", "a move's destination outside the workspace asks")
  local ruled = { mode = "auto", tool_policy = {}, workspace = W, rules = { edit = { ["**/src/**"] = "deny" } } }
  eq((perm.decide("apply_patch", { patch = inside }, ruled)), "deny", "an edit rule's deny covers apply_patch")
  eq((perm.decide("apply_patch", { patch = UNIFIED }, { mode = "plan", tool_policy = {} })), "deny",
    "plan mode refuses it")

  -- a refused ask writes neither file
  util.write_file(OUT .. "/o.txt", B)
  local asked = 0
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec) asked = asked + 1; rec.decision = "reject" end })
  local p2 = "*** Begin Patch\n*** Add File: src/f.txt\n+f\n*** Update File: " .. OUT
    .. "/o.txt\n@@\n-beta\n+BETA\n*** End Patch\n"
  local okc, out = coroutine.resume(coroutine.create(function() return run("apply_patch", { patch = p2 }) end))
  ck(okc and denied(out), "a refused patch is a permission error (" .. tostring(out) .. ")")
  eq(asked, 1, "...asked once")
  ck(not exists("src/f.txt"), "...the in-workspace file was not added")
  eq(util.read_file(OUT .. "/o.txt"), B, "...the outside file is unchanged")
end

-- ---- smart mode: one ask holding every hunk ---------------------------------
do
  util.write_file("src/a.txt", A)
  util.write_file("src/b.txt", "alpha\n-- beta\ngamma\n")
  local st = { mode = "smart", tool_policy = {}, workspace = W }
  local recs = {}
  local run = perm.wrap_run(bog.tools.run, st, { on_ask = function(rec)
    recs[#recs + 1] = rec; rec.decision = "approve"
  end })
  local okc, out = coroutine.resume(coroutine.create(function() return run("apply_patch", { patch = UNIFIED }) end))
  ck(okc and tostring(out):find("^Applied patch") ~= nil, "the approved patch applies (" .. tostring(out) .. ")")
  eq(#recs, 1, "one approval call for the whole patch")
  local rows = {}
  for _, row in ipairs(recs[1] and recs[1].diff and recs[1].diff.hunk or {}) do rows[#rows + 1] = row[1] .. row[2] end
  local text = table.concat(rows, "\n")
  for _, want in ipairs({ "+TWO", "+NINE", "+nine and a half", "-- beta", "+beta", "src/a.txt", "src/b.txt" }) do
    ck(text:find(want, 1, true) ~= nil, "the ask's diff holds " .. want)
  end
  ck(tostring(recs[1] and recs[1].summary):find("2 file", 1, true) ~= nil,
    "the ask's summary names both files (" .. tostring(recs[1] and recs[1].summary) .. ")")
end

uv.chdir(home_cwd)
os.execute(string.format("rm -rf %q", base))
io.write(string.format("apply_patch: %d passed, %d failed\n", passes, fails))
if fails > 0 then os.exit(1) end
