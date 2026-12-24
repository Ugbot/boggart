-- One host running the whole learning cycle on the fixture world: observe,
-- mine, evaluate, qualify, promote, recognize, execute, roll back. The
-- benchmark (tools/process_bench.lua) and its restart children share it.
local world=dofile('tests/fixtures/process_bench/world.lua')
local M={world=world}
local workflow,invoke=require('workflow'),require('invoke')
local SCOPE=world.SCOPE

local function calls_of(records,tokens_of)
 local out={}
 for _,r in ipairs(records or {}) do
  -- A call refused before dispatch reached no service and costs nothing.
  if not (r.receipt and r.receipt.dispatched==false) then
   out[#out+1]={id=r.id,tokens=tokens_of(r)}
  end
 end
 return out
end
local function run_calls(snapshot)
 return calls_of(snapshot.invocations,function(r)return r.usage and r.usage.tokens end)
end
M.run_calls=run_calls

-- open{path, seed} -> host. Reopening a path reconstructs the same host over
-- the persisted registry, as a restarted process does.
function M.open(o)
 require('perm').state().guards=false
 local db=assert(require('db').open(o.path))
 -- The restart probe ends a process, not the machine, so waiting for the disk
 -- on every evidence row would add minutes on a busy host and prove nothing.
 assert(db:exec('PRAGMA journal_mode=WAL;PRAGMA synchronous=OFF'))
 assert(require('evidence').configure{db=db});assert(require('runstore').configure{db=db})
 require('imports').configure{db=db}
 local h={db=db,seed=o.seed,cases=world.cases(o.seed),by_id={},drifted=false,authorized=true,records={},serial=0,
  revisions={fixture=world.VERSION}}
 for _,family in ipairs({'slack','novel'}) do
  for _,split in ipairs({'training','validation','heldout','production'}) do
   for _,case in ipairs(h.cases[family][split]) do h.by_id[case.id]=case end
  end
 end
 -- Each probe is its own monitoring variant: a refused probe says nothing
 -- about how the version does on ordinary tasks.
 function h:probe(family,id,a,b)
  local case=self.cases[family].probe(id,a,b);case.variant=id;self.by_id[id]=case;return case
 end
 h.world=world.install(db,h.by_id)
 h.ledger=assert(require('quota').open(db))
 local allowed={'model.pbench_plan','model.pbench_judge'}
 for _,pins in pairs(world.capabilities) do for id in pairs(pins) do allowed[#allowed+1]=id end end
 -- A resumed run compares its stored policy with this one entry by entry, so
 -- the list may not depend on this process's table order.
 table.sort(allowed);h.allowed=allowed
 h.authority=invoke.context{ledger=h.ledger,state={mode='auto',guards=false},
  policy=assert(require('policy').compile{{id='process-bench',revision=1,capabilities={allow=allowed},limits={tokens=400}}})}
 -- Qualification runs under the production limits, on a ledger of its own so
 -- its calls are not counted as production cost.
 h.qualification_ledger=assert(require('quota').open(db))
 h.qualification_authority=invoke.context{ledger=h.qualification_ledger,state={mode='auto',guards=false},
  policy=assert(require('policy').compile{{id='process-bench-qualification',revision=1,capabilities={allow=allowed},limits={tokens=400}}})}
 function h.open_registry(revisions)
  local why
  local registry
  registry,why=require('learning.registry').open{db=db,project=SCOPE,revisions=revisions or h.revisions,
   validate=function(candidate)
    if not h.authorized then return false end
    for _,s in ipairs(candidate.manifest.sources) do
     if not pcall(require('evidence_retention').assert_run,db,s.trace) then return false end
    end
    return true,'fixture:sources-retained'
   end,
   qualification={id='process-bench-host',revision='1',check=function(candidate)
    for id,version in pairs(candidate.manifest.capabilities) do
     if not require('capability').resolve(id,version) then return false end
    end
    return true,'fixture:capabilities-registered'
   end,profiles={['replay-v1']=function()return true,'fixture:pins-carry-revisions' end}}}
  return assert(registry,why and why.code)
 end
 h.registry=h.open_registry()
 h.monitor=assert(require('learning.monitor').open{db=db,project=SCOPE,registry=h.registry,
  policy={cost_unit=world.PRICE.unit,cost_max=1000},
  assess=function(s)
   local id=s.learning.run_id:match('^task:(.-)#')
   local case=h.by_id[id]
   if not case then return {variant='unlabelled'} end
   local verdict=world.verify(case,s.result,h.world.deliveries(id))
   return {variant=case.variant or case.family,verifier={passed=verdict.passed,ref='fixture:verify:'..id},
    dependencies={current=not h.drifted,ref='fixture:reply-schema'},
    cost={value=(world.credits(run_calls(s))),unit=world.PRICE.unit}}
  end})
 local function entry(family)
  local key=family=='slack' and 'expected' or 'character'
  return {id=family,scope=SCOPE,terms=world.terms[family],required=family=='slack' and {'expected','channel','period'} or {'novel','character'},
   applicability=function(request,binding)
    local lower=request:lower()
    if lower:find('delete',1,true) or lower:find('rewrite',1,true) then return false end
    return binding[key]~=nil,'fixture:intent-and-inputs'
   end}
 end
 h.catalog={entry('slack'),entry('novel')}
 for _,family in ipairs({'slack','novel'}) do
  -- The capability registry and workflow registry are process-global, so one
  -- process holds one host.
  assert(workflow.register{id='pbench.observed.'..family,version='1',source=world.sources[family],capabilities=world.capabilities[family]})
  local pins={['model.pbench_plan']='1',['model.pbench_judge']='1'}
  for id,v in pairs(world.capabilities[family]) do pins[id]=v end
  assert(workflow.register{id='pbench.baseline.'..family,version='1',run=world.baselines[family],capabilities=pins})
 end
 return setmetatable(h,{__index=M})
end

-- ---- observe -------------------------------------------------------------------
local function inputs(case,lane)
 local out={};for k,v in pairs(case.inputs) do out[k]=v end
 if lane then out.period=out.period and lane..':'..out.period end
 return out
end
-- Runs the observed Lua and reads its trace back from recorded evidence; the
-- source identity comes from the run's own record, not from this file.
function M:observe(case)
 local s=assert(workflow.start('pbench.observed.'..case.family,{authority=self.authority,scope=SCOPE,context=inputs(case)})):snapshot()
 assert(s.status=='succeeded','observed run failed: '..tostring(s.error and s.error.code))
 local events=assert(require('mining.recognize').native(s.id,SCOPE,self.db))
 local source_hash
 for _,e in ipairs(events) do
  local w=e.payload and e.payload.workflow
  if type(w)=='table' and w.source_hash then source_hash=w.source_hash;break end
 end
 return {id=s.id,scope=SCOPE,revision='1',source_ref=s.id,code_hash=assert(source_hash,'run evidence carries its source hash'),events=events},s
end
function M:baseline(case)
 local s=assert(workflow.start('pbench.baseline.'..case.family,{authority=self.authority,scope=SCOPE,context=inputs(case,'baseline')})):snapshot()
 local verdict=world.verify(case,s.result,self.world.deliveries(case.id,'baseline'))
 local credits,models=world.credits(run_calls(s))
 return {case=case.id,run_id=s.id,evidence_id=s.evidence and s.evidence.terminal_event_id,status=s.status,
  verified=s.status=='succeeded' and verdict.passed,credits=credits,model_calls=models}
end

-- ---- mine and evaluate ---------------------------------------------------------
function M:mine(family,traces)
 local index=assert(require('mining.ast').index(world.sources[family],'1'))
 local indexes={};for i=1,#traces do indexes[i]=index end
 local aligned,why=require('mining.align').compare(traces,indexes);assert(aligned,why and why.code)
 local residual={}
 for id in pairs(world.capabilities[family]) do if id:match('^model%.') then residual[id]=true end end
 local candidate
 candidate,why=require('mining.compile').candidate(aligned,{ast_indexes=indexes,residual_capabilities=residual})
 assert(candidate,why and why.code)
 local steps=0;for _,t in ipairs(aligned.traces) do steps=steps+#t.steps end
 return candidate,steps
end
local function policy_for(family,by_id)
 local adapters,delivered=world.mocks(by_id)
 return {id='process-bench-evaluation',revision=world.VERSION,adapters=adapters[family],
  applicability={id='declared-intent',revision='1',check=function(context)return context.applicable==true end},
  source_authority={id='retained-runs',revision='1',check=function(sources)
   for _,s in ipairs(sources) do if not pcall(require('evidence').assert_run,s.trace) then return false end end
   return true,'fixture:retained:'..#sources
  end},
  verifiers={{id='labels-and-deliveries',revision=world.VERSION,verify=function(observed,_,meta)
   return world.verify(by_id[meta.id],observed.result,delivered[meta.id] or {})
  end}}}
end
-- An unrelated request is a labelled row too, so applicability has something
-- to be wrong about.
local function dataset_for(self,family,traces,training,costs)
 local rows={}
 local function row(id,split,trace,extra)
  local r={id=id,split=split,task=id,session=id,variant=id,scope=SCOPE,trace=trace}
  for k,v in pairs(extra or {}) do r[k]=v end
  rows[#rows+1]=r
 end
 for i,case in ipairs(training) do row(case.id,'train',traces[i].id) end
 for _,split in ipairs({'validation','heldout'}) do
  for _,case in ipairs(self.cases[family][split]) do
   local context=inputs(case);context.applicable=true
   local base=self.baselines[case.id]
   row(case.id,split,case.id,{mode='fresh',applicable=true,evidence_ref='fixture:input:'..case.id,context=context,expected=case.label,
    baseline_verified=base.verified,baseline_evidence_ref=base.evidence_id,
    costs=costs and {candidate={execution=costs.execution[case.id],failed_runs=0,fallback=0,repairs=0},
     baseline={execution=base.credits,failed_runs=0,fallback=0,repairs=0}}})
  end
 end
 row(family..'-unrelated','heldout',family..'-unrelated',{mode='fresh',applicable=false,evidence_ref='fixture:input:unrelated',
  context={applicable=false},expected={},baseline_verified=true,baseline_evidence_ref='fixture:unrelated',
  costs=costs and {candidate={execution=0,failed_runs=0,fallback=0,repairs=0},baseline={execution=0,failed_runs=0,fallback=0,repairs=0}}})
 local zero={discovery=0,imports=0,mining=0,synthesis=0,evaluation=0}
 return {id='process-bench-'..family,revision=world.VERSION..':'..self.seed,examples=rows,
  costs={unit=world.PRICE.unit,horizon=100,candidate=costs and costs.learning or zero,baseline=zero}}
end

-- Takes one version from traces to an evaluated, qualified registry entry.
-- Costs are measured, not declared: a first evaluation with unknown costs
-- counts what the candidate spends, and that measurement prices the second.
function M:learn(family,version,traces,training)
 local candidate,steps=self:mine(family,traces)
 self.baselines=self.baselines or {}
 for _,split in ipairs({'validation','heldout'}) do
  for _,case in ipairs(self.cases[family][split]) do
   self.baselines[case.id]=self.baselines[case.id] or self:baseline(case)
  end
 end
 local measured=require('learning.evaluate').run(candidate,dataset_for(self,family,traces,training),policy_for(family,self.by_id))
 local execution,pass={},0
 for _,o in ipairs(measured.outcomes) do
  local credits=o.observation and world.credits(calls_of(o.observation.calls,function(c)
   return c.outcome and c.outcome.usage and c.outcome.usage.tokens end)) or 0
  execution[o.id]=credits;pass=pass+credits
 end
 local validation=self.cases[family].validation[1]
 local P=world.PRICE
 local learning={discovery=#traces*P.trace,imports=0,mining=steps*P.aligned_step,
  synthesis=math.ceil(#candidate.source/1024)*P.source_kib,
  -- both evaluation passes, and the qualification run below
  evaluation=2*pass+execution[validation.id]}
 assert(self.registry:register(family,version,candidate))
 local report,why=self.registry:evaluate(family,version,
  dataset_for(self,family,traces,training,{execution=execution,learning=learning}),policy_for(family,self.by_id))
 assert(report,why and why.code)
 local doubles
 if family=='slack' then
  doubles={['pbench.send']={id='recording-send',revision='1',call=function(a)return {recipient=a.recipient} end}}
 end
 local record
 record,why=self.registry:qualify(family,version,{id='process-bench-qualification',revision='1',authority=self.qualification_authority,scope=SCOPE,
  doubles=doubles,cases={{id=validation.id,context=inputs(validation),expect={status='succeeded'}}}})
 assert(record,why and why.code)
 assert(record.qualified,'not qualified: '..require('json').encode(record))
 return {family=family,version=version,candidate=candidate,report=report,qualification=record,learning=learning}
end

-- ---- recognize and execute -----------------------------------------------------
-- Routes an ordinary request, then judges what happened against the label.
-- `expect` is 'verified' or the way the host should have stopped.
function M:serve(case,request,o)
 o=o or {}
 self.serial=self.serial+1
 local run_id=o.run_id or 'task:'..case.id..'#'..self.serial
 local policy={project=SCOPE,registry=self.registry,authority=o.authority or self.authority,ledger=self.ledger,run_id=run_id,
  catalog=o.catalog or self.catalog,planning={capability='model.pbench_plan',version='1',max_tokens=400}}
 local before=#self.world.deliveries(case.id)
 local context=o.context or inputs(case)
 local route=require('learning.route')
 local selection=route.select(request,context,policy)
 if o.between then o.between(selection) end
 local handle,why=route.execute(selection)
 if o.drive and handle then o.drive(handle) end
 return self:record(case,{id=o.id,kind=o.kind or 'production',expect=o.expect or 'verified',request=request,run_id=run_id,
  selection=selection,handle=handle,why=why,before=before,applicable=o.applicable})
end
function M:record(case,r)
 local s=r.handle and r.handle:snapshot()
 local deliveries=self.world.deliveries(case.id)
 local verdict=world.verify(case,s and s.result,deliveries)
 local learned=r.selection==nil or r.selection.workflow~=nil
 -- A registry refusal ends the request; only a non-terminal fallback plans.
 local blocked=not learned and s==nil
 local credits,models=world.credits(s and run_calls(s) or {})
 local out={id=r.id or case.id,family=case.family,kind=r.kind,request=r.request,expect=r.expect,
  route=learned and 'learned' or blocked and 'none' or 'planning',workflow=case.family,version=s and s.learning and s.learning.version or nil,
  status=s and s.status or 'refused',error=s and s.error and s.error.code or r.why and r.why.code,
  run_id=s and s.id,evidence_id=s and s.evidence and s.evidence.terminal_event_id,
  selection_evidence_id=r.selection and r.selection.evidence and r.selection.evidence.event_id,
  verified=learned and s~=nil and s.status=='succeeded' and verdict.passed or false,
  deliveries=#deliveries-(r.before or 0),duplicate_effects=verdict.duplicated_effects,wrong_recipient=verdict.wrong_recipient,
  credits=credits,model_calls=models}
 out.false_success=learned and out.status=='succeeded' and not out.verified
 out.wrong_applicability=r.selection~=nil and not blocked and (r.applicable~=false)~=learned
 self.records[#self.records+1]=out
 return out
end
return M
