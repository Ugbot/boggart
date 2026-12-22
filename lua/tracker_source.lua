-- tracker_source.lua -- the rows the tracker views draw, from a tracker that
-- is not boggart's own store.
--
-- lua/tracker_view.lua builds its models (projects, what's next, done, tree,
-- board, card) with SQL on the native trk_* tables. With the `mcp` backend the
-- tickets live in another MCP server, so the same models are built here from
-- what that server's tools print: tracker_query's markdown tables (tasks,
-- deps, rollup), tracker_project's list, tracker_criteria's checkbox lines.
-- The shapes returned match the native models field for field, so the TUI
-- renderers and the studio tab draw them unchanged.
--
-- A view repaints often (the studio tab every two seconds) and every read here
-- is a round trip to another process, so answers are cached for a few seconds;
-- refresh() drops the cache when someone asks to see the latest.
local tc = require("tracker_core")
local M = {}

M.TTL_S = 15
M.PAGE = 200          -- tracker_query's own cap per call
M.MAX_ROWS = 2000     -- what one view will page through before it stops

local GLYPH = { open = "○", in_progress = "◐", blocked = "⊘", in_review = "◑", done = "✓", cancelled = "×" }
local LABEL = { open = "open", in_progress = "in progress", blocked = "blocked", in_review = "in review",
                done = "done", cancelled = "cancelled" }
local CLOSED = tc.CLOSED

