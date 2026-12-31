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
--   * a patch that was cut, or brings a change this tool cannot make, is
--     refused whole; bytes that are not UTF-8 land as they are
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

-- ---- a cut unified diff is refused, wherever it was cut ---------------------
-- Every cut that leaves a mark: one exactly between two hunks or two files, or
-- inside the last line of the last hunk, reads like a shorter patch.
do
  local head = "diff --git a/src/a.txt b/src/a.txt\nindex 1111111..2222222 100644\n--- a/src/a.txt\n+++ b/src/a.txt\n"
    .. "@@ -1,2 +1,2 @@\n one\n-two\n+TWO\n"
  local rest = "diff --git a/src/b.txt b/src/b.txt\nindex 3333333..4444444 100644\n--- a/src/b.txt\n+++ b/src/b.txt\n"
    .. "@@ -1,3 +1,3 @@\n alpha\n-beta\n+BETA\n gamma\n"
  local whole = head .. rest
  local applied, applied_whole = {}, 0
  for n = 1, #whole do
    util.write_file("src/a.txt", A); util.write_file("src/b.txt", B)
    local out = tostring(bog.tools.run("apply_patch", { patch = whole:sub(1, n) }))
    local a, b = util.read_file("src/a.txt") ~= A, util.read_file("src/b.txt") ~= B
    if a and b then applied_whole = applied_whole + 1
    elseif a or b then applied[#applied + 1] = n
    elseif not out:find("nothing was applied", 1, true) then ck(false, "cut at " .. n .. " does not say so: " .. out) end
  end
  local first = {}
  for _, n in ipairs(applied) do if n < #head - 4 or n > #head then first[#first + 1] = n .. ": " .. string.format("%q", whole:sub(1, n):sub(-20)) end end
  eq(table.concat(first, ", "), "", "no cut lands one file without the other")
  ck(applied_whole >= 1 and applied_whole <= 7, "only the whole one, or one cut in its last line, lands both: " .. applied_whole)

  local function refused(patch, want, msg)
    util.write_file("src/a.txt", A); util.write_file("src/b.txt", B)
    local out = tostring(bog.tools.run("apply_patch", { patch = patch }))
    ck(out:find("^Tool error") and out:find(want, 1, true) and out:find("nothing was applied", 1, true), msg .. ": " .. out)
    eq(util.read_file("src/a.txt"), A, "...and a.txt is as it was")
    ck(not exists("src/new.txt"), "...and nothing was made")
  end
  refused(head .. "+THREE\n", "more lines than its header says", "a line past a hunk's count is not dropped")
  refused(head .. " three\n-four\n", "more lines than its header says", "nor one after more context")
  refused(head .. "@@\n-four\n+FOUR\n", "malformed hunk header", "a hunk without its numbers is not dropped")
  refused(head .. "diff --git a/src/new.txt b/src/new.txt\nnew file mode 100644\n", "src/new.txt has no hunks",
    "a new file whose text was cut off is not made empty")
  refused(head .. "diff --git a/src/new.txt b/src/new.txt\nnew file mode 100644\nindex 0000000..1234567\n", "has no hunks", "nor with its index line")
  refused(head .. "diff --git a/src/b.txt b/src/c.txt\nsimilarity index 90%\nrename from src/b.txt\nrename to src/c.txt\n",
    "has no hunks", "a rename whose edit was cut off is refused")
  refused(head .. "diff --git a/src/b.txt b/src/better.txt\nsimilarity index 100%\nrename from src/b.txt\nrename to src/bet",
    "truncated", "a rename to half a name is refused")
  refused(head .. "diff --git a/i.png b/i.png\nindex 1111111..2222222 100644\nBinary files a/i.png and b/i.png differ\n",
    "binary file (i.png)", "a binary change is not left out in silence")
  refused(head .. "diff --git a/i.png b/i.png\nindex 1111111..2222222 100644\nGIT binary patch\nliteral 3\nKc$zz\n",
    "binary file (i.png)", "nor one with its data")
  refused(head .. "diff --git a/src/a.txt b/src/new.txt\nsimilarity index 100%\ncopy from src/a.txt\ncopy to src/new.txt\n",
    "copies src/a.txt", "a copy is not a change to the file it was copied from")
  refused("--- a/src/b.txt\0/x\n+++ b/src/b.txt\0/x\n@@ -1 +1 @@\n-alpha\n+ALPHA\n", "NUL", "a path is not cut at a NUL")
end

-- ---- and what git writes whole still applies ---------------------------------
do
  util.write_file("src/a.txt", A); util.write_file("src/b.txt", B); util.write_file("src/gone.txt", "")
  local out = tostring(bog.tools.run("apply_patch", { patch = table.concat({
    "From 1234567 Mon Sep 17 00:00:00 2001", "Subject: [PATCH] three things", "", "- a list", "+ in the message", "---",
    " src/a.txt | 2 +-", "",
    "diff --git a/src/a.txt b/src/a.txt", "old mode 100644", "new mode 100755", "index 1111111..2222222",
    "--- a/src/a.txt", "+++ b/src/a.txt", "@@ -1,2 +1,2 @@", " one", "-two", "+TWO",
    "diff --git a/src/b.txt b/src/moved.txt", "similarity index 100%", "rename from src/b.txt", "rename to src/moved.txt",
    "diff --git a/src/empty.txt b/src/empty.txt", "new file mode 100644", "index 0000000..e69de29",
    "diff --git a/src/gone.txt b/src/gone.txt", "deleted file mode 100644", "index e69de29..0000000",
    "diff --git a/run.sh b/run.sh", "old mode 100644", "new mode 100755",
    'diff --git "a/src/caf\\303\\251 \\"x\\".txt" "b/src/caf\\303\\251 \\"x\\".txt"', "new file mode 100644", "index 0000000..1234567",
    "--- /dev/null", '+++ "b/src/caf\\303\\251 \\"x\\".txt"', "@@ -0,0 +1 @@", "+cr\195\168me",
    "-- ", "2.39.5", "" }, "\n") }))
  ck(out:find("^Applied patch to 5 file"), "a whole mail from git applies: " .. out)
  eq(util.read_file("src/a.txt"), (A:gsub("two", "TWO")), "its edit")
  ck(out:find("the mode of src/a.txt (100755), run.sh (100755)", 1, true), "and it says which modes it left alone: " .. out)
  eq(util.read_file("src/moved.txt"), B, "its rename"); eq(util.read_file("src/empty.txt"), "", "its empty file")
  ck(not exists("src/gone.txt"), "its deletion")
  eq(util.read_file('src/caf\195\169 "x".txt'), "cr\195\168me\n", "and a name git had to quote is the name")
end

-- ---- a mode, and what a deletion says was in the file -------------------------------
do
  local out = tostring(bog.tools.run("apply_patch", { patch = "diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n" }))
  ck(out:find("changes only the mode of run.sh (100755)", 1, true), "a patch that only changes a mode says so: " .. out)
  local function gone(body)
    util.write_file("src/old.txt", body)
    return tostring(bog.tools.run("apply_patch", { patch = "diff --git a/src/old.txt b/src/old.txt\ndeleted file mode 100644\n"
      .. "--- a/src/old.txt\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-one\n-two\n" }))
  end
  for _, other in ipairs({ "one\ntwo\nthree\n", "one\n", "three\n", "" }) do
    out = gone(other)
    ck(out:find("nothing was applied", 1, true) and out:find("something other than what the patch removes", 1, true)
      and exists("src/old.txt"), "a file that holds something else is not deleted: " .. out)
  end
  out = gone("one\ntwo\n")
  ck(out:find("deleted src/old.txt", 1, true) and not exists("src/old.txt"), "the one the patch removes is: " .. out)
  ck(gone("one\r\ntwo\r\n"):find("deleted", 1, true), "with other line ends too")
end

-- ---- text that is not UTF-8 ---------------------------------------------------
do
  local latin = "caf\233\nun\nd\233j\224\nfin\n"
  util.write_file("src/latin.txt", latin)
  local d = "--- a/src/latin.txt\n+++ b/src/latin.txt\n@@ -1,4 +1,4 @@\n caf\233\n-un\n+\234tre\n d\233j\224\n fin\n"
  local out = tostring(bog.tools.run("apply_patch", { patch = d }))
  ck(out:find("^Applied"), "a patch in Latin-1 applies: " .. out)
  eq(util.read_file("src/latin.txt"), (latin:gsub("un", "\234tre")), "byte for byte")
  util.write_file("src/latin.txt", latin); util.write_file("src/a.txt", A)
  out = tostring(bog.tools.run("apply_patch", { patch = "--- a/src/a.txt\n+++ b/src/a.txt\n@@ -1 +1 @@\n-one\n+ONE\n"
    .. bog.util.to_valid_utf8(d) }))
  ck(out:find("nothing was applied", 1, true) and out:find("not UTF-8", 1, true), "one whose bytes were replaced says why it does not: " .. out)
  eq(util.read_file("src/a.txt"), A, "...with nothing written"); eq(util.read_file("src/latin.txt"), latin, "...to either file")
end

-- ---- a file with CRLF line ends keeps them ----------------------------------------
do
  local crlf = "one\r\ntwo\r\nthree\r\nfour"
  local function on(body, patch)
    util.write_file("src/crlf.txt", body)
    local out = tostring(bog.tools.run("apply_patch", { patch = patch }))
    ck(out:find("^Applied"), "it applies: " .. out)
    return util.read_file("src/crlf.txt")
  end
  local mid = "--- a/src/crlf.txt\n+++ b/src/crlf.txt\n@@ -1,3 +1,4 @@\n one\n-two\n+TWO\n+and more\n three\n"
  local want = "one\r\nTWO\r\nand more\r\nthree\r\nfour"
  eq(on(crlf, mid), want, "a patch written without them, as a model does")
  eq(on(crlf, "*** Begin Patch\n*** Update File: src/crlf.txt\n@@\n one\n-two\n+TWO\n+and more\n*** End Patch\n"), want, "in the other form too")
  eq(on(crlf, (mid:gsub("\n([ %+%-]%a[%a ]*)%f[\n]", "\n%1\r"))), want, "git's own, which has them")
  eq(on(crlf, (mid:gsub("\n", "\r\n"))), want, "one that was sent with CRLF throughout")
  eq(on("one\ntwo\nthree\nfour", (mid:gsub("\n", "\r\n"))), (want:gsub("\r", "")), "which does not give them to a file that has none")
  eq(on(crlf, "--- a/src/crlf.txt\n+++ b/src/crlf.txt\n@@ -3,2 +3,2 @@\n three\n-four\n\\ No newline at end of file\n+five\n\\ No newline at end of file\n"),
    "one\r\ntwo\r\nthree\r\nfive", "a last line without an end gets none")
  eq(on(crlf .. "\r\n", "--- a/src/crlf.txt\n+++ b/src/crlf.txt\n@@ -1,1 +1,1 @@\n-one\r\n+one\n"), "one\ntwo\r\nthree\r\nfour\r\n", "a change of the line end itself is made")
end

uv.chdir(home_cwd)
os.execute(string.format("rm -rf %q", base))
io.write(string.format("apply_patch: %d passed, %d failed\n", passes, fails))
if fails > 0 then os.exit(1) end
