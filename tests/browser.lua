-- browser.lua -- the headless browser over CDP and the agent's `browser` tool
-- (BMUX-7, first slice of BMUX-50).
--
-- Three layers: the snapshot renderer on a canned accessibility tree (no
-- browser), the pipe protocol against a stand-in browser (a boggart child that
-- speaks CDP on fds 3/4, so CI without Chrome still covers it), and, where a
-- real Chrome/Chromium/Edge/Brave is installed, the P6 gate flow: a page from a
-- local server is snapshotted, filled and clicked by ref, and its console and
-- network read back.
-- Run: BOGGART_TEST_BIN=./boggart ./boggart --eval tests/browser.lua
local uv = require("uv")
local json = require("json")
local B = require("browser")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function has(s, needle, name)
  ok(type(s) == "string" and s:find(needle, 1, true) ~= nil,
    name .. " (wanted " .. needle .. " in: " .. tostring(s) .. ")")
end

-- ---- 1. the snapshot renderer -------------------------------------------------
local function n(id, parent, role, name, kids, extra)
  local t = { nodeId = id, parentId = parent, role = { type = "role", value = role },
    name = name and { type = "computedString", value = name } or nil, childIds = kids or {},
    backendDOMNodeId = tonumber(id) + 100 }
  for k, v in pairs(extra or {}) do t[k] = v end
  return t
end
local nodes = {
  n("1", nil, "RootWebArea", "Shop", { "2", "3", "9" }),
  n("2", "1", "heading", "Cart", { "4" }, { properties = { { name = "level", value = { type = "integer", value = 2 } } } }),
  n("4", "2", "StaticText", "Cart"),
  n("3", "1", "generic", nil, { "5", "6", "7" }),
  n("5", "3", "textbox", "Coupon", {}, { value = { type = "string", value = "SAVE10" } }),
  n("6", "3", "button", "Apply", {}, { properties = { { name = "disabled", value = { type = "boolean", value = true } } } }),
  n("7", "3", "StaticText", "Total: 4 items"),
  n("9", "1", "checkbox", "Gift", {}, { ignored = true }),
}
local text, refs = B.render(nodes)
local want = table.concat({
  '- RootWebArea "Shop" [ref=e1]',
  '  - heading "Cart" [level=2] [ref=e2]',
  '  - textbox "Coupon" [ref=e3]: "SAVE10"',
  '  - button "Apply" [disabled] [ref=e4]',
  '  - text: "Total: 4 items"',
}, "\n")
ok(text == want, "snapshot text:\n" .. text .. "\n--- want:\n" .. want)
ok(refs.e3 == 105 and refs.e4 == 106, "refs map to the DOM nodes")
ok(refs.e5 == nil, "ignored nodes get no ref")
local itext = B.render(nodes, { interactive = true })
ok(itext == '- textbox "Coupon" [ref=e1]: "SAVE10"\n- button "Apply" [disabled] [ref=e2]',
  "interactive snapshot lists only controls, flat: " .. itext)

-- ---- 2. the tool's face -------------------------------------------------------
local T = bog.tools
ok(T.registry.browser ~= nil, "the browser tool is registered")
ok((T.declared_effect("browser")) == "exec", "browser is an exec tool (smart mode asks)")
has(B.run{ action = "snapshot", session = "nobody" }, "start one with action=open", "no session yet")
has(B.run{ action = "dance" }, "unknown action", "unknown action")
local nf, nerr = B.find("/nonexistent/chrome")
ok(nf == nil and nerr:find("not found", 1, true), "an explicit missing exe is reported")

