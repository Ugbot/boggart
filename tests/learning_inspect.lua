-- BRAIN-36: the read model and owner actions behind the Library's Workflows
-- section and the /learning control routes. Both surfaces render from
-- learning/inspect.lua, so this checks the numbers once and then checks that
-- the route hands back the same numbers, for a version that saves, one that is
-- amortized-negative and one whose remote effect is uncertain.
package.path='lua/?.lua;lua/?/init.lua;'..package.path
local registry=require('learning.registry')
local I=require('learning.inspect')
local json=require('json')
local fixture=dofile('tests/fixtures/process_bench/followup.lua')
local count=0
local function check(v,m)assert(v,m);count=count+1 end

local path=os.tmpname();local db=assert(require('db').open(path))
local r=assert(registry.open{db=db,project='process-bench',revisions={policy='1'},validate=function()return true,'fixture:owner'end,
 qualification={id='fixture',revision='1',check=function()return true,'fixture:runtime'end}})
check(registry.find('process-bench')==r,'an opened registry is findable by project')

-- Production qualification resolves the real write adapter (and never calls it).
if not require('capability').resolve('bench.send','1') then
 assert(require('capability').register({id='bench.send',version='1',effect='write'},function()error('not dispatched in this suite')end))
end
local function add(version,dataset,policy)
 local c=fixture.candidate(false);c.source=c.source..'\n-- version '..version;c.source_hash=require('workflow').hash(c.source)
 assert(r:register('followup',version,c))
 local report=assert(r:evaluate('followup',version,dataset or fixture.dataset(false),policy or fixture.policy()))
 fixture.qualify(r,'followup',version)
 return report
end
local saving=add('1')
assert(r:activate('followup','1',saving,{expected_generation=0}))
-- Learning cost far beyond what ten tasks can repay: amortized-negative.
local dear=fixture.dataset(false);dear.costs.candidate.synthesis=1000
local negative=add('2',dear)
check(negative.eligibility,'an expensive but correct candidate is still eligible')
assert(r:activate('followup','2',negative,{expected_generation=1}))
-- The remote send answers "uncertain": nothing about it may count as saved.
local unsure=fixture.policy()
unsure.adapters['bench.send'].call=function()return {status='uncertain'}end
local uncertain=add('3',nil,unsure)
check(not uncertain.eligibility,'an uncertain effect is not eligible')

assert(r:resolve('followup',{run_id='why-1'}))

local s=I.summary(r,'followup')
check(s.head.version=='2' and s.head.previous=='1' and s.head.generation==2,'head, previous and generation shown')
check(s.mode=='auto','mode shown')
local by={};for _,v in ipairs(s.versions)do by[v.version]=v end
check(by['2'].active and not by['1'].active,'the active version is marked')
-- displayed_total_cost == evaluation.total_cost, for every version
for v,report in pairs({['1']=saving,['2']=negative,['3']=uncertain})do
 check(by[v].costs.total_cost==report.costs.candidate.total_known,'v'..v..' displays the evaluation total cost')
end
check(by['1'].costs.verdict=='saving' and by['1'].costs.saved>0,'v1 saves: '..json.encode(by['1'].costs))
check(by['1'].costs.saved==(saving.costs.baseline.per_task-saving.costs.candidate.per_task)*by['1'].costs.outcomes.verified-saving.costs.candidate.learning_known,
 'saved = per-task savings on verified outcomes, net of learning cost')
check(by['2'].costs.verdict=='amortized-negative','v2 is amortized-negative: '..by['2'].costs.verdict)
local u=by['3'].costs
check(u.outcomes.uncertain>0 and u.outcomes.verified==0,'uncertain outcomes are counted apart: '..json.encode(u.outcomes))
check(u.verdict~='saving' and u.saved<=0,'an uncertain effect is never counted as saved work')
check(s.runs[1] and s.runs[1].run_id=='why-1' and s.runs[1].version=='2','why it ran: the run and the version it pinned')
local act;for _,h in ipairs(s.history)do if h.action=='activate' and h.version=='2' then act=h end end
check(act and act.authority=='fixture:owner','the activation that made it current carries its authority')

