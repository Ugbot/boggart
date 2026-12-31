-- browserlive.lua -- a browser session's page as pictures, and a person's hands
-- on it. The two routes a pane that shows the page itself needs
-- (lua/browser.lua, M.install): POST /browser/<session>/frames, a stream of
-- pictures, and POST /browser/<session>/input, raw pointer, wheel and key events.
--
-- It is the same page the agent drives. Chrome draws it whether or not anybody
-- looks and gives the pictures away over DevTools (Page.startScreencast): one
-- for every change, none while the page rests, and no more than it has been
-- told were taken.
--
-- What bounds it:
--   - nobody watching: no screencast and no picture kept.
--   - one picture on its way per viewer. The next is sent when the socket has
--     taken all of the last, and it is then the newest there is; those between
--     are dropped. A viewer that stops reading holds one picture and no more,
--     and is let go after STALL_S.
--   - Chrome is told a picture was taken when some viewer took it, so while
--     every viewer is behind Chrome stops drawing pictures too.
--   - a page has one size, whoever watches. The last viewer to ask for one sets
--     it (it asks when its pane opens, changes size or is used); the others show
--     the same picture smaller or larger. It keeps that size with nobody there.
--
-- Everything here runs in callbacks on the one loop and nothing waits.
local uv = require("uv")
local json = require("json")
local b64 = require("b64")

local M = {}

M.QUALITY = { 80, 60, 40, 25 } -- JPEG: the first, then what is tried when a picture is too large
M.MAX_FRAME = 3500000          -- longest picture sent, in base64 characters (a client takes 4 MiB)
M.MAX_PIXELS = 8500000         -- a 4K screen; a larger pane gets fewer pixels per point
M.MAX_VIEWERS = 16             -- per session
M.STALL_S = 30                 -- a viewer that takes nothing for this long is let go
M.SETTLE_MS, M.SETTLE_TRIES = 50, 8 -- after a new size, until the page is seen in it
M.LOOK_MS = 2000               -- how often a resting page looks for viewers that went away
M.MAX_EVENTS, M.MAX_TEXT = 64, 65536 -- one input request
M.MAX_WAITING = 512            -- input the page has not answered yet
M.ANSWER_MS = 250              -- an input request is answered by now, whatever the page is doing

local Live = {}
Live.__index = Live

-- One counter for every session, so a session closed and opened again under its
-- name never shows a viewer a number it has already seen.
local seq, viewers_made = 0, 0

-- of(browser) -> its Live, made at the first call
function M.of(b)
  b.live = b.live or setmetatable({ b = b, viewers = {}, unanswered = {}, level = 1, waiting = 0 }, Live)
  return b.live
end

local function stop_timer(self, name)
  local t = self[name]
  if t then
    t:stop()
    if not t:is_closing() then t:close() end
    self[name] = nil
  end
end

-- ---- pictures -----------------------------------------------------------------

-- Two in flight, because one alone halves the rate (each picture then waits for
-- a round trip). sendLastFrame makes Chrome keep the newest picture it could not
-- send and send it on the next acknowledgement. A Chrome that knows neither
-- sends three and then forgets what it could not send: see _deliver.
function Live:_cast()
  self.unanswered = {}
  self.casting = self.b:post("Page.startScreencast", { format = "jpeg", quality = M.QUALITY[self.level],
    everyNthFrame = 1, maxFramesInFlight = 2, sendLastFrame = true }) == true
end

function Live:_recast()
  self.b:post("Page.stopScreencast")
  self:_cast()
end

function Live:_rest()
  if self.casting then self.b:post("Page.stopScreencast") end
  self.casting, self.picture, self.unanswered = false, nil, {}
  stop_timer(self, "retry"); stop_timer(self, "look"); stop_timer(self, "settling")
end

local function drop(self, v)
  self.viewers[v] = nil
  if next(self.viewers) == nil then self:_rest() end
end

-- Viewers whose stream has ended leave nothing behind.
function Live:_prune()
  for v in pairs(self.viewers) do
    if self.server:clients(v.channel) == 0 then drop(self, v) end
  end
