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
  -- an approval carries its hunk (BMUX-157): at most 4 KiB of it in the
  -- snapshot, all of it from GET /fleet/agents/<id>/request
  do
    local writer=registry:register{provider='claude',name='Writer'}
    registry:bind(writer.id,1,{approve=function()return true end})
    local hunk={};for i=1,150 do hunk[i]={'+',('hello from mock agent %03d'):format(i)}end
    hunk[2][2]='esc \27[2J'
    registry:update(writer.id,1,{state='waiting_for_approval',capabilities={approve=true},
      request={id='ask-1',name='Write',summary='B.txt',diff={path='B.txt',hunk=hunk,added=150,removed=0}}})
    good(function(cb)client:refresh(cb)end)
    local seen;for _,r in ipairs(control.fleet:snapshot().agents)do if r.id==writer.id then seen=r.request end end
    assert(seen.diff and seen.diff.truncated and seen.diff.added==150 and #json.encode(seen.diff)<=4096,json.encode(seen))
    assert(seen.diff.hunk[1][2]=='hello from mock agent 001'and seen.diff.hunk[2][2]=='esc ?[2J')
    source:update()
    assert(source:find(writer.id).request.diff.hunk[1][2]=='hello from mock agent 001','the client row has the preview')
    local full=good(function(cb)client:request_detail(writer.id,1,cb)end)
    assert(full.id=='ask-1'and #full.diff.hunk==150 and full.diff.truncated==false and full.diff.hunk[150][2]=='hello from mock agent 150')
    local function refused(id,generation)
      local done,problem=false;client:request_detail(id,generation,function(e)done=true;problem=e end)
      await(function()return done end);return problem and problem.message
    end
    assert(refused(writer.id,2)=='Agent runtime expired'and refused('no such/agent',1))
    registry:update(writer.id,1,{state='idle',request=false})
    assert(refused(writer.id,1),'an answered ask has no request to read')
    -- on a narrow screen the terminal UI folds a long line and counts what does
    -- not fit; nothing that would be approved is dropped without a word
    do
      local tail='&& publish-it'
      local row={id='w',remote_id='w',generation=1,short_id='w',name='Writer',provider='claude',state='waiting_for_approval',capabilities={},
        request={id='ask-3',name='bash',summary='s',input_preview=('make '):rep(40)..tail}}
      local ui=require('bmux.tuifleet').new{}
      ui.mode='fleet';ui.source={rows={row}}
      ui.client={status='live',find=function()end,request_detail=function(_,_,_,cb)cb(nil,row.request)end}
      local function screen(w,h)
        local out={};ui:draw({clear=function()end,puts=function(_,_,text)assert(sys.cell_width(text)<=w,text);out[#out+1]=text end},w,h)
        return table.concat(out,'\n')
      end
      local small=screen(40,12);assert(small:find('more lines: v shows them',1,true),small)
      assert(not small:find('publish',1,true))
      ui:view_request(row)
      local whole=screen(40,30):gsub('\n','');assert(whole:find(tail,1,true),whole)
      whole=screen(24,30):gsub('\n','');assert(whole:find(tail,1,true),'folded again at a new width: '..whole)
      ui.source=nil;ui.client=nil;ui:close()
    end
    -- many waiting agents cannot push the snapshot past its byte limit
    local Agents=require 'bmux.agents';local budget=Agents.PREVIEW_BUDGET;Agents.PREVIEW_BUDGET=100
    registry:update(writer.id,1,{state='waiting_for_approval',request={id='ask-2',name='Write',summary='B.txt',diff={path='B.txt',hunk=hunk}}})
    for _,r in ipairs(control.fleet:snapshot().agents)do if r.id==writer.id then
      assert(r.request.summary=='B.txt'and r.request.diff==nil,'past the budget the summary stays') end end
    Agents.PREVIEW_BUDGET=budget;registry:retire(writer.id,1);registry:remove(writer.id,1)
    good(function(cb)client:refresh(cb)end)
  end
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
