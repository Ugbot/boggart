-- sessionlog.lua -- event-sourced session state over the record envelope
-- (bog.store.records). A session's transcript is an append-only sequence of
-- ENTRIES; replaying a run's entries reconstructs the transcript, and FORKING
-- clones a run's entries under a new run id (a new lane) so a branch diverges
-- without duplicating anything up front. This is Phase 2's foundation: the same
-- records that carry telemetry now carry history, and the reducer that replays
-- them REJECTS an impossible sequence rather than silently repairing it -- a
-- resume is trustworthy or it fails loudly.
--
-- Additive: the existing sessions.messages blob checkpoint is unchanged; entries
-- are written alongside it by M.sync at every turn checkpoint (bog.save_session
-- and the agent checkpoint in thread.lua), so the log keeps up with the turn
-- instead of being written only by /fork.
local M = {}

local function decode(s)
  if not s or s == "" then return {} end
  local ok, d = pcall(function() return bog.json.decode(s) end)
  return (ok and type(d) == "table") and d or {}
end

-- Append one transcript entry (a message) to a run's log. Order is the record
-- id (monotonic). Returns the record result.
local function session_scope(run_id)
  if not (bog and bog.db) then return nil end
  local tables=bog.db:query("SELECT name FROM sqlite_master WHERE type='table' AND name='sessions'")
  if tables and #tables>0 then
    local sessions=bog.db:query('SELECT project FROM sessions WHERE id=?',{run_id})
    if sessions and sessions[1] then return sessions[1].project or 'global' end
  end
  return nil
end

function M.append(run_id, agent_id, role, content, scope)
  local evidence=require("evidence")
  if scope==nil then scope=session_scope(run_id) end
  local payload=evidence.redact({role=role,content=content})
  local event,why=evidence.append{run_id=run_id,scope=scope,kind="session.entry",payload=payload,provenance={observation="transcript_append",agent_id=agent_id}}
  if not event and why~="evidence_disabled" then return nil,why end
  return bog.store.record_append("entry", {
    run_id = run_id, agent_id = agent_id,
    payload = payload,
  })
end

-- Append a whole message array (e.g. when seeding a fork or snapshotting).
function M.append_all(run_id, agent_id, messages, scope)
  for _, m in ipairs(messages or {}) do
    local ok,why=M.append(run_id, agent_id, m.role, m.content, scope)
    if not ok then return nil,why end
  end
  return #(messages or {})
end

