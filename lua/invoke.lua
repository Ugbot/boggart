-- Common admission boundary. Host APIs below are deliberately absent from tool_env.
local M = {}
local evidence=require("evidence")
local evidence_active=setmetatable({}, {__mode="k"})
local contexts = setmetatable({}, {__mode='k'})
local active = setmetatable({}, {__mode='k'})
local resumed = setmetatable({}, {__mode="k"})
local bindings = setmetatable({}, {__mode="k"})
local blocked_ledgers=setmetatable({}, {__mode="k"})
local resolver_depth=setmetatable({}, {__mode="k"})
-- The call being dispatched on this coroutine was asked and a person (an
-- interactive approver) said yes to it. A tool whose effect needs its own
-- confirmation (integrate's base move) reads it with M.approved() rather than
-- assuming that being run means being approved: auto mode runs a gated tool
-- without asking anyone.
local approved_calls=setmetatable({}, {__mode="k"})
-- Who let the running call through, for M.approval(): see there.
local approvals=setmetatable({}, {__mode="k"})
local serial = 0
local prefix = tostring({}):gsub('table: ', '') .. ':' .. tostring(os.time())
local result_preview -- defined below M.call
local function key() return coroutine.running() end
local function copy(t, seen)
  if type(t) ~= 'table' then return t end
  seen=seen or {}; if seen[t] then return seen[t] end
  local r = {}; seen[t]=r; for k,v in pairs(t) do r[k] = copy(v,seen) end; return r
end
local function same(a,b)
  if type(a)~=type(b) then return false end
  if type(a)~="table" then return a==b end
  for k,v in pairs(a) do if not same(v,b[k]) then return false end end
  for k in pairs(b) do if a[k]==nil then return false end end
  return true
end
local function intersect(a,b)
  if a==nil then return b end
  if b==nil or a==b then return a end
  local state=contexts[a]
  if state and (state.parent==b or state.extra==b) then return a end
  local h={}; contexts[h]={parent=a,extra=b,state={mode="auto",guards=false,rules={}}}; return h
end
function M.approved() return approved_calls[key()]==true end
-- approval() -> who let the call running on this coroutine through, or nil
-- outside one. For a tool that records an authority (a promotion, a claim's
-- state), where approved()'s yes/no cannot tell a person from a policy:
--   kind   "person"    an interactive approver's answer
--          "provider"  an approval provider's (perm.add_provider); `name` is it
--          "policy"    nobody was asked: the mode or a rule allowed the call,
--                      or (asked = true) the headless policy answered the ask
--   asked  whether the call raised an ask at all
--   actor  the answerer's own name for whoever decided, when it gave one
-- An approver says more by returning such a table as its third value.
function M.approval() return copy(approvals[key()]) end
local APPROVAL_KINDS={person=true,provider=true,policy=true}
-- The record for an ask answered yes. An answerer that labels itself badly is
-- recorded as the policy: an unknown label must never read as a person.
local function approval_record(by,default)
  if by==nil then by={kind=default} end
  local known=type(by)=="table" and APPROVAL_KINDS[by.kind]
  local out={kind=known and by.kind or "policy",asked=true}
  if known then
    if type(by.name)=="string" then out.name=by.name end
    if type(by.actor)=="string" then out.actor=by.actor end
  end
  return out
end
function M.current()
  local co=key()
  -- A suspended gate can restore a pre-yield local snapshot on return. Keep
  -- restrictions acquired on resume in a separate monotone coroutine floor.
  active[co]=intersect(active[co],resumed[co])
  return active[co]
end
-- Trusted correlation snapshot, separate from opaque execution authority.
-- A nested workflow owns its new run; an invocation in that run supplies the
-- nearest parent span. Never return the mutable coroutine-local record itself.
function M.correlation()
  local workflow=package.loaded.workflow
  local correlation=(workflow and workflow.current()) or {}
  local parent=evidence_active[key()]
  if parent and (not correlation.run_id or parent.run_id==correlation.run_id) then
    correlation.run_id=parent.run_id;correlation.scope=parent.scope
    correlation.parent_id=parent.invocation_id
  else correlation.parent_id=correlation.parent_id or correlation.step_id end
  return copy(correlation)
end
function M.with_correlation(correlation,fn,...)
  local ancestor=M.correlation()
  assert(not ancestor.scope or not correlation.scope or ancestor.scope==correlation.scope,'retention_scope_mismatch')
  local k=key();local old=evidence_active[k]
  evidence_active[k]={run_id=correlation.run_id or ancestor.run_id,scope=correlation.scope or ancestor.scope,
    invocation_id=correlation.correlation_id or correlation.parent_id,
    account=correlation.account or (old and old.account)}
  local result=table.pack(pcall(fn,...))
  local hook,mask,count=debug.gethook();debug.sethook()
  evidence_active[k]=old
  debug.sethook(hook,mask,count)
  if not result[1] then error(result[2],0) end
  return table.unpack(result,2,result.n)
end
local PERM_KEYS = {'mode','approve_all','tool_policy','rules','guards','agent_rules','headless','workspace'}
-- Context handles are opaque; children retain every ancestor restriction.
--
-- options.follow (trusted host callback): a function returning the CURRENT
-- permission state. A following context re-reads it at every admission instead
-- of pinning the state it was created with. The session's own agent follows
-- (lua/thread.lua session_agent): the human at the keyboard is that agent's
-- authority, so "always allow" or a switch to Autonomous applies to the very
-- next tool call, mid-turn. Spawned agents never follow: their authority stays
-- the floor they were created with, and later grants never widen it.
function M.context(options, parent)
  options = options or {}
  local handle = {}
  local st = options.state or require('perm').state()
  local legacy = {}
  for _,k in ipairs(PERM_KEYS) do
    legacy[k] = copy(st[k])
  end
  local policy = options.policy or st.policy
  local invalid
  if not policy and (options.policy_scopes or st.policy_scopes) then
    policy, invalid = require('policy').compile(options.policy_scopes or st.policy_scopes)
  end
  contexts[handle] = {parent=parent or M.current(), state=legacy, policy=policy,
    source=st, follow=options.follow, base=options.base==true, owns_mode=options.owns_mode==true, invalid=invalid, ledger=options.ledger or st.ledger, approve=options.approve,
    turn=options.turn,
    allow=copy(options.allow), estimate=options.estimate, actual=options.actual}
  return handle
end
-- The mode of the nearest enclosing context that owns its mode (a thread
-- turn's state, perm.thread_state, BMUX-194), or nil. A sub-agent spawned in
-- that turn takes it as its own mode (thread.agent_opts), so it runs at the
-- thread's mode; the owning context stays in its chain either way, so it can
-- never run above it.
function M.owned_mode(handle)
  local seen = {}
  local function find(h)
    if h == nil or seen[h] then return nil end
    seen[h] = true
    local c = contexts[h]
    if not c then return nil end
    if c.owns_mode and c.state then return c.state.mode end
    return find(c.parent) or find(c.extra)
  end
  return find(handle or M.current())
end
-- The nearest enclosing agent turn's options.turn ({workdir=}), or nil outside
-- one: what a project switches off is hidden from everything a turn calls,
-- however deep, and not from a person's own direct call.
function M.turn(handle)
  local seen = {}
  local function find(h)
    if h == nil or seen[h] then return nil end
    seen[h] = true
    local c = contexts[h]
    if not c then return nil end
    return c.turn or find(c.parent) or find(c.extra)
  end
  return find(handle or M.current())
end
-- The arguments of a call made in a turn that is anchored to a directory which
-- is not the process's (a code-mode client in a server pane, lua/mcpcode.lua):
-- its relative paths become absolute there, before anything judges or opens
-- them, so what is asked about is what is touched.
local SYS_PATHS = {read=true,write=true,listdir=true,stat=true,mkdir_p=true,rmtree=true,chmod=true,glob=true}
local function anchored(dir, name, args)
  local prim=type(name)=='string' and name:match('^sys%.([%w_]+)$')
  if not prim then return require('perm').in_workdir(dir,name,args) end
  local p=SYS_PATHS[prim] and type(args.values)=='table' and args.values[1]
  if type(p)=='string' and p:sub(1,1)~='/' and p:sub(1,1)~='~' then
    args.values[1]=(p=='' or p=='.') and dir or dir..'/'..p:gsub('^%./','')
  end
  return args
end
-- A code-mode floor (BBONE-119): a context that admits nothing a code-mode
-- program may not reach (tools.code_mode_refusal: shells, agent starters,
-- full-authority skill bodies), on top of whatever its ancestors decide. Its
-- own state is the neutral one, so it only ever narrows. Children inherit it
-- like any ancestor, so a nested program or a coroutine cannot shed it.
function M.code_mode_context(parent)
  local handle={}
  contexts[handle]={parent=parent or M.current(),state={mode="auto",guards=false,rules={}},code_mode=true}
  return handle
end
-- A pack floor (BTEAM-19, lua/packtrust.lua): a context that admits only what an
-- unblessed pack's manifest declares, on top of whatever its ancestors decide.
-- Like the code-mode floor it only narrows and is inherited.
function M.pack_context(floor,parent)
  assert(type(floor)=='table' and floor.id, 'pack floor required')
  local handle={}
  contexts[handle]={parent=parent or M.current(),state={mode="auto",guards=false,rules={}},pack=floor}
  return handle
end
-- A sandbox limit (lua/jail.lua, BSWARM-34): a context that decides no call and
-- holds the commands run under it to resolve()'s { mode=, network= }, read again
-- for each command. Children inherit it like any ancestor. agent: it is an
-- agent's own and not a thread's.
function M.sandbox_context(resolve,parent,agent)
  assert(type(resolve)=='function', 'sandbox limit required')
  local handle={}
  contexts[handle]={parent=parent or M.current(),state={mode="auto",guards=false,rules={}},sandbox=resolve,
    sandbox_agent=agent==true}
  return handle
end
-- Trusted host callback only. The initial floor remains an ancestor forever;
-- current authority is resolved again for every admission (including providers).
function M.live_context(resolve, initial)
  assert(type(resolve)=='function' and contexts[initial], 'live authority required')
  local handle={}
  contexts[handle]={parent=initial,state={mode="auto",guards=false,rules={}},live=resolve}
  return handle
end
function M.inherit(co, context)
  local workflow=package.loaded.workflow
  if workflow and workflow.inherit then workflow.inherit(co) end
  evidence_active[co]=evidence_active[key()]
  active[co]=intersect(active[co],context or M.current())
  resumed[co]=intersect(resumed[co],active[co])
end
local function resume_context(co)
  resumed[co]=intersect(intersect(resumed[co],active[co]),M.current())
  active[co]=intersect(active[co],resumed[co])
end
function M.resume(co,...)
  if type(co)=="thread" then resume_context(co) end
  return coroutine.resume(co,...)
end
function M.resume_with(resumer,co,...)
  if type(co)=="thread" then resume_context(co) end
  return resumer(co,...)
end
function M.close(co)
  if type(co)=="thread" then resume_context(co) end
  return coroutine.close(co)
end
function M.with_context(context, fn, ...)
  assert(contexts[context], 'invalid invocation context')
  local k, old = key(), M.current()
  local joined={}; contexts[joined]={parent=context,extra=old,state={mode="auto",guards=false,rules={}}}
  active[k] = joined
  local result = table.pack(pcall(fn, ...))
  local hook,mask,count=debug.gethook(); debug.sethook()
  active[k] = old
  debug.sethook(hook,mask,count)
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
end
-- Called by the trusted registry during module initialization/reload.
-- operator=true marks a registry whose calls are an authenticated operator's
-- own requests (the control plane), never the model's tool calls.
function M.bind(owner, resolver, runner, format_result, execution_receipts, operator)
  assert(not bindings[owner], "registry generation already bound")
  bindings[owner]={resolve=resolver,dispatch=runner,format_result=format_result,execution_receipts=execution_receipts,operator=operator==true}
end
-- Trusted host adapter construction only; absent from generated environments.
function M.adapter(owner, name)
  local binding=assert(bindings[owner], "unknown registry generation")
  return function() return binding.resolve(name) end,
    function(args, execution) return binding.dispatch(name,args,execution) end
end
local function failure(code, message) return {code=code, message=tostring(message), retryable=false} end
local resolving_live=setmetatable({}, {__mode='k'})
local function resolve_live(s)
  assert(not resolving_live[s], 'live authority cycle')
  resolving_live[s]=true
  -- A detached, synchronous host callback can construct a fresh context but
  -- cannot perform mediated effects, yield, or consume unbounded Lua work.
  local co=coroutine.create(s.live)
  resolver_depth[co]=true
  debug.sethook(co,function() error('live authority resolver budget',0) end,'',50000)
  local ok,value=coroutine.resume(co)
  local finished=coroutine.status(co)=='dead'
  debug.sethook(co);resolver_depth[co]=nil;resolving_live[s]=nil
  if not finished then pcall(coroutine.close,co) end
  assert(ok and finished and contexts[value], 'current host authority unavailable')
  return value
end
local function chain(context)
  local out, seen, visiting = {}, {}, {}
  local function add(c)
    if c == nil then return end
    assert(not visiting[c], 'live authority cycle')
    if seen[c] then return end
    local s = contexts[c]; if not s then error('invalid invocation context') end
    visiting[c]=true
    add(s.parent); add(s.extra)
    if s.live then add(resolve_live(s)) end
    visiting[c]=nil;seen[c]=true;out[#out+1]=s
  end
  add(M.current()); add(context)
  return out
end
-- sandbox(context) -> the strictest limit of the threads and of the agents over
-- the context and the running call, each may be nil. Raises when the chain no
-- longer holds.
function M.sandbox(context)
  local thread,agent
  for _,s in ipairs(chain(context)) do
    if s.sandbox and s.sandbox_agent then agent=require('jail').narrow(agent,s.sandbox())
    elseif s.sandbox then thread=require('jail').narrow(thread,s.sandbox()) end
  end
  return thread,agent
end
-- portable(context[, opts]) -> { {state=, allow=, ask=}, ... } | nil, why
-- The whole chain of a context as plain data, for a turn that runs on a
-- worker actor (thread.actor_turn): there the states become one chain of
-- contexts again and the strictest verdict still wins. Compiled policy scopes
-- cross as their plain scopes (state.policy_scopes), which the actor compiles
-- back to the same decision. opts.approver: the caller will answer asks on
-- this thread (invoke.approver), so a link holding an interactive approver
-- crosses too, and every link is marked ask=true for the actor to send its
-- asks back as messages. A link that is code or live and has no plain form (a
-- follow hook, live authority, a code-mode floor, a quota ledger or usage
-- estimator) still says no: dropping it would let the turn do more. A sandbox
-- limit goes with the worker's settings instead (workers.coordinator).
function M.portable(context, opts)
  local ok, states = pcall(chain, context)
  if not ok then return nil, tostring(states) end
  local out, approver = {}, nil
  for _, s in ipairs(states) do
    if s.live or s.follow or s.code_mode or s.pack or s.ledger or s.estimate or s.actual
      or s.blocked or s.invalid or (s.approve and not (opts and opts.approver)) then
      return nil, "the permission chain holds more than plain states"
    end
    -- the same rule M.call applies: a base link drops an enclosing approver
    if s.base then approver = nil elseif s.approve then approver = s.approve end
    local st = copy(s.state) or {}
    if type(s.source) == "table" and type(s.source.workspace) == "string" then
      st.workspace = s.source.workspace
    end
    if s.policy then
      local described = require("policy").describe(s.policy)
      if not described then return nil, "the permission chain holds an invalid policy" end
      st.policy_scopes = described.scopes
    end
    -- base (a profile's own authority) and owns_mode (a thread turn's mode)
    -- decide how the process floor binds (M.call): without them the actor
    -- would hold the agent to the human session's mode as well
    out[#out + 1] = { state = st, allow = copy(s.allow), base = s.base or nil,
      owns_mode = s.owns_mode or nil }
  end
  if approver then for _, link in ipairs(out) do link.ask = true end end
  return out
end
-- main_gated(context) -> true when the chain is sound but holds a link only
-- this thread can decide: live authority, a follow hook, a code-mode floor, a
-- quota ledger or a usage estimator/accountant. Those are code or live
-- objects here (a ledger reserves before and settles after each call), so
-- they cannot cross to an actor. A turn under such a chain can still run on
-- one if every tool call comes back here and is admitted and run under this
-- very context (thread.actor_turn's main gate). A failed or invalid link is
-- false: it refuses every call, and there is nothing to move.
function M.main_gated(context)
  local ok, states = pcall(chain, context)
  if not ok then return false end
  local held = false
  for _, s in ipairs(states) do
    if s.blocked or s.invalid then return false end
    if s.live or s.follow or s.code_mode or s.pack or s.ledger or s.estimate or s.actual then held = true end
  end
  return held
end
-- mode_deciders(states) -> fn(state): does its mode count? All do, unless a
-- thread's own state (owns_mode) is in the chain: then only that one and those
-- derived from it. M.call and M.elsewhere ask the same question here.
local function mode_deciders(states)
  local owners
  for _,s in ipairs(states) do if s.owns_mode then owners=owners or {};owners[s]=true end end
  if not owners then return function() return true end end
  local memo={}
  local function inside(s)
    if owners[s] then return true end
    if memo[s]~=nil then return memo[s] end
    memo[s]=false
    local r=false
    for _,h in ipairs({s.parent or false,s.extra or false}) do
      local c=h and contexts[h]
      if c and inside(c) then r=true;break end
    end
    memo[s]=r
    return r
  end
  return inside
end

-- elsewhere(context) -> { mode =, held = what|nil }: the limits a call made
-- outside this process would have to keep (lua/machines.lua). `mode` is the
-- least permissive mode in the chain, of the states whose mode decides a call
-- here; chat counts wherever it is. `held` names the first limit that only
-- this process enforces: a rule or tool policy that asks or refuses, an allow
-- list, a profile, pack or code-mode floor, a quota, an extension that judges
-- each call. The caller refuses to send work out while one is there.
local function not_plain_allow(v)
  if type(v) == "table" then
    for _, x in pairs(v) do if not_plain_allow(x) then return true end end
    return false
  end
  return v == "deny" or v == "ask"
end
function M.elsewhere(context)
  local ok, states = pcall(chain, context)
  if not ok then return { mode = "chat", held = "a permission chain that no longer holds" } end
  local perm = require("perm")
  local whole = perm.state()
  local mode, held = M.owned_mode(context) or whole.mode or "smart", nil
  local function hold(what) held = held or what end
  local decides_mode = mode_deciders(states)
  local function judge(st, counts)
    if type(st) ~= "table" then return end
    if counts or st.mode == "chat" then mode = perm.cap_mode(mode, st.mode) or mode end
    if not_plain_allow(st.tool_policy) or not_plain_allow(st.tool_table) then hold("a tool policy") end
    if not_plain_allow(st.rules) or not_plain_allow(st.agent_rules) then hold("permission rules") end
  end
  for _, s in ipairs(states) do
    judge(s.state, decides_mode(s))
    if s.invalid or s.blocked then hold("a permission chain that no longer holds")
    elseif s.allow and next(s.allow) then hold("a list of allowed tools")
    elseif s.policy and require("policy").restricts(s.policy) then hold("a policy")
    elseif s.base then hold("an agent profile")
    elseif s.pack then hold("a pack's permissions")
    elseif s.code_mode then hold("the limits of code mode")
    elseif s.ledger or s.estimate or s.actual then hold("a quota") end
  end
  -- what holds every call of this process, whoever makes it
  if not_plain_allow(perm.rules) or not_plain_allow(whole.rules) or not_plain_allow(whole.agent_rules) then
    hold("permission rules")
  end
  if not_plain_allow(whole.tool_policy) then hold("a tool policy") end
  local okt, table_denies = pcall(function() return require("toolpolicy").restricts(whole.project) end)
  if not okt or table_denies then hold("a tool policy") end
  -- a hook asked before each call. A goal's own is about effects this machine
  -- may already have had, and a child elsewhere cannot repeat one of those
  for _, h in ipairs(require("events").list()) do
    if h.pattern == "tool:authorize" and h.source ~= "goalstore" then hold("an extension that judges each tool call") end
  end
  local shared = whole.policy or (whole.policy_scopes and require("policy").compile(whole.policy_scopes))
  if (whole.policy or whole.policy_scopes) and require("policy").restricts(shared) then hold("a policy") end
  return { mode = mode, held = held }
end
-- approver(context) -> fn(name, input, why) -> approved, reason, by | nil
-- The interactive approver M.call would ask for a call under this context
-- (the leaf-most one, unless a base link after it drops it), so an actor's
-- asks (thread.actor_turn) reach the same person or bar they would on main.
function M.approver(context)
  local ok, states = pcall(chain, context)
  if not ok then return nil end
  local approver
  for _, s in ipairs(states) do
    if s.base then approver = nil elseif s.approve then approver = s.approve end
  end
  return approver
end
-- permits(name) -> false when the current authority turns `name` off before
-- any argument is seen: an enclosing set that failed, an agent allow set that
-- leaves it out, or a tool policy deny in any state of the chain or the global
-- one. Listings (tools.search, tool_search) hide such tools so a caller is not
-- shown what it cannot run. It is a filter, not the gate: M.call still decides
-- every call in full, rules, guards and policy scopes included.
function M.permits(name)
  local perm=require('perm')
  local ok,states=pcall(chain,nil)
  if not ok then return false end
  for _,s in ipairs(states) do
    if s.blocked or s.invalid then return false end
    if s.allow and not require('tools').allowed(s.allow,name) then return false end
    if s.code_mode and require('tools').code_mode_refusal(name) then return false end
    if s.pack and require('packtrust').refusal(s.pack,name,require('tools').lookup(name)) then return false end
    if perm.tool_denied(s.state,name) or perm.tool_denied(s.source,name) then return false end
  end
  return not perm.tool_denied(perm.state(),name)
end
-- The tool_policy maps are kept apart from the rest of the signature: an
-- entry that only WIDENED while a call waited on its approval (the "always" a
-- human gave in answer to that very ask, BMUX-240) does not change what this
-- call was admitted under, so it must not fail the call it answers with
-- policy_changed. Anything else that changed, and any tool_policy entry that
-- narrowed or went away, still does.
local function admission_signature(states)
  local result,tools={},{}
  for _,s in ipairs(states) do
    local source=s.source or {}
    local state=copy(s.state)
    local pinned=type(state)=="table" and state.tool_policy or nil
    -- `recent` is the guard's note of the last calls (perm.lua), which every agent
    -- under this state adds to while the call waits: no authority, so no change of it
    if type(state)=="table" then state.tool_policy,state.recent=nil,nil end
    result[#result+1]={state=state,allow=copy(s.allow),invalid=s.invalid,blocked=s.blocked,
      policy=s.policy and require('policy').describe(s.policy),ledger=s.ledger,
      current_policy=source.policy and require('policy').describe(source.policy),
      current_scopes=copy(source.policy_scopes),current_mode=source.mode,
      current_rules=copy(source.rules)}
    tools[#tools+1]={pinned=copy(pinned),current=copy(source.tool_policy)}
  end
  return {states=result,tools=tools}
end
local TOOL_RANK={allow=1,ask=2,deny=3}
local function tools_narrowed(before,after)
  if before~=nil and type(before)~="table" or after~=nil and type(after)~="table" then return before~=after end
  before,after=before or {},after or {}
  for k,v in pairs(before) do
    local w=after[k]
    if w==nil or not TOOL_RANK[v] or not TOOL_RANK[w] or TOOL_RANK[w]>TOOL_RANK[v] then
      if w~=v then return true end
    end
  end
  for k,w in pairs(after) do
    if before[k]==nil and w~="allow" then return true end
  end
  return false
end
local function admission_same(a,b)
  if not same(a.states,b.states) or #a.tools~=#b.tools then return false end
  for i,t in ipairs(a.tools) do
    if tools_narrowed(t.pinned,b.tools[i].pinned) or tools_narrowed(t.current,b.tools[i].current) then
      return false
    end
  end
  return true
end
-- Persist restrictions, never executable authority. Unsupported accounting closures
-- cannot be reconstructed honestly and make durable opt-in fail closed.
function M.durable_restrictions(context)
  assert(contexts[context], 'durable authority required')
  local out={}
  local states=chain(context)
  states[#states+1]=contexts[M.context({state=require('perm').state()})]
  for _,s in ipairs(states) do
    assert(not s.invalid and not s.blocked and not s.estimate and not s.actual and not s.pack,
      'durable authority unsupported')
    local ledger=s.ledger and assert(require('quota').identity(s.ledger),'durable ledger unsupported')
    out[#out+1]={state=copy(s.state),allow=copy(s.allow),ledger=ledger,
      scopes=s.policy and require('policy').describe(s.policy).scopes or nil,
      sandbox=s.sandbox and s.sandbox() or nil}
    if s.source then
      local live={}
      for _,k in ipairs({'mode','approve_all','tool_policy','rules','guards','agent_rules','headless'}) do live[k]=copy(s.source[k]) end
      local policy=s.source.policy or (s.source.policy_scopes and assert(require('policy').compile(s.source.policy_scopes)))
      out[#out+1]={state=live,ledger=ledger,scopes=policy and require('policy').describe(policy).scopes or nil}
    end
  end
  return out
end
-- The live ledger object behind a durable ledger identity, found only in the
-- current host authority: a stored identity never conjures a ledger by itself.
-- Trusted host API (mining jobs reserve an inherited quota against it).
function M.durable_ledger(current, identity)
  assert(contexts[current], 'current host authority required')
  for _,s in ipairs(chain(current)) do
    if s.ledger and same(require('quota').identity(s.ledger),identity) then return s.ledger end
  end
  error('durable ledger identity unavailable',0)
end
function M.restrict_durable(current, restrictions)
  assert(contexts[current], 'current host authority required')
  local authority=current
  for _,r in ipairs(restrictions) do
    local ledger=r.ledger and M.durable_ledger(current,r.ledger)
    authority=M.context({state=r.state,allow=r.allow,policy_scopes=r.scopes,ledger=ledger},authority)
    if r.sandbox~=nil then authority=M.sandbox_context(function() return r.sandbox end,authority,true) end
  end
  return authority
end
function M.call(context, name, args, options)
  if resolver_depth[key()] then
    return nil,failure('permission_error','live authority resolvers cannot perform effects')
  end
  local loaded_tools=package.loaded.tools
  if loaded_tools and loaded_tools.check_restricted then
    loaded_tools.check_restricted();loaded_tools.restricted_arguments(args)
  end
  -- In a `boggart exec-worker` running a program (lua/execworker.lua,
  -- BBONE-120) every effect goes to the parent process, which admits it under
  -- the run's authority and budgets. Nothing is decided or run here: this
  -- process holds no authority of its own.
  if M.forward then return M.forward(name, args, options) end
  -- A tool call shows this process is still at work, so its file claims keep
  -- their leases (lua/claims.lua); throttled there, and a no-op holding none.
  local claims=package.loaded.claims
  if claims and claims.touch then pcall(claims.touch) end
  options = options or {}
  -- options.observed_input: what tool:before and tool:authorize show in place
  -- of the arguments. Control routes pass a summary, because their arguments
  -- are the HTTP request -- prompt text, webhook bodies -- and those events
  -- reach every /events client (BTEAM-24). The call itself still gets args.
  -- options.shown_input: the same for arguments a policy may have to read, a
  -- code-mode program (BBONE-225): a tool:authorize handler gets them as they
  -- are, with this beside them as `shown`, which is what is written down
  -- (events.recorded). The evidence record and the log keep what was observed.
  local shown_input = options.shown_input
  local observed_input = options.observed_input or shown_input or args
  if sys.memcapable and not sys.memcapable() then
    local binding=bindings[options.registry or loaded_tools]
    local descriptor=binding and binding.resolve(name)
    -- An actor's stub (workers.lua) runs nothing here: the main thread does,
    -- under its own allocator, and refuses there if it has none.
    local stub=descriptor and descriptor._entry and descriptor._entry.on_main==true
    if descriptor and not stub and (descriptor._body or name=="lua") then
      return nil,failure("host_capability_error","restricted allocator unavailable on this host"),
        {id=name,dispatched=false,status="failed",usage={}}
    end
  end
  if args==nil then args={} end
  args=copy(args)
  if context == nil then context = M.current() or M.context() end
  local place = M.turn(context)
  if place and place.anchor and type(args) == 'table' then args = anchored(place.workdir, name, args) end
  serial = serial + 1
  local id = evidence.id('invocation')
  local events, perm = require('events'), require('perm')
  local session_id = events.session_id()
  local reservations = {}
  local revisions = {}
  local old, k = M.current(), key()
  local raised
  local correlation=M.correlation()
  if correlation.scope and options.scope and options.scope~=correlation.scope then
    return nil,failure('retention_scope_mismatch','Nested invocation scope conflicts with its ancestor')
  end
  correlation.scope=correlation.scope or options.scope or require('project').current()
  correlation.correlation_id=id
  local invocation_log=require('invocation_log')
  local started_at=invocation_log.now()
  local span=evidence.begin("invocation",correlation,{name=name,args=observed_input,operation_id=options.operation_id or id})
  local prior_evidence=evidence_active[k]
  -- The call path is the chain of tool names from the outermost invocation on
  -- this coroutine (inherited coroutines share it), e.g. "lua/bash".
  local call_path=(prior_evidence and prior_evidence.path and prior_evidence.path..'/' or '')..tostring(name)
  -- OTLP (lua/otlp.lua, off unless configured): one span per invocation,
  -- under the enclosing invocation on this coroutine, else under whatever
  -- span is current (a model's tool call, an exec run), else a root in the
  -- run's trace. Name, path and status only: never arguments or results.
  local otlp=require('otlp')
  local ospan=otlp.enabled() and otlp.start{name='invoke '..tostring(name),
    parent=(prior_evidence and prior_evidence.otlp) or otlp.current(),trace_key=span.run_id,
    attrs={['gen_ai.operation.name']='execute_tool',['gen_ai.tool.name']=tostring(name),
      ['boggart.invocation.id']=id,['boggart.call_path']=call_path,['boggart.run_id']=tostring(span.run_id)}} or nil
  evidence_active[k]={run_id=span.run_id,scope=span.scope,invocation_id=id,path=call_path,otlp=ospan,
    account=options.account or (prior_evidence and prior_evidence.account)}
  local prior_approved,prior_approval=approved_calls[k],approvals[k]
  local receipt={invocation_id=id,operation_id=options.operation_id or id,id=name,dispatched=false,status="failed",usage={}}
  local execution_meta, dispatched_descriptor
  local entry_hook=debug.gethook()
  -- Explicit contexts cannot replace an active ancestor.
  local states
  local ok, result, err = pcall(function()
    local scope_ok=pcall(function()evidence.assert_scope(span.scope);evidence.assert_run(span.run_id)end)
    if not scope_ok then return nil,failure('retention_scope_unavailable','Evidence scope is unavailable') end
    if not span.event_id and span.error~="evidence_disabled" and evidence.status().failure_policy=='stop' then return nil,failure("evidence_unavailable","Durable invocation start could not be recorded") end
    local joined={}; contexts[joined]={parent=context,extra=old,state={mode="auto",guards=false,rules={}}}
    active[k]=joined
    events.emit('tool:before', {session=session_id, name=name, input=copy(observed_input), invocation_id=id})
    states = chain(joined)
    local turn=type(name)=="string" and name:sub(1,5)=="mcp__" and M.turn(joined)
    local off=turn and require("thread").hidden_mcp_server(name,turn.workdir)
    -- One that is suspended, or whose time is up, does nothing more. A
    -- control route is not asked here: its caller was, with its token.
    if not (type(name)=="string" and name:sub(1,8)=="control:") then
      local P=require("principals")
      local asked=M.turn(joined);asked=asked and asked.principal
      local barred=P.barred() or (asked and P.refused(asked))
      if barred then return nil,failure("permission_error",barred) end
    end
    if off then return nil,failure("capability_error","MCP server '"..off
      .."' is switched off for this project (.boggart/project.json mcp.servers)") end
    -- A following context (see M.context) is rebased on the live state before
    -- anything is decided, so its snapshot is now, not when it was made.
    for _,s in ipairs(states) do
      if s.follow then
        local cur=s.follow()
        if type(cur)=='table' then
          local snap={}
          for _,k2 in ipairs(PERM_KEYS) do snap[k2]=copy(cur[k2]) end
          s.state=snap; s.source=cur
        end
      end
    end
    -- Surface-local state is never a substitute for current global restrictions.
    local global_state=perm.state()
    local has_global=false
    for _,s in ipairs(states) do if s.source==global_state then has_global=true end end
    local binding=bindings[options.registry or require("tools")]
    -- A context built from an agent's own base permission state (thread
    -- new_agent perm_base) is that agent's authority. The global state is
    -- still a floor, but only its explicit restrictions (rules, tool_policy)
    -- bind: its mode, "always allow" and guards are the human session's answer
    -- to "how much should the model ask?", and the profile answers that for
    -- this agent. Neither widens: every state in the chain is decided and the
    -- strictest verdict wins. An ask raised by the floor is resolved by the
    -- profile's own headless policy.
    -- A thread turn's own state (owns_mode, perm.thread_state) is the mode
    -- authority for that turn in the same way: the process's mode does not
    -- decide for it, its explicit rules and tool policy still bind. Unlike a
    -- profile, it keeps its interactive approver (the thread's parked asks).
    local base_state
    for _,s in ipairs(states) do if s.base or s.owns_mode then base_state=s.state end end
    -- The states OUTSIDE a thread's own (not derived from it: the client
    -- binding, the restriction floor captured when its job was queued) keep
    -- their rules, tool policy, guards and policy scopes, but not their mode
    -- or "always allow": the thread's mode answers that for its turn. States
    -- derived from it (a sub-agent, a profile: the owner is among their
    -- ancestors) keep everything: they only narrow. Chat stays chat.
    local decides_mode=mode_deciders(states)
    -- A pure capability (no paths, no effects) gives perm's guards nothing to
    -- inspect, and their stuck-loop check is about a model repeating a tool
    -- call: counting a script's own primitive calls made the third
    -- sys.re_find or sys.cwd in one lua-tool run ask for approval. Rules and
    -- mode still decide; only the guards are off for a pure call.
    -- The effect smart mode gates by: the tool registry's own word for a
    -- model tool (tools.declared_effect, finer than the descriptor's four
    -- classes, so a mediated or record tool is not taken for a plain write).
    -- A capability a host registered directly has none: smart mode answers
    -- how much the MODEL's tools ask, and a host capability's admission is
    -- its policy scopes' (an unknown effect there already needs approval).
    local function gate_effect(desc)
      return desc.declared_effect or "host"
    end
    local function pure_view(desc,st)
      if not desc or desc.effect~="pure" or type(st)~="table" then return st end
      local c={};for k2,v in pairs(st) do c[k2]=v end
      c.guards=false
      return c
    end
    local function mode_state(s,st)
      if type(st)~='table' or decides_mode(s) then return st end
      local c={};for k2,v in pairs(st) do c[k2]=v end
      c.mode,c.approve_all=(c.mode=="chat" and "chat" or "auto"),false
      return c
    end
    if not has_global then
      local floor=global_state
      if base_state then
        floor={};for k2,v in pairs(global_state) do floor[k2]=v end
        floor.mode,floor.approve_all,floor.guards="auto",false,false
        floor.headless=base_state.headless or "deny"
      elseif binding and binding.operator then
        -- The approval mode and the guards answer "how much should the MODEL
        -- ask?". An operator request has already been authenticated and has
        -- nobody to ask, so a persisted manual mode answered 403 to every
        -- route (chat mode too) and bmux could not connect. Explicit rules
        -- and tool policy still bind; anything a route starts runs its own
        -- tools under the full global state.
        floor={};for k2,v in pairs(global_state) do floor[k2]=v end
        floor.mode,floor.approve_all,floor.guards="auto",false,false
      end
      states[#states+1]=contexts[M.context({state=floor})]
    end
    local descriptor = binding and binding.resolve(name)
    if not descriptor then return nil, failure('tool_not_found','unknown tool: '..tostring(name)) end
    receipt.version=descriptor.version; receipt.target=descriptor.target; receipt.effect=descriptor.effect
    dispatched_descriptor=descriptor
    -- no self-modification while a gate test run is going (testrun.golden)
    local golden=package.loaded["testrun.golden"]
    local held=golden and golden.refusal(descriptor.legacy_name or name)
    if held then return nil,failure('permission_error',held) end
    if descriptor.validate_input then
      local valid,why=descriptor.validate_input(args)
      if valid~=true then return nil,failure("input_validation",why) end
    end
    local adapter_estimate
    if options.reuse then
      adapter_estimate={}
      for metric in pairs(descriptor.bounded or {}) do adapter_estimate[metric]=0 end
    else
      local estimator=options.reconcile and descriptor.reconcile_estimate or descriptor.estimate
      adapter_estimate=estimator and estimator(copy(args)) or {}
    end
    adapter_estimate=copy(adapter_estimate); adapter_estimate.calls=1
    local asks, policies = {}, {}
    if binding.execution_receipts and (descriptor.requires_approval or descriptor.effect=="unknown") then
      asks[#asks+1]={mandatory=true,why="capability requires approval"}
    end
    local approver,base_ask
    for _,s in ipairs(states) do
      -- States run root to leaf. A base context (an agent's own perm_base) is
      -- never routed to an interactive approver, so it drops any approver an
      -- enclosing invocation set; its own headless policy answers asks.
      if s.base then approver=nil;base_ask=true elseif s.approve then approver=s.approve;base_ask=false end
      if s.blocked then return nil,failure("permission_error","enclosing invocation failed") end
      if s.invalid then return nil, failure('permission_error',s.invalid) end
      if s.code_mode then
        local reg=options.registry or require('tools')
        local why=reg.code_mode_refusal and reg.code_mode_refusal(name,descriptor)
          or (not reg.code_mode_refusal and 'code mode: this registry cannot say what is safe')
        if why then return nil,failure('permission_error',why) end
      end
      if s.pack then
        local reg=options.registry or require('tools')
        local why='a sandboxed pack reaches registered tools only'
        if reg.pack_refusal then why=reg.pack_refusal(s.pack,name,descriptor,args) end
        if why then return nil,failure('permission_error',why) end
      end
      if s.allow and not require('tools').allowed(s.allow,name) then
        return nil, failure('permission_error','tool is not permitted for this agent')
      end
      local legacy_name=descriptor.legacy_name or name
      local legacy_args,path_error=args,nil
      if descriptor.legacy_args then legacy_args,path_error=descriptor.legacy_args(args) end
      if legacy_args==nil then return nil,failure("host_capability_error",path_error or "capability path unavailable") end
      local verdict, why = perm.decide(legacy_name,legacy_args,pure_view(descriptor,mode_state(s,s.state)),gate_effect(descriptor))
      -- Live host revocations narrow a pinned snapshot; later grants never widen it.
      if s.source then
        local live={}; for a,b in pairs(s.source) do if a~="policy" and a~="policy_scopes" then live[a]=b end end
        local latest,reason=perm.decide(legacy_name,legacy_args,pure_view(descriptor,mode_state(s,live)),gate_effect(descriptor))
        verdict=perm.stricter(verdict,latest); why=reason or why
        if s.source.policy or s.source.policy_scopes then
          local current=s.source.policy or require("policy").compile(s.source.policy_scopes)
          if not s.policy or not same(require("policy").describe(s.policy),require("policy").describe(current)) then
            return nil,failure("policy_changed","live policy changed; acquire a new host context")
          end
          local latest_policy=require("policy").decide(current,descriptor,args)
          if latest_policy.verdict=="deny" then verdict="deny" end
          if latest_policy.verdict=="ask" then asks[#asks+1]={mandatory=true,why="live policy requires approval"} end
        end
      end
      if verdict == 'deny' then return nil, failure('permission_error',why or 'permission denied') end
      if verdict == 'ask' then asks[#asks+1]={state=mode_state(s,s.state),why=why,name=legacy_name} end
      if s.policy then
        local estimate = copy(adapter_estimate)
        if s.estimate then for metric,amount in pairs(s.estimate(name,args)) do estimate[metric]=math.max(estimate[metric] or 0,amount) end end
        estimate.calls=1
        local decision = require('policy').decide(s.policy,descriptor,args,estimate)
        revisions[#revisions+1]=decision.policy_revision
        if decision.verdict == 'deny' then
          return nil,failure('permission_error',table.concat(decision.reasons,'; '))
        end
        if decision.verdict == 'ask' then asks[#asks+1]={mandatory=true,why='policy requires approval'} end
        policies[#policies+1]={state=s,estimate=estimate,decision=decision}
      end
    end
    local has_live=false;for _,s in ipairs(states) do if s.live then has_live=true;break end end
    local live_signature=has_live and admission_signature(chain(joined))
    local veto = events.ask('tool:authorize',{session=session_id,name=name,tool=name,input=copy(options.observed_input or args),
      shown=copy(shown_input),invocation_id=id},{fail_closed=true})
    if veto == 'deny' or type(veto)=='table' and veto.deny then
      return nil,failure('permission_error',type(veto)=='table' and veto.reason or 'authorization hook refused call')
    end
    local approved, interactive_approved, refusal
    local approval={kind="policy",asked=#asks>0}
    if #asks>0 then
      if approver then
        local verdict,reason,by=approver(name,copy(args),asks[1].why)
        approved=verdict==true;interactive_approved=approved
        approval=approval_record(by,"person")
        if not approved and type(reason)=="string" then refusal=reason end
      else
        -- No explicit approver: a registered approval provider answers before
        -- the headless policy does (perm.add_provider). An approval from one
        -- counts as interactive, like a person's yes.
        local ask_state,ask_name
        for _,ask in ipairs(asks) do if ask.state then ask_state,ask_name=ask.state,ask.name;break end end
        local verdict,reason,by=perm.ask_providers(ask_name or name,copy(args),asks[1].why,ask_state,{base=base_ask})
        if verdict~=perm.NO_PROVIDER then
          approved=verdict==true;interactive_approved=approved
          approval=approval_record(by,"provider")
          if not approved and type(reason)=="string" then refusal=reason end
        else
          approved=true
          for _,ask in ipairs(asks) do
            if ask.mandatory or perm.headless_decision(ask.name or name,ask.state)~='allow' then approved=false end
          end
        end
      end
      if not approved then
        -- the reason is what lets a model do something else instead of guessing
        return nil,failure('permission_error',refusal
          or 'approval required or rejected'..(type(asks[1].why)=="string" and ': '..asks[1].why or ''))
      end
    end
    -- Approval/authorization callbacks may yield. Recheck live restrictions
    -- and extract resources again at the actual effect boundary, without a
    -- second event or approval prompt.
    if live_signature and not admission_same(live_signature,admission_signature(chain(joined))) then
      return nil,failure("policy_changed","live authority changed during admission")
    end
    if perm.state()~=global_state then
      return nil,failure("policy_changed","global permission state changed during admission")
    end
    for _,s in ipairs(states) do
      if s.source then
        local live={}
        for a,b in pairs(s.source) do
          if a~="policy" and a~="policy_scopes" and a~="recent" then live[a]=b end
        end
        live=mode_state(s,live)
        local legacy_name=descriptor.legacy_name or name
        local legacy_args,path_error=args,nil
        if descriptor.legacy_args then legacy_args,path_error=descriptor.legacy_args(args) end
        if legacy_args==nil then return nil,failure("host_capability_error",path_error or "capability path unavailable") end
        local verdict,why=perm.decide(legacy_name,legacy_args,pure_view(descriptor,live),gate_effect(descriptor))
        if verdict=="deny" then return nil,failure("permission_error",why or "permission revoked during admission") end
        if verdict=="ask" and not interactive_approved and perm.headless_decision(legacy_name,live)~="allow" then
          return nil,failure("permission_error","approval requirements changed during admission")
        end
        if s.source.policy or s.source.policy_scopes then
          local current=s.source.policy or require("policy").compile(s.source.policy_scopes)
          if not s.policy or not same(require("policy").describe(s.policy),require("policy").describe(current)) then
            return nil,failure("policy_changed","live policy changed during admission")
          end
        end
      end
    end
    for _,p in ipairs(policies) do
      local latest=require("policy").decide(p.state.policy,descriptor,args,p.estimate)
      if latest.verdict=="deny" then return nil,failure("permission_error",table.concat(latest.reasons,"; ")) end
    end
    if loaded_tools and loaded_tools.check_restricted then loaded_tools.check_restricted() end
    -- Reserve the entire inherited quota set in ONE ledger transaction.
    local scopes, seen, ledger, estimate, accountant = {}, {}, nil, copy(adapter_estimate), nil
    local ceilings={}
    local bounded=binding.execution_receipts and ((options.reconcile and descriptor.reconcile_bounded) or ((not options.runner or options.reuse) and descriptor.bounded)) or {}
    local function equal(a,b)
      if type(a)~=type(b) then return false end
      if type(a)~="table" then return a==b end
      for k,v in pairs(a) do if not equal(v,b[k]) then return false end end
      for k in pairs(b) do if a[k]==nil then return false end end
      return true
    end
    for _,p in ipairs(policies) do
      local obligations=p.decision.obligations
      local function require_bound(metric,limit)
        if metric=="calls" then return true end
        if not bounded[metric] then return nil,failure("unsupported_limit","runner cannot enforce "..metric.." ceiling") end
        local amount=p.estimate[metric]
        if type(amount)~="number" or amount<0 or amount~=amount or amount>9007199254740991 then
          return nil,failure("invalid_estimate","bounded estimate required for "..metric)
        end
        ceilings[metric]=math.min(ceilings[metric] or math.huge,amount,limit or math.huge)
        return true
      end
      for metric,limit in pairs(obligations.limits) do
        local valid,why=require_bound(metric,limit); if valid~=true then return nil,why end
      end
      for _,quota in ipairs(obligations.quotas) do
        local valid,why=require_bound(quota.metric); if valid~=true then return nil,why end
      end
      if #obligations.quotas>0 or next(obligations.limits) then
        if not p.state.ledger then return nil,failure('quota_unavailable','quota ledger required') end
        if ledger and ledger~=p.state.ledger then return nil,failure('quota_authority','multiple quota ledgers are unsupported') end
        ledger=p.state.ledger
        accountant=accountant or p.state
        for metric,amount in pairs(p.estimate) do estimate[metric]=math.max(estimate[metric] or 0,amount) end
        for _,scope in ipairs(require("policy").describe(p.state.policy).scopes) do
          if seen[scope.id] and not equal(seen[scope.id],scope) then
            return nil,failure("policy_conflict","conflicting revisions of inherited scope "..scope.id)
          end
          if not seen[scope.id] then scopes[#scopes+1]=scope; seen[scope.id]=scope end
        end
      end
    end
    for metric,amount in pairs(ceilings) do estimate[metric]=amount end
    local current_descriptor=binding.resolve(name)
    if not current_descriptor then return nil,failure("capability_changed","capability removed during admission") end
    for _,field in ipairs({"id","version","effect","declared_effect","_entry","_runner","_body","_resources"}) do
      if descriptor[field]~=current_descriptor[field] then
        return nil,failure("capability_changed","capability changed during admission")
      end
    end
    if ledger then
      if blocked_ledgers[ledger] then return nil,failure("quota_uncertain","quota authority requires accounting recovery") end
      local combined,ce=require("policy").compile(scopes)
      if not combined then return nil,failure("policy_conflict",ce) end
      local reservation_id=options.operation_id and not options.reconcile and not options.reuse and options.operation_id or id
      receipt.reservation_id=reservation_id
      local receipt,re=ledger:reserve(combined,reservation_id,estimate)
      if not receipt then return nil,re end
      if receipt.replayed then return nil,failure('replayed','reservation already exists; recovery required') end
      reservations[1]={ledger=ledger,id=receipt.id,state=accountant}
    end
    -- Trusted bounded adapters must enforce every supplied ceiling at the
    -- provider boundary; estimates are reservations, never enforcement alone.
    local admission_event,admission_error=evidence.append{run_id=span.run_id,step_id=span.step_id,parent_id=id,correlation_id=id,
      kind="invocation.admitted",payload={decision="allow",policy_revisions=revisions,descriptor={id=descriptor.id,version=descriptor.version,target=descriptor.target,effect=descriptor.effect},ceilings=ceilings}}
    if not admission_event and admission_error~="evidence_disabled" and evidence.status().failure_policy=="stop" then return nil,failure("evidence_unavailable","Durable admission could not be recorded") end
    local scope_live=pcall(function()evidence.assert_scope(span.scope);evidence.assert_run(span.run_id)end)
    if not scope_live then return nil,failure('retention_scope_unavailable','Evidence scope is unavailable') end
    if ((not admission_event and admission_error~='evidence_disabled') or (not span.event_id and span.error~='evidence_disabled')) and descriptor.effect~='pure' then
      return nil,failure('evidence_unavailable','Degraded observation permits only pure computation')
    end
    receipt.dispatched=true
    approved_calls[k]=interactive_approved==true or nil
    approvals[k]=approval
    local value,metadata = (options.runner or binding.dispatch)(name,args,
      {invocation_id=id,operation_id=options.operation_id or id,ceilings=copy(ceilings),target=descriptor.target,approval=copy(approval)})
    approved_calls[k],approvals[k]=prior_approved,prior_approval
    if binding.execution_receipts then
      execution_meta=metadata or {status="succeeded"}
      receipt.usage=copy(execution_meta.usage or {})
      receipt.artifacts=copy(execution_meta.artifacts)
      receipt.execution=copy(execution_meta.receipt)
      receipt.status=execution_meta.status
      -- Retain authoritative usage before validating user output. A throwing
      -- validator (including an enclosing debug hook) exits through this gate's
      -- existing exception cleanup, which still settles the retained usage.
      if receipt.status=="succeeded" and descriptor.validate_output then
        local valid,why=descriptor.validate_output(value)
        if valid~=true then
          receipt.status="failed"; execution_meta.status="failed"
          execution_meta.error=failure("output_validation",why)
        end
      end
      for metric,ceiling in pairs(ceilings) do
        local actual=receipt.usage[metric]
        if receipt.status=="succeeded" and actual==nil then
          return nil,failure("usage_missing","adapter omitted actual usage for "..metric)
        end
        if actual and actual>ceiling then return nil,failure("quota_overrun","adapter exceeded enforced ceiling for "..metric) end
      end
      if receipt.status~="succeeded" then
        local e=execution_meta.error or {}
        return nil,failure(e.code or receipt.status,e.message or receipt.status)
      end
    end
    if options.legacy_string then value=(binding.format_result or tostring)(value) end
    if type(value)=='string' and value:find('^Tool error:') then
      return nil,failure(value:match('^Tool error: %[(.-)%]') or 'runtime_error',value)
    end
    return value
  end)
  -- Cleanup runs outside the caller's hook: an exhausted outer budget must not
  -- interrupt context restoration, settlement or the terminal notification.
  local hook,mask,count = debug.gethook(); debug.sethook()
  if not ok then raised=result; err=failure('runtime_error',result); result=nil end
  if err then
    local effect=dispatched_descriptor and dispatched_descriptor.effect
    local uncertain=receipt.dispatched and (effect=="write" or effect=="unknown")
      and not (execution_meta and execution_meta.effect_disproven==true)
    receipt.status=uncertain and "uncertain" or (execution_meta and execution_meta.status=="cancelled" and "cancelled" or "failed")
    if execution_meta and execution_meta.status=="uncertain" then receipt.status="uncertain" end
  else receipt.status="succeeded" end
  for _,r in ipairs(reservations) do
    local settled, receipt, se = pcall(function()
      local actual=execution_meta and receipt.usage or (r.state.actual and r.state.actual(name,args,result,err) or {})
      return r.ledger:settle(r.id,actual,receipt.status=="uncertain" and "uncertain" or (err and 'failure' or 'success'))
    end)
    if not settled or not receipt or receipt.overrun then
      blocked_ledgers[r.ledger]=true
      err=failure('quota_settlement',not settled and receipt or se and se.message or 'quota overrun'); result=nil
    end
  end
  if err and (err.code=="usage_missing" or err.code=="quota_overrun") then
    for _,r in ipairs(reservations) do blocked_ledgers[r.ledger]=true end
  end
  if err and receipt.status=="succeeded" then
    local effect=dispatched_descriptor and dispatched_descriptor.effect
    receipt.status=receipt.dispatched and (effect=="write" or effect=="unknown") and "uncertain" or "failed"
  end
  if perm.GATED[name] and bog and bog.telemetry then
    local aid=bog.sched and bog.sched.current and bog.sched.current()
    local rec=aid and bog.thread and bog.thread.live_recs and bog.thread.live_recs[aid]
    pcall(bog.telemetry.decision,{run_id=rec and rec.run_id or aid,agent_id=aid},
      -- Only a permission refusal is a "deny". Any other failure (tool not
      -- found, runtime error, quota) happened to an ALLOWED call; logging it
      -- as a denial made failed runs look like permission trouble.
      {tool=name,decision=(err and err.code=="permission_error") and "deny" or "allow",
       error=err and err.code or nil,invocation_id=id})
  end
  -- Credentials in the output are redacted here, before the evidence record,
  -- the tool:result observers and the transcript all see it: this is the one
  -- point every tool result (bash, read, MCP, generated) passes through. Only
  -- tool registry calls; a control route's response is the operator's own and
  -- may carry a token shown once on purpose.
  if options.registry==nil or options.registry==loaded_tools then
    local secretscan=require('secretscan')
    local redacted=0
    if result~=nil then result,redacted=secretscan.redact_value(result) end
    if err and type(err.message)=='string' then
      local n; err.message,n=secretscan.redact(err.message); redacted=redacted+n
    end
    if redacted>0 then
      pcall(events.emit,'tool:redacted',{session=session_id,name=name,invocation_id=id,count=redacted})
    end
  end
  local terminal_event,capture_error=evidence.finish(span,{result=result,result_type=type(result),error=err,receipt=receipt,
    policy={decision=receipt.dispatched and "admitted" or "not_dispatched",revisions=revisions}})
  receipt.evidence={run_id=span.run_id,start_event_id=span.event_id,terminal_event_id=terminal_event,
    coverage=span.event_id and terminal_event and "observed" or "incomplete",error=capture_error or span.error}
  -- The account is who the call is charged to: an explicit host account (its
  -- own, or the one the enclosing call or with_correlation has), else the
  -- running agent, else the session. Control routes log their observed
  -- summary, never the raw HTTP request (same rule as tool:before), and an
  -- operator route logs no response: it may carry a token shown once on purpose.
  local agent=bog and bog.sched and bog.sched.current and bog.sched.current()
  local log_binding=bindings[options.registry or loaded_tools or false]
  local operator_route=log_binding~=nil and log_binding.operator
  invocation_log.record{invocation_id=id,run_id=span.run_id,scope=span.scope,
    parent_id=prior_evidence and prior_evidence.invocation_id or correlation.parent_id,
    call_path=call_path,name=tostring(name),account=options.account or (prior_evidence and prior_evidence.account) or agent or session_id,
    session=session_id,args=observed_input,result=(not operator_route) and result or nil,status=receipt.status,error_code=err and err.code,
    started_at=started_at,duration_ns=evidence.now()-span.started}
  if ospan then
    otlp.finish(ospan,{['boggart.status']=receipt.status and tostring(receipt.status) or nil,
      ['boggart.dispatched']=receipt.dispatched==true,['error.type']=err and err.code and tostring(err.code) or nil},
      err and tostring(err.code or 'error') or nil)
  end
  evidence_active[k]=prior_evidence
  approved_calls[k],approvals[k]=prior_approved,prior_approval
  -- Terminal observers keep the call's authority. A failed/budget-exhausted
  -- invocation cannot launch fresh effects while delivering its terminal record.
  local terminal={}; contexts[terminal]={parent=active[k] or context,state={mode="auto",guards=false,rules={}},blocked=err~=nil}
  active[k]=terminal
  if not err then debug.sethook(hook,mask,count) end
  local observed, observation_error = pcall(events.emit,'tool:after',
    {session=session_id,name=name,invocation_id=id,policy_revisions=revisions,error=err~=nil,code=err and err.code,status=receipt.status,dispatched=receipt.dispatched,bytes=type(result)=='string' and #result or 0})
  -- The result itself, bounded, for observers that show it (a remote console).
  -- Only tool registry calls: control-route invocations ride the same gate but
  -- are not tool results. Built only when someone is subscribed.
  if observed and (options.registry==nil or options.registry==loaded_tools) and events.any('tool:result') then
    observed, observation_error = pcall(events.emit,'tool:result',function()
      local preview,bytes,truncated=result_preview(result,err)
      -- bash results start [exit=N]: the exit code on its own (BMUX-223)
      local exit_code=name=='bash' and type(result)=='string' and tonumber(result:match('^%[exit=(%-?%d+)')) or nil
      return {session=session_id,invocation_id=id,name=name,ok=err==nil,preview=preview,bytes=bytes,truncated=truncated,exit_code=exit_code}
    end)
  end
  debug.sethook()
  active[k]=old
  debug.sethook(hook,mask,count)
  if not ok then
    -- Preserve BRAIN-14's sticky enclosing hook failure across tools.run's adapter.
    if entry_hook then
      if old==nil and type(raised)=='table' and raised.error~=nil then error(raised.error,0) end
      error(raised,0)
    end
  end
  if not observed then error(observation_error,0) end
  return result,err,receipt
end
-- A <=2KB, UTF-8-safe preview of a result (or the failure), plus its full size.
local PREVIEW_MAX=2048
result_preview=function(result,err)
  local text
  if err then text=tostring(err.message or err.code or 'error')
  elseif type(result)=='string' then text=result
  elseif result==nil then text=''
  else
    local ok,encoded=pcall(require('json').encode,result)
    text=ok and encoded or tostring(result)
  end
  local bytes=#text
  if bytes<=PREVIEW_MAX then return text,bytes,false end
  local stop=PREVIEW_MAX+1
  while stop>1 and (text:byte(stop) or 0)>=128 and text:byte(stop)<192 do stop=stop-1 end
  return text:sub(1,stop-1),bytes,true
end
M.result_preview=result_preview
function M.string(context,name,args,options)
  local legacy={}; for k,v in pairs(options or {}) do legacy[k]=v end
  legacy.legacy_string=true
  local result,err=M.call(context,name,args,legacy)
  if err then
    if err.message:find('^Tool error:') then return err.message end
    return 'Tool error: ['..err.code..'] '..err.message
  end
  return result
end
return M
