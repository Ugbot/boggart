-- process_e2e.lua -- the process-learning cycle from observed runs to rollback
-- (tools/process_bench.lua), and the accounting that reports it (BRAIN-39).
--
-- The cycle runs in this process on stub services. The fault runs are other
-- processes of the same command: they prove the independent verifier and the
-- gates notice a service that lies, so the clean run's zeros mean something.
local count=0
local function check(v,label)assert(v,label);count=count+1 end
local json,uv=require('json'),require('uv')
rawset(_G,'PROCESS_BENCH_LIBRARY',true)
local bench=dofile('tools/process_bench.lua')

-- ---- accounting -----------------------------------------------------------------
-- A case that failed stays in the attempts and in the spend.
local function record(o)
 local r={expect='verified',status='succeeded',verified=true,credits=10,model_calls=1,duplicate_effects=0}
 for k,v in pairs(o or {}) do r[k]=v end;return r
end
local totals=bench.summarize{record(),record{verified=false,status='failed'},record{verified=false,false_success=true},
 record{verified=false,status='uncertain',expect='uncertain',duplicate_effects=1}}
check(totals.attempted==4 and totals.verified==1 and totals.unverified==3,'failures stay in the denominator')
check(totals.credits==40 and totals.credits_per_verified==40,'a verified outcome carries the cost of the failures')
check(totals.false_success==1 and totals.duplicate_effects==1 and totals.expected_verified==3,'false success and duplicates are counted')
check(bench.summarize{record{verified=false,status='failed'}}.credits_per_verified==nil,'no verified outcome has no unit cost')
local curve=bench.break_even(100,10,30)
check(curve.break_even_tasks==5 and curve.curve[1].candidate==100 and curve.curve[1].baseline==0,'break-even pays learning back first')
check(bench.break_even(100,nil,30).reason=='no_verified_outcome','a side that verified nothing has no curve')
check(bench.break_even(100,30,30).break_even_tasks==nil and bench.break_even(100,30,30).reason=='no_positive_savings','no savings never breaks even')

-- ---- the cycle ------------------------------------------------------------------
local m=bench.run()
local report=bench.report(m)
for _,p in ipairs(m.probes) do check(p.passed,'probe '..p.id..': '..tostring(p.detail)) end
for _,g in ipairs(m.gates) do check(g.passed,'gate '..g.name..': '..tostring(g.detail)) end
local verified_candidate_outcomes,expected_outcomes,duplicate_effects=m.totals.verified,m.totals.expected_verified,m.totals.duplicate_effects
assert(verified_candidate_outcomes==expected_outcomes);assert(duplicate_effects==0)
check(m.passed and expected_outcomes>=9,'held-out and recovered tasks were expected to verify')
check(m.totals.attempted==#m.cases and m.totals.attempted>m.totals.verified,'refused and uncertain probes are counted as attempts')

check(#m.stages==4,'two versions of two families were learned')
for _,s in ipairs(m.stages) do
 local label=s.family..' '..s.version
 check(s.candidate.compiler=='source-subset-v1' and #s.observed_runs>=2,label..' was mined from recorded runs')
 check(s.evaluation.eligible and s.evaluation.coverage.fresh_heldout==2 and s.evaluation.coverage.inapplicable==1,label..' passed fresh held-out rows')
 check(s.qualification.qualified and s.promotion.action=='activate' and s.promotion.generation==tonumber(s.version),label..' was qualified and promoted')
end
local seen={}
for _,s in ipairs(m.stages) do for _,o in ipairs(s.evaluation.outcomes) do seen[o.id]=true end end
local by_id={}
for _,r in ipairs(m.cases) do
 by_id[r.id]=r
 if r.kind=='production' then
  check(not seen[r.id],r.id..' is new to the evaluator')
  check(r.version=='2' and r.verified and r.evidence_id and r.selection_evidence_id,r.id..' ran the promoted version and cites its evidence')
 end
end
check(m.rollback.action=='rollback' and by_id['p-drift-recovered'].version=='1','rollback serves the earlier version')
check(by_id['p-restart'].verified and by_id['p-restart'].deliveries==2,'a restarted run finishes without sending twice')
check(by_id['p-transport'].status=='uncertain' and by_id['p-transport'].deliveries==1,'an unanswered send is not repeated')

-- ---- manifest and report --------------------------------------------------------
check(m.executable.sha256:match('^%x+$') and #m.executable.sha256==64 and m.executable.source_revision==boggart.build.core,'exact executable and source')
check(m.config.seed==bench.SEED and #m.config.fixture_files==4 and m.config.prices.unit=='fixture-credit','seed, fixtures and prices are pinned')
check(m.costs_are=='fixture_numbers' and report:find('fixture numbers',1,true),'costs are labelled as fixture numbers')
check(type(json.decode(json.encode(m)))=='table','the manifest is JSON')
for _,c in ipairs(m.costs.families) do
 check(c.learning>0 and c.baseline_per_verified>c.candidate_per_verified and c.break_even_tasks>=1,c.family..' reports learning cost, both sides and break-even')
 check(c.curve[1].candidate==c.learning and #c.curve>=5,c.family..' has a curve that starts at the learning cost')
 check(c.baseline_verified==c.tasks and c.candidate_verified==c.tasks,c.family..' compares two verified sides')
end

-- ---- faults must fail the run ---------------------------------------------------
local function quote(s)return "'"..s:gsub("'","'\\''").."'" end
if package.config:sub(1,1)=='\\' then quote=function(s)return '"'..s..'"' end end
local function faulty(fault)
 local dir=os.tmpname();os.remove(dir);assert(uv.fs_mkdir(dir,448))
 -- Set here and inherited, since a shell prefix would not work on Windows.
 uv.os_setenv('PROCESS_BENCH_FAULT',fault);uv.os_setenv('PROCESS_BENCH_OUT',dir)
 local r=sys.exec(quote(assert(uv.exepath()))..' --eval tools/process_bench.lua 2>&1',150)
 uv.os_unsetenv('PROCESS_BENCH_FAULT');uv.os_unsetenv('PROCESS_BENCH_OUT')
 local f=io.open(dir..'/manifest.json','rb');local text=f and f:read('a');if f then f:close() end
 for _,name in ipairs({'manifest.json','report.md'}) do os.remove(dir..'/'..name) end
 uv.fs_rmdir(dir)
 check(r.code==1,fault..' makes the command exit 1, got '..tostring(r.code)..': '..tostring(r.out):sub(-400))
 return json.decode(assert(text,'manifest written on failure'))
end
local dropped=faulty('drop_delivery')
check(not dropped.passed and dropped.totals.false_success>=1,'a send that never arrived is a false success, not a success')
check(dropped.totals.attempted==7 and dropped.totals.verified<dropped.totals.expected_verified,'and its cases stay in the totals')
local doubled=faulty('duplicate_delivery')
check(not doubled.passed and doubled.totals.duplicate_effects>=1,'a send delivered twice is reported')
print('process_e2e: '..count..' checks passed')
