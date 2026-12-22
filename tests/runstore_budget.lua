-- runstore_budget: a durable run has one wall-clock deadline and one cumulative
-- instruction budget across every attempt, and a step can retry per policy and
-- then run its declared compensation (BSWARM-97).
--   1. a run past its wall-clock deadline stops, live and at resume;
--   2. replay spends the same budget as the first attempt, so a run that has
--      used its instructions cannot be resumed into a fresh allowance;
--   3. a failed step retries up to its attempts, a run that recovered after a
--      retry replays the failed attempts from the journal without dispatching
--      them again, and a step that keeps failing runs its compensation once;
--   4. an uncertain effect is never retried nor compensated.
local runstore=require('runstore')
local workflow,cap,invoke=require('workflow'),require('capability'),require('invoke')
local db=assert(require('db').open(os.tmpname()))
assert(require('evidence').configure{db=db})
assert(runstore.configure{db=db})
local authority=invoke.context{state={mode='auto',guards=false}}
-- The process gate's stuck-loop guard asks on the third identical call; a
-- declared retry policy is the host's decision, so this fixture turns it off.
require('perm').state().guards=false

local fails,count=0,0
local function check(c,msg) count=count+1;if not c then fails=fails+1;io.write('  FAIL: ',msg,'\n') end end
local function eq(a,b,msg) check(a==b,string.format('%s (got %s, want %s)',msg,tostring(a),tostring(b))) end
local real_clock=workflow.clock

-- A pure adapter that suspends the run the first time it is reached, the way a
-- host adapter waiting on the outside world does.
local paused={}
assert(cap.register({id='budget.pause',version='1',effect='pure',revision='1',reconcile=function()return true end},
  function(args) if not paused[args.key] then paused[args.key]=true;coroutine.yield() end;return true end))

-- ---- 1. wall clock ------------------------------------------------------------
assert(workflow.register{id='budget.spin',version='1',durable='replay-v1',source=[[
return function(ctx) local x=0;while true do x=x+1 end end]]})
local tick=1000
workflow.clock=function() tick=tick+1;return tick end
local spin=assert(workflow.start('budget.spin',{authority=authority,wall_clock=5})):snapshot()
eq(spin.status,'failed','a spinning run stops at its wall-clock deadline')
eq(spin.error and spin.error.code,'workflow_deadline','and says it was the deadline')

assert(workflow.register{id='budget.wait',version='1',durable='replay-v1',capabilities={['budget.pause']='1'},source=[[
return function(ctx) return ctx:step('wait',function() return ctx:call('budget.pause',{key='wall'}).result end) end]]})
local base=50000
workflow.clock=function() return base end
local waiting=assert(workflow.start('budget.wait',{authority=authority,wall_clock=60}))
eq(waiting:snapshot().status,'suspended','the run is waiting on its adapter')
base=base+61
local late,late_why=runstore.resume(waiting:snapshot().id,{authority=authority})
check(late==nil and late_why and late_why.code=='run_deadline','a run whose deadline passed while it was down is not resumed')
base=base-61
local inside=assert(runstore.resume(waiting:snapshot().id,{authority=authority})):snapshot()
eq(inside.status,'succeeded','inside its deadline the same run resumes and finishes')
local _,bad=workflow.start('budget.wait',{authority=authority,wall_clock=-1})
eq(bad and bad.code,'workflow_invalid_budget','a nonpositive wall clock is refused')
workflow.clock=real_clock

-- ---- 2. cumulative instructions -----------------------------------------------
assert(workflow.register{id='budget.work',version='1',durable='replay-v1',capabilities={['budget.pause']='1'},source=[[
return function(ctx)
 local x=0
 for i=1,40000 do x=x+i end
 ctx:step('wait',function() return ctx:call('budget.pause',{key=ctx:resolve('key')}).result end)
 return x
end]]})
-- Measure one pass of the loop: what the journal charged before the pause.
local probe=assert(workflow.start('budget.work',{authority=authority,context={key='probe'}}))
eq(probe:snapshot().status,'suspended','the probe run pauses')
local spent=db:query('SELECT instructions_used FROM durable_runs WHERE id=?',{probe:snapshot().id})[1].instructions_used
check(spent>10000,'the journal charges executed instructions ('..tostring(spent)..')')
-- One pass fits, two do not: a resume replays the loop, which must count.
local budget=math.floor(spent*1.5)
local run=assert(workflow.start('budget.work',{authority=authority,instructions=budget,context={key='cumulative'}}))
eq(run:snapshot().status,'suspended','the first attempt fits the budget')
local replay=assert(runstore.resume(run:snapshot().id,{authority=authority})):snapshot()
eq(replay.status,'failed','the replay runs out of what is left of the budget')
eq(replay.error and replay.error.code,'workflow_budget','and says so')
local again,again_why=runstore.resume(run:snapshot().id,{authority=authority})
check(again==nil and again_why and again_why.code=='run_budget_exhausted','a spent run is not resumed into a fresh allowance')
local roomy=assert(workflow.start('budget.work',{authority=authority,instructions=spent*4,context={key='roomy'}}))
eq(assert(runstore.resume(roomy:snapshot().id,{authority=authority})):snapshot().status,'succeeded','a budget with room for the replay finishes')

