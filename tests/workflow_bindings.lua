-- BRAIN-35: declared workflow bindings (lua/workflow_bindings.lua). A person
-- declares names and timing; the host binds them against the project's open
-- learning registry and the declaring client's own authority, keeps the
-- declaration, and rebinds it after a restart. Nothing a client sends can
-- stand in for the registry or the authority.
package.path='lua/?.lua;lua/?/init.lua;'..package.path
local n=0
local function check(v,m)assert(v,m);n=n+1 end
local json=require('json')
local fixture=dofile('tests/fixtures/process_bench/followup.lua')
local path=os.tmpname()
local db=assert(require('db').open(path))

local real_get,real_set=bog.store.kv_get,bog.store.kv_set
local kv={}
bog.store.kv_get=function(k)return kv[k] end
bog.store.kv_set=function(k,v)kv[k]=v end

local registry=assert(require('learning.registry').open{db=db,project='bind-bench',validate=function()return true,'fixture:authority'end,
 qualification={id='fixture',revision='1',check=function()return true,'fixture:runtime'end,
 profiles={['replay-v1']=function(candidate,report,phase,ctx) return ctx.options.execution_profile=='replay-v1','fixture:replay-v1' end}}})
local sent={}
if not require('capability').resolve('bench.send','1') then
 assert(require('capability').register({id='bench.send',version='1',effect='write',revision='fixture-send-v1'},
  function(args)sent[#sent+1]=args.recipient;return {recipient=args.recipient,text='All done'}end))
end
assert(registry:register('followup','1',fixture.candidate(false)))
local report=assert(registry:evaluate('followup','1',fixture.dataset(false),fixture.policy()))
fixture.qualify(registry,'followup','1')
assert(registry:activate('followup','1',report,{expected_generation=0}))

local T=require('triggers')
T.configure_workflows{db=db}
local A=require('trigger_authority')
A.register('client:wide',{mode='auto',guards=false})
A.register('client:narrow',{mode='auto',guards=false,policy_scopes={{id='narrow',revision=1,capabilities={allow={'bench.read'}}}}})
local W=require('workflow_bindings')

local spec={id='followups',workflow='followup',project='bind-bench',schedule={every=60},timezone='UTC',
 context={call_1_args={recipient='declared-person'}},authority_binding='client:wide'}

-- refusals leave nothing behind for restore to retry
local _,why=W.declare{workflow='followup',project='nowhere',schedule={every=60},authority_binding='client:wide'}
check(why and why.code=='learning_registry_unavailable','a project with no open registry is refused')
_,why=W.declare{workflow='followup',project='bind-bench',schedule={cron='not a cron'},timezone='UTC',authority_binding='client:wide'}
check(why and why.code:find('schedule',1,true),'a malformed schedule is refused: '..tostring(why and why.code))
_,why=W.declare{workflow='followup',project='bind-bench',authority_binding='client:wide'}
check(why and why.code=='binding_occasion_required','a binding needs a schedule or a hook')
_,why=W.declare{workflow='followup',project='bind-bench',schedule={every=60},authority_binding='client:gone'}
check(why and why.code=='trigger_authority_unavailable','an unknown authority binding is refused')
_,why=W.declare{workflow='followup',project='bind-bench',schedule={every=60},authority_binding='client:wide',
 context={call_1_args=function()return {recipient='x'}end}}
check(why and why.code=='binding_context_invalid','a provider function is not plain context')
check(#W.list()==0,'nothing refused was stored')

-- a declaration binds, and only its plain fields are kept
local forged={};for k,v in pairs(spec)do forged[k]=v end
forged.registry={start=function()error('a client registry must never be used')end}
forged.authority=function()error('a client authority must never be used')end
local d=assert(W.declare(forged))
check(d.registry==nil and d.authority==nil,'registry and authority are dropped from the declaration')
local stored=json.decode(kv['workflow.bindings'])
check(stored.followups and stored.followups.registry==nil and stored.followups.workflow=='followup','the stored declaration is names and timing only')
local h=assert(T.run('followups','named','named-1'))
check(h:snapshot().status=='succeeded' and sent[#sent]=='declared-person','a declared binding runs the active version with its declared inputs')

-- a narrow client's binding runs as narrowly as the client
assert(W.declare{id='narrowed',workflow='followup',project='bind-bench',schedule={every=60},timezone='UTC',
 context={call_1_args={recipient='narrow-person'}},authority_binding='client:narrow'})
local before=#sent
local nh=assert(T.run('narrowed','named','narrow-1'))
check(nh:snapshot().status~='succeeded' and #sent==before,'a narrow client cannot declare its way to a write')

-- restart: persisted rows grant nothing until the host rebinds the declarations
T.configure_workflows{db=db}
check(T.workflows:status('followups').available==false,'after a restart the binding is unavailable')
local r=W.restore()
check(#r.bound==2 and #r.unavailable==0,'restore rebinds every declaration: '..json.encode(r))
local h2=assert(T.run('followups','button','button-1'))
check(h2:snapshot().status=='succeeded' and h2:snapshot().workflow.version==h:snapshot().workflow.version,'the rebound binding pins the same version')

-- a declaration whose registry is gone stays unavailable and is named
kv['workflow.bindings']=json.encode{followups=stored.followups,orphan={id='orphan',workflow='followup',project='closed',
 schedule={every=60},timezone='UTC',authority_binding='client:wide'}}
r=W.restore()
check(#r.unavailable==1 and r.unavailable[1].id=='orphan' and r.unavailable[1].code=='learning_registry_unavailable','a missing registry is reported, not skipped')

-- forget pauses the binding and stops it coming back
assert(W.forget('followups'))
check(not T.run('followups','named','after-forget'),'a forgotten binding admits nothing')
check(not json.decode(kv['workflow.bindings']).followups,'and is not rebound at the next start')
check(select(2,W.forget('followups')).code=='binding_missing','forgetting twice says so')

-- missed runs: a declared binding keeps its policy. Ten intervals late, `once`
-- coalesces them into one occurrence (the first missed one); `skip` drops them
-- and moves on, and both resume on the original phase.
do
 local now=1800000000
 local queue={}
 T.workflows=require('workflow_triggers').open{db=db,now=function()return now end,enqueue=function(job)queue[#queue+1]=job end}
 assert(W.declare{id='late-once',workflow='followup',project='bind-bench',schedule={every=60},timezone='UTC',misfire='once',
  overlap=2,context={call_1_args={recipient='late'}},authority_binding='client:wide'})
 assert(W.declare{id='late-skip',workflow='followup',project='bind-bench',schedule={every=60},timezone='UTC',misfire='skip',
  overlap=2,context={call_1_args={recipient='late'}},authority_binding='client:wide'})
 local first=T.workflows:status('late-once').next_at
 now=first+600
 check(T.workflows:tick(now)==1 and #queue==1,'ten missed intervals: once queues one occurrence, skip none')
 check(T.workflows:status('late-once').next_at==first+660 and T.workflows:status('late-skip').next_at==first+660,
  'both resume on the original phase')
 now=first+660
 check(T.workflows:tick(now)==2,'an on-time occasion fires under either policy')
 assert(W.forget('late-once'));assert(W.forget('late-skip'))
end

-- the control routes are there and refuse before serve binds a client
local S=require('control')
local function route(method,p)
 for _,rt in ipairs(S.routes)do if rt.method==method and p:match(rt.pattern) then return rt end end
end
check(route('POST','/workflows') and route('DELETE','/workflows/followups'),'POST and DELETE /workflows exist')
local st=route('POST','/workflows').fn({method='POST',path='/workflows',body=json.encode(spec),query=''})
check(st==503,'no client binding, no declaration')

bog.store.kv_get,bog.store.kv_set=real_get,real_set
pcall(db.close,db);os.remove(path)
print('workflow_bindings: '..n..' checks passed')
