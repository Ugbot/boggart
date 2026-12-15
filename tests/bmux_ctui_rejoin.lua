if package.config:sub(1,1)=='\\'then return 0 end
-- Ctrl-B r after a real server restart joins the new layout host explicitly.
local uv=require 'uv';local proc=require 'proc';local terminal=require 'terminal'
local Native=require 'terminal.client';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-rejoin-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local daemon,child;local clients={};local ended=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error((label or 'rejoin deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function serve()
  daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' '
    ..q(uv.exepath())..' serve --socket '..q(socket),60)
  local admin,ready,probing
  await(function()
    if not admin then
      local info=uv.fs_lstat(socket)
      if info and info.type=='socket' and info.mode&63==0 then admin=Native.new{socket=socket};clients[#clients+1]=admin end
    elseif not ready and not probing then probing=true;admin:request('GET','/health',nil,function(e,v)probing=false;ready=not e and v.ok end)end
    return ready
  end,'server ready')
  local layout=Layout.new{socket=socket};clients[#clients+1]=layout;good(function(cb)layout:start(cb)end)
  return admin,layout
end
local function populate(admin,layout,title,marker)
  good(function(cb)layout:command('workspace_create',{title=title},cb)end)
  local snapshot=layout:view();local w
  for _,item in ipairs(snapshot.workspaces)do if item.id==snapshot.selected_workspace_id then w=item end end
  local s=w.surfaces[1]
  local record=good(function(cb)admin:request('POST','/terminals',{cmd='/bin/sh',
    args={'-c',"printf '"..marker.."\\r\\n'; cat"},cols=60,rows=8,history=0},cb)end)
  good(function(cb)layout:command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,
    view={kind='terminal',terminal_id=record.id,generation=record.generation,title=marker}},cb)end)
end
local function stop()
  for _,c in ipairs(clients)do c:close()end;clients={};uv.run('nowait')
  assert(uv.kill(daemon.pid,'sigterm'));assert(daemon:wait().code==0);daemon=nil
end
local ok,why=xpcall(function()
  local admin,layout=serve();local first=layout.host_id
  populate(admin,layout,'Before','TERM_ONE')
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=100,rows=20,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return screen():find('Before / Main | live',1,true)and screen():find('TERM_ONE',1,true)end,'real CLI joins the first server')
  stop()
  await(function()return screen():find('| disconnected',1,true)end,'server exit disconnects the layout stream')
  admin,layout=serve();assert(layout.host_id~=first,'a restarted server is a new layout host')
  populate(admin,layout,'Restarted','TERM_TWO')
  assert(child:write('\2r')==2)
  await(function()local s=screen()
    return s:find('Restarted / Main | live',1,true)and s:find('TERM_TWO',1,true)and not s:find('TERM_ONE',1,true)
  end,'Ctrl-B r rejoins the restarted server and re-reads its layout')
  assert(not screen():find('control request refused',1,true),'stale terminals of the old host are dropped')
  local revision,count=layout.revision,#layout:view().workspaces
  assert(child:write('\2W')==2)
  await(function()return layout.revision==revision+1 and #layout:view().workspaces==count+1 end,'commands after rejoin target the new host revision')
  assert(child:write('\2q')==2)
  await(function()return child:process_state().exited end,'clean detach')
  assert(child:process_state().exit_status==0,screen())
  ended=true
end,debug.traceback)
if child then child:close()end
for _,c in ipairs(clients)do c:close()end
if daemon and not daemon.done then daemon:kill('sigkill');daemon:wait()end
uv.run('nowait')
assert(ok,why)
assert(ended)
print('bmux_ctui_rejoin: Ctrl-B r joins a restarted server, re-reads its layout and drops the old host state')
