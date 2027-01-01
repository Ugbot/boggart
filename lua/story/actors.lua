-- story/actors.lua -- play with one voice per cast member (docs/story-play.md,
-- "One voice each"): an opt-in mode of story/play.lua in which every character
-- present answers in a model call of their own.
--
-- The point is what each call is NOT given. One call playing the whole cast
-- has read every secret in the scene and can only be asked not to use them; a
-- character's own call never sees what that character does not know. So the
-- packet here is not the drafter's context: that one carries the scene's plan
-- (what is about to happen), the POV's knowledge and a leak guard that spells
-- out the very secrets it forbids. An actor gets their own profile, the facts
-- they know, public facts about what is in front of them, and what they have
-- seen and heard since the scene opened.
--
-- Seen and heard is by place: the scene is one room until someone leaves it.
-- Where a character is planned to be just before the scene does not count (the
-- plan often moves the cast there without saying so); a move made in play does.
local sm = require("story.model")
local dec = require("story.decode")
local M = {}

local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function name_of(book, id)
  local e = sm.entity(book, id)
  return e and e.name or id
end

M.SYSTEM = "You play ONE character in an interactive scene from a novel. Other characters are played by others, and one "
  .. "by the player. You are told everything your character knows; if something is not there, your character does not "
  .. "know it: never state it, hint at it or guess it right. Speak and act only as your character. Answer with ONE JSON "
  .. "object and nothing else:\n"
  .. '{"action": "what others can see your character do, third person, present tense, no thoughts; may be empty", '
  .. '"say": "what your character says aloud; may be empty", '
  .. '"choices": ["0-2 short things the player could do in answer"], '
  .. '"changes": ["world changes your character made, one per string: move X to Y | X acquires Y | X loses Y | X field=value"], '
  .. '"tells": ["a fact from your list that your character just told someone, by its id: F3 to Y"], '
  .. '"end": false}'

-- ---- who can perceive whom --------------------------------------------------------------------------------
local HERE = "(here)"

-- Where everyone was when turn n began. HERE until a move made in play.
local function places(s, n)
  local at = {}
  for _, who in ipairs(s.people) do at[who] = HERE end
  for _, c in ipairs(s.changes) do
    if c.turn < n then
      local who, to = tostring(c.delta):match("^move (%S+) to (%S+)$")
      if who then at[who] = to == s.place and HERE or to end
    end
  end
  return at
end
M.places = places

local function with(at, a, b) return a == b or (at[a] ~= nil and at[a] == at[b]) end

