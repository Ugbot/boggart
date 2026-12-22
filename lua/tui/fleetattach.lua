-- fleetattach.lua -- a TUI started by hand in a bmux pane joins that server's
-- Fleet (BMUX-162).
--
-- A TUI that Fleet launched inherits an agent channel (lua/agent_channel,
-- adopted in tui/agentbridge.lua). One a person started in a plain pane has
-- none, so remote clients could neither see it nor prompt it. When the pane
-- names its server (BOGGART_SOCKET, BOGGART_PANE_ID, BOGGART_PANE_TOKEN) this
-- module registers the TUI as provider "attached" over the pane socket
-- (lua/manualfleet.lua) and gives the ordinary agent bridge a channel whose
-- frames travel in /bmux/agents/sync requests. Prompts, interrupts and
-- approvals then reach the TUI exactly as they reach a launched one: through
-- the bridge's own checks (draft, dialogs, approval ids).
--
-- The pane socket only answers requests, so the channel syncs on a short
-- clock; the sync is the heartbeat that keeps the row. A clean exit says
-- goodbye so the row leaves at once. `boggart config set bmux.join off` (or
-- BOGGART_BMUX_JOIN=0) keeps a TUI out of Fleet.
local uv=require 'uv';local json=require 'json'
local M={}
M.SYNC_MS=300

-- enabled() -> whether this TUI may join; the user's choice, then the env
function M.enabled()
  local env=os.getenv('BOGGART_BMUX_JOIN')
  if env=='0' or env=='off' or env=='false' then return false end
  local okc,v=pcall(function()return require('threadconfig').user('bmux.join')end)
  if okc and (v=='off' or v=='false')then return false end
  return true
end

-- pane() -> {socket, pane, token} when this process runs in a bmux pane
function M.pane()
  local socket,pane,token=os.getenv('BOGGART_SOCKET'),os.getenv('BOGGART_PANE_ID'),os.getenv('BOGGART_PANE_TOKEN')
  if not (socket and socket:sub(1,1)=='/' and pane and pane~='' and token and token~='')then return nil end
  return {socket=socket,pane=pane,token=token}
end

local Channel={};Channel.__index=Channel

-- the bridge's side: what agentcontrol's pipe offers a launched TUI
function Channel:send(bytes)
  if self.closed then return nil,'closed' end
  if #self.outbox>=64 then return nil,'outbox full' end
  self.outbox[#self.outbox+1]=bytes;self:_kick();return true
end
function Channel:receive()return table.remove(self.inbox,1)end
function Channel:revision()return self.rev end
function Channel:state()return {closed=self.closed}end

function Channel:_post(path,body,cb)
  body.pane,body.pane_token=self.ctx.pane,self.ctx.token
  local okr=pcall(require('terminal.transport').request,{socket=self.ctx.socket,method='POST',path=path,
    body=json.encode(body),timeout_ms=3000},function(why,raw,status)
      local okd,dec=pcall(json.decode,raw or '')
      cb(why,status,okd and type(dec)=='table' and dec or nil)
    end)
  if not okr then cb({message='request failed'},nil,nil)end
end

-- one sync in flight at a time; frames sent meanwhile go with the next
function Channel:_kick()
  if self.closed or self.inflight or not self.agent_id then return end
  self.inflight=true
  local frames=self.outbox;self.outbox={}
  self:_post('/bmux/agents/sync',{agent_id=self.agent_id,lease=self.lease,pid=self.pid,
    frames=#frames>0 and frames or json.array},function(why,status,dec)
    self.inflight=false
    if self.closed then return end
    if why or status~=200 or not dec then
      -- the server forgot us (restart, expiry, a refused frame): stop quietly;
      -- the TUI itself carries on
      self:close(true);return
    end
    local list=type(dec.frames)=='table' and dec.frames or {}
    for _,f in ipairs(list)do
      if type(f)=='string' then self.inbox[#self.inbox+1]=f;self.rev=self.rev+1 end
    end
    if #list>0 and self.on_frames then self.on_frames()end
    if #self.outbox>0 then self:_kick()end
  end)
end

-- close(quiet): leave the roster. The goodbye is waited for briefly, so a TUI
-- that quits takes its row with it rather than leaving it to expire.
function Channel:close(quiet)
  if self.closed then return end
  self.closed=true;self.rev=self.rev+1
  if self.timer then self.timer:stop();self.timer:close();self.timer=nil end
  if quiet or not self.agent_id then return end
  local done=false
  self:_post('/bmux/agents/detach',{agent_id=self.agent_id,lease=self.lease},function()done=true end)
  local deadline=uv.hrtime()+500e6
  while not done and uv.hrtime()<deadline do uv.run('once')end
end

-- attach(st, on_frames) -> bridge | nil. on_frames runs when a sync brought
-- frames in, so the TUI can poll its bridge without waiting for a key.
function M.attach(st,on_frames)
  if not M.enabled()then return nil end
  local ctx=M.pane();if not ctx then return nil end
  local ch=setmetatable({ctx=ctx,inbox={},outbox={},rev=0,pid=uv.os_getpid(),on_frames=on_frames},Channel)
  local session=st.coord and st.coord.session
  local name='boggart'..((session and session.title and session.title~='')and (': '..tostring(session.title)) or '')
  local done,ok=false,false
  ch:_post('/bmux/agents/attach',{name=name:sub(1,256),cwd=uv.cwd(),pid=ch.pid},function(why,status,dec)
    done=true
    if why or status~=201 or not dec or type(dec.agent_id)~='string' or type(dec.lease)~='string' then return end
    ch.agent_id,ch.lease,ok=dec.agent_id,dec.lease,true
  end)
  local deadline=uv.hrtime()+2e9
  while not done and uv.hrtime()<deadline do uv.run('once')end
  if not ok then ch.closed=true;return nil end
  local every=math.max(50,math.min(2000,M.SYNC_MS))
  ch.timer=uv.new_timer()
  ch.timer:start(0,every,function()ch:_kick()end)
  ch.timer:unref()
  return require('tui.agentbridge').new(st,ch)
end

return M
