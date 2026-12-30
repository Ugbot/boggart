-- story/lengthen.lua -- "make chapter 3 longer" (docs/story-model.md, "Edit
-- and lengthen"): a plan of where a chapter grows and with what, then each
-- passage written, checked and reviewed as an ordinary span edit.
--
--   lengthen plan n=3 [target=4000 | add=800 | by=30%] [text="more of Bram"]
--   lengthen run  n=3 [items=1,3] [max_calls=20]    write what is still to write
--   lengthen show n=3                               how far it got
--   lengthen keep n=3 [items=1,3]                   the author takes them
--   lengthen drop n=3 items=2                       ... or does not
--   lengthen check n=3                              read the added passages back
--
-- There is no second way to change a chapter here. A passage is
-- `edit run op=lengthen` (story/edit.lua): new paragraphs after a paragraph
-- that stays as it is, held to the book's rules, the POV's knowledge and
-- canon, pending until the author applies it. Keeping one is `edit apply`,
-- dropping one `edit discard`, and either may be done there instead.
--
-- A chapter grows by beats, not by padding. Each passage adds one beat to a
-- scene of the story model (or lines to a beat of the plan file, for a chapter
-- with no scenes), checked against the plan like `beat add` before it is
-- shown. A planned beat changes nothing in the world: it has no deltas.
--
-- Nothing is written before a yes. The plan says what it costs first; the
-- model's `run` is refused until a person has said yes to it: a message that
-- reads as one, right after the model named the plan to them. A person's own
-- /story lengthen run is that yes.
--
-- <book>/.boggart/story/lengthen.json keeps the last plan of each chapter.
-- Where each passage stands is read from the edits themselves (tagged with the
-- plan and the passage), so a run that was stopped, crashed or ran out of
-- calls goes on from there, and an edit applied elsewhere counts.
local sb = require("story.book")
local si = require("story.index")
local sm = require("story.model")
local st = require("story.structure")
local an = require("story.anchor")
local ed = require("story.edit")
local ex = require("story.extract")
local dec = require("story.decode")
local json = require("json")
local M = {}

M.GROW = 0.25              -- how much longer when nobody says
M.MAX_ITEMS = 16           -- passages in one plan
M.WORDS = { min = 60, max = 500 }   -- in one passage: a reply has to hold it
M.MAX_LINES = 6            -- paragraphs in one passage
M.LINE_WORDS = 200         -- in one paragraph
M.MAX_CHAPTER = 25000      -- words a plan is made from
M.CHECKS = 8               -- small checks for each part of the result read back
M.SHOW_WORDS = 1500        -- a run that wrote more points at the edits instead

local function E(m) return "Error: " .. m end
local function words(s) return sb.word_count(s or "") end
local function plural(n, s) return n .. " " .. s .. (n == 1 and "" or "s") end

-- ---- the plans ---------------------------------------------------------------------------------------------
local function state_path(b) return b.root .. "/.boggart/story/lengthen.json" end

local function load_state(b)
  local ok, v = pcall(json.decode, sb.read(state_path(b)) or "")
  if ok and type(v) == "table" then v.plans = v.plans or {}; v.next = v.next or 1; return v end
  return { next = 1, plans = {} }
end

local function save_state(b, s)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local tmp = state_path(b) .. ".tmp"
  local f = assert(io.open(tmp, "wb"))
  f:write(json.encode(s), "\n")
  f:close()
  assert(os.rename(tmp, state_path(b)))
end

-- -> book, chapter number, its file | nil, err
local function open(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  local n = math.tointeger(tonumber(a.n))
  if not n then return nil, "which chapter? n=3" end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  local path, pe = ed.resolve_path(b, { n = n })
  if not path then return nil, pe end
  return b, n, path
end

local function open_plan(a)
  local b, n, path = open(a)
  if not b then return nil, n end
  local s = load_state(b)
  local plan = s.plans[tostring(n)]
  if not plan then
    return nil, string.format("chapter %d has no plan to lengthen it: story lengthen plan n=%d [target=|add=|by=]", n, n)
  end
  if plan.path ~= path then
    return nil, string.format("the plan is for %s, and chapter %d is now %s: plan it again", plan.path, n, path)
  end
  return b, plan, s
end

local function chapter_words(b, path)
  return words(sb.drop_sections(sb.read(an.full(b, path)) or "", b.m.drop_sections))
end

-- "1,3-4", 3 or { 1, 3 } -> set, or nil for none given | nil, err
local function pick_items(plan, spec)
  if spec == nil or spec == "" then return nil end
  if type(spec) == "table" then spec = table.concat(spec, ",") end
  local set = {}
  for part in tostring(spec):gmatch("[^,%s]+") do
    local lo, hi = part:match("^(%d+)%-(%d+)$")
    lo = math.tointeger(tonumber(lo or part))
    hi = math.tointeger(tonumber(hi or part))
    if not lo or not hi or not plan.items[lo] or not plan.items[hi] or hi < lo then
      return nil, string.format("no passage %s in this plan (1-%d)", part, #plan.items)
    end
    for k = lo, hi do set[k] = true end
  end
  if not next(set) then return nil end
  return set
end

-- Where each passage stands: its last edit's status, "to write" without one.
-- -> list in plan order of { item=, k=, state=, edit=, words= }
local function standing(b, plan)
  local last = {}
  for _, r in ipairs(ed.edits(b)) do
    local t = r.lengthen
    if type(t) == "table" and t.plan == plan.id then last[t.item] = r end
  end
  local out = {}
  for k, it in ipairs(plan.items) do
    local r = last[k]
    local state = r and r.status or "to write"
    if state == "discarded" or (it.dropped and state ~= "pending" and state ~= "applied") then state = "dropped" end
    out[k] = { item = it, k = k, state = state, edit = r,
      words = r and (state == "pending" or state == "applied") and words(table.concat(r.after or {}, "\n\n")) or it.words }
  end
  return out
end

-- ---- the yes -------------------------------------------------------------------------------------------------
-- The text of one message; "" for one that only carries tool calls or results.
local function said(m)
  if type(m) ~= "table" then return "" end
  if type(m.content) == "string" then return m.content end
  local parts = {}
  for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
    if type(b) == "table" and b.type == "text" then parts[#parts + 1] = tostring(b.text or "") end
  end
  return table.concat(parts, " ")
end

-- What a person last said in the conversation this call belongs to, its text,
-- and what the model said to them just before it ("" when nothing, or when
-- they spoke twice). A spawned agent's user messages come from another agent,
-- and a shell has none: nil.
local function person()
  local sess = bog.active_session and bog.active_session() or bog.session
  local id = bog.sched and bog.sched.current and bog.sched.current()
  local rec = id and bog.thread and bog.thread.live_recs and bog.thread.live_recs[id]
  if rec and not rec.root and rec.session ~= sess then return nil end
  local i, text = require("toolsearch").last_user(sess)
  if i == 0 then return nil end
  -- a compacted conversation opens with a summary that repeats the request
  text = require("api").compaction_request(text)
  if not text then return nil end
  local before = ""
  for k = i - 1, 1, -1 do
    local m = sess.messages[k]
    local t = said(m)
    if t:find("%S") then before = m.role == "assistant" and t or ""; break end
  end
  return { s = tostring(sess.id or ""), i = i, h = an.hash(text:sub(1, 400)), q = an.hash(before) }, text, before
end

local function set(s) local t = {}; for w in s:gmatch("%S+") do t[w] = true end return t end
local YES = set("y yes yeah yep yup ok okay k sure go do start run write proceed continue begin carry agree agreed approve "
  .. "approved lgtm absolutely definitely certainly oui si sí sim ja da tak 👍 ✅")
-- "fine" and "good" are here and not above: "it is fine", "I'm good" can be a no
local BESIDE = set("a ahead all and bitte both chapter course fine for good great i it item items just lengthen lets looks me n of "
  .. "on only passage passages perfect plan please sounds story thank thanks that the them then these this those to with you")

-- Does this message say yes to the plan, and nothing else? Every word has to be
-- one a plain yes is made of, so "ok, first fix the title" is not one. The
-- plan's id alone is a yes in any language.
local function is_yes(text, plan)
  if #text > 400 or text:find("?", 1, true) then return false end
  local low = text:gsub("’", "'"):lower():gsub("'", ""):gsub("[%p%c]", " ")
  local yes, last = false, nil
  for w in low:gmatch("%S+") do
    local num = tonumber(w:match("^%d+$"))
    if num then
      if (last == "chapter" or last == "n") and num ~= plan.n then return false end
    elseif w == plan.id:lower() or YES[w] or (w == "good" and (last == "sounds" or last == "looks")) then yes = true
    elseif not BESIDE[w] then return false end
    last = w
  end
  return yes
end

-- unanswered(plan) -> nil when the person's last message is a yes to this plan,
-- else why it is not
local function unanswered(plan, now, text, before)
  local a = type(plan.asked) == "table" and plan.asked or {}
  -- the message the plan was made under came before it
  if a.s == now.s and a.h == now.h and now.i <= (tonumber(a.i) or 0) and (a.q == nil or a.q == now.q) then
    return "the author has not answered yet"
  end
  if not before:find("%f[%w]" .. plan.id .. "%f[%W]") then
    return "the author was not asked about plan " .. plan.id .. " just before they last spoke"
  end
  if not is_yes(text, plan) then return "the author's last message is not a yes to plan " .. plan.id end
end

-- ---- the chapter, as the planner sees it -----------------------------------------------------------------------
-- -> { paras, by_id, scenes, by_scene, plan } ; a paragraph that nothing can
-- be added after carries why= (a scene break, or not manuscript)
local function chapter_view(b, n, path)
  local paras, err = an.anchored(b, path)
  if not paras then return nil, err end
  local body = sb.drop_sections(sb.read(an.full(b, path)) or "", b.m.drop_sections)
  local _, nl = body:gsub("\n", "")
  local v = { paras = paras, by_id = {}, scenes = st.scenes(b.name, n), by_scene = {},
              plan = require("story.draft").load_plan(b, n) }
  for _, sc in ipairs(v.scenes) do v.by_scene[sc.id] = sc end
  local at = #v.scenes == 1 and v.scenes[1].id or nil
  for _, p in ipairs(paras) do
    v.by_id[p.id] = p
    if p.first > nl + 1 then p.why = "is not part of the manuscript"
    elseif sb.is_break(p.text) then p.why = "is a scene break" end
    local own = p.beat and st.scene_of_beat(b.name, p.beat)
    if own and v.by_scene[own] then at = own end
    p.scene = at
  end
  return v
end

local function short(s, n)
  s = tostring(s or ""):gsub("%s+", " ")
  if #s <= n then return s end
  local cut = n - 3
  -- not in the middle of a character
  while cut > 0 and s:byte(cut + 1) and s:byte(cut + 1) >= 0x80 and s:byte(cut + 1) < 0xC0 do cut = cut - 1 end
  return s:sub(1, cut) .. "..."
end

-- One line of a reply: no line breaks or control bytes, no list mark, and no
-- trailing [B4], which the plan file would read as a beat's id.
local function one_line(s, n)
  if type(s) ~= "string" and type(s) ~= "number" then return "" end
  s = tostring(s):gsub("%c+", " "):gsub("^%s*[%-%*]%s+", ""):gsub("%s*%[B%d+%]%s*$", "")
  return short((s:gsub("^%s+", ""):gsub("%s+$", "")), n or 400)
end

M.SYSTEM = "You are the structural editor of a novel in progress. You plan where a chapter should grow and what is "
  .. "added there. You do not write the prose."

function M.prompt(b, v, o)
  local out = { string.format("## Task\nChapter %d has %d words. The author wants about %d: %d more. Say where it should "
    .. "grow, and with what.\n"
    .. "- Every addition is a beat: something is tried, noticed, refused, decided, said that was being held back, or a "
    .. "thread moves. If taking it out again would lose nothing, it is padding: leave it out.\n"
    .. "- No recaps, no second telling of what is already there, no weather or scenery for its own sake.\n"
    .. "- The world stays as it is: nobody gains, loses, goes, dies or learns anything a later chapter would have to "
    .. "know about. Use the people, places and things the book has.\n"
    .. "- Each addition goes straight after one paragraph, named by its id, and must lead into what follows it.\n"
    .. "- %d to %d words each, one line per paragraph, at most %d paragraphs. At most %d additions, each after a "
    .. "different paragraph.", o.n, o.now, o.target, o.target - o.now, M.WORDS.min, M.WORDS.max, M.MAX_LINES, M.MAX_ITEMS) }
  if o.wish ~= "" then out[#out + 1] = "## What the author asks for\n" .. o.wish end

  local rows = {}
  for _, sc in ipairs(v.scenes) do
    rows[#rows + 1] = string.format("%s %s%s%s", sc.id, sc.title ~= "" and sc.title or short(sc.summary, 120),
      (sc.pov or "") ~= "" and (", told by " .. sc.pov) or "", (sc.goal or "") ~= "" and (", goal: " .. sc.goal) or "")
    for _, bt in ipairs(st.beats(b.name, sc.id)) do
      rows[#rows + 1] = string.format("  %s [%s] %s", bt.id, bt.kind, short(bt.body, 200))
    end
    local ent = (sc.pov or "") ~= "" and sm.resolve1(b.name, sc.pov)
    for k, f in ipairs(ent and sm.unknown(b.name, ent.id, tonumber(sc.t)) or {}) do
      if k > 20 then break end
      rows[#rows + 1] = string.format("  %s does NOT know yet: %s", ent.name, f.body)
    end
  end
  if #rows == 0 and v.plan then
    for _, bt in ipairs(v.plan.beats) do rows[#rows + 1] = bt.id .. ". " .. bt.text end
  end
  if #rows > 0 then out[#out + 1] = "## Scenes and beats\n" .. table.concat(rows, "\n") end

  rows = {}
  for _, th in ipairs(st.threads(b.name, "open")) do
    if #rows >= 20 then break end
    rows[#rows + 1] = string.format("%s [%s] %s%s", th.id, th.kind, th.title,
      (th.conflict or "") ~= "" and (": " .. short(th.conflict, 160)) or "")
  end
  if #rows > 0 then
    out[#out + 1] = "## Open threads (an addition may move one: T1:complicates; effects: "
      .. table.concat(st.THREAD_EFFECT_ORDER, ", ") .. ")\n" .. table.concat(rows, "\n")
  end
  rows = {}
  for _, r in ipairs(sm.rules(b.name)) do rows[#rows + 1] = "- " .. r.kind .. ": " .. r.body end
  if #rows > 0 then out[#out + 1] = "## Rules of the book\n" .. table.concat(rows, "\n") end

  rows = {}
  for _, p in ipairs(v.paras) do
    if not p.why then rows[#rows + 1] = "[" .. p.id .. (p.scene and (" " .. p.scene) or "") .. "] " .. p.text
    elseif p.why:find("break", 1, true) then rows[#rows + 1] = "* * *" end
  end
  out[#out + 1] = "## The chapter\n" .. table.concat(rows, "\n\n")

  local kinds = {}
  for k in pairs(st.BEAT_KINDS) do kinds[#kinds + 1] = k end
  table.sort(kinds)
  out[#out + 1] = "## Answer\nOne JSON object per line for each addition, nothing else:\n"
    .. '{"after":"A7","kind":"decision","beat":"the beat, in one sentence","threads":"T1:complicates, or empty",'
    .. '"lines":["what the first new paragraph does","the second"],"words":180,"why":"what the chapter gains"}\n'
    .. "kind is one of: " .. table.concat(kinds, ", ") .. "."
  return table.concat(out, "\n\n")
end

-- One addition of the reply, checked. -> item | nil, why it cannot be used
local function take(b, v, used, r)
  local after = one_line(r.after, 20):upper():match("A%d+")
  local p = after and v.by_id[after]
  if not p then return nil, "there is no paragraph " .. (one_line(r.after, 20) ~= "" and one_line(r.after, 20) or "named") end
  if p.why then return nil, after .. " " .. p.why end
  if used[after] then return nil, "a second addition after " .. after end
  local beat = one_line(r.beat)
  if beat == "" then return nil, "the addition after " .. after .. " has no beat" end
  local lines = {}
  for _, l in ipairs(type(r.lines) == "table" and r.lines or { r.lines }) do
    l = one_line(l)
    if l ~= "" and #lines < M.MAX_LINES then lines[#lines + 1] = l end
  end
  if #lines == 0 then return nil, "the addition after " .. after .. " does not say what its paragraphs do" end
  local w = tonumber(r.words) or 0
  if w ~= w then w = 0 end
  local it = { after = after, beat = beat, lines = lines, why = one_line(r.why, 200),
               words = math.max(M.WORDS.min, math.min(M.WORDS.max, w)) }
  if #v.scenes > 0 then
    if not p.scene then return nil, after .. " is not tied to a scene (story line list n=)" end
    local kind = one_line(r.kind, 20):lower()
    local threads = type(r.threads) == "table" and table.concat(r.threads, ", ") or one_line(r.threads)
    if not threads:find("%f[%w][Tt]%d") then threads = "" end
    it.new_beat = { scene = p.scene, text = beat, kind = st.BEAT_KINDS[kind] and kind or "beat",
                    threads = threads ~= "" and threads or nil, after = p.beat }
    local _, errs = st.check_beat(b.name, it.new_beat)
    if #errs > 0 then return nil, "the beat after " .. after .. " does not hold: " .. table.concat(errs, "; ") end
  elseif v.plan and p.line then
    local pb = tostring(p.line):match("^%d+")
    if v.plan.beats[tonumber(pb)] then it.plan_beat = pb end
  end
  return it
end

-- The words planned for each addition, brought to what was asked for in all.
local function spread(items, want)
  local sum = 0
  for _, it in ipairs(items) do sum = sum + it.words end
  local total = 0
  for _, it in ipairs(items) do
    local w = math.floor(it.words * want / sum / 10 + 0.5) * 10
    it.words = math.max(M.WORDS.min, math.min(M.WORDS.max, #it.lines * M.LINE_WORDS, w))
    total = total + it.words
  end
  return total
end

-- how much longer: target= (words in all), add= (words more) or by= (percent)
-- -> target | nil, err
local function target_of(a, now)
  local given = 0
  for _, k in ipairs({ "target", "add", "by" }) do if a[k] ~= nil and a[k] ~= "" then given = given + 1 end end
  if given > 1 then return nil, "give one of target= (words in all), add= (words more) or by= (percent)" end
  local function num(v) return tonumber((tostring(v):gsub("[%%,+%s]", ""))) end
  local t
  if a.target then t = num(a.target) elseif a.add then t = num(a.add); t = t and now + t
  elseif a.by then t = num(a.by); t = t and now * (1 + t / 100)
  else t = math.max(now * (1 + M.GROW), now + M.WORDS.min) end
  if not t or t ~= t or math.abs(t) > 1e7 then return nil, "target=, add= and by= take a number: target=4000, add=800, by=30%" end
  t = math.floor(t + 0.5)
  if t - now < M.WORDS.min then
    return nil, string.format("the chapter already has %d words, and a passage adds at least %d: ask for %d or more in all",
      now, M.WORDS.min, now + M.WORDS.min)
  end
  local most = M.MAX_ITEMS * M.WORDS.max
  if t - now > most then
    return nil, string.format("one plan adds at most %d words, and this asks for %d: add=%d now, and plan again after", most,
      t - now, most)
  end
  return t
end

-- What writing `n` passages can cost in model calls: try = one try at one
-- passage, usual = when nothing goes wrong, most = where a run stops (every
-- passage written twice over, and room for one try more).
local function cost(b, n)
  local try, usual = ed.try_calls(b)
  return { try = try, usual = n * usual, most = math.min(n * ed.MAX_TRIES * try, 2 * n * usual + try) }
end
-- ... and reading `paras` new paragraphs back, at most.
local function back_cost(paras) return math.ceil(paras / ex.CHUNK) * (1 + M.CHECKS) end

local STATE = { pending = "waiting", applied = "kept", ["to write"] = "to write", rejected = "rejected",
                stale = "stale", dropped = "dropped" }

local function item_line(x)
  local it, r = x.item, x.edit
  local moves = it.new_beat and it.new_beat.threads
  local l = string.format("%2d  %-8s after %-5s %s%d words  %s%s%s", x.k, STATE[x.state] or x.state, it.after,
    (x.state == "applied" or x.state == "pending") and "+" or "~", x.words,
    it.new_beat and (it.new_beat.scene .. " ") or "", it.beat, moves and (" (" .. moves .. ")") or "")
  if x.state == "pending" then l = l .. "  [" .. r.id .. "]" end
  if x.state == "rejected" and r.why then l = l .. "\n      " .. short(table.concat(r.why, "; "), 300) end
  if x.state == "stale" then l = l .. "\n      the paragraph it follows was changed; run it again" end
  return l
end

-- Which passages are left to do, and in what state. -> counts by state
local function count(rows)
  local c = { left = 0, words = 0, waiting_words = 0 }
  for _, x in ipairs(rows) do
    c[x.state] = (c[x.state] or 0) + 1
    if x.state == "to write" or x.state == "stale" or x.state == "pending" then c.left = c.left + 1 end
    if x.state == "applied" then c.words = c.words + x.words end
    if x.state == "pending" then c.waiting_words = c.waiting_words + x.words end
  end
  return c
end

local function signature(rows)
  local ids = {}
  for _, x in ipairs(rows) do if x.state == "applied" then ids[#ids + 1] = x.edit.id end end
  return table.concat(ids, ",")
end

-- How far it got, against what was asked for.
local function progress(b, plan, rows, c)
  local out = { string.format("Chapter %d has %d words; it had %d, and the target is %d.", plan.n,
    chapter_words(b, plan.path), plan.from, plan.target) }
  local want = plan.target - plan.from
  out[#out + 1] = string.format("Kept: %d of %d words (%d%%)%s.", c.words, want, math.floor(100 * c.words / want + 0.5),
    (c.pending or 0) > 0 and string.format("; waiting for the author: %d words in %s", c.waiting_words,
      plural(c.pending, "passage")) or "")
  return table.concat(out, "\n")
end

local function next_steps(plan, rows, c)
  local out, n = {}, plan.n
  if (c["to write"] or 0) + (c.stale or 0) > 0 then out[#out + 1] = "Write the rest: story lengthen run n=" .. n end
  if (c.pending or 0) > 0 then
    out[#out + 1] = string.format("The author decides: /story lengthen keep n=%d [items=1,2]   /story lengthen drop n=%d items=2", n, n)
  end
  if (c.rejected or 0) > 0 then out[#out + 1] = "Try a rejected one again: story lengthen run n=" .. n .. " items=<n>" end
  if c.left == 0 and (c.applied or 0) > 0 and plan.checked ~= signature(rows) then
    out[#out + 1] = "Not read back for continuity yet: story lengthen check n=" .. n
  end
  return table.concat(out, "\n")
end

local function report(b, plan)
  local rows = standing(b, plan)
  local c = count(rows)
  local out = { string.format("Lengthen %s: chapter %d (%s)", plan.id, plan.n, plan.path), progress(b, plan, rows, c) }
  for _, x in ipairs(rows) do out[#out + 1] = item_line(x) end
  local nx = next_steps(plan, rows, c)
  if nx ~= "" then out[#out + 1] = nx end
  return table.concat(out, "\n"), rows, c
end

-- ---- plan ------------------------------------------------------------------------------------------------------
-- The plan as it is shown before anything is written: what, how much, the cost.
local function plan_text(b, plan)
  local rows = standing(b, plan)
  local sum, paras, todo = 0, 0, 0
  local out = {}
  for _, x in ipairs(rows) do
    local it = x.item
    if x.state ~= "dropped" then
      sum, paras = sum + x.words, paras + #it.lines
      if x.state == "to write" then todo = todo + 1 end
    end
    out[#out + 1] = item_line(x)
    for _, l in ipairs(it.lines) do out[#out + 1] = "      - " .. l end
    if it.why ~= "" then out[#out + 1] = "      gains: " .. it.why end
  end
  local c = cost(b, todo)
  table.insert(out, 1, string.format("Plan %s: chapter %d (%s) has %d words; the target is %d. %s adding about %d, to %d.",
    plan.id, plan.n, plan.path, plan.from, plan.target, plural(#rows, "passage"), sum, plan.from + sum))
  if plan.target - plan.from - sum > M.WORDS.min then
    out[#out + 1] = string.format("That is %d words short of the target: the planner found no more to add.",
      plan.target - plan.from - sum)
  end
  if not rows[1].item.new_beat then
    out[#out + 1] = rows[1].item.plan_beat and "The chapter has no scenes in the story model, so the new lines go in its plan file."
      or "The chapter has no scenes in the story model and no plan tied to its paragraphs, so the beats are recorded only in the edits."
  end
  out[#out + 1] = string.format("Cost: about %d words of new prose, about %d model calls to write and check it, %d at most in a "
    .. "run (max_calls= sets less). When every passage is decided, at most %d more to read them back for continuity.",
    sum, c.usual, c.most, back_cost(paras))
  out[#out + 1] = "Nothing is written yet. Every passage comes back as an edit for the author to keep or drop."
  return table.concat(out, "\n")
end

local function start_text(plan, author)
  if author then
    return string.format("Start it: /story lengthen run n=%d   without one: /story lengthen drop n=%d items=2", plan.n, plan.n)
  end
  return string.format("Show the author this plan and its cost, and ask. Name plan %s in the question. After a plain yes (or %s): "
    .. "story lengthen run n=%d. If they want something else, plan again.", plan.id, plan.id, plan.n)
end

local function lengthen_plan(a)
  local b, n, path = open(a)
  if not b then return E(n) end
  local now = chapter_words(b, path)
  if now == 0 then return E("chapter " .. n .. " has no prose yet: draft it first (story plan, story draft)") end
  if now > M.MAX_CHAPTER then
    return E(string.format("chapter %d has %d words, more than one plan can read (%d): lengthen a span instead "
      .. "(story edit run op=lengthen n=%d span=A3 brief=...)", n, now, M.MAX_CHAPTER, n))
  end
  local target, te = target_of(a, now)
  if not target then return E(te) end
  local v, ve = chapter_view(b, n, path)
  if not v then return E(ve) end
  local prompt = M.prompt(b, v, { n = n, now = now, target = target, wish = one_line(a.text, 2000) })
  local items, dropped, critique
  -- a reply with nothing in it that can be used gets one more go
  for try = 1, 2 do
    local okc, out, stop = pcall(require("story.draft").model_impl, M.SYSTEM, prompt .. (critique or ""),
      { model = a.model, max_tokens = 4000 })
    if not okc then return E("the model call failed: " .. short(out, 200)) end
    if dec.cut(stop) then return E(dec.CUT .. ", so there is no plan; ask for fewer words (add=)") end
    local got, bad = ex.parse(out)
    items, dropped = {}, {}
    if bad > 0 then dropped[1] = plural(bad, "line") .. " could not be read" end
    local used = {}
    for _, r in ipairs(got) do
      local it, why
      if #items >= M.MAX_ITEMS then why = "more than " .. M.MAX_ITEMS .. " additions" else it, why = take(b, v, used, r) end
      if it then items[#items + 1] = it; used[it.after] = true else dropped[#dropped + 1] = why end
    end
    if #items > 0 then break end
    if try == 2 then
      return E("no usable plan in two tries: " .. (dropped[1] and short(table.concat(dropped, "; "), 600) or "the reply was empty"))
    end
    critique = "\n\n## Your last answer could not be used\n- "
      .. (dropped[1] and table.concat(dropped, "\n- ") or "it had no additions") .. "\nAnswer again."
  end
  local at = {}
  for k, p in ipairs(v.paras) do at[p.id] = k end
  table.sort(items, function(x, y) return at[x.after] < at[y.after] end)
  spread(items, target - now)

  local s = load_state(b)
  local old = s.plans[tostring(n)]
  local waiting = {}
  if old then
    for _, x in ipairs(standing(b, old)) do if x.state == "pending" then waiting[#waiting + 1] = x.edit.id end end
  end
  local base = {}
  for _, f in ipairs(require("story.detect").run(b) or {}) do base[#base + 1] = f.key end
  local plan = { id = "L" .. s.next, n = n, path = path, from = now, target = target, items = items, base = base,
                 model = a.model, asked = person() }
  s.next = s.next + 1
  s.plans[tostring(n)] = plan
  save_state(b, s)
  local out = { plan_text(b, plan) }
  if #dropped > 0 then out[#out + 1] = "Left out of the reply: " .. short(table.concat(dropped, "; "), 600) end
  if #waiting > 0 then
    out[#out + 1] = "Still waiting from the plan before: " .. table.concat(waiting, ", ") .. " (story edit list)"
  end
  out[#out + 1] = start_text(plan, a._author)
  return table.concat(out, "\n")
end

-- ---- run -------------------------------------------------------------------------------------------------------
-- One run of a chapter at a time in this process: a second would write the
-- same passages again.
local running = {}

local function lengthen_run(a)
  local b, plan, s = open_plan(a)
  if not b then return E(plan) end
  local only, oe = pick_items(plan, a.items)
  if oe then return E(oe) end
  if not a._author then
    local now, text, before = person()
    if not now then
      return E("only the author starts this from here: /story lengthen run n=" .. plan.n)
    end
    local why = unanswered(plan, now, text, before)
    if why then
      return E(why .. ", so nothing was written.\n" .. plan_text(b, plan) .. "\n" .. start_text(plan, false))
    end
  end
  local todo, skipped = {}, {}
  for _, x in ipairs(standing(b, plan)) do
    if only then
      if only[x.k] and (x.state == "applied" or x.state == "pending") then
        skipped[#skipped + 1] = string.format("%d is %s already", x.k, STATE[x.state])
      elseif only[x.k] then todo[#todo + 1] = x end
    elseif x.state == "to write" or x.state == "stale" then todo[#todo + 1] = x end
  end
  if #todo == 0 then
    return (#skipped > 0 and (table.concat(skipped, "; ") .. ".\n") or "Nothing left to write.\n") .. (report(b, plan))
  end
  local model = a.model or plan.model
  local c = cost(b, #todo)
  local try, most = c.try, c.most
  if a.max_calls ~= nil and a.max_calls ~= "" then
    local m = math.tointeger(tonumber(a.max_calls))
    if not m or m < try then
      return E(string.format("max_calls= must be at least %d: writing one passage and checking it can take that many", try))
    end
    most = math.min(most, m)
  end
  local key = b.root .. "|" .. plan.path
  if running[key] then return E("chapter " .. plan.n .. " is being lengthened already: story lengthen show n=" .. plan.n) end
  running[key] = true
  local _done <close> = setmetatable({}, { __close = function() running[key] = nil end })

  local calls = 0
  local ask = ed.caller({ model = model, logprobs = a.logprobs })
  local function call(...)
    if calls >= most then error("the call limit of this run was reached", 0) end
    calls = calls + 1
    return ask(...)
  end
  local function room() return most - calls >= try end
  local out, wrote, stopped, prose = {}, 0, nil, {}
  for _, x in ipairs(todo) do
    if not room() then stopped = "the call limit was reached"; break end
    local it = x.item
    local sc = it.new_beat and st.scene(b.name, it.new_beat.scene)
    local brief = it.new_beat and string.format("%s (%s%s)", it.beat, it.new_beat.kind,
      it.new_beat.threads and ("; threads " .. it.new_beat.threads) or "") or it.beat
    local txt, rec, kind = ed.run(b, { op = "lengthen", n = plan.n, span = it.after, brief = table.concat(it.lines, "\n"),
      beat = it.plan_beat, pov = sc and (sc.pov or "") ~= "" and sc.pov or nil, as_of = sc and sc.t }, call,
      { words = it.words, beat = brief, new_beat = it.new_beat, tag = { plan = plan.id, item = x.k }, more = room })
    if not txt then
      if kind == "call" then stopped = rec; break end
      out[#out + 1] = string.format("%2d  not written: %s", x.k, rec)
    else
      if it.dropped then it.dropped = nil; save_state(b, s) end
      wrote = wrote + words(table.concat(rec.after, "\n\n"))
      for _, nt in ipairs(rec.notes or {}) do out[#out + 1] = string.format("%2d  note: %s", x.k, nt) end
      if rec.status == "pending" then
        prose[#prose + 1] = string.format("%s, after %s:\n+ %s", rec.id, it.after, table.concat(rec.after, "\n+ "))
      end
    end
  end
  local head = string.format("Wrote %d words in %s, with %s of %d.", wrote, plural(#prose, "passage"),
    plural(calls, "model call"), most)
  if stopped then head = head .. " Stopped: " .. stopped .. ". Running it again goes on from here." end
  table.insert(out, 1, head)
  for _, x in ipairs(skipped) do out[#out + 1] = x end
  if wrote > M.SHOW_WORDS then out[#out + 1] = "Read them: story edit show id=, or the edits view (/story edits)"
  else for _, p in ipairs(prose) do out[#out + 1] = p end end
  out[#out + 1] = (report(b, plan))
  return table.concat(out, "\n")
end

-- ---- the result, read back ---------------------------------------------------------------------------------------
-- The passages were each checked before they were offered. This looks at what
-- the chapter is now: extraction reads the added paragraphs back into the
-- model as proposals (what they say against the plan, canon and what the POV
-- knows), and the detectors run over the book. Reported: what was not there
-- when the plan was made.
local function read_back(b, plan, s, a)
  local rows = standing(b, plan)
  local ids, n = {}, 0
  local store = an.load(b)
  for _, x in ipairs(rows) do
    if x.state == "applied" then
      for _, aid in ipairs(x.edit.ids or {}) do
        if an.where(b, aid, store) then ids[aid] = true; n = n + 1 end
      end
    end
  end
  local out = {}
  if n > 0 then
    local left, refused, calls = back_cost(n), 0, 0
    local ask = ex.caller({ model = a.model or plan.model })
    local got, err = ex.chapter(b, plan.path, function(user, system)
      if calls >= left then refused = refused + 1; error("the call limit was reached", 0) end
      calls = calls + 1
      return ask(user, system)
    end, { ids = ids, n = plan.n })
    if not got then
      out[#out + 1] = "The added passages were NOT read back: " .. tostring(err) .. ". Again: story lengthen check n=" .. plan.n
    else
      plan.checked = signature(rows)
      save_state(b, s)
      out[#out + 1] = string.format("Read %s back with %s: %s for the author (story proposal list group=ch%02d).",
        plural(n, "added paragraph"), plural(calls, "model call"), plural(got.proposed, "proposal"), plan.n)
      local undone = refused + (got.cut or 0)
      if undone > 0 then out[#out + 1] = plural(undone, "small check") .. " did not finish and found nothing out." end
    end
  end
  local had, new = {}, {}
  for _, k in ipairs(plan.base or {}) do had[k] = true end
  for _, f in ipairs(require("story.detect").run(b) or {}) do
    if not had[f.key] then new[#new + 1] = string.format("  [%s] %s  %s", f.severity, f.key, f.message) end
  end
  if #new == 0 then out[#out + 1] = "Continuity: nothing new against the book as it was when the plan was made."
  else
    out[#out + 1] = string.format("Continuity: %s since the plan was made (story detect run says what to do):",
      plural(#new, "new finding"))
    for k = 1, math.min(#new, 20) do out[#out + 1] = new[k] end
    if #new > 20 then out[#out + 1] = "  and " .. (#new - 20) .. " more" end
  end
  return table.concat(out, "\n")
end

local function lengthen_check(a)
  local b, plan, s = open_plan(a)
  if not b then return E(plan) end
  return read_back(b, plan, s, a)
end

-- ---- show, keep, drop ------------------------------------------------------------------------------------------------
local function lengthen_show(a)
  local b, plan = open_plan(a)
  if not b then return E(plan) end
  return (report(b, plan))
end

local function lengthen_keep(a)
  if not a._author then
    return E("only the author keeps a passage (it changes the manuscript): /story lengthen keep n= [items=]")
  end
  local b, plan, s = open_plan(a)
  if not b then return E(plan) end
  local only, oe = pick_items(plan, a.items)
  if oe then return E(oe) end
  local out, kept = {}, 0
  for _, x in ipairs(standing(b, plan)) do
    if x.state == "pending" and (not only or only[x.k]) then
      local res, err = ed.apply(b, x.edit.id)
      if res then kept = kept + 1 end
      out[#out + 1] = string.format("%2d  %s", x.k, res or ("NOT kept: " .. tostring(err)))
    elseif only and only[x.k] then
      out[#out + 1] = string.format("%2d  is %s, so there is nothing to keep", x.k, STATE[x.state] or x.state)
    end
  end
  if #out == 0 then out[1] = "No passage is waiting." end
  -- the last one decided: look at the chapter as it is now
  local c = count(standing(b, plan))
  if kept > 0 and c.left == 0 then
    if a.checks == false then out[#out + 1] = "Not read back (checks=false): story lengthen check n=" .. plan.n
    else out[#out + 1] = read_back(b, plan, s, a) end
  end
  out[#out + 1] = (report(b, plan))
  return table.concat(out, "\n")
end

local function lengthen_drop(a)
  local b, plan, s = open_plan(a)
  if not b then return E(plan) end
  local only, oe = pick_items(plan, a.items)
  if oe then return E(oe) end
  if not only then return E("drop which? items=2 or items=1,3") end
  local rows = standing(b, plan)
  if not a._author then
    for _, x in ipairs(rows) do
      if only[x.k] and x.state == "pending" then
        return E("only the author drops a passage that is written: /story lengthen drop n=" .. plan.n .. " items=" .. x.k)
      end
    end
  end
  local out = {}
  for _, x in ipairs(rows) do
    if only[x.k] then
      if x.state == "applied" then out[#out + 1] = string.format("%2d  is in the chapter already; edit the text instead", x.k)
      elseif x.state == "dropped" then out[#out + 1] = string.format("%2d  was dropped already", x.k)
      else
        if x.state == "pending" then ed.discard(b, x.edit.id) end
        x.item.dropped = true
        out[#out + 1] = string.format("%2d  dropped", x.k)
      end
    end
  end
  save_state(b, s)
  out[#out + 1] = (report(b, plan))
  return table.concat(out, "\n")
end

M.ACTIONS = { lengthen = { plan = lengthen_plan, run = lengthen_run, show = lengthen_show, keep = lengthen_keep,
                           drop = lengthen_drop, check = lengthen_check } }
M.DEFAULT = { lengthen = "show" }
M.DESCRIPTION = "A LONGER CHAPTER (\"make chapter 3 longer\"): lengthen plan n=3 [target=4000 words in all | add=800 | by=30%] "
  .. "[text= what the author wants more of] (which paragraphs gain what: added beats, words each, and the cost; writes no "
  .. "prose). Show the author the plan by its id with its cost and wait for their yes; then lengthen run n= [items=1,3] [max_calls=] "
  .. "writes each passage as an edit (checked, pending; stopped or out of calls, run goes on where it was) | lengthen show n= "
  .. "(how far against the target) | lengthen drop n= items= (leave a planned passage out) | lengthen check n= (reads the kept "
  .. "passages back, new continuity findings). The author keeps or drops what is written: /story lengthen keep|drop n= items=."
M.PROPS = {
  add = { type = "integer", description = "lengthen plan: words to add" },
  by = { type = "string", description = "lengthen plan: how much longer, e.g. 30%" },
  items = { type = "string", description = "lengthen run|keep|drop: passages of the plan, e.g. 1,3" },
}

return M
