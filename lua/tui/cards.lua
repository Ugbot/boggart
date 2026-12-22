-- tui/cards.lua -- the cTUI transcript as cards (BMUX-324): each entry is a
-- card that can be selected, collapsed or expanded on its own, and searched.
--
--   * A thinking card collapses to one line once its reasoning has finished
--     (the live one streams in full, so a long think still reads as working).
--   * A long card (command output, a system note or an error over FOLD lines)
--     folds to its first KEEP lines. Replies and prompts never fold.
--   * Ctrl-T selects cards: Up/Down or j/k move, Enter / Space / Ctrl-O expand
--     or collapse the selected card, g/G first/last, Escape leaves. / types a
--     search (also /find TEXT from the composer); Enter runs it, n steps to
--     older matches and N to newer, and matches are highlighted in place.
--
-- Pure state and run-lines: tui.lua owns the keys loop and the painting. The
-- per-card flag lives on the entry (`open`), so it survives scrolling and
-- resizes and goes with the entry when /clear drops the transcript.
local M = {}

M.FOLD, M.KEEP = 12, 6
local DIM, AMBER, HIT_BG = "707078", "ffb000", "5c4a00"

local function card(e) return e and e.role ~= "art" end

local function thinking_closed(st, e)
  return e.role == "thinking" and not e.open and e ~= st.think
end
-- foldable: long enough to fold, and of a kind that folds
local function foldable(e, n)
  return n > M.FOLD and (e.role == "system" or e.role == "error" or e.role == "tool")
end

local function count_lines(text)
  local n = 1
  for _ in tostring(text or ""):gmatch("\n") do n = n + 1 end
  return n
end

