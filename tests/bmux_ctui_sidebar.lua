-- bmux_ctui_sidebar: the cTUI's workspace sidebar end to end (BMUX-43, 44, 45).
-- A server terminal runs in a git checkout on branch side/x with one
-- modified file, its shell starts a TCP listener as a child. Ctrl-B b opens
-- the sidebar: the workspace's title, branch, dirty count, path and the
-- listener's port. A file written in the checkout (no output in any pane)
-- updates the dirty count through gitwatch's file events. A click on another
-- workspace's line selects it; Ctrl-B b closes the sidebar and the panes get
-- the columns back. Ctrl-B B shows the same rows as one line of tabs in the
-- title row, and a click on a tab selects its workspace.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local control=require 'control'
local Client=require 'terminal.client';local Layout=require 'bmux.client'
do local out,code=git.run('.',{'--version'});if not out or code~=0 then io.write('bmux_ctui_sidebar: no git, skipping\n');os.exit(0)end end
local dir=uv.fs_realpath(assert(uv.fs_mkdtemp('/tmp/bmux-side-XXXXXX')));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local child,admin,layout
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
-- A deadline only bounds a failure: a passing run leaves as soon as check
-- holds. 15 s ran out on a loaded machine with no hang (BTEST-40).
local function await(check,label)
  local deadline=uv.hrtime()+60e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen())
end
local function has(t)return screen():find(t,1,true)~=nil end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function command(op,args)return good(function(cb)layout:command(op,args,cb)end)end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
local function prefix(key)assert(child:write('\2'..key)==#key+1)end
local function must(d,args)local out,code=git.run(d,args);assert(out and code==0,table.concat(args,' ')..': '..tostring(out));return out end
local function write(p,s)local f=assert(io.open(p,'wb'));f:write(s);f:close()end
local ok,why=xpcall(function()
  -- the checkout
  local repo=dir..'/checkout';assert(uv.fs_mkdir(repo,448))
  must(repo,{'init','-q'});write(repo..'/a.txt','one\n');must(repo,{'add','a.txt'})
  must(repo,{'-c','user.email=t@t','-c','user.name=t','-c','commit.gpgsign=false','commit','-q','-m','init'})
  must(repo,{'checkout','-q','-b','side/x'});write(repo..'/a.txt','one\ntwo\n')
  -- the listener the pane's shell starts
  local portfile=dir..'/port';local script=dir..'/listen.lua'
  write(script,[[
    local uv=require('uv');local srv=uv.new_tcp();assert(srv:bind('127.0.0.1',0));assert(srv:listen(8,function()end))
    local f=assert(io.open(os.getenv('PT_PORTFILE'),'w'));f:write(tostring(srv:getsockname().port));f:close()
    print('LISTENING');uv.run()
  ]])
  assert(control.start{socket=socket})
  -- The clients' 5 s deadline is for an interactive surface; on a loaded
  -- machine a request past it failed the suite with nothing wrong (BTEST-40).
  admin=Client.new{socket=socket,timeout_ms=60000};layout=Layout.new{socket=socket,timeout_ms=60000};good(function(cb)layout:start(cb)end)
  command('workspace_create',{title='Checkout'})
  local w=layout:view().workspaces[1];local s=w.surfaces[1]
  local t=request('POST','/terminals',{cmd='/bin/sh',cwd=repo,env={'PT_PORTFILE='..portfile,'GIT_CONFIG_NOSYSTEM=1'},
    args={'-c',q(uv.exepath())..' --eval '..q(script)..'; true'},cols=60,rows=20,history=32})
  command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,view={kind='terminal',terminal_id=t.id,generation=t.generation,title='Dev'}})
  local port
  await(function()local f=io.open(portfile);if not f then return false end;port=tonumber(f:read('a'));f:close();return port~=nil end,'listener up')
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',q(uv.exepath())..' bmux --socket '..q(socket)},cols=110,rows=24,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart','GIT_CONFIG_NOSYSTEM=1'}})
  await(function()return has('LISTENING')end,'pane attached')
  assert(not has('⎇'),'no sidebar until asked')
  prefix('b')
  await(function()return has('▸ 1 Checkout')and has('⎇ side/x ● 1')and has(':'..port)end,'Ctrl-B b: title, branch, dirty count, port')
  assert(has('+1 -0'),'diff size against HEAD')
  assert(has('checkout'),'the path')
  -- nothing prints in any pane: the change arrives through gitwatch's file events
  write(repo..'/b.txt','new\n')
  await(function()return has('⎇ side/x ● 2')end,'a new file in the checkout updates the dirty count')
  -- a second workspace, then a click on the first one's line selects it
  command('workspace_create',{title='Second'})
  await(function()return has('▸ 2 Second')and has('  1 Checkout')end,'the new workspace is listed and selected')
  child:write('\27[<0;3;2M\27[<0;3;2m')
  await(function()return layout:view().selected_workspace_id==w.id end,'a click on a sidebar line selects that workspace')
  await(function()return has('▸ 1 Checkout')end,'the sidebar follows')
  prefix('b');await(function()return not has('⎇ side/x')end,'Ctrl-B b closes it')
  await(function()return has('LISTENING')end,'the pane is shown again')
  -- Ctrl-B B: the horizontal variant, one line of tabs in the title row from
  -- the same view model; the panes keep every column; a click on a tab selects
  prefix('B')
  await(function()return has('▸1 Checkout ⎇side/x●   2 Second')end,'Ctrl-B B: workspace tabs with branch and dirty mark')
  assert(not has('⎇ side/x'),'tabs, not the sidebar')
  -- " ▸1 Checkout ⎇side/x●  " is 23 cells: column 27 (1-based) is inside "2 Second"
  child:write('\27[<0;27;1M\27[<0;27;1m')
  await(function()return layout:view().selected_workspace_id~=w.id end,'a click on a tab selects its workspace')
  await(function()return has(' 1 Checkout ⎇side/x●  ▸2 Second')end,'the tabs follow')
  prefix('B');await(function()return not has('⎇side/x')end,'Ctrl-B B hides the tabs')
  prefix('q');await(function()local st=child:process_state();return st.exited and st.eof end,'detach')
end,debug.traceback)
if child then child:close()end
pcall(function()if layout then layout:close()end;if admin then admin:close()end;control.stop()end)
sys.rmtree(dir)
if not ok then io.stderr:write(tostring(why),'\n');os.exit(1)end
print('bmux_ctui_sidebar ok')