local function present_with(s, who, at)
  local out = {}
  for _, p in ipairs(s.people) do
    if with(at, who, p) and not s.world.ended[p] then out[#out + 1] = p end
  end
  return out
end

-- What `who` saw and heard of one turn, as lines of transcript.
local function perceived(book, s, t, who)
  local at, out = places(s, t.n), {}
  if t.player and with(at, who, s.as) then out[#out + 1] = string.format("%s: %s", name_of(book, s.as), t.player) end
  for _, act in ipairs(t.acts or {}) do
    if with(at, who, act.who) then out[#out + 1] = act.text end
  end
  for _, l in ipairs(t.lines or {}) do
    if with(at, who, l.speaker) then out[#out + 1] = string.format("%s: \"%s\"", name_of(book, l.speaker), l.text) end
  end
  return out
end

-- ---- what a character knows ---------------------------------------------------------------------------------
-- Facts `who` holds: learned in canon or the plan before the scene, or in this
-- session. -> { rows }, { id = true }
function M.knows(book, s, who)
  local out, have = {}, {}
  local function add(f)
    if f and f.status == "canon" and not have[f.id] then have[f.id] = true; out[#out + 1] = f end
  end
  for _, k in ipairs(sm.known(book, who, s.t0, { planned = true })) do add(sm.fact(book, k.fact)) end
  for _, l in ipairs(s.learns or {}) do if l.who == who then add(sm.fact(book, l.fact)) end end
  return out, have
end

-- Public facts about the people and the place in front of them, and about
-- nobody in particular. Anything secret or still withheld is left out here
-- even when it is about `who`: a character can be the last to know.
local function public(book, s, present, have)
  local about = {}
  for _, p in ipairs(present) do about[p] = true end
  if s.place then about[s.place] = true end
  local pos = tonumber(s.pos)
  local out = {}
  for _, f in ipairs(sm.facts_at(book, s.t0, { visibility = "public" })) do
    if not have[f.id] and (not f.subject or about[f.subject]) and f.modality == "true"
       and (not f.withhold_until or (pos and f.withhold_until <= pos)) then
      out[#out + 1] = f
    end
  end
  return out
end

M.TRANSCRIPT_TURNS = 12

-- The whole of what one actor is told. `turn` is the turn being played, with
-- what the actors before this one just did.
function M.packet(book, s, who, turn, at)
  local present = present_with(s, who, at)
  local me = sm.entity(book, who) or {}
  local parts = { "## You are " .. name_of(book, who) .. (trim(me.body) ~= "" and ("\n" .. trim(me.body)) or "") }

  local own = {}
  local place = at[who] == HERE and s.place or at[who]
  if place and place ~= HERE then own[#own + 1] = "You are at " .. name_of(book, place) .. "." end
  local held = {}
  for it, h in pairs(s.world.holds) do if h == who then held[#held + 1] = name_of(book, it) .. " (" .. it .. ")" end end
  table.sort(held)
  if #held > 0 then own[#own + 1] = "You hold: " .. table.concat(held, ", ") .. "." end
  local others = {}
  for _, p in ipairs(present) do
    if p ~= who then others[#others + 1] = name_of(book, p) .. " (" .. p .. (p == s.as and ", the player's character" or "") .. ")" end
  end
  own[#own + 1] = #others > 0 and ("With you: " .. table.concat(others, ", ") .. ".") or "You are alone."
  parts[#parts + 1] = "## Now\n" .. table.concat(own, "\n")

  local known, have = M.knows(book, s, who)
  local rows = {}
  for _, f in ipairs(known) do rows[#rows + 1] = "- " .. f.id .. ": " .. f.body end
  for _, f in ipairs(public(book, s, present, have)) do rows[#rows + 1] = "- " .. f.id .. ": " .. f.body .. " (common knowledge)" end
  parts[#parts + 1] = "## What you know\n" .. (#rows > 0 and table.concat(rows, "\n") or "Nothing beyond what you see.")

  local seen = {}
  for i = math.max(1, #s.turns - M.TRANSCRIPT_TURNS + 1), #s.turns do
    for _, l in ipairs(perceived(book, s, s.turns[i], who)) do seen[#seen + 1] = l end
  end
  if #seen > 0 then parts[#parts + 1] = "## What you have seen and heard\n" .. table.concat(seen, "\n") end
  local just = perceived(book, s, turn, who)
  parts[#parts + 1] = "## Just now\n" .. (#just > 0 and table.concat(just, "\n") or "The scene opens.")
    .. "\n\nWhat do you do and say?"
  return table.concat(parts, "\n\n")
end

-- ---- one actor's answer, checked and kept ----------------------------------------------------------------------
local function strings(v) return type(v) == "table" and v or (type(v) == "string" and trim(v) ~= "" and { v } or {}) end

-- What an actor may report of the player's character: things that follow from
-- what the player just said they do. Not how they feel, and not their death.
local OF_PLAYER = { move = true, acquire = true, lose = true }

local function keep(P, book, s, turn, who, r, at)
  local function refuse(what, why) turn.refused[#turn.refused + 1] = { change = tostring(what), why = why } end
  -- prose in place of JSON comes back as narration: it is what they did
  local act = trim(type(r.action) == "string" and r.action or (type(r.narration) == "string" and r.narration) or "")
  if act ~= "" then turn.acts[#turn.acts + 1] = { who = who, text = act } end
  if type(r.say) == "string" and trim(r.say) ~= "" then turn.lines[#turn.lines + 1] = { speaker = who, text = trim(r.say) } end
  -- the one-call shape, from a model that slips into it: own lines only
  for _, l in ipairs(type(r.lines) == "table" and r.lines or {}) do
    local e = type(l) == "table" and l.speaker and sm.resolve1(book, tostring(l.speaker))
    local txt = type(l) == "table" and trim(l.text) or ""
    if e and e.id == who then
      if txt ~= "" then turn.lines[#turn.lines + 1] = { speaker = who, text = txt } end
    else
      turn.dropped[#turn.dropped + 1] = string.format("%s spoke for %s: \"%s\"", who, tostring(type(l) == "table" and l.speaker), txt)
    end
  end
  for _, c in ipairs(strings(r.choices)) do
    if type(c) == "string" and trim(c) ~= "" and #turn.choices < 5 then turn.choices[#turn.choices + 1] = trim(c) end
  end
  for _, c in ipairs(strings(r.changes)) do
    -- an actor answers for their own character, and for what the player's
    -- character just did with them (nobody else is asked about the player)
    local d = sm.parse_delta(tostring(c))
    local e = d and d.entity and sm.resolve1(book, d.entity)
    if e and e.id ~= who and not (e.id == s.as and OF_PLAYER[d.op]) then
      refuse(c, who .. " cannot act for " .. e.id)
    else
      local norm, why = P.apply_change(book, s, c)
      if norm then
        turn.changes[#turn.changes + 1] = norm
        s.changes[#s.changes + 1] = { turn = turn.n, delta = norm }
      else
        refuse(c, why)
      end
    end
  end
  local _, have = M.knows(book, s, who)
  for _, f in ipairs(public(book, s, present_with(s, who, at), have)) do have[f.id] = true end
  for _, c in ipairs(strings(r.tells)) do
    local fid, to_s = tostring(c):match("^%s*([Ff]%d+)%s+to%s+(.-)%s*$")
    local to, te
    if to_s then to, te = sm.resolve1(book, to_s) end
    local f = fid and sm.fact(book, fid:upper())
    if not fid then refuse(c, "cannot read telling (F3 to Y)")
    elseif not to then refuse(c, te)
    elseif not f or not have[f.id] then refuse(c, who .. " does not know " .. fid:upper())
    elseif to.id ~= who and not with(at, who, to.id) then refuse(c, to.id .. " is not there to hear it")
    else
      local l, why = P.apply_learn(book, s, to.id .. " learns " .. f.id .. " from " .. who)
      if l then
        l.turn = turn.n
        turn.learns[#turn.learns + 1] = P.learn_text(l)
        s.learns[#s.learns + 1] = l
      elseif not why:find("already", 1, true) then   -- saying again what they know is only talk
        refuse(c, why)
      end
    end
  end
end

-- One turn: a call per character who is with the player, in cast order, each
-- hearing the ones before. One that fails is recorded on the turn and the
-- others play on; only when nobody answers does the turn fail, unsaved.
function M.take_turn(P, book, s, action, opts)
  local turn = { n = #s.turns + 1, player = action, narration = "", acts = {}, lines = {}, choices = {},
                 changes = {}, learns = {}, refused = {}, dropped = {}, failed = {} }
  local at = places(s, turn.n)
  local cast = {}
  for _, who in ipairs(s.people) do
    if who ~= s.as and not s.world.ended[who] and with(at, who, s.as) then cast[#cast + 1] = who end
  end
  if #cast == 0 then
    error("nobody is with " .. s.as .. " to answer; end the session, or branch from an earlier turn", 0)
  end
  local answered, ending = 0, 0
  for _, who in ipairs(cast) do
    local okc, text, stop = pcall(P.model_impl, M.SYSTEM, M.packet(book, s, who, turn, at),
      { model = opts and opts.model or s.model, max_tokens = require("story.draft").SHORT_TOKENS })
    local why = not okc and tostring(text) or dec.cut(stop) and dec.CUT or (trim(text) == "" and "an empty answer") or nil
    if why then
      turn.failed[#turn.failed + 1] = { who = who, why = (why:gsub("%s+", " ")):sub(1, 200) }
    else
      local r = P.parse_reply(text)
      keep(P, book, s, turn, who, r, at)
      answered = answered + 1
      if r["end"] == true then ending = ending + 1 end
    end
  end
  if answered == 0 then
    error("no character answered: " .. turn.failed[1].who .. ": " .. turn.failed[1].why, 0)
  end
  -- the renderers and the draft read narration; acts says whose each part is
  local parts = {}
  for _, x in ipairs(turn.acts) do parts[#parts + 1] = x.text end
  turn.narration = table.concat(parts, " ")
  s.turns[#s.turns + 1] = turn
  -- one character thinking the scene is over does not end it for the others
  if ending == #cast then s.status = "ended" end
  return turn
end

return M
