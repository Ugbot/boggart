-- A stand-in browser for tests/browser.lua and tests/browser_ctl.lua: it speaks
-- just enough of the DevTools protocol on fds 3/4 (--remote-debugging-pipe)
-- for CI machines without Chrome to cover the pipe, the tool and the routes.
local uv = require("uv")
local json = require("json")
local r, w = uv.new_pipe(false), uv.new_pipe(false)
assert(uv.pipe_open(r, 3)); assert(uv.pipe_open(w, 4))
local function send(t) uv.write(w, json.encode(t) .. "\0") end
-- The page: a button, a heading that says which address is showing, and a field.
local entries, current, value = { { id = 1, url = "about:blank" } }, 1, ""
local heading, binding = nil, nil
local function ax()
  return { { nodeId = "1", role = { value = "RootWebArea" }, name = { value = "Fake" }, childIds = { "2", "3", "4" }, backendDOMNodeId = 1 },
    { nodeId = "2", parentId = "1", role = { value = "button" }, name = { value = "Go" }, childIds = {}, backendDOMNodeId = 7 },
    { nodeId = "3", parentId = "1", role = { value = "heading" }, name = { value = heading or "At " .. entries[current].url }, childIds = {}, backendDOMNodeId = 8 },
    { nodeId = "4", parentId = "1", role = { value = "textbox" }, name = { value = "Name" }, value = { value = value }, childIds = {}, backendDOMNodeId = 9 } }
end
-- The page as pictures (lua/browserlive.lua), under Chrome's rules: one for the
-- page as it is when a screencast starts, one for every change, and no more on
-- their way than maxFramesInFlight; the newest that had to wait goes with the
-- next acknowledgement, if the caller asked for that (sendLastFrame). With
-- FAKE_BROWSER_OLD set it knows neither argument, as Chrome before them: three on
-- their way, and what had to wait is lost.
local OLD = os.getenv("FAKE_BROWSER_OLD") == "1"
local cast, changes, casts, metrics = nil, 0, 0, {}
-- real pictures (16 x 16 JPEGs), red and blue in turn, so a reader that draws them
-- can tell one from the next; what follows the end mark is filler, to make one as
-- large as a test needs
local JPEG = "/9j/wAARCAAQABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2Jygg"
  .. "kKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo"
  .. "6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGR"
  .. "omJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3"
  .. "+Pn6/9sAQwAEBAQEBAQGBAQGCQYGBgkMCQkJCQwPDAwMDAwPEg8PDw8PDxISEhISEhISFRUVFRUVGRkZGRkcHBwcHBwcHBwc/9sAQwEEBQUHBwcMBwcMHRQQFB0dHR0dHR0dHR0dHR0dHR0dHR0dHR"
  .. "0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0d/90ABAAB/9oADAMBAAIRAxEAPwDy"
