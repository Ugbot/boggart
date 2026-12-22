-- OSC titles, bells, notifications and OSC 52 leave a server pane (BMUX-318,
-- BMUX-319) and reach the terminal.* bus in production (BMUX-40).
if package.config:sub(1,1)=='\\'then return end
local uv=require 'uv';local json=require 'json';local bus=require 'bus'
local terminal=require 'terminal'
local Registry=require 'terminal.registry';local Replica=require 'terminal.replica'
local Remote=require 'terminal.remote';local Signals=require 'terminal.signals'
local Clipboard=require 'terminal.clipboard';local ViewSignals=require 'terminal.viewsignals'
local Capture=require 'bmux.capture'
local function await(check,what)
  local deadline=uv.hrtime()+5e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error('terminal signals deadline: '..what)
end
local function osc(body)return '\27]'..body..'\7'end

-- The policy knob: unknown values fall back to off, never wider.
assert(Clipboard.parse('write').write and not Clipboard.parse('write').read)
assert(Clipboard.parse('read-write').read and not Clipboard.parse('off').write)
assert(not Clipboard.parse('yes'))
local bogus=Clipboard.policy('sometimes');assert(not bogus.read and not bogus.write,'a typo denies')
if not os.getenv('BOGGART_TERMINAL_CLIPBOARD')then
  assert(Clipboard.policy('off').write==false and Clipboard.policy('write').write==true,'host setting is honoured')
end

-- Production wiring: a registry pane publishes on the bus with nobody
-- draining it by hand, and keeps the folded state for every consumer.
local observed={}
local sub=bus.subscribe('terminal.*',function(topic,payload)observed[#observed+1]={topic=topic,event=json.decode(payload)}end)
local registry=Registry.new{clipboard='write'}
local script=[[stty -echo; printf '\033]2;first title\007\007\033]9;build done\007\033]7;file:///tmp\007\033]52;c;SGVsbG8=\007READY'; while IFS= read -r l; do printf "$l"; done]]
local rec=assert(registry:open{cmd='/bin/sh',args={'-c',script},cols=40,rows=6,history=16})
local entry=registry.entries[rec.id]
local function seen(topic)for _,o in ipairs(observed)do if o.topic==topic then return o.event end end end
await(function()return seen('terminal.clipboard')end,'bus events from a live pane')
local title=seen('terminal.title')
assert(title and title.text=='first title' and title.pane_id==rec.id,'title reaches the bus with the pane identity')
assert(seen('terminal.bell') and seen('terminal.notification').title=='build done' and seen('terminal.cwd'),'bell, notification and cwd reach the bus')
assert(seen('terminal.clipboard').text=='Hello','an allowed OSC 52 write is published')
local s=registry:signals(entry)
assert(s.title=='first title' and s.bells==1 and s.notifications==1 and s.notification.title=='build done')
assert(s.clipboards==1 and s.clipboard.text=='Hello','the write is kept for an attached view')

-- The checkpoint journal reads cwd without consuming anything else.
Capture.metadata(entry)
assert(entry.cwd=='/tmp','OSC 7 still sets the saved cwd')
assert(registry:signals(entry).title=='first title','capture leaves the title for other consumers')
do
  local t <close> =terminal.new(20,4,0)
  local bare={id='bare',term=t}
  t:feed(osc('2;kept')..osc('7;file:///tmp')..'\7')
  Capture.metadata(bare)
  local folded=Signals.drain(bare)
  assert(bare.cwd=='/tmp' and folded.title=='kept' and folded.bells==1,'one drain serves checkpoint and signals')
end

-- Attached views: the frame carries the signals; an earlier OSC 52 write is
-- never replayed to a new reader.
local host=registry.attachments
local first=json.decode(assert(host:attach(entry,{generation=1,tail=0})))
assert(first.signals and first.signals.title=='first title' and first.signals.bells==1,'initial frame carries the title')
assert(first.signals.clipboard==nil,'attach does not replay an old clipboard write')
local other=json.decode(assert(host:attach(entry,{generation=1,tail=0})))
local replica=Replica.new(entry.id,entry.generation);assert(replica:apply(first))
local view1=replica.view
assert(entry.term:write([[\033]2;second\007\007\033]52;c;V29ybGQ=\007X]]..'\n'))
await(function()return registry:signals(entry).clipboards==2 end,'second clipboard write')
local second=json.decode(assert(host:updates(entry,{attachment_id=first.attachment_id,attachment_token=first.attachment_token,after=first.cursor})))
assert(second.signals.title=='second' and second.signals.bells==2,'a title or bell alone produces a frame')
assert(second.signals.clipboard and second.signals.clipboard.text=='World','nobody controls input: every viewer gets the write')
assert(replica:apply(second));local view2=replica.view
assert(view2.signals.clipboard.text=='World' and view2.signals.title=='second')
local backwards={};for k,v in pairs(second)do backwards[k]=v end
backwards.after=second.cursor;backwards.cursor=second.cursor+1;backwards.kind='delta';backwards.changes={}
backwards.scrollback=false;backwards.signals={seq=0,bells=0,notifications=0}
assert(not replica:apply(backwards),'counters that run backwards are a protocol error')

