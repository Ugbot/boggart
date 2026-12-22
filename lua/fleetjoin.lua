-- fleetjoin.lua -- the client side of an attached Fleet agent (BMUX-162).
--
-- An agent that a bmux server did not launch, and so has no inherited agent
-- channel, joins that server's Fleet as provider "attached" (the server side
-- is lua/manualfleet.lua). It gets a channel with the shape of the pipe a
-- launched agent has (send, receive, revision, state, close), whose frames
-- travel in sync requests: the frames it sent go up, the server's come back
-- in the reply. The server only answers requests, so the channel syncs on a
-- short clock; the sync is also the heartbeat that keeps the row.
--
-- Two doors lead to the same service:
--   * a TUI started by hand in a bmux pane posts to the pane socket's
--     /bmux/agents/{attach,sync,detach} with its pane id and pane token
--     (lua/tui/fleetattach.lua);
--   * Studio's embedded agent view, which runs in no pane, posts to the
--     server's own authenticated control socket at /fleet/attach,
--     /fleet/attach/sync and /fleet/attach/detach (studio/data/core/agentjoin.lua).
-- `boggart config set bmux.join off` (or BOGGART_BMUX_JOIN=0) keeps both out.
local uv=require 'uv'
local M={}
M.SYNC_MS=300
-- how long a sync whose answers keep timing out is retried; past the
-- server's own ATTACH_TTL (lua/manualfleet.lua) it has dropped the row anyway
M.RETRY_SECS=10
-- an attach answer is waited for this long (an agent does not block on it:
-- see connect_wait's late); a sync's is short, as it is retried
M.ATTACH_MS=15000

-- enabled() -> whether this process may join; the user's choice, then the env
function M.enabled()
  local env=os.getenv('BOGGART_BMUX_JOIN')
  if env=='0' or env=='off' or env=='false' then return false end
  local okc,v=pcall(function()return require('threadconfig').user('bmux.join')end)
  if okc and (v=='off' or v=='false')then return false end
  return true
end

local Channel={};Channel.__index=Channel

-- the bridge's side: what agentcontrol's pipe offers a launched agent
function Channel:send(bytes)
  if self.closed then return nil,'closed' end
  if #self.outbox>=64 then return nil,'outbox full' end
  self.outbox[#self.outbox+1]=bytes;self:_kick();return true
end
function Channel:receive()return table.remove(self.inbox,1)end
function Channel:revision()return self.rev end
function Channel:state()
  return {closed=self.closed,agent_id=self.agent_id,syncs=self.syncs,last_status=self.last_status,
    inflight=self.inflight==true,outbox=#self.outbox,inbox=#self.inbox,sent_frames=self.sent_frames}
end

-- one sync in flight at a time; frames sent meanwhile go with the next.
-- Each sync is numbered. One whose answer timed out goes again unchanged,
-- under its number: the server may have taken its frames and drained its own
-- into the answer that was lost, and it answers a repeat with that same
-- answer instead of taking the frames twice (BTEST-38). A timeout means a
-- slow server, not a gone one; it keeps the row for ATTACH_TTL without a sync.
function Channel:_kick()
  if self.closed or self.inflight or not self.agent_id then return end
  self.inflight=true
  local batch=self.unanswered
  if not batch then
    local frames=self.outbox;self.outbox={}
    self.sent_frames=(self.sent_frames or 0)+#frames
    self.seq=(self.seq or 0)+1
    batch={seq=self.seq,frames=#frames>0 and frames or require('json').array}
  end
  self.door.post(self.door.paths.sync,{agent_id=self.agent_id,lease=self.lease,pid=self.pid,
    seq=batch.seq,frames=batch.frames},function(why,status,dec)
    self.inflight=false;self.syncs=(self.syncs or 0)+1;self.last_status=status or (why and (why.message or why.kind))
    if self.closed then return end
    if why and why.kind=='timeout' and not status then
      self.unanswered=batch;self.slow_since=self.slow_since or uv.hrtime()
      if uv.hrtime()-self.slow_since<M.RETRY_SECS*1e9 then return end
    end
    self.unanswered,self.slow_since=nil,nil
    if why or status~=200 or not dec then
      -- the server forgot us (restart, expiry, a refused frame): stop quietly;
      -- the agent itself carries on
      self:close(true);return
    end
    local list=type(dec.frames)=='table' and dec.frames or {}
    for _,f in ipairs(list)do
      if type(f)=='string' then self.inbox[#self.inbox+1]=f;self.rev=self.rev+1 end
    end
    if #list>0 and self.on_frames then pcall(self.on_frames)end
    if #self.outbox>0 then self:_kick()end
  end)
end

-- close(quiet): leave the roster. The goodbye is waited for briefly (wait,
-- default true), so an agent that quits takes its row with it rather than
-- leaving it to expire.
function Channel:close(quiet,wait)
  if self.closed then return end
  self.closed=true;self.rev=self.rev+1
  if self.timer then self.timer:stop();self.timer:close();self.timer=nil end
  if self.on_close then pcall(self.on_close,quiet)end
  if quiet or not self.agent_id then return end
  local done=false
  self.door.post(self.door.paths.detach,{agent_id=self.agent_id,lease=self.lease},function()done=true end)
  if wait==false then return end
  local deadline=uv.hrtime()+500e6
  while not done and uv.hrtime()<deadline do uv.run('once')end
end

-- connect(door, meta, callback, opts) -> channel. door = {post = fn(path,
-- body, cb(why, status, decoded)), paths = {attach, sync, detach}}; meta =
-- {name, cwd?, pid?}. callback(channel | nil, why) runs once the server
-- answered. opts.on_frames runs when a sync brought frames in; opts.on_close
-- when the channel closes (quiet = the server dropped it).
function M.connect(door,meta,callback,opts)
  opts=opts or {}
  local ch=setmetatable({door=door,inbox={},outbox={},rev=0,pid=meta.pid or uv.os_getpid(),
    on_frames=opts.on_frames,on_close=opts.on_close},Channel)
  door.post(door.paths.attach,{name=tostring(meta.name or 'boggart'):sub(1,256),cwd=meta.cwd or uv.cwd(),pid=ch.pid},
    function(why,status,dec)
      if ch.closed then return end
      if why or status~=201 or not dec or type(dec.agent_id)~='string' or type(dec.lease)~='string' then
        ch.closed=true;callback(nil,why or ('attach refused ('..tostring(status)..')'));return
      end
      ch.agent_id,ch.lease,ch.generation=dec.agent_id,dec.lease,dec.generation
      local every=math.max(50,math.min(2000,opts.sync_ms or M.SYNC_MS))
      ch.timer=uv.new_timer()
      ch.timer:start(0,every,function()ch:_kick()end)
      ch.timer:unref()
      callback(ch)
    end)
  return ch
end

-- connect_wait(door, meta, opts, secs?) -> channel | nil: connect, running the
-- loop until the server answers (a TUI attaching before its first frame).
-- With opts.late, an answer that comes after secs is not thrown away:
-- late(channel) runs when it does. A loaded server can take longer than a
-- TUI should block its start, and the agent must still join (BTEST-38).
function M.connect_wait(door,meta,opts,secs)
  opts=opts or {}
  local done,got,waiting=false,nil,true
  local ch=M.connect(door,meta,function(c)
    done=true;got=c
    if c and not waiting then opts.late(c)end
  end,opts)
  local deadline=uv.hrtime()+(secs or 2)*1e9
  -- wakes the loop at the deadline: with no other event due, uv.run('once')
  -- would sleep past it until the answer came
  local wake=uv.new_timer();wake:start(math.max(1,math.ceil((secs or 2)*1000)),0,function()end)
  while not done and uv.hrtime()<deadline do uv.run('once')end
  wake:stop();wake:close()
  waiting=false
  if not done and not opts.late then ch.closed=true end
  return got
end

-- control_door{socket, token} -> a door to a server's own control socket
-- (the native client authenticates with the server's token)
function M.control_door(opts)
  local client=require('terminal.client').new{socket=opts.socket,token=opts.token,timeout_ms=3000}
  local attach_client=require('terminal.client').new{socket=opts.socket,token=opts.token,timeout_ms=M.ATTACH_MS}
  return {client=client,attach_client=attach_client,paths={attach='/fleet/attach',sync='/fleet/attach/sync',detach='/fleet/attach/detach'},
    post=function(path,body,cb)
      local via=path=='/fleet/attach' and attach_client or client
      local okr=pcall(via.request,via,'POST',path,body,function(why,value,status)
        if why and why.response and type(why.response)=='table' then cb(why,status,why.response);return end
        cb(why,status,type(value)=='table' and value or nil)
      end)
      if not okr then cb({message='request failed'},nil,nil)end
    end}
end

return M
