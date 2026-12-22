-- swarmfeed.lua -- the live per-agent record every swarm view reads.
--
-- One record per agent (id / kind / scheduler state / elapsed / output volume /
-- a bounded tail of what it said and did), fed by whoever observes the swarm:
-- the studio's engine wraps bog.api.run_on, bog.log and bog.log_tool and
-- attributes each chunk to bog.sched.current(); the views (the studio's Swarm
-- tab, worker panes, Fleet) read the records and format them with the helpers
-- here. Scheduler state comes from bog.sched.actors, kind/status from
-- bog.store.thread_list().
--
-- This is the data half of the old curses dashboard (lua/dash.lua). Its ltui
-- renderer was retired once the cTUI's agents pane covered the same ground
-- (docs/cli-plan.md B4); the record model stayed because the studio views were
-- already built on it. Nothing here touches a terminal, so it loads anywhere.
local M = {}

M.MAXLINES = 400          -- per-agent scrollback kept in memory

M.agents = {}             -- id -> record
M.order = {}              -- ids, in the order we first saw them

-- ---------------------------------------------------------------------------
-- Pure helpers. No terminal, no globals -- unit-tested in tests/swarmfeed.lua.
-- ---------------------------------------------------------------------------

-- Strip ANSI/OSC escapes and control characters; normalise CR and tabs.
function M.strip(s)
  s = tostring(s or "")
  s = s:gsub("\27%[[%d;?]*[%a]", "")          -- CSI ... final byte
  s = s:gsub("\27%][^\7\27]*[\7\27]?", "")    -- OSC ... BEL/ESC
  s = s:gsub("\27[%(%)][%w]", "")             -- charset selection
  s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  s = s:gsub("\t", "  ")
  s = s:gsub("[\1-\8\11\12\14-\31\127]", "")
  return s
end

-- True when byte b is a UTF-8 continuation byte (10xxxxxx).
local function is_cont(b) return b and b >= 0x80 and b < 0xC0 end

-- Widths here are terminal cells, not bytes and not characters.
--
-- This used to measure in bytes, which is exact for ASCII and wrong for
-- everything else in two directions at once: a three-byte CJK ideograph
-- counted as three cells when it occupies two, and an accented Latin letter
-- counted as two when it occupies one. Both under- or over-filled the row and
-- pushed the columns out of line. sys.width/sys.wtake carry the Unicode
-- East Asian Width table from C, so a terminal pane and the GUI
-- measure the same way -- which matters, since a swarm can be watched through
-- either.
function M.clip(s, w)
  s = tostring(s or "")
  w = math.floor(w or 0)
  if w <= 0 then return "" end
  if sys.width(s) <= w then return s end
  if w <= 2 then return (sys.wtake(s, w)) end
  return (sys.wtake(s, w - 2)) .. ".."
end

-- Right-pad to exactly w cells (used so a highlighted row fills its line).
function M.pad(s, w)
  s = tostring(s or "")
  w = math.floor(w or 0)
  local n = sys.width(s)
  if n >= w then return s end
  return s .. string.rep(" ", w - n)
end

