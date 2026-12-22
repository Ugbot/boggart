-- story/bench.lua -- the `story bench` harness (docs/story-model.md, "Measuring
-- it", milestone M7): numbers that keep the design honest, the same every run.
--
--   story bench run [suite=detect|slop|degrade|all] [paths=a.md,b.md] [compare="beat=a.md,b.md;para=c.md"]
--
-- detect   FlawedFictions-style injected contradictions. A fixed fixture world
--          (three people, two places, two items, secrets, a reveal, a paid
--          promise) is built in a scratch book that no real book can be named,
--          checked to give NO findings, then rebuilt once per injected flaw
--          (and once with every flaw at once). Recall is the share of flaws
--          whose detector fired; a finding of any other kind is a false alarm.
-- slop     EQ-Bench-style tells per thousand words: the slop pack and the
--          book's own bans (story.slop) over each chapter or file.
-- degrade  chapter over chapter: the slop rate and the repeated-phrase rate
--          by position, the least-squares slope of each, the second half
--          against the first, and chapters that shrank -- the failure where
--          revisions quietly shortened a book.
--
-- compare= scores named groups of files side by side (beat-level against
-- paragraph-level drafts, one model against another): the writing-unit
-- question is settled by these numbers, not by taste.
--
-- Everything here is deterministic: no model call, no clock, no randomness.
-- ConStory-Bench (consistency errors per thousand words in generated stories)
-- needs a model to write from its prompts and is not run here yet.
local sb = require("story.book")
local sm = require("story.model")
local M = {}

local function E(m) return "Error: " .. m end

M.FIXTURE_VERSION = 1
-- the scratch book's name: spaces and parentheses keep it apart from any
-- project name, so the bench never touches a real book's rows
M.SCRATCH = "(story bench fixture)"

-- ---- the fixture world ----------------------------------------------------------------------
local function must(id, e)
  if not id then error("bench fixture: " .. tostring(e), 2) end
  return id
end

-- A clean world the detectors must pass without a finding.
function M.build_fixture(book)
  sm.drop_book(book)
  for _, e in ipairs{
    { kind = "character", name = "Vera" }, { kind = "character", name = "Moth" }, { kind = "character", name = "Ilse" },
    { kind = "place", name = "Dock" }, { kind = "place", name = "Tower" },
    { kind = "item", name = "Brass Key" }, { kind = "item", name = "Lamp" },
  } do must(sm.add_entity(book, e, "bench")) end
  local function ev(t, summary, deltas) return must(sm.add_event(book, { t = t, summary = summary, deltas = deltas }, "bench")) end
  ev(1, "The three arrive", "create vera; create moth; create ilse")
  ev(2, "Vera takes the key at the dock", "vera moves to dock; vera acquires brass-key")
  ev(3, "Moth climbs the tower", "moth moves to tower")
  ev(4, "Vera hands Moth the key", "vera loses brass-key; moth acquires brass-key")
  ev(5, "Ilse lights the lamp", "create lamp; ilse acquires lamp; relate vera moth trust +1")
  ev(6, "Ilse is lost to the flood", "ilse loses lamp; end ilse")
  must(sm.add_fact(book, { body = "The brass key opens the tower door.", subject = "brass-key", visibility = "secret",
    valid_from = 1 }, "bench"))                                                                     -- F1
  must(sm.add_fact(book, { body = "The tower is flooding.", subject = "tower", visibility = "secret",
    valid_from = 5, withhold_until = 5 }, "bench"))                                                 -- F2
  must(sm.add_knows(book, { holder = "moth", fact = "F1", t = 4, how = "told", from = "vera" }, "bench"))
  must(sm.add_knows(book, { holder = "ilse", fact = "F2", t = 5 }, "bench"))
  must(sm.add_knows(book, { holder = sm.READER, fact = "F2", pos = 6 }, "bench"))
  local p = must(sm.add_promise(book, { kind = "question", body = "What does the key open?", due_pos = 5 }, "bench"))
  must(sm.pay_promise(book, p, "the tower door", "bench"))
end

-- One flaw per detector, each the kind of slip a draft really makes.
M.INJECTIONS = {
  { kind = "two-holders", what = "Ilse takes the key while Moth still holds it",
    apply = function(b) must(sm.add_event(b, { t = 4.5, summary = "Ilse grabs the key", deltas = "ilse acquires brass-key" }, "bench")) end },
  { kind = "lose-unheld", what = "Moth drops a lamp he never had",
    apply = function(b) must(sm.add_event(b, { t = 5.5, summary = "Moth drops the lamp", deltas = "moth loses lamp" }, "bench")) end },
  { kind = "after-end", what = "Ilse walks to the dock after the flood took her",
    apply = function(b) must(sm.add_event(b, { t = 7, summary = "Ilse at the dock", deltas = "ilse moves to dock" }, "bench")) end },
  { kind = "two-places", what = "Moth is on the dock at the moment he climbs the tower",
    apply = function(b) must(sm.add_event(b, { t = 3, summary = "Moth waits on the dock", deltas = "moth moves to dock" }, "bench")) end },
  { kind = "before-introduced", what = "The lamp is lit before it enters the story",
    apply = function(b) must(sm.add_event(b, { t = 2.5, summary = "A lamp burns at the dock", deltas = "lamp lit=yes" }, "bench")) end },
  { kind = "knows-early", what = "Vera knows the tower floods before it does",
    apply = function(b) must(sm.add_knows(b, { holder = "vera", fact = "F2", t = 3, how = "inferred" }, "bench")) end },
  { kind = "reader-early", what = "The reader is told of the flood before the reveal",
    apply = function(b) must(sm.add_knows(b, { holder = sm.READER, fact = "F2", pos = 2 }, "bench")) end },
  { kind = "stale-knowledge", what = "The key's secret is retconned; Moth still knows the old one",
    apply = function(b) must(sm.retcon(b, "F1", { body = "The brass key opens the dock gate." }, "bench")) end },
  { kind = "unpaid-promise", what = "A question set up and never answered",
    apply = function(b) must(sm.add_promise(b, { kind = "question", body = "Who sent the letter?", due_pos = 3 }, "bench")) end },
  { kind = "hygiene", what = "A TBD left in canon",
    apply = function(b) must(sm.add_fact(b, { body = "Moth's surname is TBD.", subject = "moth" }, "bench")) end },
}

local function kinds_of(fs)
  local by = {}
  for _, f in ipairs(fs) do by[f.kind] = (by[f.kind] or 0) + 1 end
  return by
end

-- The detectors that run on the model alone: orphan-link, extraction and the
-- prose detectors read a book's chapter files, which the fixture has none of.
local NEEDS_FILES = { ["orphan-link"] = true, extraction = true, cliche = true, ["repeated-phrase"] = true,
                      exposition = true }
local function detect(book)
  local det = require("story.detect")
  local ks = {}
  for _, k in ipairs(det.ORDER) do if not NEEDS_FILES[k] then ks[#ks + 1] = k end end
  return assert(det.run({ name = book }, table.concat(ks, ",")))
end

-- -> { cases = { {kind, what, found, false_alarms = {kind = n}} }, baseline = n findings,
--      combined = { found, missed = {...} }, recall, false_alarms }
function M.run_detect()
  sm.ensure_schema()
  local book = M.SCRATCH
  local ok, res = pcall(function()
    M.build_fixture(book)
    local base = detect(book)
    local out = { baseline = #base, baseline_kinds = kinds_of(base), cases = {}, false_alarms = 0 }
    local hit = 0
    for _, inj in ipairs(M.INJECTIONS) do
      M.build_fixture(book)
      inj.apply(book)
      local by = kinds_of(detect(book))
      local extra, n = {}, 0
      for k, c in pairs(by) do if k ~= inj.kind then extra[k] = c; n = n + c end end
      local found = (by[inj.kind] or 0) > 0
      if found then hit = hit + 1 end
      out.false_alarms = out.false_alarms + n
      out.cases[#out.cases + 1] = { kind = inj.kind, what = inj.what, found = found, false_alarms = extra, extra = n }
    end
    -- every flaw at once: one slip must not hide another
    M.build_fixture(book)
    for _, inj in ipairs(M.INJECTIONS) do inj.apply(book) end
    local by = kinds_of(detect(book))
    local missed, chit = {}, 0
    for _, inj in ipairs(M.INJECTIONS) do
      if (by[inj.kind] or 0) > 0 then chit = chit + 1 else missed[#missed + 1] = inj.kind end
    end
    out.combined = { found = chit, total = #M.INJECTIONS, missed = missed }
    out.found, out.total = hit, #M.INJECTIONS
    out.recall = hit / #M.INJECTIONS
    return out
  end)
  sm.drop_book(book)
  if not ok then return nil, tostring(res) end
  return res
end

-- ---- prose scores ---------------------------------------------------------------------------------
local function words_of(text)
  local n = 0
  for _ in text:gmatch("%S+") do n = n + 1 end
  return n
end

-- Repeated phrasing inside one text: the share of its content 4-grams that
-- occur more than once. A model looping on itself shows up here first.
local function repeat_rate(text)
  local slop = require("story.slop")
  local counts = slop.profile({ text }, 4, 4)
  local total, rep = 0, 0
  for g, c in pairs(counts) do
    local content = false
    for w in g:gmatch("[%a']+") do if not slop.STOP[w] then content = true; break end end
    if content then
      total = total + c
      if c > 1 then rep = rep + c end
    end
  end
  return total > 0 and rep / total or 0
end

-- -> { words, tells, per_1k, repeat_rate, by_rule = {id = n} }
function M.score_text(text, book)
  text = tostring(text or ""):gsub("<!%-%-.-%-%->", "")   -- prose anchors and style switches are not prose
  local lint, slop = require("story.lint"), require("story.slop")
  local r = lint.check(text, slop.rules(book))
  local by, tells = {}, 0
  for _, f in ipairs(r.findings) do
    if f.id:sub(1, 5) == "Slop." then by[f.id] = (by[f.id] or 0) + 1; tells = tells + 1 end
  end
  local w = words_of(text)
  return { words = w, tells = tells, per_1k = w > 0 and tells * 1000 / w or 0, repeat_rate = repeat_rate(text),
           by_rule = by }
end

local function slope(ys)
  local n = #ys
  if n < 2 then return 0 end
  local sx, sy, sxx, sxy = 0, 0, 0, 0
  for i, y in ipairs(ys) do sx = sx + i; sy = sy + y; sxx = sxx + i * i; sxy = sxy + i * y end
  local d = n * sxx - sx * sx
  return d ~= 0 and (n * sxy - sx * sy) / d or 0
end

local function mean(xs, from, to)
  local s, n = 0, 0
  for i = from, to do s = s + xs[i]; n = n + 1 end
  return n > 0 and s / n or 0
end

-- A chapter is "shrunk" when it is under half the median length before it.
M.SHRINK = 0.5
-- Degrading: the second half's slop rate this much over the first's, and
-- at least this many tells per 1k words more (a jump from 0.1 to 0.2 is noise).
M.DEGRADE_RATIO, M.DEGRADE_MIN = 1.25, 0.5

-- texts = { {label, text} } in reading order -> { rows, totals, slope, halves, degrading, shrunk }
function M.score_series(texts, book)
  local rows, rates, reps = {}, {}, {}
  local words, tells = 0, 0
  for i, t in ipairs(texts) do
    local s = M.score_text(t.text, book)
    s.label = t.label
    rows[i] = s
    rates[i], reps[i] = s.per_1k, s.repeat_rate
    words, tells = words + s.words, tells + s.tells
  end
  local shrunk = {}
  for i = 2, #rows do
    local prior = {}
    for j = 1, i - 1 do prior[#prior + 1] = rows[j].words end
    table.sort(prior)
    local med = prior[math.floor((#prior + 1) / 2)]
    if med > 0 and rows[i].words < med * M.SHRINK then
      shrunk[#shrunk + 1] = rows[i].label
      rows[i].shrunk = true
    end
  end
  local half = math.floor(#rows / 2)
  local first = half > 0 and mean(rates, 1, half) or 0
  local second = half > 0 and mean(rates, #rows - half + 1, #rows) or 0
  return { rows = rows, words = words, tells = tells, per_1k = words > 0 and tells * 1000 / words or 0,
           repeat_mean = #reps > 0 and mean(reps, 1, #reps) or 0,
           slope = slope(rates), repeat_slope = slope(reps), first_half = first, second_half = second,
           degrading = half > 0 and second > first * M.DEGRADE_RATIO and second - first >= M.DEGRADE_MIN or false,
           shrunk = shrunk }
end

-- ---- inputs ---------------------------------------------------------------------------------------
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a"); f:close()
  return s
end

local function files_of(b, list)
  local out = {}
  for raw in tostring(list):gmatch("[^,]+") do
    local p = raw:gsub("^%s+", ""):gsub("%s+$", "")
    local full = p:sub(1, 1) == "/" and p or ((b and b.root or sys.cwd()) .. "/" .. p)
    local text = read(full)
    if not text then return nil, "cannot read " .. p end
    out[#out + 1] = { label = p, text = text }
  end
  return out
end

-- The book's chapters in order, each read from its preferred variant.
local function chapters_of(b)
  local si = require("story.index")
  si.fresh(b)
  local out = {}
  for _, c in ipairs(si.chapters(b)) do
    local text = read(b.root .. "/" .. c.path)
    if text then out[#out + 1] = { label = "ch" .. tostring(c.label ~= "" and c.label or c.n), text = text } end
  end
  return out
end

-- compare="beat=a.md,b.md;para=c.md,d.md" -> { {name, texts} }
local function groups_of(b, spec)
  local out = {}
  for part in tostring(spec):gmatch("[^;]+") do
    local name, list = part:match("^%s*([^=]+)=(.+)$")
    if not name then return nil, "compare= is name=file,file;name=file,..." end
    local texts, e = files_of(b, list)
    if not texts then return nil, e end
    out[#out + 1] = { name = name:gsub("%s+$", ""), texts = texts }
  end
  return out
end

-- ---- reports ------------------------------------------------------------------------------------
local function f2(x) return string.format("%.2f", x) end

function M.report_detect(r)
  local out = { string.format("detect  (injected contradictions, fixture v%d)", M.FIXTURE_VERSION),
    string.format("  recall %d/%d (%.0f%%)  false alarms %d  clean fixture findings %d",
      r.found, r.total, r.recall * 100, r.false_alarms, r.baseline) }
  for _, c in ipairs(r.cases) do
    local extra = {}
    for k, n in pairs(c.false_alarms) do extra[#extra + 1] = k .. " x" .. n end
    table.sort(extra)
    out[#out + 1] = string.format("  %s %-18s %s%s", c.found and "✓" or "✗", c.kind, c.what,
      #extra > 0 and ("  (also: " .. table.concat(extra, ", ") .. ")") or "")
  end
  out[#out + 1] = string.format("  all at once: %d/%d found%s", r.combined.found, r.combined.total,
    #r.combined.missed > 0 and ("; missed " .. table.concat(r.combined.missed, ", ")) or "")
  return table.concat(out, "\n")
end

local function report_series(title, s, with_rows)
  local out = { string.format("%s  %d words, %d tells, %s per 1k words", title, s.words, s.tells, f2(s.per_1k)) }
  if with_rows then
    for _, r in ipairs(s.rows) do
      out[#out + 1] = string.format("  %-14s %7d words  %3d tells  %6s/1k  repeats %5.1f%%%s", r.label, r.words, r.tells,
        f2(r.per_1k), r.repeat_rate * 100, r.shrunk and "  ! shrunk" or "")
    end
  end
  return out
end

function M.report_degrade(s)
  local out = { "degrade  (chapter over chapter)",
    string.format("  slop slope %s per 1k per chapter, repeat slope %s%% per chapter", f2(s.slope), f2(s.repeat_slope * 100)),
    string.format("  first half %s/1k, second half %s/1k: %s", f2(s.first_half), f2(s.second_half),
      s.degrading and "DEGRADING" or "steady") }
  if #s.shrunk > 0 then out[#out + 1] = "  ! shrunk against the chapters before: " .. table.concat(s.shrunk, ", ") end
  return table.concat(out, "\n")
end

local function bench_run(a)
  local suite = a.suite or "all"
  if not ({ all = true, detect = true, slop = true, degrade = true })[suite] then
    return E("suite must be detect|slop|degrade|all")
  end
  local out = {}
  if suite == "all" or suite == "detect" then
    local r, e = M.run_detect()
    if not r then return E("detect: " .. e) end
    out[#out + 1] = M.report_detect(r)
  end
  if suite == "detect" then return table.concat(out, "\n\n") end
  local b = sb.resolve(a.book)
  if a.compare and a.compare ~= "" then
    local gs, e = groups_of(b, a.compare)
    if not gs then return E(e) end
    local lines = { "compare" }
    local scored = {}
    for _, g in ipairs(gs) do scored[#scored + 1] = { name = g.name, s = M.score_series(g.texts, b) } end
    for _, g in ipairs(scored) do
      lines[#lines + 1] = string.format("  %-12s %7d words  %s tells/1k  repeats %5.1f%%  slope %s%s", g.name, g.s.words,
        f2(g.s.per_1k), g.s.repeat_mean * 100, f2(g.s.slope), g.s.degrading and "  DEGRADING" or "")
    end
    table.sort(scored, function(x, y) return x.s.per_1k < y.s.per_1k or (x.s.per_1k == y.s.per_1k and x.name < y.name) end)
    lines[#lines + 1] = "  fewest tells: " .. scored[1].name
    out[#out + 1] = table.concat(lines, "\n")
    return table.concat(out, "\n\n")
  end
  local texts, e
  if a.paths and a.paths ~= "" then texts, e = files_of(b, a.paths)
  elseif b then texts = chapters_of(b)
  else e = "no book here, and no paths= to score" end
  if not texts then
    if suite == "all" and not b and not a.paths then return table.concat(out, "\n\n") end
    return E(e)
  end
  if #texts == 0 then out[#out + 1] = "(no chapters to score)"; return table.concat(out, "\n\n") end
  local s = M.score_series(texts, b)
  if suite == "all" or suite == "slop" then out[#out + 1] = table.concat(report_series("slop", s, true), "\n") end
  if suite == "all" or suite == "degrade" then out[#out + 1] = M.report_degrade(s) end
  return table.concat(out, "\n\n")
end

M.ACTIONS = { bench = { run = bench_run } }
M.DEFAULT = { bench = "run" }
M.DESCRIPTION = "bench run [suite=detect|slop|degrade|all] [paths=a.md,b.md] [compare=\"beat=a.md;para=b.md\"] "
  .. "(the story bench: detector recall on injected contradictions in a fixed fixture, slop tells per 1k words, "
  .. "chapter-over-chapter degradation and shrinkage; deterministic, no model call)."
M.PROPS = {
  suite = { type = "string", description = "bench run: detect|slop|degrade|all" },
  compare = { type = "string", description = "bench run: named groups of files, name=a.md,b.md;name2=c.md" },
}

return M
