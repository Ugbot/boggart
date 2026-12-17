-- thread_landed.lua -- after a thread lands (BMUX-151), against real
-- throwaway repos with a bare origin and a fake gh:
--   landed   merged, cherry-picked and PR-merged (squash) branches are
--            landed; an unmerged one or one with no commits is not
--   cleanup  removes worktree, branch and per-turn refs, keeps
--            refs/boggart/archive/<id>, state landed; refused when not landed
--   gc       never touches an unlanded thread; --dry-run changes nothing;
--            older-than 0 leaves no prunable worktree; old clean job
--            worktrees go, dirty ones stay; orphans are reported and deleted
--            only on request; disk use before/after is reported
-- Skips (77) when git is not on PATH.
local uv = require("uv")
local F = dofile("tests/thread_fixture.lua")("thread_landed")
local ok, eq, sh, q, write = F.ok, F.eq, F.sh, F.q, F.write
local ts = require("threadstore")
local life = require("threadlife")

local function refs_of(G, id)
  return sh(G .. "for-each-ref --format='%(refname)' refs/boggart/" .. id .. "/")
end

F.finish(xpcall(function()
  local lrepo, LG = F.new_repo("r2")
  local function push_main() return sh(LG .. "push -q origin main") end

  -- A: merged (fast-forward into main, pushed)
  local A = assert(ts.create_worktree{ repo = lrepo, title = "merged one" })
  F.commit_in(A, "a1.txt", "a1\n", "A work")
  assert(git.checkpoint(A.cwd, "refs/boggart/" .. A.id .. "/turn-1"))
  sh("git -C " .. q(A.cwd) .. " push -q origin " .. q(A.branch))
  sh(LG .. "merge -q --ff-only " .. q(A.branch)); push_main()
  -- B: cherry-picked onto main (a rebase landed it under new shas)
  local B = assert(ts.create_worktree{ repo = lrepo, title = "picked one", base = "main" })
  F.commit_in(B, "b1.txt", "b1\n", "B work")
  local b_head = sh("git -C " .. q(B.cwd) .. " rev-parse HEAD")
  write(lrepo .. "/other.txt", "other\n"); sh(LG .. "add other.txt"); sh(LG .. "commit -q -m other")
  sh(LG .. "cherry-pick " .. b_head); push_main()
  -- C: squash-merged: only gh can tell
  local C = assert(ts.create_worktree{ repo = lrepo, title = "squashed one", base = "main" })
  F.commit_in(C, "c1.txt", "c1\n", "C one"); F.commit_in(C, "c2.txt", "c2\n", "C two")
  sh("git -C " .. q(C.cwd) .. " push -q origin " .. q(C.branch))
  sh(LG .. "merge -q --squash " .. q(C.branch)); sh(LG .. "commit -q -m 'C squashed'"); push_main()
  local fakegh = F.real .. "/gh"
  write(fakegh, "#!/bin/sh\necho '{\"state\":\"MERGED\",\"mergedAt\":\"2026-12-16T00:00:00Z\",\"url\":\"https://example.invalid/o/r/pull/7\"}'\n")
  sh("chmod +x " .. q(fakegh))
  uv.os_setenv("BOGGART_GH", fakegh)
  require("threadops").link_pr(C.id, { number = 7, url = "https://example.invalid/o/r/pull/7", state = "open",
    head = C.branch, base = "main", at = os.time() })
  -- D: unmerged, with commits; E: a job's empty, clean worktree; F: a job's dirty worktree
  local D = assert(ts.create_worktree{ repo = lrepo, title = "unmerged", base = "main" })
  F.commit_in(D, "d1.txt", "d1\n", "D work")
  local E = assert(ts.create_worktree{ repo = lrepo, title = "job empty", base = "main" })
  ts.set(E.id, { state = "done", meta = { runjob = { task_id = "te-1", started = os.time() } } })
  local Fj = assert(ts.create_worktree{ repo = lrepo, title = "job dirty", base = "main" })
  write(Fj.cwd .. "/wip.txt", "wip\n")
  ts.set(Fj.id, { state = "done", meta = { runjob = { task_id = "te-2", started = os.time() } } })
  -- an orphan: a directory under worktrees/ that no thread claims
  local orphan = ts.worktrees_root() .. "/stale-00000000/t_orphan"
  assert(sys.mkdir_p(orphan)); write(orphan .. "/junk.bin", string.rep("x", 64 * 1024))

  local la = life.landed(ts.get(A.id)); eq(la.landed and la.how, "merged", "A (fast-forward merged) is landed: merged")
  local lb = life.landed(ts.get(B.id)); eq(lb.landed and lb.how, "picked", "B (cherry-picked) is landed: picked")
  local lc = life.landed(ts.get(C.id)); eq(lc.landed and lc.how, "pr", "C (squash-merged, PR MERGED per gh) is landed: pr")
  local lc2 = life.landed(ts.get(C.id), { gh = false }); eq(lc2.landed, false, "... and without gh a squash merge is not detected")
  local ld = life.landed(ts.get(D.id)); eq(ld.landed, false, "D (unmerged) is not landed")
  local le = life.landed(ts.get(E.id)); eq(le.landed, false, "E (no commits past base) is not landed")

  -- a dry run changes nothing
  local function snapshot()
    return table.concat({ sh(LG .. "worktree list --porcelain"), sh(LG .. "for-each-ref"),
      (function() local s = {} for _, rr in ipairs(ts.list()) do s[#s + 1] = rr.id .. rr.state end return table.concat(s, ",") end)(),
      tostring(sys.stat(orphan)) }, "\n")
  end
  local before = snapshot()
  local dry = life.gc({ older_than_days = 0, dry_run = true })
  eq(snapshot(), before, "gc --dry-run changes nothing")
  eq(#dry.cleaned, 3, "... and reports the three landed threads it would clean")
  eq(#dry.removed, 1, "... and the one old clean job worktree")

  -- one landed thread through cleanup directly
  local ca, crep = life.cleanup(A.id)
  ok(ca ~= nil, "cleanup of A succeeds")
  eq(ca and ca.state, "landed", "A's state is landed")
  eq(sys.stat(A.cwd), nil, "A's worktree is gone")
  ok(not F.branch_exists(LG, A.branch), "A's branch is gone")
  eq(refs_of(LG, A.id), "", "A's per-turn refs are gone")
  ok(select(2, sh(LG .. "rev-parse --verify --quiet refs/boggart/archive/" .. A.id)) == 0, "A's archive ref exists")
  eq(ts.get(A.id).meta.landed.how, "merged", "the row records how it landed")
  ok(type(crep) == "table" and crep.branch_deleted, "the report says the branch went")
  local nd, ncode = life.cleanup(D.id)
  eq(nd, nil, "cleanup of an unmerged thread is refused")
  eq(ncode, "not_landed", "... code not_landed")

  -- a thread the serve is driving (busy) is kept even when landed
  local rep_busy = life.gc({ older_than_days = 0, dry_run = true, busy = function(id) return id == B.id end })
  local busy_kept = false
  for _, k in ipairs(rep_busy.kept) do if k.id == B.id then busy_kept = true end end
  ok(busy_kept, "a busy landed thread is kept by gc")
  local rep_gc = life.gc({ older_than_days = 0 })
  local cleaned = {}
  for _, c in ipairs(rep_gc.cleaned) do cleaned[c.id] = c.how end
  eq(cleaned[B.id], "picked", "gc cleans B")
  eq(cleaned[C.id], "pr", "gc cleans C")
  eq(sys.stat(D.cwd), "dir", "gc never cleans the unmerged D")
  ok(F.branch_exists(LG, D.branch), "... nor deletes its branch")
  eq(sys.stat(E.cwd), nil, "gc removes the old clean job worktree E")
  ok(not F.branch_exists(LG, E.branch), "... and its empty branch")
  eq(sys.stat(Fj.cwd), "dir", "gc keeps the dirty job worktree F")
  local kept = {}
  for _, k in ipairs(rep_gc.kept) do kept[k.id] = k.why end
  ok(tostring(kept[Fj.id]):find("dirty") ~= nil, "... and says why: " .. tostring(kept[Fj.id]))
  ok(kept[D.id] ~= nil, "D is listed as kept")
  eq(sh(LG .. "worktree prune --dry-run -v"), "", "after gc --older-than 0 nothing is prunable")
  local orphan_seen = false
  for _, o in ipairs(rep_gc.orphans) do if o.path == orphan then orphan_seen = true end end
  ok(orphan_seen, "the orphan directory is reported")
  eq(sys.stat(orphan), "dir", "... and not deleted without orphans=true")
  ok(type(rep_gc.disk_before_kb) == "number" and type(rep_gc.disk_after_kb) == "number",
    "gc reports disk use before and after")
  ok(rep_gc.disk_after_kb < rep_gc.disk_before_kb, string.format("disk use fell: %s KiB -> %s KiB",
    tostring(rep_gc.disk_before_kb), tostring(rep_gc.disk_after_kb)))
  io.write(string.format("thread_landed: worktrees disk %d KiB before gc, %d KiB after\n",
    rep_gc.disk_before_kb, rep_gc.disk_after_kb))
  local rep_o = life.gc({ older_than_days = 0, orphans = true })
  eq(sys.stat(orphan), nil, "orphans=true deletes the unclaimed directory")
  eq(#rep_o.orphans_removed, 1, "... and reports it")
  eq(sys.stat(D.cwd), "dir", "... and still leaves D alone")
  uv.os_unsetenv("BOGGART_GH")

end, debug.traceback))
