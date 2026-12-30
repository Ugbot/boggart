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
-- BMUX-157: a pending write publishes the hunk it would make, capped, so the
-- person approving from Fleet reads the change and not only 'B.txt +1 -0'
do
  local perm=require 'perm';local dir=assert(require('uv').fs_mkdtemp(sys.tmpdir()..'/agentbridge-XXXXXX'))
  local raw={};channel.send=function(_,s)raw[#raw+1]=s;sent[#sent+1]=json.decode(s);return true end
  st.pending=perm.request('write',{path=dir..'/B.txt',content='hello from \27[31mmock\n'});bridge:poll()
  local request=sent[#sent].request
  assert(request and request.diff,'a pending write publishes request.diff')
  assert(request.diff.hunk[1][1]=='+'and request.diff.hunk[1][2]=='hello from ?[31mmock',json.encode(request.diff))
  assert(request.diff.path==dir..'/B.txt'and request.diff.added==1 and request.diff.removed==0 and request.diff.truncated==false)
  local frames=#raw;bridge:poll();assert(#raw==frames,'an unchanged request is not sent again')
  -- 200 KB: truncated, inside the frame, the counts still the whole change's
  for _,line in ipairs{string.rep('x',99),string.rep('"',99),string.rep('é',2000)}do
    local rows={};for i=1,200000//#line+1 do rows[i]=line end
    st.pending=perm.request('write',{path=dir..'/B.txt',content=table.concat(rows,'\n')..'\n'});bridge:poll()
    request=sent[#sent].request
    assert(request.diff.truncated==true and request.diff.added==#rows and #request.diff.hunk<#rows)
    assert(#json.encode(request.diff)<=16384 and #raw[#raw]<65536,#raw[#raw])
  end
  st.pending=perm.request('bash',{command='make \\\n  test\27[2J'..string.rep(' x',2000)});bridge:poll()
  request=sent[#sent].request
  assert(request.diff==nil and request.input_preview:sub(1,16)=='make \\\n  test?[2'and #request.input_preview==2048)
  assert(request.input_preview:find('\n... cut short: this is not the whole command',1,true),'a cut command says so')
  st.pending=nil;bridge:poll();sys.rmtree(dir)
end
print('TUI bridge: draft/conversation revision guards, prompt/steer, generation/replay checks, interrupt and exact approval identity pass')
return 0
