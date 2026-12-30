-- memory.lua -- durable, cross-session memory, backed by the SQLite store
-- (see store.lua). The system prompt gets an index of titles + previews;
-- recall uses FTS5. The remember/recall/forget tool interface is unchanged.
local M = {}

-- The project a memory operation belongs to. Everything here is scoped to the
-- CURRENT project, with `global` readable underneath and ranked below it (the
-- rule lives in store.lua's SQL). A memory written while working on one story
-- is therefore invisible to another, which is the entire point.
local function here()
  local ok, proj = pcall(require, "project")
  return ok and proj.current() or nil
end
M.scope = here

-- Where a memory is filed: "project" (the default) is this project, "org" is
-- global, "crew" is a team the acting principal is in. With no team named, the
-- only one it is in. -> project | nil (global); or false, why.
M.SCOPES = { "project", "crew", "org" }
local function filed(scope, team)
  if scope == nil then scope = team and "crew" or "project" end
  if scope == "project" then return here() end
  if scope == "org" then return nil end
  if scope ~= "crew" then return false, "scope must be project, crew or org" end
  local A = require("access")
  if team == nil then
    local mine = A.teams()
    if #mine ~= 1 then return false, "scope crew needs a team" end
    team = mine[1]
  end
  if not A.valid_team(team) then return false, "not a team name: '" .. tostring(team) .. "'" end
  if not A.visible(nil, { teams = { team } }) then return false, "not a member of team " .. team end
  return bog.store.crew_project(team)
end

-- ---- memories shared with a team (BTEAM-30) ----------------------------------------
--
-- `boggart team share memory TITLE --team TEAM` writes the memory as a moot
-- artifact (lua/moot.lua): body { title, body, tier?, importance? }, id made
-- from the title, so two people sharing one title edit one memory. Git or a
-- hub carries it like any artifact. Here every memory in the current team
-- folder is copied into the store, filed by team and author, where recall
-- finds it for the team's members. A new version replaces the copy; a
-- withdrawn one (`boggart team withdraw memory TITLE`) goes.
--
-- The text is somebody else's and reaches every member's prompt index, so it
-- is held to limits: a title on one line, no control bytes, and at most
-- SHARED_MAX memories a team (the newest) with SHARED_INDEX in the index.
M.TITLE_MAX = 200
M.SHARED_BODY_MAX = 64 * 1024
M.SHARED_MAX = 500
M.SHARED_INDEX = 40

local function clean(s) return (s:gsub("[%z\1-\8\11-\31\127]", ""):gsub("\194[\128-\159]", "")) end

function M.artifact_id(title)
  local slug = title:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""):sub(1, 40)
  return (slug ~= "" and slug or "memory") .. "-" .. require("hash_c").sha256(title):sub(1, 12)
end

-- memory_of(body) -> { title, body, tier, importance } | nil, why
function M.memory_of(b)
  if type(b) ~= "table" then return nil, "no body" end
  if type(b.title) ~= "string" or not b.title:find("%S") or #b.title > M.TITLE_MAX or b.title:find("%c") or clean(b.title) ~= b.title then
    return nil, "a title is one line of at most " .. M.TITLE_MAX .. " bytes"
  end
  if type(b.body) ~= "string" or #b.body > M.SHARED_BODY_MAX then
    return nil, "a body is text of at most " .. M.SHARED_BODY_MAX .. " bytes"
  end
  if b.tier ~= nil and not require("recall").valid_tier(b.tier) then return nil, "unknown tier" end
  local imp = tonumber(b.importance)
  if b.importance ~= nil and not (imp and imp >= 0 and imp <= 1) then return nil, "importance is 0 to 1" end
  return { title = b.title, body = clean(b.body), tier = b.tier, importance = imp }
end

-- The body to share a memory as: this project's, else the team's own, else
-- global. -> body | nil, why
function M.share_body(title, team)
  local places = { here() or false, team and bog.store.crew_project(team) or false, false }
  for i, p in ipairs(places) do
    if p or i == 3 then
      local r = bog.db:query("SELECT title,body,tier,importance FROM memory WHERE title=? AND COALESCE(project,'')=?",
        { title, p or "" })[1]
      if r then
        local b, why = M.memory_of(r)
        if not b then return nil, why end
        return b
      end
    end
  end
  return nil, "no memory titled '" .. tostring(title) .. "'"
end

