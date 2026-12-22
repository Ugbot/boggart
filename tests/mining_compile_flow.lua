-- Source-backed compilation of calls under branches and loops: each observed
-- trace is a different path through one source, and the compiled candidate must
-- make exactly the calls each trace recorded when given that trace's inputs.
local ast,align,workflow=require('mining.ast'),require('mining.align'),require('workflow')
local compile,cap,invoke=require('mining.compile'),require('capability'),require('invoke')
local count=0
local function check(value,message) assert(value,message);count=count+1 end

local flow_source=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 for _,person in ipairs(roster.result) do
  local receipt=ctx:call('flow.notify',{to=person})
  local logged=ctx:call('flow.log',{entry=receipt.result})
  sent[#sent+1]=logged.result
 end
 if #sent==0 then
  local alert=ctx:call('flow.alert',{team=roster.result})
  return {sent=sent,alert=alert.result}
 end
 return {sent=sent}
end}]]

-- calls: list of {name, link={producer=<call position>, output=..., input=...}}.
local function trace(id,source_index,calls,version_of)
 local t={id=id,scope='compile-flow',revision='1',code_hash=source_index.source_hash,events={}}
 local function event(kind,cid,payload)
  t.events[#t.events+1]={event_id=id..':'..(#t.events+1),kind=kind,run_id=id,correlation_id=cid,payload=payload}
 end
 for i,call in ipairs(calls)do
  local version=version_of and version_of(i) or '1'
  event('invocation.start',id..i,{name=call[1],args={historical='historical-value'}})
  event('invocation.admitted',id..i,{descriptor={id=call[1],version=version,target='local',effect='read'}})
  event('invocation.terminal',id..i,{status='succeeded',result={}})
 end
 for i,call in ipairs(calls)do
  if call.link then
   event('observation.dataflow',nil,{source='explicit_annotation',
    links={producer=id..call.link.producer,consumer=id..i,output=call.link.output,input=call.link.input}})
  end
 end
 return t
end
local fi=assert(ast.index(flow_source,'1'))
local function notify_log(at) return {'flow.notify'},{'flow.log',link={producer=at,output='',input='/entry'}} end
local two={{'flow.roster'}};do local n,l=notify_log(2);two[2],two[3]=n,l;n,l=notify_log(4);two[4],two[5]=n,l end
local none={{'flow.roster'},{'flow.alert',link={producer=1,output='',input='/team'}}}
local one={{'flow.roster'}};do local n,l=notify_log(2);one[2],one[3]=n,l end
local observed={two=two,none=none,one=one}

local function compile_traces(source_index,shapes,opts,version_of)
 local traces,indexes={},{}
 for i,shape in ipairs(shapes)do traces[i]=trace('flow-'..i,source_index,shape,version_of);indexes[i]=source_index end
 local alignment=assert(align.compare(traces,indexes))
 local options={ast_indexes=indexes}
 for k,v in pairs(opts or {})do options[k]=v end
 return compile.candidate(alignment,options)
end

local candidate,why=compile_traces(fi,{two,none,one})
check(candidate,'branch and effectful loop compile: '..tostring(why and why.code))
check(candidate.manifest.control_flow=='source_derived','manifest records source-derived call matching')
check(not candidate.source:find('historical',1,true),'no observed values copied into the candidate')
check(candidate.manifest.capabilities['flow.alert']=='1','branch-only call site pinned from the trace that took it')
local derived=false
for _,u in ipairs(candidate.unknowns)do if u.code=='call_sites_matched_by_source_derivation' then derived=true end end
check(derived,'derivation stays an explicit unknown, not a claim of equivalence')
for _,entry in ipairs(candidate.source_map)do
 check(entry.kind=='source_check' or entry.evidence and entry.evidence[1],'every call site cites observed evidence')
end

-- Replay each observed shape on fresh inputs: the same roster size drives the
-- same path, so the candidate's invocations must match the trace exactly.
local made={}
assert(cap.register({id='flow.roster',version='1',effect='read',target='local'},function(args)made[#made+1]='flow.roster';return args.team end))
assert(cap.register({id='flow.notify',version='1',effect='read',target='local'},function(args)made[#made+1]='flow.notify';return 'sent:'..args.to end))
assert(cap.register({id='flow.log',version='1',effect='read',target='local'},function(args)made[#made+1]='flow.log';return 'logged:'..args.entry end))
assert(cap.register({id='flow.alert',version='1',effect='read',target='local'},function(args)made[#made+1]='flow.alert';return #args.team end))
assert(workflow.register{id='compiled-flow',version='1',source=candidate.source,source_hash=candidate.source_hash,capabilities=candidate.manifest.capabilities})
local authority=invoke.context{state={mode='auto',guards=false}}
local teams={two={'Ann','Bo'},none={},one={'Cy'}}
for name,shape in pairs(observed)do
 made={}
 local run=assert(workflow.start('compiled-flow',{authority=authority,context={team=teams[name]}})):snapshot()
 check(run.status=='succeeded','candidate runs the '..name..' path: '..tostring(run.error and run.error.code))
 check(#made==#shape,name..' path makes as many calls as observed')
 for i,call in ipairs(shape)do check(made[i]==call[1],name..' path call '..i..' is '..call[1]) end
 check(#run.invocations==#shape,name..' path invocations recorded by the runtime')
 if name=='two' then check(run.result.sent[2]=='logged:sent:Bo','loop binds each iteration to its own producer') end
 if name=='none' then check(run.result.alert==0,'branch arm runs only when its condition holds') end
end

-- BRAIN-53: the same workflow written as a counted loop. The grammar is the
-- same zero-or-more loop, so the same traces compile, and each roster size
-- replays exactly the calls observed for it.
local counted_source=flow_source:gsub("for _,person in ipairs%(roster.result%) do",
 "for i=1,#roster.result do\n  local person=roster.result[i]")
assert(counted_source~=flow_source)
local ci=assert(ast.index(counted_source,'1'))
local counted,cwhy=compile_traces(ci,{two,none,one})
check(counted,'a counted loop over an effectful call compiles: '..tostring(cwhy and cwhy.code))
check(counted.source:find('for i = 1 , # roster . result do',1,true),'the counted loop is lowered as written')
check(counted.source:find('compiled_loop_limit',1,true),'and carries the iteration limit')
local person_derived=false
for _,b in ipairs(counted.manifest.bindings or {})do
 if b.kind=='source_transformation' and b.producer==1 then person_derived=true end
end
check(person_derived,'the indexed roster entry is labelled as derived from the roster call')
assert(workflow.register{id='compiled-flow-counted',version='1',source=counted.source,source_hash=counted.source_hash,capabilities=counted.manifest.capabilities})
for name,shape in pairs(observed)do
 made={}
 local run=assert(workflow.start('compiled-flow-counted',{authority=authority,context={team=teams[name]}})):snapshot()
 check(run.status=='succeeded','counted candidate runs the '..name..' path: '..tostring(run.error and run.error.code))
 check(#made==#shape,'counted '..name..' path makes as many calls as observed')
 for i,call in ipairs(shape)do check(made[i]==call[1],'counted '..name..' path call '..i..' is '..call[1]) end
 if name=='two' then check(run.result.sent[2]=='logged:sent:Bo','each counted iteration reads its own entry') end
end
-- A literal bound is still a historical value: it must be a parameter, and a
-- parameter inside a loop is a provider resolution the loop cannot repeat.
local fixed=counted_source:gsub('#roster.result','5')
local fixed_index=assert(ast.index(fixed,'1'))
check(select(2,compile_traces(fixed_index,{two,none})).code=='unsafe_literal','a literal loop bound is refused')

-- BRAIN-53: the isolated evaluator must run a loop-call candidate too, not only
-- the workflow runtime. Fresh held-out rosters of sizes the traces never saw
-- (three) must make one notify/log pair per person, and the empty roster the
-- alert arm, so promotion evidence covers the loop rather than one path.
do
 local evaluate=require('learning.evaluate')
 local log={}
 local function adapter(id,result)
  return {id='mock-'..id,revision='1',version='1',isolation='mock',effect='read',
   call=function(args)log[#log+1]=id;return {status='succeeded',result=result(args)}end}
 end
 local rows={}
 for i=1,3 do rows[i]={id='flow-'..i,split='train',trace='flow-'..i} end
 local fresh={{'validation',{'Ann','Bo'}},{'heldout',{'Cy','Di','Ed'}},{'heldout',{}}}
 for i,f in ipairs(fresh)do
  rows[#rows+1]={id='eval-'..i,split=f[1],trace='eval-'..i,context={team=f[2]},applicable=true,mode='fresh',
   evidence_ref='fixture:eval-'..i,expected={size=#f[2]}}
 end
 for _,r in ipairs(rows)do r.scope='compile-flow';r.task=r.id;r.session=r.id;r.variant=r.id end
 local policy={id='flow-policy',revision='1',
  adapters={['flow.roster']=adapter('flow.roster',function(a)return a.team end),
   ['flow.notify']=adapter('flow.notify',function(a)return 'sent:'..a.to end),
   ['flow.log']=adapter('flow.log',function(a)return 'logged:'..a.entry end),
   ['flow.alert']=adapter('flow.alert',function(a)return #a.team end)},
  applicability={id='all',revision='1',check=function()return true end},
  verifiers={{id='one-pair-per-person',revision='1',verify=function(observed,expected)
   local n=0
   for _,call in ipairs(observed.calls)do if call.id=='flow.notify' then n=n+1 end end
   local alerted=observed.calls[#observed.calls].id=='flow.alert'
   return {passed=observed.status=='succeeded' and n==expected.size and #observed.calls==1+2*n+(n==0 and 1 or 0) and alerted==(n==0)}
  end}},
  source_authority={id='fixture',revision='1',check=function()return true,'fixture:authority' end}}
 local report=evaluate.run(candidate,{id='flow-eval',revision='1',examples=rows},policy)
 check(report.coverage.executed==3,'evaluator executes every fresh loop example: '..tostring(report.coverage.executed))
 for _,outcome in ipairs(report.outcomes)do
  check(outcome.observation and outcome.observation.status=='succeeded','isolated loop run succeeds for '..outcome.id..': '..tostring(outcome.observation and outcome.observation.error and outcome.observation.error.code))
  check(outcome.verified,'loop outcome verified for '..outcome.id)
 end
 check(#log==(1+4)+(1+6)+(1+1),'each roster ran the loop body once per person in isolation: '..#log)
end

local function refused(result,err,code)
 check(result==nil and err and err.code==code,'refusal '..code..' got '..tostring(err and err.code))
end
-- A log entry annotated as reading the first iteration's notify is not what the
-- source's loop-scoped local can reach.
local stale={{'flow.roster'}};do local n,l=notify_log(2);stale[2],stale[3]=n,l;n,l=notify_log(2);stale[4],stale[5]=n,l end
refused(nil,select(2,compile_traces(fi,{stale,none})),'binding_evidence_required')
refused(nil,select(2,compile_traces(fi,{two,one})),'unobserved_call_site')
refused(nil,select(2,compile_traces(fi,{{{'flow.notify'},{'flow.roster'}},none})),'source_correspondence_required')
refused(nil,select(2,compile_traces(fi,{two,none},nil,function(i)return i==4 and '2' or '1' end)),'capability_evidence_required')

local ambiguous_source=[[return {run=function(ctx)
 local flag=ctx:resolve('flag')
 if flag then
  local early=ctx:call('flow.roster',{})
 end
 if not flag then
  local late=ctx:call('flow.roster',{})
 end
 return flag
end}]]
local ai=assert(ast.index(ambiguous_source,'1'))
-- One observed call could have come from either optional site.
refused(nil,select(2,compile_traces(ai,{{{'flow.roster'}},{{'flow.roster'}}})),'ambiguous_source_correspondence')

local function source_refusal(source,code)
 local index=assert(ast.index(source,'1'))
 refused(nil,select(2,compile_traces(index,{two,none})),code)
end
source_refusal(flow_source:gsub("local sent={}","local sent={}\n local helper=function(x) return x end"),'unsupported_closure')
source_refusal(flow_source:gsub("local receipt=ctx:call%('flow.notify',{to=person}%)","local receipt=ctx:call('flow.notify',{to=ctx:resolve('who')})"),'effectful_loop_unsupported')
source_refusal(flow_source:gsub("for _,person in ipairs%(roster.result%) do","while true do local person=1"),'unsupported_syntax')
print('mining_compile_flow: '..count..' checks passed')
