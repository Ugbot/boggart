-- perm_waitpoint: a durable ask is a waitpoint in the store (BSWARM-43), so it
-- outlives the process that parked it.
--   1. perm.track of a durable record writes approval:<id>; after clearing
--      memory (what a restart does) the ask is still listed, as an orphan,
--      and resolvable: deny removes it and writes the denial.
--   2. a decision made while no serve was up is applied on recovery: the
--      replay is queued exactly once, and a row in "applying" (a replay that
--      was cut off) is failed, never run again ("outcome unknown", not twice).
--   3. a row whose stored input does not match its input_hash is not run.
--   4. every waitpoint keeps its deadline: past it, it expires.
local json=require 'json';local perm=require 'perm';local approvals=require 'approvals'
local fails=0
local function ck(c,msg)if not c then fails=fails+1;io.write('  FAIL: ',msg,'\n')end;return c end
local function eq(a,b,msg)return ck(a==b,string.format('%s (got %s, want %s)',msg,tostring(a),tostring(b)))end
local store=bog.store
local replays={}
local events={}
local h=bog.events.on('*',function(name,d)
  if name:find('^approval:')or name:find('^thread:approval')then events[#events+1]={name=name,data=d}end
end)
local function count(name,pred)local n=0;for _,e in ipairs(events)do if e.name==name and(not pred or pred(e.data))then n=n+1 end end;return n end
-- clean slate in this test home
for _,row in ipairs(approvals.waitpoints.list())do approvals.waitpoints.del(row.request_id)end
approvals.start{enqueue_replay=function(row)replays[#replays+1]=row;return 'replay-'..#replays end}

-- 1 ---------------------------------------------------------------------------
local rec=perm.request('write',{path='wp.txt',content='hello\n'})
rec.serve_job,rec.thread_id,rec.durable,rec.deadline='job-1','t_bbbb',true,os.time()+600
local id=perm.track(rec)
local raw=store.kv_get('approval:'..id)
ck(type(raw)=='string','the ask is a waitpoint in the store')
local row=raw and json.decode(raw)or {}
eq(row.tool,'write','waitpoint tool');eq(row.thread_id,'t_bbbb','waitpoint thread')
eq(row.input_hash,approvals.input_hash('write',{path='wp.txt',content='hello\n'}),'waitpoint input_hash')
eq(row.deadline,rec.deadline,'waitpoint deadline')
ck(type(row.diff)=='table','waitpoint keeps the hunk')
-- a restart: memory is gone, the store is not, and the process has a new
-- identity (the same pid under a new tag is a different, later process)
perm.pending={};perm.retag()
approvals.recover()
local listed
for _,it in ipairs(approvals.list())do if it.id==id then listed=it end end
ck(listed and listed.orphaned==true and listed.source=='waitpoint','after clearing memory the ask is still listed, as an orphan')
eq(#approvals.list({thread_id='t_bbbb'}),1,'listed under its thread')
-- an orphan with no thread has nowhere to hold an "always" (BMUX-246)
local lone=perm.request('write',{path='lone.txt',content='x\n'})
lone.serve_job,lone.durable,lone.deadline='job-0',true,os.time()+600
local lone_id=perm.track(lone)
perm.pending={};perm.retag();approvals.recover()
local res,code=approvals.decide(lone_id,'always')
eq(code,'unsupported_decision','a thread-less orphan takes deny only, not always')
approvals.decide(lone_id,'deny')
res=approvals.decide(id,'deny')
eq(res and res.outcome,'denied','deny resolves the orphan')
eq(store.kv_get('approval:'..id),nil,'and removes its waitpoint')
eq(count('thread:approval_decided',function(d)return d.request_id==id and d.decision=='reject'end),1,'the denial is written to the thread')
eq(#replays,0,'a denial runs nothing')
res,code=approvals.decide(id,'allow')
eq(code,'stale_request','deciding it again is stale')

-- approve an orphan: queued once, the row marked applying first
rec=perm.request('write',{path='wp2.txt',content='two\n'})
rec.thread_id,rec.durable,rec.deadline='t_bbbb',true,os.time()+600
local id2=perm.track(rec)
perm.pending={};perm.retag();approvals.recover()
res=approvals.decide(id2,'allow')
eq(res and res.outcome,'queued','approving an orphan queues its replay')
eq(#replays,1,'one replay queued')
eq(replays[1]and replays[1].request_id,id2,'for that ask')
row=json.decode(store.kv_get('approval:'..id2)or '{}')
eq(row.state,'applying','the row is marked applying before it runs')
approvals.replayed(replays[1],true,'ok')
eq(store.kv_get('approval:'..id2),nil,'the row goes once the replay ends')
eq(count('thread:approval_applied',function(d)return d.request_id==id2 and d.ok==true end),1,'the outcome is on the thread')

-- "always" on an orphan with a thread (BMUX-246): its replay is queued like
-- an allow, and the grant is on that thread only, never the process
rec=perm.request('bash',{command='true'})
rec.thread_id,rec.durable,rec.deadline='t_cccc',true,os.time()+600
local id3=perm.track(rec)
perm.pending={};perm.retag();approvals.recover()
local before=perm.state().tool_policy and perm.state().tool_policy.bash
res=approvals.decide(id3,'always')
eq(res and res.outcome,'queued','always on an orphan with a thread queues its replay')
eq(replays[#replays]and replays[#replays].request_id,id3,'for that ask')
eq(require('threadmode').grants_for('t_cccc').bash,'allow','the grant is on its thread')
eq(require('threadmode').grants_for('t_bbbb').bash,nil,'not on another thread')
eq(perm.state().tool_policy and perm.state().tool_policy.bash,before,'and the process tool_policy is unchanged')
approvals.replayed(replays[#replays],true,'ok')

-- 2 ---------------------------------------------------------------------------
local function put(r)store.kv_set('approval:'..r.request_id,json.encode(r))end
local input={path='down.txt',content='decided while down\n'}
put{v=1,request_id='perm:old.1',tool='write',input=input,input_hash=approvals.input_hash('write',input),
  thread_id='t_bbbb',created=os.time(),deadline=os.time()+600,state='decided',decision='approve'}
put{v=1,request_id='perm:old.2',tool='write',input=input,input_hash=approvals.input_hash('write',input),
  thread_id='t_bbbb',created=os.time(),deadline=os.time()+600,state='applying',decision='approve'}
replays={}
approvals.recover()
eq(#replays,1,'a decision made while down is applied once on recovery')
eq(replays[1]and replays[1].request_id,'perm:old.1','the decided row')
eq(store.kv_get('approval:perm:old.2'),nil,'a row cut off while applying is dropped')
eq(count('thread:approval_applied',function(d)return d.request_id=='perm:old.2' and d.ok==false end),1,
  'and reported as outcome unknown, not run again')
approvals.recover()
eq(#replays,1,'a second recovery runs nothing again')
approvals.replayed(replays[1],true,'ok')

-- 3 ---------------------------------------------------------------------------
put{v=1,request_id='perm:old.3',tool='write',input={path='x.txt',content='tampered'},
  input_hash=approvals.input_hash('write',{path='x.txt',content='original'}),
  thread_id='t_bbbb',created=os.time(),deadline=os.time()+600,state='pending'}
replays={}
approvals.recover()
res=approvals.decide('perm:old.3','allow')
eq(res and res.outcome,'failed','a different input_hash is not reused')
eq(#replays,0,'and nothing runs')
eq(store.kv_get('approval:perm:old.3'),nil,'its row is gone')

-- 4 ---------------------------------------------------------------------------
put{v=1,request_id='perm:old.4',tool='write',input=input,input_hash=approvals.input_hash('write',input),
  thread_id='t_bbbb',created=os.time()-20,deadline=os.time()-1,state='pending'}
approvals.recover()
eq(store.kv_get('approval:perm:old.4'),nil,'a waitpoint past its deadline expires')
eq(count('thread:approval_expired',function(d)return d.request_id=='perm:old.4'end),1,'and says so on its thread')

-- 5 ---------------------------------------------------------------------------
-- Several serves share one home's kv store. A row is only an orphan when its
-- owner is gone; every state change is a compare-and-set on the row as read.
local uv=require 'uv'
local host=uv.os_gethostname()
local live_pid=uv.os_getppid and uv.os_getppid() or 1
local p=io.popen('sh -c "echo \\$\\$"');local dead_pid=tonumber(p:read('l'));p:close()
ck(approvals.owner_alive({tag='zz',pid=live_pid,host=host}),'a live pid on this host is a live owner')
ck(not approvals.owner_alive({tag='zz',pid=dead_pid,host=host}),'a dead pid is not')
ck(not approvals.owner_alive({tag='old',pid=uv.os_getpid(),host=host}),'this pid under an older tag is a dead process')
ck(approvals.owner_alive(approvals.owner()),'this process is alive')
ck(not approvals.owner_alive(nil),'a row with no owner has none alive')
ck(approvals.owner_alive({tag='zz',pid=1,host='elsewhere.invalid'},{state='pending',deadline=os.time()+600}),
  'another host is trusted until the deadline')
ck(not approvals.owner_alive({tag='zz',pid=live_pid,host=host},{state='pending',deadline=os.time()-approvals.OWNER_GRACE_S-5}),
  'a pending row well past its deadline is dead whoever holds its pid')
-- BMUX-235 (c): macOS renames the host on a network change. An owner recorded
-- on this machine under its old hostname is still this machine (the stable
-- machine id says so), so its dead pid is dead now, not at deadline + grace.
local mid=approvals.machine_id()
local function has_id_source()
  if uv.os_uname and uv.os_uname().sysname=='Darwin' then return true end
  -- a container image ships the file empty: no id there
  local f=io.open('/etc/machine-id');if f then local id=f:read('l');f:close();return id~=nil and id~='' end
  return false
end
if has_id_source() then
  ck(type(mid)=='string' and mid~='','this machine has a stable machine id ('..tostring(mid)..')')
end
if mid then
  eq(approvals.owner().mid,mid,'an owner records the machine id')
  ck(not approvals.owner_alive({tag='zz',pid=dead_pid,host='before-rename.invalid',mid=mid},
    {state='pending',deadline=os.time()+600}),
    'a dead owner on this machine under its old hostname is dead at once')
  ck(approvals.owner_alive({tag='zz',pid=live_pid,host='before-rename.invalid',mid=mid},
    {state='pending',deadline=os.time()+600}),
    'a live owner on this machine under its old hostname is alive')
  ck(approvals.owner_alive({tag='zz',pid=dead_pid,host=host,mid='mac:0000000000000000ffffffffffffffff'},
    {state='pending',deadline=os.time()+600}),
    'another machine under the same hostname is not probed: trusted until the deadline')
end
-- BMUX-303: a machine id can be shared (a container that mounts the host's, a
-- cloned VM). Where the pid space is known (Linux: boot id and pid
-- namespace) it decides, and a pid from another one is never probed here.
do
  local TS=require 'threadstore'
  local real_mid,real_space=TS.machine_id,TS.pid_space
  TS.machine_id=function()return 'mid:shared'end
  TS.pid_space=function()return 'boot-1 pid:[1]'end
  local soon={state='pending',deadline=os.time()+600}
  eq(approvals.owner().space,'boot-1 pid:[1]','an owner records its pid space')
  local function owner(pid,h,space)return {tag='zz',pid=pid,host=h,mid='mid:shared',space=space}end
  ck(approvals.owner_alive(owner(dead_pid,'c0ffee','boot-1 pid:[2]'),soon),
    'a container on this machine id is not judged by our pids')
  ck(approvals.owner_alive(owner(dead_pid,'clone.invalid','boot-2 pid:[1]'),soon),
    'nor is a cloned VM')
  ck(not approvals.owner_alive(owner(dead_pid,'old-name','boot-1 pid:[1]'),soon),
    'the same pid space under an old hostname is probed: a dead owner is dead at once')
  ck(approvals.owner_alive(owner(live_pid,'old-name','boot-1 pid:[1]'),soon),'and a live one alive')
  ck(not approvals.owner_alive(owner(dead_pid,host,'boot-0 pid:[1]'),soon),
    'an owner from before a reboot (same machine, same name) is dead at once')
  ck(not approvals.owner_alive(owner(dead_pid,host,nil),soon),'a row from before the space was kept is judged as it was')

  -- leases (threadstore) judge "this machine" the same way
  local me=uv.os_getpid()
  local t=assert(TS.create{title='lease'}).id
  local function lease_row(pid,h,mid,space)
    assert(bog.db:run('UPDATE threads SET owner_pid=?,owner_host=?,owner_mid=?,owner_space=?,lease_until=? WHERE id=?',
      {pid,h,mid,space,(os.time()+600)*1000,t}))
  end
  lease_row(dead_pid,'old-name','mid:shared','boot-1 pid:[1]')
  ck(not TS.lease_live(t),'a dead holder under the old hostname frees its lease at once')
  lease_row(live_pid,'old-name','mid:shared','boot-1 pid:[1]')
  ck(TS.lease_live(t),'a live holder under the old hostname keeps it')
  ck(TS.lease_other(t,me)~=nil and not TS.lease(t,me,30),'against us')
  lease_row(dead_pid,'c0ffee','mid:shared','boot-1 pid:[2]')
  ck(TS.lease_live(t) and not TS.lease(t,me,30),'a container holder is trusted until its lease expires')
  -- our own lease, taken before this machine was renamed
  lease_row(me,'old-name','mid:shared','boot-1 pid:[1]')
  eq(TS.lease_other(t,me),nil,'our lease from before a rename is still ours')
  -- an earlier run in this home left its thread leased, for ten minutes
  bog.db:run('UPDATE threads SET session_id=NULL WHERE session_id=4242')
  bog.db:run('UPDATE threads SET session_id=4242 WHERE id=?',{t})
  eq(store.session_owner(4242),nil,'so the session is not held by another process')
  local got=TS.lease(t,me,30)
  ck(got and got.owner_host==host,'it renews under the new name')
  lease_row(me,'old-name','mid:shared','boot-1 pid:[1]')
  ck(TS.release(t,me)==true and TS.get(t).owner_pid==nil,'and is released')
  -- the same pid number in another container is not us
  lease_row(me,'c0ffee','mid:shared','boot-1 pid:[2]')
  ck(TS.lease_other(t,me)~=nil and not TS.release(t,me),'our pid number in another container is not our lease')
  -- no pid space (macOS): the machine id carries a rename
  TS.pid_space=function()return nil end
  bog.db:run('UPDATE threads SET owner_pid=?,owner_host=?,owner_mid=?,owner_space=NULL,lease_until=? WHERE id=?',
    {dead_pid,'old-name','mid:shared',(os.time()+600)*1000,t})
  ck(not TS.lease_live(t),'with no pid space the machine id says it is this machine')
  bog.db:run('UPDATE threads SET owner_mid=NULL WHERE id=?',{t})
  ck(TS.lease_live(t),'a row with neither is judged by its hostname')
  TS.machine_id,TS.pid_space=real_mid,real_space
end
-- tool input is part of the row, so a live owner's ask must stay its own
local function live_row(rid,owner,extra)
  local r={v=1,request_id=rid,tool='write',input=input,input_hash=approvals.input_hash('write',input),
    thread_id='t_bbbb',created=os.time(),deadline=os.time()+600,state='pending',owner=owner}
  for k,v in pairs(extra or {})do r[k]=v end
  put(r);return r
end
replays,events={},{}
live_row('perm:live.1',{tag='other',pid=live_pid,host=host})
approvals.recover()
local seen=false
for _,it in ipairs(approvals.list())do if it.id=='perm:live.1' then seen=true end end
ck(not seen,'an ask parked by a live serve is not listed as an orphan by another')
res,code=approvals.decide('perm:live.1','deny')
eq(code,'stale_request','denying a live serve\'s ask from another serve is refused')
res,code=approvals.decide('perm:live.1','allow')
eq(code,'stale_request','and so is allowing it')
ck(store.kv_get('approval:perm:live.1')~=nil,'its row is untouched')
eq(#replays,0,'nothing replayed')
eq(count('thread:approval_decided',function(d)return d.request_id=='perm:live.1' end),0,'no denial written')
-- the owner dies: on the next look the ask is an orphan
put{v=1,request_id='perm:live.1',tool='write',input=input,input_hash=approvals.input_hash('write',input),
  thread_id='t_bbbb',created=os.time(),deadline=os.time()+600,state='pending',owner={tag='other',pid=dead_pid,host=host}}
seen=false
for _,it in ipairs(approvals.list())do if it.id=='perm:live.1' then seen=it end end
ck(seen and seen.orphaned==true,'once its owner is gone it is listed, without a restart of this process')
-- the owner settles it first (another serve answered it): a stale copy is not reused
store.kv_del('approval:perm:live.1')
res,code=approvals.decide('perm:live.1','allow')
eq(code,'stale_request','an orphan settled elsewhere is stale, read from the store not from memory')
eq(#replays,0,'and is not replayed')
seen=false
for _,it in ipairs(approvals.list())do if it.id=='perm:live.1' then seen=true end end
ck(not seen,'and no longer listed')
-- compare-and-set: two deciders on one orphan, one wins
live_row('perm:race.1',{tag='gone',pid=dead_pid,host=host})
local snap=approvals.waitpoints.get('perm:race.1')
res=approvals.decide('perm:race.1','allow')
eq(res and res.outcome,'queued','the first decider claims it')
ck(not approvals.waitpoints.cas('perm:race.1',snap._raw,nil),'a second process holding the old row cannot delete it')
res,code=approvals.decide('perm:race.1','deny')
eq(code,'stale_request','nor deny it after the claim')
eq(#replays,1,'one replay')
local claim=approvals.waitpoints.get('perm:race.1')
eq(claim and claim.state,'applying','the claim is applying')
ck(claim and claim.owner and claim.owner.pid==uv.os_getpid(),'owned by the claimer')
approvals.recover()
ck(store.kv_get('approval:perm:race.1')~=nil,'a live claimer\'s applying row survives another recover')
-- the replay could not start (the thread was leased elsewhere): pending again, not lost
approvals.replayed(replays[1],false,'conflict','conflict: thread t_bbbb is leased by pid 1')
local back=approvals.waitpoints.get('perm:race.1')
eq(back and back.state,'pending','a replay that never started puts the ask back')
eq(back and back.owner and back.owner.pid,dead_pid,'owned by whoever parked it')
eq(count('thread:approval_deferred',function(d)return d.request_id=='perm:race.1' end),1,'and says so on the thread')
eq(count('thread:approval_applied',function(d)return d.request_id=='perm:race.1' end),0,'nothing claims it was applied')
seen=false
for _,it in ipairs(approvals.list())do if it.id=='perm:race.1' then seen=true end end
ck(seen,'it is listed again')
res=approvals.decide('perm:race.1','deny')
eq(res and res.outcome,'denied','and can still be answered')
-- an applying row whose owner died: failed once, even with two recovers
live_row('perm:cut.1',{tag='gone',pid=dead_pid,host=host},{state='applying',decision='approve'})
approvals.recover();approvals.recover()
eq(count('thread:approval_applied',function(d)return d.request_id=='perm:cut.1' and d.ok==false end),1,
  'a dead claimer\'s row is failed exactly once')
-- a non-thread orphan offers deny only
live_row('perm:nothread.1',{tag='gone',pid=dead_pid,host=host},{thread_id=json.null})
for _,it in ipairs(approvals.list())do
  if it.id=='perm:nothread.1' then eq(table.concat(it.decisions,','),'deny','a non-thread orphan can only be denied')end
end
res,code=approvals.decide('perm:nothread.1','allow')
eq(code,'unsupported_decision','allow is refused for it')
ck(store.kv_get('approval:perm:nothread.1')~=nil,'and its row stays')
eq((approvals.decide('perm:nothread.1','deny')or{}).outcome,'denied','deny works')

-- 6 ---------------------------------------------------------------------------
-- A process with no serve loop records the decision; the next serve applies it.
replays={}
live_row('perm:later.1',{tag='gone',pid=dead_pid,host=host})
live_row('perm:later.2',{tag='gone',pid=dead_pid,host=host})
approvals.set_replayer(nil)
local ana={principal='human:ana',token='tk_ana'}
res=approvals.decide('perm:later.1','allow',ana)
eq(res and res.outcome,'decided','without a serve loop an allow is recorded')
res=approvals.decide('perm:later.2','deny')
eq(res and res.outcome,'decided','and so is a deny')
local kept=json.decode(store.kv_get('approval:perm:later.1'))
eq(kept.state,'decided','the row says decided')
eq((kept.decided_by or{}).principal,'human:ana','... and by whom, not by which process')
res,code=approvals.decide('perm:later.1','deny')
eq(code,'stale_request','a decided row is not decided again')
eq(#replays,0,'nothing ran yet')
approvals.set_replayer(function(row)replays[#replays+1]=row;return 'replay-'..#replays end)
approvals.recover()
eq(#replays,1,'the next serve applies the recorded allow')
eq(replays[1]and replays[1].request_id,'perm:later.1','that one')
eq(store.kv_get('approval:perm:later.2'),nil,'and the recorded deny')
eq(count('thread:approval_decided',function(d)return d.request_id=='perm:later.2' and d.decision=='reject' end),1,'writing it to the thread')
approvals.recover()
eq(#replays,1,'once')
approvals.replayed(replays[1],true,'ok')
eq(count('thread:approval_applied',function(d)return d.request_id=='perm:later.1'and(d.decided_by or{}).principal=='human:ana'end),1,
  'the outcome names who allowed it')

-- a stopping process keeps its waitpoints
rec=perm.request('write',{path='keep.txt',content='k\n'})
rec.durable,rec.thread_id,rec.deadline=true,'t_bbbb',os.time()+600
local id5=perm.track(rec)
rec.decision,rec.keep_waitpoint='reject',true
perm.settle(rec)
ck(store.kv_get('approval:'..id5)~=nil,'a stop leaves the waitpoint for the next process')
approvals.waitpoints.del(id5)

-- ids are unique across processes
ck(id:match('^perm:%x+%-%d+$')~=nil,'request ids carry a per-process tag ('..tostring(id)..')')

approvals.stop();bog.events.off(h)
if fails>0 then io.write('FAIL perm_waitpoint: ',fails,' check(s)\n');os.exit(1)end
print('perm_waitpoint: ok')
