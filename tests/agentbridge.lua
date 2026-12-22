local Bridge=require 'tui.agentbridge'
local json=require 'json'
local Input=require 'tui.input'
local queue,sent={},{}
local channel={send=function(_,s)sent[#sent+1]=json.decode(s);return true end,
  receive=function()return table.remove(queue,1)end,state=function()return {}end,close=function()end}
local st={box=Input.new(),coord={session={id=123,model='fixture',inbox={}}},entries={}}
local bridge=Bridge.new(st,channel);local serial=0
queue[1]=json.encode{v=1,type='bind',id='runtime',generation=4};bridge:poll()
assert(sent[#sent].type=='state' and sent[#sent].state=='idle')
assert(not bridge.workers and sent[#sent].capabilities.worker_stop==false,'worker reports require feature negotiation')
local function command(action,fields)
  serial=serial+1
  local c={v=1,type='command',id='runtime',generation=4,command_seq=serial,command_id='cmd'..serial,
    input_revision=bridge.revision,action=action}
  for k,v in pairs(fields or {})do c[k]=v end
  queue[1]=json.encode(c);bridge:poll()
  for i=#sent,1,-1 do if sent[i].command_id==c.command_id then return sent[i],c end end
  error('no command acknowledgement')
end
assert(command('prompt',{text='first'}).accepted);assert(bridge:take_prompt()=='first')
st.box:paste('human draft');bridge:poll()
assert(not command('prompt',{text='unsafe'}).accepted and st.box.line=='human draft')
st.box:_set('');bridge:poll()
assert(not command('prompt',{text='stale',input_revision=0}).accepted)
assert(not command('prompt',{text='wrong runtime',generation=3}).accepted)
st.running=true;assert(command('prompt',{text='steer'}).accepted and st.coord.session.inbox[1]=='steer')
local result,c=command('interrupt');assert(result.accepted and st.abort)
queue[1]=json.encode(c);bridge:poll();assert(sent[#sent].error=='replayed command')
st.pending={name='write',summary='fixture write'};bridge:poll();local first=bridge.request_id
assert(not command('approve',{request_id='wrong',decision='approve'}).accepted and not st.pending.decision)
assert(command('approve',{request_id=first,decision='reject'}).accepted and st.pending.decision=='reject')
st.pending={name='write',summary='same text, new live request'};bridge:poll()
assert(bridge.request_id~=first and not command('approve',{request_id=first,decision='approve'}).accepted)
assert(not command('prompt',{text='blocked dialog'}).accepted)
assert(command('approve',{request_id=bridge.request_id,decision='approve'}).accepted)
st.pending=nil;st.running=false;st.abort=false;bridge:poll()
local function replace_session(session)
  local previous,revision=st.coord.session,bridge.revision
  local inbox=previous.inbox;local count=inbox and #inbox
  st.coord={session=session}
  -- A command observed on the old conversation arrives before another state
  -- publication. The owner must notice replacement before applying it.
  local rejected=command('prompt',{text='must stay on old conversation',input_revision=revision})
  assert(not rejected.accepted and bridge.revision==revision+1,'conversation replacement invalidates observed prompt revision')
  assert(bridge:take_prompt()==nil and not session.inbox and previous.inbox==inbox and (not inbox or #inbox==count))
  assert(command('prompt',{text='fresh conversation'}).accepted and bridge:take_prompt()=='fresh conversation')
  bridge:poll();assert(bridge.revision==revision+1 and bridge.generation==4,'unchanged conversation keeps its revision and runtime')
end
replace_session{id=124,model='fixture'}
replace_session{id=124,model='fixture'} -- replacing a coordinator object can retain its saved session ID
local revision=bridge.revision;st.coord.session.id=125;st.running=true
assert(not command('prompt',{text='stale session ID',input_revision=revision}).accepted and bridge.revision==revision+1)
assert(bridge:take_prompt()==nil and not st.coord.session.inbox)
assert(command('prompt',{text='fresh steering'}).accepted and st.coord.session.inbox[1]=='fresh steering')
revision=bridge.revision;st.coord.session.model='other model';bridge:poll()
assert(bridge.revision==revision,'informational model changes do not expire input')
-- BMUX-159: allow-listed git verbs run as commands, never as model turns;
-- anything else (including session-changing commands) stays literal input.
st.running=false;bridge:poll()
assert(command('prompt',{text='/status'}).accepted)
assert(bridge:take_prompt()==nil and bridge:take_slash()=='/status','/status is a command, not a turn')
assert(command('prompt',{text='/commit feat: C'}).accepted and bridge:take_slash()=='/commit feat: C')
for _,literal in ipairs{'/model x','/unknownthing','/statusx','/auth key k','/exit'} do
  assert(command('prompt',{text=literal}).accepted,literal)
  assert(bridge:take_slash()==nil and bridge:take_prompt()==literal,literal..' must stay model input')
end
assert(command('prompt',{text='/diff'}).accepted)
assert(not command('prompt',{text='/push'}).accepted,'a queued command owns the session until it runs')
assert(bridge:take_slash()=='/diff')
st.running=true
local busy=command('prompt',{text='/push'})
assert(not busy.accepted and busy.error=='commands run between turns')
local inbox=#(st.coord.session.inbox or {})
assert(command('prompt',{text='/model y'}).accepted and st.coord.session.inbox[inbox+1]=='/model y')
st.running=false;bridge:poll()
print('TUI bridge: draft/conversation revision guards, prompt/steer, generation/replay checks, interrupt and exact approval identity pass')
return 0
