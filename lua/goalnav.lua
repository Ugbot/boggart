-- goalnav.lua -- one selection over a goal, shared by every surface (BSWARM-15).
--
-- goalstore.status() gives a goal, its workers, what they wait on and what
-- they produced. A surface that kept its own cursor over that would drift
-- from the next one: the REPL on worker 2, bmux on worker 1, Studio somewhere
-- else, and "back to the review" meaning three different things. So the
-- selection lives with the goal (meta.goal.nav) and every surface reads and
-- moves the same one -- the REPL through /goal nav, bmux and Studio through
-- GET/POST /goals/<id>/nav. Keyboard (move) and pointer (select) are two ways
-- to set the same key.
--
-- Rows are keyed, not indexed: a worker that appears or finishes between two
-- reads moves rows around, and a key still names what was selected.
--   goal                            the goal itself
--   worker:<thread>                 one worker
--   attention:<kind>:<id>           something a person has to answer
--   evidence:<thread>               a worker's review evidence
--   integration                     a goal run as tasks: the merged branch and
--                                   the result of its verify command
--
-- jump goes to the input a person is needed for and remembers where to come
-- back to: the review evidence of the worker that asked (the goal for a
-- goal-level ask). back returns there. The return point is part of the shared
-- state, so answering in Studio and pressing back in bmux lands on the same
-- evidence.
local M = {}

local function GS() return require("goalstore") end

local function one_line(s, n)
  s = tostring(s or ""):gsub("[%c]+", " ")
  if n and #s > n then s = s:sub(1, n - 3) .. "..." end
  return s
end

