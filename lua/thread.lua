-- thread.lua -- an agent = a session (transcript) + journal + skills + mailbox
-- + its own tool set, run as a cooperative coroutine (an actor). This module
-- builds agent records, runs their turns, and spawns children. "All agents are
-- actors": the coordinator and every sub-agent are built the same way here.
local M = {}

-- Build an agent record (creates its persisted thread/session row). Does NOT
-- The fanout cap: how many agents may exist at once.
--
-- This is the ONLY structural difference between "single-agent mode" and swarm
-- mode. Everything is a swarm; a lone agent is a swarm whose cap is 1, so it
-- cannot spawn and never needs the bus -- but it resolves skills, filters its
-- tools and builds its prompt through exactly the same code as a swarm actor.
-- Raising the cap is what turns one into the other.
M.max_agents = 1
M.live = 0
-- Live agent records by id (distinct from M.live, the count). The watchdog reads
-- this to find stalled agents; _run removes an agent when it exits.
M.live_recs = {}

-- A spawned worker carries an output-token ceiling so a single agent cannot burn
-- the fleet's budget (≈ wall-clock on a local model). Generous -- real work is
-- well under this; a furnace is not. Tunable; nil disables. run_on enforces it.
M.default_token_budget = 200000

-- Default reasoning effort for a spawned worker. Bounds over-thinking on
-- reasoning models (the 151:1 stall) without crippling hard tasks; a coordinator
-- can route a harder child to "high" or a trivial one to "low" per spawn. nil =
-- inherit; ignored by models with no effort knob.
M.default_effort = "medium"

-- Spawned children on worker actors (docs/actors-and-bus.md Phase 4): each
-- child's turn -- its model round trips and its tools -- runs through
-- workers.coordinator on a thread of its own, and the child's scheduler
-- actor on main only waits for the result. On with BOGGART_CHILD_ACTORS=1,
-- and whenever api.agent_free_main is on (the default; a child on main would
-- be refused) unless the child's model is in-process (api.in_process).
-- child_actor_setup: Lua SOURCE each child's actor runs before its turn (as
-- workers.coordinator's setup; a hermetic test scripts the model with it).
M.child_actors = os.getenv("BOGGART_CHILD_ACTORS") == "1"
M.child_actor_setup = nil

function M.at_capacity()
  local cap = M.max_agents
  -- A local server has a fixed number of parallel slots (llama.cpp total_slots);
  -- spawning more concurrent agents than slots only queues them behind the
  -- server, so cap the fanout at the slot count. Remote endpoints report no
  -- slots, so their cap stays exactly what the user asked for.
  local slots = bog.api and bog.api.local_slots and bog.api.local_slots()
  if slots and slots > 0 and (cap < 0 or slots < cap) then cap = slots end
  return cap >= 0 and M.live >= cap
end

-- A per-agent base permission state (new_agent{ perm_base = ... }): the keys an
-- agent's own profile may set. Everything else is per-session bookkeeping.
M.PERM_BASE_KEYS = { "mode", "rules", "headless", "tool_policy", "guards" }

-- The pack versions active when an agent starts (lua/extensions/loader.lua).
-- Its skills resolve at these versions, and the pin and the provenance stay
-- on the agent's record, so a pack upgraded mid-run changes later agents only
-- and every grant names the revision that made it. nil when no pack loader
-- has been loaded. skills.pin_team adds the team skills it resolved.
local function skill_pin()
  local ext = package.loaded["extensions.loader"]
  return ext and ext.pin() or nil
end

local function deep_copy(t)
  if type(t) ~= "table" then return t end
  local r = {}
  for k, v in pairs(t) do r[k] = deep_copy(v) end
  return r
end

-- ": why" for the first unknown name a source gave a reason for (a revision that
-- is refused), else "".
local function refusal(unknown, pin)
  for _, n in ipairs(unknown) do
    local s, why = bog.skills.load(n, pin)
    if not s and type(why) == "string" then return ": " .. why end
  end
  return ""
end

-- Run a tool call under the agent's pin, so a pack tool it calls by name is
-- the version it started with (loader.with_pin, tools.lookup).
local function under_pin(rec, fn, ...)
  local ext = package.loaded["extensions.loader"]
  if rec.skill_pin and ext then return ext.with_pin(rec.skill_pin, fn, ...) end
  return fn(...)
end
M.under_pin = under_pin

-- The MCP server a tool belongs to, if it is an MCP tool.
local function mcp_server(name)
  return type(name) == "string" and name:match("^mcp__(.-)__") or nil
end

-- A pack profile's mcp list (rec.mcp_only): an MCP tool from a server not on
-- it is neither offered to the run nor run for it. Other tools are untouched.
function M.mcp_refused(rec, name)
  local only = rec and rec.mcp_only
  local server = only and mcp_server(name)
  if server and not only[server] then return server end
  return nil
end

-- Build the permission state for a perm_base. It starts from the perm
-- DEFAULTS, never from the shared global state, so an embedder's profile is
-- hermetic: a human's "auto" or "always allow" elsewhere in the process cannot
-- widen it, and nothing it does changes what other agents run under. Asks are
-- resolved by its own headless policy, which fails closed when absent.
function M.perm_base_state(base)
  local st = { mode = "smart", approve_all = false, tool_policy = {}, rules = {},
               headless = "deny" }
  for _, k in ipairs(M.PERM_BASE_KEYS) do
    if base[k] ~= nil then st[k] = deep_copy(base[k]) end
  end
  st.approve_all = false
  return st
end

-- in_workdir(dir, name, input): perm.in_workdir, where a worker actor's
-- gate can reach it too.
function M.in_workdir(dir, name, input) return require("perm").in_workdir(dir, name, input) end

