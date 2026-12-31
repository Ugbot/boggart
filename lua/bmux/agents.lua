-- Server agent owners. Native terminals/channels and the common Fleet execute.
local uv=require 'uv';local json=require 'json';local Shape=require 'bmux.agentcommands'
local Ask=require 'askdiff';local Fleet=require 'fleet'
local M={};local Host={};Host.__index=Host
local ended={exited=true,failed=true,stopped=true}
local function fail(status,message)return nil,{status=status,message=message}end
-- a thread agent's lease (BMUX-142): held for the agent's pid, renewed well
-- inside its time to live, dropped the moment the agent ends
M.LEASE_TTL=30
-- git state of the agents' directories (BMUX-44) is watched only while
-- somebody reads the roster: dropped this long after the last ask
M.GIT_IDLE_MS=60000
-- bytes of approval diffs one snapshot carries in all (BMUX-157)
M.PREVIEW_BUDGET=1024*1024
local thread_status={bad_request=400,not_found=404,conflict=409,forbidden=403}
local function directory(path)local info=path and uv.fs_stat(path);return info and info.type=='directory'end
-- argv(b, thread) -> the arguments a launch runs with. Literal args win; a
-- Boggart default profile gets --tui, the model and effort asked for, and
-- the session to resume: the one asked for, else the thread's. A Claude Code or
-- Codex default profile starts with this server's code mode registered
-- (M.code_mode_args), when `executable` is a boggart it can name.
function M.argv(b,thread,executable)
  if b.args~=nil then return b.args end
  if b.provider~='boggart'then return M.code_mode_args(b,executable)or {}end
  local args={'--tui'}
  if b.model then args[#args+1]='--model';args[#args+1]=b.model end
  if b.effort then args[#args+1]='--effort';args[#args+1]=b.effort end
  local resume=b.resume_id or thread and thread.session_id
  if resume then args[#args+1]='--resume';args[#args+1]=tostring(resume)end
  return args
end
-- The options that give claude or codex the `boggart-code` MCP server for one
-- session, leaving their own configuration alone (BBONE-176). They name a
-- program and no secret: it finds its pane and gets its token itself
-- (lua/mcppane.lua). nil for another program, and for one in the OS jail,
-- which this server's tools are outside of.
M.PANE_ENV={'BOGGART_SOCKET','BOGGART_PANE_ID','BOGGART_PANE_TOKEN','BOGGART_SERVE_SOCKET','BOGGART_SERVE_URL'}
function M.code_mode_args(b,executable)
  local name=executable and executable:match('([^/\\]+)$')
  if name~='boggart'or b.sandbox or b.structured or type(b.cmd)~='string'or b.cmd:match('([^/]+)$')~=b.provider then return nil end
  local args={'mcp','--code-mode','--pane'}
  if b.provider=='claude'then
    return {'--mcp-config',json.encode{mcpServers={['boggart-code']={command=executable,args=args}}}}
  elseif b.provider=='codex'then
    -- Codex gives an MCP server only the variables its config names, and gives
    -- up on a call before exec's longest hold (30 s) unless told otherwise
    local key='mcp_servers.boggart-code.'
    return {'-c',key..'command='..json.encode(executable),'-c',key..'args='..json.encode(args),
      '-c',key..'env_vars='..json.encode(M.PANE_ENV),'-c',key..'tool_timeout_sec=60'}
  end
end
local function safe(value,limit)
  if type(value)~='string'then return nil end
  if not utf8.len(value)then return '(invalid UTF-8)'end
  if #value>limit then
    local stop=limit+1
    while stop>1 and (value:byte(stop)or 0)>=128 and value:byte(stop)<192 do stop=stop-1 end
    value=value:sub(1,stop-1)
  end
  return value:gsub('[%z\1-\31\127]',' ')
end
function M.new(terminals,server,host_id,opts)
  opts=opts or {}
  local self=setmetatable({terminals=terminals,server=server,host_id=host_id,
    registry=opts.registry or require('fleet').default,sessions={},revision=0,dirty=true,
    executable=opts.executable or uv.exepath(),git_cwds={},channel='fleet:'..host_id,
    receipts=require('bmux.receipts').new(opts.max_clients)},Host)
  self.async=uv.new_async(function()self:_broadcast()end);self.async:unref()
  -- an idle agent sends nothing, so its thread lease is renewed on a clock
  self.lease_timer=uv.new_timer();self.lease_timer:unref()
  local every=math.max(1,math.floor(M.LEASE_TTL*1000/3))
  self.lease_timer:start(every,every,function()self:_renew_leases();self:_git_idle()end)
  self.registry:watch(self.channel,function()self:_changed()end)
  return self
end
function Host:_changed()
  if self.closed then return end
  self.dirty=true
  if self.server:clients(self.channel)>0 then self.async:send()end
end
-- The git state of a live agent's cwd, one watch per repository (lua/gitwatch.lua);
-- nil outside a repository and until the first read, whose end is a change.
-- Where a sandboxed agent works, git is read inside a sandbox too: the agent
-- can change the repository's config while git is reading it.
local function read_only_jail(cwd)
  local jail=require 'jail'
  local prof=jail.backend()and jail.policy({mode='read-only',network='deny'},cwd)
  return prof and jail.argv(prof,{})or nil
end
function Host:_git(rec)
  if type(rec.cwd)~='string'or ended[rec.state]or rec.retired then return nil end
  self.git=self.git or require('gitwatch').new{on_change=function()self:_changed()end}
  self.git_cwds[rec.cwd]=true
  local owner=self:_session(rec)
  local jailed=owner and (owner.structured or owner.sandbox and owner.sandbox.mode~='off')
  local g=self.git:get(rec.cwd,jailed and read_only_jail(rec.cwd)or nil);if not g then return nil end
  return {branch=safe(g.branch or g.detached and g.head and g.head:sub(1,8),256),detached=g.detached or nil,dirty=g.dirty,files=g.files,
    added=g.added or 0,removed=g.removed or 0,ahead=g.ahead,behind=g.behind}
end
function Host:_git_idle()
  if not self.git or self.server:clients(self.channel)>0 or uv.now()-self.asked<M.GIT_IDLE_MS then return end
  self.git:close();self.git=nil;self.dirty=true
end
-- a worker shares its TUI's; a teammate in a pane of its own (rec.manual) does not
function Host:_session(rec)return self.sessions[rec.id]or not rec.manual and self.sessions[rec.parent]or nil end
-- Is process `pid` the client this server started in `entry` with its code mode
-- registered? One that client starts in the same pane is not.
function Host:code_client(entry,pid)
  for _,s in pairs(self.sessions)do
    if s.entry==entry then return s.code_mode==true and pid~=nil and self.terminals:status(entry).pid==pid end
  end
  return false
end
function Host:_release_lease(s)
  if s.lease_pid then pcall(require('threadstore').release,s.thread_id,s.lease_pid);s.lease_pid=nil end
end
function Host:_renew_leases()
  if self.closed then return end
  for _,s in pairs(self.sessions)do
    if s.lease_pid then pcall(require('threadstore').lease,s.thread_id,s.lease_pid,M.LEASE_TTL)end
  end
end
-- The thread a launch works in (BMUX-142): a new managed worktree, or an
-- existing thread that is still open and still has its directory.
function Host:_thread(b)
  local TS=require('threadstore')
  if b.worktree then
    local w=b.worktree
    local row,code,why=require('threadops').open{repo=w.repo or uv.cwd(),base=w.base,branch=w.branch,
      title=b.title or b.name or b.provider,model=b.model}
    if not row then return fail(thread_status[code]or 500,tostring(why or code))end
    return TS.get(row.id),true
  end
  local row=TS.get(b.thread_id)
  if not row then return fail(404,'unknown thread')end
  if row.state=='removed'or row.state=='archived'then return fail(409,'thread is '..row.state)end
  if not directory(row.cwd)then return fail(409,"the thread's directory is gone")end
  return row
end
-- A thread's live agent on this server, newest first: the target of the
-- stable alias thread:<id> (BMUX-143), which outlives agent ids and restarts.
function Host:_by_thread(tid)
  local found
  for _,id in ipairs(self.registry.order)do
    local rec=self.registry.agents[id]
    if rec and rec.thread_id==tid and (not found or ended[found.state]or not ended[rec.state])then found=rec end
  end
  return found
end
-- An approval as a client reads it, its diff at most `limit` encoded bytes
-- (BMUX-157). A structured agent's request comes straight from its provider,
-- so it is cleaned and capped here like the ones the agent channel checked.
function Host:_ask(q,limit)
  return {id=safe(q.id,128),kind='approval',name=safe(q.name,256),summary=safe(q.summary,2048),
    diff=Ask.cap(q.diff,limit),input_preview=type(q.input_preview)=='string'and Ask.input(q.input_preview)or nil}
end
-- request(id) -> the whole approval request a row is waiting on (GET
-- /fleet/agents/:id/request); /fleet itself carries only a preview.
function Host:request(id)
  if self.closed then return fail(503,'Fleet host is closed')end
  local rec=self.registry.agents[id]or self.registry:source_row(id)
  if not rec or rec.fleet_remote then return fail(404,'unknown Fleet agent')end
  if type(rec.request)~='table'then return fail(404,'the agent has no pending approval')end
  return {agent_id=rec.id,generation=rec.generation or 1,request=self:_ask(rec.request,Ask.FULL)}
end
function Host:_record(rec)
  local out={id=rec.id,generation=rec.generation or 1,provider=safe(rec.provider,128)or 'boggart',
    name=safe(rec.name or rec.kind,256)or 'agent',state=safe(rec.state,128)or 'unknown',
    activity=safe(rec.activity,256)or '',capabilities={}}
  for _,k in ipairs{'cwd','model','error','branch'}do if type(rec[k])=='string'then out[k]=safe(rec[k],k=='cwd'and 4096 or 1024)end end
  for _,k in ipairs{'pid','exit_status','term_signal','bytes','session_id','input_revision','draft_bytes','worker_incarnation'}do
    if Shape.integer(rec[k],k=='exit_status'and -1 or 0)then out[k]=rec[k]end
  end
  if type(rec.parent)=='string'or type(rec.parent)=='number'then out.parent=rec.parent end
  -- the pane's OSC signals (BMUX-318), for a remote roster
  if type(rec.title)=='string'then out.title=safe(rec.title,256)end
  for _,k in ipairs{'bells','notifications'}do if Shape.integer(rec[k],0)then out[k]=rec[k]end end
  if type(rec.notification)=='table'then
    out.notification={title=safe(rec.notification.title,256),body=safe(rec.notification.body,1024)}
  end
  if rec.attention==true then out.attention=true end
  local okt,tid=pcall(require('roster').record_thread,rec)
  -- the row's one attention state (BMUX-41): an inbox item for its thread
  -- counts, and one for no thread is the serve row's
  local waits=self.asking or {}
  out.attention_state=Fleet.attention_state(rec,okt and tid~=nil and waits[tid]
    or rec.source=='serve'and rec.state=='running'and waits[false]or false)
  -- a worker's transcript tail (BMUX-57), for its team pane
  if type(rec.tail)=='table'and #rec.tail>0 and require('agentcontrol').tail(rec.tail)then
    out.tail={};for i,line in ipairs(rec.tail)do out.tail[i]=line end
  end
  -- the row's estimated spend so far, sub-agents included (BMUX-338)
  if require('agentcontrol').usd(rec.cost_usd)then out.cost_usd=rec.cost_usd end
  -- only the server's own agents: a source row's cwd may be another host's
  if self.registry.agents[rec.id]==rec then out.git=self:_git(rec)end
  -- found in a pane's foreground, not registered (BMUX-337)
  if rec.discovered==true then out.discovered=true end
  -- the one roster (BMUX-161, lua/roster.lua): which source the row is from,
  -- the thread it works in (stable across a relaunch of the same session) and
  -- its parent's thread
  out.source=safe(rec.source,64)or 'fleet'
  if okt and type(tid)=='string'then out.thread_id=safe(tid,256)end
  if type(rec.parent_id)=='string'then out.parent_id=safe(rec.parent_id,256)end
  local owner=self:_session(rec)
  if type(rec.provider_session)=='string'then out.provider_session=safe(rec.provider_session,256)end
  if owner and owner.sandbox then out.sandbox={mode=owner.sandbox.mode,network=owner.sandbox.network}end
  if owner and owner.structured then
    out.structured=true
    for _,action in ipairs{'stop','prompt','interrupt','approve'}do out.capabilities[action]=rec.capabilities[action]==true end
    if not Shape.integer(out.input_revision,0)then out.capabilities.prompt=false end
  elseif owner and owner.entry then
    out.terminal_id=owner.entry.id;out.terminal_generation=owner.entry.generation
    for _,action in ipairs{'stop','prompt','interrupt','approve'}do out.capabilities[action]=rec.capabilities[action]==true end
  elseif rec.attached and not rec.retired then
    -- a TUI started by hand in a pane (BMUX-162, lua/manualfleet.lua): its
    -- pane to focus, and the control its agent channel reports
    if type(rec.terminal_id)=='string' and Shape.integer(rec.terminal_generation,1)then
      out.terminal_id=rec.terminal_id;out.terminal_generation=rec.terminal_generation
    else
      -- one with no pane (Studio's embedded agent view) is controlled through
      -- this server's command route like a structured agent; clients refuse
      -- a capability with neither a terminal nor that mark
      out.structured=true
    end
    for _,action in ipairs{'prompt','interrupt','approve'}do out.capabilities[action]=rec.capabilities[action]==true end
    if not Shape.integer(out.input_revision,0)then out.capabilities.prompt=false end
  elseif rec.manual and type(rec.terminal_id)=='string' and Shape.integer(rec.terminal_generation,1) and not rec.retired then
    -- a wrapped agent in a server pane (BMUX-179): clients focus its terminal;
    -- no control capability comes with it
    -- but the Stop of a teammate, whose terminal this server opened
    out.terminal_id=rec.terminal_id;out.terminal_generation=rec.terminal_generation
    if rec.capabilities.stop then out.capabilities.stop=true end
  elseif not rec.fleet_remote and self.registry.agents[rec.id]~=rec then
    -- a row a source lists (registry:set_source) whose owner takes commands
    -- (BBONE-205): it offers what its row says it can do and the owner can
    -- run, and like a structured agent it is controlled through this
    -- server's command route, which hands the command to the owner
    local so=self.registry:source_owner(rec)
    if so and type(rec.capabilities)=='table'then
      local any=false
      for _,action in ipairs{'stop','prompt','interrupt','approve','resume'}do
        if rec.capabilities[action]==true and(type(so[action])=='function'or type(so.command)=='function')then
          out.capabilities[action]=true;any=true
        end
      end
      if out.capabilities.prompt and not Shape.integer(out.input_revision,0)then out.capabilities.prompt=false end
      if any then out.structured=true end
    end
  end
  -- a saved agent a restart brought back (BMUX-335) can be resumed under its id
  if owner and owner.recipe and owner.rec==rec and(ended[rec.state]or rec.retired)then out.capabilities.resume=true end
  -- what a stopped thread waits on, and since when (BSWARM-45)
  if type(rec.wait)=='table'then
    out.wait={kind=safe(rec.wait.kind,32),since=Shape.integer(rec.wait.since,0)and rec.wait.since or nil,reason=safe(rec.wait.reason,64)}
  end
  if require('bmux.fleetremove').offered(self.registry,rec)then out.capabilities.remove=true end
  if type(rec.request)=='table'then
    out.request=self:_ask(rec.request,Ask.PREVIEW)
  end
  local function answer(r)return {id=safe(r.id,128),accepted=r.accepted==true,error=safe(r.error,1024)}end
  if type(rec.control_result)=='table'then out.control_result=answer(rec.control_result)end
  if #(rec.control_results or {})>1 then
    out.control_results={};for i,r in ipairs(rec.control_results)do out.control_results[i]=answer(r)end
  end
  return out
end
function Host:encoded()
  if self.closed then return fail(503,'Fleet host is closed')end
  -- roster sources (serve, swarm, registered) are read fresh on every ask;
  -- the revision moves only when what they list changes
  if next(self.registry.sources)then self.dirty=true end
  self.asked=uv.now()
  if self.dirty then
    local agents={};local previews=0;self.asking=require('approvals').asking();self.git_cwds={}
    -- the server's own agents first, then the roster sources' rows (serve,
    -- swarm, registered: BMUX-161), so a row's place in the list does not
    -- move when a sub-agent starts or ends
    local own,sourced={},{}
    for _,rec in ipairs(self.registry:records())do
      if self.registry.agents[rec.id]==rec then own[#own+1]=rec else sourced[#sourced+1]=rec end
    end
    for _,rec in ipairs(sourced)do own[#own+1]=rec end
    for _,rec in ipairs(own)do
      -- Imported client presentation must never be reflected back as another
      -- server-owned agent (especially when a client joins its own host).
      if not rec.fleet_remote then
      if #agents>=1024 then self.error={status=413,message='Fleet snapshot record limit exceeded'};self.dirty=false;return nil,self.error end
      local row=self:_record(rec);agents[#agents+1]=row
      -- a roster full of waiting agents must not push the snapshot over its
      -- byte limit: past the budget a row keeps its summary, and its hunk is
      -- read from /fleet/agents/:id/request
      if row.request and row.request.diff then
        local size=#json.encode(row.request.diff)
        if previews+size>M.PREVIEW_BUDGET then row.request.diff=nil else previews=previews+size end
      end
      end
    end
    if self.git then for _,cwd in ipairs(self.git:tracked())do if not self.git_cwds[cwd]then self.git:forget(cwd)end end end
    local fingerprint=json.encode(agents[1]and agents or json.array)
    if #fingerprint>4*1024*1024-512 then
      self.error={status=413,message='Fleet snapshot byte limit exceeded'};self.dirty=false;return nil,self.error
    end
    if fingerprint~=self.fingerprint then
      if self.fingerprint then self.revision=self.revision+1 end
      self.fingerprint=fingerprint
      self.body=json.encode{v=1,host_id=self.host_id,revision=self.revision,agents=agents[1]and agents or json.array}
    end
    self.dirty=false;self.error=nil
  end
  if self.error then return nil,self.error end
  return self.body
end
function Host:snapshot()
  local body,why=self:encoded();if not body then return nil,why end;return json.decode(body)
end
function Host:_broadcast()
  if self.closed then return end
  local body=self:encoded()
  if not body then self.server:close_streams(self.channel);return end
  if self.broadcasted~=self.revision then
    self.server:broadcast('message',body,self.channel);self.broadcasted=self.revision
  end
end
function Host:_release_observation(s)
  if s.entry and self.terminals.entries[s.entry.id]==s.entry then self.terminals:observe(s.entry,'fleet',nil)end
  if s.control then s.control.channel:watch(nil);s.control.channel:close()end
end
function Host:_prune()
  for id,s in pairs(self.sessions)do if self.registry.agents[id]~=s.rec then
    if s.structured and not s.structured.closed then s.structured:stop()end
    self:_release_observation(s);self:_release_lease(s);if s.workers then s.workers:close('owning Fleet row retired',true)end;self.sessions[id]=nil
  end end
end
function Host:_refresh(s)
  if self.closed then return end
  if not s.entry then return end
  if self.registry.agents[s.rec.id]~=s.rec then self:_prune();return end
  local fields={}
  if s.control then
    for _=1,2 do
      local semantic=s.control:poll()
      if semantic then
        if s.workers then
          local applied,why=s.workers:apply(semantic.workers,semantic.worker_results)
          if not applied then semantic=s.control:fail(why)end
        end
        for k,v in pairs(semantic)do fields[k]=v end
      end
      if s.control.channel:state().received_frames==0 or s.control.error then break end
    end
    if s.control.error then s.workers:unreachable(s.control.error);s.control.channel:watch(nil)end
  end
  local p=self.terminals:status(s.entry)
  fields.state=s.entry.closed and (ended[p.state]and p.state or 'stopped')
    or ended[p.state]and p.state or s.control and s.control.status and s.control.status.state or 'alive'
  fields.pid=p.pid;fields.bytes=p.bytes;fields.exit_status=p.exit_status;fields.term_signal=p.term_signal
  fields.activity=ended[fields.state]and 'process '..fields.state or fields.activity
    or (s.control and s.control.status and fields.state or 'process alive; agent activity unknown')
  if p.error then fields.error=p.error end
  -- The pane's OSC title, bells and notifications (BMUX-318). A new bell or
  -- notification asks for attention the way a provider hook does; focusing
  -- the row clears it (lua/fleet.lua).
  if s.entry.term then
    local signals=self.terminals:signals(s.entry)
    fields.title=signals.title;fields.bells=signals.bells;fields.notifications=signals.notifications
    if signals.notification then
      local n=signals.notification;fields.notification={title=n.title,body=n.body,urgency=n.urgency}
    end
    local rec=s.rec
    -- a finished command (OSC 133) is something to look at, not a reason to
    -- interrupt: the row turns unread and no OS notification goes out
    if signals.commands>(rec.commands or 0)then fields.commands=signals.commands;fields.unread=true end
    if signals.bells>(rec.bells or 0)or signals.notifications>(rec.notifications or 0)then
      fields.attention=true;fields.reported_event=signals.notifications>(rec.notifications or 0)and 'notification'or 'bell'
      fields.reported_at='signal:'..signals.seq
    end
  end
  self.registry:update(s.rec.id,s.rec.generation,fields)
  -- the session the agent runs is its thread's (BMUX-142): sessions are made
  -- lazily inside the TUI, so the row learns it from the agent's report
  if s.thread_id and Shape.integer(fields.session_id)and fields.session_id~=s.bound_session then
    local TS=require('threadstore');local row=TS.get(s.thread_id)
    if row and row.session_id~=fields.session_id then pcall(TS.set,s.thread_id,{session_id=fields.session_id})end
    s.bound_session=fields.session_id
  end
  if ended[fields.state]then
    if s.workers then s.workers:close('owning TUI '..fields.state)end
    self:_release_observation(s);self:_release_lease(s)
  end
  self:_changed()
end
-- A structured foreign agent (BMUX-182): no terminal; lua/bmux/structured.lua
-- owns the process and its JSON stream.
function Host:_launch_structured(b)
  local cwd=b.cwd or uv.cwd()
  local info=uv.fs_stat(cwd)
  if not info or info.type~='directory'then return fail(400,'agent working directory does not exist')end
  local registered,rec=pcall(self.registry.register,self.registry,{provider=b.provider,name=b.name or b.provider,cwd=cwd,
    identity=b.identity})
  if not registered then return fail(503,'Fleet capacity reached')end
  local adapter=require('bmux.structured').new{provider=b.provider,cwd=cwd,mode=b.mode,cmd=b.cmd,session=b.session,
    model=b.model,cost_usd=b.cost_usd,
    registry=self.registry,rec=rec,changed=function()self:_changed()end}
  -- its resume recipe from the start (BMUX-335): once it stops or ends, the
  -- same row resumes its provider session without waiting for a restart
  local s={rec=rec,structured=adapter,recipe={structured=true,provider=b.provider,cwd=cwd,mode=adapter:mode(),session=b.session}}
  self.sessions[rec.id]=s
  self.registry:bind(rec.id,rec.generation,{evictable_history=true,
    stop=function()return adapter:stop()end,
    prompt=function(r,payload)return adapter:prompt(r,payload)end,
    interrupt=function()return adapter:interrupt()end,
    approve=function(_,payload)return adapter:approve(payload)end})
  local ok,why=adapter:start()
  if not ok then
    adapter.closed=true;self.registry:retire(rec.id,rec.generation,'failed',why)
    return fail(502,tostring(why))
  end
  self:_changed()
  return {agent_id=rec.id,generation=rec.generation,structured=true}
end
function Host:_launch(b)
  self:_prune()
  if b.structured then return self:_launch_structured(b)end
  local function live(s)return s.entry and not s.entry.frozen and not ended[s.rec.state]and not s.entry.closed end
  if b.resume_id then for _,s in pairs(self.sessions)do
    if live(s)and s.rec.provider=='boggart'and tostring(s.rec.session_id)==tostring(b.resume_id)then
      return {agent_id=s.rec.id,generation=s.rec.generation,terminal_id=s.entry.id,terminal_generation=s.entry.generation,reused=true}
    end
  end end
  -- one live agent per thread: a second launch on it is the first agent
  if b.thread_id then for _,s in pairs(self.sessions)do
    if live(s)and s.thread_id==b.thread_id then
      return {agent_id=s.rec.id,generation=s.rec.generation,terminal_id=s.entry.id,terminal_generation=s.entry.generation,
        thread_id=s.thread_id,reused=true}
    end
  end end
  local command=b.cmd or self.executable
  local executable_name=command:match('([^/\\]+)$')
  if b.provider=='boggart'and not b.cmd and executable_name~='boggart'and executable_name~='boggart.exe'then return fail(503,'Boggart CLI path must be configured on this host')end
  local thread,created
  if b.worktree or b.thread_id then
    local why;thread,why=self:_thread(b);if not thread then return nil,why end
    created=why==true
    local other=require('threadstore').lease_other(thread.id)
    if other then return fail(409,('thread %s is leased by pid %s on %s'):format(thread.id,tostring(other.owner_pid),tostring(other.owner_host)))end
  end
  -- a launch that made its worktree takes it back when nothing ran in it
  local function undo()if created then pcall(require('threadstore').discard,thread.id)end end
  local cwd=thread and thread.cwd or b.cwd
  local args=M.argv(b,thread,self.executable)
  -- An agent in the OS jail (BSWARM-36): its terminal's program is started
  -- through `boggart jail`, so it and everything it runs write only to its
  -- own working tree (and, for a Boggart agent, its data dir), never into
  -- another thread's worktree. A Boggart agent is also told its mode, in its
  -- environment whatever arguments it was launched with, so its own bash tool
  -- applies the same policy to what the model runs. On macOS that is all there
  -- is for this host's own Boggart: a sandbox cannot be started in a sandbox
  -- there, so an agent put in one could run no command at all. A launch that
  -- names a program or arguments is any program, whatever provider it says.
  local sandbox
  if b.sandbox then
    local jcwd=cwd or uv.cwd()
    local sb={}
    for k,v in pairs(b.sandbox)do sb[k]=v end
    local mode=sb.mode or 'workspace-write'
    if mode=='workspace-write'and sb.write_roots==nil then
      local jail=require 'jail'
      local roots={jcwd}
      for _,g in ipairs(jail.git_roots(jcwd))do roots[#roots+1]=g end
      if b.provider=='boggart'then
        local home=os.getenv('BOGGART_HOME')or (rawget(_G,'bog')and bog.userdir)
        if type(home)=='string'and home:sub(1,1)=='/'then roots[#roots+1]=home end
      end
      sb.write_roots=roots
      if sb.tmp==nil then sb.tmp=true end
    end
    local prof,info=require('jail').policy(sb,jcwd)
    if not prof and info then undo();return fail(400,tostring(info))end
    local own=prof and b.provider=='boggart'and b.cmd==nil and b.args==nil and require('jail').backend()=='seatbelt'
    if own and (b.sandbox.write_roots or b.sandbox.tmp==false)then
      undo();return fail(400,'sandbox: on macOS a Boggart agent takes no write_roots and no tmp = false: its commands write to its own folder and the temp dirs')
    end
    if prof then
      -- its hooks report to this server over the pane socket, with the pane's token
      if self.pane_socket then prof.sockets=prof.sockets and {table.unpack(prof.sockets)}or {};table.insert(prof.sockets,self.pane_socket)end
      local argv={command}
      if b.provider=='boggart'then
        argv={'/usr/bin/env','BOGGART_SANDBOX='..info.mode,'BOGGART_SANDBOX_NETWORK='..info.network}
        -- on Linux a loopback with no ports is refused, and its bash with it
        if prof.ports then argv[#argv+1]='BOGGART_SANDBOX_PORTS='..table.concat(prof.ports,',')end
        argv[#argv+1]=command
      end
      for _,a in ipairs(args)do argv[#argv+1]=a end
      if b.provider=='boggart'and b.args==nil then
        argv[#argv+1]='--sandbox';argv[#argv+1]=info.mode
        argv[#argv+1]='--sandbox-network';argv[#argv+1]=info.network
      end
      if not own then argv=require('jail').argv(prof,argv)end
      command=table.remove(argv,1);args=argv
      sandbox={mode=info.mode,network=info.network}
    else
      sandbox={mode='off',network='allow'}
    end
  end
  local model=b.model
  if not model and thread then
    local okm,em=pcall(function()return require('threadmodel').effective(thread)end)
    model=okm and type(em)=='string'and em or nil
  end
  local session_id=b.resume_id or thread and thread.session_id
  -- the thread's agent is one identity (BMUX-143): relaunching on a thread
  -- whose agent here has ended keeps that agent's id, one generation on
  local identity=b.identity
  if not identity and b.thread_id then
    local prior=self:_by_thread(b.thread_id)
    if prior and (ended[prior.state]or prior.retired)then identity={id=prior.id,generation=prior.generation+1}end
  end
  local registered,rec=pcall(self.registry.register,self.registry,{provider=b.provider,name=b.name or b.title or b.provider,
    cwd=cwd or uv.cwd(),session_id=session_id,thread_id=thread and thread.id,branch=thread and thread.branch,model=model,
    identity=identity})
  if not registered then undo();return fail(503,'Fleet capacity reached')end
  local record,why=self.terminals:open({cmd=command,args=args,cwd=cwd,cols=b.cols,rows=b.rows,history=b.history},{control=b.provider=='boggart',
    pane=b.teams and {lead=rec,alive=function()return not ended[rec.state]and not rec.retired end}or nil})
  if not record then self.registry:retire(rec.id,rec.generation,'failed',why.message);undo();return nil,why end
  local entry=assert(self.terminals:find(record.id,record.generation))
  -- sandbox_ask: what was asked for, so a restart or a resume asks for it again
  -- code_mode: the client was started with this server's code mode registered
  local s={rec=rec,entry=entry,code_mode=b.args==nil and args[1]~=nil and M.code_mode_args(b,self.executable)~=nil or nil,sandbox=sandbox,sandbox_ask=b.sandbox,restore_boggart=b.provider=='boggart'and b.cmd==nil and b.args==nil};self.sessions[rec.id]=s
  if thread then
    s.thread_id=thread.id
    local pid=self.terminals:status(entry).pid
    if pid and require('threadstore').lease(thread.id,pid,M.LEASE_TTL)then s.lease_pid=pid end
  end
  if entry.term and b.provider=='boggart'then
    local channel=entry.term:channel()
    if channel then s.control=require('agentcontrol').new(channel,rec.id,rec.generation)
      s.workers=require('fleetworkers').new(self.registry,rec,s.control,nil)end
  end
  local owner={evictable_history=true,
    stop=function()local result,error=self.terminals:close(entry.id,entry.generation);if result then return true end;return nil,error.message end,
    prompt=s.control and function(_,payload)return s.control:command('prompt',payload)end,
    interrupt=s.control and function()return s.control:command('interrupt')end,
    approve=s.control and function(_,payload)return s.control:command('approve',payload)end}
  self.registry:bind(rec.id,rec.generation,owner)
  if entry.term then
    assert(self.terminals:observe(entry,'fleet',function()self:_refresh(s)end))
    if s.control then s.control.channel:watch(function()self:_refresh(s)end)end
  end
  self:_refresh(s)
  return {agent_id=rec.id,generation=rec.generation,terminal_id=entry.id,terminal_generation=entry.generation,
    thread_id=thread and thread.id,branch=thread and thread.branch,cwd=thread and thread.cwd}
end
-- A command for a row a source lists rather than an agent this server runs
-- (BBONE-205): the source's owner (registry:set_source's adapter) carries it
-- out, through the same capability and generation checks the registry keeps
-- for its own agents. A remote host's rows (fleet_remote) are never commanded
-- through this server: it is not their host.
function Host:_source_command(b,tid,by)
  local rec,owner
  if tid then
    for _,r in ipairs(self.registry:records())do
      if self.registry.agents[r.id]~=r and not r.fleet_remote then
        local okt,t=pcall(require('roster').record_thread,r)
        -- a thread's waiting row (BSWARM-45) stands in only when no agent has it
        if okt and t==tid and(not rec or r.source~='thread'and(ended[rec.state]or not ended[r.state]))then rec,owner=r,self.registry:source_owner(r)end
      end
    end
  else
    rec,owner=self.registry:source_row(b.agent_id)
  end
  if not rec or rec.fleet_remote then return fail(404,'unknown Fleet agent')end
  if(rec.generation or 1)~=b.generation then return fail(409,'stale agent runtime')end
  if not owner then return fail(403,'agent execution is not owned by this server')end
  if b.action=='prompt'and Shape.integer(rec.input_revision,0)and rec.input_revision~=b.input_revision then
    return fail(409,'agent input revision changed')end
  if b.action=='approve'and (type(rec.request)~='table'or rec.request.id~=b.request_id)then return fail(409,'approval request changed')end
  -- a handler that raises is an uncertain outcome: the receipt gate answers
  -- 500 and never runs the same command again
  local accepted,id=self.registry:control(rec.id,rec.generation,b.action,
    {text=b.text,input_revision=b.input_revision,request_id=b.request_id,decision=b.decision,by=by})
  if not accepted then return fail(409,type(id)=='string'and id or 'agent action unavailable')end
  self:_changed()
  return {accepted=true,agent_id=rec.id,generation=rec.generation or 1,command_id=type(id)=='string'and id or nil}
end
function Host:_command(b,by)
  local tid=b.agent_id:match('^thread:(.+)$')
  local rec
  if tid then rec=self:_by_thread(tid)else rec=self.registry.agents[b.agent_id]end
  if not rec then return self:_source_command(b,tid,by)end
  if rec.generation~=b.generation then return fail(409,'stale agent runtime')end
  if b.action=='resume'then
    local s=self.sessions[rec.id]
    if not s or s.rec~=rec then return fail(403,'agent execution is not owned by this server')end
    local out,why=self:_resume(rec,s);if not out then return nil,why end
    self:_changed();return out
  end
  local s=self:_session(rec)
  -- an attached TUI is not this server's process, but it offered its control
  local member=rec.manual and b.action=='stop'and rec.capabilities.stop
  if not rec.attached and not member and (not s or not (s.entry or s.structured)) then return fail(403,'agent execution is not owned by this server')end
  if rec.attached and b.action=='stop'then return fail(409,'unsupported by an attached agent')end
  if s and s.structured and b.action=='approve'and not s.structured:can_approve()then return fail(409,'unsupported by provider')end
  if s and s.entry then self:_refresh(s)end
  if b.action=='prompt'and rec.input_revision~=b.input_revision then return fail(409,'agent input revision changed')end
  if b.action=='approve'and (type(rec.request)~='table'or rec.request.id~=b.request_id)then return fail(409,'approval request changed')end
  local accepted,id=self.registry:control(rec.id,b.generation,b.action,{text=b.text,input_revision=b.input_revision,request_id=b.request_id,decision=b.decision,by=by})
  if not accepted then return fail(409,type(id)=='string'and id or 'agent action unavailable')end
  self:_changed();return {accepted=true,agent_id=rec.id,generation=rec.generation,command_id=id}
end
function Host:rebind(host_id)
  assert(not self.closed and self.receipts.count==0,'cannot rebind an active Fleet host')
  self.registry:watch(self.channel,nil);self.server:close_streams(self.channel)
  self.host_id=host_id;self.channel='fleet:'..host_id
  self.registry:watch(self.channel,function()self:_changed()end);self:_changed()
end
-- A saved agent a restart brought back without a process (BMUX-335). It keeps
-- its id; `resume` starts it again when it has a recipe: a Boggart session to
-- --resume, or a structured claude/codex agent's provider session.
function M.resumable(record)
  if record.structured then return record.cwd~=nil end
  return record.provider=='boggart'and record.resume_id~=nil
end
function Host:saved(record,entry,why)
  local rec=self.registry:register{provider=record.provider,name=record.name,cwd=record.cwd or entry and entry.cwd,
    session_id=record.resume_id,thread_id=record.thread_id,identity=record.identity}
  local s={rec=rec,entry=entry,sandbox_ask=record.sandbox}
  if record.structured then
    s.recipe={structured=true,provider=record.provider,cwd=record.cwd,mode=record.mode,session=record.provider_session}
    rec.provider_session=record.provider_session
    if require('agentcontrol').usd(record.cost_usd)then rec.cost_usd=record.cost_usd end
  elseif M.resumable(record)then
    s.recipe={provider='boggart',resume_id=record.resume_id,thread_id=record.thread_id,sandbox=record.sandbox,
      cwd=entry and entry.cwd or record.cwd,cols=entry and entry.cols,rows=entry and entry.rows,history=entry and entry.history}
  end
  self.sessions[rec.id]=s
  self.registry:update(rec.id,rec.generation,{state='stopped',activity='saved agent; process is inactive',
    error=why or(s.recipe and 'Resume to start this saved agent'or 'Launch explicitly to start this saved agent'),
    capabilities={resume=s.recipe~=nil}})
  rec.capabilities.resume=s.recipe~=nil
  return rec
end
-- resume: start a saved agent again under its id, one generation on. The
-- recipe is the restart's own data; nothing saved is run as a command.
function Host:_resume(rec,s)
  if not(ended[rec.state]or rec.retired)then return fail(409,'agent is running')end
  local r=s.recipe
  if not r then return fail(409,'saved agent has no resume recipe')end
  local identity={id=rec.id,generation=rec.generation+1}
  if not directory(r.cwd)then return fail(409,"the saved agent's directory is gone")end
  local out,why
  if r.structured then
    -- the session it last reported, else the one it was started on
    local session=require('bmux.structured').session_id(rec.provider_session)and rec.provider_session or r.session
    -- its spend so far carries on into the resumed run (BMUX-338)
    local spent=require('agentcontrol').usd(rec.cost_usd)and rec.cost_usd or nil
    out,why=self:_launch_structured{provider=r.provider,name=rec.name,cwd=r.cwd,mode=r.mode,session=session,identity=identity,
      cost_usd=spent}
  else
    local thread=r.thread_id and require('threadstore').get(r.thread_id)
    if not bog.store.thread_load(r.resume_id)then return fail(409,'saved Boggart session is gone')end
    out,why=self:_launch{provider='boggart',name=rec.name,resume_id=r.resume_id,cwd=r.cwd,cols=r.cols,rows=r.rows,history=r.history,
      thread_id=thread and thread.state~='removed'and r.thread_id or nil,sandbox=r.sandbox,identity=identity}
  end
  if not out then return nil,why end
  out.resumed=true
  return out
end
-- by: who sent it (approvals.decider), for a command that answers an approval
function Host:submit(route,b,by)
  local valid,why=Shape.validate(route,b);if not valid then return fail(400,why)end
  if self.closed then return fail(503,'Fleet host is closed')end
  if b.host_id~=self.host_id then return fail(409,'Fleet host changed')end
  return self.receipts:run(b.client_id,b.command_seq,route..':'..json.encode(b),function()
    if route=='launch'then return self:_launch(b)end
    return self:_command(b,by)
  end)
end
function Host:close()
  if self.closed then return end;self.closed=true
  self.registry:watch(self.channel,nil);self.async:close();self.server:close_streams(self.channel)
  self.lease_timer:stop();self.lease_timer:close()
  if self.git then self.git:close();self.git=nil end
  for _,s in pairs(self.sessions)do
    self:_release_observation(s);self:_release_lease(s)
    if s.structured and not s.structured.closed then s.structured:stop()end
    if s.workers then s.workers:close('server stopped',true)end
    if self.registry.agents[s.rec.id]==s.rec then self.registry:retire(s.rec.id,s.rec.generation,ended[s.rec.state]and s.rec.state or 'stopped')end
  end
  self.sessions={}
end
return M