-- ---- parsing what the server prints ------------------------------------------------
-- Cells of one table line: split on bars that are not escaped ("\|" is a
-- literal bar inside a cell), with the outer bars dropped.
local function split_cells(line)
  local cells, cur, i, n = {}, {}, 1, #line
  local s = line:match("^%s*(.-)%s*$")
  if s:sub(1, 1) == "|" then s = s:sub(2) end
  n = #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" and s:sub(i + 1, i + 1) == "|" then
      cur[#cur + 1] = "|"; i = i + 2
    elseif c == "|" then
      cells[#cells + 1] = table.concat(cur); cur = {}; i = i + 1
    else
      cur[#cur + 1] = c; i = i + 1
    end
  end
  -- text after the last bar is only a cell when the row was cut mid-cell
  local tail = table.concat(cur)
  if tail:match("%S") then cells[#cells + 1] = tail end
  for k, v in ipairs(cells) do cells[k] = v:match("^%s*(.-)%s*$") end
  return cells, tail:match("%S") ~= nil
end

-- parse_table(text) -> rows (list of {column = value}), total (from a
-- "*Rows a-b of N*" footer, when the server paged). A cell may hold a newline:
-- the row then continues on the next line, so lines are joined until the row
-- has its full set of cells.
function M.parse_table(text)
  local lines = {}
  for l in (tostring(text or "") .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
  local i, cols = 1, nil
  while i <= #lines do
    local l = lines[i]
    if l:match("^%s*|") and lines[i + 1] and lines[i + 1]:match("^%s*|[%s:%-|]+$") then
      cols = split_cells(l)
      i = i + 2
      break
    end
    i = i + 1
  end
  if not cols then return {}, nil end
  local rows, total = {}, nil
  while i <= #lines do
    local l = lines[i]
    if not l:match("^%s*|") then
      local t = l:match("^%*Rows %d+%-%d+ of (%d+)%*")
      if t then total = tonumber(t) end
      if l:match("^%s*$") or t then i = i + 1 else break end
    else
      local buf = l
      local cells, open = split_cells(buf)
      -- a row whose last cell has not closed yet continues on the next line
      while (#cells < #cols or open) and lines[i + 1] ~= nil do
        i = i + 1
        buf = buf .. "\n" .. lines[i]
        cells, open = split_cells(buf)
      end
      local r = {}
      for k, c in ipairs(cols) do r[c] = cells[k] or "" end
      rows[#rows + 1] = r
      i = i + 1
    end
  end
  return rows, total
end

-- "- **KEY** name (policy=..., next=KEY-N)" lines -> { {key, name, next} }
function M.parse_projects(text)
  local out = {}
  for l in tostring(text or ""):gmatch("[^\n]+") do
    local key, rest = l:match("^%s*%-%s+%*%*([%w]+)%*%*%s+(.*)$")
    if key then
      local name, meta = rest:match("^(.-)%s*%(([^()]*)%)%s*$")
      name = name or rest
      local nxt = meta and meta:match("next=`?([%w]+%-%d+)`?")
      local policy = meta and meta:match("policy=`?([%w_]+)`?")
      out[#out + 1] = { key = key, name = name, next = nxt, policy = policy }
    end
  end
  return out
end

-- "- [x] #12 text" lines -> { {id, mark, result, text} }
function M.parse_criteria(text)
  local out = {}
  for l in tostring(text or ""):gmatch("[^\n]+") do
    local box, id, body = l:match("^%s*%-%s+%[(.)%]%s+#(%d+)%s+(.*)$")
    if box then
      local result = (box == "x" or box == "X") and "pass" or ((box == "!" or box == "✗") and "fail" or "")
      -- a linked test is printed after the text by some servers; keep the text whole
      out[#out + 1] = { id = tonumber(id), result = result, text = body, test_ref = "",
                        mark = result == "pass" and "✓" or (result == "fail" and "✗" or "·") }
    end
  end
  return out
end

-- ---- the source ------------------------------------------------------------------------
local cache = {}
local function now() return os.time() end

-- One cached remote call -> text | nil, why. Errors are not cached: a server
-- that comes back should be seen at once.
local function fetch(tool, args)
  -- the server is part of the key: after a switch to another server (or to
  -- one that is down) its predecessor's answers must not be served
  local parts = { tostring(tc.mcp_server()), tool }
  local keys = {}
  for k in pairs(args) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(args[k]) end
  local ck = table.concat(parts, "&")
  local hit = cache[ck]
  if hit and now() - hit.t < M.TTL_S then return hit.text end
  local text, why = tc.mcp_tool(tool, args)
  if not text then return nil, why end
  if text:find("^Error:") then return nil, text:gsub("^Error:%s*", "") end
  cache[ck] = { t = now(), text = text }
  return text
end

function M.refresh() cache = {} end

-- Every row of a tracker_query view, paging past the server's per-call cap.
local function query_all(args)
  local rows, offset = {}, 0
  while true do
    local a = { view = args.view, project = args.project, limit = M.PAGE, offset = offset }
    local text, why = fetch("tracker_query", a)
    if not text then return nil, why end
    local page, total = M.parse_table(text)
    for _, r in ipairs(page) do rows[#rows + 1] = r end
    offset = offset + #page
    if #page == 0 or not total or offset >= total or offset >= M.MAX_ROWS then break end
  end
  return rows
end

local function seq_of(key) return tonumber(tostring(key):match("%-(%d+)$")) or 0 end

local function task_of(r)
  return { key = r.key, project = r.project, parent = (r.parent ~= "" and r.parent) or nil,
           kind = r.kind ~= "" and r.kind or "task", status = r.status ~= "" and r.status or "open",
           priority = tonumber(r.priority) or 3, title = r.title or "", description = r.description or "",
           depth = tonumber(r.depth), tags = r.tags or "", n_criteria = tonumber(r.n_criteria) or 0, n_passed = tonumber(r.n_passed) or 0,
           seq = seq_of(r.key) }
end

function M.tasks(project)
  local rows, why = query_all{ view = "tasks", project = project }
  if not rows then return nil, why end
  local out = {}
  for _, r in ipairs(rows) do
    if r.key and r.key ~= "" then out[#out + 1] = task_of(r) end
  end
  return out
end

function M.deps(project)
  local rows, why = query_all{ view = "deps", project = project }
  if not rows then return nil, why end
  return rows
end

local function row(t, note)
  return { key = t.key, status = t.status, glyph = GLYPH[t.status] or "?", priority = t.priority,
           kind = t.kind, title = t.title, note = note }
end

local function by_priority(a, b)
  if a.priority ~= b.priority then return a.priority < b.priority end
  return a.seq < b.seq
end

-- ---- models (the shapes tracker_view's native models return) ------------------------
function M.projects_model()
  local text, why = fetch("tracker_project", { action = "list" })
  if not text then return nil, why end
  local projects = M.parse_projects(text)
  local counts = {}
  local rollup = query_all{ view = "rollup" }
  for _, r in ipairs(rollup or {}) do
    local c = counts[r.project] or { open = 0, done = 0 }
    for s, v in pairs(r) do
      local n = tonumber(v)
      if n and LABEL[s] then
        if CLOSED[s] then c.done = c.done + n else c.open = c.open + n end
      end
    end
    counts[r.project] = c
  end
  local out = {}
  for _, p in ipairs(projects) do
    local c = counts[p.key] or { open = 0, done = 0 }
    out[#out + 1] = { key = p.key, name = p.name, open = c.open, done = c.done, next = p.next or (p.key .. "-?") }
  end
  table.sort(out, function(a, b) return a.key < b.key end)
  return { projects = out }
end

local function project_info(key)
  local m = M.projects_model()
  for _, p in ipairs(m and m.projects or {}) do if p.key == key then return p end end
  return nil
end

function M.has_project(key)
  return key ~= nil and project_info(key) ~= nil
end

-- The plan the native resolver computes, from rows: a ticket that depends on
-- an unfinished one is blocked; one with unfinished children waits on them.
local function plan(project)
  local tasks, why = M.tasks(project)
  if not tasks then return nil, why end
  local by, kids = {}, {}
  for _, t in ipairs(tasks) do by[t.key] = t end
  for _, t in ipairs(tasks) do
    if t.parent and not CLOSED[t.status] then kids[t.parent] = (kids[t.parent] or 0) + 1 end
  end
  local blockers = {}
  for _, d in ipairs(M.deps(project) or {}) do
    local st = (by[d.depends_on] and by[d.depends_on].status) or d.depends_on_status
    if not CLOSED[st] and by[d.task] then
      blockers[d.task] = blockers[d.task] or {}
      table.insert(blockers[d.task], d.depends_on)
    end
  end
  return { tasks = tasks, by = by, kids = kids, blockers = blockers }
end

function M.next_model(project)
  local p = project_info(project)
  if not p then return nil, "no such project '" .. tostring(project) .. "'" end
  local pl, why = plan(p.key)
  if not pl then return nil, why end
  local open, done = {}, 0
  for _, t in ipairs(pl.tasks) do
    if CLOSED[t.status] then done = done + 1 else open[#open + 1] = t end
  end
  table.sort(open, by_priority)
  local groups = { in_progress = {}, in_review = {}, ready = {}, blocked = {}, waiting = {} }
  for _, t in ipairs(open) do
    local b = pl.blockers[t.key]
    local note = b and ("waits on " .. table.concat(b, ", ")) or nil
    if t.status == "in_progress" then groups.in_progress[#groups.in_progress + 1] = row(t, note)
    elseif t.status == "in_review" then groups.in_review[#groups.in_review + 1] = row(t, note)
    elseif t.status == "blocked" or b then
      local r = row(t, note); r.glyph = GLYPH.blocked
      groups.blocked[#groups.blocked + 1] = r
    elseif pl.kids[t.key] then groups.waiting[#groups.waiting + 1] = row(t, "waiting on its subtasks")
    else groups.ready[#groups.ready + 1] = row(t) end
  end
  local sections = {}
  for _, s in ipairs{ { "In progress", "in_progress" }, { "In review", "in_review" }, { "Ready", "ready" },
                      { "Blocked", "blocked" }, { "Waiting on subtasks", "waiting" } } do
    if #groups[s[2]] > 0 then sections[#sections + 1] = { title = s[1], rows = groups[s[2]] } end
  end
  return { project = p.key, name = p.name, open = #open, done = done, next = p.next, sections = sections }
end

function M.done_model(project, limit)
  local p = project_info(project)
  if not p then return nil, "no such project '" .. tostring(project) .. "'" end
  local tasks, why = M.tasks(p.key)
  if not tasks then return nil, why end
  local done = {}
  for _, t in ipairs(tasks) do if CLOSED[t.status] then done[#done + 1] = t end end
  -- the rows carry no close time; the newest key is the nearest stand-in
  table.sort(done, function(a, b) return a.seq > b.seq end)
  local rows = {}
  for i = 1, math.min(#done, limit or 50) do rows[#rows + 1] = row(done[i]) end
  return { project = p.key, name = p.name, sections = { { title = "Done", rows = rows } } }
end

function M.tree_model(project)
  local p = project_info(project)
  if not p then return nil, "no such project '" .. tostring(project) .. "'" end
  local tasks, why = M.tasks(p.key)
  if not tasks then return nil, why end
  local kids, roots, by = {}, {}, {}
  for _, t in ipairs(tasks) do by[t.key] = t end
  for _, t in ipairs(tasks) do
    -- a parent outside the rows (another page, another project) makes a root
    if t.parent and by[t.parent] then
      kids[t.parent] = kids[t.parent] or {}
      table.insert(kids[t.parent], t)
    else
      roots[#roots + 1] = t
    end
  end
  local function by_seq(a, b) return a.seq < b.seq end
  table.sort(roots, by_seq)
  local rows, budget = {}, 400
  local function walk(list, depth)
    for _, t in ipairs(list) do
      if budget <= 0 then return end
      budget = budget - 1
      local r = row(t); r.depth = depth
      rows[#rows + 1] = r
      local k = kids[t.key]
      if k then table.sort(k, by_seq); walk(k, depth + 1) end
    end
  end
  walk(roots, 0)
  return { project = p.key, name = p.name, rows = rows, truncated = budget <= 0 }
end

function M.board_model(project)
  local p = project_info(project)
  if not p then return nil, "no such project '" .. tostring(project) .. "'" end
  local pl, why = plan(p.key)
  if not pl then return nil, why end
  local cols, idx = {}, {}
  for _, s in ipairs(tc.STATUS_ORDER) do
    cols[#cols + 1] = { status = s, title = LABEL[s], glyph = GLYPH[s], rows = {} }
    idx[s] = #cols
  end
  local sorted = {}
  for _, t in ipairs(pl.tasks) do sorted[#sorted + 1] = t end
  table.sort(sorted, by_priority)
  for _, t in ipairs(sorted) do
    local c = cols[idx[t.status]]
    if c then
      local b = pl.blockers[t.key]
      local r = row(t, b and ("waits on " .. table.concat(b, ", ")) or nil)
      if b then r.glyph = GLYPH.blocked end
      c.rows[#c.rows + 1] = r
    end
  end
  return { project = p.key, name = p.name, columns = cols }
end

function M.card_model(key)
  local project = tostring(key or ""):match("^([%w]+)%-%d+$")
  if not project then return nil, "no such ticket '" .. tostring(key) .. "'" end
  local pl, why = plan(project)
  if not pl then return nil, why end
  local t = pl.by[key]
  if not t then return nil, "no such ticket '" .. tostring(key) .. "'" end
  local card = { key = t.key, title = t.title, status = t.status, glyph = GLYPH[t.status],
                 label = LABEL[t.status], kind = t.kind, priority = t.priority, description = t.description,
                 parent = t.parent, criteria = {}, waits = {}, blocks = {}, children = {}, tags = {}, commits = {} }
  if t.n_criteria > 0 then
    local text = fetch("tracker_criteria", { action = "list", key = t.key })
    card.criteria = M.parse_criteria(text)
  end
  local pass = 0
  for _, c in ipairs(card.criteria) do if c.result == "pass" then pass = pass + 1 end end
  card.criteria_pass = pass
  for _, d in ipairs(M.deps(project) or {}) do
    if d.task == t.key then
      local st = (pl.by[d.depends_on] and pl.by[d.depends_on].status) or d.depends_on_status
      card.waits[#card.waits + 1] = { key = d.depends_on, status = st, glyph = GLYPH[st] }
    elseif d.depends_on == t.key then
      local st = pl.by[d.task] and pl.by[d.task].status or "open"
      card.blocks[#card.blocks + 1] = { key = d.task, status = st, glyph = GLYPH[st] }
    end
  end
  local kids = {}
  for _, k in ipairs(pl.tasks) do if k.parent == t.key then kids[#kids + 1] = k end end
  table.sort(kids, function(a, b) return a.seq < b.seq end)
  for _, k in ipairs(kids) do card.children[#card.children + 1] = row(k) end
  for g in tostring(t.tags):gmatch("[^,%s]+") do card.tags[#card.tags + 1] = g end
  return card
end

function M.has_task(key)
  local c = M.card_model(key)
  return c ~= nil
end

-- ---- structured reads for the serve's /tracker routes ------------------------------
-- GET /tracker/projects, /tracker/tasks and /tracker/tasks/<KEY> return the
-- plain tables tracker_core.projects/query_tasks/task_detail build from the
-- native store. With the mcp backend the serve answers from the server the
-- `tracker` tool talks to, so a client sees the same tickets in either place;
-- the shapes match, and what the server's tools do not print (commits, an
-- issue link, timestamps) is left out rather than invented.

-- projects() -> {{key, name, description, close_policy, next_key, counts, open}...} | nil, why
function M.projects()
  local text, why = fetch("tracker_project", { action = "list" })
  if not text then return nil, why end
  local rollup, rwhy = query_all{ view = "rollup" }
  if not rollup then return nil, rwhy end
  local counts = {}
  for _, r in ipairs(rollup) do
    local c = counts[r.project] or {}
    for s in pairs(LABEL) do
      local n = tonumber(r[s])
      if n and n > 0 then c[s] = (c[s] or 0) + math.tointeger(n) end
    end
    counts[r.project] = c
  end
  local out = {}
  for _, p in ipairs(M.parse_projects(text)) do
    local c, open = counts[p.key] or {}, 0
    for s, n in pairs(c) do if not CLOSED[s] then open = open + n end end
    out[#out + 1] = { key = p.key, name = p.name, description = "", close_policy = p.policy or "",
                      next_key = p.next or (p.key .. "-?"), counts = c, open = open }
  end
  table.sort(out, function(a, b) return a.key < b.key end)
  return out
end

-- query_tasks{project, status, kind, tag, title_pattern, limit, offset} -> rows | nil, why
-- The server is asked for the project's rows and the rest is filtered here, so
-- every filter behaves as the native one does whatever the server supports.
function M.query_tasks(a)
  local project = (a.project and a.project ~= "") and a.project:upper() or nil
  local tasks, why = M.tasks(project)
  if not tasks then return nil, why end
  local needle = (a.title_pattern and a.title_pattern ~= "") and a.title_pattern:lower() or nil
  local rows = {}
  for _, t in ipairs(tasks) do
    local keep = (not a.status or a.status == "" or t.status == a.status)
      and (not a.kind or a.kind == "" or t.kind == a.kind)
      and (not needle or t.title:lower():find(needle, 1, true) ~= nil)
    if keep and a.tag and a.tag ~= "" then
      keep = false
      for g in tostring(t.tags):gmatch("[^,%s]+") do if g == a.tag then keep = true end end
    end
    if keep then rows[#rows + 1] = t end
  end
  table.sort(rows, function(x, y)
    if x.project ~= y.project then return tostring(x.project) < tostring(y.project) end
    return x.seq < y.seq
  end)
  local limit = math.max(1, math.min(math.tointeger(tonumber(a.limit)) or tc.DEFAULT_LIMIT, tc.MAX_LIMIT))
  local offset = math.max(0, math.tointeger(tonumber(a.offset)) or 0)
  local out = {}
  for i = offset + 1, math.min(#rows, offset + limit) do out[#out + 1] = rows[i] end
  return out
end

-- task_detail(key) -> the native detail shape | nil, why ("no ticket KEY" when
-- the server has no such ticket, so the route can tell 404 from a server down)
function M.task_detail(key)
  key = tostring(key or ""):upper()
  local project = key:match("^([%w]+)%-%d+$")
  if not project then return nil, "no ticket " .. key end
  local pl, why = plan(project)
  if not pl then return nil, why end
  local t = pl.by[key]
  if not t then return nil, "no ticket " .. key, "not_found" end
  local crit = {}
  if t.n_criteria > 0 then
    local text, cwhy = fetch("tracker_criteria", { action = "list", key = key })
    if not text then return nil, cwhy end
    for _, c in ipairs(M.parse_criteria(text)) do
      crit[#crit + 1] = { id = c.id, text = c.text, test_ref = c.test_ref, last_result = c.result }
    end
  end
  local kids = {}
  for _, k in ipairs(pl.tasks) do if k.parent == key then kids[#kids + 1] = k end end
  table.sort(kids, function(a, b) return a.seq < b.seq end)
  for i, k in ipairs(kids) do kids[i] = { key = k.key, kind = k.kind, status = k.status, title = k.title } end
  local deps = {}
  for _, d in ipairs(M.deps(project) or {}) do
    if d.task == key then deps[#deps + 1] = d.depends_on end
  end
  table.sort(deps)
  local tags = {}
  for g in tostring(t.tags):gmatch("[^,%s]+") do tags[#tags + 1] = g end
  table.sort(tags)
  return { key = t.key, project = t.project, kind = t.kind, status = t.status, priority = math.tointeger(t.priority),
    depth = t.depth and math.tointeger(t.depth) or nil, title = t.title, description = t.description,
    parent = t.parent, criteria = crit, children = kids, depends_on = deps, tags = tags, commits = {} }
end

return M
