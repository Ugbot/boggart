-- Provider-neutral roster. Runtime adapters own execution; this owns metadata.
local M = {}; local Registry = {}; Registry.__index = Registry
local ended = { exited = true, failed = true, stopped = true }
local states = { starting=true, alive=true, unknown=true, running=true, idle=true,
  waiting_for_approval=true, waiting_for_answer=true, paused=true, unreachable=true,
  exited=true, failed=true, stopped=true }
-- One attention state per row (BMUX-41), the same for every surface:
--   error      the process failed (a non-zero exit)
--   needs_you  something waits for an answer: the row's own approval or
--              question, its provider's notification, or an inbox item for its
--              thread (asked)
--   unread     something happened nobody has looked at: a finished turn or
--              command, a bell, an OSC 9/777 notification
--   running    a turn is under way
--   idle       nothing to look at
M.ATTENTION = { idle=true, running=true, needs_you=true, unread=true, error=true }
-- an interrupted thread (BSWARM-45) goes on only when somebody resumes it
local asking = { waiting_for_approval=true, waiting_for_answer=true, interrupted=true }
local working = { running=true, paused=true, waiting_for_approval=true, waiting_for_answer=true }
function M.attention_state(rec, asked)
  if rec.state=='failed' and not rec.failure_seen then return 'error' end
  if ended[rec.state] then return 'idle' end
  if asked or asking[rec.state] or type(rec.request)=='table' then return 'needs_you' end
  if rec.attention==true then return rec.reported_event=='Notification' and 'needs_you' or 'unread' end
  if rec.state=='running' or rec.state=='paused' or rec.state=='starting' then return 'running' end
  return rec.unread==true and 'unread' or 'idle'
