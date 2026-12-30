-- talk.lua -- talk mode: the ordinary chat, spoken (docs/voice-talk.md).
--
-- While it is on the microphone stays open. What is said goes into the composer
-- at the caret, exactly as dictation does; when the speaker pauses it is sent
-- the way Enter sends it; the reply is read aloud as it is written; and a key,
-- a click or speaking stops the reading at once. Nothing here is modal: the
-- composer, the slash commands, the approvals and the Stop button work as ever.
--
-- What is sent without a key being pressed is only ever speech. Words somebody
-- typed, or put right after dictating them, wait for Enter, and so does
-- anything that would be a command. A spoken sentence never answers an approval.
--
-- It is off until somebody turns it on, and it is never remembered: the next
-- window starts with it off. The microphone is closed while the window is not
-- in front.
--
-- In a book, ending a talk puts what the author agreed to in front of them as
-- proposals (lua/story/talk.lua). Canon changes when they accept one.
local core = require "core"
local keymap = require "core.keymap"
local Object = require "core.object"
local style = require "core.style"
local ours = require "talk"

local Talk = Object:extend()

-- How long a pause ends an utterance. Longer than the gap somebody leaves while
-- they look for a word; BOGGART_VOICE_SILENCE_MS sets it, as for dictation.
Talk.SILENCE_MS = 1200
-- How late the end of a reading may still be heard: sound on its way out of the
-- loudspeaker, and the recogniser's own time.
Talk.SLACK_S = 0.8
Talk.TICK_S = 0.05
Talk.now = function() return system.get_time() end

local function silence_ms()
  return tonumber(os.getenv("BOGGART_VOICE_SILENCE_MS") or "") or Talk.SILENCE_MS
end

-- The book this conversation is about, or nil.
local function book_here()
  local ok, sb = pcall(require, "story.book")
  if not ok then return nil end
  local okb, b = pcall(sb.resolve, nil)
  return okb and b or nil
end

function Talk:new(view, speak)
  self.view, self.speak = view, speak
  self.session = bog.session and bog.session.id
  self.book = book_here()
  self.log = {}              -- { ue = the user entry, text, by_hand, reply = text }
  self.read = {}             -- the words read aloud while this microphone was open
  self.aloud = false         -- a reply is being read
  self.spoken, self.ready = nil, false
  self.on = {
    bog.events.on("speak:chunk", function(_, e) self:chunk(e and e.text) end),
    bog.events.on("speak:state", function(_, e)
      if not (e and e.speaking) and self.aloud then self.aloud, self.read_end = false, Talk.now() end
    end),
  }
end

-- ---- on and off ----------------------------------------------------------------

-- Turn talk mode on in `view`. Says why, in the chat, when it cannot.
function Talk.start(view)
  if core.talking then core.talking:stop() end
  local ok, speak = pcall(require, "speak")
  if not ok then view:push("error", "talk: read aloud is not available"); return end
  if not view:voice_ready() then return end
  if voice.listening() then view:voice_stop_apply() end
  view:ptt_release()
  view.ptt = nil
  local self = Talk(view, speak)
  view.talk, core.talking = self, self
  view:set_edit_mode("insert")
  if not self:open_mic() then return end
  view:push("system", "Talk is on. Say something, then pause: it is sent, and the reply is read aloud. "
    .. "A key, a click or speaking stops the reading. What you type waits for Enter. "
    .. "The microphone stays open while this window is in front; click Talk to end."
    .. (self.book and " What you agree on is then put forward for the book, for you to accept." or ""))
  core.add_thread(function()
    while core.talking == self do
      local ok, e = pcall(self.tick, self)
      if not ok then self:fail(e) end
      coroutine.yield(Talk.TICK_S)
    end
  end)
  return self
end

function Talk:stop(why)
  if core.talking ~= self then return end
  self.view:voice_stop_apply()            -- what was half said stays in the composer
  if self.aloud or self.view.read_token then self.speak.stop() end
  core.talking, self.view.talk = nil, nil
  for _, h in ipairs(self.on) do bog.events.off(h) end
  self:watch_question()
  Talk.last = self
  self.view:push("system", why and ("Talk is off: " .. why) or "Talk is off.")
  if self.book then self:keep() end
  core.redraw = true
end

-- Something here broke: the microphone is closed whatever else happens.
function Talk:fail(e)
  pcall(voice.stop)
  self.view.voice = nil
  core.log_quiet("talk: %s", tostring(e))
  pcall(self.stop, self, "it ran into an error: " .. tostring(e))
  core.talking, self.view.talk = nil, nil
