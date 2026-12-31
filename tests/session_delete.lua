-- session_delete.lua -- a deleted conversation is gone (BPROJ-33).
--
-- Deleting took the row of `sessions` and its search text. Everything else made
-- from the conversation stayed: its graph memory (which other conversations of
-- the project search), its log, mail, calls. Its id was then given to the next
-- conversation, which read those records as its own. Held here:
--   * nothing made from a deleted conversation or its agents is in any table,
--     and nothing of another conversation is touched
--   * every table of the source is known to hold no conversation id, or has a
--     rule for it
--   * an id is given once, also after the highest row went, also in a store
--     from before this
--   * what earlier deletions left is removed when the store is opened
local passed, failed = 0, 0
local function ck(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
  return cond
end
local function eq(a, b, name) return ck(a == b, name .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")") end

local json = require("json")
local store = bog.store
local R = require("evidence_retention")
local root = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/boggart-session-delete-" .. sys.pid()
sys.mkdir_p(root)
bog.userdir = root
local function reopen()
  if bog.db then bog.db:close() end
  bog.db = nil
  store.open()
end
reopen()

local function q(sql, args) return assert(bog.db:query(sql, args or {})) end
local function x(sql, args) return assert(bog.db:run(sql, args or {})) end
local function n(sql, args) return q("SELECT COUNT(*) AS n FROM " .. sql, args)[1].n end

-- every row of every table with `word` in some column -> "table table ..."
local function holding(word)
  local out = {}
  for _, t in ipairs(q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE '%\\_fts\\_%' ESCAPE '\\' ORDER BY name")) do
    for _, r in ipairs(q("SELECT * FROM " .. t.name)) do
      for _, v in pairs(r) do
        if type(v) == "string" and v:find(word, 1, true) then out[#out + 1] = t.name; break end
      end
    end
  end
  return table.concat(out, " ")
end

local graph = require("ctxgraph.sqlite")
local function node(sid, id, word, at)
  graph.put_nodes(tostring(sid), { { id = id, type = "step", title = word, stub = word, body = "about " .. word, seq = 1,
    created = at, links = { { type = "next", dst = "s/2" } } } })
  graph.set_project(tostring(sid), "/p")
end
local function found(sid, word) return #graph.search_project(tostring(sid), "/p", word, {}) end

-- a conversation with an agent that has an agent, and a record of each kind
local function conversation(word)
  local c = { word = word }
  c.id = store.sess_create(word, "m")
  store.sess_save(c.id, word, "m", { { role = "user", content = word } })
  c.kid = store.thread_create{ parent_id = c.id, title = word, status = "done" }
  c.grandkid = store.thread_create{ parent_id = c.kid, title = word, status = "waiting" }
  for i, id in ipairs({ c.id, c.kid, c.grandkid }) do
    local sid = tostring(id)
    node(id, "s/1", word .. i)
    ck(require("sessionlog").append(id, id, "user", word), "the log takes an entry")
    require("evidence").append({ run_id = id, kind = "session.entry", payload = { text = word .. ("x"):rep(20000) } })
    x("INSERT INTO journal(ts,from_id,to_id,kind,payload) VALUES(?,?,?,'msg',?)", { os.time(), id, c.id, word })
    require("tools_swarm").stash_push(id, word)
    require("tools_swarm").stash_push(sid .. ":shown", word)
    require("effects").get("none") -- makes the table
    x("INSERT OR REPLACE INTO tool_effects(key,thread_id,tool_use_id,tool,state,result,created,updated) VALUES(?,?,'t','bash','done',?,?,?)",
      { word .. id, sid, word, os.time(), os.time() })
    ck(require("invocation_log").record{ invocation_id = word .. id, run_id = "r" .. id, name = "bash", call_path = "bash", args = { word },
      status = "succeeded", session = id }, "the call log takes a call")
    ck(require("invocation_log").record{ invocation_id = word .. id .. "b", run_id = id, name = "bash", call_path = "bash", args = { word },
      status = "succeeded" }, "and one that names only the run")
    require("waitpoint").create{ kind = "approval", thread_id = sid, payload = { word = word } }
    x("INSERT INTO waitpoints(token,thread_id,kind,payload,state,created) VALUES(?,?,'approval',?,'waiting',?)",
      { word .. id, sid, word, os.time() })
  end
  store.kv_set("slack.session." .. c.id, "C1:" .. word)
  store.kv_set("slack.thread.T:C1:" .. word, tostring(c.id))
  for _, service in ipairs({ "telegram", "dingtalk" }) do
    store.kv_set(service .. ".session." .. c.id, word)
    store.kv_set(service .. ".thread." .. word, tostring(c.id))
  end
  require("teamhub").shares()
  x("INSERT INTO team_shares(id,session_id,created_by,label,cursor,created,expires_at) VALUES(?,?,'me',?,0,0,0)", { word, c.id, word })
  require("claims").list()
  x("INSERT INTO file_claims(path,holder,mode,owner_pid,owner_host,owner_started,lease_until,created,intent) VALUES(?,?,'write',0,'h','',?,0,?)",
    { "/" .. word, tostring(c.kid), os.time() + 999, word })
  local TS = require("threadstore")
  c.plain = TS.create({ title = word, session_id = c.id, managed = false })
  c.tree = TS.create({ title = "a branch", session_id = c.kid, managed = true })
  TS.turn_record(c.plain.id, 1, { sha = "abc", session_id = c.id })
  TS.turn_record(c.tree.id, 1, { sha = "abc", session_id = c.kid })
  x("INSERT INTO runjob_keys(key,state,fingerprint,thread_id,owner_pid,owner_host,result,created,updated) VALUES(?,'done','f',?,0,'h',?,0,0)",
    { word, c.plain.id, word })
  require("handoff").list()
  x("INSERT INTO handoffs(id,from_principal,to_principal,title,body,session_id,state,created,expires_at) VALUES(?,'a','b','a handoff','b',?,'open',0,0)", { "h" .. c.id, c.id })
  return c
end

-- ---- nothing stays, and nothing else goes -----------------------------------
local a, b = conversation("aardvark"), conversation("badger")
local full = holding("badger")
eq(holding("aardvark"), full, "both conversations are in the same tables")
for _, t in ipairs({ "ctx_nodes", "ctx_fts", "ctx_meta", "evidence_artifacts", "evidence_events", "file_claims", "invocation_log",
  "journal", "kv", "records", "runjob_keys", "sessions", "sessions_fts", "swarm_stash", "team_shares", "threads", "tool_effects",
  "waitpoints" }) do
  ck((" " .. full .. " "):find(" " .. t .. " ", 1, true) or t == "ctx_meta", "the fixture fills " .. t)
end
ck(found(b.id, "aardvark1") == 1, "another conversation finds what this one learnt")

local gone, why = store.sess_delete(a.id)
ck(gone, "the conversation is deleted: " .. tostring(why))
eq(holding("aardvark"), "", "no table holds a word of it")
eq(gone and gone.ids and #gone.ids, 3, "its agents went with it")
eq(found(b.id, "aardvark1"), 0, "no other conversation finds it")
eq(holding("badger"), full, "the other conversation has every record it had")
for _, id in ipairs({ a.id, a.kid, a.grandkid }) do
  eq(n("ctx_nodes WHERE session=?", { tostring(id) }) + n("ctx_edges WHERE session=?", { tostring(id) })
    + n("ctx_meta WHERE session=?", { tostring(id) }), 0, "no graph for " .. id)
end
local TS = require("threadstore")
ck(TS.get(a.plain.id) == nil and #TS.turns(a.plain.id) == 0, "a thread that was only the conversation went")
local kept = TS.get(a.tree.id)
ck(kept and kept.session_id == nil and #TS.turns(a.tree.id) == 1, "one with a worktree stays, with its checkpoints and no conversation")
local h = q("SELECT title,session_id FROM handoffs WHERE id=?", { "h" .. a.id })[1]
ck(h and h.session_id == nil, "a handoff stays and points nowhere")
eq(n("handoffs WHERE session_id=?", { b.id }), 1, "the other one keeps its pointer")

-- a turn that was still running cannot bring any of it back
ck(not pcall(node, a.id, "s/9", "late"), "graph memory refuses a late record")
ck(not require("sessionlog").append(a.id, a.id, "user", "late"), "so does the log")
require("invocation_log").record{ invocation_id = "late", run_id = "r", name = "bash", call_path = "bash", status = "succeeded", session = a.id }
store.sess_save(a.id, "late", "m", { { role = "user", content = "late" } })
eq(holding("late"), "", "and nothing of it is stored")

-- ---- an agent at work ----------------------------------------------------------
local busy = store.sess_create("busy", "m")
local worker = store.thread_create{ parent_id = busy, title = "at work" }
local no, reason = store.sess_delete(busy)
ck(no == nil and tostring(reason):find("agent " .. worker, 1, true), "one whose agent is at work is not deleted: " .. tostring(reason))
ck(store.sess_exists(busy) and store.sess_exists(worker), "and nothing of it is touched")
store.thread_set_status(worker, "done")
ck(store.sess_delete(busy) and not store.sess_exists(worker), "once it is done, both go")
ck(store.sess_delete(987654) and store.sess_delete("x") == nil, "an id that is not there is no error, and a word is no id")

-- all or nothing
local real = bog.db
bog.db = setmetatable({}, { __index = function(_, k)
  return function(_, sql, ...)
    if k == "run" and sql:find("DELETE FROM sessions WHERE", 1, true) then return nil, "disk full" end
    return real[k](real, sql, ...)
  end
end })
local okf = pcall(store.sess_delete, b.id)
bog.db = real
ck(not okf, "a deletion that fails says so")
eq(holding("badger"), full, "and leaves everything in place")

-- ---- an id is given once -------------------------------------------------------
local top = store.sess_create("top", "m")
store.sess_delete(top)
local after = store.sess_create("after", "m")
ck(after > top, "the highest id is not given again (" .. after .. " after " .. top .. ")")
bog.db:run("DELETE FROM sessions WHERE id=?", { after })
reopen()
local child = store.thread_create{ title = "agent", status = "done" }
ck(child > after, "whatever deleted the row, and after a restart")
local blank = store.sess_create("", "m")
local parent = store.sess_create("", "m")
local orphan = store.thread_create{ parent_id = parent, title = "worked", status = "done" }
eq(store.prune_empty_sessions(), 1, "an empty session is swept out")
ck(store.sess_exists(parent) and store.sess_exists(orphan), "but not one that started an agent")
ck(store.sess_create("next", "m") > orphan and not store.sess_exists(blank), "and its id is not given again")

-- ---- a store from before ---------------------------------------------------------
-- As an older version left it: no rule for ids, no mark that it was looked at.
local old = conversation("civet")
local reused = conversation("dingo")
for _, t in ipairs(q("SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'retention%'")) do
  assert(bog.db:exec("DROP TRIGGER " .. t.name))
end
-- what it did for each of them: the row and its search text, no more
for _, c in ipairs({ old, reused }) do
  for _, id in ipairs({ c.id, c.kid, c.grandkid }) do
    x("DELETE FROM sessions_fts WHERE rowid=?", { id }); x("DELETE FROM sessions WHERE id=?", { id })
  end
end
x("DELETE FROM retention_session_ids")
x("DELETE FROM meta WHERE key='deleted_sessions_forgotten'")
-- and then `dingo`'s id went to a new conversation, a little later
x("INSERT INTO sessions(id,title,model,created,updated,messages) VALUES(?,'elk','m',?,?,'[]')", { reused.id, os.time() + 60, os.time() + 60 })
node(reused.id, "s/7", "elk", os.time() + 61)
x("INSERT INTO journal(ts,from_id,to_id,kind,payload) VALUES(?,?,?,'msg','elk')", { os.time() + 61, reused.id, reused.id })
ck(found(b.id, "civet1") == 1 and found(b.id, "dingo1") == 1, "before: both are still found")
local agent_left = reused.grandkid + 1
x("INSERT INTO sessions(id,title,model,created,updated,messages,parent_id) VALUES(?,'an agent','m',0,0,'[]',?)",
  { agent_left, old.id })

reopen()
eq(holding("civet"), "", "after opening, nothing of a conversation deleted earlier is left")
eq(found(b.id, "civet1") + found(b.id, "dingo1"), 0, "and none is found")
for _, t in ipairs({ "ctx_nodes", "ctx_fts", "journal", "swarm_stash", "tool_effects", "waitpoints" }) do
  ck(not (" " .. holding("dingo") .. " "):find(" " .. t .. " ", 1, true), "the new owner of a reused id has none of the old one's " .. t)
end
ck(found(b.id, "elk") == 1 and n("journal WHERE payload='elk'") == 1, "and keeps its own")
eq(holding("badger"), full, "a conversation that was not deleted loses nothing")
ck(store.sess_exists(agent_left), "an agent that is still listed is left for the person to delete")
ck(store.sess_create("new", "m") > math.max(old.grandkid, reused.grandkid), "and no old id is given again")
eq(R.forget_orphans and R.forget_orphans(bog.db), nil, "it is done once")

-- the first form of the fences is replaced by the one that costs a lookup
assert(bog.db:exec("DROP TRIGGER retention_records_INSERT"))
assert(bog.db:exec("CREATE TRIGGER retention_records_INSERT BEFORE INSERT ON records WHEN CAST(NEW.run_id AS TEXT) IN "
  .. "(SELECT run_id FROM retention_runs UNION SELECT CAST(id AS TEXT) FROM retention_session_ids) BEGIN SELECT RAISE(ABORT,'retention_scope_deleted'); END;"))
reopen()
ck(q("SELECT sql FROM sqlite_master WHERE name='retention_records_INSERT'")[1].sql:find("EXISTS", 1, true), "an old fence is made again")

-- ---- an extension's own table ---------------------------------------------------
do
  assert(bog.db:exec("CREATE TABLE IF NOT EXISTS ext_notes (scope TEXT, body TEXT)"))
  local told = {}
  R.session_table({ "ext_notes", where = "substr(scope,1,instr(scope,'@')-1) IN (@text)",
    before = function(db, int, text)
      told[#told + 1] = { int, text, #db:query("SELECT 1 FROM ext_notes WHERE substr(scope,1,instr(scope,'@')-1) IN (" .. text .. ")") }
    end })
  local x, y = store.sess_create("ext one", "m"), store.sess_create("ext two", "m")
  for _, sid in ipairs({ x, x, y }) do assert(bog.db:run("INSERT INTO ext_notes VALUES(?,?)", { sid .. "@1", "b" })) end
  local gone = assert(store.sess_delete(x))
  eq(gone.counts.ext_notes, 2, "an extension's rows go with the conversation")
  eq(n("ext_notes"), 1, "and only that conversation's")
  ck(told[1] and told[1][1] == tostring(x) and told[1][2] == "'" .. x .. "'" and told[1][3] == 2,
    "it is told first, while the rows are there")
  R.session_table({ "ext_notes", where = "0", before = function() error("not now") end })
  local okd = pcall(store.sess_delete, y)
  ck(not okd and store.sess_exists(y) and n("ext_notes") == 1, "what it refuses is not half deleted")
  ck(not pcall(R.session_table, { "sessions", where = "1" }), "a core table's rule is not an extension's to change")
  ck(not pcall(R.session_table, { "x; DROP", where = "1" }) and not pcall(R.session_table, { "ext_other" }), "a rule names a table and what happens to it")
  assert(bog.db:exec("DROP TABLE ext_notes"))
  for i, e in ipairs(R.SESSION_TABLES) do if e[1] == "ext_notes" then table.remove(R.SESSION_TABLES, i) break end end
end

-- ---- every table is decided on --------------------------------------------------
-- Tables with no conversation id in them (nor in a story's: st_*, sty_*). A new table belongs here, or in
-- SESSION_TABLES (lua/evidence_retention.lua) with what becomes of its rows.
local NONE = {}
for name in ([[
  aibywire_operations api_generations api_mcp api_providers bb_work_deps bb_work_gone calls code_files code_index
  durable_cache durable_runs durable_steps embeddings evidence_capture_state evidence_store_identity files import_aliases
  import_checkpoints import_events import_quarantine import_refs import_sources import_tombstones journal_ids learning_audit
  learning_controls learning_heads learning_health learning_health_pending learning_health_seen learning_observed
  learning_pins learning_proposals learning_versions memory memory_fts memory_rebuilt messages meta mining_candidates
  mining_jobs mining_pairs mining_slot models obs principals projects providers quota_bounds quota_buckets
  quota_identity quota_items quota_meta quota_reservations quota_rules retention_cache retention_deleted_artifacts
  retention_outbox retention_scopes roles scoped_memory scoped_memory_deleted_sources scoped_memory_identity
  scoped_memory_refs scoped_memory_sync scoped_memory_vectors skills skills_fts sponsorships surface_bindings
  team_log team_members testrun_baselines testrun_flakes testrun_green testrun_quarantine testrun_reviews
  testrun_starts trk_commits trk_criteria trk_deps trk_issues trk_projects trk_sync_base trk_tag_rules trk_tags
  trk_tasks workflow_occurrences workflow_triggers t
]]):gmatch("%S+") do NONE[name] = true end
local decided = {}
for _, t in ipairs(R.SESSION_TABLES or {}) do decided[t[1]] = true end
-- an extension says it of its own tables, where its source makes them
local declared = {}
local files = {}
local function walk(dir)
  for _, e in ipairs(sys.listdir(dir) or {}) do
    local name = type(e) == "table" and e.name or e
    local path = dir .. "/" .. name
    if name ~= "vendor" and name:sub(1, 1) ~= "." then
      if sys.stat(path) == "dir" then walk(path)
      elseif name:match("%.lua$") or name:match("%.[ch]$") then files[#files + 1] = path end
    end
  end
end
walk("lua"); walk("src"); walk("studio")
ck(#files > 100, "the source is there to read (" .. #files .. " files)")
local seen, undecided = {}, {}
for _, path in ipairs(files) do
  local f = assert(io.open(path, "rb")); local s = f:read("a"); f:close()
  for name in s:gmatch("session_table%s*%(?%s*{%s*['\"]([%a_][%w_]*)['\"]") do declared[name] = true end
end
for _, path in ipairs(files) do
  local f = assert(io.open(path, "rb")); local s = f:read("a"); f:close()
  for name in s:gsub("IF NOT EXISTS ", ""):gmatch("CREATE%s+[VIRTUAL ]*TABLE%s+([%a_][%w_]*)%s*[%(U\"]") do
    if not seen[name] then
      seen[name] = true
      if not (decided[name] or declared[name] or NONE[name] or name:match("^st_") or name:match("^sty_")) then undecided[#undecided + 1] = name .. " (" .. path .. ")" end
    end
  end
end
eq(table.concat(undecided, ", "), "", "every table holds no conversation id or has a rule for it")
for name in pairs(decided) do ck(seen[name], "the source still makes " .. name) end
for name in pairs(declared) do ck(seen[name] or name:match("^ext_"), "the source still makes " .. name) end
for name in pairs(decided) do ck(not NONE[name], name .. " is in one list only") end

sys.rmtree(root)
io.write(string.format("session_delete: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
