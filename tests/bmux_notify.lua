-- OS notifications for agents that need you (BMUX-42): lua/notifier.lua on a
-- real Fleet registry with an injected sink and clock, then lua/bmux/attention.lua
-- on a real layout host, where "focused" is the layout's focused pane.
local Fleet=require 'fleet';local Notifier=require 'notifier'

-- ctest runs every suite with BOGGART_NOTIFY=off, so nothing here (or in any
-- other suite) reaches the real notification centre
if os.getenv('BOGGART_NOTIFY')=='off' then assert(Notifier.default_sink()==nil,'BOGGART_NOTIFY=off silences the default sink')end

local now=1000;local sent={};local focused={}
local function sink(n)sent[#sent+1]=n end
local reg=Fleet.new{prefix='notify',max_records=8}
local n=Notifier.new{sink=sink,clock=function()return now end,debounce=30,
  focused=function(rec)return focused[rec.id]==true end}:observe(reg)
local a=reg:register{provider='claude',name='Fixture agent'}
reg:update(a.id,a.generation,{state='running',activity='editing'})
assert(#sent==0,'a running agent does not need you')

-- one needs-you edge -> one notification naming the agent
reg:update(a.id,a.generation,{state='idle',activity='turn finished',attention=true,reported_event='Stop',reported_at='e1'})
assert(#sent==1,'one needs-you edge, one notification: got '..#sent)
assert(sent[1].title=='Fixture agent needs you'and sent[1].agent_id==a.id,sent[1].title)
assert(sent[1].body=='turn finished',sent[1].body)
-- the same event seen again on the next poll is not a new edge
reg:update(a.id,a.generation,{bytes=10});reg:update(a.id,a.generation,{attention=true,reported_at='e1'})
assert(#sent==1,'a record that stays flagged is one event')

-- the person looks, the agent asks again inside the debounce window -> nothing
assert(reg:seen(a.id)and a.attention==false and not reg:seen(a.id))
now=now+5
reg:update(a.id,a.generation,{attention=true,reported_event='bell',reported_at='e2'})
assert(a.attention==true and #sent==1,'a repeat inside the debounce window is not notified')
-- a seen event cannot raise attention again
reg:seen(a.id);reg:update(a.id,a.generation,{attention=true,reported_at='e2'})
assert(a.attention==false,'the event the person saw stays seen')
-- after the window it notifies again, with the OSC notification's own text
now=now+40
reg:update(a.id,a.generation,{attention=true,reported_event='notification',reported_at='e3',
  notification={title='Build',body='tests\27[31m passed'}})
assert(#sent==2 and sent[2].body=='Build: tests [31m passed',sent[2]and sent[2].body)

-- an agent the person is looking at never notifies
local b=reg:register{provider='codex',name='Focused agent'};focused[b.id]=true
reg:update(b.id,b.generation,{state='waiting_for_approval',attention=true,reported_at='b1',
  request={id='r1',summary='rm -rf build'}})
assert(#sent==2 and n.suppressed>=2,'focused -> no notification')
-- approval text wins over activity
focused[b.id]=nil;reg:seen(b.id);now=now+100
reg:update(b.id,b.generation,{attention=true,reported_at='b2'})
assert(#sent==3 and sent[3].body=='waiting for approval: rm -rf build',sent[3]and sent[3].body)

-- a failing sink is counted, never raised into the Fleet observer
n.sink=function()error('sink down')end
local c=reg:register{provider='custom',name='Bell\1 pane'}
reg:update(c.id,c.generation,{attention=true,reported_event='bell',reported_at='c1'})
assert(n.errors==1 and reg.listeners.notifier,'a sink error keeps the observer installed')
assert(Notifier.message(c).title=='Bell  pane needs you'and Notifier.message(c).body=='rang the bell')
n:close();assert(reg.listeners.notifier==nil)

-- Attention on the server: the layout's focused pane is "looking at it"
local clients=1
local server={clients=function()return clients end,broadcast=function()end}
local reg2=Fleet.default
local control={fleet={registry=reg2,sessions={}},server=server}
control.layout=require('bmux.server').new(nil,server)
local host=control.layout
local function command(op,fields)
  local cmd={host_id=host.host_id,revision=host.revision,op=op}
  for k,v in pairs(fields or {})do cmd[k]=v end
  local result,why=host:command(cmd);assert(result,why and why.message);return result
end
local front=reg2:register{provider='claude',name='Front'};local back=reg2:register{provider='claude',name='Back'}
local snap=command('workspace_create',{title='W'})
local ws=snap.workspaces[1];local sf=ws.surfaces[1];local scope={workspace_id=ws.id,surface_id=sf.id}
local function pane(op,fields)for k,v in pairs(scope)do fields[k]=v end;return command(op,fields)end
pane('view_add',{pane_id=sf.tree.id,view={kind='agent',agent_id=back.id,title='Back'}})
snap=pane('view_add',{pane_id=sf.tree.id,view={kind='agent',agent_id=front.id,title='Front'}})
local leaf=snap.workspaces[1].surfaces[1].tree
local back_view;for _,v in ipairs(leaf.views)do if v.agent_id==back.id then back_view=v.id end end
assert(require('bmux.attention').focused_view(snap).agent_id==front.id,'the active view of the focused pane')

local sent2={};now=5000
local att=require('bmux.attention').install(control,{sink=function(m)sent2[#sent2+1]=m end,clock=function()return now end})
reg2:update(front.id,front.generation,{attention=true,reported_event='Stop',reported_at='f1'})
assert(#sent2==0 and front.attention==false,'the pane in front of you neither notifies nor stays flagged')
reg2:update(back.id,back.generation,{attention=true,reported_event='notification',reported_at='k1',notification={title='Done'}})
assert(#sent2==1 and sent2[1].title=='Back needs you'and back.attention==true,'a background pane notifies and stays unread')
-- jumping to it (a layout focus change) marks it read
pane('pane_focus',{pane_id=leaf.id,view_id=back_view})
assert(back.attention==false,'focusing the view clears its attention')
-- with no client attached nobody is looking, so even the focused agent notifies
clients=0;now=now+100
reg2:update(back.id,back.generation,{attention=true,reported_at='k2'})
assert(#sent2==2 and back.attention==true,'no viewer: the focused agent still needs you')
-- a client that reports its window's focus counts only while it is in front
local id='client-one';local other='client-two'
local channels={}
local Viewers=require 'bmux.viewers'
server.clients=function(_,channel)return channels[channel]or 0 end
local viewers=Viewers.of(server)
local function flag(at)now=now+100;reg2:seen(back.id);sent2={}
  reg2:update(back.id,back.generation,{attention=true,reported_at=at})end
local one=viewers:open(host.host_id,id);channels[one]=1
assert(one~='layout:'..host.host_id and viewers:open(host.host_id,nil)=='layout:'..host.host_id,'a named client is observed on its own channel')
flag('w1');assert(#sent2==0 and back.attention==false,'attached, never reported: counts as looking, as before')
assert(viewers:report(host.host_id,id,false))
flag('w2');assert(#sent2==1 and back.attention==true,'attached but unfocused: one notification')
assert(viewers:report(host.host_id,id,true))
flag('w3');assert(#sent2==0 and back.attention==false,'attached and focused: none')
viewers:report(host.host_id,id,false)
channels['layout:'..host.host_id]=1
flag('w4');assert(#sent2==0,'an unnamed client beside it still counts')
channels['layout:'..host.host_id]=nil
channels[viewers:open(host.host_id,other)]=1
flag('w5');assert(#sent2==0,'so does a named one that never reported')
viewers:report(host.host_id,other,true);channels[viewers:open(host.host_id,other)]=nil
flag('w6');assert(#sent2==1,'a focused report dies with its stream')
assert(viewers:report(host.host_id,other,true)==nil and viewers:report(host.host_id,'client-none',true)==nil,'a client that is not attached cannot report')
server.clients=function()return clients end
att:close();assert(require('bmux.server').on_changed==nil and reg2.listeners.attention==nil)
-- The explicit mark-read route (POST /fleet/seen): a client marks agents read
-- that the server cannot see being looked at, one by one or all at once
local routes={}
require('bmux.agentserver').install{fleet={registry=reg2},
  route=function(method,path,fn)routes[method..' '..path]=fn end}
local seen_route=assert(routes['POST /fleet/seen'],'POST /fleet/seen is installed')
local json=require 'json'
local function post(body)
  local status,text=seen_route({body=type(body)=='string'and body or json.encode(body)})
  return status,json.decode(text)
end
reg2:update(front.id,front.generation,{attention=true,reported_at='f2'})
reg2:update(back.id,back.generation,{attention=true,reported_at='k3'})
assert(front.attention==true and back.attention==true,'both flagged with no viewer')
local status,body=post{agent_ids={back.id,'no-such-agent'}}
assert(status==200 and #body.seen==1 and body.seen[1]==back.id,'only the unread agent is reported seen')
assert(back.attention==false and front.attention==true,'one agent marked read, the other untouched')
reg2:update(back.id,back.generation,{attention=true,reported_at='k3'})
assert(back.attention==false,'the event marked read stays read')
reg2:update(back.id,back.generation,{attention=true,reported_at='k4'})
status,body=post{all=true}
assert(status==200 and #body.seen==2 and front.attention==false and back.attention==false,'mark all read')
status,body=post{all=true}
assert(status==200 and #body.seen==0,'marking again is a no-op')
assert(post{}==400 and post{all=true,agent_ids={front.id}}==400 and post('nope')==400,'malformed seen bodies are refused')

-- An inbox ask (BBONE-147): announced once, after ten seconds unanswered, and
-- never with a way to answer it
do
  local at,items,desk,web=0,{},{},{}
  local box=Notifier.inbox{sink=function(m)desk[#desk+1]=m end,emit=function(m)web[#web+1]=m end,
    items=function()return items end,clock=function()return at end}
  items={{id='perm:1',thread_id='t_1',what='approval',summary='rm\27[31m -rf build'}}
  assert(box:check()==10000 and #desk==0,'not at once')
  at=9999;assert(box:check()==1 and #desk==0)
  at=10000;assert(box:check()==nil and #desk==1 and #web==1,'after ten seconds')
  assert(desk[1].title=='boggart waits for approval'and desk[1].body=='rm [31m -rf build',desk[1].title..desk[1].body)
  assert(web[1].open=='inbox'and web[1].id=='perm:1'and web[1].thread_id=='t_1'and not web[1].decisions,'it opens the inbox, nothing more')
  at=60000;box:check();assert(#desk==1,'once')
  items={{id='perm:2',what='approval',summary='a'}};box:check();items={};at=75000;box:check()
  assert(#desk==1 and next(box.seen)==nil,'answered in time: none, and nothing is kept')
  items={{id='perm:3',what='approval'},{id='q:1',what='answer',summary='which?'},{id='perm:4',what='approval'}}
  box:check();at=90000;box:check()
  assert(#desk==2 and desk[2].count==3 and desk[2].body=='3 asks in the inbox','several at once are one notice')
  box:close()
end

-- notify-send with a click that opens the link (stand-ins on PATH, which write
-- down what they were called with): only where the desktop opens bmux:// links,
-- and with the notice as it was where notify-send has no actions
if package.config:sub(1,1)~='\\'then
  local uv=require 'uv';local dir=dofile('tests/scratch_guard.lua').dir('click');local log=dir..'/log'
  local path=os.getenv('PATH')
  -- a notice holds no loop open, so the loop needs something else to run for
  local serve=uv.new_timer();serve:start(20,20,function()end)
  local function tool(name,script)
    local f=assert(io.open(dir..'/'..name,'w'));f:write('#!/bin/sh\n',script,'\n');f:close();uv.fs_chmod(dir..'/'..name,448)
  end
  -- a line in one write: several run at once
  local note='l="${0##*/}"; for a in "$@"; do l="$l|$a"; done; printf "%s\\n" "$l" >>"'..log..'"; '
  local function calls()local f=io.open(log);if not f then return''end;local s=f:read('a');f:close();return s end
  local function await(want,label)
    local till=uv.hrtime()+20e9
    repeat uv.run('nowait');if calls():find(want,1,true)then return end;uv.sleep(2)until uv.hrtime()>till
    error(label..': '..calls())
  end
  local function idle(ms)local till=uv.hrtime()+ms*1e6;repeat uv.run('nowait');uv.sleep(2)until uv.hrtime()>till end
  local function fresh()os.remove(log)end
  local notice={title='boggart waits for approval',body='make release',link='bmux://inbox/perm:1'}
  local plain='notify-send|--app-name=boggart|boggart waits for approval|make release\nbmux://inbox/perm:1\n'
  local ok,err=xpcall(function()
    uv.os_setenv('PATH',dir..':'..path)
    tool('xdg-open',note)
    -- no application for the link: the plain notice
    tool('xdg-mime','exit 0');tool('notify-send',note)
    Notifier.sinks.notify_send(notice);await(plain,'a desktop that cannot open the link')
    assert(not calls():find('--action',1,true),'offers no click')
    -- one that can, and the person clicks
    fresh();tool('xdg-mime','echo boggart-studio.desktop');tool('notify-send',note..'case "$*" in *--action=*) echo default;; esac')
    Notifier.sinks.notify_send(notice);await('xdg-open|bmux://inbox/perm:1\n','a click opens the link')
    assert(calls():find('|--action=default=Open the inbox|',1,true)and select(2,calls():gsub('notify%-send|',''))==1,'one notice, one action, no decision')
    -- dismissed: nothing opens
    fresh();tool('notify-send',note)
    Notifier.sinks.notify_send(notice);await('--action=','a notice with a click');idle(300)
    assert(not calls():find('xdg-open',1,true)and select(2,calls():gsub('notify%-send|',''))==1,'dismissed: '..calls())
    -- a notify-send from before actions refuses the option: shown without one
    fresh();tool('notify-send',note..'case "$*" in *--action=*) exit 1;; esac')
    Notifier.sinks.notify_send(notice);await(plain,'the plain notice instead')
    -- a few wait at once, the rest are plain, and none waits for ever
    fresh();tool('notify-send',note..'case "$*" in *--action=*) exec sleep 60;; esac')
    Notifier.CLICK_WAIT_MS=700
    for _=1,Notifier.CLICK_MAX+1 do Notifier.sinks.notify_send(notice)end
    await(plain:match('^[^\n]*\n'),'the one too many is plain') -- its link's line may come after another's
    idle(1500)
    local _,all=calls():gsub('notify%-send|','');local _,waited=calls():gsub('%-%-action=','')
    assert(all==Notifier.CLICK_MAX+1 and waited==Notifier.CLICK_MAX,'bounded, and not shown again after the wait: '..calls())
    fresh();tool('notify-send',note)
    Notifier.sinks.notify_send(notice);await('--action=','the places are free again')
    idle(200)
  end,debug.traceback)
  serve:close();uv.os_setenv('PATH',path);sys.rmtree(dir)
  assert(ok,err)
end

-- The same over the real socket: bmux.client names itself and reports
if package.config:sub(1,1)~='\\'then
  local uv=require 'uv';local control=require 'control';local Layout=require 'bmux.client'
  local dir=dofile('tests/scratch_guard.lua').dir('notify');local socket=dir..'/sock'
  local got={};local c,admin
  local function await(check,label)
    local deadline=uv.hrtime()+8e9
    repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
    error(label)
  end
  local function good(fn)
    local done,failure,value=false
    fn(function(e,v)done=true;failure=e;value=v end);await(function()return done end,'request deadline')
    assert(not failure,failure and failure.message);return value
  end
  local function refused(body)
    local done,status=false
    admin:request('POST','/layout/focus',body,function(_,_,s)done=true;status=s end)
    await(function()return done end,'focus refusal');return status
  end
  local ok,err=xpcall(function()
    assert(control.start{socket=socket,notify_sink=function(m)got[#got+1]=m end,notify_inbox_after=0.3})
    local reg3=control.fleet.registry
    c=Layout.new{socket=socket};admin=require('terminal.client').new{socket=socket}
    good(function(cb)c:start(cb)end)
    local agent=reg3:register{provider='claude',name='Live'}
    good(function(cb)c:command('workspace_create',{title='W'},cb)end)
    local w=c:view().workspaces[1];local s=w.surfaces[1]
    good(function(cb)c:command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=s.tree.id,
      view={kind='agent',agent_id=agent.id,title='Live'}},cb)end)
    local viewing=function()return control.attention:viewer_attached()end
    assert(viewing(),'attached without a report counts')
    c:set_focused(false);await(function()return not viewing()end,'unfocused report')
    reg3:update(agent.id,agent.generation,{attention=true,reported_at='s1'})
    assert(#got==1 and agent.attention==true,'behind other windows: one notification')
    c:set_focused(true);await(viewing,'focused report')
    assert(agent.attention==false,'bringing the window forward reads the agent in front')
    reg3:update(agent.id,agent.generation,{attention=true,reported_at='s2'})
    assert(#got==1 and agent.attention==false,'focused: none')
    -- focus that flips while a report is in flight settles on the last value
    c:set_focused(false);c:set_focused(true);c:set_focused(false)
    await(function()return not viewing()and not c.reporting end,'last focus wins')
    -- a reopened stream is told again without another focus change
    c.watch:cancel();await(function()return c.status=='disconnected'end,'stream dropped')
    good(function(cb)c:start(cb)end)
    await(function()return not c.reporting and not viewing()end,'focus re-reported after reconnect')
    assert(refused{host_id=c.host_id,client_id=c.client_id}==400,'focused is required')
    assert(refused{host_id='other',client_id=c.client_id,focused=true}==409,'another host is refused')
    assert(refused{host_id=c.host_id,client_id='nobody-here',focused=true}==409,'an unattached client is refused')
    assert(c.status=='live')
    -- a real parked ask of this serve: the desktop sink and the event stream
    got={};local perm=require 'perm'
    local heard={};local h=bog.events.on('inbox:waiting',function(_,d)heard[#heard+1]=d end)
    local quick=perm.request('bash',{command='true'});quick.serve_job=1;local quick_id=perm.track(quick)
    local ask=perm.request('bash',{command='make release'});ask.serve_job=2
    require('approvals').decide(quick_id,'deny')
    local ask_id=perm.track(ask)
    await(function()return #got>0 end,'the unanswered ask is announced')
    assert(#got==1 and #heard==1 and got[1].id==ask_id and got[1].body:find('make release',1,true),'only the one left waiting')
    assert(perm.pending[ask_id].decision==nil,'the notice decides nothing')
    require('approvals').decide(ask_id,'deny');bog.events.off(h)
  end,debug.traceback)
  if c then c:close()end;if admin then admin:close()end;control.stop();uv.run('nowait')
  uv.fs_unlink(socket);uv.fs_rmdir(dir)
  assert(ok,err)
end
print('bmux_notify: one notification per needs-you edge, debounced, silent while focused, cleared on focus')
return 0
