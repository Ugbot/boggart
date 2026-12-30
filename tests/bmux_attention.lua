-- One attention state per Fleet row (BMUX-41): idle, running, needs_you,
-- unread or error, computed by the server and the same on /fleet and its
-- stream. An agent goes running -> needs_you while an inbox item waits ->
-- running once answered -> unread when its turn ends -> idle after
-- POST /fleet/seen; a non-zero exit is an error. A finished command in a pane
-- (OSC 133) is unread without an OS notification.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local control=require 'control';local perm=require 'perm'
local Fleet=require 'fleet';local Client=require 'bmux.fleetclient';local Native=require 'terminal.client'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-attention-XXXXXX'));local socket=dir..'/sock'
local client,admin;local notified={}
local function await(check,label)
  local deadline=uv.hrtime()+30e9 -- bounds a hang
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>deadline
  error(label or 'attention deadline')
end
local function good(fn)
  local done,why,value=false;fn(function(e,v)done=true;why=e;value=v end)
  await(function()return done end,'request');assert(not why,why and why.message);return value
end
local function post(path,body)return good(function(cb)admin:request('POST',path,body,cb)end)end

-- the state itself, over what a row says
local S=Fleet.attention_state
assert(S{state='idle'}=='idle'and S{state='running'}=='running'and S{state='alive'}=='idle')
assert(S{state='waiting_for_approval'}=='needs_you'and S{state='waiting_for_answer'}=='needs_you')
assert(S({state='running'},true)=='needs_you','an inbox item outranks a running turn')
assert(S{state='idle',unread=true}=='unread'and S{state='running',unread=true}=='running')
assert(S{state='alive',attention=true,reported_event='bell'}=='unread')
assert(S{state='idle',attention=true,reported_event='Notification'}=='needs_you')
assert(S{state='failed'}=='error'and S{state='stopped'}=='idle'and S{state='exited'}=='idle')

local ok,why=xpcall(function()
  assert(control.start{socket=socket,notify_sink=function(n)notified[#notified+1]=n end})
  local registry=control.fleet.registry
  admin=Native.new{socket=socket};client=Client.new{socket=socket}
  good(function(cb)client:start(cb)end)
  local function reaches(id,wanted,label)
    await(function()local r=client:find(id);return r and r.attention_state==wanted end,
      label..': wanted '..wanted..', the stream says '..tostring((client:find(id)or{}).attention_state))
    for _,r in ipairs(control.fleet:snapshot().agents)do if r.id==id then assert(r.attention_state==wanted,label..': /fleet agrees')end end
  end
  local rec=registry:register{provider='boggart',name='Worker',thread_id='th_attention'}
  registry:bind(rec.id,1,{approve=function()return true end})
  registry:update(rec.id,1,{state='idle'});reaches(rec.id,'idle','a new agent')
  registry:update(rec.id,1,{state='running'});reaches(rec.id,'running','a turn')

  -- an inbox item for its thread, then the answer
  local ask={name='bash',summary='make test',thread_id='th_attention'};perm.track(ask)
  reaches(rec.id,'needs_you','an inbox item')
  ask.decision='approve';perm.settle(ask)
  reaches(rec.id,'running','the item is answered')
  -- and its own approval request
  registry:update(rec.id,1,{state='waiting_for_approval',request={id='a1',name='write',summary='B.txt'}})
  reaches(rec.id,'needs_you','its own approval')
  registry:update(rec.id,1,{state='running',request=false});reaches(rec.id,'running','approved')

  registry:update(rec.id,1,{state='idle'});reaches(rec.id,'unread','the turn ended')
  registry:update(rec.id,1,{state='idle',bytes=9});reaches(rec.id,'unread','a later report changes nothing')
  assert(#notified==0,'a finished turn alone interrupts nobody')
  assert(post('/fleet/seen',{agent_ids={rec.id}}).seen[1]==rec.id)
  reaches(rec.id,'idle','read')
  assert(#post('/fleet/seen',{agent_ids={rec.id}}).seen==0,'already read')
  registry:update(rec.id,1,{state='running'});registry:update(rec.id,1,{state='idle'})
  registry:update(rec.id,1,{state='running'});reaches(rec.id,'running','a new turn')
  registry:update(rec.id,1,{state='idle'});reaches(rec.id,'unread','its end')
  post('/fleet/seen',{all=true});reaches(rec.id,'idle','mark all read')

  -- a row another part of the process owns has the same states
  local row={id='src:1',generation=1,provider='codex',name='Elsewhere',state='running'}
  local roster=require 'roster'
  roster.register{name='attnsrc',list=function()return {row}end};registry:_changed()
  reaches('src:1','running','a sourced row')
  row.state='idle';registry:_changed();reaches('src:1','unread','its turn ended')
  assert(post('/fleet/seen',{agent_ids={'src:1'}}).seen[1]=='src:1');reaches('src:1','idle','read')
  -- its failure can be read too, and a later one is a new error
  row.state='failed';registry:_changed();reaches('src:1','error','it failed')
  assert(post('/fleet/seen',{all=true}).seen[1]=='src:1');reaches('src:1','idle','the failure is read')
  row.state='running';registry:_changed();reaches('src:1','running','it runs again')
  row.state='failed';registry:_changed();reaches('src:1','error','and fails again')
  roster.unregister('attnsrc')

  -- real processes: a non-zero exit, and a command that ends in a pane
  local function launch(name,script)
    return good(function(cb)client:launch({provider='custom',name=name,cmd='/bin/sh',args={'-c',script},history=0},cb)end).agent_id
  end
  local bad=launch('Bad','exit 3');reaches(bad,'error','a non-zero exit')
  assert(client:find(bad).exit_status==3)
  await(function()return client:can_command()end)
  local fine=launch('Fine','exit 0');await(function()local r=client:find(fine);return r and r.state=='exited'end)
  reaches(fine,'idle','a clean exit')
  await(function()return client:can_command()end)
  -- D with no C before it is a shell's first prompt, not a finished command
  local shell=launch('Shell',"printf '\\033]133;D;0\\007\\033]133;A\\007ONE\\n'; IFS= read -r l; printf '\\033]133;C\\007out\\n\\033]133;D;1\\007'; IFS= read -r l")
  await(function()local r=registry.agents[shell];return r and (r.bytes or 0)>0 end)
  reaches(shell,'idle','a first prompt')
  local entry=control.fleet.sessions[shell].entry
  assert(entry.term:write('go\n'));reaches(shell,'unread','a command finished')
  assert(client:find(shell).attention~=true and #notified==0,'a finished command does not raise an OS notification')
  post('/fleet/seen',{agent_ids={shell}});reaches(shell,'idle','read')
  -- a client refuses a state it does not know
  local bent=json.decode(json.encode(client:view()));bent.agents[1].attention_state='shouting'
  assert(not require('bmux.fleetsnapshot').validate(bent))
end,debug.traceback)
if client then client:close()end;if admin then admin:close()end
control.stop();uv.run('nowait');assert(ok,why);sys.rmtree(dir)
print('bmux_attention: idle, running, needs_you, unread and error from one place, on /fleet and its stream')
return 0
