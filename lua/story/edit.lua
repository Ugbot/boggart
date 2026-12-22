-- story/edit.lua -- edit and lengthen as span operations (docs/story-model.md,
-- "5. Edit and lengthen", milestone M5).
--
--   story anchor list n= | path=                  the chapter's paragraphs and their anchors
--   story anchor link id=A3 event=E2              this paragraph is where E2 happens on the page
--   story anchor unlink id=A3 event=E2            (the author only)
--   story edit run op=expand|tighten|voice|style|fix|lengthen  n= | path=  span=A3[-A5]
--                  [brief= (lengthen: one line per new paragraph)] [finding= (fix)]
--                  [pov=] [as_of=] [model=]
--   story edit list | show id=ED2 | apply id=ED2 (the author only) | log [n= | path=]
--
-- ANCHORS. A paragraph (a run of non-blank lines that is not a heading) gets
-- an id, A1, A2, ..., kept in <book>/.boggart/story/anchors.json with a hash of
-- its text. The ids are what the model links to (an event "happens" at A7),
-- so they must survive edits: an edit applied here keeps the ids of the
-- paragraphs it replaces, in order, and gives new ones only to what it adds;
-- a hand edit is re-aligned by longest common subsequence on the hashes, and
-- a changed paragraph sitting in the same gap keeps its id. Nothing outside
-- an edited span ever changes id.
--
-- AN EDIT is a named operation over a span of anchored paragraphs, never
-- "improve this chapter". It carries constraints from the model:
--   * keep the events this span covers (canon events linked to its anchors);
--   * keep knowledge as of this point: the POV may not learn, or hint at, a
--     secret it does not hold yet (no hindsight);
--   * the book's error rules (forbidden words) hold.
-- After the rewrite the new text is checked again, deterministically (the
-- event's people and things are still named; no new run of words from an
-- unknown secret; no forbidden word) and by asking the model, in a fresh call,
-- whether each event still happens -- with a quote that must be in the text.
-- A revision that drops a confirmed event is rejected automatically. Failures
-- go back to the model as critique, at most three tries in all; then the
-- edit is recorded as rejected and the original kept.
--
-- LENGTHEN is planned, not "make it longer": the span stays verbatim and new
-- paragraphs, one per brief line, are written after it under the same
-- constraints. With n= and beat= the brief lines are added to that beat in
-- the chapter plan, done, so the plan stays the chapter's summary.
--
-- Nothing reaches the manuscript at `run`: it returns a reviewable diff, kept
-- pending in <book>/.boggart/story/edits.json. `apply` (the author only)
-- refuses if the span changed since the run, writes it, moves the anchors and
-- appends a record to <book>/.boggart/story/edits.jsonl.
local sb = require("story.book")
local si = require("story.index")
local ss = require("story.style")
local sm = require("story.model")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end
local function hash(s) return require("workflow").hash(s):sub(1, 16) end

