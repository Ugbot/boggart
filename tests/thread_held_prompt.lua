-- thread_held_prompt.lua -- a prompt that waits behind an older one is run or
-- kept, never dropped, and no client is told the older prompt's turn or
-- answer is its own. A drain leaves a thread holding a prompt whose turn never
-- began (meta.queued, interrupted.unstarted); the next prompt goes behind it.
--
--   no serve    `thread prompt` hosts the turns itself: it follows its own
--               prompt, not the older one; what else is queued stays queued
--               when it ends; --queue and `queue send` run to their end
--   a serve     the 202 names the caller's item and no turn of its own; the
--               turn that sends it carries `item`; POST /mcp boggart_run,
--               `boggart connect prompt` and `thread prompt` answer with the
--               caller's reply; --detach prints the item; a cancelled older
--               turn leaves the caller's prompt queued and says so
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_held_prompt")
local ck, eq, q = F.ck, F.eq, F.q

local function meta(tid)
  local out = F.eval(string.format([[
local r = require("threadstore").get(%q)
io.write("ROW", require("json").encode(r and r.meta or {}), "\n")]], tid))
  local okj, m = pcall(json.decode, out:match("ROW(%b{})") or "")
  return okj and m or {}
end

-- what a drain leaves on the row; `intr` false: a queue left by a cancelled turn
local function plant(tid, text, intr)
  local out = F.eval(string.format([[
local T = require("threadstore")
local m = T.get(%q).meta
m.interrupted = %s
m.queued = { { id = "q_1", text = %q, queued_at = os.time(), approvals = "park" } }
io.write(tostring(T.set(%q, { meta = m }, { queued = true }) ~= nil))]], tid,
    intr and '{ reason = "shutdown", at = os.time(), turn = "p_1", unstarted = true }' or "nil", text, tid))
  ck(out:find("true", 1, true), "planted a queued prompt [" .. F.oneline(out) .. "]")
end

local function asked(text)
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do if l:find(text, 1, true) then return true end end
  return false
end

-- the CLI with no serve running -> stdout, exit code, stderr
local function alone(args)
  local errf = F.root .. "/cli.err"
  local out, code = F.shout(string.format("cd %q && %s %q thread %s 2>%q </dev/null", F.repo, F.env, F.bin, args, errf))
  return out, code, F.read(errf) or ""
end

