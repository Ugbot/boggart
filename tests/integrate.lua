-- tests/integrate.lua -- the integrate step (BSWARM-22, lua/integrate.lua):
-- thread branches merged onto a base in a scratch worktree, against a
-- throwaway repo with a bare origin (tests/thread_fixture.lua).
--
--   #5746 branches a, b integrate; c conflicts on f1 and is reported with
--         conflicts = {f1} while a and b still integrate
--   #5747 a plan leaves the repo's status and main's sha unchanged; apply
--         without approve returns the plan only
--   #5748 base checked out with uncommitted changes -> refused, naming the
--         worktree; clean -> fast-forwarded and the files match; the scratch
--         worktree is removed every time
--   plus: base not checked out -> update-ref with the old sha guard; a missing
--         branch is reported; perm deny on the git commands refuses; ask
--         without confirmed is confirm_required; keep + cleanup; bad input
local F = dofile("tests/thread_fixture.lua")("integrate")
local I = require("integrate")
local q, sh = F.q, F.sh

local function body()
  local repo, G = F.new_repo("r1")
  local GC = G .. "-c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  F.write(repo .. "/f1", "base\n"); sh(G .. "add -A"); sh(GC .. "commit -q -m f1")
  local function branch(name, file, text)
    sh(G .. "checkout -q -b " .. name .. " main")
    F.write(repo .. "/" .. file, text)
    sh(G .. "add -A"); sh(GC .. "commit -q -m " .. q(name))
    sh(G .. "checkout -q main")
  end
  branch("a", "fa", "a\n")
  branch("b", "fb", "b\n")
  branch("c", "f1", "c changes f1\n")
  -- main changes f1 too, so c conflicts with it
  F.write(repo .. "/f1", "main changes f1\n"); sh(G .. "add -A"); sh(GC .. "commit -q -m main-f1")
  local main0 = sh(G .. "rev-parse main")
  -- the registered worktrees, by path only (HEAD moves with an apply)
  local function wtpaths()
    local out = {}
    for p in (sh(G .. "worktree list --porcelain") .. "\n"):gmatch("worktree ([^\n]+)\n") do out[#out + 1] = p end
    return table.concat(out, ",")
  end
  local wtlist0 = wtpaths()
  local status0 = sh(G .. "status --porcelain")

  -- ---- #5746 + #5747: plan ----
  local r, code, why = I.plan{ repo = repo, base = "main", branches = { "a", "b", "c" } }
  F.ok(r ~= nil, "plan runs: " .. tostring(why))
  r = r or { branches = {} }
  local by = {}
  for _, e in ipairs(r.branches) do by[e.name] = e end
  F.eq(by.a and by.a.state, "merged", "a merges")
  F.eq(by.b and by.b.state, "merged", "b merges")
  F.eq(by.c and by.c.state, "conflict", "c conflicts")
  F.eq(by.c and #by.c.conflicts, 1, "c has one conflicting path")
  F.eq(by.c and by.c.conflicts[1], "f1", "conflicts = {f1}")
  F.eq(r.merged, 2, "two merged")
  F.eq(r.clean, false, "not clean")
  F.eq(r.worktree, nil, "the scratch worktree is gone after the plan")
  F.eq(sh(G .. "rev-parse main"), main0, "main's sha unchanged by the plan")
  F.eq(sh(G .. "status --porcelain"), status0, "the repo's status unchanged by the plan")
  F.eq(wtpaths(), wtlist0, "no worktree left registered")
  -- the result has a and b's files
  F.ok(r.result_sha and r.result_sha ~= main0, "a result commit past main")
  F.eq(select(2, sh(G .. "cat-file -e " .. tostring(r.result_sha) .. ":fa")), 0, "the result has fa")
  F.eq(select(2, sh(G .. "cat-file -e " .. tostring(r.result_sha) .. ":fb")), 0, "the result has fb")

  -- apply without approve: the plan only
  r = I.apply{ repo = repo, base = "main", branches = { "a", "b" } }
  F.eq(r and r.applied, false, "apply without approve does not apply")
  F.eq(r and r.clean, true, "and reports a clean plan")
  F.eq(sh(G .. "rev-parse main"), main0, "main unchanged by apply without approve")

  -- apply with conflicts is refused
  local r2, c2, w2, partial = I.apply{ repo = repo, base = "main", branches = { "a", "c" }, approve = true, confirmed = true }
  F.eq(r2, nil, "apply with a conflicting branch is refused")
  F.eq(c2, "conflict", "code conflict")
  F.ok(tostring(w2):find("c (conflict)", 1, true), "it names c: " .. tostring(w2))
  F.ok(partial and partial.worktree == nil, "the scratch worktree is gone after a refusal")
  F.eq(sh(G .. "rev-parse main"), main0, "main unchanged after the refusal")

  -- ---- #5748: base checked out (the repo itself is on main) ----
  F.write(repo .. "/a.txt", "dirty\n")
  r2, c2, w2 = I.apply{ repo = repo, base = "main", branches = { "a", "b" }, approve = true, confirmed = true }
  F.eq(c2, "conflict", "a dirty checked-out base is refused")
  F.ok(tostring(w2):find(repo, 1, true) or tostring(w2):find(F.real, 1, true), "the refusal names the worktree: " .. tostring(w2))
  F.eq(sh(G .. "rev-parse main"), main0, "main unchanged")
  F.eq(F.read(repo .. "/a.txt"), "dirty\n", "the user's edit is untouched")
  sh(G .. "checkout -q -- a.txt")
  r = I.apply{ repo = repo, base = "main", branches = { "a", "b" }, approve = true, confirmed = true }
  F.ok(r and type(r.applied) == "table", "clean checked-out base: applied")
  F.eq(r and r.applied and r.applied.how, "ff", "by fast-forward")
  F.eq(sh(G .. "rev-parse main"), r and r.result_sha, "main is the result")
  F.eq(F.read(repo .. "/fa"), "a\n", "the checkout has a's file")
  F.eq(F.read(repo .. "/fb"), "b\n", "the checkout has b's file")
  F.eq(sh(G .. "status --porcelain"), "", "the checkout is clean after the ff")
  F.eq(r and r.worktree, nil, "the scratch worktree is removed")
  F.eq(wtpaths(), wtlist0, "no scratch worktree registered")

  -- already integrated: up_to_date, nothing to apply
  r = I.apply{ repo = repo, base = "main", branches = { "a" }, approve = true, confirmed = true }
  F.eq(r and r.branches[1].state, "up_to_date", "a is already in main")
  F.eq(r and r.applied, false, "nothing applied")

  -- ---- base not checked out: update-ref with the old sha ----
  sh(G .. "branch -q release main~1")
  branch("d", "fd", "d\n")
  local rel0 = sh(G .. "rev-parse release")
  r = I.apply{ repo = repo, base = "release", branches = { "d" }, approve = true, confirmed = true }
  F.eq(r and r.applied and r.applied.how, "update-ref", "a base checked out nowhere moves by update-ref")
  F.eq(r and r.applied and r.applied.from, rel0, "from the old sha")
  F.eq(sh(G .. "rev-parse release"), r and r.result_sha, "release is the result")
  F.eq(sh(G .. "rev-parse --abbrev-ref HEAD"), "main", "the user's checkout stays on main")

  -- missing branch
  r = I.plan{ repo = repo, base = "main", branches = { "nope" } }
  F.eq(r and r.branches[1].state, "missing", "a missing branch is reported")
  F.eq(r and r.clean, false, "and the plan is not clean")

  -- keep + cleanup
  r = I.plan{ repo = repo, base = "main", branches = { "b" }, keep = true }
  local kept = r and r.worktree
  F.ok(kept and sys.stat(kept) == "dir", "keep leaves the scratch worktree")
  F.ok(kept and kept:find("/worktrees/integrate/", 1, true), "under $BOGGART_HOME/worktrees/integrate")
  F.ok(I.cleanup(kept), "cleanup removes it")
  F.eq(kept and sys.stat(kept), nil, "it is gone")
  F.eq(wtpaths(), wtlist0, "and unregistered")
  local okc, cc = I.cleanup(repo)
  F.eq(okc, nil, "cleanup refuses a path outside the integrate root"); F.eq(cc, "forbidden", "forbidden")

  -- perm: a deny on the git commands refuses; ask needs confirmed
  local perm = require("perm")
  local saved_rules = perm.rules
  perm.rules = { bash = { ["git update-ref*"] = "deny" } }
  local rd, cd = I.apply{ repo = repo, base = "release", branches = { "b" }, approve = true, confirmed = true }
  F.eq(rd, nil, "a deny rule refuses the apply"); F.eq(cd, "forbidden", "forbidden")
  perm.rules = { bash = { ["git update-ref*"] = "ask" } }
  rd, cd = I.apply{ repo = repo, base = "release", branches = { "b" }, approve = true }
  F.eq(cd, "confirm_required", "ask without confirmed is confirm_required")
  perm.rules = saved_rules

  -- bad input
  local _, cb = I.plan{ repo = repo, base = "main", branches = {} }
  F.eq(cb, "bad_request", "no branches is bad_request")
  _, cb = I.plan{ repo = repo, base = "main", branches = { "-x" } }
  F.eq(cb, "bad_request", "an option-like branch is bad_request")
  _, cb = I.plan{ repo = repo, base = "main", branches = { "main" } }
  F.eq(cb, "bad_request", "the base among the branches is bad_request")
  _, cb = I.plan{ repo = repo, base = "main", branches = { "a" }, strategy = "octopus" }
  F.eq(cb, "bad_request", "an unknown strategy is bad_request")
end

F.finish(xpcall(body, debug.traceback))
