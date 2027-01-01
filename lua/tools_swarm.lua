-- tools_swarm.lua -- the swarm-only tools that let an agent orchestrate and
-- message peers. Registered into the tool registry when swarm mode starts.
-- "self" is always the currently-running agent (bog.sched.current()).
local json = require("json")
local M = {}

-- Messages popped from a mailbox during await that aren't the awaited results
-- are stashed so the `inbox` tool can still surface them. await marks each one
-- processed in the journal as it stashes it, so the stash is the only copy:
-- held in memory, a crash or a step that ends between await and inbox lost
-- them. It lives in the store (swarm_stash) so it outlasts the process, as
-- the journal does. Agent ids are session row ids, unique across processes,
-- so a later process reading a mailbox's stash reads that agent's mail only.
-- The table is the fallback only when there is no store, or the write failed.
local stash = {}
local function mem_push(id, payload) stash[id] = stash[id] or {}; table.insert(stash[id], payload) end

local function stash_push(id, payload)
  local c = bog.db
  if c then
    local ok, r = pcall(c.run, c, "INSERT INTO swarm_stash(mailbox, payload, at) VALUES (?, ?, ?)",
      { tostring(id), payload, os.time() })
    if ok and r then return end
  end
  mem_push(id, payload)
end

local function stash_take(id)
  local out = {}
  local c = bog.db
  if c then
    local key = tostring(id)
    local ok, rows = pcall(c.query, c, "SELECT id, payload FROM swarm_stash WHERE mailbox=? ORDER BY id", { key })
    if ok and rows and #rows > 0 then
      -- Delete up to the last row read, not the whole mailbox: nothing yields
      -- between the two statements, but another process may append after the
      -- select, and its rows belong to the next take.
      pcall(c.run, c, "DELETE FROM swarm_stash WHERE mailbox=? AND id<=?", { key, rows[#rows].id })
      for _, r in ipairs(rows) do out[#out + 1] = r.payload end
    end
  end
  for _, p in ipairs(stash[id] or {}) do out[#out + 1] = p end
  stash[id] = nil
  return out
end
M.stash_push, M.stash_take = stash_push, stash_take

-- A mailbox can have more than one reader: calls that run at once over
-- `boggart mcp`, or one agent awaiting its children one at a time, where the
-- second child's result arrives during the wait for the first. A result a
-- reader took for an agent it did not ask about went to the stash, where only
-- `inbox` looked, so the await that did ask waited out its deadline for mail
-- already delivered. An await now looks in the stash as well. What `inbox`
-- showed is kept for it under a second key, so it is not shown twice, and so is
-- what an await gave its caller: an agent reports once, so a second await of it
-- (at the same time, or after the first answer was compacted away) finds the
-- result here. The newest SHOWN_KEEP of a mailbox stay, long ones as await
-- shows them.
M.SHOWN_KEEP = 200
local SHOWN_BYTES = 8192
local clamp
local stashes = {} -- mailbox -> stashes so far: an await looks again when it moved
local function shown_key(id) return tostring(id) .. ":shown" end

local function as_result(payload)
  local ok, m = pcall(json.decode, payload)
  return ok and type(m) == "table" and m.kind == "result" and m or nil
end

-- keep(id, payload, shown): stash mail this reader took off `id` for another
-- one. An await parked on "recv" sees no mail for it, so it is woken.
local function keep(id, payload, shown)
  local key = shown and shown_key(id) or id
  if shown and #payload > SHOWN_BYTES then
    local m = as_result(payload)
    if m then m.text, m.cut, m.result = clamp(m.text), true, nil; payload = json.encode(m) end
  end
  stash_push(key, payload)
  if shown then
    while stash[key] and #stash[key] > M.SHOWN_KEEP do table.remove(stash[key], 1) end
    if bog.db then
      pcall(bog.db.run, bog.db, "DELETE FROM swarm_stash WHERE mailbox=? AND id NOT IN "
        .. "(SELECT id FROM swarm_stash WHERE mailbox=? ORDER BY id DESC LIMIT ?)", { key, key, M.SHOWN_KEEP })
    end
  end
  stashes[id] = (stashes[id] or 0) + 1
  bog.sched.wake(id)
end
M.keep = keep

-- The stashed result of an agent in `pending`, or nil. The ids are looked at
-- first: most of what is kept is not asked for, and need not be decoded.
local function answers(payload, pending)
  for n in payload:gmatch('"from":%s*(%-?%d+)') do
    if pending[tonumber(n)] then
      local m = as_result(payload)
      return m and pending[m.from] and m or nil
    end
  end
end

-- The stashed results of the agents in `pending`. One nobody was given yet
-- moves to the second key.
local function stash_claim(id, pending)
  local out, taken = {}, {}
  local function take(m) pending[m.from] = nil; out[#out + 1] = m end
  for _, key in ipairs({ id, shown_key(id) }) do
    local c = bog.db
    local ok, rows = false, nil
    if c then
      ok, rows = pcall(c.query, c, "SELECT id, payload FROM swarm_stash WHERE mailbox=? ORDER BY id", { tostring(key) })
    end
    for _, row in ipairs(ok and rows or {}) do
      local m = answers(row.payload, pending)
      if m and key ~= id then take(m)
      elseif m then
        local okd, d = pcall(c.run, c, "DELETE FROM swarm_stash WHERE id=?", { row.id })
        if okd and d and d.changes == 1 then take(m); taken[#taken + 1] = row.payload end
      end
    end
    local mem = stash[key] or {}
    for i = #mem, 1, -1 do
      local m = answers(mem[i], pending)
      if m then
        take(m)
        if key == id then taken[#taken + 1] = table.remove(mem, i) end
      end
    end
  end
  for _, payload in ipairs(taken) do keep(id, payload, true) end
  return out
end

-- given_out(id): what to say about an agent that has ended and whose result is
-- neither in the mailbox nor in the stash, or nil while one may still come. It
-- was handed out long ago (SHOWN_KEEP), or the agent was stopped with the turn
-- that started it. Waiting for it again would last until the deadline.
-- An agent here leaves live_recs only after its result is sent, and a placed
-- one's status is written together with it, so nothing in flight is missed.
local ENDED = { done = true, error = true, killed = true }
local function given_out(id)
  if (bog.thread and bog.thread.live_recs or {})[id] or not bog.db then return nil end
  local ok, rows = pcall(bog.db.query, bog.db, "SELECT status, title FROM sessions WHERE id=?", { id })
  local r = ok and rows and rows[1]
  if not (r and ENDED[r.status]) then return nil end
  local last
  local okt, t = pcall(bog.store.thread_load, id)
  local msgs = okt and t and type(t.messages) == "table" and t.messages or {}
  for i = #msgs, 1, -1 do
    local c = msgs[i].role == "assistant" and msgs[i].content
    if type(c) == "string" then last = c
    elseif type(c) == "table" then
      local parts = {}
      for _, b in ipairs(c) do if type(b) == "table" and b.type == "text" then parts[#parts + 1] = b.text end end
      if #parts > 0 then last = table.concat(parts, "\n") end
    end
    if last then break end
  end
  return { kind = "result", from = id, agent = r.title, ok = r.status == "done",
    text = "(it had already ended, " .. r.status .. ", and has nothing new to report. Its last message:)\n"
      .. (last or "(none)") }
end

-- A single child's result can be long; N of them concatenated into the
-- coordinator's transcript floods its window (and then compaction summarizes the
-- results away). Bound each child to a head+tail slice so a wide fan-in stays
-- legible -- the coordinator can ask a child for detail if it needs it.
local CHILD_CAP = 4000
function clamp(s)
  s = tostring(s or "")
  if #s <= CHILD_CAP then return s end
  local head = math.floor(CHILD_CAP * 0.7)
  local tail = CHILD_CAP - head
  return s:sub(1, head) .. "\n…[" .. (#s - CHILD_CAP) .. " chars elided; ask the agent for detail]…\n"
    .. s:sub(#s - tail + 1)
end

-- The caller's mailbox. A spawned agent's actor id is its numeric agent id,
-- which is its mailbox. A serve turn runs as the actor "serve:turn:<job>"
-- (serveloop): a string, which swarm mailboxes do not take, so before this
-- every await in a thread's turn failed with "number expected, got string"
-- and every child's result went nowhere. Its mailbox is its session's id --
-- the id its children's rows already name as their parent. With no session
-- either (a tool called over `boggart mcp`), the process has one mailbox, a
-- thread row so the id is never one another agent or an earlier run held; a
-- process with no store gets a negative id, as an actor coordinator does.
local own_box, own_db
-- -> mailbox id, true when the actor itself is that id (it can yield "recv")
function M.mailbox()
  local id = bog.sched.current()
  if type(id) == "number" then return id, true end
  local okS, S = pcall(function() return bog.active_session and bog.active_session() end)
  local sid = okS and type(S) == "table" and math.tointeger(S.id) or nil
  if sid then return sid, false end
  if type(id) ~= "string" then return id, true end
  if not own_box or own_db ~= bog.db then
    local okt, row = pcall(function()
      return bog.store.thread_create{ title = "mailbox: " .. id, status = "done" }
    end)
    own_box = okt and math.tointeger(row) or -900000
    own_db = bog.db
  end
  return own_box, false
end

local defs = {}

-- ---------------------------------------------------------------------------
-- placers: where else a child may run
-- ---------------------------------------------------------------------------
--
-- spawn runs a child here. A placer (swarm.add_placer) runs it somewhere else
-- -- another machine, a container, a queue -- and is chosen by the call's
-- `placement`. The core knows nothing about any such place; it only asks
-- each placer in registration order whether it accepts the placement, and the
-- first that does gets the child. What comes back is shaped like a local
-- child: an agent id, and one {kind="result"} message to the caller's mailbox
-- when it ends (ctx.report), so await, inbox and the verdict work unchanged.
-- Kept on bog so a harness reload does not drop what extensions registered.
M.placers = bog.__placers or {}
bog.__placers = M.placers

-- The schema property exists only while a placer does: with none, spawn's
-- schema is byte-for-byte what it always was and the prompt cache holds.
local function sync_placement_schema()
  local props = defs.spawn and defs.spawn.input_schema.properties
  if not props then return end
  if #M.placers == 0 then props.placement = nil; return end
  local names = {}
  for _, p in ipairs(M.placers) do
    names[#names + 1] = p.description and (p.name .. " (" .. p.description .. ")") or p.name
  end
  props.placement = { description = "where this child runs; omit to run it here. Understood by: "
    .. table.concat(names, "; ") .. ". Cannot be combined with fork." }
end

-- add_placer(name, { accepts = fn(placement, args) -> bool,
--                    spawn = fn(ctx) -> true | {fields for the answer} | nil, err,
--                    description = "..." })
-- ctx: placement, task, args (the spawn arguments without placement), id (the
-- child's agent id, a thread row already made), parent_id, mailbox,
-- report(ok, text, extra) -- call exactly once when the child ends.
-- Re-adding a name replaces that placer in place.
function M.add_placer(name, spec)
  assert(type(name) == "string" and name ~= "", "add_placer: name required")
  assert(type(spec) == "table" and type(spec.accepts) == "function" and type(spec.spawn) == "function",
    "add_placer: spec needs accepts and spawn functions")
  local p = { name = name, accepts = spec.accepts, spawn = spec.spawn,
    description = type(spec.description) == "string" and spec.description or nil }
  local replaced = false
  for i, old in ipairs(M.placers) do
    if old.name == name then M.placers[i] = p; replaced = true; break end
  end
  if not replaced then M.placers[#M.placers + 1] = p end
  sync_placement_schema()
  return p
end

function M.remove_placer(name)
  for i, p in ipairs(M.placers) do
    if p.name == name then table.remove(M.placers, i); sync_placement_schema(); return true end
  end
  return false
end

-- Hand a spawn to the first placer that accepts its placement. -> json | "Tool error: ..."
local function place(a, host)
  local placer
  for _, p in ipairs(M.placers) do
    local okp, yes = pcall(p.accepts, a.placement, a)
    if okp and yes then placer = p; break end
  end
  if not placer then return "Tool error: [validation_error] no placer for this placement" end
  local args = {}
  for k, v in pairs(a) do if k ~= "placement" then args[k] = v end end
  local parent = bog.sched.current()
  local mailbox = host and host.mailbox
  if mailbox == nil then mailbox = M.mailbox() end
  local db_parent = math.type(parent) == "integer" and parent or nil
  if not db_parent then
    local S = (bog.active_session and bog.active_session()) or bog.session
    db_parent = S and math.tointeger(S.id) or nil
  end
  -- a real thread row, so the id is unique among local agents and the child
  -- shows in `threads` like any other
  local id = bog.store.thread_create{ parent_id = db_parent,
    title = type(a.name) == "string" and a.name or ("placed: " .. placer.name),
    status = "running", spec = { placer = placer.name } }
  local reported = false
  local ctx = { placement = a.placement, task = a.task, args = args, id = id,
    parent_id = parent, mailbox = mailbox, placer = placer.name,
    parent_thread = host and host.parent_thread, base = host and host.base }
  function ctx.report(ok, text, extra)
    if reported then return false end
    reported = true
    pcall(bog.store.thread_set_status, id, ok and "done" or "error")
    local msg = { kind = "result", from = id, agent = placer.name, ok = ok and true or false,
      text = tostring(text or "") }
    if type(extra) == "table" then
      for k, v in pairs(extra) do if msg[k] == nil then msg[k] = v end end
    end
    if mailbox then swarm.send(id, mailbox, json.encode(msg)) end
    return true
  end
  local okc, res, why = pcall(placer.spawn, ctx)
  if not okc or not res then
    if not reported then reported = true; pcall(bog.store.thread_set_status, id, "error") end
    return "Tool error: [validation_error] placer " .. placer.name .. ": " .. tostring(okc and why or res)
  end
  -- a placer may add to the answer (where the child runs, its branch)
  local out = { spawned = id, placer = placer.name }
  if type(res) == "table" then
    for k, v in pairs(res) do if out[k] == nil then out[k] = v end end
  end
  return json.encode(out)
end

defs.spawn = {
  description = "Spawn a sub-agent (its own conversation thread) to work on a task in parallel; "
    .. "returns its id. Optionally name a standard agent (researcher/coder/critic) and/or skills. "
    .. "Pass `deliverables` (paths the agent MUST produce) and/or `verify` (a checker tool) to hold "
    .. "the agent to an exit contract: an agent that does not deliver + verify is reported as failed. "
    .. "Pass `fork = true` to start the child as a copy of YOUR conversation so far (same prompt, "
    .. "tools and model, so it reuses your cached prefix and already knows what you have read); "
    .. "use it for a subtask that needs your context, and a fresh spawn for one that does not.",
  input_schema = {
    type = "object",
    properties = {
      task = { type = "string" },
      agent = { type = "string", description = "standard agent name" },
      pack = { type = "string", description = "an active pack's id: the child runs under that pack's profile (its model unless you pass model, its permission policy as an extra restriction, and only the MCP servers it lists), with the pack versions active now" },
      model = { type = "string", description = "model for this child. Either a model id, or the NAME of a configured endpoint preset -- which carries its own server, wire and credential, so a child can run on a different provider entirely (e.g. a cheap local model for a mechanical subtask). `preset/model-id` picks a specific model at that endpoint." },
      skills = { type = "array", description = "skill names the child carries out. Each skill's setup code runs before the child's first turn (and may answer for it with no model call), and its code checks gate the child's result." },
      deliverables = { type = "array", description = "absolute paths the agent must create for success" },
      verify = { anyOf = { { type = "string" }, { type = "object", properties = {
          cmd = { type = "string" }, cwd = { type = "string" }, timeout_sec = { type = "integer" },
          tool = { type = "string" }, args = { type = "object" } } } },
        description = "how success is confirmed: the name of a checker tool run (trusted) on the deliverable; {tool, args}; {cmd, cwd, timeout_sec}, a command that must exit 0, run where the child worked unless cwd is given, under YOUR bash permissions (cmd 'auto': the project's own test command); or testrun:gate / testrun:quick to have the project's declared tests (boggart.tests.lua) decide. A child with its own worktree and a manifest there is held to them by default." },
      task_key = { type = "string", description = "the tracker task the child is closing: its declared tests then run in gate mode, not quick" },
      effort = { type = "string", description = "reasoning effort for this child: minimal|low|medium|high, or none (default: the parent's, else medium). Use low for simple tasks, high for hard ones. none sends no effort setting at all, so the endpoint's own default applies (which on some models is high, not no reasoning)." },
      schema = { type = "object", description = "a JSON Schema the child MUST answer with (its reply ends with a matching JSON object). Its `required` keys are enforced by the exit contract, so a prose-only answer is retried. Use this whenever you intend to branch on the result rather than read it." },
      sandbox = { type = "string", enum = { "off", "workspace-write", "read-only" }, description = "the OS jail for this child's commands (bash, sys.exec). It can only NARROW: the child gets the stricter of this and what you run under, so asking for off under a read-only parent stays read-only." },
      perms = { type = "object", description = "a permission profile for this child alone: {bash={[\"git *\"]=\"allow\",[\"*\"]=\"deny\"}, edit={[\"src/**\"]=\"allow\"}}. It can only NARROW what this run already permits, never widen it -- use it to make a reviewer read-only." },
      budget = { type = "integer", description = "output-token budget for this child. Exceeding it stops the child and reports failure, so a runaway worker cannot spend the whole run." },
      fork = { type = "boolean", description = "start the child from a copy of your conversation (your system prompt, tools, model, effort, limits and permission profile) instead of a blank one; it gets `task` as its next message. Default false. Cannot be combined with `agent` or `skills` (they would change the prompt), and a forked child cannot fork again." },
      worktree = { type = "boolean", description = "give the child its own git worktree and branch, cut from your thread's HEAD (only inside a thread's turn): it edits there, never in your checkout, and what it changed is committed on its branch when it finishes (the result names the branch and the diff stat). Use it for children that edit in parallel." },
      name = { type = "string", description = "a short name for the child, shown on its thread and on its approvals" },
      backend = { type = "string", enum = { "boggart", "claude", "codex" }, description = "who runs the child: boggart (default, a Boggart agent), claude (Claude Code headless) or codex (codex exec). A foreign agent runs in the child's worktree (or your thread's checkout) with its own tools, outside the per-call approval Boggart's tools get. It is read-only (claude plan, codex -s read-only) when your mode is below smart or perms make it read-only (perms={edit={[\"*\"]=\"deny\"},bash={[\"*\"]=\"deny\"}}); otherwise it can edit and run commands in its directory, and below auto mode the spawn itself waits for a person's approval first. perms never grant it anything, and no permission-bypass flag is ever used. deliverables, verify, budget and timeout_s hold it to the same exit contract. Not with fork, agent or skills." },
      deadline_s = { type = "number", description = "wall-clock deadline for this child, in seconds. Past it the child stops (an in-flight model call is abandoned) and is reported failed with stop 'deadline'. Never more than YOUR remaining time: a child under a deadline gets at most what its parent has left, asked for or not." },
      timeout_s = { type = "number", description = "a foreign backend's deadline in seconds (default 1800, or deadline_s): past it the agent is killed and reported failed" },
      budget_usd = { type = "number", description = "the most this child and everything it spawns may spend, in estimated USD from the pricing table. Checked before each model call; over it the child stops with stop 'budget_usd' and is reported failed. A model with no price is refused unless budget_usd_unpriced = 'allow'. backend claude: checked only after each request, so one request can overshoot it; give it at least $0.50. backend codex: refused, as codex reports no cost." },
      budget_usd_unpriced = { type = "string", enum = { "allow" }, description = "'allow' runs a budget_usd child on a model the pricing table does not know, estimating it at the default rate" },
    },
    required = { "task" },
  },
  -- host: what only code in this process may add (M.spawn_for); a tool call
  -- has no way to pass it
  run = function(a, _, host)
    if type(a.task) ~= "string" or a.task == "" then return "Tool error: spawn requires 'task'" end
    -- The fanout cap is what distinguishes single-agent mode from a swarm, and
    -- it is enforced here rather than by hiding the tool: refusing with the
    -- reason lets the model do the work itself instead of retrying blindly.
    if bog.thread.at_capacity() then
      return string.format(
        "Tool error: [validation_error] agent cap reached (%d): cannot spawn more agents. "
        .. "Do this work yourself.", bog.thread.max_agents)
    end
    if a.placement ~= nil then
      -- a fork is a copy of this process's conversation; it cannot be elsewhere
      if a.fork == true then
        return "Tool error: [validation_error] placement cannot be combined with fork: "
          .. "a fork copies your conversation in this process"
      end
      return place(a, host)
    end
    local FA = require("foreignagent")
    local berr = FA.check_backend(a.backend)
    if berr then return berr end
    local foreign
    if a.backend and FA.FOREIGN[a.backend] then
      if a.fork == true or a.agent ~= nil or a.skills ~= nil then
        return "Tool error: [validation_error] backend " .. a.backend .. " cannot be combined with "
          .. "`fork`, `agent` or `skills`: they shape a Boggart agent"
      end
      local okm, mode = pcall(function()
        return require("invoke").owned_mode() or require("perm").state().mode
      end)
      local pol, why = FA.policy(okm and mode or "smart", not FA.held(a.sandbox) and M.edit_capable(a))
      if not pol then return "Tool error: [validation_error] " .. why end
      if a.backend == "codex" and a.budget_usd ~= nil then
        -- codex exec reports tokens, not dollars, and takes no USD cap: a
        -- budget_usd here would be a limit nothing enforces
        return "Tool error: [validation_error] budget_usd is not supported for backend codex: "
          .. "it reports no cost to hold the child to. Use budget (output tokens) or timeout_s."
      end
      local okd, dir = pcall(function() return require("tools").bash_dir() end)
      foreign = { backend = a.backend, policy = pol, cwd = okd and dir or nil, model = a.model,
        timeout_s = FA.timeout(a.timeout_s or a.deadline_s), budget_usd = tonumber(a.budget_usd) }
    end
    local fork = a.fork == true
    if fork then
      -- A fork is the parent's prompt and tools by definition; an agent spec or
      -- skills would replace both and silently make it a fresh spawn that also
      -- pays for the copied history.
      if a.agent ~= nil or a.skills ~= nil then
        return "Tool error: [validation_error] fork cannot be combined with `agent` or "
          .. "`skills`: a fork keeps your prompt and tools. Spawn without fork for a specialist."
      end
      -- Depth one. The agent cap bounds how many agents exist, but each fork
      -- also carries a full copy of a transcript that keeps growing; forks of
      -- forks multiply that memory for no context the first fork lacked.
      local me = bog.thread.live_recs[bog.sched.current()]
      if me and me.forked_from then
        return "Tool error: [validation_error] a forked agent cannot fork again. "
          .. "Spawn without fork, or do this work yourself."
      end
    end
    local worktree = a.worktree
    if worktree == nil and M.worktree_default() and M.edit_capable(a) then
      -- swarm worktree default: only a child that can edit gets a tree; a
      -- reader shares the parent's checkout
      local kids = require("threadkids")
      worktree = kids.parent_thread_for(bog.sched.current()) ~= nil or nil
    end
    if type(a.verify) == "table" and a.verify.cmd ~= nil
       and (type(a.verify.cmd) ~= "string" or not a.verify.cmd:find("%S") or a.verify.tool ~= nil) then
      return "Tool error: [validation_error] verify.cmd is a non-empty command, and not combined with verify.tool"
    end
    local mailbox = host and host.mailbox
    if mailbox == nil then mailbox = M.mailbox() end
    local okc, id = pcall(bog.thread.spawn, {
      task = a.task, agent = a.agent, model = (not foreign) and a.model or nil, skills = a.skills,
      pack = (not foreign) and type(a.pack) == "string" and a.pack or nil,
      -- the child's job IS these skills: their before/verify/finally run
      -- around its turn (thread._run), unlike an agent spec's ambient skills
      unit_skills = type(a.skills) == "table" and a.skills or nil,
      foreign = foreign,
      deliverables = a.deliverables, verify = a.verify, effort = a.effort,
      task_key = type(a.task_key) == "string" and a.task_key or nil,
      schema = a.schema, budget = a.budget, perms = a.perms, fork = fork or nil, sandbox = a.sandbox,
      parent_id = bog.sched.current(), mailbox = mailbox, worktree = worktree == true or nil,
      name = type(a.name) == "string" and a.name or nil,
      deadline_s = tonumber(a.deadline_s), budget_usd = tonumber(a.budget_usd),
      budget_usd_unpriced = a.budget_usd_unpriced,
      parent_thread = host and host.parent_thread, base = host and host.base, tree = host and host.tree,
      workdir = host and host.workdir, workdir_shared = host and host.workdir and true or nil,
      only = host and host.only, perm_base = host and host.perm_base,
    })
    if not okc then return "Tool error: [validation_error] " .. tostring(id) end
    if host then host.rec = bog.thread.live_recs[id] end
    local kid = require("threadkids").of_agent(id)
    local fmode = foreign and (foreign.backend == "claude" and foreign.policy.claude_mode or foreign.policy.sandbox) or nil
    local crec = bog.thread.live_recs[id]
    local sandbox = crec and crec.sandbox or nil
    if kid then
      return json.encode{ spawned = id, thread = kid.thread_id, branch = kid.branch, worktree = kid.workdir,
        backend = foreign and foreign.backend or nil, permission = fmode, sandbox = sandbox }
    end
    return json.encode{ spawned = id, backend = foreign and foreign.backend or nil, permission = fmode, sandbox = sandbox }
  end,
}

-- spawn_for(args, host) -> what the spawn tool answers. The same spawn, admitted
-- as the same call under the caller's permissions, for code in this process
-- that starts children itself (lua/goaltasks.lua). host:
--   parent_thread  the thread row the child goes under
--   base           the commit its worktree is cut from
--   tree           a git tree its worktree's files are set to (threadkids.prepare)
--   workdir        the directory it works in when it has no worktree: another's,
--                  so the tests declared there do not judge this child
--   only           a set of tool names it is held to
--   perm_base      its fixed permissions (thread.new_agent)
--   mailbox        where its result goes; false for nowhere
-- and host.rec is the child's record once it has started here.
function M.spawn_for(args, host)
  return require("invoke").string(nil, "spawn", args, { registry = bog.tools,
    runner = function(_, a) return defs.spawn.run(a, nil, host) end })
end

-- Every wait has a deadline (ben-2026-11-25-1): await gives up after
-- timeout_s (default BOGGART_AWAIT_TIMEOUT, 1800 s; at most a day) and says
-- which agents have not reported. They keep running; awaiting them again
-- waits again.
M.AWAIT_DEFAULT = 1800
M.AWAIT_MAX = 24 * 3600
function M.await_timeout(v)
  local n = tonumber(v)
  if not (n and n == n and n > 0) then
    n = tonumber(os.getenv("BOGGART_AWAIT_TIMEOUT") or "")
    if not (n and n == n and n > 0) then n = M.AWAIT_DEFAULT end
  end
  return math.min(n, M.AWAIT_MAX)
end

-- spawn's worktree default (BOGGART_SPAWN_WORKTREE=1): edit-capable children
-- of a thread turn get their own worktree unless the call says otherwise.
function M.worktree_default()
  local v = os.getenv("BOGGART_SPAWN_WORKTREE")
  return v == "1" or v == "true" or v == "on"
end

-- Can a child spawned with these arguments change files? Its skills' tool
-- set (none named: the whole registry) holds write, edit or bash, and its
-- permission profile does not deny every edit.
function M.edit_capable(a)
  local skills = a.skills
  if a.agent and bog.agents and bog.agents.load then
    local spec = bog.agents.load(a.agent) or {}
    skills = skills or spec.skills
  end
  if type(skills) == "table" and #skills > 0 and bog.skills and bog.skills.resolve then
    local ok, _, allow = pcall(bog.skills.resolve, skills)
    if ok and type(allow) == "table" and next(allow) ~= nil
        and not (allow.write or allow.edit or allow.bash) then
      return false
    end
  end
  return require("foreignagent").perms_can_edit(a.perms)
end

defs.await = {
  description = "Wait for spawned sub-agents to finish and return their results. Pass the ids "
    .. "returned by spawn. Blocks (cooperatively) until every id has reported, or until "
    .. "timeout_s (default 1800) passes: then it returns what has arrived and names the "
    .. "agents still running.",
  input_schema = {
    type = "object",
    properties = { ids = { type = "array" },
      timeout_s = { type = "number", description = "give up after this many seconds (default 1800)" } },
    required = { "ids" },
  },
  run = function(a)
    local self, own = M.mailbox()
    local pending, count = {}, 0
    for _, id in ipairs(a.ids or {}) do
      local n = tonumber(id)
      if n then pending[n] = true; count = count + 1 end
    end
    if count == 0 then return "Tool error: await requires a non-empty 'ids' array" end
    local results = {}
    local limit = M.await_timeout(a.timeout_s)
    local deadline = os.time() + limit
    -- a recv-blocked actor runs only when mail arrives: at the deadline it is
    -- woken without any (a message to itself could go to another reader)
    local uv = require("uv")
    local timer, due = own and uv.new_timer and uv.new_timer() or nil, false
    if timer then
      uv.timer_start(timer, math.floor(limit * 1000) + 50, 0, function()
        due = true -- os.time() is whole seconds: a 1.5 s limit may not show there yet
        bog.sched.wake(self)
        pcall(uv.close, timer)
      end)
      -- unref'd: the deadline never keeps a loop alive on its own (a driver
      -- sleeping in uv.run("once") still returns at once when nothing else is
      -- pending); in a serve the listener keeps the loop turning and it fires
      if uv.unref then pcall(uv.unref, timer) end
    end
    local timed_out, looked, first = false, nil, true
    while next(pending) do
      if looked ~= (stashes[self] or 0) then
        looked = stashes[self] or 0
        for _, m in ipairs(stash_claim(self, pending)) do results[#results + 1] = m end
      end
      while true do
        local payload, jid = swarm.recv(self)
        if not payload then break end
        local ok, m = pcall(json.decode, payload)
        if ok and type(m) == "table" and m.kind == "result" and pending[m.from] then
          results[#results + 1] = m
          pending[m.from] = nil
          keep(self, payload, true)
          swarm.mark_processed(jid)
        elseif ok and type(m) == "table" and m.kind == "await_tick" then
          -- how an older version woke itself; a journal can still hold one
          if jid then swarm.mark_processed(jid) end
        else
          keep(self, payload) -- for `inbox`, or for the await it answers
          if jid then swarm.mark_processed(jid) end
        end
      end
      if first then
        first = false
        for id in pairs(pending) do
          local m = given_out(id)
          if m then pending[id] = nil; results[#results + 1] = m end
        end
      end
      if next(pending) and (due or os.time() >= deadline) then timed_out = true; break end
      if next(pending) then
        -- an actor whose id is not its mailbox (a serve turn) cannot be woken
        -- by mail: it looks again every tenth of a second
        if own then coroutine.yield("recv") else require("proc").sleep(0.1) end
      end
    end
    if timer then pcall(uv.timer_stop, timer); pcall(uv.close, timer) end
    -- Computed verdict, prepended so the coordinator's own context carries the
    -- hard count -- a model reading "2 of 14 succeeded" cannot as easily narrate
    -- the fan-out as a success. (Today m.ok means the child did not crash; once
    -- Phase 1's exit contract lands it means delivered + verified.)
    local n_ok, n_failed = 0, 0
    for _, m in ipairs(results) do
      if m.ok then n_ok = n_ok + 1 else n_failed = n_failed + 1 end
    end
    local out = { string.format(
      "VERDICT (computed, not self-reported): %d of %d agents succeeded, %d failed. "
      .. "Report this honestly; do not call a partial fan-out a success.",
      n_ok, #results, n_failed) }
    if timed_out then
      local still = {}
      for id in pairs(pending) do still[#still + 1] = tostring(id) end
      table.sort(still)
      out[1] = out[1] .. string.format("\nDEADLINE: %d agent(s) did not report within %gs: %s. "
        .. "They are still running; await them again or carry on without them.",
        #still, limit, table.concat(still, ", "))
    end
    for _, m in ipairs(results) do
      -- the child thread, on its own line: the header keeps its shape
      -- ("### agent N (name)[ [error]]"), which ctxgraph reads back
      local where = ""
      if m.thread then
        where = string.format("(child thread %s%s%s)\n", m.thread,
          m.branch and (", branch " .. m.branch) or "",
          m.diff_stat and (": " .. m.diff_stat) or (m.branch and ": no changes" or ""))
      end
      if m.backend then
        local u = type(m.usage) == "table" and m.usage or {}
        where = where .. string.format("(backend %s%s, worktree %s; usage: %d in, %d out%s)\n", m.backend,
          m.session_id and (", session " .. tostring(m.session_id)) or "", tostring(m.workdir or "?"),
          math.floor(tonumber(u.input) or 0), math.floor(tonumber(u.output) or 0),
          tonumber(u.cost_usd) and string.format(", $%.4f", u.cost_usd) or "")
      end
      out[#out + 1] = string.format("### agent %d (%s)%s\n%s%s",
        m.from, m.backend or m.agent or "agent", m.ok and "" or " [error]", where, m.cut and m.text or clamp(m.text))
    end
    return table.concat(out, "\n\n")
  end,
}

defs.send = {
  description = "Send a message directly to another agent by id.",
  input_schema = {
    type = "object",
    properties = { to = { type = "integer" }, message = { type = "string" } },
    required = { "to", "message" },
  },
  run = function(a)
    local to = tonumber(a.to)
    if not to then return "Tool error: send requires numeric 'to'" end
    local me = M.mailbox()
    swarm.send(me, to, json.encode{ kind = "msg", from = me, text = a.message or "" })
    return "sent to " .. to
  end,
}

defs.publish = {
  description = "Publish a message to a topic; all current subscribers receive it.",
  input_schema = {
    type = "object",
    properties = { topic = { type = "string" }, message = { type = "string" } },
    required = { "topic", "message" },
  },
  run = function(a)
    if type(a.topic) ~= "string" then return "Tool error: publish requires 'topic'" end
    local me = M.mailbox()
    local n = swarm.publish(me, a.topic,
      json.encode{ kind = "msg", from = me, topic = a.topic, text = a.message or "" })
    return string.format("published to %d subscriber(s)", n)
  end,
}

defs.subscribe = {
  description = "Subscribe to a topic so you receive messages published to it (read via inbox).",
  input_schema = {
    type = "object",
    properties = { topic = { type = "string" } },
    required = { "topic" },
  },
  run = function(a)
    if type(a.topic) ~= "string" then return "Tool error: subscribe requires 'topic'" end
    swarm.subscribe((M.mailbox()), a.topic)
    return "subscribed to " .. a.topic
  end,
}

defs.inbox = {
  description = "Read and drain your mailbox: returns messages other agents sent or published "
    .. "to your subscribed topics.",
  input_schema = { type = "object", properties = {} },
  run = function(a)
    local self = M.mailbox()
    local msgs = {}
    for _, payload in ipairs(stash_take(self)) do msgs[#msgs + 1] = payload end
    while true do
      local payload, jid = swarm.recv(self)
      if not payload then break end
      msgs[#msgs + 1] = payload
      if jid then swarm.mark_processed(jid) end
    end
    for _, p in ipairs(msgs) do if as_result(p) then keep(self, p, true) end end
    if #msgs == 0 then return "(inbox empty)" end
    local out = {}
    for _, p in ipairs(msgs) do
      local ok, m = pcall(json.decode, p)
      if ok and type(m) == "table" then
        out[#out + 1] = string.format("from %s%s: %s", tostring(m.from or "?"),
          m.topic and (" [" .. m.topic .. "]") or "", m.text or m.kind or "")
      else
        out[#out + 1] = tostring(p)
      end
    end
    return table.concat(out, "\n")
  end,
}

defs.threads = {
  description = "List the live agents/threads in this swarm and their status.",
  input_schema = { type = "object", properties = {} },
  run = function(a)
    local rows = bog.store.thread_list(true)
    local out = {}
    for _, r in ipairs(rows) do
      out[#out + 1] = string.format("%d\t%s\t%s", r.id, r.status or "?", r.title or "")
    end
    return #out > 0 and table.concat(out, "\n") or "(no threads)"
  end,
}

-- What each of these does (spawn mediated, the messaging tools record,
-- await/inbox/threads read) is declared in tools.EFFECTS with every other
-- built-in, so smart mode and the invocation policy read one audit.
function M.register()
  for name, def in pairs(defs) do
    bog.tools.register(name, def)
  end
end

M.defs = defs
-- placers registered before a reload re-required this module
sync_placement_schema()
return M
