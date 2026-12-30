-- storyplay.lua -- the Story tab's Play view (docs/story-play.md): play a
-- planned scene as one character, with a model as the rest of the cast.
--
-- Every move is a `story play` action, the ones the agent and /story use:
-- list, start, turn, end, review, propose. This draws what is on stage, the
-- exchange so far, the choices and somewhere to answer, and keeps nothing of
-- its own but which session is open. The session lives in the book's folder,
-- so it is there again after a restart. What changed in play reaches the book
-- only as proposals, which the author decides in the Proposals view.
local core = require "core"

local sb = require "story.book"
local sm = require "story.model"
local sp = require "story.play"
local st = require "story.structure"
local wrap = require("tracker_view").wrap

local M = { SHOWN = 30 }   -- sessions listed, the newest first

-- What a model wrote goes on screen without control bytes, and as text.
local function clean(s)
  s = tostring(s or ""):gsub("\27%[[%d;?]*%a", ""):gsub("[%z\1-\9\11-\31\127]", " ")
  return utf8.len(s) and s or (s:gsub("[\128-\255]", "?"))
end
local function name_of(book, id)
  local e = sm.entity(book, id)
  return e and e.name or tostring(id)
end

-- What is under way, by book and session, so that one scene waiting on a model
-- does not hold up another.
local function key_of(b, id) return b.root .. "\0" .. tostring(id or "") end
local function busy(view, b, id) return view.play_busy ~= nil and view.play_busy[key_of(b, id)] == true end

-- One action, on a studio thread because a turn waits on a model; the window
-- goes on drawing. `after(text)` runs when it worked and the person is still
-- looking at what they started it from.
function M.run(view, a, after)
  local b, id = view:resolve_book(), view.play
  if not b or busy(view, b, id) then return end
  a.noun, a.book = "play", b.root
  view.play_busy = view.play_busy or {}
  view.play_busy[key_of(b, id)] = true
  view.play_error = nil
  local function body()
    local ok, res = pcall(require("story.core").call, a)
    view.play_busy[key_of(b, id)] = nil
    res = tostring(res)
    local now = view:resolve_book()
    if now and now.root == b.root and view.play == id then
      if not ok or res:find("^Error:") then
        view.play_unsaid = a.say
        view.play_error = res:gsub("^Error:%s*", ""):gsub("^%S+:%d+:%s*", "")
      elseif after then after(res) end
    end
    view:refresh(true)
    core.redraw = true
  end
  if not core.add_thread(body) then body() end
  view:refresh(true)
  core.redraw = true
end

function M.turn(view, choice, say)
  M.run(view, { action = "turn", id = view.play, choice = choice, say = say }, function() view.play_end = true end)
end

-- The answer field: one line, in the prompt every Studio view asks with. Words
-- a failed turn did not take are in it again.
function M.answer(view)
  local id = view.play
  core.command_view:enter("Say or do", function(text)
    if text and text:match("%S") and view.play == id then view.play_unsaid = nil; M.turn(view, nil, text) end
  end, nil, nil, view.play_unsaid)
end