end

local function tell(self, message)
  local text = json.encode(message)
  for v in pairs(self.viewers) do self.server:broadcast("message", text, v.channel) end
end

-- Send the newest picture to every viewer that has room and has not had it.
function Live:_deliver()
  local taken, behind = false, false
  local now = uv.now()
  for v in pairs(self.viewers) do
    if self.server:clients(v.channel) == 0 then drop(self, v)
    elseif self.picture and v.seen < self.seq then
      if self.server:backlog(v.channel) > 0 then
        v.behind = v.behind or now
        if now - v.behind >= M.STALL_S * 1000 then
          self.server:close_streams(v.channel)
          drop(self, v)
        else behind = true end
      else
        v.seen, v.behind, taken = self.seq, nil, true
        self.server:broadcast("message", self.picture, v.channel)
      end
    end
  end
  if taken then
    self.pause = nil
    if #self.unanswered >= 3 then
      -- a Chrome without sendLastFrame has stopped and lost what came after:
      -- starting again gives the page as it is now
      self:_recast()
    else
      for _, id in ipairs(self.unanswered) do self.b:post("Page.screencastFrameAck", { sessionId = id }) end
      self.unanswered = {}
    end
  end
  -- Nothing says when a socket has drained, so look again: soon at first, then
  -- less and less often for a viewer that has stopped reading.
  if behind and not self.retry then
    self.pause = math.min(250, (self.pause or 2) * 2)
    self.retry = uv.new_timer()
    self.retry:start(self.pause, 0, function() stop_timer(self, "retry"); self:_deliver() end)
  end
end

-- The size in pixels that a JPEG says it has.
local function pixels(data)
  local ok, b = pcall(b64.decode, data:sub(1, 1368))
  local at = 3
  while ok and b and at + 8 <= #b and b:byte(at) == 0xff do
    local mark, len = string.unpack(">BI2", b, at + 1)
    if mark == 0xc0 or mark == 0xc1 or mark == 0xc2 then
      local h, w = string.unpack(">I2I2", b, at + 5)
      return w, h
    end
    at = at + 2 + len
  end
end

-- After a change of size Chrome sends the page as it was, fitted into the new
-- window, and calls it the new size. The page as it is follows, unless nothing on
-- it moves: then often nothing does. So for a while after the change pictures of
-- another size are passed over, and the screencast is started again until one is
-- right. Once in any case: a page that only changed its scale fits exactly.
function Live:_settle(tries)
  stop_timer(self, "settling")
  self.fits = false
  self.settling = uv.new_timer()
  self.settling:unref()
  self.settling:start(M.SETTLE_MS * (tries + 1), 0, function()
    stop_timer(self, "settling")
    if not self.casting or tries > 0 and self.fits then return end
    if tries < M.SETTLE_TRIES then self:_settle(tries + 1) end -- or take what comes
    self:_recast()
  end)
end

