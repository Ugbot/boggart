-- tests/mcp_code_inbox.lua -- gated calls of code-mode programs in the approval
-- inbox (BBONE-173).
--
--   * with no BOGGART_HEADLESS_POLICY, a write in a program sent to a serve's
--     POST /mcp/code parks: exec answers at once with the ask's id, GET
--     /approvals lists it, allow runs the write and wait returns the output
--   * deny is a permission_error in the program, with nothing written
--   * the wait for a person is not charged to run_timeout_ms; the ask expires
--     at its own deadline, with no request to notice it
--   * cancel takes the run's ask out of the inbox
--   * a client that follows GET /threads/events hears of each ask and of its end,
--     though the ask belongs to no thread
--   * the code-mode floor is refused outright, never asked about
--   * BOGGART_HEADLESS_POLICY=deny refuses without asking, as before
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("mcp_code_inbox")
local ck, eq = F.ck, F.eq

local function body()
  F.start_model({ { text = "ok" } })
  local denied_env = F.env
  F.env = F.env:gsub("BOGGART_HEADLESS_POLICY=deny ", "BOGGART_SERVE_PARK_TIMEOUT=20 ")
  if not F.start_serve() then return end
  local id = 0
  local function call(name, args)
    id = id + 1
    local s, b = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = id, method = "tools/call",
      params = { name = name, arguments = args } }, 60)
    local sc = type(b) == "table" and b.result and b.result.structuredContent
    ck(s == 200 and type(sc) == "table", name .. " answers a run [" .. F.oneline(type(b) == "table" and json.encode(b) or b) .. "]")
    return type(sc) == "table" and sc or {}
  end
  local function inbox()
    local _, b = F.http("GET", "/approvals")
    return type(b) == "table" and b.approvals or {}
  end
  local function writes(path, extra)
    return string.format("%s return tools.call('write', { path = %q, content = 'hi' })", extra or "", path)
  end
  -- what the all-threads feed said of an ask, oldest first
  local function feed(ask_id, since)
    local _, b = F.http("GET", "/threads/events/log?since=" .. (since or 0))
    local out = {}
    for _, e in ipairs(type(b) == "table" and b.events or {}) do
      if type(e.data) == "table" and e.data.id == ask_id then out[#out + 1] = e end
    end
    return out
  end
  local function ended(run)
    return F.wait_for(function()
      local v = call("wait", { run_id = run.run_id, wait_ms = 5000 })
      return v.status ~= "running" and v or nil
    end) or {}
  end

  -- allow
  local one = F.root .. "/one.txt"
  local t0 = require("uv").hrtime()
  local run = call("exec", { program = writes(one, "local k = 'ghp_" .. ("a1B2"):rep(9) .. "'"), intent = "write a file", task_id = "tk", wait_ms = 30000 })
  eq(run.status, "running", "a gated call leaves the run going [" .. F.oneline(json.encode(run)) .. "]")
  local ask = type(run.approvals) == "table" and run.approvals[1] or {}
  eq(ask.tool, "write", "exec says which call waits for a person")
  ck((require("uv").hrtime() - t0) / 1e9 < 15, "and says so when it parks, not at wait_ms or the deadline")
  local items = inbox()
  eq(#items, 1, "GET /approvals lists it")
  eq(items[1] and items[1].id, ask.id, "under the id exec gave")
  eq(items[1] and items[1].thread_id, json.null, "it belongs to no thread")
  -- what it is part of (BBONE-171): the run, and the program with its secrets out
  local it = items[1] or {}
  eq(it.run_id, run.run_id, "the item names the run")
  ck(type(it.program) == "string" and it.program:find("tools.call('write'", 1, true) ~= nil, "and carries its program")
  ck(not tostring(it.program):find("a1B2a1B2", 1, true), "redacted [" .. F.oneline(it.program) .. "]")
  eq(type(it.args) == "table" and it.args.path, one, "and the call's arguments")
  eq(sys.stat(one), nil, "nothing is written while it waits")
  local told = feed(ask.id)
  eq(#told, 1, "the threads feed tells of the ask, once")
  local new = told[1] or {}
  eq(new.event, "approval:new", "as approval:new"); eq(new.thread_id, json.null, "of no thread")
  eq(new.data and type(new.data.item) == "table" and new.data.item.tool, "write", "with the item")
  local acts = call("show_required_actions", { task_id = "tk" }).actions or {}
  eq(acts[1] and acts[1].kind, "approval", "show_required_actions lists the ask")
  eq(acts[1] and acts[1].approval_id, ask.id, "with its id")
  eq((F.http("POST", "/approvals/" .. tostring(ask.id), { decision = "allow" })), 200, "a person allows it")
  local v = ended(run)
  eq(v.status, "done", "wait follows the run to its end [" .. F.oneline(json.encode(v)) .. "]")
  eq(v.approvals, nil, "with nothing waiting")
  eq(F.read(one), "hi", "the approved write ran")
  eq(#inbox(), 0, "and the inbox is empty")
  told = feed(ask.id, new.seq)
  eq(#told == 1 and told[1].event, "approval:resolved", "and the feed says it was settled, after what was seen")
  eq(told[1] and told[1].data.decision, "approve", "and how")

  -- deny; a run_timeout_ms shorter than the wait is not what ends it
  local two = F.root .. "/two.txt"
  run = call("exec", { program = "local ok, e = pcall(function() " .. writes(two) .. " end) return 'caught: ' .. tostring(e)",
    intent = "refused", run_timeout_ms = 2500, wait_ms = 30000 })
  ask = type(run.approvals) == "table" and run.approvals[1] or {}
  F.sleep(3)
  eq((F.http("POST", "/approvals/" .. tostring(ask.id), { decision = "deny" })), 200,
    "the ask outlives run_timeout_ms: a person's time is not the program's")
  v = ended(run)
  eq(v.status, "done", "the program goes on after a refusal it caught [" .. F.oneline(json.encode(v)) .. "]")
  ck(tostring(v.output):find("permission_error", 1, true) ~= nil, "which it sees as a permission_error")
  eq(sys.stat(two), nil, "nothing was written")

  -- what is left of its own time after the answer still ends it, with nobody asking
  run = call("exec", { program = "pcall(function() " .. writes(two)
    .. " end) local i = 0; while true do i = i + 1; tools.search('q' .. i) end",
    intent = "runs on", run_timeout_ms = 1500, wait_ms = 30000 })
  ask = type(run.approvals) == "table" and run.approvals[1] or {}
  F.sleep(2)
  F.http("POST", "/approvals/" .. tostring(ask.id), { decision = "deny" })
  F.sleep(12)
  local _, late = F.http("GET", "/runs/" .. tostring(run.run_id))
  late = type(late) == "table" and late.run or {}
  eq(late.status, "timeout", "a run that waited for a person keeps a deadline")
  ck((tonumber(late.elapsed_ms) or math.huge) < 11000, "and meets it by itself [" .. F.oneline(json.encode(late)) .. "]")

  -- cancel
  run = call("exec", { program = writes(two), intent = "cancelled", wait_ms = 30000 })
  eq(#inbox(), 1, "a third ask")
  call("cancel", { run_id = run.run_id })
  eq(#inbox(), 0, "cancelling the run takes its ask away")
  local gone = type(run.approvals) == "table" and run.approvals[1] or {}
  ck(F.wait_for(function() local t = feed(gone.id); return #t == 2 and t[2].event == "approval:resolved" end),
    "and the feed says so")

  -- nobody answers, and nobody calls
  run = call("exec", { program = writes(two), intent = "ignored", wait_ms = 30000 })
  eq(#inbox(), 1, "a fourth ask")
  ck(F.wait_for(function() return #inbox() == 0 end), "it expires on its own")
  v = ended(run)
  eq(v.error and v.error.kind, "permission_error", "an expired ask refuses the call")
  eq(sys.stat(two), nil, "nothing was written then either")

  -- the floor
  v = ended(call("exec", { program = "return tools.call('bash', { command = 'true' })", intent = "shell" }))
  eq(v.error and v.error.kind, "permission_error", "a shell is refused")
  eq(#inbox(), 0, "without asking anyone")
  F.stop_serve()

  -- what a client can leave waiting is bounded (no pool, so that is not the limit met)
  F.env = F.env:gsub("BOGGART_SERVE_PARK_TIMEOUT=20 ", "BOGGART_SERVE_PARK_TIMEOUT=600 BOGGART_EXEC_POOL=0 ")
  F.write(F.out, "")
  if not F.start_serve() then return end
  for i = 1, 32 do call("exec", { program = writes(two), intent = "flood " .. i, wait_ms = 30000 }) end
  eq(#inbox(), 32, "32 calls may wait at once")
  v = ended(call("exec", { program = writes(two), intent = "one more", wait_ms = 30000 }))
  ck(v.error and v.error.kind == "permission_error" and tostring(v.error.message):find("already wait", 1, true) ~= nil,
    "one more is refused, and says why [" .. F.oneline(json.encode(v)) .. "]")
  eq(#inbox(), 32, "and is not listed")
  F.stop_serve()

  -- an operator who said deny is not asked
  F.env = denied_env
  F.write(F.out, "") -- start_serve reads the address from it
  if not F.start_serve() then return end
  v = ended(call("exec", { program = writes(two), intent = "headless deny" }))
  eq(v.error and v.error.kind, "permission_error", "BOGGART_HEADLESS_POLICY=deny still refuses")
  eq(#inbox(), 0, "without an ask")
end

F.finish(xpcall(body, debug.traceback))
