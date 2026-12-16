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
-- a restart: memory is gone, the store is not
perm.pending={}
approvals.recover()
local listed
for _,it in ipairs(approvals.list())do if it.id==id then listed=it end end
ck(listed and listed.orphaned==true and listed.source=='waitpoint','after clearing memory the ask is still listed, as an orphan')
eq(#approvals.list({thread_id='t_bbbb'}),1,'listed under its thread')
local res,code=approvals.decide(id,'always')
eq(code,'unsupported_decision','an orphan takes allow or deny only')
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
perm.pending={};approvals.recover()
res=approvals.decide(id2,'allow')
eq(res and res.outcome,'queued','approving an orphan queues its replay')
eq(#replays,1,'one replay queued')
eq(replays[1]and replays[1].request_id,id2,'for that ask')
row=json.decode(store.kv_get('approval:'..id2)or '{}')
eq(row.state,'applying','the row is marked applying before it runs')
approvals.replayed(replays[1],true,'ok')
eq(store.kv_get('approval:'..id2),nil,'the row goes once the replay ends')
eq(count('thread:approval_applied',function(d)return d.request_id==id2 and d.ok==true end),1,'the outcome is on the thread')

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
