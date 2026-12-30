-- tracker_sync.lua -- keep a native project and the same project on another
-- tracker in step after the one-shot import (BPROJ-28).
--
--   tracker{ noun = "sync", project = "KEY" [, prefer = "native"|"peer"] [, dry_run = true] }
--   tracker{ noun = "sync", project = "KEY", every = 600 | "off" }   -- automatic
--   tracker{ noun = "sync", scheduled = true }                        -- list them
--
-- The peer is LLM Station's tracker over ZMQ (`peer=station`, or the station
-- backend selected and no `server=`; see M.station_peer), or the MCP server
-- the `mcp` backend names (/tracker backend mcp <server>, or `server=` for
-- this call): ai-grind's devtools-mcp tracker or
-- any server speaking the same tracker_<noun> family. For an MCP peer: Its rows are read from
-- what it prints (tracker_query's tasks, criteria, deps and commits tables,
-- project list); its writes go through tracker_status, tracker_task,
-- tracker_criteria, tracker_tag, tracker_deps and tracker_commits. The peer's
-- database is never opened: it carries its own change capture (triggers that
-- need functions only its own process has), so a write that bypassed its
-- tools would either fail or never reach that peer's peers.
--
-- A three-way merge per field. trk_sync_base holds, per peer, the last value
-- both sides agreed on. A field changed on one side only is copied to the
-- other; changed on both to the same value is agreement; changed on both to
-- different values is a CONFLICT -- reported, nothing written, base kept, so
-- it is reported again until someone picks: `prefer=native|peer` takes that
-- side for every conflict in the run. With no base yet (a task's first sync)
-- equal values become the base and unequal ones are conflicts, since nothing
-- says which side is newer.
--
-- Tags and dependencies are sets and merge per element against the base set:
-- added on one side is added on the other, removed on one side (it was in the
-- base) is removed on the other. Element-wise adds and removes commute, so a
-- set never conflicts. Commit links only accumulate (neither tracker unlinks),
-- so they are a union, matched by hash prefix since either side may hold an
-- abbreviated hash.
--
-- Deletions. A ticket or criterion that is gone from one side but has a base
-- was deleted there. It is deleted on the other side only when that side has
-- not changed it since the base; otherwise the edit wins and it is reported.
-- The peer has no ticket delete, so a ticket deleted here is cancelled there.
--
-- Same key, two tickets. Both sides hand out keys, so between syncs each can
-- make its own KEY-N. Such a pair has no base, and the peer prints when each
-- ticket was made: an imported ticket keeps the peer's creation time to the
-- second, so a pair whose creation times differ is two tickets. The native
-- one moves to a key neither side has handed out and both are kept.
--
-- Each write lands on the other side first and the base moves only after it
-- succeeded, so a sync cut off half way leaves both sides agreeing with a
-- stale base, which the next run sees as agreement. A write the other side
-- refuses (a strict close gate, a status the peer does not have, a dependency
-- cycle) is reported and leaves the base alone, so it is retried.
--
-- Sibling order (task move before=) is one value per parent, merged after
-- the tickets themselves; see M.sync_order. Comments are not synced: none of
-- the three trackers stores any (a GitHub close comment goes to the issue).
--
-- A result taken from the peer is stamped source=peer: it was proven, if at
-- all, somewhere else, so a strict close here does not believe it.
local tc = require("tracker_core")
local src = require("tracker_source")
local M = {}

M.FIELDS = { "status", "title", "priority", "description", "parent" }
M.MAX_LINES = 60
M.PAGE = 200
M.MAX_ROWS = 5000
-- Creation times closer than this are the same moment: the import copies the
-- peer's time truncated to the second.
M.SAME_TICKET_SECS = 2
M.AUTO_KEY = "config.tracker.sync_auto"
M.MIN_EVERY = 30

local function db() return bog.db end
local function q(sql, p) return db():query(sql, p or {}) or {} end
local function one(sql, p) return q(sql, p)[1] end
local function run(sql, p) return db():run(sql, p or {}) end
local function err(m) return "Error: " .. m end
local function truthy(v) return v == true or v == "true" or v == "1" or v == 1 end
local function iso(s) return s and s ~= "" and require("tracker_import").iso_to_epoch(s) or nil end

function M.ensure_schema()
  tc.ensure_schema()
  run([[CREATE TABLE IF NOT EXISTS trk_sync_base (
          peer TEXT NOT NULL, key TEXT NOT NULL, field TEXT NOT NULL, value TEXT NOT NULL,
          PRIMARY KEY (peer, key, field))]])
end

local function base_get(peer, key, field)
  local r = one("SELECT value FROM trk_sync_base WHERE peer = ? AND key = ? AND field = ?", { peer, key, field })
  return r and r.value or nil
end
local function base_set(peer, key, field, value)
  run("INSERT OR REPLACE INTO trk_sync_base(peer, key, field, value) VALUES(?,?,?,?)",
    { peer, key, field, tostring(value or "") })
end
local function base_del(peer, key, field)
  if field then run("DELETE FROM trk_sync_base WHERE peer = ? AND key = ? AND field = ?", { peer, key, field })
  else run("DELETE FROM trk_sync_base WHERE peer = ? AND key = ?", { peer, key }) end
end

local function split(s, sep)
  local out = {}
  for raw in tostring(s or ""):gmatch("[^" .. sep .. "]+") do
    local x = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if x ~= "" then out[#out + 1] = x end
  end
  return out
end
local function set_of(list) local s = {}; for _, x in ipairs(list or {}) do s[x] = true end; return s end
local function joined(set)
  local l = {}
  for x in pairs(set) do l[#l + 1] = x end
  table.sort(l)
  return table.concat(l, "\n")
end

-- ---- the peer: an MCP tracker server --------------------------------------------------
-- Every call is fresh (tracker_source caches for its views; a merge against a
-- stale read would undo the change it missed).
function M.mcp_peer(server)
  server = (server and server ~= "") and server or tc.mcp_server()
  if not server then return nil, "no peer: set one with /tracker backend mcp <server>, or pass server=" end
  local P = { id = "mcp:" .. server, server = server }
  local function call(tool, args)
    local saved = tc.mcp_server
    -- mcp_tool reads the configured server; point it at this one for the call
    tc.mcp_server = function() return server end
    local okc, out, why = pcall(tc.mcp_tool, tool, args)
    tc.mcp_server = saved
    if not okc then return nil, tostring(out) end
    if not out then return nil, why end
    if out:find("^Error:") then return nil, (out:gsub("^Error:%s*", "")) end
    return out
  end
  P.call = call
  local function rows(view, project)
    local out, offset = {}, 0
    while true do
      local text, why = call("tracker_query", { view = view, project = project, limit = M.PAGE, offset = offset })
      if not text then return nil, why end
      local page, total = src.parse_table(text)
      for _, r in ipairs(page) do out[#out + 1] = r end
      offset = offset + #page
      if #page == 0 or not total or offset >= total or offset >= M.MAX_ROWS then break end
    end
    return out
  end
  function P.has_project(project)
    local text, why = call("tracker_project", { action = "list" })
    if not text then return nil, why end
    for _, p in ipairs(src.parse_projects(text)) do
      if p.key == project then return true, p.next end
    end
    return false
  end
  function P.tasks(project)
    local r, why = rows("tasks", project)
    if not r then return nil, why end
    local out = {}
    for _, t in ipairs(r) do
      if t.key and t.key ~= "" and (t.project == nil or t.project == "" or t.project == project) then
        out[#out + 1] = { key = t.key, parent = t.parent or "", kind = t.kind,
                          status = t.status, priority = tostring(tonumber(t.priority) or 3),
                          title = t.title or "", description = t.description or "",
                          tags = split(t.tags, ","), created = iso(t.created_at) }
      end
    end
    return out
  end
  function P.criteria(project)
    local r, why = rows("criteria", project)
    if not r then return nil, why end
    local by = {}
    for _, c in ipairs(r) do
      local key = c.task or c.key
      if key and key ~= "" then
        by[key] = by[key] or {}
        table.insert(by[key], { id = tonumber(c.id), text = c.text or "", test_ref = c.test_ref or "",
                                result = c.last_result or "" })
      end
    end
    return by
  end
  function P.deps(project)
    local r, why = rows("deps", project)
    if not r then return nil, why end
    local by = {}
    for _, d in ipairs(r) do
      if d.task and d.task ~= "" and d.depends_on and d.depends_on ~= "" then
        by[d.task] = by[d.task] or {}
        table.insert(by[d.task], d.depends_on)
      end
    end
    return by
  end
  function P.commits(project)
    local r, why = rows("commits", project)
    if not r then return nil, why end
    local by = {}
    for _, c in ipairs(r) do
      if c.task and c.task ~= "" and c.commit and c.commit ~= "" then
        by[c.task] = by[c.task] or {}
        table.insert(by[c.task], { hash = c.commit, repo = c.repo or "", message = c.message or "" })
      end
    end
    return by
  end
  function P.set(key, field, value)
    if field == "status" then return call("tracker_status", { key = key, status = value }) end
    if field == "parent" then
      if value == "" then return call("tracker_task", { action = "move", key = key, to_root = true }) end
      return call("tracker_task", { action = "move", key = key, parent = value })
    end
    local a = { action = "update", key = key }
    a[field] = field == "priority" and tonumber(value) or value
    return call("tracker_task", a)
  end
  function P.move_before(key, before)
    return call("tracker_task", { action = "move", key = key, before = before })
  end
  function P.record(id, result)
    return call("tracker_criteria", { action = "record", criterion_id = id, result = result })
  end
  function P.add_criterion(key, text, test_ref)
    local out, why = call("tracker_criteria", { action = "add", key = key, text = text,
                                                test_ref = test_ref ~= "" and test_ref or nil })
    if not out then return nil, why end
    return tonumber(out:match("#(%d+)")) or true
  end
  function P.remove_criterion(id)
    return call("tracker_criteria", { action = "remove", criterion_id = id })
  end
  function P.tag(key, tag, on)
    return call("tracker_tag", { action = on and "add" or "remove", key = key, tag = tag })
  end
  function P.dep(key, on_key, on)
    return call("tracker_deps", { action = on and "add" or "remove", key = key, depends_on = on_key })
  end
  function P.link(key, c)
    return call("tracker_commits", { action = "link", key = key, repo = c.repo, commit = c.hash,
                                     message = c.message or "" })
  end
  function P.create(project, t, parent)
    local out, why = call("tracker_task", { action = "create", project = project, title = t.title,
      kind = t.kind, priority = t.priority, description = t.description ~= "" and t.description or nil,
      parent = parent })
    if not out then return nil, why end
    return out:match("`([%w]+%-%d+)`")
  end
  return P
end

-- ---- the peer: LLM Station's tracker over ZMQ ------------------------------------------
-- Station serves one `tracker` tool (noun + action, the vocabulary this tool
-- shares) and prints markdown lists, not tables. Its list views leave fields
-- out: `query view=tasks` has no description, parent or tags and stops at 200
-- rows with no offset. So the peer reads `query view=tree` (every key, its
-- status and its parent, unbounded) and then `task get` and `criteria list`
-- per ticket, which between them print every field the merge needs. Station
-- prints no creation time, so a same-key pair is never split against it: it
-- goes through the ordinary first-sync rule (unequal fields are conflicts).
-- Commit hashes come back cut to 10 characters, which the prefix match takes.
--
-- `call(params) -> text | nil, why` is injectable for tests; by default it is
-- tracker_core.station, the same pass-through the station backend uses, so a
-- link that is down is an error and never a silent empty peer.
local function station_call_default(p)
  local out = tc.station(p)
  if type(out) ~= "string" then return nil, "no reply" end
  if out:find("^Error:") then return nil, (out:gsub("^Error:%s*", "")) end
  return out
end

local function lines_of(text)
  local out = {}
  for l in (tostring(text) .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
  return out
end

-- The sections `task get` prints after the description, each opened by a
-- blank line except "depends on:", which follows the line before it.
local function get_header(l)
  return l ~= nil and (l:match("^%*%*Children %(%d+%):%*%*$") or l == "**Criteria:**"
    or l == "**Commits:**" or l:match("^tags: ")) ~= nil
end

-- Parse Station's `task get`. Exposed for tests.
function M.parse_station_task(text)
  local L = lines_of(text)
  local key, title = (L[1] or ""):match("^%*%*`([%w]+%-%d+)` (.-)%*%*$")
  if not key then return nil end
  local status = (L[2] or ""):match("^status: ([%w_]+)")
  local kind = (L[2] or ""):match("kind: ([%w_]+)")
  local prio = (L[2] or ""):match("priority: (%-?%d+)")
  local t = { key = key, title = title, status = status, kind = kind, priority = tostring(tonumber(prio) or 3),
              description = "", tags = {}, deps = {}, commits = {} }
  local i = 3
  if L[i] and L[i]:match("^recipe: ") then i = i + 1 end
  -- where the description stops: a blank line opening a section, or a
  -- "depends on:" line with nothing after it but the commits section
  local function deps_tail(j)
    if not L[j]:match("^depends on: ") then return false end
    for k = j + 1, #L do
      if L[k] == "**Commits:**" then return L[k - 1] == "" end
      if L[k] ~= "" then return false end
    end
    return true
  end
  local stop = #L + 1
  if L[i] == "" and not get_header(L[i + 1]) then
    local j = i + 1
    while j <= #L do
      if (L[j] == "" and get_header(L[j + 1])) or deps_tail(j) then break end
      j = j + 1
    end
    local d = {}
    for k = i + 1, j - 1 do d[#d + 1] = L[k] end
    t.description = (table.concat(d, "\n"):gsub("\n+$", ""))
    stop = j
  else
    stop = i
  end
  local section
  for k = stop, #L do
    local l = L[k]
    if l == "**Commits:**" then section = "commits"
    elseif l == "**Criteria:**" or l:match("^%*%*Children ") then section = "skip"
    elseif l:match("^tags: ") then t.tags = split(l:sub(7), ","); section = nil
    elseif l:match("^depends on: ") then t.deps = split(l:sub(13), ","); section = nil
    elseif section == "commits" then
      local h, msg = l:match("^%- (%x+)%s?(.*)$")
      if h then t.commits[#t.commits + 1] = { hash = h, repo = "", message = msg or "" } end
    end
  end
  return t
end

-- Parse Station's `criteria list`. Exposed for tests.
function M.parse_station_criteria(text)
  local out = {}
  for _, l in ipairs(lines_of(text)) do
    local mark, id, rest = l:match("^%[(.)%] #(%d+) (.*)$")
    if mark then
      local txt, ref = rest, ""
      if rest:sub(-11) == " (unlinked)" then txt = rest:sub(1, -12)
      else
        -- the test ref follows the LAST arrow; criterion text may hold one
        local a, b = rest:find(".* → ")
        if a then txt, ref = rest:sub(1, b - #" → "), rest:sub(b + 1) end
      end
      out[#out + 1] = { id = tonumber(id), text = txt, test_ref = ref,
                        result = mark == "x" and "pass" or (mark == "!" and "fail" or "") }
    end
  end
  return out
end

function M.station_peer(call)
  call = call or station_call_default
  local P = { id = "station" }
  P.call = call
  local loaded, cache = nil, nil
  local function load(project)
    if loaded == project then return cache end
    local tree, why = call({ noun = "query", view = "tree", project = project })
    if not tree then return nil, why end
    local tasks, crit, deps, commits, stack = {}, {}, {}, {}, {}
    for _, l in ipairs(lines_of(tree)) do
      local ind, key = l:match("^(%s*)%- `([%w]+%-%d+)` %[")
      if key then
        local depth = #ind // 2
        stack[depth + 1] = key
        for k = depth + 2, #stack do stack[k] = nil end
        local text, e = call({ noun = "task", action = "get", key = key })
        if not text then return nil, e end
        local t = M.parse_station_task(text)
        if not t then return nil, "unreadable task " .. key end
        t.parent = depth > 0 and stack[depth] or ""
        local ctext, e2 = call({ noun = "criteria", action = "list", key = key })
        if not ctext then return nil, e2 end
        tasks[#tasks + 1] = t
        crit[key] = M.parse_station_criteria(ctext)
        if #t.deps > 0 then deps[key] = t.deps end
        if #t.commits > 0 then commits[key] = t.commits end
      end
    end
    loaded, cache = project, { tasks = tasks, crit = crit, deps = deps, commits = commits }
    return cache
  end
  local function part(name)
    return function(project)
      local c, why = load(project)
      if not c then return nil, why end
      return c[name]
    end
  end
  P.tasks, P.criteria, P.deps, P.commits = part("tasks"), part("crit"), part("deps"), part("commits")
  function P.has_project(project)
    local text, why = call({ noun = "project", action = "list" })
    if not text then return nil, why end
    for _, l in ipairs(lines_of(text)) do
      local k, nx = l:match("^%- `([%w]+)` .-next=`([%w]+%-%d+)`")
      if k == project then return true, nx end
    end
    return false
  end
  -- every write changes what load() read
  local function w(p) loaded = nil; return call(p) end
  function P.set(key, field, value)
    if field == "status" then return w({ noun = "status", key = key, status = value }) end
    if field == "parent" then
      if value == "" then return w({ noun = "task", action = "move", key = key, to_root = "true" }) end
      return w({ noun = "task", action = "move", key = key, parent = value })
    end
    local p = { noun = "task", action = "update", key = key }
    p[field] = field == "priority" and math.tointeger(tonumber(value)) or value
    return w(p)
  end
  function P.move_before(key, before) return w({ noun = "task", action = "move", key = key, before = before }) end
  function P.record(id, result)
    return w({ noun = "criteria", action = "record", criterion_id = id, result = result })
  end
  function P.add_criterion(key, text, test_ref)
    local p = { noun = "criteria", action = "add", key = key, text = text }
    if test_ref and test_ref ~= "" then p.test_ref = test_ref end
    local out, why = w(p)
    if not out then return nil, why end
    return tonumber(out:match("#(%d+)")) or true
  end
  function P.remove_criterion(id) return w({ noun = "criteria", action = "remove", criterion_id = id }) end
  function P.tag(key, tag, on) return w({ noun = "tag", action = on and "add" or "remove", key = key, tag = tag }) end
  function P.dep(key, on_key, on)
    return w({ noun = "deps", action = on and "add" or "remove", key = key, depends_on = on_key })
  end
  function P.link(key, c)
    return w({ noun = "commits", action = "link", key = key, commit = c.hash, repo = c.repo or "",
               message = c.message or "" })
  end
  function P.create(project, t, parent)
    local p = { noun = "task", action = "create", project = project, title = t.title, kind = t.kind,
                priority = math.tointeger(tonumber(t.priority)) or 3 }
    if t.description and t.description ~= "" then p.description = t.description end
    if parent then p.parent = parent end
    local out, why = w(p)
    if not out then return nil, why end
    return out:match("`([%w]+%-%d+)`")
  end
  return P
end

-- Which peer a sync or a schedule talks to: `peer=station`, or with no
-- `server=` given and the station backend selected, LLM Station; otherwise
-- the MCP server.
local function wants_station(a)
  if a.peer ~= nil and a.peer ~= "" then return a.peer == "station" end
  return (a.server == nil or a.server == "") and tc.backend() == "station"
end
M.wants_station = wants_station

-- ---- the native side -------------------------------------------------------------------
local function native_tasks(project)
  local out = {}
  for _, t in ipairs(q([[SELECT t.*, p.key AS parent_key FROM trk_tasks t LEFT JOIN trk_tasks p ON p.id = t.parent_id
                         WHERE t.project = ? ORDER BY t.seq]], { project })) do
    local tags, deps = {}, {}
    for _, g in ipairs(q("SELECT tag FROM trk_tags WHERE task_id = ?", { t.id })) do tags[#tags + 1] = g.tag end
    for _, d in ipairs(q([[SELECT x.key FROM trk_deps d JOIN trk_tasks x ON x.id = d.depends_on
                           WHERE d.task_id = ?]], { t.id })) do deps[#deps + 1] = d.key end
    out[#out + 1] = { id = t.id, key = t.key, parent = t.parent_key or "", kind = t.kind, status = t.status,
                      priority = tostring(t.priority), title = t.title, description = t.description or "",
                      seq = t.seq, depth = t.depth, sort_order = tonumber(t.sort_order) or 0,
                      created = tonumber(t.created), tags = tags, deps = deps }
  end
  return out
end

local function native_out(out)
  if out:find("^Error:") then return nil, (out:gsub("^Error:%s*", "")) end
  return out
end

local function native_set(key, field, value)
  if field == "status" then return native_out(tc.set_status{ key = key, status = value }) end
  if field == "parent" then
    local a = { noun = "task", action = "move", key = key }
    if value == "" then a.to_root = true else a.parent = value end
    return native_out(tc.native(a))
  end
  local a = { noun = "task", action = "update", key = key }
  a[field] = value
  return native_out(tc.native(a))
end

-- A ticket the peer made: same key, so KEY-N names one ticket on both sides.
-- It keeps the peer's creation time, as the import does, so a later sync
-- that lost its base still sees one ticket rather than two.
local function native_insert(project, t)
  local parent = t.parent ~= "" and one("SELECT id, depth FROM trk_tasks WHERE key = ?", { t.parent }) or nil
  local seq = tonumber(t.key:match("%-(%d+)$")) or 0
  local status = tc.STATUSES[t.status] and t.status or "open"
  local now = os.time()
  run([[INSERT INTO trk_tasks(uid,key,project,seq,parent_id,depth,kind,status,priority,sort_order,title,
        description,recipe,created,updated,closed_ts) VALUES(?,?,?,?,NULLIF(?,0),?,?,?,?,?,?,?,'',?,?,NULLIF(?,0))]],
    { "peer:" .. t.key, t.key, project, seq, parent and parent.id or 0, parent and (parent.depth + 1) or 0,
      tc.KINDS[t.kind] and t.kind or "task", status, tonumber(t.priority) or 3, seq, t.title,
      t.description or "", t.created or now, now, tc.CLOSED[status] and now or 0 })
  -- keys the peer handed out are spent here too
  run("UPDATE trk_projects SET next_seq = max(next_seq, ?) WHERE key = ?", { seq + 1, project })
end

-- Everything that hangs off a native ticket goes with it.
local function native_delete(id)
  run("DELETE FROM trk_criteria WHERE task_id = ?", { id })
  run("DELETE FROM trk_deps WHERE task_id = ? OR depends_on = ?", { id, id })
  run("DELETE FROM trk_tags WHERE task_id = ?", { id })
  run("DELETE FROM trk_commits WHERE task_id = ?", { id })
  run("DELETE FROM trk_issues WHERE task_id = ?", { id })
  run("DELETE FROM trk_tasks WHERE id = ?", { id })
end

-- ---- the merge -------------------------------------------------------------------------
-- decide(base, mine, theirs, prefer) -> "same" | "agree" | "push" | "pull" | "conflict"
-- push: native's value goes to the peer; pull: the peer's comes here.
function M.decide(base, mine, theirs, prefer)
  if mine == theirs then return base == mine and "same" or "agree" end
  if base ~= nil then
    if mine == base then return "pull" end
    if theirs == base then return "push" end
  end
  if prefer == "native" then return "push" end
  if prefer == "peer" then return "pull" end
  return "conflict"
end

-- merge_set(base, mine, theirs) -> { add_there, rm_there, add_here, rm_here }
-- (lists, sorted). base nil (never synced): a union, nothing removed.
function M.merge_set(base, mine, theirs)
  local r = { add_there = {}, rm_there = {}, add_here = {}, rm_here = {} }
  local all = {}
  for x in pairs(mine) do all[x] = true end
  for x in pairs(theirs) do all[x] = true end
  if base then for x in pairs(base) do all[x] = true end end
  local keys = {}
  for x in pairs(all) do keys[#keys + 1] = x end
  table.sort(keys)
  for _, x in ipairs(keys) do
    local b, m, t = base and base[x], mine[x], theirs[x]
    if m and not t then
      if b then r.rm_here[#r.rm_here + 1] = x else r.add_there[#r.add_there + 1] = x end
    elseif t and not m then
      if b then r.rm_there[#r.rm_there + 1] = x else r.add_here[#r.add_here + 1] = x end
    end
  end
  return r
end

local function short(v)
  v = tostring(v):gsub("\n", " ")
  if #v > 40 then v = v:sub(1, 37) .. "..." end
  return "'" .. v .. "'"
end

local function same_commit(a, b)
  a, b = a:lower(), b:lower()
  local n = math.min(#a, #b)
  return a == b or (n >= 7 and a:sub(1, n) == b:sub(1, n))
end

-- did this side change the ticket since the base? (a side that did keeps it)
local function changed_since(P, key, t)
  for _, f in ipairs(M.FIELDS) do
    local b = base_get(P, key, f)
    if b ~= nil and b ~= tostring(t[f] or "") then return true end
  end
  return false
end

-- ---- sibling order --------------------------------------------------------------------
-- The children of one parent (and the project's top level) are a sequence,
-- merged as one value per parent against the base under the parent's key
-- (the project key for the top level), field "@order". Only the tickets
-- under that parent on both sides take part: one not yet on the other side
-- has no place there to agree on.
--
-- Tickets that were in the base decide their order with the ordinary
-- three-way rule. A newcomer (made, or moved in, since the last sync) then
-- goes in after the ticket it follows on the side it came from, so a ticket
-- made here and one made on the peer in the same interval both keep their
-- place. A newcomer neither side brought in this run (a first sync: nothing
-- is in the base) follows the side whose order won, or prefer=; with neither,
-- the parent's order is a conflict, reported and left as it is.
--
-- reorder(cur, target, move) -> true | nil, why: make `cur` read as `target`
-- with move(x, before_y) calls, walking from the end so each step only puts
-- one ticket in front of a suffix already in place: at most #target-1 moves,
-- none when the order already matches. Exposed for tests.
local function copy(l) local o = {}; for i, v in ipairs(l) do o[i] = v end; return o end

function M.reorder(cur, target, move)
  cur = copy(cur)
  local function at(x) for i, v in ipairs(cur) do if v == x then return i end end end
  local moves = 0
  for i = #target - 1, 1, -1 do
    local x, y = target[i], target[i + 1]
    local ix = at(x)
    if ix ~= at(y) - 1 then
      local okm, e = move(x, y)
      if not okm then return nil, e, moves end
      moves = moves + 1
      table.remove(cur, ix)
      table.insert(cur, at(y), x)
    end
  end
  return true, nil, moves
end

-- merge_order(base, mine, theirs, origin, prefer) -> merged list | nil (a
-- conflict). mine/theirs: the same keys in each side's order; base: the last
-- agreed order (may hold keys gone since, or miss newcomers); origin: key ->
-- "native"|"peer" for tickets made or moved in on that side in this run.
-- Exposed for tests.
function M.merge_order(base, mine, theirs, origin, prefer)
  local common = set_of(mine)
  local bl = {}
  for _, k in ipairs(base) do if common[k] then bl[#bl + 1] = k end end
  local in_b = set_of(bl)
  local function olds(l)
    local o = {}
    for _, k in ipairs(l) do if in_b[k] then o[#o + 1] = k end end
    return o
  end
  local om, ot = olds(mine), olds(theirs)
  local d = M.decide(table.concat(bl, "\n"), table.concat(om, "\n"), table.concat(ot, "\n"), prefer)
  if d == "conflict" then return nil end
  -- a newcomer this run did not bring follows the side whose order won, or
  -- prefer=; with neither it has no agreed place
  local fallback = (d == "push" and "native") or (d == "pull" and "peer")
    or ((prefer == "native" or prefer == "peer") and prefer) or nil
  local target = d == "pull" and ot or om
  local placed = set_of(target)
  local function pos(k) for i, v in ipairs(target) do if v == k then return i end end end
  local function place(seq, side)
    for i, k in ipairs(seq) do
      if not placed[k] and (origin[k] or fallback) == side then
        -- right after the nearest ticket before it on its own side
        local at = 1
        for j = i - 1, 1, -1 do
          if placed[seq[j]] then at = pos(seq[j]) + 1; break end
        end
        table.insert(target, at, k)
        placed[k] = true
      end
    end
  end
  place(mine, "native")
  place(theirs, "peer")
  if #target < #mine then return nil end
  return target
end

local function kids_by_parent(list, before)
  local out = {}
  local l = copy(list)
  if before then table.sort(l, before) end
  for _, t in ipairs(l) do
    local p = t.parent or ""
    out[p] = out[p] or {}
    table.insert(out[p], t.key)
  end
  return out
end

function M.sync_order(project, peer, theirs, origin, restructured, dry, prefer, n, say, reload)
  local P = peer.id
  if not peer.move_before then return end
  local mine = dry and native_tasks(project) or reload()
  if not dry and restructured then
    local r, e = peer.tasks(project)
    if not r then say("- sibling order not synced: the peer could not be read again: " .. tostring(e)); return end
    theirs = r
  end
  local my_kids = kids_by_parent(mine, function(x, y)
    if x.sort_order ~= y.sort_order then return x.sort_order < y.sort_order end
    return x.seq < y.seq
  end)
  -- the peer prints siblings in their order (Station's tree walks children
  -- by sort order; an MCP tracker's task table sorts by depth, sort order)
  local their_kids = kids_by_parent(theirs)
  local parents = {}
  for p in pairs(my_kids) do if their_kids[p] then parents[#parents + 1] = p end end
  table.sort(parents)
  local move_here = function(x, y)
    return native_out(tc.native{ noun = "task", action = "move", key = x, before = y })
  end
  for _, p in ipairs(parents) do
    local in_t, in_m = set_of(their_kids[p]), set_of(my_kids[p])
    local ms, ts = {}, {}
    for _, k in ipairs(my_kids[p]) do if in_t[k] then ms[#ms + 1] = k end end
    for _, k in ipairs(their_kids[p]) do if in_m[k] then ts[#ts + 1] = k end end
    local bkey = p ~= "" and p or project
    local label = p ~= "" and (p .. " children order") or (project .. " top-level order")
    local mj, tj = table.concat(ms, "\n"), table.concat(ts, "\n")
    local braw = base_get(P, bkey, "@order")
    if #ms < 2 then
      -- nothing to order; forget a stale base so a later pair starts clean
      if braw and not dry then base_del(P, bkey, "@order") end
    elseif mj == tj then
      if braw ~= mj and not dry then base_set(P, bkey, "@order", mj) end
    else
      local target = M.merge_order(split(braw or "", "\n"), ms, ts, origin, prefer)
      local function shown(l) return short(table.concat(l, ", ")) end
      if not target then
        n.conflicts = n.conflicts + 1
        say(string.format("- %s: CONFLICT native=%s peer=%s", label, shown(ms), shown(ts)))
      else
        local tg = table.concat(target, "\n")
        local there, here = tg ~= tj, tg ~= mj
        local okw, e, who = true, nil, nil
        if not dry then
          if there then okw, e = M.reorder(ts, target, peer.move_before); who = "the peer" end
          if okw and here then okw, e = M.reorder(ms, target, move_here); who = "this tracker" end
        end
        if okw then
          if not dry then base_set(P, bkey, "@order", tg) end
          if there then n.pushed = n.pushed + 1 end
          if here then n.pulled = n.pulled + 1 end
          say(string.format("- %s: %s %s", label,
            (there and here) and "merged on both sides" or (there and "to the peer" or "from the peer"), shown(target)))
        else
          n.refused = n.refused + 1
          say(string.format("- %s: %s refused %s: %s", label, who, shown(target), tostring(e)))
        end
      end
    end
  end
end

function M.run(a, peer)
  a = a or {}
  if a.every ~= nil and a.every ~= "" then return M.schedule(a) end
  if truthy(a.scheduled) then return M.scheduled_text() end
  local project = type(a.project) == "string" and a.project:upper() or nil
  if not project or project == "" then return err("sync needs `project`") end
  M.ensure_schema()
  if not tc.project_row(project) then
    return err("no native project '" .. project .. "' (import it first: tracker import)")
  end
  local prefer = a.prefer
  if prefer == "remote" then prefer = "peer" end
  if prefer ~= nil and prefer ~= "" and prefer ~= "native" and prefer ~= "peer" then
    return err("prefer must be native|peer")
  end
  local dry = truthy(a.dry_run)
  local why
  if a.peer ~= nil and a.peer ~= "" and a.peer ~= "station" and a.peer ~= "mcp" then
    return err("peer must be station|mcp")
  end
  if not peer then
    if wants_station(a) then peer = M.station_peer()
    else
      peer, why = M.mcp_peer(a.server)
      if not peer then return err(why) end
    end
  end
  local has, nxt = peer.has_project(project)
  if has == nil then return err("the peer could not be read: " .. tostring(nxt)) end
  if not has then return err("the peer has no project '" .. project .. "'") end
  local theirs, why2 = peer.tasks(project)
  if not theirs then return err("the peer could not be read: " .. tostring(why2)) end
  local their_crit, why3 = peer.criteria(project)
  if not their_crit then return err("the peer could not be read: " .. tostring(why3)) end

  local P = peer.id
  local n = { pushed = 0, pulled = 0, conflicts = 0, refused = 0, created_here = 0, created_there = 0,
              deleted = 0, rekeyed = 0 }
  local lines = {}
  local function say(s) lines[#lines + 1] = s end
  -- which side a ticket came from in this run (made there, or moved under a
  -- new parent there): its place among its new siblings follows that side.
  -- restructured: the peer's sibling order changed under our writes, so the
  -- order pass reads it again.
  local origin, restructured = {}, false

  -- deps and commit links are read only from a peer that prints them; one
  -- that cannot is said once and the rest of the sync goes on
  local their_deps, their_commits
  if peer.deps then
    local d, e = peer.deps(project)
    if d then their_deps = d else say("- dependencies not synced: the peer could not list them: " .. tostring(e)) end
  end
  if peer.commits then
    local c, e = peer.commits(project)
    if c then their_commits = c else say("- commit links not synced: the peer could not list them: " .. tostring(e)) end
  end

  local by_theirs = {}
  for _, t in ipairs(theirs) do by_theirs[t.key] = t end
  local mine, by_mine
  local function reload()
    mine = native_tasks(project); by_mine = {}
    for _, t in ipairs(mine) do by_mine[t.key] = t end
  end
  reload()
  local next_there = nxt and tonumber(nxt:match("%-(%d+)$")) or nil

  -- the same key made on both sides since the last sync: two tickets, so
  -- the native one takes a key neither side has handed out
  local moved = false
  for _, m in ipairs(mine) do
    local t = by_theirs[m.key]
    if t and not base_get(P, m.key, "status") and m.created and t.created
       and math.abs(m.created - t.created) > M.SAME_TICKET_SECS then
      local pr = tc.project_row(project)
      local seq = math.max(pr.next_seq, next_there or 0)
      local new = project .. "-" .. seq
      n.rekeyed = n.rekeyed + 1
      say(string.format("- %s: made on both sides as two tickets; the native one %s %s",
        m.key, dry and "would move to" or "moved to", new))
      if not dry then
        run("UPDATE trk_tasks SET key = ?, seq = ?, updated = ? WHERE id = ?", { new, seq, os.time(), m.id })
        run("UPDATE trk_projects SET next_seq = max(next_seq, ?) WHERE key = ?", { seq + 1, project })
        moved = true
      end
    end
  end
  if moved then reload() end

  -- tickets only the peer has: made there since the import, or deleted here
  local new_there = {}
  for _, t in ipairs(theirs) do
    if not by_mine[t.key] then new_there[#new_there + 1] = t end
  end
  table.sort(new_there, function(x, y)
    return (tonumber(x.key:match("%d+$")) or 0) < (tonumber(y.key:match("%d+$")) or 0)
  end)
  for _, t in ipairs(new_there) do
    if base_get(P, t.key, "status") then
      -- the peer has no ticket delete: cancelling is the nearest it has
      if base_get(P, t.key, "@gone") then
        -- said and done on an earlier run
      elseif changed_since(P, t.key, t) then
        say("- " .. t.key .. ": deleted here, changed on the peer since (left as it is)")
      else
        n.deleted = n.deleted + 1
        local done = tc.CLOSED[t.status]
        say("- " .. t.key .. ": deleted here" .. (done and "; already " .. t.status .. " on the peer"
          or "; the peer has no delete, so it is cancelled there"))
        if not dry then
          local okw, e = true, nil
          if not done then okw, e = peer.set(t.key, "status", "cancelled") end
          if okw then base_set(P, t.key, "@gone", "1")
          else
            n.deleted = n.deleted - 1; n.refused = n.refused + 1
            lines[#lines] = "- " .. t.key .. ": deleted here; the peer refused to cancel it: " .. tostring(e)
          end
        end
      end
    else
      n.created_here = n.created_here + 1
      say("- " .. t.key .. ": new on the peer, created here")
      if not dry then
        native_insert(project, t)
        for _, f in ipairs(M.FIELDS) do base_set(P, t.key, f, t[f]) end
        origin[t.key] = "peer"
      end
    end
  end
  if not dry and #new_there > 0 then reload() end

  -- tickets only this side has. The peer allocates its own keys, so one is
  -- created there only when the key it will hand out is this ticket's;
  -- otherwise the same key would name two tickets.
  local gone_here = false
  for _, t in ipairs(mine) do
    if not by_theirs[t.key] then
      if base_get(P, t.key, "status") then
        local kids = one("SELECT count(*) AS n FROM trk_tasks WHERE parent_id = ?", { t.id }).n
        if changed_since(P, t.key, t) then
          say("- " .. t.key .. ": deleted on the peer, changed here since (left as it is)")
        elseif kids > 0 then
          say("- " .. t.key .. ": deleted on the peer, still has children here (left as it is)")
        else
          n.deleted = n.deleted + 1
          say("- " .. t.key .. ": deleted on the peer, deleted here")
          if not dry then native_delete(t.id); base_del(P, t.key); gone_here = true end
        end
      elseif next_there ~= t.seq then
        n.refused = n.refused + 1
        say(string.format("- %s: new here, not created on the peer: its next key is %s",
          t.key, next_there and (project .. "-" .. next_there) or "unknown"))
      else
        n.created_there = n.created_there + 1
        say("- " .. t.key .. ": new here, created on the peer")
        if not dry then
          local key, e = peer.create(project, t, t.parent ~= "" and t.parent or nil)
          if key ~= t.key then
            n.created_there = n.created_there - 1; n.refused = n.refused + 1
            lines[#lines] = string.format("- %s: the peer did not create it as %s: %s", t.key, t.key,
              key and ("it made " .. key) or tostring(e))
            next_there = nil
          else
            next_there = next_there + 1
            origin[t.key], restructured = "native", true
            -- a status other than open is a change still to send
            for _, f in ipairs(M.FIELDS) do
              base_set(P, t.key, f, f == "status" and "open" or t[f])
            end
            by_theirs[t.key] = { key = t.key, status = "open", title = t.title, priority = t.priority,
                                 description = t.description, parent = t.parent, tags = {} }
            their_crit[t.key] = {}
          end
        else
          next_there = next_there + 1
        end
      end
    end
  end
  if gone_here then reload() end

  for _, m in ipairs(mine) do
    local t = by_theirs[m.key]
    if t then
      -- fields, both ways
      for _, f in ipairs(M.FIELDS) do
        local b, mv, tv = base_get(P, m.key, f), tostring(m[f] or ""), tostring(t[f] or "")
        local d = M.decide(b, mv, tv, prefer)
        if d == "agree" then
          if not dry then base_set(P, m.key, f, mv) end
        elseif d == "conflict" then
          n.conflicts = n.conflicts + 1
          say(string.format("- %s %s: CONFLICT native=%s peer=%s%s", m.key, f, short(mv), short(tv),
            b and (" (was " .. short(b) .. ")") or " (never synced)"))
        elseif d == "push" or d == "pull" then
          local okw, e = true, nil
          if not dry then
            if d == "push" then okw, e = peer.set(m.key, f, mv) else okw, e = native_set(m.key, f, tv) end
          end
          if okw then
            if not dry then
              base_set(P, m.key, f, d == "push" and mv or tv)
              if f == "parent" then
                origin[m.key] = d == "push" and "native" or "peer"
                if d == "push" then restructured = true end
              end
            end
            if d == "push" then n.pushed = n.pushed + 1 else n.pulled = n.pulled + 1 end
            say(string.format("- %s %s: %s %s -> %s", m.key, f, d == "push" and "to the peer" or "from the peer",
              short(d == "push" and tv or mv), short(d == "push" and mv or tv)))
          else
            n.refused = n.refused + 1
            say(string.format("- %s %s: %s refused %s: %s", m.key, f, d == "push" and "the peer" or "this tracker",
              short(d == "push" and mv or tv), tostring(e)))
          end
        end
      end

      -- acceptance criteria, matched by text within the ticket
      local here = q("SELECT * FROM trk_criteria WHERE task_id = ? ORDER BY id", { m.id })
      local there = their_crit[m.key] or {}
      local taken = {}
      local function match(text)
        for i, c in ipairs(there) do
          if not taken[i] and c.text == text then taken[i] = true; return c end
        end
      end
      for _, c in ipairs(here) do
        local field = "crit:" .. c.text
        local o = match(c.text)
        local mine_r = c.last_result or ""
        if not o then
          local b = base_get(P, m.key, field)
          if b and b ~= mine_r then
            say(string.format("- %s criterion %s: removed on the peer, re-run here since (kept)", m.key, short(c.text)))
          elseif b then
            n.deleted = n.deleted + 1
            say(string.format("- %s criterion %s: removed on the peer, removed here", m.key, short(c.text)))
            if not dry then
              run("DELETE FROM trk_criteria WHERE id = ?", { c.id })
              base_del(P, m.key, field)
            end
          else
            n.pushed = n.pushed + 1
            say(string.format("- %s criterion %s: new here, added on the peer", m.key, short(c.text)))
            if not dry then
              local id, e = peer.add_criterion(m.key, c.text, c.test_ref or "")
              if not id then
                n.pushed = n.pushed - 1; n.refused = n.refused + 1
                lines[#lines] = string.format("- %s criterion %s: the peer refused it: %s", m.key, short(c.text), tostring(e))
              else
                local result = ""
                if mine_r ~= "" and type(id) == "number" and peer.record(id, mine_r) then result = mine_r end
                base_set(P, m.key, field, result)
              end
            end
          end
        else
          local b = base_get(P, m.key, field)
          local d = M.decide(b, mine_r, o.result, prefer)
          -- a result cannot be cleared on either side, only replaced
          if (d == "push" and mine_r == "") or (d == "pull" and o.result == "") then d = "skip" end
          if d == "agree" then
            if not dry then base_set(P, m.key, field, mine_r) end
          elseif d == "conflict" then
            n.conflicts = n.conflicts + 1
            say(string.format("- %s criterion %s: CONFLICT native=%s peer=%s", m.key, short(c.text),
              mine_r == "" and "unrun" or mine_r, o.result == "" and "unrun" or o.result))
          elseif d == "push" or d == "pull" then
            local okw, e = true, nil
            if not dry then
              if d == "push" then okw, e = peer.record(o.id, mine_r)
              else okw, e = tc.record_result(c.id, o.result, "peer") end
            end
            if okw then
              if not dry then base_set(P, m.key, field, d == "push" and mine_r or o.result) end
              if d == "push" then n.pushed = n.pushed + 1 else n.pulled = n.pulled + 1 end
              say(string.format("- %s criterion %s: %s %s", m.key, short(c.text),
                d == "push" and "to the peer" or "from the peer", d == "push" and mine_r or o.result))
            else
              n.refused = n.refused + 1
              say(string.format("- %s criterion %s: refused: %s", m.key, short(c.text), tostring(e)))
            end
          end
        end
      end
      for i, o in ipairs(there) do
        if not taken[i] then
          local field = "crit:" .. o.text
          local b = base_get(P, m.key, field)
          if b and b ~= o.result then
            say(string.format("- %s criterion %s: removed here, re-run on the peer since (kept there)", m.key, short(o.text)))
          elseif b then
            n.deleted = n.deleted + 1
            say(string.format("- %s criterion %s: removed here, removed on the peer", m.key, short(o.text)))
            if not dry then
              local okw, e = true, nil
              if o.id then okw, e = peer.remove_criterion(o.id) else okw, e = nil, "no criterion id" end
              if okw then base_del(P, m.key, field)
              else
                n.deleted = n.deleted - 1; n.refused = n.refused + 1
                lines[#lines] = string.format("- %s criterion %s: the peer refused to remove it: %s",
                  m.key, short(o.text), tostring(e))
              end
            end
          else
            n.pulled = n.pulled + 1
            say(string.format("- %s criterion %s: new on the peer, added here", m.key, short(o.text)))
            if not dry then
              local r = run("INSERT INTO trk_criteria(uid,task_id,text,test_ref,created) VALUES(?,?,?,?,?)",
                { "peer:" .. tostring(o.id), m.id, o.text, o.test_ref or "", os.time() })
              if o.result == "pass" or o.result == "fail" then tc.record_result(r.rowid, o.result, "peer") end
              base_set(P, m.key, field, o.result)
            end
          end
        end
      end

      -- tags and dependencies: sets, merged per element against the base
      local function sync_set(field, what, mine_l, theirs_l, push, pull)
        local braw = base_get(P, m.key, field)
        local base = braw and set_of(split(braw, "\n")) or nil
        local ms, ts = set_of(mine_l), set_of(theirs_l)
        local r = M.merge_set(base, ms, ts)
        local fin_m, fin_t, kept = {}, {}, {}
        for x in pairs(ms) do fin_m[x] = true end
        for x in pairs(ts) do fin_t[x] = true end
        local function step(list, verb, fn, on, side, counter)
          for _, x in ipairs(list) do
            local okw, e = true, nil
            if not dry then okw, e = fn(x, on) end
            if okw then
              n[counter] = n[counter] + 1
              side[x] = on or nil
              say(string.format("- %s %s %s: %s", m.key, what, x, verb))
            else
              n.refused = n.refused + 1
              -- a removal that failed is still owed: keep it in the base
              if not on then kept[x] = true end
              say(string.format("- %s %s %s: refused (%s): %s", m.key, what, x, verb, tostring(e)))
            end
          end
        end
        step(r.add_there, "added on the peer", push, true, fin_t, "pushed")
        step(r.rm_there, "removed on the peer", push, false, fin_t, "pushed")
        step(r.add_here, "added here", pull, true, fin_m, "pulled")
        step(r.rm_here, "removed here", pull, false, fin_m, "pulled")
        if not dry then
          local nb = {}
          for x in pairs(fin_m) do if fin_t[x] then nb[x] = true end end
          for x in pairs(kept) do nb[x] = true end
          base_set(P, m.key, field, joined(nb))
        end
      end
      sync_set("@tags", "tag", m.tags, t.tags or {},
        function(x, on) return peer.tag(m.key, x, on) end,
        function(x, on)
          return native_out(tc.native{ noun = "tag", action = on and "add" or "remove", key = m.key, tag = x })
        end)
      if their_deps then
        sync_set("@deps", "dependency on", m.deps, their_deps[m.key] or {},
          function(x, on) return peer.dep(m.key, x, on) end,
          function(x, on)
            return native_out(tc.native{ noun = "deps", action = on and "add" or "remove", key = m.key, depends_on = x })
          end)
      end

      -- commit links only accumulate: a union
      if their_commits then
        local hc = q("SELECT repo, commit_hash, message FROM trk_commits WHERE task_id = ?", { m.id })
        local tcm = their_commits[m.key] or {}
        local function found(list, h, get)
          for _, x in ipairs(list) do if same_commit(get(x), h) then return true end end
        end
        for _, c in ipairs(hc) do
          if not found(tcm, c.commit_hash, function(x) return x.hash end) then
            local okw, e = true, nil
            if not dry then okw, e = peer.link(m.key, { hash = c.commit_hash, repo = c.repo, message = c.message }) end
            if okw then n.pushed = n.pushed + 1; say("- " .. m.key .. " commit " .. c.commit_hash:sub(1, 10) .. ": linked on the peer")
            else n.refused = n.refused + 1; say("- " .. m.key .. " commit " .. c.commit_hash:sub(1, 10) .. ": the peer refused: " .. tostring(e)) end
          end
        end
        for _, c in ipairs(tcm) do
          if not found(hc, c.hash, function(x) return x.commit_hash end) then
            n.pulled = n.pulled + 1
            say("- " .. m.key .. " commit " .. c.hash:sub(1, 10) .. ": linked here")
            if not dry then
              run([[INSERT OR IGNORE INTO trk_commits(task_id, repo, commit_hash, message, linked_at)
                    VALUES(?,?,?,?,?)]], { m.id, c.repo, c.hash, c.message, os.time() })
            end
          end
        end
      end
    end
  end

  M.sync_order(project, peer, theirs, origin, restructured, dry, prefer, n, say,
    function() reload(); return mine end)

  pcall(src.refresh)
  local head = string.format("%s %s with %s: %d to the peer, %d from the peer, %d created here, %d created there, "
    .. "%d conflict(s), %d refused, %d deleted, %d re-keyed", dry and "Would sync" or "Synced", project, P,
    n.pushed, n.pulled, n.created_here, n.created_there, n.conflicts, n.refused, n.deleted, n.rekeyed)
  local out = { head }
  for i = 1, math.min(#lines, M.MAX_LINES) do out[#out + 1] = lines[i] end
  if #lines > M.MAX_LINES then out[#out + 1] = string.format("(%d more)", #lines - M.MAX_LINES) end
  if n.conflicts > 0 then out[#out + 1] = "conflicts are left as they are: prefer=native or prefer=peer picks a side" end
  return table.concat(out, "\n"), n
end

-- ---- automatic sync --------------------------------------------------------------------
-- A schedule is { project -> { every, server, prefer } } in the kv store, and
-- one trigger per project on the trigger clock (lua/triggers.lua), which runs
-- in `boggart serve`. Setting a schedule is the consent for the writes each
-- run makes, so it goes through the same remote-write gate as a sync; the
-- runs themselves do not ask again. A run is an actor of its own when a
-- scheduler is up, so a slow peer never holds the timer callback.
M.last = {}      -- project -> { at, result }
M.running = {}   -- project -> true while a scheduled run is in flight

local function load_auto()
  local raw = bog.store and bog.store.kv_get and bog.store.kv_get(M.AUTO_KEY)
  if type(raw) ~= "string" or raw == "" then return {} end
  local okj, t = pcall(require("json").decode, raw)
  return (okj and type(t) == "table") and t or {}
end
local function save_auto(t)
  bog.store.kv_set(M.AUTO_KEY, require("json").encode(t))
end

function M.fire(project)
  local spec = load_auto()[project]
  if not spec or M.running[project] then return false end
  local function go()
    M.running[project] = true
    local okr, out = pcall(M.run, { project = project, server = spec.server, prefer = spec.prefer,
                                    peer = spec.peer or "mcp" })
    M.running[project] = nil
    local head = okr and tostring(out):match("^[^\n]*") or ("Error: " .. tostring(out))
    M.last[project] = { at = os.time(), result = head }
    if bog.events and bog.events.emit then
      bog.events.emit("tracker:synced", { project = project, result = head, ok = not head:find("^Error") })
    end
  end
  local sched = bog.sched
  if sched and sched.add then
    sched.add("tracker:sync:" .. project, coroutine.create(go), { background = true })
  else
    go()
  end
  return true
end

local function arm(project, spec)
  local T = require("triggers")
  T.add("tracker-sync:" .. project, { every = spec.every }, function() M.fire(project) end, { quiet = true })
end

-- restore() -> count: re-arm every saved schedule (boot, after triggers.load).
function M.restore()
  if not (bog and bog.store and bog.db) then return 0 end
  local n = 0
  for project, spec in pairs(load_auto()) do
    if type(spec) == "table" and tonumber(spec.every) then arm(project, spec); n = n + 1 end
  end
  return n
end

function M.schedule(a)
  local project = type(a.project) == "string" and a.project:upper() or nil
  if not project or project == "" then return err("sync every= needs `project`") end
  M.ensure_schema()
  local auto = load_auto()
  local every = a.every
  if every == "off" or every == false or tonumber(every) == 0 then
    local had = auto[project] ~= nil
    auto[project] = nil
    save_auto(auto)
    pcall(function() require("triggers").remove("tracker-sync:" .. project, true) end)
    return had and ("Automatic sync of " .. project .. " is off") or ("No automatic sync of " .. project .. " was set")
  end
  every = tonumber(every)
  if not every or every < M.MIN_EVERY then
    return err("every must be seconds (at least " .. M.MIN_EVERY .. ") or off")
  end
  if not tc.project_row(project) then
    return err("no native project '" .. project .. "' (import it first: tracker import)")
  end
  if a.peer ~= nil and a.peer ~= "" and a.peer ~= "station" and a.peer ~= "mcp" then
    return err("peer must be station|mcp")
  end
  local station = wants_station(a)
  local server = (a.server and a.server ~= "") and a.server or tc.mcp_server()
  if station then server = nil
  elseif not server then return err("no peer: set one with /tracker backend mcp <server>, or pass server=") end
  local prefer = a.prefer
  if prefer == "remote" then prefer = "peer" end
  if prefer ~= nil and prefer ~= "" and prefer ~= "native" and prefer ~= "peer" then
    return err("prefer must be native|peer")
  end
  local spec = { every = math.floor(every), server = server, prefer = (prefer ~= "" and prefer) or nil,
                 peer = station and "station" or nil }
  auto[project] = spec
  save_auto(auto)
  arm(project, spec)
  return string.format("Automatic sync of %s with %s every %ds%s (runs on the trigger clock in `boggart serve`)",
    project, station and "station" or ("mcp:" .. server), spec.every,
    spec.prefer and (", prefer=" .. spec.prefer) or "")
end

function M.scheduled_text()
  local auto = load_auto()
  local keys = {}
  for k in pairs(auto) do keys[#keys + 1] = k end
  table.sort(keys)
  if #keys == 0 then return "No automatic syncs (tracker sync project=KEY every=SECONDS sets one)" end
  local out = { "**Automatic syncs (" .. #keys .. ")**" }
  for _, k in ipairs(keys) do
    local s, l = auto[k], M.last[k]
    out[#out + 1] = string.format("- %s with %s every %ss%s%s", k,
      s.peer == "station" and "station" or ("mcp:" .. tostring(s.server)), tostring(s.every),
      s.prefer and (", prefer=" .. s.prefer) or "",
      l and (" -- last " .. os.date("%Y-%m-%d %H:%M", l.at) .. ": " .. l.result) or " -- not run yet in this process")
  end
  return table.concat(out, "\n")
end

return M
