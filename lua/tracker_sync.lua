-- tracker_sync.lua -- keep a native project and the same project on another
-- tracker in step after the one-shot import (BPROJ-28).
--
--   tracker{ noun = "sync", project = "KEY" [, prefer = "native"|"peer"] [, dry_run = true] }
--
-- The peer is the MCP server the `mcp` backend names (/tracker backend mcp
-- <server>, or `server=` for this call): ai-grind's devtools-mcp tracker or
-- any server speaking the same tracker_<noun> family. Its rows are read from
-- what it prints (tracker_query's tasks and criteria tables, project list);
-- its writes go through tracker_status, tracker_task, tracker_criteria. The
-- peer's database is never opened: it carries its own change capture
-- (triggers that need functions only its own process has), so a write that
-- bypassed its tools would either fail or never reach that peer's peers.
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
-- Each write lands on the other side first and the base moves only after it
-- succeeded, so a sync cut off half way leaves both sides agreeing with a
-- stale base, which the next run sees as agreement. A write the other side
-- refuses (a strict close gate, a status the peer does not have) is reported
-- and leaves the base alone, so it is retried.
--
-- What moves: status, title, priority, description; acceptance criteria
-- (matched by text) and their pass/fail results; tickets new on either side.
-- A result taken from the peer is stamped source=peer: it was proven, if at
-- all, somewhere else, so a strict close here does not believe it.
local tc = require("tracker_core")
local src = require("tracker_source")
local M = {}

M.FIELDS = { "status", "title", "priority", "description" }
M.MAX_LINES = 60
M.PAGE = 200
M.MAX_ROWS = 5000

local function db() return bog.db end
local function q(sql, p) return db():query(sql, p or {}) or {} end
local function one(sql, p) return q(sql, p)[1] end
local function run(sql, p) return db():run(sql, p or {}) end
local function err(m) return "Error: " .. m end
local function truthy(v) return v == true or v == "true" or v == "1" or v == 1 end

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
  run("INSERT OR REPLACE INTO trk_sync_base(peer, key, field, value) VALUES(?,?,?,?)", { peer, key, field, value })
end

-- ---- the peer: an MCP tracker server --------------------------------------------------
-- Every call is fresh (tracker_source caches for its views; a merge against a
-- stale read would undo the change it missed).
function M.mcp_peer(server)
  server = (server and server ~= "") and server or tc.mcp_server()
  if not server then return nil, "no peer: set one with /tracker backend mcp <server>, or pass server=" end
  local P = { id = "mcp:" .. server }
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
        out[#out + 1] = { key = t.key, parent = t.parent ~= "" and t.parent or nil, kind = t.kind,
                          status = t.status, priority = tostring(tonumber(t.priority) or 3),
                          title = t.title or "", description = t.description or "" }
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
  function P.set(key, field, value)
    if field == "status" then return call("tracker_status", { key = key, status = value }) end
    local a = { action = "update", key = key }
    a[field] = field == "priority" and tonumber(value) or value
    return call("tracker_task", a)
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
  function P.create(project, t, parent)
    local out, why = call("tracker_task", { action = "create", project = project, title = t.title,
      kind = t.kind, priority = t.priority, description = t.description ~= "" and t.description or nil,
      parent = parent })
    if not out then return nil, why end
    return out:match("`([%w]+%-%d+)`")
  end
  return P
end

-- ---- the native side -------------------------------------------------------------------
local function native_tasks(project)
  local out = {}
  for _, t in ipairs(q([[SELECT t.*, p.key AS parent_key FROM trk_tasks t LEFT JOIN trk_tasks p ON p.id = t.parent_id
                         WHERE t.project = ? ORDER BY t.seq]], { project })) do
    out[#out + 1] = { id = t.id, key = t.key, parent = t.parent_key, kind = t.kind, status = t.status,
                      priority = tostring(t.priority), title = t.title, description = t.description or "",
                      seq = t.seq, depth = t.depth }
  end
  return out
end

local function native_set(key, field, value)
  if field == "status" then
    local out = tc.set_status{ key = key, status = value }
    if out:find("^Error:") then return nil, (out:gsub("^Error:%s*", "")) end
    return out
  end
  local a = { noun = "task", action = "update", key = key }
  a[field] = value
  local out = tc.native(a)
  if out:find("^Error:") then return nil, (out:gsub("^Error:%s*", "")) end
  return out
end

-- A ticket the peer made: same key, so KEY-N names one ticket on both sides.
local function native_insert(project, t)
  local parent = t.parent and one("SELECT id, depth FROM trk_tasks WHERE key = ?", { t.parent })
  local seq = tonumber(t.key:match("%-(%d+)$")) or 0
  local status = tc.STATUSES[t.status] and t.status or "open"
  local now = os.time()
  run([[INSERT INTO trk_tasks(uid,key,project,seq,parent_id,depth,kind,status,priority,sort_order,title,
        description,recipe,created,updated,closed_ts) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'',?,?,?)]],
    { "peer:" .. t.key, t.key, project, seq, parent and parent.id or nil, parent and (parent.depth + 1) or 0,
      tc.KINDS[t.kind] and t.kind or "task", status, tonumber(t.priority) or 3, seq, t.title,
      t.description or "", now, now, tc.CLOSED[status] and now or nil })
  -- keys the peer handed out are spent here too
  run("UPDATE trk_projects SET next_seq = max(next_seq, ?) WHERE key = ?", { seq + 1, project })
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

