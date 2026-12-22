package.path='lua/?.lua;lua/?/init.lua;'..package.path
local T=require('workflow_triggers')
local n=0
local function check(v,m)assert(v,m);n=n+1 end
local fixture=dofile('tests/fixtures/process_bench/followup.lua')
local db=assert(require('db').open(os.tmpname()))
local registry=assert(require('learning.registry').open{db=db,project='process-bench',validate=function()return true,'fixture:authority'end,
 qualification={id='fixture',revision='1',check=function()return true,'fixture:runtime'end,
 profiles={['replay-v1']=function(candidate,report,phase,ctx) return ctx.options.execution_profile=='replay-v1','fixture:replay-v1' end}}})
local state={mode='auto',guards=false};local effects=0;local lose_ack=false;local remote={}
assert(require('capability').register({id='bench.send',version='1',effect='write',revision='fixture-send-v1',
 reconcile=function(args,execution)return remote[execution.operation_id],{status=remote[execution.operation_id] and 'succeeded' or 'uncertain'}end},
 function(args,execution)effects=effects+1;local value={recipient=args.recipient,text='All done'}
 if lose_ack then remote[execution.operation_id]=value;coroutine.yield('ack_lost')end;return value end))
assert(registry:register('followup','1',fixture.candidate(false)))
local report=assert(registry:evaluate('followup','1',fixture.dataset(false),fixture.policy()))
fixture.qualify(registry,'followup','1')
assert(registry:activate('followup','1',report,{expected_generation=0}))
local now=1700000000;local queue={}
local coordinator=T.open{db=db,now=function()return now end,enqueue=function(job)queue[#queue+1]=job end}
local spec={id='followups',workflow='followup',project='process-bench',registry=registry,
 authority=function()return require('invoke').context{state=state}end,
 context_provider={call_1_args={recipient='current-person'}},schedule={every=60},timezone='UTC',misfire='once'}
assert(coordinator:bind(spec))
check(coordinator:preview('followups').effects==false and effects==0,'preview has no provider or effects')
local h=assert(coordinator:run('followups','named','named-1'))
check(h:snapshot().status=='succeeded' and effects==1,'named executes real promoted source')
local b=assert(coordinator:run('followups','button','button-1'))
check(b:snapshot().workflow.version==h:snapshot().workflow.version and effects==2,'button shares registry pin')
now=now+61;check(coordinator:tick(now)==1,'timer enqueues one occurrence')
check(effects==2,'timer does not execute inline')
local timer=assert(coordinator:execute(queue[#queue]));check(timer:snapshot().status=='succeeded' and effects==3,'timer executes same current registry')
check(not coordinator:claim('followups',tostring(1700000060),'timer'),'duplicate occurrence refused')
check(not coordinator:cancel('followups','named-1'),'cancel cannot rewrite terminal success')
local second=T.open{db=db,now=function()return now end};assert(second:bind(spec))
check(not second:claim('followups',tostring(1700000060),'timer'),'restart shares durable deduplication')
local pending=assert(coordinator:enqueue('followups','revoked','hook'))
state.policy_scopes={{id='revoked',revision=1,capabilities={allow={}}}}
local denied=assert(coordinator:execute(pending))
check(denied:snapshot().status~='succeeded' and effects==3,'post-enqueue revocation denies actual capability')
state.policy_scopes=nil
assert(coordinator:pause('followups'))
check(not coordinator:run('followups','button','paused'),'paused binding refuses admission')
local Z=require('trigger_timezone')
-- Independently specified epoch values: New York 2024 gap and fold.
check(Z.next('02:30','America/New_York',1710046800)==1710138600,'DST spring gap skips absent civil minute')
check(Z.next('01:30','America/New_York',1730606400)==1730611800,'DST fold selects first physical instant')
check(Z.next('01:30','America/New_York',1730611800)==1730701800,'DST second folded minute does not duplicate')
check(Z.next('09:00','UTC',1700000000)==1700038800,'UTC conversion independent of local timezone')
local A=require('trigger_authority');local invoke=require('invoke')
A.register('client',{mode='auto',guards=false,policy_scopes={{id='client',revision=1,capabilities={allow={'bench.read'}}}}})
local event=A.attach({},'client');local propagated=A.propagate(event,{})
local value,why=A.execute(propagated,function()return require('capability').call(nil,'bench.send','1',{recipient='forbidden'})end)
check(value.status~='succeeded' and effects==3,'queued narrowed authority refuses write: '..require('json').encode(value))
-- A fresh opaque authority replaces the host binding during context resolution.
local current_auth=require('invoke').context{state={mode='auto',guards=false}}
assert(coordinator:bind{id='replacement',workflow='followup',project='process-bench',registry=registry,
 authority=function()return current_auth end,
 context_provider={call_1_args=function()
  current_auth=require('invoke').context{state={mode='auto',guards=false},allow={}}
  return {recipient='current-person'}
 end}})
local replacement=assert(coordinator:run('replacement','named','replacement-1'))
check(replacement:snapshot().status~='succeeded' and effects==3,'provider replacement revokes subsequent write')
assert(coordinator:pause('followups',false))
local overlap=assert(coordinator:enqueue('followups','overlap-1','named'))
check(not coordinator:enqueue('followups','overlap-2','named'),'one outstanding occurrence enforces overlap')
overlap.id='replacement';overlap.occurrence='forged'
local original=assert(coordinator:execute(overlap))
check(original:snapshot().status=='succeeded' and effects==4,'queue fields cannot retarget private occurrence')
local missing=T.open{db=db}
check(missing:status('followups').available==false and not missing:claim('followups','missing','timer'),'restart lacks executable authority until host rebind')
local before=effects
A.register('allowed-hook',{mode='auto',guards=false})
assert(coordinator:bind{id='hooked',workflow='followup',project='process-bench',registry=registry,
 authority=function()return require('invoke').context{state={mode='auto',guards=false}}end,
 context_provider={call_1_args={recipient='current-person'}},on='hook:brain35'})
local hookevent=A.attach({},'allowed-hook')
bog.events.emit('hook:brain35',hookevent)
check(effects==before,'hook callback only enqueues')
A.revoke('allowed-hook')
local revoked=coordinator:execute(queue[#queue])
check((not revoked or revoked:snapshot().status~='succeeded') and effects==before,'post-hook revocation preserves origin authority')
check(Z.next('09:00','Asia/Kathmandu',1790035200)==1790046900,'fixed-footer timezone remains valid after last transition')
assert(require('evidence').configure{db=db})
assert(require('runstore').configure{db=db})
local durable_spec={id='durable',workflow='followup',project='process-bench',registry=registry,
 execution_profile='replay-v1',authority=function()return require('invoke').context{state={mode='auto',guards=false}}end,
 context_provider={call_1_args={recipient='current-person'}}}
assert(coordinator:bind(durable_spec))
lose_ack=true;local before_durable=effects
local lost,why=coordinator:run('durable','timer','durable-1')
assert(lost,why and why.code)
check(lost:snapshot().status=='suspended' and effects==before_durable+1,'learned replay-v1 suspends after actual effect')
check(not coordinator:recover('durable','durable-1'),'recovery requires explicit executor quiescence')
local reopened=T.open{db=db};assert(reopened:bind(durable_spec))
local restored,restore_error=reopened:recover('durable','durable-1',function(_,_,_,ticket)return true,{owner=ticket.owner,monitor_owner=ticket.monitor.owner,ref='fixture:executor-will-not-resume'}end)
assert(restored,restore_error and require('json').encode(restore_error))
check(restored:snapshot().status=='succeeded' and effects==before_durable+1,'learned pinned recovery reconciles without duplicate effect')
check(not reopened:recover('durable','durable-1',function(_,_,_,ticket)return true,{owner=ticket.owner,monitor_owner=ticket.monitor.owner,ref='fixture'}end),'terminal occurrence cannot recover again')
-- BSWARM-98: overlap=N admits N occurrences at once, skips the N+1th, and
-- the shared table keeps a second scheduler to the same limit.
lose_ack=false
local function plain(id,extra)
 local b={id=id,workflow='followup',project='process-bench',registry=registry,
  authority=function()return require('invoke').context{state={mode='auto',guards=false}}end,
  context_provider={call_1_args={recipient='current-person'}}}
 for k,v in pairs(extra or {})do b[k]=v end;return b
end
check(not coordinator:bind(plain('bad-overlap',{overlap=0})),'overlap must be at least 1')
check(not coordinator:bind(plain('bad-overlap',{overlap=1.5})),'overlap must be whole')
assert(coordinator:bind(plain('pair',{overlap=2})))
local other_queue={}
local other=T.open{db=db,now=function()return now end,enqueue=function(job)other_queue[#other_queue+1]=job end}
assert(other:bind(plain('pair',{overlap=2})))
local p1=assert(coordinator:enqueue('pair','p-1','named'))
local p2=assert(other:enqueue('pair','p-2','named'))
local _,full=coordinator:enqueue('pair','p-3','named')
check(full and full.code=='trigger_overlap','third occurrence skipped at overlap=2')
local _,full2=other:enqueue('pair','p-3','named')
check(full2 and full2.code=='trigger_overlap','second scheduler sees the same two slots')
local _,dup=other:enqueue('pair','p-1','named')
check(dup and dup.code=='occurrence_exists','an occurrence cannot be claimed twice')
local before_pair=effects
check(assert(coordinator:execute(p1)):snapshot().status=='succeeded','first slot runs')
check(assert(other:enqueue('pair','p-3','named')),'a finished occurrence frees its slot')
check(assert(other:execute(p2)):snapshot().status=='succeeded' and effects==before_pair+2,'second slot runs once')
check(assert(other:execute(other_queue[#other_queue])):snapshot().status=='succeeded' and effects==before_pair+3,'third runs after a slot freed')
check(coordinator:preview('pair').overlap==2,'preview reports the overlap')

-- BSWARM-100: a claim that is not dispatched within its lease is taken over
-- by another scheduler; the stale executor is fenced and the run happens once.
check(not coordinator:bind(plain('bad-lease',{lease=0})),'lease must be positive')
local queue_a,queue_b={},{}
local sched_a=T.open{db=db,now=function()return now end,enqueue=function(job)queue_a[#queue_a+1]=job end}
local sched_b=T.open{db=db,now=function()return now end,enqueue=function(job)queue_b[#queue_b+1]=job end}
assert(sched_a:bind(plain('leased',{lease=30})));assert(sched_b:bind(plain('leased',{lease=30})))
local takeovers={}
local listener=bog.events.on('workflow:takeover',function(_,event)takeovers[#takeovers+1]=event end)
local stale=assert(sched_a:enqueue('leased','l-1','named'))
local function detail(id,occ)
 for _,o in ipairs(sched_b:status(id).occurrences)do if o.occurrence==occ then return o end end
end
local owner_a=detail('leased','l-1').detail.owner
now=now+20
check(#sched_b:takeover(now)==0,'live lease is not taken over')
check(sched_a:renew(stale),'holder renews its lease')
now=now+40
check(#sched_b:takeover(now-15)==0,'renewal moved the lease forward')
local before_lease=effects
check(sched_b:tick(now)==1 and #queue_b==1,'expired lease is taken over on tick')
check(#sched_a:takeover(now)==0,'a second scheduler cannot take the same lease again')
local row=detail('leased','l-1')
local moved=row.detail.takeovers and row.detail.takeovers[1]
check(row.status=='claimed' and moved and moved.from==owner_a and moved.to==row.detail.owner and moved.to~=owner_a,'takeover records old and new owner')
check(#takeovers==1 and takeovers[1].from==owner_a and takeovers[1].occurrence=='l-1','takeover is emitted as an event')
local _,fenced=sched_a:execute(stale)
check(fenced and fenced.code=='occurrence_superseded' and effects==before_lease,'stale executor is fenced off')
check(not sched_a:renew(stale),'stale executor cannot renew')
check(assert(sched_b:execute(queue_b[1])):snapshot().status=='succeeded' and effects==before_lease+1,'new owner runs the occurrence')
check(detail('leased','l-1').status=='succeeded' and effects==before_lease+1,'the occurrence ran exactly once')
bog.events.off(listener)
-- Without a lease nothing is ever taken over: the default stays explicit recovery.
assert(sched_a:bind(plain('pair',{overlap=2})));assert(sched_b:bind(plain('pair',{overlap=2})))
local held=assert(sched_a:enqueue('pair','p-held','named'))
now=now+100000
check(#sched_b:takeover(now)==0,'bindings without a lease are never taken over')
check(assert(sched_a:execute(held)):snapshot().status=='succeeded','unleased claim still runs')
io.write('workflow_triggers: ',n,' passed\n')