-- The tool/prompt policy an agent runs under. Shared by the lone agent and every
-- swarm actor: they run the identical turn loop on the identical (async) transport
-- -- the only per-agent difference is which tools/skills it may use, which is data.
--
-- An agent with no skills gets the whole registry, which is what keeps the
-- default REPL behaving exactly as before: skills narrow, they never widen.
function M.agent_opts(rec)
  local invoke=require("invoke")
  local st={}
  local follow, approve, parent = nil, nil, rec.invocation_context
  if rec.perm_base then
    -- A profile agent: its own base state, no `follow` path (later global
    -- grants never reach it), and no interactive approver (it is unattended;
    -- its headless policy answers asks). A child-supplied profile under an
    -- inherited one is one more restriction in the chain: it narrows only.
    st = M.perm_base_state(rec.perm_base)
    st.agent_rules = rec.perms
    if rec.workdir then st.workspace = rec.workdir end
    if rec.perm_narrow then
      parent = invoke.context({ state = M.perm_base_state(rec.perm_narrow), base = true }, parent)
    end
  else
    for k,v in pairs(require("perm").state()) do st[k]=v end
    st.agent_rules=rec.perms
    if rec.workdir then st.workspace = rec.workdir end
    -- Spawned inside a thread turn that owns its mode (BMUX-194): the agent
    -- runs at the thread's mode, not the process's. The thread's context is
    -- in its chain as well, so nothing it is given can run above that.
    local owned = invoke.owned_mode(parent)
    if owned then st.mode = owned; st.approve_all = false end
    -- The session's own agent follows the live permission state (invoke.context
    -- `follow`): a grant made mid-turn applies at once. Spawned agents keep the
    -- snapshot they were created with.
    follow = rec.root and function()
      local cur={}
      for k,v in pairs(require("perm").state()) do cur[k]=v end
      cur.agent_rules=rec.perms
      return cur
    end or nil
    -- The approver's reason travels with a refusal so it reaches the tool
    -- result; a {decision, reason} answer (an approval provider's shape) is
    -- accepted as well as a bare boolean.
    approve = bog.approve and function(name,input)
      local v, why, by = bog.approve(name,input,rec.id)
      if type(v) == "table" then
        return v.decision == "approve" or v.decision == "allow", v.reason,
          v.by or { kind = "person", actor = v.actor }
      end
      return v == true, why, by
    end or nil
  end
  -- A pack profile's policy (new_agent{ pack = }) is one more state in the
  -- chain. Every state is decided and the strictest verdict wins, so it can
  -- make the run ask or refuse more and can never let it do more. Keys it
  -- does not set are the most permissive value, so they decide nothing.
  if rec.pack_policy then
    local pp = rec.pack_policy
    parent = invoke.context({ state = { mode = pp.mode or "auto", approve_all = false,
      rules = deep_copy(pp.rules) or {}, tool_policy = deep_copy(pp.tool_policy) or {},
      guards = pp.guards == true } }, parent)
  end
  -- its sandbox, for what its calls start or leave behind: an event handler or a
  -- workflow of its own runs outside its turn
  if rec.sandbox or rec.sandbox_floor then
    parent = invoke.sandbox_context(function() return require("jail").narrow(rec.sandbox, rec.sandbox_floor) end, parent, true)
  end
  local context=invoke.context({state=st, follow=follow, base=rec.perm_base ~= nil,
    -- anchored: what a program it runs reads and writes by relative path is
    -- its own tree's too, not the process's folder
    turn={ workdir = rec.workdir, anchor = rec.workdir ~= nil or nil },
    allow=rec.allow and next(rec.allow) and rec.allow or nil,
    approve=approve},
    parent)
  return {
    invocation_context=context,
    -- Telemetry lineage: the whole fan-out shares run_id so KPIs group; run_on
    -- stamps every record with these.
    run_id = rec.run_id or rec.id,
    parent_id = rec.parent_id,
    system = function() return bog.prompt.agent_system(rec) end,
    tools = function()
      -- offered() is schemas() unless a tool profile (BOGGART_TOOLS) is on.
      local list
      if not rec.allow or next(rec.allow) == nil then list = bog.tools.offered(rec.session)
      else list = bog.tools.schemas_for(rec.allow) end
      list = M.without_hidden_mcp(list, rec.workdir)
      if rec.mcp_only then
        local out = {}
        for _, t in ipairs(list or {}) do
          if not (type(t) == "table" and M.mcp_refused(rec, t.name)) then out[#out + 1] = t end
        end
        list = out
      end
      return list
    end,
    run_tool = function(name, input)
      local hidden = M.hidden_mcp_server(name, rec.workdir)
      if hidden then
        return "Tool error: [capability_error] MCP server '" .. hidden
          .. "' is switched off for this project (.boggart/project.json mcp.servers)"
      end
      local off = M.mcp_refused(rec, name)
      if off then
        return "Tool error: [capability_error] MCP server '" .. off
          .. "' is not in this run's pack profile (" .. tostring(rec.pack and rec.pack.id) .. " profile.mcp)"
      end
      if rec.workdir then input = M.in_workdir(rec.workdir, name, input) end
      return under_pin(rec, invoke.string, context, name, input)
    end,
    on_tool = bog.log_tool,
    -- Durable checkpoint: persist this agent's transcript to its thread row
    -- after each assistant message / tool result, so an interrupted turn can be
    -- resumed instead of restarted.
    checkpoint = function()
      pcall(bog.store.thread_save, rec.id,
        { messages = rec.session.messages, status = "running" })
      -- and its event-sourced log, appended past its high-water mark
      if bog.sessionlog then pcall(bog.sessionlog.sync, rec.id, rec.id, rec.session.messages) end
      rec.marked_running = true
    end,
  }
end

-- MCP servers a project switches off (BMUX-224): .boggart/project.json
-- {"mcp": {"servers": {"<name>": {"enabled": false}}}}. The connection is the
-- process's and stays up for other projects; a turn whose workspace (its
-- thread worktree, else the process's directory) is in that project is not
-- offered the server's tools and cannot run them.
local function hidden_set(workdir)
  if not (bog.mcphost and bog.mcphost.hidden_for) then return {} end
  local dir = workdir or (sys and sys.cwd and sys.cwd()) or nil
  return bog.mcphost.hidden_for(dir) or {}
end

function M.hidden_mcp_server(name, workdir)
  if type(name) ~= "string" or name:sub(1, 5) ~= "mcp__" then return nil end
  local server = name:match("^mcp__(.-)__")
  if not server then return nil end
  local set = hidden_set(workdir)
  if set[server] then return server end
  return nil
end

function M.without_hidden_mcp(list, workdir)
  local set = hidden_set(workdir)
  if next(set) == nil then return list end
  local out = {}
  for _, t in ipairs(list or {}) do
    local server = type(t) == "table" and type(t.name) == "string" and t.name:match("^mcp__(.-)__")
    if not (server and set[server]) then out[#out + 1] = t end
  end
  return out
end

-- The end of a turn of the session's OWN agent (the REPL, --headless, -p,
-- api.run_turn): record how it ended -- "done", "error", or "killed" for a
-- cancelled turn. A spawned child's run ends in _run with its own status;
-- nothing ended the root's, so the "running" its checkpoints set stayed for
-- good and store.thread_list() listed every past conversation as live. Only a
-- row this turn marked running is touched: a conversation that never reached a
-- checkpoint keeps its plain session row.
function M.session_finished(sess, outcome)
  local rec = sess and sess.agent
  if not (sess.id and rec and rec.id == sess.id and rec.marked_running) then return end
  rec.marked_running = nil
  pcall(bog.store.thread_set_status, sess.id, outcome or "done")
end

-- Build the record for the session's own agent (the lone one, or a swarm's
-- coordinator seen from the REPL). Skills resolve here exactly as they do for a
-- spawned child -- which is the whole point: skills work in single-agent mode
-- because there is only one kind of agent.
--
-- `text` is the new user turn, when there is one. With skill auto-routing on
-- (lua/skillrouter.lua, /autoskills) and no skills set on the session, the
-- turn's skills are picked from it by BM25, plus files+shell and a few meta
-- tools, so a story request carries only the writing skills.
function M.session_agent(sess, skills, text)
  if skills == nil and sess.role then return M.role_agent(sess) end
  local routed
  if skills == nil and not (sess.skills and #sess.skills > 0) and bog.skillrouter
     and bog.skillrouter.select then
    local ok, pick = pcall(bog.skillrouter.select, text, sess)
    if ok and type(pick) == "table" and #pick > 0 then routed = pick end
  end
  skills = skills or (routed and bog.skillrouter.with_base(routed)) or sess.skills or {}
  local pin = skill_pin()
  local instructions, allow, unknown, provenance = bog.skills.resolve(skills, { pin = pin })
  if #unknown > 0 then
    if not routed then
      error("unknown skill(s): " .. table.concat(unknown, ", ") .. refusal(unknown, pin)
        .. " (see the `skills` tool for what exists)", 0)
    end
    -- A routed pick named a skill that has since gone (an overlay deleted
    -- mid-session): drop the routing for this turn rather than fail it.
    sess.routed, routed = nil, nil
    skills = sess.skills or {}
    local i2, a2, _, p2 = bog.skills.resolve(skills, { pin = pin })
    instructions, allow, provenance = i2, a2, p2
  end
  if routed then
    for _, t in ipairs(bog.skillrouter.ALWAYS_TOOLS) do
      if bog.tools.registry[t] then allow[t] = true end
    end
  end
  -- The session's own agent occupies a slot: a cap of 1 means "just me", which
  -- is exactly what single-agent mode is. Counting it here is what makes
  -- at_capacity() mean the same thing for the root as for a spawned child.
  if M.live < 1 then M.live = 1 end
  local rec = {
    id = sess.id, skills = skills, allow = allow, instructions = instructions,
    skill_pin = bog.skills.pin_team(pin, provenance), skill_provenance = provenance,
    may_spawn = not M.at_capacity(), session = sess, routed = routed ~= nil, root = true,
    -- An embedder may pin the session's agent to a profile of its own (see
    -- new_agent's perm_base); it then stops following the live global state.
    perm_base = type(sess.perm_base) == "table" and deep_copy(sess.perm_base) or nil,
  }
  rec.opts = M.agent_opts(rec)
  sess.agent = rec
  M.live_recs[rec.id] = rec
  return rec
end

-- The session's own agent when the session runs as a role (BTEAM-69,
-- lua/roles.lua): the role's skills and nothing routed, and an allow set that
-- is the role's whole set, so the role bounds what is offered and, through
-- the invocation context, what can be dispatched. A role deleted since it was
-- chosen fails the turn rather than quietly widening to every tool.
function M.role_agent(sess)
  local R = require("roles")
  local role = R.get(sess.role)
  if not role then
    error("role '" .. tostring(sess.role) .. "' no longer exists (/role off, or boggart role list)", 0)
  end
  -- Checked per turn, against whoever is acting: a role moved to other teams
  -- (or a principal that left one) stops here rather than running.
  local vis, why = R.visible(role)
  if not vis then
    error("role '" .. role.name .. "' is " .. tostring(why) .. " (/role off, or boggart role list)", 0)
  end
  local skills, allow, prefix = R.resolve(role)
  local pin = skill_pin()
  local instructions, _, unknown, provenance = bog.skills.resolve(skills, { pin = pin })
  if #unknown > 0 then
    error("role '" .. role.name .. "' names unknown skill(s): " .. table.concat(unknown, ", ")
      .. refusal(unknown, pin), 0)
  end
  if prefix and prefix ~= "" then
    instructions = prefix .. (instructions ~= "" and ("\n\n" .. instructions) or "")
  end
  sess.routed = nil
  if M.live < 1 then M.live = 1 end
  local rec = {
    id = sess.id, skills = skills, allow = allow, instructions = instructions,
    skill_pin = bog.skills.pin_team(pin, provenance), skill_provenance = provenance,
    may_spawn = not M.at_capacity(), session = sess, routed = false, root = true,
    role = role.name, role_version = role.version,
    perm_base = type(sess.perm_base) == "table" and deep_copy(sess.perm_base) or nil,
  }
  rec.opts = M.agent_opts(rec)
  sess.agent = rec
  M.live_recs[rec.id] = rec
  return rec
end

-- Whether a session's role or skills hold it to fewer tools than the registry.
function M.is_narrowed(S)
  return S ~= nil and (S.role ~= nil or #(S.skills or {}) > 0)
end

-- The REPL and -p keep their own run_tool (approval prompts, the result
-- collector) and take the rest from the session's agent record. A role
-- session must still refuse what its role does not hold, and a session
-- narrowed by a role or by skills must not run at all when its record cannot
-- be built (one that is gone would otherwise fall back to every tool).
-- -> rec | nil
function M.adopt_session_agent(opts, S, text, st)
  local okrec, rec = pcall(M.session_agent, S, nil, text)
  if not okrec then
    if M.is_narrowed(S) then error(rec, 0) end
    return nil
  end
  if not (rec and rec.opts) then return rec end
  if opts.system == nil then opts.system = rec.opts.system end
  if opts.checkpoint == nil then opts.checkpoint = rec.opts.checkpoint end
  if (st and st.mode) ~= "chat" and rec.opts.tools then opts.tools = rec.opts.tools end
  if rec.skill_pin and opts.run_tool then
    local pinned = opts.run_tool
    opts.run_tool = function(name, input) return under_pin(rec, pinned, name, input) end
  end
  if rec.role and opts.run_tool then
    local inner = opts.run_tool
    opts.run_tool = function(name, input)
      if not bog.tools.allowed(rec.allow, name) then
        return "Tool error: [permission_error] '" .. tostring(name) .. "' is not in role '"
          .. rec.role .. "'"
      end
      return inner(name, input)
    end
  end
  return rec
end

-- start a coroutine. p: { agent?, skills?, model?, title?, parent_id? }
-- child_sandbox(prec, asked) -> mode | nil: the strictest of what it asks for
-- and what the agent or thread that spawns it is held to. A mode the jail does
-- not know is an error, so a typo cannot read as "no narrowing".
function M.child_sandbox(prec, asked)
  local jail = require("jail")
  if asked ~= nil and not jail.MODES[asked] then
    error(string.format("sandbox: unknown mode %q (off, workspace-write or read-only)", tostring(asked)), 0)
  end
  local floor = jail.floor()
  local inherited = jail.stricter(prec and prec.sandbox or nil, floor and floor.mode)
  local mode = jail.stricter(inherited, asked)
  if mode == "off" then return nil end
  return mode
end

function M.new_agent(p)
  p = p or {}
  local spec = p.agent and (bog.agents.load(p.agent) or {}) or {}
  local skills = p.skills or spec.skills or {}
  -- A pack's run profile (spawn{ pack = }, or an agent spec's `pack`): the
  -- model, policy and MCP servers the pack declares, from the version this
  -- agent pins, so a pack upgraded mid-run changes later agents only.
  local pack_id = p.pack or spec.pack
  if pack_id ~= nil and type(pack_id) ~= "string" then error("pack: must be a pack id", 0) end
  if pack_id or p.skill_pin then require("extensions.loader") end

  -- A misspelled skill name used to vanish here: the agent started without the
  -- tools it asked for and nothing said so. Refuse instead -- spawning an agent
  -- that quietly cannot do its job is worse than not spawning it.
  local pin = p.skill_pin or skill_pin() -- its own when it is resumed (keep_spawn)
  local pack_profile, pack_version
  if pack_id then
    pack_profile, pack_version = require("extensions.loader").profile(pack_id, pin)
    if not pack_profile then error("pack: " .. tostring(pack_version), 0) end
  end
  local instructions, allow, unknown, provenance = bog.skills.resolve(skills, { pin = pin })
  if #unknown > 0 then
    error("unknown skill(s): " .. table.concat(unknown, ", ") .. refusal(unknown, pin)
      .. " (see the `skills` tool for what exists)", 0)
  end
  pin = bog.skills.pin_team(pin, provenance)

  -- Every agent is an actor: guarantee it can communicate on the bus. This grant
  -- ADDS the comms tools; it must never narrow. An empty allow set means "the
  -- whole registry" (agent_opts), so folding comms into an empty set would leave
  -- a plain `spawn` with only send/publish/subscribe/inbox. Only skills the
  -- caller named narrow, and then comms joins whatever they granted.
  local has_comms, comms_tail = false, nil
  for _, s in ipairs(skills) do if s == "comms" then has_comms = true end end
  if not has_comms then
    local t = {}
    for _, s in ipairs(skills) do t[#t + 1] = s end
    t[#t + 1] = "comms"
    skills = t
    local comms_instr, comms_allow = bog.skills.resolve({ "comms" })
    if comms_instr ~= "" then
      instructions = (instructions ~= "" and (instructions .. "\n\n") or "") .. comms_instr
      comms_tail = comms_instr
    end
    if next(allow) ~= nil then
      for t_name in pairs(comms_allow) do allow[t_name] = true end
    end
  end
  -- p.only: a set of tool names a host holds this agent to, whatever its
  -- skills grant (a goal's reviewer only reads). An empty allow set means the
  -- whole registry, so a set with nothing left in it is refused.
  if p.only then
    local kept = {}
    for t_name in pairs(p.only) do
      if next(allow) == nil or bog.tools.allowed(allow, t_name) then kept[t_name] = true end
    end
    if next(kept) == nil then error("only: none of these tools is granted", 0) end
    allow = kept
  end
  -- WHICH MODEL THIS AGENT USES.
  --
  -- The precedence, which is the whole contract and is worth stating once:
  --
  --   1. this spawn call            spawn{ model = ... }
  --   2. the pack profile's model   spawn{ pack = ... }: what the pack runs on
  --   3. the agent spec's model     an explicit choice by whoever wrote it
  --   4. the agent spec's ROLE      "critic", resolved through the user's binding
  --   5. whatever the parent is on
  --
  -- 3 is the one that makes agent definitions portable. A spec that says
  -- `role = "critic"` states its INTENT; the user's catalog says what a critic
  -- is on this machine. The same definition then works for someone with five
  -- providers and someone running one local model, which is the property that
  -- makes a shared spec worth having. An unbound role falls through to
  -- the user's `default`, or to 5, rather than failing (route.resolve_chain).
  --
  -- A fork (spawn{ fork = true }) puts the parent's own route at 4: it is on
  -- whatever its parent is on, which is not necessarily the root session.
  local fork_parent = p.fork and M.fork_parent(p.parent_id)
  if p.fork and not fork_parent then
    error("fork: agent " .. tostring(p.parent_id) .. " has no live conversation to fork", 0)
  end
  local fork_err = fork_parent and require("fork").check(fork_parent, p)
  if fork_err then error("fork: " .. fork_err, 0) end
  local spec_model = p.model or (pack_profile and pack_profile.model) or spec.model
    or (spec.role and ("role:" .. spec.role))
    or (fork_parent and (fork_parent.session.route or fork_parent.session.model))
    or bog.session.route or bog.session.model
  local route = require("route").resolve(spec_model)
  local model = route.model
  -- Resume: adopt an existing saved session row (its id + transcript) rather than
  -- forking a fresh one, so the conversation continues in place -- what
  -- `boggart --tui --resume [id]` wants. Falls through to a fresh row if the id
  -- is missing/unknown.
  local id, resumed_messages
  if p.resume_id then
    local s = bog.store.sess_load(p.resume_id)
    if s then
      id, resumed_messages = s.id, s.messages or {}
      -- keep_model: the caller named the model this row goes on with (a
      -- child's spawn may name a preset, of which the row holds only the
      -- model id; a person may resume with --model). A route to the model the
      -- row names is kept as well: it knows the endpoint, the id alone may not.
      if s.model and s.model ~= model and not (p.keep_model and p.model) then
        model = s.model
        route = require("route").resolve(s.model)
      end
      pcall(bog.store.thread_save, id, { status = "running" })
    end
  end
  if not id then
    -- The parent row is the spawning agent's session. A spawn from a turn
    -- that is not an agent actor (a serve turn runs as "serve:turn:<job>")
    -- has the active session as its parent: there is no row named after the
    -- actor, and asking for one failed every spawn from a serve turn.
    local db_parent = p.parent_id
    if math.type(db_parent) ~= "integer" then
      local S = (bog.active_session and bog.active_session()) or bog.session
      db_parent = S and math.tointeger(S.id) or nil
    end
    id = bog.store.thread_create{
      parent_id = db_parent, title = p.title or p.agent or "agent",
      model = model, status = "running",
      spec = { agent = p.agent, skills = skills },
    }
  end

  -- What this agent inherits from the one that spawned it (api.inherit_limits
  -- says why each part is or is not inherited). The parent is the spawning
  -- agent's session when it is live, else the root session.
  local prec = p.parent_id and M.live_recs[p.parent_id]
  local parent = (prec and prec.session) or bog.session
  local inherited = bog.api.inherit_limits(parent, model,
    { max_tokens = p.max_tokens, context_limit = p.context_limit })
  -- The base permission state. A child of a profile agent inherits the
  -- parent's profile; a profile supplied for that child as well may only
  -- narrow it, so it becomes an extra restriction rather than a replacement.
  local perm_base, perm_narrow
  if type(p.perm_base) == "table" and p.perm_base.mode ~= nil then
    local P = require("perm")
    if not P.valid_mode(p.perm_base.mode) then error(P.bad_mode("perm_base.mode", p.perm_base.mode), 0) end
  end
  if prec and prec.perm_base then
    perm_base = deep_copy(prec.perm_base)
    if prec.perm_narrow then perm_narrow = deep_copy(prec.perm_narrow) end
    if type(p.perm_base) == "table" then
      if perm_narrow then
        error("perm_base: this agent's profile is already narrowed; spawn without perm_base", 0)
      end
      perm_narrow = deep_copy(p.perm_base)
    end
  elseif type(p.perm_base) == "table" then
    perm_base = deep_copy(p.perm_base)
  end

  local rec = {
    invocation_context = require("invoke").current(),
    id = id, parent_id = p.parent_id, spec_name = p.agent, skills = skills,
    allow = allow, instructions = instructions, sys_override = spec.system,
    skill_pin = pin, skill_provenance = provenance,
    -- The pack whose profile this agent runs under, at the version its pin
    -- holds: its policy narrows the agent (agent_opts) and its mcp list is
    -- the only MCP servers it may use.
    pack = pack_id and { id = pack_id, version = pack_version } or nil,
    pack_policy = pack_profile and pack_profile.policy or nil,
    mcp_only = pack_profile and pack_profile.mcp and (function()
      local set = {}
      for _, n in ipairs(pack_profile.mcp) do set[n] = true end
      return set
    end)() or nil,
    -- The skills this child was spawned to carry out as a unit (spawn{skills=}):
    -- _run runs their before/verify/finally around its turn. An agent spec's
    -- skills and a routed delegate's are an ambient grant and are not here.
    -- comms_tail is the comms prose new_agent appended, kept so instructions
    -- re-rendered from a before's facts still end with it.
    unit_skills = (type(p.unit_skills) == "table" and #p.unit_skills > 0) and p.unit_skills or nil,
    comms_tail = comms_tail,
    -- Telemetry: a child's run_id is its parent's (the coordinator) so a 1-level
    -- fan-out's records all group under one run. Exit contract: what this agent
    -- must produce (deliverables) and how it is checked (verify).
    run_id = p.run_id or p.parent_id or id,
    deliverables = p.deliverables, verify = p.verify,
    -- The tracker task this child is closing: with a declared manifest in
    -- its checkout, its tests run in gate mode, not quick (testrun.contract).
    task_key = (type(p.task_key) == "string" and p.task_key ~= "") and p.task_key or nil,
    -- The shape this agent must answer in, if the coordinator asked for one.
    -- Checked by the exit contract, so a prose answer is a retryable failure
    -- rather than something the parent has to notice.
    schema = p.schema,
    -- A permission profile for this child alone (perm.lua rule tables). May
    -- only narrow what the run permits; see agent_opts.run_tool.
    perms = p.perms,
    -- The OS jail mode for this agent's commands (lua/jail.lua): the stricter
    -- of what it asked for and what its parent runs under, so a child of a
    -- read-only agent that asks for "off" is still read-only.
    sandbox = M.child_sandbox(prec, p.sandbox),
    -- all that the work spawning it was held to then, the network included
    sandbox_floor = require("jail").floor(),
    -- A base permission state for this agent alone, in place of the shared
    -- global one (see agent_opts / perm_base_state). Set by the host that
    -- creates the agent, never by the model: the spawn tool does not pass it.
    perm_base = perm_base, perm_narrow = perm_narrow,
    -- A child with a worktree of its own (spawn{worktree = true}, BMUX-148):
    -- its file tools, bash and permission workspace are this directory.
    workdir = p.workdir,
    -- that directory is its parent's, so what changes there is not all its own
    workdir_shared = p.workdir_shared,
    -- where this agent's result goes: its parent's mailbox, when the parent's
    -- actor id is not one (a serve turn, tools_swarm.mailbox). false: nobody
    -- reads it as mail (lua/goaltasks.lua reads the child's row instead)
    mailbox = p.mailbox,
    -- a foreign coding agent's CLI runs this child instead of the turn loop
    -- (spawn{backend = "claude"|"codex"}, lua/foreignagent.lua)
    foreign = type(p.foreign) == "table" and p.foreign or nil,
    session = { id = id, model = model, route = route,
                messages = resumed_messages or {},
                context_limit = inherited.context_limit,
                max_tokens = inherited.max_tokens,
                max_rounds = inherited.max_rounds,
                memory = inherited.memory,
                -- a per-child budget when the coordinator set one; the turn
                -- loop in api.lua already enforces token_budget and reports
                -- stop="token_budget", which the exit contract treats as failure
                token_budget = tonumber(p.budget) or M.default_token_budget,
                -- a string is the level saved in the preset it is routed to
                effort = p.effort or inherited.effort
                  or (type(route.effort) == "string" and route.effort) or M.default_effort },
  }
  -- A unit child is one run of the task shape its skills name; its model
  -- calls are counted against that shape (lua/costledger.lua).
  if rec.unit_skills then
    rec.task_shape = require("costledger").shape_of(rec.unit_skills)
    rec.session.task_shape = rec.task_shape
  end
  if fork_parent then
    require("fork").adopt(rec, fork_parent, p, M.default_token_budget)
  else
    rec.may_spawn = not M.at_capacity()
    -- live tool selection (lua/toolsearch.lua): a spawned child is offered its
    -- parent's tools, like a fork, rather than selecting for its own task
    require("toolsearch").inherit(rec.session, parent)
  end
  M.apply_limits(rec, parent, p, route)
  rec.opts = M.agent_opts(rec)
  M.live = M.live + 1
  M.live_recs[rec.id] = rec
  return rec
end

-- A child's wall clock and money (BSWARM-46/47, lua/limits.lua). Its deadline
-- is its own deadline_s cut to what its parent has left, so a coordinator's
-- limit bounds everything under it. Its spend joins the parent's ledger, so a
-- budget anywhere up the chain counts every descendant. A budget against a
-- model the pricing table does not know is refused unless the caller says
-- budget_usd_unpriced = "allow": a ceiling measured at a guessed rate is not
-- one anybody should rely on.
function M.apply_limits(rec, parent, p, route)
  local L = require("limits")
  local s = rec.session
  s.deadline_at = L.deadline_for(p.deadline_s, parent)
  -- a foreign agent's own CLI holds its dollar budget (--max-budget-usd)
  local usd = (not p.foreign) and tonumber(p.budget_usd) or nil
  if usd then
    if not (usd > 0) then error("budget_usd must be a positive number of dollars", 0) end
    local model = (route and route.model) or s.model
    local _, _, known = bog.api.price_known(model, route)
    if not known and p.budget_usd_unpriced ~= "allow" then
      error("budget_usd: model '" .. tostring(model) .. "' has no price in the pricing "
        .. "table, so its spend cannot be measured. Use a priced model, or pass "
        .. "budget_usd_unpriced = \"allow\" to estimate it at the default rate.", 0)
    end
    s.budget_usd = usd
  end
  L.adopt(s, parent, rec.id, p.name or p.agent or p.title)
  if usd then L.node(s).budget = usd end
end

-- Is a declared deliverable actually present? A path must exist as a non-empty
-- file. (Globs are future work; Phase 1 takes exact paths.)
local function deliverable_present(pat, dir)
  -- a relative path is the agent's own directory's (its worktree)
  if type(pat) == "string" and type(dir) == "string" and dir ~= "" and pat:sub(1, 1) ~= "/" then
    pat = dir .. "/" .. pat:gsub("^%./", "")
  end
  if sys.stat(pat) ~= "file" then return false end
  local st = sys.stat -- (stat only says "file"; emptiness check is best-effort)
  local f = io and io.open and io.open(pat, "r")
  if f then local first = f:read(1); f:close(); return first ~= nil end
  return true
end

-- Enforce the spawn's EXIT CONTRACT: did the agent DELIVER (its declared
-- artifacts exist) and does it VERIFY (a trusted checker passes)? An agent that
-- ran clean but produced nothing, or whose output fails the checker, is a
-- FAILURE -- not a silent "done". Returns delivered, verified, reason.
--   * A budget/round stop is always a failure.
--   * Verify runs TRUSTED (direct bog.tools.run, not the model or the allow-set)
--     and is judged by its exit code or verdict (verify_cmd.judge): a leading
--     [exit=N], a leading Tool error, a VERDICT line, or a structured
--     { ok, reason } -- never by a "FAIL" substring in the log.
-- ---- structured returns ----------------------------------------------------
--
-- A sub-agent that answers in prose is a sub-agent whose coordinator has to
-- re-read English to decide anything, which is why fan-out so often stops at a
-- demo. `schema` on spawn makes the child answer with a JSON object instead, so
-- the parent can branch on a value. The check is part of the EXIT CONTRACT, not
-- a parse-and-hope: an unparseable or incomplete answer fails, and the existing
-- bounded retry feeds the failure back and asks again -- which is exactly the
-- behaviour that makes a schema worth declaring.
--
-- Deliberately last-object-wins rather than whole-text-must-be-JSON: models
-- narrate before they answer, and demanding otherwise fails honest work.
local function extract_json(text)
  text = tostring(text or "")
  local best, i, n = nil, 1, #text
  while i <= n do
    if text:sub(i, i) == "{" then
      -- Walk forward tracking brace depth, skipping string literals (and their
      -- escapes) so a `}` inside a value cannot end the object early. That is
      -- the whole reason this is a scanner and not a pattern.
      local depth, j, in_str, esc = 0, i, false, false
      while j <= n do
        local c = text:sub(j, j)
        if in_str then
          if esc then esc = false
          elseif c == "\\" then esc = true
          elseif c == '"' then in_str = false end
        elseif c == '"' then in_str = true
        elseif c == "{" then depth = depth + 1
        elseif c == "}" then
          depth = depth - 1
          if depth == 0 then break end
        end
        j = j + 1
      end
      if depth == 0 and j <= n then
        local okj, val = pcall(bog.json.decode, text:sub(i, j))
        if okj and type(val) == "table" then best = val end
        i = j        -- continue after this object; a later one wins
      end
    end
    i = i + 1
  end
  return best
end

-- The required keys of a JSON Schema-ish table, checked shallowly: enough to
-- catch "it answered, but not the thing that was asked for", without pretending
-- to be a validator.
local function schema_miss(schema, value)
  if type(schema) ~= "table" then return nil end
  if type(value) ~= "table" then return "no JSON object in the answer" end
  local missing = {}
  for _, key in ipairs(schema.required or {}) do
    if value[key] == nil then missing[#missing + 1] = key end
  end
  if #missing > 0 then
    return "missing required field(s): " .. table.concat(missing, ", ")
  end
  return nil
end
M.extract_json, M.schema_miss = extract_json, schema_miss

-- A verify that is a command: { cmd = "ctest ...", cwd =, timeout_sec = }. It is
-- the spawning agent's command, so it is admitted as a bash call that agent
-- makes -- under the permissions it had when it spawned, with its approver --
-- and runs where the child worked unless cwd says otherwise. "auto" is the
-- test command the project's files imply. -> verified, why
local function check_command(rec, v)
  local vcmd = require("verify_cmd")
  local cmd = v.cmd
  if cmd == "auto" then
    local base = bog.tools.bash_dir() or sys.cwd()
    local dir = base
    if type(v.cwd) == "string" and v.cwd ~= "" then
      dir = v.cwd:sub(1, 1) == "/" and v.cwd or (base .. "/" .. v.cwd)
    end
    cmd = vcmd.detect_test(dir)
    if not cmd then return false, "unverified: no test command detected in " .. dir end
  end
  local out, err = require("invoke").call(rec.invocation_context, "bash",
    { command = cmd, cwd = v.cwd, timeout_sec = tonumber(v.timeout_sec) or vcmd.TIMEOUT },
    { registry = bog.tools })
  if err then
    local what = err.code == "permission_error" and "verify denied: " or "verify failed: "
    return false, what .. tostring(err.message)
  end
  local passed, why = vcmd.judge(tostring(out or ""))
  if not passed then return false, "verify failed: " .. (why or tostring(out):sub(1, 200)) end
  return true, nil
end

-- stop_failure(stop) -> why | nil: a turn that ended for this reason did not
-- finish its work. The coordinator's own turn is judged by it too (swarmmode).
function M.stop_failure(stop)
  if stop == "max_rounds" or stop == "token_budget" or stop == "budget_usd" then
    return "stopped by budget: " .. stop
  end
  if stop == "timeout" or stop == "deadline" then return "stopped at its deadline: " .. stop end
  if stop == "error" then return "the agent reported an error" end
end

local function check_exit_contract(rec, stop)
  local stopped = M.stop_failure(stop)
  if stopped then return false, false, stopped end
  if rec.schema then
    local value = extract_json(rec.answer_text or "")
    local miss = schema_miss(rec.schema, value)
    if miss then return false, false, "structured answer: " .. miss end
    rec.result = value
  end
  if rec.deliverables then
    for _, pat in ipairs(rec.deliverables) do
      if not deliverable_present(pat, rec.workdir or (rec.foreign and rec.foreign.cwd)) then
        return false, nil, "missing deliverable: " .. tostring(pat)
      end
    end
  end
  -- The project's declared tests, through the runner (testrun.contract): a
  -- child is not done while they fail, whatever it says. The run's id and
  -- the verdict's digest go on the record, so the completion can be checked
  -- against the run that allowed it.
  local tc = require("testrun.contract")
  local tw = tc.want(rec)
  local tool_verify = rec.verify
  if tw then
    local r = tc.check(rec, tw)
    rec.testrun = { status = r.status, kind = r.kind, profile = r.profile, mode = r.mode,
                    run_id = r.run_id, digest = r.digest, failing = r.failing }
    if not r.ok then return true, false, r.reason end
    -- a verify that only asked for the runner has had its answer
    if tc.asked(rec.verify) and not (type(rec.verify) == "table" and (rec.verify.tool or rec.verify.cmd)) then tool_verify = nil end
    if not tool_verify then return true, true, nil end
  end
  if type(tool_verify) == "table" and tool_verify.cmd ~= nil then
    local passed, why = check_command(rec, tool_verify)
    return true, passed, why
  end
  if tool_verify then
    local vtool = (type(rec.verify) == "table" and rec.verify.tool) or rec.verify
    local vargs = (type(rec.verify) == "table" and rec.verify.args) or {}
    if not next(vargs) and rec.deliverables and rec.deliverables[1] then
      vargs = { path = rec.deliverables[1] }
    end
    -- The raw value, not the legacy string: a checker may answer with a
    -- structured verdict ({ ok = false, reason = ... }), which a string
    -- rendering would turn into "table: 0x..". Pass/fail is the checker's own
    -- exit code or verdict (verify_cmd.judge), never a word in its log --
    -- ctest's "0 tests failed" is a pass.
    local value, err = require("invoke").call(nil, vtool, vargs, { registry = bog.tools })
    local out = value
    if err then
      out = (err.message or ""):find("^Tool error:") and err.message
        or ("Tool error: [" .. tostring(err.code) .. "] " .. tostring(err.message))
    elseif type(out) ~= "table" then
      out = tostring(out or "")
    end
    local passed, why = require("verify_cmd").judge(out)
    if not passed then
      return true, false, "verify failed: " .. (why or tostring(out):sub(1, 200))
    end
    return true, true, nil
  end
  -- Nothing checked the answer itself. The exit.finished ladder site (off
  -- unless enabled) may still fail it when it is sure the answer does not do
  -- the task; a code answer ("before") had no turn to judge or retry.
  if stop ~= "before" and rec.exit_task then
    local sites = (bog and bog.ladder_sites) or require("ladder_sites")
    local v, meta = sites.exit_check(rec.exit_task, rec.answer_text or "")
    if v == "unfinished" then
      return true, false, "the answer does not finish the task (exit.finished, "
        .. tostring(type(meta) == "table" and meta.tier or "ladder") .. ")"
    end
  end
  return true, nil, nil
end

M.check_exit_contract = check_exit_contract

-- ---- a child's turn on a worker actor -------------------------------------

-- Plain data only: a permission state can hold functions (a follow hook) and
-- nothing Lua crosses a thread.
local function plain(v, depth)
  depth = depth or 0
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then return v end
  if t ~= "table" or depth > 8 then return nil end
  local out = {}
  for k, x in pairs(v) do
    if type(k) == "string" or math.type(k) == "integer" then out[k] = plain(x, depth + 1) end
  end
  return out
end

-- Live actor handles by child id, so a scheduler kill or pause of the child
-- reaches the thread actually running its turn.
local actor_turns = {}
local kill_hooked = false
M.actor_turns = actor_turns

-- Whether this child's turn runs on an actor. Its whole permission chain
-- crosses as plain states (invoke.portable): policy scopes as their plain
-- scopes, an interactive approver as asks sent back here as messages
-- (actor_turn's approve). A child whose chain holds something that cannot
-- (live authority, a follow hook, a quota ledger or usage estimator, a
-- code-mode floor: invoke.main_gated) runs on an actor too, but main-gated:
-- its model loop is on the actor and every tool call comes back here, to be
-- admitted and run under the child's own context, since dropping a link
-- would let it do more.
function M.on_actor(rec)
  if rec.foreign then return false end
  local want = rec.on_actor
  if want == nil then
    -- agent_free_main moves every child that has a real model to an actor; one
    -- whose model is code here (a scripted transport, an http stub, a stubbed
    -- run_on: api.in_process) stays, as its top-level turn would
    local api = bog.api
    want = M.child_actors or (api and api.agent_free_main
      and not (api.in_process and api.in_process(rec.opts))) or false
  end
  if not (want and rec.opts) then return false end
  local invoke = require("invoke")
  local ctx = rec.opts.invocation_context
  return invoke.portable(ctx, { approver = true }) ~= nil or invoke.main_gated(ctx)
end

-- One run of the child's turn on a worker actor, in the shape attempts()
-- reads from pcall(run_on): ran, msg, stop. Text streams back as it comes;
-- steers queued on the child's session (supervisor.steer, an exit-contract
-- nudge) are forwarded to the actor while it runs.
local function actor_turn(rec, task, sink)
  local workers = require("workers")
  if not kill_hooked and bog.sched and bog.sched.on_kill then
    kill_hooked = true
    bog.sched.on_kill(function(id)
      local c = actor_turns[id]
      if c then actor_turns[id] = nil; c:kill() end
    end)
    -- Pausing the child's scheduler actor alone would only stop its parked
    -- wait; the turn itself would run on. The worker parks at its next
    -- safepoint instead, and resumes with the scheduler actor.
    if bog.sched.on_pause then
      bog.sched.on_pause(function(id, on)
        local c = actor_turns[id]
        if c and not c.closed then if on then c:pause() else c:resume() end end
      end)
    end
  end
  local o = rec.opts or {}
  -- The child is offered what it would be offered on main: the list is made
  -- here, for every request. The worker runs the tools it can (runs_here);
  -- the rest are stubs there that call back here, where the child's own
  -- scheduler actor runs them (inline, below) through the child's own
  -- run_tool: a spawn from the child parents the grandchild under the child's
  -- id, await receives on its mailbox, and a pack tool is the revision the
  -- child started on (under_pin), as on main. Without a scheduler actor to run
  -- them on, the swarm tools are left out.
  local yieldable = coroutine.isyieldable()
  local swarm_tools = not yieldable and require("tools_swarm").defs or {}
  local function offered()
    local out = {}
    for _, t in ipairs(o.tools and o.tools() or {}) do
      if type(t) == "table" and type(t.name) == "string" and not swarm_tools[t.name] then
        out[#out + 1] = workers.plain(t)
      end
    end
    return out
  end
  local invoke = require("invoke")
  local chain = invoke.portable(o.invocation_context, { approver = true })
  -- No plain form (invoke.main_gated): every tool is a main tool, admitted
  -- and run by the child's own run_tool under its full context here, so the
  -- ledger reserves and settles, the follow hook re-reads, the code-mode
  -- floor refuses, exactly as on main. Only the model loop is on the actor.
  local gate_main = chain == nil
  local offer, here, main, allow = offered(), {}, {}, {}
  -- every tool, not only those offered: tool_search finds the others
  for _, n in ipairs(bog.tools.names()) do
    if not gate_main and workers.runs_here(n) then here[#here + 1] = n else main[#main + 1] = n end
  end
  -- an agent held to a set of tools is held to it there too
  if yieldable then for n in pairs(rec.allow or {}) do allow[#allow + 1] = n end
  else for _, t in ipairs(offer) do allow[#allow + 1] = t.name end end
  local s = rec.session
  local inbox = s.inbox or {}
  s.inbox = {}
  -- images its task or a steer names were put here: claimed here, granted there
  local I = require("images")
  local imgs = I.claim(task, s)
  for _, t in ipairs(inbox) do
    for _, sha in ipairs(I.claim(t, s)) do imgs[#imgs + 1] = sha end
  end
  local events, wrote = require("events"), {}
  rec.actor_runs = (rec.actor_runs or 0) + 1
  local c = workers.coordinator(task, {
    id = "agent-" .. tostring(rec.id) .. "/actor-" .. rec.actor_runs,
    label = "agent " .. tostring(rec.id),
    messages = s.messages, setup = M.child_actor_setup,
    -- a route spec or model name; only a string crosses (run_on resolves it)
    model = (type(s.route) == "string" and s.route) or (type(s.model) == "string" and s.model) or nil,
    system = o.system and o.system() or nil, offer = offer,
    offer_fn = function(what)
      if what == "system" then return o.system and o.system() or nil end
      return offered()
    end,
    allow = (allow[1] or not yieldable) and allow or nil, here = here, main_tools = main, main_any = true,
    thread_row = false, images = imgs, image_session = s,
    agent = { id = rec.id, run_id = o.run_id, parent_id = o.parent_id, skill_pin = plain(rec.skill_pin),
      workdir = rec.workdir },
    -- a worktree child's paths and bash land in its worktree on the actor too
    workdir = rec.workdir,
    -- the child's main-side run_tool: its pack pin and MCP project filters
    inline = yieldable, main_run = o.run_tool,
    perm_chain = plain(chain), main_gate = gate_main,
    -- an ask on the actor comes back here: the child's own approver answers
    -- it, from this scheduler actor (serve_pending), so it can park on the
    -- approval bar exactly as it would on main
    approve = (not gate_main) and invoke.approver(o.invocation_context) or nil,
    inbox = inbox, on_unread = workers.unread_to(s),
    session = workers.session_fields(s),
    run_id = o.run_id, parent_id = o.parent_id,
    -- the child's tool marker (a log line, a job's progress event), with the
    -- call's input, as run_on calls it on main
    tool_input = o.on_tool ~= nil or nil,
    -- a meter or a cap on this thread sees the child's model calls as its
    -- own: asked and counted under the child's session, as on main
    -- report_refused: so are its refused calls, for a caller that reports them
    -- and so is each call it makes there and each file it changes, for who
    -- watches those here (a goal's record of effects, a list of changed files)
    relay = { "model:usage", "tool:before", "tool:result", "tool:redacted", "file:write", "file:edit",
      "file:delete", events.any("tool:output") and "tool:output" or nil,
      o.report_refused and "tool:refused" or nil }, gate_session = s.id,
    on_log = function(t) bog.log(t, rec.id) end,
    -- The transcript is stored as the turn goes, as run_on stores it on main:
    -- a call's intent is on its row before the call runs, so a process that
    -- dies in this turn leaves what an agent needs to go on (swarmresume).
    -- With no scheduler actor to wait on, it is stored as the news arrives.
    live_transcript = true, checkpoint_fn = yieldable and o.checkpoint or nil,
    on_event = function(ev)
      if ev.kind == "text" and ev.text then sink(ev.text)
      elseif ev.kind == "transcript" and type(ev.tail) == "table" and math.type(ev.from) == "integer" then
        s.messages = workers.lay_tail(s.messages or {}, ev.from, ev.tail)
        workers.take_state(s, ev.state)
        if ev.save and o.checkpoint then o.checkpoint() end
      elseif ev.kind == "event" and type(ev.name) == "string" then
        local data = type(ev.data) == "table" and ev.data or {}
        if ev.name:sub(1, 5) == "file:" then
          if ev.name ~= "file:delete" then wrote[#wrote + 1] = data.path end
        elseif s.id ~= nil then data.session = s.id end
        events.emit(ev.name, data)
      elseif ev.kind == "tool" and o.on_tool and type(ev.name) == "string" then
        local okh, herr = pcall(o.on_tool, ev.name, type(ev.input) == "table" and ev.input or {})
        if not okh then io.stderr:write("boggart: agent tool hook failed: ", tostring(herr), "\n") end
      end
    end,
  })
  actor_turns[rec.id] = c
  local function settled()
    -- steers that landed on main while the actor runs ride its next request
    while s.inbox and #s.inbox > 0 do c:steer(table.remove(s.inbox, 1)) end
    -- the files it wrote, for the check of the skill it carries out
    while wrote[1] do require("skills").record_saved(table.remove(wrote, 1), nil, true) end
    return c.finished
  end
  if yieldable then
    -- On the child's scheduler actor: park as io. The scheduler resumes io
    -- actors every sweep and otherwise sleeps in the loop, which the actor's
    -- out-ring async wakes when an event arrives. A swarm or MCP call from
    -- the actor runs here, in this coroutine, as the child.
    while not settled() do
      if not c:serve_pending() then coroutine.yield("io", nil) end
    end
  else
    workers.wait_until(settled, nil, true)
  end
  actor_turns[rec.id] = nil
  c:close()
  workers.take_state(s, c.state)
  if c.err then return false, c.err end
  if type(c.messages) == "table" then s.messages = workers.lay_tail(s.messages or {}, 1, c.messages) end
  if o.checkpoint then pcall(o.checkpoint) end
  return true, nil, c.stop
end
M.actor_turn = actor_turn

-- The child's turn with its exit contract: up to max_attempts runs, each
-- failure fed back for the next. -> ok, text, why, stop, delivered, verified
local LIMITS = setmetatable({ timeout = true }, { __index = require("limits").CUT })
local function attempts(rec, task)
  local max_attempts = rec.max_attempts or 2
  local text, ok, delivered, verified, why, stop = "", false, true, nil, nil, nil
  -- what a retry resumes without restating: kept for the "did it finish" check
  if type(task) == "string" and rec.exit_task == nil then rec.exit_task = task end
  for attempt = 1, max_attempts do
    local buf = {}
    local ran, _msg, _stop
    ::go_on::
    if rec.answered then
      -- cut off after its last reply and before anyone judged it: judged now
      ran, buf[1], rec.answered = true, rec.answered, nil
    elseif rec.foreign then
      ran, _msg, _stop = pcall(require("foreignagent").run, rec, task)
      if ran then buf[1] = _msg end
    elseif M.on_actor(rec) then
      local okp, r1, r2, r3 = pcall(actor_turn, rec, task, function(t)
        buf[#buf + 1] = t
        if rec.on_text then pcall(rec.on_text, t) end
      end)
      if okp then ran, _msg, _stop = r1, r2, r3 else ran, _msg = false, r1 end
    else
      -- Kept on main by the choice above (child_actors), so run_on must not
      -- cross it to an actor on its own (api.actor_turns is for top-level turns).
      ran, _msg, _stop = pcall(bog.api.run_on, rec.session, task,
        function(s)
          buf[#buf + 1] = s
          if rec.on_text then pcall(rec.on_text, s) end -- a remote caller's progress stream
        end, setmetatable({ on_main = true }, { __index = rec.opts }))
    end
    stop = _stop
    -- guidance that came after the turn's last request: the agent goes on with
    -- it, in the same attempt, rather than finish having never seen it
    if ran and not rec.foreign and not LIMITS[stop] and rec.session.inbox and #rec.session.inbox > 0 then
      if buf[1] then buf[#buf + 1] = "\n\n" end
      task = nil
      goto go_on
    end
    text = table.concat(buf)
    if not ran then
      text = "agent error: " .. tostring(_msg); ok = false; why = text
      break -- a crash is not retried
    end
    rec.answer_text = text
    delivered, verified, why = check_exit_contract(rec, stop)
    ok = delivered and (verified ~= false)
    if ok or attempt >= max_attempts then break end
    -- a foreign agent killed at its budget or deadline is not run again
    if rec.foreign and (stop == "token_budget" or stop == "timeout") then break end
    -- nor is any agent out of time or money: a retry would stop at once
    if stop == "deadline" or stop == "budget_usd" then break end
    -- Bounded retry: feed the failure back and resume the same session.
    bog.log(string.format("agent %d failed exit contract (%s); retry %d/%d",
      rec.id, why or "?", attempt + 1, max_attempts))
    rec.session.inbox = rec.session.inbox or {}
    rec.session.inbox[#rec.session.inbox + 1] =
      "Your attempt did not satisfy the task: " .. (why or "unknown")
      .. ". Fix it now and produce the required result."
    task = nil -- resume (no new user turn); the inbox nudge rides the next request
  end
  return ok, text, why, stop, delivered, verified
end

-- A unit child's facts, rendered: the skills' function instructions re-run
-- with the ctx their befores filled, so the first turn starts holding what
-- the code already gathered instead of the prose that says how to gather it.
local function rerender(rec, ctx)
  local instr, _, unknown = bog.skills.resolve(rec.unit_skills, { ctx = ctx, pin = rec.skill_pin })
  -- it had them when it started: go on without one, or on another version, never
  if #unknown > 0 then
    error("skill " .. table.concat(unknown, ", ") .. " cannot be read again" .. refusal(unknown, rec.skill_pin), 0)
  end
  if rec.comms_tail then
    instr = (instr ~= "" and (instr .. "\n\n") or "") .. rec.comms_tail
  end
  rec.instructions = instr
end

-- A child spawned to carry out skills runs as a unit invocation of them
-- (docs/callables.md): every before runs first, in the order named, and may
-- answer for the child with { done } -- no model call at all -- or set facts
-- its turn starts with; then the turn and its exit contract; then each skill's
-- verify FUNCTION, whose failure fails the child; then every finally, always.
-- -> ok, text, why, stop, delivered, verified
local function unit_attempts(rec, task)
  local turn
  local node, any = bog.skills.unit(rec.unit_skills, function(_, ctx)
    local facts = false
    for k in pairs(ctx) do
      if k ~= "__ctx" and k ~= "args" and k ~= "node" and k ~= "__unit_key"
         and k ~= "saved_paths" then facts = true; break end
    end
    if facts then rerender(rec, ctx) end
    turn = table.pack(attempts(rec, task))
    if not turn[1] then error(turn[3] or "the agent failed", 0) end
    return turn[2]
  end, { resumed = task == nil, pin = rec.skill_pin })
  -- Code compiled for this shape and promoted (lua/costledger.lua) answers
  -- ahead of the model as a prefer before: an answer it declines, raises on
  -- or that fails a skill's verify still reaches the model.
  local shape, eq = rec.task_shape, require("equivalence").shared()
  if shape and task ~= nil and eq:promoted_code(shape) then
    node:attach({ name = "compiled", prefer = true, before = function(ctx)
      local code = eq:promoted_code(shape)
      local v = code and code({ task = ctx.args and ctx.args.task })
      if v ~= nil then return { done = v } end
    end })
    any = true
  end
  if not any then return attempts(rec, task) end
  local args = { task = task, dir = rec.workdir, deliverables = rec.deliverables,
    path = rec.deliverables and rec.deliverables[1] or nil }
  local out = node:result(args)
  if not turn then
    -- a before answered (or raised) before the child's turn began
    if out.status ~= "success" then return false, "", tostring(out.error), "before", false, false end
    local v = out.value
    if type(v) ~= "string" then
      local okj, enc = pcall(bog.json.encode, v)
      v = okj and enc or tostring(v)
    end
    -- the answer still meets the spawn's own contract (schema, deliverables,
    -- checker); there is no turn to retry, so a miss fails the child
    rec.answer_text = v
    local delivered, verified, why = check_exit_contract(rec, "before")
    if out.verification and out.verification.ok and verified == nil then verified = true end
    return delivered and verified ~= false, v, why, "before", delivered, verified
  end
  local _, text, why, stop, delivered, verified = table.unpack(turn, 1, turn.n)
  if out.status == "success" then
    -- a finally may rewrite the result, as it may on any unit invocation
    if type(out.value) == "string" then text = out.value end
    return true, text, nil, stop, delivered,
      (out.verification and out.verification.ok) or verified
  end
  if out.verification and out.verification.ok == false then
    return false, text, tostring(out.error), stop, delivered, false
  end
  return false, text, why or tostring(out.error), stop, delivered, verified
end

-- One finished run of a unit child's task shape: in the cost ledger, and,
-- when the model answered and the answer passed, as a recorded sample code
-- compiled for the shape must later match. Then the compile trigger looks
-- at the shape. Accounting never fails the child.
local function shape_ran(rec, task, ok, text, stop)
  local okr, err = pcall(function()
    local cl = require("costledger")
    local via = stop == "before" and "code" or "model"
    cl.run({ run_id = rec.run_id or rec.id, agent_id = rec.id, parent_id = rec.parent_id },
      rec.task_shape, { via = via, ok = ok })
    if ok and via == "model" and type(task) == "string" and type(text) == "string" then
      require("equivalence").shared():record(rec.task_shape, { task = task }, text)
    end
    cl.notice(rec.task_shape)
  end)
  if not okr then bog.log("cost ledger: " .. tostring(err)) end
end

-- The coroutine body for a spawned child: run its task, enforce the exit
-- contract (with one bounded retry that feeds the failure back), persist the
-- honest status, record the exit for telemetry, and report to the parent. `ok`
-- on the bus now means delivered + verified -- not merely "did not crash".
function M._run(rec, task)
  local ok, text, why, stop, delivered, verified
  -- Its tests as they are now, before it can touch them (testrun.protect). Only
  -- a checkout of its own: in a shared one the changes are not all this child's.
  if rec.workdir and not rec.workdir_shared then
    local okp, perr = pcall(function()
      return require("testrun.protect").begin(rec.workdir, { task = rec.task_key or ("agent:" .. tostring(rec.id)) })
    end)
    if not okp and bog.log then
      bog.log("testrun: the start of agent " .. tostring(rec.id) .. " was not recorded: "
        .. tostring(type(perr) == "table" and perr.code or perr))
    end
  end
  if rec.unit_skills and not rec.foreign then
    ok, text, why, stop, delivered, verified = unit_attempts(rec, task)
  else
    ok, text, why, stop, delivered, verified = attempts(rec, task)
  end

  if rec.task_shape then shape_ran(rec, task, ok, text, stop) end

  local status = ok and "done" or "error"
  if not ok and why then text = text .. "\n[exit-contract] " .. why end
  if bog.telemetry then
    bog.telemetry.agent_exit(
      { run_id = rec.run_id or rec.id, agent_id = rec.id, parent_id = rec.parent_id },
      { delivered = delivered, verified = verified, reason = why, stop = stop,
        testrun = rec.testrun, skill_sources = bog.skills.sources(rec.skill_provenance) })
  end
  bog.store.thread_save(rec.id, { messages = rec.session.messages, status = status })
  if bog.sessionlog then pcall(bog.sessionlog.sync, rec.id, rec.id, rec.session.messages) end
  -- a child thread's row (BMUX-206): how it ended, and for a worktree child
  -- its commit, branch and diff stat (BMUX-148)
  -- a foreign child's tokens and the USD its CLI reported go on the row too
  -- (BSWARM-65), so the cost is not only in the one await that read it
  local okk, kinfo = pcall(function() return require("threadkids").finished(rec.id, ok and "ok" or "failed", why,
    rec.foreign and { usage = rec.foreign.usage, stop = stop } or nil, true) end)
  if not okk then
    bog.log("child thread not settled: " .. tostring(kinfo)); kinfo = nil
  end
  if rec.parent_id then
    -- Graph memory: the parent's thread record for this child gets the answer
    -- here, whether the parent reads it through await, through inbox, or never.
    local prec = M.fork_parent(rec.parent_id)
    if prec and prec.session then
      local okg, gerr = pcall(require("ctxgraph").record_return, prec.session, rec.id, ok, text)
      if not okg then bog.log("graph memory: child answer not recorded: " .. tostring(gerr)) end
    end
    if rec.mailbox ~= false then swarm.send(rec.id, rec.mailbox or rec.parent_id, bog.json.encode{
      kind = "result", from = rec.id, agent = rec.spec_name or "agent", ok = ok, text = text,
      -- the parsed object when the child was spawned with a schema, so the
      -- coordinator branches on a value instead of re-reading prose
      result = rec.result,
      -- the test run that judged it (status, run_id, verdict digest), when one did
      testrun = rec.testrun,
      -- the child thread, its branch and what it changed, when it has one
      thread = kinfo and kinfo.thread_id or nil, branch = kinfo and kinfo.branch or nil,
      commit = kinfo and kinfo.commit or nil, diff_stat = kinfo and kinfo.diff_stat or nil,
      -- a foreign agent (BSWARM-14/38): which, its provider session, what it
      -- spent and where it worked
      backend = rec.foreign and rec.foreign.backend or nil,
      session_id = rec.foreign and rec.foreign.session_id or nil,
      usage = rec.foreign and rec.foreign.usage or nil,
      workdir = rec.foreign and (rec.workdir or rec.foreign.cwd) or nil,
    }) end
  end
  rec.final_status,rec.final_error=status,why
  M.live_recs[rec.id] = nil
  M.live=math.max(0,M.live-1)
  bog.log(string.format("agent %d (%s) %s", rec.id, rec.spec_name or "agent", status))
  -- for a caller that ran the record itself (an extension serving remote runs)
  return ok, text, why, stop
end

-- Kill one agent from a controlling interface (an operator picking a worker off
-- while the rest run on). Unlike a bare sched.kill, this first tells the agent's
-- parent the child is gone -- a synthetic failed result on the bus -- so a
-- coordinator blocked in await() unblocks instead of hanging forever on a child
-- that will now never report. (A crash needs no such courtesy: _run's pcall
-- still sends a result. A whole-turn cancel kills the parent too, so it does
-- not either. This is only for targeted single-agent kills.)
function M.kill(id)
  pcall(function() require("foreignagent").kill(id) end)
  local parent
  for _, r in ipairs(bog.store.thread_list(true)) do
    if r.id == id then parent = r.parent_id; break end
  end
  if parent then
    pcall(swarm.send, id, parent, bog.json.encode{
      kind = "result", from = id, agent = "agent", ok = false, text = "(killed by operator)",
    })
    local prec = M.fork_parent(parent)
    if prec and prec.session then
      pcall(require("ctxgraph").record_return, prec.session, id, false, "(killed by operator)")
    end
  end
  pcall(function() require("threadkids").drop_asks(id, "killed by operator", true) end)
  return bog.sched.kill(id)
end

-- The live record of the agent a fork copies. A spawned agent is in live_recs;
-- the interactive root may not be (its row is created on its first turn, after
-- session_agent ran), so fall back to the session that owns that id.
function M.fork_parent(id)
  if id == nil then return nil end
  local rec = M.live_recs[id]
  if rec and rec.session then return rec end
  local sessions = { bog.session }
  if bog.active_session then
    local ok, s = pcall(bog.active_session)
    if ok then sessions[#sessions + 1] = s end
  end
  for _, s in ipairs(sessions) do
    if type(s) == "table" and s.id == id and type(s.agent) == "table"
       and s.agent.session == s then
      return s.agent
    end
  end
  return nil
end

-- However a spawned agent's actor stops, its row and its slot are settled.
local function watch_stops()
  if not M.lifecycle_sub then
    M.lifecycle_sub=require('events').on('swarm:actor_stopped',function(_,ev)
      local rec=M.live_recs[ev.id]
      if not rec or not rec.spawned then return end
      -- a foreign agent's process group goes with its actor
      if rec.foreign then pcall(function() require("foreignagent").kill(ev.id) end) end
      M.live_recs[ev.id]=nil;M.live=math.max(0,M.live-1)
      pcall(bog.store.thread_set_status,ev.id,ev.reason=='killed' and 'killed' or 'error')
      -- a child thread's row says it was stopped (BMUX-206); a clean end
      -- already went through _run
      pcall(function() require("threadkids").finished(ev.id,
        ev.reason=='killed' and 'cancelled' or 'failed', ev.detail or ev.reason) end)
    end)
  end
end

-- The call that made this child, kept on its row (sessions.spec) so a swarm
-- that is cut off can go on with it (lua/swarmresume.lua) under the same
-- limits: everything the caller gave, not a list of what matters. A child
-- given something that cannot be stored as it is says so and is not resumed,
-- rather than being resumed without it. A model given as a table may carry a
-- credential in its headers, so it is not stored either.
local function keep_spawn(rec, p, task)
  local args = {}
  for k, v in pairs(p) do args[k] = v end
  args.parent_id, args.task = nil, task
  args.skill_pin = rec.skill_pin -- it goes on with the versions it started with
  local cannot
  if p.foreign then cannot = "another program ran it (" .. tostring(p.foreign.backend) .. ")"
  elseif type(p.model) == "table" then cannot = "its model was given as a table, which is not stored" end
  local spec = { agent = p.agent, skills = rec.skills, spawn = cannot and { cannot = cannot } or args }
  if not pcall(bog.json.encode, spec) then
    spec.spawn = { cannot = "it was started with settings that cannot be stored" }
  end
  pcall(bog.store.thread_save, rec.id, { spec = spec })
end

-- Start a child's record on the scheduler: it runs when that next resumes it.
function M.start(rec, task)
  watch_stops()
  rec.spawned = true
  bog.sched.add(rec.id, coroutine.create(function() M._run(rec, task) end))
end

-- Spawn a child actor; returns its id immediately (it runs when the scheduler
-- next resumes it).
function M.spawn(p)
  -- Spawned in a thread's turn: the child is a thread of its own, with its
  -- own worktree when asked (BMUX-206, BMUX-148). Prepared before the agent
  -- so a refused worktree refuses the spawn.
  local kids = require("threadkids")
  local kid, kwhy = kids.prepare(p)
  if not kid and kwhy then error(kwhy, 0) end
  if kid and kid.workdir then p.workdir, p.workdir_shared = kid.workdir, nil
  elseif not p.workdir then
    -- No tree of its own: it works in its parent's, which for the helper of a
    -- worktree child is that child's tree. Without this its paths were the
    -- process's folder, outside its workspace, and its first read asked.
    local prec = p.parent_id ~= nil and M.live_recs[p.parent_id] or nil
    if prec and prec.workdir then p.workdir, p.workdir_shared = prec.workdir, true end
  end
  local okn, rec = pcall(M.new_agent, p)
  if not okn then
    kids.abandon(kid, rec)
    error(rec, 0)
  end
  if kid then
    rec.parent_thread = kid.parent_thread
    kids.started(kid, rec)
    kids.claim_root(kid, rec.workdir)
  end
  local task = p.task or ""
  if rec.forked_from then task = require("fork").directive(p.parent_id, task) end
  if p.schema then
    -- Said plainly and last, where a model actually reads it. The contract
    -- checks the answer regardless, so this is help, not the enforcement.
    local okj, shape = pcall(bog.json.encode, p.schema)
    task = task .. "\n\nWhen you are done, END your reply with a single JSON "
      .. "object and nothing after it, matching this schema:\n"
      .. (okj and shape or "{}")
      .. "\nProse before it is fine; the object must be last."
  end
  keep_spawn(rec, p, task)
  M.start(rec, task)
  bog.log(string.format("spawned agent %d (%s): %s", rec.id, p.agent or "agent",
    (p.task or ""):gsub("%s+", " "):sub(1, 60)))
  return rec.id
end

return M
