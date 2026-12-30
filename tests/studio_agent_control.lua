local ok,err=xpcall(function()
  local core=require 'core';local launcher=require 'core.agentlauncher';local shell=require 'shell'
  local registry=require('core.fleetagents').registry
  core.project_dir=system.absolute_path('.')
  -- this fixture tests local agents. The managed project server is detached and
  -- would outlive the suite, and the next run in this build tree would join it.
  require('core.config').bmux_server=false
  local function frame(n)
    for _=1,n or 1 do core.redraw=true;core.frame_start=system.get_time();core.step();registry:poll()end
  end
  local function await(check)
    local until_at=system.get_time()+45
    repeat frame();if check()then return end;system.wait_event(.01)until system.get_time()>until_at
    error('agent control deadline')
  end
  local function screen(view)
    view:sync(true);local out={}
    for y=1,view.rows do local line={};for _,c in ipairs(view.terminal:row(y).cells)do line[#line+1]=c.text end;out[#out+1]=table.concat(line)end
    return table.concat(out,'\n')
  end
  local rec,view=launcher.launch{provider='boggart',name='Control fixture',cmd=launcher.boggart_command(),
    args={'--eval',core.project_dir..'/tests/fixtures/agent_control_tui.lua'}}
  local poll=registry.poll;local ready_callbacks=0
  registry.poll=function(self,id)
    if id~=nil then ready_callbacks=ready_callbacks+1;return poll(self,id)end
  end
  await(function()return rec.state=='idle' and rec.session_id and rec.capabilities.prompt end)
  registry.poll=poll
  assert(ready_callbacks>0 and view.terminal:channel():watch_state().active,'real TUI state arrives without periodic Fleet polling')
  assert(rec.model and rec.input_revision==0 and view.terminal:channel(),'real session reports over inherited channel')
  local sid,pid=rec.session_id,rec.pid
  assert(not registry:control(rec.id,rec.generation+1,'prompt',{text='stale'}))
  local function command(action,payload,accepted)
    local sent,id=registry:control(rec.id,rec.generation,action,payload);assert(sent,id)
    await(function()return rec.control_result and rec.control_result.id==id end)
    assert(rec.control_result.accepted==accepted,rec.control_result.error);return id
  end
  shell.switch('fleet');local fleet=require('core.swarmview').ensure();fleet.selected=rec.id;frame(3)
  local function click(label)
    frame(3);local hit;for _,r in ipairs(fleet.hits)do if r.item.label==label then hit=r;break end end
    assert(hit,'Fleet control '..label)
    core.on_event('mousepressed','left',hit.x+hit.w/2,hit.y+hit.h/2,1)
    core.on_event('mousereleased','left',hit.x+hit.w/2,hit.y+hit.h/2,1);frame()
  end
  click('Send prompt');core.command_view:set_text('from Fleet button');core.command_view:submit()
  await(function()return rec.state=='idle' and screen(view):find('FIXTURE_ANSWER:from Fleet button',1,true)end)
  -- Native terminal keys and structured commands contend on the same draft.
  view:send('human draft');await(function()return rec.draft_bytes==11 end)
  command('prompt',{text='must not overwrite'},false)
  assert(screen(view):find('human draft',1,true))
  local stale_revision=rec.input_revision
  view:send('\21');await(function()return rec.draft_bytes==0 end) -- Ctrl-U
  command('prompt',{text='stale draft revision',input_revision=stale_revision},false)
  command('prompt',{text='hello'},true)
  await(function()return rec.state=='idle' and screen(view):find('FIXTURE_ANSWER:hello',1,true)end)
  assert(rec.session_id==sid and rec.pid==pid,'prompt uses original session/process')

  command('prompt',{text='wait'},true);await(function()return rec.state=='running'end)
  command('prompt',{text='finish'},true)
  await(function()return rec.state=='idle' and screen(view):find('FIXTURE_STEER:finish',1,true)end)
  command('prompt',{text='wait'},true);await(function()return rec.state=='running'end)
  click('Interrupt');await(function()return rec.state=='idle'end)
  assert(rec.pid==pid and rec.capabilities.prompt,'interrupt cancels turn without killing TUI')

  command('prompt',{text='approval'},true)
  await(function()return rec.state=='waiting_for_approval' and rec.request and rec.capabilities.approve end)
  local first=rec.request.id
  command('approve',{request_id='old request',decision='approve'},false)
  assert(rec.request.id==first and rec.state=='waiting_for_approval')
  -- Click real Fleet approval widgets, which capture the current request ID.
  shell.switch('fleet');fleet.selected=rec.id;frame(3)
  click('Reject');await(function()return rec.state=='idle' and screen(view):find('FIXTURE_REJECTED',1,true)end)
  -- the Fleet draws the hunk a write would make (BMUX-157)
  command('prompt',{text='approval write'},true)
  await(function()return rec.state=='waiting_for_approval' and rec.request and rec.request.diff end)
  do
    local drawn,draw_text={},renderer.draw_text
    renderer.draw_text=function(font,t,...)drawn[#drawn+1]=tostring(t);return draw_text(font,t,...)end
    local okd,errd=pcall(frame,3);renderer.draw_text=draw_text;assert(okd,errd)
    assert(table.concat(drawn,'\n'):find('+ hello from mock agent',1,true),'Fleet shows the written line')
  end
  click('Reject');await(function()return rec.state=='idle' and not rec.request end)
  command('prompt',{text='approval'},true)
  await(function()return rec.state=='waiting_for_approval' and rec.request end)
  assert(rec.request.id~=first)
  command('approve',{request_id=first,decision='approve'},false)
  frame(3)
  if os.getenv('BMUX_RENDER_DIR')then assert(system.save_screenshot(os.getenv('BMUX_RENDER_DIR')..'/fleet-approval.bmp'))end
  frame(3);click('Approve');await(function()return rec.state=='idle' and screen(view):find('FIXTURE_APPROVED',1,true)end)
  assert(rec.session_id==sid and rec.pid==pid)
  -- a stopped thread's row from a joined server (BSWARM-45) says what it waits
  -- on and since when; Resume and Approve go through the server's client
  do
    local sent={};local now=os.time()
    local function wire(id,state,wait,request)
      return {id=id,generation=1,provider='boggart',source='thread',name=id,state=state,thread_id='t_'..id,activity='',
        wait=wait,request=request,capabilities={approve=request~=nil},attention_state='needs_you'}
    end
    local agents={wire('cut','interrupted',{kind='interrupted',since=now-305,reason='crash'}),
      wire('ask','waiting_for_approval',{kind='approval',since=now-125},{id='perm:1',kind='approval',name='bash',summary='make install'})}
    local client={client_id='bswarm45',live=true,view=function()return {host_id='h',agents=agents}end,can_command=function()return true end,
      command=function(_,id,_,action,payload)sent[#sent+1]=id..' '..action..' '..tostring(payload and payload.decision);return {done=true}end}
    local source=require('bmux.fleetsource').new(registry,client)
    fleet.selected=source:find('cut').id
    local drawn,draw_text={},renderer.draw_text
    renderer.draw_text=function(font,t,...)drawn[#drawn+1]=tostring(t);return draw_text(font,t,...)end
    local okd,errd=pcall(frame,3);renderer.draw_text=draw_text;assert(okd,errd)
    local all=table.concat(drawn,'\n')
    assert(all:find('interrupted (crash) 5m',1,true)and all:find('waits on approval 2m',1,true),'the rows say what they wait on')
    click('Resume');fleet.selected=source:find('ask').id;click('Approve');click('Reject')
    assert(table.concat(sent,', ')=='cut resume nil, ask approve approve, ask approve reject',table.concat(sent,', '))
    source:close();fleet.selected=rec.id;frame(3)
  end
  assert(registry:control(rec.id,rec.generation,'focus'));view:send('/quit\r')
  await(function()return rec.state=='exited'end)
  assert(not rec.capabilities.prompt and not rec.capabilities.approve and rec.session_id==sid)
  local channel=view.terminal:channel();getmetatable(channel).__gc(channel)
  assert(channel:receive()==nil and channel:state().closed);channel:close()
  local lost,lost_view=launcher.launch{provider='boggart',name='Channel loss fixture',cmd=launcher.boggart_command(),
    args={'--eval',core.project_dir..'/tests/fixtures/agent_control_tui.lua'}}
  await(function()return lost.state=='idle' and lost.capabilities.prompt end)
  lost_view.terminal:channel():close()
  await(function()return lost.state=='alive' and not lost.capabilities.prompt and lost.error end)
  assert(lost.capabilities.focus and lost.capabilities.stop,'channel loss preserves process controls')
  lost_view:send('/quit\r');await(function()return lost.state=='exited'end)
  print('Agent control: real TUI handshake/session, human draft/stale revision guards, prompt/steer/interrupt, exact live approvals and Fleet clicks pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
