-- story/view.lua -- how a book LOOKS in the TUI and the studio's Story tab: one
-- view model per screen, plain text renderers. Same rules as tracker_view:
-- readability over decoration, status is a glyph PLUS a word, no line wider
-- than the terminal.
--
--   /story                 the books: chapters, words (of target)
--   /story chapters [book] the chapter navigator
--   /story bible|char|timeline|scenes|findings|proposals|edits   the story model's views (M6)
--   /story context <scene|beat>   what the drafter would see for a scene, tier by tier
--   @t is a story time, a scene (@S3) or a chapter (@ch7: the end of chapter 7)
--   /story <noun> <action> key=value ...   any `story` tool call
local sb = require("story.book")
local si = require("story.index")
local tv = require("tracker_view")
local M = {}

M.GLYPH = { draft = "◐", done = "✓" }
local dw, wrap = tv.display_width, tv.wrap

local function fit(s, width)
  local out = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do
    if dw(line) <= width then out[#out + 1] = line
    else
      local ind = line:match("^(%s*)")
      for i, l in ipairs(wrap(line, width - #ind)) do out[#out + 1] = (i == 1 and ind or ind .. "  ") .. l end
    end
  end
  return table.concat(out, "\n")
end
M.fit = fit

-- ---- models -------------------------------------------------------------------------
function M.books_model()
  local out = {}
  for _, b in ipairs(sb.list()) do
    si.fresh(b)
    local t = require("story.core").totals(b)
    out[#out + 1] = { name = b.name, title = b.m.title or b.name, root = b.root, chapters = t.chapters,
                      done = t.done, words = t.words, target = b.m.target_words }
  end
  return out
end

function M.chapters_model(spec)
  local b, e = sb.resolve(spec)
  if not b then return nil, e end
  si.fresh(b)
  local rows, words, done = {}, 0, 0
  for _, c in ipairs(si.chapters(b)) do
    local st = c.done == 1 and "done" or "draft"
    if st == "done" then done = done + 1 end
    words = words + (c.words or 0)
    rows[#rows + 1] = { n = c.n, label = c.label ~= "" and c.label or nil, status = st, glyph = M.GLYPH[st],
                        title = (c.title ~= "" and c.title) or c.path, words = c.words or 0, path = c.path,
                        variant = c.variant,
                        shrunk = si.shrunk(c) and { words = c.longest, variant = c.longest_variant } or nil }
  end
  local shrunk = 0
  for _, r in ipairs(rows) do if r.shrunk then shrunk = shrunk + 1 end end
  return { name = b.name, title = b.m.title or b.name, rows = rows, words = words, done = done,
           target = b.m.target_words, shrunk = shrunk }
end

-- ---- renderers ----------------------------------------------------------------------
local function words_of(n, target)
  if target and target > 0 then return string.format("%d / %d words (%d%%)", n, target, math.floor(100 * n / target)) end
  return string.format("%d words", n)
end

function M.render_books(model, width)
  if #model == 0 then return "No books yet. In a book's directory: /story book init" end
  local out = {}
  for _, b in ipairs(model) do
    out[#out + 1] = b.name .. (b.title ~= b.name and ("  — " .. b.title) or "")
    out[#out + 1] = string.format("  %d chapters (%d done), %s", b.chapters, b.done, words_of(b.words, b.target))
    out[#out + 1] = "  " .. b.root
  end
  return fit(table.concat(out, "\n"), width)
end

function M.render_chapters(m, width)
  local out = { m.title .. "  (" .. m.name .. ")",
    string.format("%d chapters: %d done, %d in draft — %s", #m.rows, m.done, #m.rows - m.done, words_of(m.words, m.target)) }
  if (m.shrunk or 0) > 0 then
    out[#out + 1] = string.format("! %d chapter(s) read from a variant much shorter than another (see !)", m.shrunk)
  end
  out[#out + 1] = ""
  local numw = 3
  for _, r in ipairs(m.rows) do
    local lead = string.format("%s %" .. numw .. "s ", r.glyph, r.label or tostring(r.n))
    local tail = string.format("  %6d  %s", r.words, r.status)
    local room = width - dw(lead) - dw(tail)
    if room >= 12 then
      local t = wrap(r.title, room)
      out[#out + 1] = lead .. t[1] .. string.rep(" ", room - dw(t[1])) .. tail
      for i = 2, #t do out[#out + 1] = string.rep(" ", dw(lead)) .. t[i] end
    else
      out[#out + 1] = lead .. r.status
      for _, l in ipairs(wrap(r.title .. " — " .. r.words .. " words", width - 4)) do out[#out + 1] = "    " .. l end
    end
    if r.shrunk then
      local v = r.shrunk.variant == "" and "the base file" or ("the " .. r.shrunk.variant .. " file")
      local msg = string.format("! %s is SHORTER than %s (%d vs %d words)", r.variant == "" and "this" or r.variant,
        v, r.words, r.shrunk.words)
      for _, l in ipairs(wrap(msg, width - dw(lead))) do out[#out + 1] = string.rep(" ", dw(lead)) .. l end
    end
  end
  if #m.rows == 0 then out[#out + 1] = "(no chapters matched the manifest: /story book check_layout)" end
  return fit(table.concat(out, "\n"), width)
end

-- ---- the story model's views (M6) -----------------------------------------------------
-- Each is a plain table the TUI renders below and the studio's Story tab
-- (studio/data/core/storyview.lua) draws, so a book reads the same in both.
-- `at` is when: a story time (t), a scene (S3: its time) or a chapter (ch7:
-- its last scene's time, so the world as the chapter leaves it).
local function model_book(spec)
  local b, e = sb.resolve(spec)
  if not b then return nil, e end
  local sm = require("story.model")
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  return b, sm
end

-- at -> t, label | nil, err. nil at is now (nil t, no label).
function M.resolve_at(book, at)
  if at == nil or at == "" then return nil end
  if tonumber(at) then return tonumber(at), "t=" .. tostring(tonumber(at)) end
  local s = tostring(at):gsub("^@", "")
  local st = require("story.structure")
  local sid = s:upper():match("^(S%d+)$")
  if sid then
    local sc = st.scene(book, sid)
    if not sc then return nil, "no scene " .. sid end
    local t = tonumber(sc.t) or tonumber(sc.pos)
    if not t then return nil, sid .. " has no story time" end
    return t, sid .. " (t=" .. tostring(t) .. ")"
  end
  local n = s:lower():match("^ch?a?p?t?e?r?%s*(%d+)$")
  if n then
    local last
    for _, sc in ipairs(st.scenes(book, tonumber(n))) do
      local t = tonumber(sc.t) or tonumber(sc.pos)
      if t and (not last or t > last) then last = t end
    end
    if not last then return nil, "chapter " .. n .. " has no scenes with a story time (story scene add chapter=" .. n .. ")" end
    return last, "the end of chapter " .. n .. " (t=" .. tostring(last) .. ")"
  end
  return nil, "@" .. s .. " is not a story time, a scene (S3) or a chapter (ch7)"
end

local function delta_text(d)
  if d.op == "move" then return d.entity .. " → " .. tostring(d.target) end
  if d.op == "acquire" then return d.entity .. " acquires " .. tostring(d.target) end
  if d.op == "lose" then return d.entity .. " loses " .. tostring(d.target) end
  if d.op == "set" then return d.entity .. " " .. tostring(d.field) .. "=" .. tostring(d.value) end
  if d.op == "relate" then return d.entity .. "/" .. tostring(d.target) .. " " .. tostring(d.field) .. " " .. tostring(d.value) end
  return d.op .. " " .. d.entity
end
M.delta_text = delta_text

-- A one-line "where they are and what they carry" for an entity at t.
local function state_note(sm, book, e, at)
  local st = sm.state(book, e.id, at)
  local bits = {}
  if st.ended then bits[#bits + 1] = "ended t=" .. st.ended end
  if st.place then bits[#bits + 1] = "at " .. st.place end
  if #st.items > 0 then bits[#bits + 1] = "holds " .. table.concat(st.items, ", ") end
  if e.kind == "item" then
    local h = sm.holder(book, e.id, at)
    if h then bits[#bits + 1] = "held by " .. h end
  end
  if e.kind == "place" then
    local here = sm.present(book, e.id, at)
    if #here > 0 then bits[#bits + 1] = "here: " .. table.concat(here, ", ") end
  end
  return table.concat(bits, " · ")
end

M.KIND_ORDER = { "character", "place", "item", "faction", "group", "other" }

-- The bible: every canon entity by kind, with aliases and its state at `at`.
function M.bible_model(spec, when)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local at, label = M.resolve_at(b.name, when)
  if when and not at then return nil, label end
  local groups, by = {}, {}
  for _, k in ipairs(M.KIND_ORDER) do by[k] = { kind = k, rows = {} } end
  for _, e in ipairs(sm.q("SELECT * FROM st_entity WHERE book = ? AND status = 'canon' ORDER BY kind, name, id", { b.name })) do
    local al = {}
    for _, a in ipairs(sm.q("SELECT alias FROM st_alias WHERE book = ? AND entity = ? ORDER BY alias", { b.name, e.id })) do
      if a.alias ~= e.name then al[#al + 1] = a.alias end
    end
    local g = by[e.kind] or by.other
    g.rows[#g.rows + 1] = { id = e.id, name = e.name, kind = e.kind, aliases = al, body = e.body ~= "" and e.body or nil,
                            note = state_note(sm, b.name, e, at) }
  end
  local n = 0
  for _, k in ipairs(M.KIND_ORDER) do
    if #by[k].rows > 0 then groups[#groups + 1] = by[k]; n = n + #by[k].rows end
  end
  return { name = b.name, title = b.m.title or b.name, at = at, at_label = label, groups = groups, count = n }
end

-- One character (or any entity) at `at`: state, relations, what they know
-- and the secrets they do NOT know yet, and their history up to then.
function M.character_model(spec, name, when)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local at, label = M.resolve_at(b.name, when)
  if when and not at then return nil, label end
  local e, ee = sm.resolve1(b.name, name or "")
  if not e then return nil, ee end
  local st = sm.state(b.name, e.id, at)
  local rel = {}
  for other, fs in pairs(st.relations) do
    local parts = {}
    for f, v in pairs(fs) do parts[#parts + 1] = f .. " " .. tostring(v) end
    table.sort(parts)
    rel[#rel + 1] = other .. ": " .. table.concat(parts, ", ")
  end
  table.sort(rel)
  local fields = {}
  for k, v in pairs(st.fields) do fields[#fields + 1] = k .. "=" .. tostring(v) end
  table.sort(fields)
  local knows, unknown = {}, {}
  for _, k in ipairs(sm.known(b.name, e.id, at)) do
    knows[#knows + 1] = { fact = k.fact, body = k.fact_body, t = k.learned_t, how = k.how,
                          stale = k.fact_status == "retconned" or nil }
  end
  for _, f in ipairs(sm.unknown(b.name, e.id, at)) do unknown[#unknown + 1] = { fact = f.id, body = f.body } end
  local hist = {}
  for _, h in ipairs(st.history) do hist[#hist + 1] = { t = h.t, event = h.event, text = delta_text(h) } end
  return { name = b.name, id = e.id, display = e.name, kind = e.kind, body = e.body ~= "" and e.body or nil, at = at,
           at_label = label,
           place = st.place, ended = st.ended, items = st.items, fields = fields, relations = rel,
           knows = knows, unknown = unknown, history = hist }
end

-- The timeline: canon events in story-time order (with their telling
-- position when it differs), then the plan's events still to be written.
function M.timeline_model(spec)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local rows = {}
  for _, ev in ipairs(sm.q([[SELECT * FROM st_event WHERE book = ? AND status IN ('canon','planned')
      ORDER BY CASE status WHEN 'canon' THEN 0 ELSE 1 END, t, pos, CAST(SUBSTR(id, 2) AS INTEGER)]], { b.name })) do
    local ds = {}
    for _, d in ipairs(sm.q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { b.name, ev.id })) do
      ds[#ds + 1] = delta_text(d)
    end
    rows[#rows + 1] = { id = ev.id, t = ev.t, pos = ev.pos ~= ev.t and ev.pos or nil, status = ev.status,
                        summary = ev.summary, deltas = ds, secret = ev.secret == 1 or nil }
  end
  return { name = b.name, title = b.m.title or b.name, rows = rows }
end

-- Scenes and their beats, by chapter.
function M.scenes_model(spec)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local st = require("story.structure")
  local chapters, by = {}, {}
  for _, sc in ipairs(st.scenes(b.name)) do
    local ch = tonumber(sc.chapter) or 0
    if not by[ch] then by[ch] = { chapter = ch, scenes = {} }; chapters[#chapters + 1] = by[ch] end
    local beats = {}
    for _, bt in ipairs(st.beats(b.name, sc.id)) do
      beats[#beats + 1] = { id = bt.id, kind = bt.kind, text = bt.body, pays = bt.pays }
    end
    table.insert(by[ch].scenes, { id = sc.id, title = sc.title ~= "" and sc.title or nil, pos = sc.pos, t = sc.t,
      pov = sc.pov, place = sc.place, beats = beats })
  end
  table.sort(chapters, function(x, y) return x.chapter < y.chapter end)
  return { name = b.name, title = b.m.title or b.name, chapters = chapters }
end

-- The plot-hole detectors' findings (story.detect), errors first.
function M.findings_model(spec)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local fs, err = require("story.detect").run(b)
  if not fs then return nil, err end
  local rows, errors = {}, 0
  for _, f in ipairs(fs) do
    if f.severity == "error" then errors = errors + 1 end
    rows[#rows + 1] = { key = f.key, kind = f.kind, severity = f.severity, message = f.message, remedy = f.remedy,
                        fixable = f.proposal ~= nil or nil, n = #rows + 1 }
  end
  -- errors first; otherwise the detectors' own order (table.sort is not stable)
  table.sort(rows, function(x, y)
    if x.severity ~= y.severity then return x.severity == "error" end
    return x.n < y.n
  end)
  return { name = b.name, title = b.m.title or b.name, rows = rows, errors = errors, warnings = #rows - errors }
end

-- Pending proposals, grouped the way they are decided: by group, then kind.
function M.proposals_model(spec)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local groups, last, n = {}, nil, 0
  for _, r in ipairs(sm.q([[SELECT * FROM st_proposal WHERE book = ? AND status = 'pending'
      ORDER BY grp, kind, CAST(SUBSTR(id, 2) AS INTEGER)]], { b.name })) do
    local g = (r.grp ~= "" and r.grp or "(ungrouped)") .. " / " .. r.kind
    if g ~= last then groups[#groups + 1] = { title = g, rows = {} }; last = g end
    n = n + 1
    table.insert(groups[#groups].rows, { id = r.id, summary = r.summary, origin = r.origin,
      in_plan = r.plan_match == 1 or nil, result = r.result ~= "" and r.result or nil })
  end
  return { name = b.name, title = b.m.title or b.name, groups = groups, count = n }
end

-- Span edits (story/edit.lua): what each would change, as a diff, live ones
-- first -- pending (waiting for the author's apply), then stale (the span
-- changed since the run) and rejected (with why) -- then the decided ones,
-- newest first, so the list reads as a review queue with its history below.
M.EDIT_ORDER = { pending = 1, stale = 2, rejected = 3, applied = 4, discarded = 5 }
function M.edits_model(spec)
  local b, e = sb.resolve(spec)
  if not b then return nil, e end
  local ed = require("story.edit")
  local rows, counts = {}, {}
  for k, r in ipairs(ed.edits(b)) do
    counts[r.status] = (counts[r.status] or 0) + 1
    local span = r.span or {}
    rows[#rows + 1] = { id = r.id, op = r.op, status = r.status, path = r.path, k = k,
      span = (span[1] or "?") .. (#span > 1 and ("-" .. span[#span]) or ""),
      insert = r.mode == "insert" or nil, before = r.before or {}, after = r.after or {},
      before_words = sb.word_count(table.concat(r.before or {}, "\n\n")),
      after_words = sb.word_count(table.concat(r.after or {}, "\n\n")),
      events = r.events or {}, why = r.why, notes = r.notes, ids = r.ids }
  end
  table.sort(rows, function(x, y)
    local ox, oy = M.EDIT_ORDER[x.status] or 9, M.EDIT_ORDER[y.status] or 9
    if ox ~= oy then return ox < oy end
    if ox <= 3 then return x.k < y.k end
    return x.k > y.k
  end)
  return { name = b.name, title = b.m.title or b.name, rows = rows, pending = counts.pending or 0,
           stale = counts.stale or 0, rejected = counts.rejected or 0, applied = counts.applied or 0 }
end

-- The context inspector for a scene (or the scene of a beat): every item the
-- drafter could be given, by tier, with why it is there, what it costs and
-- whether it was kept, dropped over its tier's budget, or withheld.
function M.context_model(spec, ref)
  local b, sm = model_book(spec)
  if not b then return nil, sm end
  local st = require("story.structure")
  ref = tostring(ref or ""):upper()
  local beat = ref:match("^B%d+$") and ref or nil
  local sid = beat and st.scene_of_beat(b.name, beat) or ref
  if not sid or sid == "" then return nil, "which scene? /story context S1 (or a beat, B4)" end
  local ctx, e = st.context(b.name, sid, { beat = beat })
  if not ctx then return nil, e end
  local sc = ctx.scene
  local tiers, kept, dropped, held, chars = {}, 0, 0, 0, 0
  for _, tr in ipairs(st.TIERS) do
    local ti = ctx.tiers[tr.n]
    local rows = {}
    for _, it in ipairs(ctx.items) do
      if it.tier == tr.n then
        local fate = it.state == "kept" and "kept" or (it.state:match("^dropped") and "dropped" or "withheld")
        rows[#rows + 1] = { label = it.label, reason = it.reason, cost = it.cost or 0, fate = fate,
                            why = fate ~= "kept" and it.state or nil }
        if fate == "kept" then kept = kept + 1; chars = chars + (it.cost or 0)
        elseif fate == "dropped" then dropped = dropped + 1 else held = held + 1 end
      end
    end
    tiers[#tiers + 1] = { n = tr.n, name = ti.name or tr.name, used = ti.used or 0, budget = ti.budget or tr.budget, rows = rows }
  end
  return { name = b.name, title = b.m.title or b.name, beat = beat,
           scene = { id = sc.id, title = sc.title ~= "" and sc.title or nil, chapter = sc.chapter, pos = sc.pos, t = sc.t,
                     pov = sc.pov, place = sc.place },
           tiers = tiers, kept = kept, dropped = dropped, withheld = held, chars = chars }
end

local function at_label(at, label) return at and ("  as of " .. (label or ("t=" .. tostring(at)))) or "" end

function M.render_bible(m, width)
  local out = { m.title .. "  — the bible" .. at_label(m.at, m.at_label), string.format("%d entities", m.count) }
  for _, g in ipairs(m.groups) do
    out[#out + 1] = ""
    out[#out + 1] = g.kind:sub(1, 1):upper() .. g.kind:sub(2) .. "s  " .. #g.rows
    for _, r in ipairs(g.rows) do
      out[#out + 1] = "  " .. r.name .. "  (" .. r.id .. ")" .. (#r.aliases > 0 and ("  aka " .. table.concat(r.aliases, ", ")) or "")
      if r.note ~= "" then out[#out + 1] = "      " .. r.note end
    end
  end
  if m.count == 0 then out[#out + 1] = "(no entities yet: /story entity add kind=character name=...)" end
  return fit(table.concat(out, "\n"), width)
end

function M.render_character(m, width)
  local out = { m.display .. "  (" .. m.id .. ", " .. m.kind .. ")" .. at_label(m.at, m.at_label) }
  if m.body then out[#out + 1] = m.body end
  local now = {}
  if m.ended then now[#now + 1] = "ended at t=" .. m.ended end
  if m.place then now[#now + 1] = "at " .. m.place end
  if #m.items > 0 then now[#now + 1] = "holds " .. table.concat(m.items, ", ") end
  for _, f in ipairs(m.fields) do now[#now + 1] = f end
  out[#out + 1] = #now > 0 and table.concat(now, " · ") or "(no state yet)"
  if #m.relations > 0 then
    out[#out + 1] = ""; out[#out + 1] = "Relations"
    for _, r in ipairs(m.relations) do out[#out + 1] = "  " .. r end
  end
  out[#out + 1] = ""; out[#out + 1] = "Knows  " .. #m.knows
  for _, k in ipairs(m.knows) do
    out[#out + 1] = string.format("  %s  %s  (t=%s, %s)%s", k.fact, k.body, tostring(k.t), k.how,
      k.stale and "  ! retconned" or "")
  end
  out[#out + 1] = "Does NOT yet know  " .. #m.unknown
  for _, f in ipairs(m.unknown) do out[#out + 1] = "  " .. f.fact .. "  " .. f.body end
  if #m.history > 0 then
    out[#out + 1] = ""; out[#out + 1] = "History"
    for _, h in ipairs(m.history) do out[#out + 1] = string.format("  t=%-6s %-4s %s", tostring(h.t), h.event, h.text) end
  end
  return fit(table.concat(out, "\n"), width)
end

function M.render_timeline(m, width)
  local out = { m.title .. "  — timeline" }
  local planned = false
  for _, r in ipairs(m.rows) do
    if r.status == "planned" and not planned then out[#out + 1] = ""; out[#out + 1] = "Planned (not yet written)"; planned = true end
    out[#out + 1] = string.format("t=%-6s %-4s %s%s%s", tostring(r.t), r.id, r.summary,
      r.pos and ("  (told at pos " .. tostring(r.pos) .. ")") or "", r.secret and "  [secret]" or "")
    if #r.deltas > 0 then out[#out + 1] = "           " .. table.concat(r.deltas, "; ") end
  end
  if #m.rows == 0 then out[#out + 1] = "(no events yet: /story event add t= summary= deltas=)" end
  return fit(table.concat(out, "\n"), width)
end

function M.render_scenes(m, width)
  local out = { m.title .. "  — scenes" }
  for _, c in ipairs(m.chapters) do
    out[#out + 1] = ""
    out[#out + 1] = "Chapter " .. c.chapter
    for _, sc in ipairs(c.scenes) do
      out[#out + 1] = string.format("  %s%s  pos %s t %s%s%s", sc.id, sc.title and ("  " .. sc.title) or "",
        tostring(sc.pos), tostring(sc.t), sc.pov and ("  POV " .. sc.pov) or "", sc.place and ("  at " .. sc.place) or "")
      for _, bt in ipairs(sc.beats) do
        out[#out + 1] = string.format("      %s [%s] %s%s", bt.id, bt.kind, bt.text, bt.pays and ("  (pays " .. bt.pays .. ")") or "")
      end
    end
  end
  if #m.chapters == 0 then out[#out + 1] = "(no scenes yet: /story scene add chapter= title=)" end
  return fit(table.concat(out, "\n"), width)
end

function M.render_findings(m, width)
  local out = { m.title .. "  — findings", string.format("%d error(s), %d warning(s)", m.errors, m.warnings) }
  for _, f in ipairs(m.rows) do
    out[#out + 1] = (f.severity == "error" and "✗ " or "! ") .. f.severity .. "  " .. f.key
    out[#out + 1] = "    " .. f.message
    out[#out + 1] = "    fix: " .. f.remedy .. (f.fixable and ("  (/story detect fix key=" .. f.key .. ")") or "")
  end
  if #m.rows == 0 then out[#out + 1] = "No findings." end
  return fit(table.concat(out, "\n"), width)
end

function M.render_proposals(m, width)
  local out = { m.title .. "  — proposals", string.format("%d pending", m.count) }
  for _, g in ipairs(m.groups) do
    out[#out + 1] = ""
    out[#out + 1] = g.title
    for _, r in ipairs(g.rows) do
      out[#out + 1] = "  " .. r.id .. (r.in_plan and " (in plan)" or "") .. "  " .. r.summary
      if r.result then out[#out + 1] = "      " .. r.result end
    end
  end
  if m.count > 0 then
    out[#out + 1] = ""
    out[#out + 1] = "Accept: /story proposal accept ids=Q1,Q2 | group=<g> | all=true   Reject: /story proposal reject ..."
  end
  return fit(table.concat(out, "\n"), width)
end

M.EDIT_GLYPH = { pending = "◐", stale = "!", rejected = "✗", applied = "✓", discarded = "·" }
function M.render_edits(m, width)
  local out = { m.title .. "  — edits",
    string.format("%d pending, %d stale, %d rejected, %d applied", m.pending, m.stale, m.rejected, m.applied) }
  for _, r in ipairs(m.rows) do
    out[#out + 1] = ""
    local size = r.insert and string.format("+%d words after %s", r.after_words, r.span)
      or string.format("%d -> %d words", r.before_words, r.after_words)
    out[#out + 1] = string.format("%s %s  %s %s  %s %s  %s", M.EDIT_GLYPH[r.status] or "?", r.id, r.status, r.op,
      r.path, r.span, size)
    if #r.events > 0 then out[#out + 1] = "    keeps " .. table.concat(r.events, ", ") end
    for _, w in ipairs(r.why or {}) do out[#out + 1] = "    why: " .. w end
    for _, w in ipairs(r.notes or {}) do out[#out + 1] = "    note: " .. w end
    -- the diff only where there is still a decision to make
    if r.status == "pending" or r.status == "stale" then
      if not r.insert then for _, p in ipairs(r.before) do out[#out + 1] = "    - " .. p end end
      for _, p in ipairs(r.after) do out[#out + 1] = "    + " .. p end
      if r.status == "pending" then
        out[#out + 1] = "    apply: /story edit apply id=" .. r.id .. "   discard: /story edit discard id=" .. r.id
      else
        out[#out + 1] = "    the span changed since the run: run it again, or /story edit discard id=" .. r.id
      end
    elseif r.status == "applied" and r.ids then
      out[#out + 1] = "    anchors now " .. table.concat(r.ids, ",")
    end
  end
  if #m.rows == 0 then out[#out + 1] = "No edits. /story edit run op=expand n=7 span=A3-A4, or /story draft redo n=7 span=A3 text=..." end
  return fit(table.concat(out, "\n"), width)
end

function M.render_context(m, width)
  local sc = m.scene
  local out = { string.format("%s  — context for %s%s%s", m.title, sc.id, sc.title and ("  " .. sc.title) or "",
      m.beat and (", beat " .. m.beat) or ""),
    string.format("chapter %s, pos %s, t %s%s%s", tostring(sc.chapter), tostring(sc.pos), tostring(sc.t),
      sc.pov and ("  POV " .. sc.pov) or "", sc.place and ("  at " .. sc.place) or ""),
    string.format("%d kept (%d chars), %d dropped, %d withheld", m.kept, m.chars, m.dropped, m.withheld) }
  for _, tr in ipairs(m.tiers) do
    out[#out + 1] = ""
    out[#out + 1] = string.format("Tier %d  %s  (%d/%d chars)", tr.n, tr.name, tr.used, tr.budget)
    for _, r in ipairs(tr.rows) do
      local g = r.fate == "kept" and "✓ kept    " or (r.fate == "dropped" and "✗ DROPPED " or "… withheld")
      out[#out + 1] = string.format("  %s %5d  %s — %s", g, r.cost, r.label, r.reason)
      if r.why then out[#out + 1] = "             (" .. r.why .. ")" end
    end
    if #tr.rows == 0 then out[#out + 1] = "  (nothing)" end
  end
  out[#out + 1] = ""
  out[#out + 1] = "The packet text: /story context show scene=" .. sc.id .. " text=true"
  return fit(table.concat(out, "\n"), width)
end

-- The views by name: the TUI's /story <view> and the studio's tabs share it.
-- Each entry: model(book, arg, at) -> model | nil, err; render(model, width).
M.VIEWS = {
  books     = { model = function() return M.books_model() end, render = M.render_books },
  chapters  = { model = function(book) return M.chapters_model(book) end, render = M.render_chapters },
  bible     = { model = function(book, _, at) return M.bible_model(book, at) end, render = M.render_bible },
  char      = { model = function(book, name, at) return M.character_model(book, name, at) end, render = M.render_character },
  timeline  = { model = function(book) return M.timeline_model(book) end, render = M.render_timeline },
  scenes    = { model = function(book) return M.scenes_model(book) end, render = M.render_scenes },
  findings  = { model = function(book) return M.findings_model(book) end, render = M.render_findings },
  proposals = { model = function(book) return M.proposals_model(book) end, render = M.render_proposals },
  edits     = { model = function(book) return M.edits_model(book) end, render = M.render_edits },
  context   = { model = function(book, ref) return M.context_model(book, ref) end, render = M.render_context },
}
M.VIEW_ORDER = { "books", "chapters", "bible", "timeline", "scenes", "findings", "proposals", "edits", "char", "context" }

-- -> text | nil, err: one view, rendered.
function M.render_view(name, book, arg, at, width)
  local v = M.VIEWS[name]
  if not v then return nil, "no view '" .. tostring(name) .. "'" end
  local m, e = v.model(book, arg, at)
  if not m then return nil, e end
  return v.render(m, width or 80)
end

-- ---- the command -----------------------------------------------------------------------
-- "key=value" words (quotes allowed around a value) into a table.
function M.parse_kv(s)
  local a = {}
  local i = 1
  while i <= #s do
    local k, rest = s:match("^%s*([%w_]+)=()", i)
    if not k then
      local w, nx = s:match("^%s*(%S+)()", i)
      if not w then break end
      a[#a + 1] = w; i = nx
    else
      local j = rest
      local v
      local qch = s:sub(j, j)
      if qch == '"' or qch == "'" then
        local close = s:find(qch, j + 1, true) or (#s + 1)
        v = s:sub(j + 1, close - 1); i = close + 1
      else
        v, i = s:match("^(%S*)()", j)
      end
      if v == "true" then v = true elseif v == "false" then v = false end
      a[k] = v
    end
  end
  return a
end

M.HELP = table.concat({
  "/story                          the books",
  "/story chapters [book]          chapter navigator",
  "/story bible [book] [@t]        every entity by kind, with its state at story time t",
  "                                (@S3 as of a scene, @ch7 as of the end of a chapter)",
  "/story char <name> [@t]         one character: state, relations, knows / does NOT know, history",
  "/story context <S1|B4>          what the drafter would see for a scene: tiers, reasons, costs, fates",
  "/story timeline|scenes|findings|proposals|edits [book]",
  "/story lengthen <n> [+800|4000|30%]   plan how a chapter grows, with what it costs; without an",
  "                                amount, how far that got. Then /story lengthen run|keep|drop n=<n> [items=1,3]",
  "/story <noun> <action> k=v ...  any story tool call, e.g.",
  "    /story book init path=~/novel      /story book check_layout",
  "    /story book export format=epub     /story book export format=docx to=~/Desktop author=\"...\"",
  "    /story search query=\"red door\"    /story character get name=vera",
  "    /story chapter get n=7             /story style check n=7",
  "    /story kb status                   /story kb search query=\"red door\" layers=notes,canon",
  "    /story canon import path=plan/characters.md",
  "    /story pass run name=tighten n=7   /story pass apply id=PS1",
  "    /story dialogue check              /story dialogue lines name=vera",
  "    /story anchor list n=7             /story edit run op=expand n=7 span=A3-A4",
  "    /story edit apply id=ED1           /story edit discard id=ED1   /story draft redo n=7 span=A3 text=\"...\"",
  "    /story detect run                  /story detect fix key=two-holders:E3",
  "    /story bench run suite=detect|prose|slop|degrade|all|judge [compare=\"beat=a.md;para=b.md\"]",
  "    /story bench run suite=consistency prompts=set.jsonl model=<m> judge_model=<j> max_calls=20",
  "    /story extract run n=7             /story extract import   /story proposal accept group=ch07",
}, "\n")

-- Was this process started from an agent's shell? The bash tool (and a
-- generated tool's sys.exec) marks the shell it runs (tools.mark_agent_shell);
-- a wrapped agent in a bmux pane carries its BOGGART_AGENT_ID, which a pane a
-- person types in has cleared. Either way the caller is the model, and a model
-- does not get the author's pen by shelling out to `boggart story`.
function M.agent_invoked()
  for _, name in ipairs{ "BOGGART_AGENT_SHELL", "BOGGART_AGENT_ID" } do
    local v = os.getenv(name)
    if v and v ~= "" then return true end
  end
  return false
end

-- opts.author: the caller vouches that a person typed this (/story at the
-- prompt, `boggart story` from a human's shell). Without it a write is a
-- proposal and a proposal cannot be decided, as for the `story` tool.
function M.command(args, width, opts)
  args = args or ""
  width = width or 80
  local a = M.parse_kv(args)
  local first = a[1]
  if not first then return M.render_books(M.books_model(), width) end
  if first == "help" then return M.HELP end
  if first == "chapters" then
    local m, e = M.chapters_model(a[2] or a.book)
    return m and M.render_chapters(m, width) or ("story: " .. e)
  end
  -- `context show scene=` (and any other action) is the tool's; `context S1` is the view
  local tool_ctx = first == "context" and (a[2] == "show" or a.text ~= nil or a.budget ~= nil)
  if M.VIEWS[first] and not tool_ctx then
    -- /story char vera @7 book=x: positional words are the name and @when
    -- (@7 a story time, @S3 a scene, @ch7 the end of a chapter)
    local at, rest = a.as_of or a.t, {}
    for i = 2, #a do
      local w = tostring(a[i]):match("^@(.+)$")
      if w then at = w else rest[#rest + 1] = a[i] end
    end
    local book, arg = a.book, nil
    if first == "char" then arg = a.name or rest[1]; book = book or rest[2]
    elseif first == "context" then arg = a.scene or a.beat or rest[1]; book = book or rest[2]
    else book = book or rest[1] end
    if first == "char" and not arg then return "story: /story char <name> [@t|@S3|@ch7] [book]" end
    if first == "context" and not arg then return "story: /story context <S1|B4> [book]" end
    local out, e = M.render_view(first, book, arg, at, width)
    return out or ("story: " .. tostring(e))
  end
  local sc = require("story.core")
  -- /story lengthen 3 +800: a chapter and how much (words more, words in all, or %)
  if first == "lengthen" and tostring(a[2] or ""):match("^%d+$") then
    local much = tostring(a[3] or "")
    a.n = a[2]
    if much:match("%%$") then a.by = much elseif much:match("^%+") then a.add = much elseif much ~= "" then a.target = much end
    a[2] = (a.by or a.add or a.target or a.text) and "plan" or "show"
  end
  if sc.ACTIONS[first] then
    a.noun, a.action = first, a[2]
    a[1], a[2] = nil, nil
    -- only a caller that vouches for a person is the author: writes are canon,
    -- proposals can be decided. Anything else goes through review.
    a._author = (opts and opts.author == true) or nil
    if not a._author then a.origin = a.origin or "agent-cli" end
    return fit(sc.call(a), width)
  end
  return "story: unknown '" .. first .. "'\n" .. M.HELP
end

return M
