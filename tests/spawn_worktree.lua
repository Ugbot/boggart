-- spawn_worktree: spawn{worktree = true} gives each edit-capable child of a
-- thread turn its own managed worktree and branch (BMUX-148). Two children
-- write the same path, src/a.txt, at once: each lands on its own branch, the
-- parent's checkout and the source checkout stay untouched, and bash in a
-- child starts in that child's tree (the agent-root slice of BMUX-147).
-- BOGGART_SPAWN_WORKTREE=1 gives an edit-capable child a tree without asking
-- for one, and a read-only child none. A child that changed nothing gives its
-- tree and branch back; one whose commit a hook refuses keeps them, with its
-- edits. A program the parent or a child runs with the lua tool works in the
-- same tree as the agent's own calls. Real HTTP against `boggart serve` and the stand-in
-- Messages API with one script per conversation.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("spawn_worktree")
local ck, eq = F.ck, F.eq

-- what a program writes, reads and lists by relative path
local PROGRAM = [[
tools.call("write", { path = "src/called.txt", content = "%s\n" })
sys.write("src/direct.txt", "%s\n")
local seen = {}
for _, n in ipairs(sys.listdir("src")) do seen[#seen + 1] = tostring(type(n) == "table" and n.name or n) end
table.sort(seen)
return "cwd=" .. sys.cwd() .. " read=" .. tostring(sys.read("src/called.txt")):gsub("%%s+$", "") .. " list=" .. table.concat(seen, ",")
]]

local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function idle(id)
  return F.wait_for(function() local t = thread(id); return t and t.active_turn == json.null and t end, 400)
end
local function children(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/children")
  return s == 200 and b.children or {}
end
local function by_name(list, name) for _, c in ipairs(list) do if c.name == name then return c end end end
local function history_text(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/history")
  return s == 200 and json.encode(b.items or {}) or ""
end

F.start_model({ routes = {
  { match = "PARENT-WT", replies = {
    { tool_use = { id = "toolu_w1", name = "spawn", input = { task = "KID-WA write a", name = "wa", worktree = true } } },
    -- no worktree flag: BOGGART_SPAWN_WORKTREE=1 gives an edit-capable child one
    { tool_use = { id = "toolu_w2", name = "spawn", input = { task = "KID-WB write b", name = "wb" } } },
    { tool_use = { id = "toolu_w3", name = "spawn", input = { task = "KID-READER only look", name = "reader",
      perms = { edit = { ["*"] = "deny" }, write = { ["*"] = "deny" }, bash = { ["*"] = "deny" } } } } },
    { tool_use = { id = "toolu_w4", name = "spawn", input = { task = "KID-IDLE do nothing", name = "idle", worktree = true } } },
    { await_spawned = { id = "toolu_w5", timeout_s = 120 } },
    { text = "parent wt done" } } },
  { match = "PARENT-HOOK", replies = {
    { tool_use = { id = "toolu_h1", name = "spawn", input = { task = "KID-HOOK write", name = "hooked", worktree = true } } },
    { await_spawned = { id = "toolu_h2", timeout_s = 120 } },
    { text = "parent hook done" } } },
  { match = "PARENT-PROG", replies = {
    { tool_use = { id = "toolu_p1", name = "lua", input = { code = PROGRAM:format("parent", "parent") } } },
    { tool_use = { id = "toolu_p2", name = "spawn", input = { task = "KID-PROG run a program", name = "prog", worktree = true } } },
    { await_spawned = { id = "toolu_p3", timeout_s = 120 } },
    { text = "parent prog done" } } },
  { match = "KID-PROG", replies = {
    { tool_use = { id = "toolu_p4", name = "lua", input = { code = PROGRAM:format("child", "child") } } },
    { text = "prog done" } } },
  { match = "KID-HOOK", replies = {
    { tool_use = { id = "toolu_h3", name = "write", input = { path = "blocked.txt", content = "kept\n" } } },
    { text = "hooked done" } } },
  { match = "KID-WA", replies = {
    { tool_use = { id = "toolu_a1", name = "write", input = { path = "src/a.txt", content = "from A\n" } } },
    { tool_use = { id = "toolu_a2", name = "bash", input = { command = "pwd; ls src" } } },
    { text = "A done" } } },
  { match = "KID-WB", replies = {
    { tool_use = { id = "toolu_b1", name = "write", input = { path = "src/a.txt", content = "from B\n" } } },
    { tool_use = { id = "toolu_b2", name = "bash", input = { command = "pwd" } } },
    { text = "B done" } } },
  { match = "KID-READER", replies = { { text = "reader done" } } },
  { match = "KID-IDLE", replies = { { text = "nothing to do" } } },
} })
F.env = F.env .. " BOGGART_SPAWN_WORKTREE=1"

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "fan out" })
  eq(s, 201, "open the parent thread")
  local P = type(b) == "table" and b.thread or {}
  eq((F.http("POST", "/threads/" .. tostring(P.id) .. "/mode", { mode = "auto" })), 200, "auto mode")
  eq((F.http("POST", "/threads/" .. tostring(P.id) .. "/prompt", { text = "PARENT-WT fan out" })), 202, "prompt")
  ck(idle(P.id) ~= nil, "the parent's turn ends")
  eq((F.http("GET", "/approvals")) and #((select(2, F.http("GET", "/approvals")) or {}).approvals or {}), 0,
    "nothing asked: a child writing in its own tree is inside the workspace")

  local kids = children(P.id)
  eq(#kids, 4, "four child threads")
  local A, B, Rd, Id = by_name(kids, "wa"), by_name(kids, "wb"), by_name(kids, "reader"), by_name(kids, "idle")
  ck(A and B and Rd and Id, "wa, wb, reader and idle are listed")
  if not (A and B and Rd and Id) then return end
  eq(A.outcome, "ok", "wa succeeded"); eq(B.outcome, "ok", "wb succeeded")
  ck(A.worktree and A.branch, "wa has its own worktree and branch")
  ck(B.worktree and B.branch, "wb got a worktree by default (edit-capable)")
  ck(not Rd.worktree and Rd.branch == nil, "the read-only child got none")
  ck(A.branch ~= B.branch and A.cwd ~= B.cwd, "distinct branches and trees")
  ck(A.commit and B.commit, "each child's change is committed on its branch")
  ck(A.diff_stat and A.diff_stat:find("1 file", 1, true), "wa's diff stat (" .. tostring(A.diff_stat) .. ")")

  eq(F.git(F.repo, "show " .. F.q(A.branch .. ":src/a.txt")), "from A", "wa's branch holds A's file")
  eq(F.git(F.repo, "show " .. F.q(B.branch .. ":src/a.txt")), "from B", "wb's branch holds B's file")
  eq(sys.stat(P.cwd .. "/src/a.txt"), nil, "the parent's checkout is untouched")
  eq(sys.stat(F.repo .. "/src/a.txt"), nil, "the source checkout is untouched")
  eq(F.git(P.cwd, "status --porcelain"), "", "the parent's tree is clean")
  local wl = F.git(F.repo, "worktree list")
  ck(wl:find(A.branch, 1, true) and wl:find(B.branch, 1, true), "git worktree list shows both child branches")

  -- bash ran in each child's own tree
  local ha, hb = history_text(A.id), history_text(B.id)
  ck(ha:find(A.cwd, 1, true), "pwd in wa printed wa's tree")
  ck(hb:find(B.cwd, 1, true) and not hb:find(A.cwd, 1, true), "pwd in wb printed wb's tree")

  -- the parent's await names the branches
  local hp = history_text(P.id)
  ck(hp:find(A.branch, 1, true) and hp:find(B.branch, 1, true), "the parent's await result names both branches")

  -- a child that changed nothing gives its tree and branch back
  eq(Id.outcome, "ok", "idle succeeded")
  eq(sys.stat(Id.cwd or "/nonexistent-idle"), nil, "idle's worktree is gone")
  ck(not wl:find("boggart/idle", 1, true), "and its branch is not checked out anywhere")
  eq(F.git(F.repo, "branch --list " .. F.q("boggart/idle*")), "", "its branch is deleted")

  -- a program's relative paths are taken from its agent's tree, not from the
  -- folder the serve was started in
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "programs", mode = "auto" })
  eq(s, 201, "open a thread for programs")
  local R = b.thread
  eq((F.http("POST", "/threads/" .. R.id .. "/prompt", { text = "PARENT-PROG go" })), 202, "prompt it")
  ck(idle(R.id) ~= nil, "its turn ends")
  local Kp = by_name(children(R.id), "prog") or {}
  eq(Kp.outcome, "ok", "the child ran its program")
  eq(F.read(R.cwd .. "/src/called.txt"), "parent\n", "the parent's tools.call wrote in the parent's tree")
  eq(F.read(R.cwd .. "/src/direct.txt"), "parent\n", "and so did its sys.write")
  local hr, hk = history_text(R.id), history_text(Kp.id)
  ck(hr:find("read=parent", 1, true) and hr:find("called.txt,direct.txt", 1, true), "it read and listed them there")
  eq(F.git(F.repo, "show " .. F.q(tostring(Kp.branch) .. ":src/called.txt")), "child", "the child's tools.call wrote on the child's branch")
  eq(F.git(F.repo, "show " .. F.q(tostring(Kp.branch) .. ":src/direct.txt")), "child", "and so did its sys.write")
  ck(hk:find("read=child", 1, true) and hk:find("called.txt,direct.txt", 1, true), "it read and listed them there")
  eq(sys.stat(F.repo .. "/src/called.txt"), nil, "nothing reached the source checkout")

  -- a hook refuses the commit of what a child did: nothing of it is lost
  F.write(F.repo .. "/.git/hooks/pre-commit", "#!/bin/sh\necho not on my watch; exit 1\n")
  F.sh("chmod +x " .. F.q(F.repo .. "/.git/hooks/pre-commit"))
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "hooked", mode = "auto" })
  eq(s, 201, "open another thread")
  local Q = b.thread
  eq((F.http("POST", "/threads/" .. Q.id .. "/prompt", { text = "PARENT-HOOK go" })), 202, "prompt it")
  ck(idle(Q.id) ~= nil, "its turn ends")
  local Hk = by_name(children(Q.id), "hooked") or {}
  eq(Hk.outcome, "ok", "the child ended well")
  eq(Hk.commit, nil, "the hook refused the commit")
  eq(Hk.uncommitted, 1, "the child's row says it has an uncommitted file")
  eq(F.read(tostring(Hk.cwd) .. "/blocked.txt"), "kept\n", "which is still in its worktree")
end, debug.traceback))
