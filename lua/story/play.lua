-- story/play.lua -- "Play this scene" (docs/story-play.md): the author takes
-- one character's part in a planned scene and a model plays the rest of the
-- cast, turn by turn, with choices; the session renders as prose or as a
-- visual-novel script, is saved after every turn, and ends as ONE proposal.
--
-- Canon isolation is the point of the design. A session carries its own copy
-- of the world (who is where, who holds what, fields set in play) seeded from
-- the planned world as the scene opens; play moves things only there. What the
-- model says happened is checked by code against that copy -- a speaker must
-- be cast and never the player, a change must parse as a story-model delta,
-- name real entities and fit the session's world -- and a refused change is
-- kept with its reason for the review. Canon changes only when the author
-- accepts the proposal `play propose` makes.
local sb = require("story.book")
local sm = require("story.model")
local st = require("story.structure")
local dec = require("story.decode")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end
local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function open(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  return b
end

-- ---- sessions on disk -----------------------------------------------------------------------------
local function dir_of(b) return b.root .. "/.boggart/story/play" end
local function path_of(b, id) return dir_of(b) .. "/" .. id .. ".json" end

function M.load(b, id)
  id = tostring(id or ""):upper()
  if not id:match("^P%d+$") then return nil, "a session id looks like P1" end
  local text = sb.read(path_of(b, id))
  if not text then return nil, "no play session " .. id end
  local ok, s = pcall(json.decode, text)
  if not ok or type(s) ~= "table" then return nil, "session " .. id .. " is not readable" end
  return s
end

function M.save(b, s)
  sys.mkdir_p(dir_of(b))
  local f = assert(io.open(path_of(b, s.id), "wb"))
  f:write(json.encode(s))
  f:close()
end

function M.ids(b)
  local out = {}
  for _, full in ipairs(sys.glob(dir_of(b) .. "/P*.json") or {}) do
    local n = full:match("/P(%d+)%.json$")
    if n then out[#out + 1] = tonumber(n) end
  end
  table.sort(out)
  return out
end

local function next_id(b)
  local ids = M.ids(b)
  return "P" .. tostring((ids[#ids] or 0) + 1)
end

-- ---- the session's own world ------------------------------------------------------------------------
local function name_of(book, id)
  local e = sm.entity(book, id)
  return e and e.name or id
end

-- The planned world just before the scene: everyone present, where they are,
-- what they hold. Items no one present holds are looked up when first named.
local function seed_world(book, people, t0)
  local w = { place = {}, holds = {}, fields = {}, ended = {} }
  for _, who in ipairs(people) do
    local s = sm.state(book, who, t0, { planned = true })
    w.place[who] = s.place
    if s.ended then w.ended[who] = true end
    for _, it in ipairs(s.items) do w.holds[it] = who end
  end
  return w
end

local function holder_in(s, book, item)
  if s.world.holds[item] == nil then
    s.world.holds[item] = sm.holder(book, item, s.t0, { planned = true }) or false
  end
  return s.world.holds[item] or nil
end

-- One change the model says happened. Checked against the session's world and
-- applied to it, never to canon. -> normalized delta | nil, why
function M.apply_change(book, s, line)
  local d, de = sm.parse_delta(tostring(line or ""))
  if not d then return nil, de end
  -- creating entities is world-building, not play: the author does it directly
  if d.op == "create" then return nil, "play cannot create entities" end
  local ent, ee = sm.resolve1(book, d.entity)
  if not ent then return nil, ee end
  local tgt
  if d.target then
    local te
    tgt, te = sm.resolve1(book, d.target)
    if not tgt then return nil, te end
  end
  local w, who = s.world, ent.id
  if w.ended[who] and d.op ~= "set" then return nil, who .. " has ended" end
  if d.op == "move" then
    if tgt.kind ~= "place" then return nil, tgt.id .. " is a " .. tgt.kind .. ", not a place" end
    w.place[who] = tgt.id
    return "move " .. who .. " to " .. tgt.id
  elseif d.op == "acquire" then
    if tgt.kind ~= "item" then return nil, tgt.id .. " is a " .. tgt.kind .. ", not an item" end
    local h = holder_in(s, book, tgt.id)
    if h and h ~= who then return nil, who .. " cannot take " .. tgt.id .. ": " .. h .. " holds it" end
    w.holds[tgt.id] = who
    return who .. " acquires " .. tgt.id
  elseif d.op == "lose" then
    if holder_in(s, book, tgt.id) ~= who then return nil, who .. " does not hold " .. tgt.id end
    w.holds[tgt.id] = false
    return who .. " loses " .. tgt.id
  elseif d.op == "set" then
    w.fields[who] = w.fields[who] or {}
    w.fields[who][d.field] = d.value
    return who .. " " .. d.field .. "=" .. d.value
  elseif d.op == "relate" then
    return "relate " .. who .. " " .. tgt.id .. " " .. d.field .. " " .. d.value
  elseif d.op == "end" then
    w.ended[who] = true
    return "end " .. who
  end
  return nil, "play cannot " .. d.op
end

-- One thing a cast member learns in play: "X learns F3" or "X learns F3 from Y".
-- Knowledge is checked like a delta -- the learner must be in the scene, the
-- fact must exist, and they must not know it already (in canon by the scene's
-- time, plan included, or earlier in this session) -- and kept on the session,
-- never written to canon. -> { who, fact, from } | nil, why
function M.apply_learn(book, s, line)
  line = trim(line)
  local who_s, fact_s, from_s = line:match("^(.-)%s+learns%s+(%S+)%s+from%s+(.+)$")
  if not who_s then who_s, fact_s = line:match("^(.-)%s+learns%s+(%S+)$") end
  if not who_s or who_s == "" then return nil, "cannot read learning (X learns F3 [from Y])" end
  local who, we = sm.resolve1(book, who_s)
  if not who then return nil, we end
  local present = {}
  for _, p in ipairs(s.people) do present[p] = true end
  if not present[who.id] then return nil, who.id .. " is not in this scene" end
  local f = sm.fact(book, fact_s:upper())
  if not f then return nil, "no fact " .. fact_s end
  local from
  if from_s then
    local fe, fee = sm.resolve1(book, from_s)
    if not fe then return nil, "from: " .. fee end
    if not present[fe.id] then return nil, fe.id .. " is not in this scene to tell it" end
    from = fe.id
  end
  -- as of the scene's own time (t0 is just before it): a learning canon
  -- already puts in this scene, say from an accepted session, is not new
  for _, k in ipairs(sm.known(book, who.id, s.t0 + 2e-6, { planned = true })) do
    if k.fact == f.id then return nil, who.id .. " already knows " .. f.id end
  end
  s.learns = s.learns or {}
  for _, l in ipairs(s.learns) do
    if l.who == who.id and l.fact == f.id then return nil, who.id .. " already learned " .. f.id .. " in this session" end
  end
  return { who = who.id, fact = f.id, from = from }
end

local function learn_text(l)
  return l.who .. " learns " .. l.fact .. (l.from and (" from " .. l.from) or "")
end
M.learn_text = learn_text

-- ---- the model ----------------------------------------------------------------------------------------
M.SYSTEM = "You run an interactive scene from a novel. The player plays ONE character; you play every other "
  .. "character present and narrate. Stay inside what the context says is true; never reveal what the leak guard "
  .. "forbids. Never speak or act for the player's character. Answer with ONE JSON object and nothing else:\n"
  .. '{"narration": "what happens, in prose, present tense", '
  .. '"lines": [{"speaker": "a cast member", "text": "what they say"}], '
  .. '"choices": ["2-4 short things the player could do next"], '
  .. '"changes": ["world changes that happened, one per string: move X to Y | X acquires Y | X loses Y | X field=value"], '
  .. '"learns": ["what a character finds out, by the fact id the context gives: X learns F3 | X learns F3 from Y"], '
  .. '"end": false}'

-- Overridable for tests; defaults to the drafting transport (route, sched, wires).
function M.model_impl(system, user, opts)
  return require("story.draft").model_impl(system, user, opts)
end

-- The first JSON object in a reply; prose with no JSON is narration alone.
function M.parse_reply(text)
  text = tostring(text or "")
  local a, z = text:find("{", 1, true), nil
  for i = #text, 1, -1 do if text:sub(i, i) == "}" then z = i; break end end
  if a and z and z > a then
    local ok, t = pcall(json.decode, text:sub(a, z))
    if ok and type(t) == "table" then return t end
  end
  return { narration = trim(text) }
end

local function world_lines(book, s)
  local out = {}
  for _, who in ipairs(s.people) do
    local bits = {}
    if s.world.place[who] then bits[#bits + 1] = "at " .. s.world.place[who] end
    local held = {}
    for it, h in pairs(s.world.holds) do if h == who then held[#held + 1] = it end end
    table.sort(held)
    if #held > 0 then bits[#bits + 1] = "holds " .. table.concat(held, ", ") end
    if s.world.ended[who] then bits[#bits + 1] = "ENDED" end
    out[#out + 1] = string.format("- %s (%s)%s%s", who, name_of(book, who), who == s.as and " [PLAYER]" or "",
      #bits > 0 and (": " .. table.concat(bits, "; ")) or "")
  end
  return table.concat(out, "\n")
end

local function transcript_tail(book, s, n)
  local out = {}
  for i = math.max(1, #s.turns - (n or 12) + 1), #s.turns do
    local t = s.turns[i]
    if t.player then out[#out + 1] = string.format("PLAYER (%s): %s", name_of(book, s.as), t.player) end
    if t.narration and t.narration ~= "" then out[#out + 1] = t.narration end
    for _, l in ipairs(t.lines or {}) do out[#out + 1] = string.format("%s: \"%s\"", name_of(book, l.speaker), l.text) end
  end
  return table.concat(out, "\n")
end

local function packet(book, s, action)
  local ctx = st.context(book, s.scene)
  local parts = {
    "## The scene and its world (as the plan has them)", ctx and st.context_text(ctx) or "",
    "## Who is present now (this session's world)", world_lines(book, s),
    "## The player plays", string.format("%s (%s). Everyone else is yours.", s.as, name_of(book, s.as)),
  }
  if #s.turns > 0 then
    parts[#parts + 1] = "## The story so far in this session"
    parts[#parts + 1] = transcript_tail(book, s)
  end
  parts[#parts + 1] = "## Now"
  parts[#parts + 1] = action and ("The player (" .. s.as .. ") does: " .. action) or "Open the scene."
  return table.concat(parts, "\n\n")
end

-- One model turn, checked and kept. -> turn
local function take_turn(book, s, action, opts)
  if s.voices == "each" then return require("story.actors").take_turn(M, book, s, action, opts) end
  local okc, text, stop = pcall(M.model_impl, M.SYSTEM, packet(book, s, action),
    { model = opts and opts.model or s.model, max_tokens = require("story.draft").SHORT_TOKENS })
  if not okc then error("the model call failed: " .. tostring(text)) end
  if dec.cut(stop) then error(dec.CUT .. "; the turn was not kept, so take it again", 0) end
  local r = M.parse_reply(text)
  local turn = { n = #s.turns + 1, player = action, narration = trim(r.narration), lines = {}, choices = {},
                 changes = {}, learns = {}, refused = {}, dropped = {} }
  local present = {}
  for _, who in ipairs(s.people) do present[who] = true end
  for _, l in ipairs(type(r.lines) == "table" and r.lines or {}) do
    local e = type(l) == "table" and l.speaker and sm.resolve1(book, tostring(l.speaker))
    local txt = type(l) == "table" and trim(l.text) or ""
    if not e or not present[e.id] then
      turn.dropped[#turn.dropped + 1] = string.format("%s is not in this scene: \"%s\"", tostring(type(l) == "table" and l.speaker), txt)
    elseif e.id == s.as then
      turn.dropped[#turn.dropped + 1] = "a line written for the player's character: \"" .. txt .. "\""
    elseif txt ~= "" then
      turn.lines[#turn.lines + 1] = { speaker = e.id, text = txt }
    end
  end
  for _, c in ipairs(type(r.choices) == "table" and r.choices or {}) do
    if type(c) == "string" and trim(c) ~= "" and #turn.choices < 5 then turn.choices[#turn.choices + 1] = trim(c) end
  end
  for _, c in ipairs(type(r.changes) == "table" and r.changes or {}) do
    local norm, why = M.apply_change(book, s, c)
    if norm then
      turn.changes[#turn.changes + 1] = norm
      s.changes[#s.changes + 1] = { turn = turn.n, delta = norm }
    else
      turn.refused[#turn.refused + 1] = { change = tostring(c), why = why }
    end
  end
  for _, c in ipairs(type(r.learns) == "table" and r.learns or {}) do
    local l, why = M.apply_learn(book, s, c)
    if l then
      l.turn = turn.n
      turn.learns[#turn.learns + 1] = learn_text(l)
      s.learns[#s.learns + 1] = l
    else
      turn.refused[#turn.refused + 1] = { change = tostring(c), why = why }
    end
  end
  s.turns[#s.turns + 1] = turn
  if r["end"] == true then s.status = "ended" end
  return turn
end

-- ---- rendering -----------------------------------------------------------------------------------------
local function render_turn_text(book, s, t)
  local out = {}
  if t.player then out[#out + 1] = string.format("> %s: %s", name_of(book, s.as), t.player) end
  if t.narration ~= "" then out[#out + 1] = t.narration end
  for _, l in ipairs(t.lines) do out[#out + 1] = string.format("%s: \"%s\"", name_of(book, l.speaker), l.text) end
  for _, c in ipairs(t.changes) do out[#out + 1] = "  [world] " .. c end
  for _, l in ipairs(t.learns or {}) do out[#out + 1] = "  [learns] " .. l end
  for _, r in ipairs(t.refused) do out[#out + 1] = "  [refused] " .. r.change .. " -- " .. r.why end
  for _, d in ipairs(t.dropped) do out[#out + 1] = "  [dropped] " .. d end
  for _, x in ipairs(t.failed or {}) do out[#out + 1] = "  [no answer] " .. name_of(book, x.who) .. " -- " .. x.why end
  return table.concat(out, "\n")
end

local function choices_text(t)
  if not t or #t.choices == 0 then return "" end
  local out = { "Choices:" }
  for i, c in ipairs(t.choices) do out[#out + 1] = string.format("  %d. %s", i, c) end
  return table.concat(out, "\n")
end

local function vn_quote(s) return '"' .. tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n") .. '"' end

-- A visual-novel script: one statement per line, the contract a VN front end
-- reads (scene, show, narrate, say, player, menu, state, learn).
function M.render_vn(book, s)
  local out = { string.format("# play %s: scene %s as %s", s.id, s.scene, s.as) }
  out[#out + 1] = "scene " .. (s.place or "unknown")
  local shown = {}
  for _, t in ipairs(s.turns) do
    if t.player then out[#out + 1] = "player " .. s.as .. " " .. vn_quote(t.player) end
    if t.narration ~= "" then out[#out + 1] = "narrate " .. vn_quote(t.narration) end
    for _, l in ipairs(t.lines) do
      if not shown[l.speaker] then shown[l.speaker] = true; out[#out + 1] = "show " .. l.speaker end
      out[#out + 1] = "say " .. l.speaker .. " " .. vn_quote(l.text)
    end
    for _, c in ipairs(t.changes) do out[#out + 1] = "state " .. vn_quote(c) end
    for _, l in ipairs(t.learns or {}) do out[#out + 1] = "learn " .. vn_quote(l) end
  end
  local last = s.turns[#s.turns]
  if s.status == "open" and last and #last.choices > 0 then
    out[#out + 1] = "menu:"
    for i, c in ipairs(last.choices) do out[#out + 1] = string.format("  %d %s", i, vn_quote(c)) end
  end
  if s.status ~= "open" then out[#out + 1] = "end" end
  return table.concat(out, "\n")
end

function M.render_text(book, s)
  local out = { string.format("Play %s: scene %s, %s plays %s [%s]", s.id, s.scene, "you", name_of(book, s.as), s.status) }
  for _, t in ipairs(s.turns) do out[#out + 1] = ""; out[#out + 1] = render_turn_text(book, s, t) end
  local last = s.turns[#s.turns]
  if s.status == "open" then
    local ch = choices_text(last)
    if ch ~= "" then out[#out + 1] = ""; out[#out + 1] = ch end
  end
  return table.concat(out, "\n")
end

local function after_turn(book, s, t)
  local out = { render_turn_text(book, s, t) }
  if s.status == "open" then
    local ch = choices_text(t)
    out[#out + 1] = ch ~= "" and ch or "(no choices offered: act freely with say=)"
    out[#out + 1] = string.format("Next: story play turn id=%s choice=N | say=\"...\"", s.id)
  else
    out[#out + 1] = string.format("The scene has ended. Review: story play review id=%s", s.id)
  end
  return table.concat(out, "\n")
end

-- ---- actions --------------------------------------------------------------------------------------------
local function play_start(a)
  local b, e = open(a); if not b then return E(e) end
  local sc = st.scene(b.name, a.scene or a.id)
  if not sc then return E("play start needs scene= (a scene id like S1; story scene list)") end
  local cast = st.cast_of(sc)
  local people, seen = {}, {}
  for _, id in ipairs({ sc.pov, table.unpack(cast) }) do
    if id and id ~= "" and not seen[id] then seen[id] = true; people[#people + 1] = id end
  end
  local as_name = a.as or a.pov or sc.pov
  if not as_name then return E("play start needs as= (the character you play)") end
  local me, me_e = sm.resolve1(b.name, as_name)
  if not me then return E(me_e) end
  if not seen[me.id] then
    return E(me.id .. " is not in scene " .. sc.id .. " (present: " .. table.concat(people, ", ") .. ")")
  end
  if #people < 2 then return E("scene " .. sc.id .. " has nobody else in it to play opposite " .. me.id) end
  local voices = a.voices or "one"
  if voices ~= "one" and voices ~= "each" then return E("voices must be one (a single call plays the cast) or each") end
  local t0 = (tonumber(sc.t) or 0) - 1e-6
  local s = { id = next_id(b), scene = sc.id, as = me.id, people = people, place = sc.place, t0 = t0,
              model = a.model, status = "open", turns = {}, changes = {}, learns = {}, created = os.time(),
              voices = voices == "each" and "each" or nil, pos = sc.pos }
  s.world = seed_world(b.name, people, t0)
  take_turn(b.name, s, nil, a)
  s.id = next_id(b)   -- again: another scene may have opened while the model answered
  M.save(b, s)
  return string.format("Play %s: scene %s%s, you are %s.%s\n\n", s.id, sc.id,
    sc.title ~= "" and (" \"" .. sc.title .. "\"") or "", name_of(b.name, me.id),
    s.voices == "each" and " Each character answers for themselves, a model call each per turn." or "") .. after_turn(b.name, s, s.turns[1])
end

local function play_turn(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  if s.status ~= "open" then return E("session " .. s.id .. " is " .. s.status .. "; start another to play on") end
  local action = a.say or a.text
  local c = tonumber(a.choice or a.c)
  if c then
    local last = s.turns[#s.turns]
    action = last and last.choices[c]
    if not action then return E("no choice " .. c .. " on the last turn") end
  end
  action = trim(action)
  if action == "" then return E("play turn needs choice=N or say=\"what you do\"") end
  local had = #s.turns
  local t = take_turn(b.name, s, action, a)
  -- somebody else may have played on, or ended it, while the model answered
  local now = M.load(b, s.id)
  if not now or now.status ~= "open" or #now.turns ~= had then
    return E("session " .. s.id .. " went on while this turn was being answered, so the turn was not kept; look at it, then take it again")
  end
  M.save(b, s)
  return after_turn(b.name, s, t)
end

local function play_show(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  if a.mode == "vn" then return M.render_vn(b.name, s) end
  return M.render_text(b.name, s)
end

local function play_list(a)
  local b, e = open(a); if not b then return E(e) end
  local out = {}
  for _, n in ipairs(M.ids(b)) do
    local s = M.load(b, "P" .. n)
    if s then
      out[#out + 1] = string.format("%s  scene %s as %s  %d turns  %d changes%s  [%s]%s%s", s.id, s.scene, s.as,
        #s.turns, #s.changes, #(s.learns or {}) > 0 and string.format("  %d learned", #s.learns) or "", s.status,
        (s.voices == "each" and "  a voice each" or "")
          .. (s.parent and string.format("  branch of %s@%d", s.parent, s.branch_turn) or ""),
        s.proposal and ("  -> " .. s.proposal) or "")
    end
  end
  return #out > 0 and table.concat(out, "\n") or "No play sessions."
end

local function play_end(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  if s.status == "open" then s.status = "ended"; M.save(b, s) end
  return string.format("Session %s %s. Review: story play review id=%s", s.id, s.status, s.id)
end

local function play_review(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  local out = { string.format("Play %s: scene %s as %s, %d turns [%s]", s.id, s.scene, s.as, #s.turns, s.status) }
  if s.parent then out[#out + 1] = string.format("Branched from %s after turn %d.", s.parent, s.branch_turn) end
  out[#out + 1] = "Session world now:\n" .. world_lines(b.name, s)
  if #s.changes > 0 then
    out[#out + 1] = "Changes this session would make to the world:"
    for _, c in ipairs(s.changes) do out[#out + 1] = string.format("  turn %d: %s", c.turn, c.delta) end
  else
    out[#out + 1] = "No changes to the world."
  end
  if #(s.learns or {}) > 0 then
    out[#out + 1] = "What characters would learn:"
    for _, l in ipairs(s.learns) do out[#out + 1] = string.format("  turn %d: %s", l.turn, learn_text(l)) end
  end
  local refused = {}
  for _, t in ipairs(s.turns) do
    for _, r in ipairs(t.refused) do refused[#refused + 1] = string.format("  turn %d: %s -- %s", t.n, r.change, r.why) end
    for _, d in ipairs(t.dropped) do refused[#refused + 1] = string.format("  turn %d: dropped %s", t.n, d) end
    for _, x in ipairs(t.failed or {}) do refused[#refused + 1] = string.format("  turn %d: no answer from %s -- %s", t.n, x.who, x.why) end
  end
  if #refused > 0 then out[#out + 1] = "Refused or dropped:"; for _, r in ipairs(refused) do out[#out + 1] = r end end
  if s.proposal then
    out[#out + 1] = "Proposed as " .. s.proposal .. " (story proposal list group=play-" .. s.id .. ")"
  elseif #s.changes > 0 or #(s.learns or {}) > 0 then
    out[#out + 1] = "Offer them for canon: story play propose id=" .. s.id
  end
  return table.concat(out, "\n")
end

-- The session's changes as one event proposal at the scene's story time, and
-- each thing a character learned as a knowledge proposal at that time, all in
-- one group. They are proposals whoever asks: the author decides with
-- `proposal accept`, which runs the model's own checks against canon then.
local function play_propose(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  if s.proposal then return E("session " .. s.id .. " was already proposed as " .. s.proposal) end
  local learns = s.learns or {}
  if #s.changes == 0 and #learns == 0 then return E("session " .. s.id .. " changed nothing in the world") end
  local sc = st.scene(b.name, s.scene)
  local t = sc and tonumber(sc.t) or s.t0
  local grp = "play-" .. s.id
  local ids, said = {}, {}
  if #s.changes > 0 then
    local deltas = {}
    for _, c in ipairs(s.changes) do deltas[#deltas + 1] = c.delta end
    local summary = string.format("played scene %s as %s (%s, %d turns)", s.scene, s.as, s.id, #s.turns)
    local id, pe = sm.propose(b.name, { kind = "event", action = "add", origin = "play", grp = grp,
      payload = { t = t, scene = s.scene, summary = summary, deltas = deltas, source = "play " .. s.id },
      summary = string.format("t=%s %s [%s]", tostring(sc and sc.t), summary, table.concat(deltas, "; ")) }, b.root)
    if not id then return E(tostring(pe)) end
    ids[#ids + 1] = id
    said[#said + 1] = id .. ": " .. table.concat(deltas, "; ")
  end
  for _, l in ipairs(learns) do
    local id, pe = sm.propose(b.name, { kind = "knows", action = "add", origin = "play", grp = grp,
      payload = { holder = l.who, fact = l.fact, t = t, how = l.from and "told" or "witnessed", from = l.from,
                  source = "play " .. s.id },
      summary = string.format("t=%s %s (played scene %s, %s)", tostring(sc and sc.t), learn_text(l), s.scene, s.id) }, b.root)
    if not id then return E(tostring(pe)) end
    ids[#ids + 1] = id
    said[#said + 1] = id .. ": " .. learn_text(l)
  end
  sm.export(b.name, b.root)
  s.proposal = table.concat(ids, ",")
  if s.status == "open" then s.status = "ended" end
  M.save(b, s)
  return string.format("Proposed %s\n(Canon changes only when the author accepts: /story proposal accept group=%s)",
    table.concat(said, "\n"), grp)
end

-- A new session that keeps turns 1..N of another and plays on from there: a
-- second future from the same moment. The session world is rebuilt by
-- replaying the kept turns' changes and learnings from the scene's opening
-- world, through the same checks as live play, so a branch never carries
-- state its kept turns don't explain (canon may also have moved since the
-- parent started; a kept change that no longer fits is refused, on the turn).
-- No model call: the kept turns are copied, and the last kept turn's choices
-- are the branch's menu.
local function play_branch(a)
  local b, e = open(a); if not b then return E(e) end
  local p, le = M.load(b, a.id)
  if not p then return E(le) end
  local n = tonumber(a.turn)
  if not n or n < 1 or n > #p.turns or n ~= math.floor(n) then
    return E(string.format("play branch needs turn=N, 1..%d (the last turn to keep)", #p.turns))
  end
  local s = { id = next_id(b), scene = p.scene, as = p.as, people = p.people, place = p.place, t0 = p.t0,
              model = a.model or p.model, status = "open", turns = {}, changes = {}, learns = {},
              created = os.time(), parent = p.id, branch_turn = n, voices = p.voices, pos = p.pos }
  s.world = seed_world(b.name, s.people, s.t0)
  for i = 1, n do
    local pt = p.turns[i]
    local t = { n = i, player = pt.player, narration = pt.narration, lines = pt.lines, choices = pt.choices,
                changes = {}, learns = {}, refused = {}, dropped = pt.dropped or {},
                acts = pt.acts, failed = pt.failed }
    for _, r in ipairs(pt.refused or {}) do t.refused[#t.refused + 1] = r end
    for _, c in ipairs(pt.changes or {}) do
      local norm, why = M.apply_change(b.name, s, c)
      if norm then
        t.changes[#t.changes + 1] = norm
        s.changes[#s.changes + 1] = { turn = i, delta = norm }
      else
        t.refused[#t.refused + 1] = { change = c, why = "on replay: " .. tostring(why) }
      end
    end
    for _, txt in ipairs(pt.learns or {}) do
      local l, why = M.apply_learn(b.name, s, txt)
      if l then
        l.turn = i
        t.learns[#t.learns + 1] = learn_text(l)
        s.learns[#s.learns + 1] = l
      else
        t.refused[#t.refused + 1] = { change = txt, why = "on replay: " .. tostring(why) }
      end
    end
    s.turns[#s.turns + 1] = t
  end
  M.save(b, s)
  return string.format("Play %s: branched from %s after turn %d (scene %s, you are %s).\n\n", s.id, p.id, n, s.scene,
    name_of(b.name, s.as)) .. after_turn(b.name, s, s.turns[#s.turns])
end

-- ---- draft: the transcript as manuscript prose -----------------------------------------------------
-- A session is a record of choices, not prose: it has a player's moves in the
-- second person, bare narration from a model playing a table, and state lines.
-- A draft asks the model to tell the same scene once, in the book's voice from
-- the POV, keeping to what the transcript says happened. Only kept lines and
-- changes go in (refused and dropped ones did not happen). The draft is a
-- working file beside the session, never written into the manuscript: the
-- author decides where, if anywhere, it goes.
M.DRAFT_SYSTEM = "You turn a played scene into manuscript prose for a novel. The transcript below is what happened; "
  .. "tell it once, as finished prose in the book's voice and from the scene's point of view. Keep every event, "
  .. "spoken line and change of the world it records, in order; add nothing that changes what happened, and reveal "
  .. "nothing the context says the point of view does not know. The PLAYER moves are what that character did or said. "
  .. "Answer with the prose alone: no headings, notes or commentary."

local function full_transcript(book, s)
  local out = {}
  for _, t in ipairs(s.turns) do
    local bits = {}
    if t.player then bits[#bits + 1] = string.format("PLAYER (%s): %s", name_of(book, s.as), t.player) end
    if t.narration and t.narration ~= "" then bits[#bits + 1] = t.narration end
    for _, l in ipairs(t.lines or {}) do bits[#bits + 1] = string.format("%s: \"%s\"", name_of(book, l.speaker), l.text) end
    for _, c in ipairs(t.changes or {}) do bits[#bits + 1] = "[what changed] " .. c end
    for _, l in ipairs(t.learns or {}) do bits[#bits + 1] = "[what was learned] " .. l end
    out[#out + 1] = string.format("Turn %d\n%s", t.n, table.concat(bits, "\n"))
  end
  return table.concat(out, "\n\n")
end

function M.draft_path(b, id) return dir_of(b) .. "/" .. id .. ".draft.md" end

local function play_draft(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  local spoken = 0
  for _, t in ipairs(s.turns) do
    spoken = spoken + #(t.lines or {}) + ((t.player and 1) or 0) + ((t.narration or "") ~= "" and 1 or 0)
  end
  if spoken == 0 then return E("session " .. s.id .. " has nothing played to draft from") end
  local ctx = st.context(b.name, s.scene)
  local user = table.concat({
    "## The scene and its world (as the plan has them)", ctx and st.context_text(ctx) or "",
    "## Point of view", string.format("%s (%s), the character the author played.", s.as, name_of(b.name, s.as)),
    "## What happened (play session " .. s.id .. ")", full_transcript(b.name, s),
  }, "\n\n")
  local room = tonumber(a.max_tokens) or 4000
  local okc, text, stop = pcall(M.model_impl, M.DRAFT_SYSTEM, user, { model = a.model or s.model, max_tokens = room })
  if not okc then return E("the model call failed: " .. tostring(text)) end
  if dec.cut(stop) then
    return E(string.format("%s (%d), so the draft of %s was not saved; ask again with max_tokens=%d", dec.CUT, room, s.id, room * 2))
  end
  local prose = require("story.draft").clean_prose(text)
  if prose == "" then return E("the model returned no prose for " .. s.id) end
  sys.mkdir_p(dir_of(b))
  local path = M.draft_path(b, s.id)
  local f = assert(io.open(path, "wb"))
  f:write(prose, "\n")
  f:close()
  -- turns may have been taken while the model wrote: they stay, and the draft lacks them
  local now = M.load(b, s.id)
  if not now then return E("session " .. s.id .. " went away while its draft was written; the prose is in " .. path) end
  local missed = #now.turns - #s.turns
  s = now
  s.draft = ".boggart/story/play/" .. s.id .. ".draft.md"
  M.save(b, s)
  local words = select(2, prose:gsub("%S+", ""))
  return string.format("Draft of %s (scene %s, %d words) saved to %s.%s\nIt is not in the manuscript: place it with "
    .. "story draft write, or edit it there first.\n\n%s", s.id, s.scene, words, s.draft,
    missed > 0 and string.format(" The scene went on while it was written, so the last %d turn%s of it %s not in it.",
      missed, missed == 1 and "" or "s", missed == 1 and "is" or "are") or "", prose)
end

M.ACTIONS = { play = { start = play_start, turn = play_turn, show = play_show, list = play_list, ["end"] = play_end,
                       review = play_review, propose = play_propose, branch = play_branch,
                       draft = play_draft } }
M.DEFAULT = { play = "list" }
M.DESCRIPTION = "PLAY a planned scene (docs/story-play.md): play start scene=S1 as=<character> [voices=each] (the model "
  .. "plays the rest of the cast and offers choices; voices=each gives every character present a call of their own, told "
  .. "only what that character knows); play turn id=P1 choice=N | say=\"...\"; play show id= mode=text|vn "
  .. "(prose transcript or a visual-novel script); play list|review|end id=; play branch id= turn=N (a new session "
  .. "keeping turns 1..N, replayed, to play another future); play draft id= [model=] [max_tokens=] (the transcript told once as "
  .. "manuscript prose from the POV, saved beside the session, not into the manuscript); play propose id= (the session's world changes as ONE "
  .. "event proposal plus a knowledge proposal per thing learned -- play never writes canon itself)."
M.PROPS = {
  as = { type = "string", description = "play start: the character you play (default the scene's POV)" },
  voices = { type = "string", description = "play start: one (default: a single call plays the cast) or each (a call per "
    .. "character present, given only what they know)" },
  say = { type = "string", description = "play turn: what your character says or does" },
  choice = { type = "integer", description = "play turn: take choice N from the last turn" },
  turn = { type = "integer", description = "play branch: the last turn of id= to keep" },
  max_tokens = { type = "integer", description = "play draft: room for the reply (default 4000)" },
}

return M
