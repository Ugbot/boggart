-- bmux_fleet_foreign_structured: Fleet drives foreign Claude Code and Codex
-- rows through a structured adapter (BMUX-182, lua/bmux/structured.lua).
-- Stand-in CLIs (tests/fixtures/foreign) log what they receive to
-- $FOREIGN_STUB_LOG; HOME is the test's own, so the user's ~/.claude and
-- ~/.codex are never touched.
--   * a structured claude row: prompt true, approve false, the provider
--     session and cwd reported; a prompt reaches the stub's stdin
--   * a structured codex row: one `exec` for the first prompt, one
--     `exec resume <session>` per later prompt
--   * approve -> 409 'unsupported by provider'; interrupt reaches the stub's
--     process group as SIGINT
--   * the snapshot a client validates accepts structured rows
--   * no argv carries a permission-bypass flag
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
local log=assert(os.getenv('FOREIGN_STUB_LOG'),'FOREIGN_STUB_LOG must be set')
local stubs=assert(uv.fs_realpath('tests/fixtures/foreign'))
local dir=assert(uv.fs_mkdtemp('/tmp/t15-s8-fleetfs-XXXXXX'));local socket=dir..'/sock'
local work=dir..'/work';assert(uv.fs_mkdir(work,448))
local f=io.open(log,'w');if f then f:close()end
local clients={}
local function await(check,label)
  local end_at=uv.hrtime()+15e9
  repeat uv.run('nowait');if check()then return true end;uv.sleep(5)until uv.hrtime()>end_at
  error((label or 'deadline'))
end
local function client()local c=Native.new{socket=socket};clients[#clients+1]=c;return c end
local function request(c,method,path,body,wanted)
  local done,why,value,status=false
  c:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end,path)
  assert(status==(wanted or 200),path..': HTTP '..tostring(status)..' wanted '..tostring(wanted or 200)..': '..tostring(why and why.message))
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
local seq=0
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  local c=client();local page=request(c,'GET','/fleet');local host=page.host_id
  local function launch(provider,extra,wanted)
    seq=seq+1
    local b={host_id=host,client_id='fs',command_seq=seq,provider=provider,structured=true,cwd=work,cmd=stubs..'/'..provider}
    for k,v in pairs(extra or {})do b[k]=v end
    -- a refused shape never reaches the sequence gate, so it uses no number
    if wanted==400 then seq=seq-1 end
    return request(c,'POST','/fleet/launch',b,wanted)
  end
  local function command(rec,action,extra,wanted)
    seq=seq+1
    local b={host_id=host,client_id='fs',command_seq=seq,agent_id=rec.id,generation=rec.generation,action=action}
    for k,v in pairs(extra or {})do b[k]=v end
    return request(c,'POST','/fleet/commands',b,wanted)
  end

  -- shapes
  launch('claude',{args={'x'}},400)
  launch('custom',{},400)
  launch('claude',{mode='yolo'},400)

  -- claude
  local L=launch('claude')
  assert(L.structured==true and L.agent_id,'a structured launch answers its agent id')
  local row=find(L.agent_id)
  assert(row and row.structured==true,'the row is marked structured')
  assert(row.capabilities.prompt==true and row.capabilities.approve==false,'claude row: prompt true, approve false')
  assert(row.cwd==work,'the row reports its cwd')
  assert(require('bmux.fleetsnapshot').validate(control.fleet:snapshot()),'a client accepts the snapshot')
  local sent=command(row,'prompt',{text='hello structured',input_revision=row.input_revision})
  assert(sent.accepted==true,'the prompt is accepted')
  await(function()for _,l in ipairs(lines())do if l.prompt=='hello structured'then return true end end end,'the prompt reaches the stub')
  await(function()local r=find(L.agent_id);return r and r.provider_session and r.state=='idle'end,'the turn ends and the session is reported')
  row=find(L.agent_id)
  assert(row.provider_session:match('^sess%-%d+$'),'claude session id reported: '..tostring(row.provider_session))
  local _,e=command(row,'approve',{request_id='r1',decision='approve'},409)
  assert(e and e.response and e.response.error=='unsupported by provider','approve -> 409 unsupported by provider: '..json.encode(e and e.response or {}))
  command(row,'prompt',{text='SLOW one',input_revision=row.input_revision})
  await(function()local r=find(L.agent_id);return r and r.capabilities.interrupt end,'interrupt offered while running')
  await(function()for _,l in ipairs(lines())do if l.prompt=='SLOW one'then return true end end end,'the slow prompt arrived')
  command(find(L.agent_id),'interrupt')
  await(function()for _,l in ipairs(lines())do if l.signal=='SIGINT'and l.tool=='claude'then return true end end end,'interrupt marks the stub')
  command(find(L.agent_id),'stop')
  await(function()local r=find(L.agent_id);return r and r.state=='stopped'end,'stop ends the row')

  -- codex
  local X=launch('codex',{mode='edit'})
  local xr=find(X.agent_id)
  assert(xr.capabilities.prompt==true and xr.capabilities.approve==false,'codex row: prompt true, approve false')
  command(xr,'prompt',{text='first codex',input_revision=xr.input_revision})
  await(function()local r=find(X.agent_id);return r and r.state=='idle'and r.provider_session and r.capabilities.prompt end,'codex turn one ends')
  xr=find(X.agent_id)
  command(xr,'prompt',{text='second codex',input_revision=xr.input_revision})
  await(function()local r=find(X.agent_id);return r and r.state=='idle'and r.input_revision==2 and r.capabilities.prompt end,'codex turn two ends')
  local execs,resumes={},{}
  for _,l in ipairs(lines())do
    if l.tool=='codex'and l.argv then
      if l.argv[2]=='resume'then resumes[#resumes+1]=l else execs[#execs+1]=l end
    end
  end
  assert(#execs==1 and #resumes==1,'codex: one exec, then one resume per prompt ('..#execs..', '..#resumes..')')
  local a=table.concat(execs[1].argv,' ')
  assert(a:find('exec --json -C '..work,1,true)and a:find('-s workspace-write',1,true),'codex exec argv: '..a)
  local r1=table.concat(resumes[1].argv,' ')
  assert(r1:find('-- '..xr.provider_session..' second codex',1,true),'the resume names the session: '..r1)
  local _,e2=command(find(X.agent_id),'approve',{request_id='r1',decision='approve'},409)
  assert(e2 and e2.response and e2.response.error=='unsupported by provider','codex approve -> 409')

  for _,l in ipairs(lines())do for _,arg in ipairs(l.argv or {})do
    assert(not arg:find('dangerously',1,true)and not arg:find('bypassPermissions',1,true)and not arg:find('danger-full-access',1,true),
      'no bypass flag: '..arg)
  end end
  local first=lines()[1]
  assert(first.home==os.getenv('HOME'),'the stub saw the test HOME')
end,debug.traceback)
for _,cl in ipairs(clients)do pcall(cl.close,cl)end
pcall(control.stop);uv.run('nowait')
-- nothing of ours is left running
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
print('bmux_fleet_foreign_structured ok')
