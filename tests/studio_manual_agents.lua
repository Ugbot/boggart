local application=require 'core'
-- bmux_server=true variant (BMUX-179, ctest studio_manual_agents_server): the
-- same wrapper inside a pane owned by `boggart serve`, seen from Studio joined
-- to that server. The pane context comes from the server, not from Studio.
local function server_variant()
  local core=require 'core';local shell=require 'shell';local ws=require 'shell.workspaces.bmux'
  local uv=require 'uv';local proc=require 'proc';local json=require 'json';local Native=require 'terminal.client'
  local config=require 'core.config';local launcher=require 'core.agentlauncher'
  local function q(s)return "'"..s:gsub("'","'\\''").."'"end
  local function tick()core.redraw=true;coroutine.yield(0)end
  local daemon,admin,dir,term,SG
  local function await(check,label)
    -- 45 s bounds a hang; each wait ends on its condition, so a loaded
    -- machine only makes it slower, never fails it
    local deadline=system.get_time()+45
    repeat tick();if check()then return end until system.get_time()>deadline
    error((label or 'server manual agent deadline')..'; daemon='..(daemon and daemon:result().out or 'none'))
  end
  local function request(method,path,body)
    local done,why,value=false;admin:request(method,path,body,function(e,v)done=true;why=e;value=v end)
    await(function()return done end,method..' '..path);return why,value
  end
  local function screen(id)
    local why,page=request('GET','/terminals/'..id..'/screen');assert(not why,why and why.message)
    local out={};for _,row in ipairs(page.screen)do for _,cell in ipairs(row.cells)do out[#out+1]=cell.text end;out[#out+1]='\n'end
    return table.concat(out)
  end
  local function read(path)local f=io.open(path);if not f then return end;local t=f:read('*a');f:close();return t end
  local function pane_call(sock,body)
    local file=dir..'/body.json';local f=assert(io.open(file,'w'));f:write(json.encode(body));f:close()
    local r=proc.run('curl -sS --max-time 30 --unix-socket '..q(sock)..' -X POST --data-binary @'..q(file)
      ..' -o /dev/null -w %{http_code} http://localhost/bmux/agents/list',35)
    os.remove(file);return tonumber(r.out)
  end
  local ok,why=xpcall(function()
    core.project_dir=system.absolute_path('.')
    SG=dofile('tests/scratch_guard.lua')('msrv');dir=SG.root;local socket=dir..'/sock'
    assert(uv.fs_mkdir(dir..'/home',448));assert(uv.fs_mkdir(dir..'/work',448))
    daemon=proc.start('exec env HOME='..q(dir..'/home')..' BOGGART_HOME='..q(dir..'/home/.boggart')
      ..' SHELL=/bin/sh '..q(launcher.boggart_command())..' serve --socket '..q(socket),90)
    await(function()local info=uv.fs_lstat(socket);return info and info.type=='socket'and info.mode&63==0 end,'daemon socket')
    admin=Native.new{socket=socket,timeout_ms=30000}
    config.bmux_server={socket=socket}
    shell.switch('edit');shell.switch('bmux')
    local joined
    await(function()joined=ws.session;return joined and joined.agents.client and joined.agents.client.live end,'Studio joins the server')
    local e,t=request('POST','/terminals',{cmd='/bin/sh',cwd=dir..'/work',env={'PS1=$ '},cols=160,rows=30,history=0})
    assert(not e,e and e.message);term=t
    local function send(text)local w=request('POST','/terminals/'..term.id..'/input',{generation=1,text=text});assert(not w,w and w.message)end
    local exe=launcher.boggart_command()
    send('B='..q(exe)..'\n')
    send('BOGGART_HOME=/dev/null "$B" ctl health >/dev/null; echo HEALTH=$?\n')
    await(function()return screen(term.id):find('HEALTH=0',1,true)end,'ctl health in the server pane')
    send('"$B" ctl agents >/dev/null; echo EXIT=$?\n')
    await(function()return screen(term.id):find('EXIT=0',1,true)end,'ctl agents in the server pane')
    send('printf %s "$BOGGART_PANE_ID $BOGGART_PANE_TOKEN $BOGGART_SOCKET" > ctx; echo SAVED=$?\n')
    await(function()return screen(term.id):find('SAVED=0',1,true)end)
    local pane,token,pane_socket=read(dir..'/work/ctx'):match('^(%S+) (%S+) (%S+)$')
    assert(pane and token and pane_socket~=socket,'the server gave the pane its own context')
    local label='Typed foreign agent'
    local script='printf "<%s>\\n" "$1"; IFS= read -r input; printf "INPUT:%s\\n" "$input"; exit 7'
    send('"$B" ctl run --provider foreign --name '..q(label)..' -- /bin/sh -c '..q(script)..' -- '..q('$HOME $(literal) 🦊')..'\n')
    local row
    await(function()
      for _,r in ipairs(joined.agents.source.rows)do if r.name==label then row=r end end
      return row and row.state=='alive'
    end,'Studio sees the wrapped agent of a server pane')
    assert(row.pid and row.pid>0 and row.provider=='foreign' and row.capabilities.focus and not row.capabilities.stop,
      'a server pane agent is focusable by its terminal and has no kill authority')
    await(function()return screen(term.id):find('<$HOME $(literal) 🦊>',1,true)end,'literal argv')
    send('literal input\n')
    await(function()return row.state=='failed' and row.exit_status==7 end,'exit status reported')
    await(function()return screen(term.id):find('INPUT:literal input',1,true)end)
    assert(pane_call(pane_socket,{pane=pane,pane_token=token})==200)
    assert(not request('POST','/terminals/'..term.id..'/close',{generation=1}));term=nil
    assert(pane_call(pane_socket,{pane=pane,pane_token=token})==403,'a closed server pane token is refused')
    await(function()
      local live=joined.agents.source:find(row.remote_id)
      return not live or not live.capabilities.focus
    end,'closed pane agent loses focus')
    assert(uv.kill(daemon.pid,'sigterm'));local result=daemon:wait();assert(result.code==0,result.out)
    assert(not uv.fs_stat(pane_socket),'serve stop removes the pane socket')
    print('studio_manual_agents (bmux_server=true): server pane context, ctl health/agents/run, Studio Fleet row, literal argv/stdin, exit, token retirement pass')
  end,debug.traceback)
  if admin then admin:close()end
  if not ok then
    if daemon then daemon:kill('sigkill');daemon:wait()end
    error(why)
  end
  local left=SG.finish();assert(#left==0,table.concat(left,'; '))
end
application.add_thread(function()
local ok,err=xpcall(function()
  if os.getenv('BMUX_MANUAL_SERVER')=='1' then return server_variant() end
  local core=require 'core';local shell=require 'shell';local ws=require 'shell.workspaces.bmux'
  require('core.config').bmux_server=false -- this fixture tests local native wrappers
  local registry=require('fleet').default;local uv=require 'uv';local command=require 'core.command'
  local function quote(s)return "'"..s:gsub("'","'\\''").."'"end
  local function frame()
    core.redraw=true;registry:poll();coroutine.yield(0)
  end
  local function await(check)
    local deadline=system.get_time()+30
    repeat frame();if check()then return end until system.get_time()>deadline
    error('manual agent deadline')
  end
  -- A shell with no line editor (dash) prints its prompt after what was typed
  -- ahead of it, so a command's output can start on the prompt's own line.
  local function line(view,wanted)
    view:sync(true)
    for y=1,view.history_rows+view.rows do
      local text={};for _,cell in ipairs(view:visible_row(y).cells)do text[#text+1]=cell.text end
      local shown=table.concat(text):gsub('%s+$','')
      if shown==wanted or shown=='$ '..wanted then return true end
    end
  end
  local function named(name)
    for _,rec in ipairs(registry:records())do if rec.manual and rec.name==name then return rec end end
  end
  local exe=require('core.agentlauncher').boggart_command()
  local dir=assert(uv.fs_mkdtemp(sys.tmpdir()..'/bmux-manual-fixture-XXXXXX'))
  shell.switch('bmux');local first=core.active_view
  assert(first.terminal and not first.spawn_error,tostring(first.spawn_error))
  local manual=require 'core.manualagents';local socket=manual.socket
  assert(uv.fs_stat(socket).mode%512==384)
  -- The CLI must work with an unusable data home: no Lua, store or models.
  first:send('BOGGART_HOME=/dev/null '..quote(exe)..' ctl health\n')
  await(function()return line(first,'{"ok":true,"transport":"unix"}')end)
  local label='Typed foreign agent'
  local script='printf "<%s>\\n" "$1"; IFS= read -r input; printf "INPUT:%s\\n" "$input"; exit 7'
  first:send(quote(exe)..' ctl run --provider foreign --name '..quote(label)..' -- /bin/sh -c '..quote(script)..' -- '..quote('$HOME $(literal) 🦊')..'\n')
  local rec
  await(function()rec=named(label);return rec and rec.state=='alive'end)
  assert(rec.pid>0 and rec.pane_id==first.manual_pane and rec.capabilities.focus and not rec.capabilities.stop)
  await(function()return line(first,'<$HOME $(literal) 🦊>')end)
  local second=ws.open('right');assert(second and second~=first and second.manual_pane~=first.manual_pane)
  local fleet=require('core.swarmview').ensure();shell.switch('fleet');fleet.selected=rec.id
  for _=1,3 do frame()end
  local focus
  for _,hit in ipairs(fleet.hits)do
    assert(hit.item.label~='Stop agent','manual process IDs confer no kill authority')
    if hit.item.label=='Focus pane' then focus=hit end
  end
  assert(focus,'Fleet exposes manual agent focus')
  if os.getenv('BMUX_RENDER_DIR')then assert(system.save_screenshot(os.getenv('BMUX_RENDER_DIR')..'/fleet-manual.bmp'))end
  core.on_event('mousepressed','left',focus.x+focus.w/2,focus.y+focus.h/2,1)
  core.on_event('mousereleased','left',focus.x+focus.w/2,focus.y+focus.h/2,1);frame()
  assert(core.active_view==first and shell.current=='bmux')
  first:send('literal input\n')
  await(function()return rec.state=='failed' and rec.exit_status==7 end)
  await(function()return line(first,'INPUT:literal input')end)
  local function listing(view,name,arguments)
    local path=dir..'/'..name
    view:send(quote(exe)..' ctl agents '..(arguments or '')..' > '..quote(path)..'\n')
    local page
    await(function()
      local f=io.open(path);if not f then return end
      local text=f:read('*a');f:close();local parsed,value=pcall(require('json').decode,text)
      if parsed then page=value;return true end
    end)
    uv.fs_unlink(path);return page
  end
  local page=listing(first,'owner-list','--offset 0 --limit 1')
  assert(page.total==1 and page.agents[1].id==rec.id,'native client paginates owning-pane roster')
  local other_page=listing(second,'other-list')
  assert(other_page.total==0 and #other_page.agents==0,'another shell has its own scoped roster')
  first:send(quote(exe)..' ctl run --name Missing -- /bmux/does-not-exist\n')
  await(function()local missing=named('Missing');return missing and missing.state=='failed' and missing.exit_status==127 end)

  first:send(quote(exe)..' ctl run --name Interrupt -- /bin/sleep 30\n')
  local interrupted
  await(function()interrupted=named('Interrupt');return interrupted and interrupted.state=='alive'end)
  first:send('\3')
  await(function()return interrupted.state=='failed' and interrupted.term_signal==2 end)
  first:send("printf 'SHELL_AFTER_INTERRUPT\\n'\n")
  await(function()return line(first,'SHELL_AFTER_INTERRUPT')end)

  local pidfile=dir..'/wrapper'
  first:send(quote(exe)..' ctl run --name Lost -- /bin/sh -c '..quote('printf "%s" "$PPID" > '..quote(pidfile)..'; exec /bin/sleep 30')..'\n')
  local lost,wrapper_pid
  await(function()
    lost=named('Lost');if not lost or lost.state~='alive' then return end
    local f=io.open(pidfile);if not f then return end
    wrapper_pid=tonumber(f:read('*a'));f:close();return wrapper_pid~=nil
  end)
  assert(wrapper_pid~=lost.pid);assert(uv.kill(wrapper_pid,'sigkill'))
  manual.service.ttl=.1
  await(function()return lost.state=='unreachable'end)
  assert(lost.capabilities.focus and not lost.capabilities.stop and not lost.exit_status,'wrapper loss keeps process outcome unknown')
  assert(uv.kill(lost.pid,'sigterm'));uv.fs_unlink(pidfile)
  -- discovery (BMUX-337): a provider CLI started by absolute path never goes
  -- through the PATH wrapper; the pane sweep lists it from the foreground job
  local fake=dir..'/claude';assert(uv.fs_symlink('/bin/sleep',fake))
  second:send(quote(fake)..' 30\n')
  local found
  await(function()
    for _,r in ipairs(registry:records())do
      if r.discovered and r.provider=='claude'and r.pane_id==second.manual_pane and r.state=='alive'then found=r end
    end
    return found
  end)
  assert(found.pid>0 and found.capabilities.focus and not found.capabilities.stop,'a discovered row can be focused, not stopped')
  local seen=0;for _,r in ipairs(registry:records())do if r.discovered and r.pane_id==second.manual_pane and not r.retired then seen=seen+1 end end
  assert(seen==1,'listed once across sweeps')
  core.set_active_view(first);assert(registry:control(found.id,found.generation,'focus'));frame()
  assert(core.active_view==second,'focus brings its pane forward')
  second:send('\3')
  await(function()return found.retired and found.state=='exited'end)
  uv.fs_unlink(fake);uv.fs_rmdir(dir)
  core.set_active_view(first);command.perform('bmux:close-terminal');frame()
  assert(rec.retired and rec.state=='failed' and not rec.capabilities.focus)
  assert(lost.retired and lost.state=='unreachable' and not lost.capabilities.focus)
  local pane=second.manual_pane;assert(manual.service.panes[pane])
  manual.shutdown();assert(not uv.fs_stat(socket) and not manual.service.panes[pane])
  print('studio_manual_agents: typed wrapper, native startup, literal argv/stdin, Fleet focus, exit, spawn failure, interrupt, wrapper loss, discovery and pane retirement pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
end)
