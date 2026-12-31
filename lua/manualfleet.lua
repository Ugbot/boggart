-- Pane-scoped registration for native shell wrappers. PIDs are metadata only.
--
-- Attached agents (BMUX-162): a Boggart TUI started by hand in a pane (not
-- launched by Fleet, so it has no inherited agent channel) registers here as
-- provider "attached" and speaks the same agent-control frames as a launched
-- TUI (lua/agentcontrol.lua), carried in /bmux/agents/sync request bodies and
-- replies instead of a pipe. The pane socket only answers requests, so the TUI
-- syncs on a short clock; that sync is also its heartbeat. A row whose TUI
-- exits, says goodbye, stops syncing, or whose pane closes leaves the roster:
-- the server never owned the process, so there is no history worth keeping.
local json=require 'json'
local M={};local Service={};Service.__index=Service
local ended={exited=true,failed=true,stopped=true}
local function label(value,limit)
  return type(value)=='string' and #value>0 and #value<=limit and not value:find('\0',1,true)
end
local function integer(value,low,high)return type(value)=='number' and value%1==0 and value>=low and value<=high end
local function alive(pane)local ok,running=pcall(pane.alive);return ok and running end
-- signal 0 asks only whether the pid exists; no pid is not proof of death
local function process_alive(pid)
  if not pid then return true end
  local ok,r,why=pcall(require('uv').kill,pid,0)
  if not ok then return true end
  return r~=nil or not tostring(why):find('ESRCH',1,true)
end
local function answer(code,value)return code,json.encode(value),{content_type='application/json'}end
-- An attached TUI is gone when its process is (checked on every sweep, so its
-- row leaves within the sweep period), when it says goodbye, when its pane
-- closes, or, as a backstop for a pid this server cannot see, after
-- ATTACH_TTL seconds without a sync. The TTL is generous because a TUI busy
-- in a long synchronous step must not lose its row.
M.ATTACH_TTL=10
M.FRAMES_MAX=64       -- frames in one sync, either way
function M.new(opts)
  return setmetatable({registry=assert(opts.registry),clock=assert(opts.clock),token=serve.token,
    verify=serve.verify_token,panes={},entries={},ttl=opts.ttl or 4,attach_ttl=opts.attach_ttl or M.ATTACH_TTL,
    process_alive=opts.process_alive or process_alive,
    changed=opts.changed,on_stop=opts.on_stop},Service)