-- the runs of one line with every match of `q` (lowercase, plain) highlighted;
-- new tables, since the entry's rendered lines are a shared cache
local function highlight(line, q)
  local out = {}
  for _, r in ipairs(line) do
    local text, low = r.text or "", (r.text or ""):lower()
    local at = 1
    while true do
      local a, b = low:find(q, at, true)
      if not a then break end
      if a > at then out[#out + 1] = { text = text:sub(at, a - 1), fg = r.fg, bg = r.bg, attr = r.attr } end
      out[#out + 1] = { text = text:sub(a, b), fg = "ffffff", bg = HIT_BG, attr = { bold = true } }
      at = b + 1
    end
    if at <= #text then out[#out + 1] = { text = text:sub(at), fg = r.fg, bg = r.bg, attr = r.attr } end
  end
  return out
end

-- lines(st, entries, width, render) -> run-lines, starts. render(e, width)
-- gives an entry's full run-lines; starts[i] is the line entry i begins on.
function M.lines(st, entries, width, render)
  local c = st.cards or {}
  local q = c.search and c.search.q ~= "" and not c.search.editing and c.search.q:lower() or nil
  local hit = {}
  for _, i in ipairs(c.search and c.search.hits or {}) do hit[i] = true end
  local out, starts = {}, {}
  for i, e in ipairs(entries) do
    if i > 1 then out[#out + 1] = {} end
    starts[i] = #out + 1
    local selected = c.active and c.sel == i
    local w = selected and math.max(1, width - 2) or width
    local body
    if thinking_closed(st, e) then
      body = { { { text = "\u{25B8} thinking \u{00B7} " .. count_lines(e.text) .. " lines", fg = DIM },
        { text = "  (Ctrl-T, Enter expands)", fg = "525257" } } }
    else
      body = render(e, w)
      if e.role == "thinking" and e ~= st.think then
        local head = { { { text = "\u{25BE} thinking", fg = DIM } } }
        for _, ln in ipairs(body) do head[#head + 1] = ln end
        body = head
      elseif foldable(e, #body) and not e.open then
        local kept = {}
        for k = 1, M.KEEP do kept[k] = body[k] end
        kept[#kept + 1] = { { text = "\u{2026} " .. (#body - M.KEEP) .. " more lines (Ctrl-T, Enter expands)", fg = DIM } }
        body = kept
      end
    end
    for _, ln in ipairs(body) do
      if q and hit[i] then ln = highlight(ln, q) end
      if selected then
        local marked = { { text = "\u{258C} ", fg = AMBER } }
        for _, r in ipairs(ln) do marked[#marked + 1] = r end
        ln = marked
      end
      out[#out + 1] = ln
    end
  end
  return out, starts
end

-- scroll(st, starts, total, body) -> the transcript scroll that puts the
-- selected card in view (its first line two rows from the top), or nil
function M.scroll(st, starts, total, body)
  local c = st.cards
  if not (c and c.follow and c.sel and starts[c.sel]) then return nil end
  c.follow = nil
  local top = math.max(0, starts[c.sel] - 1 - 2)
  return math.max(0, total - body - top)
end

-- the cards in order (entry indices), newest last
local function indices(entries)
  local out = {}
  for i, e in ipairs(entries) do if card(e) then out[#out + 1] = i end end
  return out
end

-- search(entries, q) -> the indices of the cards whose text holds q (plain,
-- case-insensitive), oldest first
function M.search(entries, q)
  local hits, low = {}, (q or ""):lower()
  if low == "" then return hits end
  for i, e in ipairs(entries) do
    if card(e) and tostring(e.text or ""):lower():find(low, 1, true) then hits[#hits + 1] = i end
  end
  return hits
end

local function select(st, i) st.cards.sel = i; st.cards.follow = true end

-- step(st, dir): to the next match older (-1) or newer (+1) than the selected
-- card, wrapping once; selects it and opens it if it is collapsed
local function step(st, entries, dir)
  local s = st.cards.search
  local hits = s.hits or {}
  if #hits == 0 then s.note = "no match"; return end
  local cur = st.cards.sel or (dir < 0 and math.huge or 0)
  local pick
  if dir < 0 then
    for k = #hits, 1, -1 do if hits[k] < cur then pick = hits[k]; break end end
    pick = pick or hits[#hits]
  else
    for k = 1, #hits do if hits[k] > cur then pick = hits[k]; break end end
    pick = pick or hits[1]
  end
  s.note = nil
  local e = entries[pick]
  -- a match inside a folded card is shown, not hidden behind its fold
  if e and (e.role == "thinking" or foldable(e, count_lines(e.text))) then e.open = true end
  select(st, pick)
end

-- open(st, entries, q?): enter card mode (selecting the newest card); with q,
-- run that search at once
function M.open(st, entries, q)
  st.cards = st.cards or {}
  local c = st.cards
  c.active = true
  local list = indices(entries)
  if not c.sel or not card(entries[c.sel]) then c.sel = list[#list] end
  c.follow = true
  if q and q ~= "" then
    c.search = { q = q, hits = M.search(entries, q) }
    c.sel = nil
    step(st, entries, -1)
  end
end

function M.close(st)
  if st.cards then st.cards.active = false; st.cards.search = nil end
end

function M.active(st) return st.cards ~= nil and st.cards.active == true end

-- key(st, entries, ev) -> true when the key was the card layer's
function M.key(st, entries, ev)
  if ev.type ~= "key" then return false end
  local ctrl_t = ev.key == "ctrl" and ev.char == "t"
  if not M.active(st) then
    if ctrl_t then M.open(st, entries); return true end
    return false
  end
  local c = st.cards
  local s = c.search
  if s and s.editing then
    if ev.key == "esc" or ev.key == "escape" then c.search = nil
    elseif ev.key == "enter" then
      if s.q == "" then c.search = nil
      else s.editing = false; s.hits = M.search(entries, s.q); c.sel = nil; step(st, entries, -1) end
    elseif ev.key == "backspace" then s.q = s.q:gsub("[%z\1-\127\194-\244][\128-\191]*$", "")
    elseif ev.key == "char" and ev.char and #s.q + #ev.char <= 200 then s.q = s.q .. ev.char end
    return true
  end
  local list = indices(entries)
  local pos
  for k, i in ipairs(list) do if i == c.sel then pos = k end end
  local ch = ev.key == "char" and ev.char or nil
  if ctrl_t or ev.key == "esc" or ev.key == "escape" or ch == "q" then M.close(st)
  elseif ev.key == "up" or ch == "k" then if pos and pos > 1 then select(st, list[pos - 1]) end
  elseif ev.key == "down" or ch == "j" then if pos and pos < #list then select(st, list[pos + 1]) end
  elseif ch == "g" then select(st, list[1])
  elseif ch == "G" then select(st, list[#list])
  elseif ev.key == "enter" or ch == " " or (ev.key == "ctrl" and ev.char == "o") then
    local e = entries[c.sel]
    if e then e.open = not e.open; c.follow = true end
  elseif ch == "/" then c.search = { q = "", editing = true }
  elseif ch == "n" and s then step(st, entries, -1)
  elseif ch == "N" and s then step(st, entries, 1)
  elseif ev.key == "ctrl" and (ev.char == "c" or ev.char == "q" or ev.char == "d") then
    return false -- interrupt and quit stay where they are
  end
  return true
end

-- status(st) -> the status-row chip while the card layer is up, else nil
function M.status(st)
  if not M.active(st) then return nil end
  local s = st.cards.search
  if s and s.editing then return "find: " .. s.q .. "_ (Enter, Esc)" end
  if s then
    local at = 0
    for k, i in ipairs(s.hits or {}) do if i == st.cards.sel then at = k end end
    return "find: " .. s.q .. " " .. at .. "/" .. #(s.hits or {}) .. (s.note and (" " .. s.note) or "")
      .. " (n older, N newer, / edit)"
  end
  return "cards: \u{2191}\u{2193} select, Enter expands, / find, Esc"
end

return M
