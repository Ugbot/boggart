local core=require 'core'
local uv=require 'uv'
local registry=require('fleet').default
local M={}
function M.start()
  if M.server then return end
  local template=bog.userdir..'/bmux-XXXXXX'
  if #template>80 then template=sys.tmpdir()..'/boggart-bmux-XXXXXX'end
  if #template>80 then template='/tmp/boggart-bmux-XXXXXX'end
  local directory,why_dir=uv.fs_mkdtemp(template);assert(directory,why_dir)
  M.service=require('manualfleet').new{registry=registry,clock=system.get_time,changed=function()core.redraw=true end}
  local server,why=serve.listen{socket=directory..'/control.sock',body_limit=32768,
    handler=function(req)return M.service:handle(req)end}
  if not server then uv.fs_rmdir(directory);error(why)end
  M.server,M.directory,M.socket=server,directory,directory..'/control.sock'
  if os.getenv('BOGGART_AGENT_HOOKS')~='0' then
    local why
    M.hooks,why=require('agenthooks').install{directory=directory,
      executable=require('core.agentlauncher').boggart_command(),path=os.getenv('PATH'),cwd=uv.cwd(),
      previous_bin=os.getenv('BOGGART_AGENT_BIN')}
    if not M.hooks then core.log('Automatic agent wrappers unavailable: %s',tostring(why))end
  end
  -- discovery (BMUX-337): a provider CLI that reached a Studio pane without
  -- the PATH wrapper (an absolute path, an alias, a reset PATH) is listed
  -- from the pane's foreground job, as a serve's pane sweep lists it
  M.discover=require('bmux.discover').new{registry=registry,service=M.service,
    changed=function()core.redraw=true end,
    focus=function(entry)local view=entry.view;return view and require('shell.workspaces.bmux').show(view)end}
  local next_sweep=0
  core.add_thread(function()
    while M.server==server do
      M.service:expire()
      if system.get_time()>=next_sweep then next_sweep=system.get_time()+M.SWEEP_SECONDS;M.sweep()end
      coroutine.yield(.25)
    end
  end)
end
M.SWEEP_SECONDS=1
-- view -> the terminal owner the sweep reads. Weak: a view that is gone
-- without a revoke ends its row at the next sweep.
M.views=setmetatable({},{__mode='k'})
function M.sweep()
  if not M.discover then return end
  local panes={}
  for view,entry in pairs(M.views)do
    entry.term=view.terminal;entry.closed=view.terminal==nil or view.dead==true
    if view.manual_pane then panes[entry]=view.manual_pane end
  end
  pcall(M.discover.sweep,M.discover,panes)
end
function M.attach(view,cwd,rec)
  M.start();local revision=-1;local alive=true
  local pane=M.service:pane{cwd=cwd,focus=function()return require('shell.workspaces.bmux').show(view)end,
    alive=function()
      if not view.terminal then return false end
      local current=view.terminal:process_revision()
      if current~=revision then revision=current;local state=view.terminal:process_state();alive=state and not state.exited end
      return alive
    end}
  view.manual_pane=pane.id
  -- a pane a Fleet launch made is that agent's own row, never a discovery
  if not rec then M.views[view]={view=view,cwd=cwd}end
  -- A Studio pane is not a serve terminal: an id inherited from an outer serve
  -- pane would point `boggart ctl read-screen` at the wrong terminal.
  local env={'BOGGART_SOCKET='..M.socket,'BOGGART_PANE_ID='..pane.id,'BOGGART_PANE_TOKEN='..pane.token,'BOGGART_TERMINAL_ID='}
  if rec and rec.provider=='claude' then
    local entry=M.service:observe(rec,pane);view.provider_events=entry.events
    env[#env+1]='BOGGART_AGENT_ID='..rec.id;env[#env+1]='BOGGART_AGENT_EVENT_TOKEN='..entry.event_token
    env[#env+1]='BOGGART_AGENT_PROVIDER='..rec.provider;rec.pane_id=pane.id
  end
  if M.hooks then env[#env+1]='PATH='..M.hooks.path;env[#env+1]='BOGGART_AGENT_BIN='..M.hooks.bin end
  return env
end
function M.revoke(view)
  if M.service and view.manual_pane then M.service:revoke(view.manual_pane);view.manual_pane=nil end
  local entry=M.views[view]
  if entry then M.views[view]=nil;if M.discover then M.discover:_end(entry,'owning pane closed; exit status unknown')end end
end
function M.shutdown()
  if not M.server then return end
  if M.discover then M.discover:close();M.discover=nil end
  for id in pairs(M.service.panes)do M.service:revoke(id)end
  M.server:stop();M.server=nil
  if M.hooks then M.hooks:cleanup();M.hooks=nil end
  uv.fs_rmdir(M.directory)
end
local quit=core.quit
function core.quit(...)
  local result=quit(...);if core.quit_requested then M.shutdown()end;return result
end
return M