end
-- The agent-control channel of an attached TUI: agentcontrol reads and writes
-- it like the pipe a launched TUI has; sync moves the bytes.
local function relay()
  local ch={inbox={},outbox={},rev=0,closed=false,received=0}
  function ch.send(self,bytes)
    if self.closed then return nil,'agent control channel closed' end
    if #self.outbox>=M.FRAMES_MAX then return nil,'agent control outbox full' end
    self.outbox[#self.outbox+1]=bytes;return true
  end
  function ch.receive(self)return table.remove(self.inbox,1)end
  function ch.close(self)if not self.closed then self.closed=true;self.rev=self.rev+1 end end
  function ch.revision(self)return self.rev end
  function ch.state(self)return {closed=self.closed,received_frames=self.received}end
  function ch.watch()end
  return ch
end
function Service:_changed()if self.changed then self.changed()end end
-- detach(entry): the attached row leaves the roster
function Service:_detach(entry)
  if entry.finished then return end
  entry.finished=true;entry.lease=false;entry.event_token=false
  if entry.channel then entry.channel:close()end
  local rec=entry.rec
  self.entries[rec.id]=nil
  if self.registry.agents[rec.id]==rec then self.registry:remove(rec.id,rec.generation)end
  self:_changed()
end
function Service:pane(opts)
  local count=0;for _ in pairs(self.panes)do count=count+1 end;assert(count<512,'pane registration capacity reached')
  -- focus is optional: a server-owned pane (lua/bmux/panes.lua) has no local
  -- view to raise, so its agents carry no focus capability; clients focus by terminal.
  assert(opts.focus==nil or type(opts.focus)=='function','invalid pane focus')
  local pane={id='pane:'..self.token(12),token=self.token(24),focus=opts.focus,alive=assert(opts.alive),cwd=opts.cwd,terminal=opts.terminal}
  self.panes[pane.id]=pane;return pane
end
function Service:observe(rec,pane)
  assert(self.registry.agents[rec.id]==rec and self.panes[pane.id]==pane and not self.entries[rec.id],'invalid report owner')
  local entry={pane=pane.id,rec=rec,event_token=self.token(24),last=self.clock(),managed=true,
    events=require('providerevents').new(rec.provider)}
  self.entries[rec.id]=entry;return entry
end
function Service:revoke(id)
  local pane=self.panes[id];self.panes[id]=nil
  if pane and pane.ended then pcall(pane.ended)end
  for _,entry in pairs(self.entries)do if entry.pane==id then
    local rec=entry.rec
    if entry.attached then self:_detach(entry)
    elseif not entry.managed and self.registry.agents[rec.id]==rec then
      self.registry:update(rec.id,rec.generation,{activity=ended[rec.state] and rec.activity or 'registration retired; owning pane closed; process state unknown'})
      self.registry:retire(rec.id,rec.generation,ended[rec.state] and rec.state or 'unreachable')
    end
    entry.finished=true;entry.lease=false;entry.event_token=false;entry.events:invalidate('registration retired')
  end end
end
-- stopped(terminal, why): the server is ending the program a terminal runs, so
-- its wrapped agent stopped; nothing is unknown about it
function Service:stopped(terminal,why)
  for _,entry in pairs(self.entries)do
    local rec=entry.rec
    if not entry.managed and not entry.attached and not entry.finished and rec.terminal_id==terminal.id
      and rec.terminal_generation==terminal.generation and self.registry.agents[rec.id]==rec then
      entry.finished=true;entry.lease=false;entry.event_token=false;entry.events:invalidate('stopped')
      self.registry:update(rec.id,rec.generation,{state='stopped',activity=why})
      self.registry:retire(rec.id,rec.generation,'stopped')
    end
  end
  self:_changed()
end
function Service:expire()
  for id,pane in pairs(self.panes)do if not alive(pane)then self:revoke(id)end end
  local now=self.clock()
  for id,entry in pairs(self.entries)do
    if self.registry.agents[id]~=entry.rec then self.entries[id]=nil
    elseif entry.attached then
      if now-entry.last>self.attach_ttl or not self.process_alive(entry.pid)then self:_detach(entry)end
    elseif not entry.managed and not entry.finished and now-entry.last>self.ttl and entry.rec.state~='unreachable' then
      entry.events:invalidate('wrapper heartbeat expired')
      self.registry:update(id,entry.rec.generation,{state='unreachable',activity='wrapper heartbeat expired; process state unknown',attention=false,reported_event=false})
      if self.changed then self.changed()end
    end
  end
end
function Service:handle(req)
  if not req.authenticated or req.remote~='unix' then return answer(403,{error='private local transport required'})end
  if req.method=='GET' and req.path=='/health' then return answer(200,{ok=true,transport='unix'})end
  if req.method~='POST' then return answer(404,{error='unknown route'})end
  local parsed,body=pcall(json.decode,req.body or '')
  if not parsed or type(body)~='table' then return answer(400,{error='invalid JSON object'})end
  local pane=type(body.pane)=='string' and self.panes[body.pane]
  if not pane or not label(body.pane_token,128) or not self.verify(pane.token,body.pane_token) then return answer(403,{error='invalid pane context'})end
  if not alive(pane)then self:revoke(pane.id);return answer(403,{error='pane is closed'})end
  if req.path=='/bmux/agents/list' then
    local rows={};local offset,limit=body.offset or 0,body.limit or 64
    if not integer(offset,0,4096) or not integer(limit,1,64)then return answer(400,{error='invalid page'})end
    local total=0
    for _,id in ipairs(self.registry.order)do local entry=self.entries[id]
      if entry and entry.pane==pane.id then
        total=total+1;local rec=entry.rec
        if total>offset and #rows<limit then rows[#rows+1]={id=rec.id,provider=rec.provider,name=rec.name,state=rec.state,pid=rec.pid}end
      end
    end
    return answer(200,{agents=#rows>0 and rows or json.array,total=total,next_offset=offset+#rows<total and offset+#rows or json.null})
  end
  if req.path=='/bmux/agents/register' then
    if not label(body.provider,128) or not label(body.name,256) or body.cwd~=nil and not label(body.cwd,4096)then return answer(400,{error='invalid agent metadata'})end
    self:expire()
    -- a teammate is listed under its lead (lua/bmux/teampanes.lua)
    local created,rec=pcall(self.registry.register,self.registry,{provider=body.provider,name=body.name,cwd=body.cwd or pane.cwd,
      parent=self.registry.agents[pane.member_of]and pane.member_of or nil})
    if not created then return answer(503,{error='Fleet capacity reached'})end
    if self.panes[pane.id]~=pane then self.registry:retire(rec.id,rec.generation,'unreachable');return answer(403,{error='pane is closed'})end
    rec.manual=true;rec.pane_id=pane.id
    -- a server pane names its terminal, so a client can focus the pane by id
    if pane.terminal then rec.terminal_id=pane.terminal.id;rec.terminal_generation=pane.terminal.generation end
    local entry=self:observe(rec,pane);entry.managed=false;entry.lease=self.token(24)
    self.registry:bind(rec.id,rec.generation,{focus=pane.focus,stop=pane.stop,evictable_history=true})
    self.registry:update(rec.id,rec.generation,{state='starting',activity='starting wrapped process'})
    local team,why
    if body.teams==true then
      if req.sandboxed then why='a sandboxed program opens no panes'
      elseif not pane.lead then why='only a pane of `boggart serve` holds a team'
      else team,why=pane.lead(rec,function()return not entry.finished and self.registry.agents[rec.id]==rec end)end
    end
    return answer(201,{agent_id=rec.id,lease=entry.lease,event_token=entry.event_token,team=team or nil,no_team=not team and why or nil})
  end
  if req.path=='/bmux/agents/attach' then return self:_attach(pane,body)end
  -- the `tmux` of the agent that leads this pane's team (lua/bmux/teampanes.lua)
  if req.path=='/bmux/team/tmux' then
    if not pane.team then return answer(403,{error='no agent in this pane leads a team'})end
    return answer(pane.team:handle(body,req.sandboxed))
  end
  -- a token for this server's code mode (lua/bmux/codetokens.lua): only a
  -- server's pane has one to give
  if req.path=='/bmux/code-token' and pane.code_token then
    if body.cwd~=nil and not label(body.cwd,4096)then return answer(400,{error='invalid cwd'})end
    -- asked for beside the entry a launch gave the same client: one is enough
    if math.type(body.unless_client)=='integer' and pane.code_client and pane.code_client(body.unless_client)then return answer(200,{registered=true})end
    local granted,status,why=pane.code_token(body.cwd)
    if not granted then return answer(status,{error=why})end
    return answer(200,granted)
  end
  if req.path=='/bmux/code-token/end' and pane.end_code_token then
    return answer(200,{ended=label(body.id,128)and pane.end_code_token(body.id)or false})
  end
  local entry=type(body.agent_id)=='string' and self.entries[body.agent_id]
  if req.path=='/bmux/agents/sync' or req.path=='/bmux/agents/detach' then
    if not entry or not entry.attached or entry.finished or entry.pane~=pane.id or not label(body.lease,128)
      or not self.verify(entry.lease,body.lease)then return answer(403,{error='invalid attachment lease'})end
    if req.path=='/bmux/agents/detach' then self:_detach(entry);return answer(200,{ok=true})end
    return self:_sync(entry,body)
  end
  if req.path=='/bmux/agents/notify' then
    if not entry or entry.finished or entry.rec.retired or entry.pane~=pane.id or body.provider~=entry.rec.provider
      or not label(body.event_token,128) or not self.verify(entry.event_token,body.event_token)then return answer(403,{error='invalid event capability'})end
    local applied,why=entry.events:apply(body.event,body.stamp)
    if not applied then return answer(409,{error=why})end
    -- the observer's normalised name, so a provider's own end-of-turn shape
    -- (Codex notify) checkpoints like Claude's Stop
    local reported=why
    self.registry:update(entry.rec.id,entry.rec.generation,entry.events.status)
    if self.changed then self.changed()end
    -- the end of a turn in a thread's terminal is that thread's checkpoint
    -- (BMUX-153); an observation still grants nothing else
    local turn
    if reported=='Stop' and pane.terminal and pane.terminal.id~=nil then
      local stop=self.on_stop or function(...)return require('threadterm').provider_stop(...)end
      local okc,r=pcall(stop,pane.terminal.id,entry.rec.provider,entry.events.status.session_id)
      if okc and type(r)=='table' and r.n then turn=r.n end
    end
    return answer(200,{ok=true,turn=turn})
  end
  if not entry or entry.finished or not entry.lease or entry.pane~=pane.id or not label(body.lease,128) or not self.verify(entry.lease,body.lease) then return answer(403,{error='invalid registration lease'})end
  if body.pid~=nil and not integer(body.pid,0,2147483647)then return answer(400,{error='invalid process metadata'})end
  local fields={}
  if body.pid and body.pid>0 then fields.pid=body.pid end
  if req.path=='/bmux/agents/heartbeat' then
    entry.last=self.clock()
    for k,v in pairs(entry.events.status or {state='alive',activity='wrapped process alive; agent activity unknown'})do fields[k]=v end
  elseif req.path=='/bmux/agents/finish' then
    if not integer(body.exit_status,0,255) or not integer(body.term_signal,0,128)then return answer(400,{error='invalid process outcome'})end
    fields.exit_status=body.exit_status;fields.term_signal=body.term_signal
    fields.state=body.exit_status==0 and body.term_signal==0 and 'exited' or 'failed';fields.activity='wrapped process '..fields.state
    entry.finished=true;entry.lease=false;entry.event_token=false
  else return answer(404,{error='unknown route'})end
  self.registry:update(entry.rec.id,entry.rec.generation,fields)
  return answer(200,{ok=true,agent_id=entry.rec.id})
end
-- _attach(pane|nil, body): a pane-less attachment is an agent that runs in a
-- process of its own with no pane of this server, as Studio's embedded agent
-- view (studio/data/core/fleetjoin.lua): it comes in over the server's
-- authenticated control socket (handle_direct) and is matched by lease alone.
function Service:_attach(pane,body)
  if not label(body.name,256) or body.cwd~=nil and not label(body.cwd,4096)
    or body.pid~=nil and not integer(body.pid,0,2147483647)then return answer(400,{error='invalid agent metadata'})end
  self:expire()
  local created,rec=pcall(self.registry.register,self.registry,{provider='attached',name=body.name,cwd=body.cwd or pane and pane.cwd})
  if not created then return answer(503,{error='Fleet capacity reached'})end
  rec.source='attached';rec.attached=true;rec.pane_id=pane and pane.id
  if pane and pane.terminal then rec.terminal_id=pane.terminal.id;rec.terminal_generation=pane.terminal.generation end
  local entry={pane=pane and pane.id,rec=rec,attached=true,lease=self.token(24),last=self.clock(),channel=relay(),
    pid=body.pid and body.pid>0 and body.pid or nil,
    events=require('providerevents').new('attached')}
  entry.control=require('agentcontrol').new(entry.channel,rec.id,rec.generation)
  self.entries[rec.id]=entry
  local function command(action)return function(_,payload)return entry.control:command(action,payload)end end
  self.registry:bind(rec.id,rec.generation,{focus=pane and pane.focus,evictable_history=true,
    prompt=command('prompt'),interrupt=command('interrupt'),approve=command('approve')})
  self.registry:update(rec.id,rec.generation,{state='starting',activity='attached; waiting for its first state',
    pid=body.pid and body.pid>0 and body.pid or nil})
  return answer(201,{agent_id=rec.id,generation=rec.generation,lease=entry.lease})
end
-- handle_direct(req, path): /fleet/attach, /fleet/attach/sync and
-- /fleet/attach/detach on the server's own control socket, which has already
-- authenticated the caller. The same attach, sync and detach as the pane
-- routes, for an attachment with no pane; its lease is the only key to it.
function Service:handle_direct(req,path)
  local parsed,body=pcall(json.decode,req.body or '')
  if not parsed or type(body)~='table' then return answer(400,{error='invalid JSON object'})end
  if path=='attach' then return self:_attach(nil,body)end
  local entry=type(body.agent_id)=='string' and self.entries[body.agent_id]
  if not entry or not entry.attached or entry.finished or entry.pane~=nil or not label(body.lease,128)
    or not self.verify(entry.lease,body.lease)then return answer(403,{error='invalid attachment lease'})end
  if path=='detach' then self:_detach(entry);return answer(200,{ok=true})end
  return self:_sync(entry,body)
end
-- sync: the TUI's frames in, the server's frames out, and the heartbeat
function Service:_sync(entry,body)
  local frames=body.frames or {}
  if type(frames)~='table' or #frames>M.FRAMES_MAX then return answer(400,{error='invalid frames'})end
  for _,f in ipairs(frames)do if type(f)~='string' or #f>65536 then return answer(400,{error='invalid frame'})end end
  if body.seq~=nil and not integer(body.seq,1,2^53)then return answer(400,{error='invalid sync sequence'})end
  entry.last=self.clock()
  -- a repeat of the last sync: its answer timed out at the agent, so this
  -- one's frames were taken already and the frames that answer carried are
  -- sent again (lua/fleetjoin.lua); taking or draining again would duplicate
  -- or lose frames
  if body.seq~=nil and body.seq==entry.sync_seq then return answer(200,{frames=entry.sync_reply})end
  local ch=entry.channel
  for _,f in ipairs(frames)do ch.inbox[#ch.inbox+1]=f;ch.received=ch.received+1 end
  local fields=entry.control:poll()
  if entry.control.error then
    local why=entry.control.error;self:_detach(entry)
    return answer(409,{error=tostring(why)})
  end
  local rec=entry.rec
  if fields then
    -- a hand-started TUI's sub-agents are on its own scheduler, not this server's
    fields.workers,fields.worker_results=nil,nil
    self.registry:update(rec.id,rec.generation,fields)
    self:_changed()
  end
  local out=ch.outbox;ch.outbox={}
  entry.sync_seq,entry.sync_reply=body.seq,#out>0 and out or json.array
  return answer(200,{frames=entry.sync_reply})
end
return M
