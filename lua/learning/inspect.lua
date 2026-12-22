-- Read model and owner actions over a learning registry (BRAIN-36).
--
-- The Library and the control routes both render from these tables, so the
-- costs and statuses a person sees cannot differ between Studio and the CLI.
-- Nothing here writes SQLite directly: every action is a registry method, so
-- the registry's own checks (CAS on generation, mode controls, authority and
-- qualification) apply exactly as they do to any other caller.
local M={}
local registry=require('learning.registry')

local RECENT=20 -- runs and history rows kept in a summary; the audit grows forever

local function count_outcomes(report)
 local n={verified=0,failed=0,uncertain=0,declined=0}
 for _,o in ipairs(report and report.outcomes or {})do
  local status=o.observation and o.observation.status
  if status=='uncertain' then n.uncertain=n.uncertain+1
  elseif o.status=='declined' then n.declined=n.declined+1
  elseif o.verified then n.verified=n.verified+1
  else n.failed=n.failed+1 end
 end
 return n
end

-- Cost and savings for one evaluated version. Saved work counts verified
-- outcomes only, net of what learning cost: a failed run or an effect whose
-- outcome is uncertain saved nothing, however cheap it was.
function M.costs(report)
 local c=report and report.costs
 local out={evaluated=report~=nil,eligible=report and report.eligibility==true or false,
  reasons=report and report.reasons or {},outcomes=count_outcomes(report)}
 if not c then out.verdict='not evaluated';return out end
 out.unit=c.unit;out.complete=c.complete==true;out.unknowns=c.unknowns or {}
 out.horizon=c.horizon
 local cand,base=c.candidate or {},c.baseline or {}
 out.total_cost=cand.total_known
 out.baseline_total_cost=base.total_known
 out.learning_cost=cand.learning_known
 out.per_task=cand.per_task;out.baseline_per_task=base.per_task
 out.amortized_per_task=cand.amortized_per_task;out.baseline_amortized_per_task=base.amortized_per_task
 out.savings_per_task=c.savings_per_task
 out.break_even_tasks=c.break_even_tasks;out.break_even_reason=c.break_even_reason
 if not out.complete then out.verdict='unknown';return out end
 local verified=out.outcomes.verified
 out.saved=(base.per_task-cand.per_task)*verified-((cand.learning_known or 0)-(base.learning_known or 0))
 if out.amortized_per_task>=out.baseline_amortized_per_task then out.verdict='amortized-negative'
 elseif out.saved>0 then out.verdict='saving'
 else out.verdict='not yet paid back' end
 if out.outcomes.uncertain>0 then out.uncertain=out.outcomes.uncertain end
 return out
end

-- Where the total comes from, one row per cost component (BRAIN-36). The
-- learning rows are paid once (discovery .. evaluation); the execution rows
-- are summed over the evaluated examples. Each side's rows add up to that
-- side's total_known, which is the number the summary shows as total_cost, so
-- the table explains the headline figure rather than competing with it. A
-- component the evaluation could not price stays nil and is listed in
-- `unknowns`, never shown as zero.
M.LEARNING={'discovery','imports','mining','synthesis','evaluation'}
M.EXECUTION={'execution','failed_runs','fallback','repairs'}
function M.breakdown(report)
 local c=report and report.costs
 if not c then return nil end
 local out={unit=c.unit,rows={},totals={}}
 local function side_value(side,kind,key)
  local s=c[side] or {}
  if kind=='learning' then
   local v=s.learning_components and s.learning_components[key]
   return type(v)=='number' and v or nil
  end
  local total,known=0,false
  for _,ex in pairs(s.execution_by_example or {})do
   local v=ex.components and ex.components[key]
   if type(v)=='number' then total=total+v;known=true end
  end
  return known and total or nil
 end
 for _,kind in ipairs({'learning','execution'})do
  for _,key in ipairs(kind=='learning' and M.LEARNING or M.EXECUTION)do
   local cand,base=side_value('candidate',kind,key),side_value('baseline',kind,key)
   out.rows[#out.rows+1]={kind=kind,component=key,candidate=cand,baseline=base,
    delta=(cand and base) and (cand-base) or nil}
  end
 end
 out.totals={candidate=c.candidate and c.candidate.total_known,baseline=c.baseline and c.baseline.total_known}
 return out
end

