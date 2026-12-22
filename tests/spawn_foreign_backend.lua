-- spawn_foreign_backend: spawn{backend = "claude"|"codex"} runs another coding
-- agent's CLI headless as a child of a thread's turn (BSWARM-14, BSWARM-38).
-- Stand-in CLIs (tests/fixtures/foreign) on PATH replay Claude's stream-json
-- and Codex's exec --json and log their argv; the user's real ~/.claude and
-- ~/.codex are never read (HOME is the fixture's). Checked:
--   * argv: claude has --output-format stream-json and --strict-mcp-config
--     with an empty config, plan for a read-only child, acceptEdits for an
--     edit-capable one; codex has exec --json -C <tree> and -s read-only or
--     workspace-write; neither ever carries a permission-bypass flag
--   * await returns the answer, usage and the worktree; the deliverable is in
--     the child's own worktree and committed on its branch
--   * a missing deliverable fails the child after one resumed retry
--   * the deadline and the output-token budget kill the stub's process group
--   * an unknown backend is refused with the exact tool error
--   * the child's environment carries none of the serve's endpoint, keys or
--     BOGGART_* names (BSWARM-65); BOGGART_FOREIGN_ENV_KEEP passes one on purpose
--   * Claude's own USD cap stops with stop budget_usd, not token_budget, and
--     the cost it reported is on the child row; codex refuses budget_usd
--   * the pure policy: chat refuses, plan/manual are read-only, no allow list
-- (smart mode, where an edit-capable foreign spawn asks first, is
-- tests/spawn_foreign_ask.lua; this one runs the thread in auto)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("spawn_foreign")
local ck, eq = F.ck, F.eq

-- pure checks first: no serve needed
do
  package.path = F.cwd .. "/lua/?.lua;" .. package.path
  local FA = require("foreignagent")
  eq(FA.check_backend("bogus"), "Tool error: backend must be boggart|claude|codex", "unknown backend refused")
  eq(FA.check_backend(nil), nil, "no backend is boggart")
  local p, why = FA.policy("chat", true, nil)
  ck(p == nil and why and why:find("chat", 1, true), "chat mode cannot start a foreign agent")
  eq(FA.policy("plan", true).claude_mode, "plan", "plan mode -> claude plan")
  eq(FA.policy("manual", true).sandbox, "read-only", "manual mode -> codex read-only")
  eq(FA.policy("auto", false).claude_mode, "plan", "a read-only child -> plan")
  eq(FA.policy("smart", true).claude_mode, "acceptEdits", "an approved edit-capable child -> acceptEdits")
  local pa = FA.policy("auto", true)
  eq(pa.allowed_tools, nil, "no per-tool allow list is ever built")
  ck(not FA.can_edit("auto", { edit = { ["*"] = "deny" }, bash = { ["*"] = "deny" } }), "deny-all perms -> read-only")
  ck(FA.can_edit("smart", { bash = { ["*"] = "allow" } }) and not FA.can_edit("manual", nil),
    "can_edit: smart and above, perms not read-only")
  ck(FA.is_bypass("--dangerously-skip-permissions") and FA.is_bypass("bypassPermissions")
    and FA.is_bypass("--dangerously-bypass-approvals-and-sandbox") and FA.is_bypass("danger-full-access"),
    "bypass flags are recognised")
  -- the child env: the serve's endpoint and keys stay behind (BSWARM-65)
  local parent = { PATH = "/bin", HOME = "/h", GITHUB_TOKEN = "g", ANTHROPIC_BASE_URL = "http://local",
    ANTHROPIC_API_KEY = "k", ANTHROPIC_AUTH_TOKEN = "t", OPENAI_API_KEY = "o", OPENAI_BASE_URL = "u",
    DEEPSEEK_API_KEY = "d", BOGGART_SERVE_TOKEN = "s", BOGGART_HOME = "/b", CLAUDE_CONFIG_DIR = "/c" }
  local e, gone = FA.child_env(parent, "")
  eq(e.PATH, "/bin", "PATH passes"); eq(e.HOME, "/h", "HOME passes (the CLI's own login)")
  eq(e.CLAUDE_CONFIG_DIR, "/c", "the CLI's own config passes")
  eq(e.GITHUB_TOKEN, "g", "an unrelated name passes")
  for _, n in ipairs({ "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY",
      "OPENAI_BASE_URL", "DEEPSEEK_API_KEY", "BOGGART_SERVE_TOKEN", "BOGGART_HOME" }) do
    eq(e[n], nil, n .. " is not passed to a foreign child")
  end
  eq(#gone, 8, "the dropped names are reported")
  local e2 = FA.child_env(parent, "anthropic_api_key, BOGGART_HOME")
  eq(e2.ANTHROPIC_API_KEY, "k", "BOGGART_FOREIGN_ENV_KEEP passes a named key on purpose")
  eq(e2.BOGGART_HOME, "/b", "...and any other named variable")
  eq(e2.ANTHROPIC_BASE_URL, nil, "...but nothing it does not name")
  local real = FA.child_env()
  ck(type(real) == "table" and real.PATH ~= nil, "the real environment is read")

  for _, b in ipairs({ "claude", "codex" }) do
    for _, mode in ipairs({ "plan", "smart", "edits", "auto" }) do
      local argv = FA.argv(b, { prompt = "x", cwd = "/tmp", policy = FA.policy(mode, true),
        mcp_config = "/tmp/m.json", resume = nil })
      for _, a in ipairs(argv) do ck(not FA.is_bypass(a), b .. " " .. mode .. ": no bypass flag (" .. a .. ")") end
    end
  end
end

local stubs = F.cwd .. "/tests/fixtures/foreign"
local slog = F.root .. "/stub.jsonl"
F.env = F.env .. string.format(" PATH=%q FOREIGN_STUB_LOG=%q BOGGART_SPAWN_WORKTREE=0",
  stubs .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"), slog)

local deny_all = { edit = { ["*"] = "deny" }, write = { ["*"] = "deny" }, bash = { ["*"] = "deny" } }
F.start_model({ routes = {
  { match = "PARENT-FOREIGN", replies = {
    { tool_use = { id = "toolu_f1", name = "spawn", input = { task = "CW WRITE hello.txt", name = "cw",
      backend = "claude", worktree = true, deliverables = { "hello.txt" } } } },
    { tool_use = { id = "toolu_f2", name = "spawn", input = { task = "CR only look", name = "cr",
      backend = "claude", perms = deny_all } } },
    { tool_use = { id = "toolu_f3", name = "spawn", input = { task = "CN NOTHING", name = "cn",
      backend = "claude", worktree = true, deliverables = { "missing.txt" } } } },
    { tool_use = { id = "toolu_f4", name = "spawn", input = { task = "CH HANG", name = "ch",
      backend = "claude", timeout_s = 3 } } },
    { tool_use = { id = "toolu_f5", name = "spawn", input = { task = "CB BURN", name = "cb",
      backend = "claude", budget = 1000 } } },
    { tool_use = { id = "toolu_f6", name = "spawn", input = { task = "XW WRITE c.txt", name = "xw",
      backend = "codex", worktree = true, deliverables = { "c.txt" } } } },
    { tool_use = { id = "toolu_f7", name = "spawn", input = { task = "XR only look", name = "xr",
      backend = "codex", perms = deny_all } } },
    { tool_use = { id = "toolu_f8", name = "spawn", input = { task = "BOGUS", backend = "gemini" } } },
    { tool_use = { id = "toolu_f10", name = "spawn", input = { task = "CU USD", name = "cu",
      backend = "claude", budget_usd = 0.05 } } },
    { tool_use = { id = "toolu_f11", name = "spawn", input = { task = "XU only look", name = "xu",
      backend = "codex", budget_usd = 1 } } },
    { await_spawned = { id = "toolu_f9", timeout_s = 120 } },
    { text = "parent foreign done" } } },
} })

local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function children(id)
  local s, b = F.http("GET", "/threads/" .. id .. "/children")
  return s == 200 and b.children or {}
end
local function by_name(list, name) for _, c in ipairs(list) do if c.name == name then return c end end end
local function stub_calls()
  local out = {}
  for line in (F.read(slog) or ""):gmatch("[^\n]+") do
    local ok, v = pcall(json.decode, line); if ok then out[#out + 1] = v end
  end
  return out
end
local function calls_for(word)
  local out = {}
  for _, c in ipairs(stub_calls()) do
    local joined = table.concat(c.argv, " ")
    if joined:find(word, 1, true) then out[#out + 1] = c end
  end
  return out
end
local function has(argv, ...)
  local want = { ... }
  for i = 1, #argv - #want + 1 do
    local all = true
    for j = 1, #want do if argv[i + j - 1] ~= want[j] then all = false; break end end
    if all then return true end
  end
  return false
end
local function alive(pid) return os.execute(string.format("kill -0 %d 2>/dev/null", pid)) == true end

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "drive others" })
  eq(s, 201, "open the parent thread")
  local P = type(b) == "table" and b.thread or {}
  eq((F.http("POST", "/threads/" .. tostring(P.id) .. "/mode", { mode = "auto" })), 200, "auto mode")
  eq((F.http("POST", "/threads/" .. tostring(P.id) .. "/prompt", { text = "PARENT-FOREIGN drive" })), 202, "prompt")
  ck(F.wait_for(function() local t = thread(P.id); return t and t.active_turn == json.null end, 900),
    "the parent's turn ends")

  -- the await result the parent's model saw
  local reqs = F.read(F.reqlog) or ""
  ck(reqs:find("Tool error: backend must be boggart|claude|codex", 1, true) ~= nil,
    "an unknown backend is refused with the exact tool error")
  local verdict
  for line in reqs:gmatch("[^\n]+") do
    if line:find("VERDICT", 1, true) then verdict = line end
  end
  ck(verdict ~= nil, "await returned to the parent")
  verdict = verdict or ""
  ck(reqs:find("budget_usd is not supported for backend codex", 1, true) ~= nil,
    "a codex budget_usd is refused: nothing would enforce it")
  ck(verdict:find("4 of 8 agents succeeded, 4 failed", 1, true) ~= nil,
    "await counts four delivered and four failed [" .. F.oneline((verdict:match("VERDICT[^\\]*") or "")) .. "]")
  ck(verdict:find("claude stub done (acceptEdits)", 1, true) ~= nil, "cw's answer came back")
  ck(verdict:find("codex stub done (workspace-write)", 1, true) ~= nil, "xw's answer came back")
  ck(verdict:find("backend claude, session sess-", 1, true) ~= nil, "the provider session is reported")
  ck(verdict:find("usage: 20 in, 12 out, $0.0012", 1, true) ~= nil, "claude usage and cost are reported")
  ck(verdict:find("usage: 30 in, 9 out", 1, true) ~= nil, "codex usage is reported")
  ck(verdict:find("stopped at its deadline: timeout", 1, true) ~= nil, "the hung child was stopped at its deadline")
  ck(verdict:find("stopped by budget: token_budget", 1, true) ~= nil, "the burning child was stopped by its budget")
  ck(verdict:find("missing deliverable: missing.txt", 1, true) ~= nil, "the missing deliverable failed its child")
  ck(verdict:find("stopped by budget: budget_usd", 1, true) ~= nil,
    "Claude's USD cap is reported as budget_usd, not token_budget")
  ck(verdict:find("$0.0700", 1, true) ~= nil, "the USD the capped child spent is reported")

  local kids = children(P.id)
  eq(#kids, 8, "eight child threads")
  local cw, cr, cn, ch, cb, xw, xr = by_name(kids, "cw"), by_name(kids, "cr"), by_name(kids, "cn"),
    by_name(kids, "ch"), by_name(kids, "cb"), by_name(kids, "xw"), by_name(kids, "xr")
  ck(cw and cr and cn and ch and cb and xw and xr, "every child is listed")
  if not (cw and cr and cn and ch and cb and xw and xr) then return end
  eq(cw.backend, "claude", "cw's row names its backend")
  eq(cw.outcome, "ok", "cw delivered"); eq(xw.outcome, "ok", "xw delivered")
  eq(cr.outcome, "ok", "cr answered"); eq(xr.outcome, "ok", "xr answered")
  eq(cn.outcome, "failed", "cn failed its contract")
  eq(ch.outcome, "failed", "ch failed at its deadline")
  eq(cb.outcome, "failed", "cb failed at its budget")
  eq(cb.stop, "token_budget", "cb's row says it was the token budget")
  local cu = by_name(kids, "cu")
  ck(cu ~= nil, "cu is listed")
  if cu then
    eq(cu.outcome, "failed", "cu failed at its USD cap")
    eq(cu.stop, "budget_usd", "cu's row names the USD cap")
    eq(cu.cost_usd, 0.07, "cu's row carries the cost Claude reported")
  end
  eq(cw.cost_usd, 0.0012, "cw's row carries its cost")
  eq(#calls_for("CU USD"), 1, "a child stopped at its USD cap is not retried")
  eq(#calls_for("XU only"), 0, "the refused codex child never ran")
  ck(cw.worktree and cw.branch and cw.commit, "cw worked in its own worktree and its change is committed")
  eq(F.git(F.repo, "show " .. F.q(cw.branch .. ":hello.txt")), "hello", "hello.txt is on cw's branch")
  eq(F.git(F.repo, "show " .. F.q(xw.branch .. ":c.txt")), "hello", "c.txt is on xw's branch")
  eq(sys.stat(P.cwd .. "/hello.txt"), nil, "the parent's checkout is untouched")

  -- argv
  local c1 = calls_for("CW WRITE")[1]
  ck(c1 ~= nil, "the claude stub ran for cw")
  if c1 then
    ck(has(c1.argv, "--output-format", "stream-json") and has(c1.argv, "--strict-mcp-config"),
      "claude argv has stream-json and --strict-mcp-config")
    ck(has(c1.argv, "--permission-mode", "acceptEdits"), "edit-allowed -> acceptEdits")
    eq(c1.cwd, cw.cwd, "claude ran in cw's worktree")
    eq(c1.home, F.root .. "/home", "the child's HOME is the test's, not the user's")
    local i; for k, a in ipairs(c1.argv) do if a == "--mcp-config" then i = k end end
    local cfg = i and F.read(c1.argv[i + 1]) or ""
    ck(cfg:find('"mcpServers":{}', 1, true) ~= nil, "the MCP config is empty [" .. F.oneline(cfg) .. "]")
  end
  local c2 = calls_for("CR only")[1]
  ck(c2 and has(c2.argv, "--permission-mode", "plan"), "read-only -> plan")
  if c2 then eq(c2.cwd, P.cwd, "a child without a worktree runs in the thread's checkout") end
  local cns = calls_for("--resume")
  ck(#cns >= 1, "the failed contract was retried by resuming the provider session")
  local x1 = calls_for("XW WRITE")[1]
  ck(x1 and has(x1.argv, "exec", "--json", "-C", xw.cwd) and has(x1.argv, "-s", "workspace-write"),
    "codex argv has exec --json -C <wt> -s workspace-write")
  local x2 = calls_for("XR only")[1]
  ck(x2 and has(x2.argv, "-s", "read-only"), "read-only perms -> codex -s read-only")
  local nleak = 0
  for _, c in ipairs(stub_calls()) do
    if c.argv then
      nleak = nleak + 1
      eq(#(c.leaked or {}), 0, c.tool .. " got none of the serve's endpoint, keys or BOGGART_* names ["
        .. table.concat(c.leaked or {}, " ") .. "]")
    end
  end
  ck(nleak > 0, "the stubs logged their environment")
  for _, c in ipairs(stub_calls()) do
    for _, a in ipairs(c.argv) do
      ck(not (a:find("dangerously", 1, true) or a:find("bypassPermissions", 1, true)
        or a:find("danger-full-access", 1, true)), "no bypass flag in " .. c.tool .. " argv")
    end
  end

  -- the deadline and the budget took the whole process group
  local pids = F.read(slog .. ".pids") or ""
  local n = 0
  for a, g in pids:gmatch("(%d+) (%d+)") do
    n = n + 1
    ck(F.wait_for(function() return not alive(tonumber(a)) and not alive(tonumber(g)) end, 50),
      "stub " .. a .. " and its grandchild " .. g .. " are gone")
  end
  eq(n, 2, "two stubs hung (deadline and budget)")
end, debug.traceback))
