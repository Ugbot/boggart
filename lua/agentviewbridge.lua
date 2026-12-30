-- agentviewbridge.lua -- Studio's embedded agent view under Fleet control
-- (BMUX-162).
--
-- The agent-control frames of lua/agentcontrol.lua (bind, command; state,
-- result) mapped onto an agent view rather than a TUI: the counterpart of
-- lua/tui/agentbridge.lua for studio/data/core/agentview.lua. The view is
-- used only through what it already offers: input_text() (the draft),
-- busy, pending (an approval waiting for a decision), submit(),
-- run_slash(), cancel() and decide(). It carries no SDL dependency, so a
-- test can drive it with a stand-in view.
--
-- A Fleet prompt goes into the composer queue, not straight into a turn:
-- the frame arrives inside a socket callback, and the view starts turns from
-- its own update. pump(), called from the view's update, submits the head of
-- the queue once the view is idle with no dialog open; while a turn runs, the
-- prompt waits its turn there, as a follow-up typed during a turn would.
-- The checks are the TUI bridge's: the input revision, an empty draft, no
-- open approval or chooser, a bounded text, and only the git slash verbs it
-- allows run as commands.
local json=require 'json'
local M={};local Bridge={};Bridge.__index=Bridge
M.QUEUE_MAX=32
M.QUEUE_BYTES=262144

local function text(s,max)
  return type(s)=='string' and #s>0 and #s<=max and not s:find('\0',1,true) and utf8.len(s)~=nil
end
local function session()return bog and bog.session end

-- new(view, channel) -> bridge
function M.new(view,channel)
  if not channel then return nil end
  local s=session()
  return setmetatable({view=view,channel=channel,revision=0,draft=view:input_text() or '',
    session_id=s and s.id,serial=0,state_serial=0,queue={}},Bridge)
end

function Bridge:_pending()
  local p=self.view.pending
  return p and p.decision==nil and p or nil
end

function Bridge:observe()
  local draft=self.view:input_text() or '';local s=session();local sid=s and s.id
  if draft~=self.draft or sid~=self.session_id then
    self.draft,self.session_id=draft,sid;self.revision=self.revision+1
  end
  local pending=self:_pending()
  if pending~=self.pending then
    self.pending=pending;self.serial=self.serial+1
    self.request_id=pending and ('approval:'..self.serial) or nil
  end
end

function Bridge:send(value)
  value.v=1;value.id=self.id;value.generation=self.generation
  local ok,bytes=pcall(json.encode,value)
  if not ok or #bytes>65536 then self.channel:close(true);return nil end
  local sent=self.channel:send(bytes);if not sent then self.channel:close(true)end;return sent
end

function Bridge:publish()
  if not self.id then return end
  self:observe();local v=self.view;local s=session()
  local phase=self.pending and 'waiting_for_approval' or ((bog and bog.choice) or v.server_form) and 'waiting_for_answer'
    or (v.busy or #self.queue>0) and 'running' or 'idle'
  -- the host's state check wants a numeric session and a model string, even
  -- before the view has opened a session
  local model=v.model and v:model() or (s and s.model) or ''
  local value={type='state',session_id=s and tonumber(s.id) or 0,model=tostring(model):sub(1,1024),
    state=phase,input_revision=self.revision,draft_bytes=#self.draft,
    capabilities={prompt=true,interrupt=v.busy==true,approve=self.pending~=nil,worker_stop=false}}
  if s then
    local okl,spent=pcall(function()return require('limits').spent(s)end)
    if okl and spent then value.cost_usd=math.floor(spent*10000+0.5)/10000 end
  end
  if self.pending then
    value.request={id=self.request_id,kind='approval',name=tostring(self.pending.name or ''):sub(1,256),
      summary=tostring(self.pending.summary or self.pending.path or ''):sub(1,2048)}
  end
  local signature=json.encode(value)
  if signature~=self.signature then
    self.signature=signature;self.state_serial=self.state_serial+1;value.sequence=self.state_serial
    -- the hunk or command being asked about (BMUX-157); the request id stands
    -- for it in the signature, so it is only built for a state that is sent
    if value.request then require('askdiff').attach(value.request,self.pending)end
    self:send(value)
  end
end

function Bridge:_queued_bytes()
  local n=0;for _,t in ipairs(self.queue)do n=n+#t end;return n
end

function Bridge:command(cmd)
  local v=self.view
  if cmd.id~=self.id or cmd.generation~=self.generation then return nil,'stale runtime' end
  if type(cmd.command_seq)~='number' or cmd.command_seq%1~=0 or cmd.command_seq<1
    or cmd.command_seq>9007199254740991 or cmd.command_seq<=(self.command_seq or 0) then return nil,'replayed command' end
  self.command_seq=cmd.command_seq
  if cmd.action=='prompt' then
    if cmd.input_revision~=self.revision then return nil,'draft changed' end
    if #self.draft>0 or (bog and bog.choice) or self.pending then return nil,'human input or dialog owns the session' end
    if not text(cmd.text,16384) or not cmd.text:match('%S') then return nil,'invalid prompt' end
    if #self.queue>=M.QUEUE_MAX or self:_queued_bytes()+#cmd.text>M.QUEUE_BYTES then return nil,'composer queue full' end
    self.queue[#self.queue+1]=cmd.text
    return true
  elseif cmd.action=='interrupt' then
    if not v.busy then return nil,'no active turn' end
    v:cancel();return true
  elseif cmd.action=='approve' then
    if not self.pending or cmd.request_id~=self.request_id then return nil,'stale approval request' end
    if cmd.decision~='approve' and cmd.decision~='reject' then return nil,'invalid approval decision' end
    v:decide(cmd.decision);return true
  end
  return nil,'unsupported command'
end

-- pump() -> the prompt it started | nil: the head of the composer queue into
-- the view, once nothing else owns it
function Bridge:pump()
  local v=self.view
  if #self.queue==0 or v.busy or self:_pending() or (bog and bog.choice) then return nil end
  local t=table.remove(self.queue,1)
  if require('tui.agentbridge').allowed_slash(t) then v:run_slash(t)
  else v:submit(t) end
  return t
end

-- poll(): the server's frames in, then the view's state out
function Bridge:poll()
  if self.channel.closed then return end
  self:observe()
  for _=1,64 do
    local bytes=self.channel:receive();if not bytes then break end
    local ok,cmd=pcall(json.decode,bytes)
    if not ok or type(cmd)~='table' or cmd.v~=1 then self.channel:close(true);return end
    if not self.id and cmd.type=='bind' and text(cmd.id,128) and type(cmd.generation)=='number'
      and cmd.generation%1==0 and cmd.generation>=1 then
      self.id,self.generation=cmd.id,cmd.generation
    elseif self.id and cmd.type=='command' and text(cmd.command_id,128) then
      local accepted,error=self:command(cmd)
      self:send{type='result',command_id=cmd.command_id,accepted=accepted==true,error=error}
      self:observe()
    else self.channel:close(true);return end
  end
  self:pump()
  self:publish()
end

function Bridge:close(wait)self.channel:close(false,wait)end

return M
