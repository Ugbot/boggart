-- spawn_foreign_ask: a foreign agent (spawn backend=claude|codex) runs its
-- own edits and commands where no per-call ask reaches them, so in smart mode
-- a spawn that would give it edits waits for a person first (BSWARM-14/38).
-- A real serve, a thread in smart mode, stand-in CLIs on PATH:
--   * the model asks for claude with perms={bash={["*"]="allow"}}: an approval
--     is parked on the thread and nothing runs while it waits; deny -> the
--     spawn is refused and the stub never starts
--   * the same spawn approved -> it runs in acceptEdits, and its perms never
--     become a Claude allow (no --allowedTools, no Bash(...) rule)
--   * a read-only codex spawn (perms deny edits and commands) needs no ask
--     and runs in the read-only sandbox
--   * in a thread whose own sandbox is read-only the CLI is read-only too
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("spawn_ask")
local ck, eq = F.ck, F.eq

local stubs = F.cwd .. "/tests/fixtures/foreign"
local slog = F.root .. "/stub.jsonl"
F.env = F.env .. string.format(" PATH=%q FOREIGN_STUB_LOG=%q BOGGART_SPAWN_WORKTREE=0",
  stubs .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"), slog)

local wide = { bash = { ["*"] = "allow" } }
local ro = { edit = { ["*"] = "deny" }, bash = { ["*"] = "deny" } }
F.start_model({ routes = {
  { match = "ASK-DENY", replies = {
    { tool_use = { id = "toolu_d1", name = "spawn", input = { task = "DW WRITE denied.txt", name = "dw",
      backend = "claude", perms = wide } } },
    { text = "deny done" } } },
  { match = "ASK-ALLOW", replies = {
    { tool_use = { id = "toolu_a1", name = "spawn", input = { task = "AW WRITE allowed.txt", name = "aw",
      backend = "claude", perms = wide } } },
    { await_spawned = { id = "toolu_a2", timeout_s = 120 } },
    { text = "allow done" } } },
  { match = "ASK-CANCEL", replies = {
    { tool_use = { id = "toolu_c1", name = "spawn", input = { task = "CW WRITE cancelled.txt", name = "cw",
      backend = "claude", perms = wide } } },
    { text = "cancel done" } } },
  { match = "ASK-TOKEN", replies = {
    { tool_use = { id = "toolu_t1", name = "spawn", input = { task = "TW WRITE token.txt", name = "tw",
      backend = "claude", perms = wide } } },
    { text = "token done" } } },
  { match = "ASK-FLEET", replies = {
    { tool_use = { id = "toolu_f1", name = "spawn", input = { task = "FW WRITE fleet.txt", name = "fw",
      backend = "claude", perms = wide } } },
    { text = "fleet done" } } },
  { match = "ASK-RO", replies = {
    { tool_use = { id = "toolu_r1", name = "spawn", input = { task = "XR only look", name = "xr",
      backend = "codex", perms = ro } } },
    { await_spawned = { id = "toolu_r2", timeout_s = 120 } },
    { text = "ro done" } } },
  { match = "ASK-BOX", replies = {
    { tool_use = { id = "toolu_b1", name = "spawn", input = { task = "BX WRITE boxed.txt", name = "bx",
      backend = "claude", perms = wide } } },
    { await_spawned = { id = "toolu_b2", timeout_s = 120 } },
    { text = "box done" } } },
} })

local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function approvals(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/approvals")
  return (s == 200 and type(b) == "table" and type(b.approvals) == "table") and b.approvals or {}
end
local function stub_calls(word)
  local out = {}
  for line in (F.read(slog) or ""):gmatch("[^\n]+") do
    local ok, v = pcall(json.decode, line)
    if ok and type(v) == "table" and type(v.argv) == "table"
        and table.concat(v.argv, " "):find(word, 1, true) then out[#out + 1] = v end
  end
  return out
end
local function has(argv, a, b)
  for i = 1, #argv do if argv[i] == a and (b == nil or argv[i + 1] == b) then return true end end
  return false
end
local function smart_thread(title, prompt, sandbox)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = title, sandbox = sandbox })
  eq(s, 201, "open " .. title)
  local T = type(b) == "table" and b.thread or {}
  eq((F.http("POST", "/threads/" .. tostring(T.id) .. "/mode", { mode = "smart" })), 200, title .. ": smart mode")
  eq((F.http("POST", "/threads/" .. tostring(T.id) .. "/prompt", { text = prompt })), 202, title .. ": prompt")
  return T
end
local function ended(T) local t = thread(T.id); return t and t.active_turn == json.null end
local function parked(T)
  local got
  F.wait_for(function() local a = approvals(T.id); if #a > 0 then got = a[1]; return true end; return ended(T) end, 600)
  return got
end

F.finish(xpcall(function()
  if not F.start_serve() then return end

  -- denied: nothing runs
  local D = smart_thread("ask deny", "ASK-DENY go")
  local ask = parked(D)
  ck(ask ~= nil, "smart mode: the edit-capable claude spawn parks an approval")
  if not ask then return end
  eq(ask.tool or ask.name, "spawn", "the ask is for the spawn")
  local text = json.encode(ask)
  ck(text:find("claude agent dw", 1, true) ~= nil, "the ask names the foreign agent [" .. text:sub(1, 300) .. "]")
  F.sleep(0.5)
  eq(#stub_calls("DW WRITE"), 0, "nothing runs while the ask waits")
  local s = F.http("POST", "/approvals/" .. tostring(ask.id), { decision = "deny" })
  eq(s, 200, "deny the spawn")
  ck(F.wait_for(function() return ended(D) end, 600), "the denied turn ends")
  eq(#stub_calls("DW WRITE"), 0, "a denied spawn never starts the agent")
  eq(sys.stat(D.cwd .. "/denied.txt"), nil, "and writes nothing")

  -- approved: runs, with no allow list
  local A = smart_thread("ask allow", "ASK-ALLOW go")
  local ask2 = parked(A)
  ck(ask2 ~= nil, "the second spawn asks too")
  if not ask2 then return end
  eq(#stub_calls("AW WRITE"), 0, "nothing runs before the approval")
  eq((F.http("POST", "/approvals/" .. tostring(ask2.id), { decision = "allow" })), 200, "allow the spawn")
  ck(F.wait_for(function() return ended(A) end, 900), "the approved turn ends")
  local c = stub_calls("AW WRITE")[1]
  ck(c ~= nil, "the approved agent ran")
  if c then
    ck(has(c.argv, "--permission-mode", "acceptEdits"), "an approved edit-capable child -> acceptEdits")
    for _, a in ipairs(c.argv) do
      ck(a ~= "--allowedTools" and a ~= "--allowed-tools" and not a:find("^Bash%("),
        "perms never become a Claude allow (" .. a .. ")")
    end
  end
  ck(F.read(A.cwd .. "/allowed.txt") ~= nil, "the approved agent wrote its file")

  -- cancelled while the ask waits: the agent never starts, and a late yes
  -- finds nothing to answer (BSWARM-16)
  local X = smart_thread("ask cancel", "ASK-CANCEL go")
  local ask3 = parked(X)
  ck(ask3 ~= nil, "the third spawn asks too")
  if not ask3 then return end
  local cs = F.http("POST", "/threads/" .. X.id .. "/cancel", {})
  ck(cs == 200 or cs == 202, "cancel the turn (" .. tostring(cs) .. ")")
  ck(F.wait_for(function() return ended(X) end, 600), "the cancelled turn ends")
  eq(#approvals(X.id), 0, "its ask is gone")
  eq((F.http("POST", "/approvals/" .. tostring(ask3.id), { decision = "allow" })), 409, "allowing it now is stale")
  F.sleep(0.5)
  eq(#stub_calls("CW WRITE"), 0, "a cancelled spawn never starts the agent")
  eq(sys.stat(X.cwd .. "/cancelled.txt"), nil, "and writes nothing")

  -- the decisions above name who made them: this serve's own token is the
  -- local person, a paired token is itself (BSWARM-16)
  local function decided(id, rid)
    local _, ev = F.http("GET", "/threads/" .. id .. "/events/log?since=0")
    for _, e in ipairs(type(ev) == "table" and ev.events or {}) do
      if e.event == "thread:approval_decided" and e.data.request_id == rid then return e.data end
    end
    return {}
  end
  local d1 = decided(D.id, ask.id)
  eq(d1.decision, "reject", "the denial is on the thread's log")
  ck(type(d1.decided_by) == "table" and tostring(d1.decided_by.principal):match("^human:"),
    "... with the local person who made it [" .. json.encode(d1) .. "]")
  local a1 = decided(A.id, ask2.id)
  ck(type(a1.decided_by) == "table" and a1.decided_by.principal == d1.decided_by.principal, "and the approval too")
  local minted = F.eval([[ local tok, r = require("servetokens").mint("write", "phone")
    require("principals").put({ id = "human:ana", name = "ana" })
    require("principals").bind("token", r.id, "human:ana")
    print("TOKEN=" .. tok .. " ID=" .. r.id) ]])
  local tok, tid = minted:match("TOKEN=(%S+) ID=(%S+)")
  if ck(tok, "a paired token bound to ana [" .. F.oneline(minted) .. "]") then
    local Y = smart_thread("ask token", "ASK-TOKEN go")
    local ask4 = parked(Y)
    if ck(ask4 ~= nil, "a fourth spawn asks") then
      local owner = F.token
      F.token = tok
      local ds, db = F.http("POST", "/threads/" .. Y.id .. "/approvals/" .. ask4.id, { decision = "deny" })
      F.token = owner
      eq(ds, 200, "ana denies it with her token [" .. F.oneline(json.encode(db)) .. "]")
      ck(F.wait_for(function() return ended(Y) end, 600), "the turn ends")
      local d4 = decided(Y.id, ask4.id)
      eq(type(d4.decided_by) == "table" and d4.decided_by.principal, "human:ana", "the log names ana")
      eq(type(d4.decided_by) == "table" and d4.decided_by.token, tid, "... and the token id, never the token")
      ck(not json.encode(d4):find(tok, 1, true), "the token itself is not in it")
      -- the same from the thread's row in the Fleet (BSWARM-45)
      local Z = smart_thread("ask fleet", "ASK-FLEET go")
      local ask5 = parked(Z)
      if ck(ask5 ~= nil, "a fifth spawn asks") then
        local _, fleet = F.http("GET", "/fleet")
        local row
        for _, r in ipairs(fleet.agents or {}) do if r.source == "thread" and r.thread_id == Z.id then row = r end end
        ck(row and row.state == "waiting_for_approval" and row.request.id == ask5.id, "the thread's row waits on it")
        F.token = tok
        local fs, fb = F.http("POST", "/fleet/commands", { host_id = fleet.host_id, client_id = "ana-phone", command_seq = 1,
          agent_id = "wait:" .. Z.id, generation = 1, action = "approve", request_id = ask5.id, decision = "reject" })
        F.token = owner
        eq(fs, 200, "ana rejects it from the Fleet [" .. F.oneline(json.encode(fb)) .. "]")
        ck(F.wait_for(function() return ended(Z) end, 600), "that turn ends too")
        local d5 = decided(Z.id, ask5.id)
        eq(d5.decision, "reject", "the rejection is on the thread's log")
        eq(type(d5.decided_by) == "table" and d5.decided_by.principal, "human:ana", "and the log names ana")
      end
    end
  end

  -- read-only: no ask
  local R = smart_thread("ask ro", "ASK-RO go")
  ck(F.wait_for(function() return #approvals(R.id) > 0 or ended(R) end, 900), "the read-only turn ends")
  eq(#approvals(R.id), 0, "a read-only foreign spawn parks no ask")
  ck(ended(R), "and runs to the end")
  local x = stub_calls("XR only")[1]
  ck(x and has(x.argv, "-s", "read-only"), "it runs in the read-only sandbox")

  -- a thread in the read-only sandbox: whatever the spawn asks for and a person allows
  if require("jail").backend() then
    local B = smart_thread("ask box", "ASK-BOX go", "read-only")
    local ask6 = parked(B)
    if ask6 then F.http("POST", "/approvals/" .. tostring(ask6.id), { decision = "allow" }) end
    ck(F.wait_for(function() return ended(B) end, 900), "the turn in a read-only sandbox ends")
    local y = stub_calls("BX WRITE")[1]
    ck(y and has(y.argv, "--permission-mode", "plan"), "its claude runs in plan mode [" .. json.encode(y and y.argv or {}) .. "]")
  end
end, debug.traceback))
