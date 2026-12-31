-- termbench_sampler.lua -- what the benchmark's process sampler says of a
-- process it cannot measure. It used to answer "cannot sample live PID N" for
-- a failed system call, a process that has exited and one without resident
-- memory alike, so a gate that failed once could not be explained. The third
-- cannot be made to order: `termbench_sample --self-test` covers its wording.
local uv=require 'uv'
local sampler=assert(os.getenv('BMUX_SYSTEM_SAMPLER'),'BMUX_SYSTEM_SAMPLER required')
local function run(command)
  local p=assert(io.popen(command..' 2>&1; echo "rc=$?"'));local out=p:read('a');p:close();return out
end
local function sample(pid)return run("'"..sampler.."' "..pid)end

local out=sample(('%d'):format(uv.os_getpid()))
assert(out:find('"rss_bytes":[1-9]')and out:find('rc=0',1,true),'a live process is measured: '..out)

-- A PID nobody has: a child that has ended and been waited for.
local gone=run('sh -c "exit 0" & p=$!; wait $p; echo $p'):match('^(%d+)')
out=sample(gone)
assert(out:find('cannot sample PID '..gone..': ',1,true)and out:find('%(errno %d+%)')and out:find('rc=1',1,true),
  'no such process names the system error: '..out)

-- One that has exited and not been waited for: its parent became a sleep.
local pipe=uv.new_pipe(false);local text=''
local parent=assert(uv.spawn('/bin/sh',{args={'-c','sh -c "exit 0" & echo $!; exec sleep 60'},stdio={nil,pipe,nil}},function()end))
uv.read_start(pipe,function(_,data)text=text..(data or '')end)
local overdue=false;local timer=uv.new_timer();timer:start(30000,0,function()overdue=true end)
while not text:find('\n')and not overdue do uv.run('once')end
local zombie=assert(text:match('^(%d+)\n'),'the child was started')
local tick=uv.new_timer();tick:start(20,20,function()end)
-- on its way out it has no memory left and has not exited yet: that is no answer
repeat out=sample(zombie);uv.run('once')until out:find('has exited',1,true)or overdue
parent:kill('sigkill');timer:close();tick:close()
assert(out:find('cannot sample PID '..zombie..': the process has exited\n',1,true),'an exited process is named so: '..out)
print('process sampler: a missing and an exited process are told apart')
os.exit(0)
