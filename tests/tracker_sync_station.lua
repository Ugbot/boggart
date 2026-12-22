-- tracker_sync_station.lua -- `tracker sync` with LLM Station's tracker as the
-- peer, over the ZMQ link (BPROJ-28, lua/tracker_sync.lua M.station_peer).
--
-- The peer here is an in-process stand-in for Station's `tracker` tool behind
-- stationlink.call. It prints what llm-station's TrackerTool prints (markdown
-- lists: `query view=tree`, `task get`, `criteria list`, project list) and
-- refuses what Station's flat ZMQ wire cannot carry (booleans, tables), so the
-- sync reads and writes it exactly as it would the daemon.
--
--   parsing     task get (description, recipe, tags, deps, commits) and
--               criteria list (results, test refs, arrows in text)
--   both ways   status, title, description, priority, parent moves, criteria
--               and results, tags, deps and commit links reach the other side
--   new         a ticket made on either side is created on the other
--   order       sibling order (task move before=) both ways
--   selection   peer=station, or the station backend with no server=; a
--               link that is down is an error, never an empty peer
--   automatic   every= with peer=station schedules a station sync
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

bog.userdir = os.tmpname() .. "_boggart_tracker_sync_station"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_del("config.tracker.backend")

-- ---- the stand-in for Station's `tracker` tool ---------------------------------------------
local S = { next = 1, tasks = {}, order = {}, cid = 500, crit = {}, calls = {}, up = true }
local STATUSES = { open = true, in_progress = true, blocked = true, in_review = true, done = true, cancelled = true }
local function line(t) return "- `" .. t.key .. "` [" .. t.status .. "] (" .. t.kind .. ", p" .. t.priority .. ") " .. t.title end
local function screate(title, parent, kind, prio, desc)
  local key = "STN-" .. S.next
  S.next = S.next + 1
  local t = { key = key, title = title, status = "open", kind = kind or "task", priority = prio or 3,
              description = desc or "", parent = parent or "", tags = {}, deps = {}, commits = {} }
  S.tasks[key] = t
  S.order[#S.order + 1] = key
  S.crit[key] = {}
  return t
end
local function children(parent)
  local out = {}
  for _, k in ipairs(S.order) do if S.tasks[k] and S.tasks[k].parent == parent then out[#out + 1] = S.tasks[k] end end
  return out
end
local function mark(c) return c.result == "pass" and "[x]" or (c.result == "fail" and "[!]" or "[ ]") end
local function find_crit(id)
  for k, l in pairs(S.crit) do for i, c in ipairs(l) do if c.cid == id then return c, l, i end end end
end

local function serve(p)
  local o = {}
  local function put(s) o[#o + 1] = s end
  local noun, action = p.noun, p.action
  if noun == "project" and action == "list" then
    return "**Projects (1)**\n- `STN` Station side — policy=advisory, next=`STN-" .. S.next .. "`\n"
  elseif noun == "query" and p.view == "tree" then
    put("**Tree — " .. p.project .. "**\n")
    local function walk(t, d)
      put(string.rep(" ", d * 2) .. "- `" .. t.key .. "` [" .. t.status .. "] " .. t.title .. "\n")
      for _, c in ipairs(children(t.key)) do walk(c, d + 1) end
    end
    for _, t in ipairs(children("")) do walk(t, 0) end
    return table.concat(o)
  elseif noun == "task" and action == "get" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task '" .. tostring(p.key) .. "'" end
    put("**`" .. t.key .. "` " .. t.title .. "**\n")
    put("status: " .. t.status .. " · kind: " .. t.kind .. " · priority: " .. t.priority .. " · depth: 0\n")
    if t.recipe then put("recipe: `" .. t.recipe .. "`\n") end
    if t.description ~= "" then put("\n" .. t.description .. "\n") end
    local kids = children(t.key)
    if #kids > 0 then
      put("\n**Children (" .. #kids .. "):**\n")
      for _, c in ipairs(kids) do put(line(c) .. "\n") end
    end
    if #S.crit[t.key] > 0 then
      put("\n**Criteria:**\n")
      for _, c in ipairs(S.crit[t.key]) do
        put(mark(c) .. " #" .. c.cid .. " " .. c.text .. (c.test_ref == "" and " (unlinked)" or "") .. "\n")
      end
    end
    if #t.tags > 0 then put("\ntags: " .. table.concat(t.tags, ", ") .. "\n") end
    if #t.deps > 0 then put("depends on: " .. table.concat(t.deps, ", ") .. "\n") end
    if #t.commits > 0 then
      put("\n**Commits:**\n")
      for _, c in ipairs(t.commits) do put("- " .. c.hash:sub(1, 10) .. " " .. c.message .. "\n") end
    end
    return table.concat(o)
  elseif noun == "task" and action == "create" then
    if p.parent and not S.tasks[p.parent] then return nil, "no such parent" end
    local t = screate(p.title, p.parent, p.kind, p.priority, p.description)
    return "Created " .. line(t):sub(3)
  elseif noun == "task" and action == "update" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task" end
    for _, f in ipairs{ "title", "description", "kind", "priority" } do if p[f] ~= nil then t[f] = p[f] end end
    return "Updated " .. line(t):sub(3)
  elseif noun == "task" and action == "move" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task" end
    if p.to_root == "true" then t.parent = ""
    elseif p.parent then
      if not S.tasks[p.parent] then return nil, "no such parent" end
      t.parent = p.parent
    end
    if p.before then
      local b = S.tasks[p.before]
      if not b or b.parent ~= t.parent then
        return nil, "before='" .. p.before .. "' is not a sibling under the target parent"
      end
      for i, k in ipairs(S.order) do if k == p.key then table.remove(S.order, i); break end end
      for i, k in ipairs(S.order) do if k == p.before then table.insert(S.order, i, p.key); break end end
    end
    return "Moved " .. line(t):sub(3) .. " (depth 0)"
  elseif noun == "status" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task" end
    if not STATUSES[p.status] then return nil, "bad status" end
    t.status = p.status
    return "Now " .. line(t):sub(3) .. "\n"
  elseif noun == "criteria" and action == "list" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task" end
    put("**Criteria for `" .. t.key .. "` (" .. #S.crit[t.key] .. ")**\n")
    for _, c in ipairs(S.crit[t.key]) do
      put(mark(c) .. " #" .. c.cid .. " " .. c.text .. (c.test_ref == "" and " (unlinked)" or (" → " .. c.test_ref)) .. "\n")
    end
    return table.concat(o)
  elseif noun == "criteria" and action == "add" then
    if not S.tasks[p.key] then return nil, "no such task" end
    S.cid = S.cid + 1
    table.insert(S.crit[p.key], { cid = S.cid, text = p.text, test_ref = p.test_ref or "", result = "" })
    return "Added criterion #" .. S.cid .. " to `" .. p.key .. "`"
  elseif noun == "criteria" and action == "record" then
    local c = find_crit(p.criterion_id)
    if not c then return nil, "no such criterion" end
    c.result = p.result
    return "Criterion #" .. p.criterion_id .. " updated."
  elseif noun == "criteria" and action == "remove" then
    local c, l, i = find_crit(p.criterion_id)
    if not c then return nil, "no such criterion" end
    table.remove(l, i)
    return "Criterion removed."
  elseif noun == "tag" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task" end
    for i, g in ipairs(t.tags) do if g == p.tag then table.remove(t.tags, i); break end end
    if action == "add" then t.tags[#t.tags + 1] = p.tag; table.sort(t.tags) end
    return (action == "add" and "Tagged `" or "Untagged `") .. t.key .. "`"
  elseif noun == "deps" then
    local t = S.tasks[p.key]
    if not (t and S.tasks[p.depends_on]) then return nil, "no such task" end
    for i, d in ipairs(t.deps) do if d == p.depends_on then table.remove(t.deps, i); break end end
    if action == "add" then t.deps[#t.deps + 1] = p.depends_on end
    return action == "add" and "Dependency added." or "Dependency removed."
  elseif noun == "commits" and action == "link" then
    local t = S.tasks[p.key]
    if not t then return nil, "no such task" end
    t.commits[#t.commits + 1] = { hash = p.commit, message = p.message or "" }
    return "Linked " .. p.commit:sub(1, 10) .. " → `" .. t.key .. "`"
  end
  return nil, "stand-in has no " .. tostring(noun) .. " " .. tostring(action)
end

package.loaded.stationlink = {
  active = function() return S.up end,
  call = function(tool, p)
    S.calls[#S.calls + 1] = p
    if tool ~= "tracker" then return nil, "station call failed: unknown tool " .. tostring(tool) end
    -- Station's flat wire carries strings and integers only
    for k, v in pairs(p) do
      if type(v) ~= "string" and math.type(v) ~= "integer" then
        return nil, "station call failed: parameter " .. k .. " is a " .. type(v)
      end
    end
    local out, e = serve(p)
    if not out then return nil, "station call failed: " .. e end
    return out
  end,
}

local tc = require("tracker_core")
local ts = require("tracker_sync")
tc.ensure_schema()

-- ---- parsing Station's text ----------------------------------------------------------------
local t = ts.parse_station_task(table.concat({
  "**`STN-9` A title with `ticks`**",
  "status: in_review · kind: story · priority: 2 · depth: 1",
  "recipe: `build`",
  "",
  "first line",
  "",
  "**not a section** and depends on: nothing",
  "",
  "**Children (1):**",
  "- `STN-10` [open] (task, p3) kid",
  "",
  "**Criteria:**",
  "[x] #4 works",
  "",
  "tags: perf, ui",
  "depends on: STN-1, STN-2",
  "",
  "**Commits:**",
  "- abcdef1234 fix the thing",
  "",
}, "\n"))
eq(t.key, "STN-9", "task get: key")
eq(t.title, "A title with `ticks`", "task get: title")
eq(t.status, "in_review", "task get: status")
eq(t.kind, "story", "task get: kind")
eq(t.priority, "2", "task get: priority")
eq(t.description, "first line\n\n**not a section** and depends on: nothing", "task get: a multi-line description")
eq(table.concat(t.tags, ","), "perf,ui", "task get: tags")
eq(table.concat(t.deps, ","), "STN-1,STN-2", "task get: deps")
eq(t.commits[1].hash, "abcdef1234", "task get: commit hash")
eq(t.commits[1].message, "fix the thing", "task get: commit message")
local t2 = ts.parse_station_task("**`STN-1` bare**\nstatus: open · kind: task · priority: 3 · depth: 0\n\ntext\ndepends on: STN-2\n")
eq(t2.description, "text", "a deps line right after the description ends it")
eq(table.concat(t2.deps, ","), "STN-2", "and is read as deps")
local t3 = ts.parse_station_task("**`STN-1` bare**\nstatus: open · kind: task · priority: 3 · depth: 0\n")
eq(t3.description, "", "no description")
local cs = ts.parse_station_criteria("**Criteria for `STN-1` (3)**\n[x] #7 a → b → tests/x.lua\n[!] #8 fails (unlinked)\n[ ] #9 plain → t\n")
eq(#cs, 3, "criteria list: three")
eq(cs[1].text, "a → b", "criteria: text keeps an arrow of its own")
eq(cs[1].test_ref, "tests/x.lua", "criteria: the test ref follows the last arrow")
eq(cs[1].result, "pass", "criteria: [x] is pass")
eq(cs[2].text, "fails", "criteria: (unlinked) is not text")
eq(cs[2].result, "fail", "criteria: [!] is fail")
eq(cs[3].result, "", "criteria: [ ] is no result")

-- ---- the same project on both sides --------------------------------------------------------
tc.native{ noun = "project", action = "create", key = "STN", name = "Station side", close_policy = "advisory" }
tc.native{ noun = "task", action = "create", project = "STN", title = "First" }
tc.native{ noun = "task", action = "create", project = "STN", title = "Second", parent = "STN-1" }
tc.native{ noun = "criteria", action = "add", key = "STN-2", text = "it works", test_ref = "tests/x::works" }
screate("First"); screate("Second", "STN-1")
S.cid = S.cid + 1
table.insert(S.crit["STN-2"], { cid = S.cid, text = "it works", test_ref = "tests/x::works", result = "" })

local function sync(a) a = a or {}; a.noun = "sync"; a.project = "STN"; a.peer = a.peer or "station"; return tc.call(a) end

local out = sync()
has(out, "Synced STN with station: 0 to the peer, 0 from the peer", "a first sync of equal stores moves nothing")
has(out, "0 conflict(s)", "and finds no conflict")

-- ---- fields both ways ----------------------------------------------------------------------
tc.native{ noun = "status", key = "STN-1", status = "in_progress" }
tc.native{ noun = "task", action = "update", key = "STN-1", priority = 2 }
S.tasks["STN-2"].title = "Second, renamed there"
S.tasks["STN-2"].description = "detail\nover two lines"
out = sync()
has(out, "2 to the peer, 2 from the peer", "two fields each way")
eq(S.tasks["STN-1"].status, "in_progress", "a status set here reaches Station")
eq(S.tasks["STN-1"].priority, 2, "a priority set here reaches Station as an integer")
eq(tc.task_row("STN-2").title, "Second, renamed there", "a title set on Station comes here")
eq(tc.task_row("STN-2").description, "detail\nover two lines", "and a multi-line description")
has(sync(), "0 to the peer, 0 from the peer", "a second run moves nothing")

-- ---- criteria --------------------------------------------------------------------------------
S.crit["STN-2"][1].result = "pass"
tc.native{ noun = "criteria", action = "add", key = "STN-1", text = "fast", test_ref = "tests/x::fast" }
out = sync()
has(tc.native{ noun = "criteria", action = "list", key = "STN-2" }, "[peer]", "a Station result comes here as source=peer")
eq(#S.crit["STN-1"], 1, "a criterion added here is added on Station")
eq(S.crit["STN-1"][1].test_ref, "tests/x::fast", "with its test ref")
has(sync(), "0 to the peer, 0 from the peer", "criteria settle")

-- ---- moves, tags, deps, commits ------------------------------------------------------------
S.tasks["STN-2"].parent = ""
tc.native{ noun = "tag", action = "add", key = "STN-1", tag = "ui" }
S.tasks["STN-2"].tags = { "perf" }
tc.native{ noun = "deps", action = "add", key = "STN-2", depends_on = "STN-1" }
tc.native{ noun = "commits", action = "link", key = "STN-1", repo = "/r", commit = "abcdef1234567890", message = "fix" }
S.tasks["STN-2"].commits = { { hash = "1234567890abcdef", message = "station fix" } }
out = sync()
ok(not tc.native{ noun = "task", action = "get", key = "STN-2" }:find("parent:", 1, true),
  "a move to the root on Station is made here -- got: " .. out)
eq(table.concat(S.tasks["STN-1"].tags, ","), "ui", "a tag added here reaches Station")
has(tc.native{ noun = "task", action = "get", key = "STN-2" }, "perf", "a tag added on Station comes here")
eq(table.concat(S.tasks["STN-2"].deps, ","), "STN-1", "a dependency added here reaches Station")
eq(S.tasks["STN-1"].commits[1] and S.tasks["STN-1"].commits[1].hash, "abcdef1234567890", "a commit link reaches Station")
has(tc.native{ noun = "task", action = "get", key = "STN-2" }, "1234567890", "a Station commit link comes here")
has(sync(), "0 to the peer, 0 from the peer", "moves, sets and links settle (10-char hashes match by prefix)")

-- ---- new tickets ---------------------------------------------------------------------------
screate("Made on Station", "STN-1", "subtask", 4, "station detail")
out = sync()
has(out, "STN-3: new on the peer, created here", "a ticket new on Station is created here")
local r3 = tc.task_row("STN-3")
eq(r3 and r3.title, "Made on Station", "with its title")
has(tc.native{ noun = "task", action = "get", key = "STN-3" }, "parent: `STN-1`", "and its parent")
has(tc.native{ noun = "task", action = "create", project = "STN", title = "Made here", priority = 1 }, "`STN-4`",
  "a native ticket takes the next key")
out = sync()
has(out, "STN-4: new here, created on the peer", "a ticket new here is created on Station")
eq(S.tasks["STN-4"] and S.tasks["STN-4"].priority, 1, "with its priority")
has(sync(), "0 to the peer, 0 from the peer", "new tickets settle")

-- ---- sibling order -------------------------------------------------------------------------
local function station_roots()
  local l = {}
  for _, c in ipairs(children("")) do l[#l + 1] = c.key end
  return table.concat(l, ",")
end
local function native_roots()
  local l = {}
  for _, r in ipairs(bog.db:query([[SELECT key FROM trk_tasks WHERE project = 'STN' AND parent_id IS NULL
                                    ORDER BY sort_order, seq]])) do l[#l + 1] = r.key end
  return table.concat(l, ",")
end
eq(station_roots(), native_roots(), "both sides start in the same top-level order")
tc.native{ noun = "task", action = "move", key = "STN-4", before = "STN-1" }
out = sync()
has(out, "STN top-level order: to the peer", "a reorder here is sent to Station")
eq(station_roots(), "STN-4,STN-1,STN-2", "with before= over the wire")
serve({ noun = "task", action = "move", key = "STN-2", before = "STN-4" })
out = sync()
has(out, "STN top-level order: from the peer", "a reorder on Station comes here")
eq(native_roots(), "STN-2,STN-4,STN-1", "in Station's order")
has(sync(), "0 to the peer, 0 from the peer", "the order settles")

-- ---- choosing the peer ---------------------------------------------------------------------
iserr(sync{ peer = "carrier-pigeon" }, "an unknown peer is an error")
tc.set_backend("station")
has(tc.call{ noun = "sync", project = "STN" }, "with station:", "the station backend with no server= syncs with Station")
tc.set_backend("native")
S.up = false
out = sync()
iserr(out, "a link that is down is an error")
has(out, "LLM Station link is down", "and says so")
S.up = true

-- ---- automatic -----------------------------------------------------------------------------
has(sync{ every = "60" }, "Automatic sync of STN with station every 60s", "every= with peer=station schedules it")
has(tc.call{ noun = "sync", scheduled = true }, "STN with station every 60s", "and the listing names Station")
S.tasks["STN-1"].title = "Renamed by a scheduled run"
ts.fire("STN")
eq(tc.task_row("STN-1").title, "Renamed by a scheduled run", "a scheduled run syncs with Station")
has(sync{ every = "off" }, "Automatic sync of STN is off", "every=off clears it")

io.write(string.format("tracker_sync_station: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
