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
local buf = ""
local function handle(m)
  local p, sid = m.params or {}, m.sessionId
  local function reply(res) send{ id = m.id, result = res or {}, sessionId = sid } end
  if m.method == "Browser.getVersion" then reply{ product = "FakeChrome/1" }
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
    if p.expression == "throw" then reply{ result = { type = "object" }, exceptionDetails = { text = "Uncaught", exception = { description = "Error: boom" } } }
    elseif p.expression:find("location.href", 1, true) then reply{ result = { type = "object", value = { url = entries[current].url, title = "Fake" } } }
    else reply{ result = { type = "number", value = 42 } } end
  elseif m.method == "Accessibility.getFullAXTree" then reply{ nodes = ax() }
  elseif m.method == "DOM.scrollIntoViewIfNeeded" then reply()
  elseif m.method == "DOM.getContentQuads" then
    if p.backendNodeId ~= 7 then send{ id = m.id, error = { code = -32000, message = "wrong node " .. tostring(p.backendNodeId) } }
    else reply{ quads = { { 10, 20, 30, 20, 30, 40, 10, 40 } } } end
  elseif m.method == "Input.dispatchMouseEvent" then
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