local function evidence_text(w)
  local ev = type(w.evidence) == "table" and w.evidence or {}
  local parts = {}
  if ev.commit then parts[#parts + 1] = "commit " .. tostring(ev.commit):sub(1, 10) end
  if ev.branch then parts[#parts + 1] = "branch " .. tostring(ev.branch) end
  if ev.diff_stat then parts[#parts + 1] = tostring(ev.diff_stat) end
  local review = ev.review and require("goaltasks").review_text(ev.review)
  if review then table.insert(parts, 1, one_line(review, 160)) end
  if ev.uncommitted then parts[#parts + 1] = tostring(ev.uncommitted) .. " uncommitted" end
  if ev.error then parts[#parts + 1] = "error: " .. one_line(ev.error, 80) end
  if #parts == 0 then parts[1] = ev.outcome and ("outcome " .. tostring(ev.outcome)) or "no evidence yet" end
  return table.concat(parts, ", ")
end

local function attention_row(a, depth)
  return { key = "attention:" .. tostring(a.kind) .. ":" .. tostring(a.id), kind = "attention", depth = depth,
    thread_id = a.thread_id, worker = a.worker, attention = { kind = a.kind, id = a.id },
    text = string.format("needs %s: %s", tostring(a.kind), one_line(a.summary or a.tool, 120)) }
end

-- rows(view) -> the goal as keyed rows, in the order every surface draws them
function M.rows(s)
  local out = {}
  out[#out + 1] = { key = "goal", kind = "goal", depth = 0, goal_id = s.id,
    text = string.format("goal %s  %s  %s", s.id, tostring(s.status), one_line(s.task, 120)) }
  for _, a in ipairs(s.attention or {}) do
    if not a.worker then out[#out + 1] = attention_row(a, 1) end
  end
  local tasks = {}
  for _, t in ipairs(s.tasks or {}) do
    if t.thread then tasks[t.thread] = t
    else
      -- no agent has it yet
      out[#out + 1] = { key = "task:" .. t.name, kind = "worker", depth = 1,
        text = one_line(require("goaltasks").task_text(t), 200) }
    end
  end
  for _, w in ipairs(s.workers or {}) do
    out[#out + 1] = { key = "worker:" .. w.id, kind = "worker", depth = 1, thread_id = w.id,
      text = string.format("%s  %s  %s%s", w.id, tostring(w.state or "?"), one_line(w.name or "", 40),
        (w.outcome and w.outcome ~= "running") and ("  " .. tostring(w.outcome)) or "")
        .. (tasks[w.id] and "  " .. one_line(require("goaltasks").task_text(tasks[w.id]), 160) or "") }
    for _, a in ipairs(w.attention or {}) do out[#out + 1] = attention_row(a, 2) end
    out[#out + 1] = { key = "evidence:" .. w.id, kind = "evidence", depth = 2, thread_id = w.id,
      evidence = w.evidence, text = "review: " .. evidence_text(w) }
  end
  if s.integration then
    out[#out + 1] = { key = "integration", kind = "evidence", depth = 1, thread_id = s.integration.thread,
      evidence = s.integration.verify, text = one_line(require("goaltasks").integration_text(s), 240) }
  end
  return out
end

local function find(rows, key)
  for i, r in ipairs(rows) do if r.key == key then return r, i end end
end

-- The stored selection, or the goal row when there is none or it is gone.
local function current(rows, nav)
  local key = type(nav) == "table" and nav.key or nil
  if key and find(rows, key) then return key end
  return "goal"
end

local function view(id, s, nav)
  local rows = M.rows(s)
  nav = type(nav) == "table" and nav or {}
  local key = current(rows, nav)
  local ret = nav.return_to
  if ret and not find(rows, ret) then ret = "goal" end
  local _, index = find(rows, key)
  return { goal_id = id, status = s.status, rows = rows, selected = key, index = index,
    return_to = ret, surface = nav.surface, revision = tonumber(nav.revision) or 0 }
end

-- state(id) -> {goal_id, rows, selected, index, return_to, surface, revision} | nil, err
function M.state(id)
  local s, why = GS().status(id)
  if not s then return nil, why end
  return view(id, s, GS().nav(id))
end

-- act(id, op) -> state | nil, err. op is one of
--   {op = "move", delta = 1 | -1}   keyboard: the next or previous row
--   {op = "select", key = "..."}    pointer: a row by its key
--   {op = "jump"}                   the next input needed, remembering the
--                                   review evidence to come back to
--   {op = "back"}                   that evidence
-- op.surface ("tui", "bmux", "studio") is recorded with the selection.
function M.act(id, op)
  if type(op) ~= "table" then return nil, "an op is a table" end
  local s, why = GS().status(id)
  if not s then return nil, why end
  local rows = M.rows(s)
  local nav = GS().nav(id) or {}
  local key = current(rows, nav)
  local ret = nav.return_to
  local kind = op.op
  if kind == "move" then
    local delta = math.tointeger(tonumber(op.delta)) or 0
    if delta == 0 then return nil, "move needs a delta" end
    local _, i = find(rows, key)
    i = math.max(1, math.min(#rows, (i or 1) + delta))
    key = rows[i].key
  elseif kind == "select" then
    if type(op.key) ~= "string" or not find(rows, op.key) then
      return nil, "no row " .. tostring(op.key) .. " in goal " .. tostring(id)
    end
    key = op.key
  elseif kind == "jump" then
    -- the first ask at or after the selection, wrapping: pressing jump again
    -- walks every ask in turn
    local _, at = find(rows, key)
    local target
    for n = 1, #rows do
      local r = rows[((at or 1) - 1 + n) % #rows + 1]
      if r.kind == "attention" then target = r; break end
    end
    if not target then return nil, "nothing in goal " .. tostring(id) .. " needs input" end
    -- the evidence of the worker that asked is where a person goes back to
    ret = target.worker and ("evidence:" .. target.worker) or "goal"
    key = target.key
  elseif kind == "back" then
    if not ret then return nil, "nothing to go back to" end
    key = find(rows, ret) and ret or "goal"
    ret = nil
  else
    return nil, "unknown op " .. tostring(kind) .. " (move, select, jump, back)"
  end
  local saved = { key = key, return_to = ret, surface = type(op.surface) == "string" and op.surface:sub(1, 32) or nil,
    revision = (tonumber(nav.revision) or 0) + 1, at = os.time() }
  local okw, werr = GS().set_nav(id, saved)
  if not okw then return nil, werr end
  if bog and bog.events then
    pcall(bog.events.emit, "goal:nav", { goal_id = id, selected = key, return_to = ret, surface = saved.surface })
  end
  return view(id, s, saved)
end

-- render(state) -> text: the rows with the selection marked, for /goal nav
function M.render(st)
  local L = {}
  for _, r in ipairs(st.rows) do
    local mark = r.key == st.selected and ">" or (r.key == st.return_to and "<" or " ")
    L[#L + 1] = mark .. string.rep("  ", r.depth) .. r.text
  end
  L[#L + 1] = string.format("selected %s%s", st.selected, st.return_to and ("  back -> " .. st.return_to) or "")
  return table.concat(L, "\n")
end

-- command(id, rest) -> text. /goal nav <id> [next|prev|select KEY|N|jump|back]
function M.command(id, rest)
  rest = tostring(rest or ""):match("^%s*(.-)%s*$")
  local verb, arg = rest:match("^(%S+)%s*(.*)$")
  local st, why
  if not verb then st, why = M.state(id)
  elseif verb == "next" or verb == "j" then st, why = M.act(id, { op = "move", delta = 1, surface = "tui" })
  elseif verb == "prev" or verb == "k" then st, why = M.act(id, { op = "move", delta = -1, surface = "tui" })
  elseif verb == "jump" then st, why = M.act(id, { op = "jump", surface = "tui" })
  elseif verb == "back" then st, why = M.act(id, { op = "back", surface = "tui" })
  elseif verb == "select" then
    local key = arg
    local n = math.tointeger(tonumber(arg))
    if n then
      local cur = M.state(id)
      key = cur and cur.rows[n] and cur.rows[n].key or arg
    end
    st, why = M.act(id, { op = "select", key = key, surface = "tui" })
  else
    return "usage: /goal nav <id> [next|prev|select KEY|N|jump|back]"
  end
  if not st then return tostring(why) end
  return M.render(st)
end

return M