-- Split on newlines, keeping empty lines.
function M.lines_of(s)
  local out, from = {}, 1
  s = tostring(s or "")
  while true do
    local i = s:find("\n", from, true)
    if not i then break end
    out[#out + 1] = s:sub(from, i - 1)
    from = i + 1
  end
  out[#out + 1] = s:sub(from)
  return out
end

-- Hard-wrap text to w cells per line, on UTF-8 boundaries.
function M.wrap(s, w)
  w = math.floor(w or 0)
  if w < 1 then return { "" } end
  local out = {}
  for _, line in ipairs(M.lines_of(s)) do
    if line == "" then
      out[#out + 1] = ""
    else
      local rest = line
      while #rest > 0 do
        local head = sys.wtake(rest, w)
        if head == "" then
          -- A two-cell glyph asked to fit in a one-cell column. Emitting it
          -- overflows by one; emitting nothing loops forever. Overflow is the
          -- lesser problem, and a one-column pane is already lost.
          local i = 2
          while i <= #rest and is_cont(rest:byte(i)) do i = i + 1 end
          head = rest:sub(1, i - 1)
        end
        out[#out + 1] = head
        rest = rest:sub(#head + 1)
      end
    end
  end
  return out
end

-- Last n entries of a line array.
function M.tail(lines, n)
  local out = {}
  n = math.floor(n or 0)
  if n <= 0 then return out end
  for i = math.max(1, #lines - n + 1), #lines do out[#out + 1] = lines[i] end
  return out
end

function M.human(n)
  n = tonumber(n) or 0
  if n < 1024 then return string.format("%d", math.floor(n)) end
  if n < 1024 * 1024 then return string.format("%.1fk", n / 1024) end
  return string.format("%.1fM", n / (1024 * 1024))
end

function M.mmss(sec)
  sec = math.max(0, math.floor(tonumber(sec) or 0))
  if sec >= 3600 then
    return string.format("%d:%02d:%02d", sec // 3600, (sec % 3600) // 60, sec % 60)
  end
  return string.format("%02d:%02d", sec // 60, sec % 60)
end


--   runnable -> run, io -> io (waiting on http), recv -> mail (waiting on mail)
function M.status_word(rec)
  local s = rec.sched
  if s == "runnable" then return "run" end
  if s == "io" then return "io" end
  if s == "recv" then return "mail" end
  if s == "blocked" then return "wait" end   -- parked on an approval / chooser
  if s then return tostring(s) end
  if rec.db == "error" then return "err" end
  if rec.db == "idle" then return "idle" end
  return rec.seen_sched and "done" or "new"
end


-- The most recent thing this agent said or did, as a single line.
function M.activity(rec)
  if rec.partial and rec.partial:match("%S") then
    return (rec.partial:gsub("%s+", " "))
  end
  local lines = rec.lines or {}
  for i = #lines, math.max(1, #lines - 16), -1 do
    if lines[i] and lines[i]:match("%S") then return (lines[i]:gsub("%s+", " ")) end
  end
  return ""
end

-- Aggregate counters. `list` defaults to the live agent records.
local COUNTED = { run = true, io = true, mail = true, done = true, err = true }
function M.totals(list)
  if not list then
    list = {}
    for _, id in ipairs(M.order) do list[#list + 1] = M.agents[id] end
  end
  local t = { n = 0, run = 0, io = 0, mail = 0, done = 0, err = 0, bytes = 0, tools = 0 }
  for _, rec in ipairs(list) do
    t.n = t.n + 1
    t.bytes = t.bytes + (rec.bytes or 0)
    t.tools = t.tools + (rec.tools or 0)
    local s = M.status_word(rec)
    if COUNTED[s] then t[s] = t[s] + 1 end
  end
  return t
end

-- ---------------------------------------------------------------------------
-- Agent state (fed by the observation wrappers)
-- ---------------------------------------------------------------------------

function M.touch(id, now)
  local rec = M.agents[id]
  if not rec then
    rec = { id = id, kind = "agent", lines = {}, partial = "", bytes = 0, tools = 0,
            t0 = now or os.time() }
    M.agents[id] = rec
    M.order[#M.order + 1] = id
  end
  return rec
end

function M.addline(rec, line)
  local lines = rec.lines
  lines[#lines + 1] = line
  while #lines > M.MAXLINES do table.remove(lines, 1) end
end

-- Streaming model text: append, splitting into lines as they complete.
function M.feed(id, chunk)
  if id == nil then return end
  local rec = M.touch(id)
  rec.bytes = rec.bytes + #tostring(chunk or "")
  local buf = rec.partial .. M.strip(chunk)
  local from = 1
  while true do
    local i = buf:find("\n", from, true)
    if not i then break end
    M.addline(rec, buf:sub(from, i - 1))
    from = i + 1
  end
  rec.partial = buf:sub(from)
  if #rec.partial > 4096 then M.addline(rec, rec.partial); rec.partial = "" end
end

-- A complete one-off line (a log message, a tool call).
function M.emit(id, line)
  if id == nil then return end
  local rec = M.touch(id)
  if rec.partial ~= "" then M.addline(rec, rec.partial); rec.partial = "" end
  M.addline(rec, M.strip(line))
end

-- Refresh live state from the scheduler (free) and the store (>= 1s apart).
function M.observe(now)
  now = now or os.time()
  local live = {}
  if bog.sched and bog.sched.actors then
    for _, a in ipairs(bog.sched.actors) do
      live[a.id] = true
      local rec = M.touch(a.id, now)
      rec.sched = a.status
      rec.seen_sched = true
      rec.t_end = nil
    end
  end
  for _, id in ipairs(M.order) do
    local rec = M.agents[id]
    if not live[id] then
      rec.sched = nil
      if rec.seen_sched and not rec.t_end then rec.t_end = now end
    end
  end
  if M._polled ~= now and bog.store then
    M._polled = now
    local ok, rows = pcall(bog.store.thread_list, true)
    if ok and type(rows) == "table" then
      for _, r in ipairs(rows) do
        local rec = M.agents[r.id]
        if rec then
          rec.db = r.status
          rec.parent = r.parent_id
          -- An agent can be spawned with its own model; studio's swarm view
          -- has a column for it.
          rec.model = r.model
          if not rec.kind_locked and r.title then rec.kind = M.kind_of(r.title) end
        end
      end
    end
  end
end

-- A spawned agent's thread title is its standard-agent name (thread.new_agent
-- defaults title to the agent spec), so it doubles as the "kind" column.
function M.kind_of(title)
  title = tostring(title or "")
  if bog.agents then
    for _, name in ipairs(bog.agents.list()) do
      if title == name then return name end
    end
  end
  if title:match("^[%w_%-]+$") and #title <= 11 then return title end
  return "agent"
end

return M
