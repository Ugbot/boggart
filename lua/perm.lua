-- perm.lua -- permission modes and approval records for every front end.
--
-- Five useful points, the ones the studio settled on plus accept-edits
-- (BMUX-194): never ask; let edits in the workspace run and ask about
-- commands; ask about writes/edits/commands; always ask; do not use tools at
-- all. A thread can also be in plan mode (read-only; see M.PLAN). The TUI
-- and the studio both call policy_for so a mode means the same thing on both
-- surfaces. Shift-Tab cycles; y/n/always resolve a parked ask.
local M = {}

-- Tools smart mode always asks about, whatever effect they declare. Most of
-- the gating now comes from each tool's declared effect (see M.EFFECT_GATE);
-- this list pins the ones whose risk is the reach they give the model rather
-- than a single file or command: starting an MCP server (it spawns whatever
-- command it is given), reloading tool code, importing a skill, registering an
-- event handler that runs later with nobody watching, and resetting the
-- working tree. An overlay may add to it.
M.GATED = { write = true, edit = true, multi_edit = true, apply_patch = true, bash = true, commit = true, push = true, integrate = true,
  mcp_add = true, reload_tools = true, reload = true, import_skill = true, on_event = true,
  restore = true }

-- The tools that change a file the way `edit` does (BBENCH-28). They are
-- judged as edits: a rule written for `edit` covers them, edits mode runs
-- them, and an `edit` deny denies them. apply_patch names its paths inside
-- the patch, and each one is judged as an edit's path (see M.decide).
M.EDIT_CLASS = { edit = true, multi_edit = true, apply_patch = true }

-- Tools that ask only for some inputs: name -> function(input, st) -> true to
-- ask. With no input (a front end asking about a tool name alone) they ask:
-- not knowing the arguments is not a reason to allow.
M.GATED_IF = {
  -- a session tool dies with the process; a project or global one is code
  -- that runs in every later session, so persisting it is what needs a yes
  define_tool = function(input)
    return input.scope ~= "session"
  end,
  -- list only looks, and a checkout inside the workspace stays inside the
  -- boundary every other tool is held to; removing one or making one
  -- elsewhere does not
  worktree = function(input, st)
    if input.op == "list" then return false end
    if input.op == "add" then
      return type(input.path) ~= "string" or M.outside_workspace(input.path, st and st.workspace)
    end
    return true
  end,
  -- The tracker's native store is boggart's own working record and runs as
  -- one; a tracker another MCP server serves is shared with whoever else
  -- reads it, so a call that changes it asks like any other outside write.
  -- Reads (query, get, list) still run.
  -- test_run runs only what the checkout's committed boggart.tests.lua
  -- declares (the model names a profile, never an argv), so that runs
  -- unasked, headless too; a manifest the agent changed, an inferred one,
  -- one outside the workspace, and init ask (lua/testrun/tool.lua, M.asks).
  test_run = function(input, st)
    return require("testrun.tool").asks(input, st)
  end,
  tracker = function(input)
    local ok, tc = pcall(require, "tracker_core")
    if not ok then return true end
    return tc.remote_write(input)
  end,
}

