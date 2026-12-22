-- tests/bmux_fleet_threads.lua -- Fleet agents that work in threads (BMUX-142)
-- and keep their identity across a server restart (BMUX-143).
--
--   launch shape   worktree/thread_id/model/effort/title validated: cwd with a
--                  worktree, both a worktree and a thread, model on a foreign
--                  agent are all 400 before anything runs
--   argv           a Boggart default profile gets --model, --effort and the
--                  thread's session to resume
--   launch         {worktree:{base:'HEAD'}, title:'t1'} opens a managed
--                  thread: the row carries thread_id, branch boggart/t1-*,
--                  cwd = the thread's worktree; the agent holds the thread's
--                  lease while it runs and drops it when it stops
--   session        the agent's reported session becomes threads.session_id;
--                  launch {thread_id} while it runs is that same agent
--   identity       ids persist per saved session: a fresh registry on the
--                  same key mints after the old high-water mark; a restart
--                  restores the agent under its id at generation+1, the old
--                  generation is 409 stale, and thread:<id> reaches the agent
--                  before and after the restart
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
local Shape=require 'bmux.agentcommands';local Agents=require 'bmux.agents';local Fleet=require 'fleet'
local TS=require 'threadstore'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-fleet-threads-XXXXXX'));local socket=dir..'/sock'
local name='fleet-threads-'..serve.token(8)
local clients={}
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function sh(cmd)local p=io.popen(cmd..' 2>&1');local s=p:read('a');p:close();return s end
local function await(check,label)
  local end_at=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>end_at
  error((label or 'fleet thread deadline'))
end
local function client()local c=Native.new{socket=socket};clients[#clients+1]=c;return c end
local function request(c,method,path,body,wanted)
  local done,why,value,status=false
  c:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end,path)
  local said=why and why.response and json.encode(why.response)or tostring(why and why.message)
  assert(status==(wanted or 200),path..': HTTP '..tostring(status)..' wanted '..tostring(wanted or 200)..': '..said)
  return value,why and (why.response or why)
