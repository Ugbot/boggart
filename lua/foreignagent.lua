-- foreignagent.lua -- spawn{backend = "claude"|"codex"}: a child agent that is
-- another coding agent's CLI run headless in the child's directory, its
-- structured stream folded into the same exit contract, await and child
-- thread as a Boggart child (BSWARM-14, BSWARM-38).
--
-- What this module promises:
--   * never a permission-bypass flag. Claude runs in `plan` (read-only) or
--     `acceptEdits`; Codex in the `read-only` or `workspace-write` sandbox.
--     argv() refuses to return an argv carrying a bypass flag, so a later edit
--     to the mapping cannot slip one through.
--   * never a per-tool allow (--allowedTools): the model's `perms` can make a
--     child read-only, never widen what it may do; argv() refuses one too.
--   * an edit-capable child asks first: below auto mode, perm.decide parks an
--     approval for the spawn itself (perm.foreign_spawn) before it starts, and
--     a run that may not edit or run commands cannot start one at all.
--   * Claude loads no MCP servers but an empty generated config
--     (--strict-mcp-config), so the user's servers never reach a child.
--   * every run has a deadline (timeout_s, default BOGGART_FOREIGN_TIMEOUT or
--     1800 s) and an output-token budget; either one kills the child's
--     process group (proc.start runs it in its own group).
--   * the child does not inherit the serve's model endpoint or keys
--     (child_env): ANTHROPIC_*, OPENAI_*, *_API_KEY and BOGGART_* are dropped,
--     so the CLI uses its own login and never follows Boggart's endpoint;
--     BOGGART_FOREIGN_ENV_KEEP names any the user wants passed on purpose.
--   * the run streams: each event becomes a thread:child_progress event and
--     the child thread's transcript; the final answer, usage and cost go to
--     the parent through the ordinary result message.
local json = require("json")
local M = {}

M.BACKENDS = { boggart = true, claude = true, codex = true }
M.FOREIGN = { claude = true, codex = true }
M.DEFAULT_TIMEOUT = 1800
M.MAX_TIMEOUT = 24 * 3600