-- What smart mode does with a tool by its declared effect. Effects that only
-- look (read), compute (pure), reach the world solely through other tool
-- calls that are themselves admitted one by one (mediated: lua, a defined
-- tool's body, a boggart sub-agent), or write only boggart's own working
-- records (record: memory, claims, plans, messages between agents) run;
-- anything that writes, executes, destroys, or did not say what it does asks.
-- A missing entry asks too, so a new effect word fails closed. Effects are
-- declared at registration (tools.EFFECTS, a tool's own `effect`, an MCP
-- server's annotations), never taken from a call's arguments.
M.EFFECT_GATE = { read = "allow", pure = "allow", mediated = "allow", record = "allow",
  write = "ask", exec = "ask", destructive = "ask", unknown = "ask",
  -- "host" is not a tool's effect: the invocation gate passes it for a
  -- capability a host registered directly (workflow steps, adapters), which
  -- is admitted by its own policy scopes rather than by the model's mode
  host = "allow" }

-- effect_of(name) -> the tool's declared effect, read from the live tool
-- registry (tools.declared_effect). It looks the registry up on every call
-- because a reload replaces it. With no registry loaded every tool is
-- "unknown", so perm used on its own still fails closed. Replaceable, for a
-- host with its own registry.
function M.effect_of(name)
  local t = type(bog) == "table" and type(bog.tools) == "table" and bog.tools or package.loaded.tools
  if type(t) == "table" and type(t.declared_effect) == "function" then
    return (t.declared_effect(name))
  end
  return "unknown"
end

-- smart_policy(name, input, st, effect) -> "allow" | "ask" for smart mode.
-- effect is the one the caller's trusted descriptor declares (the invocation
-- gate has it in hand); without it the registry is asked.
local function smart_policy(name, input, st, effect)
  if M.GATED[name] then return "ask" end
  local cond = M.GATED_IF[name]
  if cond then
    if type(input) ~= "table" then return "ask" end
    local ok, ask = pcall(cond, input, st)
    return (not ok or ask) and "ask" or "allow"
  end
  if type(effect) ~= "string" then
    local ok, e = pcall(M.effect_of, name)
    effect = ok and e or "unknown"
  end
  return M.EFFECT_GATE[effect] or "ask"
end
M.smart_policy = smart_policy

-- gate(name[, opts]) / ungate(name): the public way for an extension to make
-- its own tool ask before it runs, in place of writing M.GATED itself. A
-- direct write cannot be undone safely: the extension does not know whether
-- core (or another extension) had gated the tool already, so removing the
-- entry later could open a tool core meant to keep closed. gate remembers
-- what was there and ungate puts exactly that back.
--   opts.when = function(input, st) -> true to ask: ask only for some inputs
--   (an M.GATED_IF entry); without it the tool always asks under smart mode.
-- A second gate of the same name replaces the first but keeps the original
-- prior, so one ungate restores the state from before any gate.
-- A gate is the default smart and accept-edits modes give a call no rule
-- speaks for (smart_policy, reached only through policy_for). An explicit
-- rule or tool_policy entry outranks it both ways, auto and manual modes do
-- not consult it, and agent_rules and policy scopes, applied after it in
-- decide_one, can only make the verdict stricter (BBONE-205,
-- docs/extending.md, tests/perm_providers.lua).
local gate_prior = {}
function M.gate(name, opts)
  if type(name) ~= "string" or name == "" then error("perm.gate: tool name required", 2) end
  opts = opts or {}
  if opts.when ~= nil and type(opts.when) ~= "function" then
    error("perm.gate: opts.when must be a function", 2)
  end
  if not gate_prior[name] then
    gate_prior[name] = { gated = M.GATED[name], gated_if = M.GATED_IF[name] }
  end
  if opts.when then
    M.GATED[name], M.GATED_IF[name] = nil, opts.when
  else
    M.GATED[name], M.GATED_IF[name] = true, nil
  end
  return true
end
function M.ungate(name)
  local prior = gate_prior[name]
  if not prior then return false end
  M.GATED[name], M.GATED_IF[name] = prior.gated, prior.gated_if
  gate_prior[name] = nil
  return true
end
function M.gated(name)
  return M.GATED[name] == true or M.GATED_IF[name] ~= nil
end

M.MODES = {
  { id = "auto",   label = "Autonomous",      help = "tools run without asking" },
  { id = "edits",  label = "Accept edits",    help = "edits in the workspace run; ask before commands" },
  { id = "smart",  label = "Smart approval",  help = "ask before writes, edits and commands" },
  { id = "manual", label = "Manual approval", help = "ask before every tool" },
  { id = "chat",   label = "Chat only",       help = "no tools at all" },
}

local BY_ID = {}
for i, m in ipairs(M.MODES) do BY_ID[m.id] = i end
local SMART = BY_ID.smart

-- A thread can also be in plan mode (BMUX-195): a read-only turn that ends in
-- a plan stored on the thread. It is a thread's mode, never the process's, so
-- it is not in the Shift-Tab cycle and set_mode refuses it.
M.PLAN = { id = "plan", label = "Plan", help = "read-only: investigate and propose a plan" }
-- The tools a plan turn may call: they read, search or ask. Everything else,
-- a tool added later included, is denied in plan mode (an allow-list, so a new
-- writing tool cannot slip through).
M.PLAN_TOOLS = { read = true, list = true, code_index = true, code_search = true,
  symbol_search = true, find_references = true, choose = true, tools = true,
  gestalt_schema = true, web_fetch = true, web_search = true }

-- How much a mode lets run without a person, least first. A thread's sub-agents
-- run at most at the thread's mode (cap_mode), never above it (BMUX-194).
M.MODE_RANK = { chat = 0, plan = 1, manual = 2, smart = 3, edits = 4, auto = 5 }

-- valid_mode(id, thread): is id a mode? thread=true also accepts plan.
function M.valid_mode(id, thread)
  if type(id) ~= "string" then return false end
  if BY_ID[id] then return true end
  return thread == true and id == "plan"
end

-- The mode that lets the least run: what a value nobody can read comes to.
M.STRICTEST = "chat"

-- bad_mode(from, v) -> what to say about a value that is not a mode: where it
-- was given, what it is and what it could be. v may be a repository's text,
-- so it is cut and holds no control bytes.
function M.bad_mode(from, v)
  return string.format('%s: "%s" is not a permission mode (%s)', from,
    (M.printable(tostring(v):sub(1, 60)):gsub("%c", "?")), M.mode_names("|"))
end
function M.mode_names(sep)
  local ids = {}
  for i, m in ipairs(M.MODES) do ids[i] = m.id end
  return table.concat(ids, sep)
end

-- The less permissive of two modes; nil when neither is a mode.
function M.cap_mode(a, b)
  local ra, rb = M.MODE_RANK[a or ""], M.MODE_RANK[b or ""]
  if not ra then return rb and b or nil end
  if not rb then return a end
  return ra <= rb and a or b
end

-- Shared live state so /mode, Shift-Tab and policy_for agree across the TUI
-- and the studio. Front ends may keep a local copy; set_mode is the writer.
--
-- The MODE persists (kv config.perm.mode) so it is one setting across
-- surfaces and restarts: a mode picked in the TUI is the mode the studio opens
-- in. Before this each process started at "smart", so a TUI in auto and a
-- studio asking about every bash call looked like "the studio never answers".
-- approve_all ("always allow") deliberately does NOT persist: it is a decision
-- about one session, and carrying it across a restart would widen permissions
-- without anyone choosing that.
M.MODE_KEY = "config.perm.mode"

-- -> mode | nil, what is wrong with the one there is
local function stored_mode()
  local store = type(bog) == "table" and bog.store
  if not (store and store.kv_get) then return nil end
  local ok, v = pcall(store.kv_get, M.MODE_KEY)
  if not ok or v == nil or v == "" then return nil end
  if BY_ID[v] then return v end
  return nil, M.bad_mode("the saved mode (" .. M.MODE_KEY .. ")", v)
end

-- Runs with nobody at a terminal (serve, -p, --headless, a worker, the
-- in-process thread CLI, a swarm without its dashboard) do NOT take the
-- persisted interactive mode (BSWARM-29). That mode is what Ben last picked in
-- the TUI or the studio; inheriting it made every trigger, Task Engine run and
-- serve job as permissive as his last interactive choice ("auto" allowed
-- everything). They use --perm / BOGGART_PERM_MODE (default smart) instead,
-- say once when the persisted mode differs, and a mode change made over the
-- wire (POST /permissions) stays in that process.
M.PERM_ENV = "BOGGART_PERM_MODE"
local NONINTERACTIVE = { serve = true, oneshot = true, headless = true, worker = true, thread = true, mcp = true }
function M.noninteractive()
  if type(bog) ~= "table" then return false end
  if bog.perm_noninteractive ~= nil then return bog.perm_noninteractive == true end
  local mode = bog.mode
  if NONINTERACTIVE[mode] then return true end
  if mode == "swarm" then return not (type(boggart) == "table" and boggart.tui) end
  return false
end

-- asked_mode(any) -> mode | nil, what is wrong with it: the mode this process
-- was started with, --perm before the variable. An interactive session takes
-- the flag only (any: judge the variable all the same); the variable is for
-- runs with nobody at a terminal, and for the sessions of `boggart acp`.
local function asked_mode(any)
  local B = rawget(_G, "boggart")
  local v, from = type(B) == "table" and B.perm or nil, "--perm"
  if v == nil then
    if not (any or M.noninteractive() or bog.mode == "acp") then return nil end
    v, from = os.getenv(M.PERM_ENV), M.PERM_ENV
    if v == nil or v == "" then return nil end
  end
  if not BY_ID[v] then return nil, M.bad_mode(from, v) end
  return v
end

-- Said once: on stderr, and by the TUI and Studio, which draw over stderr
-- (st.notice).
local function strictest(st, why)
  st.mode = M.STRICTEST
  st.notice = why .. "; no tool runs until you pick one (/mode)"
  io.stderr:write("boggart: ", st.notice, "\n")
end

-- check_start(mode) -> true | nil, why. Boot asks once the store is open and
-- before anything is started: a mode nobody knows would otherwise run as the
-- default, looser than a mistyped `manual` was meant. The one the person last
-- picked in the TUI or Studio is not an unattended run's to use, but when it
-- cannot be read and the run was given no other, the run stops as well; a
-- person is let in, in the strictest mode (state). `boggart thread` lists and
-- shows as before, and a turn it runs itself has the strictest mode too.
local RUNS = { headless = true, oneshot = true, swarm = true, repl = true, serve = true, mcp = true,
  thread = true, acp = true, review = true, build = true, extension = true }
function M.check_start(mode)
  if not RUNS[mode] then return true end
  local _, wrong = asked_mode(true)
  if wrong then return nil, wrong end
  local asked = asked_mode()
  if not M.noninteractive() then
    M.state() -- says so now, not at the first tool call
  elseif asked then
    -- the flag is as good as the variable: worker states and children read that
    pcall(function() require("uv").os_setenv(M.PERM_ENV, asked) end)
  else
    local _, bad = stored_mode()
    if bad and mode == "thread" then strictest(M.state(), bad)
    elseif bad then
      return nil, bad .. "; pick one with /mode in a session, or give this run one with --perm or " .. M.PERM_ENV
    end
  end
  return true
end

function M.state()
  if type(bog) ~= "table" then
    return { mode = "smart", approve_all = false, tool_policy = {} }
  end
  local st = bog.perm_state
  if not st then
    st = { mode = "smart", approve_all = false, tool_policy = {} }
    bog.perm_state = st
  end
  -- Hydrate once, and only when the store can answer: state() is reachable
  -- before the store opens, and a miss then must not pin "smart" forever.
  if not st.hydrated then
    if M.noninteractive() then
      st.hydrated, st.process_local = true, true
      local asked, wrong = asked_mode()
      st.mode = asked or "smart"
      if wrong then strictest(st, wrong) end
      local store = bog.store
      if store and store.kv_get and (not store.is_open or store.is_open()) then
        local m = stored_mode()
        if m and m ~= st.mode and not M.ignored_noted then
          M.ignored_noted = true
          io.stderr:write(string.format("boggart: persisted mode %s ignored (non-interactive run uses %s; set %s)\n",
            m, st.mode, M.PERM_ENV))
        end
      end
    else
      local store = bog.store
      local asked, wrong = asked_mode()
      if asked or wrong then
        st.hydrated, st.mode = true, asked
        if wrong then strictest(st, wrong) end
      elseif store and store.kv_get and (not store.is_open or store.is_open()) then
        st.hydrated = true
        local m, bad = stored_mode()
        if m then st.mode = m
        elseif bad then strictest(st, bad) end
      end
    end
  end
  return st
end

function M.mode_at(id)
  if id == "plan" then return M.PLAN end
  local i = BY_ID[id or ""]
  return i and M.MODES[i] or M.MODES[SMART]
end

function M.cycle(id)
  local i = BY_ID[id or ""] or SMART
  local n = M.MODES[(i % #M.MODES) + 1]
  return n.id, n
end

function M.set_mode(id)
  local m = M.mode_at(id)
  local st = M.state()
  if BY_ID[id or ""] then
    st.mode = m.id
    st.approve_all, st.notice = false, nil
    -- a non-interactive process keeps its mode to itself (BSWARM-29)
    local store = bog and bog.store
    if store and store.kv_set and not st.process_local then pcall(store.kv_set, M.MODE_KEY, m.id) end
  end
  return m, BY_ID[id or ""] ~= nil
end

-- What should happen when the model calls `name`: "allow", "ask" or "deny".
-- st may carry approve_all and tool_policy[name] = "allow"|"ask"|"deny"; the
-- persisted per-tool table applies too (explicit_entry).
-- input is optional: a tool that asks only for some arguments (M.GATED_IF)
-- asks when it is missing. effect is optional too (see smart_policy).
function M.policy_for(name, st, input, effect)
  st = st or M.state()
  local mode = st.mode
  if mode == nil then mode = "smart" end
  if mode == "chat" or not M.MODE_RANK[mode] then return "deny" end
  -- plan mode reads; not even an explicit allow widens it
  if mode == "plan" then return M.PLAN_TOOLS[name] and "allow" or "deny" end
  local explicit = M.explicit_entry(st, name)
  if explicit then
    return (explicit == "allow" or explicit == "ask") and explicit or "deny"
  end
  if mode == "auto" or st.approve_all then return "allow" end
  if mode == "manual" then return "ask" end
  -- accept edits: write and edit run (the workspace guard in decide still asks
  -- about a path outside it); commands, commit and push still ask
  if mode == "edits" and (name == "write" or M.EDIT_CLASS[name]) then return "allow" end
  return smart_policy(name, input, st, effect)
end

-- Resolve an already-required approval without a human. An explicit profile
-- is required even when an ordinary mode would allow: guards can still ask.
-- Queue is a refusal/pending signal, not an approval or a durable queue.
-- "inbox" (BMUX-165) means: park the ask in the approval inbox and wait for a
-- human. Only serve has an inbox (its loop installs an approver for every job
-- under that policy, lua/serveloop.lua), so reaching this point with "inbox"
-- means nobody can answer: the call is refused and the refusal noted, so -p
-- and --headless can exit 3 ("refused") rather than pretend they ran it.
function M.headless_policy(st)
  local hd = st and st.headless
  if hd == nil then hd = os.getenv("BOGGART_HEADLESS_POLICY") end
  return hd
end
M.refused = {}
function M.headless_decision(name, st)
  st = st or M.state()
  if M.policy_for(name, st) == "deny" then return "deny" end
  local hd = M.headless_policy(st)
  if hd == "allow" or hd == "queue" then return hd end
  if hd == "inbox" then M.refused[#M.refused + 1] = name end
  return "deny" -- missing, malformed and unknown profiles fail closed
end

-- What a summary quotes was written by the model and is painted on an approval
-- card, so nothing in it may drive the terminal or reorder the line: C0
-- controls (except newline and tab), DEL, C1 controls and the bidi overrides
-- and isolates each become a "?".
local function printable(s)
  return (tostring(s):gsub("[%z\1-\8\11-\31\127]", "?"):gsub("\194[\128-\159]", "?")
    :gsub("\226\128[\170-\174]", "?"):gsub("\226\129[\166-\169]", "?"))
end
M.printable = printable

-- One-line summary of a tool call, for the approval bar.
local summary_of
function M.summarise(name, input) return printable(summary_of(name, input)) end
function summary_of(name, input)
  input = input or {}
  if name == "bash" then
    local cwd = (type(input.cwd) == "string" and input.cwd ~= "") and " (in " .. input.cwd .. ")" or ""
    return tostring(input.command or "") .. cwd
  end
  -- a call a child agent wants to make on another machine (lua/machines.lua)
  if name == "machine_call" then
    return string.format("on %s, %s: %s", tostring(input.machine), tostring(input.tool), tostring(input.summary))
  end
  -- integrate: where, what onto what, and whether it moves the base, so the
  -- person approving sees the branch that would move (BSWARM-22)
  if name == "integrate" then
    local cwd = (type(input.cwd) == "string" and input.cwd ~= "") and input.cwd or "."
    local names = {}
    if type(input.branches) == "table" then
      for _, b in ipairs(input.branches) do names[#names + 1] = tostring(b) end
    end
    local list = table.concat(names, " ")
    if #list > 200 then list = list:sub(1, 200) .. "..." end
    return string.format("%s: %s -> %s%s", cwd, list ~= "" and list or "(no branches)",
      tostring(input.base or "?"), input.approve == true and " [apply]" or " [plan]")
  end
  -- a change to the standing per-tool rules: every rule it would write
  if name == "policy.update" then return require("toolpolicy").describe_update(input.rules) end
  -- the ship tools act on a repository: their subject is where they run
  if M.CWD_TOOLS[name] then
    local cwd = input.cwd
    return (type(cwd) == "string" and cwd ~= "") and cwd or "."
  end
  -- a menu whose options run something: say what they run (BMUX-245)
  if name == "choose" then
    local runs = {}
    for _, c in ipairs(M.choose_calls(input)) do runs[#runs + 1] = c[1] .. ": " .. M.summarise(c[1], c[2]) end
    if #runs > 0 then return "a menu whose options run " .. table.concat(runs, "; ") end
  end
  if name == "write" or name == "edit" or name == "multi_edit" then return tostring(input.path or "(no path)") end
  -- the studio's pane tool: the action is the point of the ask (a terminal
  -- pane runs its command, a close drops a pane), so it leads
  if name == "workspace" then
    local parts = { tostring(input.action or "?") }
    for _, k in ipairs { "dir", "kind", "pane", "path", "command", "name" } do
      if input[k] ~= nil then parts[#parts + 1] = k .. "=" .. tostring(input[k]) end
    end
    return table.concat(parts, " ")
  end
  if name == "apply_patch" then
    local ts = M.patch_targets(input)
    return ts and (#ts .. " file(s): " .. table.concat(ts, ", ")) or "(a patch that does not parse)"
  end
  -- a foreign agent: who runs it, with what reach, on what task
  if name == "spawn" and type(input.backend) == "string" and input.backend ~= "boggart" then
    local task = tostring(input.task or "")
    if #task > 200 then task = task:sub(1, 200) .. "..." end
    return string.format("%s agent%s%s: %s", input.backend,
      type(input.name) == "string" and (" " .. input.name) or "",
      input.worktree == true and " (own worktree)" or "", task)
  end
  local h = input.command or input.path or input.query or input.name or input.title
  return h and tostring(h) or ""
end

local function vis_w(s)
  if sys and sys.width then return sys.width(s) end
  return #(s or "")
end

-- Prefer the studio's patience differ when that module is on the path; the
-- small lua/diff.lua hunk is the TUI fallback. Same record shape either way.
local function load_differ()
  local ok, d = pcall(require, "core.diff")
  if ok and d and d.compute then return d end
  ok, d = pcall(require, "diff")
  if ok and d and d.compute then return d end
  return nil
end

-- apply_patch's ask: one record holding every file's hunk, so the person
-- approves the whole patch in one answer, having seen all of it. Each target
-- is resolved now and checked again when the approved call runs (BMUX-247).
local function patch_request(rec, input, ws)
  local P = require("patch")
  local files = P.parse(input.patch)
  local ts = M.patch_targets(input)
  if not (files and ts) then return rec end
  rec.targets = {}
  for _, p in ipairs(ts) do
    rec.targets[#rec.targets + 1] = { path = p, resolved = M.target_of(p, ws) }
    local tgt = M.outside_workspace(p, ws) and M.target_of(p, ws)
    if tgt and tgt ~= p then rec.summary = tostring(rec.summary) .. " [" .. p .. " -> " .. tgt .. "]" end
  end
  local diff = load_differ()
  local changes = diff and P.plan(files, { cwd = input.cwd })
  if not changes then return rec end
  local hunk, added, removed = {}, 0, 0
  for _, c in ipairs(changes) do
    local d = diff.compute(c.old or "", c.new or "")
    local head = c.kind == "move" and (c.path .. " -> " .. c.dest) or c.path
    hunk[#hunk + 1] = { " ", string.format("=== %s %s (+%d -%d)", c.kind, head, d.added, d.removed) }
    for _, row in ipairs(d.hunk or {}) do hunk[#hunk + 1] = row end
    added, removed = added + d.added, removed + d.removed
  end
  rec.diff = { added = added, removed = removed, hunk = hunk, start_line = 1,
               unchanged = added == 0 and removed == 0 and #changes == 0 }
  return rec
end

-- read_current(path) -> what a write would replace: the file's content, ""
-- when nothing is there yet, or nil when it is not a regular file or is too
-- big to show as a diff.
M.DIFF_MAX = 4 * 1024 * 1024
local function read_current(path)
  if type(path) ~= "string" then return "" end
  if not (sys and sys.stat) then return "" end
  local kind, _, size = sys.stat(path)
  if kind == nil then return "" end
  if kind ~= "file" or (tonumber(size) or 0) > M.DIFF_MAX then return nil end
  local f = io.open(path, "rb")
  if not f then return "" end
  local data = f:read("*a")
  f:close()
  return data or ""
end

-- credential_of(name, input) -> { label, id } | nil: the server and account a
-- call uses: an MCP server's tool, or the tracker one serves
-- (mcphost.credential), or git's or gh's own login (gitlogin.of). Kept with the ask, so the approved call can be checked
-- against it (BBONE-146). One that cannot be worked out has no id, and matches
-- nothing, not even itself.
function M.credential_of(name, input)
  local t = bog and bog.tools and bog.tools.registry and bog.tools.registry[name]
  local server = type(t) == "table" and type(t.mcp) == "table" and t.mcp.server or nil
  local ok, c = pcall(function()
    if name == "tracker" and type(input) == "table" then
      local to = require("tracker_core").goes_to(input)
      server = to and to.server or nil
    end
    if server then return require("mcphost").credential(server) end
    return require("gitlogin").of(name, input)
  end)
  if ok then return c end
  return { label = server and tostring(server) .. " (its configuration cannot be read)"
    or "a git or GitHub login that cannot be worked out" }
end

-- credential_changed(ask) -> what the call would use NOW, when that is not
-- what the ask (a live one, or a stored waitpoint row) was approved for.
function M.credential_changed(rec)
  local name = rec.name or rec.tool
  local was = type(rec.credential) == "table" and rec.credential or nil
  local now = M.credential_of(name, rec.input)
  if not was and not now or was and now and now.id and was.id == now.id then return nil end
  return now and now.label or "none that is configured"
end

-- Build the record the UI shows and the coroutine waits on. For write/edit
-- this includes a diff of what would happen, so the user can read it first.
local build_request
function M.request(name, input, st)
  local rec = build_request(name, input, st)
  rec.credential = M.credential_of(name, input)
  if rec.summary ~= nil then rec.summary = printable(rec.summary) end
  return rec
end
function build_request(name, input, st)
  local rec = { name = name, input = input or {}, decision = nil,
                summary = M.summarise(name, input) }
  local ws = type(st) == "table" and st.workspace or nil
  if name == "apply_patch" then return patch_request(rec, input or {}, ws) end
  -- a call a child agent wants to make on another machine (lua/machines.lua):
  -- its files are not here, so the card shows what that machine sent
  if name == "machine_call" then
    for k, v in pairs(require("machines").request(rec.input)) do rec[k] = v end
    return rec
  end
  -- publish_tool: the ask carries the exact source being published, as a diff
  -- against the shared copy it would replace (BBONE-139).
  if name == "publish_tool" then
    local okr, r = pcall(function() return require("toolshare").review(input) end)
    if okr and r then
      rec.summary, rec.path = r.summary, r.label
      local diff = load_differ()
      if diff then rec.diff = diff.compute(r.old, r.new) end
    end
    return rec
  end
  if name == "write" or name == "edit" or name == "multi_edit" then
    local path = input and input.path
    rec.path = path
    -- Where the write lands now, kept with the ask: the approved call is
    -- checked against it when it runs (BMUX-247, M.target_changed).
    rec.resolved = type(path) == "string" and M.target_of(path, ws) or nil
    local diff = load_differ()
    if diff then
      -- the file the write would open: the path as resolved against the
      -- workspace (a thread's worktree), not the process's cwd, and only a
      -- regular file of bounded size -- a FIFO there would block this read
      -- and the agent with it (BSWARM-61)
      local old = read_current(rec.resolved)
      local new
      if old == nil then
        new = nil
      elseif name == "write" then
        new = (input and input.content) or ""
      elseif name == "multi_edit" then
        new = require("patch").apply_edits(old, input and input.edits)
        if not new then return rec end
      else
        local needle = (input and input.old) or ""
        local first = old:find(needle, 1, true)
        local second = first and old:find(needle, first + 1, true)
        if not first or second then return rec end
        new = old:sub(1, first - 1) .. ((input and input.new) or "")
            .. old:sub(first + #needle)
      end
      if new then
        rec.diff = diff.compute(old, new)
        rec.summary = diff.summary and diff.summary(rec.diff, path or "(no path)") or rec.summary
      end
    end
    -- Where the write lands, when that is outside the workspace (BMUX-238): a
    -- dangling link's name or a '../' spelling says nothing about it, and the
    -- human answering the ask must see the real place.
    local target = type(path) == "string" and M.outside_workspace(path, ws) and rec.resolved or nil
    if target and target ~= path then
      rec.target = target
      rec.summary = tostring(rec.summary or "") .. " -> " .. target
    end
  end
  return rec
end

-- target_changed(rec, st?) -> the place the asked write would land NOW, when
-- that differs from where it landed when the ask was raised (a link or a
-- path component repointed while the ask waited, BMUX-247); nil when it is
-- the same, or the ask was not a write.
function M.target_changed(rec, st)
  if type(rec) ~= "table" then return nil end
  if type(rec.targets) == "table" then
    local ws = (type(st) == "table" and st.workspace) or rec.workspace
    for _, t in ipairs(rec.targets) do
      local now = M.target_of(t.path, ws)
      if now ~= t.resolved then return now or "(unresolvable: a link loop)" end
    end
    return nil
  end
  if rec.resolved == nil then return nil end
  local path = type(rec.input) == "table" and rec.input.path or rec.path
  if type(path) ~= "string" then return nil end
  local ws = (type(st) == "table" and st.workspace) or rec.workspace
  local now = M.target_of(path, ws)
  if now ~= rec.resolved then return now or "(unresolvable: a link loop)" end
  return nil
end

-- Styled run-lines for the approval bar (Contract B).
function M.runs(rec, width)
  width = math.max(8, math.floor(tonumber(width) or 80))
  local ACCENT, TEXT, DIM, GOOD, ERR = "e1e1e6", "97979c", "525257", "7fb77e", "f77483"
  local lines = {}
  local function add(runs) lines[#lines + 1] = runs end
  add({ { text = "approve  ", fg = ACCENT, attr = { bold = true } },
        { text = tostring(rec.name or "tool"), fg = ACCENT },
        { text = rec.path and ("  " .. printable(rec.path)) or "", fg = TEXT } })
  local sum = tostring(rec.summary or ""):gsub("\n", " ")
  if #sum > width - 2 then sum = sum:sub(1, width - 5) .. "..." end
  if sum ~= "" then add({ { text = "  " .. sum, fg = TEXT } }) end
  -- Why it is asking, when a guard or a rule (rather than the mode) is the
  -- reason. Being asked without being told why is how people learn to hit "a".
  if rec.why then add({ { text = "  why: " .. tostring(rec.why), fg = DIM } }) end
  if type(rec.credential) == "table" then
    add({ { text = "  as: " .. printable(tostring(rec.credential.label)), fg = DIM } })
  end
  add({ { text = "  y/enter yes   n/esc no   a always   shift-tab mode", fg = DIM } })
  if rec.diff and rec.diff.hunk and not rec.diff.unchanged then
    local n = 0
    for _, row in ipairs(rec.diff.hunk) do
      if n >= 8 then
        add({ { text = "  …", fg = DIM } })
        break
      end
      local kind, text = row[1], row[2] or ""
      local fg = (kind == "+" and GOOD) or (kind == "-" and ERR) or DIM
      local mark = (kind == " " and "  ") or (kind .. " ")
      if vis_w(mark .. text) > width then
        text = (text or ""):sub(1, math.max(0, width - 4))
      end
      add({ { text = mark .. text, fg = fg } })
      n = n + 1
    end
  end
  return lines
end

-- ---------------------------------------------------------------------------
-- Rules: a policy engine over the mode enum
-- ---------------------------------------------------------------------------
--
-- The four modes answer "how much should it ask?" and nothing else, so the only
-- way to say "git is fine but never touch ~/.ssh" was to sit there answering
-- prompts. Rules add the missing axis -- WHICH call, not just which tool -- as
-- plain data that can be read before a run, diffed, shipped in a pack, and
-- handed to a sub-agent. The mode enum stays exactly as it was and remains the
-- default when no rule matches; nothing here removes a capability.
--
--   permissions = {
--     ["*"] = "ask",
--     bash  = { ["*"] = "ask", ["git *"] = "allow", ["sudo *"] = "deny" },
--     edit  = { ["src/**"] = "allow", ["~/.ssh/**"] = "deny" },
--     read  = { ["**/.env"] = "deny" },
--   }
--
-- Resolution, in order, with the FIRST answer winning:
--   1. an explicit per-tool entry: the runtime tool_policy (the "always
--      allow" a human just gave in this session), then the persisted
--      Allow/Ask/Block table (lua/toolpolicy.lua), whose block no session
--      grant overrides (see explicit_entry)
--   2. a guard verdict (doom loop / outside the workspace / a secret file)
--   3. a rule match, last match wins within a tool's table, the tool's own
--      table beating the "*" catch-all
--   4. the mode enum, unchanged
--
-- An agent may NARROW what it inherited and never widen it: a sub-agent's rules
-- can turn allow into ask or deny, never deny into allow. That is what makes a
-- per-agent profile a safety property rather than a suggestion.
M.rules = M.rules or {}

local RANK = { allow = 1, ask = 2, deny = 3 }
local tool_globs  -- below, with the tool-name globs
local bash_rule   -- below, with the shell reader it needs
local function stricter(a, b)
  if not a then return b end
  if not b then return a end
  return (RANK[a] or 0) >= (RANK[b] or 0) and a or b
end
M.stricter = stricter

-- Glob -> Lua pattern. `**` crosses separators, `*` does not, `?` is one
-- character. `~` and `$HOME` expand so a rule can name a home-relative path.
local function expand_home(s)
  local home = (sys and sys.home and sys.home()) or os.getenv("HOME") or ""
  s = s:gsub("^~", home)
  s = s:gsub("%$HOME", home)
  return s
end

-- Which tools have a PATH as their subject. It matters because `/` is a
-- separator in a path and an ordinary character in a shell command: making `*`
-- stop at a slash is what lets "src/*" mean one directory level, and is exactly
-- wrong for "sudo *", which must match "sudo rmdir /tmp/x". So segmentation is
-- a property of the subject, not of the pattern.
M.PATH_TOOLS = { read = true, write = true, edit = true, multi_edit = true, apply_patch = true, list = true }

-- patch_targets(input) -> the paths an apply_patch call touches (relative ones
-- joined to its cwd), or nil when the patch does not parse.
function M.patch_targets(input)
  if type(input) ~= "table" then return nil end
  local cwd = (type(input.cwd) == "string" and input.cwd ~= "") and input.cwd or nil
  return (require("patch").targets(input.patch, cwd))
end
-- Tools that run in a directory the model names (`cwd`): the workspace guard
-- applies to that directory as it does to a path tool's path.
-- integrate (BSWARM-22) runs git in `cwd` and can move that repository's
-- base branch, so it sits behind the same boundary as commit and push.
M.CWD_TOOLS = { commit = true, push = true, integrate = true }

-- in_workdir(dir, name, input) -> input with the paths a tool takes made
-- absolute under `dir`: a path tool's `path` (list defaults to the root), a
-- git tool's `cwd` and test_run's `root` (default the root). bash starts in the agent's root
-- through tools.bash_dir. A child working in a worktree of its own (BMUX-148)
-- reads and writes there, never in the process's directory; the permission
-- guard then judges the absolute path it will really open. Here rather than
-- in thread.lua so a worker actor running such a child's turn can apply it.
function M.in_workdir(dir, name, input)
  if type(input) ~= "table" or type(dir) ~= "string" or dir == "" then return input end
  local function abs(p)
    if type(p) ~= "string" or p == "" then return dir end
    if p:sub(1, 1) == "/" or p:sub(1, 1) == "~" then return p end
    if p == "." then return dir end
    return dir .. "/" .. p:gsub("^%./", "")
  end
  local out
  local function set(k, v)
    if not out then out = {}; for a, b in pairs(input) do out[a] = b end end
    out[k] = v
  end
  if name == "apply_patch" then
    -- its paths are inside the patch, relative to cwd: anchor cwd instead
    set("cwd", abs(input.cwd))
  elseif M.PATH_TOOLS[name] then
    if input.path ~= nil or name == "list" then set("path", abs(input.path)) end
  elseif M.CWD_TOOLS[name] then
    set("cwd", abs(input.cwd))
  elseif name == "test_run" then
    set("root", abs(input.root))
  elseif name == "worktree" or name == "find_references" then
    if type(input.path) == "string" and input.path ~= "" then set("path", abs(input.path)) end
  end
  return out or input
end

function M.glob(pattern, subject, segmented)
  if pattern == nil or subject == nil then return false end
  if segmented == nil then segmented = true end
  pattern, subject = tostring(pattern), tostring(subject)
  if pattern == "*" or pattern == "**" then return true end
  pattern = expand_home(pattern)
  local star = segmented and "[^/]*" or ".*"
  local any = segmented and "[^/]" or "."
  local out, i, n = "^", 1, #pattern
  while i <= n do
    local c = pattern:sub(i, i)
    if c == "*" then
      if pattern:sub(i + 1, i + 1) == "*" then
        out = out .. ".*"        -- ** always crosses separators
        i = i + 2
        if pattern:sub(i, i) == "/" then i = i + 1 end
      else
        out = out .. star
        i = i + 1
      end
    elseif c == "?" then
      out = out .. any
      i = i + 1
    else
      out = out .. c:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0")
      i = i + 1
    end
  end
  return subject:match(out .. "$") ~= nil
end

-- ---- tool-name globs (BSWARM-25) ----------------------------------------
--
-- tool_policy, rules and agent_rules are keyed by tool name, and a key may be
-- a glob over the name: "mcp__panel__*" covers every tool one MCP server
-- exposes, "*stop*" every tool with stop in its name. A tool's name has no
-- separators, so `*` matches any run of characters. An exact key always beats
-- a glob; among globs the one with the most literal characters is the most
-- specific. The bare "*" stays what it was: the catch-all.
local function is_name_glob(k)
  return type(k) == "string" and k ~= "*" and k:find("[%*%?]") ~= nil
end
local function literal_len(k) return #(k:gsub("[%*%?]", "")) end

-- tool_globs(tbl, name) -> the glob keys of tbl matching name, least specific
-- first (ties by key, so the order is the same on every run).
tool_globs = function(tbl, name)
  local hits = {}
  if type(tbl) ~= "table" or type(name) ~= "string" then return hits end
  for k in pairs(tbl) do
    if is_name_glob(k) and M.glob(k, name, false) then hits[#hits + 1] = k end
  end
  table.sort(hits, function(a, b)
    local la, lb = literal_len(a), literal_len(b)
    if la ~= lb then return la < lb end
    return a < b
  end)
  return hits
end

-- tool_entry(tbl, name) -> the value tbl holds for a tool: its exact key,
-- else the most specific matching glob, else tbl["*"]. Two globs equally
-- specific with different verdicts give the stricter one; a value that is not
-- a verdict counts as strictest, so the caller's "invalid policy" deny wins.
local function verdict_rank(v) return RANK[v] or 4 end
function M.tool_entry(tbl, name)
  if type(tbl) ~= "table" or type(name) ~= "string" then return nil end
  local v = tbl[name]
  if v ~= nil then return v end
  local hits = tool_globs(tbl, name)
  local best = hits[#hits]
  if best then
    local top = literal_len(best)
    for i = #hits - 1, 1, -1 do
      local k = hits[i]
      if literal_len(k) ~= top then break end
      if verdict_rank(tbl[k]) > verdict_rank(tbl[best]) then best = k end
    end
    return tbl[best]
  end
  return tbl["*"]
end

-- explicit_entry(st, name) -> the standing per-tool verdict for name, or nil
-- when the mode decides. Two sources: st.tool_policy, what a person said in
-- this session ("always", the studio's picker, POST /permissions), and the
-- persisted table (lua/toolpolicy.lua, BBONE-142), what they said for good.
-- The session's word wins, except over a persisted block: a block is a tool
-- turned off on purpose, and an "always" given to some other ask must not
-- turn it back on. st.tool_table = false leaves the table out (a state built
-- to judge one call in isolation); a table on st is used in place of the
-- stored one.
function M.explicit_entry(st, name)
  if type(st) ~= "table" then return nil end
  local session = M.tool_entry(st.tool_policy, name)
  local stored
  if st.tool_table ~= false then
    local ok, tp = pcall(require, "toolpolicy")
    if ok then
      local entries = type(st.tool_table) == "table" and st.tool_table or nil
      local okv, v = pcall(tp.lookup, name, st.project, entries)
      stored = okv and v or nil
    end
  end
  if stored == "deny" then return "deny" end
  if session ~= nil then return session end
  return stored
end

-- tool_denied(st, name) -> true when st's tool policy turns `name` off
-- whatever its arguments: an explicit deny (exact or glob), an invalid entry
-- (decide_one denies those), or edit turned off for an edit-class tool. Rules
-- and guards judge arguments, so they are not consulted: this is what a
-- listing can hide without knowing the call (tools.search, tool_search).
function M.tool_denied(st, name)
  if type(st) ~= "table" or type(name) ~= "string" then return false end
  local e = M.explicit_entry(st, name)
  if e ~= nil and e ~= "allow" and e ~= "ask" then return true end
  return name ~= "edit" and M.EDIT_CLASS[name] == true
    and M.explicit_entry(st, "edit") == "deny"
end

-- What a rule matches against, per tool: the thing a human would name when
-- saying "not that one". Unknown tools match on a compact rendering of their
-- input so a rule can still address them.
function M.subject(name, input)
  input = input or {}
  if name == "bash" then return tostring(input.command or "") end
  -- the ship tools act on a repository: their subject is where they run
  if M.CWD_TOOLS[name] then
    local cwd = input.cwd
    return (type(cwd) == "string" and cwd ~= "") and cwd or "."
  end
  -- kv acts on a key: a rule can name keys ("config.*") as it names paths
  if name == "kv" then return tostring(input.key or "") end
  local path = input.path or input.file or input.filename
  if path then return tostring(path) end
  local one = input.name or input.query or input.url or input.pattern or input.title
  return one and tostring(one) or ""
end

-- last_match(list, hit) -> the verdict a list of rule tables gives, later ones
-- winning. An entry is a table of pattern -> verdict, or a verdict standing for
-- every call. hit(pattern, verdict) says whether a pattern applies.
-- Rule tables are keyed by pattern, and pairs order is not stable, so "last
-- match wins" is taken over a sorted key list to keep the answer the same for
-- the same table.
local function last_match(list, hit)
  local verdict
  for _, tbl in ipairs(list) do
    if type(tbl) == "string" then verdict = tbl
    elseif type(tbl) == "table" then
      local keys = {}
      for k in pairs(tbl) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      for _, pat in ipairs(keys) do
        local v = tbl[pat]
        if type(v) == "string" and hit(pat, v) then verdict = v end
      end
    end
  end
  return verdict
end

-- Resolve a rule table. Returns "allow"/"ask"/"deny" or nil for "no opinion".
-- Within one tool's table the LAST matching pattern wins, so a broad rule can
-- be written first and the exceptions after it, which is how everyone else's
-- config reads and therefore how people will expect this to behave.
function M.rule_for(name, input, rules)
  rules = rules or M.rules
  if type(rules) ~= "table" then return nil end
  local list = { rules["*"] }   -- the catch-all first...
  local function add(v) if v ~= nil then list[#list + 1] = v end end
  -- an edit rule speaks for every tool that edits the way edit does, so a
  -- deny on edit cannot be stepped around with multi_edit or apply_patch
  if name ~= "edit" and M.EDIT_CLASS[name] then
    for _, k in ipairs(tool_globs(rules, "edit")) do add(rules[k]) end
    add(rules.edit)
  end
  -- then the tool-name globs that match, broadest first, so the most specific
  -- one has the last word ("mcp__panel__*" then "mcp__panel__panel_list_*")
  for _, k in ipairs(tool_globs(rules, name)) do add(rules[k]) end
  add(rules[name])              -- ...so the tool's own table wins
  if name == "bash" then return bash_rule(M.subject(name, input), list) end
  local subject = M.subject(name, input)
  local segmented = M.PATH_TOOLS[name] or false
  return last_match(list, function(pat) return M.glob(pat, subject, segmented) end)
end

-- ---- guards ---------------------------------------------------------------
--
-- Three things every peer now refuses by default and boggart did not notice at
-- all. Each is a default, not a law: a rule or an explicit tool_policy entry
-- resolves before them (see decide), so they can be turned off per project.

M.DOOM_LIMIT = 3     -- the same call this many times running is a loop

-- call_key(name, subject, input) -> what makes two calls the same one: the
-- tool and everything it was given. Not the subject: that is one argument, and
-- "" for a tool whose arguments it does not know, so the next page of a file
-- and the third record of a service would count as the same call again. A bash
-- command is the same with another timeout, not in another directory.
local function call_key(name, subject, input)
  if name == "bash" then
    return name .. "\0" .. subject .. (type(input.cwd) == "string" and "\0" .. input.cwd or "")
  end
  local ok, all = pcall(require("json").encode, input)  -- keys come out sorted
  if not ok or type(all) ~= "string" then return name .. "\0" .. subject end
  if #all > 256 then
    local okh, h = pcall(require, "hash_c")
    if okh and type(h) == "table" and h.sha256 then all = h.sha256(all) end
  end
  return name .. "\0" .. all
end
-- Files whose whole content is a credential: keys, tokens, password stores.
-- Matched against the path as written AND where it really lands (a relative
-- path in a session whose cwd is $HOME, a link to ~/.ssh), see is_credential.
-- .npmrc is home-only: a project's .npmrc is usually just registry settings
-- an agent has every reason to edit.
M.SECRETS = { "**/.env", "**/.env.*", "**/id_rsa", "**/id_ed25519", "**/id_ecdsa", "**/id_dsa",
              "**/.ssh/**", "**/.aws/credentials", "**/.netrc", "**/_netrc",
              "**/.git-credentials", "**/.config/git/credentials",
              "**/.config/gh/hosts.yml", "**/.docker/config.json", "**/.kube/config",
              "**/.gnupg/**", "**/.pgpass", "**/.pypirc", "~/.npmrc",
              "**/.cargo/credentials", "**/.cargo/credentials.toml", "**/.gem/credentials",
              "**/.config/gcloud/credentials.db", "**/.config/gcloud/access_tokens.db",
              "**/.config/gcloud/application_default_credentials.json",
              "**/.config/gcloud/legacy_credentials/**", "**/.azure/accessTokens.json",
              "**/.azure/msal_token_cache.*",
              -- the tokens of a serve's owner (lua/control.lua)
              "**/.boggart/serve/**" }

local function is_path_tool(name) return M.PATH_TOOLS[name] == true end

-- is_credential(path) -> true when a path names a file the credential guard
-- protects (M.SECRETS). Front ends use it too: a file it names is never read
-- to show anyone (acp's diff, for one).
local serve_of = {}
local function names_secret(path)
  for _, pat in ipairs(M.SECRETS) do
    if M.glob(pat, path, true) then return true end
  end
  -- the same folder of a data directory that is not ~/.boggart, or is a link
  local home = rawget(_G, "bog") and bog.userdir
  if type(home) ~= "string" then return path == os.getenv("BOGGART_SERVE_TOKEN_FILE") end
  if serve_of.home ~= home then
    serve_of = { home = home, dir = home .. "/serve/", real = (require("uv").fs_realpath(home) or home) .. "/serve/" }
  end
  local at = path .. "/"
  return at:sub(1, #serve_of.dir) == serve_of.dir or at:sub(1, #serve_of.real) == serve_of.real
    or path == os.getenv("BOGGART_SERVE_TOKEN_FILE")
end
-- ws, when given, is where a relative path is taken from (a thread's
-- worktree); without it, the process's cwd.
function M.is_credential(path, ws)
  if type(path) ~= "string" or path == "" then return false end
  if names_secret(path) then return true end
  -- the spelling can hide the file: "hosts.yml" from ~/.config/gh, or a link
  -- named notes.txt that points at ~/.git-credentials
  local okt, target = pcall(M.target_of, path, ws)
  return okt and type(target) == "string" and target ~= path and names_secret(target) or false
end

-- Fold a path to absolute normal form: relative paths are joined to `base`,
-- '.', '..' and '//' collapse, and there is no trailing '/'. Purely textual;
-- '..' above the root stays at the root. Not a boundary check on its own: a
-- '..' after a symlink climbs from the link's target, which only resolve()
-- below can see, so outside_workspace uses this only when uv is missing.
local function normalise(p, base)
  if p:sub(1, 1) ~= "/" then p = (base or "/") .. "/" .. p end
  local out = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #out > 0 then out[#out] = nil end
    elseif seg ~= "." then
      out[#out + 1] = seg
    end
  end
  return "/" .. table.concat(out, "/")
end
M.normalise = normalise

-- Resolve an absolute path the way the kernel would open it, including paths
-- that do not exist yet. Components are walked left to right: each existing
-- one is lstat'd and a symlink is replaced by its target (absolute targets
-- restart at '/'), so a '..' that follows a link climbs from the link's
-- TARGET, not from its spelling. Folding '..' textually first would turn
-- repo/link/../secret into repo/secret while the kernel opens
-- <target's parent>/secret (BMUX-122). Once a component is missing, nothing
-- below it can be a link, so the rest folds textually until a '..' climbs
-- back to an existing prefix, where lstat resumes. Returns nil on a symlink
-- loop or an unreadable link; callers treat nil as outside. Synchronous
-- (uv.fs_* without a callback); without uv it falls back to normalise().
local MAX_LINKS = 40
local function resolve(p, uv)
  if not uv or not uv.fs_lstat or not uv.fs_readlink then return normalise(p) end
  local todo = {}
  local function push(path)          -- todo is a stack: next component on top
    local segs = {}
    for seg in path:gmatch("[^/]+") do segs[#segs + 1] = seg end
    for i = #segs, 1, -1 do todo[#todo + 1] = segs[i] end
  end
  push(p)
  local out, missing, links = {}, 0, 0  -- missing: trailing components known absent
  while #todo > 0 do
    local seg = table.remove(todo)
    if seg == ".." then
      if #out > 0 then
        out[#out] = nil
        if missing > 0 then missing = missing - 1 end
      end
    elseif seg ~= "." then
      out[#out + 1] = seg
      if missing > 0 then
        missing = missing + 1
      else
        local cur = "/" .. table.concat(out, "/")
        local st = uv.fs_lstat(cur)
        if not st then
          missing = 1
        elseif st.type == "link" then
          links = links + 1
          if links > MAX_LINKS then return nil end
          local target = uv.fs_readlink(cur)
          if type(target) ~= "string" or target == "" then return nil end
          out[#out] = nil
          if target:sub(1, 1) == "/" then out = {} end
          push(target)
        end
      end
    end
  end
  return "/" .. table.concat(out, "/")
end
M.resolve_path = resolve  -- (M.resolve, below, answers an approval ask)

local function under(p, root)
  if root == "/" then return true end
  return p == root or p:sub(1, #root + 1) == root .. "/"
end

-- Is `path` outside the workspace? Inside means: cwd itself, a path under
-- cwd .. "/", or a path under one of the current project's roots (a task
-- worktree registered beside the repo is a root). Every side is resolved by
-- resolve() -- symlinks followed component by component, '..' applied to the
-- resolved prefix -- so "/x/repo-other" is not inside "/x/repo", and neither
-- a symlink inside cwd that points away nor "link/../x" climbing from its
-- target can reach outside cwd and every root unnoticed.
local function join(p, base)
  if p:sub(1, 1) == "/" then return p end
  return (base or "/") .. "/" .. p
end

-- The directory relative paths resolve against: the workspace a state names
-- (a thread's worktree, BMUX-244), else the process's cwd.
local function base_dir(ws, uv)
  local cwd = (type(ws) == "string" and ws ~= "" and ws) or (sys and sys.cwd and sys.cwd()) or "."
  if cwd:sub(1, 1) ~= "/" then cwd = join(cwd, (uv and uv.cwd and uv.cwd()) or "/") end
  return cwd
end
local function uv_mod()
  local okuv, uv = pcall(require, "uv")
  if not okuv or type(uv) ~= "table" then return nil end
  return uv
end

-- target_of(path, ws?) -> the absolute path a write to `path` would open
-- (links followed, '..' climbed from where they lead), or nil on a link loop.
-- A relative path is taken from ws (a thread's worktree) when given.
function M.target_of(path, ws)
  if type(path) ~= "string" or path == "" then return nil end
  path = expand_home(path)
  local uv = uv_mod()
  return resolve(join(path, base_dir(ws, uv)), uv)
end

-- outside_workspace(path, ws?) -> true when `path` lands outside the
-- workspace. ws, when given, IS the workspace (a thread's worktree): a
-- relative path is taken from it and only what is under it is inside -- not
-- the process's cwd, not the project's other roots (BMUX-244). Without ws the
-- workspace is the cwd plus the current project's roots.
-- Child worktrees by parent workspace (both resolved): add_child_root(parent
-- worktree, child worktree) puts the child's tree inside the parent's
-- workspace -- and inside the cwd's, when the cwd is the parent's worktree --
-- while the child runs; remove_child_root takes it out again.
-- threadkids registers exactly the trees it made for a spawn, nothing else.
M.child_roots = {}
function M.add_child_root(ws, root)
  local uv = uv_mod()
  local k = resolve(base_dir(ws, uv), uv)
  local r = resolve(join(root, "/"), uv)
  if not (k and r) then return false end
  M.child_roots[k] = M.child_roots[k] or {}
  M.child_roots[k][r] = true
  return true
end
function M.remove_child_root(ws, root)
  local uv = uv_mod()
  local k = resolve(base_dir(ws, uv), uv)
  local r = resolve(join(root, "/"), uv)
  local set = k and M.child_roots[k]
  if set and r then
    set[r] = nil
    if next(set) == nil then M.child_roots[k] = nil end
  end
end

function M.outside_workspace(path, ws)
  if type(path) ~= "string" or path == "" then return false end
  path = expand_home(path)
  local uv = uv_mod()
  local cwd = base_dir(ws, uv)
  local rcwd = resolve(cwd, uv) or normalise(cwd)
  local full = resolve(join(path, cwd), uv)
  if not full then return true end              -- a link loop: never inside
  if under(full, rcwd) then return false end
  -- the worktrees of this thread's children (BMUX-148): a child's call is
  -- judged by every state in its chain -- its parent thread's (ws is the
  -- parent's worktree) and the ones with no workspace of their own, which
  -- judge against the process's cwd, the parent's worktree while its turn
  -- runs -- and its own tree is inside each of them
  for root in pairs(M.child_roots[rcwd] or {}) do
    if under(full, root) then return false end
  end
  if type(ws) == "string" and ws ~= "" then return true end
  -- project roots: optional (absent or storeless in some modes)
  local okp, proj = pcall(require, "project")
  if okp and type(proj) == "table" and type(proj.roots) == "function" then
    local okr, roots = pcall(proj.roots)
    if okr and type(roots) == "table" then
      for _, r in ipairs(roots) do
        if type(r) == "string" and r ~= "" then
          local cr = resolve(join(expand_home(r), cwd), uv)
          if cr and under(full, cr) then return false end
        end
      end
    end
  end
  return true
end

-- ---- what a bash command reaches (BMUX-243) --------------------------------
--
-- An "always" for bash is the person saying "stop asking about commands in
-- this workspace". It is never a grant to write anywhere else. The OS jail
-- (lua/jail.lua, docs/sandbox.md) holds a command inside the workspace only
-- when it is on (by default, unattended runs where the OS has one), so the
-- boundary is also checked on the command's text: under an "always" a command still asks
-- when any word in it names a path outside the workspace (absolute, '~',
-- '../', or a name that is a link pointing out), when it changes directory out
-- or to somewhere the text does not say (a bare `cd`, `cd -`), or when it
-- holds an expansion that could hide a path ($VAR, ${...}, $(...),
-- backticks), since the text alone cannot say where that lands. A command
-- with none of those (`make test`, `echo x > out.txt`, `git status`) runs
-- under the always. This is a check on what the command names, not a
-- sandbox: without the jail a program it starts can still open what it
-- likes, which is the reason a narrow "always" is the most bash ever gets
-- without a rule.
M.BASH_DEVICES = { ["/dev/null"] = true, ["/dev/stdout"] = true, ["/dev/stderr"] = true,
                   ["/dev/stdin"] = true, ["/dev/tty"] = true }

-- The directory a bash call starts in: the state's workspace (a thread's
-- worktree), else where tools.bash starts it.
local function bash_base(st)
  if type(st) == "table" and type(st.workspace) == "string" and st.workspace ~= "" then return st.workspace end
  local T = package.loaded.tools
  if type(T) == "table" and type(T.bash_dir) == "function" then
    local ok, d = pcall(T.bash_dir)
    if ok and type(d) == "string" and d ~= "" then return d end
  end
  return nil
end

-- ---- reading a command the way the shell does (BMUX-243) -------------------
--
-- Splitting the text on spaces and punctuation is not what sh does with it,
-- and every difference is a way past the check: `\.\./x` is `../x` to sh,
-- `.''./x` is `../x`, `{../..,.}/x` expands to `../../x`, and `ou[t]-link`
-- matches a link the text never spells. So the command is lexed with sh's
-- quoting rules (backslash, '...', "...", comments, operators, here-docs),
-- each word keeps which of its characters were unquoted, and the things the
-- text alone cannot settle -- a brace expansion, a glob in a directory name,
-- `~user`, $'...' quoting -- are reported as unjudgeable, so they ask.

local SH_OPS = { "<<<", "<<-", "&&", "||", ";;", "<<", ">>", ">&", "<&", "&>", ">|", "|&",
                 ";", "&", "|", "<", ">", "(", ")" }

-- sh_lex(text, open_to_end) -> tokens, heredoc bodies; or nil, why. A token
-- is { op = "..." } or { w = value, m = mask } where mask has one character
-- per byte of value: "u" when it was unquoted (so it can glob/expand), "q"
-- when quoting or a backslash made it literal.
--
-- Separators are what sh takes them to be: space, tab and newline. A carriage
-- return is an ordinary character to sh, so it is one here too (`EOF\r` is
-- not the delimiter `EOF`).
--
-- open_to_end: an unclosed quote takes the rest of the text as quoted, rather
-- than failing. sh stops with a syntax error at that quote, so it runs at
-- most the commands before it; reading the rest as one quoted word (which is
-- then read again as a command, below) judges more than sh could run, never
-- less. Used for nested text, where a stray apostrophe is common, and
-- to find denied commands in text that does not lex ($'...' is read as '...').
--
-- toks.expands: a $ or a backtick will be replaced before the command runs.
-- toks.subs: the text of each command substitution, wherever sh runs one (in
-- double quotes and here-docs too). An op's glued: a word ended right against
-- it (`2>x`).

-- sub_text(s, p) -> what the substitution starting at p runs, and where it ends
local function sub_text(s, p)
  local n = #s
  if s:sub(p, p) == "`" then
    local out, i = {}, p + 1
    while i <= n and s:sub(i, i) ~= "`" do
      if s:sub(i, i) == "\\" and s:find("^[`$\\]", i + 1) then i = i + 1 end
      out[#out + 1] = s:sub(i, i); i = i + 1
    end
    return table.concat(out), i
  end
  local depth, i, dq = 1, p + 2, false
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" then i = i + 1
    elseif c == '"' then dq = not dq
    elseif c == "'" and not dq then i = s:find("'", i + 1, true) or n
    elseif c == "$" and s:sub(i + 1, i + 1) == "(" then depth = depth + 1; i = i + 1
    elseif c == "(" and not dq then depth = depth + 1
    elseif c == ")" and (not dq or depth > 1) then
      depth = depth - 1
      if depth == 0 then break end
    end
    i = i + 1
  end
  local text = s:sub(p + 2, i - 1)
  -- a case pattern's `)` closes nothing, so the count is off: take the rest
  if text:find("%f[%w]case%f[%W]") then return s:sub(p + 2), n end
  return text, i
end

local function sh_lex(s, open_to_end)
  local toks, bodies, pending = {}, {}, {}
  local i, n = 1, #s
  local w, m, started = {}, {}, false
  local want_delim = nil
  local sub_end, arith_end = 0, 0
  toks.subs = {}
  local function expansion(p)
    local c = s:sub(p, p)
    if p > sub_end and (c == "`" or s:sub(p, p + 1) == "$(") then
      toks.subs[#toks.subs + 1], sub_end = sub_text(s, p)
    end
    if c == "`" or (c == "$" and s:find("^[%w_{(@*#?!$-]", p + 1)) then toks.expands = true end
  end
  local function finish()
    if started then
      local tok = { w = table.concat(w), m = table.concat(m) }
      if want_delim then
        pending[#pending + 1] = { delim = tok.w, strip = want_delim == "<<-",
                                  quoted = tok.m:find("q", 1, true) ~= nil }
        want_delim = nil
      end
      toks[#toks + 1] = tok
    end
    w, m, started = {}, {}, false
  end
  local function add(c, q) w[#w + 1] = c; m[#m + 1] = string.rep(q, #c); started = true end
  local function read_bodies()
    -- i sits just after an unquoted newline: the queued here-docs' bodies follow
    for _, h in ipairs(pending) do
      local lines = {}
      while i <= n do
        local e = s:find("\n", i, true) or (n + 1)
        local line = s:sub(i, e - 1)
        i = e + 1
        local cmp = h.strip and line:gsub("^\t+", "") or line
        if cmp == h.delim then break end
        lines[#lines + 1] = line
      end
      bodies[#bodies + 1] = table.concat(lines, "\n")
      if not h.quoted and bodies[#bodies]:find("[`$]") then
        toks.expands = true
        local b, p = bodies[#bodies], 1
        while p <= #b do
          local c = b:sub(p, p)
          if c == "\\" then p = p + 1
          elseif c == "`" or b:sub(p, p + 1) == "$(" then toks.subs[#toks.subs + 1], p = sub_text(b, p) end
          p = p + 1
        end
      end
    end
    pending = {}
  end
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" then
      local d = s:sub(i + 1, i + 1)
      if d == "\n" then i = i + 2
      elseif d == "" then add("\\", "q"); i = i + 1
      else add(d, "q"); i = i + 2 end
    elseif c == "'" then
      local e = s:find("'", i + 1, true)
      if not e then
        if not open_to_end then return nil, "an unclosed quote" end
        e = n + 1
      end
      add(s:sub(i + 1, e - 1), "q"); started = true; i = e + 1
    elseif c == '"' then
      local j, buf = i + 1, {}
      while true do
        local d = s:sub(j, j)
        if d == "" then
          if not open_to_end then return nil, "an unclosed quote" end
          break
        end
        if d == '"' then break end
        if d == "\\" then
          local e = s:sub(j + 1, j + 1)
          if e == "$" or e == "`" or e == '"' or e == "\\" then buf[#buf + 1] = e; j = j + 2
          elseif e == "\n" then j = j + 2
          else buf[#buf + 1] = "\\"; j = j + 1 end
        else expansion(j); buf[#buf + 1] = d; j = j + 1 end
      end
      add(table.concat(buf), "q"); started = true; i = j + 1
    elseif c == "$" and (s:sub(i + 1, i + 1) == "'" or s:sub(i + 1, i + 1) == '"') then
      if not open_to_end then return nil, "$'...' quoting" end
      toks.expands = true; i = i + 1
    elseif c == " " or c == "\t" then
      finish(); i = i + 1
    elseif c == "\n" then
      finish(); toks[#toks + 1] = { op = "\n" }; i = i + 1
      if #pending > 0 then read_bodies() end
    elseif c == "#" and not started then
      local e = s:find("\n", i, true)
      i = e or (n + 1)
    elseif c:find("[;&|<>()]") then
      local glued = started
      finish()
      local op
      for _, o in ipairs(SH_OPS) do
        if s:sub(i, i + #o - 1) == o then op = o; break end
      end
      -- inside (( )) a << shifts, and starts no here-doc
      if op == "(" and s:sub(i + 1, i + 1) == "(" and i > arith_end then
        local _, e = sub_text(s, i - 1)
        arith_end = e
      end
      toks[#toks + 1] = { op = op, glued = glued }
      i = i + #op
      if (op == "<<" or op == "<<-") and i > arith_end then want_delim = op end
    else
      expansion(i); add(c, "u"); i = i + 1
    end
  end
  finish()
  if #pending > 0 then read_bodies() end
  return toks, bodies
end

local CMD_SEP = { [";"] = true, ["&"] = true, ["&&"] = true, ["||"] = true, ["|"] = true,
                  ["|&"] = true, ["("] = true, [")"] = true, ["\n"] = true, [";;"] = true }
local CMD_KEEP = { ["if"] = true, ["then"] = true, ["else"] = true, ["elif"] = true, ["do"] = true,
                   ["while"] = true, ["until"] = true, ["!"] = true, ["{"] = true, ["time"] = true,
                   ["exec"] = true, ["command"] = true, ["builtin"] = true, ["nohup"] = true,
                   ["eval"] = true, ["coproc"] = true }
local GLOB_MAX = 512

-- ---- rules over a command line --------------------------------------------
--
-- One line can run many commands, so a bash rule is matched against each of
-- them and not only against the text as a whole: an allow has to cover them
-- all, and a deny or an ask applies when any one matches.

-- words that may stand in front of a command in the shell's grammar, and the
-- ones that end a compound
local GRAMMAR = { ["if"] = true, ["then"] = true, ["else"] = true, ["elif"] = true, ["do"] = true,
                  ["while"] = true, ["until"] = true, ["!"] = true, ["{"] = true, ["time"] = true }
local CLOSERS = { ["}"] = true, ["fi"] = true, ["done"] = true, ["esac"] = true }
-- commands that run the rest of their words
local RUNNERS = { command = true, builtin = true, exec = true, nohup = true, eval = true, env = true,
                  coproc = true, sudo = true, doas = true, nice = true, ionice = true, timeout = true,
                  gtimeout = true, time = true, stdbuf = true, setsid = true, caffeinate = true,
                  chrt = true, taskset = true, unbuffer = true }
-- the ones whose first plain word is not the command (a duration, a priority)
local RUNNER_ARG = { timeout = true, gtimeout = true, chrt = true, taskset = true }
-- git's options before the subcommand that take the next word
local GIT_VALUED = { ["-C"] = true, ["-c"] = true, ["--git-dir"] = true, ["--work-tree"] = true,
                     ["--namespace"] = true, ["--config-env"] = true, ["--attr-source"] = true }

-- plain_words(words) -> what the command could be once the words in front of
-- it are taken away: assignments, runner words with their options, a
-- directory, and for git the options before the subcommand. A list, because
-- the text does not say which options take the next word (`env -u X git`), so
-- both readings are kept. The command's name is given in lower case as well:
-- on a disk that ignores case `GIT` runs git.
local function plain_words(words)
  local out, n, seen = {}, #words, {}
  local function from(i)
    if i > n or seen[i] then return end
    seen[i] = true
    local w = words[i]
    local base = w:match("[^/]*$")
    if RUNNERS[base] or RUNNERS[base:lower()] then
      local arg = RUNNER_ARG[base:lower()]
      local function rest(k)
        if k > n then return end
        if words[k]:sub(1, 1) == "-" then rest(k + 1); k = k + 2 end
        from(k)
        if arg then from(k + 1) end
      end
      return rest(i + 1)
    end
    if w:find("^[%a_][%w_]*%+?=") then return from(i + 1) end
    local cmd = { base ~= "" and base or w }
    local k = i + 1
    if cmd[1]:lower() == "git" then
      while k <= n and words[k]:sub(1, 1) == "-" do k = k + (GIT_VALUED[words[k]] and 2 or 1) end
    end
    for a = k, n do cmd[#cmd + 1] = words[a] end
    out[#out + 1] = table.concat(cmd, " ")
    if cmd[1] ~= cmd[1]:lower() then
      cmd[1] = cmd[1]:lower(); out[#out + 1] = table.concat(cmd, " ")
    end
  end
  from(1)
  return out
end

-- simple_commands(line) -> { { text =, full =, plain = {...} }, ... }, readable,
-- nested. text is the command's words joined by one space, quotes resolved and
-- redirections left out; full has the files it is redirected to as well, when
-- there are any; words and opens are the same as lists, opens only the files
-- written to. readable is false when the text does not settle what will
-- run: it does not lex, or an expansion or a brace list stands for words it
-- does not show. nested is the text of each command substitution in it.
local function simple_commands(line)
  local readable = true
  local toks = sh_lex(line)
  if not toks then readable, toks = false, sh_lex(line, true) end
  if toks.expands then readable = false end
  -- cmd.exe has its own quoting, which this reader does not know
  if sys.caps().shell_kind == "cmd" and (line:find("['^%%]") or line:find('\\[&|<>"]')) then readable = false end
  local out = {}
  -- dash reads `a &>f` as `a &` and `>f`, bash as one redirection: split says
  -- which, and a line with one is read both ways
  local function read(split)
    local words, masks, target, files, opens = {}, {}, nil, {}, {}
    local function flush()
      while words[1] and GRAMMAR[words[1]] and not masks[1]:find("q", 1, true) do
        local w = table.remove(words, 1); table.remove(masks, 1)
        if w == "time" and words[1] == "-p" then table.remove(words, 1); table.remove(masks, 1) end
      end
      if words[1] == "function" and masks[1] == "uuuuuuuu" then
        table.remove(words, 1); table.remove(masks, 1); table.remove(words, 1); table.remove(masks, 1)
        return flush()
      end
      local text = table.concat(words, " ")
      -- a redirection of its own, or of a whole compound, still opens the file
      if #files > 0 or (words[1] and not (#words == 1 and CLOSERS[words[1]])) then
        out[#out + 1] = { text = text, full = #files > 0 and text .. table.concat(files) or nil,
          plain = plain_words(words), words = words, opens = opens }
      end
      words, masks, target, files, opens = {}, {}, nil, {}, {}
    end
    for _, t in ipairs(toks) do
      if t.op then
        if CMD_SEP[t.op] or (t.op == "&>" and split) then flush()
        elseif t.glued and not target and (words[#words] or ""):find("^%d+$") then
          words[#words], masks[#masks] = nil, nil   -- the 2 of 2>f
        end
        target = not CMD_SEP[t.op] and t.op or nil
      elseif target then                            -- the file it names
        local dup = target:sub(-1) == "&" and t.w:find("^[%d-]+$")
        if not dup and not target:find("^<<") and not M.BASH_DEVICES[t.w] then
          files[#files + 1] = " " .. target .. " " .. t.w
          if target:find(">", 1, true) then opens[#opens + 1] = t.w end
        end
        target = nil
      else
        words[#words + 1], masks[#masks + 1] = t.w, t.m
      end
    end
    flush()
  end
  local both = false
  for _, t in ipairs(toks) do
    both = both or t.op == "&>"
    if t.w and t.w:find("{", 1, true) then
      local bare = t.w:gsub("()(.)", function(p, c) return t.m:sub(p, p) == "u" and c or "_" end)
      if bare:find("{.*,.*}") or bare:find("{.*%.%..*}") then readable = false end
    end
  end
  read(true)
  if both then read(false) end
  return out, readable, toks.subs
end

local function catches_all(pat) return pat == "*" or pat == "**" end

bash_rule = function(line, list)
  local cmds, readable, nested = simple_commands(line)
  if #cmds == 0 and #nested == 0 then return last_match(list, function(pat) return M.glob(pat, line, false) end) end

  -- The tables no later tool-wide verdict replaces, and whether one of them
  -- names something it does not allow.
  local tables, limits = {}, false
  for _, tbl in ipairs(list) do
    if type(tbl) == "string" then tables = {} else tables[#tables + 1] = tbl end
  end
  last_match(tables, function(pat, v) limits = limits or (v ~= "allow" and not catches_all(pat)) end)

  local verdict
  -- A deny or an ask for any command, or for the line as a whole. "git push *"
  -- is `git push` with any arguments, none included. The catch-all waits for
  -- the pass below, so a command allowed as it is written stays allowed.
  local function restrict(text)
    local v = last_match(tables, function(pat)
      return not catches_all(pat) and (M.glob(pat, text, false) or M.glob(pat, text .. " ", false))
    end)
    if v ~= "allow" then verdict = stricter(verdict, v) end
  end
  restrict(line)
  local left = 200                       -- substitutions read; past it, ask
  local function restrict_all(list_, subs)
    for _, c in ipairs(list_) do
      restrict(c.text)
      for _, p in ipairs(c.plain) do restrict(p) end
    end
    for _, sub in ipairs(subs) do
      left = left - 1
      if left < 0 then if limits then verdict = stricter(verdict, "ask") end; return end
      local inner, _, deeper = simple_commands(sub)
      restrict_all(inner, deeper)
    end
  end
  restrict_all(cmds, nested)

  -- Then what each command gets. On an unreadable line a pattern's allow
  -- counts for nothing, so what is left is the catch-all.
  local function judge(text)
    return last_match(list, function(pat, v)
      return catches_all(pat) or ((readable or v ~= "allow") and M.glob(pat, text, false))
    end)
  end
  local covered = readable or not limits
  for _, c in ipairs(cmds) do
    -- a command that opens a file is more than the command: an allow has to
    -- match the redirection too
    local v = judge(c.full or c.text)
    -- a pattern may spell quotes and spaces as the line does
    if #cmds == 1 and v ~= "allow" then
      local raw = judge(line)
      v = raw == "allow" and raw or stricter(v, raw)
    end
    if v ~= "allow" then covered = false; verdict = stricter(verdict, v) end
  end
  return verdict or (covered and "allow" or nil)
end

-- bash_writes(command, base) -> the absolute paths a command can be seen to
-- write: what it redirects to, and what tee and sed -i are given, also inside
-- substitutions and sh -c '...'. A relative one is taken from base and from
-- every directory the command changes to. What a program opens by itself is not
-- seen (testrun.protect compares hashes for that).
local SHELLS = { sh = true, bash = true, zsh = true, dash = true, ksh = true, eval = true }
function M.bash_writes(command, base)
  if type(command) ~= "string" then return {} end
  local bases, out, seen, collecting = { base }, {}, {}, false
  local function add(w)
    if w == "" or M.BASH_DEVICES[w] then return end
    for _, b in ipairs(bases) do
      local p = join(expand_home(w), b)
      if not seen[p] then seen[p] = true; out[#out + 1] = p end
    end
  end
  local left = 200
  local function read(text, depth)
    left = left - 1
    if depth > 6 or left < 0 then return end
    local cmds, _, nested = simple_commands(text)
    for _, c in ipairs(cmds) do
      if collecting then for _, f in ipairs(c.opens) do add(f) end end
      local shell = false
      for i, w in ipairs(c.words) do
        local name = w:match("[^/]*$"):lower()
        if shell and w:find("[%s;&|<>]") then read(w, depth + 1) end
        shell = shell or SHELLS[name] or false
        if not collecting then
          if (name == "cd" or name == "pushd") and c.words[i + 1] and #bases < 32 then
            for k = 1, #bases do bases[#bases + 1] = join(expand_home(c.words[i + 1]), bases[k]) end
          end
        elseif name == "tee" or name == "sed" or name == "gsed" then
          local writes = name == "tee"
          for k = i + 1, #c.words do
            writes = writes or c.words[k]:find("^%-%a*i") ~= nil or c.words[k]:find("^%-%-in%-place") ~= nil
          end
          for k = i + 1, writes and #c.words or i do
            if c.words[k]:sub(1, 1) ~= "-" then add(c.words[k]) end
          end
        end
      end
    end
    for _, s in ipairs(nested) do read(s, depth + 1) end
  end
  read(command, 0)
  collecting, left = true, 200
  read(command, 0)
  return out
end

-- The switches of Boggart's own commands by which a person overrules the test
-- runner: `boggart test` flags, and fields of `boggart tracker criteria`. And
-- the one that changes a thread's sandbox, `boggart thread mode ID --sandbox`.
-- person_only(command) -> the switch a command gives, or nil. The commands
-- refuse them by themselves in a shell an agent drives; this also sees a call
-- that first drops the mark of such a shell (env -i boggart ...).
M.PERSON_SWITCHES = { test = { "--accept-drop", "--clear-tamper", "--quarantine-approve" }, criteria = { "tests_may_change=" },
  mode = { "--sandbox" } }
function M.person_only(command)
  if type(command) ~= "string" then return nil end
  local left = 200
  local function read(text, depth)
    left = left - 1
    if depth > 6 or left < 0 then return nil end
    local cmds, _, nested = simple_commands(text)
    for _, c in ipairs(cmds) do
      local shell, switches = false, nil
      for _, w in ipairs(c.words) do
        for _, s in ipairs(switches or {}) do if w:sub(1, #s) == s then return s end end
        switches = switches or M.PERSON_SWITCHES[w]
        if shell and w:find("%s") then
          local s = read(w, depth + 1)
          if s then return s end
        end
        shell = shell or SHELLS[w:match("[^/]*$"):lower()] or false
      end
    end
    for _, s in ipairs(nested) do
      local hit = read(s, depth + 1)
      if hit then return hit end
    end
  end
  return read(command, 0)
end

-- each_command(command, fn): fn(words, plain) for every command a line can be
-- seen to run, in the order written, substitutions and sh -c '...' included.
-- plain is what each could be without the words in front of it (plain_words).
function M.each_command(command, fn)
  local left = 200
  local function read(text, depth)
    left = left - 1
    if depth > 6 or left < 0 then return end
    local cmds, _, nested = simple_commands(text)
    for _, c in ipairs(cmds) do
      fn(c.words, c.plain)
      local shell = false
      for _, w in ipairs(c.words) do
        if shell and w:find("%s") then read(w, depth + 1) end
        shell = shell or SHELLS[w:match("[^/]*$"):lower()] or false
      end
    end
    for _, s in ipairs(nested) do read(s, depth + 1) end
  end
  read(command, 0)
end

-- protected(name, input, st) -> nil | verdict, why: the call would write a
-- file the project's test manifest protects (testrun.protect).
M.WRITE_TOOLS = { write = true, edit = true, multi_edit = true, apply_patch = true }
function M.protected(name, input, st)
  local targets
  if name == "bash" then
    local base = bash_base(st) or base_dir(st.workspace, uv_mod())
    if type(input.cwd) == "string" and input.cwd ~= "" then base = join(expand_home(input.cwd), base) end
    targets = {}
    for _, p in ipairs(M.bash_writes(input.command, base)) do
      local dir, leaf = p:match("^(.*)/([^/]*)$")
      local h = leaf and leaf:find("[*?]") and uv_mod() and uv_mod().fs_scandir(dir == "" and "/" or dir)
      if h then                                     -- tests/*.py: what it is now
        for _ = 1, 5000 do
          local entry = uv_mod().fs_scandir_next(h)
          if not entry then break end
          if M.glob(leaf, entry, true) then targets[#targets + 1] = dir .. "/" .. entry end
        end
      else
        targets[#targets + 1] = p
      end
    end
  elseif M.WRITE_TOOLS[name] then
    targets = { M.subject(name, input) }
  else
    return nil
  end
  local verdict, why
  for _, p in ipairs(targets) do
    local real = M.target_of(p, st.workspace)
    if real then
      local v, w = require("testrun.protect").check(real)
      if v == "deny" then return v, w end
      if v then verdict, why = v, w end
    end
  end
  return verdict, why
end

-- bash_reach(command, st) -> nil when every path the command names is inside
-- the workspace, else the word that is not (or why it cannot be judged).
--
-- The readers below share a context cx: cx.root is the directory bash starts
-- in, cx.bases every directory the command could be in when it reaches a word
-- (the start, and after a named cd each place a cd could take it; see
-- M.bash_reach), and cx.cds the cd targets read so far. A relative word is
-- judged from every base.
local reach_text
local function reach_path(word, st, start, root)
  if word == "" or M.BASH_DEVICES[word] or word:find("^/dev/fd/%d+$") then return nil end
  local abs = word
  if abs:sub(1, 1) ~= "/" and abs:sub(1, 1) ~= "~" and start then abs = start .. "/" .. abs end
  local ws = st and st.workspace
  -- without a thread's worktree the workspace is the cwd and the project's
  -- roots, plus the directory bash starts in
  if M.outside_workspace(abs, ws) and (ws or not root or M.outside_workspace(abs, root)) then
    return word
  end
  return nil
end

-- glob_tokens(leaf, mask) -> the glob as a list of { star = true } and
-- { cls = a Lua pattern item for one character }, or nil when it cannot say
local function glob_tokens(leaf, mk)
  local out, p, n = {}, 1, #leaf
  while p <= n do
    local c, u = leaf:sub(p, p), mk:sub(p, p) == "u"
    if u and c == "*" then out[#out + 1] = { star = true }; p = p + 1
    elseif u and c == "?" then out[#out + 1] = { cls = "." }; p = p + 1
    elseif u and c == "[" then
      local q, set = p + 1, { "[" }
      if leaf:sub(q, q) == "!" or leaf:sub(q, q) == "^" then set[#set + 1] = "^"; q = q + 1 end
      local first = true
      while q <= n and (first or leaf:sub(q, q) ~= "]") do
        local d = leaf:sub(q, q)
        if d == "-" and not first and leaf:sub(q + 1, q + 1) ~= "]" then set[#set + 1] = "-"
        elseif d:find("%w") then set[#set + 1] = d
        else set[#set + 1] = "%" .. d end
        first = false; q = q + 1
      end
      if q > n then return nil end      -- no closing ']': sh takes '[' literally; be safe
      set[#set + 1] = "]"
      out[#out + 1] = { cls = table.concat(set) }; p = q + 1
    else
      out[#out + 1] = { cls = c:find("%w") and c or ("%" .. c) }; p = p + 1
    end
  end
  for _, t in ipairs(out) do
    if t.cls and not pcall(string.find, "", t.cls) then return nil end
  end
  return out
end

-- glob_pattern(leaf, mask) -> a Lua pattern matching the names sh would
-- match with this glob, or nil when it cannot say (then everything counts)
local function glob_pattern(leaf, mk)
  local toks = glob_tokens(leaf, mk)
  if not toks then return nil end
  local out = { "^" }
  for _, t in ipairs(toks) do out[#out + 1] = t.star and ".*" or t.cls end
  out[#out + 1] = "$"
  local pat = table.concat(out)
  if not pcall(string.find, "", pat) then return nil end
  return pat
end

-- glob_matches(tokens, s, prefix) -> can the glob match s (prefix: match some
-- name that starts with s)?
local function glob_matches(toks, s, prefix)
  local memo = {}
  local function m(ti, si)
    local key = ti * 65536 + si
    if memo[key] ~= nil then return memo[key] end
    local r
    if si > #s then
      r = true
      if not prefix then
        for k = ti, #toks do if not toks[k].star then r = false; break end end
      end
    elseif ti > #toks then r = false
    elseif toks[ti].star then r = m(ti + 1, si) or m(ti, si + 1)
    else r = s:sub(si, si):find("^" .. toks[ti].cls .. "$") ~= nil and m(ti + 1, si + 1) end
    memo[key] = r
    return r
  end
  return m(1, 1)
end

-- one piece of a word (the word, or a part of it split at '=' or ','), with
-- its quoting mask: tilde, globs, then the path itself
local function reach_part(v, mk, st, start, root)
  if v == "" then return nil end
  if v:sub(1, 1) == "-" then          -- an option glued to its value: -o/x, -I../inc
    local rest = v:match("^%-+%a*(.*)$") or ""
    mk = mk:sub(#v - #rest + 1); v = rest
    if v == "" then return nil end
  end
  if v:sub(1, 1) == "~" and mk:sub(1, 1) == "u" and v ~= "~" and v:sub(2, 2) ~= "/" then
    return v .. " (a ~ path the text does not settle)"
  end
  local globbed = false
  for p = 1, #v do
    if mk:sub(p, p) == "u" and v:sub(p, p):find("[*?%[]") then globbed = true; break end
  end
  if globbed and (v == "[" or v == "[[") then globbed = false end
  if not globbed then return reach_path(v, st, start, root) end
  -- a glob: allowed only in the last name, and only when nothing it could
  -- match in that directory is outside (a link pointing out, or '..')
  local slash = v:match("^.*()/")
  local dir, leaf = ".", v
  if slash then
    for p = 1, slash do
      if mk:sub(p, p) == "u" and v:sub(p, p):find("[*?%[]") then
        return v .. " (a glob in a directory name)"
      end
    end
    dir, leaf = v:sub(1, slash - 1), v:sub(slash + 1)
    if dir == "" then dir = "/" end
  end
  local bad = reach_path(dir, st, start, root)
  if bad then return v end
  local absdir = dir
  if absdir:sub(1, 1) == "~" then absdir = expand_home(absdir)
  elseif absdir:sub(1, 1) ~= "/" and start then absdir = start .. "/" .. absdir end
  local names = (sys and sys.listdir and sys.listdir(absdir)) or {}
  if #names > GLOB_MAX then return v .. " (a glob over a large directory)" end
  local lmask = slash and mk:sub(slash + 1) or mk
  local pat = glob_pattern(leaf, lmask)
  local cands = {}
  for _, nm in ipairs(names) do
    -- a name that fails to convert is matched against everything (superset)
    if not pat or (nm:find(pat) and (nm:sub(1, 1) ~= "." or leaf:sub(1, 1) == ".")) then
      cands[#cands + 1] = nm
    end
  end
  if leaf:sub(1, 1) == "." or not pat then cands[#cands + 1] = ".." end
  for _, nm in ipairs(cands) do
    if reach_path(dir .. "/" .. nm, st, start, root) then return v .. " (matches " .. nm .. ")" end
  end
  return nil
end

-- a word judged from every directory the command could be in by then
local function reach_bases(v, mk, st, cx)
  for _, b in ipairs(cx.bases) do
    local r = reach_part(v, mk, st, b or nil, cx.root)
    if r then return r end
  end
  return nil
end

local function reach_word(tok, st, cx, depth)
  local v, mk = tok.w, tok.m
  if v == "" then return nil end
  -- a brace expansion makes words the text does not spell: an unquoted
  -- '{' ... '}' holding an unquoted ',' or '..' (anything else sh leaves be)
  for p = 1, #v do
    if mk:sub(p, p) == "u" and v:sub(p, p) == "{" then
      local q = p + 1
      while q <= #v and not (mk:sub(q, q) == "u" and v:sub(q, q) == "}") do q = q + 1 end
      if q <= #v then
        for r = p + 1, q - 1 do
          local c, u = v:sub(r, r), mk:sub(r, r) == "u"
          if u and (c == "," or (c == "." and v:sub(r + 1, r + 1) == "." and mk:sub(r + 1, r + 1) == "u")) then
            return v .. " (a brace expansion)"
          end
        end
      end
    end
  end
  -- quoted text that is itself a command (sh -c '...', eval "...", a pipe
  -- into sh) is read as one too
  if mk:find("q", 1, true) and v:find("[%s;&|<>()'\"\\`{}*?%[~#$]") then
    local r = reach_text(v, st, depth + 1, true, cx)
    if r then return r end
  end
  local r = reach_bases(v, mk, st, cx)
  if r then return r end
  if v:find("[=,]") then
    local p = 1
    for piece, e in v:gmatch("([^=,]*)()") do
      local r2 = reach_bases(piece, mk:sub(p, e - 1), st, cx)
      if r2 then return r2 end
      p = e + 1
    end
  end
  return nil
end

-- Words that change the shell's own directory. Wherever one appears -- in
-- command position or not, after `eval`, `command -p`, `time -p` or any other
-- prefix, inside an alias or a trap -- it must name its target, and the target
-- must be inside the workspace (the target is checked like any other word).
-- Telling command position apart is what the analyser would have to get right
-- for every prefix sh has; it does not try. `echo cd` asks too.
local CD_WORDS = { cd = true, pushd = true, popd = true }

-- An option that runs a command in another directory: `-C dir` (git, make,
-- tar, env, alone, last in a cluster as in `tar -xC dir`, or glued as in
-- `make -Cdir`), and env's --chdir and make's --directory, which GNU programs
-- also take shortened. dir_option(word, mask) -> the directory and its mask
-- when the word holds it, true when the next word is it, nil when the word is
-- no such option. Read for any program: a wrong guess (`grep -C 3`) only adds
-- a place to judge later words from.
local DIR_LONG = { "chdir", "directory" }
local function dir_option(w, mk)
  if w:find("^%-%a*C$") then return true end
  local at = w:match("^%-%l*C()")
  if at then return w:sub(at), mk:sub(at) end
  local name, eq = w:match("^%-%-(%l%l+)()")
  if not name or (eq <= #w and w:sub(eq, eq) ~= "=") then return nil end
  for _, long in ipairs(DIR_LONG) do
    if long:sub(1, #name) == name then
      if eq > #w then return true end
      return w:sub(eq + 1), mk:sub(eq + 1)
    end
  end
  return nil
end

-- what a word would run if it were a command, an alias body or an assignment's
-- value: its last '='-separated piece (`alias x=cd` runs `cd` as `x`)
local function cmd_name(w) return w:match("([^=]*)$") or w end

local function has_glob(w, mk)
  for p = 1, #w do
    if mk:sub(p, p) == "u" and w:sub(p, p):find("[*?%[]") then return true end
  end
  return false
end

-- The names a glob must never be able to become: the words the checks below
-- find by name. sh expands a glob against the directory when the command
-- runs, and a file of that name can be made between the check and the run
-- (the write tool can make one), so a glob that could match one of these asks
-- whatever the directory holds now: `c?`, `c[d]`, `c*`, `ev?l`, `comman?`.
--
-- The words that take NAME=value arguments and set them for what follows: in
-- a command that holds one (anywhere, as with cd), a glob that could match a
-- name starting `CDPATH=` asks too (`export *.txt` and a file named
-- `CDPATH=..:a.txt`).
local ASSIGNERS = { export = true, declare = true, typeset = true, readonly = true, ["local"] = true,
                    env = true }
local GLOB_NAMES = { "cd", "pushd", "popd", "source", ".", "alias", "eval", "CDPATH", "cdable_vars" }
for k in pairs(CMD_KEEP) do GLOB_NAMES[#GLOB_NAMES + 1] = k end
for k in pairs(ASSIGNERS) do GLOB_NAMES[#GLOB_NAMES + 1] = k end
-- cd first: a glob that could be several of them is reported as the one a
-- reader knows
table.sort(GLOB_NAMES, function(a, b)
  if (a == "cd") ~= (b == "cd") then return a == "cd" end
  return a < b
end)
local GLOB_PREFIXES = { "CDPATH=" }

-- glob_name(word, mask, assigns) -> the checked name a glob in this word could
-- expand to (the word, or a piece of it between '='), or nil. assigns: the
-- command holds an ASSIGNERS word, so CDPATH=... counts as well.
local function glob_name(w, mk, assigns)
  if w == "[" or w == "[[" or not has_glob(w, mk) then return nil end
  local pieces = { { w, mk } }
  if w:find("=", 1, true) then
    local p = 1
    for piece, e in w:gmatch("([^=]*)()") do
      pieces[#pieces + 1] = { piece, mk:sub(p, e - 1) }
      p = e + 1
    end
  end
  for i, pc in ipairs(pieces) do
    if has_glob(pc[1], pc[2]) then
      local toks = glob_tokens(pc[1], pc[2])
      if not toks then return "a name the check cannot read" end
      for _, nm in ipairs(GLOB_NAMES) do
        if glob_matches(toks, nm, false) then return nm end
      end
      if i == 1 and assigns then
        for _, pre in ipairs(GLOB_PREFIXES) do
          if glob_matches(toks, pre, true) then return pre .. "..." end
        end
      end
    end
  end
  return nil
end

reach_text = function(command, st, depth, nested, cx)
  if depth > 6 then return "a command nested too deeply to read" end
  -- nested text that does not read as a command still asks; an unclosed
  -- quote in it is read to the end (see sh_lex)
  if nested and command:find("%$['\"]") then return "$'...' or $\"...\" quoting in quoted text" end
  local toks, bodies = sh_lex(command, nested)
  if not toks then
    if nested then return "quoted text that cannot be read as a command (" .. tostring(bodies) .. ")" end
    return bodies
  end
  local cdpath = os.getenv("CDPATH")
  local assigns = false
  for _, t in ipairs(toks) do
    if t.w and ASSIGNERS[cmd_name(t.w)] then assigns = true; break end
  end
  local at_cmd, after_prefix = true, false
  for k, t in ipairs(toks) do
    if t.op then
      at_cmd = CMD_SEP[t.op] or false
      after_prefix = false
    else
      local w = t.w
      local name = cmd_name(w)
      -- what makes cd go somewhere its target does not say
      if w:find("CDPATH", 1, true) or w:find("cdable_vars", 1, true) then
        return "a change to how cd finds directories (" .. w .. ")"
      end
      local gname = glob_name(w, t.m, assigns)
      if gname then
        return "a glob the shell could expand to " .. gname .. ", which changes where or what the command runs ("
          .. w .. ")"
      end
      -- an alias changes what later words run; a sourced script runs in this
      -- shell, so it can change directory for the rest of the command
      if name == "alias" then return "an alias, which changes what later words run" end
      if name == "source" or (at_cmd and name == ".") then
        return "a script sourced into the shell (" .. w .. ")"
      end
      if CD_WORDS[name] then
        if cdpath and cdpath ~= "" then return "a cd under CDPATH" end
        -- with nowhere named it goes home (or back, or round the stack): not a
        -- place the text names
        local named = false
        for j = k + 1, #toks do
          local a = toks[j]
          if a.op then break end
          local c1 = a.w:sub(1, 1)
          if a.w == "-" or (name ~= "cd" and c1 == "+") then named = false; break end
          if c1 ~= "-" then named = a; break end
        end
        -- an empty target is unspecified in POSIX (some shells go home)
        if name == "popd" or not named or named.w == "" then
          return "a cd to a directory the command does not name"
        end
        -- a glob target goes wherever it matches when the command runs
        if has_glob(named.w, named.m) then return "a cd to a glob (" .. named.w .. ")" end
        -- every later word is judged from where this goes, too (M.bash_reach)
        cx.cds[#cx.cds + 1] = named.w
      end
      local dir, dmask = dir_option(w, t.m)
      if dir == true then
        local nxt = toks[k + 1]
        dir, dmask = nxt and nxt.w, nxt and nxt.m
      elseif dir then
        local r = reach_bases(dir, dmask, st, cx)
        if r then return r end
      end
      if dir and dir ~= "" then
        if has_glob(dir, dmask) then return "a directory given as a glob (" .. dir .. ")" end
        cx.cds[#cx.cds + 1] = dir
      end
      -- find runs these in each directory it finds, which the text cannot say
      if w == "-execdir" or w == "-okdir" then
        return "a command run in the directories find picks (" .. w .. ")"
      end
      -- eval joins its words and runs them as a command: read them as one
      if name == "eval" then
        local parts = {}
        for j = k + 1, #toks do
          if toks[j].op then break end
          parts[#parts + 1] = toks[j].w
        end
        local r = reach_text(table.concat(parts, " "), st, depth + 1, true, cx)
        if r then return r end
      end
      -- an assignment, a keyword or a prefix (and the prefix's options) leaves
      -- the next word in command position
      if at_cmd then
        if CMD_KEEP[w] then after_prefix = true
        elseif after_prefix and w:sub(1, 1) == "-" then -- `command -p`, `time -p`
        elseif w:find("^[%w_]+=") then -- an assignment
        else at_cmd = false; after_prefix = false end
      end
      local r = reach_word(t, st, cx, depth)
      if r then return r end
    end
  end
  -- a here-doc's body is input to the command, and a shell reads input as a
  -- command (`sh <<EOF`): it is read the same way
  for _, b in ipairs(bodies) do
    local r = reach_text(b, st, depth + 1, true, cx)
    if r then return r end
  end
  return nil
end

function M.bash_reach(command, st)
  if type(command) ~= "string" then return "no command" end
  if command:find("`", 1, true) then return "a backtick substitution" end
  if command:find("%$[%w_{(@*#?!$-]") then return "a shell expansion ($...)" end
  local root = bash_base(st)
  local cx = { root = root, bases = { root or false }, cds = {} }
  local r = reach_text(command, st, 0, false, cx)
  if r or #cx.cds == 0 then return r end
  -- A named cd moves every word after it: `cd sub && touch link/x` opens
  -- sub/link/x, and sub/link can point out. Loops, functions and traps run
  -- text out of the order it is written in, and a cd in an `if` may or may
  -- not run, so the command is read again with every word judged from every
  -- directory its cds could reach, in any order: the start, each target taken
  -- from the start, and each target taken from one of those that is a
  -- directory now, until nothing new turns up. A target that lands outside
  -- is itself a word judged from each of those, so it asks.
  local uv = uv_mod()
  local bases, seen = {}, {}
  local function add(p)
    local key = resolve(p, uv) or p
    if seen[key] then return end
    seen[key] = true
    bases[#bases + 1] = p
  end
  add(root or base_dir(st and st.workspace, uv))
  local i = 1
  while i <= #bases do
    for _, tgt in ipairs(cx.cds) do
      local nb = join(expand_home(tgt), bases[i])
      local keep = i == 1
      if not keep and uv and uv.fs_stat then
        local s = uv.fs_stat(nb)
        keep = type(s) == "table" and s.type == "directory"
      end
      if keep then add(nb) end
      if #bases > 32 then return "more places for the command's cds to reach than can be judged" end
    end
    i = i + 1
  end
  return reach_text(command, st, 0, false, { root = root, bases = bases, cds = {} })
end

-- special_file(path, ws?) -> true when path exists and is neither a regular
-- file nor a directory (links followed). ws as for is_credential.
function M.special_file(path, ws)
  if type(path) ~= "string" or path == "" or not (sys and sys.stat) then return false end
  local okt, target = pcall(M.target_of, path, ws)
  if not okt or type(target) ~= "string" then return false end
  return sys.stat(target) == "other"
end

-- Keys under config.* are boggart's settings: the stored permission mode
-- (config.perm.mode) and the setup command a new thread worktree runs trusted
-- (config.thread.setup). A model that could write them could raise its own
-- mode or run a command at the next thread open with nobody asked. Reading
-- them is fine. sql reaches the same table, and its "query" path runs any
-- statement, so a mutating statement that names the kv table counts too.
M.CONFIG_PREFIX = "config."
local SQL_MUTATORS = { "insert", "update", "delete", "replace", "drop", "alter", "create", "attach", "upsert" }
function M.writes_config(name, input)
  if type(input) ~= "table" then return false end
  -- the persisted per-tool table is a config.* key (lua/toolpolicy.lua)
  if name == "policy.update" then return true end
  if name == "kv" then
    if input.op ~= "set" and input.op ~= "del" then return false end
    local key = type(input.key) == "string" and input.key or ""
    -- an empty key is refused by the tool; a key is matched as stored
    return key:sub(1, #M.CONFIG_PREFIX) == M.CONFIG_PREFIX
  end
  if name == "sql" then
    local q = type(input.sql) == "string" and input.sql:lower() or ""
    -- the test runner's memory, and a person's leave to change tests
    if not (q:find("%f[%w_]kv%f[^%w_]") or q:find("testrun_", 1, true) or q:find("tests_may_change", 1, true)) then
      return false
    end
    for _, w in ipairs(SQL_MUTATORS) do
      if q:find("%f[%w_]" .. w .. "%f[^%w_]") then return true end
    end
    return false
  end
  return false
end

function M.guard(name, input, st)
  st = st or M.state()
  input = input or {}
  if st.guards == false then return nil end
  local subject = M.subject(name, input)
  -- "Always allow" is the human saying stop asking. A guard that can only ask
  -- (outside the workspace, the same call again) has nothing left to add once
  -- they have said that, and honouring it only by re-asking is how a button
  -- clicked "allow" came straight back. Credentials stay denied regardless.
  local waived = st.approve_all == true

  -- the tests that judge the work are not the worker's to change; "always"
  -- does not lift it
  local pv, pwhy = M.protected(name, input, st)
  if pv then return pv, pwhy, "boundary" end
  local switch = name == "bash" and M.person_only(input.command)
  if switch then
    return "deny", "person-only: " .. switch .. (switch == "--sandbox" and " changes a thread's sandbox" or " overrules the test runner")
      .. ", so a person gives it, in their own terminal", "boundary"
  end

  -- a secret, read or written, is denied unless a rule says otherwise
  if is_path_tool(name) then
    if M.is_credential(subject, st.workspace) then
      return "deny", "that file holds credentials"
    end
    -- A FIFO, socket or device is not a file: opening one blocks (a FIFO
    -- with no writer hangs the whole agent) or reaches a device (BSWARM-61).
    if M.special_file(subject, st.workspace) then
      return "deny", "not a regular file (a FIFO, socket or device)"
    end
    if M.outside_workspace(subject, st.workspace) and not waived then
      return "ask", "outside the workspace", "boundary"
    end
  end
  if M.CWD_TOOLS[name] and M.outside_workspace(subject, st.workspace) and not waived then
    return "ask", "outside the workspace", "boundary"
  end
  -- boggart's own settings are not the model's to change (BSWARM-59)
  if M.writes_config(name, input) and not waived then
    return "ask", "changes boggart's settings (config.*)", "config"
  end

  -- the same call, over and over: the model is stuck, and running it again is
  -- at best waste and at worst a runaway. Ask rather than deny, because a
  -- retry loop is sometimes legitimate and the human can say so.
  st.recent = st.recent or {}
  local key = call_key(name, subject, input)
  local last = st.recent[#st.recent]
  if last and last.key == key then
    last.n = last.n + 1
    if last.n >= M.DOOM_LIMIT and not waived then
      return "ask", string.format("the same %s call %d times running", name, last.n)
    end
  else
    st.recent[#st.recent + 1] = { key = key, n = 1 }
    if #st.recent > 8 then table.remove(st.recent, 1) end
  end
  return nil
end

-- bash_cwd(input, st) -> nil | verdict, why for a bash call whose `cwd` is
-- outside the workspace. It gets the answer a write in that directory would:
-- the rules for `write` speak for it, a credentials directory is denied, and
-- otherwise it asks. A rule for bash names commands, not places, so it has no
-- say here. An allow has to name where the directory really is, links
-- followed; a deny counts for the path as written too.
function M.bash_cwd(input, st)
  local cwd = type(input) == "table" and input.cwd
  if type(cwd) ~= "string" or cwd == "" then return nil end
  -- where the tool will go: taken from the directory bash starts in
  local base = bash_base(st) or base_dir(st.workspace, uv_mod())
  local dir = join(cwd, base)
  if not M.outside_workspace(dir, base) or not M.outside_workspace(dir, st.workspace) then return nil end
  local real = M.target_of(dir)
  local function rule_at(d)
    return d and M.rule_for("write", { path = (d:gsub("/+$", "")) .. "/.boggart-cwd" }, st.rules or M.rules)
  end
  local rule = rule_at(real)
  local why = "starts outside the workspace, in " .. (real or cwd)
  if rule == "deny" or rule_at(dir) == "deny" then return "deny", why end
  if st.guards == false then return nil end
  if not real or M.is_credential(real .. "/.boggart-cwd") then
    return "deny", "that directory holds credentials or is a link loop"
  end
  if rule == "ask" then return "ask", why end
  if rule == "allow" or st.approve_all == true then return nil end
  return "ask", why
end

-- The full decision for one call. Returns verdict, why.
-- policy_for stays the mode-only answer for the callers (and front ends) that
-- have a tool name but no input yet. effect, when given, is the effect the
-- call's trusted descriptor declares; smart mode gates by it.
local decide_one
-- apply_patch is judged path by path: each file the patch touches is decided
-- as an edit of that path would be (rules, the credential and workspace
-- guards, policy scopes), and the call gets the strictest answer. The paths
-- come from the patch, never from a `path` argument the caller adds.
function M.decide(name, input, st, effect)
  if name ~= "apply_patch" then return decide_one(name, input, st, effect) end
  st = st or M.state()
  local ts = M.patch_targets(input)
  if not ts or #ts == 0 then return decide_one(name, {}, st, effect) end
  local verdict, why
  for _, p in ipairs(ts) do
    local v, w = decide_one(name, { path = p }, st, effect)
    if verdict == nil or RANK[v] > RANK[verdict] then verdict, why = v, w end
    if verdict == "deny" then break end
  end
  return verdict, why
end

function decide_one(name, input, st, effect)
  st = st or M.state()
  if st.mode == "chat" then return "deny", "chat mode does not permit tools" end
  if st.mode ~= nil and not M.MODE_RANK[st.mode] then return "deny", M.bad_mode("mode", st.mode) end
  if st.mode == "plan" and not M.PLAN_TOOLS[name] then
    return "deny", "plan mode is read-only: put the change in your plan instead"
  end
  local explicit = M.explicit_entry(st, name)
  if explicit and explicit ~= "allow" and explicit ~= "ask" and explicit ~= "deny" then
    return "deny", "invalid tool policy"
  end
  -- edit turned off is every edit-class tool turned off
  if name ~= "edit" and M.EDIT_CLASS[name] and M.explicit_entry(st, "edit") == "deny" then
    explicit = "deny"
  end

  local rule = M.rule_for(name, input, st.rules or M.rules)
  local guard, why, kind = M.guard(name, input, st)
  -- A rule is an explicit statement about THIS call and outranks a guard's
  -- default -- except that a rule can never soften a deny into an allow when
  -- the guard found credentials, which is the one case worth being rude about.
  --
  -- A tool_policy "allow" is the per-tool "always" a human gave in answer to
  -- one ask (the inbox's always, BMUX-240). It covers that tool inside the
  -- workspace and never widens the boundary: a write outside it (a '../'
  -- path, a link whose target is outside) still asks, whatever "always"
  -- grants are held. Only a rule, which names paths, can allow one.
  local verdict = stricter(rule, explicit)
  if guard and (not verdict or guard == "deny" or ((kind == "boundary" or kind == "config") and rule == nil)) then
    verdict = stricter(verdict, guard)
  end
  -- The same holds for bash (BMUX-243): its "always" covers commands that
  -- stay in the workspace. One that names a path outside it, or hides one
  -- behind an expansion, still asks. A bash rule names its commands, so a
  -- rule's allow speaks for itself.
  if name == "bash" and explicit == "allow" and rule == nil and verdict == "allow" then
    -- read as it will run: from the directory the call names, if it names one
    local cmd = input and input.command
    if input and type(input.cwd) == "string" and input.cwd ~= "" and type(cmd) == "string" then
      cmd = "cd '" .. input.cwd:gsub("'", "'\\''") .. "' && " .. cmd
    end
    local reach = M.bash_reach(cmd, st)
    if reach then
      verdict, why = "ask", "outside the workspace: " .. tostring(reach)
        .. " (an always for bash covers commands inside the workspace)"
    end
  end
  if name == "bash" and verdict ~= "deny" then
    local cv, cwhy = M.bash_cwd(input, st)
    if cv and RANK[cv] > (RANK[verdict or "allow"] or 1) then verdict, why = cv, cwhy end
  end
  -- A choose option that carries `run` makes that call when it is picked
  -- (BMUX-245): the question is judged as the strictest of those calls. A
  -- tool run is judged as that tool; a slash command or Lua as bash.
  if name == "choose" and verdict ~= "deny" then
    local rv, rwhy = M.choose_runs(input, st)
    if rv and RANK[rv] > (RANK[verdict or "allow"] or 1) then verdict, why = rv, rwhy end
  end
  -- A foreign agent (spawn backend=claude|codex) runs its own edits and
  -- commands where no per-call ask reaches them (BSWARM-14/38): the spawn is
  -- judged as everything that child could do.
  if name == "spawn" and verdict ~= "deny" then
    local fv, fwhy = M.foreign_spawn(input, st)
    if fv and RANK[fv] > (RANK[verdict or "allow"] or 1) then verdict, why = fv, fwhy end
  end
  if name == "mcp_add" and verdict ~= "deny" then
    local mv, mwhy = M.mcp_unjailed(input, st)
    if mv and RANK[mv] > (RANK[verdict or "allow"] or 1) then verdict, why = mv, mwhy end
  end
  if name == "publish_tool" and verdict ~= "deny" then
    local pv, pwhy = M.publish_review(st)
    if pv and RANK[pv] > (RANK[verdict or "allow"] or 1) then verdict, why = pv, pwhy end
  end
  if not verdict then
    verdict = M.policy_for(name, st, input or {}, effect)
    why = nil
  end
  -- A bash call about to run unasked (auto mode, or an "always" for bash) gets
  -- a second look from the perm.bash ladder site, opt-in: it can only turn
  -- this allow into an ask, never the reverse. A rule names its commands, so
  -- a rule's allow is left alone.
  if name == "bash" and verdict == "allow" and rule == nil and type(input) == "table" then
    local sites = type(bog) == "table" and bog.ladder_sites
    if sites and sites.bash_guard then
      local okg, gv, gwhy = pcall(sites.bash_guard, input.command)
      if okg and gv == "ask" then verdict, why = "ask", gwhy end
    end
  end

  -- an agent narrows what it inherited, never widens it
  local agent = st.agent_rules and M.rule_for(name, input, st.agent_rules)
  if agent then verdict = stricter(verdict, agent) end
  -- Generic scopes are additional restrictions, never an alternate allow
  -- path. Descriptor/resource evaluators come from the trusted host registry.
  if st.policy ~= nil or st.policy_scopes ~= nil then
    local policy = require "policy"
    local compiled, err = st.policy
    if compiled == nil then compiled, err = policy.compile(st.policy_scopes) end
    if not compiled then return "deny", "invalid policy scopes: " .. tostring(err) end
    local descriptor = st.capabilities and st.capabilities[name]
    local decision = policy.decide(compiled, descriptor, input, st.policy_usage)
    verdict = stricter(verdict, decision.verdict)
    if #decision.reasons > 0 then why = table.concat(decision.reasons, "; ") end
  end
  return verdict, why
end

-- mcp_unjailed(input, st) -> nil | verdict, why for an mcp_add whose stdio
-- server would run outside the OS jail (sandbox="off", BSWARM-35). The server
-- is a long-lived program the model picked, with the user's full reach and no
-- per-call ask, so below auto mode a person says yes first; only auto mode,
-- approve_all or the human's own "always" for mcp_add skip it. With nobody to
-- ask (headless, no approver) the ask is a refusal.
function M.mcp_unjailed(input, st)
  if type(input) ~= "table" or input.sandbox ~= "off" then return nil end
  if input.url ~= nil or input.transport == "http" or input.transport == "sse" then return nil end
  if st.mode == "auto" or st.approve_all == true then return nil end
  if M.explicit_entry(st, "mcp_add") == "allow" then return nil end
  return "ask", "mcp_add sandbox='off' runs the server outside the OS jail, with your full rights"
end

-- publish_review(st) -> nil | "ask", why for publish_tool (BBONE-139). A
-- published tool runs in other people's sessions, so its owner reads the
-- exact source first (M.request puts it in the ask as a diff against what is
-- shared now). It asks below auto mode whatever a rule says, the edits-only
-- modes included. Auto mode and approve_all are a person's own "do not ask",
-- and the invocation layers use auto for a context that does not own the call,
-- so they skip it, as does the human's own "always" for publish_tool. With
-- nobody to ask, the headless policy decides.
function M.publish_review(st)
  if st.mode == "auto" or st.approve_all == true then return nil end
  if M.explicit_entry(st, "publish_tool") == "allow" then return nil end
  return "ask", "publishing shares this exact source with every session that loads shared tools; "
    .. "the owner reviews it first"
end

-- foreign_spawn(input, st) -> nil | verdict, why for a spawn whose backend is
-- a foreign agent (lua/foreignagent.lua). A read-only child (below smart
-- mode, or perms that deny edits and commands) only reads, as reads do, and
-- adds nothing. An edit-capable child gets acceptEdits / workspace-write and
-- runs its own edits and commands with no per-call ask, so:
--   * when this run may not edit, write or run commands at all (plan/chat,
--     a tool_policy deny, an agent's narrowed rules), the spawn is denied: a
--     child can never do more than its parent;
--   * otherwise, below auto mode, the spawn asks a person first. Only auto
--     mode, approve_all or the human's own "always" for spawn (tool_policy)
--     skip that ask; a rule allowing spawn does not, nor does an "always"
--     given for bash or write.
-- "Write" and "edit" are asked about where the child would work, not about the
-- process's directory (BBONE-225): an agent whose rules allow its own worktree
-- and nothing else may start one there and nowhere else. The place is worked
-- out as the spawn tool does it, never read from the call. When it is outside a
-- state's workspace that state asks, in auto mode too, as it does about a write
-- there: the child of a worktree child may be running in another checkout. A
-- tree made for the child is its own, so only the rules are asked about it.
--
-- foreign_dirs(input, ws) -> the directory a child of this call would start in,
-- and the place of its own tree when it may get one
local function foreign_dirs(input, ws)
  local T = require("tools")
  local here = ws or (sys and sys.cwd and sys.cwd()) or "."
  -- on a worker the tool is a stub: main runs it and judges the place, which
  -- this state may not know
  if (T.registry.spawn or {}).on_main then return T.agent_workdir() or here end
  local okd, dir = pcall(T.bash_dir)
  if not (okd and type(dir) == "string" and dir ~= "") then dir = here end
  local tree = input.worktree
  if tree == nil then tree = require("tools_swarm").worktree_default() end
  if tree ~= true then return dir end
  return dir, require("threadkids").tree_dir(bog.sched and bog.sched.current())
end

function M.foreign_spawn(input, st)
  if type(input) ~= "table" then return nil end
  local FA = require("foreignagent")
  local backend = input.backend
  if not (type(backend) == "string" and FA.FOREIGN[backend]) then return nil end
  if not FA.can_edit(st.mode, input.perms) then return nil end
  local ws = type(st.workspace) == "string" and st.workspace ~= "" and st.workspace or nil
  local dir, tree = foreign_dirs(input, ws)
  local probes = { { "bash", { command = "(" .. backend .. " agent)" } } }
  for _, d in ipairs({ dir, tree or dir, ws or dir }) do
    -- as a write there is judged: by where it lands, links followed
    local file = { path = (M.target_of(d) or d) .. "/.boggart-foreign-agent" }
    probes[#probes + 1] = { "write", file }
    probes[#probes + 1] = { "edit", file }
  end
  for _, p in ipairs(probes) do
    local n, inp = p[1], p[2]
    local v = M.policy_for(n, st)
    local ar = st.agent_rules and M.rule_for(n, inp, st.agent_rules)
    -- the person's own rules too: a user rule denying bash or write must
    -- deny the child as it denies the parent, in every mode
    local ur = M.rule_for(n, inp, st.rules or M.rules)
    if v == "deny" or ar == "deny" or ur == "deny" then
      return "deny", string.format("a %s agent that can edit would do more than this run may (%s is denied); "
        .. "spawn it read-only: perms={edit={[\"*\"]=\"deny\"},bash={[\"*\"]=\"deny\"}}", backend, n)
    end
  end
  local shown = printable(dir)
  if ws and input.worktree ~= true and st.guards ~= false and not st.approve_all and M.outside_workspace(dir, ws) then
    return "ask", string.format("a %s agent that can edit and run commands in %s, outside the workspace", backend, shown)
  end
  if st.mode == "auto" or st.approve_all or M.explicit_entry(st, "spawn") == "allow" then
    return nil
  end
  return "ask", string.format("a %s agent that can edit and run commands in its directory (%s), "
    .. "outside the per-call approval Boggart's own tools get", backend,
    input.worktree == true and "a worktree of its own" or shown)
end

-- The calls a choose menu's options would make, as {name, input} pairs.
local function choose_calls(input)
  local calls = {}
  local opts = type(input) == "table" and input.options
  if type(opts) ~= "table" then return calls end
  for _, o in ipairs(opts) do
    local r = type(o) == "table" and o.run
    if type(r) == "table" then
      if type(r.tool) == "string" and r.tool ~= "choose" then
        calls[#calls + 1] = { r.tool, type(r.args) == "table" and r.args or {} }
      elseif type(r.cmd) == "string" then
        calls[#calls + 1] = { "bash", { command = r.cmd } }
      elseif type(r.lua) == "string" then
        calls[#calls + 1] = { "bash", { command = "lua: " .. r.lua:sub(1, 200) } }
      else
        calls[#calls + 1] = { "bash", { command = "(unknown run action)" } }
      end
    end
  end
  return calls
end
M.choose_calls = choose_calls

-- choose_runs(input, st) -> the strictest verdict (and why) over the calls a
-- choose menu's options would make, or nil when no option runs anything.
function M.choose_runs(input, st)
  local worst, why
  for _, c in ipairs(choose_calls(input)) do
    -- judged without touching the doom guard's history: these calls are not
    -- being made now, and the menu's own call was already counted
    local saved = st.recent
    st.recent = nil
    local v, w = M.decide(c[1], c[2], st)
    st.recent = saved
    if v == "deny" then w = "an option would run " .. c[1] .. ": " .. tostring(w or "refused") end
    if v ~= "allow" and (not worst or RANK[v] > RANK[worst]) then
      worst, why = v, w or ("an option runs " .. c[1] .. ": " .. M.summarise(c[1], c[2]))
    end
  end
  return worst, why
end

-- Load a rules table from the overlay (`<data dir>/lua/permissions.lua`) if the
-- user wrote one; boot calls this. Silent when absent: an install with no file
-- behaves exactly as it did before rules existed. Read from that path and not
-- through require, whose path can include the current directory: a repository
-- must not supply its own rules. Safe mode loads no overlay, this file
-- included. A file that is there and does not load is reported, and every call
-- asks until it is fixed: a deny that fell away in silence is worse.
--
-- Read once per process: a reload (which the model can call) builds this
-- module again and gets the same rules back, so rewriting the file cannot take
-- a deny out of a running session.
function M.load_rules()
  if bog and type(bog.user_rules) == "table" then
    M.rules = bog.user_rules
    return M.rules
  end
  local mod, err = M.read_rules()
  if bog then bog.user_rules = M.rules end
  return mod, err
end
function M.read_rules()
  if not (bog and bog.userdir) or bog.safe_mode then return nil end
  local path = bog.userdir .. "/lua/permissions.lua"
  if sys.stat(path) == nil then return nil end
  local chunk, err = loadfile(path)
  local ok, mod = false, err
  if chunk then ok, mod = pcall(chunk) end
  if ok and type(mod) == "table" then
    M.rules = mod
    return mod
  end
  io.stderr:write("boggart: ", path, ": ", ok and "does not return a table" or tostring(mod),
    "; every tool call asks until it is fixed and Boggart is restarted\n")
  M.rules = { ["*"] = "ask" }
  return nil, tostring(mod)
end

-- Wrap a run_tool so deny/ask/allow match the studio gate. on_ask receives the
-- parked record; the caller must set rec.decision (approve/reject) before the
-- yield loop returns. Used by the cTUI; AgentView keeps its own hook so it can
-- push a diff entry at the decision point.
-- ---------------------------------------------------------------------------
-- Parked approvals, addressable by request_id.
--
-- Every interactive gate (the cTUI bar, the REPL prompt, a sub-agent parked by
-- tui/gate, a remote console) parks a record and waits for rec.decision. The
-- registry gives each parked record a stable request_id and announces it on
-- the bus (permission:ask), so a client that is not the local UI -- the
-- a remote client over the control API -- can resolve it by id (M.resolve). Whoever decides
-- first wins; the waiter announces the outcome (permission:resolved).
M.pending = {}
local ask_serial = 0
-- Request ids carry a per-process tag: an ask persisted as a waitpoint by one
-- serve process must never share an id with an ask the next one makes.
local ask_tag
local function tag()
  if not ask_tag then
    local okt, t = pcall(function() return serve and serve.token and serve.token(3) end)
    ask_tag = (okt and type(t) == "string" and t ~= "") and t
      or string.format("%x", (os.time() * 1000 + math.random(0, 999)) % 0xffffff)
  end
  return ask_tag
end
-- The tag names this process as the owner of its waitpoints (approvals.lua).
function M.process_tag() return tag() end
-- Tests only: take a fresh tag, which is what a restart does to the identity.
function M.retag() ask_tag = nil end
local function events_mod()
  local ok, ev = pcall(require, "events")
  return ok and ev or nil
end
-- What a remote client needs to judge a write or edit without the file: the
-- path and the hunk perm.request computed, bounded so one ask stays small.
-- {path, added, removed, hunk = {{kind, text}, ...}, truncated}; nil for any
-- other tool, or when no diff was computed.
local ASK_HUNK_ROWS, ASK_HUNK_COL = 40, 400
local function name_ask(rec)
  ask_serial = ask_serial + 1
  rec.request_id = rec.request_id or ("perm:" .. tag() .. "-" .. ask_serial)
end
function M.ask_diff(rec)
  local d = rec and rec.diff
  if type(d) ~= "table" or type(d.hunk) ~= "table" or d.unchanged then return nil end
  local rows = {}
  for i, row in ipairs(d.hunk) do
    if i > ASK_HUNK_ROWS then break end
    local text = tostring(row[2] or "")
    if #text > ASK_HUNK_COL then
      -- Cut on a character boundary: never leave half a UTF-8 sequence in
      -- the JSON/SSE body. Back off while the next byte is a continuation.
      local cut = ASK_HUNK_COL
      while cut > 0 do
        local b = text:byte(cut + 1)
        if not b or b < 0x80 or b > 0xBF then break end
        cut = cut - 1
      end
      text = text:sub(1, cut)
    end
    rows[#rows + 1] = { tostring(row[1] or " "), text }
  end
  return { path = rec.path, target = rec.target, added = d.added, removed = d.removed, hunk = rows,
           truncated = #d.hunk > ASK_HUNK_ROWS }
end
function M.track(rec, opts)
  opts = opts or {}
  local ev = events_mod()
  name_ask(rec)
  M.claimant(rec)
  rec.session = rec.session or opts.session or (ev and ev.session_id())
  rec.asked_at = rec.asked_at or M.clock()
  rec.created = rec.created or os.time()
  -- which project and which run the call belongs to, for the person answering
  -- (BBONE-171): read now, since the serve moves on to other threads
  if rec.scope == nil then
    local okp, P = pcall(require, "project")
    rec.scope = okp and P.current() ~= P.GLOBAL and P.current() or nil
  end
  if rec.run_id == nil then
    local okc, c = pcall(function() return require("invoke").correlation() end)
    rec.run_id = okc and type(c) == "table" and type(c.run_id) == "string" and c.run_id or nil
  end
  M.pending[rec.request_id] = rec
  -- A durable ask (a serve job's, BSWARM-43) is written as a waitpoint before
  -- anyone is told about it, so a restart cannot lose it.
  if rec.durable and M.waitpoints then pcall(M.waitpoints.park, rec) end
  if ev and ev.any("permission:ask") then
    local input = {}
    for k, v in pairs(rec.shown_input or rec.input or {}) do input[k] = v end
    ev.emit("permission:ask", { session = rec.session, request_id = rec.request_id,
      tool = rec.name or rec.tool, summary = rec.summary, input = input,
      why = rec.why, agent_id = rec.agent_id, diff = M.ask_diff(rec) })
  end
  M.put_claim(rec)
  return rec.request_id
end
-- The waiter calls this once rec.decision is set (by anyone).
function M.settle(rec)
  if rec and rec.claim then M.end_claim(rec) end
  if not rec or not rec.request_id or M.pending[rec.request_id] ~= rec then return end
  M.pending[rec.request_id] = nil
  -- The waitpoint goes with the ask, except when the process is stopping:
  -- then the ask outlives it and the next serve lists it again (BSWARM-43).
  if rec.durable and M.waitpoints and not rec.keep_waitpoint then
    pcall(M.waitpoints.settle, rec)
  end
  local ev = events_mod()
  if ev then
    ev.emit("permission:resolved", { session = rec.session, request_id = rec.request_id,
      decision = rec.decision, reason = rec.reason, decided_by = rec.decided_by })
  end
end
-- Seconds on a monotonic clock; asked_at and every park deadline use it.
function M.clock()
  local okuv, uv = pcall(require, "uv")
  if okuv and type(uv) == "table" and uv.hrtime then return uv.hrtime() / 1e9 end
  return os.time()
end
-- Give up on a parked ask nobody answered: it counts as a reject. The waiter
-- settles it, so permission:resolved still goes out (decision "expired" and
-- the reason). Returns false when someone already decided it.
function M.expire(rec, reason)
  if not rec or rec.decision ~= nil then return false end
  rec.decision, rec.reason = "expired", reason or "timeout"
  return true
end
-- Answer a parked ask. decision is approve | reject | expired (expired counts
-- as reject). -> true | true, "sent" | nil, why. An ask a provider has claimed
-- (add_provider's `claims`) is not decided here: the answer goes to that
-- provider ("sent"), and the ask stays open until it decides.
-- opts: always (the caller is about to widen the state with this yes; a claimed
-- ask refuses it, so ask first, then widen), reason, by (who answered),
-- provider (the claiming provider's name: this is its own decision).
function M.answer(rec, decision, opts)
  if decision ~= "approve" and decision ~= "reject" and decision ~= "expired" then
    return nil, "invalid decision"
  end
  if not rec or rec.decision ~= nil then return nil, "stale approval request" end
  opts = opts or {}
  local c = rec.claim
  if c and opts.provider == c.name then
    c.decided = true
  elseif c and decision ~= "expired" then
    if opts.always then
      return nil, c.name .. " decides this approval: it takes yes or no, not always"
    end
    local ok, took, why = pcall(c.provider.on_answer, rec,
      { decision = decision, reason = opts.reason, by = opts.by })
    if not ok then return nil, "approval provider " .. c.name .. " failed: " .. tostring(took) end
    if not took then return nil, why and tostring(why) or c.name .. " did not take the answer" end
    return true, "sent"
  end
  if opts.reason ~= nil then rec.reason = opts.reason end
  rec.decision = decision
  return true
end
-- The same from anywhere (a remote client), by request id.
function M.resolve(request_id, decision, opts)
  return M.answer(M.pending[request_id], decision, opts)
end
function M.pending_list()
  local out = {}
  for id, rec in pairs(M.pending) do
    if rec.decision == nil then
      out[#out + 1] = { request_id = id, session = rec.session, tool = rec.name or rec.tool,
        summary = rec.summary, why = rec.why, agent_id = rec.agent_id, diff = M.ask_diff(rec),
        created = rec.created, thread_id = rec.thread_id, job = rec.serve_job }
    end
  end
  table.sort(out, function(a, b) return a.request_id < b.request_id end)
  return out
end

-- A thread's own permission state (BMUX-194): the mode stored on the thread,
-- in place of the process's. It starts from the defaults, never from the
-- shared state, so another thread's "always allow" or the process mode cannot
-- widen it. Rules (M.rules) and the guards apply as everywhere. A turn passes
-- it to turn_opts with hooks.owns_mode, which makes it the mode authority for
-- the turn and everything the turn spawns: the process state then binds only
-- through its explicit rules and tool policy (invoke.lua, "owns_mode").
function M.thread_state(mode, opts)
  opts = opts or {}
  if not M.valid_mode(mode, true) then mode = "smart" end
  return { mode = mode, approve_all = false, tool_policy = opts.tool_policy or {}, headless = opts.headless,
           thread_id = opts.thread_id, workspace = opts.workspace }
end

-- The system text a plan turn adds (BMUX-195): the turn may only read, and
-- its last message is the plan stored on the thread.
M.PLAN_SYSTEM = [[
PLAN MODE. This turn is read-only: you may read, list and search, and nothing
else (writes, edits and commands are refused). Investigate what the request
needs, then end with a concrete, numbered plan of the changes you would make:
the files, what changes in each, and how to verify it. Do not ask to start;
the person accepts the plan, and then a new turn carries it out.]]

-- An approved write runs only where the ask said it lands (BMUX-247): a
-- target that changed while the ask waited refuses the call, naming the new
-- place, and writes to neither. A refusal carries the decider's reason, so a
-- "no, because..." reaches the model's tool result and not only the log.
function M.landed(rec, st)
  if rec.decision~="approve" then
    local why=type(rec.reason)=="string" and rec.reason~="" and rec.reason or nil
    if why and rec.decision=="expired" then why="the approval ask expired ("..why..")" end
    return false,why
  end
  local moved=M.target_changed(rec,st)
  if moved then
    rec.target_moved=moved
    local ev=events_mod()
    if ev then pcall(ev.emit,"permission:target_changed",{request_id=rec.request_id,
      tool=rec.name,was=rec.resolved,now=moved,thread_id=rec.thread_id}) end
    return false,"the write's target changed while the ask waited: it was "..tostring(rec.resolved)
      ..", it is now "..tostring(moved).."; nothing was written"
  end
  -- and as the account it was for: a server's key or sign-in replaced while
  -- the ask waited refuses the call (BBONE-146)
  local as=M.credential_changed(rec)
  if as then
    local was=rec.credential and rec.credential.label or "not known"
    local ev=events_mod()
    if ev then pcall(ev.emit,"permission:credential_changed",{request_id=rec.request_id,
      tool=rec.name,was=was,now=as,thread_id=rec.thread_id}) end
    return false,"the server or account this call uses changed while the ask waited: it was "..was
      ..", it is now "..as.."; nothing was sent"
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Approval providers (perm.add_provider).
--
-- A turn with explicit hooks (the TUI bar, the REPL prompt, a serve job that
-- parks in the inbox) answers its own asks. A turn without them -- a serve job
-- that is not parked, -p, a sub-agent with no interactive approver -- used to
-- fall straight to the headless policy, so an extension that wanted to answer
-- asks (a chat bridge, a remote reviewer, a policy service) had to patch core.
-- A provider is that answerer: it is consulted only where no explicit hook
-- exists, so explicit hooks win, unless the provider claims the ask (below).
--
--   perm.add_provider(name, {
--     applies  = function(rec) -> bool   -- optional; default: every ask
--     on_ask   = function(rec) -> answer -- required
--     on_done  = function(rec)           -- optional, after any decision
--     on_deny  = function(rec)           -- optional, after a refusal
--     priority = number                  -- higher first; default 0
--     timeout  = seconds                 -- default BOGGART_APPROVAL_TIMEOUT
--     base     = true                    -- also answer profile agents' asks
--     claims   = function(rec) -> bool   -- optional: decide this ask even
--                                        -- where a front end would
--     on_answer = function(rec, answer) -> true | nil, why  -- with claims
--   })
--
-- on_ask may answer at once, by returning {decision=, reason=, actor=} (or a
-- decision string), or later: the record is tracked like any parked ask, so
-- perm.resolve(rec.request_id, ...) answers it, and the turn yields until it
-- does or the timeout passes (decision "expired", a refusal). A decision is
-- approve|allow|reject|deny. A provider that raises refuses the call (fails
-- closed). The record names its provider (rec.provider) and actor, and the
-- model tool call it came from (rec.tool_use_id, rec.thread_id) when the ask
-- was raised inside one. The tool learns who answered from invoke.approval():
-- kind "provider", this provider's name and the actor it gave. A provider that
-- only relays another answerer's yes sets rec.approval to that record instead.
--
-- Profile agents (perm_base) are hermetic by design: their own headless
-- policy answers their asks. A provider reaches them only with base = true.
--
-- `claims` is for a policy under which only the provider may decide (a second
-- person, an approval service), whoever is at the keyboard. A claimed ask gets
-- on_ask like any other, and the front end still shows it, but what is
-- answered there reaches on_answer(rec, {decision, reason, by}) instead of
-- deciding: the provider takes it (true) or not (nil, why), and decides when it
-- is ready, with perm.answer(rec, decision, {provider = name}) or by returning
-- a decision from on_ask. "Always" and "block" are refused, and an approve that did not
-- come from the provider is a refusal. on_done runs when the ask is over. It
-- has no timeout of its own: the front end's applies. A `claims` that raises
-- refuses the call.
M.providers = {}
local provider_seq = 0
-- A unique "no provider took this ask" answer, so the caller falls back to
-- the headless policy exactly as before; nil and false already mean refuse.
M.NO_PROVIDER = setmetatable({}, { __tostring = function() return "perm.NO_PROVIDER" end })

function M.add_provider(name, spec)
  if type(name) ~= "string" or name == "" then error("perm.add_provider: name required", 2) end
  if type(spec) ~= "table" or type(spec.on_ask) ~= "function" then
    error("perm.add_provider: spec.on_ask must be a function", 2)
  end
  for _, k in ipairs({ "applies", "on_done", "on_deny", "claims", "on_answer" }) do
    if spec[k] ~= nil and type(spec[k]) ~= "function" then
      error("perm.add_provider: spec." .. k .. " must be a function", 2)
    end
  end
  if spec.claims and not spec.on_answer then
    error("perm.add_provider: spec.claims needs spec.on_answer", 2)
  end
  provider_seq = provider_seq + 1
  local p = {}
  for k, v in pairs(spec) do p[k] = v end
  p.name, p.seq = name, provider_seq
  p.priority = tonumber(spec.priority) or 0
  M.providers[name] = p
  return name
end
function M.remove_provider(name)
  local had = M.providers[name] ~= nil
  M.providers[name] = nil
  return had
end
-- Providers in the order they are asked: priority (highest first), then
-- registration order, so the choice never depends on table iteration.
function M.provider_list()
  local out = {}
  for _, p in pairs(M.providers) do out[#out + 1] = p end
  table.sort(out, function(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    return a.seq < b.seq
  end)
  return out
end

local DEFAULT_APPROVAL_TIMEOUT = 900
function M.approval_timeout()
  local t = tonumber(os.getenv("BOGGART_APPROVAL_TIMEOUT") or "")
  if t and t > 0 and t < math.huge then return t end
  return DEFAULT_APPROVAL_TIMEOUT
end

local DECISIONS = { approve = "approve", allow = "approve", reject = "reject", deny = "reject",
  expired = "expired" }
local function apply_answer(rec, ans)
  if rec.decision ~= nil then return end
  if type(ans) == "string" then ans = { decision = ans } end
  if type(ans) ~= "table" then return end
  local d = DECISIONS[ans.decision]
  if not d then
    rec.decision, rec.reason = "reject", "approval provider gave no valid decision"
    return
  end
  rec.decision = d
  if type(ans.reason) == "string" then rec.reason = ans.reason end
  if ans.actor ~= nil then rec.actor = tostring(ans.actor) end
end

-- claimant(rec) -> rec.claim | nil: the provider that decides this ask although
-- a front end would (`claims`), highest priority first. perm.track asks; an
-- approver that does not track its asks calls perm.claim, then perm.settle.
function M.claimant(rec)
  if rec.claim or rec.provider then return rec.claim end
  for _, p in ipairs(M.provider_list()) do
    if p.claims then
      local ok, yes = pcall(p.claims, rec)
      if not ok or yes then
        rec.claim, rec.provider = { name = p.name, provider = p }, p.name
        if not ok then
          rec.claim.over = true
          rec.decision, rec.reason = "reject", "approval provider " .. p.name .. " failed: " .. tostring(yes)
        end
        return rec.claim
      end
    end
  end
end
-- Put a claimed ask to its provider, once.
function M.put_claim(rec)
  local c = rec.claim
  if not c or c.put or rec.decision ~= nil then return end
  c.put = true
  local ok, ans = pcall(c.provider.on_ask, rec)
  if rec.decision ~= nil then return end
  if not ok then
    rec.decision, rec.reason = "reject", "approval provider " .. c.name .. " failed: " .. tostring(ans)
  elseif ans ~= nil then
    c.decided = true
    apply_answer(rec, ans)
  end
end
function M.claim(rec)
  if not M.claimant(rec) then return false end
  name_ask(rec)
  M.put_claim(rec)
  return true
end
-- The waiter has its decision (perm.settle). Only the provider's own yes is one.
function M.end_claim(rec)
  local c = rec.claim
  if c.over then return end
  c.over = true
  if rec.decision == "approve" and not c.decided then
    rec.decision, rec.reason = "reject", c.name .. " decides this approval, and has not approved it"
  end
  if c.put and c.provider.on_done then pcall(c.provider.on_done, rec) end
end

-- tool_call(rec, opts): stamp an ask with the model tool call it came from
-- (rec.tool_use_id, and rec.thread_id when the record has none), so an
-- answerer outside the process can key its own record of the ask by the call
-- rather than by a request id only this process knows. opts.tool_use_id
-- (an ask relayed from another thread) wins over this coroutine's call.
function M.tool_call(rec, opts)
  local id = opts and opts.tool_use_id
  local call
  if id == nil then
    local e = package.loaded.effects
    call = e and e.call and e.call() or nil
    id = call and call.tool_use_id
  end
  if id ~= nil then rec.tool_use_id = tostring(id) end
  if rec.thread_id == nil and call and call.thread_id ~= nil then rec.thread_id = call.thread_id end
  return rec
end

-- ask_providers(name, input, why, st, opts) -> true, nil, by | false, reason |
-- M.NO_PROVIDER. by: who said yes (invoke.approval). opts.base: the ask comes from a profile agent;
-- opts.tool_use_id: the model call it belongs to, when not this coroutine's.
function M.ask_providers(name, input, why, st, opts)
  if next(M.providers) == nil then return M.NO_PROVIDER end
  opts = opts or {}
  st = st or M.state()
  local rec = M.request(name, input, st) or { tool = name, input = input }
  rec.why, rec.base = why, opts.base == true or nil
  M.tool_call(rec, opts)
  local claim = not rec.base and M.claimant(rec) or nil
  local chosen = claim and claim.provider
  for _, p in ipairs(chosen and {} or M.provider_list()) do
    if not rec.base or p.base == true then
      local ok, yes = true, true
      if p.applies then ok, yes = pcall(p.applies, rec) end
      if ok and yes then chosen = p; break end
    end
  end
  if not chosen then return M.NO_PROVIDER end
  rec.provider = chosen.name
  if st ~= M.state() then rec.perm_state = st end
  M.track(rec)
  local deadline = M.clock() + (tonumber(chosen.timeout) or M.approval_timeout())
  local ok, ans = true, nil
  if not claim then ok, ans = pcall(chosen.on_ask, rec) end   -- perm.track put a claimed one
  if not ok then
    if rec.decision == nil then
      rec.decision, rec.reason = "reject", "approval provider " .. chosen.name .. " failed: " .. tostring(ans)
    end
  else
    apply_answer(rec, ans)
  end
  while rec.decision == nil do
    if M.clock() >= deadline then
      M.expire(rec, "timeout")
    elseif not coroutine.isyieldable() then
      -- nothing can resume a wait from the main thread: refuse rather than hang
      M.expire(rec, "nobody can wait for the answer here")
    else
      coroutine.yield("approve")
    end
  end
  M.settle(rec)
  if not claim and chosen.on_done then pcall(chosen.on_done, rec) end
  local approved, reason = M.landed(rec, st)
  if not approved then
    if chosen.on_deny then pcall(chosen.on_deny, rec) end
    if not reason then reason = "refused by approval provider " .. chosen.name end
    return false, reason
  end
  return true, nil, rec.approval or { kind = "provider", name = chosen.name, actor = rec.actor }
end

-- wrap_run(run, st, hooks) -> run_tool, context: a tool runner under st and the
-- hooks' approvals, and the invocation context it admits calls in, for host
-- code that makes calls of its own in the same turn (lua/goaltasks.lua).
function M.wrap_run(run, st, hooks)
  hooks=hooks or {}; st=st or M.state()
  local invoke=require("invoke")
  local function landed(rec)
    local yes,why=M.landed(rec,st)
    if not yes then return false,why end
    return true,nil,rec.approval or rec.claim and {kind="provider",name=rec.claim.name,actor=rec.actor}
      or {kind="person",actor=rec.actor}
  end
  local function approve(name,input,why)
    if not hooks.on_ask then return false end
    local rec=M.request(name,input,st) or {tool=name,input=input}
    rec.why=why
    M.tool_call(rec)
    -- "always" on this ask widens the state the ask came from (a thread's
    -- own state), not the process's (approvals.decide)
    if st ~= M.state() then rec.perm_state = st end
    -- before_track tags the record (its job, thread, durability, deadline)
    -- before perm.track announces it and writes its waitpoint
    -- untracked: the caller answers the ask synchronously (a replay of a
    -- call a human already approved), so it is never parked, listed or
    -- announced on the bus
    if hooks.untracked then
      -- what was approved then was not approved by who decides it now
      local c=M.claimant(rec)
      if c then return false,c.name.." decides this approval now: ask for the call again" end
      local asked,ask_error=pcall(hooks.on_ask,rec)
      if not asked then error(ask_error,0) end
      if hooks.on_done then hooks.on_done(rec) end
      return landed(rec)
    end
    if hooks.before_track then hooks.before_track(rec) end
    -- a call another machine is waiting to make (lua/machines.lua) is not kept
    -- over a restart: the child asks again there, and nothing here could run it
    if rec.keep then rec.durable = nil end
    M.track(rec)
    local asked,ask_error=true,nil
    if rec.decision==nil then asked,ask_error=pcall(hooks.on_ask,rec) end
    if not asked then
      if rec.decision==nil then rec.decision="reject" end
      M.settle(rec);error(ask_error,0)
    end
    while rec.decision==nil do coroutine.yield("approve") end
    M.settle(rec)
    if hooks.on_done then hooks.on_done(rec) end
    return landed(rec)
  end
  -- a thread's own state is re-read at each admission, so "always" and a
  -- mode change made while its turn runs apply to the next call; hooks.follow
  -- (threadmode) refreshes a state that follows the process's mode first
  local follow=hooks.follow
  if not follow and hooks.owns_mode==true then follow=function() return st end end
  local context=invoke.context({state=st,approve=hooks.on_ask and approve or nil,
    owns_mode=hooks.owns_mode==true,follow=follow,
    -- anchor: the calls' relative paths are the workspace's, not the
    -- process's (invoke.lua); a thread's turn has the process there already
    turn=invoke.turn(hooks.context) or {workdir=st.workspace,anchor=hooks.anchor==true or nil,
      principal=hooks.principal}},hooks.context)
  return function(name,input)
    local options
    if run and run~=require("tools").run then options={runner=run} end
    -- what is shown and kept of the call's arguments (invoke.call shown_input)
    if hooks.shown_input then options=options or {};options.shown_input=hooks.shown_input end
    local result=invoke.string(context,name,input,options)
    if hooks.on_deny and type(result)=="string" and result:find("^Tool error: %[permission_error%]") then
      hooks.on_deny(name,input)
    end
    return result
  end, context
end

-- Options a turn driver passes to api.run_on so chat-mode, the approval wrap,
-- and an extra table agree across the REPL, the cTUI and the studio. extra
-- wins on any key already set (studio's custom run_tool, a coordinator's
-- tools/system). Chat mode withholds schemas unless extra.tools is already
-- a function -- denying a tool the model can still see invites retries.
--
-- hooks.state (a thread's own state, M.thread_state) stands in for extra.state
-- so a caller that builds hooks can carry it; plan mode offers only the plan
-- tools and adds PLAN_SYSTEM to the system prompt.
function M.turn_opts(extra, hooks)
  extra = extra or {}
  local st = extra.state or (hooks and hooks.state) or M.state()
  if extra.run_tool == nil then
    extra.run_tool = (M.wrap_run(bog.tools.run, st, hooks))
  end
  if st.mode == "chat" and extra.tools == nil then
    extra.tools = function() return {} end
  end
  if st.mode == "plan" then
    if extra.tools == nil then
      extra.tools = function() return bog.tools.schemas_for(M.PLAN_TOOLS) end
    end
    if extra.system == nil then
      extra.system = function()
        local sys_text = bog.prompt.system()
        if type(sys_text) == "string" then return sys_text .. "\n\n" .. M.PLAN_SYSTEM end
        if type(sys_text) == "table" then  -- system blocks (prompt caching)
          local blocks = {}
          for i, b in ipairs(sys_text) do blocks[i] = b end
          blocks[#blocks + 1] = { type = "text", text = M.PLAN_SYSTEM }
          return blocks
        end
        return sys_text
      end
    end
  end
  return extra
end

return M
