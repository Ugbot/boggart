-- One named SQLite owner, coalesced native changes and a final pre-release save.
local uv=require 'uv';local json=require 'json';local Codec=require 'bmux.checkpoint'
local Capture=require 'bmux.capture';local Restore=require 'bmux.restore'
local M={};local Journal={};Journal.__index=Journal
local function name_valid(name)
  return type(name)=='string'and #name>0 and #name<=4096 and utf8.len(name)
    and not name:find('[%z\1-\31\127]')
end
local function owner(name,store)
  return setmetatable({name=name,store=store or bog.store,key='bmux.session.v1:'..name,
    owner_key='bmux.owner.v1:'..name},Journal)
end
function Journal:_fail(why)
  self.blocked=true;self.error=tostring(why):sub(1,512);return nil,self.error
end
function Journal:_call(method,...)
  local ok,value,why=pcall(self.store[method],...)
  if not ok then self.storage_error=true;return self:_fail(value)end
  if value==nil and why then self.storage_error=true;return self:_fail(why)end
  return value
end
function Journal:_claim()
  local previous=self:_call('kv_get',self.owner_key);if self.blocked then return end
  if previous then
    if #previous>1024 then return self:_fail('Saved session owner record is invalid; explicit recovery required')end
    local ok,owner=pcall(json.decode,previous)
    if not ok or type(owner)~='table'or type(owner.pid)~='number'or owner.pid%1~=0 or owner.pid<1 or owner.pid>2147483647 then
      return self:_fail('Saved session owner record is invalid; explicit recovery required')
    end
    local alive,why=uv.kill(owner.pid,0)
    if alive or not tostring(why):find('ESRCH',1,true)then return self:_fail('Saved session is owned by a live process')end
  end
  self.owner=json.encode{v=1,pid=uv.os_getpid(),token=serve.token(16)}
  local claimed=self:_call('kv_compare_set',self.owner_key,previous,self.owner)
  if self.blocked then return end
  if not claimed then return self:_fail('Saved session owner changed; retry startup explicitly')end
  self.claimed=true
end
function Journal:_release()
  if self.claimed then self:_call('kv_compare_set',self.owner_key,self.owner,nil);self.claimed=false end
end
-- Create an inactive saved session under the same exclusive owner guard used
-- by daemon startup. No runtime remapper or execution owner is constructed.
function M.import(name,raw,store)
  if not name_valid(name)then return nil,{status=400,message='Invalid saved session name'}end
  local doc,why=Codec.import(raw);if not doc then return nil,{status=400,message=why.message}end
  local text;text,why=Codec.encode(doc);if not text then return nil,{status=400,message=why.message}end
  local lease=owner(name,store)
  if not lease.store.is_open()then return nil,{status=503,message='Checkpoint store is not open'}end
  lease:_claim()
  if lease.blocked then return nil,{status=lease.storage_error and 503 or 409,message=lease.error}end
  local written=lease:_call('kv_compare_set',lease.key,nil,text,lease.owner_key,lease.owner)
  local error=lease.error
  lease:_release()
  if error or lease.blocked then return nil,{status=503,message=error or lease.error}end
  if not written then return nil,{status=409,message='Saved session already exists or ownership changed; choose a new name'}end
  return {name=name,inactive=true,restart_required=true}
end
-- ---- named-session verbs (BMUX-325): boggart bmux ls | rename | kill ----------
-- Each takes the same exclusive owner claim daemon startup takes, so a saved
-- session that a live server owns is never renamed or deleted under it.
local PREFIX='bmux.session.v1:'
local function owner_pid(store,name)
  local raw=store.kv_get('bmux.owner.v1:'..name)
  local ok,owner=pcall(json.decode,raw or '')
  return ok and type(owner)=='table'and math.tointeger(owner.pid)or nil