local function body()
  local hold = F.root .. "/release"
  local names, routes = { "one", "two", "three", "four", "five", "six", "seven", "eight", "nine" }, {}
  for _, n in ipairs(names) do
    routes[#routes + 1] = { match = "seed " .. n, replies = { { text = "seeded" },
      { text = "REPLY-A-" .. n }, { text = "REPLY-B-" .. n } } }
  end
  routes[7].replies[2] = { wait_file = hold, text = "late" }
  F.start_model({ routes = routes })
  if not F.start_serve() then return end
  local T = {}
  for _, n in ipairs(names) do
    local _, b = F.http("POST", "/threads", { repo = F.repo, title = n, prompt = "seed " .. n })
    T[n] = type(b) == "table" and b.thread and b.thread.id
    if not ck(T[n], "opened " .. n .. " [" .. F.oneline(json.encode(b)) .. "]") then return end
  end
  local sid = {}
  for _, n in ipairs(names) do
    sid[n] = F.wait_for(function()
      local _, b = F.http("GET", "/threads/" .. T[n])
      local t = type(b) == "table" and b.thread or {}
      return t.sid and (t.active_turn == nil or t.active_turn == json.null) and #(t.recent_turns or {}) > 0 and math.tointeger(tonumber(t.sid))
    end)
    if not ck(sid[n], n .. " is seeded") then return end
  end
  F.stop_serve()

  -- ---- no serve running ----------------------------------------------------------
  plant(T.one, "older one", true)
  local out, code, e = alone("prompt " .. T.one .. " 'newer one'")
  eq(code, 0, "prompt behind a held one, no serve [" .. F.oneline(e) .. "]")
  ck(asked("newer one"), "the newer prompt reached the model")
  ck(out:find("REPLY-B-one", 1, true), "its reply is printed [" .. F.oneline(out) .. "]")
  ck(not out:find("REPLY-A-one", 1, true), "the older prompt's reply is not on stdout")
  local m = meta(T.one)
  eq(m.queued, nil, "nothing is left queued")
  eq(m.recent_turns and m.recent_turns[#m.recent_turns].state, "done", "the last turn ended done")

  plant(T.two, "left over two", false)
  out, code, e = alone("prompt " .. T.two .. " 'newer two'")
  eq(code, 0, "prompt with a leftover queue, no serve [" .. F.oneline(e) .. "]")
  ck(out:find("REPLY-A-two", 1, true), "the prompt given is what ran [" .. F.oneline(out) .. "]")
  m = meta(T.two)
  eq(m.queued and m.queued[1] and m.queued[1].text, "left over two", "the leftover follow-up is still queued")
  ck(not asked("left over two"), "and was not started by a process about to end")

  out, code, e = alone("prompt " .. T.three .. " --queue 'queued three'")
  eq(code, 0, "--queue with no serve [" .. F.oneline(e) .. "]")
  ck(out:find("REPLY-A-three", 1, true), "runs the prompt to its end [" .. F.oneline(out) .. "]")

  plant(T.four, "sent four", false)
  out, code, e = alone("queue " .. T.four .. " send q_1")
  eq(code, 0, "queue send with no serve [" .. F.oneline(e) .. "]")
  ck(out:find("REPLY-A-four", 1, true), "runs the follow-up to its end [" .. F.oneline(out) .. "]")
  eq(meta(T.four).queued, nil, "and takes it off the queue")

  -- ---- a serve -------------------------------------------------------------------
  for _, n in ipairs({ "two", "three", "five", "six", "seven", "eight", "nine" }) do plant(T[n], "older " .. n, true) end
  -- a turn that finished before the restart ran the prompt q_40
  local set = F.eval(string.format([[
local T = require("threadstore")
local m = T.get(%q).meta
m.recent_turns[#m.recent_turns].item = "q_40"
io.write(tostring(T.set(%q, { meta = m }) ~= nil))]], T.six, T.six))
  ck(set:find("true", 1, true), "a finished turn names its prompt [" .. F.oneline(set) .. "]")
  F.env = F.env .. " BOGGART_MCP_ALLOW=boggart_run"
  os.rename(F.out, F.out .. ".1")   -- start_serve reads the port from this log
  if not F.start_serve() then return end

  -- a plan turn does not take the held prompt with it into plan mode, where
  -- its answer would become the thread's plan (BMUX-349)
  local s, b = F.http("POST", "/threads/" .. T.nine .. "/plan", { text = "plan nine" })
  eq(s, 409, "a plan turn on a thread that holds a prompt [" .. F.oneline(json.encode(b)) .. "]")
  eq(type(b) == "table" and b.code, "held_prompt", "... held_prompt")
  local _, n9 = F.http("GET", "/threads/" .. T.nine)
  n9 = type(n9) == "table" and n9.thread or {}
  ck((n9.perm_mode == json.null) and n9.queued == 1, "... the mode and the held prompt are as they were ["
    .. F.oneline(json.encode({ n9.perm_mode, n9.queued })) .. "]")
  eq((F.http("GET", "/threads/" .. T.nine .. "/plan")), 404, "... and there is no plan")
  eq((F.http("POST", "/threads/" .. T.nine .. "/resume", {})), 200, "resume runs the held prompt")
  ck(F.wait_for(function()
    local _, r = F.http("GET", "/threads/" .. T.nine)
    r = type(r) == "table" and r.thread or {}
    return asked("older nine") and (r.active_turn == nil or r.active_turn == json.null)
  end), "... to its end")
  eq((F.http("GET", "/threads/" .. T.nine .. "/plan")), 404, "... as an ordinary turn")
  eq((F.http("POST", "/threads/" .. T.nine .. "/plan", { text = "plan nine" })), 202, "then the plan turn is taken")

  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 1, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "newer five", session_id = sid.five } } }, 90)
  local sc = type(b) == "table" and type(b.result) == "table" and b.result.structuredContent or {}
  eq(s, 200, "boggart_run")
  eq(sc.answer, "REPLY-B-five", "boggart_run answers with the caller's reply [" .. F.oneline(json.encode(b)) .. "]")

  s, b = F.http("POST", "/mcp", { jsonrpc = "2.0", id = 2, method = "tools/call",
    params = { name = "boggart_run", arguments = { prompt = "newer eight", session_id = sid.eight, wait_s = 0 } } }, 90)
  sc = type(b) == "table" and type(b.result) == "table" and b.result.structuredContent or {}
  ck(sc.accepted == true and type(sc.item_id) == "string" and (sc.job_id == nil or sc.job_id == json.null),
    "without a wait it names the queued item, not another prompt's job [" .. F.oneline(json.encode(sc)) .. "]")

  s, b = F.http("POST", "/prompt", { thread = T.six, text = "newer six" })
  b = type(b) == "table" and b or {}
  eq(s, 202, "POST /prompt {thread} behind a held prompt")
  eq(b.delivery, "queue", "is queued")
  eq(b.id, nil, "with no job id: its own job does not exist yet")
  eq(b.turn, nil, "nor a turn that is not its own")
  local item = type(b.item) == "table" and b.item.id
  ck((tonumber(tostring(item):match("^q_(%d+)$")) or 0) > 40, "an id a finished turn has is not given again [" .. tostring(item) .. "]")
  ck(type(b.running) == "table" and type(b.running.id) == "string", "`running` is the older prompt's turn")
  local sent = F.wait_for(function()
    local _, t = F.http("GET", "/threads/" .. T.six)
    for _, r in ipairs(type(t) == "table" and t.thread and t.thread.recent_turns or {}) do
      if r.item == item then return r end
    end
  end)
  ck(sent and sent.state == "done", "the turn that sent the item names it [" .. F.oneline(json.encode(sent or {})) .. "]")

  out, code = F.shout(string.format("cd %q && %s %q connect %s prompt --sid %d --token-file %q 'last two' </dev/null",
    F.repo, F.env, F.bin, q(F.base), sid.two, (function()
      F.write(F.root .. "/token", F.token .. "\n"); F.sh("chmod 600 " .. q(F.root .. "/token")); return F.root .. "/token"
    end)()))
  eq(code, 0, "connect prompt [" .. F.oneline(out) .. "]")
  ck(asked("last two"), "the prompt ran")
  ck(out:find("done", 1, true), "connect prints the caller's reply [" .. F.oneline(out) .. "]")
  ck(not out:find("REPLY-B-two", 1, true), "not the older prompt's")

  out, code = F.cli("prompt " .. T.three .. " --detach 'newer three'")
  eq(code, 0, "--detach")
  ck(out:match("^q_%d+%s*$"), "--detach prints the queued item, not the older turn [" .. F.oneline(out) .. "]")

  -- the older turn is cancelled while the caller waits behind it
  local log = F.root .. "/seven.log"
  os.execute(string.format("(cd %q && %s %q thread --url %q --token %q prompt %s 'newer seven' >%q 2>&1 </dev/null; echo \"exit $?\" >>%q) &",
    F.repo, F.env, F.bin, F.base, F.token, T.seven, log, log))
  local turn = F.wait_for(function()
    local _, t = F.http("GET", "/threads/" .. T.seven)
    t = type(t) == "table" and t.thread or {}
    return t.queued == 1 and type(t.active_turn) == "table" and t.active_turn.state == "running" and t.active_turn
  end)
  if ck(turn, "the older turn runs with the newer prompt behind it [" .. F.oneline(F.read(log)) .. "]") then
    F.http("POST", "/threads/" .. T.seven .. "/cancel", { turn = turn.id })
    ck(F.wait_for(function() return (F.read(log) or ""):find("exit %d") end), "the CLI ends")
    local l = F.read(log) or ""
    ck(l:find("exit 1", 1, true) and l:find("still queued", 1, true), "and says the prompt is still queued [" .. F.oneline(l) .. "]")
    local _, qd = F.http("GET", "/threads/" .. T.seven .. "/queue")
    eq(type(qd) == "table" and qd.items and qd.items[1] and qd.items[1].text, "newer seven", "which it is")
  end
  F.write(hold, "")
end

F.finish(xpcall(body, debug.traceback))