local RED, BLUE = "+iiiviT+oD//2QAA", "Oiiiv6GPgz//2QAA"
local filler, held_answers = 0, nil
local function picture()
  cast.sent, cast.out = cast.sent + 1, cast.out + 1
  local data = JPEG .. (cast.sent % 2 == 1 and RED or BLUE) .. ("A"):rep(filler * (cast.quality or 80) // 80 // 4 * 4)
  send{ method = "Page.screencastFrame", sessionId = "S1", params = { sessionId = cast.sent, data = data,
    metadata = { deviceWidth = metrics.width or 756, deviceHeight = metrics.height or 469, timestamp = changes } } }
end
local function changed()
  changes = changes + 1
  if not cast then return end
  if cast.out < cast.most then picture() elseif cast.last then cast.owed = true end
end
-- what the page got, for a test to read: eval of "seen()"
local seen = {}
local function note(m) seen[#seen + 1] = { method = m.method, params = m.params } end
local LIVE = {
  ["Page.startScreencast"] = function(p)
    if cast then return nil, "Screencast is already active" end
    casts = casts + 1
    cast = { sent = casts * 1000, out = 0, most = not OLD and p.maxFramesInFlight or 3, last = not OLD and p.sendLastFrame, quality = p.quality }
    return {}, picture
  end,
  ["Page.stopScreencast"] = function() cast = nil; return {} end,
  ["Page.screencastFrameAck"] = function(p)
    if cast and p.sessionId > casts * 1000 then
      cast.out = cast.out - 1
      if cast.owed then cast.owed = nil; return {}, picture end
    end
    return {}
  end,
  ["Emulation.setDeviceMetricsOverride"] = function(p) metrics = p; return {}, changed end,
  ["Input.dispatchKeyEvent"] = function() return {}, changed end,
  -- a refusal that repeats what was typed, as a browser's might
  ["Input.insertText"] = function(p)
    if p.text:find("REFUSED", 1, true) then return nil, "cannot insert " .. p.text end
    return {}, changed
  end,
  ["Input.imeSetComposition"] = function() return {}, changed end,
  ["Page.handleJavaScriptDialog"] = function()
    return {}, function()
      send{ method = "Page.javascriptDialogClosed", sessionId = "S1", params = { result = true } }
      for _, answer in ipairs(held_answers or {}) do answer() end
      held_answers = nil
    end
  end,
}
-- an eval of change(n), fill(bytes), ask(message) or seen() drives it
local EVAL = {
  ["^change%((%d+)%)$"] = function(n) for _ = 1, tonumber(n) do changed() end; return n end,
  ["^fill%((%d+)%)$"] = function(n) filler = tonumber(n); changed(); return n end,
  ["^ask%((.*)%)$"] = function(message)
    held_answers = {}
    send{ method = "Page.javascriptDialogOpening", sessionId = "S1", params = { type = "confirm", message = message, defaultPrompt = "" } }
    return 1
  end,
  -- did the page get this text? (seen() would answer with it)
  ["^has%((.*)%)$"] = function(text)
    for _, m in ipairs(seen) do if json.encode(m.params or {}):find(text, 1, true) then return true end end
    return false
  end,
  ["^seen%(%)$"] = function()
    local out = { seen = seen, casting = cast ~= nil, changes = changes, casts = casts, sent = cast and cast.sent - casts * 1000 or 0,
      waiting = cast and cast.owed == true or false, quality = cast and cast.quality }
    seen = {}
    return out
  end,
}
local buf = ""
local function handle(m)
  local p, sid = m.params or {}, m.sessionId
  local function reply(res) send{ id = m.id, result = res or {}, sessionId = sid } end
  if LIVE[m.method] then
    if m.method ~= "Page.screencastFrameAck" then note(m) end
    local res, after = LIVE[m.method](p)
    if not res then send{ id = m.id, error = { code = -32000, message = after } }; return end
    if held_answers and m.method:match("^Input") then held_answers[#held_answers + 1] = function() reply(res) end; return end
    reply(res)
    if type(after) == "function" then after() end
  elseif m.method == "Browser.getVersion" then reply{ product = "FakeChrome/1" }
  elseif m.method == "Target.createTarget" then reply{ targetId = "T1" }
  elseif m.method == "Target.attachToTarget" then
    if p.flatten ~= true then send{ id = m.id, error = { code = -32000, message = "flatten required" } }
    else reply{ sessionId = "S1" } end
  elseif m.method:match("%.enable$") then
    if sid ~= "S1" then send{ id = m.id, error = { code = -32001, message = "no session" } } else reply() end
  elseif m.method == "Page.navigate" then
    if p.url == "http://bad/" then reply{ frameId = "F", errorText = "net::ERR_NAME_NOT_RESOLVED" }
    else
      for i = #entries, current + 1, -1 do entries[i] = nil end
      current = #entries + 1
      entries[current] = { id = current, url = p.url }
      reply{ frameId = "F", loaderId = "L1" }
      -- the console line and the load event come after the reply, as Chrome's do
      send{ method = "Runtime.consoleAPICalled", sessionId = sid, params = { type = "warning", args = { { type = "string", value = "loaded " .. p.url } } } }
      send{ method = "Network.requestWillBeSent", sessionId = sid, params = { requestId = "R1", type = "Document", request = { method = "GET", url = p.url } } }
      send{ method = "Network.responseReceived", sessionId = sid, params = { requestId = "R1", response = { status = 200, mimeType = "text/html" } } }
      send{ method = "Page.loadEventFired", sessionId = sid, params = {} }
    end
  elseif m.method == "Page.getNavigationHistory" then reply{ currentIndex = current - 1, entries = entries }
  elseif m.method == "Page.navigateToHistoryEntry" then
    current = p.entryId; reply()
    -- a way back comes out of the back/forward cache, which fires no load event
    if p.entryId == 2 then
      send{ method = "Page.frameNavigated", sessionId = sid, params = { type = "BackForwardCacheRestore", frame = { id = "F" } } }
    else send{ method = "Page.loadEventFired", sessionId = sid, params = {} } end
  elseif m.method == "Page.reload" then
    value = ""; reply(); send{ method = "Page.loadEventFired", sessionId = sid, params = {} }
  elseif m.method == "DOM.resolveNode" then reply{ object = { objectId = tostring(p.backendNodeId) } }
  elseif m.method == "Runtime.callFunctionOn" then
    if p.objectId == "9" and p.arguments[1] then value = p.arguments[1].value end
    reply{ result = { type = "boolean", value = true } }
  elseif m.method == "Runtime.addBinding" then binding = p.name; reply()
  elseif m.method == "Page.addScriptToEvaluateOnNewDocument" then
    if not (binding and p.worldName and p.source:find(binding, 1, true)) then send{ id = m.id, error = { code = -32000, message = "no binding for it" } }
    else reply{ identifier = "1" } end
  elseif m.method == "Runtime.evaluate" and p.expression == "later" then
    -- the page changes itself, long after the call was answered
    reply{ result = { type = "number", value = 1 } }
    local t = uv.new_timer()
    t:start(1500, 0, function()
      t:close(); heading = "Changed by itself"
      if binding then send{ method = "Runtime.bindingCalled", sessionId = sid, params = { name = binding, payload = "" } } end
    end)
  elseif m.method == "Runtime.evaluate" then
    for pattern, run in pairs(EVAL) do
      local arg = p.expression:match(pattern)
      if arg then reply{ result = { type = "object", value = run(arg) } }; return end
    end
    if p.expression:find("window.find(", 1, true) then reply{ result = { type = "boolean", value = p.expression:find('"here"', 1, true) ~= nil } }
    elseif p.expression:find("getSelection()", 1, true) then reply{ result = { type = "string", value = "chosen text" } }
    elseif p.expression == "throw" then reply{ result = { type = "object" }, exceptionDetails = { text = "Uncaught", exception = { description = "Error: boom" } } }
    elseif p.expression:find("location.href", 1, true) then reply{ result = { type = "object", value = { url = entries[current].url, title = "Fake" } } }
    else reply{ result = { type = "number", value = 42 } } end
  elseif m.method == "Accessibility.getFullAXTree" then reply{ nodes = ax() }
  elseif m.method == "DOM.scrollIntoViewIfNeeded" then reply()
  elseif m.method == "DOM.getContentQuads" then
    if p.backendNodeId ~= 7 then send{ id = m.id, error = { code = -32000, message = "wrong node " .. tostring(p.backendNodeId) } }
    else reply{ quads = { { 10, 20, 30, 20, 30, 40, 10, 40 } } } end
  elseif m.method == "Input.dispatchMouseEvent" then
    note(m)
    if held_answers then held_answers[#held_answers + 1] = function() reply() end; return end
    if p.type == "mouseReleased" then
      send{ method = "Runtime.consoleAPICalled", sessionId = sid, params = { type = "log", args = { { type = "string", value = "click at" }, { type = "number", value = p.x }, { type = "number", value = p.y } } } }
    end
    reply()
  elseif m.method == "Browser.close" then reply(); uv.close(w); uv.stop()
  else send{ id = m.id, error = { code = -32601, message = "'" .. m.method .. "' wasn't found" } } end
end
uv.read_start(r, function(err, d)
  if not d then uv.stop(); return end
  buf = buf .. d
  while true do
    local z = buf:find("\0", 1, true); if not z then break end
    local frame = buf:sub(1, z - 1); buf = buf:sub(z + 1)
    handle(json.decode(frame))
  end
end)
uv.run()
