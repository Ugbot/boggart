local Control=require 'agentcontrol';local json=require 'json'
local function fixture()
  local incoming,outgoing={},{};local rev=0;local closed=false
  local channel={send=function(_,bytes)outgoing[#outgoing+1]=json.decode(bytes);return true end,
    receive=function()return table.remove(incoming,1)end,close=function()closed=true;rev=rev+1 end,
    revision=function()return rev end,state=function()return {closed=closed}end}
  local c=Control.new(channel,'runtime',2)
  local function push(value)
    rev=rev+1;incoming[#incoming+1]=type(value)=='string' and value or json.encode(value)
  end
  local function state(sequence,fields)
    local value={v=1,type='state',id='runtime',generation=2,sequence=sequence,state='idle',session_id=44,
      model='fixture',input_revision=0,draft_bytes=0,capabilities={prompt=true,interrupt=false,approve=false}}
    for k,v in pairs(fields or {})do value[k]=v end;push(value)
  end
  assert(outgoing[1].type=='bind' and outgoing[1].generation==2)
  return c,push,state,outgoing,channel
end
local c,push,state,out=fixture()
assert(not c:command('prompt',{text='before handshake'}))
state(1);assert(c:poll().session_id==44)
local sent,id=c:command('prompt',{text='literal / ! command',input_revision=9});assert(sent)
assert(out[#out].input_revision==9 and out[#out].text=='literal / ! command' and out[#out].command_seq==1)
push{v=1,type='result',id='runtime',generation=2,command_id=id,accepted=false,error='draft changed'}
assert(c:poll().control_result.error=='draft changed' and c.pending_count==0)
do -- two outcomes in one read are both kept (two clients, one agent)
  local _,one=c:command('prompt',{text='one'});local _,two=c:command('prompt',{text='two'})
  push{v=1,type='result',id='runtime',generation=2,command_id=one,accepted=false,error='busy'}
  push{v=1,type='result',id='runtime',generation=2,command_id=two,accepted=true}
  local fields=c:poll()
  assert(#fields.control_results==2 and fields.control_results[1].id==one and fields.control_result.id==two)
  local registry=require'fleet'.new{};local rec=registry:register{provider='fixture',name='two clients'}
  registry:update(rec.id,rec.generation,fields)
  assert(rec.control_results[1].error=='busy'and rec.control_results[2].accepted and rec.control_result.id==two)
  for i=1,20 do registry:update(rec.id,rec.generation,{control_results={{id='later:'..i,accepted=true}}})end
  assert(#rec.control_results==8 and rec.control_results[1].id=='later:13'and rec.control_result.id=='later:20','the last few are kept')
end
for _=1,32 do assert(c:command('prompt',{text='pending'}))end
assert(not c:command('prompt',{text='overflow'}) and c.pending_count==32)
state(1);assert(c:poll().error=='invalid agent state' and not c:command('prompt',{text='after error'}))
for _,bad in ipairs({'not json',json.encode{v=1,type='state',id='wrong',generation=2}})do
  local x,add=fixture();add(bad);assert(x:poll().capabilities.prompt==false)
end
do
  local x,_,send_state=fixture();send_state(1,{capabilities={prompt='yes',interrupt=false,approve=false}})
  assert(x:poll().error=='invalid agent capability')
  send_state(2);assert(x:poll()==nil and not x.status,'a failed channel cannot restore stale buffered capabilities')
end
do
  local x,_,send_state,_,channel=fixture();send_state(1);x:poll();channel:close()
  local fields=x:poll();assert(fields.state=='alive' and not fields.capabilities.prompt and not x:command('interrupt'))
end
do
  local x,add,send_state=fixture()
  send_state(1,{capabilities={prompt=true,interrupt=false,approve=false,worker_stop=true}});x:poll()
  local worker={session_id=101,incarnation=3,parent_session_id=44,name='Worker',model='fixture',
    state='running',activity='running',can_stop=true,error=false}
  add{v=1,type='worker',id='runtime',generation=2,sequence=1,worker=worker}
  assert(x:poll().workers[1].session_id==101)
  local sent,id=x:command('worker_stop',{worker_session_id=101,worker_incarnation=3});assert(sent)
  add{v=1,type='result',id='runtime',generation=2,command_id=id,accepted=true}
  local fields=x:poll();assert(fields.worker_results[1].worker_incarnation==3 and not fields.control_result)
  add{v=1,type='worker',id='runtime',generation=2,sequence=1,worker=worker}
  assert(x:poll().error=='invalid worker state','worker sequence replay fails closed')
end
-- BMUX-157: the hunk and shell preview of an approval are checked like the rest
do
  local function ask(fields)
    local x,_,send_state=fixture();local request={id='approval:1',kind='approval',name='write',summary='B.txt +1 -0'}
    for k,v in pairs(fields)do request[k]=v end
    send_state(1,{state='waiting_for_approval',request=request});return x:poll()
  end
  local function diff(fields)
    local d={path='B.txt',added=1,removed=0,truncated=false,hunk={{'+','hello\tthere'}}}
    for k,v in pairs(fields or {})do d[k]=v end;return d
  end
  local good=ask{diff=diff(),input_preview='make \\\n\ttest'}
  assert(good.request.diff.hunk[1][2]=='hello\tthere'and good.request.input_preview=='make \\\n\ttest',good.error)
  local big={};for i=1,60 do big[i]={'+',string.rep('x',390)}end
  for name,bad in pairs{text={diff='+hello'},null={diff=json.null},empty={diff=diff{hunk=json.array}},kind={diff=diff{hunk={{'?','x'}}}},
    row={diff=diff{hunk={{'+'}}}},extra={diff=diff{hunk={{'+','x','y'}}}},control={diff=diff{hunk={{'+','\27[2J'}}}},
    newline={diff=diff{hunk={{'+','a\nb'}}}},utf8={diff=diff{path='\255'}},count={diff=diff{added=-1}},flag={diff=diff{truncated=1}},
    unknown={diff=diff{more=1}},big={diff=diff{hunk=big}},input={input_preview=string.rep('x',2049)},input_control={input_preview='\27[2J'}}do
    assert(ask(bad).error=='invalid approval request',name..': '..tostring(ask(bad).error))
  end
end
print('Agent host: bind/metadata, command identity/revision, bounded pending requests, malformed/stale frames and channel-loss capabilities pass')
return 0
