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
  { match = "ASK-RO", replies = {
    { tool_use = { id = "toolu_r1", name = "spawn", input = { task = "XR only look", name = "xr",
      backend = "codex", perms = ro } } },
    { await_spawned = { id = "toolu_r2", timeout_s = 120 } },
    { text = "ro done" } } },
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
local function smart_thread(title, prompt)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = title })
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

  -- read-only: no ask
  local R = smart_thread("ask ro", "ASK-RO go")
  ck(F.wait_for(function() return #approvals(R.id) > 0 or ended(R) end, 900), "the read-only turn ends")
  eq(#approvals(R.id), 0, "a read-only foreign spawn parks no ask")
  ck(ended(R), "and runs to the end")
  local x = stub_calls("XR only")[1]
  ck(x and has(x.argv, "-s", "read-only"), "it runs in the read-only sandbox")
end, debug.traceback))
