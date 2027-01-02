-- tools/process_bench.lua -- end-to-end qualification of process learning.
-- Run from the source root with a scratch HOME:
--   [PROCESS_BENCH_OUT=DIR] [PROCESS_BENCH_SEED=N] [PROCESS_BENCH_FAULT=NAME] \
--     boggart --eval tools/process_bench.lua
--
-- Drives two synthetic task families through the shipped modules: observed
-- runs are mined into Lua, evaluated on held-out inputs, qualified, promoted,
-- picked by ordinary requests, executed on inputs nothing saw before, attacked
-- by the failure probes, and rolled back. Writes manifest.json and report.md
-- to DIR when given, prints the report, and exits 1 when a gate fails.
--
-- All services and models are stubs, so costs are fixture credits. A failed,
-- refused or uncertain case stays in the attempted count and in the spend;
-- there is no way to drop one from the totals (summarize below).
-- docs/process-benchmark.md explains the numbers.
local M={}
local json=require('json')
local FILES={'tools/process_bench.lua','tests/fixtures/process_bench/world.lua','tests/fixtures/process_bench/cycle.lua','tests/fixtures/process_bench/probes.lua'}
local FAULTS={drop_delivery=true,duplicate_delivery=true}
local CURVE={0,1,5,10,20,50,100}
M.SEED=20261223

local function read(path)local f=assert(io.open(path,'rb'));local s=f:read('a');f:close();return s end
local function round(n)return math.floor(n*100+0.5)/100 end

-- Totals over every record. Nothing is filtered: `attempted` is #records and
-- the spend per verified outcome carries what the unsuccessful ones cost.
function M.summarize(records)
 local t={attempted=#records,verified=0,expected_verified=0,unverified=0,false_success=0,wrong_applicability=0,wrong_recipient=0,
  duplicate_effects=0,credits=0,model_calls=0,human_corrections='not_measured',by_status={}}
 for _,r in ipairs(records) do
  t.credits=t.credits+r.credits;t.model_calls=t.model_calls+r.model_calls
  t.duplicate_effects=t.duplicate_effects+r.duplicate_effects
  if r.expect=='verified' then t.expected_verified=t.expected_verified+1 end
  if r.verified then t.verified=t.verified+1 else t.unverified=t.unverified+1 end
  for _,k in ipairs({'false_success','wrong_applicability','wrong_recipient'}) do if r[k] then t[k]=t[k]+1 end end
  t.by_status[r.status]=(t.by_status[r.status] or 0)+1
 end
 t.credits_per_verified=t.verified>0 and round(t.credits/t.verified) or nil
 return t
end
-- Learning cost against savings, both sides per verified outcome on the same
-- inputs: a side that fails or refuses tasks must not look cheaper for it.
function M.break_even(learning,candidate_per_task,baseline_per_task)
 if not candidate_per_task or not baseline_per_task then return {learning=learning,curve={},reason='no_verified_outcome'} end
 local savings=baseline_per_task-candidate_per_task
 local out={learning=learning,candidate_per_verified=round(candidate_per_task),baseline_per_verified=round(baseline_per_task),
  savings_per_verified=round(savings),curve={}}
 for i,n in ipairs(CURVE) do
  out.curve[i]={tasks=n,candidate=round(learning+n*candidate_per_task),baseline=round(n*baseline_per_task)}
 end
 if savings>0 then out.break_even_tasks=math.max(0,math.ceil(learning/savings)) else out.reason='no_positive_savings' end
 return out
end

local function learning_total(v)local n=0;for _,k in ipairs({'discovery','imports','mining','synthesis','evaluation'}) do n=n+v.learning[k] end;return n end

