-- tracker_sync.lua -- two-way sync between the native tracker and a peer
-- tracker after the import (BPROJ-28, lua/tracker_sync.lua).
--
-- Two stores: boggart's native trk_* tables, and an in-process stand-in for
-- an MCP tracker server (the peer) answering tracker_<noun> calls in the
-- shapes such a server prints -- markdown tables for tracker_query, a bullet
-- list for projects -- so the sync reads the peer exactly as it reads a real
-- one, through tracker_core.mcp_tool.
--
--   both ways   status, title, priority, description and criterion results
--               changed on one side reach the other
--   conflicts   changed on both sides to different values: reported, nothing
--               written, reported again; prefer= picks a side
--   new         a ticket made on either side is created on the other under
--               the same key, or refused when the peer would hand out another
--   refusals    a close the native strict gate refuses is reported and retried;
--               a result copied from the peer (source=peer) proves nothing here
--   dry_run     says what would move and writes nothing
--   same key    one key made on both sides between syncs is two tickets: the
--               native one moves to a fresh key, both are kept
--   moves/sets  parent moves, tags, dependencies and commit links both ways
--   deletions   a ticket or criterion deleted on one side and untouched on the
--               other goes from both (the peer cancels: it has no delete)
--   order       sibling order (move before=) both ways, conflicts, dry run;
--               newcomers from both sides keep their places
--   automatic   every= puts the sync on the trigger clock; restore re-arms it
--   gate        sync is a remote write unless dry_run
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

bog.userdir = os.tmpname() .. "_boggart_tracker_sync"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_del("config.tracker.backend")

local tc = require("tracker_core")
local ts = require("tracker_sync")
tc.ensure_schema()

