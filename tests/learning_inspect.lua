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

local function not_dispatched()error('not dispatched here')end
local bench_send=not_dispatched
-- Production qualification resolves the real write adapter (and never calls it).
if not require('capability').resolve('bench.send','1') then
 assert(require('capability').register({id='bench.send',version='1',effect='write'},function(...)return bench_send(...)end))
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
-- BRAIN-36: the outline comes from the syntax tree, so it finds what a line
-- pattern cannot (a renamed context, a call split over lines) and is not
-- fooled by a comment or by another object's method of the same name.
do
 local tree=assert(I.outline([[
local function helper(x) return x end
-- ctx:step("commented out")
return function(c)
  local args=c:resolve('args')
  local other={}
  other:call("not a context")
  local tidy=function(a) return a end
  c:step(
    "one",
    function() return c:call("bench.send",args) end)
  return tidy(helper(args))
end]]))
 local shape={}
 for _,it in ipairs(tree)do shape[#shape+1]=table.concat({it.line,it.end_line,it.depth,it.kind,it.name},' ')end
 check(table.concat(shape,'|')=='1 1 0 function helper|3 12 0 function function(c)|4 4 1 resolve args|7 7 1 function tidy|8 10 1 step one|10 10 2 call bench.send',
  'functions, steps and calls, nested: '..table.concat(shape,'|'))
 check(I.locate(tree,'one').line==8 and I.locate(tree,'call:bench.send').line==10,'a jump by name, or by kind and name')
 check(I.locate(tree,'10').kind=='call' and I.locate(tree,9).name=='one','a jump by line lands on the innermost item')
 check(select(2,I.locate(tree,'2')).code=='outline_not_found','a line outside everything is refused')
 local twice=assert(I.outline("return function(ctx)\n ctx:call('a')\n ctx:call('a')\nend"))
 local hit,why=I.locate(twice,'a')
 check(not hit and why.code=='outline_ambiguous' and why.message:find('line 2',1,true) and why.message:find('line 3',1,true),
  'an ambiguous name lists its lines instead of guessing')
 local none,bad=I.outline('return function(')
 check(not none and bad.code,'source that does not parse has no outline, with a reason')
end
check(src.outline[1].kind=='function' and #src.steps==2,'a stored version carries its outline: '..json.encode(src.outline))
local d=I.compare(r,'followup','1','2')
check(not d.unchanged and d.from=='1' and d.to=='2' and d.costs['2'].verdict=='amortized-negative','versions compare with their costs')
check(I.render(s):find('amortized-negative',1,true) and I.render(s):find('uncertain=',1,true),'the text form carries the same verdicts')

-- BRAIN-36: what each pinned run left behind. why-1 was only admitted, so its
-- evidence is unknown, which must not read as "nothing happened".
local ev=s.runs[1].evidence
check(ev.coverage=='unknown' and #ev.context==0 and #ev.jobs==0,'a run with no evidence is unknown: '..json.encode(ev))
check(I.render(s):find('context: unknown',1,true) and I.render(s):find('delegated job: unknown',1,true),'and the text form says unknown')
do
 local evidence,invoke=require('evidence'),require('invoke')
 local function start(run_id)
  local h=assert(r:start('followup',{run_id=run_id,authority=invoke.context{state={mode='auto',guards=false}},
   context={call_1_args={recipient='private-recipient'}},source_revisions={call_1_args='crm-7'}}))
  return h:resume()
 end
 local function run_of(id)
  for _,run in ipairs(I.summary(r,'followup').runs)do if run.run_id==id then return run end end
 end
 -- A delegating adapter notes the identity before it submits, then returns a receipt.
 local function delegating(state)
  return function(_,execution)
   local e=invoke.correlation();e.kind='bench.delegation'
   e.payload={operation_id=execution.operation_id,remote_run_id='remote-'..state,backend='bench-queue',capability='bench.send'}
   assert(evidence.append(e))
   if state=='lost' then return nil,{status='uncertain',error={code='submission_uncertain'}} end
   return {text='All done'},{status='succeeded',receipt={backend='bench-queue',remote_run_id='remote-'..state,state=state}}
  end
 end
 bench_send=delegating('running')
 local snap=start('job-1')
 check(snap.status=='succeeded','the delegating run finished: '..json.encode(snap.error or {}))
 local run=run_of('job-1');ev=run.evidence
 check(run.physical_runs[1]==snap.id,'the pinned run is tied to the workflow run its evidence is under')
 check(ev.coverage=='observed' and ev.status=='succeeded','a run recorded to its end is observed: '..json.encode(ev))
 local c=ev.context[1]
 check(c and c.key=='call_1_args' and c.status=='resolved' and c.source=='injected' and c.source_revision=='crm-7',
  'the context it resolved, with where it came from: '..json.encode(ev.context))
 check(not json.encode(run):find('private-recipient',1,true),'but not the resolved value')
 check(#ev.jobs==1 and ev.jobs[1].backend=='bench-queue' and ev.jobs[1].remote_id=='remote-running' and ev.jobs[1].state=='running',
  'the delegated job, once: '..json.encode(ev.jobs))
 local shown=I.render(I.summary(r,'followup'))
 check(shown:find('delegated job: backend bench-queue, remote id remote-running, last recorded state running',1,true)
  and shown:find('context call_1_args: resolved from injected, revision crm-7',1,true),'the text form shows both: '..shown)
 -- The submission's answer was lost: the identity is known, its state is not.
 bench_send=delegating('lost');start('job-2')
 ev=run_of('job-2').evidence
 check(#ev.jobs==1 and ev.jobs[1].remote_id=='remote-lost' and ev.jobs[1].state==nil and ev.status=='uncertain',
  'a job whose answer was lost has no invented state: '..json.encode(ev))
 check(table.concat(I.evidence_lines(ev),'\n'):find('remote id remote-lost, last recorded state unknown',1,true),'it reads as unknown')
 -- The link is written before the source runs, so a crash mid-job keeps it.
 local during;bench_send=function()during=run_of('mid-1').evidence;return {text='All done'},{status='succeeded'}end
 start('mid-1')
 check(during and during.coverage=='incomplete' and during.context[1],'a run still going is already traceable: '..json.encode(during or {}))
 -- A fully recorded run that delegated nothing says none, not unknown.
 bench_send=function()return {text='All done'},{status='succeeded'}end
 start('local-1');ev=run_of('local-1').evidence
 check(ev.coverage=='observed' and #ev.jobs==0 and table.concat(I.evidence_lines(ev),'\n'):find('delegated job: none',1,true),
  'no job on a complete record is none: '..json.encode(ev))
 -- A run still going has not said everything yet.
 local half=evidence.id('half-run') -- the suite's store outlives a run
 evidence.append{run_id=half,kind='context.terminal',payload={provenance={key='k',status='resolved'}}}
 ev=I.run_evidence({half})
 check(ev.coverage=='incomplete' and #ev.context==1 and table.concat(I.evidence_lines(ev),'\n'):find('delegated job: unknown',1,true),
  'a run without a recorded end is incomplete: '..json.encode(ev))
 local limited,info=evidence.run_events(snap.id,{'context.terminal','invocation.terminal'},1)
 check(#limited==1 and info.truncated and not info.complete,'a read cut off by its limit is never complete')
 for _,h in ipairs(I.summary(r,'followup').history)do check(h.action~='run','starts are not listed as owner history')end
 bench_send=not_dispatched
end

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
out,code=cli.main({'outline','followup','--project','process-bench','--version','1'})
check(code==0 and out:find('function run',1,true) and out:find('step     observed_call_1',1,true) and out:find('call     bench.send',1,true),'CLI outline: '..out)
out,code=cli.main({'source','followup','--project','process-bench','--version','1','--at','bench.send'})
check(code==0 and not out:find('\n',1,true) and out:find(string.format('%4d C ',call.line),1,true)==1,'CLI --at prints just that call, with its line: '..out)
out,code=cli.main({'source','followup','--project','process-bench','--version','1','--at','nowhere'})
check(code==1 and out:find('nowhere',1,true),'CLI --at refuses a name the source lacks')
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
check(json.encode(json.decode(body).outline)==json.encode(src.outline),'the route hands back the same outline')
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