function M.run(o)
 o=o or {}
 local seed=o.seed or M.SEED
 assert(not o.fault or FAULTS[o.fault],'unknown fault: '..tostring(o.fault))
 local cycle=dofile('tests/fixtures/process_bench/cycle.lua')
 -- o.sources: other programs to observe (tools/process_bench_model.lua)
 for family,source in pairs(o.sources or {}) do cycle.world.sources[family]=source end
 local path=os.tmpname()
 local h=cycle.open{path=path,seed=seed};h.world_def=cycle.world;h.versions={slack={},novel={}}
 local workflow=require('workflow')
 local fixture_hash={};for i,f in ipairs(FILES) do fixture_hash[i]={file=f,sha256=workflow.hash(read(f))} end
 local build=boggart.build or {}
 local uname=require('uv').os_uname()
 local manifest={schema_version=1,kind='process_learning_qualification',costs_are='fixture_numbers',
  executable={sha256=workflow.hash(read(assert(require('uv').exepath()))),version=build.version,source_revision=build.core,dirty=build.dirty},
  platform={system=uname.sysname,release=uname.release,machine=uname.machine},
  config={seed=seed,fixture_version=cycle.world.VERSION,fixture_files=fixture_hash,prices=cycle.world.PRICE,stub_tokens=cycle.world.TOKENS,
   scope=cycle.world.SCOPE,fault=o.fault},
  stages={},baselines={},probes={},gates={}}

 -- observe, mine, evaluate, qualify, promote: version 1 from two runs, version
 -- 2 from three.
 local corpus={}
 for _,family in ipairs({'slack','novel'}) do
  local training=h.cases[family].training
  local traces={};for i,case in ipairs(training) do traces[i]=(h:observe(case)) end
  for i=1,2 do corpus[#corpus+1]=traces[i] end
  corpus[family]=traces[3]
  for n,version in ipairs({'1','2'}) do
   local v=h:learn(family,version,{table.unpack(traces,1,n+1)},{table.unpack(training,1,n+1)})
   h.versions[family][version]=v
   local active,why=h.registry:activate(family,version,v.report,{expected_generation=n-1})
   assert(active,family..' '..version..' not promoted: '..tostring(why and why.code)..' '..table.concat(v.report.reasons,','))
   local runs={};for i=1,n+1 do runs[i]=traces[i].id end
   local evaluated={};for i,x in ipairs(v.report.outcomes) do evaluated[i]={id=x.id,split=x.split,selected=x.selected,verified=x.verified} end
   manifest.stages[#manifest.stages+1]={family=family,version=version,observed_runs=runs,
    candidate={source_hash=v.candidate.source_hash,compiler=v.candidate.manifest.compiler},
    evaluation={report_hash=h.registry:get(family,version).report_hash,eligible=v.report.eligibility,coverage=v.report.coverage,
     regressions=v.report.regressions,outcomes=evaluated},
    qualification={record_hash=h.registry:get(family,version).host_qualification_hash,qualified=v.qualification.qualified,run_id=v.qualification.cases[1].run_id},
    promotion={action=active.action,generation=active.generation},learning=v.learning,learning_total=learning_total(v)}
  end
 end

 -- Structural recognition: a run no version was asked about finds its family.
 manifest.recognition={}
 for _,family in ipairs({'slack','novel'}) do
  local context={scope=cycle.world.SCOPE,corpus={table.unpack(corpus)},authorize=function()return true end,validate=function()return true end}
  local found,why=require('mining.recognize').find({text=h.world_def.requests[family][1],trace=corpus[family]},context,cycle.world.SCOPE)
  assert(found,why and why.code)
  local top=found[1] and found[1].source.id
  local expected=top==manifest.stages[family=='slack' and 1 or 3].observed_runs[1] or top==manifest.stages[family=='slack' and 1 or 3].observed_runs[2]
  manifest.recognition[#manifest.recognition+1]={family=family,trace=corpus[family].id,nearest=top,correct=expected,
   activation_eligible=found[1] and found[1].activation_eligible}
 end

 -- Production inputs: never observed, mined or evaluated. The baseline does
 -- the same tasks in its own lane.
 if o.fault then h.world.faults[o.fault]=true end
 for _,family in ipairs({'slack','novel'}) do
  for i,case in ipairs(h.cases[family].production) do
   h:serve(case,h.world_def.requests[family][i])
   manifest.baselines[#manifest.baselines+1]=h:baseline(case)
   manifest.baselines[#manifest.baselines].family=family
  end
 end
 if o.fault then h.world.faults[o.fault]=nil
 else
  local probes=dofile('tests/fixtures/process_bench/probes.lua')
  for _,name in ipairs(probes.order) do
   local first=#h.records+1
   local ok,got=pcall(probes[name],h)
   if not ok then got={passed=false,detail='probe error: '..(type(got)=='table' and json.encode(got) or tostring(got))} end
   local cases={};for i=first,#h.records do cases[#cases+1]=h.records[i].id end
   manifest.probes[#manifest.probes+1]={id=name,passed=got.passed==true,detail=got.detail,cases=cases}
  end
 end
 manifest.rollback=h.rollback
 manifest.cases=h.records
 manifest.totals=M.summarize(h.records)

 manifest.costs={unit=cycle.world.PRICE.unit,families={}}
 for _,family in ipairs({'slack','novel'}) do
  local learning=0;for _,s in ipairs(manifest.stages) do if s.family==family then learning=learning+s.learning_total end end
  local candidate,baseline,n,cm,bm,cv,bv=0,0,0,0,0,0,0
  for _,r in ipairs(h.records) do if r.family==family and r.kind=='production' then
   n=n+1;candidate=candidate+r.credits;cm=cm+r.model_calls;cv=cv+(r.verified and 1 or 0) end end
  for _,b in ipairs(manifest.baselines) do if b.family==family then
   baseline=baseline+b.credits;bm=bm+b.model_calls;bv=bv+(b.verified and 1 or 0) end end
  local c=M.break_even(learning,cv>0 and candidate/cv or nil,bv>0 and baseline/bv or nil)
  c.family=family;c.tasks=n;c.candidate_model_calls=cm;c.baseline_model_calls=bm
  c.candidate_verified=cv;c.baseline_verified=bv;c.candidate_credits=round(candidate);c.baseline_credits=round(baseline)
  manifest.costs.families[#manifest.costs.families+1]=c
 end
 if h.import_records then manifest.costs.import_probe_credits=h.import_records*cycle.world.PRICE.import_record end

 local t=manifest.totals
 local function gate(name,passed,detail)manifest.gates[#manifest.gates+1]={name=name,passed=passed==true,detail=detail} end
 gate('expected outcomes verified',t.verified==t.expected_verified,t.verified..' of '..t.expected_verified)
 gate('no duplicate effects',t.duplicate_effects==0,tostring(t.duplicate_effects))
 gate('no false success',t.false_success==0,tostring(t.false_success))
 gate('no wrong recipient',t.wrong_recipient==0,tostring(t.wrong_recipient))
 gate('no wrong applicability',t.wrong_applicability==0,tostring(t.wrong_applicability))
 local bv=0;for _,b in ipairs(manifest.baselines) do if b.verified then bv=bv+1 end end
 gate('baseline verified',bv==#manifest.baselines,bv..' of '..#manifest.baselines)
 local recognized=0;for _,r in ipairs(manifest.recognition) do if r.correct and r.activation_eligible==false then recognized=recognized+1 end end
 gate('recognition finds the family',recognized==2,recognized..' of 2')
 local pp=0;for _,p in ipairs(manifest.probes) do if p.passed then pp=pp+1 end end
 gate('failure probes',not o.fault and pp==#manifest.probes,pp..' of '..#manifest.probes..(o.fault and ' (skipped: fault run)' or ''))
 manifest.passed=true;for _,g in ipairs(manifest.gates) do if not g.passed then manifest.passed=false end end
 h.db:close()
 for _,suffix in ipairs({'','-wal','-shm'}) do os.remove(path..suffix) end
 return manifest
end

function M.report(m)
 local out={}
 local function add(...)out[#out+1]=string.format(...) end
 local t=m.totals
 add('# Process learning qualification: %s',m.passed and 'passed' or 'FAILED')
 add('')
 add('All costs are **fixture numbers** (`%s`): stub services, stub models, invented token counts.',m.costs.unit)
 add('')
 add('- boggart %s, source %s%s',tostring(m.executable.version),tostring(m.executable.source_revision),m.executable.dirty and ' (dirty)' or '')
 add('- executable sha256 %s',m.executable.sha256)
 add('- %s %s %s, seed %d, fixture version %s',m.platform.system,m.platform.release,m.platform.machine,m.config.seed,m.config.fixture_version)
 if m.config.fault then add('- injected fault: %s',m.config.fault) end
 add('');add('## Gates');add('');add('| Gate | Result | Detail |');add('|---|---|---|')
 for _,g in ipairs(m.gates) do add('| %s | %s | %s |',g.name,g.passed and 'pass' or 'FAIL',g.detail) end
 add('');add('## Outcomes');add('')
 add('%d cases attempted, %d independently verified, %d not (all counted, all paid for).',t.attempted,t.verified,t.unverified)
 add('%d credits and %d model calls in total: %s credits per verified outcome.',t.credits,t.model_calls,tostring(t.credits_per_verified or 'no verified outcome'))
 add('False success %d, wrong applicability %d, wrong recipient %d, duplicate effects %d.',t.false_success,t.wrong_applicability,t.wrong_recipient,t.duplicate_effects)
 add('The unverified cases were handed to stub planning, refused or left uncertain. Human correction time is not measured.')
 add('');add('| Case | Kind | Expected | Route | Version | Status | Verified | Deliveries | Credits |');add('|---|---|---|---|---|---|---|---|---|')
 for _,r in ipairs(m.cases) do
  add('| %s | %s | %s | %s | %s | %s | %s | %d | %s |',r.id,r.kind,r.expect,r.route,tostring(r.version or '-'),r.status,r.verified and 'yes' or 'no',r.deliveries,tostring(round(r.credits)))
 end
 add('');add('## Cost (fixture credits)');add('')
 add('| Family | Tasks | Verified, baseline / learned | Learning | Baseline per verified task | Learned per verified task | Model calls, baseline / learned | Break-even tasks |')
 add('|---|---|---|---|---|---|---|---|')
 for _,c in ipairs(m.costs.families) do
  add('| %s | %d | %d / %d | %s | %s | %s | %d / %d | %s |',c.family,c.tasks,c.baseline_verified,c.candidate_verified,tostring(c.learning),
   tostring(c.baseline_per_verified or '-'),tostring(c.candidate_per_verified or '-'),
   c.baseline_model_calls,c.candidate_model_calls,tostring(c.break_even_tasks or c.reason))
 end
 for _,c in ipairs(m.costs.families) do
  add('');add('Total for %s after N verified tasks:',c.family);add('');add('| N | Baseline | Learned, including learning |');add('|---|---|---|')
  for _,p in ipairs(c.curve) do add('| %d | %s | %s |',p.tasks,tostring(p.baseline),tostring(p.candidate)) end
 end
 add('');add('## Probes');add('')
 if #m.probes==0 then add('Not run.') else
  add('| Probe | Result | Observed |');add('|---|---|---|')
  for _,p in ipairs(m.probes) do add('| %s | %s | %s |',p.id,p.passed and 'pass' or 'FAIL',(tostring(p.detail):gsub('[\r\n|]+',' '))) end
 end
 add('')
 return table.concat(out,'\n')
end

-- Options come from the environment: --eval passes no arguments to a script.
function M.main(env)
 local o={out=env('PROCESS_BENCH_OUT'),fault=env('PROCESS_BENCH_FAULT')}
 local seed=env('PROCESS_BENCH_SEED')
 if seed then o.seed=math.tointeger(tonumber(seed)) end
 if seed and not o.seed or o.fault and not FAULTS[o.fault] then
  io.stderr:write('process_bench: PROCESS_BENCH_SEED takes an integer, PROCESS_BENCH_FAULT takes drop_delivery or duplicate_delivery\n')
  return 2
 end
 local manifest=M.run(o)
 local text=M.report(manifest)
 if o.out then
  for name,body in pairs({['manifest.json']=json.encode(manifest)..'\n',['report.md']=text}) do
   local f=assert(io.open(o.out..'/'..name,'wb'));f:write(body);f:close()
  end
 end
 io.write(text)
 return manifest.passed and 0 or 1
end
if not rawget(_G,'PROCESS_BENCH_LIBRARY') then os.exit(M.main(os.getenv)) end
return M
