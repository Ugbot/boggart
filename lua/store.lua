-- store.lua -- the local SQLite store: durable memory (FTS5), conversation
-- sessions/transcripts (resumable), a general key/value table, and harness
-- metadata. One database at ~/.boggart/boggart.db, opened once and reused
-- across reloads (bog.db persists; only the code around it is hot-swapped).
local json = require("json")
local lifecycle = require("lifecycle")
local M = {}

-- Bumped whenever an *old* boggart could no longer read a database this one
-- writes. The additive ensure_column() migrations below do not need a bump:
-- they only add columns, and an older binary ignores columns it does not
-- select. A bump is for the other direction -- a newer store meeting an older
-- binary, which is refused in M.open() rather than half-migrated.
M.SCHEMA_VERSION = 2

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);

CREATE TABLE IF NOT EXISTS kv (
  key TEXT PRIMARY KEY, value TEXT, updated INTEGER
);

-- Mail an agent's await took off its mailbox that was not what it was
-- waiting for, kept for its next `inbox` (lua/tools_swarm.lua). The journal
-- row is already marked processed by then, so this is the only copy.
CREATE TABLE IF NOT EXISTS swarm_stash (
  id INTEGER PRIMARY KEY, mailbox TEXT NOT NULL, payload TEXT NOT NULL, at INTEGER
);
CREATE INDEX IF NOT EXISTS swarm_stash_mailbox ON swarm_stash(mailbox, id);

-- Titles are unique WITHIN a project, not globally: two stories both have a
-- "protagonist", and a title that could only exist once in the whole store
-- would make them overwrite each other -- exactly the collision projects exist
-- to prevent. The uniqueness therefore lives in an index over
-- (title, COALESCE(project,'')) rather than on the column, because a plain
-- UNIQUE index would treat every NULL project as distinct and let global
-- accumulate duplicates.
CREATE TABLE IF NOT EXISTS memory (
  id INTEGER PRIMARY KEY,
  title TEXT NOT NULL,
  body TEXT NOT NULL,
  created INTEGER, updated INTEGER
);

CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts
  USING fts5(title, body, content='memory', content_rowid='id');

CREATE TRIGGER IF NOT EXISTS memory_ai AFTER INSERT ON memory BEGIN
  INSERT INTO memory_fts(rowid, title, body) VALUES (new.id, new.title, new.body);
END;
CREATE TRIGGER IF NOT EXISTS memory_ad AFTER DELETE ON memory BEGIN
  INSERT INTO memory_fts(memory_fts, rowid, title, body) VALUES ('delete', old.id, old.title, old.body);
END;
CREATE TRIGGER IF NOT EXISTS memory_au AFTER UPDATE ON memory BEGIN
  INSERT INTO memory_fts(memory_fts, rowid, title, body) VALUES ('delete', old.id, old.title, old.body);
  INSERT INTO memory_fts(rowid, title, body) VALUES (new.id, new.title, new.body);
END;

-- A session doubles as an agent/thread: parent_id/status/subscriptions/spec are
-- used in swarm mode; they stay NULL for plain single-agent sessions.
CREATE TABLE IF NOT EXISTS sessions (
  id INTEGER PRIMARY KEY,
  title TEXT, model TEXT,
  created INTEGER, updated INTEGER,
  messages TEXT,             -- JSON array of message objects
  parent_id INTEGER,         -- spawning agent (NULL for root/plain sessions)
  status TEXT,               -- running | idle | done | error (swarm)
  subscriptions TEXT,        -- JSON array of topic strings
  spec TEXT                  -- JSON agent spec {agent=name, skills=[...]}
);

-- The thread record (lua/threadstore.lua): one row per piece of work, tying
-- it to its session, its checkout and the process that owns it. Not the swarm
-- "threads" above, which are session rows. id is 't_' + 16 base32 digits whose
-- string order is creation order. lease_until is wall-clock milliseconds;
-- created/updated are seconds like every other table. meta is a JSON object
-- for overlays. Additive: an older boggart never reads this table.
CREATE TABLE IF NOT EXISTS threads (
  id TEXT PRIMARY KEY,
  title TEXT,
  session_id INTEGER,           -- sessions.id holding the conversation
  repo TEXT, cwd TEXT, branch TEXT, base TEXT, base_sha TEXT,
  model TEXT, provider TEXT,
  state TEXT NOT NULL DEFAULT 'draft', -- draft|running|idle|waiting|done|archived|removed
  managed INTEGER NOT NULL DEFAULT 0,  -- 1 = boggart made the worktree/branch
  parent_thread TEXT,
  owner_pid INTEGER, owner_host TEXT, lease_until INTEGER,
  owner_mid TEXT, owner_space TEXT,    -- the holder's machine (threadstore.same_machine)
  created INTEGER, updated INTEGER,
  meta TEXT
);
CREATE INDEX IF NOT EXISTS threads_session ON threads(session_id);
CREATE INDEX IF NOT EXISTS threads_cwd ON threads(cwd);
CREATE INDEX IF NOT EXISTS threads_state ON threads(state);

