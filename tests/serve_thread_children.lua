-- serve_thread_children: sub-agents spawned in a thread's turn are child
-- threads (BMUX-206), and a person can queue or steer follow-ups while a turn
-- runs (BMUX-196). Real HTTP against `boggart serve`, the stand-in Messages
-- API with one script per conversation (routes matched on the first user
-- message), a scratch repo with a bare origin.
--
--   1. a spawn from a thread turn makes child thread rows (parent_thread set),
--      listed by GET /threads/:id/children with their state while they run
--      and after; they stay out of the default thread list
--   2. a child's ask is in the inbox labelled with the child's name and
--      thread; cancelling the parent cancels the running child, and its write
--      never happens
--   3. await has a deadline: a child that never answers does not hold the
--      parent, and it is stopped when the parent's turn ends
--   4. follow-ups: steer is folded into the running turn's next request,
--      queue is held until the turn ends and then runs as the next turn,
--      DELETE drops a queued one, send-now steers one into the running turn
--   5. DELETE, archive and ops on a child are refused 409 while its agent
--      runs, its worktree untouched, and work once it is stopped (BMUX-285)
--   6. a child parked on an ask and stopped on its own (cancelled, or its
--      parent's turn ending) takes the ask out of the inbox (BMUX-286)
--   7. follow-ups queued for a thread go when it is archived or deleted
--      (BMUX-292)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_thread_children")
local ck, eq = F.ck, F.eq

local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function idle(id)
  return F.wait_for(function() local t = thread(id); return t and t.active_turn == json.null and t end, 400)
end
local function children(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/children")
  return s == 200 and b.children or {}, b
end
local function by_name(list, name) for _, c in ipairs(list) do if c.name == name then return c end end end
local function events(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/events/log")
  return s == 200 and b.events or {}
end
local function has_event(id, name)
  for _, e in ipairs(events(id)) do if e.event == name then return e end end
end
local function requests()
  local out = {}
  for line in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do out[#out + 1] = line end
  return out
end
local function history_text(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/history")
  return s == 200 and json.encode(b.items or {}) or ""
end

local function open(title, mode)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = title })
  eq(s, 201, "open " .. title)
  local t = type(b) == "table" and b.thread or {}
  if mode then eq((F.http("POST", "/threads/" .. tostring(t.id) .. "/mode", { mode = mode })), 200, "mode " .. mode) end
  return t
end

F.start_model({ routes = {
  { match = "PARENT-ONE", replies = {
    { tool_use = { id = "toolu_p1", name = "spawn", input = { task = "KID-A say hello", name = "alpha" } } },
    { tool_use = { id = "toolu_p2", name = "spawn", input = { task = "KID-B take your time", name = "bravo" } } },
    { await_spawned = { id = "toolu_p3", timeout_s = 60 } },
    { text = "parent one done" } } },
  { match = "KID-A", replies = { { text = "alpha finished" } } },
  { match = "KID-B", replies = { { wait = 3, text = "bravo finished" } } },

  { match = "PARENT-TWO", replies = {
    { tool_use = { id = "toolu_q1", name = "spawn", input = { task = "KID-C write a file", name = "charlie" } } },
    { await_spawned = { id = "toolu_q2", timeout_s = 120 } },
    { text = "parent two done" } } },
  { match = "KID-C", replies = {
    { tool_use = { id = "toolu_c1", name = "write", input = { path = "charlie.txt", content = "c\n" } } },
    { text = "charlie wrote" } } },

  { match = "PARENT-THREE", replies = {
    { tool_use = { id = "toolu_r1", name = "spawn", input = { task = "KID-D never answers", name = "delta" } } },
    { await_spawned = { id = "toolu_r2", timeout_s = 2 } },
    { text = "parent three gave up on delta" } } },
  { match = "KID-D", replies = { { hang = true } } },

  { match = "PARENT-FIVE", replies = {
    { tool_use = { id = "toolu_v1", name = "spawn", input = { task = "KID-E write and stay", name = "echo", worktree = true } } },
    { await_spawned = { id = "toolu_v2", timeout_s = 300 } },
    { text = "parent five done" } } },
  { match = "KID-E", replies = {
    { tool_use = { id = "toolu_e1", name = "write", input = { path = "echo.txt", content = "e\n" } } },
    { hang = true } } },

  { match = "PARENT-SIX", replies = {
    { tool_use = { id = "toolu_x1", name = "spawn", input = { task = "KID-F write a file", name = "foxtrot" } } },
    { await_spawned = { id = "toolu_x2", timeout_s = 300 } },
    { text = "parent six done" } } },
  { match = "KID-F", replies = {
    { tool_use = { id = "toolu_f1", name = "write", input = { path = "foxtrot.txt", content = "f\n" } } },
    { text = "foxtrot wrote" } } },
  { match = "PARENT-SEVEN", replies = {
    { tool_use = { id = "toolu_y1", name = "spawn", input = { task = "KID-G write a file", name = "golf" } } },
    { wait_file = F.root .. "/golf-asked", text = "parent seven leaves golf behind" } } },
  { match = "KID-G", replies = {
    { tool_use = { id = "toolu_g1", name = "write", input = { path = "golf.txt", content = "g\n" } } },
    { text = "golf wrote" } } },

  { match = "QUEUE-HOLDER", replies = { { hang = true } }, ["repeat"] = true },   -- two threads hold a queue

  { match = "PARENT-STEER", replies = {
    { wait = 3, tool_use = { id = "toolu_s1", name = "list", input = { path = "." } } },
    { text = "steered ok" },
    { wait = 3, tool_use = { id = "toolu_s2", name = "list", input = { path = "." } } },
    { text = "follow one done" } } },
} })

F.finish(xpcall(function()
  if not F.start_serve() then return end

  -- ---- 1: child rows, listed with their state ------------------------------
  local P = open("parent one", "auto")
  eq((F.http("POST", "/threads/" .. P.id .. "/prompt", { text = "PARENT-ONE spawn two" })), 202, "prompt the parent")
  local running = F.wait_for(function()
    local kids = children(P.id)
    local b = by_name(kids, "bravo")
    return b and b.state == "running" and b.live and kids
  end, 200)
  ck(running ~= nil, "bravo is listed as running while it works")
  -- the Fleet roster (BMUX-161): the serve row runs the parent's turn and
  -- bravo is a swarm row under it, its thread the child thread and its
  -- parent_id the parent thread; GET /agents lists the same id
  local bravo = running and by_name(running, "bravo")
  local fs, fl = F.http("GET", "/fleet")
  local serve_row, swarm_row
  for _, r in ipairs(fs == 200 and fl.agents or {}) do
    if r.source == "serve" then serve_row = r end
    if r.source == "swarm" and bravo and r.thread_id == bravo.id then swarm_row = r end
  end
  ck(serve_row and serve_row.state == "running" and serve_row.thread_id == P.id,
    "GET /fleet: the serve row runs the parent's thread [" .. F.oneline(json.encode(fl)) .. "]")
  ck(swarm_row and swarm_row.parent_id == P.id, "GET /fleet: bravo is a swarm row whose parent_id is the parent thread")
  local as, al = F.http("GET", "/agents")
  local same = false
  for _, r in ipairs(as == 200 and al.agents or {}) do if swarm_row and r.fleet_id == swarm_row.id then same = true end end
  ck(same, "GET /agents lists bravo under the same swarm id")
  ck(idle(P.id) ~= nil, "the parent's turn ends")
  local kids, body = children(P.id)
  eq(#kids, 2, "two child threads")
  eq(body.running, 0, "none running after the turn")
  local a, b = by_name(kids, "alpha"), by_name(kids, "bravo")
  ck(a and b, "named alpha and bravo")
  if a and b then
    eq(a.parent_thread, P.id, "alpha's parent_thread is the parent")
    eq(a.state, "done", "alpha is done"); eq(a.outcome, "ok", "alpha succeeded")
    eq(b.state, "done", "bravo is done"); eq(b.outcome, "ok", "bravo succeeded")
    ck(history_text(a.id):find("alpha finished", 1, true), "alpha's own history holds its answer")
    local ta = thread(a.id)
    ck(ta and ta.child and ta.child.name == "alpha", "GET /threads/<child> says whose child it is")
    eq((F.http("POST", "/threads/" .. a.id .. "/prompt", { text = "hi" })), 409, "a child is not prompted directly")
  end
  ck(history_text(P.id):find("alpha finished", 1, true), "the parent's await got alpha's answer")
  ck(has_event(P.id, "thread:child_started"), "thread:child_started on the parent's log")
  ck(has_event(P.id, "thread:child_ended"), "thread:child_ended on the parent's log")
  local s, lst = F.http("GET", "/threads")
  local listed = {}
  for _, t in ipairs(type(lst) == "table" and lst.threads or {}) do listed[t.id] = true end
  ck(listed[P.id] and not (a and listed[a.id]), "the default list shows the parent, not its children")
  s, lst = F.http("GET", "/threads?parent=" .. P.id)
  eq(s == 200 and #(lst.threads or {}), 2, "?parent= lists the children")

  -- ---- 2: a child's ask is labelled; cancelling the parent cancels it -------
  local Q = open("parent two")          -- default mode: a write asks
  eq((F.http("POST", "/threads/" .. Q.id .. "/prompt", { text = "PARENT-TWO spawn a writer" })), 202, "prompt the second parent")
  local ask = F.wait_for(function()
    local s2, b2 = F.http("GET", "/approvals")
    for _, it in ipairs(s2 == 200 and b2.approvals or b2.items or {}) do
      if it.agent == "charlie" then return it end
    end
  end, 200)
  ck(ask ~= nil, "charlie's write is in the inbox under its name")
  local C = by_name(children(Q.id), "charlie")
  ck(C and C.state == "running", "charlie is a running child")
  if ask and C then
    eq(ask.thread_id, Q.id, "the ask belongs to the parent's thread")
    eq(ask.child_thread_id, C.id, "and names the child's thread")
    local s3, b3 = F.http("GET", "/threads/" .. C.id .. "/approvals")
    eq(s3 == 200 and #(b3.approvals or {}), 1, "the child's own approvals list it")
  end
  eq((F.http("POST", "/threads/" .. Q.id .. "/cancel", {})), 202, "cancel the parent")
  ck(idle(Q.id) ~= nil, "the parent's turn ends")
  C = by_name(children(Q.id), "charlie")
  ck(C and C.state ~= "running" and not C.live, "charlie is not running any more")
  eq(C and C.outcome, "cancelled", "charlie was cancelled with its parent")
  eq(sys.stat(Q.cwd .. "/charlie.txt"), nil, "charlie's write never happened")
  local s4, b4 = F.http("GET", "/approvals")
  local left = 0
  for _, it in ipairs(s4 == 200 and (b4.approvals or b4.items) or {}) do if it.agent == "charlie" then left = left + 1 end end
  eq(left, 0, "charlie's ask left the inbox")

  -- ---- 3: await has a deadline; the turn's end stops a stuck child ---------
  local R = open("parent three", "auto")
  eq((F.http("POST", "/threads/" .. R.id .. "/prompt", { text = "PARENT-THREE spawn and wait" })), 202, "prompt the third parent")
  ck(idle(R.id) ~= nil, "the parent's turn ends though delta never answers")
  local hist = history_text(R.id)
  ck(hist:find("DEADLINE", 1, true), "await reported the deadline")
  ck(hist:find("parent three gave up on delta", 1, true), "and the parent went on")
  local D = by_name(children(R.id), "delta")
  ck(D and not D.live, "delta is not running")
  eq(D and D.outcome, "stopped", "delta was stopped when the turn ended")

  -- ---- 5: nothing removes a child's worktree while its agent works in it -----
  local V = open("parent five", "auto")
  eq((F.http("POST", "/threads/" .. V.id .. "/prompt", { text = "PARENT-FIVE spawn one that stays" })), 202, "prompt the fifth parent")
  local E = F.wait_for(function()
    local e = by_name(children(V.id), "echo")
    return e and e.live and e.cwd and sys.stat(e.cwd .. "/echo.txt") and e
  end, 300)
  ck(E, "echo works in a worktree of its own")
  if E then
    local sd, bd = F.http("DELETE", "/threads/" .. E.id .. "?discard=1&force=1")
    eq(sd, 409, "DELETE on a running child is refused")
    eq(type(bd) == "table" and bd.code, "turn_active", "... code turn_active")
    eq((F.http("PATCH", "/threads/" .. E.id, { archived = true })), 409, "archive is refused")
    eq((F.http("POST", "/threads/" .. E.id .. "/commit", { message = "x", confirm = true })), 409, "an op is refused")
    eq((F.http("POST", "/threads/" .. E.id .. "/cleanup", {})), 409, "cleanup is refused")
    ck(sys.stat(E.cwd .. "/.git") ~= nil and sys.stat(E.cwd .. "/echo.txt") ~= nil, "its worktree is untouched")
    local e2 = by_name(children(V.id), "echo")
    ck(e2 and e2.live and e2.state == "running", "and echo is still running")
    eq((F.http("POST", "/threads/" .. E.id .. "/cancel", {})), 202, "cancel echo")
    local gone = F.wait_for(function()
      local st = F.http("DELETE", "/threads/" .. E.id .. "?discard=1&force=1")
      return st == 200
    end, 300)
    ck(gone, "stopped, it can be deleted")
    eq(sys.stat(E.cwd), nil, "and its worktree is gone")
  end
  ck(idle(V.id) ~= nil, "the fifth parent's turn ends")

  -- ---- 6: a stopped child's ask leaves the inbox with it ---------------------
  local function asks_of(name)
    local st, bb = F.http("GET", "/approvals")
    local n = 0
    for _, it in ipairs(st == 200 and (bb.approvals or bb.items) or {}) do if it.agent == name then n = n + 1 end end
    return st == 200 and n or -1
  end
  local X = open("parent six")
  eq((F.http("POST", "/threads/" .. X.id .. "/prompt", { text = "PARENT-SIX spawn a writer" })), 202, "prompt the sixth parent")
  ck(F.wait_for(function() return asks_of("foxtrot") == 1 end, 300), "foxtrot's write is in the inbox")
  local Fx = by_name(children(X.id), "foxtrot")
  eq((F.http("POST", "/threads/" .. tostring(Fx and Fx.id) .. "/cancel", {})), 202, "cancel foxtrot alone")
  eq(asks_of("foxtrot"), 0, "its ask leaves the inbox at once")
  ck(idle(X.id) ~= nil, "the sixth parent's turn goes on and ends")
  eq(sys.stat(X.cwd .. "/foxtrot.txt"), nil, "foxtrot's write never happened")
  local Y = open("parent seven")
  eq((F.http("POST", "/threads/" .. Y.id .. "/prompt", { text = "PARENT-SEVEN spawn and leave" })), 202, "prompt the seventh parent")
  ck(F.wait_for(function() return asks_of("golf") == 1 end, 300), "golf's write is in the inbox")
  F.write(F.root .. "/golf-asked", "")
  ck(idle(Y.id) ~= nil, "the seventh parent's turn ends with golf still parked")
  eq(asks_of("golf"), 0, "golf's ask leaves the inbox with the turn")
  local G = by_name(children(Y.id), "golf")
  eq(G and G.outcome, "stopped", "golf was stopped with the turn")

  -- ---- 7: a queue does not outlive its thread --------------------------------
  for _, how in ipairs({ "archive", "delete" }) do
    local H = open("queue holder " .. how, "auto")
    eq((F.http("POST", "/threads/" .. H.id .. "/prompt", { text = "QUEUE-HOLDER " .. how })), 202, "prompt the queue holder")
    eq((F.http("POST", "/threads/" .. H.id .. "/prompt", { text = "never run", delivery = "queue" })), 202, "queue a follow-up")
    eq((F.http("POST", "/threads/" .. H.id .. "/cancel", {})), 202, "cancel its turn")
    ck(idle(H.id) ~= nil, "the turn is cancelled")
    eq((thread(H.id) or {}).queued, 1, "the follow-up is still queued")
    if how == "archive" then
      eq((F.http("PATCH", "/threads/" .. H.id, { archived = true })), 200, "archive the thread")
      eq((thread(H.id) or {}).queued, 0, "its queue is empty")
      eq((F.http("PATCH", "/threads/" .. H.id, { archived = false })), 200, "unarchive it")
      eq((thread(H.id) or {}).queued, 0, "and stays empty")
    else
      eq((F.http("DELETE", "/threads/" .. H.id .. "?discard=1&force=1")), 200, "delete the thread")
      eq((thread(H.id) or {}).queued, 0, "its queue is empty")
    end
    ck(has_event(H.id, "thread:followup_removed"), "the log says the follow-up was removed")
  end

  -- ---- 4: steer and queue follow-ups --------------------------------------
  local S = open("steering", "auto")
  eq((F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "PARENT-STEER look around" })), 202, "prompt S")
  ck(F.wait_for(function()
    for _, l in ipairs(requests()) do if l:find("PARENT-STEER", 1, true) then return true end end
  end, 200), "S's first request is in flight")
  local s5, b5 = F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "STEER-ME please", delivery = "steer" })
  eq(s5, 202, "steer while the turn runs"); eq(type(b5) == "table" and b5.delivery, "steer", "delivered as steer")
  s5, b5 = F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "FOLLOW-ONE next", delivery = "queue" })
  eq(s5, 202, "queue a follow-up"); eq(type(b5) == "table" and b5.delivery, "queue", "delivered as queue")
  s5, b5 = F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "FOLLOW-TWO dropped", delivery = "queue" })
  local two = type(b5) == "table" and b5.item and b5.item.id
  local s6, b6 = F.http("GET", "/threads/" .. S.id .. "/queue")
  eq(s6 == 200 and #(b6.items or {}), 2, "GET queue lists both")
  eq((F.http("DELETE", "/threads/" .. S.id .. "/queue/" .. tostring(two))), 200, "drop FOLLOW-TWO")
  eq((F.http("DELETE", "/threads/" .. S.id .. "/queue/q_nope")), 404, "dropping an unknown one -> 404")
  eq((F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "x", delivery = "sideways" })), 400, "a bad delivery -> 400")
  eq((F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "x" })), 409, "no delivery while a turn runs -> 409 as before")
  -- turn 2 is FOLLOW-ONE, started by the serve once turn 1 ends
  ck(F.wait_for(function()
    for _, l in ipairs(requests()) do if l:find("FOLLOW-ONE", 1, true) then return true end end
  end, 300), "the queued follow-up ran as the next turn")
  s5, b5 = F.http("POST", "/threads/" .. S.id .. "/prompt", { text = "FOLLOW-THREE now", delivery = "queue" })
  local three = type(b5) == "table" and b5.item and b5.item.id
  eq(s5, 202, "queue during turn 2")
  s5, b5 = F.http("POST", "/threads/" .. S.id .. "/queue/" .. tostring(three) .. "/send-now", {})
  eq(s5, 202, "send-now steers it"); eq(type(b5) == "table" and b5.delivery, "steer", "send-now is a steer")
  ck(F.wait_for(function()
    local t = thread(S.id)
    return t and t.active_turn == json.null and t.queued == 0 and #(t.recent_turns or {}) >= 2 and t
  end, 400), "S is idle with nothing queued after two turns")
  local steer_at, follow_at, three_at, steered_ok
  for i, l in ipairs(requests()) do
    if l:find("STEER-ME", 1, true) and not steer_at then steer_at = i end
    if l:find("FOLLOW-ONE", 1, true) and not follow_at then follow_at = i end
    if l:find("FOLLOW-THREE", 1, true) and not three_at then three_at = i end
    ck(not l:find("FOLLOW-TWO", 1, true), "the dropped follow-up never reached the model")
    if l:find("toolu_s1", 1, true) and l:find("STEER-ME", 1, true) then steered_ok = true end
  end
  ck(steered_ok, "STEER-ME rode the running turn's next request, with its tool result")
  ck(steer_at and follow_at and steer_at < follow_at, "steered before the queued turn started")
  ck(three_at and follow_at and three_at > follow_at, "send-now reached turn 2's next request")
  local h = history_text(S.id)
  ck(h:find("steered ok", 1, true) and h:find("follow one done", 1, true), "both turns answered")
  ck(has_event(S.id, "thread:steered") and has_event(S.id, "thread:followup_sent"), "steer and send are on the log")
end, debug.traceback))