end

function Talk.toggle(view)
  if view.talk then view.talk:stop() else Talk.start(view) end
  core.redraw = true
end

-- ---- the microphone ---------------------------------------------------------------

function Talk:open_mic()
  local ok, err = self.view:voice_open({ silence_ms = silence_ms(), source = "mic" })
  if not ok then self:stop(tostring(err):gsub("^voice: ", "")); return false end
  self.read = self.aloud and ours.words(self.chunk_text) or {}
  self.cut, self.heard_reading = false, false
  return true
end

-- A piece of the reply starts to play.
function Talk:chunk(text)
  local v = self.view.voice
  if not self.aloud then
    -- somebody is speaking already: this reply does not start over them. (Not
    -- stopped here: speak.lua is in the middle of starting it.)
    if v and v.len > 0 then self.hush_next = true end
    if not self.heard_reading then self.read = {} end
    self.cut = false
  end
  self.aloud, self.chunk_text = true, tostring(text or "")
  for _, w in ipairs(ours.words(self.chunk_text)) do self.read[#self.read + 1] = w end
end

-- What the recogniser has for this utterance so far, less the reply it may have
-- heard being read. kind: "partial", "final" (the speaker paused) or "stop" (the
-- microphone was closed by hand).
function Talk:mine(text, kind)
  local v = self.view.voice
  local late = Talk.now() > (self.read_end or 0) + Talk.SLACK_S
  -- The reading ended a while ago and none of it was heard: headphones. All of
  -- this is the person's, though they may answer in the reply's own words.
  if not self.aloud and not self.cut and not self.heard_reading and late then self.read = {} end
  if #self.read > 0 then
    local rest, matched = ours.rest(text, self.read)
    if matched > 0 then self.heard_reading = true end
    if not self.cut and not ours.interrupts(rest) then
      if self.aloud then return "" end
      -- An utterance that ended when the reading did was the reading, misheard.
      local ended = Talk.now() - (kind == "final" and silence_ms() / 1000 or 0)
      if kind ~= "partial" and ended <= (self.read_end or 0) + Talk.SLACK_S then return "" end
    elseif self.aloud then
      self.cut = true
      self:hush()
    end
    text = rest
  end
  if text == "" then return text end
  if v.len == 0 and not v.taken then
    -- the first words: they go where the caret is now, not where it was when
    -- the microphone opened
    self.view:voice_anchor()
    v.base = v.snap
    v.lead = v.snap:sub(v.pos - 1, v.pos - 1):match("%S") ~= nil
  end
  return (v.lead and " " or "") .. text
end

-- An utterance is over and in the composer. It may be sent when everything in
-- the composer was spoken: v is its span.
function Talk:utterance(v)
  if v.len == 0 or v.taken then return end
  local all, base = self.view:input_text(), v.base or ""
  if base:match("%S") and base ~= self.spoken then return end
  if all:sub(1, v.pos - 1) .. all:sub(v.pos + v.len) ~= base then return end
  self.spoken, self.ready, self.choice = all, true, bog.choice
end

function Talk:send()
  local view = self.view
  if view:input_text() ~= self.spoken then self.ready = false; return end   -- edited since: theirs to send
  if view.voice and view.voice.len > 0 then return end                      -- and still speaking
  if bog.choice then
    -- said before the question was asked, so not an answer to it
    if bog.choice ~= self.choice then self.ready = false; return end
  elseif view.busy then
    return                                   -- goes when the reply is written
  end
  self.ready = false
  if self.spoken:match("^%s*[/!]") then
    view:push("system", "Not sent by itself, because it would run as a command. Press Enter to run it.")
    return
  end
  self.spoken = nil
  view:send()
end

-- ---- the reading --------------------------------------------------------------------

function Talk:hush()
  self.hush_next = nil
  if self.speak.speaking() ~= nil then self.speak.stop() end
end

-- core.on_event asks before it handles anything: a key or a click, wherever it
-- goes, stops the reading. Returns what to do afterwards, so that a click on
-- "Stop" or on another reply's "Read aloud" still means what it says.
function Talk:before_input(type, key)
  if not self.aloud then return end
  if type ~= "mousepressed" and type ~= "textinput"
     and not (type == "keypressed" and not keymap.is_modkey(key)) then return end
  local was = self.speak.speaking()
  return function() if self.speak.speaking() == was then self:hush() end end
end

-- ---- each moment ----------------------------------------------------------------------

function Talk:tick()
  local view = self.view
  local id = bog.session and bog.session.id
  if self.session == nil then self.session = id end      -- a new chat gets its id with its first turn
  if id ~= self.session then return self:stop("this is another chat") end
  if not core.root_view.root_node:get_node_for_view(view) then return self:stop("its chat was closed") end
  self:watch_question()
  if self.hush_next then self:hush() end
  if core.window_focused == false then
    if view.voice then view:voice_stop_apply() end
    return
  end
  if view.voice and not voice.listening() then
    -- the recogniser has finished. Its last words may still be on their way;
    -- if none come there were none (a cough, a door), and it starts again.
    local ok, uv = pcall(require, "uv")
    if ok then pcall(uv.run, "nowait") end
    if view.voice then voice.stop(); view.voice = nil end
  end
  if self.ready then self:send() end
  if core.talking == self and not view.voice then self:open_mic() end
end

function Talk:label()
  local view = self.view
  local state = "listening"
  if core.window_focused == false then state = "paused"
  elseif self.aloud then state = "reading"
  elseif view.busy and not view.pending then state = "thinking"
  elseif not self.ready and not (view.voice and view.voice.len > 0)
     and view:input_text():match("%S") then state = "Enter sends" end
  return "\u{25CF} Talk: " .. state
end

-- The composer's pill.
function Talk.item(view)
  local t = view.talk
  return { label = t and t:label() or "\u{1F4AC} Talk", command = "agent:talk-toggle",
    tone = t and (style.warn or style.accent) or nil }
end

-- ---- what was said, for the book ----------------------------------------------------------

-- A turn begins. by_hand: the person at this window said, typed or clicked it.
function Talk:asked(ue, text, by_hand) self.log[#self.log + 1] = { ue = ue, text = text, by_hand = by_hand } end

-- A question the agent stopped to ask, once it is answered: said, typed or
-- clicked, the answer is part of what was agreed. (One asked after the turn is
-- answered with a turn of its own.)
function Talk:watch_question()
  local q = self.question
  if bog.choice == q then return end
  self.question = bog.choice
  local answer = q and q.decision and not q.after_turn and require("choose").format_user_reply(q, q.decision)
  if answer then
    self.log[#self.log + 1] = { reply = tostring(q.prompt or "") }
    self.log[#self.log + 1] = { text = answer, by_hand = true }
  end
end

local function reply_to(view, ue)
  local out, after = {}, false
  for _, e in ipairs(view.entries) do
    if after and e.role == "user" then break end
    if after and e.role == "assistant" then out[#out + 1] = e.text or "" end
    if e == ue then after = true end
  end
  return table.concat(out, "\n")
end

-- The turn is over: take down what was answered while it is still on screen.
function Talk:answered()
  for i = #self.log, 1, -1 do
    local t = self.log[i]
    if t.ue then t.reply = t.reply or reply_to(self.view, t.ue); return end
  end
end

-- Put what the author agreed to forward as proposals. Only what was said since
-- the last time, so doing it twice proposes nothing twice.
function Talk:keep()
  local view = self.view
  if self.keeping then return end
  local turns = {}
  for i, t in ipairs(self.log) do
    turns[i] = { [t.by_hand and "you" or "other"] = t.text, reply = t.reply or reply_to(view, t.ue) }
  end
  if #turns == 0 then return end
  self.keeping = true
  local line = view:push("system", "Reading the talk for what you agreed\u{2026}")
  local function body()
    local ok, text, err = pcall(function() return require("story.talk").keep(self.book, turns) end)
    self.keeping = nil
    if ok and text then
      for _ = 1, #turns do table.remove(self.log, 1) end
      line.text = text
    else
      line.role = "error"
      line.text = "talk: " .. tostring(ok and err or text) .. "\n/voice keep tries again"
    end
    line._layout, line._inc = nil, nil
    core.redraw = true
  end
  -- the call waits on the network: a studio thread, as /compact runs
  if not core.add_thread(body) then body() end
end

-- /voice keep: now, without ending the talk; or again, after one that failed.
function Talk.keep_now(view)
  local t = view.talk or Talk.last
  if not (t and t.view == view and #t.log > 0) then
    view:push("system", "talk: nothing has been said since the last time")
  elseif not t.book then
    view:push("system", "talk: this project is not a book (/story book init), so there is nowhere to keep it")
  else
    t:keep()
  end
end

return Talk
