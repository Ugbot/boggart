-- serve_kill_turn: cancelling a serve turn stops everything the turn started
-- (BMUX-229). Before, cancel and stop dropped only the turn's actor: its
-- sub-agents kept running and its child processes kept writing into the
-- worktree after the turn was reported cancelled. Here a stand-in turn actor
-- spawns a sub-agent, which spawns its own sub-agent and starts a shell that
-- writes a file a second later; serveloop.kill_turn must stop the actors and
-- the process, and the file must never appear. An unrelated actor and an
-- unrelated process survive.
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local proc=require 'proc';local serveloop=require 'serveloop'
local sched=bog.sched or require 'sched'
local dir=assert(uv.fs_mkdtemp(sys.tmpdir()..'/bog-killturn-XXXXXX'))
local fails=0
local function ck(c,msg)if not c then fails=fails+1;io.write('  FAIL: ',msg,'\n')end;return c end
local function eq(a,b,msg)return ck(a==b,string.format('%s (got %s, want %s)',msg,tostring(a),tostring(b)))end
local function forever()while true do coroutine.yield()end end
local late,keep=dir..'/late.txt',dir..'/keep.txt'
local child_proc,other_proc
sched.add('serve:turn:j1',coroutine.create(function()
  sched.add('sub:a',coroutine.create(function()
    sched.add('sub:a:b',coroutine.create(forever))
    child_proc=proc.start({cmd='sleep 1; echo late > '..late})
    forever()
  end))
  forever()
end))
sched.add('bystander',coroutine.create(function()
  other_proc=proc.start({cmd='sleep 1; echo kept > '..keep})
  forever()
end))
for _=1,5 do sched.step(false)end
ck(sched.alive('sub:a')and sched.alive('sub:a:b'),'the sub-agents are running')
ck(child_proc and not child_proc.done,'the sub-agent started a process')
local d=sched.descendants('serve:turn:j1');table.sort(d)
eq(table.concat(d,','),'sub:a,sub:a:b','descendants of the turn')
local actors,procs=serveloop.kill_turn('serve:turn:j1')
eq(actors,3,'the turn and its two sub-agents went')
eq(procs,1,'the sub-agent process was killed')
ck(not sched.alive('serve:turn:j1')and not sched.alive('sub:a')and not sched.alive('sub:a:b'),'none is alive')
ck(sched.alive('bystander'),'an unrelated actor keeps running')
local deadline=uv.hrtime()+3e9
repeat sched.step(false);uv.sleep(20)until (other_proc.done and child_proc.done)or uv.hrtime()>deadline
eq(io.open(late)and 'written'or nil,nil,'nothing the turn started wrote after the cancel')
ck(io.open(keep)~=nil,'the unrelated process finished its write')
sched.kill('bystander')
os.remove(keep);os.remove(late);uv.fs_rmdir(dir)
if fails>0 then io.write('FAIL serve_kill_turn: ',fails,' check(s)\n');os.exit(1)end
print('serve_kill_turn: ok')
