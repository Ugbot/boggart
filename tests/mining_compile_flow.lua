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
-- A closure that escapes as a value could run anywhere, so it is refused.
source_refusal(flow_source:gsub("return {sent=sent}\n","return {sent=sent,later=function(x) return x end}\n"),'unsupported_closure')
source_refusal(flow_source:gsub("local logged=ctx:call","ctx:observe('dataflow',nil,{site='loop'})\n  local logged=ctx:call"),'effectful_loop_unsupported')
source_refusal(flow_source:gsub("local sent={}","local sent={}\n goto skip\n ::skip::"),'unsupported_syntax')

-- Replays a compiled candidate for each named roster shape and checks it makes
-- exactly the observed calls; returns the snapshots for extra checks.
local function replay(id,result,shapes,extra_context)
 assert(workflow.register{id=id,version='1',source=result.source,source_hash=result.source_hash,capabilities=result.manifest.capabilities})
 local runs={}
 for name,shape in pairs(shapes)do
  made={}
  local context={team=teams[name]}
  for k,v in pairs(extra_context or {})do context[k]=v end
  local run=assert(workflow.start(id,{authority=authority,context=context})):snapshot()
  check(run.status=='succeeded',id..' runs the '..name..' path: '..tostring(run.error and run.error.code))
  check(#made==#shape,id..' '..name..' path makes as many calls as observed: '..#made)
  for i,call in ipairs(shape)do check(made[i]==call[1],id..' '..name..' path call '..i..' is '..call[1]) end
  runs[name]=run
 end
 return runs
end
local function has_unknown(result,code)
 for _,u in ipairs(result.unknowns)do if u.code==code then return u end end
end

-- BRAIN-53: a while loop is the same zero-or-more grammar. The roster written
-- as `while #sent<#roster.result` compiles from the same traces and replays.
local while_source=flow_source:gsub("for _,person in ipairs%(roster.result%) do",
 "while #sent<#roster.result do\n  local person=roster.result[#sent+1]")
assert(while_source~=flow_source)
local wi=assert(ast.index(while_source,'1'))
local wc,wwhy=compile_traces(wi,{two,none,one})
check(wc,'a while loop over effectful calls compiles: '..tostring(wwhy and wwhy.code))
check(wc.source:find('while # sent < # roster . result do',1,true),'the while loop is lowered as written')
check(wc.source:find('compiled_loop_limit',1,true),'and carries the iteration limit')
-- notify reads roster.result[#sent+1], and sent is written by the later log
-- site: that is the previous iteration's value, not a forward reference.
local carried=false
for _,b in ipairs(wc.manifest.bindings)do if b.consumer==2 and b.producer==3 and b.loop_carried then carried=true end end
check(carried,'a later site read through the loop is labelled loop_carried')
local while_runs=replay('compiled-flow-while',wc,observed)
check(while_runs.two.result.sent[2]=='logged:sent:Bo','each while iteration reads its own entry')
-- A while loop takes no fixed bound either.
local while_fixed=while_source:gsub('#sent<#roster.result','#sent<5')
refused(nil,select(2,compile_traces(assert(ast.index(while_fixed,'1')),{two,none})),'unsafe_literal')

-- BRAIN-53: a repeat loop runs its body at least once, so traces of one and two
-- iterations derive and an empty-roster trace (no loop call) does not.
local repeat_source=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 repeat
  local receipt=ctx:call('flow.notify',{to=roster.result[#sent+1]})
  local logged=ctx:call('flow.log',{entry=receipt.result})
  sent[#sent+1]=logged.result
 until #sent>=#roster.result
 return {sent=sent}
end}]]
local ri=assert(ast.index(repeat_source,'1'))
local rc,rwhy=compile_traces(ri,{two,one})
check(rc,'a repeat loop over effectful calls compiles: '..tostring(rwhy and rwhy.code))
check(rc.source:find('until # sent >= # roster . result',1,true),'the repeat loop is lowered as written')
local repeat_runs=replay('compiled-flow-repeat',rc,{two=two,one=one})
check(repeat_runs.two.result.sent[2]=='logged:sent:Bo','each repeat iteration reads its own entry')
refused(nil,select(2,compile_traces(ri,{two,none})),'source_correspondence_required')

-- BRAIN-53: a resolution inside a loop compiles to a per-run memo, so however
-- many iterations run, the key is resolved once.
local resolve_source=flow_source:gsub("ctx:call%('flow.notify',{to=person}%)","ctx:call('flow.notify',{to=person,via=ctx:resolve('channel')})")
assert(resolve_source~=flow_source)
local rsi=assert(ast.index(resolve_source,'1'))
local rsc,rswhy=compile_traces(rsi,{two,none,one})
check(rsc,'a resolution inside a loop compiles: '..tostring(rswhy and rswhy.code))
check(rsc.source:find('_compiled_resolve("channel")',1,true),'the loop resolution goes through the memo')
check(rsc.source:find('ctx : resolve ( "team" )',1,true),'a resolution outside loops is left as written')
check(has_unknown(rsc,'loop_resolution_once_per_run'),'the once-per-run resolution is an explicit unknown')
local channel_required=false
for _,r in ipairs(rsc.required_context)do if r.key=='channel' then channel_required=true end end
check(channel_required,'the loop key is still required context')
local resolve_runs=replay('compiled-flow-resolve',rsc,observed,{channel='email'})
local function resolutions(run,key)
 local n=0
 for _,r in ipairs(run.resolutions)do if r.provenance and r.provenance.key==key then n=n+1 end end
 return n
end
check(resolutions(resolve_runs.two,'channel')==1,'two iterations resolve the loop key once: '..resolutions(resolve_runs.two,'channel'))
check(resolutions(resolve_runs.none,'channel')==0,'zero iterations never resolve it')

-- BRAIN-53: an arm no trace took may still compile when another site observed
-- the same capability ID: it borrows that contract and says so.
local borrow_source=flow_source:gsub("local alert=ctx:call%('flow.alert',{team=roster.result}%)\n  return {sent=sent,alert=alert.result}",
 "local alert=ctx:call('flow.log',{entry=#sent})\n  return {sent=sent,alert=alert.result}")
assert(borrow_source~=flow_source)
local bi=assert(ast.index(borrow_source,'1'))
local bc,bwhy=compile_traces(bi,{two,one})
check(bc,'an unobserved arm calling an observed capability compiles: '..tostring(bwhy and bwhy.code))
local borrowed=has_unknown(bc,'unobserved_call_site_pinned_by_capability')
check(borrowed and borrowed.capability=='flow.log' and borrowed.call==4 and borrowed.from_call==3,'the borrowed pin is an explicit unknown naming its source site')
local borrowed_map=false
for _,entry in ipairs(bc.source_map)do
 if entry.call==4 then borrowed_map=entry.observation=='call_site_unobserved_contract_borrowed' and entry.evidence.borrowed_from_call==3 end
end
check(borrowed_map,'the source map marks the unobserved site and the evidence it borrowed')
local borrow_runs=replay('compiled-flow-borrow',bc,{two=two,one=one,none={{'flow.roster'},{'flow.log'}}})
check(borrow_runs.none.result.alert=='logged:0','the unobserved arm runs on the input that takes it')

-- BRAIN-53: a break after a call ends the loop mid-body. A roster paged until
-- someone cannot be reached leaves a trace whose last iteration has a page but
-- no log; only the derivation that takes the break explains it, and the
-- candidate stops at the same person on fresh rosters.
local break_source=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 for _,person in ipairs(roster.result) do
  local paged=ctx:call('flow.page',{to=person})
  if not paged.result then break end
  local logged=ctx:call('flow.log',{entry=person})
  sent[#sent+1]=logged.result
 end
 return {sent=sent}
end}]]
local bki=assert(ast.index(break_source,'1'))
local all={{'flow.roster'},{'flow.page'},{'flow.log'},{'flow.page'},{'flow.log'}}
local stopped={{'flow.roster'},{'flow.page'},{'flow.log'},{'flow.page'}}
local first={{'flow.roster'},{'flow.page'}}
local empty={{'flow.roster'}}
local bkc,bkwhy=compile_traces(bki,{all,stopped,first,empty})
check(bkc,'a loop with a break after a call compiles: '..tostring(bkwhy and bkwhy.code))
check(bkc.manifest.control_flow=='source_derived','the break loop is matched by source derivation')
check(bkc.source:find('then break end',1,true),'the break is lowered as written')
check(bkc.source:find('compiled_loop_limit',1,true),'and the loop keeps its iteration limit')
assert(cap.register({id='flow.page',version='1',effect='read',target='local'},function(args)made[#made+1]='flow.page';return args.to~='Bo' end))
teams.all,teams.stopped,teams.first,teams.empty={'Ann','Cy'},{'Ann','Bo','Cy'},{'Bo','Ann'},{}
local break_runs=replay('compiled-flow-break',bkc,{all=all,stopped=stopped,first=first,empty=empty})
check(#break_runs.stopped.result.sent==1 and break_runs.stopped.result.sent[1]=='logged:Ann','the break stops before logging the unreachable person and never pages the rest')
check(#break_runs.all.result.sent==2,'a roster everyone answers runs every iteration')
-- Without the break no derivation ends an iteration after the page alone.
local nobreak=assert(ast.index(break_source:gsub('if not paged.result then break end',''),'1'))
refused(nil,select(2,compile_traces(nobreak,{all,stopped})),'source_correspondence_required')
-- A break inside a repeat ends it after the mandatory first iteration too.
local repeat_break=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 repeat
  local paged=ctx:call('flow.page',{to=roster.result[#sent+1]})
  if not paged.result then break end
  local logged=ctx:call('flow.log',{entry=roster.result[#sent+1]})
  sent[#sent+1]=logged.result
 until #sent>=#roster.result
 return {sent=sent}
end}]]
local rbc,rbwhy=compile_traces(assert(ast.index(repeat_break,'1')),{all,stopped,first})
check(rbc,'a repeat with a break compiles: '..tostring(rbwhy and rbwhy.code))
replay('compiled-flow-repeat-break',rbc,{all=all,stopped=stopped,first=first})
-- sent is only written past the break, so each page argument that reads it
-- depends on the previous page's outcome as well as the log that filled it.
local guarded=false
for _,b in ipairs(rbc.manifest.bindings)do if b.consumer==2 and b.producer==2 and b.loop_carried then guarded=true end end
check(guarded,'a write past a break depends on the predicate guarding the break')
-- A return before the end ends the run where it stands. A guard clause ahead of
-- the last call leaves a trace without that call, and the candidate returns at
-- the same point on replay.
local return_source=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 for _,person in ipairs(roster.result) do
  local paged=ctx:call('flow.page',{to=person})
  if not paged.result then return {sent=sent,stopped=person} end
  sent[#sent+1]=person
 end
 if #sent==0 then return {sent=sent} end
 local logged=ctx:call('flow.log',{entry=sent[#sent]})
 return {sent=sent,logged=logged.result}
end}]]
local rei=assert(ast.index(return_source,'1'))
local r_all={{'flow.roster'},{'flow.page'},{'flow.page'},{'flow.log'}}
local r_stopped={{'flow.roster'},{'flow.page'},{'flow.page'}}
local rec,rewhy=compile_traces(rei,{r_all,r_stopped,empty})
check(rec,'a source with early returns compiles: '..tostring(rewhy and rewhy.code))
check(rec.manifest.control_flow=='source_derived','the returns are matched by source derivation')
local early_runs=replay('compiled-flow-return',rec,{all=r_all,stopped=r_stopped,empty=empty})
check(early_runs.stopped.result.stopped=='Bo' and #early_runs.stopped.result.sent==1,'a return in the loop ends the run at the same person')
check(early_runs.empty.result.logged==nil,'the guard clause returns before the last call')
check(#early_runs.all.result.sent==2 and early_runs.all.result.logged,'and everyone answering runs to the end')
-- What is logged was only written past the return, so it depends on the page that decides it.
local return_guarded=false
for _,b in ipairs(rec.manifest.bindings)do if b.consumer==3 and b.producer==2 then return_guarded=true end end
check(return_guarded,'a write past a return depends on the predicate guarding it')
-- Without the guard clause only the return in the loop can end a run before the
-- last call, so a run that paged nobody has no derivation; without either, nor
-- has one that ends after a page.
local function without(source,text)
 local from,to=assert(source:find(text,1,true))
 return source:sub(1,from-1)..source:sub(to+1)
end
local no_guard=without(return_source,'if #sent==0 then return {sent=sent} end')
check(compile_traces(assert(ast.index(no_guard,'1')),{r_all,r_stopped}),'the return in the loop alone explains a run that stops there')
refused(nil,select(2,compile_traces(assert(ast.index(no_guard,'1')),{r_all,empty})),'source_correspondence_required')
local no_return=without(no_guard,'if not paged.result then return {sent=sent,stopped=person} end')
refused(nil,select(2,compile_traces(assert(ast.index(no_return,'1')),{r_all,r_stopped})),'source_correspondence_required')
-- After a return nothing runs: a trace that made a call past one is refused.
local past=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 if #roster.result==0 then
  local alert=ctx:call('flow.alert',{team=roster.result})
  return {alert=alert.result}
 end
 local logged=ctx:call('flow.log',{entry=roster.result})
 return {logged=logged.result}
end}]]
local pai=assert(ast.index(past,'1'))
local linked=function(name,input)return {name,link={producer=1,output='',input=input}} end
check(compile_traces(pai,{{{'flow.roster'},linked('flow.alert','/team')},{{'flow.roster'},linked('flow.log','/entry')}}),'either way out compiles')
refused(nil,select(2,compile_traces(pai,{{{'flow.roster'},linked('flow.log','/entry')},{{'flow.roster'},linked('flow.alert','/team'),linked('flow.log','/entry')}})),'source_correspondence_required')
-- A loop that makes no call still ends the run when it returns, and a helper's
-- return ends only the helper.
local quiet=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local function first(list) if #list>0 then return list[1] end return nil end
 for _,person in ipairs(roster.result) do
  if person==first(roster.result) then return {found=person} end
 end
 local logged=ctx:call('flow.log',{entry=first(roster.result)})
 return {logged=logged.result}
end}]]
check(compile_traces(assert(ast.index(quiet,'1')),{empty,{{'flow.roster'},{'flow.log'}}}),'a return in a loop without calls explains the trace that ends there')
-- With a break instead the source is straight-line, and its traces must match.
refused(nil,select(2,compile_traces(assert(ast.index((quiet:gsub('return {found=person}','break')),'1')),{empty,{{'flow.roster'},{'flow.log'}}})),'incomplete_alignment')
-- A return with no call after it changes nothing: the source is straight-line.
local tail=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 if #roster.result==0 then return {} end
 return {roster=roster.result}
end}]]
local tac=assert(compile_traces(assert(ast.index(tail,'1')),{empty,empty}))
check(tac.manifest.control_flow~='source_derived','a return after the last call is not control flow between calls')
-- BRAIN-53: `goto continue` to a label ending a for or while body skips the
-- rest of one iteration. A roster paged person by person, logging only those
-- reached, leaves a trace with two pages in a row; only the derivation that
-- takes the goto explains it, and the candidate skips the same person on replay.
local continue_source=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 for _,person in ipairs(roster.result) do
  local paged=ctx:call('flow.page',{to=person})
  if not paged.result then goto continue end
  local logged=ctx:call('flow.log',{entry=person,before=#sent})
  sent[#sent+1]=logged.result
  ::continue::
 end
 return {sent=sent}
end}]]
local skipped={{'flow.roster'},{'flow.page'},{'flow.log'},{'flow.page'},{'flow.page'},{'flow.log'}}
local skipped_first={{'flow.roster'},{'flow.page'},{'flow.page'},{'flow.log'}}
local coi=assert(ast.index(continue_source,'1'))
local coc,cowhy=compile_traces(coi,{all,skipped,skipped_first,empty})
check(coc,'a loop with a continue goto compiles: '..tostring(cowhy and cowhy.code))
check(coc.manifest.control_flow=='source_derived','the continue loop is matched by source derivation')
check(coc.source:find('then goto continue end',1,true) and coc.source:find(':: continue ::',1,true),'the goto and its label are lowered as written')
teams.skipped,teams.skipped_first={'Ann','Bo','Cy'},{'Bo','Ann'}
local continue_runs=replay('compiled-flow-continue',coc,{all=all,skipped=skipped,skipped_first=skipped_first,empty=empty})
check(#continue_runs.skipped.result.sent==2 and continue_runs.skipped.result.sent[2]=='logged:Cy','the continue skips the unreachable person and pages the rest')
local continue_guarded=false
for _,b in ipairs(coc.manifest.bindings)do if b.consumer==3 and b.producer==2 and b.input=='before' then continue_guarded=true end end
check(continue_guarded,'a write past a continue depends on the predicate guarding it')
-- The same trace is not a derivation of the loop as a break or with no jump.
local as_break=assert(ast.index(continue_source:gsub('goto continue','break'),'1'))
refused(nil,select(2,compile_traces(as_break,{all,skipped})),'source_correspondence_required')
local no_jump=assert(ast.index(continue_source:gsub('if not paged.result then goto continue end',''),'1'))
refused(nil,select(2,compile_traces(no_jump,{all,skipped})),'source_correspondence_required')
-- Any other goto is arbitrary control flow and stays refused.
local function goto_refusal(source,why)
 assert(source~=continue_source,why)
 refused(nil,select(2,compile_traces(assert(ast.index(source,'1')),{all,skipped})),'unsupported_syntax')
end
goto_refusal((continue_source:gsub('  ::continue::\n',''):gsub('  local logged','  ::continue::\n  local logged')),'a label in the middle of the body')
goto_refusal((continue_source:gsub('goto continue','goto done'):gsub(' return {sent=sent}\n',' ::done::\n return {sent=sent}\n')),'a goto out of the loop')
-- In a repeat, until sees the body's locals, so Lua itself rejects most jumps
-- to its end; the one it accepts (no local after the goto) is refused too.
goto_refusal((continue_source:gsub('for _,person in ipairs%(roster.result%) do','repeat\n  local person=roster.result[#sent+1]')
 :gsub("  local logged=ctx:call%('flow.log',{entry=person,before=#sent}%)\n  sent%[#sent%+1%]=logged.result\n","  sent[#sent+1]=person\n")
 :gsub('  ::continue::\n end','  ::continue::\n until #sent>=#roster.result')),'a continue in a repeat')

-- BRAIN-53: pure local helper closures. A helper reads its arguments and the
-- upvalues it closes over, may build and fill a table of its own, and is
-- called directly; the candidate lowers it as written, and every call site
-- that reads a helper's result is labelled as derived from what it reads.
local closure_source=[[return {run=function(ctx)
 local roster=ctx:call('flow.roster',{team=ctx:resolve('team')})
 local sent={}
 local function size(list)
  local seen={}
  for _ in ipairs(list) do seen[#seen+1]=true end
  return #seen
 end
 local entry_for=function(receipt) return receipt.result end
 local function everyone()
  local out={}
  for _,person in ipairs(roster.result) do out[#out+1]=person end
  return out
 end
 for _,person in ipairs(everyone()) do
  local receipt=ctx:call('flow.notify',{to=person})
  local logged=ctx:call('flow.log',{entry=entry_for(receipt)})
  sent[#sent+1]=logged.result
 end
 if size(sent)==0 then
  local alert=ctx:call('flow.alert',{team=roster.result})
  return {sent=sent,alert=alert.result}
 end
 return {sent=sent}
end}]]
local cli=assert(ast.index(closure_source,'1'))
local clc,clwhy=compile_traces(cli,{two,none,one})
check(clc,'helper closures compile: '..tostring(clwhy and clwhy.code))
check(clc.source:find('local function size ( list )',1,true),'a local function helper is lowered as written')
check(clc.source:find('local entry_for = function ( receipt )',1,true),'a local closure value is lowered as written')
check(select(2,clc.source:gsub('compiled_loop_limit',''))==3,'loops inside helpers keep the iteration limit')
local through_helper,from_roster=false,false
for _,b in ipairs(clc.manifest.bindings)do
 if b.consumer==3 and b.producer==2 and b.kind=='source_transformation' then through_helper=true end
 if b.consumer==2 and b.producer==1 and b.kind=='source_transformation' then from_roster=true end
end
check(through_helper,'an argument computed by a helper is derived from the call it was given')
check(from_roster,'a helper that reads an upvalue carries that dependency to its callers')
local closure_runs=replay('compiled-flow-closure',clc,observed)
check(closure_runs.two.result.sent[2]=='logged:sent:Bo','helpers run per iteration with that iteration\'s values')
check(closure_runs.none.result.alert==0,'a helper predicate picks the branch')
-- A historical literal inside a helper is a parameter, and a helper may run
-- any number of times, so its resolution goes through the per-run memo.
local tagged_source=closure_source:gsub("return receipt.result end","return receipt.result..'-weekly' end")
assert(tagged_source~=closure_source)
local tagged_index=assert(ast.index(tagged_source,'1'))
local tag_node
for _,n in ipairs(tagged_index.nodes)do
 if n.kind=='string' and tagged_source:sub(n.span.start_byte,n.span.end_byte-1)=="'-weekly'" then tag_node=n.id end
end
local tagged_params={};for i=1,3 do tagged_params[i]={[tag_node]='tag'} end
local tgc,tgwhy=compile_traces(tagged_index,{two,none,one},{parameters=tagged_params})
check(tgc,'a parameterized literal inside a helper compiles: '..tostring(tgwhy and tgwhy.code))
check(tgc.source:find('receipt . result .. _compiled_resolve("tag")',1,true),'it resolves through the per-run memo')
check(not tgc.source:find('weekly',1,true),'the historical literal is not retained')
local tagged_runs=replay('compiled-flow-closure-tag',tgc,observed,{tag='-daily'})
check(tagged_runs.two.result.sent[2]=='logged:sent:Bo-daily','the helper uses the current value, not the historical one')
check(resolutions(tagged_runs.two,'tag')==1,'two helper calls resolve the key once: '..resolutions(tagged_runs.two,'tag'))
check(resolutions(tagged_runs.none,'tag')==0,'an uncalled helper never resolves it')
-- Shapes outside the pure-helper subset stay refused with a stated reason.
local function closure_refusal(from,to,code,why)
 local source=closure_source:gsub(from,to)
 assert(source~=closure_source,why)
 refused(nil,select(2,compile_traces(assert(ast.index(source,'1')),{two,none,one})),code)
end
closure_refusal("return receipt.result end","return ctx:call('flow.log',{entry=receipt.result}) end",'unsupported_closure','a helper that makes a call')
closure_refusal("for _ in ipairs%(list%) do seen%[#seen%+1%]=true end","for _ in ipairs(list) do seen[#seen+1]=true end\n  sent[#sent+1]=n",'unsupported_closure','a helper that writes a table it did not build')
closure_refusal("local function size%(list%)","local function size(list)\n  if not list then return size({}) end",'unsupported_closure','a recursive helper')
closure_refusal("if size%(sent%)==0 then","local measure=size\n if measure(sent)==0 then",'unsupported_closure','a helper aliased as a value')
closure_refusal("local function size%(list%)","function size(list)",'unsupported_closure','a global function')
closure_refusal("local out={}","local out={}\n  local inner=function() return out end",'unsupported_closure','a closure inside a helper')
print('mining_compile_flow: '..count..' checks passed')
