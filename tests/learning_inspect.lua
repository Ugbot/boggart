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

-- The cost table explains the headline total: each side's component rows add
-- up to the total the summary shows, and nothing unpriced reads as zero.
for v,report in pairs({['1']=saving,['2']=negative,['3']=uncertain})do
 local b=by[v].breakdown
 local sum={candidate=0,baseline=0}
 for _,row in ipairs(b.rows)do
  sum.candidate=sum.candidate+(row.candidate or 0);sum.baseline=sum.baseline+(row.baseline or 0)
 end
 check(b.totals.candidate==by[v].costs.total_cost and sum.candidate==b.totals.candidate,
  'v'..v..' cost rows add up to the displayed total: '..json.encode(b))
 check(sum.baseline==report.costs.baseline.total_known,'v'..v..' baseline rows add up too')
end
local synth;for _,row in ipairs(by['2'].breakdown.rows)do if row.component=='synthesis' then synth=row end end
check(synth and synth.candidate==1000 and synth.kind=='learning','the dear learning component is the row that shows it')
-- Per example: why it ran or did not, and what came of it.
local ex=by['3'].examples
local unsure_ex;for _,e in ipairs(ex)do if e.status=='uncertain' then unsure_ex=e end end
check(#ex>0 and unsure_ex and not unsure_ex.verified and unsure_ex.reason:find('unknown',1,true),
 'an uncertain remote effect is named per example: '..json.encode(ex))
local declined;for _,e in ipairs(by['1'].examples)do if not e.selected then declined=e end end
check(not declined or declined.reason:find('applicability',1,true),'a declined example says the applicability check declined it')
check(I.render(s):find('synthesis',1,true) and I.render(s):find('example ',1,true),'the text form carries the cost table and examples')

-- `boggart learning`: the same rendering from a shell, and the owner actions.
local cli=require('learning.cli')
local out,code=cli.main({'show','followup','--project','process-bench'})
check(code==0 and out==I.render(I.summary(r,'followup')),'CLI show is the shared rendering')
out,code=cli.main({'list'})
check(code==0 and out:find('followup',1,true) and out:find('amortized-negative',1,true),'CLI list: '..out)
out,code=cli.main({'source','followup','--project','process-bench','--version','1'})
check(code==0 and out:find(' S ',1,true) and out:find(' C ',1,true),'CLI source marks step and call lines: '..out)
out,code=cli.main({'mode','followup','sideways','--project','process-bench'})
check(code==1 and out:find('refused',1,true),'CLI refuses an unknown mode with exit 1: '..out)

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
check(S.mode_changing({method='POST',path='/learning/process-bench/qualbench/qualify',body='{}'}),'qualify widens: scoped clients refused')

-- BRAIN-52: production qualification from the route, by a host-registered plan.
do
 assert(r:register('qualbench','1',fixture.candidate(false)))
 local rep=assert(r:evaluate('qualbench','1',fixture.dataset(false),fixture.policy()))
 local _,why=r:activate('qualbench','1',rep,{expected_generation=0})
 check(why and why.code=='production_qualification_missing','an unqualified version cannot be activated')
 st,body=call('POST','/learning/process-bench/qualbench/qualify',{version='1',plan='bench'})
 check(st==404 and body:find('qualification_plan_unavailable',1,true),'an unregistered plan is a 404: '..tostring(body))
 check(call('POST','/learning/process-bench/qualbench/qualify',{plan='bench'})==400,'a version is required')
 -- a plan whose case expects the wrong outcome: the failed record is kept and still refuses
 I.register_plan('process-bench','qualbench','strict',function()
  local plan=fixture.qualification(false);plan.cases[1].expect.calls={'bench.other'};return plan end)
 st,body=call('POST','/learning/process-bench/qualbench/qualify',{version='1',plan='strict'})
 check(st==200 and json.decode(body).qualification.qualified==false,'a failing plan returns its record: '..body)
 _,why=r:activate('qualbench','1',rep,{expected_generation=0})
 check(why and why.code=='production_qualification_failed','a failed record still refuses activation: '..tostring(why and why.code))
 I.register_plan('process-bench','qualbench','bench',function(version,reg)
  check(version=='1' and reg==r,'the factory is told the version and registry')
  return (fixture.qualification(false)) end)
 check(table.concat(I.plans('process-bench','qualbench'),',')=='bench,strict','plans are listed by name')
 st,body=call('POST','/learning/process-bench/qualbench/qualify',{version='1',plan='bench',
  authority='forged',doubles={['bench.send']='forged'}})
 local rec=json.decode(body).qualification
 check(st==200 and rec.qualified==true,'a registered plan qualifies the version: '..body)
 -- the real bench.send in this suite raises if dispatched; the record shows the double took the write
 check(rec.capabilities['bench.send'].double.id=='recording-send' and rec.cases[1].calls[1].double==true,'the write went to the plan double, not the real adapter: '..body)
 local qs=I.summary(r,'qualbench')
 check(qs.versions[1].qualification and qs.versions[1].qualification.qualified==true and qs.plans[1]=='bench','the summary shows the record and the plans')
 check(I.render(qs):find('qualification passed',1,true),'and so does the text form')
 check(r:activate('qualbench','1',rep,{expected_generation=0}),'the qualified version activates')
 st,body=call('POST','/learning/process-bench/qualbench/qualify',{version='1',plan='bench'})
 check(st==409 and body:find('qualification_immutable',1,true),'an active version keeps the record it was activated on: '..body)
 I.unregister_plan('process-bench','qualbench','strict')
end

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

-- Last: opening a registry for a project that has none leaves one open.
local out2,code2=cli.main({'show','followup','--project','nowhere-cli'})
check(code2==1 and out2:find('no workflow',1,true),'CLI: a workflow the project lacks is an error: '..out2)

pcall(db.close,db);os.remove(path)
print('learning_inspect: '..count..' checks passed')
