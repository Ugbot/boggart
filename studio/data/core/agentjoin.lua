-- agentjoin.lua -- Studio's embedded agent view joins the local bmux
-- server's Fleet (BMUX-162).
--
-- The agent view runs in Studio's own process, in no pane, so it cannot
-- join as a hand-started TUI does (lua/tui/fleetattach.lua). Once Studio
-- has joined its project's server (core.bmuxagents start), this registers
-- the view as provider "attached" over the server's own control socket,
-- with the token Studio already holds (lua/fleetjoin.lua control_door), and
-- puts the view under the agent-control frames through
-- lua/agentviewbridge.lua: remote clients see its state, a Fleet prompt goes
-- into its composer queue, and interrupts and approvals reach it. `boggart
-- config set bmux.join off` (or BOGGART_BMUX_JOIN=0) keeps it out.
local core=require 'core'
local join=require 'fleetjoin'
local M={}
M.POLL_S=0.05

local state={}

-- start{socket, token} -> true when an attach was sent
function M.start(opts)
  state.started=(state.started or 0)+1
  if state.channel or not join.enabled() then return nil end
  local view=core.studio and core.studio.view
  if not view or type(view.input_text)~='function' then state.error='no agent view';return nil end
  local okd,door=pcall(join.control_door,{socket=opts.socket,token=opts.token})
  if not okd then state.error=tostring(door);return nil end
  local title=bog and bog.session and bog.session.title
  local name='Studio'..((type(title)=='string' and title~='') and (': '..title) or '')
  state.door=door
  state.channel=join.connect(door,{name=name,cwd=core.project_dir},function(ch,why)
    if not ch then state.channel=nil;state.error=type(why)=='table' and (why.message or why.kind) or tostring(why);return end
    local bridge=require('agentviewbridge').new(view,ch)
    state.bridge=bridge
    -- its own clock, not the view's update: the view may be off screen (the
    -- bmux workspace in front) and is still the agent Fleet sees
    core.add_thread(function()
      while state.bridge==bridge do
        local ok,err=pcall(bridge.poll,bridge)
        if not ok then core.error('Fleet attachment: %s',tostring(err))end
        coroutine.yield(M.POLL_S)
      end
    end)
    core.redraw=true
  end,{on_frames=function()core.redraw=true end,on_close=function()state.bridge=nil;state.channel=nil end})
  return true
end

function M.bridge()return state.bridge end
-- status() -> what the attachment is doing, for diagnostics
function M.status()
  return {enabled=join.enabled(),connecting=state.channel~=nil and state.bridge==nil,joined=state.bridge~=nil,
    error=state.error,started=state.started,bound=state.bridge and state.bridge.id or nil,
    channel=state.channel and state.channel:state() or nil}
end

function M.stop()
  local ch=state.channel
  state.bridge,state.channel=nil,nil
  if ch then pcall(ch.close,ch,false,false)end
  if state.door and state.door.client then
    -- the goodbye is already queued; let it go before the client closes
    local door=state.door;state.door=nil
    core.add_thread(function()coroutine.yield(1);door.client:close();if door.attach_client then door.attach_client:close()end end)
  end
end

return M