-- ---- paragraphs ------------------------------------------------------------------------------------------
local function file_lines(text)
  local out = {}
  for l in (text .. "\n"):gmatch("(.-)\n") do out[#out + 1] = l end
  if out[#out] == "" and text:sub(-1) == "\n" then out[#out] = nil end
  return out
end

-- -> { {first=, last=, text=} } in file order
function M.paragraphs(text)
  local lines = file_lines(text)
  local out, cur = {}, nil
  local function close()
    if cur then cur.text = table.concat(cur.lines, "\n"); cur.lines = nil; out[#out + 1] = cur; cur = nil end
  end
  for i, l in ipairs(lines) do
    if not l:match("%S") then close()
    elseif l:match("^#") then close()   -- a heading is structure, not a paragraph to anchor
    else
      if not cur then cur = { first = i, lines = {} } end
      cur.last = i
      cur.lines[#cur.lines + 1] = l
    end
  end
  close()
  return out, lines
end

-- ---- the anchor store -------------------------------------------------------------------------------------
local function anchors_path(b) return b.root .. "/.boggart/story/anchors.json" end

local function load_store(b)
  local ok, v = pcall(json.decode, sb.read(anchors_path(b)) or "")
  if ok and type(v) == "table" then
    v.files = v.files or {}; v.links = v.links or {}; v.next = v.next or 1
    return v
  end
  return { next = 1, files = {}, links = {} }
end

local function save_store(b, st)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local tmp = anchors_path(b) .. ".tmp"
  local f = assert(io.open(tmp, "wb"))
  f:write(json.encode(st), "\n")
  f:close()
  os.rename(tmp, anchors_path(b))
end

local function fresh_id(st)
  local id = "A" .. st.next
  st.next = st.next + 1
  return id
end

-- Old anchors {id,h} vs the current hashes -> ids for the current paragraphs.
-- Matches by LCS keep their ids; in each gap between matches, old and new
-- pair up in order (a paragraph changed in place keeps its id); the rest of
-- the new get fresh ids, the rest of the old are gone.
local function realign(st, old, hs)
  local n, m = #old, #hs
  local L = {}
  for i = 0, n do L[i] = {}; for j = 0, m do L[i][j] = 0 end end
  for i = n - 1, 0, -1 do
    for j = m - 1, 0, -1 do
      if old[i + 1].h == hs[j + 1] then L[i][j] = L[i + 1][j + 1] + 1
      else L[i][j] = math.max(L[i + 1][j], L[i][j + 1]) end
    end
  end
  local ids, gone = {}, {}
  local i, j = 0, 0
  local go, gn = {}, {}
  local function flush()
    for k = 1, #gn do ids[gn[k]] = go[k] and old[go[k]].id or fresh_id(st) end
    for k = #gn + 1, #go do gone[#gone + 1] = old[go[k]].id end
    go, gn = {}, {}
  end
  while i < n and j < m do
    if old[i + 1].h == hs[j + 1] then
      flush()
      ids[j + 1] = old[i + 1].id
      i, j = i + 1, j + 1
    elseif L[i + 1][j] >= L[i][j + 1] then go[#go + 1] = i + 1; i = i + 1
    else gn[#gn + 1] = j + 1; j = j + 1 end
  end
  while i < n do go[#go + 1] = i + 1; i = i + 1 end
  while j < m do gn[#gn + 1] = j + 1; j = j + 1 end
  flush()
  return ids, gone
end

local function rel(b, path)
  if path:sub(1, #b.root + 1) == b.root .. "/" then return path:sub(#b.root + 2) end
  return path
end

local function full(b, path) return path:sub(1, 1) == "/" and path or (b.root .. "/" .. path) end

-- The chapter's paragraphs with their anchors, the store brought up to date.
-- -> paras (each with .id), lines, text, store | nil, err
function M.anchored(b, path, st)
  path = rel(b, path)
  local text = sb.read(full(b, path))
  if not text then return nil, "cannot read " .. path end
  st = st or load_store(b)
  local paras, lines = M.paragraphs(text)
  local hs = {}
  for k, p in ipairs(paras) do hs[k] = hash(p.text) end
  local ids, gone = realign(st, st.files[path] or {}, hs)
  local rec, changed = {}, #gone > 0 or #(st.files[path] or {}) ~= #paras
  for k, p in ipairs(paras) do
    p.id = ids[k]
    rec[k] = { id = p.id, h = hs[k] }
    local o = (st.files[path] or {})[k]
    if not o or o.id ~= p.id or o.h ~= hs[k] then changed = true end
  end
  st.files[path] = rec
  if changed then save_store(b, st) end
  return paras, lines, text, st, gone
end

-- Where an anchor lives now: path, or nil (gone from every chapter).
function M.where(b, id, st)
  st = st or load_store(b)
  for path, rec in pairs(st.files) do
    for _, r in ipairs(rec) do if r.id == id then return path end end
  end
end

M.load_store = load_store

local function resolve_path(b, a)
  if a.path then return rel(b, a.path) end
  if a.n then
    si.fresh(b)
    for _, c in ipairs(si.chapters(b)) do if c.n == tonumber(a.n) then return c.path end end
    return nil, "no chapter " .. tostring(a.n)
  end
  return nil, "needs n= or path="
end

local function open_model(b)
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
end

-- ---- the constraints -------------------------------------------------------------------------------------
local function words(s) return sb.word_count(s or "") end

local function names_of(book, id)
  local e = sm.entity(book, id)
  local out = { e and e.name or id }
  for _, r in ipairs(sm.q("SELECT alias FROM st_alias WHERE book = ? AND entity = ?", { book, id })) do
    out[#out + 1] = r.alias
  end
  return out
end

local function named(text, names)
  local low = " " .. text:lower():gsub("[\u{2018}\u{2019}]", "'") .. " "
  for _, n in ipairs(names) do
    local pat = n:lower():gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
    if low:find("%f[%w]" .. pat .. "%f[%W]") then return true end
  end
  return false
end

-- The canon events linked to the span's anchors, each with the entities its
-- deltas name.
local function covered(b, st, span_ids)
  local seen, out = {}, {}
  for _, aid in ipairs(span_ids) do
    for _, ev in ipairs(st.links[aid] or {}) do
      if not seen[ev] then
        seen[ev] = true
        local r = sm.q("SELECT * FROM st_event WHERE book = ? AND id = ? AND status = 'canon'", { b.name, ev })[1]
        if r then
          local ents, s = {}, {}
          for _, d in ipairs(sm.q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { b.name, ev })) do
            for _, x in ipairs({ d.entity, d.target }) do
              if x and not s[x] and sm.entity(b.name, x) then s[x] = true; ents[#ents + 1] = x end
            end
          end
          r.entities = ents
          out[#out + 1] = r
        end
      end
    end
  end
  return out
end

-- Hindsight: a run of three content words from a secret the POV does not yet
-- hold, newly in the text. Crude on purpose -- it is fast, explainable and
-- catches the paraphrase-free leak; the model check is the subtle one.
local STOP = { the = true, a = true, an = true, ["and"] = true, ["or"] = true, of = true, to = true, ["in"] = true,
  on = true, at = true, is = true, was = true, were = true, be = true, his = true, her = true, its = true,
  their = true, that = true, this = true, with = true, ["for"] = true, by = true, as = true, it = true, he = true,
  she = true, they = true, from = true, are = true, has = true, had = true, have = true }
local function stem(w)
  if #w > 4 then
    for _, suf in ipairs({ "ing", "ed", "es", "s" }) do
      if w:sub(-#suf) == suf then return w:sub(1, -#suf - 1) end
    end
  end
  return w
end
local function content(text)
  local out = {}
  for raw in text:lower():gsub("[\u{2018}\u{2019}]", "'"):gmatch("[%a']+") do
    local w = raw:gsub("'s$", ""):gsub("'", "")
    if w ~= "" and not STOP[w] then out[#out + 1] = stem(w) end
  end
  return out
end
local function trigrams(text)
  local c, out = content(text), {}
  for i = 1, #c - 2 do out[c[i] .. " " .. c[i + 1] .. " " .. c[i + 2]] = true end
  return out
end

local function secrets(b, a, plan, events)
  local pov = a.pov or (plan and plan.meta.pov)
  if not pov or pov == "" then return {}, nil end
  local ent = sm.resolve1(b.name, pov)
  if not ent then return {}, nil end
  local t = tonumber(a.as_of)
  if not t then for _, ev in ipairs(events) do t = math.max(t or ev.t, ev.t) end end
  if not t then return {}, ent end
  return sm.unknown(b.name, ent.id, t), ent, t
end

-- -> list of problems (strings); empty = the new text keeps the constraints
function M.check(b, c, before, after, call)
  local probs = {}
  if not after:match("%S") then return { "the rewrite is empty" } end
  local bw, aw = words(before), words(after)
  if c.op == "expand" and aw <= bw then
    probs[#probs + 1] = string.format("expand must lengthen the span (%d -> %d words)", bw, aw)
  elseif c.op == "tighten" and aw > bw then
    probs[#probs + 1] = string.format("tighten must not lengthen the span (%d -> %d words)", bw, aw)
  end
  -- the events: everyone an event names that the span named is still named
  local whole = c.op == "lengthen" and (before .. "\n\n" .. after) or after
  for _, ev in ipairs(c.events) do
    for _, id in ipairs(ev.entities) do
      local ns = names_of(b.name, id)
      if named(before, ns) and not named(whole, ns) then
        probs[#probs + 1] = string.format("drops event %s (%s): %s is no longer on the page", ev.id, ev.summary, ns[1])
      end
    end
  end
  -- no hindsight
  local had = trigrams(before)
  for _, f in ipairs(c.secrets) do
    for g in pairs(trigrams(f.body)) do
      if not had[g] and trigrams(after)[g] then
        probs[#probs + 1] = string.format("hindsight: %s does not know %s yet (%s)", c.pov_name or "the POV", f.id, f.body)
        break
      end
    end
  end
  -- the book's error rules
  local errs = sm.split_violations(sm.check_text(b.name, after))
  if #errs > 0 then probs[#probs + 1] = "breaks " .. sm.format_violations(errs) end
  -- the model's re-reading: does each event still happen? It must quote.
  if #probs == 0 and call then
    for _, ev in ipairs(c.events) do
      local prompt = "## Event check\nDoes the passage below show this event happening?\nEvent: " .. ev.summary
        .. "\n\n## Passage\n" .. whole
        .. "\n\nAnswer YES: \"<a short exact quote from the passage that shows it>\" or NO: <why>."
      local okc, out = pcall(call, prompt)
      out = okc and tostring(out or "") or ""
      local yes = out:match("^%s*[Yy][Ee][Ss]")
      local quote = out:match('"(.-)"')
      local norm = function(s) return (s:gsub("%s+", " "):lower()) end
      if not yes then
        probs[#probs + 1] = string.format("drops event %s (%s): the re-reading says %s", ev.id, ev.summary,
          okc and out:gsub("%s+", " "):sub(1, 120) or "nothing")
      elseif not quote or quote == "" or not norm(whole):find(norm(quote), 1, true) then
        probs[#probs + 1] = string.format("event %s (%s): the re-reading's evidence is not in the text", ev.id, ev.summary)
      end
    end
  end
  return probs
end

-- ---- the operations ----------------------------------------------------------------------------------------
M.OPS = {
  expand = "Develop this span: dramatise what is summarised, add texture, sensory detail and interiority. "
    .. "Keep every event, line of dialogue and fact; add no new event. The result must be longer.",
  tighten = "Tighten this span: cut filler and padding and any word that does no work. Keep every event, "
    .. "image and line of dialogue. Do not add anything.",
  voice = "Bring this span back into the author's voice (the voice card below). Keep the content; do not "
    .. "smooth it toward generic prose.",
  style = "Match this span to the author's style (the voice card below): sentence rhythm, diction, person and "
    .. "tense. Keep the content.",
  fix = "Fix the finding below in this span with the smallest change that does it. Keep everything else.",
  lengthen = "Write the new paragraphs that come straight after this span, one per brief line below, in order. "
    .. "The span itself is not rewritten. Continue it in the same voice; add no event the brief does not ask for.",
}

local function op_names()
  local ns = {}
  for k in pairs(M.OPS) do ns[#ns + 1] = k end
  table.sort(ns)
  return table.concat(ns, "|")
end

local function split_paras(s)
  local out = {}
  s = s:gsub("\r", "")
  for raw in (s .. "\n\n"):gmatch("(.-)\n%s*\n") do
    local chunk = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if chunk ~= "" and not chunk:match("^#") then out[#out + 1] = chunk end
  end
  return out
end

-- ---- the pending store -----------------------------------------------------------------------------------
local function pending_path(b) return b.root .. "/.boggart/story/edits.json" end
local function log_path(b) return b.root .. "/.boggart/story/edits.jsonl" end

local function load_pending(b)
  local ok, v = pcall(json.decode, sb.read(pending_path(b)) or "")
  if ok and type(v) == "table" then v.edits = v.edits or {}; v.next = v.next or 1; return v end
  return { next = 1, edits = {} }
end

local function save_pending(b, st)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local f = assert(io.open(pending_path(b), "wb"))
  f:write(json.encode(st), "\n")
  f:close()
end

-- span "A3" or "A3-A5" -> the paragraphs, in file order
local function span_of(paras, spec)
  local x, y = tostring(spec or ""):upper():match("^%s*(A%d+)%s*%-?%s*(A?%d*)%s*$")
  if not x then return nil, "span= is an anchor or an anchor range, e.g. A3 or A3-A5 (story anchor list)" end
  if y == "" then y = x elseif not y:match("^A") then y = "A" .. y end
  local lo, hi
  for k, p in ipairs(paras) do
    if p.id == x then lo = k end
    if p.id == y then hi = k end
  end
  if not lo then return nil, "no anchor " .. x .. " in this chapter" end
  if not hi then return nil, "no anchor " .. y .. " in this chapter" end
  if hi < lo then return nil, "span " .. x .. "-" .. y .. " runs backwards" end
  local out = {}
  for k = lo, hi do out[#out + 1] = paras[k] end
  return out
end

M.MAX_TRIES = 3

-- -> report text | nil, err
function M.run(b, a, call)
  local op = tostring(a.op or a.name or "")
  if not M.OPS[op] then return nil, "op must be " .. op_names() end
  local path, pe = resolve_path(b, a)
  if not path then return nil, pe end
  open_model(b)
  local paras, perr, _, st = M.anchored(b, path)
  if not paras then return nil, perr end
  local span, se = span_of(paras, a.span)
  if not span then return nil, se end
  local ids, texts = {}, {}
  for _, p in ipairs(span) do ids[#ids + 1] = p.id; texts[#texts + 1] = p.text end
  local before = table.concat(texts, "\n\n")
  local brief = {}
  if op == "lengthen" then
    for l in tostring(a.brief or a.lines or ""):gmatch("[^\n]+") do
      local x = l:gsub("^%s*[%-%*]%s*", ""):gsub("^%s+", ""):gsub("%s+$", "")
      if x ~= "" then brief[#brief + 1] = x end
    end
    if #brief == 0 then return nil, "lengthen needs brief= (one line per new paragraph)" end
  end
  if op == "fix" and not (a.finding and tostring(a.finding):match("%S")) then
    return nil, "fix needs finding= (what is wrong)"
  end
  local plan = a.n and require("story.draft").load_plan(b, tonumber(a.n)) or nil
  local events = covered(b, st, ids)
  local sec, pov, t = secrets(b, a, plan, events)
  local c = { op = op, events = events, secrets = sec, pov_name = pov and pov.name }

  -- the brief the model works from
  local S = ss.load(b)
  local St = ss.resolve(S, { set = a.set, pov = a.pov or (plan and plan.meta.pov) })
  local voice = St and ss.voice_block(St, a.pov or (plan and plan.meta.pov)) or ""
  local cons = {}
  for _, ev in ipairs(events) do cons[#cons + 1] = "- Keep on the page: " .. ev.id .. " " .. ev.summary end
  if pov then
    for _, f in ipairs(sec) do
      cons[#cons + 1] = "- " .. pov.name .. " does NOT yet know (" .. (t and ("t=" .. t) or "now") .. "): " .. f.body
        .. " -- do not state or hint at it"
    end
  end
  for _, r in ipairs(sm.rules(b.name)) do cons[#cons + 1] = "- " .. r.kind .. ": " .. r.body end
  local base = M.OPS[op] .. "\n\n" .. (voice ~= "" and ("## Voice\n" .. voice .. "\n\n") or "")
    .. (#cons > 0 and ("## Constraints\n" .. table.concat(cons, "\n") .. "\n\n") or "")
    .. (op == "fix" and ("## Finding\n" .. a.finding .. "\n\n") or "")
    .. (op == "lengthen" and ("## Brief (one paragraph each)\n- " .. table.concat(brief, "\n- ") .. "\n\n") or "")
    .. "## Span\n" .. before .. "\n\n"
    .. (op == "lengthen" and "Answer with the new paragraphs only, separated by blank lines."
        or "Answer with the rewritten span only, paragraphs separated by blank lines.")

  if not call then return nil, "edit run needs a model" end
  local after_paras, probs, tries, notes = nil, nil, 0, {}
  local critique = ""
  while tries < M.MAX_TRIES do
    tries = tries + 1
    local okc, out = pcall(call, base .. critique)
    local cand = split_paras(okc and require("story.draft").clean_prose(out or "") or "")
    if op == "lengthen" and #cand ~= #brief then
      probs = { string.format("lengthen asked for %d paragraph(s), got %d", #brief, #cand) }
    else
      probs = M.check(b, c, before, table.concat(cand, "\n\n"), call)
    end
    if #probs == 0 then after_paras = cand; break end
    notes[#notes + 1] = string.format("try %d rejected: %s", tries, table.concat(probs, "; "))
    critique = "\n\n## Your last attempt was rejected\n- " .. table.concat(probs, "\n- ") .. "\nTry again."
  end

  local pend = load_pending(b)
  local id = "ED" .. pend.next
  pend.next = pend.next + 1
  local rec = { id = id, op = op, path = path, span = ids, before = texts, after = after_paras or {},
                mode = op == "lengthen" and "insert" or "replace", events = {},
                status = after_paras and "pending" or "rejected", tries = tries,
                n = tonumber(a.n), beat = a.beat and tostring(a.beat) or nil, brief = op == "lengthen" and brief or nil }
  for _, ev in ipairs(events) do rec.events[#rec.events + 1] = ev.id end
  if not after_paras then rec.why = probs end
  pend.edits[#pend.edits + 1] = rec
  save_pending(b, pend)

  local label = string.format("%s %s %s", op, path, ids[1] .. (#ids > 1 and ("-" .. ids[#ids]) or ""))
  local out = { label .. (#events > 0 and ("  (keeps " .. table.concat(rec.events, ", ") .. ")") or "") }
  for _, n in ipairs(notes) do out[#out + 1] = n end
  if not after_paras then
    out[#out + 1] = string.format("%s REJECTED after %d tries; the original is kept.", id, tries)
    return table.concat(out, "\n")
  end
  local aw = words(table.concat(after_paras, "\n\n"))
  if op == "lengthen" then
    out[#out + 1] = string.format("@@ after %s: +%d paragraph(s), +%d words", ids[#ids], #after_paras, aw)
    for _, p in ipairs(after_paras) do out[#out + 1] = "+ " .. p end
  else
    out[#out + 1] = string.format("@@ %s: %d -> %d words", label, words(before), aw)
    for _, p in ipairs(texts) do out[#out + 1] = "- " .. p end
    for _, p in ipairs(after_paras) do out[#out + 1] = "+ " .. p end
  end
  out[#out + 1] = string.format("Pending as %s. The author applies it: /story edit apply id=%s", id, id)
  return table.concat(out, "\n")
end

-- ---- apply -----------------------------------------------------------------------------------------------------
local function write_file(path, text)
  local tmp = path .. ".tmp"
  local f = assert(io.open(tmp, "wb"))
  f:write(text)
  f:close()
  os.rename(tmp, path)
end

function M.apply(b, id)
  local pend = load_pending(b)
  local rec
  for _, e in ipairs(pend.edits) do if e.id == tostring(id or ""):upper() then rec = e end end
  if not rec then return nil, "no edit " .. tostring(id) end
  if rec.status ~= "pending" then return nil, rec.id .. " is " .. rec.status end
  local st = load_store(b)
  local paras, lines, text = M.anchored(b, rec.path, st)
  if not paras then return nil, lines end
  local at = {}
  for k, p in ipairs(paras) do at[p.id] = k end
  local first = at[rec.span[1]]
  if not first then return nil, rec.id .. ": anchor " .. rec.span[1] .. " is gone; run the edit again" end
  for k, aid in ipairs(rec.span) do
    local p = paras[first + k - 1]
    if not p or p.id ~= aid or p.text ~= rec.before[k] then
      rec.status = "stale"
      save_pending(b, pend)
      return nil, rec.id .. ": the span changed since the run (" .. aid .. "); run the edit again"
    end
  end
  local lastp = paras[first + #rec.span - 1]
  local fileRec = st.files[rec.path]
  local new_ids = {}
  local out = {}
  local body = table.concat(rec.after, "\n\n")
  if rec.mode == "insert" then
    for k = 1, lastp.last do out[#out + 1] = lines[k] end
    out[#out + 1] = ""
    out[#out + 1] = body
    if lines[lastp.last + 1] and lines[lastp.last + 1]:match("%S") then out[#out + 1] = "" end
    for k = lastp.last + 1, #lines do out[#out + 1] = lines[k] end
    for _ = 1, #rec.after do new_ids[#new_ids + 1] = fresh_id(st) end
    local recs = {}
    for k, r in ipairs(fileRec) do
      recs[#recs + 1] = r
      if k == first + #rec.span - 1 then
        for j, nid in ipairs(new_ids) do recs[#recs + 1] = { id = nid, h = hash(rec.after[j]) } end
      end
    end
    st.files[rec.path] = recs
  else
    for k = 1, paras[first].first - 1 do out[#out + 1] = lines[k] end
    out[#out + 1] = body
    for k = lastp.last + 1, #lines do out[#out + 1] = lines[k] end
    -- the replaced paragraphs' ids carry over in order; extra paragraphs get
    -- new ones; if the span shrank, the dropped anchors' event links move to
    -- the span's first anchor (the events were checked to still be there)
    for j = 1, #rec.after do new_ids[j] = rec.span[j] or fresh_id(st) end
    for j = #rec.after + 1, #rec.span do
      local gone = rec.span[j]
      local into = st.links[rec.span[1]] or {}
      for _, ev in ipairs(st.links[gone] or {}) do
        local dup = false
        for _, x in ipairs(into) do if x == ev then dup = true end end
        if not dup then into[#into + 1] = ev end
      end
      if #into > 0 then st.links[rec.span[1]] = into end
      st.links[gone] = nil
    end
    local recs = {}
    for k, r in ipairs(fileRec) do
      if k == first then
        for j, nid in ipairs(new_ids) do recs[#recs + 1] = { id = nid, h = hash(rec.after[j]) } end
      elseif k < first or k > first + #rec.span - 1 then
        recs[#recs + 1] = r
      end
    end
    st.files[rec.path] = recs
  end
  write_file(full(b, rec.path), table.concat(out, "\n") .. (text:sub(-1) == "\n" and "\n" or ""))
  save_store(b, st)
  -- a planned lengthen: the brief lines become done lines of the beat
  local planned = ""
  if rec.mode == "insert" and rec.n and rec.beat and rec.brief then
    local sd = require("story.draft")
    local p = sd.load_plan(b, rec.n)
    if p then
      for _, bt in ipairs(p.beats) do
        if bt.id == rec.beat then
          for _, l in ipairs(rec.brief) do bt.lines[#bt.lines + 1] = { text = l, done = true } end
          sd.save_plan(b, rec.n, p)
          planned = string.format("; plan beat %s gained %d line(s)", rec.beat, #rec.brief)
        end
      end
    end
  end
  rec.status = "applied"
  rec.ids = new_ids
  save_pending(b, pend)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local lf = assert(io.open(log_path(b), "ab"))
  lf:write(json.encode({ id = rec.id, op = rec.op, path = rec.path, span = rec.span, ids = new_ids,
    before = rec.before, after = rec.after, events = rec.events, at = os.date("!%Y-%m-%dT%H:%M:%SZ") }), "\n")
  lf:close()
  return string.format("%s (%s): applied to %s; anchors %s%s", rec.id, rec.op, rec.path, table.concat(new_ids, ","),
    planned)
end

-- ---- the nouns -----------------------------------------------------------------------------------------------
local function book_of(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  return b
end

local function caller(a)
  return function(user)
    local sd = require("story.draft")
    return sd.model_impl(sd.SYSTEM, user, { model = a.model, max_tokens = 3000 })
  end
end

local function short(s, n)
  s = s:gsub("%s+", " ")
  if #s > n then return s:sub(1, n - 3) .. "..." end
  return s
end

local function anchor_list(a)
  local b, e = book_of(a); if not b then return E(e) end
  local path, pe = resolve_path(b, a)
  if not path then return E(pe) end
  local paras, err = M.anchored(b, path)
  if not paras then return E(err) end
  local st = load_store(b)
  local out = { path .. ": " .. #paras .. " paragraph(s)" }
  for _, p in ipairs(paras) do
    local ln = st.links[p.id]
    out[#out + 1] = string.format("%-5s l.%-4d %s%s", p.id, p.first, short(p.text, 70),
      (ln and #ln > 0) and ("  [" .. table.concat(ln, ",") .. "]") or "")
  end
  return table.concat(out, "\n")
end

local function anchor_link(a, unlink)
  local b, e = book_of(a); if not b then return E(e) end
  if unlink and not a._author then return E("only the author unlinks an event (it loosens an edit's constraints)") end
  local aid = tostring(a.id or a.anchor or ""):upper()
  local ev = tostring(a.event or ""):upper()
  if aid == "" or ev == "" then return E("needs id= (anchor) and event=") end
  local st = load_store(b)
  if not M.where(b, aid, st) then return E("no anchor " .. aid .. " (story anchor list n=)") end
  open_model(b)
  if not unlink and not sm.q("SELECT id FROM st_event WHERE book = ? AND id = ?", { b.name, ev })[1] then
    return E("no event " .. ev)
  end
  local l = st.links[aid] or {}
  local k
  for i, x in ipairs(l) do if x == ev then k = i end end
  if unlink then
    if not k then return E(ev .. " is not linked to " .. aid) end
    table.remove(l, k)
  elseif not k then
    l[#l + 1] = ev
  end
  st.links[aid] = #l > 0 and l or nil
  save_store(b, st)
  return string.format("%s %s %s", ev, unlink and "unlinked from" or "happens at", aid)
end

local function edit_run(a)
  local b, e = book_of(a); if not b then return E(e) end
  local out, err = M.run(b, a, caller(a))
  if not out then return E(err) end
  return out
end

local function edit_apply(a)
  if not a._author then return E("only the author applies an edit (it changes the manuscript): /story edit apply id=") end
  local b, e = book_of(a); if not b then return E(e) end
  local out, err = M.apply(b, a.id)
  if not out then return E(err) end
  return out
end

local function edit_list(a)
  local b, e = book_of(a); if not b then return E(e) end
  local pend = load_pending(b)
  if #pend.edits == 0 then return "No edits." end
  local out = {}
  for _, r in ipairs(pend.edits) do
    if not a.status or a.status == r.status then
      out[#out + 1] = string.format("%-5s %-9s %-8s %s %s", r.id, r.status, r.op, r.path,
        r.span[1] .. (#r.span > 1 and ("-" .. r.span[#r.span]) or ""))
    end
  end
  return #out > 0 and table.concat(out, "\n") or "No edits."
end

local function edit_show(a)
  local b, e = book_of(a); if not b then return E(e) end
  for _, r in ipairs(load_pending(b).edits) do
    if r.id == tostring(a.id or ""):upper() then
      local out = { string.format("%s %s %s (%s)", r.id, r.op, r.path, r.status) }
      for _, w in ipairs(r.why or {}) do out[#out + 1] = "rejected: " .. w end
      for _, p in ipairs(r.before) do out[#out + 1] = "- " .. p end
      for _, p in ipairs(r.after) do out[#out + 1] = "+ " .. p end
      return table.concat(out, "\n")
    end
  end
  return E("no edit " .. tostring(a.id))
end

local function edit_log(a)
  local b, e = book_of(a); if not b then return E(e) end
  local path = a.path or (a.n and resolve_path(b, a)) or nil
  local out = {}
  for line in (sb.read(log_path(b)) or ""):gmatch("[^\n]+") do
    local ok, r = pcall(json.decode, line)
    if ok and type(r) == "table" and (not path or r.path == path) then
      out[#out + 1] = string.format("%s %-8s %s %s -> %s", r.id, r.op, r.path, table.concat(r.span, ","), table.concat(r.ids, ","))
    end
  end
  return #out > 0 and table.concat(out, "\n") or "No edit has changed " .. (path or "this book") .. " yet."
end

M.ACTIONS = {
  anchor = { list = anchor_list, link = function(a) return anchor_link(a, false) end,
             unlink = function(a) return anchor_link(a, true) end },
  edit = { run = edit_run, apply = edit_apply, list = edit_list, show = edit_show, log = edit_log },
}
M.DEFAULT = { anchor = "list", edit = "list" }
M.DESCRIPTION = "EDIT AND LENGTHEN as span operations: anchor list n= (paragraph anchors A1..; stable across edits) "
  .. "| anchor link id=A3 event=E2 (the event happens in that paragraph); "
  .. "edit run op=expand|tighten|voice|style|fix|lengthen n= span=A3[-A5] (fix: finding=; lengthen: brief= one line "
  .. "per new paragraph, beat= to record them in the plan) -> a diff that keeps the span's linked events and the POV's "
  .. "knowledge as of then (a revision that drops an event is rejected; 3 tries), pending until the author's "
  .. "edit apply id=; edit list|show|log."
M.PROPS = {
  brief = { type = "string", description = "edit run op=lengthen: one line per new paragraph" },
  finding = { type = "string", description = "edit run op=fix: the finding to fix" },
  event = { type = "string", description = "anchor link/unlink: the event id" },
  beat = { type = "string", description = "edit run op=lengthen: the plan beat the new lines belong to" },
}

return M