-- nil when b is a backend, else the tool error (BSWARM-38 #6092)
function M.check_backend(b)
  if b == nil or (type(b) == "string" and M.BACKENDS[b]) then return nil end
  return "Tool error: backend must be boggart|claude|codex"
end

function M.timeout(v)
  local n = tonumber(v)
  if not (n and n == n and n > 0) then
    n = tonumber(os.getenv("BOGGART_FOREIGN_TIMEOUT") or "")
    if not (n and n == n and n > 0) then n = M.DEFAULT_TIMEOUT end
  end
  return math.min(n, M.MAX_TIMEOUT)
end

-- The executable for a backend: BOGGART_CLAUDE_BIN / BOGGART_CODEX_BIN, else
-- the name, looked up on PATH by the spawn.
function M.exe(backend)
  local v = os.getenv(backend == "claude" and "BOGGART_CLAUDE_BIN" or "BOGGART_CODEX_BIN")
  if v and v ~= "" then return v end
  return backend
end

-- ---- the child's environment ----------------------------------------------
-- A foreign CLI reads the same variables Boggart does: Claude Code follows
-- ANTHROPIC_BASE_URL and sends ANTHROPIC_API_KEY, Codex reads OPENAI_*. A
-- serve pointed at a local or custom endpoint would send its Claude Code child
-- there too, with the serve's key, instead of the child's own login. And a
-- BOGGART_* name (the serve's token, socket, home) would hand the child the
-- keys to the serve that spawned it.
M.DROP_PREFIXES = { "ANTHROPIC_", "OPENAI_", "BOGGART_" }

local function dropped(up)
  for _, pre in ipairs(M.DROP_PREFIXES) do
    if up:sub(1, #pre) == pre then return true end
  end
  -- Boggart reads <PROVIDER>_API_KEY for any provider (src/lauth.c)
  return up:sub(-8) == "_API_KEY"
end

-- keep_list(s) -> set of upper-cased names from a comma/space separated list
local function keep_list(s)
  local set = {}
  for name in tostring(s or ""):gmatch("[^,%s]+") do set[name:upper()] = true end
  return set
end

-- child_env(parent, keep) -> env (name -> value), dropped names (sorted)
--   parent  name -> value (default: this process's environment)
--   keep    comma/space separated names passed even though they would be
--           dropped (default: BOGGART_FOREIGN_ENV_KEEP), for a user whose
--           foreign CLI logs in by an API key in the environment
-- Everything else passes: the CLI needs HOME for its own login, PATH, and
-- whatever the user's toolchain reads.
function M.child_env(parent, keep)
  if parent == nil then
    local okuv, uv = pcall(require, "uv")
    local ok, t = false, nil
    if okuv and uv.os_environ then ok, t = pcall(uv.os_environ) end
    if not (ok and type(t) == "table") then return nil, nil end
    parent = t
  end
  local keepset = keep_list(keep == nil and os.getenv("BOGGART_FOREIGN_ENV_KEEP") or keep)
  local env, gone = {}, {}
  for name, v in pairs(parent) do
    if type(name) == "string" and type(v) == "string" then
      local up = name:upper()
      if dropped(up) and not keepset[up] then gone[#gone + 1] = name else env[name] = v end
    end
  end
  table.sort(gone)
  return env, gone
end

-- RANK of the modes, lowest first.
local RANK = { chat = 0, plan = 1, manual = 2, smart = 3, edits = 4, auto = 5 }
M.RANK = RANK

-- perms_can_edit(perms) -> false when a spawn's perms deny edits, writes and
-- commands alike (a read-only child), else true. tools_swarm.edit_capable
-- uses the same test for a Boggart child.
function M.perms_can_edit(perms)
  if type(perms) ~= "table" then return true end
  local function denies_all(t) return type(t) == "table" and (t["*"] == "deny" or t["**"] == "deny") end
  local function denies(v) return v == "deny" or denies_all(v) end
  if denies(perms.edit) and denies(perms.write) and denies(perms.bash) then return false end
  if denies(perms.edit) and perms.write == nil and denies(perms.bash) then return false end
  return true
end

-- can_edit(mode, perms): would a foreign child spawned at this mode with
-- these perms get acceptEdits / workspace-write? Only at smart and above, and
-- only when its perms do not make it read-only. perm.decide asks a person
-- before such a spawn (below auto), so this is the question it asks about.
function M.can_edit(mode, perms)
  local r = RANK[mode or "smart"] or RANK.smart
  return r >= RANK.smart and M.perms_can_edit(perms)
end

-- policy(mode, edit_capable) -> { read_only, claude_mode, sandbox } | nil, why
-- mode is the mode the spawning turn runs at. A foreign agent runs its own
-- tools and cannot park an ask in Boggart's inbox, so it is never handed a
-- per-tool allow: no --allowedTools is built, and a spawn's `perms` only ever
-- make the child read-only, never grant it anything. An edit-capable child
-- (smart and above, perms not read-only) is asked about as a whole before it
-- starts: perm.decide gives the spawn its own approval below auto mode
-- (perm.foreign_spawn). chat mode has no tools, so it cannot start an agent
-- that has some.
function M.policy(mode, edit_capable)
  local r = RANK[mode or "smart"] or RANK.smart
  if r == 0 then return nil, "chat mode runs no tools; a foreign agent cannot be started" end
  local read_only = (r < RANK.smart) or not edit_capable
  return { read_only = read_only, claude_mode = read_only and "plan" or "acceptEdits",
    sandbox = read_only and "read-only" or "workspace-write" }
end

-- held(asked) -> true when the sandbox here, or the one a spawn asks for, is
-- read-only. No sandbox of Boggart's is put round another agent's CLI, so its
-- own read-only is what holds it to one.
function M.held(asked)
  local sb = require("jail").settings()
  return not sb or sb.mode == "read-only" or asked == "read-only"
end

-- Arguments no argv may carry, whatever built it.
local function bypass(arg)
  local a = tostring(arg)
  return a:find("dangerously", 1, true) ~= nil or a:find("bypassPermissions", 1, true) ~= nil
    or a:find("danger-full-access", 1, true) ~= nil or a == "--yolo"
    -- a per-tool allow list is a grant too: never built (policy), refused here
    or a == "--allowedTools" or a == "--allowed-tools"
    or a:find("^%-%-allowedTools=") ~= nil or a:find("^%-%-allowed%-tools=") ~= nil
end
M.is_bypass = bypass

-- argv(backend, o) -> argv | nil, why
--   o = { prompt, cwd, policy, model, mcp_config, budget_usd, resume, stream_input }
-- stream_input (claude): a long-lived session reading user messages as
-- stream-json on stdin (a structured Fleet row, BMUX-182); no prompt argument.
-- Its permission prompts come back over the same pipes (--permission-prompt-tool
-- stdio, BMUX-334): a person answers them from the approval inbox, so this
-- grants nothing; a one-shot run has no one to ask and keeps its mode's denial.
function M.argv(backend, o)
  local pol = o.policy or {}
  local argv
  if backend == "claude" then
    argv = { M.exe("claude"), "--print", "--output-format", "stream-json", "--verbose",
      "--strict-mcp-config", "--mcp-config", o.mcp_config,
      "--permission-mode", pol.claude_mode or "plan" }
    if o.model then argv[#argv + 1] = "--model"; argv[#argv + 1] = o.model end
    if o.budget_usd then argv[#argv + 1] = "--max-budget-usd"; argv[#argv + 1] = string.format("%g", o.budget_usd) end
    if o.resume then argv[#argv + 1] = "--resume"; argv[#argv + 1] = o.resume end
    if o.stream_input then
      argv[#argv + 1] = "--input-format"; argv[#argv + 1] = "stream-json"
      argv[#argv + 1] = "--permission-prompt-tool"; argv[#argv + 1] = "stdio"
    else
      argv[#argv + 1] = "--"
      argv[#argv + 1] = o.prompt
    end
  elseif backend == "codex" then
    local sandbox = pol.sandbox or "read-only"
    if o.resume then
      -- `exec resume` takes no -C or -s: the cwd is the spawn's, the sandbox
      -- a config override
      argv = { M.exe("codex"), "exec", "resume", "--json", "-c", string.format("sandbox_mode=%q", sandbox) }
      if o.model then argv[#argv + 1] = "-m"; argv[#argv + 1] = o.model end
      argv[#argv + 1] = "--"
      argv[#argv + 1] = o.resume
      argv[#argv + 1] = o.prompt
    else
      argv = { M.exe("codex"), "exec", "--json", "-C", o.cwd, "-s", sandbox }
      if o.model then argv[#argv + 1] = "-m"; argv[#argv + 1] = o.model end
      argv[#argv + 1] = "--"
      argv[#argv + 1] = o.prompt
    end
  else
    return nil, "unknown foreign backend " .. tostring(backend)
  end
  for _, a in ipairs(argv) do
    if bypass(a) and a ~= o.prompt then return nil, "refused: a permission-bypass flag in argv" end
  end
  return argv
end

-- ---- stream parsing ---------------------------------------------------------
-- parser(backend) -> { feed(line) -> event|nil, state }
-- state: session_id, text (the final answer), usage {input, output}, cost,
-- error, finished
function M.parser(backend)
  local st = { usage = { input = 0, output = 0 }, parts = {} }
  local P = { state = st }
  local function note(kind, text) return { kind = kind, text = text } end
  function P.feed(line)
    if type(line) ~= "string" or not line:find("^%s*{") then return nil end
    local ok, ev = pcall(json.decode, line)
    if not ok or type(ev) ~= "table" then return nil end
    if backend == "claude" then
      if type(ev.session_id) == "string" then st.session_id = ev.session_id end
      if ev.type == "system" and ev.subtype == "init" then
        st.mode = ev.permissionMode
        return note("start", "session " .. tostring(ev.session_id or "?"))
      elseif ev.type == "assistant" and type(ev.message) == "table" then
        local u = ev.message.usage
        if type(u) == "table" then
          st.usage.output = st.usage.output + (tonumber(u.output_tokens) or 0)
        end
        local out = {}
        for _, b in ipairs(type(ev.message.content) == "table" and ev.message.content or {}) do
          if b.type == "text" and type(b.text) == "string" then out[#out + 1] = b.text; st.parts[#st.parts + 1] = b.text
          elseif b.type == "tool_use" then out[#out + 1] = "[tool " .. tostring(b.name) .. "]" end
        end
        if #out > 0 then return note("assistant", table.concat(out, "\n")) end
      elseif ev.type == "result" then
        st.finished = true
        st.text = type(ev.result) == "string" and ev.result or nil
        st.cost = tonumber(ev.total_cost_usd)
        if type(ev.usage) == "table" then
          st.usage.input = tonumber(ev.usage.input_tokens) or st.usage.input
          st.usage.output = tonumber(ev.usage.output_tokens) or st.usage.output
        end
        if ev.is_error or (ev.subtype and ev.subtype ~= "success") then
          st.error = tostring(ev.subtype or "error")
          if ev.subtype == "error_max_budget_usd" then st.budget = true end
        end
        return note("result", st.error or "success")
      end
    elseif backend == "codex" then
      if ev.type == "thread.started" then
        st.session_id = ev.thread_id
        return note("start", "session " .. tostring(ev.thread_id or "?"))
      elseif ev.type == "item.completed" and type(ev.item) == "table" then
        local it = ev.item
        if (it.type == "agent_message" or it.item_type == "assistant_message") and type(it.text) == "string" then
          st.parts[#st.parts + 1] = it.text; st.text = it.text
          return note("assistant", it.text)
        elseif it.type == "command_execution" then
          return note("tool", "[command] " .. tostring(it.command or ""))
        elseif it.type == "file_change" then
          return note("tool", "[file change]")
        end
      elseif ev.type == "turn.completed" then
        st.finished = true
        if type(ev.usage) == "table" then
          st.usage.input = st.usage.input + (tonumber(ev.usage.input_tokens) or 0)
          st.usage.output = st.usage.output + (tonumber(ev.usage.output_tokens) or 0)
        end
        return note("result", "success")
      elseif ev.type == "turn.failed" then
        st.finished = true
        local e = type(ev.error) == "table" and ev.error.message or st.last_error
        st.error = tostring(e or ev.type)
        return note("result", st.error)
      elseif ev.type == "error" then
        -- not the end: codex reports retries ("Reconnecting... 2/5") this way;
        -- kept for the report if the run then fails
        st.last_error = tostring(ev.message or "error")
        return note("tool", "[error] " .. st.last_error)
      end
    end
    return nil
  end
  return P
end

-- An empty MCP config for --strict-mcp-config, written once per process.
local mcp_empty
function M.empty_mcp_config()
  if mcp_empty and sys.stat(mcp_empty) == "file" then return mcp_empty end
  local dir = (os.getenv("BOGGART_HOME") or ((os.getenv("HOME") or "/tmp") .. "/.boggart")) .. "/foreign"
  pcall(sys.mkdir_p, dir)
  local path = dir .. "/mcp-empty.json"
  local f = io.open(path, "w")
  if not f then return nil end
  f:write('{"mcpServers":{}}\n'); f:close()
  mcp_empty = path
  return path
end

local function emit(name, data)
  if bog and bog.events and bog.events.emit then pcall(bog.events.emit, name, data) end
end

-- run(rec, task) -> text, stop, info
-- Runs one attempt of the foreign agent for agent record rec (rec.foreign
-- holds backend, policy, cwd, timeout_s, model, budget_usd; rec.session's
-- token_budget the output-token budget). A second attempt (the exit
-- contract's retry) resumes the provider session with the failure as its
-- prompt. stop is nil on a clean end, "token_budget" or "timeout" when the
-- run was killed, "budget_usd" when Claude stopped itself at --max-budget-usd,
-- "error" when the agent reported one.
function M.run(rec, task)
  local fo = rec.foreign
  local proc = require("proc")
  local cwd = rec.workdir or fo.cwd
  if not (type(cwd) == "string" and sys.stat(cwd) == "dir") then
    error("foreign agent: no working directory", 0)
  end
  local prompt = task
  if prompt == nil then
    -- the retry: the nudge the exit contract queued
    local inbox = rec.session.inbox or {}
    prompt = table.concat(inbox, "\n\n"); rec.session.inbox = nil
  end
  -- asked at every start: its thread's sandbox may have changed since the spawn
  if not (fo.policy and fo.policy.read_only) and M.held() then fo.policy = M.policy("plan", false) end
  local mcp = fo.backend == "claude" and M.empty_mcp_config() or nil
  if fo.backend == "claude" and not mcp then error("foreign agent: cannot write the empty MCP config", 0) end
  local argv, why = M.argv(fo.backend, { prompt = prompt, cwd = cwd, policy = fo.policy,
    model = fo.model, mcp_config = mcp, budget_usd = fo.budget_usd, resume = fo.session_id })
  if not argv then error("foreign agent: " .. tostring(why), 0) end

  local P = M.parser(fo.backend)
  local st = P.state
  local budget = tonumber(rec.session.token_budget)
  local deadline = M.timeout(fo.timeout_s)
  -- the child's wall-clock deadline (spawn deadline_s, cut to its parent's
  -- remaining time; lua/limits.lua) bounds the process as well
  local left = require("limits").remaining_s(rec.session)
  if left then deadline = math.max(0.001, math.min(deadline, left)) end
  emit("thread:child_progress", { agent_id = rec.id, thread_id = rec.parent_thread,
    child_thread = rec.child_thread, backend = fo.backend, kind = "prompt", text = prompt:sub(1, 2000) })
  rec.session.messages[#rec.session.messages + 1] = { role = "user", content = prompt }

  local env, gone = M.child_env()
  if env == nil then error("foreign agent: cannot read the environment to scrub it", 0) end
  if gone and #gone > 0 and bog and bog.log then
    bog.log("foreign agent " .. tostring(rec.id) .. ": not passed to the child: " .. table.concat(gone, " "))
  end
  local h = proc.start{ argv = argv, cwd = cwd, env = env, timeout_s = deadline, grace_s = 2,
    tag = "foreign:" .. tostring(rec.id) }
  rec.foreign_proc = h
  local consumed, pending, stop = 0, "", nil
  local function drain()
    while consumed < #h.chunks do
      consumed = consumed + 1
      pending = pending .. h.chunks[consumed]
    end
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then break end
      local line = pending:sub(1, nl - 1); pending = pending:sub(nl + 1)
      local ev = P.feed(line)
      if ev then
        emit("thread:child_progress", { agent_id = rec.id, thread_id = rec.parent_thread,
          child_thread = rec.child_thread, backend = fo.backend, kind = ev.kind,
          text = tostring(ev.text or ""):sub(1, 2000), session_id = st.session_id })
      end
    end
    if budget and budget > 0 and st.usage.output > budget and not stop then
      stop = "token_budget"; h:kill("sigkill")
    end
  end
  while h:poll() == "running" do
    drain()
    if coroutine.isyieldable() then coroutine.yield("proc", h) else require("proc").turn() end
  end
  drain()
  if pending ~= "" then pending = pending .. "\n"; drain() end
  -- whatever is left of its process group goes too: a kill that raced a fork,
  -- or something the agent left running in the background
  local caps = sys.caps()
  if h.pid and caps.process_groups then pcall(sys.kill_tree, h.pid, caps.SIGKILL) end
  h:_cleanup()
  rec.foreign_proc = nil
  local res = h:result()
  if res.timed_out and not stop then stop = "timeout" end
  -- Claude's own USD cap, not Boggart's token budget: named for what ran out
  if st.budget and not stop then stop = "budget_usd" end
  if st.session_id then fo.session_id = st.session_id end
  local text = st.text or table.concat(st.parts, "\n")
  if not stop and (st.error or not st.finished or res.code ~= 0) then
    stop = "error"
    local tail = res.out:sub(-600):gsub("%s+$", "")
    local e = st.error or st.last_error
    text = (text ~= "" and (text .. "\n") or "") .. string.format("[%s exited %s%s]%s", fo.backend,
      tostring(res.code), e and (": " .. e) or "",
      (not st.finished and tail ~= "") and ("\n" .. tail) or "")
  end
  rec.session.messages[#rec.session.messages + 1] = { role = "assistant", content = text }
  fo.usage = { input = (fo.usage and fo.usage.input or 0) + st.usage.input,
    output = (fo.usage and fo.usage.output or 0) + st.usage.output,
    cost_usd = st.cost and ((fo.usage and fo.usage.cost_usd or 0) + st.cost) or (fo.usage and fo.usage.cost_usd) }
  emit("thread:child_progress", { agent_id = rec.id, thread_id = rec.parent_thread,
    child_thread = rec.child_thread, backend = fo.backend, kind = "done",
    text = stop or "ok", session_id = fo.session_id, usage = fo.usage })
  return text, stop, { usage = fo.usage, session_id = fo.session_id, code = res.code }
end

-- stop the live child of agent id, if any (a cancelled or killed child)
function M.kill(id)
  return require("proc").kill_tagged("foreign:" .. tostring(id))
end

return M
