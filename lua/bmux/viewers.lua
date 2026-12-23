-- Which layout observers have their window in front (BMUX-42).
--
-- An attached client is not a person looking: the window may be behind others.
-- A client may therefore name itself when it opens /layout/stream and report
-- its window's focus with POST /layout/focus. Only a client that has reported
-- "not focused" stops counting; one that never names itself or never reports
-- (an older client, a terminal without focus reporting) counts while attached.
--
-- A named client's stream gets a channel of its own, because that is how the
-- native server can tell whether that one stream is still open: a report dies
-- with its stream and needs no lease or timer.
local M={HEADER='x-boggart-layout-client'}
local Viewers={};Viewers.__index=Viewers
local by_server=setmetatable({},{__mode='k'})
function M.of(server)
  local self=by_server[server]
  -- held weakly: the value of a weak-keyed table must not keep its key alive
  if not self then self=setmetatable({ref=setmetatable({server=server},{__mode='v'}),named={}},Viewers);by_server[server]=self end
  return self
end
function M.valid_id(id)return type(id)=='string' and #id>=8 and #id<=32 and id:match('^[%w_-]+$')~=nil end
local function shared(host_id)return 'layout:'..host_id end
local function private(host_id,id)return shared(host_id)..':'..id end
-- open(host_id, id|nil) -> the channel a new stream observes
function Viewers:open(host_id,id)
  if not M.valid_id(id)or #private(host_id,id)>128 then return shared(host_id)end
  local own=private(host_id,id)
  for channel in pairs(self.named)do
    if channel~=own and self.ref.server:clients(channel)==0 then self.named[channel]=nil end
  end
  self.named[own]=self.named[own]or{host_id=host_id}
  return own
end
-- report(host_id, id, focused) -> true, or nil when that client is not attached
function Viewers:report(host_id,id,focused)
  local channel=private(host_id,id);local record=self.named[channel]
  if not record or self.ref.server:clients(channel)==0 then return nil end
  record.focused=focused;return true
end
-- viewing(host_id) -> is any attached client possibly in front of the person?
function Viewers:viewing(host_id)
  local server=self.ref.server
  if server:clients(shared(host_id))>0 then return true end
  for channel,record in pairs(self.named)do
    if record.host_id==host_id and record.focused~=false and server:clients(channel)>0 then return true end
  end
  return false
end
function Viewers:broadcast(host_id,data)
  local server=self.ref.server
  local function send(channel)if server:clients(channel)>0 then server:broadcast('message',data,channel)end end
  send(shared(host_id))
  for channel,record in pairs(self.named)do if record.host_id==host_id then send(channel)end end
end
return M
