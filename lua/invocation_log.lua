-- Per-invocation arguments/results log with fixed 30-day retention, and the
-- JSONL training export built on it. Trusted host module: generated code never
-- receives it. invoke.call records one row per attempted invocation.
--
-- The evidence stream already holds the raw start/terminal events; this table
-- is the flat, queryable projection of them (call path, account, sizes,
-- timing) that ages out on its own, so an export never has to replay events.
local json=require('json')
local M={}
M.RETENTION_SECONDS=30*86400
-- One stored JSON column is capped; the byte counts keep the true size.
local MAX_JSON=65536
local PRUNE_EVERY=3600
local config={enabled=true}
local initialized=setmetatable({}, {__mode='k'})
local last_prune=setmetatable({}, {__mode='k'})
local failures=0
local schema=[[
CREATE TABLE IF NOT EXISTS invocation_log(
  invocation_id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL,
  scope TEXT,
  parent_id TEXT,
  call_path TEXT NOT NULL,
  name TEXT NOT NULL,
  account TEXT,
  args_json TEXT,
  result_json TEXT,
  args_bytes INTEGER NOT NULL,
  result_bytes INTEGER NOT NULL,
  status TEXT NOT NULL,
  error_code TEXT,
  started_at REAL NOT NULL,
  duration_ns INTEGER NOT NULL,
  recorded_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS invocation_log_recorded ON invocation_log(recorded_at);
CREATE INDEX IF NOT EXISTS invocation_log_run ON invocation_log(run_id,started_at);
CREATE TABLE IF NOT EXISTS invocation_tasks(
  run_id TEXT PRIMARY KEY,
  scope TEXT,
  goal TEXT,
  outcome TEXT,
  feedback TEXT,
  recorded_at REAL NOT NULL);
]]
-- Bound parameters with NULLs in them: db binds 1..#args, and # of a table
-- with holes is not its parameter count, so the count is pinned explicitly.
local function params(...)
  local n=select('#',...)
  return setmetatable({...},{__len=function() return n end})
end
local function checked(v,e) if v==nil or v==false then error(e or 'invocation_log_storage',0) end;return v end
local function wall() return (config.wall or os.time)() end
function M.now() return wall() end
local function connection()
  local db=config.db or (bog and bog.db)
  assert(db,'invocation_log_database_unavailable')
  if not initialized[db] then
    checked(db:exec(schema))
    -- Created before ensure() so retention installs its deleted-scope guards
    -- on these tables too.
    require('evidence_retention').ensure(db)
    initialized[db]=true
  end
  return db
end
function M.configure(options)
  options=options or {}
  for k,v in pairs(options) do
    assert(k=='db' or k=='enabled' or k=='wall','unknown invocation_log option')
    if k=='enabled' then assert(type(v)=='boolean') end
    if k=='wall' then assert(type(v)=='function') end
  end
  for k,v in pairs(options) do config[k]=v end
  return true
end
function M.status()
  return {enabled=config.enabled,failures=failures,retention_seconds=M.RETENTION_SECONDS}
end
-- Redacted JSON plus the size of the full redacted value. Redaction runs both
-- the evidence secret list and the credential scanner, so a value that reached
-- the log is no less clean than the evidence record of the same call.
local function encode(value)
  if value==nil then return nil,0 end
  local ok,clean=pcall(require('evidence').redact,value)
  if not ok then return json.encode({evidence_marker='redaction_unavailable'}),0 end
  clean=require('secretscan').redact_value(clean)
  local text=json.encode(clean) or json.encode({evidence_marker='unencodable'})
  local bytes=#text
  if bytes>MAX_JSON then text=json.encode({evidence_marker='truncated',bytes=bytes}) end
  return text,bytes
end
function M.prune(now)
  now=now or wall()
  local db=connection()
  local cutoff=now-M.RETENTION_SECONDS
  local n=checked(db:query('SELECT COUNT(*) AS n FROM invocation_log WHERE recorded_at<?',{cutoff}))[1].n
  checked(db:run('DELETE FROM invocation_log WHERE recorded_at<?',{cutoff}))
  checked(db:run('DELETE FROM invocation_tasks WHERE recorded_at<?',{cutoff}))
  last_prune[db]=now
  return n
end
-- entry: {invocation_id, run_id, scope, parent_id, call_path, name, account,
-- args, result, status, error_code, started_at, duration_ns}. Never raises:
-- the log is an observation, and a failed write must not fail the call.
function M.record(entry)
  if not config.enabled then return nil,'invocation_log_disabled' end
  local ok,why=pcall(function()
    local db=connection()
    local now=wall()
    if not last_prune[db] or now-last_prune[db]>=PRUNE_EVERY then M.prune(now) end
    local args_json,args_bytes=encode(entry.args)
    local result_json,result_bytes=encode(entry.result)
    checked(db:run([[INSERT OR REPLACE INTO invocation_log(invocation_id,run_id,scope,parent_id,call_path,name,account,
      args_json,result_json,args_bytes,result_bytes,status,error_code,started_at,duration_ns,recorded_at)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)]],
      params(entry.invocation_id,tostring(entry.run_id),entry.scope,entry.parent_id and tostring(entry.parent_id),
       entry.call_path,entry.name,entry.account and tostring(entry.account),args_json,result_json,args_bytes,result_bytes,
       entry.status,entry.error_code,entry.started_at or now,math.floor(entry.duration_ns or 0),now)))
  end)
  if not ok then failures=failures+1;return nil,tostring(why) end
  return true