local imported = setmetatable({}, { __mode = "k" })
-- import_team(): the current team folder's memories into the store, unless
-- this is the read of it that was imported last (moot caches one for a
-- moment). Never raises: a broken folder must not take recall down.
function M.import_team()
  if not (bog.store and bog.db) then return end
  pcall(function()
    local moot = require("moot")
    local merged = moot.all()
    if imported[merged] == bog.db then return end
    local list = {}
    for _, m in pairs(merged) do if m.kind == "memory" then list[#list + 1] = m end end
    table.sort(list, function(a, b) return a.version > b.version end)
    local wanted, n = {}, {}
    for _, m in ipairs(list) do
      local b = M.memory_of(m.body)
      if b and M.artifact_id(b.title) == m.id then
        for _, team in ipairs(m.teams) do
          n[team] = (n[team] or 0) + 1
          if n[team] <= M.SHARED_MAX then
            wanted[team] = wanted[team] or {}
            local ms = require("moot").hlc_parse(m.version:match("^[%d.]+"))
            -- a clock ahead of this one must not keep a memory fresh for good
            wanted[team][b.title] = { body = b.body, principal = m.from, origin = m.version, tier = b.tier,
              importance = b.importance, updated = math.min(math.floor((ms or 0) / 1000), os.time()) }
          end
        end
      end
    end
    bog.store.moot_put(moot.root(), wanted)
    imported[merged] = bog.db
  end)
end

function M.list()
  M.import_team()
  local out = {}
  for _, row in ipairs(bog.store.mem_list(here())) do
    local preview = (row.body or ""):gsub("%s+", " "):sub(1, 100)
    -- A global memory surfacing inside a project is labelled, so you can see
    -- where an answer came from and demote or forget it.
    -- `is_global`, not `global`: Lua 5.5 made `global` a keyword, so it cannot
    -- be a bare key in a table constructor.
    out[#out + 1] = { title = row.title, preview = preview, body = row.body,
                      project = row.project, is_global = (row.project == nil),
                      scope = row.scope, team = row.team,
                      from = row.shared and row.principal or nil }
  end
  return out
end

function M.index_text()
  local items = M.list()
  if #items == 0 then
    return "(no stored memories yet -- use the remember tool to save durable facts)"
  end
  local parts, shared = {}, 0
  for _, it in ipairs(items) do
    if it.from then shared = shared + 1 end
    if not it.from then parts[#parts + 1] = string.format("- %s: %s", it.title, it.preview)
    elseif shared <= M.SHARED_INDEX then
      parts[#parts + 1] = string.format("- %s (shared by %s): %s", it.title, it.from, it.preview)
    end
  end
  if shared > M.SHARED_INDEX then
    parts[#parts + 1] = string.format("(%d more shared by your teams; recall finds them)", shared - M.SHARED_INDEX)
  end
  return table.concat(parts, "\n")
end

-- Writes land in the current project. Promotion to global is a separate,
-- explicit act -- the opposite default would recreate exactly the bleed
-- projects exist to stop.
-- opts.tier and opts.importance weigh it for recall (lua/recall.lua).
-- opts.scope and opts.team file it elsewhere (see `filed`); -> nil, why when
-- the acting principal may not write there.
function M.remember(title, body, opts)
  local where, why = filed(opts and opts.scope, opts and opts.team)
  if where == false then return nil, why end
  local res = bog.store.mem_put(title, body, where, opts)
  -- Consolidation rides on writes: a store that is written to is a store in
  -- use, and the sweep is two indexed deletes.
  pcall(function() require("recall").sweep(nil, require("consolidate").spare()) end)
  return res
end

-- Best matches whole, up to this many bytes; the rest by title, so a broad query
-- costs a page and not the whole store.
M.RECALL_BYTES = 12000

-- opts.peek: look without counting it as a use (a skill's own probe), so
-- it neither promotes a memory nor keeps it fresh. opts.now: the clock (tests).
-- opts.scope: only memories of that scope.
function M.recall(query, opts)
  opts = opts or {}
  M.import_team()
  local R = require("recall")
  local rows = R.rank(R.candidates(query, here()), opts.now)
  -- The memory.recall ladder site (opt-in) reranks the best matches by
  -- relevance; with it off or unsure the full-text order stands.
  local sites = bog.ladder_sites
  local reordered = sites and sites.recall_order and sites.recall_order(query, rows)
  if reordered then rows = reordered end
  if opts.scope then
    local kept = {}
    for _, r in ipairs(rows) do if r.scope == opts.scope then kept[#kept + 1] = r end end
    rows = kept
  end
  local parts, used, rest, shown = {}, 0, {}, {}
  for _, r in ipairs(rows) do
    local head = "# " .. r.title
    if r.project == nil and not (require("project").is_global()) then
      head = head .. "   (global)"
    elseif r.team then
      head = head .. "   (crew " .. r.team .. (r.shared and (", from " .. tostring(r.principal)) or "") .. ")"
    end
    local text = head .. "\n" .. (r.body or "")
    if #parts == 0 or used + #text <= M.RECALL_BYTES then
      parts[#parts + 1], used = text, used + #text
      shown[#shown + 1] = r
    else
      rest[#rest + 1] = "- " .. r.title
    end
  end
  -- Only what was shown in full was used; a title in the overflow list was not.
  if not opts.peek then R.touch(shown, opts.now) end
  if #rest > 0 then
    parts[#parts + 1] = string.format("%d more matches, by title (recall a title for its text):\n%s",
      #rest, table.concat(rest, "\n"))
  end
  return table.concat(parts, "\n\n---\n\n")
end

-- Forget within this project; global memories are only forgotten from global,
-- and a crew's only by naming the team, from inside it.
function M.forget(title, team)
  local where, why = filed(nil, team)
  if where == false then return false, why end
  return bog.store.mem_del(title, where)
end

-- The explicit promotion: move a memory from this project into global, where
-- every project can read it.
function M.promote(title) return bog.store.mem_promote(title, here()) end

-- Tool definitions contributed to the registry by tools.lua.
M.tools = {
  remember = {
    description = "Save a durable fact to long-term memory (SQLite-backed) so it survives across "
      .. "sessions. Use for user preferences, project facts, decisions, and anything worth "
      .. "remembering later. Re-using a title overwrites that memory.",
    input_schema = {
      type = "object",
      properties = {
        title = { type = "string", description = "Short unique title (the key)." },
        body = { type = "string", description = "The full note to store." },
        tier = { type = "string", enum = { "working", "episodic", "semantic", "procedural" },
          description = "How long it stays current: working (the task at hand, fades in days), "
            .. "episodic (what happened), semantic (a durable fact, the default), "
            .. "procedural (how things are done). Memories recalled often move up a tier." },
        importance = { type = "number", description = "0..1, default 0.5. 0.8 or more is never "
          .. "forgotten by consolidation." },
        scope = { type = "string", enum = M.SCOPES, description = "Who recalls it: this project "
          .. "(the default), crew (the members of a team, in any project) or org (everyone, in any project)." },
        team = { type = "string", description = "The team of a crew memory; needed when you are in several." },
      },
      required = { "title", "body" },
    },
    run = function(a)
      if type(a.title) ~= "string" or a.title == "" then return "Tool error: remember requires a 'title'" end
      if a.tier ~= nil and not require("recall").valid_tier(a.tier) then
        return "Tool error: tier must be working, episodic, semantic or procedural"
      end
      local imp = a.importance ~= nil and tonumber(a.importance) or nil
      if a.importance ~= nil and (not imp or imp < 0 or imp > 1) then
        return "Tool error: importance must be a number from 0 to 1"
      end
      local done, why = M.remember(a.title, a.body or "",
        { tier = a.tier, importance = imp, scope = a.scope, team = a.team })
      if not done then return "Tool error: " .. tostring(why) end
      return "Remembered: " .. a.title
    end,
  },
  recall = {
    description = "Search stored memories by full-text query (FTS5), ranked by relevance, "
      .. "recency and importance. With no query, returns all of them.",
    input_schema = {
      type = "object",
      properties = { query = { type = "string", description = "Optional full-text query." },
        scope = { type = "string", enum = M.SCOPES, description = "Only memories of this scope." } },
    },
    run = function(a)
      local text = M.recall(a.query, { peek = a.peek == true, scope = a.scope })
      if text == "" then return "(no matching memories)" end
      return text
    end,
  },
  forget = {
    description = "Delete a stored memory by its exact title.",
    input_schema = {
      type = "object",
      properties = { title = { type = "string" },
        team = { type = "string", description = "For a crew memory: its team." } },
      required = { "title" },
    },
    run = function(a)
      local gone, why = M.forget(a.title or "", a.team)
      if gone then return "Forgot: " .. tostring(a.title) end
      if why then return "Tool error: " .. why end
      for _, m in ipairs(M.list()) do
        if m.from and m.title == a.title then
          return "Tool error: that memory is shared by team " .. m.team .. ", not kept here; a member withdraws it with "
            .. "`boggart team withdraw memory`"
        end
      end
      return "Tool error: no memory titled " .. tostring(a.title)
    end,
  },
}

-- Scoped process/evidence index. Construction and installation are host-only;
-- generated workflows receive the resulting narrow functions, never open().
local json=require('json')
local function checked(v,e) assert(v~=nil and v~=false,e or 'memory_storage_failed');return v end
local function rows(db,sql,args) return checked(db:query(sql,args)) end
local function transaction(db,fn)
  checked(db:exec('BEGIN IMMEDIATE'))
  local ok,result=pcall(fn)
  if ok then checked(db:exec('COMMIT'));return result end
  db:exec('ROLLBACK');error(result,0)
end
local function schema(db)
  require('evidence_retention').ensure(db)
  checked(db:exec([[
CREATE TABLE IF NOT EXISTS scoped_memory(scope TEXT NOT NULL,source_id TEXT NOT NULL,revision INTEGER NOT NULL,acked INTEGER NOT NULL DEFAULT 0,deleted INTEGER NOT NULL DEFAULT 0,body TEXT NOT NULL,PRIMARY KEY(scope,source_id));
CREATE TABLE IF NOT EXISTS scoped_memory_identity(id INTEGER PRIMARY KEY CHECK(id=1),namespace TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS scoped_memory_sync(scope TEXT PRIMARY KEY,token TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS scoped_memory_deleted_sources(scope TEXT NOT NULL,source_ref TEXT NOT NULL,PRIMARY KEY(scope,source_ref));
CREATE TABLE IF NOT EXISTS scoped_memory_refs(scope TEXT NOT NULL,source_id TEXT NOT NULL,source_ref TEXT NOT NULL,PRIMARY KEY(scope,source_id,source_ref));
CREATE TABLE IF NOT EXISTS scoped_memory_vectors(scope TEXT NOT NULL,source_id TEXT NOT NULL,revision INTEGER NOT NULL,model TEXT NOT NULL,vec TEXT NOT NULL,PRIMARY KEY(scope,source_id));
CREATE TRIGGER IF NOT EXISTS scoped_memory_vector_drop AFTER UPDATE ON scoped_memory WHEN NEW.deleted<>0 OR NEW.revision<>OLD.revision BEGIN
 DELETE FROM scoped_memory_vectors WHERE scope=NEW.scope AND source_id=NEW.source_id;
END;
CREATE TRIGGER IF NOT EXISTS scoped_memory_scope_delete AFTER UPDATE OF deleted_at ON retention_scopes WHEN NEW.deleted_at IS NOT NULL BEGIN
 UPDATE scoped_memory SET deleted=1,body='{}',revision=revision+1 WHERE scope=NEW.scope AND deleted=0;
 DELETE FROM scoped_memory_refs WHERE scope=NEW.scope;
 DELETE FROM scoped_memory_deleted_sources WHERE scope=NEW.scope;
END;
CREATE TRIGGER IF NOT EXISTS scoped_memory_scope_insert AFTER INSERT ON retention_scopes WHEN NEW.deleted_at IS NOT NULL BEGIN
 UPDATE scoped_memory SET deleted=1,body='{}',revision=revision+1 WHERE scope=NEW.scope AND deleted=0;
 DELETE FROM scoped_memory_refs WHERE scope=NEW.scope;
 DELETE FROM scoped_memory_deleted_sources WHERE scope=NEW.scope;
END;
CREATE TRIGGER IF NOT EXISTS scoped_memory_import_delete AFTER INSERT ON import_tombstones BEGIN
 UPDATE scoped_memory SET deleted=1,body='{}',revision=revision+1 WHERE scope=NEW.scope AND deleted=0;
 DELETE FROM scoped_memory_refs WHERE scope=NEW.scope;
 DELETE FROM scoped_memory_deleted_sources WHERE scope=NEW.scope;
END;
CREATE TRIGGER IF NOT EXISTS scoped_memory_fence_insert BEFORE INSERT ON scoped_memory WHEN NEW.deleted=0 AND (EXISTS(SELECT 1 FROM retention_scopes WHERE scope=NEW.scope AND deleted_at IS NOT NULL) OR EXISTS(SELECT 1 FROM import_tombstones WHERE scope=NEW.scope)) BEGIN SELECT RAISE(ABORT,'retention_scope_deleted'); END;
CREATE TRIGGER IF NOT EXISTS scoped_memory_fence_update BEFORE UPDATE ON scoped_memory WHEN NEW.deleted=0 AND (EXISTS(SELECT 1 FROM retention_scopes WHERE scope=NEW.scope AND deleted_at IS NOT NULL) OR EXISTS(SELECT 1 FROM import_tombstones WHERE scope=NEW.scope)) BEGIN SELECT RAISE(ABORT,'retention_scope_deleted'); END;
]]))
  checked(db:run('INSERT OR IGNORE INTO scoped_memory_identity(id,namespace) VALUES(1,?)',{require('evidence').id('memory')}))
end
local filter_fields={kind=true,code_version=true,step=true,dependency=true,context_ref=true,relation=true,target=true,source_ref=true}
local function scalar(s,name)
  assert(type(s)=='string' and #s>0 and #s<=1024,'invalid '..name);return s
end
local function canonical(value,depth)
  if type(value)~='table' then return json.encode(value) end
  depth=(depth or 0)+1;assert(depth<=16,'memory metadata too deep')
  local keys,array={},true
  for key in pairs(value) do keys[#keys+1]=key;if type(key)~='number' or key%1~=0 or key<1 then array=false end end
  if array and #keys>0 then
    local out={};for i=1,#keys do assert(value[i]~=nil,'sparse memory metadata');out[i]=canonical(value[i],depth) end
    return '['..table.concat(out,',')..']'
  end
  for _,key in ipairs(keys) do assert(type(key)=='string','invalid metadata key') end
  table.sort(keys);local out={}
  for _,key in ipairs(keys) do out[#out+1]=json.encode(key)..':'..canonical(value[key],depth) end
  return '{'..table.concat(out,',')..'}'
end
local function matches(doc,filters)
  for k,v in pairs(filters) do if doc[k]~=v then return false end end
  return true
end
function M.open(options)
  assert(type(options)=='table','host options required')
  local db=assert(options.db or (bog and bog.db),'memory database required')
  local scope=scalar(options.scope,'host scope')
  assert(type(options.authorize)=='function','host authority callback required')
  local retention,evidence=require('evidence_retention'),require('evidence')
  schema(db);retention.assert_scope(db,scope)
  assert(evidence.redact(scope)==scope,'sensitive scope')
  checked(db:run('INSERT OR IGNORE INTO retention_scopes(scope) VALUES(?)',{scope}))
  local namespace=rows(db,'SELECT namespace FROM scoped_memory_identity WHERE id=1')[1].namespace
  local adapter=options.adapter
  if options.export==true and not adapter then
    adapter=require('adapters.gestalt').new{scope=scope,namespace=namespace,base_url=options.base_url,
      api_key=options.api_key,timeout=options.timeout,capability_prefix=options.capability_prefix}
  end
  assert(not adapter or adapter.scope==scope,'adapter scope mismatch')
  local self={scope=scope,namespace=namespace}
  local function authorized(requested,deleted_ok,operation)
    assert(requested==nil or requested==scope,'memory_scope_denied')
    local inherited=require('invoke').correlation().scope
    assert(inherited==nil or inherited==scope,'memory_scope_denied')
    assert(options.authorize(scope,operation or 'read')==true,'memory_scope_denied')
    if not deleted_ok then retention.assert_scope(db,scope) end
  end
  local function get(id) return rows(db,'SELECT * FROM scoped_memory WHERE scope=? AND source_id=?',{scope,id})[1] end
  function self:put(document)
    authorized(nil,false,'write');assert(type(document)=='table','document required')
    local doc=evidence.redact(document)
    scalar(doc.source_id,'source_id');scalar(doc.source_ref,'source_ref')
    assert(doc.source_id==document.source_id and doc.source_ref==document.source_ref,'sensitive source identity')
    assert(type(doc.text)=='string' and #doc.text<=65536,'bounded text required')
    assert(doc.scope==nil or doc.scope==scope,'memory_scope_denied')
    if doc.run_id then assert(retention.assert_run(db,doc.run_id)==scope,'source run scope mismatch') end
    doc.scope=scope;doc.revision=nil
    for k in pairs(filter_fields) do if doc[k]~=nil then scalar(doc[k],k) end end
    if doc.source_span then
      assert(type(doc.source_span)=='table' and type(doc.source_span.start)=='number' and type(doc.source_span.finish)=='number'
        and doc.source_span.start>=0 and doc.source_span.finish>=doc.source_span.start,'invalid source span')
    end
    local encoded=canonical(doc);assert(#encoded<=131072,'memory document too large')
    return transaction(db,function()
      authorized(nil,false,'write')
      assert(#rows(db,'SELECT 1 FROM scoped_memory_deleted_sources WHERE scope=? AND source_ref=?',{scope,doc.source_ref})==0,'source_deleted')
      for _,ref in ipairs(doc.source_refs or {}) do assert(#rows(db,'SELECT 1 FROM scoped_memory_deleted_sources WHERE scope=? AND source_ref=?',{scope,ref})==0,'source_deleted') end
      local previous=get(doc.source_id)
      if previous and previous.deleted==0 and previous.body==encoded then return previous.revision end
      local revision=(previous and previous.revision or 0)+1
      checked(db:run('INSERT INTO scoped_memory(scope,source_id,revision,body) VALUES(?,?,?,?) ON CONFLICT(scope,source_id) DO UPDATE SET revision=excluded.revision,body=excluded.body,deleted=0',{scope,doc.source_id,revision,encoded}))
      checked(db:run('DELETE FROM scoped_memory_refs WHERE scope=? AND source_id=?',{scope,doc.source_id}))
      local refs={doc.source_ref}
      for i,ref in ipairs(doc.source_refs or {}) do assert(i<=64,'too many source refs');refs[#refs+1]=scalar(ref,'source reference') end
      for _,ref in ipairs(refs) do checked(db:run('INSERT OR IGNORE INTO scoped_memory_refs VALUES(?,?,?)',{scope,doc.source_id,ref})) end
      return revision
    end)
  end
  function self:remove(source_id)
    authorized(nil,true,'write');scalar(source_id,'source_id')
    return transaction(db,function()
      local old=get(source_id)
      if old and old.deleted~=0 then return old.revision end
      local revision=(old and old.revision or 0)+1
      checked(db:run("INSERT INTO scoped_memory(scope,source_id,revision,deleted,body) VALUES(?,?,?,1,'{}') ON CONFLICT(scope,source_id) DO UPDATE SET revision=excluded.revision,deleted=1,body='{}'",{scope,source_id,revision}))
      return revision
    end)
  end
  function self:remove_source(source_ref)
    authorized(nil,true,'write');scalar(source_ref,'source_ref')
    return transaction(db,function()
      checked(db:run('INSERT OR IGNORE INTO scoped_memory_deleted_sources VALUES(?,?)',{scope,source_ref}))
      checked(db:run("UPDATE scoped_memory SET deleted=1,body='{}',revision=revision+1 WHERE scope=? AND deleted=0 AND source_id IN (SELECT source_id FROM scoped_memory_refs WHERE scope=? AND source_ref=?)",{scope,scope,source_ref}))
      return true
    end)
  end
  local function pending()
    return rows(db,'SELECT COUNT(*) AS n FROM scoped_memory WHERE scope=? AND revision<>acked',{scope})[1].n
  end
  local function hydrate(row)
    local doc=json.decode(row.body);doc.revision=row.revision;doc.scope=scope
    return doc
  end
  -- Advanced modes run over authoritative local rows. Gestalt's ES layer only
  -- ranks whole-document BM25, so sending these remotely would either fail or
  -- answer a different question; computing them here keeps the hits hydrated
  -- from the same revision-checked rows as every other path. Each mode works
  -- or raises; none answers an empty page for a question it did not ask.
  local CANDIDATES,FANOUT,MAX_HOPS=256,32,4
  local function candidates(filters,coverage)
    local list=rows(db,'SELECT * FROM scoped_memory WHERE scope=? AND deleted=0 ORDER BY source_id LIMIT ?',{scope,CANDIDATES+1})
    coverage.local_truncated=#list>CANDIDATES
    local out={}
    for i,row in ipairs(list) do
      if i>CANDIDATES then break end
      local doc=hydrate(row)
      if matches(doc,filters) then out[#out+1]=doc end
    end
    return out
  end
  local function terms(text)
    local out={}
    for word in tostring(text):lower():gmatch('[%w_\128-\255]+') do out[#out+1]=word end
    return out
  end
  -- Okapi BM25 (k1=1.2, b=0.75) over ONE field, with corpus statistics from
  -- the scoped candidate set, so a name match outranks the same word buried
  -- in a long body. Non-string field values are not text and never match.
  local function field_bm25(query,opts,filters,coverage)
    local field=opts.field or 'text'
    assert(type(field)=='string' and field:match('^[%a_][%w_]*$'),'invalid search field')
    local qterms=terms(query);assert(#qterms>0,'field search requires query terms')
    local docs,df,total={}, {},0
    for _,doc in ipairs(candidates(filters,coverage)) do
      if type(doc[field])=='string' then
        local tf,ws={},terms(doc[field])
        for _,w in ipairs(ws) do tf[w]=(tf[w] or 0)+1 end
        for w in pairs(tf) do df[w]=(df[w] or 0)+1 end
        docs[#docs+1]={doc=doc,tf=tf,len=#ws};total=total+#ws
      end
    end
    local n=#docs;local avg=n>0 and total/n or 0
    local scored={}
    for _,d in ipairs(docs) do
      local score=0
      for _,w in ipairs(qterms) do
        local f=d.tf[w]
        if f then
          local idf=math.log(1+(n-df[w]+0.5)/(df[w]+0.5))
          score=score+idf*f*2.2/(f+1.2*(0.25+0.75*(avg>0 and d.len/avg or 0)))
        end
      end
      if score>0 then d.doc.score=score;scored[#scored+1]=d.doc end
    end
    coverage.text='field_bm25';coverage.field=field;coverage.corpus=n
    return scored
  end
  local function cosine(a,b)
    local dot,na,nb=0,0,0
    for i=1,#a do dot=dot+a[i]*b[i];na=na+a[i]*a[i];nb=nb+b[i]*b[i] end
    if na==0 or nb==0 then return 0 end
    return dot/math.sqrt(na*nb)
  end
  local function vectors(list,count,dims)
    assert(type(list)=='table' and #list==count,'search_mode_unavailable: embedder returned the wrong number of vectors')
    for _,v in ipairs(list) do
      assert(type(v)=='table' and #v>0 and (dims==nil or #v==dims),'search_mode_unavailable: embedder returned a malformed vector')
      dims=#v
      for i=1,#v do assert(type(v[i])=='number' and v[i]==v[i],'search_mode_unavailable: embedder returned a malformed vector') end
    end
    return dims
  end
  -- Cosine similarity with the host's embedder. Vectors are cached per
  -- (source, revision, model): a revision bump or deletion drops them by
  -- trigger, so a stale or deleted text never answers through its embedding.
  local function vector_search(query,_,filters,coverage)
    local embed=options.embed
    assert(type(embed)=='function','unsupported_search_mode: vector search needs a host embedder (open{embed=fn})')
    assert(query~='','vector search requires a query')
    local model=options.embed_model or 'host';scalar(model,'embed_model')
    local docs=candidates(filters,coverage)
    local cached,missing={}, {}
    for _,doc in ipairs(docs) do
      local row=rows(db,'SELECT vec FROM scoped_memory_vectors WHERE scope=? AND source_id=? AND revision=? AND model=?',{scope,doc.source_id,doc.revision,model})[1]
      if row then cached[doc.source_id]=json.decode(row.vec) else missing[#missing+1]=doc end
    end
    local ok,qv=pcall(embed,{query})
    assert(ok,'search_mode_unavailable: embedder failed')
    local dims=vectors(qv,1);qv=qv[1]
    if #missing>0 then
      local texts={};for i,doc in ipairs(missing) do texts[i]=doc.text end
      local fresh;ok,fresh=pcall(embed,texts)
      assert(ok,'search_mode_unavailable: embedder failed')
      vectors(fresh,#texts,dims)
      transaction(db,function()
        for i,doc in ipairs(missing) do
          cached[doc.source_id]=fresh[i]
          -- Only cache against the exact live revision read above; a row
          -- removed meanwhile must not regain derived data.
          checked(db:run('INSERT OR REPLACE INTO scoped_memory_vectors(scope,source_id,revision,model,vec) SELECT ?,?,?,?,? WHERE EXISTS(SELECT 1 FROM scoped_memory WHERE scope=? AND source_id=? AND revision=? AND deleted=0)',
            {scope,doc.source_id,doc.revision,model,json.encode(fresh[i]),scope,doc.source_id,doc.revision}))
        end
      end)
    end
    local scored={}
    for _,doc in ipairs(docs) do
      local v=cached[doc.source_id]
      assert(#v==dims,'search_mode_unavailable: cached vectors disagree with the embedder; set a new embed_model')
      local score=cosine(qv,v)
      if score>0 then doc.score=score;scored[#scored+1]=doc end
    end
    coverage.text='vector_cosine';coverage.vector=true;coverage.embedded=#missing;coverage.model=model
    return scored
  end
  local EDGE_FIELDS={target=true,dependency=true}
  -- Breadth-first over relationship fields: a document's `target` or
  -- `dependency` that names another document's source_id is an edge.
  -- Bounded in hops, fan-out and visited set, and says when a bound cut it.
  local function graph_search(query,opts,filters,coverage)
    local hops=opts.hops or 2
    assert(type(hops)=='number' and hops%1==0 and hops>=1 and hops<=MAX_HOPS,'invalid hops')
    local direction=opts.direction or 'out'
    assert(direction=='out' or direction=='in' or direction=='both','invalid direction')
    local via=opts.via or {'target','dependency'}
    assert(type(via)=='table' and #via>0,'invalid via')
    for _,f in ipairs(via) do assert(EDGE_FIELDS[f],'unsupported edge field') end
    local seeds={}
    if opts.from then
      assert(type(opts.from)=='table' and #opts.from>0 and #opts.from<=FANOUT,'invalid from')
      for _,id in ipairs(opts.from) do
        local row=get(scalar(id,'from'))
        if row and row.deleted==0 then local doc=hydrate(row);if matches(doc,filters) then seeds[#seeds+1]=doc end end
      end
    else
      assert(query~='','graph search requires a query or from')
      for _,doc in ipairs(candidates(filters,coverage)) do
        if doc.text:lower():find(query:lower(),1,true) then seeds[#seeds+1]=doc end
      end
    end
    local seen,out,frontier={}, {}, {}
    for _,doc in ipairs(seeds) do
      if not seen[doc.source_id] then
        seen[doc.source_id]=true;doc.hop=0;doc.path={doc.source_id};out[#out+1]=doc;frontier[#frontier+1]=doc
      end
    end
    coverage.graph_truncated=false
    local function reach(from,doc,field)
      if seen[doc.source_id] then return end
      if #out>=CANDIDATES then coverage.graph_truncated=true;return end
      seen[doc.source_id]=true
      local path={table.unpack(from.path)};path[#path+1]=doc.source_id
      doc.hop=from.hop+1;doc.path=path;doc.via=field
      out[#out+1]=doc
      return doc
    end
    for _=1,hops do
      local nextf={}
      for _,node in ipairs(frontier) do
        for _,field in ipairs(via) do
          if direction~='in' and type(node[field])=='string' then
            local row=get(node[field])
            if row and row.deleted==0 then nextf[#nextf+1]=reach(node,hydrate(row),field) end
          end
          if direction~='out' then
            local back=rows(db,"SELECT * FROM scoped_memory WHERE scope=? AND deleted=0 AND json_extract(body,'$.'||?)=? ORDER BY source_id LIMIT ?",{scope,field,node.source_id,FANOUT+1})
            if #back>FANOUT then coverage.graph_truncated=true end
            for i,row in ipairs(back) do if i<=FANOUT then nextf[#nextf+1]=reach(node,hydrate(row),field) end end
          end
        end
      end
      frontier=nextf
      if #frontier==0 then break end
    end
    coverage.text='literal_substring';coverage.graph='multi_hop';coverage.hops=hops;coverage.seeds=#seeds
    return out
  end
  local FIELD={name='field',fn=field_bm25,ranked=true}
  local VECTOR={name='vector',fn=vector_search,ranked=true}
  local GRAPH={name='graph',fn=graph_search}
  local MODES={field=FIELD,bm25=FIELD,vector=VECTOR,semantic=VECTOR,graph=GRAPH,multi_hop=GRAPH}
  function self:search(query,opts)
    opts=opts or {};authorized(opts.scope)
    query=query or '';assert(type(query)=='string' and #query<=4096,'invalid query')
    local limit=opts.limit or 10;assert(type(limit)=='number' and limit%1==0 and limit>=1 and limit<=100,'invalid limit')
    local filters=opts.filters or {}
    for k,v in pairs(filters) do assert(filter_fields[k],'unsupported filter');scalar(v,k) end
    local coverage={pending=pending(),advanced='unavailable',vector=false,graph='relation_fields_only',stale_rejected=0}
    local out={hits={},provenance={},backend='local',coverage=coverage}
    local function finish()
      for _,doc in ipairs(out.hits) do out.provenance[#out.provenance+1]={source_id=doc.source_id,source_ref=doc.source_ref,source_span=doc.source_span,scope=scope,revision=doc.revision} end
      coverage.complete=false -- no completeness claim for ranked/bounded retrieval
      return out
    end
    local mode=opts.mode or 'text'
    if mode~='text' then
      local run=assert(MODES[mode],'unsupported_search_mode: '..tostring(mode))
      local found=run.fn(query,opts,filters,coverage)
      -- Ranked modes order by score; the graph keeps breadth-first order so a
      -- seed always precedes what it reaches.
      if run.ranked then
        table.sort(found,function(x,y) if x.score~=y.score then return x.score>y.score end return x.source_id<y.source_id end)
      end
      for i=1,math.min(limit,#found) do out.hits[i]=found[i] end
      coverage.mode=run.name;coverage.matched=#found;coverage.reason='local_only_mode'
      -- Re-check authority after the embedder call, which may have taken time.
      authorized(opts.scope)
      return finish()
    end
    if adapter and options.export==true then
      local clause=query=='' and {match_all={}} or {match={text=query}}
      local clauses={};for k,v in pairs(filters) do clauses[#clauses+1]={term={[k]=v}} end
      local body={size=limit,query=next(filters) and {bool={must={clause},filter=clauses}} or clause}
      local response=adapter:call(options.context,'search',body)
      if response.status=='succeeded' then
        authorized(opts.scope)
        out.backend='gestalt';coverage.advanced='available';coverage.text='whole_document_bm25'
        for _,hit in ipairs(response.result.hits.hits) do
          local source=hit._source
          local row=type(source)=='table' and source.scope==scope and type(source.source_id)=='string' and get(source.source_id)
          if row and row.deleted==0 and row.revision==source.revision and hit._id==require('workflow').hash(source.source_id) then
            local doc=hydrate(row)
            if matches(doc,filters) then doc.score=hit._score;out.hits[#out.hits+1]=doc end
          else coverage.stale_rejected=coverage.stale_rejected+1 end
        end
      else coverage.reason=response.status;coverage.error=response.error and response.error.code end
    else coverage.reason='export_not_enabled' end
    if out.backend=='local' then
      authorized(opts.scope)
      -- Bound the fallback, and declare truncation; this is substring lookup,
      -- never a made-up BM25/vector score.
      local candidates=rows(db,'SELECT * FROM scoped_memory WHERE scope=? AND deleted=0 ORDER BY source_id LIMIT 257',{scope})
      coverage.local_truncated=#candidates>256;coverage.text='literal_substring'
      for i,row in ipairs(candidates) do
        if i>256 or #out.hits>=limit then break end
        local doc=hydrate(row)
        if matches(doc,filters) and (query=='' or doc.text:lower():find(query:lower(),1,true)) then out.hits[#out.hits+1]=doc end
      end
    end
    return finish()
  end
  function self:sync(cursor)
    authorized(cursor and cursor.scope,true,'sync')
    local checkpoint={scope=scope,namespace=namespace,pending=pending(),acknowledged=0,status='unavailable'}
    if not adapter or options.export~=true then checkpoint.reason='export_not_enabled';return checkpoint end
    local token=evidence.id('sync')
    checked(db:run('INSERT OR IGNORE INTO scoped_memory_sync(scope,token) VALUES(?,?)',{scope,token}))
    local owner=rows(db,'SELECT token FROM scoped_memory_sync WHERE scope=?',{scope})[1].token
    if owner~=token then checkpoint.status='busy';checkpoint.owner=owner;return checkpoint end
    local ok,err=pcall(function()
      local batch=rows(db,'SELECT * FROM scoped_memory WHERE scope=? AND revision<>acked ORDER BY source_id LIMIT 32',{scope})
      checkpoint.status='succeeded'
      for _,row in ipairs(batch) do
        authorized(nil,true)
        local current=get(row.source_id)
        local deleted=current.deleted~=0
        if not deleted then authorized() end
        local doc=deleted and {source_id=current.source_id} or hydrate(current)
        authorized(nil,true,'sync')
        local response=adapter:call(options.context,deleted and 'delete' or 'put',doc)
        if response.status~='succeeded' then checkpoint.status=response.status;checkpoint.error=response.error;break end
        checked(db:run('UPDATE scoped_memory SET acked=? WHERE scope=? AND source_id=? AND revision=?',{current.revision,scope,current.source_id,current.revision}))
        checkpoint.acknowledged=checkpoint.acknowledged+1
      end
    end)
    if not ok then checkpoint.status='uncertain';checkpoint.error={code='sync_failed'} end
    if checkpoint.status=='uncertain' then
      -- A timed-out remote write may still arrive. Do not admit a newer write
      -- until the host proves the old producer AND remote requests quiescent.
      checkpoint.owner=token
    else checked(db:run('DELETE FROM scoped_memory_sync WHERE scope=? AND token=?',{scope,token})) end
    checkpoint.pending=pending();return checkpoint
  end
  -- Host must stop/exclude the owner AND quiesce every issued remote request.
  -- No timeout or local PID check alone can establish
  -- that fact for a remote write; automatic lease stealing is deliberately absent.
  function self:recover_sync(token)
    authorized(nil,true,'recover');scalar(token,'sync token')
    assert(type(options.confirm_stopped)=='function' and options.confirm_stopped(token)==true,'sync_owner_not_proven_stopped')
    checked(db:run('DELETE FROM scoped_memory_sync WHERE scope=? AND token=?',{scope,token}));return true
  end
  function self:features()
    local f=adapter and adapter:features() or {advanced='unavailable',text='literal_substring'}
    f.modes={text=true,field=true,graph=true,vector=type(options.embed)=='function'}
    return f
  end
  return self
end
local installed
function M.install(port) assert(type(port)=='table' and type(port.search)=='function','host memory port required');installed=port end
function M.search(query,opts) assert(installed,'host memory port not installed');return installed:search(query,opts) end
function M.sync(cursor) assert(installed,'host memory port not installed');return installed:sync(cursor) end

return M
