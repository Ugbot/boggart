-- story/detect.lua -- the deterministic plot-hole detectors and their
-- remediation (docs/story-model.md, "6. Fix plot holes", milestone M5).
--
--   story detect run [kind=two-holders,...]   every finding, anchored to an event, fact, promise or anchor
--   story detect fix key=two-holders:E3       the finding's remedy, as a PROPOSAL the author accepts
--
-- These run on the model, not the prose: fast, explainable, no model call.
--   two-holders        an item acquired while someone else holds it
--   lose-unheld        someone loses what they never held (effect without cause)
--   after-end          an ended entity acts again (a dead man moving)
--   two-places         one character moved to two places at the same story time
--   before-introduced  an entity in an event before the event that creates it
--   knows-early        a character learns a fact before it is true
--   reader-early       the reader learns a withheld fact before its position
--   stale-knowledge    a holder still "knows" a retconned fact and not its replacement
--   unpaid-promise     an open promise past its due position
--   hygiene            TBD / TODO / ??? left in canon text
--   orphan-link        an event linked to a paragraph anchor that no chapter has any more
--   chekhov            an item brought into one event and never used again while the story goes on
--   stalled-thread     an open thread no beat advances for STALL_SCENES scenes in a row (the middle counts more)
--   arc-plateau        an open arc whose last beats change nothing (all plain "advances")
--   cliche             a stock phrase in a paragraph (the book can exempt the key)
--   repeated-phrase    the same four-word run in three or more paragraphs of the book
--   exposition         a backstory dump: a long paragraph run on the past perfect, or "as you know"
--   extraction         what reading the prose back found (story/extract.lua): plan-missing,
--                      contradicts-canon, retconned-on-page, reader-early, knows-early,
--                      ambiguous-name -- while the paragraph is as it was when read
--
-- A finding has a stable key (kind:ids), so an exemption with target=<key>
-- (or the event/promise id) silences it, and `detect fix key=` can find it
-- again. Remediation never writes canon: where the fix is mechanical (a
-- missing "loses", knowledge of the replacing fact, marking a promise open by
-- design) it is queued as a proposal with origin "detector"; where it is a
-- judgement (a leak in a scene) the finding says what to do and, for prose,
-- which `edit run op=fix` to try.
local sb = require("story.book")
local sm = require("story.model")
local M = {}

local function E(m) return "Error: " .. m end

local function all_deltas(book)
  return sm.q([[SELECT d.*, e.t AS t, e.pos AS pos, e.id AS ev, e.summary AS summary
                FROM st_delta d JOIN st_event e ON e.book = d.book AND e.id = d.event
                WHERE d.book = ? AND e.status = 'canon' ORDER BY e.t, e.id, d.n]], { book })
end

