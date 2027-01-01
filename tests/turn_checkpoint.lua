-- turn_checkpoint.lua -- per-turn checkpoints and revert (BMUX-140, BMUX-145)
-- in lua/threadops.lua against a real throwaway repo with a bare origin:
--
--   * every turn end records refs/boggart/<id>/turn-<n> and a thread_turns row
--     (sha, head, msg_count), turn 0 at open; a no-op turn reuses the previous
--     sha; a non-git directory checkpoints nothing and raises nothing
--   * turn diffs are exact across three turns (each lists only its own files)
--   * revert is refused while the thread's turn runs, while the row is running
--     with no lease (a run job's child), while another live process holds the
--     lease, refused when it would
--     drop unpushed commits unless forced, and restores files AND conversation
--     to turn N together, keeping a pre-revert ref to undo it
--   * the next turn after a revert is N+1, and the rows survive a store
--     reopen (a restart): turn diffs and revert still work
--   * a temp folder that is gone is made again; a turn whose checkpoint fails
--     all the same is reported (thread:checkpoint_failed)
--
-- Skips (77) when git is not on PATH.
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
local function read(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

if select(2, sh("git --version")) ~= 0 then
  io.write("turn_checkpoint: git not on PATH, skipping\n")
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

local repo, bare = real .. "/repo", real .. "/origin.git"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh("git init -q -b main " .. q(repo))) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
sh(G .. "config commit.gpgsign false")
write(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")
assert(select(2, sh("git init -q --bare " .. q(bare))) == 0)
sh(G .. "remote add origin " .. q(bare))
sh(G .. "push -q origin main")
sh(G .. "remote set-head origin main")

local T = require("threadops")
local ts = require("threadstore")
local review = require("review")
T.set_home(real)
uv.chdir(real)

-- one turn the way the serve loop runs it: begin, the model's messages and
-- file work, save, end
local function turn(id, say, work)
  assert(T.begin_turn(nil, { thread = id }))
  local S = bog.active_session()
  S.messages[#S.messages + 1] = { role = "user", content = { { type = "text", text = say } } }
  if work then work() end
  S.messages[#S.messages + 1] = { role = "assistant", content = { { type = "text", text = "did " .. say } } }
  bog.save_session()
  T.end_turn()
end

local function files_of(d)
  local out = {}
  for _, f in ipairs(d.files or {}) do out[#out + 1] = f.status .. " " .. f.path end
  table.sort(out)
  return table.concat(out, ",")
end

local function turn_diff(t, n)
  local a, b = ts.turn(t.id, n - 1), ts.turn(t.id, n)
  return review.turn({ cwd = t.cwd, id = t.id }, n, { from_sha = a and a.sha, to_sha = b and b.sha })
end

local function ref_ok(cwd, ref)
  local _, rc = git.run(cwd, { "rev-parse", "--verify", "-q", ref })
  return rc == 0
end

local result_ok, err = xpcall(function()
  local t = assert(T.open({ repo = repo, title = "checkpoints" }))
  local W = t.cwd
  local base = ts.get(t.id).base_sha

  -- ---- turn 0 at open --------------------------------------------------------
  local rows = ts.turns(t.id)
  eq(#rows, 1, "a new thread has one turn row")
  eq(rows[1] and rows[1].n, 0, "it is turn 0")
  eq(rows[1] and rows[1].msg_count, 0, "turn 0 anchors an empty conversation")
  eq(rows[1] and rows[1].head, base, "turn 0's head is the base")
  ok(ref_ok(W, "refs/boggart/" .. t.id .. "/turn-0"), "turn-0 ref")

  -- ---- three turns -------------------------------------------------------------
  assert(T.bind(t.id))
  turn(t.id, "one", function() write(W .. "/n1.txt", "first\n") end)
  turn(t.id, "two", function() write(W .. "/a.txt", "one\ntwo\n"); write(W .. "/n2.txt", "second\n") end)
  -- turn three changes nothing: capture what end_turn's checkpoint returned, so
  -- the reuse is asserted, not inferred from two commits that would hash the
  -- same anyway when made within the same second
  local real_cp, cps = T.checkpoint_turn, {}
  T.checkpoint_turn = function(row) local r, w = real_cp(row); cps[#cps + 1] = r or false; return r, w end
  turn(t.id, "three", nil)
  T.checkpoint_turn = real_cp
  eq(#cps, 1, "turn three took one checkpoint")
  eq(cps[1] and cps[1].reused, true, "a no-op turn reports the checkpoint as reused")

  rows = ts.turns(t.id)
  eq(#rows, 4, "turn rows 0..3")
  for i, r in ipairs(rows) do
    eq(r.n, i - 1, "row " .. i .. " is turn " .. (i - 1))
    ok(ref_ok(W, "refs/boggart/" .. t.id .. "/turn-" .. r.n), "turn-" .. r.n .. " ref exists")
    local sha = git.run(W, { "rev-parse", "refs/boggart/" .. t.id .. "/turn-" .. r.n }):gsub("%s+$", "")
    eq(sha, r.sha, "turn-" .. r.n .. " ref names the row's sha")
  end
  eq(rows[2].msg_count, 2, "turn 1 anchor: 2 messages")
  eq(rows[3].msg_count, 4, "turn 2 anchor: 4 messages")
  eq(rows[4].msg_count, 6, "turn 3 anchor: 6 messages")
  ok(rows[2].sha ~= rows[3].sha, "a turn with changes gets its own checkpoint")
  eq(rows[4].sha, rows[3].sha, "a no-op turn reuses the previous checkpoint")
  -- #5634, as decided (BMUX-140): the no-op turn gets its row AND its turn-3
  -- ref, both naming turn 2's commit; no new commit is made. The ref is what
  -- review.turn and revert fall back to, so every recorded turn has one.
  eq((git.run(W, { "rev-parse", "refs/boggart/" .. t.id .. "/turn-3" }):gsub("%s+$", "")), rows[3].sha,
    "the no-op turn's ref names turn 2's commit")
  eq(ts.get(t.id).meta.turns, 3, "meta.turns follows")

  -- ---- turn diffs are exact ------------------------------------------------------
  local d1, d2, d3 = turn_diff(t, 1), turn_diff(t, 2), turn_diff(t, 3)
  eq(d1.available, true, "turn 1 diff available")
  eq(files_of(d1), "A n1.txt", "turn 1 diff is exactly its file")
  eq(files_of(d2), "A n2.txt,M a.txt", "turn 2 diff is exactly its files")
  eq(d2.added, 2, "turn 2 added two lines")
  eq(#(d3.files or {}), 0, "turn 3 (no-op) diff is empty")

  -- ---- a non-git directory -------------------------------------------------------
  local plain = real .. "/plain"
  assert(sys.mkdir_p(plain))
  local prow = assert(ts.create({ title = "plain", cwd = plain }))
  local cp, why = T.checkpoint_turn(prow)
  eq(cp, nil, "no checkpoint outside git")
  ok(type(why) == "string", "with a reason, not an error")
  eq(#ts.turns(prow.id), 0, "and no row")

  -- ---- refused while the thread's turn runs ---------------------------------------
  assert(T.begin_turn(nil, { thread = t.id }))
  local r, code = T.revert(t.id, 1)
  eq(r, nil, "revert refused during a turn")
  eq(code, "busy", "as busy")
  T.end_turn()                      -- turn 4, a no-op
  eq(#ts.turns(t.id), 5, "the refused revert changed nothing; turn 4 recorded")

  -- ---- refused while a run job's child works in the worktree ----------------------
  -- runjob.start marks the row running and takes no lease; the state alone
  -- must refuse, or reset/clean would run under the child.
  local msgs_before = #bog.active_session().messages
  ts.set(t.id, { state = "running" })
  write(W .. "/agent_wip.txt", "a running agent is writing this\n")
  local ra, ca, wa = T.revert(t.id, 0, { force = true })
  eq(ra, nil, "revert refused while the row is running with no lease")
  eq(ca, "busy", "as busy: " .. tostring(wa))
  eq(read(W .. "/agent_wip.txt"), "a running agent is writing this\n", "the agent's work is untouched")
  eq(read(W .. "/n1.txt"), "first\n", "no file moved")
  eq(#ts.turns(t.id), 5, "no turn row dropped")
  eq(#bog.active_session().messages, msgs_before, "the conversation is not cut")
  eq(ts.get(t.id).state, "running", "the state is left as it was")
  ts.set(t.id, { state = "idle" })
  os.remove(W .. "/agent_wip.txt")

  -- ---- refused while another live process holds the lease ---------------------------
  -- That process keeps the whole conversation in memory and would save the cut
  -- messages back; pid 1 always runs on this host.
  local host = uv.os_gethostname()
  bog.db:run("UPDATE threads SET owner_pid=?, owner_host=?, lease_until=? WHERE id=?",
    { 1, host, (os.time() + 600) * 1000, t.id })
  ok(ts.lease_live(t.id), "the other process's lease is live")
  local rb, cb, wb = T.revert(t.id, 0, { force = true })
  eq(rb, nil, "revert refused while another live process holds the lease")
  eq(cb, "leased", "as leased: " .. tostring(wb))
  ok(tostring(wb):find("pid 1", 1, true) ~= nil, "naming the holder")
  eq(read(W .. "/n1.txt"), "first\n", "no file moved")
  eq(#ts.turns(t.id), 5, "no turn row dropped")
  eq(#bog.active_session().messages, msgs_before, "the conversation is not cut")
  -- once that lease has expired it no longer stands in the way
  bog.db:run("UPDATE threads SET lease_until=? WHERE id=?", { (os.time() - 5) * 1000, t.id })
  eq(ts.lease_other(t.id, uv.os_getpid()), nil, "an expired lease is no obstacle")

  -- ---- a commit, then the unpushed refusal ---------------------------------------
  turn(t.id, "five", function()
    write(W .. "/c.txt", "committed\n")
    sh("git -C " .. q(W) .. " add -A && git -C " .. q(W) .. " commit -q -m c")
  end)
  local head5 = (sh("git -C " .. q(W) .. " rev-parse HEAD"))
  eq(ts.turn(t.id, 5).head, head5, "turn 5 records the new HEAD")
  write(W .. "/scratch.txt", "uncommitted\n")
  local r2, code2, why2, extra = T.revert(t.id, 1)
  eq(r2, nil, "revert over an unpushed commit is refused")
  eq(code2, "unpushed", "as unpushed")
  ok(tostring(why2):find("1 unpushed commit", 1, true) ~= nil, "naming the count: " .. tostring(why2))
  eq(extra and extra.commits and extra.commits[1], head5, "listing the commit")
  ok(read(W .. "/scratch.txt") ~= nil, "nothing moved")

  -- ---- revert to turn 1 -------------------------------------------------------------
  -- an unpushed commit and edits no turn made: each needs its own yes (BMUX-269)
  local _, c_only = T.revert(t.id, 1, { force = true })
  eq(c_only, "tree_changed", "force alone does not cover the edits no turn made")
  local res = assert(T.revert(t.id, 1, { force = true, discard_foreign = true }))
  eq(res.turn, 1, "reverted to turn 1")
  eq(res.exact, true, "the worktree matches turn 1's checkpoint exactly")
  eq(res.messages, 2, "conversation anchor 2")
  eq(res.removed_turns, 4, "turns 2..5 forgotten")
  eq(#res.dropped_commits, 1, "one commit dropped")
  eq(read(W .. "/n1.txt"), "first\n", "turn 1's file is there")
  eq(read(W .. "/a.txt"), "one\n", "a.txt is back to turn 1")
  eq(read(W .. "/n2.txt"), nil, "turn 2's file is gone")
  eq(read(W .. "/c.txt"), nil, "the committed file is gone")
  eq(read(W .. "/scratch.txt"), nil, "uncommitted scratch is gone")
  eq((sh("git -C " .. q(W) .. " rev-parse HEAD")), base, "the branch is back at turn 1's HEAD")
  eq((sh("git -C " .. q(W) .. " status --porcelain")), "?? n1.txt", "n1.txt is untracked again, as at turn 1")
  eq(#bog.active_session().messages, 2, "the live conversation is cut to turn 1")
  local stored = bog.store.sess_load(ts.get(t.id).session_id)
  eq(#stored.messages, 2, "the stored conversation too")
  eq(stored.messages[2].content[1].text, "did one", "ending with turn 1's reply")
  eq(#ts.turns(t.id), 2, "rows 0..1 remain")
  ok(not ref_ok(W, "refs/boggart/" .. t.id .. "/turn-2"), "turn-2 ref dropped")
  ok(not ref_ok(W, "refs/boggart/" .. t.id .. "/turn-5"), "turn-5 ref dropped")
  ok(ref_ok(W, res.safety_ref), "the pre-revert ref keeps the old state")
  local in_safety = sh("git -C " .. q(W) .. " show " .. q(res.safety_sha .. ":scratch.txt"))
  eq(in_safety, "uncommitted", "including uncommitted work")
  eq(ts.get(t.id).meta.turns, 1, "meta.turns is 1")

  -- ---- the next turn is turn 2 ------------------------------------------------------
  turn(t.id, "again", function() write(W .. "/n3.txt", "third\n") end)
  eq(ts.last_turn(t.id).n, 2, "the turn after a revert is 2")
  eq(ts.last_turn(t.id).msg_count, 4, "anchored after the cut conversation")
  eq(files_of(turn_diff(t, 2)), "A n3.txt", "its diff is exact")

  -- ---- a restart: the store reopened, the modules reloaded --------------------------
  T.unbind()
  bog.db:close(); bog.db = nil
  for _, m in ipairs({ "threadops", "threadstore" }) do package.loaded[m] = nil end
  bog.store.open()
  T, ts = require("threadops"), require("threadstore")
  T.set_home(real)
  bog.new_session()               -- another conversation is live now
  local list = assert(T.turns(t.id))
  eq(#list, 3, "turns 0..2 survive the restart")
  eq(list[3].messages, 4, "with their anchors")
  eq(files_of(turn_diff(t, 1)), "A n1.txt", "turn 1 diff after the restart")
  local res0 = assert(T.revert(t.id, 0))
  eq(res0.exact, true, "revert to turn 0 after the restart")
  eq(read(W .. "/n1.txt"), nil, "turn 1's file gone")
  eq(read(W .. "/n3.txt"), nil, "turn 2's file gone")
  eq(#bog.store.sess_load(ts.get(t.id).session_id).messages, 0, "the stored conversation is empty")
  eq(#bog.active_session().messages, 0, "the live (other) conversation is untouched")
  local _, nf = T.revert(t.id, 7)
  eq(nf, "not_found", "an unknown turn is not_found")
  local _, br = T.revert(t.id, -1)
  eq(br, "bad_request", "a negative turn is bad_request")

  -- ---- a finished thread stays done; pre-revert refs are pruned (BMUX-237) -----------
  ts.set(t.id, { state = "done" })
  assert(T.revert(t.id, 0))
  eq(ts.get(t.id).state, "done", "a revert leaves a done thread done")
  ts.set(t.id, { state = "idle" })
  for _ = 1, T.PRE_REVERT_KEEP + 2 do assert(T.revert(t.id, 0)) end
  local refs = sh("git -C " .. q(W) .. " for-each-ref --format='%(refname)' refs/boggart/" .. t.id .. "/")
  local ks = {}
  for k in refs:gmatch("pre%-revert%-(%d+)") do ks[#ks + 1] = tonumber(k) end
  table.sort(ks)
  eq(#ks, T.PRE_REVERT_KEEP, "only the newest pre-revert refs are kept")
  eq(ks[#ks], T.PRE_REVERT_KEEP + 5, "the newest is the last revert's")
  -- a git step failing partway puts the files back (here: restore from a
  -- checkpoint that is gone)
  write(W .. "/keep.txt", "mine\n")
  local t0 = ts.turn(t.id, 0)
  bog.db:run("UPDATE thread_turns SET sha=? WHERE thread_id=? AND n=0", { string.rep("1", 40), t.id })
  -- (discard_foreign: a checkpoint that cannot be read is refused before that)
  local rf, cf, wf = T.revert(t.id, 0, { discard_foreign = true })
  eq(rf, nil, "a revert whose restore fails is refused")
  eq(cf, "internal", "as internal")
  ok(tostring(wf):find("put back", 1, true) ~= nil, "saying the files were put back: " .. tostring(wf))
  eq(read(W .. "/keep.txt"), "mine\n", "the uncommitted file is back")
  bog.db:run("UPDATE thread_turns SET sha=? WHERE thread_id=? AND n=0", { t0.sha, t.id })
  -- removing the thread's refs (DELETE, undo_worktree) takes every hidden ref
  ok(T.drop_refs(W, t.id) >= T.PRE_REVERT_KEEP + 1, "drop_refs removes turn and pre-revert refs")
  eq((sh("git -C " .. q(W) .. " for-each-ref refs/boggart/" .. t.id .. "/")), "", "none left")

  -- ---- resume -------------------------------------------------------------------------
  ts.set(t.id, { state = "archived" })
  local pub, sid = T.resume(t.id)
  ok(pub ~= nil, "resume brings an archived thread back")
  eq(pub and pub.state, "idle", "idle again")
  eq(sid, tostring(ts.get(t.id).session_id), "with its own session")
  eq(uv.cwd(), W, "in its worktree")
  T.unbind()

  -- ---- a serve can outlive its temp folder ----------------------------------------
  local t2 = assert(T.open({ repo = repo, title = "temp folder" }))
  local lost
  local sub = bog.events.on("thread:checkpoint_failed", function(_, d) if d.thread_id == t2.id then lost = d end end)
  local was = {}
  local function temp_is(dir)
    for _, k in ipairs({ "TMPDIR", "TMP", "TEMP" }) do was[k] = was[k] or os.getenv(k) or ""; uv.os_setenv(k, dir) end
  end
  temp_is(real .. "/gone/tmp")
  turn(t2.id, "one", function() write(t2.cwd .. "/x.txt", "1\n") end)
  eq(ts.last_turn(t2.id).n, 1, "a turn is checkpointed though the temp folder is gone")
  eq(sys.stat(real .. "/gone/tmp"), "dir", "the folder is made again")
  eq(lost, nil, "and nothing is reported")
  write(real .. "/file", "")
  temp_is(real .. "/file")
  turn(t2.id, "two", function() write(t2.cwd .. "/x.txt", "2\n") end)
  eq(ts.last_turn(t2.id).n, 1, "with no temp folder to be had the turn gets no checkpoint")
  eq(lost and lost.turn, 2, "the event names the turn")
  ok(lost and tostring(lost.error):find("temp index dir", 1, true), "and the reason: " .. tostring(lost and lost.error))
  for k, v in pairs(was) do if v == "" then uv.os_unsetenv(k) else uv.os_setenv(k, v) end end
  bog.events.off(sub)
  T.unbind()
end, debug.traceback)
uv.chdir(original)
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end

io.write(string.format("turn_checkpoint: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
