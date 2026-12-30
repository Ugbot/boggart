-- swarm.lua -- offline test of the swarm actor layer: async transport +
-- scheduler concurrency, spawn/await, pub/sub + inbox, the SQLite journal, and
-- resume/redeliver. No network: the async HTTP is stubbed, and (for the
-- orchestration parts) the LLM turn (api.run_on) is stubbed so we exercise the
-- scheduler/bus/journal rather than the model.
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- throwaway store
bog.userdir = os.tmpname() .. "_boggart_swarm_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)

-- load the swarm actor layer (eval mode doesn't run swarm dispatch)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()

-- make auth headers resolve offline
local real_getenv = os.getenv
-- Credentials live in C now (src/lauth.c), so stubbing Lua's os.getenv no
-- longer satisfies them -- which is the point of moving them there. Set one
-- through the real mechanism; HOME is a temp dir, so this is isolated.
auth.set("api_key", "test-key")

-- ---- stub async HTTP -------------------------------------------------------
local canned = {}     -- queue of SSE bodies for http.begin
local take_order = {} -- records the tag of each take(), to prove interleaving
local begincount = 0

local function sse(text)
  local ev = {}
  local function d(o) ev[#ev + 1] = "data: " .. json.encode(o) .. "\n" end
  d{ type = "message_start", message = {} }
  d{ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } }
  for i = 1, #text, 7 do d{ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = text:sub(i, i + 6) } } end
  d{ type = "content_block_stop", index = 0 }
  d{ type = "message_delta", delta = { stop_reason = "end_turn" } }
  d{ type = "message_stop" }
  return table.concat(ev) .. "\n"
end

http = {
  request = http.request, -- keep the real blocking one available
  pump = function() end,  -- no-op (no real transfers; avoids the 50ms wait)
  begin = function(opts)
    begincount = begincount + 1
    local tag = "req" .. begincount
    local req = { data = table.remove(canned, 1) or sse("(empty)"), pos = 0, tag = tag }
    function req:take()
      if self.pos >= #self.data then return "" end
      local chunk = self.data:sub(self.pos + 1, self.pos + 15)
      self.pos = self.pos + 15
      take_order[#take_order + 1] = self.tag
      return chunk
    end
    function req:status()
      if self.pos >= #self.data then return "done", 200 end
      return "running"
    end
    function req:close() end
    return req
  end,
}

-- ===== Part A: async transport + scheduler concurrency ======================
do
  canned = { sse("alpha done"), sse("beta done") }
  take_order = {}
  local A, B
  bog.sched.add(101, coroutine.create(function()
    A = bog.api.msg_text((bog.api.stream_async({ model = "m", messages = {}, stream = true }, function() end)))
  end))
  bog.sched.add(102, coroutine.create(function()
    B = bog.api.msg_text((bog.api.stream_async({ model = "m", messages = {}, stream = true }, function() end)))
  end))
  bog.sched.run()
  eq(A, "alpha done", "async stream A decoded")
  eq(B, "beta done", "async stream B decoded")
  -- interleave: some req2 take happened before the last req1 take
  local first2, last1
  for i, t in ipairs(take_order) do
    if t == "req2" and not first2 then first2 = i end
    if t == "req1" then last1 = i end
  end
  ok(first2 and last1 and first2 < last1, "two async requests ran concurrently (interleaved)")
end

-- ===== stub the LLM turn for orchestration tests ============================
-- Simulate an agent turn: yield a few times (so children interleave under the
-- scheduler) then emit a deterministic result. No HTTP, no tools.
local turn_order = {}
bog.api.run_on = function(sess, task, on_text, opts)
  sess.messages[#sess.messages + 1] = { role = "user", content = task }
  for _ = 1, 3 do
    turn_order[#turn_order + 1] = sess.id
    coroutine.yield("io", {}) -- simulate async work; scheduler interleaves peers
  end
  local out = "result of: " .. tostring(task)
  if on_text then on_text(out) end
  sess.messages[#sess.messages + 1] = { role = "assistant", content = { { type = "text", text = out } } }
  return { role = "assistant", content = { { type = "text", text = out } } }, "end_turn"
end

-- ===== Part B: spawn + await + journal ======================================
local coord
do
  coord = bog.thread.new_agent{ agent = "coordinator", title = "coordinator" }
  turn_order = {}
  local result
  bog.sched.add(coord.id, coroutine.create(function()
    local id1 = bog.thread.spawn{ task = "alpha", agent = "researcher", parent_id = coord.id }
    local id2 = bog.thread.spawn{ task = "beta", agent = "researcher", parent_id = coord.id }
    result = bog.tools.run("await", { ids = { id1, id2 } })
  end))
  bog.sched.run()
  ok(result and result:find("result of: alpha"), "await collected child 1 result")
  ok(result and result:find("result of: beta"), "await collected child 2 result")

  -- the two children ran concurrently: the second child's first step precedes
  -- the first child's last step (turn_order holds each child's session id per step)
  local firstid = turn_order[1]
  local other_first, first_last
  for i, id in ipairs(turn_order) do
    if id ~= firstid and not other_first then other_first = i end
    if id == firstid then first_last = i end
  end
  ok(other_first and first_last and other_first < first_last, "two child agents ran concurrently (interleaved)")

  -- journal: two child->coordinator 'send' rows, both marked processed by await
  -- Journal writes are async (src/jwriter.c batches them on a writer thread),
  -- so a direct SQL read has to drain the ring first. bog.store.journal_list()
  -- and swarm.redeliver() do this for you; raw queries like this one must not
  -- forget to.
  swarm.flush()
  local rows = bog.db:query("SELECT from_id,to_id,processed_at FROM journal WHERE kind='send' AND to_id=?", { coord.id })
  eq(#rows, 2, "journal recorded 2 result sends to coordinator")
  ok(rows[1].processed_at ~= nil and rows[1].processed_at ~= json.null, "await marked messages processed")
end

-- ===== Part C: publish / subscribe / inbox ==================================
do
  local Bid = 777
  swarm.subscribe(Bid, "news")
  local n = swarm.publish(0, "news", json.encode{ kind = "msg", from = 0, text = "hello subscribers" })
  eq(n, 1, "publish reached 1 subscriber")
  local got
  bog.sched.add(Bid, coroutine.create(function() got = bog.tools.run("inbox", {}) end))
  bog.sched.run()
  ok(got and got:find("hello subscribers"), "inbox tool drained the published message")
  eq(bog.tools.run and (function() -- inbox now empty
    local g2
    bog.sched.add(Bid, coroutine.create(function() g2 = bog.tools.run("inbox", {}) end))
    bog.sched.run()
    return g2
  end)(), "(inbox empty)", "inbox empties after draining")
end

-- ===== Part D: resume / redeliver ===========================================
do
  swarm.send(0, 888, json.encode{ kind = "msg", from = 0, text = "durable" })
  ok(swarm.pending(888) >= 1, "message queued")
  swarm.clear() -- drop in-memory bus (simulate restart), journal survives
  eq(swarm.pending(888), 0, "in-memory bus cleared")
  local red = swarm.redeliver()
  ok(red >= 1, "redeliver re-enqueued undelivered journal rows")
  ok(swarm.pending(888) >= 1, "resumed message is back in the mailbox")
  -- a processed message is NOT redelivered
  local m, jid = swarm.recv(888)
  swarm.mark_processed(jid)
  swarm.clear()
  swarm.redeliver()
  eq(swarm.pending(888), 0, "processed message is not redelivered")
end

-- ===== a crashed actor reports WHY (so a collapsing fan-out is not silent) ==
do
  local events = require("events")
  bog.sched.actors, bog.sched.by_id = {}, {}
  local seen = {}
  local h = events.on("swarm:actor_stopped", function(_, ev) seen[ev.id] = ev end)

  bog.sched.add(9001, coroutine.create(function() error("kaboom") end))       -- raw crash
  bog.sched.add(9002, coroutine.create(function()                              -- diagnosed error
    error(setmetatable({ boggart_error = true, message = "HTTP 401 rejected" }, {}), 0)
  end))
  bog.sched.add(9003, coroutine.create(function() return end))                 -- clean finish
  bog.sched.resume_ready()
  events.off(h)

  eq(seen[9001] and seen[9001].reason, "crashed", "crashed actor reports reason=crashed")
  ok(seen[9001].detail and seen[9001].detail:find("kaboom"), "crash carries the raw error text")
  eq(seen[9002].reason, "crashed", "diagnosed-error actor also reports crashed")
  eq(seen[9002].detail, "HTTP 401 rejected", "crash carries the diagnosed message (e.g. a 401)")
  eq(seen[9003].reason, "done", "a clean finish reports reason=done")
  eq(seen[9003].detail, nil, "a clean finish carries no crash detail")
end

-- ===== the "block" yield: parked on a decision, not busy-polled =============
do
  bog.sched.actors, bog.sched.by_id = {}, {}
  local rec = { decision = nil }
  local finished = false
  bog.sched.add(701, coroutine.create(function()
    while rec.decision == nil do coroutine.yield("block", rec) end
    finished = true
  end))
  bog.sched.resume_ready()                    -- runs to the block and parks
  local a = bog.sched.by_id[701]
  ok(a and a.status == "blocked", "a 'block' yield parks the actor")
  bog.sched.resume_ready(); bog.sched.resume_ready()
  ok(not finished and a.status == "blocked", "...stays parked while decision is nil")
  local run, _, paused = bog.sched.classify()
  ok(paused and not run, "classify keeps a blocked actor alive, not runnable/wedged")
  rec.decision = "approve"
  bog.sched.resume_ready()                     -- decision landed: resume once
  ok(finished, "setting rec.decision wakes the blocked actor")
  ok(bog.sched.by_id[701] == nil, "...and it finishes and leaves the scheduler")
end

-- ===== a string actor with no session has a mailbox too (BTEST-46) =========
-- a tool called over `boggart mcp` runs as "mcp:<n>", with no session: await
-- failed with "number expected, got string"
do
  bog.sched.actors, bog.sched.by_id = {}, {}
  local root0, sess0 = bog.swarm_root, bog.session
  bog.swarm_root, bog.session = nil, { messages = {}, model = "m" } -- no turn yet: no id
  local cap0 = bog.thread.max_agents; bog.thread.max_agents = 8
  local TS = bog.tools_swarm
  local spawned, awaited, mbox, mail
  bog.sched.add("mcp:one", coroutine.create(function()
    mbox = TS.mailbox()
    spawned = bog.tools.run("spawn", { task = "gamma" })
  end))
  bog.sched.run()
  local id = tonumber(tostring(spawned):match('"spawned":%s*(%d+)'))
  ok(id, "it spawns (" .. tostring(spawned) .. ")")
  -- the next call is another actor of the same process
  bog.sched.add("mcp:two", coroutine.create(function()
    awaited = bog.tools.run("await", { ids = { id }, timeout_s = 60 })
    swarm.send(1, (TS.mailbox()), json.encode{ kind = "msg", from = 1, text = "hello" })
    mail = bog.tools.run("inbox", {})
  end))
  bog.sched.run()
  ok(math.type(mbox) == "integer" and mbox ~= id, "its mailbox is an id of its own (" .. tostring(mbox) .. ")")
  ok(tostring(awaited):find("result of: gamma", 1, true), "a later call awaits the child (" .. tostring(awaited) .. ")")
  ok(tostring(mail):find("hello", 1, true), "and reads its inbox (" .. tostring(mail) .. ")")
  bog.swarm_root, bog.session, bog.thread.max_agents = root0, sess0, cap0
end

-- ===== readers that share a mailbox leave each other their results ==========
-- An await that found another await's result stashed it where only `inbox`
-- looked: the other one waited out its deadline, or, parked on "recv", for ever.
do
  bog.sched.actors, bog.sched.by_id = {}, {}
  local root0, sess0 = bog.swarm_root, bog.session
  bog.swarm_root = nil
  local function report(box, id)
    swarm.send(id, box, json.encode{ kind = "result", from = id, agent = "a", ok = true, text = "answer " .. id })
  end
  local function await(id, s) return tostring(bog.tools.run("await", { ids = { id }, timeout_s = s or 5 })) end
  local function has(out, id, name) ok(tostring(out):find("answer " .. id, 1, true), name .. " (" .. tostring(out) .. ")") end
  local function actor(id, fn) bog.sched.add(id, coroutine.create(fn)) end

  -- two calls at once (`boggart mcp`): the process has one mailbox for both
  bog.session = { messages = {}, model = "m" }
  local first, second
  actor("mcp:three", function()
    local box = bog.tools_swarm.mailbox()
    report(box, 9101); report(box, 9102)
    first = await(9102)
  end)
  actor("mcp:four", function() second = await(9101) end)
  bog.sched.run()
  has(first, 9102, "the first await gets its agent's result")
  has(second, 9101, "and the second gets the one the first took")

  -- one agent, one child at a time, the later child done first
  actor(9200, function()
    report(9200, 9201); report(9200, 9202)
    first, second = nil, nil
    first = await(9202)
    second = await(9201)
  end)
  bog.sched.run()
  has(first, 9202, "an agent awaits one child")
  has(second, 9201, "then the one whose result came during that wait")

  -- a parked await is woken for the result another reader of its mailbox took
  bog.sched.actors, bog.sched.by_id = {}, {}
  first, second = nil, nil
  actor(9300, function() first = await(9301) end)
  bog.session = { id = 9300, messages = {}, model = "m" }
  actor("serve:turn:x", function()
    report(9300, 9301); report(9300, 9302)
    second = await(9302)
  end)
  bog.sched.run()
  has(second, 9302, "a turn on the same session gets its own")
  has(first, 9301, "and wakes the await it took a result from")

  -- reading the inbox does not use a result up
  bog.sched.actors, bog.sched.by_id = {}, {}
  local seen, again
  actor(9400, function()
    first = nil
    report(9400, 9401)
    seen = bog.tools.run("inbox", {})
    again = bog.tools.run("inbox", {})
    first = await(9401)
  end)
  bog.sched.run()
  has(seen, 9401, "inbox shows a result")
  eq(again, "(inbox empty)", "once")
  has(first, 9401, "and await still answers with it")
  eq(#bog.db:query("SELECT id FROM swarm_stash WHERE payload LIKE '%answer 9%' AND mailbox NOT LIKE '%:shown'"), 0,
    "no claimed result is left for inbox to show again")

  -- a specialist's wait (dispatch.delegate) keeps the mail that is not its own
  bog.sched.actors, bog.sched.by_id = {}, {}
  local cap0 = bog.thread.max_agents; bog.thread.max_agents = 8
  local told
  bog.session = { messages = {}, model = "m" }
  local boss = bog.thread.new_agent{ agent = "coordinator", title = "coordinator" }.id
  actor(boss, function()
    first = nil
    report(boss, 9501)
    local why
    told, why = require("dispatch").delegate("delta", {})
    told = told or why
    first = await(9501)
  end)
  bog.sched.run()
  ok(tostring(told):find("result of: delta", 1, true), "the specialist answers (" .. tostring(told) .. ")")
  has(first, 9501, "and an earlier child's result is still there to await")

  -- the same agent awaited twice: the second call has nothing to wait for and
  -- used to sit until its deadline
  bog.sched.actors, bog.sched.by_id = {}, {}
  local took
  actor(boss, function()
    local id = tonumber(bog.tools.run("spawn", { task = "twice" }):match('"spawned":%s*(%d+)'))
    first = await(id)
    local t0 = os.time()
    second = await(id, 20)
    took = os.time() - t0
  end)
  second = nil
  local began = os.time()
  while not took and os.time() - began < 60 do
    bog.sched.resume_ready()
    require("uv").run("nowait"); require("uv").sleep(1)
  end
  ok(tostring(first):find("result of: twice", 1, true), "the first await has the result")
  eq(second, first, "and so has the second")
  ok(took and took < 10, "and does not wait for its deadline (" .. tostring(took) .. " s)")

  -- two awaits of one agent at the same time (two calls over `boggart mcp`): the
  -- one that did not take the result was past looking for it, and waited on
  local function drive(done)
    local t0 = os.time()
    while not done() and os.time() - t0 < 60 do
      bog.sched.resume_ready()
      require("uv").run("nowait"); require("uv").sleep(1)
    end
  end
  bog.sched.actors, bog.sched.by_id = {}, {}
  bog.session = { id = 9750, messages = {}, model = "m" }
  first, second = nil, nil
  actor(9750, function() first = await(9751, 20) end)
  actor("serve:turn:w", function() second = await(9751, 20) end)
  actor("reporter", function() require("proc").sleep(0.3); report(9750, 9751) end)
  drive(function() return first and second end)
  has(first, 9751, "one of two awaits for one agent gets its result")
  has(second, 9751, "and so does the other")

  -- an agent that ran elsewhere (another machine, Claude Code, Codex) has no
  -- transcript here, and one that failed has its reason in the result alone:
  -- the second await gives the result, not the last message of the row
  bog.sched.actors, bog.sched.by_id = {}, {}
  bog.session = { messages = {}, model = "m" }
  bog.tools_swarm.add_placer("away", { accepts = function(p) return p == "away" end,
    spawn = function(ctx) ctx.report(false, "answer 9800, but its tests fail " .. ("x"):rep(20000), { branch = "boggart/away" }); return true end })
  first, second = nil, nil
  actor(boss, function()
    local id = tonumber(bog.tools.run("spawn", { task = "elsewhere", placement = "away" }):match('"spawned":%s*(%d+)'))
    first = await(id, 20)
    second = await(id, 20)
  end)
  drive(function() return second end)
  bog.tools_swarm.remove_placer("away")
  ok(tostring(first):find("answer 9800", 1, true), "an agent on another machine reports")
  ok(tostring(second):find("answer 9800", 1, true), "a second await of it has the same result ("
    .. tostring(second):sub(1, 300) .. ")")
  ok(second == first, "word for word")

  -- what is kept for that has a limit, in number and in size
  bog.sched.actors, bog.sched.by_id = {}, {}
  local keep = bog.tools_swarm.SHOWN_KEEP or 0
  first = nil
  actor(9760, function()
    local ids = {}
    for i = 1, keep + 5 do
      ids[i] = 976000 + i
      swarm.send(ids[i], 9760, json.encode{ kind = "result", from = ids[i], agent = "a", ok = true,
        text = ("long "):rep(20000) })
    end
    first = tostring(bog.tools.run("await", { ids = ids, timeout_s = 20 }))
  end)
  drive(function() return first end)
  local kept = bog.db:query("SELECT COUNT(*) AS n, MAX(LENGTH(payload)) AS b FROM swarm_stash WHERE mailbox LIKE '9760%'")[1]
  ok(keep > 0 and kept.n == keep, "the results kept for one mailbox have a limit (" .. tostring(kept.n) .. ")")
  ok((kept.b or 0) > 1000 and kept.b < 10000, "and a long one is kept as await shows it (" .. tostring(kept.b) .. " bytes)")

  -- a serve's turn hands a request to a specialist: its actor is not a number
  bog.sched.actors, bog.sched.by_id = {}, {}
  told = nil
  bog.session = { id = boss, messages = {}, model = "m" }
  actor("serve:turn:d", function()
    local dok, text, why = pcall(function() return require("dispatch").delegate("epsilon", {}) end)
    told = dok and (text or why) or text
  end)
  bog.sched.run()
  ok(tostring(told):find("result of: epsilon", 1, true), "a serve's turn gets its specialist's answer (" .. tostring(told) .. ")")

  -- a turn that is cancelled while its specialist works does not leave routing
  -- off for every turn after it
  bog.sched.actors, bog.sched.by_id = {}, {}
  actor("serve:turn:c", function() require("dispatch").delegate("zeta", {}) end)
  drive(function() return require("dispatch").depth > 0 end)
  eq(require("dispatch").depth, 1, "a specialist is out")
  require("serveloop").kill_turn("serve:turn:c")
  eq(require("dispatch").depth, 0, "its turn was cancelled: routing is on again")
  bog.thread.max_agents = cap0

  -- a deadline that is not whole seconds ends the wait too, with no other mail
  bog.sched.actors, bog.sched.by_id = {}, {}
  local late
  local hold = require("uv").new_timer(); hold:start(20000, 0, function() end)
  actor(9600, function() late = await(9601, 1.1) end)
  local t0 = os.time()
  while not late and os.time() - t0 < 15 do
    bog.sched.resume_ready()
    if not late then require("uv").run("once") end
  end
  hold:stop(); hold:close()
  ok(tostring(late):find("DEADLINE: 1 agent(s)", 1, true), "a fractional deadline ends a parked await (" .. tostring(late) .. ")")
  bog.sched.actors, bog.sched.by_id = {}, {}
  bog.swarm_root, bog.session = root0, sess0
end

os.getenv = real_getenv
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir) -- not a shell command: cmd.exe has no rm

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
