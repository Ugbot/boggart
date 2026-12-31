-- tests/bmux_fleet_sandbox.lua -- a Boggart agent launched from Fleet with a
-- sandbox (lua/bmux/agents.lua, docs/sandbox.md "Spawned and Fleet agents"):
--
--   * its bash tool runs, in its folder;
--   * a command writes neither beside that folder nor in Boggart's data folder;
--   * read-only: a command writes nothing;
--   * the Fleet row carries the sandbox;
--   * macOS: what cannot be held there is 400, and nothing starts.
-- The agent is a real `boggart` in its terminal, with a script for a model.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local Native=require 'terminal.client';local control=require 'control'
if not sys.caps().jail then io.write('bmux_fleet_sandbox: skipped (no sandbox in this build)\n');os.exit(77)end
local base,nowhere=dofile('tests/jail_fixture.lua')('fleet')
if nowhere then io.write('bmux_fleet_sandbox: skipped (',nowhere,')\n');os.exit(77)end
local dir=dofile('tests/scratch_guard.lua').dir('fleet-sandbox');local socket=dir..'/sock'
local work,data=base..'/work',base..'/data'
assert(sys.mkdir_p(work)and sys.mkdir_p(data))
uv.os_setenv('BOGGART_HOME',data)
uv.os_setenv('GIT_CEILING_DIRECTORIES',base)     -- the checkout around the build tree is not its workspace
-- the model: one command that tries it all, then an answer
local ALL='echo in > in.txt; echo out > ../beside.txt; echo out > "$BOGGART_HOME/planted"; echo it ran'
local function model()
  local script,log=base..'/script.json',base..'/requests.jsonl'
  local f=assert(io.open(script,'w'))
  f:write(json.encode{{tool_use={id='toolu_1',name='bash',input={command=ALL}}},{text='tried'}});f:close()
  os.remove(log)
  local p=io.popen(("python3 '%s/tests/fixtures/http/messages_server.py' '%s' 60 '%s'"):format(uv.cwd(),log,script))
  local port=assert(tonumber(p:read('l')),'the model server started')
  uv.os_setenv('ANTHROPIC_BASE_URL','http://127.0.0.1:'..port);uv.os_setenv('ANTHROPIC_API_KEY','test-key')
  return function()          -- -> what the bash tool said, once the model was told
    if sys.stat(log)~='file'then return end
    for line in io.lines(log)do
      local okj,t=pcall(json.decode,line)
      for _,m in ipairs(okj and type(t)=='table'and t.messages or {})do
        for _,c in ipairs(type(m.content)=='table'and m.content or {})do
          if c.type=='tool_result'then return type(c.content)=='string'and c.content or json.encode(c.content)end
        end
      end
    end
  end,function()os.execute('curl -s -m 5 http://127.0.0.1:'..port..'/quit >/dev/null 2>&1');p:close()end,port
end
local client
local function await(check,label)
  local end_at=uv.hrtime()+30e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>end_at
  error(label or 'deadline')
end
local function request(method,path,body,wanted)
  local done,why,value,status=false
  client:request(method,path,body,function(e,v,s)done=true;why=e;value=v;status=s end)
  await(function()return done end,path)
  assert(status==(wanted or 200),path..': HTTP '..tostring(status)..': '..json.encode(why and why.response or {}))
  return value,why and why.response
end
local ok,why=xpcall(function()
  assert(control.start{socket=socket,session='fleet-sandbox-'..serve.token(8)})
  client=Native.new{socket=socket}
  local host=request('GET','/fleet').host_id
  local seq=0
  local function post(path,fields,wanted)
    seq=seq+1;fields.host_id,fields.client_id,fields.command_seq=host,'sandbox',seq
    return request('POST',path,fields,wanted)
  end
  local function launch(sandbox,wanted)
    return post('/fleet/launch',{provider='boggart',name='held',model='claude-test-local',cwd=work,cols=80,rows=24,history=64,sandbox=sandbox},wanted)
  end
  local function row(id)for _,r in ipairs(request('GET','/fleet').agents)do if r.id==id then return r end end end
  local function screen(a)
    local view;client:attach(a.terminal_id,a.terminal_generation,{tail=32},function(_,t)view=t end)
    await(function()return view end,'attach')
    local out={}
    for _,line in ipairs(view:view().screen)do for _,cell in ipairs(line.cells)do if cell.width>0 then out[#out+1]=cell.text end end;out[#out+1]='\n'end
    return table.concat(out)
  end
  local function run(sandbox)
    local said,quit,port=model()
    -- on Linux the agent itself is in the sandbox too, and has to reach its model
    if sandbox.network=='loopback'then sandbox.ports={port}end
    local a=launch(sandbox)
    await(function()local r=row(a.agent_id);return r and r.capabilities.prompt end,'the agent is ready')
    local r=row(a.agent_id)
    assert(r.sandbox and r.sandbox.mode==sandbox.mode and r.sandbox.network==sandbox.network,'the row says its sandbox: '..json.encode(r))
    post('/fleet/commands',{agent_id=r.id,generation=r.generation,action='prompt',text='try it',input_revision=r.input_revision})
    pcall(await,function()r=row(a.agent_id);return said()or r.request end)
    if r.request then
      post('/fleet/commands',{agent_id=r.id,generation=r.generation,action='approve',request_id=r.request.id,decision='approve'})
    end
    local told=pcall(await,function()return said()end)
    if not told then error('the agent did not run the command ('..sandbox.mode..'); its screen:\n'..screen(a))end
    local out=said()
    post('/fleet/commands',{agent_id=r.id,generation=r.generation,action='stop'})
    await(function()local x=row(r.id);return not x or x.state=='stopped'end,'the agent stopped')
    quit()
    assert(out:find('it ran',1,true),'its bash runs ('..sandbox.mode..'): '..out)
    assert(sys.stat(base..'/beside.txt')==nil,'and writes nothing beside its folder: '..out)
    assert(sys.stat(data..'/planted')==nil,"nor in Boggart's data folder: "..out)
    return out
  end
  local out=run{mode='workspace-write',network='loopback'}
  assert(sys.stat(work..'/in.txt')=='file','a command writes in its folder: '..out)
  os.remove(work..'/in.txt')
  if sys.caps().jail=='seatbelt'then
    out=run{mode='read-only',network='deny'}
    assert(sys.stat(work..'/in.txt')==nil,'read-only: a command writes nothing: '..out)
    for _,sandbox in ipairs{{mode='workspace-write',write_roots={work}},{mode='workspace-write',tmp=false}}do
      local _,said=launch(sandbox,400)
      assert(json.encode(said):find('on macOS a Boggart agent takes no write_roots',1,true),'it says why: '..json.encode(said))
    end
  end
end,debug.traceback)
if client then client:close()end
control.stop();uv.run('nowait')
sys.rmtree(base);sys.rmtree(dir)
if not ok then error(why,0)end
io.write('bmux_fleet_sandbox: ok\n')
