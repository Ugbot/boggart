-- fleetattach.lua -- a TUI started by hand in a bmux pane joins that server's
-- Fleet (BMUX-162).
--
-- A TUI that Fleet launched inherits an agent channel (lua/agent_channel,
-- adopted in tui/agentbridge.lua). One a person started in a plain pane has
-- none, so remote clients could neither see it nor prompt it. When the pane
-- names its server (BOGGART_SOCKET, BOGGART_PANE_ID, BOGGART_PANE_TOKEN) this
-- module registers the TUI as provider "attached" over the pane socket
-- (lua/manualfleet.lua) and gives the ordinary agent bridge the channel of
-- lua/fleetjoin.lua, whose frames travel in /bmux/agents/sync requests.
-- Prompts, interrupts and approvals then reach the TUI exactly as they reach
-- a launched one: through the bridge's own checks (draft, dialogs, approval
-- ids). `boggart config set bmux.join off` (or BOGGART_BMUX_JOIN=0) keeps a
-- TUI out of Fleet.
local uv=require 'uv';local json=require 'json';local join=require 'fleetjoin'
local M={}
M.SYNC_MS=join.SYNC_MS
M.enabled=join.enabled

-- pane() -> {socket, pane, token} when this process runs in a bmux pane
function M.pane()
  local socket,pane,token=os.getenv('BOGGART_SOCKET'),os.getenv('BOGGART_PANE_ID'),os.getenv('BOGGART_PANE_TOKEN')
  if not (socket and socket:sub(1,1)=='/' and pane and pane~='' and token and token~='')then return nil end
  return {socket=socket,pane=pane,token=token}
end

-- the pane socket's routes, each request carrying the pane's credentials
local function pane_door(ctx)
  return {paths={attach='/bmux/agents/attach',sync='/bmux/agents/sync',detach='/bmux/agents/detach'},
    post=function(path,body,cb)
      body.pane,body.pane_token=ctx.pane,ctx.token
      local okr=pcall(require('terminal.transport').request,{socket=ctx.socket,method='POST',path=path,
        body=json.encode(body),timeout_ms=3000},function(why,raw,status)
          local okd,dec=pcall(json.decode,raw or '')
          cb(why,status,okd and type(dec)=='table' and dec or nil)
        end)
      if not okr then cb({message='request failed'},nil,nil)end
    end}
end

-- attach(st, on_frames) -> bridge | nil. on_frames runs when a sync brought
-- frames in, so the TUI can poll its bridge without waiting for a key.
function M.attach(st,on_frames)
  if not M.enabled()then return nil end
  local ctx=M.pane();if not ctx then return nil end
  local session=st.coord and st.coord.session
  local name='boggart'..((session and session.title and session.title~='')and (': '..tostring(session.title)) or '')
  local ch=join.connect_wait(pane_door(ctx),{name=name,cwd=uv.cwd(),pid=uv.os_getpid()},
    {on_frames=on_frames,sync_ms=M.SYNC_MS})
  if not ch then return nil end
  return require('tui.agentbridge').new(st,ch)
end

return M