-- One row per finished turn of a thread (BMUX-140): the checkpoint commit
-- (sha, at refs/boggart/<thread>/turn-<n>), the branch HEAD it was taken on
-- (head), and the transcript anchor (msg_count: how many messages the
-- thread's session held when the turn ended). Turn 0 is the thread's start.
-- Revert (BMUX-145) restores files from sha, resets the branch to head and
-- cuts the conversation back to msg_count, then drops the later rows.
-- Additive, like threads.
CREATE TABLE IF NOT EXISTS thread_turns (
  thread_id TEXT NOT NULL,
  n INTEGER NOT NULL,
  sha TEXT NOT NULL,
  ref TEXT,
  head TEXT,
  msg_count INTEGER NOT NULL DEFAULT 0,
  session_id INTEGER,
  created INTEGER,
  PRIMARY KEY (thread_id, n)
);

-- runjob's idempotency keys (lua/runjob.lua run): one row per key (the
-- caller's idempotency_key, else its task_id). state is running while the
-- first run holds the key (owner_pid/owner_host name it) and done once its
-- result (JSON) is recorded; a repeat of the key is joined or replayed, and
-- runs again only when the first run failed. fingerprint ties the key to the request it was first used for.
-- Rows live for runjob.DEDUP_TTL_S and at most runjob.DEDUP_MAX are kept.
-- Additive, like threads.
CREATE TABLE IF NOT EXISTS runjob_keys (
  key TEXT PRIMARY KEY,
  state TEXT NOT NULL,              -- running|done
  fingerprint TEXT,
  thread_id TEXT,
  owner_pid INTEGER, owner_host TEXT,
  result TEXT,
  created INTEGER, updated INTEGER
);
CREATE INDEX IF NOT EXISTS runjob_keys_updated ON runjob_keys(updated);

-- The swarm message journal. Rows are written by the C bus (src/lswarm.c);
-- Lua reads them for /journal views and resume.
-- Provenance and usage for model-defined tools (paper §17, §24).
--
-- Deliberately not in the tool file: description/schema/body are stable and
-- belong on disk where they can be read and edited, whereas call counts change
-- on every invocation and rewriting the file each time would be absurd.
--
-- The counts are the point. The paper observes that a tool
-- costing 2,000 tokens to build that saves 50 once is noise, while one that
-- removes four round trips on each of twenty later calls is infrastructure --
-- and you cannot tell those apart without measuring. git_rev is recorded so a
-- project tool can later be flagged as possibly stale when the repo has moved
-- on (§18).
CREATE TABLE IF NOT EXISTS tools (
  name TEXT NOT NULL,
  scope TEXT NOT NULL,           -- session | project | global
  project TEXT NOT NULL DEFAULT '',
  created INTEGER,
  created_session INTEGER,
  version TEXT,
  git_rev TEXT,
  calls INTEGER NOT NULL DEFAULT 0,
  failures INTEGER NOT NULL DEFAULT 0,
  last_used INTEGER,
  total_ms INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (name, scope, project)
);

CREATE TABLE IF NOT EXISTS journal (
  id INTEGER PRIMARY KEY,
  ts INTEGER,
  from_id INTEGER, to_id INTEGER,
  topic TEXT, kind TEXT, payload TEXT,
  processed_at INTEGER
);
CREATE INDEX IF NOT EXISTS journal_undelivered ON journal(processed_at, to_id);
CREATE INDEX IF NOT EXISTS journal_ts ON journal(ts);
-- The first journal id nobody has. Each process takes a range of them before
-- its first message (src/jwriter.c), so ids say who wrote, not when: order by ts.
CREATE TABLE IF NOT EXISTS journal_ids (one INTEGER PRIMARY KEY CHECK (one=1), next INTEGER NOT NULL);

-- The record envelope: an append-only log of what agents DID and what was
-- DECIDED -- one row per event (a telemetry span, a permission decision, an
-- agent exit). It is the substrate the reliability layer MEASURES over now and
-- the event source Phase 2's reducer will replay for resume/fork/branch. Kept
-- distinct from `journal` (which is bus DELIVERY, with redelivery semantics) on
-- purpose: records are history and are never redelivered.
CREATE TABLE IF NOT EXISTS records (
  id INTEGER PRIMARY KEY,       -- monotonic append order
  ts INTEGER,
  run_id INTEGER,               -- the root run this belongs to
  agent_id INTEGER,             -- the agent that produced it
  parent_id INTEGER,            -- agent lineage
  kind TEXT NOT NULL,           -- span:turn | span:tool | span:request | decision | agent:exit
  payload TEXT                  -- JSON detail
);
CREATE INDEX IF NOT EXISTS records_run ON records(run_id, id);
CREATE INDEX IF NOT EXISTS records_kind_ts ON records(kind, ts);  -- a kind over a time window (usage.lua)

-- The model catalog: where each model lives, what it can do, and which model
-- answers to which role.
--
-- Rows rather than a JSON blob, for three reasons that all bite in practice:
-- "which models do vision above 500k context" is a query; the agent can already
-- read and edit these through the `sql`/`kv` tools it has; and telemetry can
-- join against them to report what a model actually cost. JSON is how a catalog
-- is imported, exported and refreshed (lua/catalog.lua) -- it is the exchange
-- format, not the store.
--
-- `providers.key_slot` is load-bearing beyond configuration: it is the registry
-- of which credential may be used with which host, and src/lauth.c refuses a
-- (url, slot) pair that is not recorded here. Editing this table therefore
-- changes what a key is allowed to reach, which is exactly where that decision
-- should live -- once, in the store, rather than in whichever caller assembled
-- a request.
CREATE TABLE IF NOT EXISTS providers (
  name TEXT PRIMARY KEY,        -- "xai", "zai", "openrouter"
  label TEXT,                   -- "xAI (Grok)"
  url TEXT,                     -- base endpoint
  wire TEXT,                    -- anthropic | openai | responses
  auth TEXT,                    -- bearer | x-api-key  (independent of wire)
  key_slot TEXT,                -- credential slot name; NULL = derive from url
  env TEXT,                     -- environment variable holding a key
  headers TEXT,                 -- JSON object of extra request headers
  catalog_url TEXT,             -- where `models refresh` reads a live list
  cache_control INTEGER,        -- 1/0: honours Anthropic cache_control; NULL = only claude-*
  source TEXT,                  -- seed | import | refresh | user
  updated INTEGER
);

CREATE TABLE IF NOT EXISTS models (
  id TEXT PRIMARY KEY,          -- "grok-4.6", "anthropic/claude-opus-5"
  provider TEXT,                -- -> providers.name
  label TEXT,
  context INTEGER,              -- context window in tokens
  max_output INTEGER,
  tools INTEGER,                -- 0/1 capability flags, read by api.lua
  vision INTEGER,
  effort INTEGER,               -- accepts reasoning_effort
  reasoning_echo INTEGER,       -- 0 = withhold prior reasoning on the OpenAI wire
  input_price REAL,             -- per 1M tokens, for the cost estimate
  output_price REAL,
  source TEXT,
  updated INTEGER
);
CREATE INDEX IF NOT EXISTS models_provider ON models(provider);

CREATE TABLE IF NOT EXISTS roles (
  name TEXT PRIMARY KEY,        -- "default", "utility", "critic"
  spec TEXT,                    -- JSON: a model id, or an ordered list of them
  updated INTEGER
);

-- Projects: the unit of context (docs/projects.md).
--
-- A project is NAMED, not a directory, and owns zero or more roots -- git is
-- used where a root is a repo and everything else still works where it is not,
-- so a story project is as real as a codebase.
--
-- `global` is itself a project rather than a separate tier: the loose chat you
-- have when you are not working on anything in particular. Every project reads
-- it, ranked below its own results; no project reads another. That one rule is
-- the whole isolation model.
CREATE TABLE IF NOT EXISTS projects (
  name TEXT PRIMARY KEY,        -- "global", "nightjar", "boggart"
  label TEXT,
  roots TEXT,                   -- JSON array of directories
  created INTEGER, updated INTEGER
);

-- Which projects a skill serves.
--
-- Deliberately NOT a join table: the skill carries its list, and nothing
-- carries a list of skills. One direction of reference, one place to edit, no
-- pair of foreign keys to drift apart. A skill with no row here is global --
-- available everywhere -- which is what every skill that exists today is.
--
-- The BODY of a skill stays a file (lua/skills/*.lua, builtin or overlay);
-- this table holds only the keying, so nothing about how skills are written or
-- loaded changes.
CREATE TABLE IF NOT EXISTS skills (
  name TEXT PRIMARY KEY,
  projects TEXT,                -- JSON list; NULL/empty = every project
  updated INTEGER
);

-- Principals: who did something (lua/principals.lua). A principal is a person
-- or an agent; the id carries the kind ("human:ana", "agent:reviewer") so a
-- bare id in a column or a trailer already says which it is.
CREATE TABLE IF NOT EXISTS principals (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,           -- human | agent
  name TEXT,
  email TEXT,                   -- what a commit authored by it carries
  created INTEGER, updated INTEGER
);

-- How a surface's own identity maps to a principal: the OS user on this
-- machine, a serve token, a Fleet agent id, an account on a chat or forge.
-- One external identity names one principal; a principal may have many.
CREATE TABLE IF NOT EXISTS surface_bindings (
  surface TEXT NOT NULL,        -- local | token | agent | github | ...
  external_id TEXT NOT NULL,
  principal_id TEXT NOT NULL,
  created INTEGER,
  PRIMARY KEY (surface, external_id)
);
CREATE INDEX IF NOT EXISTS surface_bindings_principal ON surface_bindings(principal_id);

-- The human answerable for an agent. Exactly one per agent: accountability
-- that is shared between several people ends up held by none of them.
CREATE TABLE IF NOT EXISTS sponsorships (
  agent_id TEXT PRIMARY KEY,
  sponsor_id TEXT NOT NULL,
  created INTEGER
);

-- Who is in which team (lua/access.lua). A row per membership rather than a
-- bitset column so joining and leaving are single-row writes; the bitset a
-- check uses is built from these rows over the append-only team index.
CREATE TABLE IF NOT EXISTS team_members (
  team TEXT NOT NULL,
  principal_id TEXT NOT NULL,
  created INTEGER,
  PRIMARY KEY (team, principal_id)
);
CREATE INDEX IF NOT EXISTS team_members_principal ON team_members(principal_id);
]]

-- Add a column to an existing table if a prior DB predates it (CREATE TABLE
-- IF NOT EXISTS won't alter an existing table).
local function ensure_column(db, tbl, col, decl)
  for _, r in ipairs(db:query("PRAGMA table_info(" .. tbl .. ")")) do
    if r.name == col then return end
  end
  db:exec(string.format("ALTER TABLE %s ADD COLUMN %s %s", tbl, col, decl))
end

-- One-time import of any pre-SQLite flat memory files (~/.boggart/memory/*.md).
local function import_legacy(db)
  local row = db:query("SELECT value FROM meta WHERE key='legacy_imported'")
  if row[1] then return end
  local dir = bog.userdir .. "/memory"
  if sys.stat(dir) == "dir" then
    for _, name in ipairs(sys.listdir(dir) or {}) do
      if name:match("%.md$") then
        local data = bog.util.read_file(dir .. "/" .. name) or ""
        local title = data:match("^#%s*(.-)\n") or name:gsub("%.md$", "")
        local body = data:gsub("^#.-\n", "", 1)
        M.mem_put(title, body)
      end
    end
  end
  db:run("INSERT OR REPLACE INTO meta(key,value) VALUES('legacy_imported','1')")
end

-- ---- session search index (FTS5) -------------------------------------------
-- Modelled on skills_fts below, with one deliberate difference: skills_fts is a
-- throwaway cache the router rebuilds wholesale from the live Lua module set,
-- whereas sessions are durable data with no such source to rebuild from. So
-- this index is maintained incrementally -- every write path re-indexes just
-- the row it touched (fts_index_session), and open() seeds it once from any
-- sessions that predate the feature (backfill_sessions_fts). A regular (not
-- external-content) fts5 table is used so a row can be replaced with an
-- ordinary DELETE ... WHERE rowid=?; the rowid IS the session id, which is what
-- lets sess_search join straight back to sessions and return sess_list's shape.
--
-- Tradeoff, the other option being "rebuild the whole index on each search":
-- the sidebar calls sess_search on every keystroke, and a full rebuild there
-- would re-read every transcript blob per letter typed. Two tiny writes per
-- save keeps search itself O(matches); the price is that the four save paths
-- (sess_create/save, thread_create/save) must remember to call
-- fts_index_session, and sess_delete to drop the row.
local SESSIONS_FTS = "CREATE VIRTUAL TABLE IF NOT EXISTS sessions_fts "
  .. "USING fts5(title, body)"

-- Flatten a transcript into searchable text. Message shapes vary (bare
-- strings, {role, content=string}, content arrays of typed parts), so rather
-- than assume one, walk the decoded structure and keep every string VALUE it
-- holds -- keys are skipped, so "role"/"content" themselves never match. The
-- byte budget stops a pathological pasted-log transcript from bloating the row.
local function collect_text(v, out, budget)
  if budget[1] <= 0 then return end
  local t = type(v)
  if t == "string" then
    out[#out + 1] = v
    budget[1] = budget[1] - #v
  elseif t == "table" then
    -- an image block's base64 is not text: indexing it would spend the
    -- budget on noise and push the messages after it out (BBENCH-29)
    if v.type == "image" then return end
    -- In a stable order (the array part, then the other keys sorted), so the
    -- indexed text is the same whether built from a fresh table or one decoded
    -- from the row -- pairs() order differs between the two.
    local n = #v
    for i = 1, n do collect_text(v[i], out, budget) end
    local keys = {}
    for k in pairs(v) do
      if not (math.type(k) == "integer" and k >= 1 and k <= n) then keys[#keys + 1] = k end
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, k in ipairs(keys) do collect_text(v[k], out, budget) end
  end
end

-- messages may arrive as the JSON string stored in the column or as an
-- already-decoded table (the thread writers hand us the latter).
local function sess_body(messages)
  local msgs = messages
  if type(msgs) == "string" then
    local ok, decoded = pcall(json.decode, msgs)
    msgs = ok and decoded or nil
  end
  if type(msgs) ~= "table" then return "" end
  local out = {}
  collect_text(msgs, out, { 256 * 1024 })
  return table.concat(out, " ")
end

-- Re-index one session by id, reading its current title/messages back from the
-- row so the result is right no matter which columns the caller changed. A
-- regular fts5 table takes a plain DELETE, so "replace" is delete-then-insert.
--
-- `known` (optional) is what the caller already holds: { title = ..., messages =
-- <table> }. A save used to encode the whole transcript, write it, then read it
-- straight back and DECODE it again just to build this row -- every turn, so a
-- long session paid a full decode per turn on top of the encode (BOG-13).
-- With the table in hand there is nothing to read back; only a missing title
-- is fetched (one small column).
local function fts_index_session(id, known)
  if not id then return end
  local title, body
  if known and type(known.messages) == "table" then
    title = known.title
    if title == nil then
      local t = bog.db:query("SELECT title FROM sessions WHERE id=?", { id })[1]
      if not t then return end
      title = t.title
    end
    body = sess_body(known.messages)
  else
    local r = bog.db:query("SELECT id,title,messages FROM sessions WHERE id=?", { id })
    local s = r[1]
    if not s then return end
    title, body = s.title, sess_body(s.messages)
  end
  bog.db:run("DELETE FROM sessions_fts WHERE rowid=?", { id })
  bog.db:run("INSERT INTO sessions_fts(rowid,title,body) SELECT ?,?,? WHERE EXISTS (SELECT 1 FROM sessions WHERE id=?) AND NOT EXISTS (SELECT 1 FROM retention_session_ids WHERE id=?)",
    { id, title or "", body, id, id })
end
M._fts_index_session = fts_index_session

-- One-time seed for sessions written before this index existed, guarded by a
-- meta flag so later opens skip the whole-table scan. Runs for the CLI too --
-- that is what makes search work everywhere, not just the studio. Cost is a
-- single pass over existing transcripts on the first open after upgrade.
local function backfill_sessions_fts(conn)
  if conn:query("SELECT value FROM meta WHERE key='sessions_fts_backfilled'")[1] then return end
  conn:exec(SESSIONS_FTS)
  conn:run("DELETE FROM sessions_fts")
  for _, s in ipairs(conn:query("SELECT id,title,messages FROM sessions")) do
    conn:run("INSERT INTO sessions_fts(rowid,title,body) SELECT ?,?,? WHERE EXISTS (SELECT 1 FROM sessions WHERE id=?) AND NOT EXISTS (SELECT 1 FROM retention_session_ids WHERE id=?)",
      { s.id, s.title or "", sess_body(s.messages),s.id,s.id })
  end
  conn:run("INSERT OR REPLACE INTO meta(key,value) VALUES('sessions_fts_backfilled','1')")
end

-- The schema version recorded in a database, or nil if it has none (a store
-- from before this key, or one created seconds ago). Takes a connection rather
-- than using bog.db so `doctor` can ask the same question of a store it has
-- opened separately, without adopting it.
function M.schema_version(conn)
  local ok, rows = pcall(conn.query, conn, "SELECT value FROM meta WHERE key='schema_version'")
  if not ok or not rows or not rows[1] then return nil end
  return tonumber(rows[1].value)
end

-- Is this file a working SQLite database? PRAGMA integrity_check rather than
-- "did open() succeed": sqlite3_open() is lazy and happily returns a handle for
-- a file of shell script, which then fails on the first statement -- which is
-- exactly the traceback this replaces.
local function integrity(conn)
  -- Three ways this says no: the call raises, it returns nil plus the SQLite
  -- error (a file that is not a database fails at prepare), or it returns a
  -- verdict that is not "ok". The middle one is the common case and carries
  -- the only message worth showing.
  local ok, rows, qerr = pcall(conn.query, conn, "PRAGMA integrity_check")
  if not ok then return false, tostring(rows) end
  if not rows then return false, tostring(qerr or "integrity_check returned nothing") end
  local verdict = rows[1] and (rows[1].integrity_check or rows[1][1])
  if verdict == "ok" then return true end
  return false, tostring(verdict)
end

-- damaged(conn, path) -> false | true, why | nil, why (could not be told)
-- Moving a store aside takes it from every process that has it open, so one
-- bad answer is not enough: another process may hold it locked for a moment,
-- or be making it. What a damaged file says about itself is believed at once,
-- from a second connection; anything else is asked again for a few seconds.
-- A store that stays locked is busy, not damaged.
M.DAMAGE_WAIT_S = 6
M.BUSY_MS = 5000 -- how long one statement waits for another process's lock
function M.damaged(conn, path)
  local uv = require("uv")
  local until_at = uv.hrtime() + M.DAMAGE_WAIT_S * 1e9
  while true do
    local sound, why = integrity(conn)
    if sound then return false end
    local l = why:lower()
    local own_word = not l:find("locked", 1, true) and not l:find("busy", 1, true)
      and not l:find("vtable constructor", 1, true) and not l:find("schema", 1, true)
    if own_word or uv.hrtime() >= until_at then
      local again = db.open(path)
      local good, still
      if again then
        again:run("PRAGMA busy_timeout=" .. M.BUSY_MS)
        good, still = integrity(again)
        again:close()
      end
      if good then return false end
      still = tostring(still or why)
      if still:lower():find("locked", 1, true) or still:lower():find("busy", 1, true) then return nil, still end
      return true, still
    end
    uv.sleep(50)
  end
end

-- Move a damaged store aside. Renamed, never removed: it is the user's data,
-- it may still be salvageable with the sqlite3 CLI, and a program that deletes
-- a file it has just declared unreadable is a program you cannot trust with the
-- next one. The -wal and -shm sidecars travel with it, or SQLite would try to
-- replay the old WAL into the new database.
function M.quarantine(path)
  local stamp = os.date("%Y%m%d-%H%M%S")
  local dest = path .. ".corrupt-" .. stamp
  local ok, err = os.rename(path, dest)
  if not ok then return nil, err end
  for _, sfx in ipairs({ "-wal", "-shm" }) do
    if sys.stat(path .. sfx) == "file" then os.rename(path .. sfx, dest .. sfx) end
  end
  return dest
end

-- Open (idempotent): creates the directory and the database if they are not
-- there, verifies the one that is, and always ensures the schema. Every part
-- of that is the normal path on a new machine, so none of it is an error.
--
-- M.state records what this start actually did, for the first-run notice and
-- for `doctor`: { path, first_run, recovered = <quarantined path> }.
-- Where the store lives. The data directory holds it by default, but a host
-- that is not a desktop -- a container with one writable volume, a step
-- runner that loads the store from elsewhere and hands over a scratch path --
-- needs to put the database somewhere the rest of the data directory is not.
-- In order: the path given to open(), bog.store_path (set by an embedder
-- before boot), $BOGGART_STORE, then <data dir>/boggart.db.
function M.path(explicit)
  local function given(v) return type(v) == "string" and v ~= "" and v or nil end
  return given(explicit) or given(bog.store_path) or given(os.getenv("BOGGART_STORE"))
    or (bog.userdir .. "/boggart.db")
end

function M.open(path_override)
  if not bog.db then
    local path = M.path(path_override)
    local dir = path:match("^(.*)[/\\][^/\\]+$")
    -- ":memory:" is a store for this process alone and needs no directory
    local memory = path == ":memory:"
    if not memory then lifecycle.ensure_dir((dir and dir ~= "") and dir or bog.userdir) end
    local state = { path = path, first_run = not memory and sys.stat(path) ~= "file" }
    local c, err = db.open(path)
    if not c then
      lifecycle.fail("cannot open the local store at " .. path .. ": " .. tostring(err) .. ".",
        "Check that " .. (dir or bog.userdir) .. " is writable, or set BOGGART_HOME\n" ..
        "(or BOGGART_STORE, for the database alone) to somewhere boggart may use.")
    end
    -- Before the first read: another process may hold the write lock, and a
    -- read that does not wait for it fails.
    c:run("PRAGMA busy_timeout=" .. M.BUSY_MS)
    if not state.first_run then
      local bad, why = M.damaged(c, path)
      if bad == nil then
        c:close()
        lifecycle.fail("the local store at " .. path .. " is in use and did not come free: " .. tostring(why) .. ".",
          "Nothing has been changed. Another program holds it; try again in a moment.")
      end
      if bad then
        c:close()
        local dest, rerr = M.quarantine(path)
        if not dest then
          lifecycle.fail("the local store at " .. path .. " is damaged (" .. tostring(why) ..
            ") and could not be moved aside: " .. tostring(rerr) .. ".",
            "Move or rename that file yourself, then start boggart again.")
        end
        -- Loud, on stderr, every time it happens: this is real data loss and
        -- pretending otherwise -- "recovered!" -- would be a lie.
        io.stderr:write(
          "\nboggart: the local store at ", path, " is damaged (", tostring(why), ").\n",
          "boggart: it has been MOVED ASIDE to ", dest, " and a new, empty store created.\n",
          "boggart: saved sessions and stored memories are NOT in the new store.\n",
          "boggart: nothing was deleted. Run `boggart doctor` to see where things stand.\n\n")
        -- Deliberately not state.first_run: the database is new but the user
        -- is not, and greeting someone with "welcome to boggart" straight
        -- after telling them their history is gone would be grotesque.
        state.recovered = dest
        c, err = db.open(path)
        if not c then
          lifecycle.fail("cannot create a new store at " .. path .. ": " .. tostring(err) .. ".",
            "The old one was moved to " .. dest .. ".")
        end
      end
    end
    bog.db = c
    -- The semantic data API. From here on the harness talks to bog.repo (a C
    -- module, src/lrepo.c) for operations like kv_*, not to bog.db with SQL.
    -- The backend (SQLite today, Postgres later) lives entirely behind repo, so
    -- swapping it changes no Lua and no skill. store.lua still owns schema,
    -- migrations and FTS via bog.db until those ops move behind repo too.
    bog.repo = repo.sqlite(c)
    M.state = state
    -- WAL: readers never block the writer and the writer never blocks readers,
    -- which is what lets many actors read the journal while one appends to it.
    -- It also survives across processes (via the -shm file), so it is the mode
    -- a multi-process swarm would need anyway. Note there is still exactly ONE
    -- writer at a time for the whole database -- WAL widens read concurrency,
    -- it does not parallelise writes.
    --
    -- WAL needs a local filesystem; on a network mount SQLite refuses and stays
    -- in the previous mode, so we check rather than assume.
    local mode = c:query("PRAGMA journal_mode=WAL")
    M.journal_mode = (mode and mode[1] and (mode[1].journal_mode or mode[1][1])) or "unknown"
    -- NORMAL is the documented-safe pairing with WAL: a crash can lose the tail
    -- of the last transaction but cannot corrupt the database, and it drops an
    -- fsync per commit. Every send/publish writes a journal row, so this is on
    -- the hot path of the bus.
    c:run("PRAGMA synchronous=NORMAL")
    c:run("PRAGMA foreign_keys=ON")
    -- The store can hold an API key, so it is owner-only. The -wal and -shm
    -- sidecars carry the same data before a checkpoint, so they get the same
    -- treatment; they may not exist yet, hence the pcall.
    for _, suffix in ipairs({ "", "-wal", "-shm" }) do
      pcall(sys.chmod, path .. suffix, 0x180) -- 0600
    end
  end
  -- Refuse a store from the future *before* touching it. CREATE TABLE IF NOT
  -- EXISTS and ALTER TABLE ADD COLUMN would each half-apply this build's idea
  -- of the schema to a database that has moved past it, and the resulting mix
  -- is worse than either version -- and is what the newer binary would then
  -- have to cope with. Downgrading is a thing people do; corrupting their
  -- store while they do it is not acceptable.
  local found = M.schema_version(bog.db)
  if found and found > M.SCHEMA_VERSION then
    local path = M.state and M.state.path or M.path()
    bog.db:close()
    bog.db = nil
    lifecycle.fail(
      "the store at " .. path .. " was written by a newer boggart (schema version " ..
      found .. "; this build understands " .. M.SCHEMA_VERSION .. ").",
      "Nothing has been changed. Upgrade boggart, or set BOGGART_HOME to a\n" ..
      "different directory to start fresh.")
  end
  -- An older store is about to be migrated in place, after which the build
  -- that wrote it refuses it. Copy it first (lua/storesnap.lua) so going back
  -- is `boggart store restore`, not data loss. Not for a new database (nothing
  -- to keep) nor a current one (nothing will change). A store with no version
  -- but with tables predates the version key and is migrated too.
  if found ~= M.SCHEMA_VERSION and M.state and not M.state.first_run
     and not M.state.recovered and not M.state.snapshot then
    local tables = bog.db:query("SELECT count(*) AS n FROM sqlite_master WHERE type='table'")
    -- tables, no version and the mark: another process is making it right now
    local marked = bog.db:query("PRAGMA user_version")
    marked = marked and marked[1] and tonumber(marked[1].user_version or marked[1][1]) or 0
    if found or (marked == 0 and tables and tables[1] and (tables[1].n or 0) > 0) then
      local path = M.state.path or M.path()
      local snap, serr = require("storesnap").take(bog.db, path, found)
      if not snap then
        bog.db:close()
        bog.db = nil
        lifecycle.fail(
          "the store at " .. path .. " needs migrating from schema " .. tostring(found or 0) ..
          " to " .. M.SCHEMA_VERSION .. ", and the copy taken first failed: " .. tostring(serr) .. ".",
          "Nothing has been changed. Make room or fix the permissions on\n" ..
          require("storesnap").dir(path) .. ", then start boggart again.")
      end
      M.state.snapshot = snap
      bog.log("store snapshot before migration: " .. snap)
    end
  end
  -- Marks a store made by a build that keeps a version, before it has any
  -- table: a process that starts beside this one can see the tables before the
  -- version is there, and must not take them for an old store.
  -- All of it in one transaction, so nobody sees half a store.
  local any = bog.db:query("SELECT 1 FROM sqlite_master WHERE type='table' LIMIT 1")
  if found == nil and not (any and any[1]) then
    assert(bog.db:exec("BEGIN IMMEDIATE"))
    local made, merr = bog.db:exec("PRAGMA user_version=1;" .. SCHEMA)
    if not made then bog.db:exec("ROLLBACK"); error(merr, 0) end
    assert(bog.db:exec("COMMIT"))
  else
    assert(bog.db:exec(SCHEMA))
  end
  -- migrate older DBs to the agent/thread columns
  ensure_column(bog.db, "sessions", "parent_id", "INTEGER")
  ensure_column(bog.db, "sessions", "status", "TEXT")
  ensure_column(bog.db, "sessions", "subscriptions", "TEXT")
  ensure_column(bog.db, "sessions", "spec", "TEXT")
  -- Which project a conversation and a memory belong to. NULL means `global`,
  -- so every row that exists today is already correctly classified and the
  -- migration is a no-op rather than a rewrite of the store.
  ensure_column(bog.db, "sessions", "project", "TEXT")
  -- Who marked a session 'running' (BSWARM-39): the owning process, its host
  -- and its start token, so a later process can tell a live agent from one
  -- that died mid-turn. interrupted_at is when such an orphan was reaped.
  -- NULL on older rows: nothing is known about their owner, so they are left.
  ensure_column(bog.db, "sessions", "owner_pid", "INTEGER")
  ensure_column(bog.db, "sessions", "owner_host", "TEXT")
  ensure_column(bog.db, "sessions", "owner_started", "TEXT")
  ensure_column(bog.db, "sessions", "interrupted_at", "INTEGER")
  ensure_column(bog.db, "sessions", "owner_mid", "TEXT")
  ensure_column(bog.db, "sessions", "owner_space", "TEXT")
  ensure_column(bog.db, "memory", "project", "TEXT")
  -- Whether the OpenAI wire sends a model's earlier reasoning back to it.
  -- NULL (every existing row) means yes, the default.
  ensure_column(bog.db, "models", "reasoning_echo", "INTEGER")
  -- Whether a provider's anthropic-wire endpoint honours cache_control. NULL
  -- (every existing row) keeps the old rule: Claude model ids only.
  ensure_column(bog.db, "providers", "cache_control", "INTEGER")
  -- Which machine a thread's lease holder is on (threadstore.same_machine).
  -- NULL on older rows: they are judged by owner_host.
  ensure_column(bog.db, "threads", "owner_mid", "TEXT")
  ensure_column(bog.db, "threads", "owner_space", "TEXT")
  -- the same for who runs an idempotency key (runjob_keys)
  ensure_column(bog.db, "runjob_keys", "owner_mid", "TEXT")
  ensure_column(bog.db, "runjob_keys", "owner_space", "TEXT")
  -- A digest of a turn's transcript anchor (BMUX-141): revert refuses to cut
  -- a conversation that was compacted since. NULL on older rows (no check).
  ensure_column(bog.db, "thread_turns", "msg_hash", "TEXT")
  -- Attribution (lua/principals.lua): the principal that started a session,
  -- last wrote a memory, or produced a record (a permission decision among
  -- them). NULL on older rows: who made them was never recorded, and guessing
  -- would be worse than saying so. The journal has no column of its own: the C
  -- writer owns its inserts, and a message's sender is its from_id session, so
  -- journal reads join sessions.principal instead.
  ensure_column(bog.db, "sessions", "principal", "TEXT")
  ensure_column(bog.db, "records", "principal", "TEXT")
  -- Whether a principal may act (principals.refused). NULL on both, as on
  -- every older row: it may.
  ensure_column(bog.db, "principals", "suspended_at", "INTEGER")
  ensure_column(bog.db, "principals", "expires_at", "INTEGER")
  -- Drop the old column-level UNIQUE(title) on stores that predate projects.
  -- SQLite cannot alter a constraint away, so the table is rebuilt once --
  -- guarded by a meta flag, and by keeping every row and id so the FTS content
  -- table (content_rowid='id') stays valid.
  do
    local done = bog.db:query("SELECT value FROM meta WHERE key='memory_title_unscoped'")[1]
    if not done then
      local uniq = false
      for _, idx in ipairs(bog.db:query("PRAGMA index_list(memory)") or {}) do
        if (idx.origin == "u" or idx.origin == "pk") and tostring(idx.name):find("autoindex") then
          uniq = true
        end
      end
      if uniq then
        bog.db:exec([[
          CREATE TABLE memory_rebuilt (
            id INTEGER PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL,
            created INTEGER, updated INTEGER, project TEXT
          );
          INSERT INTO memory_rebuilt(id,title,body,created,updated,project)
            SELECT id,title,body,created,updated,project FROM memory;
          DROP TABLE memory;
          ALTER TABLE memory_rebuilt RENAME TO memory;
        ]])
        -- the triggers and the FTS content table referenced the old table
        bog.db:exec(SCHEMA)
        bog.db:run("INSERT INTO memory_fts(memory_fts) VALUES('rebuild')")
      end
      bog.db:run("INSERT OR REPLACE INTO meta(key,value) VALUES('memory_title_unscoped','1')")
    end
  end
  bog.db:exec("CREATE UNIQUE INDEX IF NOT EXISTS memory_title_project "
    .. "ON memory(title, COALESCE(project,''))")
  -- after the rebuild above, which recreates memory with the columns it knew
  ensure_column(bog.db, "memory", "principal", "TEXT")
  -- Recall scoring (lua/recall.lua, BTEAM-28): the tier sets how fast a
  -- memory's recency decays, importance is the writer's weight, hits and
  -- accessed are what recall promotes on. NULL tier is semantic: every memory
  -- written before tiers was a durable fact saved on purpose.
  ensure_column(bog.db, "memory", "tier", "TEXT")
  ensure_column(bog.db, "memory", "importance", "REAL")
  ensure_column(bog.db, "memory", "hits", "INTEGER")
  ensure_column(bog.db, "memory", "accessed", "INTEGER")
  -- the moot version a team memory was read from (M.moot_put)
  ensure_column(bog.db, "memory", "origin", "TEXT")
  bog.db:run("INSERT OR REPLACE INTO meta(key,value) VALUES('schema_version',?)",
    { tostring(M.SCHEMA_VERSION) })
  require('evidence_retention').ensure(bog.db)
  -- Hand C the store so it can consult the credential-slot registry (the
  -- `providers` table) when a routed request names a slot. Without this the
  -- registry is simply absent and credentials resolve exactly as they did
  -- before the catalog existed -- see boggart_auth_header_for in src/lauth.c.
  if auth and auth.bind_store then pcall(auth.bind_store, bog.db) end
  -- BBONE-148: a credential file written before sealing existed is sealed on
  -- the first start that sees it, not left plaintext until the next /auth.
  -- A no-op for every other state; a failure leaves the file as it was and
  -- `boggart doctor` reports the store.
  if auth and auth.migrate then pcall(auth.migrate) end
  -- Seed the model catalog the first time its tables are empty. Idempotent and
  -- quiet: a user who has curated their own catalog is never re-seeded over.
  pcall(function() require("catalog").seed_if_empty() end)
  -- ...and on a store seeded by an older build, add what has shipped since
  -- (never over a row or role someone chose; lua/catalog.lua merge_seed).
  pcall(function() require("catalog").merge_seed() end)
  -- The `global` project exists from the first run: it is where every chat and
  -- memory that is not about a particular body of work lives, and every other
  -- project reads it. Then adopt the project owning this directory, if exactly
  -- one does (docs/projects.md).
  pcall(function()
    local proj = require("project")
    proj.ensure_global()
    proj.adopt_cwd()
  end)
  -- Sweep out blank sessions left by the era when starting a conversation
  -- created a row before anyone had said anything. Silent when there are none,
  -- which is every run after the first. Not a row of the last hour: it can be
  -- that of a turn just starting, here (its worker opens the store too) or in
  -- another process, and with its row that conversation would be lost.
  pcall(function()
    local n = M.prune_empty_sessions(3600)
    if n and n > 0 then
      bog.log(string.format("removed %d empty session%s", n, n == 1 and "" or "s"))
    end
  end)
  -- What conversations deleted by an older version left behind, once.
  do
    local okf, r = pcall(require("evidence_retention").forget_orphans, bog.db)
    local n = 0
    for _, c in pairs(okf and r and r.counts or {}) do n = n + c end
    if n > 0 then bog.log(string.format("removed %d records of conversations deleted before", n)) end
    if not okf then bog.log("the records of deleted conversations are still there: " .. tostring(r)) end
  end
  -- A process that died mid-turn (kill -9, a crash) left its sessions
  -- 'running' for good, and every
  -- later thread_list showed them as live (BSWARM-39). Reap them now, before
  -- anything reads the list; the count is kept for the serve's notice.
  pcall(function()
    local n = M.reap_orphans()
    M.reaped_on_open = (M.reaped_on_open or 0) + n
    if n > 0 then
      bog.log(string.format("%d interrupted thread%s", n, n == 1 and "" or "s"))
    end
  end)
  import_legacy(bog.db)
  -- Session full-text index: ensure the table, then seed it once from sessions
  -- that predate it (see backfill_sessions_fts). Additive -- an older boggart
  -- that meets this table just ignores it.
  bog.db:exec(SESSIONS_FTS)
  backfill_sessions_fts(bog.db)
  -- `announced` because open() is idempotent and may be called again in the
  -- same process (the studio, a reload); the install happened only once.
  if M.state and (M.state.first_run or M.state.recovered) and not M.state.announced then
    M.state.announced = true
    bog.db:run("INSERT OR IGNORE INTO meta(key,value) VALUES('installed_at',?)",
      { tostring(os.time()) })
    if bog.events then
      bog.events.emit(M.state.recovered and "store:recovered" or "store:created",
        { path = M.state.path, moved_to = M.state.recovered })
    end
  end
  return M
end

local function now() return os.time() end

-- The principal behind a write (lua/principals.lua), or '' when it cannot be
-- told: attribution never fails the write it describes.
local function acting_principal()
  local ok, id = pcall(function() return require("principals").acting() end)
  return ok and type(id) == "string" and id or ""
end

-- ---- key/value -------------------------------------------------------------
-- These now delegate to the C data API (bog.repo). The SQL that used to live
-- here moved into src/lrepo.c behind the backend seam; callers (bog.store.kv_*)
-- are unchanged. This is the template every other op follows as it moves.
-- The kv accessors answer "not open" instead of raising before store.open()
-- has attached bog.repo. bog.store is the module table from boot onwards, so
-- every caller's `bog.store and bog.store.kv_get` guard passes long before
-- there is a repo behind it -- and a raise there, swallowed by the caller's
-- pcall, silently dropped whatever it was reading (the studio's skill list
-- lost its database skills this way). Reads see "nothing stored"; writes
-- report the store is not open.
function M.is_open() return bog.repo ~= nil end
function M.kv_set(k, v)
  if not bog.repo then return nil, "store not open" end
  return bog.repo:kv_set(k, v)
end
function M.kv_compare_set(k, expected, value, owner_key, owner_value)
  if not bog.repo then return nil, "store not open" end
  return bog.repo:kv_compare_set(k, expected, value, owner_key, owner_value)
end

-- ---- the model catalog -----------------------------------------------------
-- Thin pass-throughs to the C operations (src/lrepo.c), the same shape as the
-- kv ones above: the harness calls named operations, never SQL, so a second
-- backend is a second set of identically-named methods.
function M.model_get(id)        return bog.repo:model_get(id) end
function M.model_put(row)       return bog.repo:model_put(row) end
function M.models_where(filter) return bog.repo:models_where(filter or {}) end
function M.provider_get(name)   return bog.repo:provider_get(name) end
function M.provider_put(row)    return bog.repo:provider_put(row) end
function M.catalog_list(what)   return bog.repo:catalog_list(what or "models") end
function M.role_get(name)       return bog.repo:role_get(name) end
function M.role_put(name, spec) return bog.repo:role_put(name, spec) end
function M.kv_get(k)
  if not bog.repo then return nil end
  return bog.repo:kv_get(k)
end
function M.kv_del(k)
  if not bog.repo then return nil, "store not open" end
  return bog.repo:kv_del(k)
end
function M.kv_list(prefix)
  if not bog.repo then return {} end
  if prefix and prefix ~= "" then
    return bog.repo:kv_list(prefix)
  end
  return bog.repo:kv_list()
end

-- ---- memory ----------------------------------------------------------------
-- ---- projects --------------------------------------------------------------
--
-- The current project is process state (bog.project); these are the rows.
-- GLOBAL is the name of the project every other one can read.
M.GLOBAL = "global"

-- NOTE ON NIL PARAMETERS, which cost an hour: a params array with an interior
-- nil has an UNDEFINED length in Lua, so `{name, nil, roots, t, t}` can bind one
-- parameter instead of five and the statement silently stores nothing. The C
-- binder handles nil correctly (it binds NULL); the array never reaches it
-- intact. So nothing in this file ever puts a nil inside a params array --
-- either the value is made real, or the SQL branches.
function M.project_put(name, fields)
  fields = fields or {}
  local cur = M.project_get(name)
  local label = fields.label or (cur and cur.label) or ""
  local roots = json.encode(fields.roots or (cur and cur.roots) or {})
  bog.db:run(
    "INSERT INTO projects(name,label,roots,created,updated) VALUES(?,?,?,?,?) "
    .. "ON CONFLICT(name) DO UPDATE SET label=excluded.label, "
    .. "roots=excluded.roots, updated=excluded.updated",
    { name, label, roots, now(), now() })
  return name
end

function M.project_get(name)
  local r = bog.db:query("SELECT name,label,roots,created,updated FROM projects WHERE name=?",
    { name })
  local p = r[1]
  if not p then return nil end
  if type(p.roots) == "string" and p.roots ~= "" then
    local ok, t = pcall(json.decode, p.roots)
    p.roots = ok and t or {}
  else
    p.roots = {}
  end
  return p
end

function M.project_list()
  local rows = bog.db:query("SELECT name,label,roots,updated FROM projects ORDER BY name")
  for _, p in ipairs(rows) do
    if type(p.roots) == "string" and p.roots ~= "" then
      local ok, t = pcall(json.decode, p.roots)
      p.roots = ok and t or {}
    else
      p.roots = {}
    end
  end
  return rows
end

function M.project_del(name)
  if name == M.GLOBAL then return false end   -- global is not deletable
  local r = bog.db:run("DELETE FROM projects WHERE name=?", { name })
  return r.changes > 0
end

-- Everything a project owns comes home to `global` rather than disappearing
-- with it: deleting a project must not silently delete a year of chat.
function M.project_absorb(name)
  if name == M.GLOBAL then return 0 end
  assert(bog.db:exec('BEGIN IMMEDIATE'))
  local ok,moved=pcall(function()
    local a = assert(bog.db:run("UPDATE sessions SET project=NULL WHERE project=?", { name }), 'retention_scope_transfer_requires_migration')
    local b = assert(bog.db:run("UPDATE memory   SET project=NULL WHERE project=?", { name }), 'retention_scope_transfer_requires_migration')
    assert(bog.db:exec('COMMIT'))
    return (a.changes or 0) + (b.changes or 0)
  end)
  if not ok then bog.db:exec('ROLLBACK');error('retention_scope_transfer_requires_migration',0) end
  return moved
end

-- ---- which projects a skill serves -----------------------------------------
-- One row per skill carrying its project list. Not a join table: the skill
-- names its projects and nothing names its skills, so there is one direction of
-- reference and one place to edit.
function M.skill_projects_put(name, projects)
  local payload = json.encode(projects or {})
  bog.db:run("INSERT INTO skills(name,projects,updated) VALUES(?,?,?) "
    .. "ON CONFLICT(name) DO UPDATE SET projects=excluded.projects, updated=excluded.updated",
    { name, payload, now() })
  return true
end

function M.skill_projects(name)
  local r = bog.db:query("SELECT projects FROM skills WHERE name=?", { name })[1]
  if not r or type(r.projects) ~= "string" or r.projects == "" then return {} end
  local ok, t = pcall(json.decode, r.projects)
  return (ok and type(t) == "table") and t or {}
end

function M.skill_projects_all()
  local out = {}
  for _, r in ipairs(bog.db:query("SELECT name,projects FROM skills") or {}) do
    local ok, t = pcall(json.decode, r.projects or "[]")
    out[r.name] = (ok and type(t) == "table") and t or {}
  end
  return out
end

-- ---- memory, scoped ---------------------------------------------------------
--
-- The resolution rule, in one place: a read returns THIS project's rows first,
-- then the memories of the crews the reader is in, then `global`'s underneath,
-- and never another project's. A row with a NULL
-- project is global, which is why no migration was needed -- every memory that
-- existed before projects did is already correctly classified.
local function proj_or_global(p)
  if p == nil or p == "" or p == M.GLOBAL then return nil end
  return p
end
M.proj_or_global = proj_or_global

-- Update-then-insert rather than ON CONFLICT: the uniqueness is an expression
-- index over (title, COALESCE(project,'')), and naming that as a conflict
-- target is both fiddly and easy to get subtly wrong. Two plain statements say
-- what is meant.
-- principal is the last writer's: a memory is a statement someone stands
-- behind now, not a record of who first had the idea.
-- opts.tier / opts.importance (lua/recall.lua) are kept as they are when an
-- update leaves them out: rewording a memory does not reset what it weighs.
-- '' and -1 stand in for "not given" (see the note on nil parameters above).
function M.mem_put(title, body, project, opts)
  opts = opts or {}
  local p = proj_or_global(project)
  local who = acting_principal()
  local tier = type(opts.tier) == "string" and opts.tier or ""
  local imp = tonumber(opts.importance) or -1
  local set = "body=?, updated=?, principal=NULLIF(?,''), tier=COALESCE(NULLIF(?,''),tier), "
    .. "importance=CASE WHEN ? < 0 THEN importance ELSE ? END"
  local upd
  if p then
    upd = bog.db:run("UPDATE memory SET " .. set .. " WHERE title=? AND project=?",
      { body or "", now(), who, tier, imp, imp, title, p })
  else
    upd = bog.db:run("UPDATE memory SET " .. set .. " WHERE title=? AND project IS NULL",
      { body or "", now(), who, tier, imp, imp, title })
  end
  if (upd.changes or 0) > 0 then return upd end
  local cols = "INSERT INTO memory(title,body,created,updated,project,principal,tier,importance,hits) "
  local vals = "NULLIF(?,''),NULLIF(?,''),CASE WHEN ? < 0 THEN NULL ELSE ? END,0)"
  if p then
    return bog.db:run(cols .. "VALUES(?,?,?,?,?," .. vals,
      { title, body or "", now(), now(), p, who, tier, imp, imp })
  end
  return bog.db:run(cols .. "VALUES(?,?,?,?,NULL," .. vals,
    { title, body or "", now(), now(), who, tier, imp, imp })
end

-- The columns recall scores on, with every memory read.
local MEM_COLS = "m.id AS id, m.title AS title, m.body AS body, m.project AS project, "
  .. "m.tier AS tier, m.importance AS importance, m.hits AS hits, m.accessed AS accessed, "
  .. "m.updated AS updated, CASE WHEN m.project IS NULL THEN 'org' "
  .. "WHEN m.project GLOB 'crew:*' OR m.project GLOB 'moot:*' THEN 'crew' ELSE 'project' END AS scope, "
  .. "m.principal AS principal, m.origin AS origin"
M.MEM_COLS = MEM_COLS

-- A crew memory belongs to a team instead of a project (BTEAM-27): its project
-- is "crew:<team>", so titles stay unique per team and an older Boggart, which
-- knows no crews, never reads it as global.
local CREW = "crew:"
function M.crew_project(team) return CREW .. team end

-- A memory a team shared as an artifact (BTEAM-30, lua/memory.lua's
-- import_team) is filed under "moot:<team folder>:<team>": a copy of what
-- that folder holds, apart from this store's own memories, so neither can
-- overwrite the other, and read only while that folder is the current one.
local function moot_prefix(root) return "moot:" .. tostring(root) .. ":" end

-- moot_put(root, wanted): make the copies of root's shared memories match.
-- wanted = { [team] = { [title] = { body, principal, origin, tier, importance, updated } } }.
-- An unchanged one is left alone, with the hits recall counted on it.
function M.moot_put(root, wanted)
  local prefix = moot_prefix(root)
  local have = {}
  for _, r in ipairs(bog.db:query("SELECT id,title,project,origin FROM memory "
    .. "WHERE substr(project,1,length(?))=?", { prefix, prefix })) do
    local w = (wanted[r.project:sub(#prefix + 1)] or {})[r.title]
    if not w then bog.db:run("DELETE FROM memory WHERE id=?", { r.id })
    else
      have[r.project .. "\0" .. r.title] = true
      if r.origin ~= w.origin then
        bog.db:run("UPDATE memory SET body=?, principal=?, origin=?, tier=NULLIF(?,''), "
          .. "importance=NULLIF(?,-1), updated=?, hits=0 WHERE id=?",
          { w.body, w.principal, w.origin, w.tier or "", w.importance or -1, w.updated, r.id })
      end
    end
  end
  for team, titles in pairs(wanted) do
    for title, w in pairs(titles) do
      if not have[prefix .. team .. "\0" .. title] then
        -- another process may have read the same folder: its row is the same
        bog.db:run("INSERT OR IGNORE INTO memory(title,body,created,updated,project,principal,origin,tier,importance,hits) "
          .. "VALUES(?,?,?,?,?,?,?,NULLIF(?,''),NULLIF(?,-1),0)", { title, w.body, now(), w.updated, prefix .. team,
            w.principal, w.origin, w.tier or "", w.importance or -1 })
      end
    end
  end
end

-- The one scoped read. A row is in scope when it is the project's own, a
-- crew's, or global, in that order: the ranking rule expressed once, in SQL,
-- rather than in every caller. Which crews' rows the acting principal may see
-- is the access rule's to say (lua/access.lua). '' matches no project.
local function mem_rows(cols, from, where, args, project, order)
  args[#args + 1] = proj_or_global(project) or ""
  local okr, root = pcall(function() return require("moot").root() end)
  local prefix = moot_prefix(okr and root or "")
  args[#args + 1], args[#args + 2] = prefix, prefix
  local rows = bog.db:query("SELECT " .. cols .. " FROM " .. from .. " WHERE " .. where
    .. " AND (m.project=? OR m.project IS NULL OR m.project GLOB 'crew:*' OR substr(m.project,1,length(?))=?) "
    .. "ORDER BY (m.project IS NULL), (m.project GLOB 'crew:*' OR m.project GLOB 'moot:*'), " .. order, args)
  local A = require("access")
  local seen, shared, out = {}, {}, {}
  for _, row in ipairs(rows) do
    if row.scope ~= "crew" then seen[row.title .. "\0" .. row.body] = true end
  end
  for _, row in ipairs(rows) do
    local keep = row.scope ~= "crew"
    if not keep then
      row.shared = row.project:sub(1, #CREW) ~= CREW
      row.team = row.project:sub((row.shared and #prefix or #CREW) + 1)
      -- a folder whose path starts like this one's leaves no team name here
      keep = A.valid_team(row.team) and A.visible(nil, { teams = { row.team } })
    end
    -- One line for one memory: shared with two of the reader's teams, or
    -- shared by the reader, who has the original.
    if keep and row.shared then
      keep = not shared[row.title] and not seen[row.title .. "\0" .. row.body]
      if keep then shared[row.title] = true end
    end
    if keep then out[#out + 1] = row end
  end
  return out
end

-- mem_touch(ids, at, promote) -- a recall used these memories: count the hit,
-- stamp the time, and move a memory up a tier once its hits reach the
-- threshold. promote = { [tier] = { hits = n, to = tier } } (lua/recall.lua).
-- The hit count restarts in the new tier, so the next step up is earned there.
function M.mem_touch(ids, at, promote)
  for _, id in ipairs(ids or {}) do
    bog.db:run("UPDATE memory SET hits=COALESCE(hits,0)+1, accessed=? WHERE id=?", { at, id })
    for from, rule in pairs(promote or {}) do
      local tier_sql = from == "semantic" and "COALESCE(tier,'semantic')=?" or "tier=?"
      bog.db:run("UPDATE memory SET tier=?, hits=0 WHERE id=? AND " .. tier_sql .. " AND hits>=?",
        { rule.to, id, from, rule.hits })
    end
  end
end

-- mem_sweep(tier, older_than, keep_importance) -> rows removed: forget the
-- memories of a tier last written or used before `older_than`, unless their
-- importance is at least keep_importance. id: only that one, if it qualifies.
function M.mem_sweep(tier, older_than, keep_importance, id)
  -- a team's shared memories are the team folder's to withdraw
  local r = bog.db:run("DELETE FROM memory WHERE tier=? AND COALESCE(project,'') NOT GLOB 'moot:*' "
    .. "AND MAX(COALESCE(updated,0), COALESCE(accessed,0)) < ? "
    .. "AND COALESCE(importance,0.5) < ? AND id=COALESCE(NULLIF(?,-1),id)",
    { tier, older_than, keep_importance, id or -1 })
  return r.changes or 0
end

-- mem_expired(tier, older_than, keep_importance, limit) -> what mem_sweep would
-- forget, oldest first; not a team's shared copies.
function M.mem_expired(tier, older_than, keep_importance, limit)
  return bog.db:query("SELECT id,title,body,project,principal,importance,updated,accessed FROM memory WHERE tier=? "
    .. "AND COALESCE(project,'') NOT GLOB 'moot:*' AND MAX(COALESCE(updated,0), COALESCE(accessed,0)) < ? "
    .. "AND COALESCE(importance,0.5) < ? ORDER BY id LIMIT ?", { tier, older_than, keep_importance, limit })
end

-- mem_fold(rows, title, body, at) -> title | nil, why: replace working memories
-- of one project with one episodic memory of what they said. All or nothing:
-- when any row has been edited, recalled, or forgotten since it was read,
-- nothing changes, so a note someone deleted does not live on in a summary.
function M.mem_fold(rows, title, body, at)
  local db = bog.db
  assert(db:exec("BEGIN IMMEDIATE"))
  local ok, res, why = pcall(function()
    local who, imp = rows[1].principal, 0
    for _, r in ipairs(rows) do
      local cur = db:query("SELECT tier,title,body,project,updated,accessed FROM memory WHERE id=?", { r.id })[1]
      if not cur or cur.tier ~= "working" or cur.title ~= r.title or cur.body ~= r.body or cur.project ~= r.project
        or cur.updated ~= r.updated or cur.accessed ~= r.accessed then return nil, "a memory changed meanwhile" end
      if r.principal ~= who then who = nil end
      imp = math.max(imp, tonumber(r.importance) or 0.5)
    end
    local project, base, n = rows[1].project or "", title, 1
    while #db:query("SELECT 1 FROM memory WHERE title=? AND COALESCE(project,'')=?", { title, project }) > 0 do
      n = n + 1
      title = base .. " (" .. n .. ")"
    end
    assert(db:run("INSERT INTO memory(title,body,created,updated,project,principal,tier,importance,hits) "
      .. "VALUES(?,?,?,?,NULLIF(?,''),NULLIF(?,''),'episodic',?,0)", { title, body, at, at, project, who or "", imp }))
    for _, r in ipairs(rows) do assert(db:run("DELETE FROM memory WHERE id=?", { r.id })) end
    return title
  end)
  if ok and res then
    assert(db:exec("COMMIT"))
    return res
  end
  db:exec("ROLLBACK")
  return nil, ok and why or tostring(res)
end

function M.mem_get(title, project)
  local p = proj_or_global(project)
  -- own first, then global; never a sibling's
  if p then
    return bog.db:query(
      "SELECT title,body,project FROM memory WHERE title=? AND (project=? OR project IS NULL) "
      .. "ORDER BY (project IS NULL) LIMIT 1", { title, p })[1]
  end
  return bog.db:query(
    "SELECT title,body,project FROM memory WHERE title=? AND project IS NULL LIMIT 1",
    { title })[1]
end

-- Forget, scoped. Without a project this removes the global memory; with one it
-- removes that project's and leaves global (and every sibling) untouched.
function M.mem_del(title, project)
  local p = proj_or_global(project)
  local r
  if p then r = bog.db:run("DELETE FROM memory WHERE title=? AND project=?", { title, p })
  else r = bog.db:run("DELETE FROM memory WHERE title=? AND project IS NULL", { title }) end
  return (r.changes or 0) > 0
end

-- Move a memory into `global` -- the only way project knowledge becomes
-- universal, and deliberately an explicit act.
function M.mem_promote(title, project)
  local p = proj_or_global(project)
  if not p then return false end
  local r = bog.db:run("UPDATE memory SET project=NULL, updated=? WHERE title=? AND project=?",
    { now(), title, p })
  return (r.changes or 0) > 0
end

function M.mem_list(project)
  return mem_rows(MEM_COLS, "memory m", "1=1", {}, project, "m.updated DESC")
end

-- Turn free text into a safe FTS5 MATCH expression: quote each word token and
-- OR them together, so punctuation/operators in the query can't cause a syntax
-- error. Empty -> nil (caller does a LIKE fallback / lists all).
local function fts_query(q)
  local toks = {}
  for t in q:gmatch("%w+") do toks[#toks + 1] = '"' .. t .. '"' end
  if #toks == 0 then return nil end
  return table.concat(toks, " OR ")
end

-- mem_by_ids(ids, project) -> rows: the memories with these ids that a
-- recall in project may see (its own, its crews' and global), for hits the
-- vector arm of recall (lua/recall.lua) found that full-text search did not.
function M.mem_by_ids(ids, project)
  local want = {}
  for _, id in ipairs(ids or {}) do
    local n = math.tointeger(tonumber(id))
    if n then want[#want + 1] = n end
  end
  if #want == 0 then return {} end
  local marks = string.rep("?,", #want):sub(1, -2)
  return mem_rows(MEM_COLS, "memory m", "m.id IN (" .. marks .. ")", want, project, "m.id")
end

-- Rows carry `rank` (FTS5 bm25: lower is a better match) when the query went
-- through the index, so recall can weigh relevance against recency.
-- Own-project hits rank above crew and global ones, and relevance within each.
-- A global hit still surfaces (that is the point of global) but never outranks
-- something this project actually knows.
function M.mem_search(query, project)
  if not query or query:match("^%s*$") then return M.mem_list(project) end
  local fq = fts_query(query)
  if not fq then
    local like = "%" .. query .. "%"
    return mem_rows(MEM_COLS, "memory m", "(m.body LIKE ? OR m.title LIKE ?)", { like, like },
      project, "m.updated DESC")
  end
  return mem_rows(MEM_COLS .. ", f.rank AS rank", "memory_fts f JOIN memory m ON m.id = f.rowid",
    "memory_fts MATCH ?", { fq }, project, "f.rank")
end

-- ---- skill search (FTS5) ---------------------------------------------------
-- A derived cache, not durable data: the live skill set is Lua modules
-- (embedded + overlay + session-defined), so the router rebuilds this table
-- from that set and queries it with FTS5's built-in bm25(). Created lazily
-- here rather than in SCHEMA: it carries no state worth versioning, and an
-- older boggart finding it in the DB just ignores it.
--
-- Column order matters: bm25() weights are positional, and skills_search's
-- (4,3,2,1) means a hit on the name says more than one deep in instructions.
local SKILLS_FTS = "CREATE VIRTUAL TABLE IF NOT EXISTS skills_fts "
  .. "USING fts5(name, description, tools, instructions)"

-- rows: { { name=, description=, tools=, instructions= }, ... } -- full rebuild.
function M.skills_reindex(rows)
  bog.db:exec(SKILLS_FTS)
  bog.db:run("DELETE FROM skills_fts")
  for _, r in ipairs(rows or {}) do
    bog.db:run("INSERT INTO skills_fts(name,description,tools,instructions) VALUES(?,?,?,?)",
      { r.name, r.description or "", r.tools or "", r.instructions or "" })
  end
end

-- Best matches first. FTS5's bm25() is smaller-is-better (negative for good
-- hits); it is negated here so callers see the intuitive bigger-is-better.
function M.skills_search(query, n)
  local fq = fts_query(query or "")
  if not fq then return {} end
  return bog.db:query(
    "SELECT name, description, -bm25(skills_fts, 4.0, 3.0, 2.0, 1.0) AS score "
    .. "FROM skills_fts WHERE skills_fts MATCH ? "
    .. "ORDER BY score DESC, name ASC LIMIT ?",
    { fq, n or 5 })
end

-- ---- code search (FTS5) ----------------------------------------------------
-- A native bm25 index over the working tree's source files, so `code_search`
-- has a ranked, tokenised backend even when no code-intelligence MCP server is
-- up. Like skills_fts it is a derived cache: rebuilt from disk, incremental by
-- mtime, and safe for an older boggart to ignore. code_files tracks each file's
-- mtime and its FTS rowid, so a changed file is re-indexed and an unchanged one
-- is skipped. path is UNINDEXED (stored, not tokenised); body carries the bm25.
-- Paths are relative to root, the directory they were indexed from: one data
-- directory serves every checkout, and a search answers from its own only.
-- (code_fts and code_meta, before root, mixed them; a reindex drops those.)
local CODE_FTS  = "CREATE VIRTUAL TABLE IF NOT EXISTS code_index USING fts5(root UNINDEXED, path UNINDEXED, body)"
local CODE_META = "CREATE TABLE IF NOT EXISTS code_files(root TEXT, path TEXT, mtime INTEGER, fts_id INTEGER, "
  .. "PRIMARY KEY(root, path))"
local function code_root() return require("uv").cwd() or "." end
local function code_forget(root)
  bog.db:run("DELETE FROM code_index WHERE rowid IN (SELECT fts_id FROM code_files WHERE root=?)", { root })
  bog.db:run("DELETE FROM code_files WHERE root=?", { root })
end

local CODE_MAX_FILES = 20000
local CODE_MAX_BYTES = 512 * 1024
local CODE_SKIP_DIR = { [".git"] = 1, node_modules = 1, build = 1, dist = 1,
  target = 1, [".venv"] = 1, venv = 1, __pycache__ = 1, [".cache"] = 1 }
local CODE_SKIP_EXT = { png=1,jpg=1,jpeg=1,gif=1,webp=1,ico=1,svg=1,pdf=1,zip=1,
  gz=1,tgz=1,tar=1,bz2=1,xz=1,["7z"]=1,mp3=1,mp4=1,mov=1,wav=1,flac=1,bin=1,
  exe=1,dll=1,so=1,dylib=1,o=1,a=1,class=1,jar=1,wasm=1,ttf=1,otf=1,woff=1,
  woff2=1,db=1,sqlite=1,lock=1 }

local function code_skip_ext(path)
  local ext = path:match("%.([%w]+)$")
  return ext ~= nil and CODE_SKIP_EXT[ext:lower()] ~= nil
end

-- The files to index: git's own list (tracked + untracked-not-ignored) when this
-- is a repo -- it respects .gitignore and skips build junk for free -- else a
-- bounded recursive walk that skips the usual noise dirs. fsmonitor is off: it
-- is a command the repository's config names, and searching code must not run
-- one. -z, or a name that is not ASCII comes back quoted and is no file. The
-- git call is pcall'd because it raises where nothing may wait (a uv
-- callback). The walk, in a repository, leaves out what its ignore files name
-- (lua/gitignore.lua), links to directories and other repositories inside it,
-- as git's list does.
-- The second result is true when the list is git's and whole: a file it does
-- not name is not one to index.
local function code_file_list()
  local ok, r = pcall(function()
    return require("proc").run("git -c core.fsmonitor=false ls-files -z --cached --others --exclude-standard 2>/dev/null", 30)
  end)
  if ok and r and r.code == 0 and type(r.out) == "string" then
    local files = {}
    for path in r.out:gmatch("[^\0]+") do files[#files + 1] = path end
    return files, #files <= CODE_MAX_FILES
  end
  local GI = require("gitignore")
  local repo = GI.open(code_root())
  if repo and not repo.chain then return {} end
  local files, stack = {}, { { ".", repo and repo.chain } }
  while #stack > 0 and #files < CODE_MAX_FILES do
    local dir, chain = table.unpack(table.remove(stack))
    for _, name in ipairs(sys.listdir(dir) or {}) do
      local p = (dir == ".") and name or (dir .. "/" .. name)
      local kind = sys.stat(p)
      local out = repo and (name == ".git" or GI.ignored(chain, repo.prefix .. p, kind == "dir"))
      if kind == "dir" then
        if not (CODE_SKIP_DIR[name] or out or repo and (sys.stat(p .. "/.git") or sys.lstat(p) ~= "dir")) then
          stack[#stack + 1] = { p, repo and GI.enter(chain, repo.root, repo.prefix .. p) }
        end
      elseif kind == "file" and not out then
        files[#files + 1] = p
      end
    end
  end
  return files
end

-- Rebuild/refresh the code index. opts.rebuild wipes it first; otherwise it is
-- incremental by mtime, and forgets the files that are gone or are not ones to
-- index any more. Returns { indexed, skipped, forgotten, total }.
function M.code_reindex(opts)
  opts = opts or {}
  bog.db:exec(CODE_FTS)
  bog.db:exec(CODE_META)
  bog.db:exec("DROP TABLE IF EXISTS code_fts")
  bog.db:exec("DROP TABLE IF EXISTS code_meta")
  local root = code_root()
  if opts.rebuild then code_forget(root) end
  -- a checkout that was removed leaves nothing behind
  for _, r in ipairs(bog.db:query("SELECT DISTINCT root FROM code_files WHERE root<>?", { root })) do
    if sys.stat(r.root) ~= "dir" then code_forget(r.root) end
  end
  local indexed, skipped, forgotten, total = 0, 0, 0, 0
  local function forget(row)
    bog.db:run("DELETE FROM code_index WHERE rowid=?", { row.fts_id })
    bog.db:run("DELETE FROM code_files WHERE root=? AND path=?", { root, row.path })
    forgotten = forgotten + 1
  end
  local files, whole = code_file_list()
  -- the list waited for git, and another agent may have moved the process since
  if code_root() ~= root then error("the working directory changed while the files were listed", 0) end
  local listed = {}
  for _, path in ipairs(files) do
    total = total + 1
    if total > CODE_MAX_FILES then break end
    listed[path] = true
    local kind, mtime, size = sys.stat(path)
    if kind ~= "file" or code_skip_ext(path) or (size and size > CODE_MAX_BYTES) then
      skipped = skipped + 1
      listed[path] = false
    else
      local prev = bog.db:query("SELECT path, mtime, fts_id FROM code_files WHERE root=? AND path=?", { root, path })[1]
      if prev and not opts.rebuild and tonumber(prev.mtime) == math.floor(mtime or 0) then
        skipped = skipped + 1
      else
        local data = bog.util.read_file(path)
        if not data or data:find("\0", 1, true) then
          skipped = skipped + 1
          listed[path] = false
        else
          if prev then bog.db:run("DELETE FROM code_index WHERE rowid=?", { prev.fts_id }) end
          local ins = bog.db:run("INSERT INTO code_index(root, path, body) VALUES(?, ?, ?)", { root, path, data })
          bog.db:run("INSERT OR REPLACE INTO code_files(root, path, mtime, fts_id) VALUES(?, ?, ?, ?)",
            { root, path, math.floor(mtime or 0), ins.rowid })
          indexed = indexed + 1
        end
      end
    end
  end
  for _, row in ipairs(bog.db:query("SELECT path, fts_id FROM code_files WHERE root=?", { root })) do
    local at = listed[row.path]
    if at == false or at == nil and (whole or sys.stat(root .. "/" .. row.path) ~= "file") then forget(row) end
  end
  return { indexed = indexed, skipped = skipped, forgotten = forgotten, total = total }
end

-- How many files the native index holds for this directory (0 = never built).
function M.code_index_count()
  local ok = pcall(function() bog.db:exec(CODE_META) end)
  if not ok then return 0 end
  local r = bog.db:query("SELECT COUNT(*) AS n FROM code_files WHERE root=?", { code_root() })
  return (r and r[1] and tonumber(r[1].n)) or 0
end

-- Ranked bm25 search over the index. Returns { { path, score, snippet }, ... },
-- best match first (bm25 is smaller-is-better, so it is negated).
function M.code_search(query, n)
  bog.db:exec(CODE_FTS)
  local fq = fts_query(query or "")
  if not fq then return {} end
  return bog.db:query(
    "SELECT path, -bm25(code_index) AS score, "
    .. "snippet(code_index, 2, '>>>', '<<<', ' … ', 12) AS snippet "
    .. "FROM code_index WHERE code_index MATCH ? AND root=? ORDER BY score DESC LIMIT ?",
    { fq, code_root(), n or 12 })
end

-- ---- sessions --------------------------------------------------------------
-- The id of a new conversation or agent: one more than the highest ever given.
-- A deleted one's id stays in retention_session_ids (lua/evidence_retention.lua),
-- because records elsewhere are keyed by it.
local NEXT_ID = "(SELECT MAX(COALESCE((SELECT MAX(id) FROM sessions),0),"
  .. "COALESCE((SELECT MAX(id) FROM retention_session_ids),0))+1)"

function M.sess_create(title, model, project)
  local p = proj_or_global(project)
  local r,why
  if p then
    r,why = bog.db:run(
      "INSERT INTO sessions(id,title,model,created,updated,messages,project) VALUES(" .. NEXT_ID .. ",?,?,?,?, '[]',?)",
      { title or "", model or "", now(), now(), p })
  else
    r,why = bog.db:run(
      "INSERT INTO sessions(id,title,model,created,updated,messages,project) VALUES(" .. NEXT_ID .. ",?,?,?,?, '[]',NULL)",
      { title or "", model or "", now(), now() })
  end
  assert(r,why or 'session_insert_failed')
  -- who started it (BTEAM-8): a separate statement so the id-allocating
  -- INSERTs above stay as they are
  bog.db:run("UPDATE sessions SET principal=NULLIF(?,'') WHERE id=?", { acting_principal(), r.rowid })
  fts_index_session(r.rowid, { title = title or "", messages = {} })
  return r.rowid
end

-- Move a chat into a project (or into global with no name). Retroactive by
-- design: you often only realise a conversation belonged to a body of work
-- after having it.
function M.sess_assign(id, project)
  local p = proj_or_global(project)
  local r
  if p then r = bog.db:run("UPDATE sessions SET project=?, updated=? WHERE id=?", { p, now(), id })
  else r = bog.db:run("UPDATE sessions SET project=NULL, updated=? WHERE id=?", { now(), id }) end
  return (r.changes or 0) > 0
end

-- Image bytes are not kept in the sessions table (BMUX-299): a transcript is
-- stored with references into the image store (lua/images.lua pack/unpack),
-- so a session with screenshots does not grow by megabytes per turn.
local function packed(messages)
  local okp, out = pcall(function() return require("images").pack(messages) end)
  return okp and out or messages
end
local function unpacked(messages)
  local oku, out = pcall(function() return require("images").unpack(messages) end)
  return oku and out or messages
end

function M.sess_save(id, title, model, messages)
  local ok, encoded = pcall(json.encode, packed(messages))
  if not ok then encoded = "[]" end
  local res = bog.db:run("UPDATE sessions SET title=?, model=?, updated=?, messages=? WHERE id=?",
    { title, model, now(), encoded, id })
  fts_index_session(id, { title = title, messages = ok and messages or {} })
  return res
end

function M.sess_load(id)
  local r = bog.db:query("SELECT id,title,model,messages,project FROM sessions WHERE id=?", { id })
  local s = r[1]
  if not s then return nil end
  local ok, msgs = pcall(json.decode, s.messages or "[]")
  s.messages = ok and unpacked(msgs) or {}
  return s
end

-- sess_exists(id) -> bool, without reading the transcript.
function M.sess_exists(id)
  return bog.db:query("SELECT 1 AS x FROM sessions WHERE id=?", { id })[1] ~= nil
end

-- sess_interrupted(rows) -> {[id] = reason}: which of these sessions were cut
-- off (BSWARM-41): their thread is marked interrupted (reason "shutdown" or
-- "crash"), or their transcript holds a tool call checkpointed as running
-- ("running"). One query each, by id; no transcript is decoded.
function M.sess_interrupted(rows)
  local out, ids = {}, {}
  for _, r in ipairs(rows or {}) do if r.id ~= nil then ids[#ids + 1] = r.id end end
  if #ids == 0 then return out end
  local marks = table.concat((function() local t = {} for i = 1, #ids do t[i] = "?" end return t end)(), ",")
  local okp, pend = pcall(function()
    return bog.db:query("SELECT id FROM sessions WHERE id IN (" .. marks
      .. ") AND messages LIKE '%\"pending\":true%'", ids)
  end)
  for _, r in ipairs(okp and pend or {}) do out[r.id] = "running" end
  local okt, th = pcall(function()
    return bog.db:query("SELECT session_id, meta FROM threads WHERE session_id IN (" .. marks
      .. ") AND meta LIKE '%\"interrupted\"%'", ids)
  end)
  for _, r in ipairs(okt and th or {}) do
    local okj, m = pcall(json.decode, r.meta or "")
    local i = okj and type(m) == "table" and type(m.interrupted) == "table" and m.interrupted
    if i then out[r.session_id] = tostring(i.reason or "interrupted") end
  end
  return out
end

-- Recent chats for a project: its own, then global's underneath -- the same
-- own-first rule memory follows, so the recents list matches what the agent
-- can actually see.
-- Move a chat between projects. nil/global clears the column (loose).
function M.sess_set_project(id, project)
  local p = proj_or_global(project)
  if p then
    return bog.db:run("UPDATE sessions SET project=? WHERE id=?", { p, id })
  end
  return bog.db:run("UPDATE sessions SET project=NULL WHERE id=?", { id })
end

-- One project's chats, no global fallback rows, for surfaces that group by
-- project: each chat appears once. nil/global means the loose chats.
function M.sess_list_in(project, limit)
  local p = proj_or_global(project)
  if p then
    return bog.db:query(
      "SELECT id,title,model,updated,project,principal FROM sessions WHERE project=? "
      .. "ORDER BY updated DESC, id DESC LIMIT ?", { p, limit or 20 })
  end
  return bog.db:query(
    "SELECT id,title,model,updated,project,principal FROM sessions WHERE project IS NULL "
    .. "ORDER BY updated DESC, id DESC LIMIT ?", { limit or 20 })
end

-- `project` omitted means the CURRENT project (its chats first, then the loose
-- global ones); pass "global" for the loose chats alone. Every caller -- the
-- studio and cTUI resume, --resume, completion, the control API -- asks for
-- "the recent chats" without naming a project, and treating that as global
-- meant "most recent" skipped every project chat: the studio resumed the one
-- global row on every launch and piled each new conversation into it.
function M.sess_list(limit, project)
  if project == nil then
    local okp, proj = pcall(require, "project")
    project = okp and proj.current() or nil
  end
  local p = proj_or_global(project)
  if p then
    return bog.db:query(
      "SELECT id,title,model,updated,project,principal FROM sessions "
      .. "WHERE (project=? OR project IS NULL) "
      .. "ORDER BY (project IS NULL), updated DESC, id DESC LIMIT ?", { p, limit or 20 })
  end
  return bog.db:query(
    "SELECT id,title,model,updated,project,principal FROM sessions WHERE project IS NULL "
    .. "ORDER BY updated DESC, id DESC LIMIT ?", { limit or 20 })
end

-- Remove session rows that hold nothing at all.
--
-- Sessions used to be created the moment a conversation was STARTED rather than
-- when it had content, so every launch, every `/new` and every service start
-- left a blank row behind. Those rows carry no title, no transcript and no
-- lineage: deleting one loses literally nothing, which is why this can run
-- unattended where a general "tidy up old sessions" could not.
--
-- The guards are what keep it safe. A row is only junk if it has no messages,
-- no title, no parent (so it is not an agent's thread) and is not marked
-- running (so it is not an agent mid-flight). Anything a person or an agent put
-- a single word into is left alone. Nor does it take a session a thread record
-- points at: a thread made before its first turn owns an empty session on
-- purpose, and deleting it would leave the thread pointing at nothing. Nor one
-- that started an agent, whose transcript would go with it. min_age_s leaves
-- the rows younger than that.
function M.prune_empty_sessions(min_age_s)
  if not bog.db then return 0 end
  local sql = "SELECT id FROM sessions WHERE (messages IS NULL OR messages = '[]') "
    .. "AND (title IS NULL OR title = '') AND parent_id IS NULL "
    .. "AND (status IS NULL OR status <> 'running') "
    .. "AND id NOT IN (SELECT session_id FROM threads WHERE session_id IS NOT NULL) "
    .. "AND id NOT IN (SELECT parent_id FROM sessions WHERE parent_id IS NOT NULL)"
  if min_age_s then sql = sql .. string.format(" AND COALESCE(updated, created, 0) <= %d", now() - min_age_s) end
  if #bog.db:query(sql .. " LIMIT 1") == 0 then return 0 end
  local gone = require("evidence_retention").delete_sessions(bog.db, function(db)
    local ids = {}
    for _, r in ipairs(db:query(sql)) do ids[#ids + 1] = r.id end
    return ids
  end)
  return gone and #gone.ids or 0
end

-- Full-text search over session titles and transcripts, best match first. Rows
-- come back in the exact shape sess_list returns (id, title, model, updated) so
-- the sidebar can render a hit identically to a recent and open it the same
-- way. Title is weighted above body via bm25; an empty or word-less query falls
-- through to plain recents. bm25() is smaller-is-better, hence ascending.
function M.sess_search(query, limit)
  if not query or query:match("^%s*$") then return M.sess_list(limit or 40) end
  local fq = fts_query(query)
  if not fq then return {} end
  return bog.db:query(
    "SELECT s.id AS id, s.title AS title, s.model AS model, s.updated AS updated "
    .. "FROM sessions_fts f JOIN sessions s ON s.id = f.rowid "
    .. "WHERE sessions_fts MATCH ? ORDER BY bm25(sessions_fts, 5.0, 1.0), s.updated DESC "
    .. "LIMIT ?",
    { fq, limit or 40 })
end

-- ---- threads / agents (a session row + swarm columns) ----------------------
-- owner_of(status) -> pid, host, started, mid, space | nil: the owner a
-- 'running' row records. Only 'running' claims an owner; every other status is
-- a resting state nobody has to be alive for. started guards against pid reuse
-- (the pid of a crashed owner may belong to an unrelated process by now); host,
-- mid and space say which machine (threadstore.same_machine).
local owner_cache
local function owner_of(status)
  if status ~= "running" then return nil end
  if not owner_cache then
    local TS = require("threadstore")
    local okp, pid = pcall(require("uv").os_getpid)
    if not okp then return nil end
    owner_cache = { pid = pid, host = TS.hostname(), started = TS.pid_started(pid),
      mid = TS.machine_id(), space = TS.pid_space() }
  end
  local o = owner_cache
  return o.pid, o.host, o.started, o.mid, o.space
end

-- owner_dead(pid, started) -> bool: an owner on this machine is gone, or its
-- pid now names a different process (its start token changed).
local function owner_dead(pid, started)
  local TS = require("threadstore")
  if not TS.pid_alive(pid) then return true end
  if started and started ~= "" then
    local now_tok = TS.pid_started(pid)
    if now_tok and now_tok ~= started then return true end
  end
  return false
end

-- reap_orphans() -> n, ids: sessions marked 'running' by a process on this
-- machine that no longer runs become 'interrupted' (+ interrupted_at), so
-- thread_list stops showing them as live (BSWARM-39). Left alone: rows this
-- process owns, rows whose owner still runs, rows owned on another machine (it
-- cannot be probed from here; a container that shares this one's name or
-- machine id is another), rows with no recorded owner (written before
-- owners were kept: nothing proves them dead), and every status other than
-- 'running' ('waiting', 'idle', 'done', ...). The UPDATE re-checks status and
-- owner, so a row a live process re-claimed meanwhile is not touched.
function M.reap_orphans()
  if not bog.db then return 0, {} end
  local me = owner_of("running")
  if not me then return 0, {} end
  local TS = require("threadstore")
  local rows = bog.db:query("SELECT id,owner_pid,owner_host,owner_started,owner_mid,owner_space FROM sessions "
    .. "WHERE status='running' AND owner_host IS NOT NULL AND owner_pid IS NOT NULL")
  local ids = {}
  for _, r in ipairs(rows) do
    if r.owner_pid ~= me and TS.here(r) and owner_dead(r.owner_pid, r.owner_started) then
      local res = bog.db:run("UPDATE sessions SET status='interrupted', interrupted_at=?, updated=? "
        .. "WHERE id=? AND status='running' AND owner_pid=? AND owner_host=?",
        { now(), now(), r.id, r.owner_pid, r.owner_host })
      if res and res.changes and res.changes > 0 then ids[#ids + 1] = r.id end
    end
  end
  return #ids, ids
end

-- session_owner(sid) -> {pid, host, why} | nil: another live process is
-- driving this session, so a second driver (a TUI opened with --resume on
-- it) would interleave turns on one transcript (BSTUD-87). Two ways it can
-- be held: a thread record on the session holds a live lease (a serve has it
-- bound), or the session row is 'running' under a live owner. This process's
-- own hold does not count; an owner on another machine counts only through a
-- lease, which expires.
function M.session_owner(sid)
  sid = math.tointeger(tonumber(sid))
  if not (sid and bog.db) then return nil end
  local me = owner_of("running")
  local TS = require("threadstore")
  local okt, trows = pcall(function()
    return bog.db:query("SELECT id FROM threads WHERE session_id=?", { sid })
  end)
  for _, t in ipairs(okt and trows or {}) do
    local o = TS.lease_other(t.id, me)
    if o then
      return { pid = o.owner_pid, host = o.owner_host, thread = t.id,
        why = string.format("thread %s is held by pid %s on %s", t.id, tostring(o.owner_pid), tostring(o.owner_host)) }
    end
  end
  local s = bog.db:query("SELECT status,owner_pid,owner_host,owner_started,owner_mid,owner_space "
    .. "FROM sessions WHERE id=?", { sid })[1]
  if s and s.status == "running" and s.owner_pid and s.owner_pid ~= me and TS.here(s)
      and not owner_dead(s.owner_pid, s.owner_started) then
    return { pid = s.owner_pid, host = s.owner_host,
      why = string.format("session %d is running in pid %s", sid, tostring(s.owner_pid)) }
  end
  return nil
end

-- sess_delete(id) -> {ids, counts, changes} | nil, why
-- Deletes a conversation with its agents and every record made from them, in
-- one transaction. Which tables that is, and what stays, is the list in
-- lua/evidence_retention.lua. Refused while one of them is at work: it would
-- go on without its transcript.
function M.sess_delete(id)
  id = math.tointeger(tonumber(id))
  if not id then return nil, "a session id is a number" end
  local R = require("evidence_retention")
  local gone, why = R.delete_sessions(bog.db, function(db)
    local me = owner_of("running")
    for _, sid in ipairs(R.session_tree(db, { id })) do
      local other = M.session_owner(sid)
      if other then return nil, other.why end
      local s = db:query("SELECT status,owner_pid,owner_host,owner_mid,owner_space FROM sessions WHERE id=?", { sid })[1]
      if s.status == "running" and s.owner_pid ~= nil and s.owner_pid == me and require("threadstore").here(s) then
        return nil, string.format("agent %d is still at work; stop it first", sid)
      end
    end
    return { id }
  end)
  if not gone then return nil, why end
  gone.changes = #gone.ids
  return gone
end

-- The principal of an agent's session (BTEAM-8): opts.principal, else a named
-- agent (spec.agent) becomes agent:<name>, answered for by whoever started its
-- parent; an unnamed child works as its parent's principal; a root as the
-- acting one. '' when nothing can be told.
function M.agent_principal(opts)
  local ok, id = pcall(function()
    local P = require("principals")
    if opts.principal then return P.normalize(opts.principal) end
    local parent = opts.parent_id and P.of_session(opts.parent_id) or nil
    local spec = type(opts.spec) == "table" and opts.spec or {}
    if type(spec.agent) == "string" and spec.agent ~= "" then
      local sponsor = parent
      if P.kind_of(sponsor) ~= "human" then sponsor = parent and P.sponsor_of(parent) or nil end
      return P.agent(spec.agent, sponsor)
    end
    return parent or P.acting()
  end)
  return ok and type(id) == "string" and id or ""
end

-- opts: { parent_id?, title?, model?, spec? (table), status?, principal? }
function M.thread_create(opts)
  opts = opts or {}
  local scope=opts.project or require('project').current()
  if opts.parent_id then
    local parent=assert(bog.db:query('SELECT project FROM sessions WHERE id=?',{opts.parent_id}))[1]
    assert(parent,'retention_parent_unavailable')
    local inherited=parent.project or M.GLOBAL
    assert(not opts.project or opts.project==inherited,'retention_scope_mismatch')
    scope=inherited
  end
  local status = opts.status or "running"
  local pid, host, started, mid, space = owner_of(status)
  -- an agent that may not act is not started
  local principal = M.agent_principal(opts)
  local refused = principal ~= "" and require("principals").refused(principal)
  if refused then error(refused, 0) end
  local r = assert(bog.db:run(
    "INSERT INTO sessions(id,title,model,created,updated,messages,parent_id,status,subscriptions,spec,project,"
    .. "owner_pid,owner_host,owner_started,owner_mid,owner_space) "
    .. "VALUES(" .. NEXT_ID .. ",?,?,?,?, '[]', NULLIF(?,0), ?, '[]', NULLIF(?,''),NULLIF(?, 'global'),NULLIF(?,-1),NULLIF(?,''),NULLIF(?,''),NULLIF(?,''),NULLIF(?,''))",
    { opts.title or '', opts.model or '', now(), now(), opts.parent_id or 0,
      status, opts.spec and json.encode(opts.spec) or '',scope or 'global', pid or -1, host or '', started or '',
      mid or '', space or '' }))
  bog.db:run("UPDATE sessions SET principal=NULLIF(?,'') WHERE id=?",
    { principal, r.rowid })
  fts_index_session(r.rowid, { title = opts.title or "", messages = {} })
  return r.rowid
end

-- fields: any of title, model, status, messages(table), subscriptions(table), spec(table)
function M.thread_save(id, fields)
  local sets, vals = {}, {}
  local function put(col, v) sets[#sets + 1] = col .. "=?"; vals[#vals + 1] = v end
  if fields.title ~= nil then put("title", fields.title) end
  if fields.model ~= nil then put("model", fields.model) end
  if fields.status ~= nil then
    put("status", fields.status)
    if fields.status == "running" then
      -- '' and -1 stand in for an unknown value: a nil would end vals early
      local pid, host, started, mid, space = owner_of("running")
      sets[#sets + 1] = "owner_pid=NULLIF(?,-1)"; vals[#vals + 1] = pid or -1
      sets[#sets + 1] = "owner_host=NULLIF(?,'')"; vals[#vals + 1] = host or ""
      sets[#sets + 1] = "owner_started=NULLIF(?,'')"; vals[#vals + 1] = started or ""
      sets[#sets + 1] = "owner_mid=NULLIF(?,'')"; vals[#vals + 1] = mid or ""
      sets[#sets + 1] = "owner_space=NULLIF(?,'')"; vals[#vals + 1] = space or ""
    end
  end
  if fields.messages ~= nil then
    local ok, enc = pcall(json.encode, packed(fields.messages))
    put("messages", ok and enc or "[]")
  end
  if fields.subscriptions ~= nil then put("subscriptions", json.encode(fields.subscriptions)) end
  if fields.spec ~= nil then put("spec", json.encode(fields.spec)) end
  put("updated", now())
  vals[#vals + 1] = id
  local res = bog.db:run("UPDATE sessions SET " .. table.concat(sets, ", ") .. " WHERE id=?", vals)
  -- The index holds title + body: a status/spec/subscription update changes
  -- neither, so it no longer re-reads and re-decodes the transcript.
  if fields.messages ~= nil then
    fts_index_session(id, { title = fields.title, messages = fields.messages })
  elseif fields.title ~= nil then
    fts_index_session(id)
  end
  return res
end

local function decode_or(s, default)
  if not s or s == "" then return default end
  local ok, v = pcall(json.decode, s)
  return ok and v or default
end

function M.thread_load(id)
  local r = bog.db:query(
    "SELECT id,title,model,parent_id,status,messages,subscriptions,spec FROM sessions WHERE id=?", { id })
  local t = r[1]
  if not t then return nil end
  t.messages = unpacked(decode_or(t.messages, {}))
  t.subscriptions = decode_or(t.subscriptions, {})
  t.spec = decode_or(t.spec, nil)
  return t
end

-- Live (non-terminal) threads, or all with include_done.
function M.thread_list(include_done)
  local sql = "SELECT id,title,model,parent_id,status,updated FROM sessions WHERE status IS NOT NULL"
  -- waiting: suspended on a waitpoint (lua/waitpoint.lua), still live
  if not include_done then sql = sql .. " AND status IN ('running','idle','waiting')" end
  return bog.db:query(sql .. " ORDER BY id")
end

function M.thread_set_status(id, status)
  if status == "running" then return M.thread_save(id, { status = status }) end
  return bog.db:run("UPDATE sessions SET status=?, updated=? WHERE id=?", { status, now(), id })
end

-- thread_claim(id, status) -> bool: this process takes over a thread at rest in
-- `status`. One statement, so of two processes that resume the same thread at
-- once one gets it and the other is told it did not.
function M.thread_claim(id, status)
  local pid, host, started, mid, space = owner_of("running")
  local r = bog.db:run("UPDATE sessions SET status='running', updated=?, owner_pid=NULLIF(?,-1), "
    .. "owner_host=NULLIF(?,''), owner_started=NULLIF(?,''), owner_mid=NULLIF(?,''), owner_space=NULLIF(?,'') "
    .. "WHERE id=? AND COALESCE(status,'')=? AND (status IS NOT 'running' OR owner_pid IS NULL)",
    { now(), pid or -1, host or "", started or "", mid or "", space or "", id, status or "" })
  return r ~= nil and r.changes == 1
end

-- The newest coordinator of this project whose swarm did not finish: it was cut
-- off (reap_orphans marks it) or its own turn failed (swarmmode does). -> id | nil
function M.swarm_unfinished(project)
  local p = proj_or_global(project or require("project").current())
  local r = bog.db:query("SELECT id FROM sessions WHERE parent_id IS NULL "
    .. "AND status IN ('interrupted','error') AND messages<>'[]' "
    .. "AND CASE WHEN json_valid(spec) THEN json_extract(spec,'$.agent')='coordinator' END "
    .. "AND COALESCE(project,'')=? "
    .. "ORDER BY updated DESC, id DESC LIMIT 1", { p or "" })[1]
  return r and r.id
end

-- A thread's children, oldest first, without their transcripts.
function M.thread_children(id)
  return bog.db:query("SELECT id,title,status FROM sessions WHERE parent_id=? ORDER BY id", { id })
end

-- ---- credentials -----------------------------------------------------------
-- Deliberately NOT here. Credentials live in src/lauth.c, in their own 0600
-- file, precisely so they are not in this database -- the `sql` tool can read
-- every table in it, and a model dumping kv contents into its context is the
-- leak that actually happens. See src/lauth.c for what that does and does not
-- protect against.

-- ---- tool provenance + usage (paper §17, §24) ------------------------------
function M.tool_record(name, scope, project, meta)
  meta = meta or {}
  return bog.db:run(
    "INSERT INTO tools(name,scope,project,created,created_session,version,git_rev) "
    .. "VALUES(?,?,?,?,?,?,?) ON CONFLICT(name,scope,project) DO UPDATE SET "
    -- Re-defining a tool keeps its call history: the counts describe the
    -- *procedure*, and losing them on every edit would defeat the measurement.
    .. "created=excluded.created, created_session=excluded.created_session, "
    .. "version=excluded.version, git_rev=excluded.git_rev",
    { name, scope, project or "", now(), meta.session_id, meta.version, meta.git_rev })
end

function M.tool_used(name, scope, project, ms, failed)
  return bog.db:run(
    "UPDATE tools SET calls=calls+1, failures=failures+?, last_used=?, total_ms=total_ms+? "
    .. "WHERE name=? AND scope=? AND project=?",
    { failed and 1 or 0, now(), math.floor(ms or 0), name, scope, project or "" })
end

function M.tool_stats(project)
  return bog.db:query(
    "SELECT name,scope,project,created,created_session,version,calls,failures,"
    .. "last_used,total_ms,git_rev FROM tools "
    .. "WHERE project='' OR project=? ORDER BY calls DESC, name", { project or "" })
end

function M.tool_forget(name, scope, project)
  return bog.db:run("DELETE FROM tools WHERE name=? AND scope=? AND project=?",
    { name, scope, project or "" })
end

-- ---- journal (read side; the C bus writes) ---------------------------------
-- Journal writes are asynchronous: src/lswarm.c hands rows to the writer
-- thread in src/jwriter.c, which batches them into one transaction. That makes
-- the table eventually-consistent for readers, so every read-back below has to
-- drain the ring first or it can miss rows that have already been "sent".
-- swarm.redeliver() does the same internally for the same reason.
local function flush_journal()
  if swarm and swarm.flush then swarm.flush() end
end

function M.journal_list(limit)
  flush_journal()
  return bog.db:query(
    "SELECT j.id,j.ts,j.from_id,j.to_id,j.topic,j.kind,j.payload,j.processed_at,s.principal "
    .. "FROM journal j LEFT JOIN sessions s ON s.id=j.from_id ORDER BY j.ts DESC, j.id DESC LIMIT ?",
    { limit or 50 })
end

function M.journal_for(id, limit)
  flush_journal()
  return bog.db:query(
    "SELECT j.id,j.ts,j.from_id,j.to_id,j.topic,j.kind,j.payload,j.processed_at,s.principal "
    .. "FROM journal j LEFT JOIN sessions s ON s.id=j.from_id "
    .. "WHERE j.from_id=? OR j.to_id=? ORDER BY j.ts DESC, j.id DESC LIMIT ?", { id, id, limit or 50 })
end

-- ---- records (the append-only envelope: telemetry spans + decisions) --------
-- Written synchronously via the normal connection (unlike the bus journal, which
-- the C writer thread owns). Callers aggregate to turn/tool boundaries, so the
-- write rate is low and a per-event INSERT never hammers the store.
function M.record_append(kind, f)
  f = f or {}
  -- No interior nils in the params array: a nil hole makes Lua's `#` (and so the
  -- C binder's luaL_len) miscount and bind the row wrong. Absent parent_id -> 0
  -- ("no parent"), absent payload -> "" -- a dense 6-element array binds cleanly.
  -- principal (BTEAM-8): the caller's, else the producing agent session's,
  -- else whoever is acting -- so a permission decision names who it was for.
  return bog.db:run(
    "INSERT INTO records(ts,run_id,agent_id,parent_id,kind,payload,principal) VALUES(?,?,?,?,?,?,"
    .. "COALESCE(NULLIF(?,''),(SELECT principal FROM sessions WHERE id=?),NULLIF(?,'')))",
    { now(), f.run_id or 0, f.agent_id or 0, f.parent_id or 0, kind,
      f.payload ~= nil and json.encode(f.payload) or "",
      f.principal or "", tonumber(f.agent_id) or 0, acting_principal() })
end

function M.records_for(run_id, limit)
  return bog.db:query("SELECT id,ts,run_id,agent_id,parent_id,kind,payload,principal FROM records "
    .. "WHERE run_id=? ORDER BY id LIMIT ?", { run_id, limit or 100000 })
end

function M.records_recent(limit)
  return bog.db:query("SELECT id,ts,run_id,agent_id,parent_id,kind,payload,principal FROM records "
    .. "ORDER BY id DESC LIMIT ?", { limit or 200 })
end

return M