-- The view turns the server's state into ordinary typed events.
local remote=setmetatable({pending_events={},lost_events=0,clipboard_seen=0},{__index=Remote})
remote:_signals(view1)
local events=remote:events()
assert(#events==1 and events[1].type=='title' and events[1].text=='first title','first image: title only, no stale bell')
remote:_signals(view2);remote:_signals(view2)
events=remote:events()
local kinds={};for _,e in ipairs(events)do kinds[#kinds+1]=e.type end
assert(table.concat(kinds,',')=='title,bell,clipboard','new title, bell and one clipboard write: '..table.concat(kinds,','))
assert(events[3].text=='World' and events[3].query==false)

-- With a controller, only it receives the write.
local control=json.decode(assert(host:control(entry,{attachment_id=first.attachment_id,attachment_token=first.attachment_token})))
assert(control.control_token)
assert(entry.term:write([[\033]52;c;U2VjcmV0\007]]..'\n'))
await(function()return registry:signals(entry).clipboards==3 end,'third clipboard write')
local mine=json.decode(assert(host:updates(entry,{attachment_id=first.attachment_id,attachment_token=first.attachment_token,after=second.cursor})))
local theirs=json.decode(assert(host:updates(entry,{attachment_id=other.attachment_id,attachment_token=other.attachment_token,after=other.cursor})))
assert(mine.signals.clipboard and mine.signals.clipboard.text=='Secret','the controller gets the write')
assert(theirs.signals and theirs.signals.clipboard==nil,'a watching viewer does not')

-- A registry with the clipboard off never sees a write at all.
local closed=Registry.new{clipboard='off'}
local quiet=assert(closed:open{cmd='/bin/sh',args={'-c',[[printf '\033]52;c;SGVsbG8=\007\033]2;t\007'; sleep 5]]},cols=20,rows=4,history=0})
await(function()return closed:signals(closed.entries[quiet.id]).title=='t'end,'title with clipboard off')
assert(closed:signals(closed.entries[quiet.id]).clipboards==0,'OSC 52 stays denied when the host says off')
closed:shutdown()

-- Studio's pane: policy decides the system clipboard; a local pane publishes.
do
  local t <close> =terminal.new(20,4,0)
  t:clipboard_policy(true,true)
  t:feed(osc('52;c;SGk=')..osc('52;c;?')..osc('2;local'))
  local view,set={},nil
  observed={}
  ViewSignals.apply(view,t,t:events(),{clipboard={read=true,write=true},
    set_clipboard=function(text)set=text end,get_clipboard=function()return 'pasted'end,pane_id='studio-1'})
  assert(set=='Hi','an allowed write sets the system clipboard')
  assert(t:replies()==osc('52;c;cGFzdGVk'),'an allowed read answers through the reply queue')
  assert(view.title=='local' and seen('terminal.title').pane_id=='studio-1','a local pane publishes on the bus')
  set=nil
  ViewSignals.apply(view,t,{{type='clipboard',text='nope',query=false}},{clipboard={read=false,write=false},set_clipboard=function(x)set=x end})
  assert(set==nil,'clipboard off leaves the system clipboard alone')
end

-- Fleet: an agent's pane title, bells and notification reach the roster and
-- the wire record a remote roster validates.
do
  local fleet=require('fleet').new()
  local agents=require('bmux.agents').new(registry,{clients=function()return 0 end,close_streams=function()end,broadcast=function()return 0 end},'host1',{registry=fleet})
  local row=fleet:register{provider='boggart',name='worker'}
  agents:_refresh({rec=row,entry=entry})
  assert(row.title=='second' and row.bells==2 and row.notifications==1,'Fleet row carries the pane signals')
  assert(row.attention==true and row.reported_event=='notification','an unseen notification asks for attention')
  local wire=agents:_record(row)
  assert(wire.title=='second' and wire.bells==2 and wire.notification.title=='build done' and wire.attention)
  local snapshot=assert(require('bmux.fleetsnapshot').validate{v=1,host_id='host1',revision=0,agents={wire}})
  assert(snapshot.agents[1].title=='second' and snapshot.agents[1].notification.title=='build done','remote roster accepts it')
  local bad={};for k,v in pairs(wire)do bad[k]=v end;bad.bells=-1
  assert(not require('bmux.fleetsnapshot').validate{v=1,host_id='host1',revision=0,agents={bad}},'counts are validated')
  agents:close()
end

bus.unsubscribe(sub)
registry:shutdown()
print('terminal_signals: ok')