-- ---- 3. the pipe protocol, against a stand-in browser ----------------------------
local caps = sys.caps()
local bin = os.getenv("BOGGART_TEST_BIN")
local dir = sys.tmpdir() .. "/browser-test-" .. sys.pid()
assert(sys.mkdir_p(dir))
if bin and caps.process_groups then
  local fake = dir .. "/fake_cdp.lua"
  local f = assert(io.open(fake, "w"))
  f:write([==[
local uv = require("uv")
local json = require("json")
local r, w = uv.new_pipe(false), uv.new_pipe(false)
assert(uv.pipe_open(r, 3)); assert(uv.pipe_open(w, 4))
local function send(t) uv.write(w, json.encode(t) .. "\0") end
local AX = { { nodeId = "1", role = { value = "RootWebArea" }, name = { value = "Fake" }, childIds = { "2" }, backendDOMNodeId = 1 },
  { nodeId = "2", parentId = "1", role = { value = "button" }, name = { value = "Go" }, childIds = {}, backendDOMNodeId = 7 } }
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
      reply{ frameId = "F", loaderId = "L1" }
      -- the console line and the load event come after the reply, as Chrome's do
      send{ method = "Runtime.consoleAPICalled", sessionId = sid, params = { type = "warning", args = { { type = "string", value = "loaded " .. p.url } } } }
      send{ method = "Network.requestWillBeSent", sessionId = sid, params = { requestId = "R1", type = "Document", request = { method = "GET", url = p.url } } }
      send{ method = "Network.responseReceived", sessionId = sid, params = { requestId = "R1", response = { status = 200, mimeType = "text/html" } } }
      send{ method = "Page.loadEventFired", sessionId = sid, params = {} }
    end
  elseif m.method == "Runtime.evaluate" then
    if p.expression == "throw" then reply{ result = { type = "object" }, exceptionDetails = { text = "Uncaught", exception = { description = "Error: boom" } } }
    elseif p.expression:find("location.href", 1, true) then reply{ result = { type = "object", value = { url = "http://fake/", title = "Fake" } } }
    else reply{ result = { type = "number", value = 42 } } end
  elseif m.method == "Accessibility.getFullAXTree" then reply{ nodes = AX }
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
]==])
  f:close()
  local exe = dir .. "/fake-chrome"
  f = assert(io.open(exe, "w"))
  f:write("#!/bin/sh\nexec " .. string.format("%q", bin) .. " --eval " .. string.format("%q", fake) .. "\n")
  f:close()
  sys.chmod(exe, tonumber("755", 8))

  local b, err = B.open{ exe = exe, profile = dir .. "/profile", timeout_s = 10 }
  ok(b ~= nil, "open against the stand-in: " .. tostring(err))
  if b then
    ok(b.product == "FakeChrome/1" and b.session_id == "S1", "handshake: version, target, flat session")
    local loc, nerr2 = b:navigate("http://fake/")
    ok(loc and loc.title == "Fake", "navigate waits for the load and reports the page: " .. tostring(nerr2))
    local bad, berr = b:navigate("http://bad/")
    ok(bad == nil and berr:find("ERR_NAME_NOT_RESOLVED", 1, true), "a failed navigation is an error")
    local snap = b:snapshot()
    has(snap, '- button "Go" [ref=e2]', "snapshot through the pipe")
    has(snap, "page: http://fake/", "snapshot names the page")
    local cok, cerr = b:click("e2")
    ok(cok == true, "click by ref sends mouse input at the element: " .. tostring(cerr))
    local log = b:console{ clear = true }
    local texts = {}
    for i, e in ipairs(log) do texts[i] = e.level .. ":" .. e.text end
    local all = table.concat(texts, "|")
    has(all, "warning:loaded http://fake/", "console keeps the page's log")
    has(all, "log:click at 20 30", "the click landed at the element's centre")
    ok(#b:console() == 0, "clear empties the console log")
    local net = b:network()
    ok(#net >= 1 and net[1].status == 200 and net[1].url == "http://fake/", "network capture pairs request and response")
    local v = b:eval("6*7")
    ok(v == 42, "eval returns the value")
    local tv, terr = b:eval("throw")
    ok(tv == nil and terr:find("Error: boom", 1, true), "a page exception is an error")
    local _, rerr = b:click("e9")
    has(rerr, "unknown ref e9", "a ref not in the last snapshot is refused")
    local _, merr = b:call("Nope.nothing", {})
    has(merr, "wasn't found", "a protocol error comes back as the error")
    b:close()
    ok(b.dead == true, "close ends the browser process")
    local _, gerr = b:call("Runtime.evaluate", { expression = "1" })
    has(gerr, "not running", "a closed browser refuses calls")
  end

  -- a browser that dies mid-session fails the call, it does not hang it
  local b2 = B.open{ exe = exe, profile = dir .. "/profile2", timeout_s = 10 }
  ok(b2 ~= nil, "second stand-in opens")
  if b2 then
    uv.process_kill(b2.handle, "sigkill")
    B._wait(function() return b2.dead end, 5)
    local _, derr = b2:call("Runtime.evaluate", { expression = "1" })
    has(derr, "not running", "a dead browser is reported, not waited on")
    b2:close()
  end
else
  io.write("browser: stand-in skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
end

-- ---- 4. the P6 gate flow, in a real browser where one is installed -----------------
if B.find() and serve and serve.listen then
  local hits = {}
  local PAGE = [[<!doctype html><html><head><title>Dev app</title></head><body>
<h1>Sign up</h1>
<label>Email <input id="email" type="email"></label>
<button id="go" onclick="go()">Send</button>
<p id="out"></p>
<script>
async function go() {
  const v = document.getElementById('email').value;
  const r = await fetch('/app/api?email=' + encodeURIComponent(v));
  const t = await r.text();
  document.getElementById('out').textContent = t;
  console.log('sent', v, t);
}
console.info('app ready');
</script></body></html>]]
  local srv = assert(serve.listen{ host = "127.0.0.1", port = 0, token = serve.token(16), handler = function(req)
    hits[#hits + 1] = req.path
    if req.path == "/app" then return 200, PAGE, { content_type = "text/html" } end
    if req.path == "/app/api" then return 200, "ok:" .. tostring(req.query or ""), { content_type = "text/plain" } end
    return 404, "no", { content_type = "text/plain" }
  end })
  srv:set_public{ "/app" }
  local url = "http://127.0.0.1:" .. srv:port() .. "/app"

  has(B.run{ action = "open", url = url }, "title: Dev app", "open loads the dev server's page")
  local snap = B.run{ action = "snapshot" }
  has(snap, 'heading "Sign up" [level=1]', "real snapshot shows the heading")
  local email = snap:match('textbox "Email" [^\n]-%[ref=(e%d+)%]')
  local send = snap:match('button "Send" [^\n]-%[ref=(e%d+)%]')
  ok(email and send, "the a11y tree names the field and the button:\n" .. tostring(snap))
  has(B.run{ action = "fill", ref = email, text = "ada@example.com" }, "filled", "fill by ref")
  has(B.run{ action = "click", ref = send }, "clicked", "click by ref")
  -- the click starts a fetch; wait for the page to show its answer
  local shown
  B._wait(function()
    shown = B.run{ action = "eval", js = "document.getElementById('out').textContent" }
    return shown:find("ok:", 1, true) ~= nil
  end, 10)
  has(shown, "ok:email=ada%40example.com", "the click ran the page's handler with the filled value")
  local con = B.run{ action = "console" }
  has(con, "[info] app ready", "console has the page's startup log")
  has(con, "[log] sent ada@example.com ok:email=ada%40example.com", "console has the handler's log")
  local net = B.run{ action = "network" }
  has(net, "GET 200 " .. url .. "/api?email=ada%40example.com", "network shows the fetch and its status")
  local shot = dir .. "/page.png"
  has(B.run{ action = "screenshot", path = shot }, "saved", "screenshot")
  local fh = io.open(shot, "rb")
  local png = fh and fh:read(8); if fh then fh:close() end
  ok(png == "\137PNG\r\n\26\n", "the screenshot is a PNG")
  local b = B.sessions.default
  local profile = b and b.profile
  has(B.run{ action = "close" }, "closed", "close")
  ok(b and b.dead, "the real browser exited")
  ok(profile and not sys.stat(profile), "the throwaway profile is removed")
  srv:stop()
else
  io.write("browser: real-browser gate skipped (no Chrome, Chromium, Edge or Brave)\n")
end

B.close_all()
pcall(sys.rmtree, dir)
io.write(string.format("browser: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
