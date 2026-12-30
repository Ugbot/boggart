-- approvals_inbox: one approval inbox over every source (BMUX-163). A serve
-- ask (perm.track, as a serve turn parks one) and a Fleet agent waiting for
-- approval (a roster row with a request and an approve capability) are both
-- listed by GET /approvals over real HTTP (control on a unix socket), with
-- distinct ids and thread ids. POST allow on the Fleet item reaches the
-- agent's own approve, which completes its write, and the item goes; the same
-- id again is 409 stale_request. approval:new and approval:resolved go out
-- once per item (on the bus, which /events mirrors). An idle inbox is
-- {"approvals":[]}.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local json=require 'json';local proc=require 'proc'
local control=require 'control';local perm=require 'perm';local fleet=require 'fleet'
local dir=dofile('tests/scratch_guard.lua').dir('inbox');local socket=dir..'/sock'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function http(method,path,body)
  local data=body and (" -H 'content-type: application/json' --data-binary "..q(json.encode(body)))or ''
  local r=proc.run('curl -sS --max-time 5 --unix-socket '..q(socket)..' -X '..method..data
    ..' -w "\\n%{http_code}" http://localhost'..path,8)
  assert(r.code==0,r.out)
  local text,code=r.out:match('^(.*)\n(%d+)$')
  local okj,dec=pcall(json.decode,text)
  return tonumber(code),okj and dec or text,text
end
local fails=0
local function ck(c,msg)if not c then fails=fails+1;io.write('  FAIL: ',msg,'\n')end;return c end
local function eq(a,b,msg)return ck(a==b,string.format('%s (got %s, want %s)',msg,tostring(a),tostring(b)))end