end
-- list(store) -> {{name, bytes, live, pid}} sorted by name. live: a process
-- that is still running holds the owner claim.
function M.list(store)
  store=store or bog.store
  local out={}
  for _,row in ipairs(store.kv_list(PREFIX)or {})do
    -- LIKE treats _ as a wildcard: keep only the exact prefix
    if row.key:sub(1,#PREFIX)==PREFIX then
      local name=row.key:sub(#PREFIX+1);local pid=owner_pid(store,name);local live=false
      if pid then
        -- as _claim judges it: anything but "no such process" is owned
        local alive,why=uv.kill(pid,0);live=alive and true or not tostring(why):find('ESRCH',1,true)
      end
      out[#out+1]={name=name,bytes=#row.value,live=live,pid=live and pid or nil}
    end
  end
  table.sort(out,function(a,b)return a.name<b.name end)
  return out
end
local function refused(lease,fallback)
  return nil,{status=lease.storage_error and 503 or 409,message=lease.error or fallback}
end
-- rename(old, new, store) -> {name=new} | nil, why. Refused while a live
-- server owns either name or when new already exists.
function M.rename(old,new,store)
  if not name_valid(old)or not name_valid(new)then return nil,{status=400,message='Invalid saved session name'}end
  if old==new then return nil,{status=400,message='The new name is the old name'}end
  local from,to=owner(old,store),owner(new,store)
  if not from.store.is_open()then return nil,{status=503,message='Checkpoint store is not open'}end
  local text=from:_call('kv_get',from.key)
  if from.blocked then return refused(from)end
  if not text then return nil,{status=404,message='No saved session named '..old}end
  from:_claim();if from.blocked then return refused(from)end
  to:_claim();if to.blocked then from:_release();return refused(to)end
  local written=to:_call('kv_compare_set',to.key,nil,text,to.owner_key,to.owner)
  local removed=written and from:_call('kv_compare_set',from.key,text,nil,from.owner_key,from.owner)
  -- the copy goes again if the original could not be removed: one name, never two
  if written and not removed then to:_call('kv_compare_set',to.key,text,nil,to.owner_key,to.owner)end
  to:_release();from:_release()
  if not written then return nil,{status=409,message=to.error or 'A saved session named '..new..' already exists'}end
  if not removed then return nil,{status=409,message=from.error or 'The saved session changed during the rename; retry'}end
  return {name=new}
end
-- remove(name, store) -> {name} | nil, why: delete a saved session that no
-- live server owns (a running server must be stopped first).
function M.remove(name,store)
  if not name_valid(name)then return nil,{status=400,message='Invalid saved session name'}end
  local lease=owner(name,store)
  if not lease.store.is_open()then return nil,{status=503,message='Checkpoint store is not open'}end
  local text=lease:_call('kv_get',lease.key)
  if lease.blocked then return refused(lease)end
  if not text then return nil,{status=404,message='No saved session named '..name}end
  lease:_claim();if lease.blocked then return refused(lease)end
  local removed=lease:_call('kv_compare_set',lease.key,text,nil,lease.owner_key,lease.owner)
  lease:_release()
  if not removed then return nil,{status=409,message=lease.error or 'The saved session changed; retry'}end
  return {name=name}
end
function Journal:changed()
  if self.closed or self.blocked then return end
  self.dirty=true
  if not self.timer then
    local timer=uv.new_timer();self.timer=timer;timer:unref()
    timer:start(250,0,function()
      if self.timer~=timer then return end
      self.timer=nil;timer:close();self:flush()
    end)
  end
end
function Journal:observe(entry)
  if entry.term and not entry.closed and not self.observed[entry.id]then
    local ok,why=self.control.terminals:observe(entry,self.life_key,function(e,event)
      if event=='released'then self.observed[e.id]=nil else Capture.metadata(e)end
      self:changed()
    end)
    if not ok then self:_fail(why.message);return nil,why.message end
    self.observed[entry.id]=entry
  end
  self:changed();return true
end
function Journal:flush()
  if self.closed or self.blocked or not self.claimed then return nil,self.error end
  local owner=self:_call('kv_get',self.owner_key);if self.blocked then return nil,self.error end
  if owner~=self.owner then return self:_fail('Saved session ownership changed; checkpoint withheld')end
  local ok,doc,why=pcall(Capture.collect,self.control,self.cache)
  if not ok then return self:_fail(doc)end
  if not doc then return self:_fail(why.message)end
  local text; text,why=Codec.encode(doc);if not text then return self:_fail(why.message)end
  if text~=self.last then
    local written=self:_call('kv_compare_set',self.key,self.last,text,self.owner_key,self.owner)
    if self.blocked then return nil,self.error end
    if not written then return self:_fail('Saved checkpoint changed; local state was not overwritten')end
    self.last=text;self.writes=self.writes+1
  end
  self.dirty=false;return true
end
function Journal:status()
  return {name=self.name,blocked=self.blocked or false,error=self.error,dirty=self.dirty or false,
    writes=self.writes,restored=self.restored or false,last_recovery=self.last_recovery and{
      id=self.last_recovery.id,path=self.last_recovery.path,bytes=self.last_recovery.bytes,present=self.last_recovery.present}}
end
function Journal:recovery_preview()return require('bmux.recovery').prepare(self)end
function Journal:recover(body)return require('bmux.recovery').commit(self,body)end
function Journal:_subscribe()
  if not self.layout then
    self.layout=self.control.layout;self.old_changed=self.layout.changed
    self.changed_layout=function(snapshot)self:changed();if self.old_changed then self.old_changed(snapshot)end end
    self.layout.changed=self.changed_layout
  end
  self.control.terminals:watch(self.life_key,function(entry,event)
    if event=='opened'then self:observe(entry)else self:changed()end
  end)
  self.fleet_key=self.life_key
  self.control.fleet.registry:watch(self.fleet_key,function()self:changed()end)
  for _,id in ipairs(self.control.terminals.order)do
    local ok,why=self:observe(self.control.terminals.entries[id]);if not ok then error(why,0)end
  end
end
function M.new(control,name,store)
  assert(name_valid(name),'invalid saved session name')
  local self=owner(name,store)
  self.control=control;self.life_key='journal:'..serve.token(8);self.cache={};self.observed={};self.writes=0
  if not self.store.is_open()then self:_fail('Checkpoint store is not open');return self end
  self:_claim();if self.blocked then return self end
  self.last=self:_call('kv_get',self.key);if self.blocked then return self end
  if self.last then
    local doc,why=Codec.decode(self.last)
    if not doc then self:_fail(why.message);return self end
    local result;result,why=Restore.apply(control,doc)
    if not result then self:_fail(why.message);return self end
    self.restored=true
  end
  local subscribed,why=pcall(self._subscribe,self)
  if not subscribed then self:_fail(why);return self end
  self:changed();return self
end
function Journal:close()
  if self.closed then return end
  if not self.blocked then self:flush()end
  self.closed=true
  self.recovery_plan=nil
  if self.timer then self.timer:stop();self.timer:close();self.timer=nil end
  self.control.terminals:watch(self.life_key,nil)
  if self.fleet_key then self.control.fleet.registry:watch(self.fleet_key,nil)end
  for id,entry in pairs(self.observed)do
    if self.control.terminals.entries[id]==entry then self.control.terminals:observe(entry,self.life_key,nil)end
  end
  if self.layout and self.layout.changed==self.changed_layout then self.layout.changed=self.old_changed end
  self:_release()
end
return M