-- Replay a run's entries into a message array, in append order. The reducer is
-- STRICT: an entry with no role (or non-table content) is corruption and is
-- refused -- returns nil, reason. A run with no entries replays to {} (a fresh
-- lane), which is valid.
function M.replay(run_id)
  if not pcall(require('evidence').assert_run,run_id) then return nil,'retention_scope_unavailable' end
  local rows = bog.store.records_for(run_id) or {}
  local msgs, last_id = {}, nil
  for _, r in ipairs(rows) do
    if r.kind == "entry_reset" then
      -- the transcript was rewritten (compaction, repair): what follows is
      -- the whole new transcript, so everything before it is superseded
      msgs = {}
    elseif r.kind == "entry" then
      local p = decode(r.payload)
      if type(p.role) ~= "string" or p.role == "" then
        return nil, "corrupt entry " .. tostring(r.id) .. ": missing role"
      end
      if p.content ~= nil and type(p.content) ~= "table" and type(p.content) ~= "string" then
        return nil, "corrupt entry " .. tostring(r.id) .. ": bad content type"
      end
      -- records_for returns id-ordered rows; a non-monotonic id would mean the
      -- log was rewritten out of order -- refuse it.
      if last_id and r.id <= last_id then
        return nil, "corrupt log: entry " .. tostring(r.id) .. " out of order"
      end
      last_id = r.id
      msgs[#msgs + 1] = { role = p.role, content = p.content }
    end
  end
  return msgs
end

-- count(run_id) -> the number of entries replay would return, without
-- decoding them: the entries after the last reset.
function M.count(run_id)
  local r = bog.db:query("SELECT COUNT(*) AS n FROM records WHERE run_id=? AND kind='entry' AND id > "
    .. "COALESCE((SELECT MAX(id) FROM records WHERE run_id=? AND kind='entry_reset'),0)", { run_id, run_id })
  return (r and r[1] and tonumber(r[1].n)) or 0
end

-- What this process last wrote for a run: n entries, the last being the
-- message table `last`. Comparing table identity is how sync notices the
-- transcript was rewritten under it (compaction builds new tables, a repair
-- inserts one mid-array) without re-encoding anything.
local synced = {}

local function has_pending(m)
  if type(m) ~= "table" or type(m.content) ~= "table" then return false end
  for _, b in ipairs(m.content) do
    if type(b) == "table" and b.type == "tool_result" and b.pending then return true end
  end
  return false
end

local function is_tool_results(m)
  if type(m) ~= "table" or m.role ~= "user" or type(m.content) ~= "table" then return false end
  for _, b in ipairs(m.content) do
    if type(b) == "table" and b.type == "tool_result" then return true end
  end
  return false
end

-- sync(run_id, agent_id, messages) -> appended | nil, why. Called at each turn
-- checkpoint. Appends only the messages past the high-water mark, so a
-- checkpoint costs the new messages, not the transcript. Entries are never
-- edited, so a message still being written is held back: one with an
-- in-flight (pending) tool result, and the trailing tool-results message,
-- which gains a block per tool and is finalised in place (api.run_tool_round).
-- If the transcript was rewritten under the log, an entry_reset record is
-- written and the whole settled transcript follows it.
function M.sync(run_id, agent_id, messages)
  if not (run_id and type(messages) == "table" and bog and bog.db and bog.store) then return 0 end
  local total = #messages
  local st = synced[run_id]
  local n
  if st then
    n = st.n
    if n > total or (n > 0 and messages[n] ~= st.last) then n = nil end
  else
    -- a new process (or a resumed session): trust the stored count unless
    -- the log is longer than what we hold, which only a rewrite explains
    n = M.count(run_id)
    if n > total then n = nil end
  end
  if n == nil then
    synced[run_id] = nil
    local ok, why = bog.store.record_append("entry_reset", { run_id = run_id, agent_id = agent_id })
    if not ok then return nil, why or "reset_failed" end
    n = 0
  end
  local k = total
  for i = n + 1, total do
    if has_pending(messages[i]) then k = i - 1; break end
  end
  if k == total and k > n and is_tool_results(messages[k]) then k = k - 1 end
  local scope = (k > n) and session_scope(run_id) or nil
  for i = n + 1, k do
    local m = messages[i]
    local ok, why = M.append(run_id, agent_id, m.role, m.content, scope)
    if not ok then
      synced[run_id] = { n = i - 1, last = messages[i - 1] }
      return nil, why
    end
  end
  local top = math.max(n, k)
  synced[run_id] = { n = top, last = messages[top] }
  return math.max(0, k - n)
end

-- for_resume(run_id, blob) -> messages, source, why. What a resume starts
-- from (BSWARM-41). The stored transcript (the sessions.messages blob,
-- checkpointed through the turn) is the default. A run whose entry log is
-- AHEAD of the blob (more messages: the blob's last checkpoint was lost) is
-- resumed from the log. A log the strict reducer refuses is not trusted: the
-- resume falls back to the blob and says so on one logged line, rather than
-- failing or quietly mixing the two. A run with no log uses the blob.
function M.for_resume(run_id, blob)
  blob = type(blob) == "table" and blob or {}
  -- one indexed probe, not a load: most sessions have no entry log
  local okq, hit = pcall(function()
    return bog.db:query("SELECT 1 AS x FROM records WHERE run_id=? AND kind='entry' LIMIT 1", { run_id })
  end)
  if not (okq and type(hit) == "table" and hit[1]) then return blob, "blob" end
  local msgs, why = M.replay(run_id)
  if not msgs then
    if tostring(why):find("corrupt", 1, true) then
      local line = "session " .. tostring(run_id) .. ": the session log is corrupt (" .. tostring(why)
        .. "); resuming from the stored transcript"
      if bog.log then pcall(bog.log, line) end
      if bog.events then bog.events.emit("session:log_fallback", { session = run_id, why = tostring(why) }) end
      return blob, "blob", line
    end
    return blob, "blob"
  end
  if #msgs > #blob then return msgs, "log" end
  return blob, "blob"
end

-- Fork: copy a run's entries under new_run_id (a new lane). The two lanes then
-- diverge as each appends its own entries. Returns the number copied, or nil,err
-- if the source log is corrupt (a fork of a broken log would inherit the break).
function M.fork(run_id, new_run_id)
  local msgs, err = M.replay(run_id)
  if not msgs then return nil, err end
  local scope=require('evidence').scope_for_run(run_id)
  return M.append_all(new_run_id, new_run_id, msgs,scope)
end

return M
