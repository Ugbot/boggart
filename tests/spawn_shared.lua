-- spawn_shared: a child spawned without a worktree of its own works where its
-- parent works. Its relative paths, bash, programs and children are the
-- parent's thread's tree, not the folder the serve was started in, which can be
-- another branch or another repository. Real HTTP against `boggart serve` and the
-- stand-in Messages API with one script per conversation.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("spawn_shared")
local ck, eq = F.ck, F.eq

local function use(id, name, input) return { tool_use = { id = id, name = name, input = input } } end
local GO, OVER = F.root .. "/go", F.root .. "/over"
F.start_model({ routes = {
  { match = "PARENT-SH", replies = {
    use("toolu_1", "write", { path = "plan.txt", content = "from the parent\n" }),
    use("toolu_2", "spawn", { task = "KID-SH look and write", name = "kid" }),
    { await_spawned = { id = "toolu_3", timeout_s = 120 } }, { text = "parent done" } } },
  { match = "KID-SH", replies = {
    use("toolu_4", "read", { path = "plan.txt" }), use("toolu_5", "write", { path = "kid.txt", content = "kid\n" }),
    use("toolu_6", "bash", { command = "pwd > where.txt" }),
    use("toolu_7", "lua", { code = "sys.write('program.txt', sys.cwd())" }),
    use("toolu_8", "spawn", { task = "GRANDKID-X write", name = "grandkid" }),
    { await_spawned = { id = "toolu_9", timeout_s = 120 } }, { text = "kid done" } } },
  { match = "GRANDKID-X", replies = { use("toolu_10", "write", { path = "grandkid.txt", content = "grandkid\n" }), { text = "grandkid done" } } },
  -- the same one level down: a child with a tree of its own has a helper
  { match = "PARENT-TREE", replies = {
    use("toolu_11", "spawn", { task = "KID-TREE write, then get help", name = "worker", worktree = true }),
    { await_spawned = { id = "toolu_12", timeout_s = 120 } }, { text = "parent done" } } },
  { match = "KID-TREE", replies = {
    use("toolu_13", "write", { path = "plan.txt", content = "from the worker\n" }),
    use("toolu_14", "spawn", { task = "HELPER-X write", name = "helper" }),
    { await_spawned = { id = "toolu_15", timeout_s = 120 } }, { text = "worker done" } } },
  { match = "HELPER-X", replies = {
    use("toolu_16", "read", { path = "plan.txt" }), use("toolu_17", "write", { path = "help.txt", content = "help\n" }),
    use("toolu_18", "bash", { command = "pwd > where.txt" }), { text = "helper done" } } },
  -- another thread takes a turn while the parent waits for its child
  { match = "PARENT-WAITS", replies = {
    use("toolu_21", "spawn", { task = "KID-LATE write late", name = "late" }),
    { await_spawned = { id = "toolu_24", timeout_s = 120 } }, { text = "parent done" } } },
  { match = "KID-LATE", replies = {
    { wait_file = GO, tool_use = { id = "toolu_22", name = "write", input = { path = "late.txt", content = "late\n" } } },
    use("toolu_23", "bash", { command = "pwd > where.txt" }), { text = "late done" } } },
  { match = "BYSTANDER", replies = { { wait_file = OVER, text = "bystander done" } } },
} })

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "shares", mode = "auto" })
  eq(s, 201, "open the parent thread")
  local P = b.thread
  eq((F.http("POST", "/threads/" .. P.id .. "/prompt", { text = "PARENT-SH go" })), 202, "prompt it")
  ck(F.wait_for(function() local c, t = F.http("GET", "/threads/" .. P.id); return c == 200 and t.thread.active_turn == json.null end, 400), "its turn ends")
  local _, k = F.http("GET", "/threads/" .. P.id .. "/children")
  local kid = (k.children or {})[1] or {}
  eq(kid.outcome, "ok", "the child ended well"); eq(kid.branch, nil, "with no branch of its own")
  local _, h = F.http("GET", "/threads/" .. tostring(kid.id) .. "/history")
  ck(json.encode(h):find("from the parent", 1, true), "the child reads what its parent wrote")
  for _, f in ipairs({ "kid.txt", "where.txt", "program.txt", "grandkid.txt" }) do
    ck(F.read(P.cwd .. "/" .. f), f .. " is in the parent's tree")
    eq(F.read(F.repo .. "/" .. f), nil, f .. " is not in the source checkout")
  end

  s, b = F.http("POST", "/threads", { repo = F.repo, title = "a worker with a helper", mode = "auto" })
  eq(s, 201, "open another thread")
  local Q = b.thread
  eq((F.http("POST", "/threads/" .. Q.id .. "/prompt", { text = "PARENT-TREE go" })), 202, "prompt it")
  ck(F.wait_for(function() local c, t = F.http("GET", "/threads/" .. Q.id); return c == 200 and t.thread.active_turn == json.null end, 400), "its turn ends")
  _, k = F.http("GET", "/threads/" .. Q.id .. "/children")
  local W = (k.children or {})[1] or {}
  eq(W.outcome, "ok", "the worker ended well")
  for _, f in ipairs({ "help.txt", "where.txt" }) do
    ck(F.git(F.repo, "show " .. F.q(tostring(W.branch) .. ":" .. f)):find("%S") and F.git(F.repo, "ls-tree " .. F.q(tostring(W.branch)) .. " " .. f) ~= "", "the helper's " .. f .. " is on the worker's branch")
    eq(F.read(Q.cwd .. "/" .. f), nil, "not in the parent's tree"); eq(F.read(F.repo .. "/" .. f), nil, "nor in the source checkout")
  end

  local function idle(id)
    return F.wait_for(function() local c, v = F.http("GET", "/threads/" .. id); return c == 200 and v.thread.active_turn == json.null end, 400)
  end
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "one that waits", mode = "auto" }); eq(s, 201, "open a third thread")
  local L = b.thread
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "a bystander", mode = "auto" }); eq(s, 201, "and one that has nothing to do with it")
  local Y = b.thread
  local function late() local _, v = F.http("GET", "/threads/" .. L.id .. "/children"); return (v.children or {})[1] or {} end
  eq((F.http("POST", "/threads/" .. L.id .. "/prompt", { text = "PARENT-WAITS go" })), 202, "prompt the one that waits")
  ck(F.wait_for(function() return late().id end, 400), "its child is there")
  eq((F.http("POST", "/threads/" .. Y.id .. "/prompt", { text = "BYSTANDER go" })), 202, "prompt the other")
  ck(F.wait_for(function() local c, v = F.http("GET", "/threads/" .. Y.id); return c == 200 and v.thread.active_turn ~= json.null end, 400), "which is at work now")
  F.write(GO, "")
  F.wait_for(function() return late().state ~= "running" end, 200)
  eq(late().outcome, "ok", "the child ends well")
  F.write(OVER, ""); idle(Y.id)
  for _, f in ipairs({ "late.txt", "where.txt" }) do
    ck(F.read(L.cwd .. "/" .. f), f .. " is in its parent's tree")
    eq(F.read(Y.cwd .. "/" .. f), nil, f .. " is not in the bystander's")
  end
end, debug.traceback))
