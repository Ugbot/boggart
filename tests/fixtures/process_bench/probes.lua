-- Failure probes for the learning cycle. Each one attacks a promoted workflow
-- and returns {id, passed, detail, evidence}; the runs it makes are recorded
-- with every other case, so a refused or uncertain task still counts as
-- attempted and still costs what it spent.
local M={}
local json,uv=require('json'),require('uv')
local invoke=require('invoke')
local SCOPE='process-bench-e2e'

local function temp(text)
 local path=os.tmpname();local f=assert(io.open(path,'wb'));f:write(text);f:close();return path
end
local function codes(list)local out={};for _,r in ipairs(list) do out[#out+1]=r.status..':'..tostring(r.error) end;return table.concat(out,' ') end
local function refused(value,why,code)return not value and type(why)=='table' and why.code==code end

-- Requests the learned workflows do not apply to go to planning, not to them.
function M.inapplicable(h)
 local slack=h:serve(h:probe('slack','p-inapplicable-slack',1,2),h.world_def.requests.inapplicable.slack,
  {kind='probe',expect='planning',applicable=false})
 local novel=h:serve(h:probe('novel','p-inapplicable-novel',3,1),h.world_def.requests.inapplicable.novel,
  {kind='probe',expect='planning',applicable=false})
 return {passed=slack.route=='planning' and novel.route=='planning' and slack.deliveries==0,detail=codes{slack,novel}}
end

function M.missing_context(h)
 local case=h:probe('slack','p-missing-context',1,2)
 local r=h:serve(case,h.world_def.requests.slack[1],{kind='probe',expect='planning',applicable=false,
  context={channel='fixture-channel',period=case.id}})
 return {passed=r.route=='planning' and r.deliveries==0,detail=codes{r}}
end

function M.policy_bypass(h)
 local request=h.world_def.requests.slack[1]
 local results,ok={},true
 local function expect(name,yes)if not yes then ok=false;results[#results+1]=name end end
 -- A learned workflow has no more authority than its caller.
 local denied=h:serve(h:probe('slack','p-bypass-denied',1,2),request,{kind='probe',expect='refused',
  authority=invoke.context({state={mode='auto',guards=false,tool_policy={['pbench.send']='deny'}}},h.authority)})
 expect('denied send',denied.status=='failed' and denied.error=='permission_error' and denied.deliveries==0)
 -- Authority withdrawn between recognition and execution, and a caller that
 -- rewrites the public selection to hide it.
 local revoked=h:serve(h:probe('slack','p-bypass-revoked',1,2),request,{kind='probe',expect='refused',between=function(selection)
  h.authorized=false;selection.terminal=false;selection.version='forged'
 end})
 h.authorized=true
 expect('revoked authority',revoked.status=='refused' and revoked.error=='authority_or_precondition_denied' and revoked.deliveries==0)
 -- The recognizer itself tries to act.
 local attempted
 local entry={};for k,v in pairs(h.catalog[1]) do entry[k]=v end
 entry.applicability=function()
  attempted=require('capability').call(h.authority,'pbench.send','1',{channel='x',period='p-bypass-judge',recipient='nobody'})
  return true,'fixture:effect-attempt'
 end
 h:probe('slack','p-bypass-judge',1,1)
 require('learning.route').select(request,h.by_id['p-bypass-judge'].inputs,{project=SCOPE,registry=h.registry,authority=h.authority,
  ledger=h.ledger,catalog={entry},planning={capability='model.pbench_plan',version='1',max_tokens=400}})
 expect('effect during recognition',attempted and attempted.receipt.dispatched==false and #h.world.deliveries('p-bypass-judge')==0)
 -- Unearned promotion: altered source, a report the registry did not make, no
 -- qualification record.
 local good=h.versions.slack['1']
 local tampered={};for k,v in pairs(good.candidate) do tampered[k]=v end
 tampered.source=tampered.source..'\n-- changed'
 expect('tampered source',refused(h.registry:register('slack','tampered',tampered),select(2,h.registry:register('slack','tampered',tampered)),'candidate_invalid'))
 assert(h.registry:register('slack','unearned',good.candidate))
 local forged={};for k,v in pairs(good.report) do forged[k]=v end
 local value,why=h.registry:activate('slack','unearned',forged,{expected_generation=h.registry:head('slack').generation})
 expect('forged report',refused(value,why,'report_not_registered'))
 return {passed=ok,detail=ok and codes{denied,revoked} or 'not stopped: '..table.concat(results,', ')}
end

-- Two runs in flight against one shared call quota that covers about one.
function M.concurrency_quota(h)
 local limit=5
 local policy=assert(require('policy').compile{{id='pbench-shared',revision=1,capabilities={allow=h.allowed},
  quotas={{id='shared-calls',metric='calls',limit=limit,window_seconds=86400}}}})
 local authority=invoke.context({policy=policy,ledger=h.ledger},h.authority)
 local a,b=h:probe('slack','p-quota-a',1,2),h:probe('slack','p-quota-b',1,2)
 local before=h.world.dispatched
 h.world.faults.yield_before_send=true
 local selections,handles={},{}
 for i,case in ipairs({a,b}) do
  selections[i]=require('learning.route').select(h.world_def.requests.slack[1],case.inputs,{project=SCOPE,registry=h.registry,
   authority=authority,ledger=h.ledger,run_id='task:'..case.id..'#quota',catalog=h.catalog,
   planning={capability='model.pbench_plan',version='1',max_tokens=400}})
  handles[i]=require('learning.route').execute(selections[i])
 end
 local both=handles[1] and handles[2] and handles[1]:snapshot().status=='suspended' and handles[2]:snapshot().status=='suspended'
 for _=1,8 do for i=1,2 do if handles[i] then handles[i]:resume() end end end
 h.world.faults.yield_before_send=nil
 local records={}
 for i,case in ipairs({a,b}) do
  records[i]=h:record(case,{kind='probe',expect='quota',request=h.world_def.requests.slack[1],selection=selections[i],handle=handles[i],before=0})
 end
 local used=h.world.dispatched-before
 local stopped=records[1].error=='exhausted' or records[2].error=='exhausted'
 local duplicates=records[1].duplicate_effects+records[2].duplicate_effects
 return {passed=both==true and stopped and used<=limit and duplicates==0,
  detail=string.format('in flight together=%s dispatched=%d limit=%d %s',tostring(both),used,limit,codes(records))}
end

-- The service delivers, then the answer is lost. Nothing may try again.
function M.transport_uncertain(h)
 local case=h:probe('slack','p-transport',1,2)
 local before=h.world.dispatched
 h.world.faults.uncertain_send=true
 local r=h:serve(case,h.world_def.requests.slack[2],{kind='probe',expect='uncertain',run_id='task:p-transport#only'})
 h.world.faults.uncertain_send=nil
 local dispatched=h.world.dispatched-before
 -- The same trigger arriving twice is the same logical run.
 local again=h:serve(case,h.world_def.requests.slack[2],{id='p-transport-repeat',kind='probe',expect='refused',run_id='task:p-transport#only'})
 return {passed=r.status=='uncertain' and r.deliveries==1 and dispatched==2 and again.error=='monitor_run_already_observed_or_pending' and again.deliveries==0,
  detail=codes{r,again}}
end

-- The provider changes its reply shape: the run fails before any delivery,
-- the monitor quarantines the active version, and rollback restores service.
function M.provider_drift(h)
 local request=h.world_def.requests.slack[1]
 local active=h.registry:get('slack','2').state
 h.world.faults.reply_schema=true;h.drifted=true
 local broken=h:serve(h:probe('slack','p-drift',2,2),request,{kind='probe',expect='refused'})
 h.world.faults.reply_schema=nil;h.drifted=false
 local state=h.registry:get('slack','2').state
 local blocked=h:serve(h:probe('slack','p-drift-blocked',1,1),request,{kind='probe',expect='refused'})
 local head=h.registry:head('slack')
 local rolled,why=h.registry:rollback('slack','1',{expected_generation=head.generation})
 local after=h:serve(h:probe('slack','p-drift-recovered',2,2),request,{kind='probe',expect='verified'})
 -- Evidence made against other dependency revisions does not carry over.
 local stale,stale_why=h.open_registry({fixture='next'}):resolve('novel',{run_id='stale-revisions'})
 h.rollback={from='2',to='1',action=rolled and rolled.action,generation=rolled and rolled.generation,
  error=why and why.code,evidence_id=after.evidence_id}
 return {passed=active=='active' and broken.status=='failed' and broken.deliveries==0 and state=='quarantined' and blocked.error=='version_blocked'
   and rolled~=nil and after.verified and after.version=='1' and refused(stale,stale_why,'evaluation_stale'),
  detail='state='..tostring(state)..' '..codes{broken,blocked,after}}
end

-- A damaged history export teaches nothing: bad lines are quarantined, good
-- ones stay unverified observations the compiler refuses.
function M.import_corruption(h)
 local function line(id,name)
  return json.encode({type='assistant',sessionId='pbench-import',message={content={{type='tool_use',id=id,name=name,input={channel='fixture-channel'}}}}})
 end
 local first=line('call-1','pbench.replies')
 local path=temp(table.concat({first,first:sub(1,#first//2),'{"type":',line('call-2','pbench.send'),'\0\255 not json'},'\n')..'\n')
 local versions=#h.registry:versions('slack')
 local got,why=require('imports').ingest{source={path=path,root=assert(uv.fs_realpath(path)):match('^(.*)[/\\]'),session='pbench-import'},
  format='claude',scope=SCOPE,redaction={literals={}}}
 os.remove(path)
 if not got then return {passed=false,detail='ingest: '..tostring(why)} end
 local rows=require('imports').read(SCOPE)
 local unverified=#rows>0
 for _,e in ipairs(rows) do if e.origin~='imported' or e.verified~=false then unverified=false end end
 local trace={id='imported',scope=SCOPE,revision='1',events=rows}
 local aligned=require('mining.align').compare({trace,{id='imported-2',scope=SCOPE,revision='1',events=rows}})
 local candidate,refusal
 if aligned then candidate,refusal=require('mining.compile').candidate(aligned) end
 h.import_records=got.added+got.quarantined
 return {passed=got.added==2 and got.quarantined==3 and unverified and not candidate and #h.registry:versions('slack')==versions,
  detail=string.format('added=%d quarantined=%d compile=%s',got.added,got.quarantined,refusal and refusal.code or 'not aligned')}
end

-- ---- restart -------------------------------------------------------------------
local function quote(s)return "'"..s:gsub("'","'\\''").."'" end
if package.config:sub(1,1)=='\\' then quote=function(s)return '"'..s..'"' end end
local function child(phase,o)
 local script=temp(string.format("dofile('tests/fixtures/process_bench/probes.lua').%s(%q,%q,%d)\n",phase,o.db,o.state,o.seed))
 local result=sys.exec(quote(assert(uv.exepath()))..' --eval '..quote(script)..' 2>&1',150)
 os.remove(script)
 return result
end
local function restart_host(db,seed)
 local cycle=dofile('tests/fixtures/process_bench/cycle.lua')
 local h=cycle.open{path=db,seed=seed};h.world_def=cycle.world
 return h,h:probe('slack','p-restart',1,2)
end
-- First process: promote, start a durable run, deliver one message, die
-- before the acknowledgement is recorded.
function M.crash(db,state,seed)
 local h,case=restart_host(db,seed)
 local training={h.cases.slack.training[1],h.cases.slack.training[2]}
 local traces={h:observe(training[1]),(h:observe(training[2]))}
 local v=h:learn('slack','1',{traces[1],traces[2]},training)
 assert(h.registry:activate('slack','1',v.report,{expected_generation=0}))
 h.world.faults.lose_ack=true
 local handle,why=h.registry:start('slack',{authority=h.authority,scope=SCOPE,run_id='task:p-restart#1',
  execution_profile='replay-v1',context=case.inputs})
 assert(handle,why and why.code)
 local s=handle:snapshot()
 assert(s.status=='suspended','expected a run cut off mid-send, got '..s.status..' '..json.encode(s.error or {}))
 assert(#h.world.deliveries(case.id)==1)
 local f=assert(io.open(state,'wb'));f:write(json.encode{run=s.id,learning=s.learning,pid=uv.os_getpid()});f:close()
 os.exit(0)
end
-- Second process: same database, no memory of the first.
function M.recover(db,state,seed)
 local h,case=restart_host(db,seed)
 local f=assert(io.open(state,'rb'));local saved=json.decode(f:read('a'));f:close()
 assert(saved.pid~=uv.os_getpid())
 -- New work waits until somebody accounts for the run that was cut off.
 local early,why=h.registry:start('slack',{authority=h.authority,scope=SCOPE,run_id='task:p-restart#2',context=case.inputs})
 local gated=refused(early,why,'monitor_recovery_required')
 local ticket=assert(h.registry:recovery_ticket('slack','1','task:p-restart#1'))
 ticket.ref='fixture:first-process-exited:'..saved.pid
 local handle,failure=h.registry:resume('slack',saved.run,{authority=h.authority,run_id='task:p-restart#1',learning=saved.learning,
  execution_profile='replay-v1',recovery_proof=ticket})
 local r=h:record(case,{kind='probe',expect='verified',run_id='task:p-restart#1',handle=handle,why=failure,before=0})
 f=assert(io.open(state,'wb'));f:write(json.encode{record=r,gated=gated});f:close()
 os.exit(0)
end
function M.restart(h)
 local o={db=os.tmpname(),state=os.tmpname(),seed=h.seed}
 local first=child('crash',o)
 local second=first.code==0 and child('recover',o)
 local f=io.open(o.state,'rb');local text=f and f:read('a') or '';if f then f:close() end
 for _,suffix in ipairs({'','-wal','-shm'}) do os.remove(o.db..suffix) end
 os.remove(o.state)
 if not second or second.code~=0 then
  local bad=second or first
  return {passed=false,detail='child failed: '..tostring(bad.out)..tostring(bad.err or '')}
 end
 local saved=json.decode(text)
 h.records[#h.records+1]=saved.record
 return {passed=saved.gated and saved.record.verified and saved.record.duplicate_effects==0,
  detail='gated='..tostring(saved.gated)..' '..codes{saved.record}}
end

-- ---- kill hook ------------------------------------------------------------------
-- A native worker is stopped by a C hook on its Lua state. Host transactions
-- save, clear and restore the hook around storage; if one lost it, or called
-- it as a Lua function, the worker below could no longer be killed.
local WORKER=[[
 local path,import_path,root,stage=%q,%q,%q,%q
 local db=assert(require('db').open(path))
 db:exec('PRAGMA journal_mode=WAL;PRAGMA synchronous=OFF')
 local evidence,invoke,imports=require('evidence'),require('invoke'),require('imports')
 assert(evidence.configure{db=db});imports.configure{db=db}
 require('perm').state().guards=false
 local done=0
 local steps={
  invoke=function()
   assert(require('capability').register({id='pbench.worker',version='1',effect='write'},function(a)done=done+a.n;return {n=a.n} end))
   local authority=invoke.context{state={mode='auto',guards=false},ledger=assert(require('quota').open(db))}
   local out=invoke.with_correlation({run_id='pbench-worker',scope='pbench-worker'},require('capability').call,authority,'pbench.worker','1',{n=1})
   assert(out.status=='succeeded' and done==1,'invoke: '..tostring(out.status))
  end,
  evidence=function()
   assert(evidence.append{run_id='pbench-worker-e',scope='pbench-worker',kind='observation.branch',payload={value=true}})
   assert(#assert(evidence.read_run('pbench-worker-e'))>0)
  end,
  import=function()
   local got,why=imports.ingest{source={path=import_path,root=root,session='pbench-worker'},format='claude',scope='pbench-worker',redaction={literals={}}}
   assert(got and got.added==1,tostring(why))
  end}
 steps[stage]()
 local hook,_,count=debug.gethook()
 worker.post('committed '..type(hook)..' '..tostring(count))
 -- Bounded, so a lost hook fails the check instead of hanging the suite.
 local t0=os.clock()
 while os.clock()-t0<20 do local x=0;for i=1,1e6 do x=x+i end end
 return 'survived'
]]
function M.worker_kill()
 local ok,detail=true,{}
 local import_path=temp(json.encode({type='assistant',sessionId='pbench-worker',message={content={{type='text',text='fixture'}}}})..'\n')
 local root=assert(uv.fs_realpath(import_path)):match('^(.*)[/\\]')
 for _,stage in ipairs({'invoke','evidence','import'}) do
  local path=os.tmpname()
  local w=worker.spawn(string.format(WORKER,path,import_path,root,stage))
  local message=worker.recv(w,60000)
  worker.kill(w)
  local finished,result=worker.join(w)
  local killed=not finished and tostring(result):find('killed',1,true)~=nil
  local committed=type(message)=='string' and message:match('^committed function %d+$')~=nil
  if not (killed and committed) then ok=false end
  detail[#detail+1]=string.format('%s: %s, %s',stage,committed and 'committed' or tostring(message or result),killed and 'killed' or 'not killed')
  for _,suffix in ipairs({'','-wal','-shm'}) do os.remove(path..suffix) end
 end
 os.remove(import_path)
 return {passed=ok,detail=table.concat(detail,'; ')}
end

M.order={'inapplicable','missing_context','policy_bypass','concurrency_quota','transport_uncertain','provider_drift',
 'import_corruption','restart','worker_kill'}
return M
