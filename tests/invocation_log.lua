-- BBONE-114 (BBONE-157, BBONE-159): per-invocation args/results log with
-- fixed 30-day retention, and the JSONL training export built on it.
local json=require('json')
local evidence,retention,log=require('evidence'),require('evidence_retention'),require('invocation_log')
local invoke,cap,tools,perm=require('invoke'),require('capability'),require('tools'),require('perm')
local db=assert(require('db').open(os.tmpname()))
local secret='fixture-credential-4417'
local now=2000000000
assert(evidence.configure{db=db,secrets={secret}});assert(retention.configure{db=db})
assert(log.configure{db=db,wall=function() return now end})
perm.state().mode='auto'
local passed=0
local function check(v,msg) assert(v,msg);passed=passed+1 end
local authority=invoke.context{state={mode='auto',guards=false}}

-- A nested tool call: the outer tool calls the inner one through the gate.
tools.register('_log_inner',{effect='read',run=function(args) return 'inner:'..tostring(args.text) end})
tools.register('_log_outer',{effect='read',run=function(args)
  return 'outer('..tools.call('_log_inner',{text=args.text})..')'
end})
local run_id=evidence.id('log-run')
invoke.with_correlation({run_id=run_id,scope='log-scope'},function()
  invoke.with_context(authority,function()
    check(tools.run('_log_outer',{text='hello',password=secret})=='outer(inner:hello)','nested call ran')
  end)
end)
local rows=log.query{run_id=run_id}
check(#rows==2,'one row per invocation, got '..#rows)
local inner,outer=rows[1],rows[2]
if inner.name~='_log_inner' then inner,outer=outer,inner end
check(outer.call_path=='_log_outer' and inner.call_path=='_log_outer/_log_inner','call path follows nesting')
check(inner.parent_id==outer.invocation_id,'parent invocation recorded')
check(outer.scope=='log-scope' and inner.run_id==run_id,'run and scope recorded')
check(outer.args.text=='hello' and outer.args.password.evidence_marker=='redacted','args stored, secret key redacted')
check(type(outer.result)=='string' and outer.result:find('outer(inner:hello)',1,true),'result stored')
check(inner.result=='inner:hello' and inner.result_bytes==#json.encode('inner:hello'),'result bytes recorded')
check(outer.args_bytes>0 and outer.status=='succeeded' and outer.duration_ns>=inner.duration_ns,'sizes, status and timing recorded')
-- With no agent or session in this process, the host names the account.
local billed=evidence.id('log-run')
invoke.with_correlation({run_id=billed,scope='log-scope'},function()
  assert(invoke.call(authority,'_log_inner',{text='billed'},{account='team-a'}))
end)
local billed_rows=log.query{run_id=billed}
check(#billed_rows==1 and billed_rows[1].account=='team-a','account recorded')
for _,r in ipairs(db:query('SELECT args_json,result_json FROM invocation_log')) do
  check(not tostring(r.args_json):find(secret,1,true) and not tostring(r.result_json):find(secret,1,true),'no raw credential stored')
end

-- Failed calls are logged too, with their error code.
invoke.with_correlation({run_id=run_id,scope='log-scope'},function()
  local _,err=invoke.call(invoke.context{state={mode='auto',guards=false,tool_policy={_log_inner='deny'}}},'_log_inner',{text='refused'})
  assert(err and err.code=='permission_error')
end)
local refused=log.query{run_id=run_id}[3]
check(refused and refused.status=='failed' and refused.error_code=='permission_error','refused call logged with its code')

-- A workflow run exports goal, program, invocations and outcome as one line.
assert(cap.register({id='log.echo',version='1',effect='pure'},function(args) return {echo=args.text} end))
local workflow=require('workflow')
assert(workflow.register{id='log.flow',version='1',capabilities={['log.echo']='1'},run=function(ctx)
  return ctx:call('log.echo',{text=ctx:resolve('text')}).result
end})
local flow=assert(workflow.start('log.flow',{scope='log-scope',authority=authority,context={text='train me'}})):snapshot()
check(flow.status=='succeeded','workflow ran')
assert(log.annotate(flow.id,{goal='echo the text',feedback={rating=1}}))
local text,count=log.export_training{scope='log-scope'}
check(count==3,'one line per run, got '..tostring(count))
local exported={}
for line in text:gmatch('[^\n]+') do local r=json.decode(line);exported[r.run_id]=r end
local trained=exported[flow.id]
check(trained and trained.schema=='boggart.training/1' and trained.goal=='echo the text','goal exported')
check(trained.program and trained.program.id=='log.flow','program exported from the workflow identity')
check(trained.outcome and trained.outcome.status=='succeeded','outcome exported from the workflow terminal')
check(trained.feedback and trained.feedback.rating==1,'feedback exported')
check(#trained.invocations==1 and trained.invocations[1].name=='log.echo' and trained.invocations[1].result.echo=='train me','invocation with args/result exported')
local path=os.tmpname()
local _,written=log.export_training{run_id=flow.id,path=path}
local f=assert(io.open(path));local body=f:read('a');f:close();os.remove(path)
check(written==1 and json.decode(body:match('[^\n]+')).run_id==flow.id,'JSONL file written')

-- The trace (BBONE-181): calls as a tree, narrowed, paged, without the
-- arguments and results; those are read one call at a time.
do
  local events=require('events')
  local tree=log.trace{run_id=run_id}
  check(#tree.calls==3 and not tree.next,'every call of the run on one page')
  check(tree.calls[1].name=='_log_outer' and tree.calls[1].depth==0,'the outer call first, though it ended last')
  check(tree.calls[2].name=='_log_inner' and tree.calls[2].depth==1 and tree.calls[2].parent_id==tree.calls[1].invocation_id,'its call under it')
  check(tree.calls[3].status=='failed' and tree.calls[3].depth==0,'the refused call is a root')
  check(tree.calls[1].args==nil and tree.calls[1].result==nil and tree.calls[1].args_bytes>0,'sizes, not values')
  local f=log.trace{run_id=run_id,status='failed'}
  check(#f.calls==1 and f.calls[1].error_code=='permission_error','by status')
  f=log.trace{run_id=run_id,name='_log_inner'}
  check(#f.calls==2 and f.calls[1].depth==0,'by tool; a call whose parent is not listed is a root')
  check(#log.trace{caller='team-a'}.calls==1,'by caller')
  check(#log.trace{since=now+1}.calls==0,'since')
  local a=log.trace{run_id=run_id,limit=2};local b=log.trace{run_id=run_id,limit=2,before=a.next}
  check(#a.calls==2 and a.next and #b.calls==1 and not b.next,'pages, newest first')
  local seen={};for _,p in ipairs{a,b} do for _,c in ipairs(p.calls) do check(not seen[c.invocation_id],'no call twice');seen[c.invocation_id]=true end end
  check(not pcall(log.trace,{before="1 OR 1=1"}),'a cursor that is not one is refused')
  -- a session's calls, and nobody else's
  local prior=events.bind_session(7001)
  invoke.with_context(authority,function() tools.run('_log_inner',{text='mine'}) end)
  events.bind_session(prior)
  local mine=log.trace{session=7001}
  check(#mine.calls==1 and mine.calls[1].session=='7001','by session')
  -- one call: what is configured as a secret since it was stored is cut too
  local one=log.get(mine.calls[1].invocation_id)
  check(one.args.text=='mine' and one.result=='inner:mine','one call with its values')
  assert(evidence.configure{secrets={secret,'inner:mine'}})
  check(not json.encode(log.get(one.invocation_id).result):find('inner:mine',1,true),'redacted again when read')
  assert(evidence.configure{secrets={secret}})
  check(log.get('no-such-call')==nil,'no such call')
  -- the control plane's own requests are not anybody's calls, and do not
  -- push the calls off the page
  for i=1,1100 do log.record{invocation_id='ctl-'..i,run_id='ctl-'..i,call_path='control:GET:/runs',name='control:GET:/runs',status='succeeded',started_at=now+1} end
  local all=log.trace{}
  check(#all.calls>=5,'calls are found past the control requests')
  for _,c in ipairs(all.calls) do check(c.name:sub(1,8)~='control:','no control request listed') end
  -- a filter looks at a bounded number of calls a page, and says where to go on
  local early=log.trace{name='_log_outer',limit=1}
  check(#early.calls==1,'found within the bound')
  for i=1,log.TRACE_SCAN do log.record{invocation_id='bulk-'..i,run_id='bulk',call_path='x',name='x',status='succeeded',started_at=now+2} end
  early=log.trace{name='_log_outer'}
  check(#early.calls==0 and early.next,'nothing in this page, and a cursor')
  check(#log.trace{name='_log_outer',before=early.next}.calls==1,'the next page has it')
  assert(db:run("DELETE FROM invocation_log WHERE run_id='bulk' OR run_id LIKE 'ctl-%' OR session='7001'",{}))
  -- a table from before the session column gains it
  local old=assert(require('db').open(os.tmpname()))
  assert(old:exec([[CREATE TABLE invocation_log(invocation_id TEXT PRIMARY KEY,run_id TEXT NOT NULL,scope TEXT,parent_id TEXT,
    call_path TEXT NOT NULL,name TEXT NOT NULL,account TEXT,args_json TEXT,result_json TEXT,args_bytes INTEGER NOT NULL,
    result_bytes INTEGER NOT NULL,status TEXT NOT NULL,error_code TEXT,started_at REAL NOT NULL,duration_ns INTEGER NOT NULL,
    recorded_at REAL NOT NULL)]]))
  log.configure{db=old}
  check(log.record{invocation_id='o1',run_id='o',call_path='x',name='x',status='succeeded',session=5}==true,'recorded in an older table')
  check(#log.trace{session=5}.calls==1,'and found by session')
  log.configure{db=db}
end

-- Fixed 30-day retention: hidden once expired, then pruned.
local before=#log.query{}
now=now+log.RETENTION_SECONDS+1
check(#log.query{}==0 and select(2,log.export_training{})==0,'expired rows are not returned or exported')
check(log.prune()==before,'prune deletes every expired row')
check(db:query('SELECT COUNT(*) AS n FROM invocation_log')[1].n==0,'expired rows physically removed')

-- Recording prunes on its own, at most once an hour.
invoke.with_correlation({run_id=evidence.id('log-run'),scope='log-scope'},function()
  invoke.with_context(authority,function() tools.run('_log_inner',{text='fresh'}) end)
end)
check(#log.query{}==1,'fresh call logged after the window moved')

-- Deleting a scope deletes its log rows and refuses late writes to it.
check(retention.delete_scope('log-scope').counts.invocation_log==1,'scope deletion removes its log rows')
check(db:query('SELECT COUNT(*) AS n FROM invocation_log')[1].n==0,'no rows left for the deleted scope')
local late=log.record{invocation_id='late',run_id='late-run',scope='log-scope',call_path='x',name='x',status='succeeded',duration_ns=0}
check(late==nil,'late write to a deleted scope refused')

print('invocation_log: '..passed..' checks passed')
