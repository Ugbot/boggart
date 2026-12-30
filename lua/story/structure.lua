-- story/structure.lua -- the story model's structure (M3, docs/story-model.md
-- "Structure" and "Expand into prose"): scenes and beats, the deltas and
-- learning a beat PLANS, checked against the world as of that point while
-- they are still only lines; the deterministic, tiered context a scene is
-- drafted from, with an inspector that says why each item is there and what
-- it cost; and the prose anchors that tie written paragraphs back to lines.
--
-- A plan is not canon. A beat's planned deltas are st_event rows with status
-- 'planned' and its planned learning st_knows rows with status 'planned':
-- canon queries never see them, but the checks for the NEXT beat replay them,
-- so a plan that has Moth die in scene 2 cannot have him walk in scene 3.
-- Who may write follows the rest of the model: the author's /story command
-- applies, the model's tool call proposes. A plan-time check that fails
-- refuses either (force=true lets a deliberate impossibility through).
local sb = require("story.book")
local sm = require("story.model")
local sw = require("story.world")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end
local q = sm.q
local function run(sql, p) return bog.db:run(sql, p or {}) end
local function one(sql, p) return q(sql, p)[1] end

local function open(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  return b
end

local function list_of(s)
  if type(s) == "table" then return s end
  local out = {}
  for raw in tostring(s or ""):gmatch("[^,;\n]+") do
    local x = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if x ~= "" then out[#out + 1] = x end
  end
  return out
end

-- SE3's beat kinds, plus a plain "beat" for one that is none of them.
M.BEAT_KINDS = { beat = true, hook = true, inciting = true, setup = true, midpoint = true, crisis = true,
                 climax = true, revelation = true, reversal = true, foreshadowing = true, callback = true,
                 decision = true, transition = true, action = true, reaction = true, payoff = true }

function M.scene(book, id) return one("SELECT * FROM st_scene WHERE book = ? AND id = ?", { book, tostring(id or ""):upper() }) end
function M.beat(book, id) return one("SELECT * FROM st_beat WHERE book = ? AND id = ?", { book, tostring(id or ""):upper() }) end
function M.beats(book, scene) return q("SELECT * FROM st_beat WHERE book = ? AND scene = ? ORDER BY ord", { book, scene }) end
function M.scenes(book, chapter)
  if chapter then return q("SELECT * FROM st_scene WHERE book = ? AND chapter = ? AND status != 'retconned' ORDER BY pos, id", { book, chapter }) end
  return q("SELECT * FROM st_scene WHERE book = ? AND status != 'retconned' ORDER BY pos, id", { book })
end
local function cast_of(sc)
  local ok, c = pcall(json.decode, sc.cast_ids or "[]")
  return ok and type(c) == "table" and c or {}
end
M.cast_of = cast_of

-- Everyone in a scene: the POV first, then the cast as given.
local function people(sc)
  local out, seen = {}, {}
  for _, id in ipairs({ sc.pov, table.unpack(cast_of(sc)) }) do
    if id and id ~= "" and not seen[id] then seen[id] = true; out[#out + 1] = id end
  end
  return out
end

-- The world as the plan leaves it just BEFORE a scene: canon plus everything
-- planned at an earlier story time. (A beat's own planned deltas sit at the
-- scene's t, so they are not part of the scene's starting state.)
local function before(sc) return (tonumber(sc.t) or 0) - 1e-6 end

-- ---- chapters: the card and where each chapter stands ----------------------------------------------------
-- In order: a status further down the list means the chapter is further along.
M.CHAPTER_STATUS_ORDER = { "card", "outlined", "drafted", "revised", "done" }
M.CHAPTER_STATUS = {}
for i, s in ipairs(M.CHAPTER_STATUS_ORDER) do M.CHAPTER_STATUS[s] = i end

function M.chapter(book, n) return one("SELECT * FROM st_chapter WHERE book = ? AND ord = ?", { book, math.tointeger(tonumber(n)) }) end
function M.chapters(book) return q("SELECT * FROM st_chapter WHERE book = ? ORDER BY ord", { book }) end

-- -> the row as it would be after the change, errors. What the model alone can
-- check: the chapter number, a known status, and that a chapter is not called
-- outlined (or further) with nothing planned in it. Whether its prose exists
-- is a file question; the command checks that before it writes.
function M.check_chapter(book, c)
  local errs = {}
  local n = math.tointeger(tonumber(c.n or c.ord))
  if not n or n < 1 then return nil, { "a chapter needs n= (a chapter number from 1)" } end
  local cur = M.chapter(book, n) or {}
  local r = { ord = n }
  for _, k in ipairs{ "title", "card", "summary", "file" } do
    if c[k] ~= nil then r[k] = tostring(c[k]) else r[k] = cur[k] end
  end
  if r.card and r.card:find("\n") then errs[#errs + 1] = "a card is one line" end
  r.status = c.status or cur.status or "card"
  local rank = M.CHAPTER_STATUS[r.status]
  if not rank then
    errs[#errs + 1] = "'" .. tostring(r.status) .. "' is not a chapter status (" .. table.concat(M.CHAPTER_STATUS_ORDER, "|") .. ")"
  elseif rank >= M.CHAPTER_STATUS.outlined and #M.scenes(book, n) == 0 and not c.has_plan then
    errs[#errs + 1] = "chapter " .. n .. " has no scenes or plan to be " .. r.status .. " (scene add chapter=" .. n .. " ...)"
  end
  return r, errs, cur.ord ~= nil and cur or nil
end

-- Make or update a chapter's row; fields not given keep their value.
function M.set_chapter(book, c, via)
  local r, errs, cur = M.check_chapter(book, c)
  if not r then return nil, errs[1] end
  if #errs > 0 and not c.force then return nil, table.concat(errs, "; ") end
  run([[INSERT OR REPLACE INTO st_chapter(book, ord, title, card, summary, status, file, source)
        VALUES(?,?,?,?,?,?,?,?)]],
    { book, r.ord, r.title or "", r.card or "", r.summary or "", r.status, r.file or "",
      (cur and cur.source) or c.source or via or "author" })
  sm.fts_put(book, "chapter", "C" .. r.ord, (r.title or "") .. "\n" .. (r.card or "") .. "\n" .. (r.summary or ""))
  sm.log_change(book, "chapter", "C" .. r.ord, cur and { status = cur.status, title = cur.title, card = cur.card } or nil, r, via)
  return string.format("chapter %d [%s]%s", r.ord, r.status, (r.title or "") ~= "" and (" \"" .. r.title .. "\"") or "")
    .. (#errs > 0 and (" (forced past: " .. table.concat(errs, "; ") .. ")") or "")
end

-- ---- scenes -------------------------------------------------------------------------------------------
-- -> resolved scene, errors, warnings. Errors: a name that does not resolve,
-- a POV or cast member who has ended by then, and one person in two places at
-- the same story time. Warning: someone the plan has elsewhere and no beat yet
-- brings here (a beat may still move them).
function M.check_scene(book, s)
  local errs, warns = {}, {}
  local r = { chapter = tonumber(s.chapter), title = s.title, summary = s.summary, goal = s.goal, cast = {} }
  if not r.chapter then errs[#errs + 1] = "a scene needs chapter=" end
  -- a chapter the author has signed off is closed to new scenes: a scene
  -- added there now would be planned and never written
  local ch = r.chapter and M.chapter(book, r.chapter)
  if ch and ch.status == "done" then
    errs[#errs + 1] = "chapter " .. ch.ord .. " is done; reopen it first (chapter card n=" .. ch.ord .. " status=revised)"
  end
  if s.pov and s.pov ~= "" then
    local e, ee = sm.resolve1(book, s.pov)
    if not e then errs[#errs + 1] = "pov: " .. ee
    elseif e.kind ~= "character" then errs[#errs + 1] = "pov: " .. e.id .. " is a " .. e.kind .. ", not a character"
    else r.pov = e.id end
  end
  if s.place and s.place ~= "" then
    local e, ee = sm.resolve1(book, s.place)
    if not e then errs[#errs + 1] = "place: " .. ee
    elseif e.kind ~= "place" then errs[#errs + 1] = "place: " .. e.id .. " is a " .. e.kind .. ", not a place"
    else r.place = e.id end
  end
  for _, nm in ipairs(list_of(s.cast)) do
    local e, ee = sm.resolve1(book, nm)
    if not e then errs[#errs + 1] = "cast: " .. ee else r.cast[#r.cast + 1] = e.id end
  end
  if #errs > 0 then return r, errs, warns end
  -- where it sits: pos is the narrative order (chapter-scaled, like a fact's
  -- withhold_until); t defaults to pos, as an event's does
  if s.pos and tonumber(s.pos) then r.pos = tonumber(s.pos)
  else
    local n = one("SELECT count(*) AS n FROM st_scene WHERE book = ? AND chapter = ?", { book, r.chapter }).n or 0
    r.pos = r.chapter + n / 100
  end
  r.t = tonumber(s.t) or r.pos
  local probe = { pov = r.pov, cast_ids = json.encode(r.cast), t = r.t }
  for _, who in ipairs(people(probe)) do
    local st = sm.state(book, who, r.t, { planned = true })
    if st.ended and st.ended <= r.t then
      errs[#errs + 1] = who .. " has ended (at t=" .. tostring(st.ended) .. ") before this scene at t=" .. tostring(r.t)
    elseif r.place and st.place and st.place ~= r.place then
      warns[#warns + 1] = who .. " is at " .. st.place .. " at t=" .. tostring(r.t) .. ", not " .. r.place
        .. " (plan a move: deltas=\"move " .. who .. " to " .. r.place .. "\")"
    end
  end
  -- one person, two places, the same moment
  if r.place then
    local mine = {}
    for _, who in ipairs(people(probe)) do mine[who] = true end
    for _, o in ipairs(q([[SELECT * FROM st_scene WHERE book = ? AND status != 'retconned' AND place IS NOT NULL
                          AND place != ? AND abs(t - ?) < 1e-9 AND id != ?]], { book, r.place, r.t, s.id or "" })) do
      for _, who in ipairs(people(o)) do
        if mine[who] then
          errs[#errs + 1] = who .. " is already in " .. o.id .. " at " .. o.place .. " at t=" .. tostring(r.t)
            .. ": one person, two places at once"
        end
      end
    end
  end
  return r, errs, warns
end

function M.add_scene(book, s, via)
  local r, errs, warns = M.check_scene(book, s)
  if #errs > 0 and not s.force then return nil, table.concat(errs, "; ") end
  local id = s.id or sm.next_id(book, "scene")
  run([[INSERT INTO st_scene(book,id,chapter,pos,t,title,summary,pov,place,cast_ids,goal,status,source)
         VALUES(?,?,?,?,?,?,?,NULLIF(?,''),NULLIF(?,''),?,?,?,?)]],
    { book, id, r.chapter, r.pos, r.t, r.title or "", r.summary or "", r.pov or "", r.place or "",
      json.encode(r.cast), r.goal or "", "planned", s.source or via or "author" })
  sm.fts_put(book, "scene", id, (r.title or "") .. "\n" .. (r.summary or ""))
  sm.log_change(book, "scene", id, nil, r, via)
  local w = {}
  for _, x in ipairs(warns) do w[#w + 1] = x end
  if #errs > 0 then w[#w + 1] = "forced past: " .. table.concat(errs, "; ") end
  return id .. (#w > 0 and (" (warnings: " .. table.concat(w, "; ") .. ")") or "")
end

-- ---- threads: the lines of the story beats advance ------------------------------------------------------
M.THREAD_KINDS = { plot = true, subplot = true, arc = true, mystery = true, romance = true, theme = true }

-- What a beat does to a thread. Every effect but "advances" is a change in
-- the line (a new problem, higher stakes, a secret out, a turn); a run of
-- plain "advances" on an arc is the plateau the detector looks for.
M.THREAD_EFFECT_ORDER = { "establishes", "advances", "complicates", "escalates", "reveals", "reverses", "resolves" }
M.THREAD_EFFECTS = {}
for _, e in ipairs(M.THREAD_EFFECT_ORDER) do M.THREAD_EFFECTS[e] = true end

-- "T1" or "T1:complicates" -> "T1", "complicates" (default "advances")
function M.parse_thread_ref(spec)
  local tid, eff = tostring(spec):match("^%s*([^:%s]+)%s*:%s*(%S+)%s*$")
  if not tid then tid, eff = tostring(spec):match("^%s*(.-)%s*$"), "advances" end
  return tid:upper(), eff:lower()
end

-- ---- beats: planned deltas, learning and promises -----------------------------------------------------
--   learns="moth learns F1 from vera; reader learns F2"
function M.parse_learn(line)
  local l = line:gsub("^%s+", ""):gsub("%s+$", "")
  local who, fact, rest = l:match("^(.-)%s+learns%s+(%S+)%s*(.*)$")
  if not who then return nil, "cannot read learning '" .. l .. "' (X learns F1 [from Y])" end
  local from = rest:match("^from%s+(.+)$")
  if rest ~= "" and not from then return nil, "cannot read learning '" .. l .. "' (X learns F1 [from Y])" end
  return { holder = who, fact = fact:upper(), from = from }
end

local function word_at(text, w)
  local pat = w:lower():gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
  return text:lower():find("%f[%w]" .. pat .. "%f[%W]") ~= nil
end

-- -> prepared beat, errors, warnings. Each planned delta is checked against
-- the world as the plan has it by then (canon + earlier planned deltas): a
-- character who has ended acting, an item taken from nobody or from someone
-- else's hands. Each planned learning against knowledge: telling someone a
-- fact the teller does not know yet. A payoff against its setup: a promise
-- paid before it is made.
function M.check_beat(book, b)
  local errs, warns = {}, {}
  local sc = M.scene(book, b.scene)
  if not sc then return nil, { "no scene " .. tostring(b.scene) }, warns end
  local r = { scene = sc.id, text = b.text, kind = b.kind or "beat", importance = tonumber(b.importance) or 3,
              deltas = {}, learns = {}, promise = b.promise, promise_kind = b.promise_kind, pays = b.pays,
              threads = {} }
  if not r.text or not tostring(r.text):match("%S") then errs[#errs + 1] = "a beat needs text= (one line)" end
  if not M.BEAT_KINDS[r.kind] then errs[#errs + 1] = "kind must be one of: beat, hook, inciting, setup, midpoint, crisis, "
    .. "climax, revelation, reversal, foreshadowing, callback, decision, transition, action, reaction, payoff" end
  local t = tonumber(sc.t)
  for _, line in ipairs(type(b.deltas) == "table" and b.deltas or sm.split_deltas(b.deltas)) do
    local d, de = type(line) == "table" and line or sm.parse_delta(line)
    if not d then errs[#errs + 1] = de
    else
      local e, ee = sm.resolve1(book, d.entity)
      if not e then errs[#errs + 1] = ee else d.entity = e.id end
      if d.target and (d.op == "move" or d.op == "acquire" or d.op == "lose" or d.op == "relate") then
        local tg, te = sm.resolve1(book, d.target)
        if not tg then errs[#errs + 1] = te else d.target = tg.id end
      end
      r.deltas[#r.deltas + 1] = d
    end
  end
  for _, line in ipairs(list_of(b.learns)) do
    local l, le = M.parse_learn(line)
    if not l then errs[#errs + 1] = le
    else
      if l.holder ~= sm.READER then
        local e, ee = sm.resolve1(book, l.holder)
        if not e then errs[#errs + 1] = ee else l.holder = e.id end
      end
      if l.from then
        local e, ee = sm.resolve1(book, l.from)
        if not e then errs[#errs + 1] = "from: " .. ee else l.from = e.id end
      end
      r.learns[#r.learns + 1] = l
    end
  end
  -- the threads it advances: each must exist and still be open at this
  -- scene's position (a beat on a thread the plan has already resolved is a
  -- dangling line, not a new development). "T1:complicates" says what the
  -- beat does to it; the order of effects is checked against the thread's
  -- other beats as the plan has them (this beat goes after every beat
  -- already in its scene).
  r.effects = {}
  for _, spec in ipairs(list_of(b.threads)) do
    local tid, eff = M.parse_thread_ref(spec)
    local th = M.thread(book, tid)
    if not M.THREAD_EFFECTS[eff] then
      errs[#errs + 1] = "'" .. eff .. "' is not a thread effect (" .. table.concat(M.THREAD_EFFECT_ORDER, "|") .. ")"
    elseif not th then errs[#errs + 1] = "no thread " .. tid
    elseif th.status == "retconned" then errs[#errs + 1] = th.id .. " is retconned"
    elseif th.closed_pos and tonumber(sc.pos) > tonumber(th.closed_pos) then
      errs[#errs + 1] = string.format("%s \"%s\" is closed at pos %s, before this scene (pos %s)", th.id, th.title,
        tostring(th.closed_pos), tostring(sc.pos))
    else
      if th.opened_pos and tonumber(sc.pos) < tonumber(th.opened_pos) then
        warns[#warns + 1] = string.format("%s opens at pos %s, after this scene (pos %s)", th.id, tostring(th.opened_pos), tostring(sc.pos))
      end
      local before, after = {}, {}
      for _, x in ipairs(M.thread_beats(book, th.id)) do
        if tonumber(x.pos) <= tonumber(sc.pos) then before[#before + 1] = x else after[#after + 1] = x end
      end
      local resolved
      for _, x in ipairs(before) do if x.effect == "resolves" then resolved = x end end
      if resolved then
        errs[#errs + 1] = string.format("%s \"%s\" is resolved by %s at pos %s; a beat after its resolution is a dangling line",
          th.id, th.title, resolved.id, tostring(resolved.pos))
      elseif eff == "establishes" and before[1] then
        errs[#errs + 1] = string.format("%s is already under way (%s at pos %s); establishes must be its first beat",
          th.id, before[1].id, tostring(before[1].pos))
      elseif eff == "resolves" and after[1] then
        errs[#errs + 1] = string.format("%s cannot resolve at pos %s: %s advances it later, at pos %s",
          th.id, tostring(sc.pos), after[1].id, tostring(after[1].pos))
      else
        r.threads[#r.threads + 1] = th.id
        r.effects[th.id] = eff
      end
    end
  end
  if #errs > 0 then return r, errs, warns end

  -- the deltas, replayed in order over the planned world: what one delta
  -- does, the next one sees (a lose then an acquire hands an item over)
  local ended, holders = {}, {}
  local function is_ended(id)
    if ended[id] ~= nil then return ended[id] end
    local st = sm.state(book, id, t, { planned = true })
    return st.ended and st.ended <= t and st.ended or false
  end
  local function holder(item)
    if holders[item] ~= nil then return holders[item] or nil end
    return sm.holder(book, item, t, { planned = true })
  end
  for _, d in ipairs(r.deltas) do
    local gone = is_ended(d.entity)
    if gone and d.op ~= "create" then
      errs[#errs + 1] = string.format("'%s': %s has ended (at t=%s) before this scene at t=%s",
        d.op .. " " .. d.entity .. (d.target and (" " .. d.target) or ""), d.entity, tostring(gone), tostring(t))
    elseif d.op == "acquire" then
      local h = holder(d.target)
      if h and h ~= d.entity then
        errs[#errs + 1] = string.format("%s cannot acquire %s at t=%s: %s holds it (plan '%s loses %s' first)",
          d.entity, d.target, tostring(t), h, h, d.target)
      elseif is_ended(d.target) then
        errs[#errs + 1] = d.target .. " has ended before t=" .. tostring(t)
      else holders[d.target] = d.entity end
    elseif d.op == "lose" then
      if holder(d.target) ~= d.entity then
        errs[#errs + 1] = string.format("%s cannot lose %s at t=%s: they do not hold it", d.entity, d.target, tostring(t))
      else holders[d.target] = false end
    elseif d.op == "end" then ended[d.entity] = t
    elseif d.op == "create" then ended[d.entity] = false end
  end
  -- planned learning against knowledge as of the scene
  for _, l in ipairs(r.learns) do
    local f = sm.fact(book, l.fact)
    if not f then errs[#errs + 1] = "no fact " .. l.fact
    elseif f.status ~= "canon" then errs[#errs + 1] = l.fact .. " is " .. f.status .. ", not canon"
    elseif f.valid_from and f.valid_from > t then
      errs[#errs + 1] = string.format("%s is not true until t=%s; nobody can learn it at t=%s", l.fact, tostring(f.valid_from), tostring(t))
    else
      if l.holder ~= sm.READER and is_ended(l.holder) then
        errs[#errs + 1] = l.holder .. " has ended before t=" .. tostring(t) .. " and cannot learn " .. l.fact
      end
      if l.from then
        local knows = false
        for _, k in ipairs(sm.known(book, l.from, t, { planned = true })) do if k.fact == l.fact then knows = true end end
        if not knows then
          errs[#errs + 1] = string.format("%s cannot tell %s %s at t=%s: %s does not know it yet",
            l.from, l.holder, l.fact, tostring(t), l.from)
        end
      end
      local at = l.holder == sm.READER and tonumber(sc.pos) or t
      for _, k in ipairs(sm.known(book, l.holder, at, { planned = true })) do
        if k.fact == l.fact then warns[#warns + 1] = l.holder .. " already knows " .. l.fact end
      end
    end
  end
  -- a payoff after its setup
  if r.pays and r.pays ~= "" then
    r.pays = r.pays:upper()
    local p = one("SELECT * FROM st_promise WHERE book = ? AND id = ?", { book, r.pays })
    if not p then errs[#errs + 1] = "no promise " .. r.pays
    elseif p.status ~= "open" then errs[#errs + 1] = r.pays .. " is " .. p.status .. ", not open"
    elseif p.setup and p.setup:match("^B%d+$") then
      local sb_ = M.beat(book, p.setup)
      local ss_ = sb_ and M.scene(book, sb_.scene)
      if ss_ and tonumber(ss_.pos) > tonumber(sc.pos) then
        errs[#errs + 1] = string.format("%s is set up in %s (pos %s), after this scene (pos %s): a payoff before its setup",
          r.pays, p.setup, tostring(ss_.pos), tostring(sc.pos))
      end
    end
  end
  return r, errs, warns
end

function M.add_beat(book, b, via)
  local r, errs, warns = M.check_beat(book, b)
  if not r then return nil, errs[1] end
  if #errs > 0 and not b.force then return nil, table.concat(errs, "; ") end
  local sc = M.scene(book, r.scene)
  local ord = (one("SELECT max(ord) AS n FROM st_beat WHERE book = ? AND scene = ?", { book, sc.id }).n or 0) + 1
  -- after=: straight after that beat of the scene, not last
  local prev = b.after and M.beat(book, b.after)
  if prev and prev.scene == sc.id then
    ord = prev.ord + 1
    run("UPDATE st_beat SET ord = ord + 1 WHERE book = ? AND scene = ? AND ord >= ?", { book, sc.id, ord })
  end
  local id = b.id or sm.next_id(book, "beat")
  run([[INSERT INTO st_beat(book,id,scene,ord,kind,importance,body,pays,status,source) VALUES(?,?,?,?,?,?,?,NULLIF(?,''),?,?)]],
    { book, id, sc.id, ord, r.kind, r.importance, tostring(r.text), r.pays or "", "planned", b.source or via or "author" })
  sm.fts_put(book, "beat", id, tostring(r.text))
  local made = {}
  if #r.deltas > 0 then
    -- deltas already resolved; add_event's own canon-only warnings are
    -- superseded by the planned-world checks above
    local ev = sm.add_event(book, { t = sc.t, pos = sc.pos, scene = sc.id, beat = id, status = "planned",
      kind = "planned", summary = tostring(r.text), deltas = r.deltas }, via)
    made[#made + 1] = "planned " .. tostring(ev)
  end
  for _, l in ipairs(r.learns) do
    local k, ke = sm.add_knows(book, { holder = l.holder, fact = l.fact, t = sc.t, pos = sc.pos,
      how = l.from and "told" or "witnessed", from = l.from, status = "planned", beat = id }, via)
    made[#made + 1] = k and ("planned " .. k) or ("learning not recorded: " .. tostring(ke))
  end
  for _, tid in ipairs(r.threads) do
    local eff = r.effects[tid] or "advances"
    run("INSERT OR IGNORE INTO st_beat_thread(book, beat, thread, effect) VALUES(?,?,?,?)", { book, id, tid, eff })
    made[#made + 1] = eff .. " " .. tid
  end
  if r.promise and tostring(r.promise):match("%S") then
    local pid = sm.add_promise(book, { kind = r.promise_kind or "promise", body = r.promise, setup = id,
                                       thread = r.threads[1] }, via)
    made[#made + 1] = "promise " .. tostring(pid)
  end
  sm.log_change(book, "beat", id, nil, { scene = sc.id, text = r.text }, via)
  local w = {}
  for _, x in ipairs(warns) do w[#w + 1] = x end
  if #errs > 0 then w[#w + 1] = "forced past: " .. table.concat(errs, "; ") end
  return id .. (#made > 0 and (" [" .. table.concat(made, ", ") .. "]") or "")
    .. (#w > 0 and (" (warnings: " .. table.concat(w, "; ") .. ")") or "")
end


function M.thread(book, id) return one("SELECT * FROM st_thread WHERE book = ? AND id = ?", { book, tostring(id or ""):upper() }) end
function M.threads(book, status)
  if status then return q("SELECT * FROM st_thread WHERE book = ? AND status = ? ORDER BY CAST(SUBSTR(id, 2) AS INTEGER)", { book, status }) end
  return q("SELECT * FROM st_thread WHERE book = ? AND status != 'retconned' ORDER BY CAST(SUBSTR(id, 2) AS INTEGER)", { book })
end

-- The beats that advance a thread, in narrative order (scene pos, then beat ord).
function M.thread_beats(book, id)
  return q([[SELECT b.*, s.pos AS pos, s.chapter AS chapter, COALESCE(bt.effect, 'advances') AS effect FROM st_beat_thread bt
             JOIN st_beat b ON b.book = bt.book AND b.id = bt.beat
             JOIN st_scene s ON s.book = b.book AND s.id = b.scene
             WHERE bt.book = ? AND bt.thread = ? ORDER BY s.pos, b.ord]], { book, tostring(id or ""):upper() })
end

-- The character whose line a thread is: a name or alias, resolved to a
-- character entity. -> id | nil (none given) | nil, err
function M.thread_owner(book, name)
  if not name or not tostring(name):match("%S") then return nil end
  local e, ee = sm.resolve1(book, name)
  if not e then return nil, "owner: " .. tostring(ee) end
  if e.kind ~= "character" then return nil, "owner: " .. e.id .. " is a " .. tostring(e.kind) .. ", not a character" end
  return e.id
end

function M.add_thread(book, t, via)
  if not t.title or not tostring(t.title):match("%S") then return nil, "a thread needs title=" end
  local kind = t.kind or "plot"
  if not M.THREAD_KINDS[kind] then return nil, "kind must be plot|subplot|arc|mystery|romance|theme" end
  for _, th in ipairs(M.threads(book)) do
    if sm.norm(th.title) == sm.norm(t.title) then return nil, "'" .. t.title .. "' is already thread " .. th.id end
  end
  local owner, oe = M.thread_owner(book, t.owner)
  if oe then return nil, oe end
  local id = t.id or sm.next_id(book, "thread")
  run([[INSERT INTO st_thread(book,id,title,kind,body,status,opened_pos,closed_pos,source,owner,conflict,stakes)
        VALUES(?,?,?,?,?,'open',?,NULL,?,NULLIF(?,''),NULLIF(?,''),NULLIF(?,''))]],
    { book, id, tostring(t.title), kind, t.body or "", tonumber(t.pos or t.opened_pos) or 0, t.source or via or "author",
      owner or "", t.conflict or "", t.stakes or "" })
  sm.fts_put(book, "thread", id, tostring(t.title) .. "\n" .. (t.body or ""))
  sm.log_change(book, "thread", id, nil, t, via)
  return id
end

-- Closing says where the thread resolves; a later beat on it is refused at plan time.
function M.close_thread(book, id, pos, via)
  local th = M.thread(book, id)
  if not th then return nil, "no thread " .. tostring(id) end
  if th.status ~= "open" then return nil, th.id .. " is already " .. th.status end
  local last = M.thread_beats(book, th.id)
  last = last[#last]
  pos = tonumber(pos) or (last and tonumber(last.pos)) or tonumber(th.opened_pos) or 0
  if last and tonumber(last.pos) > pos then
    return nil, string.format("%s is advanced by %s at pos %s, after pos %s", th.id, last.id, tostring(last.pos), tostring(pos))
  end
  run("UPDATE st_thread SET status = 'closed', closed_pos = ? WHERE book = ? AND id = ?", { pos, book, th.id })
  sm.log_change(book, "thread", th.id, { status = "open" }, { status = "closed", closed_pos = pos }, via)
  return th.id .. " closed at pos " .. tostring(pos)
end

sm.APPLY["thread.add"] = function(book, p, via) return M.add_thread(book, p, via) end
sm.APPLY["thread.close"] = function(book, p, via) return M.close_thread(book, p.id, p.pos, via) end
sm.APPLY["chapter.card"] = function(book, p, via) return M.set_chapter(book, p, via) end
sm.APPLY["scene.add"] = function(book, p, via) return M.add_scene(book, p, via) end
sm.APPLY["beat.add"] = function(book, p, via) return M.add_beat(book, p, via) end

-- ---- context selection and the inspector ---------------------------------------------------------------
-- Deterministic and tiered (docs/story-model.md, "Context selection"). Each
-- tier has a budget in characters; items are taken in a fixed order and an
-- item that does not fit is dropped, never cut mid-line. Withheld facts are
-- listed (so the inspector shows they were held back) but cost nothing.
-- Tier 1 is the same on every call for a book and comes first, so a cached
-- prompt prefix survives from scene to scene.
M.TIERS = {
  { n = 1, name = "always", budget = 1500 },
  { n = 2, name = "pinned to this scene", budget = 2500 },
  { n = 3, name = "cast and place", budget = 3000 },
  { n = 4, name = "named in the scene", budget = 1200 },
  { n = 5, name = "one hop of relations", budget = 600 },
  { n = 6, name = "retrieval", budget = 1200 },
}

local function state_line(book, id, t)
  local e = sm.entity(book, id)
  local st = sm.state(book, id, t, { planned = true })
  local bits = {}
  if st.ended then bits[#bits + 1] = "ENDED at t=" .. tostring(st.ended) end
  if st.place then bits[#bits + 1] = "at " .. st.place end
  if #st.items > 0 then bits[#bits + 1] = "holds " .. table.concat(st.items, ", ") end
  local fk = {}
  for k, v in pairs(st.fields) do fk[#fk + 1] = k .. "=" .. v end
  table.sort(fk)
  if #fk > 0 then bits[#bits + 1] = table.concat(fk, ", ") end
  local rel = {}
  for other, r in pairs(st.relations) do
    local fs = {}
    for f, v in pairs(r) do fs[#fs + 1] = f .. " " .. v end
    table.sort(fs)
    rel[#rel + 1] = other .. " " .. table.concat(fs, ", ")
  end
  table.sort(rel)
  if #rel > 0 then bits[#bits + 1] = "towards " .. table.concat(rel, "; ") end
  if e and e.kind == "item" then bits[#bits + 1] = "held by " .. (sm.holder(book, id, t, { planned = true }) or "nobody") end
  if e and e.kind == "place" then
    local here = sm.present(book, id, t, { planned = true })
    if #here > 0 then bits[#bits + 1] = "present: " .. table.concat(here, ", ") end
  end
  return string.format("%s (%s%s): %s", id, e and e.name or id, e and (", " .. e.kind) or "",
    #bits > 0 and table.concat(bits, "; ") or "nothing recorded"), st
end

-- -> { scene=, items = { {tier, label, reason, text, cost, state} }, tiers = { [n] = {used, budget} } } | nil, err
function M.context(book, scene_id, opts)
  opts = opts or {}
  local sc = M.scene(book, scene_id)
  if not sc then return nil, "no scene " .. tostring(scene_id) end
  local t, pos = before(sc), tonumber(sc.pos)
  local items, seen_fact, seen_ent = {}, {}, {}
  local function add(tier, label, reason, text, state)
    items[#items + 1] = { tier = tier, label = label, reason = reason, text = text, state = state }
  end
  local pov = sc.pov
  local pov_knows = {}
  if pov then for _, k in ipairs(sm.known(book, pov, t, { planned = true })) do pov_knows[k.fact] = true end end
  -- a fact the drafter may be shown: canon, in force, not withheld at this
  -- position, and not a secret the POV has yet to learn (that one goes in the
  -- leak guard instead)
  local function fact_ok(f, tier, why)
    if seen_fact[f.id] then return false end
    seen_fact[f.id] = true
    if f.withhold_until and f.withhold_until > pos then
      add(tier, "fact " .. f.id, why, f.body, "withheld until pos " .. tostring(f.withhold_until))
      return false
    end
    if f.visibility == "secret" and pov and not pov_knows[f.id] then return false end
    return true
  end

  -- 1. always: how the book is told and what is true in its world
  for _, r in ipairs(sm.rules(book, "invariant")) do add(1, "invariant " .. r.id, "always: an invariant", "- " .. r.body) end
  for _, r in ipairs(sm.rules(book, "rule")) do add(1, "rule " .. r.id, "always: a world rule", "- " .. r.body) end

  -- 2. pinned: the scene, its beats, and what it plans
  local card = { string.format("Scene %s (chapter %s, pos %s, t %s)%s", sc.id, tostring(sc.chapter), tostring(sc.pos),
    tostring(sc.t), sc.title ~= "" and (": " .. sc.title) or "") }
  if sc.summary ~= "" then card[#card + 1] = sc.summary end
  if pov then card[#card + 1] = "POV: " .. pov end
  if sc.place then card[#card + 1] = "Place: " .. sc.place end
  if sc.goal and sc.goal ~= "" then card[#card + 1] = "Goal: " .. sc.goal end
  add(2, "scene " .. sc.id, "the scene being drafted", table.concat(card, "\n"))
  local beats = M.beats(book, sc.id)
  local text_here = sc.title .. " " .. sc.summary .. " " .. (sc.goal or "")
  for _, b in ipairs(beats) do
    local now = opts.beat and b.id == tostring(opts.beat):upper()
    add(2, "beat " .. b.id, now and "the beat being written" or "a beat of this scene",
      string.format("%s%s [%s] %s", now and "THIS " or "", b.id, b.kind, b.body))
    text_here = text_here .. " " .. b.body
  end
  for _, ev in ipairs(q("SELECT * FROM st_event WHERE book = ? AND scene = ? AND status = 'planned' ORDER BY beat, id", { book, sc.id })) do
    local ds = {}
    for _, d in ipairs(q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { book, ev.id })) do
      ds[#ds + 1] = d.op .. " " .. d.entity .. (d.field and (" " .. d.field .. "=" .. tostring(d.value)) or "")
        .. (d.target and (" " .. d.target) or "")
    end
    add(2, "planned " .. ev.id, "planned in " .. tostring(ev.beat) .. ": cover it, invent no other change",
      string.format("%s: %s [%s]", tostring(ev.beat), ev.summary, table.concat(ds, "; ")))
  end
  for _, k in ipairs(q([[SELECT k.*, f.body AS fact_body FROM st_knows k JOIN st_fact f ON f.book = k.book AND f.id = k.fact
                         WHERE k.book = ? AND k.status = 'planned' AND k.beat IN (SELECT id FROM st_beat WHERE book = ? AND scene = ?)
                         ORDER BY k.beat, k.id]], { book, book, sc.id })) do
    seen_fact[k.fact] = true
    add(2, "learns " .. k.id, "planned in " .. k.beat .. ": this is where they learn it",
      string.format("%s: %s learns %s%s: %s", k.beat, k.holder, k.fact, k.from_entity and (" from " .. k.from_entity) or "", k.fact_body))
  end
  for _, p in ipairs(q([[SELECT * FROM st_promise WHERE book = ? AND (setup IN (SELECT id FROM st_beat WHERE book = ? AND scene = ?)
                         OR id IN (SELECT pays FROM st_beat WHERE book = ? AND scene = ? AND pays IS NOT NULL)) ORDER BY id]],
                       { book, book, sc.id, book, sc.id })) do
    local paid_here = one("SELECT id FROM st_beat WHERE book = ? AND scene = ? AND pays = ?", { book, sc.id, p.id })
    add(2, "promise " .. p.id, paid_here and ("paid off in " .. paid_here.id) or ("set up in " .. tostring(p.setup)),
      string.format("%s [%s] %s", p.id, p.kind, p.body))
  end
  for _, p in ipairs(q([[SELECT * FROM st_promise WHERE book = ? AND status = 'open' AND due_pos IS NOT NULL
                         AND due_pos >= ? AND due_pos <= ? ORDER BY due_pos, id]], { book, pos, pos + 2 })) do
    add(2, "promise " .. p.id, "due by pos " .. tostring(p.due_pos), string.format("%s [%s] %s", p.id, p.kind, p.body))
  end

  -- 3. cast and place as the plan has them when the scene opens
  local related = {}
  for _, who in ipairs(people(sc)) do
    seen_ent[who] = true
    local line, st = state_line(book, who, t)
    add(3, "state " .. who, who == pov and "the POV character" or "in this scene's cast", line)
    for other, r in pairs(st.relations) do
      if not related[other] then related[other] = { via = who, r = r } end
    end
  end
  if sc.place then
    seen_ent[sc.place] = true
    add(3, "state " .. sc.place, "this scene's place", (state_line(book, sc.place, t)))
  end
  for _, who in ipairs(people(sc)) do
    for _, f in ipairs(sm.facts_at(book, t, { subject = who })) do
      if fact_ok(f, 3, "about " .. who) then add(3, "fact " .. f.id, "about " .. who, f.body) end
    end
  end
  if sc.place then
    for _, f in ipairs(sm.facts_at(book, t, { subject = sc.place })) do
      if fact_ok(f, 3, "about " .. sc.place) then add(3, "fact " .. f.id, "about " .. sc.place, f.body) end
    end
  end
  if pov then
    local guard = {}
    for _, f in ipairs(sm.facts_at(book, t, { pos = pos })) do
      if f.visibility == "secret" and not pov_knows[f.id] then guard[#guard + 1] = "- " .. f.id .. " " .. f.body end
    end
    if #guard > 0 then
      add(3, "unknown to " .. pov, "leak guard: secrets " .. pov .. " has not learned by now",
        pov .. " does NOT yet know (never let it slip):\n" .. table.concat(guard, "\n"))
    end
  end

  -- 4. entities the scene's own words name, by any alias
  local ents = q("SELECT * FROM st_entity WHERE book = ? AND status != 'retconned' ORDER BY id", { book })
  for _, e in ipairs(ents) do
    if not seen_ent[e.id] then
      for _, a in ipairs(q("SELECT alias FROM st_alias WHERE book = ? AND entity = ? ORDER BY alias", { book, e.id })) do
        if word_at(text_here, a.alias) then
          seen_ent[e.id] = true
          add(4, "state " .. e.id, "named as '" .. a.alias .. "'", (state_line(book, e.id, t)))
          for _, f in ipairs(sm.facts_at(book, t, { subject = e.id })) do
            if fact_ok(f, 4, "about " .. e.id) then add(4, "fact " .. f.id, "about " .. e.id .. " (named)", f.body) end
          end
          break
        end
      end
    end
  end

  -- 5. one hop: who the cast stand in relation to, by name only
  local others = {}
  for other in pairs(related) do if not seen_ent[other] then others[#others + 1] = other end end
  table.sort(others)
  for _, other in ipairs(others) do
    local r = related[other]
    local fs = {}
    for f, v in pairs(r.r) do fs[#fs + 1] = f .. " " .. v end
    table.sort(fs)
    local e = sm.entity(book, other)
    add(5, "entity " .. other, "related to " .. r.via, string.format("%s (%s): %s towards %s", other,
      e and e.name or other, table.concat(fs, ", "), r.via))
  end

  -- 6. BM25 over facts and past events, for what the tiers above missed
  local hits = sm.search(book, text_here, "fact", "or")
  for _, h in ipairs(hits) do
    local f = sm.fact(book, h.id)
    if f and f.status == "canon" and (not f.valid_from or f.valid_from <= t) and (not f.valid_to or f.valid_to > t) then
      if fact_ok(f, 6, "matched the scene's words") then
        add(6, "fact " .. f.id, string.format("matched the scene's words (bm25 %.2f)", h.rank), f.body)
      end
    end
  end
  for _, h in ipairs(sm.search(book, text_here, "event", "or")) do
    local ev = one("SELECT * FROM st_event WHERE book = ? AND id = ?", { book, h.id })
    if ev and ev.status == "canon" and ev.t <= t and not (ev.secret == 1) then
      add(6, "event " .. ev.id, string.format("matched the scene's words (bm25 %.2f)", h.rank),
        string.format("t=%s %s", tostring(ev.t), ev.summary))
    end
  end

  -- budgets, tier by tier, in the order the items were chosen
  local tiers = {}
  for _, tr in ipairs(M.TIERS) do tiers[tr.n] = { name = tr.name, budget = (opts.budgets or {})[tr.n] or tr.budget, used = 0 } end
  for _, it in ipairs(items) do
    if it.state then
      it.cost = 0
    else
      it.cost = #it.text + 1
      local tr = tiers[it.tier]
      if tr.used + it.cost > tr.budget then
        it.state = "dropped: over the tier's " .. tr.budget .. "-char budget"
      else
        tr.used = tr.used + it.cost
        it.state = "kept"
      end
    end
  end
  return { scene = sc, items = items, tiers = tiers }
end

-- The kept items as packet text, tier order (stable first). skip = { [tier]=true }.
function M.context_text(ctx, skip)
  local out = {}
  for _, it in ipairs(ctx.items) do
    if it.state == "kept" and not (skip and skip[it.tier]) then out[#out + 1] = it.text end
  end
  return table.concat(out, "\n")
end

-- The inspector: every item, its tier, why it is there, its cost, its fate.
function M.inspect(ctx)
  local sc = ctx.scene
  local out = { string.format("Context for %s%s -- chapter %s, pos %s, t %s%s%s", sc.id,
    sc.title ~= "" and (" \"" .. sc.title .. "\"") or "", tostring(sc.chapter), tostring(sc.pos), tostring(sc.t),
    sc.pov and (", POV " .. sc.pov) or "", sc.place and (", at " .. sc.place) or "") }
  local kept, dropped, held, chars = 0, 0, 0, 0
  for _, tr in ipairs(M.TIERS) do
    local ti = ctx.tiers[tr.n]
    local rows = {}
    for _, it in ipairs(ctx.items) do
      if it.tier == tr.n then
        rows[#rows + 1] = string.format("  %-8s %5d  %s -- %s", it.state == "kept" and "kept" or (it.state:match("^dropped") and "DROPPED" or "withheld"),
          it.cost, it.label, it.reason)
        if it.state ~= "kept" then rows[#rows + 1] = "           (" .. it.state .. ")" end
        if it.state == "kept" then kept = kept + 1; chars = chars + it.cost
        elseif it.state:match("^dropped") then dropped = dropped + 1 else held = held + 1 end
      end
    end
    out[#out + 1] = string.format("tier %d %s (%d/%d chars)", tr.n, ti.name, ti.used, ti.budget)
    if #rows == 0 then rows[1] = "  (nothing)" end
    for _, r in ipairs(rows) do out[#out + 1] = r end
  end
  out[#out + 1] = string.format("%d kept (%d chars), %d dropped, %d withheld", kept, chars, dropped, held)
  return table.concat(out, "\n")
end

-- ---- the plan file from the model ---------------------------------------------------------------------
-- The chapter's scenes and beats become plan beats tagged with their ids
-- ([B4]), so drafting (story/draft.lua) can find the scene a beat belongs to
-- and anchor its prose to it. Beats already in the plan are left alone.
function M.plan_chapter(b, n)
  local dr = require("story.draft")
  local scenes = M.scenes(b.name, n)
  if #scenes == 0 then return nil, "chapter " .. n .. " has no scenes (scene add chapter=" .. n .. " ...)" end
  local p = dr.load_plan(b, n)
  local fresh = not p
  -- the chapter's own card, when it has one, names the plan; else its first scene
  local ch = M.chapter(b.name, n)
  if fresh then
    p = dr.parse("")
    p.meta.chapter = tostring(n)
    local title = ch and ch.title ~= "" and ch.title or scenes[1].title
    if title ~= "" then p.meta.title = title end
    if scenes[1].pov then p.meta.pov = scenes[1].pov end
    local card = ch and ch.card ~= "" and ch.card or scenes[1].summary
    if card ~= "" then p.preamble = { "Card: " .. card } end
    if ch and ch.file ~= "" then p.meta.target = ch.file end
  end
  local have = {}
  for _, x in ipairs(p.beats) do if x.ref then have[x.ref] = true end end
  local added = 0
  for _, sc in ipairs(scenes) do
    for _, bt in ipairs(M.beats(b.name, sc.id)) do
      if not have[bt.id] then
        p.beats[#p.beats + 1] = { text = bt.body, ref = bt.id, lines = {}, notes = {} }
        added = added + 1
      end
    end
  end
  local ok, e = dr.save_plan(b, n, p)
  if not ok then return nil, tostring(e) end
  -- a chapter that was only a card is outlined now; one further along stays
  local moved = ""
  if ch and ch.status == "card" then
    M.set_chapter(b.name, { n = n, status = "outlined" }, "plan")
    sm.export(b.name, b.root)
    moved = "; chapter " .. n .. " is outlined"
  end
  return string.format("%s .boggart/plans/ch%02d.md: %d beat%s from %d scene%s%s", fresh and "Wrote" or "Updated", n,
    added, added == 1 and "" or "s", #scenes, #scenes == 1 and "" or "s", moved)
end

-- ---- st_line: the plan's paragraph lines as rows -------------------------------------------------------
function M.lines(book, chapter, beat)
  if beat then
    return q("SELECT * FROM st_line WHERE book = ? AND beat = ? ORDER BY chapter, pb, ord", { book, tostring(beat):upper() })
  end
  return q("SELECT * FROM st_line WHERE book = ? AND chapter = ? ORDER BY pb, ord", { book, math.tointeger(tonumber(chapter)) })
end

-- Rebuild chapter n's st_line rows from its plan (p, else the file) and the
-- anchor store. A paragraph tagged with a plan line belongs to that line; one
-- tagged only with its plan beat ("l:3", the prose did not come back one
-- paragraph per line) belongs to every line of the beat. Writes the mirror
-- only when a row changed. -> rows, changed | nil, err
function M.sync_lines(b, n, p)
  if not (bog and bog.db) then return nil, "store not open" end
  local ok, se = sm.ensure_schema()
  if not ok then return nil, se end
  n = math.tointeger(tonumber(n))
  if not n then return nil, "a chapter number is needed" end
  local dr = require("story.draft")
  p = p or dr.load_plan(b, n)
  local by_line, by_beat = {}, {}
  local target = dr.target_of(b, n, p)
  if sb.read(b.root .. "/" .. target) then
    for _, x in ipairs(require("story.anchor").anchored(b, target) or {}) do
      if x.line then
        local into = x.line:find(".", 1, true) and by_line or by_beat
        into[x.line] = into[x.line] or {}
        table.insert(into[x.line], x.id)
      end
    end
  end
  local rows = {}
  for bi, bt in ipairs(p and p.beats or {}) do
    for li, l in ipairs(bt.lines) do
      local id = l.id or (bi .. "." .. li)
      rows[#rows + 1] = { chapter = n, id = id, pb = bi, ord = li, beat = bt.ref, body = l.text, done = l.done and 1 or 0,
                          anchors = table.concat(by_line[id] or by_beat[tostring(bi)] or {}, ",") }
    end
  end
  local cur = M.lines(b.name, n)
  local changed = #cur ~= #rows
  for k, r in ipairs(rows) do
    local c = cur[k]
    if not changed then
      for _, f in ipairs{ "id", "pb", "ord", "beat", "body", "done", "anchors" } do
        local cv, rv = c[f], r[f]
        if f == "done" or f == "pb" or f == "ord" then cv, rv = tonumber(cv), tonumber(rv) end
        if cv ~= rv then changed = true; break end
      end
    end
  end
  if not changed then return rows, false end
  run("DELETE FROM st_line WHERE book = ? AND chapter = ?", { b.name, n })
  for _, r in ipairs(rows) do
    run("INSERT INTO st_line(book, chapter, id, pb, ord, beat, body, done, anchors) VALUES(?,?,?,?,?,NULLIF(?,''),?,?,?)",
      { b.name, r.chapter, r.id, r.pb, r.ord, r.beat or "", r.body, r.done, r.anchors })
  end
  sm.export(b.name, b.root)
  return rows, true
end

-- What is wrong with a chapter's lines as rows: a line marked done that no
-- paragraph is anchored to (its prose was cut, or written outside the plan),
-- and a paragraph anchored to a line the plan no longer has.
function M.line_problems(b, n)
  local out, have = {}, {}
  local rows = M.lines(b.name, n)
  for _, r in ipairs(rows) do
    have[r.id] = true; have[tostring(r.pb)] = true
    if tonumber(r.done) == 1 and (r.anchors or "") == "" then
      out[#out + 1] = "line " .. r.id .. " is marked done but no paragraph is anchored to it"
    end
  end
  local dr = require("story.draft")
  local target = dr.target_of(b, n, dr.load_plan(b, n))
  if #rows > 0 and sb.read(b.root .. "/" .. target) then
    for _, x in ipairs(require("story.anchor").anchored(b, target) or {}) do
      if x.line and not have[x.line] then
        out[#out + 1] = "paragraph " .. x.id .. " is anchored to plan line " .. x.line .. ", which the plan no longer has"
      end
    end
  end
  return out
end

-- One st_line row as the line commands and scene get show it.
local function line_row(r)
  local mark = tonumber(r.done) == 1 and "done" or "todo"
  return string.format("  %-6s %-5s %-4s %s%s", r.id, r.beat or "", mark, r.body,
    (r.anchors or "") ~= "" and ("  <- " .. r.anchors) or "")
end

-- The scene a plan beat's [Bn] belongs to, for the drafting packet.
function M.scene_of_beat(book, ref)
  local bt = M.beat(book, ref)
  return bt and bt.scene
end

-- ---- nouns ----------------------------------------------------------------------------------------------
local function verdict(errs, warns)
  local out = {}
  for _, e in ipairs(errs) do out[#out + 1] = "  REFUSED: " .. e end
  for _, w in ipairs(warns) do out[#out + 1] = "  warning: " .. w end
  return table.concat(out, "\n")
end

local function scene_add(a)
  local b, e = open(a); if not b then return E(e) end
  local s = { chapter = a.chapter or a.n, pos = a.pos, t = a.t, title = a.title, summary = a.summary or a.text,
              pov = a.pov, place = a.place, cast = a.cast, goal = a.goal, source = a.source, force = a.force == true }
  local r, errs = M.check_scene(b.name, s)
  if #errs > 0 and not s.force then
    return E("scene refused at plan time:\n" .. verdict(errs, {}) .. "\n(fix the plan, or force=true for a deliberate break)")
  end
  s.cast = r.cast
  return sw.write(b, a, "scene", "add", s, string.format("scene ch%s%s: %s", tostring(s.chapter),
    s.title and (" \"" .. s.title .. "\"") or "", tostring(s.summary or "")))
end

local function beat_add(a)
  local b, e = open(a); if not b then return E(e) end
  local p = { scene = tostring(a.scene or ""):upper(), text = a.text or a.body, kind = a.kind, importance = a.importance,
              deltas = sm.split_deltas(a.deltas), learns = list_of(a.learns), promise = a.promise,
              promise_kind = a.promise_kind, pays = a.pays, threads = list_of(a.threads or a.thread),
              source = a.source, force = a.force == true }
  local r, errs, warns = M.check_beat(b.name, p)
  if not r then return E(errs[1]) end
  if #errs > 0 and not p.force then
    return E("beat refused at plan time:\n" .. verdict(errs, warns) .. "\n(fix the plan, or force=true for a deliberate break)")
  end
  return sw.write(b, a, "beat", "add", p, string.format("%s beat: %s%s", p.scene, tostring(p.text),
    #p.deltas > 0 and (" [" .. table.concat(p.deltas, "; ") .. "]") or ""))
end

local function scene_line(sc)
  return string.format("%s  ch%s pos %s t %s%s%s%s", sc.id, tostring(sc.chapter), tostring(sc.pos), tostring(sc.t),
    sc.title ~= "" and ("  \"" .. sc.title .. "\"") or "", sc.pov and ("  POV " .. sc.pov) or "", sc.place and ("  at " .. sc.place) or "")
end

local function scene_list(a)
  local b, e = open(a); if not b then return E(e) end
  local rows = M.scenes(b.name, tonumber(a.chapter or a.n))
  if #rows == 0 then return "No scenes." end
  local out = {}
  for _, sc in ipairs(rows) do
    out[#out + 1] = scene_line(sc)
    for _, bt in ipairs(M.beats(b.name, sc.id)) do out[#out + 1] = string.format("    %s [%s] %s", bt.id, bt.kind, bt.body) end
  end
  return table.concat(out, "\n")
end

local function scene_get(a)
  local b, e = open(a); if not b then return E(e) end
  local sc = M.scene(b.name, a.id or a.scene)
  if not sc then return E("no scene " .. tostring(a.id or a.scene)) end
  M.sync_lines(b, sc.chapter)
  local out = { scene_line(sc) }
  if sc.summary ~= "" then out[#out + 1] = sc.summary end
  local cast = cast_of(sc)
  if #cast > 0 then out[#out + 1] = "cast: " .. table.concat(cast, ", ") end
  if sc.goal ~= "" then out[#out + 1] = "goal: " .. sc.goal end
  for _, bt in ipairs(M.beats(b.name, sc.id)) do
    out[#out + 1] = string.format("  %s [%s] %s%s", bt.id, bt.kind, bt.body, bt.pays and ("  (pays " .. bt.pays .. ")") or "")
    for _, ev in ipairs(q("SELECT * FROM st_event WHERE book = ? AND beat = ? ORDER BY id", { b.name, bt.id })) do
      local ds = {}
      for _, d in ipairs(q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { b.name, ev.id })) do
        ds[#ds + 1] = d.op .. " " .. d.entity .. (d.field and (" " .. d.field .. "=" .. tostring(d.value)) or "") .. (d.target and (" " .. d.target) or "")
      end
      out[#out + 1] = "      " .. ev.status .. " " .. ev.id .. ": " .. table.concat(ds, "; ")
    end
    for _, k in ipairs(q("SELECT * FROM st_knows WHERE book = ? AND beat = ? ORDER BY id", { b.name, bt.id })) do
      out[#out + 1] = string.format("      %s %s: %s learns %s%s", k.status, k.id, k.holder, k.fact, k.from_entity and (" from " .. k.from_entity) or "")
    end
    for _, p in ipairs(q("SELECT * FROM st_promise WHERE book = ? AND setup = ? ORDER BY id", { b.name, bt.id })) do
      out[#out + 1] = string.format("      sets up %s [%s] %s", p.id, p.kind, p.body)
    end
    for _, r in ipairs(M.lines(b.name, nil, bt.id)) do out[#out + 1] = "    " .. line_row(r) end
  end
  return table.concat(out, "\n")
end

local function context_show(a)
  local b, e = open(a); if not b then return E(e) end
  local id = a.scene or a.id
  if not id and a.beat then id = M.scene_of_beat(b.name, a.beat) end
  if not id then return E("context needs scene= (or beat=)") end
  local budgets
  if a.budget then budgets = {}; for _, tr in ipairs(M.TIERS) do budgets[tr.n] = tonumber(a.budget) end end
  local ctx, ce = M.context(b.name, id, { beat = a.beat, budgets = budgets })
  if not ctx then return E(ce) end
  local out = M.inspect(ctx)
  if a.text == true or a.show == "text" then out = out .. "\n\n--- what the drafter sees ---\n" .. M.context_text(ctx) end
  return out
end

local function scene_plan(a)
  local b, e = open(a); if not b then return E(e) end
  local n = tonumber(a.chapter or a.n)
  if not n then return E("scene plan needs chapter=") end
  local res, pe = M.plan_chapter(b, n)
  if not res then return E(pe) end
  return res
end

-- ---- line: prose anchors back to plan lines and beats -----------------------------------------------------
local function chapter_text(b, n)
  local dr = require("story.draft")
  local p = dr.load_plan(b, n)
  local target = dr.target_of(b, n, p)
  return sb.read(b.root .. "/" .. target), target, p
end

-- Both read the anchor store (story/anchor.lua): a paragraph keeps its plan
-- line and beat there even after an edit rewrote it without the inline tag.
-- list shows the anchored paragraphs, then the plan's lines as st_line rows
-- (refreshed first: the plan file may have been edited by hand) with what is
-- written of each and anything that does not add up.
local function line_list(a)
  local b, e = open(a); if not b then return E(e) end
  local n = tonumber(a.chapter or a.n)
  if not n then return E("line list needs n= (a chapter)") end
  M.sync_lines(b, n)
  local _, target = chapter_text(b, n)
  local paras = require("story.anchor").anchored(b, target)
  local rows = M.lines(b.name, n)
  if not paras and #rows == 0 then return E("no chapter file " .. target .. " and no plan lines for chapter " .. n) end
  local out = {}
  if paras then
    out[1] = target .. ":"
    for _, x in ipairs(paras) do
      if x.line then
        local t = x.text:gsub("%s+", " ")
        out[#out + 1] = string.format("  %-6s %-5s %s  (%s)", x.line, x.beat or "", #t > 80 and (t:sub(1, 77) .. "...") or t, x.id)
      end
    end
    if #out == 1 then out = { "No anchored paragraphs in " .. target .. "." } end
  end
  if #rows > 0 then
    local done = 0
    out[#out + 1] = "Plan lines:"
    for _, r in ipairs(rows) do
      out[#out + 1] = line_row(r)
      if tonumber(r.done) == 1 then done = done + 1 end
    end
    out[#out + 1] = string.format("%d of %d line%s done", done, #rows, #rows == 1 and "" or "s")
    for _, pr in ipairs(M.line_problems(b, n)) do out[#out + 1] = "  warning: " .. pr end
  end
  return table.concat(out, "\n")
end

-- One plan line (or beat) and the paragraphs written from it.
local function line_get(a)
  local b, e = open(a); if not b then return E(e) end
  local n = tonumber(a.chapter or a.n)
  local id = a.id and tostring(a.id)
  if not n or not id then return E("line get needs n= (a chapter) and id= (a plan line like 3.2, or a beat like 3)") end
  local _, target, p = chapter_text(b, n)
  local paras = require("story.anchor").anchored(b, target)
  if not paras then return E("no chapter file " .. target) end
  local out = {}
  if p then
    for _, bt in ipairs(p.beats) do
      if bt.id == id then out[#out + 1] = "beat " .. bt.id .. ": " .. bt.text .. (bt.ref and (" [" .. bt.ref .. "]") or "") end
      for _, l in ipairs(bt.lines) do if l.id == id then out[#out + 1] = "line " .. l.id .. ": " .. l.text end end
    end
  end
  M.sync_lines(b, n, p)
  local row = one("SELECT * FROM st_line WHERE book = ? AND chapter = ? AND id = ?", { b.name, math.tointeger(n), id })
  if row then
    out[#out + 1] = string.format("%s; written as %s", tonumber(row.done) == 1 and "done" or "not yet written",
      (row.anchors or "") ~= "" and row.anchors or "nothing")
  end
  local hits = 0
  for k, x in ipairs(paras) do
    if x.line and (x.line == id or x.line:match("^(%d+)") == id) then
      hits = hits + 1
      if x.beat then
        local bt = M.beat(b.name, x.beat)
        if bt and hits == 1 then out[#out + 1] = "model beat " .. bt.id .. " (scene " .. bt.scene .. "): " .. bt.body end
      end
      out[#out + 1] = string.format("[%s paragraph %d, anchor %s, plan %s]\n%s", target, k, x.id, x.line, x.text)
    end
  end
  if hits == 0 then out[#out + 1] = "No paragraph in " .. target .. " is anchored to " .. id .. "." end
  return table.concat(out, "\n")
end

local function thread_add(a)
  local b, e = open(a); if not b then return E(e) end
  local t = { title = a.title or a.name, kind = a.kind, body = a.body or a.text, pos = a.pos, source = a.source,
              owner = a.owner, conflict = a.conflict, stakes = a.stakes }
  if not t.title then return E("thread add needs title=") end
  for _, th in ipairs(M.threads(b.name)) do
    if sm.norm(th.title) == sm.norm(t.title) then return E("'" .. t.title .. "' is already thread " .. th.id) end
  end
  -- refuse a bad owner now, not when the proposal is accepted
  local owner, oe = M.thread_owner(b.name, t.owner)
  if oe then return E(oe) end
  t.owner = owner
  return sw.write(b, a, "thread", "add", t, string.format("thread [%s] %s", t.kind or "plot", t.title))
end

local function thread_close(a)
  local b, e = open(a); if not b then return E(e) end
  local th = M.thread(b.name, a.id or a.thread)
  if not th then return E("no thread " .. tostring(a.id or a.thread)) end
  return sw.write(b, a, "thread", "close", { id = th.id, pos = a.pos }, "close " .. th.id .. " \"" .. th.title .. "\"")
end

local function thread_line(book, th)
  local bs = M.thread_beats(book, th.id)
  return string.format("%s [%s, %s] %s  -- %d beat%s%s", th.id, th.kind, th.status, th.title, #bs, #bs == 1 and "" or "s",
    th.status == "closed" and (", closed at pos " .. tostring(th.closed_pos)) or
    (#bs > 0 and (", last " .. bs[#bs].id .. " at pos " .. tostring(bs[#bs].pos)) or ""))
end

local function thread_list(a)
  local b, e = open(a); if not b then return E(e) end
  local rows = M.threads(b.name, a.status)
  if #rows == 0 then return "No threads." end
  local out = {}
  for _, th in ipairs(rows) do out[#out + 1] = thread_line(b.name, th) end
  return table.concat(out, "\n")
end

local function thread_get(a)
  local b, e = open(a); if not b then return E(e) end
  local th = M.thread(b.name, a.id or a.thread)
  if not th then return E("no thread " .. tostring(a.id or a.thread)) end
  local out = { thread_line(b.name, th) }
  if th.body ~= "" then out[#out + 1] = th.body end
  if th.owner then out[#out + 1] = "owner: " .. th.owner end
  if th.conflict then out[#out + 1] = "conflict: " .. th.conflict end
  if th.stakes then out[#out + 1] = "stakes: " .. th.stakes end
  for _, bt in ipairs(M.thread_beats(b.name, th.id)) do
    out[#out + 1] = string.format("  ch%s pos %s  %s (%s) [%s] %s: %s", tostring(bt.chapter), tostring(bt.pos), bt.id, bt.scene,
      bt.kind, bt.effect, bt.body)
  end
  for _, p in ipairs(q("SELECT * FROM st_promise WHERE book = ? AND thread = ? ORDER BY id", { b.name, th.id })) do
    out[#out + 1] = string.format("  promise %s [%s, %s] %s", p.id, p.kind, p.status, p.body)
  end
  return table.concat(out, "\n")
end

-- chapter card n= [title= card= summary= status= file=]: make or update the
-- chapter's row. Past "outlined" the chapter's prose file must exist: a
-- chapter is not drafted until there is a draft.
local function chapter_card(a)
  local b, e = open(a); if not b then return E(e) end
  local n = math.tointeger(tonumber(a.n or a.chapter))
  if not n then return E("chapter card needs n= (a chapter number)") end
  local c = { n = n, title = a.title, card = a.card, summary = a.summary, status = a.status, file = a.file or a.path,
              source = a.source, force = a.force == true }
  local dr = require("story.draft")
  local p = dr.load_plan(b, n)
  c.has_plan = p ~= nil and #p.beats > 0
  local r, errs = M.check_chapter(b.name, c)
  if not r then return E(errs[1]) end
  local rank = M.CHAPTER_STATUS[r.status]
  if rank and rank >= M.CHAPTER_STATUS.drafted then
    local target = (r.file ~= nil and r.file ~= "") and r.file or dr.target_of(b, n, p)
    local text = sb.read(b.root .. "/" .. target)
    if not (text and text:match("%S")) then
      errs[#errs + 1] = "chapter " .. n .. " cannot be " .. r.status .. ": no prose in " .. target
    end
  end
  if #errs > 0 and not c.force then
    return E("chapter refused:\n" .. verdict(errs, {}) .. "\n(fix it, or force=true for a deliberate break)")
  end
  -- the checks are done; the apply re-runs only the model's half
  c.has_plan, c.force = c.has_plan or nil, c.force or (#errs > 0) or nil
  return sw.write(b, a, "chapter", "card", c, string.format("chapter %d%s%s", n,
    r.title and r.title ~= "" and (" \"" .. r.title .. "\"") or "", " [" .. r.status .. "]"))
end

local function chapter_line(book, ch)
  local scenes = M.scenes(book, ch.ord)
  return string.format("%3d  [%-8s] %s%s  -- %d scene%s%s", ch.ord, ch.status, ch.title ~= "" and ch.title or "(untitled)",
    ch.card ~= "" and (": " .. ch.card) or "", #scenes, #scenes == 1 and "" or "s",
    ch.file ~= "" and ("  -> " .. ch.file) or "")
end

local function chapter_cards(a)
  local b, e = open(a); if not b then return E(e) end
  local rows = M.chapters(b.name)
  if #rows == 0 then return "No chapter cards (chapter card n= title= card=)." end
  local out, by = {}, {}
  for _, ch in ipairs(rows) do
    out[#out + 1] = chapter_line(b.name, ch)
    by[ch.status] = (by[ch.status] or 0) + 1
  end
  local tally = {}
  for _, st in ipairs(M.CHAPTER_STATUS_ORDER) do if by[st] then tally[#tally + 1] = by[st] .. " " .. st end end
  out[#out + 1] = string.format("%d chapter%s: %s", #rows, #rows == 1 and "" or "s", table.concat(tally, ", "))
  return table.concat(out, "\n")
end

M.ACTIONS = {
  -- merged into the book's own chapter noun (list/get/progress read the files)
  chapter = { card = chapter_card, cards = chapter_cards },
  thread = { add = thread_add, list = thread_list, get = thread_get, close = thread_close },
  scene = { add = scene_add, list = scene_list, get = scene_get, plan = scene_plan, context = context_show },
  beat = { add = beat_add, list = scene_list },
  context = { show = context_show },
  line = { list = line_list, get = line_get },
}
M.DEFAULT = { scene = "list", beat = "list", context = "show", line = "list", thread = "list" }

M.DESCRIPTION = "STRUCTURE (checked against the world while it is still a plan): scene add (chapter=, title=, "
  .. "summary=, pov=, place=, cast=\"a, b\", t= story time, pos= narrative order, goal=)|list (chapter=)|get (id=)|"
  .. "plan (chapter=: write the chapter's plan file from its scenes and beats); beat add (scene=, text= one line, "
  .. "kind=hook|inciting|setup|midpoint|crisis|climax|revelation|reversal|decision|transition|..., deltas=\"move X to Y; "
  .. "X acquires Y; end X\", learns=\"X learns F1 from Y; reader learns F2\", promise= text it sets up, pays=P1, "
  .. "threads=T1,T2:complicates it advances, each with an optional effect establishes|advances|complicates|escalates|"
  .. "reveals|reverses|resolves); thread add (title=, kind=plot|subplot|arc|mystery|romance|theme, body=, pos= where it "
  .. "opens, owner= the character whose line it is, conflict=, stakes=)|list|get (id=: its beats in order)|close (id=, pos=: where it resolves; later beats on it are refused). "
  .. "A scene or beat that contradicts the world as of that point (a character who has ended, an item someone else "
  .. "holds, one person in two places, telling a fact the teller does not know, a payoff before its setup) is "
  .. "REFUSED with the reason. context show (scene= or beat=): what a drafter is given for the scene, tier by tier, "
  .. "with why each item is there and what it costs. line list|get (n= chapter, id=3.2): the paragraphs written from "
  .. "a plan line, by their prose anchors, and each plan line with whether it is written (a line marked done with no "
  .. "paragraph anchored to it is a warning). chapter card (n=, title=, card= one line, summary=, status=card|outlined|"
  .. "drafted|revised|done, file=): the chapter's row; outlined needs scenes or a plan, drafted and later need its prose, "
  .. "and a done chapter refuses new scenes|cards (every chapter row and where it stands)."

M.PROPS = {
  chapter = { type = "integer", description = "scene: the chapter it belongs to" },
  status = { type = "string", description = "a status (a list filter, or chapter card: card|outlined|drafted|revised|done)" },
  scene = { type = "string", description = "beat/context: a scene id like S2" },
  beat = { type = "string", description = "context: a beat id like B4" },
  pov = { type = "string" }, place = { type = "string" },
  cast = { type = "string", description = "scene: comma-separated people present" },
  goal = { type = "string" }, learns = { type = "string", description = "beat: X learns F1 [from Y]; ..." },
  promise = { type = "string", description = "beat: a promise/question this beat sets up" },
  promise_kind = { type = "string" }, pays = { type = "string", description = "beat: a promise id this beat pays off" },
  force = { type = "boolean", description = "let a deliberate break through a plan-time check" },
  threads = { type = "string", description = "beat: comma-separated thread ids it advances, each with an optional effect (T1,T2:complicates)" },
  owner = { type = "string", description = "thread: the character whose line it is" },
  conflict = { type = "string", description = "thread: what stands in the way" },
  stakes = { type = "string", description = "thread: what is lost if it fails" },
}

return M