-- ---- 3. retries and compensation ----------------------------------------------
local flaky={calls=0,fail_first=2}
assert(cap.register({id='budget.flaky',version='1',effect='write',revision='1'},function(args)
  flaky.calls=flaky.calls+1
  if flaky.calls<=flaky.fail_first then
    -- The provider says the write did not happen: a retry cannot double it.
    return nil,{status='failed',effect_disproven=true,error={code='busy',message='busy'}}
  end
  return {n=flaky.calls}
end))
local undone={}
assert(cap.register({id='budget.undo',version='1',effect='write',revision='1'},function(args)
  undone[#undone+1]=args.why;return true
end))
assert(workflow.register{id='budget.retry',version='1',durable='replay-v1',
  capabilities={['budget.flaky']='1',['budget.undo']='1',['budget.pause']='1'},source=[[
return function(ctx)
 local out=ctx:step('send',function() return ctx:call('budget.flaky',{}).result end,{
   retry={attempts=3},
   compensate=function(c,why) return c:call('budget.undo',{why=why.code}).result end})
 ctx:step('wait',function() return ctx:call('budget.pause',{key=ctx:resolve('key')}).result end)
 return out
end]]})
local ok_run=assert(workflow.start('budget.retry',{authority=authority,context={key='retry-ok'}}))
local snap=ok_run:snapshot()
eq(snap.status,'suspended','the step succeeded on its third attempt and the run went on')
eq(flaky.calls,3,'two failures, then the success: three dispatches')
eq(snap.steps[1].attempts,3,'the step records its attempts')
eq(#undone,0,'a step that recovered is not compensated')
local recovered=assert(runstore.resume(snap.id,{authority=authority})):snapshot()
eq(recovered.status,'succeeded','the run resumes past the retried step')
eq(flaky.calls,3,'replay walks the failed attempts from the journal, dispatching nothing')
eq(recovered.result and recovered.result.n,3,'and returns the recorded success')

flaky.calls,flaky.fail_first=0,99
paused['retry-bad']=true
local bad_run=assert(workflow.start('budget.retry',{authority=authority,context={key='retry-bad'}})):snapshot()
eq(bad_run.status,'failed','a step that keeps failing fails the run')
eq(flaky.calls,3,'after exactly its three attempts')
eq(#undone,1,'its compensation ran once')
eq(undone[1],'busy','with the failure it compensates for')
eq(bad_run.steps[1].compensation,'succeeded','the step records its compensation')

-- ---- 4. uncertain effects -----------------------------------------------------
local unsure=0
assert(cap.register({id='budget.unsure',version='1',effect='write',revision='1'},function()
  unsure=unsure+1;error('connection reset')
end))
assert(workflow.register{id='budget.unsure',version='1',capabilities={['budget.unsure']='1',['budget.undo']='1'},source=[[
return function(ctx)
 return ctx:step('send',function() return ctx:call('budget.unsure',{}).result end,{
   retry={attempts=3},compensate=function(c) return c:call('budget.undo',{why='unsure'}).result end})
end]]})
local unsure_run=assert(workflow.start('budget.unsure',{authority=authority})):snapshot()
check(unsure_run.status~='succeeded','a write that may have happened does not succeed')
eq(unsure,1,'and is not retried')
eq(#undone,1,'nor compensated')
local _,invalid=pcall(function()
  assert(workflow.register{id='budget.badpolicy',version='1',source=[[
return function(ctx) return ctx:step('x',function() return 1 end,{retry={attempts=0}}) end]]})
  return workflow.start('budget.badpolicy',{authority=authority}):snapshot()
end)
eq(invalid and invalid.status,'failed','a retry policy outside 1..10 attempts is refused')

if fails>0 then io.write('FAIL runstore_budget: ',fails,' of ',count,' check(s)\n');os.exit(1) end
print('runstore_budget: '..count..' checks passed')
