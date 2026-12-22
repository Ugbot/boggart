-- thread_reuse_worktree.lua -- thread open options over real HTTP (BMUX-208):
--
--   #6239 POST /threads {base: "dev"} branches from dev, on a branch named
--         with the default prefix (boggart/) and a slug of the title
--   #6240 POST /threads {reuse_worktree_of: <id>} opens a new thread in that
--         thread's worktree and branch, and is refused (409) while a turn
--         runs there; the new thread is unmanaged, so removing it leaves the
--         worktree to its owner; `boggart thread new --in <id>` does the same
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
local F = dofile("tests/serve_fixture.lua")("thread_reuse_worktree")
local ck, eq, q = F.ck, F.eq, F.q

F.finish(xpcall(function()
  -- the first turn is slow, so a reuse can be asked for while it runs
  F.start_model({ { wait = 4, text = "working slowly" }, { text = "second" } })
  -- a dev branch one commit past main
  F.sh(F.G .. "checkout -q -b dev")
  F.write(F.repo .. "/dev.txt", "dev\n")
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m dev-work")
  local dev = F.git(F.repo, "rev-parse dev")
  F.sh(F.G .. "checkout -q main")
  if not F.start_serve() then return end

  -- ---- #6239: base and branch prefix ----
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "From Dev", base = "dev" })
  eq(s, 201, "#6239 open from dev [" .. F.oneline(b) .. "]")
  local D = type(b) == "table" and b.thread or {}
  eq(D.base, "dev", "#6239 the base is dev")
  eq(D.base_sha, dev, "#6239 the thread starts at dev's head")
  ck(type(D.branch) == "string" and D.branch:find("^boggart/from%-dev"), "#6239 branch boggart/<slug> [" .. tostring(D.branch) .. "]")
  ck(D.cwd and F.read(D.cwd .. "/dev.txt") == "dev\n", "#6239 the worktree has dev's file")

  -- ---- #6240: a new thread in that worktree ----
  s, b = F.http("POST", "/threads", { reuse_worktree_of = "t_nosuchthread" })
  eq(s, 404, "#6240 an unknown thread -> 404")
  s, b = F.http("POST", "/threads", { reuse_worktree_of = D.id, base = "main" })
  eq(s, 400, "#6240 base with reuse -> 400 (the branch is the other thread's)")

  s, b = F.http("POST", "/threads/" .. D.id .. "/prompt", { text = "work on dev" })
  ck(s == 202 or s == 200, "a turn starts in the source thread (" .. tostring(s) .. ")")
  F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. D.id)
    return s2 == 200 and b2.thread.active_turn ~= nil and b2.thread.active_turn ~= require("json").null
  end, 50)
  s, b = F.http("POST", "/threads", { reuse_worktree_of = D.id, title = "review" })
  eq(s, 409, "#6240 refused while the source thread runs a turn [" .. F.oneline(b) .. "]")
  eq(type(b) == "table" and b.code, "turn_active", "#6240 the code says why")

  F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. D.id)
    return s2 == 200 and b2.thread.active_turn == require("json").null
  end, 200)
  s, b = F.http("POST", "/threads", { reuse_worktree_of = D.id, title = "review" })
  eq(s, 201, "#6240 opened once the turn is over [" .. F.oneline(b) .. "]")
  local R = type(b) == "table" and b.thread or {}
  ck(R.id and R.id ~= D.id, "#6240 a new thread")
  eq(R.cwd, D.cwd, "#6240 in the source thread's worktree")
  eq(R.branch, D.branch, "#6240 on its branch")
  eq(R.base_sha, D.base_sha, "#6240 against its base")
  eq(R.worktree_of, D.id, "#6240 it names the thread whose worktree it uses")
  eq(R.managed, false, "#6240 it does not own the worktree")
  eq(R.title, "review", "the title given")

  -- a turn in the new thread runs in that worktree
  s = F.http("POST", "/threads/" .. R.id .. "/prompt", { text = "review it" })
  ck(s == 202 or s == 200, "a turn in the reusing thread")
  F.wait_for(function()
    local s2, b2 = F.http("GET", "/threads/" .. R.id)
    return s2 == 200 and (b2.thread.turns or 0) >= 1 and b2.thread.active_turn == require("json").null
  end, 200)

  -- the CLI: `thread new --in <id>`
  local o, code = F.cli("new --in " .. D.id .. " --title cli-reuse --json")
  eq(code, 0, "thread new --in exits 0 [" .. F.oneline(o) .. "]")
  local okj, cj = pcall(require("json").decode, o)
  ck(okj and type(cj) == "table" and cj.thread and cj.thread.cwd == D.cwd and cj.thread.worktree_of == D.id,
    "thread new --in opens in the source worktree [" .. F.oneline(o) .. "]")
  local _, ucode = F.cli("new --in " .. D.id .. " --base main")
  eq(ucode, 2, "--in with --base is a usage error")

  -- removing the reusing thread leaves the worktree and the source thread alone
  s, b = F.http("DELETE", "/threads/" .. R.id)
  ck(s == 200 or s == 202, "remove the reusing thread (" .. tostring(s) .. " " .. F.oneline(b) .. ")")
  ck(sys.stat(D.cwd) == "dir", "#6240 the worktree is still there")
  local s3, b3 = F.http("GET", "/threads/" .. D.id)
  ck(s3 == 200 and b3.thread.state ~= "removed", "the source thread is untouched")
  ck(F.git(F.repo, "branch --list " .. q(D.branch)):find(D.branch, 1, true), "its branch is kept")
end, debug.traceback))
