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
-- Calls one trace page looks at, and at most returns.
M.TRACE_SCAN=1000
M.TRACE_MAX=500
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
  recorded_at REAL NOT NULL,
  session TEXT);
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
-- The conversation a call was made in, so a thread's calls can be found. A
-- table from before the column gains it; two processes may both try.
local function add_session(db)
  local function has()
    for _,c in ipairs(db:query('PRAGMA table_info(invocation_log)') or {}) do if c.name=='session' then return true end end
  end
  if not has() then
    local ok,why=db:exec('ALTER TABLE invocation_log ADD COLUMN session TEXT')
    if not ok and not has() then error(why or 'invocation_log_storage',0) end
  end
  return db:exec([[CREATE INDEX IF NOT EXISTS invocation_log_session ON invocation_log(session,started_at);
CREATE INDEX IF NOT EXISTS invocation_log_calls ON invocation_log(started_at) WHERE substr(name,1,8)<>'control:';]])
end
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
    checked(add_session(db))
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
-- session, args, result, status, error_code, started_at, duration_ns}. Never raises:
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
      args_json,result_json,args_bytes,result_bytes,status,error_code,started_at,duration_ns,recorded_at,session)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)]],
      params(entry.invocation_id,tostring(entry.run_id),entry.scope,entry.parent_id and tostring(entry.parent_id),
       entry.call_path,entry.name,entry.account and tostring(entry.account),args_json,result_json,args_bytes,result_bytes,
       entry.status,entry.error_code,entry.started_at or now,math.floor(entry.duration_ns or 0),now,
       entry.session and tostring(entry.session))))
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
-- The trace of recent calls (BBONE-181): one page of them without arguments or
-- results, as a tree. options: run_id, session, since (narrow what is looked
-- at), name, caller, status (narrow what is returned), limit, before (the
-- `next` of a page: the calls older than it). A page looks at TRACE_SCAN calls
-- at most, so a filter that matches little answers a short page and `next`.
-- Requests to the control plane are not listed. Returns {calls, next}: calls in
-- tree order, each with its depth; one whose parent is not on the page (still
-- running, filtered out, on another page) stands at depth 0.
function M.trace(options)
  options=options or {}
  local db=connection()
  local limit=math.min(options.limit or 200,M.TRACE_MAX)
  local where,args={"substr(name,1,8)<>'control:'"},{wall()-M.RETENTION_SECONDS}
  local function narrow(sql,...) where[#where+1]=sql;for _,v in ipairs{...} do args[#args+1]=v end end
  if options.run_id then narrow('run_id=?',tostring(options.run_id)) end
  if options.session then narrow('session=?',tostring(options.session)) end
  if options.since then narrow('started_at>=?',options.since) end
  if options.before then
    local at,id=tostring(options.before):match('^(%d+%.?%d*):(%d+)$')
    if not at then error('invalid_cursor',0) end
    narrow('(started_at,rowid)<(?,?)',tonumber(at),tonumber(id))
  end
  args[#args+1]=M.TRACE_SCAN
  local rows=checked(db:query([[SELECT l.rowid AS id,l.invocation_id,l.run_id,l.parent_id,l.call_path,l.name,l.account,l.session,
      l.args_bytes,l.result_bytes,l.status,l.error_code,l.started_at,l.duration_ns,l.recorded_at>=? AS live FROM
    (SELECT rowid AS id,started_at AS at FROM invocation_log WHERE ]]..table.concat(where,' AND ')
    ..[[ ORDER BY started_at DESC,rowid DESC LIMIT ?) s JOIN invocation_log l ON l.rowid=s.id ORDER BY s.at DESC,s.id DESC]],args))
  local picked,by_id,cursor={},{},nil
  for i,r in ipairs(rows) do
    if r.live==1 and (options.name==nil or r.name==options.name) and (options.status==nil or r.status==options.status)
        and (options.caller==nil or r.account==tostring(options.caller)) then
      local call={invocation_id=r.invocation_id,run_id=r.run_id,parent_id=r.parent_id,call_path=r.call_path,name=r.name,
        caller=r.account,session=r.session,args_bytes=r.args_bytes,result_bytes=r.result_bytes,status=r.status,
        error_code=r.error_code,started_at=r.started_at,duration_ms=r.duration_ns/1e6}
      table.insert(picked,1,call);by_id[call.invocation_id]=call
    end
    if (#picked>=limit or i==M.TRACE_SCAN) then
      if i<#rows or i==M.TRACE_SCAN then cursor=('%.17g:%d'):format(r.started_at,r.id) end
      break
    end
  end
  local under,calls={},{}
  for _,c in ipairs(picked) do
    if by_id[c.parent_id] then under[c.parent_id]=under[c.parent_id] or {};table.insert(under[c.parent_id],c) end
  end
  local function put(c,depth)
    c.depth=depth;calls[#calls+1]=c
    for _,d in ipairs(under[c.invocation_id] or {}) do put(d,depth+1) end
  end
  for _,c in ipairs(picked) do if not by_id[c.parent_id] then put(c,0) end end
  return {calls=calls,next=cursor}
end
-- One call with its arguments and result. They were redacted when stored; they
-- are again here, for a secret configured since. nil when there is none.
function M.get(invocation_id)
  local r=checked(connection():query('SELECT * FROM invocation_log WHERE invocation_id=? AND recorded_at>=?',
    {tostring(invocation_id),wall()-M.RETENTION_SECONDS}))[1]
  if not r then return nil end
  local out=row_out(r)
  out.caller,out.account=out.account,nil
  out.session=r.session
  out.args,out.result=decode((encode(out.args))),decode((encode(out.result)))
  return out
end
-- GET /trace and GET /trace/:id over the control plane C.
M.PREVIEW_BYTES=2048
function M.install(C)
  local JSON={content_type='application/json'}
  local function answer(status,v) v.api='trace/1';return status,json.encode(v),JSON end
  C.route('GET','/trace',function(req)
    local q=C.parse_query(req.query) or {}
    local o={run_id=q.run,session=q.session,name=q.name,caller=q.caller,status=q.status,before=q.before}
    for _,k in ipairs{'since','limit'} do
      if q[k]~=nil then
        o[k]=tonumber(q[k])
        if not o[k] or o[k]~=o[k] or o[k]<0 or k=='limit' and (o[k]<1 or not math.tointeger(o[k])) then return answer(400,{error='bad '..k}) end
      end
    end
    o.limit=o.limit and math.tointeger(o.limit)
    if q.before~=nil and not q.before:match('^%d+%.?%d*:%d+$') then return answer(400,{error='bad before'}) end
    if q.thread~=nil then
      local row=require('threadstore').get(q.thread)
      if not row then return answer(404,{error='no such thread'}) end
      if not row.session_id then return answer(200,{calls=json.array}) end
      -- a session id can come round again once its session is deleted: only
      -- calls since the thread was opened are its own
      o.session=row.session_id;o.since=math.max(o.since or 0,row.created or 0)
    end
    local t=M.trace(o)
    if #t.calls==0 then t.calls=json.array end
    return answer(200,t)
  end,'recorded tool calls as a tree, newest page first: ?thread=&session=&run=&name=&caller=&status=succeeded|failed&since=&limit=&before=')
  C.route('GET','/trace/([^/]+)',function(req,id)
    -- an id has colons in it, which a client may send escaped
    local call=M.get((id:gsub('%%(%x%x)',function(h) return string.char(tonumber(h,16)) end)))
    if not call then return answer(404,{error='no such call'}) end
    call.duration_ms,call.duration_ns=call.duration_ns/1e6,nil
    if req.scope=='read' then
      call.preview=true
      for _,k in ipairs{'args','result'} do
        local v=call[k]
        if v~=nil then
          local text=type(v)=='string' and v or json.encode(v)
          call[k]=text:sub(1,utf8.offset(text,0,math.min(#text,M.PREVIEW_BYTES)+1)-1)
        end
      end
    end
    return answer(200,{call=call})
  end,'one recorded call with its redacted arguments and result; a read-scoped token gets the first 2 KB of each')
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