local function find(out, f) out[#out + 1] = f end

M.DETECTORS = {}

M.DETECTORS["two-holders"] = function(book, out)
  local holder = {}
  for _, d in ipairs(all_deltas(book)) do
    if d.op == "acquire" then
      local h = holder[d.target]
      if h and h.who ~= d.entity then
        find(out, { kind = "two-holders", key = "two-holders:" .. d.ev, target = d.ev, severity = "error",
          message = string.format("%s (t=%s) has %s acquire %s, still held by %s since %s", d.ev, d.t, d.entity,
            d.target, h.who, h.ev),
          remedy = string.format("add an event just before: %s loses %s", h.who, d.target),
          proposal = { kind = "event", action = "add", summary = "detector: " .. h.who .. " loses " .. d.target,
            payload = { t = d.t - 0.01, pos = (d.pos or d.t) - 0.01, summary = h.who .. " gives up " .. d.target,
                        deltas = { h.who .. " loses " .. d.target } } } })
      end
      holder[d.target] = { who = d.entity, ev = d.ev }
    elseif d.op == "lose" then
      local h = holder[d.target]
      if h and h.who == d.entity then holder[d.target] = nil end
    end
  end
end

M.DETECTORS["lose-unheld"] = function(book, out)
  local holder = {}
  for _, d in ipairs(all_deltas(book)) do
    if d.op == "acquire" then holder[d.target] = d.entity
    elseif d.op == "lose" then
      if holder[d.target] ~= d.entity then
        find(out, { kind = "lose-unheld", key = "lose-unheld:" .. d.ev, target = d.ev, severity = "warning",
          message = string.format("%s (t=%s): %s loses %s but does not hold it (%s)", d.ev, d.t, d.entity, d.target,
            holder[d.target] and ("held by " .. holder[d.target]) or "nobody holds it"),
          remedy = "add the event where " .. d.entity .. " gets " .. d.target .. ", or drop the loss" })
      else
        holder[d.target] = nil
      end
    end
  end
end

M.DETECTORS["after-end"] = function(book, out)
  local ended = {}
  for _, d in ipairs(all_deltas(book)) do
    if d.op == "create" then ended[d.entity] = nil
    else
      -- the actor, and the other party of a relation (a place or an item is not acting)
      local who = { d.entity }
      if d.op == "relate" then who[2] = d.target end
      for _, x in ipairs(who) do
        if x and ended[x] and ended[x].t < d.t then
          find(out, { kind = "after-end", key = "after-end:" .. d.ev .. ":" .. x, target = d.ev, severity = "error",
            message = string.format("%s (t=%s): %s is in this event but ended at t=%s (%s)", d.ev, d.t, x, ended[x].t,
              ended[x].ev),
            remedy = "move the end later, retcon it, or exempt it if this is a flashback" })
        end
      end
      if d.op == "end" then ended[d.entity] = { t = d.t, ev = d.ev } end
    end
  end
end

M.DETECTORS["two-places"] = function(book, out)
  local at = {}
  for _, d in ipairs(all_deltas(book)) do
    if d.op == "move" then
      local k = d.entity .. "@" .. tostring(d.t)
      local prev = at[k]
      if prev and prev.place ~= d.target and prev.ev ~= d.ev then
        find(out, { kind = "two-places", key = "two-places:" .. prev.ev .. ":" .. d.ev, target = d.ev, severity = "error",
          message = string.format("%s is at %s (%s) and %s (%s) at t=%s", d.entity, prev.place, prev.ev, d.target,
            d.ev, d.t),
          remedy = "give one of the events a different story time" })
      end
      at[k] = { place = d.target, ev = d.ev }
    end
  end
end

M.DETECTORS["before-introduced"] = function(book, out)
  local created = {}
  for _, d in ipairs(sm.q([[SELECT d.entity, MIN(e.t) AS t FROM st_delta d JOIN st_event e ON e.book = d.book AND e.id = d.event
      WHERE d.book = ? AND e.status = 'canon' AND d.op = 'create' GROUP BY d.entity]], { book })) do
    created[d.entity] = d.t
  end
  local said = {}
  for _, d in ipairs(all_deltas(book)) do
    if d.op ~= "create" then
      for _, x in ipairs({ d.entity, d.target }) do
        if x and created[x] and d.t < created[x] and not said[d.ev .. x] then
          said[d.ev .. x] = true
          find(out, { kind = "before-introduced", key = "before-introduced:" .. d.ev .. ":" .. x, target = d.ev,
            severity = "error",
            message = string.format("%s (t=%s) uses %s, which is only created at t=%s", d.ev, d.t, x, created[x]),
            remedy = "move the creation earlier, or this event later" })
        end
      end
    end
  end
end

M.DETECTORS["knows-early"] = function(book, out)
  for _, k in ipairs(sm.q([[SELECT k.*, f.valid_from AS vf, f.body AS body FROM st_knows k
      JOIN st_fact f ON f.book = k.book AND f.id = k.fact
      WHERE k.book = ? AND k.status = 'canon' AND k.holder != 'reader' AND f.valid_from IS NOT NULL
      AND k.learned_t < f.valid_from ORDER BY k.learned_t, k.id]], { book })) do
    find(out, { kind = "knows-early", key = "knows-early:" .. k.id, target = k.id, severity = "error",
      message = string.format("%s: %s learns %s (%s) at t=%s, but it is only true from t=%s", k.id, k.holder, k.fact,
        k.body, k.learned_t, k.vf),
      remedy = "a knowledge leak: move the learning to t>=" .. k.vf .. ", or make it a belief or rumour" })
  end
end

M.DETECTORS["reader-early"] = function(book, out)
  for _, k in ipairs(sm.q([[SELECT k.*, f.withhold_until AS wu, f.body AS body FROM st_knows k
      JOIN st_fact f ON f.book = k.book AND f.id = k.fact
      WHERE k.book = ? AND k.status = 'canon' AND k.holder = 'reader' AND f.withhold_until IS NOT NULL
      AND k.learned_pos < f.withhold_until ORDER BY k.learned_pos, k.id]], { book })) do
    find(out, { kind = "reader-early", key = "reader-early:" .. k.id, target = k.id, severity = "error",
      message = string.format("%s: the reader learns %s (%s) at pos %s, but it is withheld until pos %s", k.id, k.fact,
        k.body, k.learned_pos, k.wu),
      remedy = "a reveal too early: cut it from that scene (story edit run op=fix) or move the withholding" })
  end
end

M.DETECTORS["stale-knowledge"] = function(book, out)
  for _, k in ipairs(sm.q([[SELECT k.*, f.superseded_by AS nf FROM st_knows k JOIN st_fact f ON f.book = k.book AND f.id = k.fact
      WHERE k.book = ? AND k.status = 'canon' AND f.status = 'retconned' AND f.superseded_by IS NOT NULL
      ORDER BY k.id]], { book })) do
    local has = sm.q("SELECT id FROM st_knows WHERE book = ? AND holder = ? AND fact = ? AND status = 'canon'",
      { book, k.holder, k.nf })[1]
    if not has then
      local p = { holder = k.holder, fact = k.nf, how = k.how }
      if k.holder == sm.READER then p.pos = k.learned_pos else p.t = k.learned_t end
      find(out, { kind = "stale-knowledge", key = "stale-knowledge:" .. k.id, target = k.id, severity = "warning",
        message = string.format("%s: %s knows %s, which was retconned by %s, and not %s", k.id, k.holder, k.fact, k.nf,
          k.nf),
        remedy = string.format("%s learns %s where they learned %s", k.holder, k.nf, k.fact),
        proposal = { kind = "knows", action = "add", summary = "detector: " .. k.holder .. " learns " .. k.nf
          .. " (replaces retconned " .. k.fact .. ")", payload = p } })
    end
  end
end

M.DETECTORS["unpaid-promise"] = function(book, out)
  local last = sm.q("SELECT MAX(pos) AS p FROM st_event WHERE book = ? AND status = 'canon'", { book })[1]
  local now = last and tonumber(last.p)
  if not now then return end
  for _, p in ipairs(sm.q([[SELECT * FROM st_promise WHERE book = ? AND status = 'open' AND due_pos IS NOT NULL
      AND due_pos < ? ORDER BY CAST(SUBSTR(id, 2) AS INTEGER)]], { book, now })) do
    find(out, { kind = "unpaid-promise", key = "unpaid-promise:" .. p.id, target = p.id, severity = "warning",
      message = string.format("%s [%s] \"%s\" was due by pos %s; the story is at pos %s", p.id, p.kind, p.body, p.due_pos,
        now),
      remedy = "pay it (promise pay id=" .. p.id .. " payoff=) or keep it open by design",
      proposal = { kind = "exemption", action = "add", summary = "detector: keep " .. p.id .. " open by design",
        payload = { kind = "promise", target = p.id, reason = "open by design: " .. p.body } } })
  end
end

local TODO = { "TBD", "TODO", "FIXME", "XXX", "???" }
M.DETECTORS["hygiene"] = function(book, out)
  local function scan(kind, id, text)
    for _, w in ipairs(TODO) do
      if text and text:find(w, 1, true) then
        find(out, { kind = "hygiene", key = "hygiene:" .. id, target = id, severity = "warning",
          message = string.format("%s %s still says %s: %s", kind, id, w, text:gsub("%s+", " "):sub(1, 80)),
          remedy = "settle it, or record it as open by design" })
        return
      end
    end
  end
  for _, r in ipairs(sm.q("SELECT id, body FROM st_fact WHERE book = ? AND status = 'canon' ORDER BY id", { book })) do scan("fact", r.id, r.body) end
  for _, r in ipairs(sm.q("SELECT id, summary FROM st_event WHERE book = ? AND status = 'canon' ORDER BY id", { book })) do scan("event", r.id, r.summary) end
  for _, r in ipairs(sm.q("SELECT id, body FROM st_entity WHERE book = ? AND status = 'canon' ORDER BY id", { book })) do scan("entity", r.id, r.body) end
end

M.DETECTORS["orphan-link"] = function(book, out, b)
  if not b then return end
  local ed = require("story.anchor")
  local st = ed.load(b)
  local ids = {}
  for aid in pairs(st.links) do ids[#ids + 1] = aid end
  table.sort(ids)
  for _, aid in ipairs(ids) do
    if not ed.where(b, aid, st) then
      find(out, { kind = "orphan-link", key = "orphan-link:" .. aid, target = aid, severity = "warning",
        message = string.format("%s is linked to %s, which is no longer in any chapter", table.concat(st.links[aid], ","), aid),
        remedy = "link the event to the paragraph that now shows it (story anchor link id= event=)" })
    end
  end
end

-- An item the story brings in and then forgets: it appears in exactly one
-- canon event, and the story has gone on past it. (An item that only exists
-- as backstory, in no event, is not a gun on the wall.)
M.DETECTORS["chekhov"] = function(book, out)
  local last = sm.q("SELECT MAX(pos) AS p FROM st_event WHERE book = ? AND status = 'canon'", { book })[1]
  local now = last and tonumber(last.p)
  if not now then return end
  for _, it in ipairs(sm.q([[SELECT en.id AS id, en.name AS name, COUNT(DISTINCT e.id) AS n, MIN(e.id) AS ev, MAX(e.pos) AS pos
      FROM st_entity en JOIN st_delta d ON d.book = en.book AND (d.entity = en.id OR d.target = en.id)
      JOIN st_event e ON e.book = d.book AND e.id = d.event AND e.status = 'canon'
      WHERE en.book = ? AND en.kind = 'item' AND en.status = 'canon' GROUP BY en.id ORDER BY en.id]], { book })) do
    local paid = sm.q("SELECT id FROM st_promise WHERE book = ? AND status = 'open' AND kind = 'chekhov' AND body LIKE ?",
      { book, "%" .. it.name .. "%" })[1]
    if it.n == 1 and tonumber(it.pos) < now and not paid then
      find(out, { kind = "chekhov", key = "chekhov:" .. it.id, target = it.id, severity = "warning",
        message = string.format("%s (%s) is brought in at %s (pos %s) and never used again; the story is at pos %s",
          it.id, it.name, it.ev, tostring(it.pos), tostring(now)),
        remedy = "use it later, cut it, or mark it a planted gun (promise add kind=chekhov body= naming it)",
        proposal = { kind = "promise", action = "add", summary = "detector: " .. it.name .. " is a planted gun",
          payload = { kind = "chekhov", body = it.name .. " must matter later", setup = it.ev } } })
    end
  end
end

-- The middle of the book (40-60% of the planned scenes, by position) sags
-- most, so it is checked more heavily: there a quiet scene or a flat beat
-- weighs MIDDLE_WEIGHT, and a thread stalls or an arc plateaus sooner.
M.MIDDLE = { 0.4, 0.6 }
M.MIDDLE_WEIGHT = 1.5

-- -> function(pos) -> weight, is-middle, over the book's planned scenes
function M.middle_weight(scenes)
  local lo, hi
  for _, sc in ipairs(scenes) do
    local p = tonumber(sc.pos)
    if p then lo = lo and math.min(lo, p) or p; hi = hi and math.max(hi, p) or p end
  end
  return function(pos)
    pos = tonumber(pos)
    if not pos or not lo or hi <= lo then return 1, false end
    local f = (pos - lo) / (hi - lo)
    if f >= M.MIDDLE[1] and f <= M.MIDDLE[2] then return M.MIDDLE_WEIGHT, true end
    return 1, false
  end
end

local function live_scenes(book)
  return sm.q("SELECT id, pos FROM st_scene WHERE book = ? AND status != 'retconned' ORDER BY pos, id", { book })
end

-- A thread the story has stopped following: open, and quiet scenes worth
-- STALL_SCENES or more in a row -- after its last beat (or since it opened),
-- or in a gap between two of its beats, where the reader loses it for a
-- stretch and finds it again. Two quiet scenes in the middle are enough.
M.STALL_SCENES = 3
M.DETECTORS["stalled-thread"] = function(book, out)
  local ok, st = pcall(require, "story.structure")
  if not ok then return end
  local scenes = live_scenes(book)
  if #scenes == 0 then return end
  local weigh = M.middle_weight(scenes)
  for _, th in ipairs(st.threads(book, "open")) do
    local bs = st.thread_beats(book, th.id)
    -- the stretches between moves: opened -> first beat -> ... -> last beat -> now
    local marks = { { pos = tonumber(th.opened_pos) or 0 } }
    for _, x in ipairs(bs) do marks[#marks + 1] = { pos = tonumber(x.pos), beat = x } end
    local worst
    for k = 1, #marks do
      local from, to = marks[k].pos, marks[k + 1] and marks[k + 1].pos or math.huge
      local g = { from = marks[k], to = marks[k + 1], quiet = 0, weight = 0, mid = 0 }
      for _, sc in ipairs(scenes) do
        local p = tonumber(sc.pos)
        if p > from and p < to then
          local w, m = weigh(p)
          g.quiet, g.weight, g.mid = g.quiet + 1, g.weight + w, g.mid + (m and 1 or 0)
        end
      end
      if g.weight >= M.STALL_SCENES and (not worst or g.weight > worst.weight) then worst = g end
    end
    if worst then
      local mid = worst.mid > 0 and string.format(", %d of them in the middle of the book", worst.mid) or ""
      local msg
      if worst.to then
        msg = string.format("%s \"%s\" goes quiet for %d scenes, from %s to %s at pos %s%s", th.id, th.title, worst.quiet,
          worst.from.beat and (worst.from.beat.id .. " at pos " .. tostring(worst.from.pos)) or ("its opening at pos " .. tostring(worst.from.pos)),
          worst.to.beat.id, tostring(worst.to.pos), mid)
      else
        msg = string.format("%s \"%s\" has not moved for %d scenes (%s)%s", th.id, th.title, worst.quiet,
          worst.from.beat and ("last " .. worst.from.beat.id .. " at pos " .. tostring(worst.from.pos)) or "no beat since it opened", mid)
      end
      find(out, { kind = "stalled-thread", key = "stalled-thread:" .. th.id, target = th.id, severity = "warning",
        message = msg,
        remedy = "plan a beat on it in the quiet stretch (beat add threads=" .. th.id .. ") or close it (thread close id="
          .. th.id .. ")" })
    end
  end
end

-- An arc that has stopped changing: an open thread of kind arc whose last
-- beats, worth PLATEAU_BEATS or more, are all plain "advances" -- the
-- character is on stage but nothing establishes, complicates, escalates,
-- reveals, reverses or resolves. Flat beats in the middle weigh more.
M.PLATEAU_BEATS = 3
M.DETECTORS["arc-plateau"] = function(book, out)
  local ok, st = pcall(require, "story.structure")
  if not ok then return end
  local weigh = M.middle_weight(live_scenes(book))
  for _, th in ipairs(st.threads(book, "open")) do
    if th.kind == "arc" then
      local bs = st.thread_beats(book, th.id)
      local flat, weight, mid, turn = {}, 0, 0, nil
      for k = #bs, 1, -1 do
        if bs[k].effect ~= "advances" then turn = bs[k]; break end
        local w, m = weigh(bs[k].pos)
        table.insert(flat, 1, bs[k].id)
        weight, mid = weight + w, mid + (m and 1 or 0)
      end
      if weight >= M.PLATEAU_BEATS then
        find(out, { kind = "arc-plateau", key = "arc-plateau:" .. th.id, target = th.id, severity = "warning",
          message = string.format("%s \"%s\"%s has %d beats in a row that change nothing (%s, since %s)%s", th.id, th.title,
            th.owner and (" (" .. th.owner .. ")") or "", #flat, table.concat(flat, ","),
            turn and (turn.id .. " " .. turn.effect .. " it") or "it opened",
            mid > 0 and string.format("; %d in the middle of the book", mid) or ""),
          remedy = "give one of them a turn (a beat with threads=" .. th.id .. ":complicates, :escalates, :reveals or "
            .. ":reverses), or close the arc if it is done (thread close id=" .. th.id .. ")" })
      end
    end
  end
end

-- ---- prose quality: read from the chapters, anchored to paragraphs -------------------------------------
-- Every paragraph of every chapter, with its anchor id.
local function anchored_paragraphs(b)
  local an = require("story.anchor")
  local st = an.load(b)
  local out = {}
  local ok, chs = pcall(sb.chapters, b)
  if not ok or not chs then return out end
  for _, c in ipairs(chs) do
    local paras = an.anchored(b, c.path, st)
    for _, p in ipairs(paras or {}) do out[#out + 1] = { id = p.id, text = p.text, path = c.path } end
  end
  return out
end

-- Stock phrases a reader has met too often. Prose only: dialogue may be a
-- character's cliché on purpose, so quoted speech is skipped.
M.CLICHES = { "dead of night", "heart pounded", "heart pounding", "blood ran cold", "time stood still",
  "calm before the storm", "in the nick of time", "deafening silence", "at the end of the day", "cold as ice",
  "quiet as a mouse", "pale as a ghost", "white as a sheet", "frozen in place", "frozen in fear", "eyes went wide",
  "let out a breath", "let out the breath", "a chill ran down", "chill down her spine", "chill down his spine",
  "only time would tell", "all hell broke loose", "against all odds", "out of nowhere", "without a moment's hesitation",
  "a deafening roar", "fell on deaf ears", "every fiber of her being", "every fiber of his being", "piercing gaze",
  "jaw dropped", "stomach dropped", "stomach churned", "mind raced", "her mind raced", "his mind raced" }

local function narration(text)
  return (text:gsub("\u{201C}.-\u{201D}", " "):gsub('"[^"]-"', " "))
end

local function slugify(s) return (s:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")) end

M.DETECTORS["cliche"] = function(book, out, b)
  if not b or not b.root then return end
  for _, p in ipairs(anchored_paragraphs(b)) do
    local low = narration(p.text):lower():gsub("\u{2019}", "'")
    for _, c in ipairs(M.CLICHES) do
      local pat = c:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
      if low:find("%f[%w]" .. pat .. "%f[%W]") then
        find(out, { kind = "cliche", key = "cliche:" .. p.id .. ":" .. slugify(c), target = p.id, severity = "warning",
          message = string.format("%s %s: \"%s\"", p.path, p.id, c),
          remedy = "say what this scene's version of it is (story edit run op=fix span=" .. p.id .. ")" })
      end
    end
  end
end

-- The book's own tics, mined from the book: a four-word run (not all
-- function words) in REPEAT_MIN or more paragraphs. Overlapping runs over
-- the same paragraphs are one finding, reported by their first run.
M.REPEAT_MIN = 3
M.DETECTORS["repeated-phrase"] = function(book, out, b)
  if not b or not b.root then return end
  local stop = require("story.slop").STOP
  local where, order = {}, {}
  for _, p in ipairs(anchored_paragraphs(b)) do
    local ws = {}
    for w in narration(p.text):lower():gsub("\u{2019}", "'"):gmatch("[%a']+") do ws[#ws + 1] = w end
    local seen = {}
    for i = 1, #ws - 3 do
      local g = table.concat(ws, " ", i, i + 3)
      local content = 0
      for k = i, i + 3 do if not stop[ws[k]] then content = content + 1 end end
      if content >= 2 and not seen[g] then
        seen[g] = true
        if not where[g] then where[g] = {}; order[#order + 1] = g end
        table.insert(where[g], p)
      end
    end
  end
  local said = {}
  for _, g in ipairs(order) do
    local ps = where[g]
    if #ps >= M.REPEAT_MIN then
      local ids = {}
      for _, p in ipairs(ps) do ids[#ids + 1] = p.id end
      local sig = table.concat(ids, ",")
      if not said[sig] then
        said[sig] = true
        find(out, { kind = "repeated-phrase", key = "repeated-phrase:" .. slugify(g), target = ids[1], severity = "warning",
          message = string.format("\"%s\" in %d paragraphs (%s)", g, #ps, sig),
          remedy = "keep it where it earns the echo and vary the rest (story edit run op=fix span=" .. ids[#ids] .. ")" })
      end
    end
  end
end

-- Backstory told instead of shown: a long paragraph leaning on the past
-- perfect ("had been", "had told"), or a character telling another what both
-- know ("as you know").
M.EXPOSITION_MIN_WORDS, M.EXPOSITION_HADS = 40, 4
local NOT_PERFECT = { a = true, an = true, the = true, to = true, no = true, his = true, her = true, their = true,
  my = true, your = true, its = true, our = true, some = true, any = true, one = true, two = true, nothing = true }
M.DETECTORS["exposition"] = function(book, out, b)
  if not b or not b.root then return end
  for _, p in ipairs(anchored_paragraphs(b)) do
    local low = p.text:lower():gsub("\u{2019}", "'")
    local why
    if low:find("%f[%w]as you know%f[%W]") or low:find("%f[%w]as you well know%f[%W]") then
      why = "\"as you know\": a character telling another what both already know"
    else
      local words, hads = 0, 0
      for _ in low:gmatch("[%a']+") do words = words + 1 end
      for nxt in low:gmatch("%f[%w]had%s+([%a']+)") do if not NOT_PERFECT[nxt] then hads = hads + 1 end end
      if words >= M.EXPOSITION_MIN_WORDS and hads >= M.EXPOSITION_HADS then
        why = string.format("%d past-perfect verbs in %d words: backstory told, not shown", hads, words)
      end
    end
    if why then
      find(out, { kind = "exposition", key = "exposition:" .. p.id, target = p.id, severity = "warning",
        message = p.path .. " " .. p.id .. ": " .. why,
        remedy = "move it into a scene, or cut to what this moment needs (story edit run op=tighten span=" .. p.id .. ")" })
    end
  end
end

-- The prose's own findings, filed on its anchors by the last extraction. A
-- paragraph changed since then is not reported: it has to be read again.
M.DETECTORS["extraction"] = function(book, out, b)
  if not b then return end
  local an = require("story.anchor")
  local st = an.load(b)
  -- re-align first: a paragraph edited by hand since must not keep its findings
  local paths = {}
  for path in pairs(st.files) do paths[#paths + 1] = path end
  for _, path in ipairs(paths) do pcall(an.anchored, b, path, st) end
  local ids = {}
  for aid in pairs(st.findings) do ids[#ids + 1] = aid end
  table.sort(ids, function(x, y) return tonumber(x:sub(2)) < tonumber(y:sub(2)) end)
  for _, aid in ipairs(ids) do
    local path, r = an.where(b, aid, st)
    if r and r.x == r.h then
      for _, f in ipairs(st.findings[aid]) do
        find(out, { kind = "extraction", key = f.key, target = aid, severity = f.severity,
          message = path .. " " .. f.message, remedy = f.remedy })
      end
    end
  end
end

M.ORDER = { "two-holders", "lose-unheld", "after-end", "two-places", "before-introduced", "knows-early",
            "reader-early", "stale-knowledge", "unpaid-promise", "hygiene", "chekhov", "stalled-thread", "arc-plateau",
            "orphan-link", "extraction", "cliche", "repeated-phrase", "exposition" }

local function exempt(book)
  local x = {}
  for _, r in ipairs(sm.q("SELECT target FROM st_exemption WHERE book = ?", { book })) do
    x[tostring(r.target):lower()] = true
  end
  return x
end

-- -> findings (exempted ones dropped) | nil, err
function M.run(b, kinds)
  local want
  if kinds and kinds ~= "" then
    want = {}
    for k in tostring(kinds):gmatch("[^,%s]+") do
      if not M.DETECTORS[k] then return nil, "no detector '" .. k .. "' (" .. table.concat(M.ORDER, "|") .. ")" end
      want[k] = true
    end
  end
  local out = {}
  for _, k in ipairs(M.ORDER) do
    if not want or want[k] then M.DETECTORS[k](b.name, out, b) end
  end
  local x = exempt(b.name)
  local kept = {}
  for _, f in ipairs(out) do
    if not (x[f.key:lower()] or (f.target and x[tostring(f.target):lower()])) then kept[#kept + 1] = f end
  end
  return kept
end

local function open(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  return b
end

local function detect_run(a)
  local b, e = open(a); if not b then return E(e) end
  local fs, err = M.run(b, a.kind)
  if not fs then return E(err) end
  if #fs == 0 then return "No findings." end
  local out = { string.format("%d finding(s):", #fs) }
  for _, f in ipairs(fs) do
    out[#out + 1] = string.format("[%s] %s  %s", f.severity, f.key, f.message)
    out[#out + 1] = "    fix: " .. f.remedy .. (f.proposal and "  (detect fix key=" .. f.key .. " proposes it)" or "")
  end
  return table.concat(out, "\n")
end

local function detect_fix(a)
  local b, e = open(a); if not b then return E(e) end
  local key = tostring(a.key or a.id or "")
  local fs = M.run(b) or {}
  for _, f in ipairs(fs) do
    if f.key:lower() == key:lower() then
      if not f.proposal then return E(f.key .. " has no mechanical fix: " .. f.remedy) end
      local id, pe = sm.propose(b.name, { kind = f.proposal.kind, action = f.proposal.action, payload = f.proposal.payload,
        summary = f.proposal.summary, origin = "detector", grp = "detect" }, b.root)
      if not id then return E(tostring(pe)) end
      sm.export(b.name, b.root)
      return string.format("Proposed %s: %s\n(for %s; canon changes only when the author accepts it: "
        .. "/story proposal accept ids=%s)", id, f.proposal.summary, f.key, id)
    end
  end
  return E("no finding " .. key .. " (story detect run)")
end

M.ACTIONS = { detect = { run = detect_run, fix = detect_fix } }
M.DEFAULT = { detect = "run" }
M.DESCRIPTION = "detect run [kind=two-holders,...] (plot-hole detectors on the model: two holders, effect without "
  .. "cause, acting after death, two places at once, used before introduced, knowledge and reader leaks, stale "
  .. "knowledge after a retcon, unpaid promises, TBDs, unused Chekhov items, stalled threads, arcs that "
  .. "plateau (both checked harder in the middle 40-60% of the book), orphaned links; on the "
  .. "prose: clichés, the book's own repeated phrases, exposition dumps) | detect fix key= (queues the remedy as a proposal)."
M.PROPS = {
  key = { type = "string", description = "detect fix: the finding key, e.g. two-holders:E3" },
}

return M
