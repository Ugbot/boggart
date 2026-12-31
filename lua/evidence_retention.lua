-- Trusted-host retention boundary. Scope names are ownership, never authority.
-- All adapters sharing a store use these durable tombstones. No daemon protocol
-- is assumed: external deletion remains pending until a trusted adapter acks it,
-- or the host declares that no external index holds this store's entries.
local M={}
local json=require('json')
local configured
-- nil: unknown (fail closed, jobs stay pending); false: no external index;
-- a function: the host's adapter. Process-local: a function cannot be stored.
local external_index
local function checked(v) assert(v~=nil and v~=false,'retention_storage_failed');return v end
local function rows(db,sql,args) return checked(db:query(sql,args)) end
local function scope_name(scope)
  assert(type(scope)=='string' and #scope>0 and #scope<=1024,'retention_scope_required')
  return scope
end
local schema=[[
CREATE TABLE IF NOT EXISTS retention_scopes(scope TEXT PRIMARY KEY,expires_at REAL,deleted_at INTEGER);
CREATE TABLE IF NOT EXISTS retention_runs(run_id TEXT PRIMARY KEY,scope TEXT);
CREATE INDEX IF NOT EXISTS retention_run_scope ON retention_runs(scope);
CREATE TABLE IF NOT EXISTS retention_deleted_artifacts(id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS retention_artifacts(id TEXT PRIMARY KEY,run_id TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS retention_session_ids(id INTEGER PRIMARY KEY,scope TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS retention_cache(key TEXT PRIMARY KEY,scope TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS retention_outbox(id TEXT PRIMARY KEY,scope TEXT UNIQUE NOT NULL,status TEXT NOT NULL,created INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS retention_lineage(id TEXT NOT NULL,run_id TEXT NOT NULL,invalid INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(id,run_id));
CREATE TABLE IF NOT EXISTS import_tombstones(scope TEXT PRIMARY KEY);
]]
local function exists(db,name) return #rows(db,"SELECT name FROM sqlite_master WHERE type='table' AND name=?",{name})>0 end
local function trigger(db,table_name,condition)
  if not exists(db,table_name) then return end
  for _,op in ipairs({'INSERT','UPDATE'}) do
    local when=condition
    if op=='UPDATE' and (table_name=='sessions' or table_name=='memory' or table_name=='retention_runs') then when=when..' OR '..condition:gsub('NEW%.','OLD.') end
    checked(db:exec('CREATE TRIGGER IF NOT EXISTS retention_'..table_name..'_'..op..' BEFORE '..op..' ON '..table_name..
      ' WHEN '..when.." BEGIN SELECT RAISE(ABORT,'retention_scope_deleted'); END;"))
  end
end
-- A deleted conversation's id takes no more records. One lookup by key, so
-- the fence costs the same however many ids there are.
local function dead(column) return '(EXISTS (SELECT 1 FROM retention_session_ids WHERE id='..column..'))' end
local function columns(db,name)
  local has={}
  for _,r in ipairs(rows(db,'PRAGMA table_info('..name..')')) do has[r.name]=true end
  return has
end
-- The same fence as `trigger`, for a table a later version gave the column to.
local function fence(db,name,column)
  if not columns(db,name)[column] then return end
  for _,op in ipairs({'INSERT','UPDATE'}) do
    checked(db:exec('CREATE TRIGGER IF NOT EXISTS retention_'..name..'_'..column..'_'..op..' BEFORE '..op..' ON '..name..
      ' WHEN '..dead('NEW.'..column).." BEGIN SELECT RAISE(ABORT,'retention_scope_deleted'); END;"))
  end
end
-- The first form of these triggers built the list of every deleted id for each
-- row written. They are made again, once for each connection that finds them.
local renewed=setmetatable({},{__mode='k'})
local function renew(db)
  if renewed[db] then return end
  for _,r in ipairs(rows(db,"SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'retention_*' "
    .."AND instr(sql,'CAST(id AS TEXT) FROM retention_session_ids')>0")) do
    checked(db:exec('DROP TRIGGER IF EXISTS "'..r.name:gsub('"','""')..'"'))
  end
  renewed[db]=true
end
function M.ensure(db)
  checked(db:exec(schema))
  renew(db)
  -- Triggers are the final race boundary, including writes from suspended
  -- producers using another connection. They contain no application callbacks.
  local deleted="SELECT scope FROM retention_scopes WHERE deleted_at IS NOT NULL UNION SELECT scope FROM import_tombstones"
  trigger(db,'retention_runs','NEW.scope IN ('..deleted..')')
  local runs='SELECT run_id FROM retention_runs WHERE scope IN ('..deleted..')'
  for _,name in ipairs({'evidence_events','evidence_gaps','durable_steps','records'}) do
    trigger(db,name,'CAST(NEW.run_id AS TEXT) IN ('..runs..') OR '..dead('NEW.run_id'))
  end
  trigger(db,'durable_runs','NEW.id IN ('..runs..') OR '..dead('NEW.id'))
  for _,name in ipairs({'ctx_nodes','ctx_edges','ctx_meta','invocation_log'}) do fence(db,name,'session') end
  trigger(db,'journal','NEW.from_id IN (SELECT id FROM retention_session_ids) OR NEW.to_id IN (SELECT id FROM retention_session_ids)')
  -- Separate names allow both run ownership and legacy session guards.
  if exists(db,'records') then
    for _,op in ipairs({'INSERT','UPDATE'}) do checked(db:exec('CREATE TRIGGER IF NOT EXISTS retention_records_session_'..op..' BEFORE '..op..' ON records WHEN NEW.run_id IN (SELECT id FROM retention_session_ids) OR NEW.agent_id IN (SELECT id FROM retention_session_ids) BEGIN SELECT RAISE(ABORT,"retention_scope_deleted"); END;')) end
  end
  trigger(db,'retention_artifacts','NEW.run_id IN ('..runs..') OR '..dead('NEW.run_id'))
  trigger(db,'invocation_log','NEW.scope IN ('..deleted..') OR NEW.run_id IN ('..runs..') OR '..dead('NEW.run_id'))
  trigger(db,'invocation_tasks','NEW.scope IN ('..deleted..') OR NEW.run_id IN ('..runs..') OR '..dead('NEW.run_id'))
  trigger(db,'evidence_artifacts','EXISTS (SELECT 1 FROM retention_artifacts a WHERE a.id=NEW.id AND (a.run_id IN ('..runs..') OR '..dead('a.run_id')..')) OR NEW.id IN (SELECT id FROM retention_deleted_artifacts)')
  trigger(db,'retention_cache','NEW.scope IN ('..deleted..')')
  trigger(db,'durable_cache','NEW.key IN (SELECT key FROM retention_cache WHERE scope IN ('..deleted..'))')
  for _,name in ipairs({'import_events','import_sources','import_refs','import_quarantine','import_checkpoints','import_aliases'}) do
    trigger(db,name,'NEW.scope IN ('..deleted..')')
  end
  for _,name in ipairs({'memory','sessions'}) do
    if exists(db,name) then
      local has_project=columns(db,name).project
      if has_project then trigger(db,name,"COALESCE(NEW.project,'global') IN ("..deleted..')'..(name=='sessions' and ' OR NEW.id IN (SELECT id FROM retention_session_ids)' or '')) end
      -- An id is given once. Whatever deletes the row, an older version
      -- included, leaves its id here, and store.lua counts on from both.
      if has_project and name=='sessions' then
        checked(db:exec([[CREATE TRIGGER IF NOT EXISTS retention_session_used AFTER DELETE ON sessions
          BEGIN INSERT OR IGNORE INTO retention_session_ids(id,scope) VALUES(OLD.id,COALESCE(OLD.project,'global')); END;]]))
      end
    end
  end
  if exists(db,'sessions') then
    checked(db:exec([[CREATE TRIGGER IF NOT EXISTS retention_session_scope BEFORE UPDATE ON sessions
      WHEN EXISTS (SELECT 1 FROM retention_runs WHERE run_id=CAST(NEW.id AS TEXT) AND scope IS NOT NULL AND scope<>COALESCE(NEW.project,'global'))
      BEGIN SELECT RAISE(ABORT,'retention_scope_transfer_requires_migration'); END;]]))
  end
  return db
end
local function connection() return M.ensure(assert(configured or (bog and bog.db),'retention_database_required')) end
local function valid_index(v)
  assert(v==false or type(v)=='function','retention_external_index_invalid')
  return v
end
function M.configure(options)
  configured=assert(options.db);M.ensure(configured)
  if options.external_index~=nil then external_index=valid_index(options.external_index) end
  return true
end
-- external_index(adapter|false|nil): declare how outbox jobs leave 'pending'.
-- nil returns to the unknown state; it does not touch rows already resolved.
function M.external_index(v)
  if v~=nil then valid_index(v) end
  external_index=v;return true
end
function M.assert_scope(db,scope)
  if scope==nil then return end -- explicit legacy/unscoped compatibility lane
  scope_name(scope)
  assert(require('evidence').redact(scope)==scope,'retention_scope_sensitive')
  assert(#rows(db,'SELECT scope FROM retention_scopes WHERE scope=? AND deleted_at IS NOT NULL UNION SELECT scope FROM import_tombstones WHERE scope=?',{scope,scope})==0,'retention_scope_deleted')
end
-- Whether `id` was a conversation (or an agent) that is deleted.
function M.session_deleted(db,id)
  id=tostring(id)
  return #rows(db,'SELECT 1 FROM retention_session_ids WHERE id=? AND CAST(id AS TEXT)=?',{id,id})>0
end
function M.run_scope(db,id)
  local row=rows(db,'SELECT scope FROM retention_runs WHERE run_id=?',{tostring(id)})[1]
  return row and row.scope,row~=nil
end
function M.assert_run(db,id)
  assert(not M.session_deleted(db,id),'retention_scope_deleted')
  local scope=M.run_scope(db,id);M.assert_scope(db,scope);return scope
end
function M.claim_run(db,id,scope)
  id=tostring(id)
  M.assert_run(db,id)
  local saved,found=M.run_scope(db,id)
  if found then
    assert(scope==nil or saved==scope,'retention_scope_mismatch')
    M.assert_scope(db,saved);return saved
  end
  -- Existing unowned rows cannot be relabelled by an ordinary observation.
  for _,name in ipairs({'evidence_events','durable_runs'}) do
    if exists(db,name) and #rows(db,'SELECT 1 FROM '..name..' WHERE '..(name=='durable_runs' and 'id' or 'run_id')..'=? LIMIT 1',{id})>0 then
      assert(scope==nil,'retention_legacy_migration_required')
    end
  end
  M.assert_scope(db,scope)
  if scope then checked(db:run('INSERT OR IGNORE INTO retention_scopes(scope) VALUES(?)',{scope})) end
  if scope then checked(db:run('INSERT INTO retention_runs(run_id,scope) VALUES(?,?)',{id,scope}))
  else checked(db:run('INSERT INTO retention_runs(run_id) VALUES(?)',{id})) end
  return scope
end
local function transaction(db,fn)
  local hook,mask,count=debug.gethook()
  if hook and count and count>0 then hook('count') end
  debug.sethook()
  local ok,value=pcall(function()
    checked(db:exec('BEGIN IMMEDIATE'))
    local success,result=pcall(fn)
    if success then success=pcall(function()checked(db:exec('COMMIT'))end) end
    if not success then db:exec('ROLLBACK');error('retention_storage_failed',0) end
    return result
  end)
  debug.sethook(hook,mask,count)
  if not ok then error('retention_storage_failed',0) end
  return value
end
-- Explicit host attestation for legacy runs. Never inferred from payload text.
function M.adopt_run(id,scope)
  scope_name(scope);local db=connection()
  return transaction(db,function()
    M.assert_scope(db,scope)
    local saved,found=M.run_scope(db,id)
    assert(not saved or saved==scope,'retention_scope_mismatch')
    checked(db:run('INSERT OR IGNORE INTO retention_scopes(scope) VALUES(?)',{scope}))
    if found then checked(db:run('UPDATE retention_runs SET scope=? WHERE run_id=?',{scope,tostring(id)}))
    else checked(db:run('INSERT INTO retention_runs(run_id,scope) VALUES(?,?)',{tostring(id),scope})) end
    -- Legacy artifact ownership is attested by the containing run's references.
    if exists(db,'evidence_events') then
      for _,row in ipairs(rows(db,'SELECT body FROM evidence_events WHERE run_id=?',{tostring(id)})) do
        for _,ref in ipairs(json.decode(row.body).artifact_refs or {}) do
          for _,other in ipairs(rows(db,'SELECT body FROM evidence_events WHERE run_id<>?',{tostring(id)})) do
            for _,other_ref in ipairs(json.decode(other.body).artifact_refs or {}) do
              assert(other_ref.id~=ref.id,'retention_artifact_shared')
            end
          end
          local owner=rows(db,'SELECT run_id FROM retention_artifacts WHERE id=?',{ref.id})[1]
          assert(not owner or owner.run_id==tostring(id),'retention_artifact_shared')
          checked(db:run('INSERT OR IGNORE INTO retention_artifacts(id,run_id) VALUES(?,?)',{ref.id,tostring(id)}))
        end
      end
    end
    return true
  end)
end
function M.configure_scope(scope,options)
  scope_name(scope);local db=connection();M.assert_scope(db,scope)
  local expires=options and options.expires_at
  assert(type(expires)=='number' and expires==expires and expires>=0 and expires<math.huge,'retention_expiry_required')
  checked(db:run('INSERT INTO retention_scopes(scope,expires_at) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET expires_at=excluded.expires_at',{scope,expires}))
  return true
end
function M.pending()
  return rows(connection(),"SELECT id,scope,status,created FROM retention_outbox WHERE status='pending' ORDER BY created,id")
end
-- ---- deleting a conversation ------------------------------------------------
-- Every table that holds the id of a conversation or of an agent (both are a
-- row of `sessions`), and what becomes of its rows when that row is deleted:
--   where  the rows that go
--   set    they stay with this change, because they are part of something else
--   keep   they stay as they are, and why that is right
-- @int and @text stand for the ids, as numbers and as text. `needs` is a column
-- that an older table may lack. `ids` hold nothing but such ids and `at` is the
-- row's time in seconds: forget_orphans goes by them. A row found through
-- another one comes before it. tests/session_delete.lua reads every CREATE TABLE
-- of the source and fails for one that is neither here nor known to hold no id.
-- An extension adds its own with M.session_table.
local THREADS='SELECT id FROM threads WHERE session_id IN (@int)'
M.SESSION_TABLES={
  {'sessions_fts',where='rowid IN (@int)'},
  -- graph memory (lua/ctxgraph/sqlite.lua), which later conversations search
  {'ctx_fts',where='rowid IN (SELECT rowid FROM ctx_nodes WHERE session IN (@text))'},
  {'ctx_nodes',where='session IN (@text)',ids={'session'},at='created'},
  {'ctx_edges',where='session IN (@text)',ids={'session'}},
  {'ctx_meta',where='session IN (@text)',ids={'session'}},
  -- the transcript log, telemetry and permission decisions
  {'records',where='run_id IN (@int) OR agent_id IN (@int)',ids={'agent_id'},at='ts'},
  -- mail: a message from a deleted agent could not be marked read any more
  {'journal',where='from_id IN (@int) OR to_id IN (@int)',ids={'from_id','to_id'},at='ts'},
  {'swarm_stash',where="replace(mailbox,':shown','') IN (@text)",ids={"replace(mailbox,':shown','')"},at='at'},
  {'tool_effects',where='thread_id IN (@text)',ids={'thread_id'},at='created'},
  {'invocation_log',where='session IN (@text)',needs='session',ids={'session'},at='started_at'},
  {'invocation_log',where='run_id IN (@text)'},
  {'invocation_tasks',where='run_id IN (@text)'},
  {'evidence_artifacts',run='artifacts'},
  {'evidence_events',where='run_id IN (@text)'},
  {'evidence_gaps',where='run_id IN (@text)'},
  {'retention_lineage',set='invalid=1',where='run_id IN (@text)'},
  {'file_claims',where='holder IN (@text)'},
  -- the conversations it answered in on a chat service, both ways round (lua/chatsurface.lua)
  {'kv',where="(key GLOB 'slack.session.*' AND substr(key,15) IN (@text)) OR (key GLOB 'telegram.session.*' AND substr(key,18) IN (@text))"
    .." OR (key GLOB 'dingtalk.session.*' AND substr(key,18) IN (@text))"
    .." OR ((key GLOB 'slack.thread.*' OR key GLOB 'telegram.thread.*' OR key GLOB 'dingtalk.thread.*') AND value IN (@text))"},
  {'team_shares',where='session_id IN (@int)',ids={'session_id'}},
  -- A handoff is its addressee's; only the pointer goes.
  {'handoffs',set='session_id=NULL',where='session_id IN (@int)',ids={'session_id'}},
  -- A thread without a worktree of its own is the conversation. One with a
  -- worktree stands for that and its branch, and keeps the file checkpoints:
  -- their session id says that they are not a later conversation's.
  {'waitpoints',where='thread_id IN (@text) OR thread_id IN ('..THREADS..')',ids={'thread_id'},at='created'},
  {'runjob_keys',where="state='done' AND thread_id IN ("..THREADS..')'},
  {'thread_turns',where='thread_id IN ('..THREADS..' AND managed=0)',ids={'session_id'}},
  {'threads',where='managed=0 AND session_id IN (@int)',ids={'session_id'}},
  {'threads',set='session_id=NULL',where='session_id IN (@int)'},
  {'sessions',where='id IN (@int)',ids={'parent_id'}},
  -- What was written down on purpose for others to use outlives the
  -- conversation, as a memory does. The id says who wrote it.
  {'plans',keep='a plan is the project\'s; owner is a name'},
  {'plan_steps',keep='a step is its plan\'s; agent_id says who did it',ids={'agent_id'}},
  {'tools',keep='a tool a person approved; created_session says where',ids={'created_session'}},
  {'bb_facts',keep='a fact is shared by every agent of the store; writer says who put it'},
  {'bb_work',keep='an item is its group\'s, which forgets it'},
  -- only ids, which refuse a late write and a second use
  {'retention_session_ids',keep='the deleted ids'},
  {'retention_runs',keep='run ids and their scope'},
  {'retention_artifacts',keep='artifact ids and their run'},
}
-- session_table{ name, where= | set= | keep=, ... }: an extension's table, in the
-- form of the entries above. `before(db, int, text)` is called first, inside the
-- transaction, with the ids as @int and @text have them: for what has to be
-- noted while the rows are there, such as a copy held elsewhere that is to go
-- too. An error from it stops the deletion. Declaring a name again replaces it.
function M.session_table(t)
  assert(type(t)=='table' and type(t[1])=='string' and t[1]:match('^[%a_][%w_]*$'),'session_table: a table name')
  assert((t.where or t.set or t.keep) and not (t.set and not t.where),'session_table: where, set with where, or keep')
  assert(t.before==nil or type(t.before)=='function','session_table: before is a function')
  t.extension=true
  for i,e in ipairs(M.SESSION_TABLES) do
    if e[1]==t[1] then
      assert(e.extension,'session_table: '..t[1]..' is the core\'s')
      M.SESSION_TABLES[i]=t
      return
    end
  end
  -- before `sessions`, which a rule may read
  for i,e in ipairs(M.SESSION_TABLES) do
    if e[1]=='sessions' then table.insert(M.SESSION_TABLES,i,t);return end
  end
end
local special={}
-- Payloads too large for their event: those the runs own, then those from
-- before owners were written down, unless another run's event names them too.
function special.artifacts(db,_,text,remove)
  remove('evidence_artifacts','id IN (SELECT id FROM retention_artifacts WHERE run_id IN ('..text..'))',{})
  if not exists(db,'evidence_events') then return end
  local function refs(condition,fn)
    for _,r in ipairs(rows(db,"SELECT body FROM evidence_events WHERE run_id "..condition.." AND instr(body,'\"artifact_refs\"')>0",{})) do
      local ok,body=pcall(json.decode,r.body)
      for _,ref in ipairs(ok and type(body)=='table' and body.artifact_refs or {}) do
        if type(ref.id)=='string' then fn(ref.id) end
      end
    end
  end
  local old={}
  refs('IN ('..text..')',function(id)
    if #rows(db,'SELECT 1 FROM retention_artifacts WHERE id=?',{id})==0 then old[id]=true end
  end)
  if not next(old) then return end
  refs('NOT IN ('..text..')',function(id) old[id]=nil end)
  for id in pairs(old) do
    checked(db:run('INSERT OR IGNORE INTO retention_deleted_artifacts(id) VALUES(?)',{id}))
    remove('evidence_artifacts','id=?',{id})
  end
end
local function usable(db,t) return exists(db,t[1]) and (not t.needs or columns(db,t[1])[t.needs]) end
-- One entry of the list. int, text: what @int and @text stand for. Inside the
-- caller's transaction.
local function remove_from(db,t,int,text,remove)
  if not usable(db,t) then return end
  if t.before then t.before(db,int,text) end
  if t.keep then return end
  if t.run then return special[t.run](db,int,text,remove) end
  local where=t.where:gsub('@int',function() return int end):gsub('@text',function() return text end)
  if t.set then checked(db:run('UPDATE '..t[1]..' SET '..t.set..' WHERE '..where))
  else remove(t[1],where,{}) end
end
local function remove_sessions(db,int,text,remove)
  for _,t in ipairs(M.SESSION_TABLES) do remove_from(db,t,int,text,remove) end
end
local function remover(db,counts)
  return function(name,condition,args)
    if not exists(db,name) then return end
    local done=checked(db:run('DELETE FROM '..name..' WHERE '..condition,args))
    counts[name]=(counts[name] or 0)+(done.changes or 0)
  end
end
-- Many ids go a few hundred at a time: a statement has a greatest length.
local function each_batch(ids,fn)
  for from=1,#ids,500 do
    local int={}
    for i=from,math.min(from+499,#ids) do int[#int+1]=string.format('%d',ids[i]) end
    fn(table.concat(int,','),"'"..table.concat(int,"','").."'")
  end
end
-- The conversations `roots`, the agents they started, and theirs. -> {id...}
local function tree(db,roots)
  local out={}
  each_batch(roots,function(int)
    for _,r in ipairs(rows(db,'WITH RECURSIVE tree(id) AS (SELECT id FROM sessions WHERE id IN ('..int..') '
      ..'UNION SELECT s.id FROM sessions s JOIN tree t ON s.parent_id=t.id) SELECT id FROM tree',{})) do out[#out+1]=r.id end
  end)
  return out
end
M.session_tree=tree
-- delete_sessions(db, pick) -> {ids, counts} | nil, why
-- Deletes conversations with their agents and every record made from them
-- (M.SESSION_TABLES), all of it or nothing. pick(db) runs inside the
-- transaction and says which: a list of ids, or nil and why not.
function M.delete_sessions(db,pick)
  M.ensure(db)
  local refused
  local out=transaction(db,function()
    local roots,why=pick(db)
    if not roots then refused=why or 'refused';return false end
    local result={ids=tree(db,roots),counts={}}
    local remove=remover(db,result.counts)
    each_batch(result.ids,function(int,text)
      checked(db:run("INSERT OR IGNORE INTO retention_session_ids(id,scope) SELECT id,COALESCE(project,'global') FROM sessions WHERE id IN ("..int..')'))
      remove_sessions(db,int,text,remove)
    end)
    return result
  end)
  if not out then return nil,refused end
  return out
end
-- A conversation deleted before delete_sessions existed left its records, and
-- its id was given again. Once for each store: the ids that some table still
-- names but `sessions` does not are kept from use and their records removed,
-- and so are the records of a reused id that are older than its conversation.
-- An agent whose parent is gone keeps its transcript: it is still listed, and
-- the person can delete it. Table by table, so that a large store is not locked
-- for the whole of it; one that is stopped half-way is done again at the next
-- start. -> {counts} | nil when it was done before
function M.forget_orphans(db)
  M.ensure(db)
  local done="SELECT 1 FROM meta WHERE key='deleted_sessions_forgotten'"
  if #rows(db,done)>0 then return nil end
  local result={counts={}}
  local remove=remover(db,result.counts)
  transaction(db,function()
    local older='EXISTS (SELECT 1 FROM sessions WHERE id=%s AND created>%s)'
    if exists(db,'ctx_nodes') then
      local stale=older:format('ctx_nodes.session','ctx_nodes.created')
      local mixed=rows(db,'SELECT DISTINCT session FROM ctx_nodes WHERE '..stale)
      remove('ctx_fts','rowid IN (SELECT rowid FROM ctx_nodes WHERE '..stale..')',{})
      remove('ctx_nodes',stale,{})
      for _,m in ipairs(mixed) do
        remove('ctx_edges','session=? AND src NOT IN (SELECT id FROM ctx_nodes WHERE session=?)',{m.session,m.session})
      end
    end
    for _,t in ipairs(M.SESSION_TABLES) do
      if t.ids and usable(db,t) then
        for _,column in ipairs(t.ids) do
          if t.at then remove(t[1],older:format(column,t[1]..'.'..t.at),{}) end
          -- an id as store.lua gives them, so that no stray number becomes the highest one
          checked(db:run('INSERT OR IGNORE INTO retention_session_ids(id,scope) SELECT DISTINCT CAST('..column.." AS INTEGER),'global' FROM "..t[1]
            ..' WHERE CAST('..column..' AS INTEGER) BETWEEN 1 AND 2147483647 AND CAST(CAST('..column..' AS INTEGER) AS TEXT)=CAST('..column..' AS TEXT)'
            ..' AND CAST('..column..' AS INTEGER) NOT IN (SELECT id FROM sessions)'))
        end
      end
    end
  end)
  for _,t in ipairs(M.SESSION_TABLES) do
    transaction(db,function()
      remove_from(db,t,'SELECT id FROM retention_session_ids','SELECT CAST(id AS TEXT) FROM retention_session_ids',remove)
    end)
  end
  checked(db:run("INSERT OR REPLACE INTO meta(key,value) VALUES('deleted_sessions_forgotten','1')"))
  return result
end
function M.delete_scope(scope)
  scope_name(scope);local db=connection()
  local evidence=require('evidence')
  if not evidence.status().redaction_blocked then
    assert(evidence.redact(scope)==scope,'retention_scope_sensitive')
  else
    -- Do not add a new possibly-secret label while redaction is fail-closed.
    -- Existing trusted ownership must still be deletable without clearing it.
    local known=false
    for _,name in ipairs({'retention_scopes','retention_cache','import_tombstones','import_sources'}) do
      if exists(db,name) and #rows(db,'SELECT 1 FROM '..name..' WHERE scope=? LIMIT 1',{scope})>0 then known=true end
    end
    for _,name in ipairs({'sessions','memory'}) do
      if exists(db,name) and #rows(db,"SELECT 1 FROM "..name.." WHERE COALESCE(project,'global')=? LIMIT 1",{scope})>0 then known=true end
    end
    assert(known,'retention_scope_unavailable')
  end
  local manifest=transaction(db,function()
    local now=os.time()
    -- Tombstone first, in the same transaction as removal and outbox creation.
    checked(db:run('INSERT INTO retention_scopes(scope,deleted_at) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET deleted_at=COALESCE(deleted_at,excluded.deleted_at)',{scope,now}))
    checked(db:run('INSERT OR IGNORE INTO import_tombstones(scope) VALUES(?)',{scope}))
    local id=require('evidence').id('deletion')
    checked(db:run("INSERT OR IGNORE INTO retention_outbox(id,scope,status,created) VALUES(?,?,'pending',?)",{id,scope,now}))
    local out=rows(db,'SELECT id,status FROM retention_outbox WHERE scope=?',{scope})[1]
    local result={id=out.id,scope=scope,local_deleted=true,external_status=out.status,counts={},physical_erasure=false}
    local function remove(name,condition,args)
      if not exists(db,name) then return end
      local n=rows(db,'SELECT COUNT(*) AS n FROM '..name..' WHERE '..condition,args)[1].n
      checked(db:run('DELETE FROM '..name..' WHERE '..condition,args));result.counts[name]=(result.counts[name] or 0)+n
    end
    local owned='SELECT run_id FROM retention_runs WHERE scope=?'
    -- Existing sessions are trusted ownership, even if their native evidence
    -- predates scope recording. Never infer ownership from event payload text.
    if exists(db,'sessions') then
      owned=owned.." UNION SELECT CAST(id AS TEXT) FROM sessions WHERE COALESCE(project,'global')=(SELECT scope FROM retention_scopes WHERE scope=?1)"
    end
    checked(db:run('UPDATE retention_lineage SET invalid=1 WHERE run_id IN ('..owned..')',{scope}))
    -- Native pre-migration session events can have artifact refs without an
    -- ownership index. Their trusted session/run owner supplies the boundary.
    if exists(db,'evidence_events') then
      local ids={}
      for _,r in ipairs(rows(db,'SELECT body FROM evidence_events WHERE run_id IN ('..owned..')',{scope})) do
        for _,ref in ipairs(json.decode(r.body).artifact_refs or {}) do
          assert(type(ref.id)=='string','retention_artifact_invalid');ids[ref.id]=true
        end
      end
      if next(ids) then
        for _,r in ipairs(rows(db,'SELECT body FROM evidence_events WHERE run_id NOT IN ('..owned..')',{scope})) do
          for _,ref in ipairs(json.decode(r.body).artifact_refs or {}) do assert(not ids[ref.id],'retention_artifact_shared') end
        end
        for id in pairs(ids) do
          checked(db:run('INSERT OR IGNORE INTO retention_deleted_artifacts(id) VALUES(?)',{id}))
          remove('evidence_artifacts','id=?',{id})
        end
      end
    end
    remove('evidence_artifacts','id IN (SELECT id FROM retention_artifacts WHERE run_id IN ('..owned..'))',{scope})
    for _,name in ipairs({'evidence_events','evidence_gaps','durable_steps'}) do remove(name,'run_id IN ('..owned..')',{scope}) end
    remove('durable_runs','id IN ('..owned..')',{scope})
    for _,name in ipairs({'invocation_log','invocation_tasks'}) do
      remove(name,'run_id IN ('..owned..') OR scope=?',{scope,scope})
    end
    remove('durable_cache','key IN (SELECT key FROM retention_cache WHERE scope=?)',{scope})
    for _,name in ipairs({'import_events','import_sources','import_refs','import_quarantine','import_checkpoints','import_aliases'}) do remove(name,'scope=?',{scope}) end
    remove('records','CAST(run_id AS TEXT) IN ('..owned..')',{scope})
    if exists(db,'sessions') then
      -- Project ownership is a store contract; NULL is the explicit global lane.
      local ids={}
      -- Retain id-only ownership so late journal/record producers are blocked.
      for _,r in ipairs(rows(db,"SELECT id FROM sessions WHERE COALESCE(project,'global')=?",{scope})) do
        checked(db:run('INSERT OR IGNORE INTO retention_session_ids(id,scope) VALUES(?,?)',{r.id,scope}))
        ids[#ids+1]=r.id
      end
      each_batch(ids,function(int,text) remove_sessions(db,int,text,remove) end)
    end
    remove('memory',"COALESCE(project,'global')=?",{scope})
    return result
  end)
  -- Local deletion is committed; the external side is attempted after it so
  -- an adapter's network call never holds the write transaction open.
  if external_index~=nil and manifest.external_status=='pending' then
    M.reconcile(nil,manifest.id)
    manifest.external_status=rows(db,'SELECT status FROM retention_outbox WHERE id=?',{manifest.id})[1].status
  end
  return manifest
end
-- reconcile(adapter?, only_id?) -> {acknowledged, skipped, unresolved}
-- With no adapter argument the configured external index is used. A host that
-- declared external_index=false has no index to clean, so its pending jobs are
-- marked 'skipped' rather than left waiting for an adapter that will never come.
function M.reconcile(adapter,only_id)
  if adapter==nil then adapter=external_index end
  assert(adapter==false or type(adapter)=='function','retention_adapter_required')
  local acknowledged,skipped=0,0
  for _,job in ipairs(M.pending()) do
    local id=job.id
    if only_id==nil or only_id==id then
      if adapter==false then
        checked(connection():run("UPDATE retention_outbox SET status='skipped' WHERE id=? AND status='pending'",{id}))
        skipped=skipped+1
      else
        -- The adapter owns protocol and remote authentication. A bare true is not
        -- proof: acknowledge this exact durable deletion identifier explicitly.
        local ok,receipt=pcall(adapter,job)
        if ok and type(receipt)=='table' and receipt.acknowledged==true and receipt.id==id then
          checked(connection():run("UPDATE retention_outbox SET status='acknowledged' WHERE id=? AND status='pending'",{id}))
          acknowledged=acknowledged+1
        end
      end
    end
  end
  return {acknowledged=acknowledged,skipped=skipped,unresolved=M.pending()}
end
function M.sweep(now)
  now=now or os.time();assert(type(now)=='number' and now==now and now<math.huge,'retention_time_required')
  local result={deleted_scopes=0,counts={},unresolved={},external={acknowledged=0,skipped=0},deferred={}}
  local db=connection()
  for _,r in ipairs(rows(db,'SELECT scope FROM retention_scopes WHERE deleted_at IS NULL AND expires_at<=?',{now})) do
    -- Expiry waits for a thread that has not finished (running, parked or
    -- cut off): its session log is what a resume replays, so deleting it
    -- would turn a resumable thread into a lost one. The next sweep after it
    -- ends deletes the scope. An explicit delete_scope is not deferred.
    local live=exists(db,'sessions') and rows(db,"SELECT id FROM sessions WHERE COALESCE(project,'global')=? "
      .."AND status IN ('running','waiting','interrupted') LIMIT 1",{r.scope})[1]
    if live then result.deferred[#result.deferred+1]=r.scope else
      local m=M.delete_scope(r.scope);result.deleted_scopes=result.deleted_scopes+1
      if m.external_status=='acknowledged' or m.external_status=='skipped' then
        result.external[m.external_status]=result.external[m.external_status]+1
      end
      for name,n in pairs(m.counts) do result.counts[name]=(result.counts[name] or 0)+n end
    end
  end
  -- Jobs left from earlier sweeps or a failed adapter call are retried here.
  if external_index~=nil then
    local r=M.reconcile()
    result.external.acknowledged=result.external.acknowledged+r.acknowledged
    result.external.skipped=result.external.skipped+r.skipped
  end
  local outcomes=rows(connection(),"SELECT status,COUNT(*) AS n FROM retention_outbox GROUP BY status")
  result.external.totals={}
  for _,r in ipairs(outcomes) do result.external.totals[r.status]=r.n end
  result.unresolved=M.pending();return result
end
function M.export_run(id,profile)
  assert(profile==nil or profile=='redacted','retention_export_profile_invalid')
  local ok,result=pcall(function()
    local db=connection();local evidence=require('evidence')
    return transaction(db,function()
    local scope=M.assert_run(db,id)
    local events
    -- Use this connection, not another module's optional fixture connection.
    assert(exists(db,'evidence_events'),'retention_evidence_missing')
    events={}
    for _,r in ipairs(rows(db,'SELECT body FROM evidence_events WHERE run_id=? ORDER BY seq',{tostring(id)})) do events[#events+1]=json.decode(r.body) end
    assert(#events>0,'retention_evidence_missing')
    local artifacts,pending,finished={},{},{}
    local incomplete=not scope or evidence.status().coverage~='observations_only'
    if exists(db,'evidence_gaps') and #rows(db,'SELECT run_id FROM evidence_gaps WHERE run_id=?',{tostring(id)})>0 then incomplete=true end
    if exists(db,'evidence_capture_state') and #rows(db,'SELECT id FROM evidence_capture_state WHERE id=1')>0 then incomplete=true end
    local function inspect(v)
      if type(v)~='table' then return end
      if v.start_capture and v.start_capture~='recorded' or v.coverage=='incomplete' or v.effects_incomplete==true then incomplete=true end
      if v.evidence_marker and v.evidence_marker~='redacted' and v.evidence_marker~='artifact' then incomplete=true end
      for _,x in pairs(v) do inspect(x) end
    end
    for _,e in ipairs(events) do
      local kind,phase=e.kind:match('^(.*)%.(start)$')
      if not kind then kind,phase=e.kind:match('^(.*)%.(terminal)$') end
      if phase then
        if not e.correlation_id then incomplete=true
        else
          local key=json.encode({kind,e.correlation_id,e.attempt_id or '1'})
          if phase=='start' then
            if pending[key] or finished[key] then incomplete=true end
            pending[key]=true
          else
            if not pending[key] or finished[key] then incomplete=true end
            pending[key]=nil;finished[key]=true
          end
        end
      end
      inspect(e)
      for _,ref in ipairs(e.artifact_refs or {}) do
        local row=rows(db,'SELECT body FROM evidence_artifacts WHERE id=?',{ref.id})[1]
        assert(row,'retention_artifact_missing');artifacts[ref.id]=json.decode(row.body);inspect(artifacts[ref.id])
      end
    end
    if next(pending) then incomplete=true end
    local artifact=evidence.redact{schema_version=1,profile='redacted',run_id=tostring(id),scope=scope,events=events,artifacts=artifacts}
    inspect(artifact)
    artifact.coverage=incomplete and 'incomplete' or 'observed'
    -- Observation export is never itself a successful evaluation/promotion.
    artifact.promotion_qualified=false;artifact.evidence_complete=not incomplete
    return artifact
    end)
  end)
  if not ok then return nil,'retention_export_unavailable' end
  return result
end
function M.register_lineage(id,run_ids)
  assert(type(id)=='string' and #id>0 and type(run_ids)=='table' and #run_ids>0,'retention_lineage_required')
  local db=connection()
  return transaction(db,function()
    for _,run_id in ipairs(run_ids) do
      assert(M.assert_run(db,run_id),'retention_scope_required')
      checked(db:run('INSERT OR IGNORE INTO retention_lineage(id,run_id) VALUES(?,?)',{id,tostring(run_id)}))
    end
    return true
  end)
end
function M.lineage(id)
  local list=rows(connection(),'SELECT run_id,invalid FROM retention_lineage WHERE id=?',{id})
  local valid=#list>0
  for _,r in ipairs(list) do
    local artifact=M.export_run(r.run_id)
    if r.invalid~=0 or not artifact or not artifact.evidence_complete then valid=false end
  end
  return {valid=valid,promotion_qualified=false,dependencies=list}
end
return M
