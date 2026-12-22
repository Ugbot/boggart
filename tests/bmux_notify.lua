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
print('bmux_notify: one notification per needs-you edge, debounced, silent while focused, cleared on focus')
return 0
