-- thread_fork.lua -- fork a thread at turn N, in process (BMUX-205):
--
--   #6233 the fork is a new managed thread with parent_thread = the source,
--         a worktree whose files equal turn N's checkpoint (an uncommitted
--         edit, an untracked file and a deletion made by turn N included) and
--         a transcript cut at turn N's anchor; its turn-0 is the fork point;
--   #6234 the source's worktree (tree and index), branch, refs and stored
--         transcript are byte-identical before and after the fork;
--   the fork shares no mutable ref with the source (its own branch, its own
--   refs/boggart/<id>/...), and a turn in the fork changes nothing in the
--   source; a compaction since turn N refuses (compacted), as does
--   an in-place change of its messages (rewritten); a missing turn is
--   not_found.
--
-- Runs against a real throwaway repo; skips (77) when git is not on PATH.
local uv = require("uv")
local json = require("json")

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
  io.write("thread_fork: git not on PATH, skipping\n")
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
write(repo .. "/gone.txt", "to be deleted\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")

local T = require("threadops")
local ts = require("threadstore")
T.set_home(real)
uv.chdir(real)

-- everything about a worktree that a fork must not change: HEAD, the
-- branch, the index, the files (tracked and untracked, as a tree), the refs
local function fingerprint(row)
  local g = "git -C " .. q(row.cwd) .. " "
  local fp = {}
  fp.head = sh(g .. "rev-parse HEAD")
  fp.branch = sh(g .. "rev-parse refs/heads/" .. row.branch)
  fp.index = sh(g .. "ls-files -s")
  fp.status = sh(g .. "status --porcelain --untracked-files=all")
  fp.files = sh("cd " .. q(row.cwd) .. " && find . -path ./.git -prune -o -type f -print | sort | xargs shasum")
  fp.refs = sh(G .. "for-each-ref --format='%(refname) %(objectname)' refs/boggart/" .. row.id .. "/")
  local s = bog.store.sess_load(row.session_id)
  fp.transcript = json.encode(s and s.messages or {})
  fp.turns = json.encode(ts.turns(row.id))
  return fp
end