end
local function stop()for _,c in ipairs(clients)do c:close()end;clients={};control.stop();uv.run('nowait')end
local SG=dofile('tests/scratch_guard.lua')('bft')
local repo=SG.root..'/repo'
local ok,why=xpcall(function()
  -- ---- shapes ----------------------------------------------------------------
  local env={host_id='h',client_id='c',command_seq=1}
  local function shape(fields)
    local b={};for k,v in pairs(env)do b[k]=v end;for k,v in pairs(fields)do b[k]=v end
    return Shape.validate('launch',b)
  end
  assert(shape{provider='custom',cmd='/bin/sh',worktree={base='HEAD'},title='t'})
  assert(shape{provider='boggart',thread_id='t_1',model='m',effort='high'})
  assert(not shape{provider='custom',cmd='/bin/sh',worktree={base='HEAD'},cwd='/tmp'},'cwd with a worktree')
  assert(not shape{provider='custom',cmd='/bin/sh',thread_id='x',cwd='/tmp'},'cwd with a thread')
  assert(not shape{provider='custom',cmd='/bin/sh',worktree={},thread_id='x'},'a worktree and a thread')
  assert(not shape{provider='custom',cmd='/bin/sh',worktree={repo='relative'}},'a relative repo')
  assert(not shape{provider='custom',cmd='/bin/sh',worktree={other=1}},'an unknown worktree field')
  assert(not shape{provider='custom',cmd='/bin/sh',model='m'},'model on a foreign agent')
  assert(not shape{provider='boggart',args={'--tui'},model='m'},'model with literal arguments')
  assert(not shape{provider='boggart',thread_id='x',resume_id=3},'resume with a thread')
  assert(not shape{provider='boggart',title='t'},'a title names a new worktree')
  local argv=Agents.argv({provider='boggart',model='claude-x',effort='high'},{session_id=42})
  assert(table.concat(argv,' ')=='--tui --model claude-x --effort high --resume 42',table.concat(argv,' '))
  assert(table.concat(Agents.argv({provider='boggart',resume_id=7},{session_id=42}),' ')=='--tui --resume 7')
  assert(#Agents.argv({provider='custom'},nil)==0)

  -- ---- identity persists per key ------------------------------------------------
  local key='bmux.fleet.identity.v1:test:'..name
  local one=Fleet.new();assert(one:persist(key))
  local a1=one:register{provider='custom',name='a'};local a2=one:register{provider='custom',name='b'}
  local two=Fleet.new();assert(two:persist(key))
  assert(two.prefix==one.prefix,'a new registry on the same key keeps the prefix')
  local b1=two:register{provider='custom',name='c'}
  assert(b1.id~=a1.id and b1.id~=a2.id and b1.id:match(':(%d+)$')=='3','it mints past the old high-water mark: '..b1.id)
  local kept=two:register{provider='custom',name='a',identity={id=a1.id,generation=2}}
  assert(kept.id==a1.id and kept.generation==2,'a restored agent keeps its id at the next generation')
  local fresh=two:register{provider='custom',name='a',identity={id=a1.id,generation=3}}
  assert(fresh.id~=a1.id,'a live holder of the id makes a restore mint a new one')
  bog.store.kv_del(key)

  -- ---- a repository to open threads in ---------------------------------------------
  local G='git -C '..q(repo)..' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false '
  sh('git init -q -b main '..q(repo));local f=assert(io.open(repo..'/a.txt','w'));f:write('one\n');f:close()
  sh(G..'add -A');sh(G..'commit -q -m init')
  -- the loop's clock stood still through those blocking commands; a client
  -- deadline taken from it would already have passed
  uv.update_time()

  assert(control.start{socket=socket,session=name})
  local c=client();local page=request(c,'GET','/fleet');local host=page.host_id;local seq=0
  local function launch(fields,wanted)
    seq=seq+1;local b={host_id=host,client_id='threads',command_seq=seq}
    for k,v in pairs(fields)do b[k]=v end
    -- a shape refused at the door consumes no command sequence
    if wanted==400 then seq=seq-1 end
    return request(c,'POST','/fleet/launch',b,wanted)
  end
  local function row(id)
    for _,r in ipairs(request(c,'GET','/fleet').agents)do if r.id==id then return r end end
  end
  local function command(fields,wanted)
    seq=seq+1;local b={host_id=host,client_id='threads',command_seq=seq}
    for k,v in pairs(fields)do b[k]=v end
    return request(c,'POST','/fleet/commands',b,wanted)
  end
  launch({provider='custom',cmd='/bin/sh',worktree={base='HEAD',repo=repo},title='t1',cwd=dir},400)

  -- #5639: a worktree launch opens a thread and runs in it
  local first=launch{provider='custom',name='shell',cmd='/bin/sh',args={'-c','IFS= read -r line'},history=0,
    worktree={base='HEAD',repo=repo},title='t1'}
  local t1=assert(TS.get(first.thread_id),'the launch opened a thread')
  assert(t1.managed and t1.branch:match('^boggart/t1%-'),'branch boggart/t1-*: '..tostring(t1.branch))
  local r=row(first.agent_id)
  assert(r.thread_id==t1.id and r.branch==t1.branch and r.cwd==t1.cwd,'the row carries the thread, branch and cwd')
  assert(first.cwd==t1.cwd)
  -- #5641: the lease follows the agent
  await(function()return TS.lease_live(t1.id)end,'lease while running')
  command{agent_id=first.agent_id,generation=first.generation,action='stop'}
  await(function()local x=row(first.agent_id);return x and x.state=='stopped'end,'agent stopped')
  assert(not TS.lease_live(t1.id),'the lease is dropped when the agent stops')

  -- #5640: the agent's session is the thread's; a second launch on the thread is the same agent
  local fixture=uv.cwd()..'/tests/fixtures/agent_control_tui.lua'
  local tui=launch{provider='boggart',name='fixture',cmd=uv.exepath(),args={'--eval',fixture},cols=80,rows=24,history=64,
    worktree={base='HEAD',repo=repo},title='t2'}
  local t2id=tui.thread_id
  await(function()local x=row(tui.agent_id);return x and x.state=='idle'and x.session_id end,'fixture handshake')
  local sid=row(tui.agent_id).session_id
  await(function()return TS.get(t2id).session_id==sid end,'threads.session_id bound')
  local again=launch{provider='boggart',name='fixture',cmd=uv.exepath(),args={'--eval',fixture},thread_id=t2id}
  assert(again.reused and again.agent_id==tui.agent_id,'launch {thread_id} reaches the running agent')
  assert(row(tui.agent_id).cwd==TS.get(t2id).cwd)
  -- #5643 (before): thread:<id> reaches the agent
  local x=row(tui.agent_id)
  local sent=command{agent_id='thread:'..t2id,generation=x.generation,action='prompt',text='hello',input_revision=x.input_revision}
  assert(sent.accepted and sent.agent_id==tui.agent_id,'the thread alias names the agent')
  await(function()local y=row(tui.agent_id);return y.control_result and y.control_result.id==sent.command_id and y.control_result.accepted end)
  local old_generation=tui.generation

  -- #5642: a restart keeps the id at generation+1; the old generation is stale
  stop()
  assert(control.start{socket=socket,session=name})
  c=client();host=request(c,'GET','/fleet').host_id;seq=0
  local restored=row(tui.agent_id)
  assert(restored,'the agent is restored under its id')
  assert(restored.generation==old_generation+1,'at the next generation: '..tostring(restored.generation))
  assert(restored.thread_id==t2id,'and in its thread')
  local _,stale=command({agent_id=tui.agent_id,generation=old_generation,action='stop'},409)
  assert(json.encode(stale):find('stale agent runtime',1,true),'the old generation is stale: '..json.encode(stale))
  -- relaunching on the thread keeps the identity, one generation on
  local back=launch{provider='boggart',name='fixture',cmd=uv.exepath(),args={'--eval',fixture},cols=80,rows=24,history=64,thread_id=t2id}
  assert(back.agent_id==tui.agent_id and back.generation==restored.generation+1,'relaunch keeps the agent id')
  await(function()local y=row(back.agent_id);return y and y.state=='idle'and y.capabilities.prompt end,'relaunched handshake')
  -- #5643 (after): the same alias reaches it
  x=row(back.agent_id)
  sent=command{agent_id='thread:'..t2id,generation=x.generation,action='prompt',text='again',input_revision=x.input_revision}
  assert(sent.accepted and sent.agent_id==tui.agent_id,'the alias reaches the same agent after the restart')
  await(function()local y=row(back.agent_id);return y.control_result and y.control_result.id==sent.command_id and y.control_result.accepted end)
  command{agent_id=back.agent_id,generation=back.generation,action='stop'}
  await(function()local y=row(back.agent_id);return y and y.state=='stopped'end)
end,debug.traceback)
stop()
bog.store.kv_del('bmux.session.v1:'..name);bog.store.kv_del('bmux.owner.v1:'..name)
bog.store.kv_del('bmux.fleet.identity.v1:session:'..name)
for _,t in ipairs(TS.list{})do if t.repo and t.repo:find(SG.root,1,true)then pcall(TS.remove,t.id,{force=true,discard=true})end end
uv.fs_unlink(socket);uv.fs_rmdir(dir)
for _,problem in ipairs(SG.finish())do ok=false;why=(why and why..'\n' or '')..'left behind: '..problem end
assert(ok,why)
print('Fleet threads: worktree launch, lease, session binding, persisted identity, restart at generation+1, thread alias')
return 0
