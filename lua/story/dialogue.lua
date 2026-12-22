-- story/dialogue.lua -- per-character dialogue: who says what, whether the
-- characters sound like each other, and the voice data drafting injects
-- (docs/story-style.md, step 5: per-character dialogue sheets).
--
--   story dialogue check  [n= | path=]  [min_words=40]   speakers who sound alike
--   story dialogue lines  name=  [k=5]                    a character's own lines
--
-- ATTRIBUTION is deliberately conservative: one speaker per paragraph (the
-- convention every manuscript here follows), taken from the paragraph's
-- narration -- the only character named there, or the one right next to a
-- speech verb ("said Vera", "Moth asked"). A paragraph it cannot attribute is
-- left out, never guessed: a wrong speaker would make two voices look alike.
--
-- DISTINCTNESS is plain, explainable stylometry over each speaker's lines
-- (no model), the same idea as story.baseline: line length, word length,
-- contractions, questions, exclamations, trailing-off, first person,
-- function-word share and hedges. Two speakers' distance is the mean
-- difference across markers in units of a typical spread between characters;
-- below the threshold they are flagged, with the markers that are closest,
-- so the author sees why ("both 6 words a line, no contractions").
--
-- VOICE DATA for drafting: a character sheet's `## Voice` (or Dialogue /
-- Speech) section -- a diction note plus quoted lines -- or, when the sheet
-- has none, up to three of the character's real lines from the manuscript.
local sb = require("story.book")
local si = require("story.index")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end
local function esc(s) return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")) end

M.VERBS = { "said", "says", "asked", "asks", "replied", "replies", "answered", "whispered", "muttered", "shouted",
            "called", "snapped", "told", "added", "murmured", "repeated", "went on", "agreed", "insisted" }