local result_ok, err = xpcall(function()
  local t = assert(T.open({ repo = repo, title = "fork source", model = "claude-src" }))
  local _, sid = assert(T.bind(t.id))
  local S = bog.active_session()

  -- turn 1: a commit, then an uncommitted edit, an untracked file, a deletion
  assert(T.begin_turn(nil))
  S.messages[#S.messages + 1] = { role = "user", content = "turn one" }
  write(t.cwd .. "/b.txt", "committed in turn 1\n")
  sh("git -C " .. q(t.cwd) .. " -c user.name=t -c user.email=t@example.invalid add b.txt")
  sh("git -C " .. q(t.cwd) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m b")
  write(t.cwd .. "/a.txt", "one, edited in turn 1 (uncommitted)\n")
  write(t.cwd .. "/new.txt", "untracked in turn 1\n")
  os.remove(t.cwd .. "/gone.txt")
  S.messages[#S.messages + 1] = { role = "assistant", content = { { type = "text", text = "did turn one" } } }
  T.end_turn()
  -- turn 2: more files and messages after the fork point
  assert(T.begin_turn(nil))
  S.messages[#S.messages + 1] = { role = "user", content = "turn two" }
  write(t.cwd .. "/c.txt", "turn 2\n")
  write(t.cwd .. "/a.txt", "one, edited again in turn 2\n")
  S.messages[#S.messages + 1] = { role = "assistant", content = { { type = "text", text = "did turn two" } } }
  T.end_turn()
  pcall(bog.save_session)
  local src = ts.get(t.id)
  eq(#T.turns(t.id), 3, "turns 0..2 recorded")
  local turn1 = ts.turn(t.id, 1)

  local before = fingerprint(src)

  -- not found / bad request
  local r, code = T.fork(t.id, 7)
  eq(code, "not_found", "a turn that was never recorded is not_found")
  r, code = T.fork(t.id, -1)
  eq(code, "bad_request", "a negative turn is a bad request")

  -- ---- the fork (#6233) ---------------------------------------------------------
  local f, info = T.fork(t.id, 1)
  ok(f ~= nil, "fork at turn 1: " .. tostring(info))
  if not f then error("no fork") end
  ok(f.id ~= t.id, "a new thread")
  eq(f.parent_thread, t.id, "parent_thread names the source")
  eq(type(f.forked_from) == "table" and f.forked_from.turn, 1, "forked_from names the turn")
  eq(f.model, "claude-src", "the fork keeps the source's model")
  ok(f.branch ~= src.branch, "its own branch: " .. tostring(f.branch))
  ok(f.cwd ~= src.cwd, "its own worktree")
  eq(info.exact, true, "the fork's files are exactly turn 1's checkpoint")
  eq(read(f.cwd .. "/a.txt"), "one, edited in turn 1 (uncommitted)\n", "the uncommitted edit of turn 1")
  eq(read(f.cwd .. "/b.txt"), "committed in turn 1\n", "the commit of turn 1")
  eq(read(f.cwd .. "/new.txt"), "untracked in turn 1\n", "the untracked file of turn 1")
  eq(read(f.cwd .. "/gone.txt"), nil, "the file turn 1 deleted")
  eq(read(f.cwd .. "/c.txt"), nil, "nothing of turn 2")
  local ftree = sh("git -C " .. q(f.cwd) .. " rev-parse HEAD")
  eq(ftree, turn1.head, "the fork's branch starts at turn 1's HEAD")
  local fsnap = git.snapshot(f.cwd)
  eq(fsnap, sh(G .. "rev-parse " .. turn1.sha .. "^{tree}"), "its tree equals the checkpoint's tree")
  local fs = ts.get(f.id)
  ok(fs.session_id ~= nil and tostring(fs.session_id) ~= tostring(sid), "the fork has its own session")
  local fmsgs = bog.store.sess_load(fs.session_id).messages
  eq(#fmsgs, 2, "the transcript is cut at turn 1's anchor")
  eq(fmsgs[1].content, "turn one", "and keeps turn 1's messages")
  eq(info.messages, 2, "the result counts the messages kept")
  local fturns = ts.turns(f.id)
  eq(#fturns, 1, "the fork starts with only turn 0")
  eq(fturns[1].sha, turn1.sha, "its turn 0 is the fork point")
  eq(fturns[1].msg_count, 2, "with the cut transcript as its anchor")

  -- ---- the source is untouched (#6234) -------------------------------------------
  local after = fingerprint(ts.get(t.id))
  for _, k in ipairs({ "head", "branch", "index", "status", "files", "refs", "transcript", "turns" }) do
    eq(after[k], before[k], "the source's " .. k .. " is byte-identical after the fork")
  end
  eq(#S.messages, 4, "the source's live transcript is untouched")

  -- no shared mutable ref
  local frefs = sh(G .. "for-each-ref --format='%(refname)' refs/boggart/" .. f.id .. "/")
  ok(frefs:find("refs/boggart/" .. f.id .. "/turn-0", 1, true) ~= nil, "the fork has its own turn-0 ref")
  ok(not frefs:find(t.id, 1, true), "no ref of the fork lives under the source's id")

  -- a turn in the fork changes nothing in the source
  assert(T.bind(f.id))
  local FS = bog.active_session()
  eq(#FS.messages, 2, "binding the fork resumes its cut transcript")
  assert(T.begin_turn(nil))
  FS.messages[#FS.messages + 1] = { role = "user", content = "fork turn" }
  write(f.cwd .. "/fork-only.txt", "fork\n")
  sh("git -C " .. q(f.cwd) .. " add -A")
  sh("git -C " .. q(f.cwd) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m fork")
  FS.messages[#FS.messages + 1] = { role = "assistant", content = { { type = "text", text = "fork done" } } }
  T.end_turn()
  pcall(bog.save_session)
  local after2 = fingerprint(ts.get(t.id))
  for _, k in ipairs({ "head", "branch", "index", "status", "files", "refs", "transcript", "turns" }) do
    eq(after2[k], before[k], "the source's " .. k .. " is unchanged by a turn in the fork")
  end
  eq(read(t.cwd .. "/fork-only.txt"), nil, "the fork's file is not in the source")

  -- the fork reverts to its own fork point
  local rv, rcode, rwhy = T.revert(f.id, 0, { force = true })
  ok(rv ~= nil, "the fork reverts to its turn 0: " .. tostring(rcode) .. " " .. tostring(rwhy))
  eq(read(f.cwd .. "/a.txt"), "one, edited in turn 1 (uncommitted)\n", "turn 0 of the fork is turn 1 of the source")
  eq(read(f.cwd .. "/fork-only.txt"), nil, "the fork's own work is gone after its revert")
  eq(#bog.active_session().messages, 2, "and its transcript is back at the fork point")
  local after3 = fingerprint(ts.get(t.id))
  eq(after3.refs, before.refs, "the source's refs are unchanged by the fork's revert")
  eq(after3.files, before.files, "the source's files are unchanged by the fork's revert")

  -- ---- refused: a compaction since the turn ------------------------------------------
  assert(T.bind(t.id))
  local S2 = bog.active_session()
  local first = S2.messages[1]
  S2.messages[1] = { role = "user", content = "another first prompt" }
  pcall(bog.save_session)
  local w, wcode, wwhy = T.fork(t.id, 1)
  eq(w, nil, "no fork across a changed message")
  eq(wcode, "rewritten", "it says rewritten, not compacted: " .. tostring(wwhy))
  S2.messages[1] = first
  S2.messages = { { role = "user", content = "[Earlier conversation compacted. Durable summary follows.] everything" }, S2.messages[#S2.messages] }
  pcall(bog.save_session)
  local c, ccode, cwhy = T.fork(t.id, 1)
  eq(c, nil, "no fork across a compaction")
  eq(ccode, "compacted", "it says compacted: " .. tostring(cwhy))
  local n_threads = #ts.list({})
  eq(n_threads, 2, "a refused fork leaves no thread behind")
end, debug.traceback)
if not result_ok then failed = failed + 1; io.write("ERROR: ", tostring(err), "\n") end

uv.chdir(original)
io.write(string.format("thread_fork: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