-- Why each evaluated example did or did not run the candidate, and what came
-- of it: the per-run applicability answer behind the version's eligibility.
function M.examples(report)
 local out={}
 for _,o in ipairs(report and report.outcomes or {})do
  local status=o.status or (o.observation and o.observation.status) or 'not run'
  local failed={}
  for _,v in ipairs(o.verifiers or {})do if not v.passed then failed[#failed+1]=v.id end end
  out[#out+1]={id=o.id,split=o.split,mode=o.mode,selected=o.selected==true,status=status,
   verified=o.verified==true,failed_verifiers=#failed>0 and failed or nil,
   reason=not o.selected and 'applicability check declined it'
    or status=='uncertain' and 'remote effect outcome unknown'
    or (#failed>0 and ('failed '..table.concat(failed,', ')))
    or (o.verified and 'verified') or status}
 end
 return out
end

-- Lines of the candidate source that are steps: each ctx:step/ctx:call is a
-- place a run can stop or have an effect, which is what "where did it do that"
-- has to land on.
function M.steps(source)
 local out,n={},0
 for line in (tostring(source or '')..'\n'):gmatch('(.-)\n')do
  n=n+1
  local what=line:match('ctx:step%(%s*(%b"")') or line:match("ctx:step%(%s*(%b'')")
  local kind='step'
  if not what then what=line:match('ctx:call%(%s*(%b"")') or line:match("ctx:call%(%s*(%b'')");kind='call' end
  if what then out[#out+1]={line=n,kind=kind,name=what:sub(2,-2)}end
 end
 return out
end

local function must(v,why)if v==nil then error(why or {code='registry_unavailable'},0)end;return v end

function M.registries()return registry.opened()end
function M.find(project)return registry.find(project)end

-- One row per workflow across every open registry.
function M.list()
 local out={}
 for _,r in ipairs(registry.opened())do
  for _,id in ipairs(r:ids() or {})do
   local h=r:head(id) or {}
   local active=h.version and h.version~='' and r:get(id,h.version)
   local c=M.costs(active and active.report)
   out[#out+1]={project=r.project,id=id,mode=r:mode(id),active=h.version,generation=h.generation,
    percent=h.percent,verdict=active and c.verdict or 'inactive',total_cost=c.total_cost,unit=c.unit}
  end
 end
 return out
end

function M.summary(r,id)
 local head=must(r:head(id))
 local versions=must(r:versions(id))
 local audit=r:audit(id) or {}
 local s={project=r.project,id=id,mode=r:mode(id),
  head={version=head.version,previous=head.previous~='' and head.previous or nil,generation=head.generation,percent=head.percent},
  versions={},runs={},history={},plans=M.plans(r.project,id)}
 for _,v in ipairs(versions)do
  s.versions[#s.versions+1]={version=v.version,state=v.state,active=v.version==head.version,
   source_hash=v.candidate.source_hash,compiler=v.candidate.manifest and v.candidate.manifest.compiler,
   capabilities=v.candidate.manifest and v.candidate.manifest.capabilities,costs=M.costs(v.report),
   breakdown=M.breakdown(v.report),examples=M.examples(v.report),
   qualification=v.host_qualification and {qualified=v.host_qualification.qualified==true,
    record_hash=v.host_qualification_hash,plan=v.host_qualification.plan,reasons=v.host_qualification.reasons} or nil}
 end
 -- Why it ran: each run is pinned to a version at admission; the activation
 -- that made that version current says on what evidence and authority.
 for i=#audit,1,-1 do
  local a=audit[i]
  if a.action=='pin' then
   if #s.runs<RECENT then s.runs[#s.runs+1]={run_id=a.run_id,version=a.version,sequence=a.sequence}end
  elseif #s.history<RECENT then
   s.history[#s.history+1]={sequence=a.sequence,action=a.action,version=a.version,previous=a.previous,
    generation=a.generation,mode=a.mode,reason=a.reason,report_hash=a.report_hash,
    authority=a.checks and a.checks.authority,runtime=a.checks and a.checks.runtime}
  end
 end
 return s
end

function M.source(r,id,version)
 local v=must(r:get(id,version))
 return {version=version,source=v.candidate.source,source_hash=v.candidate.source_hash,steps=M.steps(v.candidate.source)}
end

function M.compare(r,id,a,b)
 local va,vb=must(r:get(id,a)),must(r:get(id,b))
 local d=require('diff').compute(va.candidate.source,vb.candidate.source)
 d.from,d.to=a,b
 d.costs={[a]=M.costs(va.report),[b]=M.costs(vb.report)}
 return d
end

-- Owner actions. Each returns the registry's own result or refusal.
function M.set_mode(r,id,mode)return r:control(id,mode)end
function M.disable(r,id,version,reason)return r:set_state(id,version,'disabled',reason or 'disabled by owner')end
-- Roll back to `target` (default: the version before the active one), with
-- the generation read now as the CAS, so a concurrent activation wins cleanly
-- instead of being overwritten.
function M.rollback(r,id,target,opts)
 local h,why=r:head(id);if not h then return nil,why end
 target=target or (h.previous~='' and h.previous) or nil
 if not target then return nil,{code='no_previous_version'}end
 local o={};for k,v in pairs(opts or {})do o[k]=v end
 o.expected_generation=h.generation
 return r:rollback(id,target,o)
end

-- Production qualification (BRAIN-52). A plan is host code: its doubles are
-- functions and its authority is an invoke context, so neither a client nor
-- Studio can send one. The host registers plans by name, per project and
-- workflow, and a caller only names which to run. The record lands on the
-- version through registry:qualify, which keeps its own state checks (only an
-- evaluated version, never after activation), and a failed record is stored
-- too: activation keeps refusing until a passing one replaces it.
local plans={}
local function plan_key(project,id)return tostring(project)..'\0'..tostring(id)end
-- factory(version, registry) -> plan (see learning/qualify.lua for its shape)
function M.register_plan(project,id,name,factory)
 assert(type(project)=='string' and type(id)=='string' and type(name)=='string' and name:match('^[%w_%-%.]+$'),'qualification plan needs project, workflow and a name')
 assert(type(factory)=='function','qualification plan factory must be a function')
 local k=plan_key(project,id);plans[k]=plans[k] or {}
 plans[k][name]=factory
 return true
end
function M.unregister_plan(project,id,name)
 local p=plans[plan_key(project,id)];if p then p[name]=nil end
end
function M.plans(project,id)
 local out={};for name in pairs(plans[plan_key(project,id)] or {})do out[#out+1]=name end
 table.sort(out);return out
end
function M.qualify(r,id,version,name)
 if type(version)~='string' then return nil,{code='version_required'}end
 local p=plans[plan_key(r.project,id)]
 local factory=p and p[name]
 if not factory then return nil,{code='qualification_plan_unavailable'}end
 local okp,plan=pcall(factory,version,r)
 if not okp or type(plan)~='table' then return nil,{code='qualification_plan_invalid'}end
 return r:qualify(id,version,plan)
end

local function num(v)
 if v==nil then return '?' end
 if math.type(v)=='integer' or v==math.floor(v) then return string.format('%d',v) end
 return string.format('%.2f',v)
end
M.num=num

-- Plain text, shared by the CLI route and anything that wants a transcript.
function M.render(s)
 local out={}
 local function add(f,...)out[#out+1]=string.format(f,...)end
 add('%s/%s  mode=%s  active=%s  generation=%s%s',s.project,s.id,s.mode or '?',tostring(s.head.version or 'none'),
  num(s.head.generation),(s.head.percent and s.head.percent<100) and ('  rollout='..s.head.percent..'%') or '')
 for _,v in ipairs(s.versions)do
  local c=v.costs
  add('  v%s %-11s %s  total=%s %s  saved=%s  verified=%d failed=%d uncertain=%d%s',v.version,v.state,c.verdict,
   num(c.total_cost),c.unit or '',c.saved and num(c.saved) or 'n/a',c.outcomes.verified,c.outcomes.failed,c.outcomes.uncertain,
   v.active and '  <- active' or '')
  local q=v.qualification
  if q then add('    qualification %s (%s)',q.qualified and 'passed' or 'failed',q.plan and q.plan.id or '?') end
 end
 for _,v in ipairs(s.versions)do
  if v.active and v.breakdown then
   add('  cost of v%s (%s)          candidate   baseline      delta',v.version,v.breakdown.unit or '?')
   for _,row in ipairs(v.breakdown.rows)do
    if row.candidate or row.baseline then
     add('    %-9s %-12s %10s %10s %10s',row.kind,row.component,num(row.candidate),num(row.baseline),num(row.delta))
    end
   end
   add('    %-22s %10s %10s',"total",num(v.breakdown.totals.candidate),num(v.breakdown.totals.baseline))
   for _,e in ipairs(v.examples or {})do add('    example %s: %s',tostring(e.id),e.reason)end
  end
 end
 for _,run in ipairs(s.runs)do add('  run %s pinned v%s',run.run_id,run.version)end
 return table.concat(out,'\n')
end

return M