end
local function decode(text) return text and json.decode(text) or nil end
local function row_out(r)
  return {invocation_id=r.invocation_id,run_id=r.run_id,scope=r.scope,parent_id=r.parent_id,call_path=r.call_path,
    name=r.name,account=r.account,args=decode(r.args_json),result=decode(r.result_json),args_bytes=r.args_bytes,
    result_bytes=r.result_bytes,status=r.status,error_code=r.error_code,started_at=r.started_at,duration_ns=r.duration_ns}
end
-- Live (unexpired) rows, oldest first. Expired rows are never returned even
-- before the next prune removes them.
function M.query(options)
  options=options or {}
  local db=connection()
  local sql,args={'SELECT * FROM invocation_log WHERE recorded_at>=?'},{(options.now or wall())-M.RETENTION_SECONDS}
  if options.run_id then sql[#sql+1]='AND run_id=?';args[#args+1]=tostring(options.run_id) end
  if options.scope then sql[#sql+1]='AND scope=?';args[#args+1]=options.scope end
  if options.since then sql[#sql+1]='AND recorded_at>=?';args[#args+1]=options.since end
  sql[#sql+1]='ORDER BY started_at,rowid'
  if options.limit then sql[#sql+1]='LIMIT ?';args[#args+1]=options.limit end
  local out={}
  for _,r in ipairs(checked(db:query(table.concat(sql,' '),args))) do out[#out+1]=row_out(r) end
  return out
end
-- Host-supplied task record for a run: the goal that started it and the
-- outcome/feedback it ended with. Retained and redacted like the log.
function M.annotate(run_id,fields)
  assert(run_id~=nil and type(fields)=='table','invocation_log_annotation_required')
  local db=connection()
  local old=checked(db:query('SELECT * FROM invocation_tasks WHERE run_id=?',{tostring(run_id)}))[1] or {}
  local function keep(name)
    if fields[name]==nil then return old[name] end
    return (encode(fields[name]))
  end
  checked(db:run('INSERT OR REPLACE INTO invocation_tasks(run_id,scope,goal,outcome,feedback,recorded_at) VALUES(?,?,?,?,?,?)',
    params(tostring(run_id),fields.scope or old.scope,keep('goal'),keep('outcome'),keep('feedback'),wall())))
  return true
end
-- The workflow identity and terminal of a run, when it was a workflow run:
-- the program that ran and how it ended. Read from the same evidence store.
local function workflow_of(db,run_id)
  local exists=#checked(db:query("SELECT name FROM sqlite_master WHERE type='table' AND name='evidence_events'"))>0
  if not exists then return nil end
  local program,outcome
  for _,row in ipairs(checked(db:query("SELECT body FROM evidence_events WHERE run_id=? ORDER BY seq",{tostring(run_id)}))) do
    local e=json.decode(row.body)
    if e.kind=='workflow.start' and e.correlation_id==run_id and type(e.payload)=='table' then
      program=e.payload.workflow
    elseif e.kind=='workflow.terminal' and e.correlation_id==run_id and type(e.payload)=='table' then
      outcome={status=e.payload.status,result=e.payload.result,error=e.payload.error,verified=e.payload.verified}
    end
  end
  return program,outcome
end
-- One JSON object per run: {schema, run_id, scope, goal, program, outcome,
-- feedback, invocations=[...]}, runs in order of their first invocation.
-- options: run_id, scope, since, now, path (also write the JSONL there).
-- Returns the JSONL text and the number of runs.
function M.export_training(options)
  options=options or {}
  local db=connection()
  local rows=M.query{run_id=options.run_id,scope=options.scope,since=options.since,now=options.now}
  local runs,order={},{}
  for _,r in ipairs(rows) do
    local run=runs[r.run_id]
    if not run then
      run={schema='boggart.training/1',run_id=r.run_id,scope=r.scope,invocations={}}
      runs[r.run_id]=run;order[#order+1]=r.run_id
    end
    r.run_id=nil;r.scope=nil
    run.invocations[#run.invocations+1]=r
  end
  local lines={}
  for _,id in ipairs(order) do
    local run=runs[id]
    run.program,run.outcome=workflow_of(db,id)
    local task=checked(db:query('SELECT * FROM invocation_tasks WHERE run_id=?',{id}))[1]
    if task then
      run.goal=decode(task.goal)
      run.outcome=decode(task.outcome) or run.outcome
      run.feedback=decode(task.feedback)
    end
    lines[#lines+1]=json.encode(run)
  end
  local text=#lines>0 and table.concat(lines,'\n')..'\n' or ''
  if options.path then
    local f=assert(io.open(options.path,'w'))
    assert(f:write(text));assert(f:close())
  end
  return text,#lines
end
return M
