-- The real cTUI attaches with a 256-row history tail. On default 2000-row
-- history that tail once capped the controller's PTY near 108 columns at 45
-- rows, and the 413 never reached the screen.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local control=require 'control'
local Client=require 'terminal.client';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-ctui-resize-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local child,admin,layout;local ended=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function command(op,args)return good(function(cb)layout:command(op,args,cb)end)end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  admin=Client.new{socket=socket};layout=Layout.new{socket=socket};good(function(cb)layout:start(cb)end)
  command('workspace_create',{title='Wide'})
  local w=layout:view().workspaces[1];local s=w.surfaces[1]
  local script=[[stty -echo; i=0; while [ $i -lt 300 ]; do printf 'history %s\r\n' "$i"; i=$((i+1)); done; printf 'READY\r\n'; while IFS= read -r line; do printf 'SIZE:%s\r\n' "$(stty size)"; done]]
  local record=request('POST','/terminals',{cmd='/bin/sh',args={'-c',script},cols=80,rows=24,history=2000})
  command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,view={kind='terminal',terminal_id=record.id,generation=record.generation,title='Wide'}})
  local command_line=q(uv.exepath())..' bmux --socket '..q(socket)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',command_line},cols=160,rows=49,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return screen():find('READY',1,true)and screen():find('[read-only]',1,true)end,'real CLI joins read-only')
  assert(child:write('\2c')==2);await(function()return screen():find('[controlling]',1,true)end,'controller request')
  for _,size in ipairs{{160,45},{240,70}}do
    child:resize(size[1],size[2]+4)
    local e=control.terminals:find(record.id)
    await(function()return e.cols==size[1] and e.rows==size[2]end,('server PTY follows a %dx%d pane'):format(size[1],size[2]))
    local want=('SIZE:%d %d'):format(size[2],size[1])
    child:write('size\r');await(function()return screen():find(want,1,true)end,'child process sees '..want)
  end
  assert(child:write('\2q')==2);await(function()return child:process_state().exited and child:process_state().eof end,'clean detach')
  ended=true
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if admin then admin:close()end
control.stop();uv.run('nowait')
assert(ok,why)
assert(ended)
print('bmux cTUI resize: controller PTY follows 160x45 and 240x70 panes with a full history tail')