-- Page.screencastFrame
function Live:frame(p)
  if not self.casting or type(p.data) ~= "string" then return end
  if self.settling then
    local w, h = pixels(p.data)
    local s = self.b.size
    if w and (math.abs(w - s.width * s.scale) > 2 or math.abs(h - s.height * s.scale) > 2) then
      self.b:post("Page.screencastFrameAck", { sessionId = p.sessionId })
      return
    end
    self.fits = true
  end
  self.unanswered[#self.unanswered + 1] = p.sessionId
  if #p.data > M.MAX_FRAME then
    if M.QUALITY[self.level + 1] then self.level = self.level + 1; self:_recast(); return end
    self.b:post("Page.screencastFrameAck", { sessionId = table.remove(self.unanswered) })
    if not self.refused then self.refused = true; tell(self, { problem = "the page's picture is too large to send" }) end
    return
  end
  local size, meta = self.b.size, p.metadata or {}
  seq = seq + 1
  self.seq, self.refused = seq, nil
  self.picture = json.encode{ seq = seq, width = size and size.width or meta.deviceWidth,
    height = size and size.height or meta.deviceHeight, scale = size and size.scale or 1,
    format = "jpeg", data = p.data }
  self:_deliver()
end

-- ---- the page's size -------------------------------------------------------------

local function number(v, least, most) return type(v) == "number" and v == v and v >= least and v <= most end

-- A size is in points, and scale is pixels per point (2 on a Retina screen).
local function wanted(v)
  if type(v) ~= "table" then return nil, "size needs width, height and scale" end
  if not (number(v.width, 64, 8192) and number(v.height, 64, 8192)) then return nil, "width and height must be 64 to 8192 points" end
  if v.scale ~= nil and not number(v.scale, 0.5, 4) then return nil, "scale must be 0.5 to 4" end
  local w, h, scale = math.floor(v.width), math.floor(v.height), v.scale or 1
  return { width = w, height = h, scale = math.min(scale, math.sqrt(M.MAX_PIXELS / (w * h))) }
end

-- Chrome draws screencast pictures at the size of its window, one pixel to a
-- point, whatever deviceScaleFactor says. So the window is made scale times as
-- large first, and then the page is laid out at the size asked for and drawn
-- scale times as large into it. Input positions are then in window pixels:
-- everything that sends one multiplies by browser.size.scale.
function Live:_size(s)
  local b, was = self.b, self.b.size
  if was and was.width == s.width and was.height == s.height and was.scale == s.scale then return true end
  local w, h = math.floor(s.width * s.scale + 0.5), math.floor(s.height * s.scale + 0.5)
  local ok, err = b:post("Emulation.setDeviceMetricsOverride", { width = w, height = h, deviceScaleFactor = 1, mobile = false })
  if ok then
    ok, err = b:post("Emulation.setDeviceMetricsOverride", { width = s.width, height = s.height,
      deviceScaleFactor = s.scale, scale = s.scale, mobile = false, dontSetVisibleSize = true })
  end
  if not ok then return nil, err end
  b.size = s
  self:_settle(0)
  if self.level > 1 then self.level = 1; if self.casting then self:_recast() end end
  return true
end

-- ---- viewers ----------------------------------------------------------------------

-- watch(server, opts) -> channel, first message | nil, err, code. The caller
-- answers its request with that stream; pictures follow on it.
function Live:watch(server, opts)
  local size, err
  if opts.width ~= nil or opts.height ~= nil or opts.scale ~= nil then
    size, err = wanted(opts)
    if not size then return nil, err, "bad_request" end
  end
  self.server = server
  self:_prune()
  local n = 0
  for _ in pairs(self.viewers) do n = n + 1 end
  if n >= M.MAX_VIEWERS then return nil, "this page already has " .. n .. " viewers", "busy" end
  if size then
    local ok, serr = self:_size(size)
    if not ok then return nil, serr, "browser" end
  end
  if not self.casting then self:_cast() end
  if not self.casting then return nil, "the page is gone (its tab was closed)", "browser" end
  viewers_made = viewers_made + 1
  local v = { channel = "browser:frames:" .. viewers_made, seen = 0 }
  self.viewers[v] = true
  if not self.look then
    self.look = uv.new_timer()
    self.look:start(M.LOOK_MS, M.LOOK_MS, function() self:_prune() end)
    self.look:unref()
  end
  if self.picture then -- the page may be at rest: this viewer needs the picture the others have
    local t = uv.new_timer()
    t:start(0, 0, function() t:close(); self:_deliver() end)
  end
  return v.channel, { watching = self.b.name, dialog = self.b.dialog }
end

-- The page is asking (alert, confirm, prompt, leave this page?) or has its answer.
function Live:dialog(d) tell(self, { dialog = d or false }) end

function Live:close()
  if next(self.viewers) ~= nil then
    tell(self, { closed = true })
    for v in pairs(self.viewers) do self.server:close_streams(v.channel) end
  end
  self.viewers = {}
  self:_rest()
end

-- ---- input --------------------------------------------------------------------------

-- Keys arrive as terminals get them (lua/terminal/input.lua): a name, the bits
-- 1 shift, 2 alt, 4 ctrl, 8 cmd, the character the key gives unshifted and the
-- one it has on a US keyboard, and the text it made.
local NAMED = {
  escape = { "Escape", 27 }, enter = { "Enter", 13, "\r" }, tab = { "Tab", 9 }, backspace = { "Backspace", 8 },
  insert = { "Insert", 45 }, delete = { "Delete", 46 }, left = { "ArrowLeft", 37 }, right = { "ArrowRight", 39 },
  up = { "ArrowUp", 38 }, down = { "ArrowDown", 40 }, page_up = { "PageUp", 33 }, page_down = { "PageDown", 34 },
  home = { "Home", 36 }, ["end"] = { "End", 35 }, caps_lock = { "CapsLock", 20 }, menu = { "ContextMenu", 93 },
  left_shift = { "Shift", 16, nil, "ShiftLeft" }, right_shift = { "Shift", 16, nil, "ShiftRight" },
  left_ctrl = { "Control", 17, nil, "ControlLeft" }, right_ctrl = { "Control", 17, nil, "ControlRight" },
  left_alt = { "Alt", 18, nil, "AltLeft" }, right_alt = { "Alt", 18, nil, "AltRight" },
  left_super = { "Meta", 91, nil, "MetaLeft" }, right_super = { "Meta", 93, nil, "MetaRight" },
  kp_enter = { "Enter", 13, "\r", "NumpadEnter" },
}
for i = 1, 12 do NAMED["f" .. i] = { "F" .. i, 111 + i } end
-- the keypad's digits come with their text, or without it while NumLock is off
for i = 0, 9 do NAMED["kp_" .. i] = { tostring(i), 96 + i, nil, "Numpad" .. i } end
for name, k in pairs{ decimal = { ".", 110, "Decimal" }, divide = { "/", 111, "Divide" }, multiply = { "*", 106, "Multiply" },
  subtract = { "-", 109, "Subtract" }, add = { "+", 107, "Add" }, equal = { "=", 187, "Equal" } } do
  NAMED["kp_" .. name] = { k[1], k[2], nil, "Numpad" .. k[3] }
end
local PUNCTUATION = { [" "] = { "Space", 32 }, ["-"] = { "Minus", 189 }, ["="] = { "Equal", 187 }, ["["] = { "BracketLeft", 219 },
  ["]"] = { "BracketRight", 221 }, ["\\"] = { "Backslash", 220 }, [";"] = { "Semicolon", 186 }, ["'"] = { "Quote", 222 },
  ["`"] = { "Backquote", 192 }, [","] = { "Comma", 188 }, ["."] = { "Period", 190 }, ["/"] = { "Slash", 191 } }
-- What a shortcut does in a field. A browser driven this way is not told by the
-- system what Cmd+A means, so the viewer, which knows its own machine's
-- shortcuts, names the command. Copy and cut are not here: they would use the
-- clipboard of the machine the browser runs on.
M.COMMANDS = {}
for name in ("selectAll undo redo delete moveToBeginningOfLine moveToEndOfLine moveToBeginningOfDocument moveToEndOfDocument "
  .. "moveToBeginningOfLineAndModifySelection moveToEndOfLineAndModifySelection moveToBeginningOfDocumentAndModifySelection "
  .. "moveToEndOfDocumentAndModifySelection deleteToBeginningOfLine deleteToEndOfLine"):gmatch("%S+") do M.COMMANDS[name] = true end

local BUTTONS = { none = 0, left = 1, right = 2, middle = 4 }
local MOUSE = { move = "mouseMoved", press = "mousePressed", release = "mouseReleased", wheel = "mouseWheel" }
local KEY = { press = true, ["repeat"] = true, release = true }

local function modifiers(bits)
  bits = math.type(bits) == "integer" and bits or 0
  return (bits & 1 ~= 0 and 8 or 0) | (bits & 2 ~= 0 and 1 or 0) | (bits & 4 ~= 0 and 2 or 0) | (bits & 8 ~= 0 and 4 or 0)
end
local function scalar(v) return math.type(v) == "integer" and v > 0 and v <= 0x10ffff and utf8.char(v) or nil end
local function text_of(v) return type(v) == "string" and utf8.len(v) ~= nil and v or nil end

-- key(value) -> the Input.dispatchKeyEvent for it | nil, err
local function key(v)
  if type(v) ~= "table" or not KEY[v.action] then return nil, "a key needs an action: press, repeat or release" end
  if v.text ~= nil and not text_of(v.text) then return nil, "a key's text must be UTF-8" end
  if v.command ~= nil and not M.COMMANDS[v.command] then return nil, "unknown editing command" end
  local out = { modifiers = modifiers(v.modifiers) }
  local named, text = NAMED[v.key], v.text
  if named then
    out.key, out.windowsVirtualKeyCode, out.code = named[1], named[2], named[4] or named[1]
    if text == nil or text == "" then text = named[3] end
    if v.key:sub(1, 3) == "kp_" then out.isKeypad = true end
  elseif v.key == "text" then
    local plain, us = scalar(v.unshifted), scalar(v.base_layout)
    local shown = plain
    if plain and out.modifiers & 8 ~= 0 and #plain == 1 then shown = plain:upper() end
    out.key = text ~= nil and text ~= "" and text or shown
    local at = us or plain
    if at and at:match("^%l$") then out.code, out.windowsVirtualKeyCode = "Key" .. at:upper(), at:upper():byte()
    elseif at and at:match("^%d$") then out.code, out.windowsVirtualKeyCode = "Digit" .. at, at:byte()
    elseif PUNCTUATION[at] then out.code, out.windowsVirtualKeyCode = PUNCTUATION[at][1], PUNCTUATION[at][2] end
    if plain and plain:match("^%a$") then out.windowsVirtualKeyCode = plain:upper():byte() end
  else return nil, "unknown key: a named one, or text" end
  if v.action == "release" then out.type = "keyUp"; return out end
  -- A shortcut types nothing: Ctrl or Cmd held, or Alt without another character
  -- coming of it. Alt (Option on a Mac, Ctrl+Alt elsewhere) that did make one was
  -- part of typing it, and a page told of it would take "#" for a shortcut.
  local alt = out.modifiers & 1 ~= 0
  local chord = out.modifiers & 4 ~= 0 or out.modifiers & 3 == 2 or alt and not named and text == scalar(v.unshifted)
  if text and text ~= "" and not chord then
    out.type, out.text = "keyDown", text
    if alt and not named then out.modifiers = out.modifiers & ~3 end
  else out.type = "rawKeyDown" end
  if v.action == "repeat" then out.autoRepeat = true end
  if v.command then out.commands = { v.command } end
  return out
end

local function mouse(v, scale)
  if type(v) ~= "table" or not MOUSE[v.action] then return nil, "a mouse event needs an action: move, press, release or wheel" end
  if not (number(v.x, -8192, 8192) and number(v.y, -8192, 8192)) then return nil, "a mouse event needs x and y, in points of the page" end
  local button = v.button or "none"
  if not BUTTONS[button] then return nil, "unknown mouse button" end
  local held = v.buttons
  if held ~= nil and not (math.type(held) == "integer" and held >= 0 and held <= 7) then return nil, "buttons must be 0 to 7" end
  local out = { type = MOUSE[v.action], x = v.x * scale, y = v.y * scale, button = button, buttons = held,
    modifiers = modifiers(v.modifiers) }
  if v.action == "wheel" then
    if not (number(v.dx or 0, -20000, 20000) and number(v.dy or 0, -20000, 20000)) then return nil, "a wheel event needs dx and dy" end
    out.deltaX, out.deltaY, out.button = v.dx or 0, v.dy or 0, "none"
  elseif v.action ~= "move" then
    if button == "none" then return nil, "a press or release needs a button" end
    if v.clicks ~= nil and not (math.type(v.clicks) == "integer" and v.clicks >= 1 and v.clicks <= 3) then return nil, "clicks must be 1 to 3" end
    out.clickCount = v.clicks or 1
  end
  return out
end

-- plan(events, size) -> a list of { method, params } | nil, err. All of a request
-- is checked before any of it reaches the page.
local function plan(events, size)
  if type(events) ~= "table" or #events < 1 or #events > M.MAX_EVENTS then
    return nil, "events must be a list of 1 to " .. M.MAX_EVENTS
  end
  local out, bytes, scale = {}, 0, size and size.scale or 1
  local function add(method, params) out[#out + 1] = { method, params } end
  for _, e in ipairs(events) do
    if type(e) ~= "table" then return nil, "an event needs a kind and a value" end
    local kind, v, params, err = e.kind, e.value, nil, nil
    if kind == "key" then
      params, err = key(v)
      if params then add("Input.dispatchKeyEvent", params); bytes = bytes + #(v.text or "") end
    elseif kind == "mouse" then
      params, err = mouse(v, scale)
      if params then add("Input.dispatchMouseEvent", params) end
    elseif kind == "paste" then
      if text_of(v) then bytes = bytes + #v; add("Input.insertText", { text = v }) else err = "paste needs UTF-8 text" end
    elseif kind == "compose" then
      if text_of(v) then
        local at = utf8.len(v)
        bytes = bytes + #v; add("Input.imeSetComposition", { text = v, selectionStart = at, selectionEnd = at })
      else err = "compose needs UTF-8 text" end
    elseif kind == "size" then
      params, err = wanted(v)
      if params then out[#out + 1] = { size = params }; scale = params.scale end
    elseif kind == "dialog" then
      if type(v) == "table" and type(v.accept) == "boolean" and (v.text == nil or text_of(v.text)) then
        bytes = bytes + #(v.text or "")
        add("Page.handleJavaScriptDialog", { accept = v.accept, promptText = v.text })
      else err = "dialog needs accept (true or false) and, for a prompt, text" end
    else err = "unknown event kind: mouse, key, paste, compose, size or dialog" end
    if err then return nil, err end
    if bytes > M.MAX_TEXT then return nil, "more than " .. M.MAX_TEXT .. " bytes of text in one request" end
  end
  return out
end
M._plan = plan

-- input(events, done) -> true | nil, err, code. Sent to the page in order;
-- done(n) comes when it has answered them all, or after ANSWER_MS when it is
-- busy (a dialog that a click opened holds the click's answer until somebody
-- answers the dialog), and done(nil, err) when it refused one. A sender that
-- waits for done before it sends more therefore goes as fast as the page.
function Live:input(events, done)
  local todo, err = plan(events, self.b.size)
  if not todo then return nil, err, "bad_request" end
  if self.waiting + #todo > M.MAX_WAITING then return nil, "the page is not answering", "busy" end
  local left, finished, timer = 0, false, uv.new_timer()
  local function finish(...)
    if finished then return end
    finished = true
    timer:stop(); timer:close()
    done(...)
  end
  local sent, failed = 0, nil
  for _, t in ipairs(todo) do
    local ok, why
    if t.size then ok, why = self:_size(t.size)
    else
      ok, why = self.b:post(t[1], t[2], function(reply)
        self.waiting, left = self.waiting - 1, left - 1
        if reply.error then finish(nil, t[1] .. " was refused (" .. tostring(math.tointeger(reply.error.code) or "?") .. ")") end
        if left == 0 and sent == #todo then finish(sent) end
      end)
      if ok then self.waiting, left = self.waiting + 1, left + 1 end
    end
    if not ok then failed = why; break end
    sent = sent + 1
    -- what may leave the page different; moving over it and scrolling it do not
    if not t.size and t[2].type ~= "mouseMoved" and t[2].type ~= "mouseWheel" then self.moved = true end
  end
  if self.moved then self.moved = nil; self.b:_moved() end
  if failed then finish(nil, failed)
  elseif left == 0 then finish(sent)
  else timer:start(M.ANSWER_MS, 0, function() finish(sent) end) end
  return true
end

return M