-- ---- the peer: a second store behind tracker_<noun> calls ------------------------------
-- order: every key in sibling order (one list; a parent's children are the
-- keys under it in list order). A reparent keeps the ticket's place, as the
-- real server keeps its sort_order; before= puts it in front of a sibling.
local peer = { next = 3, tasks = {}, crit = {}, crit_seq = 100, calls = {}, deps = {}, commits = {}, order = {} }
local PEER_STATUSES = { open = true, in_progress = true, blocked = true, done = true, cancelled = true }
local function ptask(key, title, status, priority, parent)
  peer.tasks[key] = { key = key, title = title, status = status or "open", priority = priority or 3,
                      description = "", kind = "task", parent = parent or "", tags = {}, created_at = "" }
  peer.crit[key] = peer.crit[key] or {}
  for _, k in ipairs(peer.order) do if k == key then return end end
  peer.order[#peer.order + 1] = key
end
local function padd_crit(key, text, test_ref)
  peer.crit_seq = peer.crit_seq + 1
  table.insert(peer.crit[key], { id = peer.crit_seq, text = text, test_ref = test_ref or "", result = "" })
  return peer.crit_seq
end
local function pcrit(id)
  for _, list in pairs(peer.crit) do for _, c in ipairs(list) do if c.id == id then return c end end end
end
local function esc(v) return (tostring(v):gsub("|", "\\|")) end
local function table_text(cols, rows)
  local out = { "**Tracker**", "", "| " .. table.concat(cols, " | ") .. " |" }
  local sep = {}
  for i = 1, #cols do sep[i] = "---" end
  out[#out + 1] = "| " .. table.concat(sep, " | ") .. " |"
  for _, r in ipairs(rows) do
    local cells = {}
    for i, c in ipairs(cols) do cells[i] = esc(r[c] or "") end
    out[#out + 1] = "| " .. table.concat(cells, " | ") .. " |"
  end
  out[#out + 1] = ""
  out[#out + 1] = string.format("*Rows 1-%d of %d*", #rows, #rows)
  return table.concat(out, "\n")
end
local function sorted_keys()
  local ks = {}
  for k in pairs(peer.tasks) do ks[#ks + 1] = k end
  table.sort(ks, function(a, b) return tonumber(a:match("%d+$")) < tonumber(b:match("%d+$")) end)
  return ks
end
local function serve(tool, a)
  peer.calls[#peer.calls + 1] = { tool = tool, args = a }
  if tool == "tracker_project" and a.action == "list" then
    return "**Projects (1):**\n- **SYN** Synced (policy=advisory, next=SYN-" .. peer.next .. ")"
  elseif tool == "tracker_query" and a.view == "tasks" then
    -- the real server's order: depth, then sibling order
    local function depth(k)
      local d, t = 0, peer.tasks[k]
      while t and t.parent ~= "" do d = d + 1; t = peer.tasks[t.parent] end
      return d
    end
    local ks, idx = {}, {}
    for i, k in ipairs(peer.order) do if peer.tasks[k] then ks[#ks + 1] = k; idx[k] = i end end
    table.sort(ks, function(x, y)
      if depth(x) ~= depth(y) then return depth(x) < depth(y) end
      return idx[x] < idx[y]
    end)
    local rows = {}
    for _, k in ipairs(ks) do
      local t = peer.tasks[k]
      local tags = {}
      for g in pairs(t.tags) do tags[#tags + 1] = g end
      table.sort(tags)
      rows[#rows + 1] = { key = k, project = "SYN", parent = t.parent, kind = t.kind, status = t.status,
                          priority = t.priority, title = t.title, description = t.description,
                          tags = table.concat(tags, ","), created_at = t.created_at }
    end
    return table_text({ "key", "project", "parent", "depth", "kind", "status", "priority", "title", "description",
                        "tags", "created_at" }, rows)
  elseif tool == "tracker_query" and a.view == "deps" then
    local rows = {}
    for _, k in ipairs(sorted_keys()) do
      for _, d in ipairs(peer.deps[k] or {}) do rows[#rows + 1] = { task = k, depends_on = d } end
    end
    return table_text({ "task", "depends_on", "depends_on_status", "created_at" }, rows)
  elseif tool == "tracker_query" and a.view == "commits" then
    local rows = {}
    for _, k in ipairs(sorted_keys()) do
      for _, c in ipairs(peer.commits[k] or {}) do
        rows[#rows + 1] = { task = k, commit = c.commit, repo = c.repo, message = c.message }
      end
    end
    return table_text({ "task", "commit", "repo", "message", "linked_at" }, rows)
  elseif tool == "tracker_task" and a.action == "move" then
    local t = peer.tasks[a.key]
    if not t then return nil, "no such task" end
    if a.to_root then t.parent = ""
    elseif a.parent then
      if not peer.tasks[a.parent] then return nil, "no such parent" end
      t.parent = a.parent
    end
    if a.before then
      local b = peer.tasks[a.before]
      if not b or b.parent ~= t.parent then return nil, a.before .. " is not a sibling of " .. a.key end
      for i, k in ipairs(peer.order) do if k == a.key then table.remove(peer.order, i); break end end
      for i, k in ipairs(peer.order) do if k == a.before then table.insert(peer.order, i, a.key); break end end
    end
    return "Moved `" .. a.key .. "`"
  elseif tool == "tracker_tag" then
    local t = peer.tasks[a.key]
    if not t then return nil, "no such task" end
    t.tags[a.tag] = (a.action == "add") or nil
    return "Tag " .. a.action
  elseif tool == "tracker_deps" and (a.action == "add" or a.action == "remove") then
    if not peer.tasks[a.depends_on] then return nil, "no such task " .. tostring(a.depends_on) end
    local l = peer.deps[a.key] or {}
    peer.deps[a.key] = l
    for i, d in ipairs(l) do if d == a.depends_on then table.remove(l, i); break end end
    if a.action == "add" then l[#l + 1] = a.depends_on end
    return "Deps " .. a.action
  elseif tool == "tracker_commits" and a.action == "link" then
    peer.commits[a.key] = peer.commits[a.key] or {}
    table.insert(peer.commits[a.key], { commit = a.commit, repo = a.repo, message = a.message })
    return "Linked"
  elseif tool == "tracker_criteria" and a.action == "remove" then
    for _, list in pairs(peer.crit) do
      for i, c in ipairs(list) do if c.id == a.criterion_id then table.remove(list, i); return "Removed" end end
    end
    return nil, "no such criterion"
  elseif tool == "tracker_query" and a.view == "criteria" then
    local rows = {}
    for _, k in ipairs(sorted_keys()) do
      for _, c in ipairs(peer.crit[k]) do
        rows[#rows + 1] = { task = k, id = c.id, text = c.text, test_ref = c.test_ref, last_result = c.result }
      end
    end
    return table_text({ "task", "id", "text", "test_ref", "last_result", "last_run_at" }, rows)
  elseif tool == "tracker_status" then
    local t = peer.tasks[a.key]
    if not t then return nil, "no such task" end
    if not PEER_STATUSES[a.status] then return nil, "status must be open/in_progress/blocked/done/cancelled" end
    t.status = a.status
    return "Status `" .. a.key .. "` -> " .. a.status
  elseif tool == "tracker_task" and a.action == "update" then
    local t = peer.tasks[a.key]
    for _, f in ipairs{ "title", "priority", "description" } do if a[f] ~= nil then t[f] = a[f] end end
    return "Updated `" .. a.key .. "`"
  elseif tool == "tracker_task" and a.action == "create" then
    local key = "SYN-" .. peer.next
    peer.next = peer.next + 1
    ptask(key, a.title, "open", a.priority, a.parent)
    peer.tasks[key].description = a.description or ""
    return "Created `" .. key .. "` [task/open] P3 " .. a.title
  elseif tool == "tracker_criteria" and a.action == "record" then
    local c = pcrit(a.criterion_id)
    if not c then return nil, "no such criterion" end
    c.result = a.result
    return "Recorded"
  elseif tool == "tracker_criteria" and a.action == "add" then
    return "Added criterion #" .. padd_crit(a.key, a.text, a.test_ref)
  end
  return nil, "mock has no " .. tool .. " " .. tostring(a.action)
end
tc.mcp_tool = serve
bog.store.kv_set(tc.MCP_SERVER_KEY, "peer")

local function S(a) a = a or {}; a.noun = "sync"; a.project = a.project or "SYN"; return tc.call(a) end
local function native(key) return tc.task_row(key) end
local function writes()
  local n = 0
  for _, c in ipairs(peer.calls) do
    if c.tool ~= "tracker_query" and not (c.tool == "tracker_project" and c.args.action == "list") then n = n + 1 end
  end
  return n
end

-- ---- the same project on both sides, as an import leaves it ----------------------------------
tc.native{ noun = "project", action = "create", key = "SYN", name = "Synced", close_policy = "strict" }
tc.native{ noun = "task", action = "create", project = "SYN", title = "First" }
tc.native{ noun = "task", action = "create", project = "SYN", title = "Second" }
tc.native{ noun = "criteria", action = "add", key = "SYN-2", text = "it works", test_ref = "tests/x::works" }
ptask("SYN-1", "First"); ptask("SYN-2", "Second"); padd_crit("SYN-2", "it works", "tests/x::works")

iserr(S{ project = "NOPE" }, "an unknown native project is an error")
local out = S()
has(out, "Synced SYN with mcp:peer: 0 to the peer, 0 from the peer", "a first sync of equal stores moves nothing")
has(out, "0 conflict(s)", "and finds no conflict")
eq(writes(), 0, "and writes nothing to the peer")

-- ---- one side changed: it reaches the other --------------------------------------------------
tc.native{ noun = "status", key = "SYN-1", status = "in_progress" }
tc.native{ noun = "task", action = "update", key = "SYN-1", description = "now with detail" }
peer.tasks["SYN-2"].title = "Second, renamed there"
peer.tasks["SYN-2"].priority = 1
local before = writes()
out = S{ dry_run = true }
has(out, "Would sync SYN", "dry_run says what it would do")
eq(writes(), before, "dry_run writes nothing to the peer")
eq(native("SYN-2").title, "Second", "nor here")
out = S()
eq(peer.tasks["SYN-1"].status, "in_progress", "a native status change reaches the peer")
eq(peer.tasks["SYN-1"].description, "now with detail", "so does a description")
eq(native("SYN-2").title, "Second, renamed there", "a title changed on the peer reaches native")
eq(native("SYN-2").priority, 1, "so does a priority")
has(out, "2 to the peer, 2 from the peer", "the counts say so")
out = S()
has(out, "0 to the peer, 0 from the peer", "a second run finds nothing left to move")

-- ---- criteria results ------------------------------------------------------------------------
peer.crit["SYN-2"][1].result = "pass"
out = S()
local c = bog.db:query("SELECT * FROM trk_criteria WHERE text = 'it works'")[1]
eq(c.last_result, "pass", "a result recorded on the peer reaches native")
eq(c.source, "peer", "stamped as copied from the peer")
has(tc.native{ noun = "criteria", action = "list", key = "SYN-2" }, "[peer]", "and shown so")
tc.native{ noun = "criteria", action = "add", key = "SYN-2", text = "it is fast", test_ref = "tests/x::fast" }
local fast = bog.db:query("SELECT id FROM trk_criteria WHERE text = 'it is fast'")[1].id
tc.record_result(fast, "fail", "runner")
out = S()
eq(#peer.crit["SYN-2"], 2, "a criterion added natively is added on the peer")
eq(peer.crit["SYN-2"][2].result, "fail", "with its result")
padd_crit("SYN-1", "peer-side check")
S()
has(tc.native{ noun = "criteria", action = "list", key = "SYN-1" }, "peer-side check", "a criterion added on the peer is added here")

-- ---- refusals: the strict close gate still holds ----------------------------------------------
peer.tasks["SYN-2"].status = "done"
out = S()
has(out, "SYN-2 status: this tracker refused", "a peer close the strict gate refuses is reported")
has(out, "copied from another tracker", "and says the peer's pass proves nothing here")
eq(native("SYN-2").status, "open", "the ticket stays open")
out = S()
has(out, "SYN-2 status: this tracker refused", "and it is retried, not forgotten")
tc.native{ noun = "status", key = "SYN-1", status = "in_review" }
out = S()
has(out, "SYN-1 status: the peer refused", "a status the peer does not have is refused there and reported")
tc.native{ noun = "status", key = "SYN-1", status = "in_progress" }

-- ---- conflicts ------------------------------------------------------------------------------
tc.native{ noun = "task", action = "update", key = "SYN-1", priority = 2 }
peer.tasks["SYN-1"].priority = 5
before = writes()
out = S()
has(out, "SYN-1 priority: CONFLICT native='2' peer='5' (was '3')", "both changed differently is a conflict")
eq(native("SYN-1").priority, 2, "nothing written here")
eq(peer.tasks["SYN-1"].priority, 5, "nor there")
out = S()
has(out, "CONFLICT", "it is reported again until someone picks")
out = S{ prefer = "peer" }
eq(native("SYN-1").priority, 5, "prefer=peer takes the peer's value")
has(S(), "0 conflict(s)", "and the conflict is gone")
iserr(S{ prefer = "both" }, "an unknown prefer is an error")

-- ---- new tickets on either side --------------------------------------------------------------
ptask("SYN-3", "Made on the peer", "blocked", 2, "SYN-1"); peer.next = 4
out = S()
has(out, "SYN-3: new on the peer, created here", "a ticket new on the peer is created here")
eq(native("SYN-3").status, "blocked", "with its status")
has(tc.native{ noun = "task", action = "get", key = "SYN-3" }, "parent: `SYN-1`", "and its parent")
has(tc.native{ noun = "task", action = "create", project = "SYN", title = "Made here" }, "`SYN-4`",
    "native keys continue after the peer's")
tc.native{ noun = "status", key = "SYN-4", status = "in_progress" }
out = S()
has(out, "SYN-4: new here, created on the peer", "a ticket new here is created on the peer")
eq(peer.tasks["SYN-4"] and peer.tasks["SYN-4"].title, "Made here", "under the same key")
eq(peer.tasks["SYN-4"].status, "in_progress", "and its status follows")
-- the peer hands out SYN-5 to something of its own first: a native SYN-5 must not be sent
ptask("SYN-5", "Peer's own five"); peer.next = 6
peer.tasks["SYN-5"].created_at = "2026-01-01T00:00:00.123456+00:00"
tc.native{ noun = "task", action = "create", project = "SYN", title = "Also five?" }
-- the native SYN-5 was made before the sync saw the peer's: same key, two
-- tickets, told apart by when each was made
out = S()
has(out, "SYN-5: made on both sides as two tickets; the native one moved to SYN-6",
    "the same key made on both sides is two tickets, not a conflict")
ok(not out:find("CONFLICT", 1, true), "and nothing is reported as a conflict")
eq(native("SYN-6").title, "Also five?", "the native one keeps its content under the new key")
eq(native("SYN-5").title, "Peer's own five", "the peer's one is taken under its key")
eq(peer.tasks["SYN-6"] and peer.tasks["SYN-6"].title, "Also five?", "and the moved one reaches the peer")
has(S(), "0 re-keyed", "a second run moves nothing")
tc.native{ noun = "task", action = "create", project = "SYN", title = "Seven here" }
tc.native{ noun = "task", action = "create", project = "SYN", title = "Eight here" }
peer.next = 9
out = S()
has(out, "SYN-7: new here, not created on the peer: its next key is SYN-9",
    "a ticket is not created on a peer that would give it another key")
ok(peer.tasks["SYN-7"] == nil, "and the peer got nothing")

-- ---- parent moves ----------------------------------------------------------------------------
tc.native{ noun = "task", action = "move", key = "SYN-2", parent = "SYN-1" }
out = S()
eq(peer.tasks["SYN-2"].parent, "SYN-1", "a parent move here reaches the peer")
peer.tasks["SYN-3"].parent = ""
S()
ok(native("SYN-3").parent_id == nil, "a move to the root on the peer reaches native")
has(S(), "0 to the peer, 0 from the peer", "moves settle")

-- ---- tags ------------------------------------------------------------------------------------
tc.native{ noun = "tag", action = "add", key = "SYN-1", tag = "ui" }
peer.tasks["SYN-2"].tags.perf = true
S()
ok(peer.tasks["SYN-1"].tags.ui, "a tag added here is added on the peer")
has(tc.native{ noun = "task", action = "get", key = "SYN-2" }, "tags: perf", "a tag added on the peer is added here")
peer.tasks["SYN-1"].tags.ui = nil
tc.native{ noun = "tag", action = "remove", key = "SYN-2", tag = "perf" }
S()
ok(not tc.native{ noun = "task", action = "get", key = "SYN-1" }:find("tags: ui", 1, true),
   "a tag removed on the peer is removed here")
ok(not peer.tasks["SYN-2"].tags.perf, "a tag removed here is removed on the peer")
has(S(), "0 to the peer, 0 from the peer", "tags settle")

-- ---- dependencies ------------------------------------------------------------------------------
tc.native{ noun = "deps", action = "add", key = "SYN-4", depends_on = "SYN-1" }
peer.deps["SYN-3"] = { "SYN-2" }
S()
eq(peer.deps["SYN-4"] and peer.deps["SYN-4"][1], "SYN-1", "a dependency added here reaches the peer")
has(tc.native{ noun = "task", action = "get", key = "SYN-3" }, "depends on: `SYN-2`",
    "a dependency added on the peer is added here")
peer.deps["SYN-4"] = {}
S()
ok(not tc.native{ noun = "task", action = "get", key = "SYN-4" }:find("depends on", 1, true),
   "a dependency removed on the peer is removed here")
has(S(), "0 to the peer, 0 from the peer", "dependencies settle")

-- ---- commit links ------------------------------------------------------------------------------
tc.native{ noun = "commits", action = "link", key = "SYN-1", repo = "/r", commit = "abcdef1234567890", message = "fix" }
peer.commits["SYN-2"] = { { commit = "1234567", repo = "/r", message = "peer fix" } }
S()
eq(peer.commits["SYN-1"] and peer.commits["SYN-1"][1].commit, "abcdef1234567890", "a commit linked here is linked on the peer")
has(tc.native{ noun = "task", action = "get", key = "SYN-2" }, "1234567 peer fix", "a commit linked on the peer is linked here")
peer.commits["SYN-1"][1].commit = "abcdef12"   -- the peer prints an abbreviated hash
has(S(), "0 to the peer, 0 from the peer", "links settle, matched by hash prefix")

-- ---- deletions -------------------------------------------------------------------------------
-- a criterion removed on one side, unchanged on the other, goes from both
local function crit_texts(key)
  local t = {}
  for _, c in ipairs(peer.crit[key] or {}) do t[#t + 1] = c.text end
  return table.concat(t, ";")
end
for i, c in ipairs(peer.crit["SYN-1"]) do if c.text == "peer-side check" then table.remove(peer.crit["SYN-1"], i) end end
local fast_id = bog.db:query("SELECT id FROM trk_criteria WHERE text = 'it is fast'")[1].id
tc.native{ noun = "criteria", action = "remove", criterion_id = fast_id }
out = S()
ok(not tc.native{ noun = "criteria", action = "list", key = "SYN-1" }:find("peer-side check", 1, true),
   "a criterion removed on the peer is removed here")
eq(crit_texts("SYN-2"), "it works", "a criterion removed here is removed on the peer")
-- a ticket deleted on the peer, untouched here, is deleted here with what hangs off it
peer.tasks["SYN-3"] = nil; peer.crit["SYN-3"] = nil; peer.deps["SYN-3"] = nil
out = S()
has(out, "SYN-3: deleted on the peer, deleted here", "a ticket deleted on the peer is reported")
ok(native("SYN-3") == nil, "and deleted here")
eq(bog.db:query("SELECT count(*) AS n FROM trk_deps d LEFT JOIN trk_tasks t ON t.id = d.task_id WHERE t.id IS NULL")[1].n, 0,
   "its dependencies went with it")
-- one changed here since is kept: the edit wins
tc.native{ noun = "task", action = "update", key = "SYN-6", title = "Edited here" }
peer.tasks["SYN-6"] = nil
out = S()
has(out, "SYN-6: deleted on the peer, changed here since (left as it is)", "an edited ticket is not deleted")
ok(native("SYN-6") ~= nil, "and is still here")
-- a ticket deleted here: the peer has no delete, so it is cancelled there, once
local four = native("SYN-4")
bog.db:run("DELETE FROM trk_deps WHERE task_id = ? OR depends_on = ?", { four.id, four.id })
bog.db:run("DELETE FROM trk_tasks WHERE id = ?", { four.id })
out = S()
has(out, "SYN-4: deleted here; the peer has no delete, so it is cancelled there", "a ticket deleted here is reported")
eq(peer.tasks["SYN-4"].status, "cancelled", "and cancelled on the peer")
ok(not S():find("SYN-4", 1, true), "and not reported again")

-- ---- sibling order ---------------------------------------------------------------------------
-- A parent and three children made on the peer come over in the peer's order.
local OP = "SYN-" .. peer.next
ptask(OP, "Order parent")
local kid = {}
for i = 1, 3 do kid[i] = "SYN-" .. (peer.next + i); ptask(kid[i], "Kid " .. i, "open", 3, OP) end
peer.next = peer.next + 4
local function peer_kids(parent)
  local l = {}
  for _, k in ipairs(peer.order) do
    if peer.tasks[k] and peer.tasks[k].parent == parent then l[#l + 1] = k end
  end
  return table.concat(l, ",")
end
local function native_kids(parent)
  local l = {}
  for _, r in ipairs(bog.db:query([[SELECT t.key FROM trk_tasks t JOIN trk_tasks p ON p.id = t.parent_id
                                    WHERE p.key = ? ORDER BY t.sort_order, t.seq]], { parent })) do
    l[#l + 1] = r.key
  end
  return table.concat(l, ",")
end
local K1, K2, K3 = kid[1], kid[2], kid[3]
S()
eq(native_kids(OP), K1 .. "," .. K2 .. "," .. K3, "children made on the peer arrive in its order")
-- reordered here: the peer follows
tc.native{ noun = "task", action = "move", key = K3, before = K1 }
out = S()
has(out, OP .. " children order: to the peer", "a reorder here is reported")
eq(peer_kids(OP), K3 .. "," .. K1 .. "," .. K2, "and the peer's children follow it")
ok(not S():find("children order", 1, true), "and a second sync has nothing to move")
-- reordered on the peer: this side follows
serve("tracker_task", { action = "move", key = K2, before = K3 })
out = S()
has(out, OP .. " children order: from the peer", "a reorder on the peer is reported")
eq(native_kids(OP), K2 .. "," .. K3 .. "," .. K1, "and the native children follow it")
-- a dry run says so and moves nothing
tc.native{ noun = "task", action = "move", key = K1, before = K2 }
out = S{ dry_run = true }
has(out, OP .. " children order: to the peer", "a dry run reports the reorder")
eq(peer_kids(OP), K2 .. "," .. K3 .. "," .. K1, "and moves nothing")
-- reordered differently on both sides: a conflict, until prefer= picks
serve("tracker_task", { action = "move", key = K3, before = K2 })
out = S()
has(out, OP .. " children order: CONFLICT", "two different reorders are a conflict")
eq(native_kids(OP), K1 .. "," .. K2 .. "," .. K3, "nothing moved here")
eq(peer_kids(OP), K3 .. "," .. K2 .. "," .. K1, "nor on the peer")
has(S(), OP .. " children order: CONFLICT", "and it is reported again")
out = S{ prefer = "peer" }
has(out, OP .. " children order: from the peer", "prefer=peer takes the peer's order")
eq(native_kids(OP), K3 .. "," .. K2 .. "," .. K1, "here")
has(S(), "0 conflict(s)", "and the conflict is gone")
-- reorder and merge_order on their own
local moves = {}
local okr, _, nm = ts.reorder({ "a", "b", "c", "d" }, { "d", "a", "b", "c" },
  function(x, y) moves[#moves + 1] = x .. "<" .. y; return true end)
ok(okr and nm == 1 and moves[1] == "d<a", "one ticket moved to the front is one move -- " .. table.concat(moves, " "))
moves = {}
ts.reorder({ "a", "b", "c" }, { "a", "b", "c" }, function(x, y) moves[#moves + 1] = x; return true end)
eq(#moves, 0, "an order already in place makes no moves")
local function mo(...) local r = ts.merge_order(...); return r and table.concat(r, ",") or "conflict" end
eq(mo({ "a", "b" }, { "a", "b", "n" }, { "p", "a", "b" }, { n = "native", p = "peer" }), "p,a,b,n",
   "newcomers from both sides each keep their own side's place")
eq(mo({ "a", "b", "c" }, { "c", "a", "b" }, { "a", "b", "c" }, {}), "c,a,b", "a change on one side wins")
eq(mo({ "a", "b", "c" }, { "c", "a", "b" }, { "b", "a", "c" }, {}), "conflict", "changes on both sides conflict")
eq(mo({}, { "a", "b" }, { "b", "a" }, {}), "conflict", "a first sync of unequal orders is a conflict")
eq(mo({}, { "a", "b" }, { "b", "a" }, {}, "native"), "a,b", "unless prefer= picks")
eq(mo({ "a", "x", "b" }, { "b", "a" }, { "a", "b" }, {}), "b,a", "a key gone since the base does not count")

-- ---- automatic sync --------------------------------------------------------------------------
local trig = require("triggers")
iserr(S{ every = "5" }, "a schedule faster than the floor is an error")
iserr(S{ project = "NOPE", every = "60" }, "a schedule needs a native project")
has(S{ every = "60" }, "Automatic sync of SYN with mcp:peer every 60s", "every= sets a schedule")
ok(trig.list["tracker-sync:SYN"] ~= nil, "on the trigger clock")
ok(tc.remote_write{ noun = "sync", project = "SYN", every = "60" }, "setting a schedule is a remote write")
ok(not tc.remote_write{ noun = "sync", scheduled = true }, "listing them is a read")
peer.tasks["SYN-1"].title = "Renamed while nobody watched"
local saved_sched = bog.sched
bog.sched = nil   -- run inline, so the test sees the result now
trig.tick(os.time() + 61)
bog.sched = saved_sched
eq(native("SYN-1").title, "Renamed while nobody watched", "the trigger clock runs the sync")
has(S{ scheduled = true }, "SYN with mcp:peer every 60s -- last", "and the listing shows its last run")
trig.remove("tracker-sync:SYN", true)
eq(ts.restore(), 1, "a restart re-arms the saved schedule")
ok(trig.list["tracker-sync:SYN"] ~= nil, "on the clock again")
has(S{ every = "off" }, "Automatic sync of SYN is off", "every=off clears it")
ok(trig.list["tracker-sync:SYN"] == nil, "and takes it off the clock")
eq(ts.restore(), 0, "and it stays off after a restart")

-- ---- the gate ---------------------------------------------------------------------------------
ok(tc.remote_write{ noun = "sync", project = "SYN" }, "sync is a remote write")
ok(not tc.remote_write{ noun = "sync", project = "SYN", dry_run = true }, "a dry run is a read")
local ms = ts.merge_set({ a = true, b = true }, { a = true, c = true }, { b = true, d = true })
ok(table.concat(ms.add_there, ",") == "c" and table.concat(ms.rm_there, ",") == "b"
   and table.concat(ms.add_here, ",") == "d" and table.concat(ms.rm_here, ",") == "a", "merge_set's table")
ok(ts.decide(nil, "a", "a") == "agree" and ts.decide("a", "a", "b") == "pull" and ts.decide("a", "b", "a") == "push"
   and ts.decide("a", "b", "c") == "conflict" and ts.decide(nil, "b", "c", "native") == "push", "decide's table")

if failed == 0 then
  io.write(string.format("ok  tracker_sync: %d checks\n", passed))
else
  io.write(string.format("FAILED: %d assertion(s), %d passed\n", failed, passed)); os.exit(1)
end
