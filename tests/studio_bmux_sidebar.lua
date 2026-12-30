-- studio_bmux_sidebar: the studio's workspace sidebar over a joined server
-- layout (BMUX-43). Two server workspaces, one with a terminal in a git
-- checkout on branch side/x with one modified file. The sidebar shows each
-- workspace with the checkout's branch and dirty count; at every width its
-- lines are exactly bmux.workspaceview's (the view model the cTUI draws) and
-- fit; a click on the second workspace selects it on the server; toggling
-- it off gives the width back. The horizontal variant (Ctrl-Alt-Shift-S) is
-- workspaceview's tabs line at every width, a click on a tab selects, and
-- it shares the sidebar's metadata source, which sleeps only when both are
-- hidden. Before any server layout is joined the sidebar lists the window's
-- own terminals as one workspace, with the checkout's branch.
local application=require 'core'
if package.config:sub(1,1)=='\\'then application.quit(true);return end
application.add_thread(function()
  local core=require 'core';local uv=require 'uv';local proc=require 'proc';local Client=require 'terminal.client'
  local shell=require 'shell';local ws=require 'shell.workspaces.bmux';local command=require 'core.command'
  local style=require 'core.style';local WV=require 'bmux.workspaceview'
  local daemon,admin,joined
  local function q(s)return "'"..s:gsub("'","'\\''").."'"end
  local function tick()core.redraw=true;coroutine.yield(0)end
  local function await(check,label)
    local until_at=system.get_time()+45
    repeat tick();if check()then return end until system.get_time()>until_at
    local lines={};for _,l in ipairs(ws.sidebar and ws.sidebar.lines or {})do lines[#lines+1]=l.text end
    error((label or 'sidebar deadline')..'; sidebar: '..table.concat(lines,' | '))
  end
  local function good(fn)
    local done,why,result=false
    fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
    assert(not why,why and why.message);return result
  end
  local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
  local function must(d,args)local out,code=git.run(d,args);assert(out and code==0,table.concat(args,' ')..': '..tostring(out));return out end
  local function write(p,s)local f=assert(io.open(p,'wb'));f:write(s);f:close()end
  local function has(text)
    for _,l in ipairs(ws.sidebar and ws.sidebar.lines or {})do if l.text:find(text,1,true)then return l end end
  end
  local ok,err=xpcall(function()
    local dir=uv.fs_realpath(dofile('tests/scratch_guard.lua').dir('studio-side'));local socket=dir..'/sock'
    assert(uv.fs_mkdir(dir..'/home',448))
    local repo=dir..'/checkout';assert(uv.fs_mkdir(repo,448))
    must(repo,{'init','-q'});write(repo..'/a.txt','one\n');must(repo,{'add','a.txt'})
    must(repo,{'-c','user.email=t@t','-c','user.name=t','-c','commit.gpgsign=false','commit','-q','-m','init'})
    must(repo,{'checkout','-q','-b','side/x'});write(repo..'/a.txt','one\ntwo\n')
    daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')..' GIT_CONFIG_NOSYSTEM=1 '
      ..q(require('core.agentlauncher').boggart_command())..' serve --socket '..q(socket),60)
    await(function()local info=uv.fs_lstat(socket);return info and info.mode&63==0 end,'serve up')
    admin=Client.new{socket=socket};local ready,probing=false,false
    await(function()
      if not ready and not probing then probing=true;admin:request('GET','/health',nil,function(e,v)probing=false;ready=not e and v.ok end)end
      return ready
    end,'serve healthy')
    local layout
    local function edit(op,args)
      layout=request('GET','/layout')
      local c={op=op,host_id=layout.host_id,revision=layout.revision}
      for k,v in pairs(args or {})do c[k]=v end
      layout=request('POST','/layout/commands',c);return layout
    end
    local idle=[[printf READY; IFS= read -r line]]
    edit('workspace_create',{title='Checkout'})
    local w1=layout.workspaces[1];local s1=w1.surfaces[1]
    local t1=request('POST','/terminals',{cmd='/bin/sh',cwd=repo,args={'-c',idle},cols=40,rows=8,history=16})
    edit('view_add',{workspace_id=w1.id,surface_id=s1.id,pane_id=s1.tree.id,view={kind='terminal',terminal_id=t1.id,generation=1,title='Dev'}})
    edit('workspace_create',{title='Second'})
    local w2=layout.workspaces[2];local s2=w2.surfaces[1]
    local t2=request('POST','/terminals',{cmd='/bin/sh',cwd=dir,args={'-c',idle},cols=40,rows=8,history=16})
    edit('view_add',{workspace_id=w2.id,surface_id=s2.id,pane_id=s2.tree.id,view={kind='terminal',terminal_id=t2.id,generation=1,title='Other'}})
    edit('workspace_select',{workspace_id=w1.id})

    ws.suppress_initial=true;shell.switch('bmux');ws.suppress_initial=nil
    assert(ws.sidebar and not ws.sidebar.visible,'the sidebar is docked, hidden until asked')
    -- no server layout joined: the window's own terminals, as one workspace
    local mine=ws.open(nil,{cwd=repo,title='Local',cmd='/bin/sh',args={'-c','printf READY; IFS= read -r line'}})
    assert(mine and mine.terminal,'a local terminal in the checkout')
    command.perform('bmux:toggle-workspace-sidebar')
    await(function()return has('▸ 1 This window')and has('⎇ side/x ● 1')end,
      'without a server layout the sidebar lists this window with the checkout\'s branch')
    assert(has('checkout'),'the local path')
    local lmodel=ws.sidebar:model()
    for cols=0,60 do
      for i,l in ipairs(ws.sidebar:layout(cols))do
        assert(l.text==WV.lines(lmodel,cols)[i].text,'local line '..i..' at width '..cols..' differs from the view model')
      end
    end
    command.perform('bmux:toggle-workspace-sidebar')
    await(function()return not ws.sidebar.visible end,'the local sidebar closes')
    joined=require('core.bmuxlayout').join(socket)
    await(function()return ws.session==joined and joined.applied_revision~=nil end,'joined the server layout')
    command.perform('bmux:toggle-workspace-sidebar')
    local side=ws.sidebar
    await(function()return side.visible and side.size.x>0 end,'the sidebar opens')
    await(function()return has('▸ 1 Checkout')and has('⎇ side/x ● 1')and has('  2 Second')end,
      'the sidebar lists the workspaces with the checkout branch and dirty count')
    assert(has('checkout'),'the path')

    -- one view model: at every width the studio draws workspaceview's lines, and they fit
    local model=side:model()
    for cols=0,60 do
      local mine,theirs=side:layout(cols),WV.lines(model,cols)
      assert(#mine==#theirs,'line count at '..cols)
      for i,l in ipairs(mine)do
        assert(l.text==theirs[i].text,'line '..i..' at width '..cols..' differs from the view model')
        assert(WV.display_width(l.text)<=cols,'line '..i..' overflows at width '..cols..': '..l.text)
      end
    end
    assert(side:cols()>0 and #side.lines>0)

    -- a click on the second workspace's title selects it on the server
    local index
    for i,l in ipairs(side.lines)do if l.kind=='title'and l.text:find('Second',1,true)then index=i end end
    assert(index,'the second workspace has a title line')
    local _,lh=side:cell()
    local x=math.floor(side.position.x+side.size.x/2)
    local y=math.floor(side.position.y+style.padding.y+(index-1)*lh+lh/2)
    system._test_event{type='mousepressed',button=1,x=x,y=y};system._test_event{type='mousereleased',button=1,x=x,y=y}
    await(function()return joined.client:view().selected_workspace_id==w2.id end,'a click selects the workspace on the server')
    await(function()return has('▸ 2 Second')end,'the sidebar follows the selection')

    -- the horizontal variant: one row of workspaceview's tabs over the panes
    local tabs=ws.tabs
    assert(tabs and not tabs.visible,'the tabs row is docked, hidden until asked')
    assert(tabs.meta==side.meta,'the tabs share the sidebar\'s metadata source')
    command.perform('bmux:toggle-workspace-tabs')
    await(function()return tabs.visible and tabs.size.y>0 and tabs.line
      and tabs.line:find('▸2 Second',1,true)and tabs.line:find('1 Checkout ⎇side/x●',1,true)end,
      'the tabs row shows both workspaces, the selected one marked, with the branch')
    for cols=0,60 do
      local line,spans=tabs:layout(cols)
      local want,wspans=WV.tabs(side:model(),cols)
      assert(line==want,'tabs differ from the view model at width '..cols)
      assert(#spans==#wspans,'tab spans differ at width '..cols)
      assert(WV.display_width(line)<=cols,'tabs overflow at width '..cols..': '..line)
    end
    -- a click on the first tab selects that workspace on the server
    local first
    for _,sp in ipairs(tabs.spans)do if sp.row==1 then first=sp end end
    assert(first,'the first workspace has a tab')
    local cw,tlh=tabs:cell()
    local tx=math.floor(tabs.position.x+style.padding.x+(first.from+0.5)*cw)
    local ty=math.floor(tabs.position.y+style.padding.y+tlh/2)
    assert(tabs:tab_at(tx)==1,'the click lands on the first tab')
    system._test_event{type='mousepressed',button=1,x=tx,y=ty};system._test_event{type='mousereleased',button=1,x=tx,y=ty}
    await(function()return joined.client:view().selected_workspace_id==w1.id end,'a click on a tab selects the workspace on the server')
    await(function()return tabs.line:find('▸1 Checkout',1,true)end,'the tabs follow the selection')

    command.perform('bmux:toggle-workspace-sidebar')
    await(function()return not side.visible and side.size.x==0 end,'toggled off, the width goes back')
    assert(next(side.meta.records),'the tabs still shown keep the shared source awake')
    command.perform('bmux:toggle-workspace-tabs')
    await(function()return not tabs.visible and tabs.size.y==0 end,'tabs toggled off, the row goes back')
    assert(not next(side.meta.records),'both hidden, the source sleeps')
    print('studio_bmux_sidebar: server workspaces with branch and dirty count, one view model at every width, click selects, toggle; horizontal tabs likewise')
  end,debug.traceback)
  if ws.session then ws.session:disconnect()end
  if admin then admin:close()end
  if daemon and not daemon.done then daemon:kill('sigterm');daemon:wait()end
  if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
  application.quit(true)
end)