local function pick(label, items, chosen)
  core.command_view:enter(label, function(text, item)
    local id = item and item.id or text
    if id and id ~= "" then chosen(id) end
  end, function(text)
    local out, needle = {}, (text or ""):lower()
    for _, it in ipairs(items) do
      if needle == "" or (it.text .. " " .. it.id):lower():find(needle, 1, true) then out[#out + 1] = it end
    end
    return out
  end)
end

-- Which scene, then who you are in it.
function M.start(view)
  local b = view:resolve_book()
  if not b then return end
  local scenes = {}
  for _, sc in ipairs(st.scenes(b.name)) do
    scenes[#scenes + 1] = { text = clean(sc.id .. "  " .. (sc.title or "")), id = sc.id, info = clean(sc.pov or "") }
  end
  pick("Play which scene", scenes, function(id)
    local sc = st.scene(b.name, id)
    if not sc then view.play_error = "no scene " .. clean(id); view:refresh(true); return end
    local cast, seen = {}, {}
    for _, who in ipairs({ sc.pov or "", table.unpack(st.cast_of(sc)) }) do
      if who ~= "" and not seen[who] then
        seen[who] = true
        cast[#cast + 1] = { text = clean(name_of(b.name, who)), id = who }
      end
    end
    pick("Play as", cast, function(who)
      M.run(view, { action = "start", scene = sc.id, as = who }, function(text)
        view.play, view.play_end = text:match("^Play (P%d+)"), true
      end)
    end)
  end)
end

function M.open(view, id)
  view.play, view.play_error, view.play_unsaid, view.scroll_y = id, nil, nil, 0
  view.play_end = id ~= nil          -- a session opens where it had got to
  view:refresh(true)
  core.redraw = true
end

-- The view's lines, and what a click on one of them does: act[i] = { id, run }.
function M.lines(view, b)
  local out, act = {}, {}
  local function put(text, id, run)
    for line in (clean(text) .. "\n"):gmatch("(.-)\n") do
      local indent = line:match("^ *")
      for _, l in ipairs(wrap(line, view.cols - 2 - #indent)) do
        out[#out + 1] = l ~= "" and indent .. l or ""
        if id then act[#out] = { id = id, run = run } end
      end
    end
  end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  local s = view.play and sp.load(b, view.play)
  if not s then
    view.play = nil
    put("Play a scene: you take one character, a model plays the others")
    put("")
    if view.play_error then put("! " .. view.play_error); put("") end
    if busy(view, b) then put("The scene is opening\u{2026}")
    elseif #st.scenes(b.name) == 0 then put("This book has no planned scenes yet (/story scene add).")
    else put("\u{25B8} Play a scene\u{2026}", "start", function() M.start(view) end) end
    local ids = sp.ids(b)
    if #ids > 0 then put(""); put("Sessions") end
    for i = #ids, math.max(1, #ids - M.SHOWN + 1), -1 do
      local id = "P" .. ids[i]
      local p = sp.load(b, id)
      local sc = p and st.scene(b.name, p.scene)
      if p then
        put(string.format("\u{25B8} %s  %s%s, as %s, %d %s, %s", id, p.scene, sc and sc.title ~= "" and (" " .. sc.title) or "",
          name_of(b.name, p.as), #p.turns, #p.turns == 1 and "turn" or "turns", p.proposal and "put forward" or p.status == "open" and "open" or "ended"),
          "open " .. id, function() M.open(view, id) end)
      end
    end
    if #ids > M.SHOWN then put(string.format("and %d older (/story play list)", #ids - M.SHOWN)) end
    return out, act
  end

  local sc = st.scene(b.name, s.scene)
  put(string.format("%s  %s%s, you are %s", s.id, s.scene, sc and sc.title ~= "" and (" " .. sc.title) or "", name_of(b.name, s.as)))
  put("\u{25C2} All sessions", "back", function() M.open(view, nil) end)
  put("")
  put("So far")
  -- the transcript `story play show` prints, without its heading and without
  -- its menu: the choices are drawn below, to be clicked
  local last = s.turns[#s.turns]
  local text, menu = sp.render_text(b.name, s):gsub("^[^\n]*\n+", ""), "\n\nChoices:"
  for i, c in ipairs(last and last.choices or {}) do menu = menu .. string.format("\n  %d. %s", i, c) end
  if text:sub(-#menu) == menu then text = text:sub(1, -#menu - 1) end
  put(text)
  put("")
  put("On stage")
  for _, who in ipairs(s.people) do
    local held = {}
    for item, by in pairs(s.world.holds) do if by == who then held[#held + 1] = name_of(b.name, item) end end
    table.sort(held)
    put("  " .. name_of(b.name, who) .. (who == s.as and " (you)" or "")
      .. (s.world.place[who] and (", at " .. name_of(b.name, s.world.place[who])) or "")
      .. (#held > 0 and (", holds " .. table.concat(held, ", ")) or "")
      .. (s.world.ended[who] and ", gone from the story" or ""))
  end
  put("")
  if view.play_error then put("! " .. view.play_error); put("") end
  if busy(view, b, s.id) then
    put("The others are answering\u{2026}")
  elseif s.status == "open" then
    put("What do you do?")
    for i, c in ipairs(last and last.choices or {}) do
      put("\u{25B8} " .. i .. ". " .. c, "choice " .. i, function() M.turn(view, i) end)
    end
    put("\u{25B8} Say or do something else\u{2026}  (enter)", "answer", function() M.answer(view) end)
    put("")
    put("\u{25B8} End the scene", "end", function() M.run(view, { action = "end", id = s.id }) end)
  else
    put("The scene has ended.")
    if s.proposal then put("What changed was put forward as " .. s.proposal .. ". Decide in Proposals.")
    elseif #s.changes > 0 or #(s.learns or {}) > 0 then
      put("What would change in the book:")
      for _, c in ipairs(s.changes) do put("  " .. c.delta) end
      for _, l in ipairs(s.learns or {}) do put("  " .. sp.learn_text(l)) end
      put("\u{25B8} Put this forward as proposals", "propose", function() M.run(view, { action = "propose", id = s.id }) end)
    else put("Nothing in the book would change.") end
  end
  return out, act
end

-- Keys, while a session is open. -> handled
function M.key(view, key)
  if not view.play then return false end
  if key == "escape" then M.open(view, nil); return true end
  if key == "return" then
    local b = view:resolve_book()
    local s = b and sp.load(b, view.play)
    if s and s.status == "open" and not busy(view, b, s.id) then M.answer(view) end
    return true
  end
  return false
end

return M
