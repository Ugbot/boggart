if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local Fleet=require 'bmux.fleetclient';local Source=require 'bmux.fleetsource';local control=require 'control'
local json=require 'json'
local dir=assert(uv.fs_mkdtemp('/tmp/bmux-fleet-source-XXXXXX'));local socket=dir..'/sock'
local client,source;local registry=require('fleet').default
local function await(check)
  local until_at=uv.hrtime()+30e9 -- bounds a hang
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>until_at
  error('Fleet source deadline')
end
local function good(fn)
  local done,why,value=false;fn(function(e,v)done=true;why=e;value=v end)
  await(function()return done end);assert(not why,why and why.message);return value
end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  local focused
  client=Fleet.new{socket=socket,on_change=function()if source then source:update()end end}
  source=Source.new(registry,client,function(id,generation)focused={id,generation};return true end)
  good(function(cb)client:start(cb)end)
  local local_agent=registry:register{provider='local',name='Keep local'};local stopped=0
  registry:bind(local_agent.id,1,{stop=function()stopped=stopped+1;return true end})
  local launched=good(function(cb)client:launch({provider='custom',name='Remote 👩‍💻',cmd='/bin/sh',args={'-c','printf READY; IFS= read -r line'},history=0},cb)end)
  await(function()return source:find(launched.agent_id)and source:find(launched.agent_id).capabilities.stop end)
  local row=source:find(launched.agent_id);local owner=registry.owners[launched.agent_id];local pid=row.pid
  assert(row.id~=launched.agent_id and registry:get(row.id)==row and row.fleet_remote and not registry.agents[row.id])
  assert(registry:control(local_agent.id,1,'stop')and stopped==1,'local ownership remains intact')
  assert(registry:control(row.id,1,'focus')and focused[1]==launched.agent_id and focused[2]==1)
  good(function(cb)client:refresh(cb)end)
  assert(source:find(launched.agent_id)==row and registry.owners[launched.agent_id]==owner,'updates retain presentation identity and original execution owner')
  local wire=assert(control.fleet:snapshot())
  -- the serve session's own roster row (BMUX-161) is not a registry record
  local function own(rows)local n=0;for _,r in ipairs(rows)do if r.source==nil or r.source=='fleet'then n=n+1 end end;return n end
  assert(own(wire.agents)==#registry.order,'client-only view rows cannot be reflected back through the server')
  for _,r in ipairs(wire.agents)do assert(not tostring(r.id):match('^remote:'))end
  for _=1,20 do uv.run('nowait')end
  assert(own(source.rows)==#registry.order,'joining the same host does not create recursive aliases')
  assert(registry:control(row.id,1,'stop'))
  await(function()return source:find(launched.agent_id).state=='stopped'end)
  assert(not row.capabilities.stop and control.terminals:get(launched.terminal_id).closed)
  assert(registry.agents[launched.agent_id].pid==pid)
  -- git (BMUX-44): an agent in a repository carries its branch and diff size
  -- through the server, the client and the source; one outside has none
  local repo,plain=dir..'/repo',dir..'/plain'
  assert(uv.fs_mkdir(repo,448)and uv.fs_mkdir(plain,448))
  local function sh(args)
    local out,code=git.run(repo,args);assert(code==0,table.concat(args,' ')..': '..tostring(out))
  end
  local function write(path,text)local f=assert(io.open(path,'wb'));f:write(text);f:close()end
  sh{'init','-q'};write(repo..'/a.txt','one\n');sh{'add','a.txt'}
  sh{'-c','user.name=t','-c','user.email=t@example.invalid','-c','commit.gpgsign=false','commit','-q','-m','init'}
  sh{'checkout','-q','-b','t/x'};write(repo..'/a.txt','one\ntwo\n');write(repo..'/new.txt','new\n')
  local function agent(name,cwd)
    return good(function(cb)client:launch({provider='custom',name=name,cmd='/bin/sh',args={'-c','IFS= read -r line'},cwd=cwd,history=0},cb)end).agent_id
  end
  local inside,outside=agent('In a repo',repo),agent('Outside',plain)
  local function git_of(id)local r=source:find(id);return r and r.git end
  await(function()return git_of(inside)~=nil end)
  local g=git_of(inside)
  assert(g.branch=='t/x'and g.dirty==true and g.files==2 and g.added==1 and g.removed==0 and g.ahead==0,json.encode(g))
  write(repo..'/more.txt','more\n')
  await(function()local now=git_of(inside);return now and now.files==3 end)
  assert(source:find(outside)and git_of(outside)==nil,'no git outside a repository')
  for _,id in ipairs{inside,outside}do assert(registry:control(source:find(id).id,1,'stop'))
    await(function()return source:find(id).state=='stopped'and not client.pending and not client.busy end)end
  assert(git_of(inside)==nil,'an ended agent is no longer watched')
  local replacement=json.decode(json.encode(client:view()));replacement.revision=replacement.revision+1
  for _,r in ipairs(replacement.agents)do if r.id==launched.agent_id then
    r.generation=2;r.state='alive';r.capabilities={stop=true};r.terminal_id='term-new-runtime'
  end end
  assert(client:_accept(replacement));source:update()
  local current=source:find(launched.agent_id);local sequence=client.sequence
  assert(current~=row and current.id==row.id and current.generation==2)
  assert(not registry:control(row.id,row.generation,'stop')and client.sequence==sequence,'a stale action cannot transfer to a replaced runtime')
  assert(registry.owners[launched.agent_id]==owner,'a new view generation never replaces the actual execution owner')
  -- a saved agent's resume (BMUX-335) is offered and routed to the server
  replacement=json.decode(json.encode(client:view()));replacement.revision=replacement.revision+1
  for _,r in ipairs(replacement.agents)do if r.id==launched.agent_id then
    r.generation=3;r.state='stopped';r.capabilities={resume=true};r.terminal_id=nil;r.terminal_generation=nil
  end end
  assert(client:_accept(replacement));source:update()
  local saved=source:find(launched.agent_id)
  assert(saved.capabilities.resume==true and not saved.capabilities.stop,'a saved row offers resume')
  assert(registry:control(saved.id,3,'resume'),'resume goes to the server')
  assert(client.pending and client.pending.body.action=='resume'and client.pending.body.agent_id==launched.agent_id,'one resume command sent')
  await(function()return not client.pending end)
  source:close();assert(not registry:get(row.id)and registry:get(local_agent.id)==local_agent)
  client:close()
end,debug.traceback)
if source then source:close()end;if client then client:close()end
control.stop();uv.run('nowait');assert(ok,why);sys.rmtree(dir)
print('Fleet source: source-owned actions, stable aliases, shared execution owner, local roster preservation, self-host reflection guard and detach pass')
return 0