local src=I.source(r,'followup','1')
local step,call;for _,st in ipairs(src.steps)do if st.kind=='step' then step=st elseif st.kind=='call' then call=st end end
check(step and step.name=='observed_call_1' and call and call.name=='bench.send','the source step and its call are located: '..json.encode(src.steps))
local lines={};for l in (src.source..'\n'):gmatch('(.-)\n')do lines[#lines+1]=l end
check(lines[step.line]:find('ctx:step',1,true) and lines[call.line]:find('ctx:call("bench.send"',1,true) and call.line>step.line,'at the lines that make them')
local d=I.compare(r,'followup','1','2')
check(not d.unchanged and d.from=='1' and d.to=='2' and d.costs['2'].verdict=='amortized-negative','versions compare with their costs')
check(I.render(s):find('amortized-negative',1,true) and I.render(s):find('uncertain=',1,true),'the text form carries the same verdicts')

-- The control routes: same numbers, and actions without touching SQLite.
local S=require('control')
local function call(method,p,body,query)
 for _,route in ipairs(S.routes)do
  if route.method==method then
   local caps={p:match(route.pattern)}
   if caps[1]~=nil then
    local req={method=method,path=p,body=body and json.encode(body) or '',query=query or ''}
    local status,out=route.fn(req,table.unpack(caps))
    return status,out
   end
  end
 end
 error('no route '..method..' '..p)
end
local st,body=call('GET','/learning')
local listed;for _,w in ipairs(json.decode(body).workflows)do if w.id=='followup' then listed=w end end
check(st==200 and listed and listed.active=='2' and listed.verdict=='amortized-negative' and listed.total_cost==negative.costs.candidate.total_known,'GET /learning agrees: '..body)
st,body=call('GET','/learning/process-bench/followup')
local remote=json.decode(body)
check(st==200 and remote.head.version=='2','GET one workflow')
for _,v in ipairs(remote.versions)do
 check(v.costs.total_cost==by[v.version].costs.total_cost and v.costs.verdict==by[v.version].costs.verdict,'CLI and Studio agree on v'..v.version)
end
st,body=call('GET','/learning/process-bench/followup',nil,'format=text')
check(st==200 and body==I.render(I.summary(r,'followup')),'text format is the shared rendering')
st,body=call('GET','/learning/process-bench/followup/source',nil,'version=1')
check(st==200 and #json.decode(body).steps==2,'source route: '..tostring(st)..' '..tostring(body))
st,body=call('GET','/learning/process-bench/followup/source',nil,'compare=1&version=2')
check(st==200 and json.decode(body).from=='1','compare route')
check(call('GET','/learning/nowhere/followup')==404,'an unknown project is a 404')

check(S.mode_changing({method='POST',path='/learning/process-bench/followup/rollback',body=''}),'rollback widens: scoped clients refused')
check(S.mode_changing({method='POST',path='/learning/process-bench/followup/mode',body='{"mode":"auto"}'}),'mode=auto widens')
check(not S.mode_changing({method='POST',path='/learning/process-bench/followup/mode',body='{"mode":"off"}'}),'mode=off narrows')
check(not S.mode_changing({method='POST',path='/learning/process-bench/followup/disable',body='{"version":"2"}'}),'disable narrows')

st,body=call('POST','/learning/process-bench/followup/rollback',{})
check(st==200 and json.decode(body).action=='rollback','roll back to the previous version: '..body)
check(r:head('followup').version=='1' and r:head('followup').generation==3,'the pointer moved back, with a new generation')
check(r:resolve('followup',{run_id='why-1'}).version=='2','a run already pinned keeps its version')
check(r:resolve('followup',{run_id='after-rollback'}).version=='1','new runs use the rolled-back version')
st=call('POST','/learning/process-bench/followup/rollback',{version='3'})
check(st==409,'an ineligible version cannot be rolled back to')

st,body=call('POST','/learning/process-bench/followup/mode',{mode='review'})
check(st==200 and I.summary(r,'followup').mode=='review','mode set to review')
check(call('POST','/learning/process-bench/followup/mode',{mode='sideways'})==409,'an unknown mode is refused')

st,body=call('POST','/learning/process-bench/followup/disable',{version='1'})
check(st==200,'disable the active version')
local blocked,why=r:resolve('followup',{run_id='after-disable'})
check(not blocked and why.code=='version_blocked','a disabled version admits no new run')
check(I.summary(r,'followup').versions[1].state=='disabled','and the summary says so')

pcall(db.close,db);os.remove(path)
print('learning_inspect: '..count..' checks passed')
