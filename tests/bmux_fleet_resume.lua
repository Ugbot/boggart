-- bmux_fleet_resume: server agents come back after a daemon restart with
-- their ids and can be resumed (BMUX-335).
--   * a structured claude agent's provider session, mode and cwd are saved in
--     the session checkpoint; one that was live comes back on its own after a
--     restart, under the same id one generation on, its provider CLI started
--     with --resume <its session>, and a prompt reaches it
--   * one the person stopped before the restart is resumable at once, comes
--     back stopped (not started), and `resume` starts it under its id
--   * a jailed Boggart agent keeps its sandbox: live, it comes back in the
--     same jail; stopped, resume starts it in it (BSWARM-36)
--   * an agent with no resume recipe (a literal command) refuses resume, a
--     running agent refuses it, and a client accepts the snapshot
--   * the checkpoint never carries a structured recipe on a terminal agent
-- Stand-in CLIs (tests/fixtures/foreign) log what they receive.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
local C=require 'bmux.checkpoint'
local log=assert(os.getenv('FOREIGN_STUB_LOG'),'FOREIGN_STUB_LOG must be set')
local stubs=assert(uv.fs_realpath('tests/fixtures/foreign'))
-- resume runs the provider's own CLI, never a saved command: point it at the stub
uv.os_setenv('BOGGART_CLAUDE_BIN',stubs..'/claude')
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-resume-XXXXXX'));local socket=dir..'/sock'
local work=assert(uv.fs_realpath(dir))..'/work';assert(uv.fs_mkdir(work,448))
local name='resume-test-'..serve.token(8)
local f=io.open(log,'w');if f then f:close()end
local clients={}
local function await(check,label)
  local end_at=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return true end;uv.sleep(5)until uv.hrtime()>end_at
  error((label or 'deadline'))
end
local function request(c,method,path,body,wanted)
  local done,why,value,status=false
  c:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end,path)
  assert(status==(wanted or 200),path..': HTTP '..tostring(status)..' wanted '..tostring(wanted or 200)..': '
    ..tostring(why and why.message)..' '..json.encode(why and why.response or {}))
  return value,why
