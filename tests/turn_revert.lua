-- turn_revert.lua -- revert turn N safely, in process (BMUX-141): files and the
-- conversation go back together, and the revert refuses what it cannot undo
-- cleanly.
--
--   three turns make f1..f3; revert to turn 2 leaves f1 and f2, the messages
--   cut to turn 2's anchor, a pre-revert ref;
--   a running turn -> busy; a hand edit -> tree_changed ('tree changed since
--   turn'), force succeeds and the edit is in the pre-revert ref; a compaction
--   since the turn -> compacted, files_only restores the files and keeps the
--   messages; a message changed in place -> rewritten, files_only works too; a
--   checkpoint or worktree that cannot be read -> tree_changed (BMUX-268);
--   a reject whose directory is swapped for a symlink around its git step
--   writes nothing outside the worktree and does not report success over a
--   path that is no longer there (BMUX-270);
--   the REPL's /turns lists each turn with its 7-character sha, and /revert
--   prints 'reverted to turn N-1'.
--
-- Runs against a real throwaway repo; skips (77) when git is not on PATH.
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
local function write(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read(path) local f = io.open(path, "r"); if not f then return nil end; local s = f:read("a"); f:close(); return s end

if select(2, sh("git --version")) ~= 0 then
  io.write("turn_revert: git not on PATH, skipping\n")
  os.exit(77)
end

local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))
bog.userdir = real .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local repo = real .. "/repo"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh("git init -q -b main " .. q(repo))) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid"); sh(G .. "config commit.gpgsign false")
write(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")

local T = require("threadops")
local ts = require("threadstore")
T.set_home(real)
uv.chdir(real)

-- the REPL's output, captured
local function repl(line)
  local buf, w = {}, io.write
  io.write = function(...) for _, v in ipairs({ ... }) do buf[#buf + 1] = tostring(v) end end
  local okc, e = pcall(bog.handle_command, line)
  io.write = w
  if not okc then return "error: " .. tostring(e) end
  return table.concat(buf)
end

local result_ok, err = xpcall(function()
  local t = assert(T.open({ repo = repo, title = "revert turns" }))
  local _, sid = assert(T.bind(t.id))
  local S = bog.active_session()
  eq(tostring(S.id), tostring(sid), "the thread's session is active")
  ok(repl("/turns"):find("turn 0", 1, true) ~= nil, "/turns lists turn 0 before any turn")

  -- three turns, each a file and two messages
  for i = 1, 3 do
    assert(T.begin_turn(nil))
    S.messages[#S.messages + 1] = { role = "user", content = "make f" .. i }
    write(t.cwd .. "/f" .. i .. ".txt", "file " .. i .. "\n")
    S.messages[#S.messages + 1] = { role = "assistant", content = { { type = "text", text = "made f" .. i } } }
    T.end_turn()
  end
  local turns = T.turns(t.id)
  eq(#turns, 4, "turns 0..3 recorded")
  ok(turns[4] and turns[4].messages == 6, "turn 3's anchor is six messages")
  ok(ts.turn(t.id, 3).msg_hash ~= nil, "the anchor's digest is recorded")

  -- /turns: each turn with its 7-character sha
  local out = repl("/turns")
  for n = 1, 3 do
    ok(out:find("turn " .. n .. "  " .. turns[n + 1].sha:sub(1, 7) .. "  ", 1, true) ~= nil,
      "/turns lists turn " .. n .. " with its short sha [" .. out .. "]")
  end

  -- a running turn: refused
  assert(T.begin_turn(nil))
  local r, code, why = T.revert(t.id, 1)
  eq(code, "busy", "revert while a turn runs is refused")
  ok(tostring(why):find("turn is running", 1, true) ~= nil, "it says a turn is running: " .. tostring(why))
  T.end_turn()          -- a turn that changed nothing: turn 4, same tree as turn 3
  eq(#T.turns(t.id), 5, "the empty turn is turn 4")

  -- a hand edit since the newest turn: refused unless forced
  write(t.cwd .. "/f3.txt", "edited by hand\n")
  r, code, why = T.revert(t.id, 2)
  eq(code, "tree_changed", "a hand edit since the newest turn -> tree_changed")
  ok(tostring(why):find("tree changed since turn 4", 1, true) ~= nil, "it names the turn: " .. tostring(why))
  eq(read(t.cwd .. "/f3.txt"), "edited by hand\n", "and nothing moved")
  -- force answers for unpushed commits only; edits no turn made need their
  -- own yes, discard_foreign (BMUX-269)
  r, code = T.revert(t.id, 2, { force = true })
  eq(code, "tree_changed", "force alone does not drop edits no turn made")
  eq(read(t.cwd .. "/f3.txt"), "edited by hand\n", "and nothing moved")
  r, code, why = T.revert(t.id, 2, { discard_foreign = true })
  ok(r ~= nil, "discard_foreign reverts anyway: " .. tostring(why))
  eq(read(t.cwd .. "/f1.txt"), "file 1\n", "f1 stays")
  eq(read(t.cwd .. "/f2.txt"), "file 2\n", "f2 stays")
  eq(read(t.cwd .. "/f3.txt"), nil, "f3 is gone")
  eq(#S.messages, 4, "the messages are cut to turn 2's anchor")
  eq(r and r.safety_ref, "refs/boggart/" .. t.id .. "/pre-revert-1", "a pre-revert ref")
  eq(sh("git -C " .. q(t.cwd) .. " show " .. q(tostring(r and r.safety_ref) .. ":f3.txt")), "edited by hand",
    "the hand edit is in the pre-revert ref")
  eq(#T.turns(t.id), 3, "turns 0..2 remain")

  -- the REPL's /revert: the turn before the newest
  out = repl("/revert")
  ok(out:find("reverted to turn 1 (" .. turns[2].sha:sub(1, 7) .. ")", 1, true) ~= nil,
    "/revert prints 'reverted to turn N-1' [" .. out .. "]")
  eq(read(t.cwd .. "/f2.txt"), nil, "f2 is gone")
  eq(#S.messages, 2, "two messages left")

  -- a compaction since the turn: refused; files_only restores the files alone
  assert(T.begin_turn(nil))
  S.messages[#S.messages + 1] = { role = "user", content = "make g" }
  write(t.cwd .. "/g.txt", "gee\n")
  S.messages[#S.messages + 1] = { role = "assistant", content = "made g" }
  T.end_turn()          -- turn 2 again
  S.messages = { { role = "user", content = "[Earlier conversation compacted. Durable summary follows.] ..." },
    S.messages[#S.messages - 1], S.messages[#S.messages] }
  r, code, why = T.revert(t.id, 1)
  eq(code, "compacted", "a compaction since turn 1 -> compacted")
  eq(read(t.cwd .. "/g.txt"), "gee\n", "and nothing moved")
  out = repl("/revert 1")
  ok(out:find("files restores the files alone", 1, true) ~= nil, "/revert says how to restore the files [" .. out .. "]")
  out = repl("/revert 1 files")
  ok(out:find("reverted to turn 1", 1, true) and out:find("files only", 1, true), "/revert 1 files [" .. out .. "]")
  eq(read(t.cwd .. "/g.txt"), nil, "g.txt is gone")
  eq(read(t.cwd .. "/f1.txt"), "file 1\n", "f1 stays")
  eq(#S.messages, 3, "the compacted conversation is kept as it is")

  -- a prompt merged into an earlier message is not a compaction (BMUX-268)
  S.messages = {}
  for i = 1, 2 do
    assert(T.begin_turn(nil))
    S.messages[#S.messages + 1] = { role = "user", content = "make h" .. i }
    S.messages[#S.messages + 1] = { role = "assistant", content = "made h" .. i }
    write(t.cwd .. "/h" .. i .. ".txt", "h" .. i .. "\n")
    T.end_turn()
  end
  turns = T.turns(t.id)
  local newest = turns[#turns].n
  S.messages[1] = { role = "user", content = "make h1\n\nand quickly" }
  r, code, why = T.revert(t.id, newest - 1)
  eq(code, "rewritten", "a message changed in place -> rewritten (" .. tostring(why) .. ")")
  ok(not tostring(why):find("was compacted", 1, true), "and it does not blame a compaction")
  eq(read(t.cwd .. "/h2.txt"), "h2\n", "and nothing moved")
  out = repl("/revert " .. (newest - 1))
  ok(out:find("files restores the files alone", 1, true) ~= nil, "/revert says how to restore the files [" .. out .. "]")

  -- the newest turn's checkpoint cannot be read: not taken for unchanged
  local sha = ts.turn(t.id, newest).sha
  assert(bog.db:run("UPDATE thread_turns SET sha=? WHERE thread_id=? AND n=?", { ("0"):rep(39) .. "1", t.id, newest }))
  write(t.cwd .. "/h2.txt", "by hand\n")
  r, code, why = T.revert(t.id, newest - 1, { files_only = true })
  eq(code, "tree_changed", "an unreadable checkpoint refuses the revert (" .. tostring(why) .. ")")
  ok(tostring(why):find("could not be compared", 1, true) ~= nil, "and it says why")
  eq(read(t.cwd .. "/h2.txt"), "by hand\n", "and nothing moved")
  assert(bog.db:run("UPDATE thread_turns SET sha=? WHERE thread_id=? AND n=?", { sha, t.id, newest }))
  -- the worktree itself cannot be read (root reads anything)
  if uv.getuid() ~= 0 then
    uv.fs_chmod(t.cwd .. "/h2.txt", 0)
    r, code, why = T.revert(t.id, newest - 1, { files_only = true })
    uv.fs_chmod(t.cwd .. "/h2.txt", tonumber("644", 8))
    eq(code, "tree_changed", "an unreadable worktree refuses the revert (" .. tostring(why) .. ")")
  end
  r, code, why = T.revert(t.id, newest - 1, { files_only = true, discard_foreign = true })
  ok(r ~= nil, "discard_foreign with files_only reverts (" .. tostring(why) .. ")")
  eq(read(t.cwd .. "/h2.txt"), nil, "h2 is gone")
  eq(read(t.cwd .. "/h1.txt"), "h1\n", "h1 stays")
  eq(#S.messages, 4, "and the conversation is kept")

  -- a hunk of a file that was renamed and edited, numbered as the thread diff
  -- (made with -M) shows it: only that edit goes back, the rename stays
  do
    local View = require("bmux.threadview")
    local lines = {}
    for i = 1, 40 do lines[i] = "line " .. i end
    write(repo .. "/old name.txt", table.concat(lines, "\n") .. "\n")
    sh(G .. "add -A"); sh(G .. "commit -q -m old")
    local x = assert(T.open({ repo = repo, title = "renamed" }))
    sh("git -C " .. q(x.cwd) .. " mv 'old name.txt' 'new name.txt'")
    lines[5], lines[30] = "changed 5", "changed 30"
    write(x.cwd .. "/new name.txt", table.concat(lines, "\n") .. "\n")
    local function shown(opts)
      local ls = View.diff_lines(assert(T.diff(x.id, opts)))
      for i, l in ipairs(ls) do
        if l.kind == "hunk" then
          local at = View.line_at(ls, i)
          return { path = at.path, hunk = at.hunk, expect = View.hunk_expect(ls, i) }, i
        end
      end
    end
    local h = shown({})
    eq(h and h.path, "new name.txt", "the diff shows the renamed file's hunk")
    -- an edit made since is still refused
    write(x.cwd .. "/new name.txt", "top\n" .. table.concat(lines, "\n") .. "\n")
    local r0, c0 = T.reject(x.id, { hunks = { h } })
    ok(r0 == nil and c0 == "hunk_changed", "a renamed file edited since is refused (" .. tostring(c0) .. ")")
    write(x.cwd .. "/new name.txt", table.concat(lines, "\n") .. "\n")
    local r1, c1, w1 = T.reject(x.id, { hunks = { h } })
    ok(r1 ~= nil, "a hunk of a renamed file is discarded (" .. tostring(c1) .. ": " .. tostring(w1) .. ")")
    lines[5] = "line 5"
    eq(read(x.cwd .. "/new name.txt"), table.concat(lines, "\n") .. "\n", "that edit alone went back")
    eq(sys.lstat(x.cwd .. "/old name.txt"), nil, "and the rename stays")
    -- the one-file diff knows no rename: its single hunk is the whole file
    local whole = shown({ path = "new name.txt" })
    local r2, c2, w2 = T.reject(x.id, { hunks = { whole } })
    ok(r2 ~= nil, "a hunk shown by the one-file diff is found too (" .. tostring(c2) .. ": " .. tostring(w2) .. ")")
    eq(sys.lstat(x.cwd .. "/new name.txt"), nil, "which is the whole new file")
  end

  -- a file ignored since the turn: no diff shows it, so the revert that
  -- overwrites it keeps it in the pre-revert ref; a directory of ignored files
  -- where the turn has a file refuses (BMUX-353)
  do
    local x = assert(T.open({ repo = repo, title = "ignored since" }))
    assert(T.bind(x.id))
    assert(T.begin_turn(nil)); write(x.cwd .. "/b.txt", "b1\n"); T.end_turn()
    assert(T.begin_turn(nil)); write(x.cwd .. "/b.txt", "precious\n"); write(x.cwd .. "/.gitignore", "b.txt\n*.log\n"); T.end_turn()
    local rv, c1, w1 = T.revert(x.id, 1)
    ok(rv ~= nil, "revert over a file ignored since (" .. tostring(c1) .. ": " .. tostring(w1) .. ")")
    eq(read(x.cwd .. "/b.txt"), "b1\n", "the turn's file is back")
    eq(sh("git -C " .. q(x.cwd) .. " show " .. tostring(rv and rv.safety_ref) .. ":b.txt"), "precious",
      "and the ignored one is in the pre-revert ref")
    -- a discard of one path the same way
    sh("git -C " .. q(x.cwd) .. " rm -q --cached a.txt; git -C " .. q(x.cwd) .. " commit -q -m untrack")
    write(x.cwd .. "/a.txt", "mine\n"); write(x.cwd .. "/.gitignore", "a.txt\n*.log\n")
    local rj, c2, w2 = T.reject(x.id, { paths = { "a.txt" } })
    ok(rj ~= nil, "discard of a file ignored since (" .. tostring(c2) .. ": " .. tostring(w2) .. ")")
    eq(read(x.cwd .. "/a.txt"), "one\n", "it is the base's again")
    eq(sh("git -C " .. q(x.cwd) .. " show " .. tostring(rj and rj.safety_ref) .. ":a.txt"), "mine", "and the pre-reject ref has it")
    -- a directory in the way
    os.remove(x.cwd .. "/b.txt"); assert(sys.mkdir_p(x.cwd .. "/b.txt")); write(x.cwd .. "/b.txt/only.log", "precious\n")
    local r3, c3, w3 = T.revert(x.id, 1, { discard_foreign = true, force = true })
    ok(r3 == nil and tostring(w3):find("only.log", 1, true) ~= nil, "ignored files in the way are named: " .. tostring(w3))
    eq(c3, "conflict", "... code conflict")
    eq(read(x.cwd .. "/b.txt/only.log"), "precious\n", "... and kept")
  end

  -- a directory swapped for a symlink around a reject's git step (BMUX-270)
  local proc = require("proc")
  local real_run = proc.run
  local function swap_case(name, verb, after, opts)
    local x = assert(T.open({ repo = repo, title = "swap " .. name }))
    write(x.cwd .. "/sub/f.txt", "changed\n")
    local outside = real .. "/outside-" .. name
    assert(sys.mkdir_p(outside)); write(outside .. "/f.txt", "changed\n")
    local swapped = false
    local function swap()
      swapped = true
      assert(os.rename(x.cwd .. "/sub", x.cwd .. "/sub.was"))
      assert(uv.fs_symlink(outside, x.cwd .. "/sub"))
    end
    proc.run = function(a, ...)
      local hit = false
      for _, v in ipairs(type(a) == "table" and a.argv or {}) do hit = hit or v == verb end
      if not hit or swapped then return real_run(a, ...) end
      if not after then swap() end
      local res = real_run(a, ...)
      if after then swap() end
      return res
    end
    local r1, c1, w1 = T.reject(x.id, opts)
    proc.run = real_run
    ok(swapped, name .. ": the directory was swapped at the git step")
    eq(read(outside .. "/f.txt"), "changed\n", name .. ": nothing outside the worktree is written")
    local names = {}
    local d = uv.fs_scandir(outside)
    while d do local n = uv.fs_scandir_next(d); if not n then break end; names[#names + 1] = n end
    eq(table.concat(names, " "), "f.txt", name .. ": and nothing is added there")
    if sys.lstat(x.cwd .. "/sub") == "link" then
      ok(r1 == nil, name .. ": with the link in place the reject fails (" .. tostring(c1) .. ")")
      ok(r1 ~= nil or tostring(w1):find("sub/f.txt", 1, true) ~= nil, name .. ": and names the path: " .. tostring(w1))
    end
    if after and r1 == nil and read(x.cwd .. "/sub.was/f.txt") == "base\n" then
      -- the edit was discarded in the directory that was moved away
      ok(not tostring(w1):find("were put back", 1, true) and tostring(w1):find("not put back: sub/f.txt", 1, true) ~= nil,
        name .. ": and does not claim the file was put back: " .. tostring(w1))
    end
  end
  assert(sys.mkdir_p(repo .. "/sub")); write(repo .. "/sub/f.txt", "base\n")
  sh(G .. "add -A"); sh(G .. "commit -q -m sub")
  local paths, hunks = { paths = { "sub/f.txt" } }, { hunks = { { path = "sub/f.txt", hunk = 1 } } }
  swap_case("restore-before", "restore", false, paths)
  swap_case("restore-after", "restore", true, paths)
  swap_case("apply-before", "apply", false, hunks)
  swap_case("apply-after", "apply", true, hunks)

  -- not a thread
  T.unbind()
  bog.new_session()
  ok(repl("/turns"):find("not a thread", 1, true) ~= nil, "/turns outside a thread says so")
end, debug.traceback)
uv.chdir(original)
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end
io.write(string.format("turn_revert: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
