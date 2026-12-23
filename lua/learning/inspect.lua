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

-- What to jump to in a workflow's source: its functions, and the calls it makes
-- on its context (step, call, workflow, resolve), nested as they are written.
-- Read from the syntax tree, so a call split over lines, a context under another
-- name, or a step mentioned in a comment all come out right.
-- -> { {kind,name,line,end_line,depth}, ... } in source order, or nil, err.
local CONTEXT_CALLS={step=true,call=true,workflow=true,resolve=true}
function M.outline(source)
 local index,why=require('mining.ast').index(tostring(source or ''))
 if not index then return nil,why end
 local nodes=index.nodes
 local function field(n,name)for _,id in ipairs(n.children)do if nodes[id].field==name then return nodes[id] end end end
 local function text(n)return index.source:sub(n.span.start_byte,n.span.end_byte-1) end
 local function brief(v)
  v=v:gsub('%s+',' ')
  return #v>60 and v:sub(1,57)..'...' or v
 end
 -- Bindings that are a function's first parameter: what a run hands its context in.
 local contexts={}
 for _,n in ipairs(nodes)do
  if n.kind=='parameters' then
   for _,id in ipairs(n.children)do
    if nodes[id].kind=='identifier' then contexts[nodes[id].binding or false]=true;break end
   end
  end
 end
 contexts[false]=nil
 local function first_argument(call)
  local args=field(call,'arguments')
  for _,id in ipairs(args and args.children or {})do
   local n=nodes[id]
   if n.named then
    local body=n.kind=='string' and field(n,'content')
    return brief(body and text(body) or text(n))
   end
  end
  return '?'
 end
 -- `local f = function` and `{ run = function }` name the function they hold.
 local function assigned_name(n)
  local p=n.parent and nodes[n.parent]
  if p and p.kind=='field' then local k=field(p,'name');return k and text(k) end
  local a=p and p.kind=='expression_list' and p.parent and nodes[p.parent]
  if not (a and a.kind=='assignment_statement') then return nil end
  local function nth(list,want)
   local i=0
   for _,id in ipairs(list.children)do if nodes[id].named then i=i+1;if want(id,i) then return i,nodes[id] end end end
  end
  local at=nth(p,function(id)return id==n.id end)
  for _,id in ipairs(a.children)do
   if nodes[id].kind=='variable_list' then
    local _,v=nth(nodes[id],function(_,i)return i==at end);return v and text(v)
   end
  end
 end
 local out={}
 local function visit(n,depth,step)
  local item
  if n.kind=='function_declaration' then item={kind='function',name=brief(text(field(n,'name')))}
  elseif n.kind=='function_definition' then
   local name=assigned_name(n)
   -- A step's own body is the step; listing it again would only add noise.
   if name or not step then item={kind='function',name=brief(name or 'function'..text(field(n,'parameters')))} end
  elseif n.kind=='function_call' then
   local callee=field(n,'name')
   if callee and callee.kind=='method_index_expression' then
    local recv,method=field(callee,'table'),text(field(callee,'method'))
    if CONTEXT_CALLS[method] and recv.kind=='identifier' and recv.binding and contexts[recv.binding] then
     item={kind=method,name=first_argument(n)}
    end
   end
  end
  local inner=depth
  if item then
   item.line,item.end_line,item.depth=n.span.start_line,n.span.end_line,depth
   out[#out+1]=item;inner=depth+1
  end
  local in_step=item and item.kind=='step' or step and (n.kind=='arguments')
  for _,id in ipairs(n.children)do visit(nodes[id],inner,in_step)end
 end
 if nodes[1] then visit(nodes[1],0,false)end
 return out
end

-- Find where to jump: a line number (the innermost item covering it) or a name,
-- optionally `kind:name`. A name used more than once is an error that lists the
-- lines, so a jump never lands on the wrong one of two same-named calls.
function M.locate(outline,at)
 at=tostring(at)
 local line=math.tointeger(tonumber(at))
 if line then
  local best
  for _,it in ipairs(outline)do if it.line<=line and line<=it.end_line then best=it end end
  if best then return best end
  return nil,{code='outline_not_found',message='nothing in the outline covers line '..line}
 end
 local hits={}
 for _,it in ipairs(outline)do if it.name==at or it.kind..':'..it.name==at then hits[#hits+1]=it end end
 if #hits==1 then return hits[1] end
 if #hits==0 then return nil,{code='outline_not_found',message='no function, step or call named '..at} end
 local lines={};for _,it in ipairs(hits)do lines[#lines+1]=it.kind..' at line '..it.line end
 return nil,{code='outline_ambiguous',message=at..' is '..table.concat(lines,', ')..'; give the line'}
end

-- The outline's steps and calls: each is a place a run can stop or have an
-- effect, which is what "where did it do that" has to land on.
function M.steps(outline)
 local out={}
 for _,it in ipairs(outline or {})do
  if it.kind=='step' or it.kind=='call' then out[#out+1]={line=it.line,kind=it.kind,name=it.name}end
 end
 return out
end

-- What one pinned run left behind: the context it resolved and any job it
-- handed to another system. `coverage` says how to read an empty list:
--   observed    the whole run was recorded, so an empty list means none
--   incomplete  some of it was recorded, so an empty list means unknown
--   unknown     nothing was recorded for this run
-- Values are left out on purpose: provenance says where a value came from
-- without putting the run's data on screen.
local RUN_EVENTS={'context.terminal','invocation.terminal','workflow.terminal','*.delegation'}
function M.run_evidence(physical_runs)
 local evidence=require('evidence')
 local out={coverage='unknown',context={},jobs={}}
 local jobs,recorded,complete={},0,#physical_runs>0
 local function job(t,capability)
  if type(t)~='table' then return end
  local id=t.remote_run_id or t.remote_id
  if type(id)~='string' then return end
  local backend=type(t.backend)=='string' and t.backend or nil
  local key=(backend or '')..'\0'..id
  local j=jobs[key]
  if not j then j={backend=backend,remote_id=id};jobs[key]=j;out.jobs[#out.jobs+1]=j end
  j.capability=j.capability or (type(t.capability)=='string' and t.capability) or capability
  -- Later events are later sightings: the last recorded state is the one shown.
  if type(t.state)=='string' then j.state=t.state end
 end
 for _,id in ipairs(physical_runs)do
  local events,info=evidence.run_events(id,RUN_EVENTS)
  if not events or not info.recorded then complete=false
  else
   recorded=recorded+1
   if not info.complete then complete=false end
   for _,e in ipairs(events)do
    local p=type(e.payload)=='table' and e.payload or {}
    if e.kind=='context.terminal' then
     local v=type(p.provenance)=='table' and p.provenance or {}
     out.context[#out.context+1]={key=v.key,status=v.status,source=v.source,source_revision=v.source_revision,
      provider_revision=v.provider_revision,cache=v.cache,value_type=v.value_type,error_code=v.error_code,event_id=e.event_id}
    elseif e.kind=='workflow.terminal' then out.status=type(p.status)=='string' and p.status or nil
    elseif e.kind=='invocation.terminal' then
     local receipt=type(p.receipt)=='table' and p.receipt or {}
     job(receipt.execution,type(receipt.id)=='string' and receipt.id or nil)
    else job(p) end
   end
  end
 end
 if recorded>0 then out.coverage=complete and 'observed' or 'incomplete' end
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

-- opts.evidence=false leaves out each run's evidence, for a list that refreshes
-- on a timer and shows none of it; M.attach_evidence adds it for the one opened.
function M.attach_evidence(s)
 for _,run in ipairs(s.runs)do
  -- A host that admits its own run by its workflow run id has no start record.
  run.evidence=M.run_evidence(#run.physical_runs>0 and run.physical_runs or {run.run_id})
 end
 return s
end

function M.summary(r,id,opts)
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
 local started={}
 for i=#audit,1,-1 do
  local a=audit[i]
  if a.action=='run' then
   local list=started[a.run_id] or {};started[a.run_id]=list;table.insert(list,1,a.physical_run)
  elseif a.action=='pin' then
   if #s.runs<RECENT then
    s.runs[#s.runs+1]={run_id=a.run_id,version=a.version,sequence=a.sequence,physical_runs=started[a.run_id] or {}}
   end
  elseif #s.history<RECENT then
   s.history[#s.history+1]={sequence=a.sequence,action=a.action,version=a.version,previous=a.previous,
    generation=a.generation,mode=a.mode,reason=a.reason,report_hash=a.report_hash,
    authority=a.checks and a.checks.authority,runtime=a.checks and a.checks.runtime}
  end
 end
 if not (opts and opts.evidence==false) then M.attach_evidence(s)end
 return s
end

function M.source(r,id,version)
 local v=must(r:get(id,version))
 local outline,why=M.outline(v.candidate.source)
 return {version=version,source=v.candidate.source,source_hash=v.candidate.source_hash,outline=outline or {},
  outline_error=not outline and why or nil,steps=M.steps(outline)}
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

-- A run's evidence in words, one line each, for the CLI and the Library alike.
function M.evidence_lines(ev)
 local out={}
 local function known(v)return v~=nil and tostring(v) or 'unknown' end
 local absent=ev.coverage=='observed' and 'none' or 'unknown'
 out[1]=string.format('status: %s (evidence %s)',known(ev.status),ev.coverage)
 for _,c in ipairs(ev.context)do
  out[#out+1]=string.format('context %s: %s from %s, revision %s%s',known(c.key),known(c.status),known(c.source),
   known(c.provider_revision or c.source_revision),c.error_code and ' ('..tostring(c.error_code)..')' or '')
 end
 if #ev.context==0 then out[#out+1]='context: '..absent end
 for _,j in ipairs(ev.jobs)do
  out[#out+1]=string.format('delegated job: backend %s, remote id %s, last recorded state %s',known(j.backend),known(j.remote_id),known(j.state))
 end
 if #ev.jobs==0 then out[#out+1]='delegated job: '..absent end
 return out
end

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
 for _,run in ipairs(s.runs)do
  add('  run %s pinned v%s',run.run_id,run.version)
  if run.evidence then for _,l in ipairs(M.evidence_lines(run.evidence))do add('    %s',l)end end
 end
 return table.concat(out,'\n')
end

return M