end
local function label(value, fallback)
  value = value or fallback
  assert(type(value) == "string" and #value > 0 and #value <= 1024 and not value:find("\0", 1, true), "invalid fleet metadata")
  return value
end
function M.new(opts)
  opts = opts or {}
  local limit=opts.max_records or 512
  assert(type(limit)=='number' and limit%1==0 and limit>=1 and limit<=4096,'invalid Fleet capacity')
  return setmetatable({ prefix=opts.prefix or serve.token(8), serial=0,
    max_records=limit, order={}, agents={}, owners={}, sources={},source_owners={},source_turns={}, evictions=0,listeners={},listener_errors={} }, Registry)
end
function Registry:watch(key,callback)
  assert(type(key)=='string'and #key>0 and #key<=128,'invalid Fleet observer key')
  if callback==nil then self.listeners[key]=nil;return end
  assert(type(callback)=='function','invalid Fleet observer')
  local count=0;for _ in pairs(self.listeners)do count=count+1 end
  assert(self.listeners[key]or count<8,'Fleet observer capacity reached')
  self.listeners[key]=callback;self.listener_errors[key]=nil
end
function Registry:_changed()
  local pending={};for key,callback in pairs(self.listeners)do pending[#pending+1]={key,callback}end
  for _,v in ipairs(pending)do if self.listeners[v[1]]==v[2]then
    local ok,why=pcall(v[2],self)
    if not ok then self.listeners[v[1]]=nil;self.listener_errors[v[1]]=tostring(why):sub(1,256)end
  end end
end
-- set_source(name, source[, owner]): rows another part of the process owns
-- (serve, swarm, a registered roster source, a remote host's view). owner is
-- that part's adapter: per-action functions (focus, stop, prompt, interrupt,
-- approve, resume), each fn(row, payload), and/or command(row, action,
-- payload), one handler for every action it has no function for. A row offers
-- an action only through its own capabilities table, so the owner says per
-- row what it can do; the server's command route reaches the owner through
-- Registry:control (BBONE-205).
function Registry:set_source(name, source, owner)
  assert(type(name)=="string" and #name>0 and #name<=128 and (source==nil or type(source)=="function"), "invalid fleet source")
  assert(owner==nil or type(owner)=='table','invalid Fleet source adapter')
  if owner then for _,action in ipairs{'focus','stop','prompt','interrupt','approve','resume','command'}do
    assert(owner[action]==nil or type(owner[action])=='function','invalid source capability')
  end end
  self.sources[name],self.source_owners[name]=source,source and owner or nil
  self:_changed()
end
function Registry:get(id)
  if self.agents[id]then return self.agents[id],self.owners[id]end
  for name,source in pairs(self.sources)do
    for _,rec in ipairs(source())do if rec.id==id then return rec,self.source_owners[name],name end end
  end
end
-- source_owner(row) -> the adapter of the source that listed row in the
-- last records(), or nil (an own agent, or a source without an adapter).
function Registry:source_owner(rec)
  local o=self.listed_owners and self.listed_owners[rec]
  return o or nil
end
-- source_row(id) -> row, owner, source name for a row a source lists (never
-- one of this registry's own agents), or nil.
function Registry:source_row(id)
  if id==nil or self.agents[id] then return nil end
  return self:get(id)
end
-- Identity across restarts (BMUX-143): ids are "external:<prefix>:<serial>".
-- persist(key) keeps the prefix and the serial high-water mark in the store
-- under key (one per endpoint or saved session), so a restarted server mints
-- ids in the same space without reusing one a client may still hold, and a
-- restored agent can keep the id it had (register's identity).
function Registry:_save()
  local store = self.identity_key and bog and bog.store
  if not store then return end
  pcall(store.kv_set, self.identity_key, require("json").encode({ v = 1, prefix = self.prefix, serial = self.serial }))
end
function Registry:persist(key)
  assert(type(key) == "string" and #key > 0 and #key <= 4096, "invalid Fleet identity key")
  local store = bog and bog.store
  if not (store and store.kv_get) then return nil, "store unavailable" end
  local okg, raw = pcall(store.kv_get, key)
  local okd, saved = pcall(require("json").decode, okg and raw or "")
  if okd and type(saved) == "table" and type(saved.prefix) == "string" and saved.prefix:match("^[%w]+$")
    and #saved.prefix <= 64 and math.tointeger(saved.serial) and saved.serial >= 0 then
    -- the larger serial: this process may already have minted ids
    self.prefix, self.serial = saved.prefix, math.max(self.serial, saved.serial)
  end
  self.identity_key = key
  self:_save()
  return true
end
function Registry:register(opts)
  opts = opts or {}
  local provider, name = label(opts.provider, "custom"), label(opts.name, "agent")
  -- a restored agent keeps its id at the next generation (BMUX-143). Never
  -- two runtimes under one id: a live holder makes the restore mint afresh;
  -- an ended record of that id gives its place up.
  local ident = opts.identity
  if ident then
    assert(type(ident.id) == "string" and #ident.id > 0 and #ident.id <= 256
      and math.tointeger(ident.generation) and ident.generation >= 1, "invalid restored identity")
    local old = self.agents[ident.id]
    if old and not (ended[old.state] or old.retired) then ident = nil
    elseif old then
      for i, other in ipairs(self.order) do if other == ident.id then table.remove(self.order, i); break end end
      self.agents[ident.id], self.owners[ident.id] = nil, nil
    end
  end
  if #self.order >= self.max_records then
    for i,id in ipairs(self.order) do
      local owner=self.owners[id]
      if (ended[self.agents[id].state] or self.agents[id].retired) and (not owner or owner.evictable_history==true) then
        table.remove(self.order,i);self.agents[id]=nil;self.owners[id]=nil;self.evictions=self.evictions+1;break
      end
    end
    assert(#self.order < self.max_records, "Fleet capacity reached")
  end
  local id, serial, generation
  if ident then
    id, generation = ident.id, ident.generation
    local p, n = id:match("^external:([%w]+):(%d+)$")
    serial = n and tonumber(n)
    if p == self.prefix and serial and serial > self.serial then self.serial = serial; self:_save() end
  else
    self.serial = self.serial + 1
    serial, generation = self.serial, 1
    id = "external:" .. self.prefix .. ":" .. serial
    self:_save()
  end
  local rec = { id=id, short_id="E"..tostring(serial or "?"), generation=generation, fleet_origin="external",
    provider=provider, name=name, kind=name, cwd=opts.cwd,
    thread_id=opts.thread_id, branch=opts.branch, model=opts.model,
    session_id=opts.session_id, parent=opts.parent, state="starting",
    activity="starting process", capabilities={}, bytes=0, tools=0,
    t0=os.time(), lines={}, partial="" }
  self.agents[id]=rec
  local position=#self.order+1
  if rec.parent then
    for i,other in ipairs(self.order)do
      if other==rec.parent or self.agents[other].parent==rec.parent then position=i+1 end
    end
  end
  if position<=#self.order then table.insert(self.order,position,id)else self.order[#self.order+1]=id end
  self:_changed();return rec
end
function Registry:bind(id, generation, owner)
  local rec = assert(self.agents[id], "unknown agent")
  assert(rec.generation==generation and not ended[rec.state] and not rec.retired, "stale agent runtime")
  assert(not self.owners[id], "agent runtime already has an adapter")
  assert(type(owner)=="table", "invalid agent adapter")
  assert(owner.evictable_history==nil or type(owner.evictable_history)=='boolean','invalid history policy')
  for _,action in ipairs{"poll","focus","stop","prompt","interrupt","approve"} do
    assert(owner[action]==nil or type(owner[action])=="function", "invalid adapter capability")
  end
  self.owners[id]=owner
  rec.capabilities={ focus=owner.focus~=nil, stop=owner.stop~=nil }
  self:_changed()
end
-- answered(rec, result): keep what an agent said to a command. control_result
-- is the last one; control_results the last few, so that two clients talking to
-- one agent each find their own.
M.RESULTS=8
function M.answered(rec,result)
  rec.control_result=result
  local all=rec.control_results or {};rec.control_results=all
  all[#all+1]=result;if #all>M.RESULTS then table.remove(all,1)end
end
function Registry:update(id, generation, fields)
  local rec=self.agents[id]
  if not rec or rec.generation~=generation then return nil,"stale agent runtime" end
  if fields.state then assert(states[fields.state], "invalid agent state") end
  local was=rec.state
  for _,key in ipairs{"state","pid","exit_status","term_signal","bytes","activity","error","session_id","model","input_revision","draft_bytes","request","control_result","parent_session_id","attention","reported_event","reported_at","provider_session","title","bells","notifications","notification","cost_usd","tail","unread","commands"} do
    if fields[key]~=nil then rec[key]=fields[key] end
  end
  -- a turn that ends leaves the row unread; the next one starts it afresh
  if working[rec.state] then rec.unread=false
  elseif working[was] and rec.state=='idle' then rec.unread=true end
  if rec.state~='failed' then rec.failure_seen=nil end
  for _,result in ipairs(fields.control_results or {})do M.answered(rec,result)end
  if fields.attention==true and fields.reported_at and fields.reported_at==rec.attention_seen then rec.attention=false end
  if fields.capabilities then
    local owner=self.owners[id] or {}
    for _,action in ipairs{'prompt','interrupt','approve'}do rec.capabilities[action]=fields.capabilities[action]==true and type(owner[action])=='function' end
  end
  if ended[rec.state] then
    rec.attention=false;rec.unread=false
    rec.t_end=rec.t_end or os.time()
    for _,action in ipairs{'stop','prompt','interrupt','approve'}do rec.capabilities[action]=false end
    rec.request=false
  end
  self:_changed();return rec
end
function Registry:retire(id, generation, state, error)
  assert(ended[state or "stopped"] or state=='unreachable', "retirement requires a terminal state")
  local rec,err=self:update(id,generation,{state=state or "stopped",error=error})
  if not rec then return nil,err end
  self.owners[id]=nil;rec.capabilities={};rec.retired=true;rec.attention=false;rec.t_end=rec.t_end or os.time()
  self:_changed();return rec
end
-- remove(id, generation): drop a record with no history to keep. An attached
-- agent (BMUX-162, lua/manualfleet.lua) is a view of a process the server
-- does not own; once it has gone there is nothing to relaunch or inspect, so
-- it leaves the roster instead of lingering as a stopped row.
function Registry:remove(id, generation)
  local rec=self.agents[id]
  if not rec or rec.generation~=generation then return nil,"stale agent runtime" end
  for i,other in ipairs(self.order)do if other==id then table.remove(self.order,i);break end end
  self.agents[id],self.owners[id]=nil,nil
  self:_changed();return true
end
function Registry:control(id, generation, action, payload)
  local rec,owner=self:get(id)
  if not rec or rec.generation~=generation then return nil,"stale agent runtime" end
  local fn=owner and owner[action]
  if type(fn)~="function" and owner and type(owner.command)=="function" then
    fn=function(r,p)return owner.command(r,action,p)end
  end
  if type(fn)~="function" or type(rec.capabilities)~="table" or not rec.capabilities[action] then
    return nil,"agent does not support "..tostring(action)
  end
  local result,why=fn(rec,payload)
  if action=='focus' and result then rec.attention=false;rec.unread=false;rec.attention_seen=rec.reported_at end
  return result,why
end
-- The person has looked at this agent (BMUX-42): clear its attention without
-- a focus capability, as when its view becomes the focused pane. The same
-- reported event cannot raise it again (see update above).
function Registry:seen(id)
  local rec=self.agents[id]
  if not rec then
    local turn=self.source_turns[id]
    if not turn or not (turn.unread or turn.failed and not turn.failure_seen) then return false end
    turn.unread=false;turn.failure_seen=turn.failed;self:_changed();return true
  end
  local failure=rec.state=='failed' and not rec.failure_seen
  if rec.attention~=true and rec.unread~=true and not failure then return false end
  if rec.attention==true then rec.attention_seen=rec.reported_at end
  rec.attention=false;rec.unread=false;rec.failure_seen=failure or rec.failure_seen
  self:_changed();return true
end
-- The turns of rows a source lists, which are made afresh on every ask: the
-- same busy-then-idle rule as update(). A client's view of another host
-- (fleet_remote) carries that host's own state, and a scheduler actor is idle
-- between any two messages, so neither is followed.
function Registry:_source_turn(rec)
  if rec.fleet_remote or rec.source=='swarm' or rec.source=='thread' then return end
  local turn=self.source_turns[rec.id]
  if not turn then turn={};self.source_turns[rec.id]=turn end
  if working[rec.state] then turn.unread=false
  elseif turn.working and rec.state=='idle' then turn.unread=true end
  turn.working=working[rec.state]==true;rec.unread=turn.unread==true or nil
  turn.failed=rec.state=='failed'
  if not turn.failed then turn.failure_seen=nil end
  rec.failure_seen=turn.failure_seen
end
function Registry:poll(id)
  local function refresh(id)
    local rec,owner=self.agents[id],self.owners[id]
    if owner and owner.poll and not ended[rec.state] then
      local ok,fields=pcall(owner.poll,rec)
      if ok and fields then self:update(id,rec.generation,fields)
      elseif not ok then self:update(id,rec.generation,{state="unreachable",error=tostring(fields):sub(1,1024)}) end
    end
  end
  if id~=nil then refresh(id)else for _,key in ipairs(self.order)do refresh(key)end end
end
function Registry:records()
  local out,seen={},{}
  -- which source adapter listed each row, for a reader that must say what a
  -- sourced row can do without listing the sources again (source_owner)
  local owners=setmetatable({},{__mode='k'})
  local names={};for name in pairs(self.sources) do names[#names+1]=name end;table.sort(names)
  for _,name in ipairs(names) do
    for _,rec in ipairs(self.sources[name]()) do
      assert(rec.id~=nil and not seen[rec.id], "duplicate fleet identity")
      out[#out+1]=rec;seen[rec.id]=true
      if type(rec)=='table'then owners[rec]=self.source_owners[name]or false;self:_source_turn(rec)end
    end
  end
  self.listed_owners=owners
  for id in pairs(self.source_turns)do if not seen[id]then self.source_turns[id]=nil end end
  for _,id in ipairs(self.order) do
    assert(not seen[id],"duplicate fleet identity");out[#out+1]=self.agents[id]
  end
  return out
end
M.default=M.new()
return M