local function short(v)
  v = tostring(v):gsub("\n", " ")
  if #v > 40 then v = v:sub(1, 37) .. "..." end
  return "'" .. v .. "'"
end

function M.run(a, peer)
  a = a or {}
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
  if not peer then
    peer, why = M.mcp_peer(a.server)
    if not peer then return err(why) end
  end
  local has, nxt = peer.has_project(project)
  if has == nil then return err("the peer could not be read: " .. tostring(nxt)) end
  if not has then return err("the peer has no project '" .. project .. "'") end
  local theirs, why2 = peer.tasks(project)
  if not theirs then return err("the peer could not be read: " .. tostring(why2)) end
  local their_crit, why3 = peer.criteria(project)
  if not their_crit then return err("the peer could not be read: " .. tostring(why3)) end

  local P = peer.id
  local n = { pushed = 0, pulled = 0, conflicts = 0, refused = 0, created_here = 0, created_there = 0 }
  local lines = {}
  local function say(s) lines[#lines + 1] = s end

  local by_theirs = {}
  for _, t in ipairs(theirs) do by_theirs[t.key] = t end
  local mine = native_tasks(project)
  local by_mine = {}
  for _, t in ipairs(mine) do by_mine[t.key] = t end

  -- tickets only the peer has: made there since the import
  local new_there = {}
  for _, t in ipairs(theirs) do
    if not by_mine[t.key] then new_there[#new_there + 1] = t end
  end
  table.sort(new_there, function(x, y)
    return (tonumber(x.key:match("%d+$")) or 0) < (tonumber(y.key:match("%d+$")) or 0)
  end)
  for _, t in ipairs(new_there) do
    if base_get(P, t.key, "status") then
      say("- " .. t.key .. ": deleted here, still on the peer (left as it is)")
    else
      n.created_here = n.created_here + 1
      say("- " .. t.key .. ": new on the peer, created here")
      if not dry then
        native_insert(project, t)
        for _, f in ipairs(M.FIELDS) do base_set(P, t.key, f, t[f]) end
      end
    end
  end
  if not dry and #new_there > 0 then mine = native_tasks(project); by_mine = {}
    for _, t in ipairs(mine) do by_mine[t.key] = t end
  end

  -- tickets only this side has. The peer allocates its own keys, so one is
  -- created there only when the key it will hand out is this ticket's;
  -- otherwise the same key would name two tickets.
  local next_there = nxt and tonumber(nxt:match("%-(%d+)$")) or nil
  for _, t in ipairs(mine) do
    if not by_theirs[t.key] then
      if base_get(P, t.key, "status") then
        say("- " .. t.key .. ": deleted on the peer, still here (left as it is)")
      elseif next_there ~= t.seq then
        n.refused = n.refused + 1
        say(string.format("- %s: new here, not created on the peer: its next key is %s",
          t.key, nxt or "unknown"))
      else
        n.created_there = n.created_there + 1
        say("- " .. t.key .. ": new here, created on the peer")
        if not dry then
          local key, e = peer.create(project, t, t.parent)
          if key ~= t.key then
            n.created_there = n.created_there - 1; n.refused = n.refused + 1
            lines[#lines] = string.format("- %s: the peer did not create it as %s: %s", t.key, t.key,
              key and ("it made " .. key) or tostring(e))
            next_there = nil
          else
            next_there = next_there + 1
            -- a status other than open is a change still to send
            for _, f in ipairs(M.FIELDS) do
              local v = (f == "status") and "open" or t[f]
              base_set(P, t.key, f, v)
            end
            by_theirs[t.key] = { key = t.key, status = "open", title = t.title, priority = t.priority,
                                 description = t.description }
            their_crit[t.key] = {}
          end
        else
          next_there = next_there + 1
        end
      end
    end
  end

  -- fields, both ways
  for _, m in ipairs(mine) do
    local t = by_theirs[m.key]
    if t then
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
            if not dry then base_set(P, m.key, f, d == "push" and mv or tv) end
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
          if base_get(P, m.key, field) then
            say(string.format("- %s criterion %s: removed on the peer, kept here", m.key, short(c.text)))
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
          if base_get(P, m.key, field) then
            say(string.format("- %s criterion %s: removed here, kept on the peer", m.key, short(o.text)))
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
    end
  end

  pcall(src.refresh)
  local head = string.format("%s %s with %s: %d to the peer, %d from the peer, %d created here, %d created there, "
    .. "%d conflict(s), %d refused", dry and "Would sync" or "Synced", project, P, n.pushed, n.pulled,
    n.created_here, n.created_there, n.conflicts, n.refused)
  local out = { head }
  for i = 1, math.min(#lines, M.MAX_LINES) do out[#out + 1] = lines[i] end
  if #lines > M.MAX_LINES then out[#out + 1] = string.format("(%d more)", #lines - M.MAX_LINES) end
  if n.conflicts > 0 then out[#out + 1] = "conflicts are left as they are: prefer=native or prefer=peer picks a side" end
  return table.concat(out, "\n"), n
end

return M