end
local function lines()
  local out={};local fh=io.open(log,'r');if not fh then return out end
  for l in fh:lines()do local ok,v=pcall(json.decode,l);if ok then out[#out+1]=v end end
  fh:close();return out
end
local function find(id)
  for _,r in ipairs(control.fleet:snapshot().agents)do if r.id==id then return r end end
end
local ok,why=xpcall(function()
  -- the checkpoint shape: a structured recipe belongs to a structured agent
  local layout={v=1,host_id='h',revision=1,workspaces=json.array,selected_workspace_id=json.null}
  local base={id='external:x:1',generation=1,provider='claude',name='c',launch='saved'}
  local function doc(extra)local a={};for k,v in pairs(base)do a[k]=v end;for k,v in pairs(extra)do a[k]=v end
    return {v=1,layout=layout,terminals={},agents={a}}end
  do
    assert(C.validate(doc{}),'the base document validates: '..json.encode(select(2,C.validate(doc{}))or {}))
    assert(C.validate(doc{structured=true,mode='edit',provider_session='sess-1',cwd='/tmp'}),'a structured recipe validates')
    assert(not C.validate(doc{provider_session='sess-1'}),'a provider session needs a structured agent')
    assert(not C.validate(doc{structured=true,provider_session='--evil'}),'a session id that reads as an option is refused')
    assert(not C.validate(doc{structured=true,provider='custom'}),'structured agents are claude or codex')
    assert(C.validate(doc{structured=true,launch='structured',cwd='/tmp'}),'a live structured agent restarts at startup')
    assert(not C.validate(doc{structured=true,launch='structured'}),'a startup restart needs its directory')
    assert(not C.validate(doc{launch='structured',cwd='/tmp'}),'only a structured agent restarts as one')
  end

  assert(control.start{socket=socket,session=name})
  local c=Native.new{socket=socket};clients[#clients+1]=c
  local host=request(c,'GET','/fleet').host_id
  local seq=0
  local function launch(b,wanted)
    seq=seq+1;b.host_id=host;b.client_id='rs';b.command_seq=seq
    return request(c,'POST','/fleet/launch',b,wanted)
  end
  local function command(rec,action,extra,wanted)
    seq=seq+1
    local b={host_id=host,client_id='rs',command_seq=seq,agent_id=rec.id,generation=rec.generation,action=action}
    for k,v in pairs(extra or {})do b[k]=v end
    return request(c,'POST','/fleet/commands',b,wanted)
  end
  local function ready(id,label)
    await(function()return find(id)and find(id).input_revision end,label)
    local row=find(id)
    command(row,'prompt',{text='before restart',input_revision=row.input_revision})
    await(function()local r=find(id);return r and r.provider_session and r.state=='idle'end,label..': the session is reported')
    return find(id)
  end
  local L=launch{provider='claude',structured=true,cwd=work,mode='edit'}
  local row=ready(L.agent_id,'claude row ready')
  local session=row.provider_session
  local _,refused=command(row,'resume',nil,409)
  assert(refused.response.error=='agent is running','a running agent is not resumed: '..json.encode(refused.response))
  -- a second one the person stops: resumable at once, no restart needed
  local P=launch{provider='claude',structured=true,cwd=work,mode='read-only',name='Parked'}
  local parked_session=ready(P.agent_id,'parked row ready').provider_session
  command(find(P.agent_id),'stop')
  await(function()local r=find(P.agent_id);return r and r.state=='stopped'and r.capabilities.resume end,'a stopped structured agent offers resume')
  local marker=dir..'/marker'
  local T=launch{provider='custom',name='Literal',cmd='/bin/sh',args={'-c','printf x >> '..marker..'; IFS= read -r line'}}
  await(function()local m=io.open(marker);if m then m:close();return true end end,'the literal command ran')
  -- a Boggart agent the person stopped before the restart: saved with its
  -- session, resumed on request (not on startup, since it had ended)
  local B=launch{provider='boggart',name='Stopped Boggart',cwd=work,cols=80,rows=24,history=64}
  await(function()local r=find(B.agent_id);return r and r.session_id and r.capabilities.prompt end,'boggart agent ready')
  local boggart_session=find(B.agent_id).session_id
  command(find(B.agent_id),'stop')
  await(function()local r=find(B.agent_id);return r and r.state~='alive'and r.state~='idle'and r.state~='running'end,'boggart stopped')
  -- two in the jail: one live at the restart, one stopped before it
  -- (ports: Landlock takes a loopback only with them)
  local jail={mode='workspace-write',network='loopback',ports={8099}}
  local JL,JS,jail_session
  if sys.caps().jail then
    JL=launch{provider='boggart',name='Jailed live',cwd=work,cols=80,rows=24,history=64,sandbox=jail}
    JS=launch{provider='boggart',name='Jailed stopped',cwd=work,cols=80,rows=24,history=64,sandbox=jail}
    for _,j in ipairs{JL,JS}do
      await(function()local r=find(j.agent_id);return r and r.session_id and r.capabilities.prompt end,'jailed boggart agent ready')
    end
    jail_session=find(JL.agent_id).session_id
    command(find(JS.agent_id),'stop')
    await(function()local r=find(JS.agent_id);return r and r.state~='alive'and r.state~='idle'and r.state~='running'end,'jailed boggart stopped')
  end
  local old_generation=row.generation
  c:close();clients={}
  control.stop()

  -- the restart
  assert(control.start{socket=socket,session=name})
  assert(control.journal.restored,'the saved session is restored')
  c=Native.new{socket=socket};clients[#clients+1]=c
  host=request(c,'GET','/fleet').host_id
  seq=0
  local function resumed_with(sess)
    for _,l in ipairs(lines())do
      if l.tool=='claude'and l.argv then
        for i,a in ipairs(l.argv)do if a=='--resume'and l.argv[i+1]==sess then return l end end
      end
    end
  end
  -- the live one came back on its own, under its id, on its session
  await(function()local r=find(L.agent_id);return r and r.state=='idle'and r.capabilities.prompt end,'the live agent restarts on its own')
  local back=find(L.agent_id)
  assert(back.generation==old_generation+1 and back.provider_session==session,'same id, one generation on: '..json.encode(back))
  assert(back.cwd==work,'its directory is kept')
  local resumed;await(function()resumed=resumed_with(session);return resumed end,'claude was started with --resume '..session)
  assert(resumed.cwd==work,'in its directory: '..tostring(resumed.cwd))
  local mode;for i,a in ipairs(resumed.argv)do if a=='--permission-mode'then mode=resumed.argv[i+1]end end
  assert(mode=='acceptEdits','the saved edit mode is kept: '..tostring(mode))
  -- its spend carries on (BMUX-338): 0.0125 before the restart, then the
  -- new process's own total on top
  assert(back.cost_usd and math.abs(back.cost_usd-0.0125)<1e-9,'the saved spend comes back: '..tostring(back.cost_usd))
  command(back,'prompt',{text='after restart',input_revision=back.input_revision})
  await(function()for _,l in ipairs(lines())do if l.prompt=='after restart'then return true end end end,'the prompt reaches the restarted agent')
  await(function()local r=find(L.agent_id);return r and r.cost_usd and math.abs(r.cost_usd-0.025)<1e-9 end,'spend adds the new process total')
  local function jailed(id)
    local r=find(id);return r and r.sandbox and r.sandbox.mode=='workspace-write'and r.sandbox.network=='loopback'
  end
  if JL then
    await(function()local r=find(JL.agent_id);return r and r.capabilities.prompt and r.session_id==jail_session end,'the live jailed agent restarts on its own')
    assert(jailed(JL.agent_id),'in the same jail: '..json.encode(find(JL.agent_id)))
    command(find(JL.agent_id),'stop')
    local s=find(JS.agent_id)
    assert(s and s.state=='stopped'and s.capabilities.resume,'the stopped jailed agent is resumable: '..json.encode(s or {}))
    command(s,'resume')
    await(function()local r=find(JS.agent_id);return r and r.capabilities.prompt end,'the stopped jailed agent resumes')
    assert(jailed(JS.agent_id),'resume keeps the jail: '..json.encode(find(JS.agent_id)))
    command(find(JS.agent_id),'stop')
  end
  -- the parked one waits for an explicit resume
  local saved=find(P.agent_id)
  assert(saved and saved.state=='stopped'and saved.capabilities.resume==true and saved.provider_session==parked_session,
    'the stopped agent is back stopped and resumable: '..json.encode(saved or {}))
  assert(not resumed_with(parked_session),'a stopped agent is not started at startup')
  local literal=find(T.agent_id)
  assert(literal and literal.state=='stopped'and not literal.capabilities.resume,'a literal command is not resumable')
  assert(require('bmux.fleetsnapshot').validate(control.fleet:snapshot()),'a client accepts the snapshot')
  local _,e=command(literal,'resume',nil,409)
  assert(e.response.error=='saved agent has no resume recipe',json.encode(e.response))
  local m=assert(io.open(marker));assert(m:read('a')=='x','the literal command never ran again');m:close()
  -- a stale generation is refused like any other action
  command({id=saved.id,generation=saved.generation-1},'resume',nil,409)

  local R=command(saved,'resume')
  assert(R.resumed==true and R.agent_id==P.agent_id and R.generation==saved.generation+1,'resumed under its id: '..json.encode(R))
  await(function()local r=find(P.agent_id);return r and r.state=='idle'and r.capabilities.prompt end,'the resumed agent is live')
  local presumed;await(function()presumed=resumed_with(parked_session);return presumed end,'claude was started with --resume '..parked_session)
  local pmode;for i,a in ipairs(presumed.argv)do if a=='--permission-mode'then pmode=presumed.argv[i+1]end end
  assert(pmode=='plan','the saved read-only mode is kept: '..tostring(pmode))
  local live=find(P.agent_id)
  command(live,'prompt',{text='after resume',input_revision=live.input_revision})
  await(function()for _,l in ipairs(lines())do if l.prompt=='after resume'then return true end end end,'the prompt reaches the resumed agent')
  command(find(P.agent_id),'stop')
  command(find(L.agent_id),'resume',nil,409)
  command(find(L.agent_id),'stop')
  local sb=find(B.agent_id)
  assert(sb and sb.capabilities.resume and sb.session_id==boggart_session,'the stopped Boggart agent is resumable: '..json.encode(sb or {}))
  local RB=command(sb,'resume')
  assert(RB.agent_id==B.agent_id and RB.terminal_id,'the Boggart agent resumes in a terminal under its id')
  await(function()local r=find(B.agent_id);return r and r.capabilities.prompt and r.session_id==boggart_session end,'the Boggart agent is back on its session')
  command(find(B.agent_id),'stop')
  await(function()local r=find(L.agent_id);return r and r.state=='stopped'end,'stop ends it')
end,debug.traceback)
for _,cl in ipairs(clients)do pcall(cl.close,cl)end
pcall(control.stop);uv.run('nowait')
pcall(bog.store.kv_set,'bmux.session.v1:'..name,nil)
local deadline=uv.hrtime()+5e9
repeat uv.run('nowait');uv.sleep(20)
  local alive=false
  for _,l in ipairs(lines())do if l.pid and l.argv and os.execute('kill -0 '..math.tointeger(l.pid)..' 2>/dev/null')==true then alive=true end end
until not alive or uv.hrtime()>deadline
for _,l in ipairs(lines())do
  if l.pid and l.argv and os.execute('kill -0 '..math.tointeger(l.pid)..' 2>/dev/null')==true then
    io.stderr:write('stub ',math.tointeger(l.pid),' outlived the test\n');os.execute('kill -9 -'..math.tointeger(l.pid)..' 2>/dev/null');ok=false
  end
end
if not ok then io.stderr:write(tostring(why),'\n');os.exit(1)end
print('bmux_fleet_resume ok')