-- The book's speakers: { {id, name, aliases = {...}} } from the character
-- sheets and the story model's characters.
function M.cast(book)
  local out, by = {}, {}
  si.fresh(book)
  for _, c in ipairs(si.characters(book)) do
    local ok, al = pcall(json.decode, c.aliases or "[]")
    local rec = { id = c.id, name = (c.title and c.title ~= "") and c.title or c.id, aliases = ok and al or {}, path = c.path }
    out[#out + 1] = rec
    for _, a in ipairs(rec.aliases) do by[a:lower()] = rec end
  end
  local okm, sm = pcall(require, "story.model")
  if okm and sm.ensure_schema() then
    pcall(sm.sync_in, book.name, book.root)
    for _, e in ipairs(sm.q("SELECT id, name FROM st_entity WHERE book = ? AND kind = 'character' AND status = 'canon'", { book.name })) do
      local names = { e.name }
      for _, a in ipairs(sm.q("SELECT alias FROM st_alias WHERE book = ? AND entity = ?", { book.name, e.id })) do
        names[#names + 1] = a.alias
      end
      local known
      for _, nm in ipairs(names) do known = known or by[nm:lower()] end
      if not known then
        local rec = { id = e.id, name = e.name, aliases = {} }
        for _, nm in ipairs(names) do
          if not by[nm:lower()] then rec.aliases[#rec.aliases + 1] = nm; by[nm:lower()] = rec end
        end
        out[#out + 1] = rec
      end
    end
  end
  return out
end

local function norm_quotes(s) return (s:gsub("\u{201C}", '"'):gsub("\u{201D}", '"')) end

-- positions of each cast member's names in s -> { {rec, a, b} }
local function named(s, cast)
  local hits = {}
  for _, c in ipairs(cast) do
    for _, a in ipairs(c.aliases) do
      local pat = "%f[%w]" .. esc(a) .. "%f[%W]"
      local i = 1
      while true do
        local x, y = s:find(pat, i)
        if not x then break end
        hits[#hits + 1] = { rec = c, a = x, b = y }
        i = y + 1
      end
    end
  end
  return hits
end

local function speaker_of(narr, cast)
  local hits = named(narr, cast)
  local ids, first = {}, nil
  for _, h in ipairs(hits) do if not ids[h.rec.id] then ids[h.rec.id] = h.rec; first = first or h.rec end end
  local n = 0
  for _ in pairs(ids) do n = n + 1 end
  if n == 1 then return first end
  if n == 0 then return nil end
  -- several named: only a name right next to a speech verb decides
  local low = narr:lower()
  for _, h in ipairs(hits) do
    local before = low:sub(1, h.a - 1):match("(%a[%a ]-)%s*$") or ""
    local after = low:sub(h.b + 1):match("^%s*(%a[%a ]*)") or ""
    for _, v in ipairs(M.VERBS) do
      if before:sub(-#v) == v or after:sub(1, #v) == v then return h.rec end
    end
  end
  return nil
end

-- -> { {speaker = id, name, text, line} } for every attributed quote in text
function M.extract(text, cast, opts)
  opts = opts or {}
  local out = {}
  local n = 0
  for raw in (tostring(text) .. "\n"):gmatch("(.-)\n") do
    n = n + 1
    local line = norm_quotes(raw)
    if line:find('"', 1, true) and not line:match("^%s*>") and not line:match("^%s*#") then
      local quotes = {}
      for q in line:gmatch('"([^"]+)"') do quotes[#quotes + 1] = q end
      if #quotes > 0 then
        local narr = line:gsub('"[^"]*"', " ")
        local who = speaker_of(narr, cast)
        if who then
          for _, raw_q in ipairs(quotes) do
            local q = raw_q:gsub("^%s+", ""):gsub("[,%s]+$", "")
            if q:match("%a") then out[#out + 1] = { speaker = who.id, name = who.name, text = q, line = n, path = opts.path } end
          end
        end
      end
    end
  end
  return out
end

-- ---- the markers -----------------------------------------------------------------------------------------
local FUNCTION = {}
for w in ([[a an the and or but of to in on at for with by from as is was were be been had has have it its this
  that so if not no do did does which who what when where up out over into about just only very too all any some
  can will would could should may might must]]):gmatch("%a+") do FUNCTION[w] = true end
local FIRST = { i = true, me = true, my = true, mine = true, myself = true, we = true, us = true, our = true }
local HEDGE = { maybe = true, perhaps = true, probably = true, guess = true, suppose = true, sort = true, kind = true,
                well = true, actually = true, really = true, like = true, just = true }

-- name, label, typical spread between characters (the unit a difference is measured in)
M.MARKERS = {
  { "line_words", "words per line", 4 },
  { "word_len", "average word length", 0.35 },
  { "contractions", "contractions per 100 words", 3 },
  { "questions", "questions per line", 0.25 },
  { "exclaims", "exclamations per line", 0.2 },
  { "trailing", "trailing off (... or dash) per line", 0.15 },
  { "first_person", "first person per 100 words", 3 },
  { "function_words", "function-word share", 0.05 },
  { "hedges", "hedges per 100 words", 2 },
}

function M.features(lines)
  local nw, chars, contr, fn, fp, hedge = 0, 0, 0, 0, 0, 0
  local q, ex, tr = 0, 0, 0
  for _, l in ipairs(lines) do
    local t = l.text:gsub("\u{2019}", "'")
    for w in t:lower():gmatch("[%a']+") do
      nw = nw + 1
      chars = chars + #w:gsub("'", "")
      if w:match("n't$") or w:match("'[sdm]$") or w:match("'re$") or w:match("'ll$") or w:match("'ve$") then contr = contr + 1 end
      local bare = w:gsub("'.*$", "")
      if FUNCTION[bare] then fn = fn + 1 end
      if FIRST[bare] or w == "i'm" or w == "i'd" or w == "i'll" or w == "i've" then fp = fp + 1 end
      if HEDGE[bare] then hedge = hedge + 1 end
    end
    if t:find("?", 1, true) then q = q + 1 end
    if t:find("!", 1, true) then ex = ex + 1 end
    if t:find("%.%.%.%s*$") or t:find("\u{2026}%s*$") or t:find("\u{2014}%s*$") or t:find("%-%-%s*$") then tr = tr + 1 end
  end
  local nl = #lines
  if nl == 0 or nw == 0 then return nil, 0 end
  local p100 = function(c) return c * 100 / nw end
  return {
    line_words = nw / nl, word_len = chars / nw, contractions = p100(contr), questions = q / nl, exclaims = ex / nl,
    trailing = tr / nl, first_person = p100(fp), function_words = fn / nw, hedges = p100(hedge),
  }, nw
end

-- -> distance (0 = identical), { {label, a, b, d} } closest markers first
function M.distance(fa, fb)
  local rows, sum = {}, 0
  for _, m in ipairs(M.MARKERS) do
    local d = math.abs(fa[m[1]] - fb[m[1]]) / m[3]
    sum = sum + d
    rows[#rows + 1] = { key = m[1], label = m[2], a = fa[m[1]], b = fb[m[1]], d = d }
  end
  table.sort(rows, function(x, y) return x.d < y.d end)
  return sum / #M.MARKERS, rows
end

M.DEFAULTS = { min_words = 40, threshold = 0.6 }

-- Lines by speaker over texts -> { speakers = { {id, name, lines, words, f} }, pairs = flagged, skipped = {...} }
function M.analyse(texts, cast, opts)
  opts = opts or {}
  local by, order = {}, {}
  for _, t in ipairs(texts) do
    for _, l in ipairs(M.extract(t.text, cast, { path = t.path })) do
      if not by[l.speaker] then by[l.speaker] = { id = l.speaker, name = l.name, lines = {} }; order[#order + 1] = l.speaker end
      table.insert(by[l.speaker].lines, l)
    end
  end
  local speakers, thin = {}, {}
  for _, id in ipairs(order) do
    local s = by[id]
    s.f, s.words = M.features(s.lines)
    if s.f and s.words >= (tonumber(opts.min_words) or M.DEFAULTS.min_words) then speakers[#speakers + 1] = s
    else thin[#thin + 1] = s end
  end
  table.sort(speakers, function(a, b) return a.words > b.words end)
  local pairs_, all = {}, {}
  local thr = tonumber(opts.threshold) or M.DEFAULTS.threshold
  for i = 1, #speakers do
    for j = i + 1, #speakers do
      local d, rows = M.distance(speakers[i].f, speakers[j].f)
      local p = { a = speakers[i], b = speakers[j], d = d, rows = rows }
      all[#all + 1] = p
      if d < thr then pairs_[#pairs_ + 1] = p end
    end
  end
  table.sort(pairs_, function(x, y) return x.d < y.d end)
  return { speakers = speakers, thin = thin, flagged = pairs_, pairs = all, threshold = thr }
end

local function fmtv(v) return (math.abs(v) >= 10) and string.format("%.0f", v) or string.format("%.2f", v) end

function M.report(r, label)
  local out = { "== dialogue: " .. (label or "book") .. " ==" }
  if #r.speakers == 0 then
    out[#out + 1] = "No speaker has enough attributed dialogue to measure."
  end
  for _, s in ipairs(r.speakers) do
    out[#out + 1] = string.format("%-20s %d lines, %d words: %.1f words/line, %s contractions/100w, %s questions/line",
      s.name, #s.lines, s.words, s.f.line_words, fmtv(s.f.contractions), fmtv(s.f.questions))
  end
  for _, s in ipairs(r.thin) do
    out[#out + 1] = string.format("%-20s %d lines, %d words (too few to measure)", s.name, #s.lines, s.words or 0)
  end
  if #r.flagged == 0 then
    if #r.speakers > 1 then out[#out + 1] = string.format("DISTINCT: no two speakers closer than %.2f", r.threshold) end
  else
    for _, p in ipairs(r.flagged) do
      local why = {}
      for i = 1, math.min(3, #p.rows) do
        local x = p.rows[i]
        why[#why + 1] = string.format("%s %s vs %s", x.label, fmtv(x.a), fmtv(x.b))
      end
      out[#out + 1] = string.format("SOUND ALIKE: %s and %s (distance %.2f < %.2f): %s", p.a.name, p.b.name, p.d,
        r.threshold, table.concat(why, "; "))
    end
  end
  return table.concat(out, "\n")
end

-- ---- voice data for drafting -------------------------------------------------------------------------------
M.VOICE_SECTIONS = { voice = true, dialogue = true, speech = true, ["how they talk"] = true, diction = true }

-- A sheet's voice section -> note, lines, the sheet without it
function M.sheet_voice(sheet)
  local note, lines, rest = {}, {}, {}
  local inside = false
  for l in (tostring(sheet or "") .. "\n"):gmatch("(.-)\n") do
    local h = l:match("^##+%s+(.-)%s*$")
    if h then inside = M.VOICE_SECTIONS[h:lower():gsub("[%p]+$", "")] == true end
    if inside then
      if not h and l:match("%S") then
        local body = l:gsub("^%s*[%-%*]%s+", "")
        local nq = norm_quotes(body)
        if nq:match('^%s*"') then lines[#lines + 1] = body else note[#note + 1] = body end
      end
    else
      rest[#rest + 1] = l
    end
  end
  return table.concat(note, " "), lines, table.concat(rest, "\n")
end

-- Up to k of a character's own lines from the manuscript, newest first,
-- before chapter `upto` (so a drafter never sees lines from ahead).
function M.lines_for(book, c, k, upto)
  k = k or 3
  local cast = M.cast(book)
  local chs = si.chapters(book)
  local out = {}
  for i = #chs, 1, -1 do
    local ch = chs[i]
    if not upto or ch.n < upto then
      local text = sb.read(book.root .. "/" .. ch.path) or ""
      local got = M.extract(sb.drop_sections(text, book.m.drop_sections), cast, { path = ch.path })
      for j = #got, 1, -1 do
        local l = got[j]
        local words = select(2, l.text:gsub("%S+", ""))
        if l.speaker == c.id and words >= 3 then
          out[#out + 1] = l
          if #out >= k then return out end
        end
      end
    end
  end
  return out
end

-- The voice block for one present character, or nil when there is nothing real to show.
function M.voice_block(book, c, sheet, upto)
  local note, lines = M.sheet_voice(sheet)
  local src = "their sheet"
  if #lines == 0 then
    for _, l in ipairs(M.lines_for(book, c, 3, upto)) do lines[#lines + 1] = '"' .. l.text .. '"' end
    src = "the manuscript"
  end
  if note == "" and #lines == 0 then return nil end
  local out = {}
  if note ~= "" then out[#out + 1] = "Voice: " .. note end
  if #lines > 0 then
    out[#out + 1] = "How they talk (real lines from " .. src .. "; match the voice, not the words):"
    for i = 1, math.min(3, #lines) do out[#out + 1] = "  " .. lines[i] end
  end
  return table.concat(out, "\n")
end

-- ---- the `dialogue` noun -----------------------------------------------------------------------------------
local function texts_of(b, a)
  if a.text then return { { text = a.text, path = "text" } }, "text" end
  local out = {}
  si.fresh(b)
  for _, c in ipairs(si.chapters(b)) do
    if (not a.n or c.n == tonumber(a.n)) and (not a.path or c.path == a.path) then
      out[#out + 1] = { text = sb.drop_sections(sb.read(b.root .. "/" .. c.path) or "", b.m.drop_sections), path = c.path }
    end
  end
  if a.path and #out == 0 then
    local t = sb.read(a.path:sub(1, 1) == "/" and a.path or (b.root .. "/" .. a.path))
    if t then out[1] = { text = t, path = a.path } end
  end
  if #out == 0 then return nil, a.n and ("no chapter " .. tostring(a.n)) or "no chapters" end
  return out, a.n and ("chapter " .. a.n) or (a.path or "book")
end

local function dialogue_check(a)
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  local texts, label = texts_of(b, a)
  if not texts then return E(label) end
  local r = M.analyse(texts, M.cast(b), { min_words = a.min_words, threshold = a.threshold })
  return M.report(r, label)
end

local function dialogue_lines(a)
  local b, e = sb.resolve(a.book)
  if not b then return E(e) end
  if not a.name then return E("dialogue lines needs name=") end
  local want = a.name:lower()
  local who
  for _, c in ipairs(M.cast(b)) do
    if c.id:lower() == want or c.name:lower() == want then who = c end
    for _, al in ipairs(c.aliases) do if al:lower() == want then who = who or c end end
  end
  if not who then return E("no character '" .. a.name .. "'") end
  local got = M.lines_for(b, who, tonumber(a.k) or 5)
  if #got == 0 then return "No attributed lines for " .. who.name .. " yet." end
  local out = { who.name .. ":" }
  for _, l in ipairs(got) do out[#out + 1] = string.format("  %s:%d  \"%s\"", l.path or "?", l.line, l.text) end
  return table.concat(out, "\n")
end

M.ACTIONS = { dialogue = { check = dialogue_check, lines = dialogue_lines } }
M.DEFAULT = { dialogue = "check" }
M.DESCRIPTION = "dialogue check (n=|path=|text=, min_words=, threshold=): each speaker's dialogue measured, and "
  .. "speakers who sound alike flagged with why; dialogue lines name= k=: a character's own lines."
M.PROPS = {
  min_words = { type = "integer", description = "dialogue check: words a speaker needs to be measured (default 40)" },
  threshold = { type = "number", description = "dialogue check: distance under which two speakers sound alike (default 0.6)" },
}

return M
