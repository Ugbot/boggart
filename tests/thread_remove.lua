-- thread_remove.lua -- safe removal of a managed thread (BMUX-139), against
-- real throwaway repos with a bare origin: threadstore.remove refuses in_use,
-- outside, dirty and unpushed; discard and force go through only after a
-- final checkpoint that still holds the files; the dirty probe never takes
-- index.lock. Skips (77) when git is not on PATH.
local uv = require("uv")
local F = dofile("tests/thread_fixture.lua")("thread_remove")
local ok, eq, sh, q, write, read = F.ok, F.eq, F.sh, F.q, F.write, F.read
local ts = require("threadstore")

F.finish(xpcall(function()
  local repo, G = F.new_repo("r1")
  -- the dirty probe is read-only: with a stale stat cache a plain `git status`
  -- rewrites the index under index.lock, and a `git add` run in the worktree
  -- at that moment fails. dirty_files must leave the index file alone.
  local st0 = assert(uv.fs_stat(repo .. "/.git/index"))
  assert(uv.fs_utime(repo .. "/a.txt", os.time() - 100, os.time() - 100))
  eq(ts.dirty_files(repo), 0, "a touched but unchanged file is not dirty")
  local st1 = assert(uv.fs_stat(repo .. "/.git/index"))
  ok(st1.ino == st0.ino and st1.mtime.sec == st0.mtime.sec and st1.mtime.nsec == st0.mtime.nsec,
    "dirty_files does not rewrite the index (no index.lock taken)")

  -- #5631: an untracked file -> dirty, the directory stays
  local t = assert(ts.create_worktree{ repo = repo, title = "dirty thread" })
  write(t.cwd .. "/untracked.txt", "keep me\n")
  local r, code, why = ts.remove(t.id)
  eq(r, nil, "a dirty worktree is not removed")
  eq(code, "dirty", "... with code dirty (" .. tostring(why) .. ")")
  eq(sys.stat(t.cwd), "dir", "... and the directory is still there")
  eq(read(t.cwd .. "/untracked.txt"), "keep me\n", "... with its untracked file")

  -- ... discard succeeds, the file is recoverable, state removed
  local r2, rep = ts.remove(t.id, { discard = true })
  ok(r2 ~= nil, "discard removes it")
  eq(r2 and r2.state, "removed", "... state removed")
  eq(sys.stat(t.cwd), nil, "... the worktree directory is gone")
  eq(type(rep) == "table" and rep.checkpoint, "refs/boggart/" .. t.id .. "/final", "... the report names the final checkpoint")
  eq(sh(G .. "show refs/boggart/" .. t.id .. "/final:untracked.txt"), "keep me", "the discarded file is recoverable from refs/boggart/<id>/final")
  ok(F.branch_exists(G, t.branch), "the branch is kept by default")
  ok(ts.get(t.id) ~= nil, "the row is kept")
  local again = ts.remove(t.id)
  eq(again and again.state, "removed", "removing a removed thread returns it unchanged")

  -- #5632: a live lease held by another process: pid 1 always exists
  local tl = assert(ts.create_worktree{ repo = repo, title = "leased" })
  assert(ts.lease(tl.id, 1, 60))
  local r3, c3 = ts.remove(tl.id, { discard = true, force = true })
  eq(r3, nil, "a leased thread is not removed, even forced")
  eq(c3, "in_use", "... code in_use")
  eq(sys.stat(tl.cwd), "dir", "... the worktree stays")
  bog.db:run("UPDATE threads SET owner_pid=NULL, owner_host=NULL, lease_until=NULL WHERE id=?", { tl.id })
  ok(ts.remove(tl.id) ~= nil, "once the lease is gone it is removed")

  -- commits no remote has
  local tu = assert(ts.create_worktree{ repo = repo, title = "unpushed" })
  F.commit_in(tu, "u.txt", "u\n", "local only")
  local r4, c4 = ts.remove(tu.id)
  eq(r4, nil, "a thread with unpushed commits is not removed")
  eq(c4, "unpushed", "... code unpushed")
  -- pushed: no longer refused
  sh("git -C " .. q(tu.cwd) .. " push -q origin " .. q(tu.branch))
  local r5 = ts.remove(tu.id, { dry_run = true })
  ok(r5 ~= nil, "once pushed, the dry run would remove it")
  eq(sys.stat(tu.cwd), "dir", "... and a dry run removes nothing")
  local r6, rep6 = ts.remove(tu.id, { delete_branch = true })
  ok(r6 ~= nil and rep6.branch_deleted == true, "removed with delete_branch: the pushed branch is deleted")
  ok(not F.branch_exists(G, tu.branch), "... the branch is gone")

  -- force drops unpushed commits (they stay at the final ref)
  local tf = assert(ts.create_worktree{ repo = repo, title = "forced" })
  F.commit_in(tf, "f.txt", "f\n", "forced commit")
  local head_f = sh("git -C " .. q(tf.cwd) .. " rev-parse HEAD")
  local r7 = ts.remove(tf.id, { force = true })
  ok(r7 ~= nil, "force removes a thread with unpushed commits")
  ok(F.branch_exists(G, tf.branch), "... and keeps its branch without delete_branch")
  eq(sh(G .. "rev-parse refs/boggart/" .. tf.id .. "/final^"), head_f, "... the final checkpoint sits on the branch head")

  -- outside $BOGGART_HOME/worktrees: never deleted here
  local to = assert(ts.create_worktree{ repo = repo, title = "outside", path = F.real .. "/elsewhere" })
  local r8, c8 = ts.remove(to.id, { force = true })
  eq(r8, nil, "a worktree outside BOGGART_HOME/worktrees is not removed")
  eq(c8, "outside", "... code outside")
  eq(sys.stat(F.real .. "/elsewhere"), "dir", "... and the directory is untouched")
  git.worktree_remove(repo, F.real .. "/elsewhere")
end, debug.traceback))
