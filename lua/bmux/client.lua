-- One validated layout replica over the existing native private-UDS transport.
local Native=require 'terminal.client'
local Snapshot=require 'bmux.snapshot'
local json=require 'json';local uv=require 'uv'
local M={};local Client={};Client.__index=Client
local function client_id()
  return (assert(uv.random(16)):gsub('.',function(c)return ('%02x'):format(c:byte())end))
end
local function problem(message)return {kind='state',message=message} end
local function references(snapshot)
  local out={}
  local function visit(node)
    if node.type=='leaf' then for _,v in ipairs(node.views)do out[v.id]=v end
    else visit(node.a);visit(node.b) end
  end
  for _,w in ipairs(snapshot.workspaces)do for _,s in ipairs(w.surfaces)do visit(s.tree) end end
  return out
end
function M.new(opts)
  return setmetatable({transport=Native.new(opts),changed=opts.on_change,status='new',epoch=0,client_id=client_id()},Client)
end
function Client:_changed()if self.changed then self.changed(self) end end
function Client:view()return self.snapshot end -- borrowed read-only, like terminal sessions
function Client:_accept(input,expected)
  local snapshot,why=Snapshot.validate(input);if not snapshot then return nil,why end
  if self.host_id and snapshot.host_id~=self.host_id then
    if not self.rejoining then return nil,problem('Layout server changed; join it again explicitly') end
    self.host_id,self.revision,self.refs=nil -- explicit join: a fresh host keeps no old identity
  end
  if expected and snapshot.revision~=expected then return nil,problem('Invalid layout command acknowledgement') end
  local refs=references(snapshot)
  for id,v in pairs(refs)do
    local old=self.refs and self.refs[id]
    if old and (old.kind~=v.kind or old.terminal_id~=v.terminal_id or old.generation~=v.generation or old.agent_id~=v.agent_id or old.session~=v.session)then
      return nil,problem('Layout changed an existing view reference')
    end
  end
  if self.revision and snapshot.revision==self.revision then
    if json.encode(snapshot)~=json.encode(self.snapshot) then return nil,problem('Layout changed without a new revision') end
    return true
  end
  if self.revision and snapshot.revision<self.revision then return true end
  self.host_id,self.revision=snapshot.host_id,snapshot.revision
  self.snapshot,self.refs=snapshot,refs
  self.rejoining=nil
  return true
end
-- A client that never joined asks again when the server did not answer in time:
-- a machine with a lot to do refused nothing, and asking repeats nothing. One that
-- was joined stays where it is until the person asks (r).
M.JOIN_TRIES,M.JOIN_WAIT_MS=12,1000
function Client:start(callback,try)
  callback=callback or function()end
  if self.closed or self.watch then callback(problem('Layout observation is already active or closed'));return end
  self.epoch=self.epoch+1;local epoch=self.epoch;local first=true
  self.status='connecting';self.error=nil;self:_changed()
  local request
  request=self.transport:request('GET','/layout/stream',nil,function(why)
    if self.closed or epoch~=self.epoch then return end
    if first and why and why.kind=='timeout'and not self.host_id and (try or 1)<M.JOIN_TRIES then
      first=false;self.watch=nil;self.error=why
      local timer=uv.new_timer();self.again=timer
      timer:start(M.JOIN_WAIT_MS,0,function()
        self.again=nil;timer:close()
        if not self.closed and epoch==self.epoch then self:start(callback,(try or 1)+1)end
      end)
      self:_changed();return
    end
    self.watch=nil;self.rejoining=nil;self.status='disconnected';self.error=why or problem('Layout stream ended')
    if first then first=false;callback(self.error) end
    self:_changed()
  end,function(event,raw)
    if self.closed or epoch~=self.epoch then return end
    local decoded,input=pcall(json.decode,raw)
    local accepted,why
    if event=='message' and decoded then accepted,why=self:_accept(input) end
    if not accepted then error(why and why.message or 'Invalid layout stream event',0) end
    self.status=self.uncertain and 'uncertain' or 'live';self.error=nil
    -- each new stream starts unreported on the server
    if first then first=false;self.reported=nil;callback(nil,self);self:_report_focus() end
    self:_changed()
  end,{['X-Boggart-Layout-Client']=self.client_id})
  if not request.done then self.watch=request end
  return request
end
-- set_focused(boolean): is this client's window in front? Optional; a client
-- that never calls it counts as looking while attached. Best effort: a server
-- without the route, or a policy that refuses it, keeps that same behaviour,
-- so a failure never touches the layout status and is not retried.
function Client:set_focused(focused)
  self.focused=focused==true;self:_report_focus()
end
function Client:_report_focus()
  if self.closed or not self.watch or not self.host_id or self.focused==nil
    or self.reporting or self.reported==self.focused then return end
  local value,epoch=self.focused,self.epoch
  self.reporting=true;self.reported=value
  self.transport:request('POST','/layout/focus',{host_id=self.host_id,client_id=self.client_id,focused=value},function()
    self.reporting=false
    if epoch~=self.epoch then self.reported=nil end -- the answer was for an older stream
    self:_report_focus() -- focus may have moved while this was in flight
  end)
end
-- The user's explicit join: the stream's first snapshot may come from a new
-- (restarted) host, and is then taken as a fresh join. Passive reconnects stay pinned.
function Client:rejoin(callback)
  if self.closed or self.watch then (callback or function()end)(problem('Layout observation is already active or closed'));return end
  self.rejoining=true
  return self:start(callback)
end
function Client:refresh(callback)
  callback=callback or function()end
  if self.closed or self.refreshing then callback(problem('Layout refresh is unavailable'));return end
  self.refreshing=true
  return self.transport:request('GET','/layout',nil,function(why,value)
    if self.closed then return end
    self.refreshing=false
    if not why then local accepted;accepted,why=self:_accept(value) end
    if not why then self.uncertain=false;self.error=nil;self.status=self.watch and 'live' or 'disconnected'
    else self.error=why end
    self:_changed();callback(why,self.snapshot)
  end)
end
function Client:command(op,args,callback)
  callback=callback or function()end
  if self.closed or self.status~='live' or self.busy or self.uncertain then callback(problem('Layout is not ready for another command'));return end
  local body={host_id=self.host_id,revision=self.revision,op=op}
  for k,v in pairs(args or {})do
    if k=='host_id' or k=='revision' or k=='op' then callback(problem('Reserved layout command field'));return end
    body[k]=v
  end
  local encoded,text=pcall(json.encode,body)
  if not encoded or #text>8192 then callback(problem('Layout command exceeds its encoding limit'));return end
  local expected=self.revision+1;self.busy=true;self.error=nil;self:_changed()
  return self.transport:request('POST','/layout/commands',text,function(why,value,status)
    if self.closed then return end
    self.busy=false
    if not why then local accepted;accepted,why=self:_accept(value,expected) end
    if why then
      self.error=why
      if not status or status>=500 or why.kind~='http' then self.uncertain=true;self.status='uncertain' end
      if status==409 then self.status='conflict' end
    else self.error=nil;self.status=self.watch and 'live' or 'disconnected' end
    self:_changed();callback(why,self.snapshot)
    if why and status==409 then self:refresh() end -- refetch, never replay
  end)
end
function Client:close()
  if self.closed then return end
  self.closed=true;self.epoch=self.epoch+1;self.status='closed';self.watch=nil
  if self.again then self.again:close();self.again=nil end
  self.transport:close();self:_changed()
end
return M
