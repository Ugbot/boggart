-- BSWARM-93: a workflow with deadline_s stops with status 'deadline' once its
-- wall-clock deadline passes: while running, and while parked on a wait that
-- nobody resumes.
local workflow,invoke=require('workflow'),require('invoke')
local passed=0
local function check(v,m) assert(v,m);passed=passed+1 end
local auth=invoke.context{state={mode='auto',guards=false}}
local now=1000
local function clock() return now end
local function start(id,opts) opts=opts or {};opts.authority=auth;return workflow.start(id,opts) end

assert(workflow.register{id='parks',version='1',source=[[return function(ctx) ctx:yield('waiting');return 'resumed' end]]})
assert(workflow.register{id='spins',version='1',source=[[return function(ctx) local n=0;while true do n=n+1 end end]]})
assert(workflow.register{id='swallows',version='1',source=[[return function(ctx)
  for i=1,50 do pcall(function() local n=0;while true do n=n+1 end end) end
  return 'escaped' end]]})
assert(workflow.register{id='quick',version='1',source=[[return function(ctx) ctx:yield('waiting');return 'ok' end]]})

check(not start('parks',{deadline_s=0}),'zero deadline refused')
check(not start('parks',{deadline_s='5'}),'non-numeric deadline refused')
check(not start('parks',{deadline_s=math.huge}),'infinite deadline refused')

-- Parked on a wait, nobody resumes: the next observation sees it stopped.
local parked=assert(start('parks',{deadline_s=30,clock=clock}))
check(parked:snapshot().status=='suspended','parked before the deadline')
now=now+29;check(parked:snapshot().status=='suspended','still parked one second early')
now=now+1
local s=parked:snapshot()
check(s.status=='deadline' and s.error.code=='workflow_deadline' and not s.verified,'parked run stops at its deadline')
check(parked:resume().status=='deadline' and parked:resume().result==nil,'resume after the deadline does not run the rest')

-- Resuming after the deadline stops rather than continuing.
local late=assert(start('parks',{deadline_s=5,clock=clock}))
now=now+10;check(late:resume().status=='deadline','late resume stops with deadline')

-- Within the deadline a run finishes normally.
local ok=assert(start('quick',{deadline_s=5,clock=clock}))
now=now+1;local done=ok:resume()
check(done.status=='succeeded' and done.result=='ok','run inside its deadline succeeds')

-- CPU-bound: the instruction hook checks the clock between quanta.
local ticking=0
local function ticking_clock() ticking=ticking+1;return ticking end
local spin=assert(start('spins',{deadline_s=40,clock=ticking_clock}))
check(spin:snapshot().status=='deadline','busy loop stops at its deadline, not the instruction budget')

-- Source that catches the error meets it again: the deadline is sticky.
ticking=0
local sw=assert(start('swallows',{deadline_s=40,clock=ticking_clock})):snapshot()
check(sw.status=='deadline' and sw.result==nil,'pcall in source cannot outlive the deadline')

-- The real clock and timer: a parked run is stopped by the event loop with
-- no snapshot or resume in between.
local uv=require('uv')
local real=assert(start('parks',{deadline_s=0.05}))
local keep=uv.new_timer();uv.update_time();uv.timer_start(keep,2000,0,function() uv.stop() end)
local seen
-- Read status without the lazy check: the terminal observer records it.
local observed
-- The probe waits for the observer rather than firing once at 200 ms: libuv
-- counts a timer from the loop's cached time, which is old by however long the
-- checks above took, so a single probe could end the loop before the deadline
-- timer was due. keep still ends the wait after 2 s.
local probe=uv.new_timer()
uv.timer_start(probe,200,20,function()
  seen=real:snapshot().status
  if seen=='deadline' and observed then uv.timer_stop(keep);uv.timer_stop(probe) end
end)
local watched=assert(start('parks',{deadline_s=0.05,on_terminal=function(state) observed=state.status;return {} end}))
uv.run('default')
pcall(uv.close,keep);pcall(uv.close,probe)
check(seen=='deadline','real-clock parked run expires')
check(observed=='deadline','timer stops a parked run with nobody observing it')
check(watched and real,'handles retained')
print('workflow_deadline: '..passed..' checks passed')
