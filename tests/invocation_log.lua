-- BBONE-114 (BBONE-157, BBONE-159): per-invocation args/results log with
-- fixed 30-day retention, and the JSONL training export built on it.
local json=require('json')
local evidence,retention,log=require('evidence'),require('evidence_retention'),require('invocation_log')
local invoke,cap,tools,perm=require('invoke'),require('capability'),require('tools'),require('perm')
local db=assert(require('db').open(os.tmpname()))
local secret='fixture-credential-4417'
local now=2000000000
assert(evidence.configure{db=db,secrets={secret}});assert(retention.configure{db=db})
assert(log.configure{db=db,wall=function() return now end})
perm.state().mode='auto'
local passed=0
local function check(v,msg) assert(v,msg);passed=passed+1 end
local authority=invoke.context{state={mode='auto',guards=false}}

-- A nested tool call: the outer tool calls the inner one through the gate.
tools.register('_log_inner',{effect='read',run=function(args) return 'inner:'..tostring(args.text) end})
tools.register('_log_outer',{effect='read',run=function(args)
  return 'outer('..tools.call('_log_inner',{text=args.text})..')'
end})
local run_id=evidence.id('log-run')
invoke.with_correlation({run_id=run_id,scope='log-scope'},function()
  invoke.with_context(authority,function()
    check(tools.run('_log_outer',{text='hello',password=secret})=='outer(inner:hello)','nested call ran')
  end)
end)
local rows=log.query{run_id=run_id}
check(#rows==2,'one row per invocation, got '..#rows)
local inner,outer=rows[1],rows[2]
if inner.name~='_log_inner' then inner,outer=outer,inner end
check(outer.call_path=='_log_outer' and inner.call_path=='_log_outer/_log_inner','call path follows nesting')
check(inner.parent_id==outer.invocation_id,'parent invocation recorded')
check(outer.scope=='log-scope' and inner.run_id==run_id,'run and scope recorded')
check(outer.args.text=='hello' and outer.args.password.evidence_marker=='redacted','args stored, secret key redacted')
check(type(outer.result)=='string' and outer.result:find('outer(inner:hello)',1,true),'result stored')
check(inner.result=='inner:hello' and inner.result_bytes==#json.encode('inner:hello'),'result bytes recorded')
check(outer.args_bytes>0 and outer.status=='succeeded' and outer.duration_ns>=inner.duration_ns,'sizes, status and timing recorded')
-- With no agent or session in this process, the host names the account.
local billed=evidence.id('log-run')
invoke.with_correlation({run_id=billed,scope='log-scope'},function()
  assert(invoke.call(authority,'_log_inner',{text='billed'},{account='team-a'}))
end)
local billed_rows=log.query{run_id=billed}
check(#billed_rows==1 and billed_rows[1].account=='team-a','account recorded')
for _,r in ipairs(db:query('SELECT args_json,result_json FROM invocation_log')) do
  check(not tostring(r.args_json):find(secret,1,true) and not tostring(r.result_json):find(secret,1,true),'no raw credential stored')
end

-- Failed calls are logged too, with their error code.
invoke.with_correlation({run_id=run_id,scope='log-scope'},function()
  local _,err=invoke.call(invoke.context{state={mode='auto',guards=false,tool_policy={_log_inner='deny'}}},'_log_inner',{text='refused'})
  assert(err and err.code=='permission_error')
end)
local refused=log.query{run_id=run_id}[3]
check(refused and refused.status=='failed' and refused.error_code=='permission_error','refused call logged with its code')

-- A workflow run exports goal, program, invocations and outcome as one line.
assert(cap.register({id='log.echo',version='1',effect='pure'},function(args) return {echo=args.text} end))
local workflow=require('workflow')
assert(workflow.register{id='log.flow',version='1',capabilities={['log.echo']='1'},run=function(ctx)
  return ctx:call('log.echo',{text=ctx:resolve('text')}).result
end})
local flow=assert(workflow.start('log.flow',{scope='log-scope',authority=authority,context={text='train me'}})):snapshot()
check(flow.status=='succeeded','workflow ran')
assert(log.annotate(flow.id,{goal='echo the text',feedback={rating=1}}))
local text,count=log.export_training{scope='log-scope'}
check(count==3,'one line per run, got '..tostring(count))
local exported={}
for line in text:gmatch('[^\n]+') do local r=json.decode(line);exported[r.run_id]=r end
local trained=exported[flow.id]
check(trained and trained.schema=='boggart.training/1' and trained.goal=='echo the text','goal exported')
check(trained.program and trained.program.id=='log.flow','program exported from the workflow identity')
check(trained.outcome and trained.outcome.status=='succeeded','outcome exported from the workflow terminal')
check(trained.feedback and trained.feedback.rating==1,'feedback exported')
check(#trained.invocations==1 and trained.invocations[1].name=='log.echo' and trained.invocations[1].result.echo=='train me','invocation with args/result exported')
local path=os.tmpname()
local _,written=log.export_training{run_id=flow.id,path=path}
local f=assert(io.open(path));local body=f:read('a');f:close();os.remove(path)
check(written==1 and json.decode(body:match('[^\n]+')).run_id==flow.id,'JSONL file written')

-- Fixed 30-day retention: hidden once expired, then pruned.
local before=#log.query{}
now=now+log.RETENTION_SECONDS+1
check(#log.query{}==0 and select(2,log.export_training{})==0,'expired rows are not returned or exported')
check(log.prune()==before,'prune deletes every expired row')
check(db:query('SELECT COUNT(*) AS n FROM invocation_log')[1].n==0,'expired rows physically removed')

-- Recording prunes on its own, at most once an hour.
invoke.with_correlation({run_id=evidence.id('log-run'),scope='log-scope'},function()
  invoke.with_context(authority,function() tools.run('_log_inner',{text='fresh'}) end)
end)
check(#log.query{}==1,'fresh call logged after the window moved')

-- Deleting a scope deletes its log rows and refuses late writes to it.
check(retention.delete_scope('log-scope').counts.invocation_log==1,'scope deletion removes its log rows')
check(db:query('SELECT COUNT(*) AS n FROM invocation_log')[1].n==0,'no rows left for the deleted scope')
local late=log.record{invocation_id='late',run_id='late-run',scope='log-scope',call_path='x',name='x',status='succeeded',duration_ns=0}
check(late==nil,'late write to a deleted scope refused')

print('invocation_log: '..passed..' checks passed')
