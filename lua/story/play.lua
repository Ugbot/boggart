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

-- ---- the model ----------------------------------------------------------------------------------------
M.SYSTEM = "You run an interactive scene from a novel. The player plays ONE character; you play every other "
  .. "character present and narrate. Stay inside what the context says is true; never reveal what the leak guard "
  .. "forbids. Never speak or act for the player's character. Answer with ONE JSON object and nothing else:\n"
  .. '{"narration": "what happens, in prose, present tense", '
  .. '"lines": [{"speaker": "a cast member", "text": "what they say"}], '
  .. '"choices": ["2-4 short things the player could do next"], '
  .. '"changes": ["world changes that happened, one per string: move X to Y | X acquires Y | X loses Y | X field=value"], '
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
  local okc, text = pcall(M.model_impl, M.SYSTEM, packet(book, s, action),
    { model = opts and opts.model or s.model, max_tokens = 1200 })
  if not okc then error("the model call failed: " .. tostring(text)) end
  local r = M.parse_reply(text)
  local turn = { n = #s.turns + 1, player = action, narration = trim(r.narration), lines = {}, choices = {},
                 changes = {}, refused = {}, dropped = {} }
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
  for _, r in ipairs(t.refused) do out[#out + 1] = "  [refused] " .. r.change .. " -- " .. r.why end
  for _, d in ipairs(t.dropped) do out[#out + 1] = "  [dropped] " .. d end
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
-- reads (scene, show, narrate, say, player, menu, state).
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
  local t0 = (tonumber(sc.t) or 0) - 1e-6
  local s = { id = next_id(b), scene = sc.id, as = me.id, people = people, place = sc.place, t0 = t0,
              model = a.model, status = "open", turns = {}, changes = {}, created = os.time() }
  s.world = seed_world(b.name, people, t0)
  take_turn(b.name, s, nil, a)
  M.save(b, s)
  return string.format("Play %s: scene %s%s, you are %s.\n\n", s.id, sc.id,
    sc.title ~= "" and (" \"" .. sc.title .. "\"") or "", name_of(b.name, me.id)) .. after_turn(b.name, s, s.turns[1])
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
  local t = take_turn(b.name, s, action, a)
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
      out[#out + 1] = string.format("%s  scene %s as %s  %d turns  %d changes  [%s]%s", s.id, s.scene, s.as, #s.turns,
        #s.changes, s.status, s.proposal and ("  -> " .. s.proposal) or "")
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
  out[#out + 1] = "Session world now:\n" .. world_lines(b.name, s)
  if #s.changes > 0 then
    out[#out + 1] = "Changes this session would make to the world:"
    for _, c in ipairs(s.changes) do out[#out + 1] = string.format("  turn %d: %s", c.turn, c.delta) end
  else
    out[#out + 1] = "No changes to the world."
  end
  local refused = {}
  for _, t in ipairs(s.turns) do
    for _, r in ipairs(t.refused) do refused[#refused + 1] = string.format("  turn %d: %s -- %s", t.n, r.change, r.why) end
    for _, d in ipairs(t.dropped) do refused[#refused + 1] = string.format("  turn %d: dropped %s", t.n, d) end
  end
  if #refused > 0 then out[#out + 1] = "Refused or dropped:"; for _, r in ipairs(refused) do out[#out + 1] = r end end
  if s.proposal then
    out[#out + 1] = "Proposed as " .. s.proposal .. " (story proposal list group=play-" .. s.id .. ")"
  elseif #s.changes > 0 then
    out[#out + 1] = "Offer them for canon: story play propose id=" .. s.id
  end
  return table.concat(out, "\n")
end

-- The session's changes as one event proposal at the scene's story time. It is
-- a proposal whoever asks: the author decides with `proposal accept`, which
-- runs the model's own checks against canon at that point.
local function play_propose(a)
  local b, e = open(a); if not b then return E(e) end
  local s, le = M.load(b, a.id)
  if not s then return E(le) end
  if s.proposal then return E("session " .. s.id .. " was already proposed as " .. s.proposal) end
  if #s.changes == 0 then return E("session " .. s.id .. " changed nothing in the world") end
  local sc = st.scene(b.name, s.scene)
  local deltas = {}
  for _, c in ipairs(s.changes) do deltas[#deltas + 1] = c.delta end
  local summary = string.format("played scene %s as %s (%s, %d turns)", s.scene, s.as, s.id, #s.turns)
  local id, pe = sm.propose(b.name, { kind = "event", action = "add", origin = "play", grp = "play-" .. s.id,
    payload = { t = sc and tonumber(sc.t) or s.t0, scene = s.scene, summary = summary, deltas = deltas, source = "play " .. s.id },
    summary = string.format("t=%s %s [%s]", tostring(sc and sc.t), summary, table.concat(deltas, "; ")) }, b.root)
  if not id then return E(tostring(pe)) end
  sm.export(b.name, b.root)
  s.proposal = id
  if s.status == "open" then s.status = "ended" end
  M.save(b, s)
  return string.format("Proposed %s: %s\n(Canon changes only when the author accepts it: /story proposal accept ids=%s)",
    id, table.concat(deltas, "; "), id)
end

M.ACTIONS = { play = { start = play_start, turn = play_turn, show = play_show, list = play_list, ["end"] = play_end,
                       review = play_review, propose = play_propose } }
M.DEFAULT = { play = "list" }
M.DESCRIPTION = "PLAY a planned scene (docs/story-play.md): play start scene=S1 as=<character> (the model plays the "
  .. "rest of the cast and offers choices); play turn id=P1 choice=N | say=\"...\"; play show id= mode=text|vn "
  .. "(prose transcript or a visual-novel script); play list|review|end id=; play propose id= (the session's world "
  .. "changes as ONE event proposal -- play never writes canon itself)."
M.PROPS = {
  as = { type = "string", description = "play start: the character you play (default the scene's POV)" },
  say = { type = "string", description = "play turn: what your character says or does" },
  choice = { type = "integer", description = "play turn: take choice N from the last turn" },
}

return M