local news,resolved={},{}
local h1=bog.events.on('approval:new',function(_,d)news[#news+1]=d end)
local h2=bog.events.on('approval:resolved',function(_,d)resolved[#resolved+1]=d end)

local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  local s,b,raw=http('GET','/approvals')
  eq(s,200,'GET /approvals')
  eq(raw,'{"approvals":[]}','an idle serve has an empty inbox')

  -- a serve turn's ask, the way serveloop tags one
  local rec=perm.request('write',{path=dir..'/serve.txt',content='from serve\n'})
  rec.serve_job,rec.thread_id,rec.durable,rec.deadline='job-1','t_aaaa',true,os.time()+600
  local was=bog.project;bog.project='atlas';perm.track(rec);bog.project=was
  local parked=json.decode(bog.store.kv_get('approval:'..rec.request_id))
  eq(parked.scope,'atlas','an ask parked over a restart keeps its project')

  -- a Fleet agent waiting for approval; its approve completes its write
  local wrote,by
  local reg=fleet.default
  local agent=reg:register{provider='test',name='writer',cwd=dir}
  reg:bind(agent.id,agent.generation,{approve=function(r,payload)
    by=payload.by
    if payload.decision=='approve' then
      local f=assert(io.open(dir..'/fleet.txt','w'));f:write('from fleet\n');f:close();wrote=true
    end
    reg:update(r.id,r.generation,{state='running',request=false})
    return true,'cmd-1'
  end})
  reg:update(agent.id,agent.generation,{state='waiting_for_approval',
    request={id='req-7',name='write',summary='fleet.txt'},capabilities={approve=true}})

  s,b=http('GET','/approvals')
  eq(s,200,'GET /approvals with two pending')
  local items=type(b)=='table'and b.approvals or {}
  eq(#items,2,'both asks are listed')
  local serve_item,fleet_item
  for _,it in ipairs(items)do
    if it.source=='serve' then serve_item=it elseif it.source=='fleet' then fleet_item=it end
  end
  ck(serve_item and fleet_item,'one serve item and one fleet item')
  if serve_item and fleet_item then
    ck(serve_item.id~=fleet_item.id,'distinct ids')
    eq(serve_item.thread_id,'t_aaaa','the serve ask carries its thread')
    eq(fleet_item.thread_id,json.null,'the fleet agent has no thread (no session)')
    -- launched on a thread, its session not reported yet (BMUX-352)
    local A=require 'approvals'
    local function fleet_thread()for _,it in ipairs(A.list())do if it.id==fleet_item.id then return it.thread_id end end end
    agent.thread_id='thr-launched'
    eq(fleet_thread(),'thr-launched','an agent launched on a thread shows it before it reports a session')
    local ta=require 'threadapi';local of=ta.thread_of_session
    ta.thread_of_session=function(sid)if sid=='sess-9' then return 'thr-session' end;return of(sid)end
    agent.session_id='sess-9'
    eq(fleet_thread(),'thr-session','its session says which once reported')
    agent.session_id='sess-unknown'
    eq(fleet_thread(),'thr-launched','a session no thread has leaves the one it was launched on')
    ta.thread_of_session=of;agent.thread_id,agent.session_id=nil,nil
    ck(serve_item.thread_id~=fleet_item.thread_id,'distinct thread ids')
    eq(fleet_item.agent_id,agent.id,'the fleet item names its agent')
    eq(serve_item.tool,'write','tool');eq(fleet_item.tool,'write','fleet tool')
    ck(type(serve_item.diff)=='table'and serve_item.diff.hunk and serve_item.diff.hunk[1]
      and serve_item.diff.hunk[1][1]=='+','the serve ask carries its hunk')
    eq(serve_item.deadline,rec.deadline,'the serve ask carries its deadline')
    eq(type(serve_item.args)=='table'and serve_item.args.path,dir..'/serve.txt','the serve ask carries its arguments')
    eq(serve_item.credential,json.null,'a built-in tool uses no server account')
    eq(serve_item.scope,'atlas','and the project it was asked in, whatever is current now')
    eq(serve_item.program,json.null,'only a code-mode call has a program')
    -- one shape: the same keys on every item
    for _,k in ipairs{'id','source','thread_id','agent_id','tool','summary','diff','args','credential','scope','run_id','program','created','deadline','state'}do
      ck(serve_item[k]~=nil and fleet_item[k]~=nil,'both items have `'..k..'`')
    end

    s,b=http('POST','/approvals/'..fleet_item.id,{decision='always'})
    eq(s,400,'always is refused for a Fleet agent')
    s,b=http('POST','/approvals/'..fleet_item.id,{decision='allow'})
    eq(s,200,'allow the fleet item')
    ck(wrote,'the agent received the approval and wrote its file')
    ck(type(by)=='table'and next(by)~=nil,'and who gave it')
    s,b=http('GET','/approvals')
    eq(#(b.approvals or {}),1,'the fleet item is gone')
    s,b=http('POST','/approvals/'..fleet_item.id,{decision='allow'})
    eq(s,409,'the same id again')
    eq(type(b)=='table'and b.code,'stale_request','is stale_request')

    -- deny the serve ask
    s,b=http('POST','/approvals/'..serve_item.id,{decision='nope'})
    eq(s,400,'an unknown decision is a bad request')
    s,b=http('POST','/approvals/'..serve_item.id,{decision='deny'})
    eq(s,200,'deny the serve ask')
    eq(rec.decision,'reject','the waiter sees a reject')
    perm.settle(rec)
    eq(bog.store.kv_get('approval:'..serve_item.id),nil,'its waitpoint is gone once it settles')
    s,b=http('POST','/approvals/'..serve_item.id,{decision='allow'})
    eq(s,409,'a decided serve ask is stale')
    s,b,raw=http('GET','/approvals')
    eq(raw,'{"approvals":[]}','the inbox is empty again')

    local function count(list,id)local n=0;for _,e in ipairs(list)do if e.id==id then n=n+1 end end;return n end
    eq(count(news,serve_item.id),1,'approval:new once for the serve ask')
    eq(count(news,fleet_item.id),1,'approval:new once for the fleet ask')
    eq(count(resolved,serve_item.id),1,'approval:resolved once for the serve ask')
    eq(count(resolved,fleet_item.id),1,'approval:resolved once for the fleet ask')
    for _,e in ipairs(resolved)do if e.id==serve_item.id then
      eq(e.decision,'reject','and it says how the serve ask ended');eq(e.outcome,'resolved','as an answer, not as gone')
      eq(e.thread_id,'t_aaaa','in its thread')
    end end
  end
  do -- what an item shows of the arguments is bounded and redacted (BBONE-146)
    local big={cmd=('x'):rep(50000),env={API_TOKEN='abc',PATH='/bin'},n=3,note='key ghp_'..('a1B2'):rep(9)}
    local deep={API_TOKEN='xyzzy'};for _=1,12 do deep={deep}end;big.deep=deep
    big.list=json.decode('["plain","ghp_'..('c3D4'):rep(9)..'"]')
    for i=1,40 do big['z'..i]=('y'):rep(1000)end
    local r=perm.request('bash',big);r.durable=true;perm.track(r)
    local it;for _,x in ipairs(require('approvals').list())do if x.id==r.request_id then it=x end end
    local a=it.args
    ck(#a.cmd<2100 and a.cmd:find('[...]',1,true),'a long argument is cut, and says so')
    ck(#json.encode(a)<10000 and a['...']==true,'all of them together are bounded ('..#json.encode(a)..')')
    ck(a.env:find('/bin',1,true)and not a.env:find('abc',1,true),'a nested secret is redacted ('..a.env..')')
    ck(not a.deep:find('xyzzy',1,true),'however deep it is ('..a.deep..')')
    ck(a.list:find('plain',1,true)and not a.list:find('c3D4',1,true),'or in a list ('..a.list..')')
    ck(not a.note:find('a1B2',1,true),'and one in plain text ('..a.note..')');eq(a.n,3,'a number stays one')
    perm.resolve(r.request_id,'reject');perm.settle(r)
  end
  -- block, and where a rule is kept (BBONE-178)
  local TP,TM=require('toolpolicy'),require('threadmode')
  local serial=0
  local function ask(thread)
    serial=serial+1
    local r=perm.request('write',{path=dir..'/block'..serial..'.txt',content='x'})
    r.serve_job,r.thread_id,r.deadline='job-b'..serial,thread,os.time()+600
    perm.track(r)
    return r
  end
  local function answer(r,body)
    local code,val=http('POST','/approvals/'..r.request_id,body)
    if r.decision then perm.settle(r) end
    return code,val
  end
  assert(TP.replace({}))
  bog.project='global'
  local r=ask('t_block')
  s,b=http('GET','/approvals')
  local it=type(b)=='table'and b.approvals and b.approvals[1]or {}
  eq(table.concat(it.decisions or {},','),'allow,deny,always,block','a serve ask takes block')
  eq(table.concat(it.scopes or {},','),'thread,global','and says where a rule can be kept')
  s,b=answer(r,{decision='allow',scope='global'})
  eq(s,400,'a scope with allow is refused')
  s,b=answer(r,{decision='block',scope='project'})
  eq(s,400,'a scope the ask does not offer is refused')
  eq(r.decision,nil,'and neither answered the ask')
  s,b=answer(r,{decision='block'})
  eq(s,200,'block');eq(r.decision,'reject','block denies the call')
  eq(type(b)=='table'and b.scope,'thread','kept in the thread by default')
  eq(TM.grants_for('t_block').write,'deny','the thread refuses the tool from now on')
  eq(TM.grants_for('t_other').write,nil,'no other thread does')
  eq((perm.state().tool_policy or {}).write,nil,'nor the process')
  local tst=perm.thread_state('auto',{thread_id='t_block',tool_policy=TM.grants_for('t_block')})
  eq((perm.decide('write',{path='x'},tst)),'deny','a later call in the thread is denied')

  r=ask(nil)
  s,b=http('GET','/approvals')
  eq(table.concat(b.approvals[1].scopes or {},','),'process,global','an ask from no thread keeps it in the process')
  s,b=answer(r,{decision='block',scope='global'})
  eq(s,200,'block everywhere');eq(#TP.list(),1,'is saved in the per-tool table')
  local e=TP.list()[1]or {}
  eq(table.concat({tostring(e.scope),tostring(e.provider),tostring(e.tool),tostring(e.verdict)},' '),
    'global builtin write block','as that tool, blocked')
  eq((perm.state().tool_policy or {}).write,nil,'and not in the process state')

  bog.project='inboxproj'
  r=ask('t_proj')
  s,b=answer(r,{decision='always',scope='project'})
  eq(s,200,'always in the project');eq(r.decision,'approve','allows the call')
  local lp=TP.lookup('write','inboxproj')
  eq(lp,'allow','the project entry allows the tool')
  eq((TP.lookup('write','elsewhere')),'deny','another project still has the global block')
  eq(TM.grants_for('t_proj').write,nil,'the thread holds no grant of its own')
  bog.project='global'
  assert(TP.replace({}))
  -- the thread's own route takes the same decisions and scopes
  local trow=assert(require('threadstore').create{title='inbox',repo=dir,cwd=dir,state='idle'})
  local function thread_answer(r,body)
    local code,val=http('POST','/threads/'..trow.id..'/approvals/'..r.request_id,body)
    if r.decision then perm.settle(r) end
    return code,type(val)=='table'and val or {}
  end
  r=ask(trow.id)
  s,b=http('GET','/threads/'..trow.id..'/approvals')
  it=type(b)=='table'and b.approvals and b.approvals[1]or {}
  eq(table.concat(it.decisions or {},','),'allow,deny,always,block','the thread route offers block')
  s,b=thread_answer(r,{decision='approve',scope='global'})
  eq(s,400,'a scope with approve is refused there too')
  s,b=thread_answer(r,{decision='always',scope='project'})
  eq(s,400,'and a scope the ask does not offer');eq(r.decision,nil,'neither answered it')
  s,b=thread_answer(r,{decision='block'})
  eq(s,200,'block on the thread route');eq(r.decision,'reject','denies the call')
  eq(b.decision,'block','the reply says block');eq(b.scope,'thread','and where the rule is kept')
  eq(TM.grants_for(trow.id).write,'deny','which is the thread')
  local before=(perm.state().tool_policy or {}).write
  r=ask(trow.id)
  s,b=thread_answer(r,{decision='always',scope='global'})
  eq(s,200,'always everywhere');eq(b.scope,'global','is kept where it was asked for')
  eq((TP.lookup('write','elsewhere')),'allow','in the per-tool table')
  eq((perm.state().tool_policy or {}).write,before,'not in the process state')
  assert(TP.replace({}))
  for _,path in ipairs{'/approvals/x','/threads/t_aaaa/approvals/x'}do
    for _,d in ipairs{'always','block'}do
      ck(control.mode_changing({method='POST',path=path,body='{"decision":"'..d..'"}'}),
        d..' is a lasting rule: a scoped client may not make one ('..path..')')
    end
    ck(not control.mode_changing({method='POST',path=path,body='{"decision":"deny"}'}),'deny is not')
  end
  reg:retire(agent.id,agent.generation,'stopped')
end,debug.traceback)
bog.events.off(h1);bog.events.off(h2)
control.stop();uv.run('nowait');pcall(os.remove,socket);pcall(os.remove,dir..'/fleet.txt');pcall(uv.fs_rmdir,dir)
if not ok then io.stderr:write(why,'\n');os.exit(1)end
if fails>0 then io.write('FAIL approvals_inbox: ',fails,' check(s)\n');os.exit(1)end
print('approvals_inbox: ok')
