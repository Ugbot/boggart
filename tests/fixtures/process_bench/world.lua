-- The fixture world of the process-learning benchmark: two task families, the
-- stub services they call, and labelled inputs drawn from a pinned seed.
--
-- Everything here is synthetic. No account, network or model is involved, and
-- the token counts are made up, so every cost built on them is a fixture
-- number: it shows how the accounting behaves, not what learning saves anyone.
local M={}
M.VERSION='1'
M.SCOPE='process-bench-e2e'

-- Labels come first and inputs are derived from them, so no check depends on
-- re-running the comparison the workflows make.
local function generator(seed)
 local state=seed
 return function(n)state=(state*1103515245+12345)%2147483648;return (state>>8)%n+1 end
end
local SYLLABLES={'ada','bel','cor','dev','eli','fay','gus','hal','ivo','jun','kai','lua','mei','nor','oli','pia'}
local function people(random,prefix,n)
 local out={}
 for i=1,n do out[i]=prefix..'-'..SYLLABLES[random(#SYLLABLES)]..'-'..i end
 return out
end
local function shuffled(random,list)
 local out={table.unpack(list)}
 for i=#out,2,-1 do local j=random(i);out[i],out[j]=out[j],out[i] end
 return out
end

-- A Slack task: who was expected, who replied, who must be chased.
local function slack(random,id,replied,missing)
 local r,m=people(random,id..'-r',replied),people(random,id..'-m',missing)
 local expected={table.unpack(r)};for _,p in ipairs(m) do expected[#expected+1]=p end
 return {id=id,family='slack',inputs={channel='fixture-channel',period=id,expected=shuffled(random,expected)},
  replied=r,label={missing=m}}
end
-- A novel task: sourced assertions about one character, with planted conflicts.
local function novel(random,id,facts,conflicts)
 local rows,label={},{}
 for i=1,facts do rows[#rows+1]={attribute='attribute-'..i,value='value-'..random(1000)} end
 for i=1,conflicts do
  local other=rows[i].value..'-later'
  rows[#rows+1]={attribute=rows[i].attribute,value=other}
  label[i]={attribute=rows[i].attribute,first=rows[i].value,second=other}
 end
 return {id=id,family='novel',inputs={novel='fixture-novel',character=id},rows=rows,label={conflicts=label}}
end
-- Splits never share an input: the ids seed every name in them.
function M.cases(seed)
 local random=generator(seed)
 -- A probe input depends only on the seed and its id, so a restarted process
 -- rebuilds the same one without replaying the probes before it.
 local function fresh(id)
  local n=seed;for i=1,#id do n=(n*31+id:byte(i))%2147483648 end;return generator(n)
 end
 return {
  slack={
   training={slack(random,'s-train-1',2,2),slack(random,'s-train-2',3,0),slack(random,'s-train-3',1,1)},
   validation={slack(random,'s-validation-1',2,1)},
   heldout={slack(random,'s-heldout-1',0,3),slack(random,'s-heldout-2',4,0)},
   production={slack(random,'s-production-1',3,2),slack(random,'s-production-2',0,5),
    slack(random,'s-production-3',6,0),slack(random,'s-production-4',1,1)},
   probe=function(id,replied,missing)return slack(fresh(id),id,replied,missing) end},
  novel={
   training={novel(random,'n-train-1',3,1),novel(random,'n-train-2',2,0),novel(random,'n-train-3',4,2)},
   validation={novel(random,'n-validation-1',3,2)},
   heldout={novel(random,'n-heldout-1',5,3),novel(random,'n-heldout-2',4,0)},
   production={novel(random,'n-production-1',4,1),novel(random,'n-production-2',6,4),
    novel(random,'n-production-3',5,0)},
   probe=function(id,facts,conflicts)return novel(fresh(id),id,facts,conflicts) end},
 }
end

-- The observed Lua: ordinary code a session wrote for one task, run on that
-- task's inputs. The miner sees these runs, never a held-out one.
M.sources={
slack=[[return {run=function(ctx)
 local expected=ctx:resolve('expected')
 local channel=ctx:resolve('channel')
 local period=ctx:resolve('period')
 local replies=ctx:call('pbench.replies',{channel=channel,period=period})
 local responded={}
 for _,person in ipairs(replies.result.people) do responded[person]=true end
 local missing={}
 for _,person in ipairs(expected) do
  if not responded[person] then
   local sent=ctx:call('pbench.send',{channel=channel,period=period,recipient=person})
   missing[#missing+1]=sent.result.recipient
  end
 end
 if #missing>0 then
  local report=ctx:call('model.pbench_report',{missing=missing})
  return {missing=missing,report=report.result.text}
 end
 return {missing=missing}
end}]],
novel=[[return {run=function(ctx)
 local character=ctx:resolve('character')
 local notes=ctx:call('pbench.assertions',{novel=ctx:resolve('novel'),character=character})
 local seen={}
 local conflicts={}
 for _,row in ipairs(notes.result.rows) do
  local prior=seen[row.attribute]
  if prior and prior~=row.value then
   conflicts[#conflicts+1]={attribute=row.attribute,first=prior,second=row.value}
  end
  if not prior then seen[row.attribute]=row.value end
 end
 if #conflicts>0 then
  local note=ctx:call('model.pbench_note',{conflicts=conflicts})
  return {conflicts=conflicts,note=note.result.text}
 end
 return {conflicts=conflicts}
end}]]}

-- Stub usage in tokens, and the price list that turns it into credits.
M.TOKENS={['model.pbench_plan']=400,['model.pbench_judge']=40,['model.pbench_report']=60,['model.pbench_note']=60}
M.PRICE={unit='fixture-credit',call=1,tokens_per_credit=10,trace=1,import_record=1,aligned_step=1,source_kib=1}
function M.credits(calls)
 local total,models=0,0
 for _,c in ipairs(calls) do
  total=total+M.PRICE.call+(c.tokens or 0)/M.PRICE.tokens_per_credit
  if c.id:match('^model%.') then models=models+1 end
 end
 return total,models
end

local function same(a,b)return require('learning.identity').canonical(a)==require('learning.identity').canonical(b) end
local function set_of(list)local s={};for _,v in ipairs(list) do s[v]=(s[v] or 0)+1 end;return s end
-- The verdict on a finished task, from its label, its result and the deliveries
-- the service saw. It never reads the run's own status as evidence.
function M.verify(case,result,delivered)
 local want=case.label
 local counts=set_of(delivered)
 local duplicates,wrong=0,false
 local expected=set_of(want.missing or {})
 for person,n in pairs(counts) do
  duplicates=duplicates+n-1
  if not expected[person] then wrong=true end
 end
 local complete=true
 for person in pairs(expected) do if not counts[person] then complete=false end end
 local reported
 if type(result)~='table' then reported=false
 elseif case.family=='slack' then
  reported=type(result.missing)=='table' and same(set_of(result.missing),set_of(want.missing))
   and (#want.missing==0)==(result.report==nil)
 else reported=same(result.conflicts,want.conflicts) and (#want.conflicts==0)==(result.note==nil) end
 return {passed=complete and not wrong and duplicates==0 and reported==true,wrong_recipient=wrong,
  duplicated_effects=duplicates,deliveries_complete=complete,result_matches=reported==true}
end

local function reply_page(case)return {people=case.replied,schema='1'} end
local function text_of(id)return 'Stub text from '..id end
-- Stand-ins for the isolated evaluator: one fresh delivery list per example.
function M.mocks(by_id)
 local delivered={}
 local function adapter(id,effect,fn)
  return {id='mock:'..id,revision=M.VERSION,version='1',isolation='mock',effect=effect,model=id:match('^model%.')~=nil,
   call=function(args,meta)return {status='succeeded',result=fn(args,by_id[meta.example_id],meta.example_id),usage={tokens=M.TOKENS[id] or 0}} end}
 end
 local slack_adapters={
  ['pbench.replies']=adapter('pbench.replies','read',function(_,case)return reply_page(case) end),
  ['pbench.send']=adapter('pbench.send','write',function(a,_,id)
   delivered[id]=delivered[id] or {};table.insert(delivered[id],a.recipient);return {recipient=a.recipient} end),
  ['model.pbench_report']=adapter('model.pbench_report','read',function()return {text=text_of('report')} end)}
 local novel_adapters={
  ['pbench.assertions']=adapter('pbench.assertions','read',function(_,case)return {rows=case.rows} end),
  ['model.pbench_note']=adapter('model.pbench_note','read',function()return {text=text_of('note')} end)}
 return {slack=slack_adapters,novel=novel_adapters},delivered
end

-- The live side: registered capabilities over a SQLite "service". Deliveries
-- are appended on every dispatch and never deduplicated here, so a duplicate
-- cannot hide behind a forgiving adapter.
function M.install(db,cases_by_id)
 local cap=require('capability')
 local w={db=db,cases=cases_by_id,faults={},dispatched=0}
 assert(db:exec([[CREATE TABLE IF NOT EXISTS pbench_delivery(seq INTEGER PRIMARY KEY AUTOINCREMENT,
  lane TEXT NOT NULL,period TEXT NOT NULL,recipient TEXT NOT NULL,operation TEXT)]]))
 local function add(id,effect,runner,reconcile)
  local tokens=M.TOKENS[id] or 0
  assert(cap.register({id=id,version='1',revision='fixture-'..M.VERSION,provider_revision='synthetic-1',effect=effect,
   bounded={tokens=true},estimate=function()return {tokens=tokens} end,
   reconcile=reconcile,reconcile_bounded=reconcile and {tokens=true},
   reconcile_estimate=reconcile and function()return {tokens=0} end},function(args,execution)
    w.dispatched=w.dispatched+1
    local result,meta=runner(args,execution);meta=meta or {};meta.usage=meta.usage or {tokens=tokens}
    return result,meta
   end))
 end
 local function case_of(id)return assert(w.cases[id],'unknown fixture input '..tostring(id)) end
 -- A period may carry a lane prefix ("baseline:"), so the reference and the
 -- candidate never share a delivery list.
 local function split(period)
  local lane,id=period:match('^(baseline):(.+)$')
  return lane or 'candidate',id or period
 end
 add('pbench.replies','read',function(a)
  local _,id=split(a.period)
  if w.faults.reply_schema then return {respondents=case_of(id).replied,schema='2'} end
  return reply_page(case_of(id))
 end)
 add('pbench.send','write',function(a,execution)
  local lane,id=split(a.period)
  if w.faults.yield_before_send then coroutine.yield('before_send') end
  local function deliver()
   assert(db:run('INSERT INTO pbench_delivery(lane,period,recipient,operation) VALUES(?,?,?,?)',
    {lane,id,a.recipient,execution.operation_id or ''}))
  end
  if not (w.faults.drop_delivery and lane=='candidate') then deliver() end
  if w.faults.duplicate_delivery and lane=='candidate' then deliver() end
  if w.faults.lose_ack then coroutine.yield('delivered_without_ack') end
  if w.faults.uncertain_send then return nil,{status='uncertain',error={code='fixture_timeout'}} end
  return {recipient=a.recipient}
 end,function(a,execution)
  local row=execution.operation_id and execution.operation_id~='' and
   db:query('SELECT recipient FROM pbench_delivery WHERE operation=?',{execution.operation_id})[1]
  if row and row.recipient==a.recipient then return {recipient=row.recipient},{usage={tokens=0}} end
  return nil,{status='uncertain',usage={tokens=0}}
 end)
 add('pbench.assertions','read',function(a)return {rows=case_of(a.character).rows} end)
 add('model.pbench_report','read',function()return {text=text_of('report')} end)
 add('model.pbench_note','read',function()return {text=text_of('note')} end)
 add('model.pbench_plan','read',function(a)return {plan='Stub plan',reason=a.reason} end)
 -- The reference's per-item judgement: the stub model is always right, which
 -- favours the baseline.
 add('model.pbench_judge','read',function(a)return {yes=a.fact==true} end)
 function w.deliveries(id,lane)
  local out={}
  for _,r in ipairs(assert(db:query('SELECT recipient FROM pbench_delivery WHERE period=? AND lane=? ORDER BY seq',
   {id,lane or 'candidate'}))) do out[#out+1]=r.recipient end
  return out
 end
 return w
end

-- The reference: a session with no learned workflow. The model plans the task,
-- judges every item and writes the text; only the service calls are code.
M.baselines={
slack=function(ctx)
 ctx:call('model.pbench_plan',{task='chase missing replies'})
 local channel,period=ctx:resolve('channel'),ctx:resolve('period')
 local replies=ctx:call('pbench.replies',{channel=channel,period=period}).result.people
 local seen={};for _,p in ipairs(replies) do seen[p]=true end
 local missing={}
 for _,person in ipairs(ctx:resolve('expected')) do
  if ctx:call('model.pbench_judge',{item=person,fact=not seen[person]}).result.yes then
   missing[#missing+1]=ctx:call('pbench.send',{channel=channel,period=period,recipient=person}).result.recipient
  end
 end
 local out={missing=missing}
 if #missing>0 then out.report=ctx:call('model.pbench_report',{missing=missing}).result.text end
 return out
end,
novel=function(ctx)
 ctx:call('model.pbench_plan',{task='check continuity'})
 local rows=ctx:call('pbench.assertions',{novel=ctx:resolve('novel'),character=ctx:resolve('character')}).result.rows
 local first,conflicts={},{}
 for _,row in ipairs(rows) do
  local prior=first[row.attribute]
  if ctx:call('model.pbench_judge',{item=row.attribute,fact=prior~=nil and prior~=row.value}).result.yes then
   conflicts[#conflicts+1]={attribute=row.attribute,first=prior,second=row.value}
  end
  first[row.attribute]=prior or row.value
 end
 local out={conflicts=conflicts}
 if #conflicts>0 then out.note=ctx:call('model.pbench_note',{conflicts=conflicts}).result.text end
 return out
end}
M.capabilities={
 slack={['pbench.replies']='1',['pbench.send']='1',['model.pbench_report']='1'},
 novel={['pbench.assertions']='1',['model.pbench_note']='1'}}
-- Requests in different words. The last of each asks for something else and
-- must not reach the learned workflow.
M.requests={
 slack={'Please chase the missing replies for this week','Follow up with everyone who has not answered',
  'Who still owes us an update? Nudge them','Chase up the missing updates'},
 novel={'Check this character for continuity errors','Find contradictions about this character',
  'Does the book contradict itself here? Run the continuity check'},
 inapplicable={slack='Please delete the missing replies',novel='Rewrite the continuity of this character'}}
M.terms={slack={'chase','follow up','nudge','missing replies'},novel={'continuity','contradict'}}
return M
