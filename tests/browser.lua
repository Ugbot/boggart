-- browser.lua -- the headless browser over CDP and the agent's `browser` tool
-- (BMUX-7, BMUX-50) and its route through a remote host over ssh -D (BMUX-52).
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
local r0, e0, c0 = B.act{ action = "snapshot", session = "nobody" }
ok(r0 == nil and c0 == "not_found" and e0:find("start one", 1, true), "act: a missing session is not_found")
local _, _, c1 = B.act{ action = "dance" }
ok(c1 == "bad_request", "act: an unknown action is bad_request")
local nf, nerr = B.find("/nonexistent/chrome")
ok(nf == nil and nerr:find("not found", 1, true), "an explicit missing exe is reported")

-- ---- 3. the pipe protocol, against a stand-in browser ----------------------------
local caps = sys.caps()
local bin = os.getenv("BOGGART_TEST_BIN")
local dir = sys.tmpdir() .. "/browser-test-" .. sys.pid()
assert(sys.mkdir_p(dir))
if bin and caps.process_groups then
  local fake = assert(uv.fs_realpath("tests/fixtures/browser_fake_cdp.lua"))
  local exe = dir .. "/fake-chrome"
  local f = assert(io.open(exe, "w"))
  -- it keeps its argv, so the remote test can see the proxy flags it was given
  f:write("#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. string.format("%q", dir .. "/chrome-argv")
    .. "\nexec " .. string.format("%q", bin) .. " --eval " .. string.format("%q", fake) .. "\n")
  f:close()
  sys.chmod(exe, tonumber("755", 8))

  local b, err = B.open{ exe = exe, profile = dir .. "/profile", timeout_s = 60 }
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
  local b2 = B.open{ exe = exe, profile = dir .. "/profile2", timeout_s = 60 }
  ok(b2 ~= nil, "second stand-in opens")
  if b2 then
    uv.process_kill(b2.handle, "sigkill")
    B._wait(function() return b2.dead end, 5)
    local _, derr = b2:call("Runtime.evaluate", { expression = "1" })
    has(derr, "not running", "a dead browser is reported, not waited on")
    b2:close()
  end

  -- ---- BMUX-52: a session routed through a remote host over ssh -D -----------
  -- The stand-in ssh keeps its argv and listens on the -D port, as ssh does
  -- once its SOCKS proxy is up.
  local listen = dir .. "/listen.lua"
  f = assert(io.open(listen, "w"))
  f:write([[local uv = require("uv")
local s = uv.new_tcp(); assert(uv.tcp_bind(s, "127.0.0.1", tonumber(os.getenv("PORT"))))
uv.listen(s, 16, function() local c = uv.new_tcp(); uv.accept(s, c); uv.close(c) end)
uv.run()
]])
  f:close()
  local ssh = dir .. "/fake-ssh"
  f = assert(io.open(ssh, "w"))
  f:write("#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. string.format("%q", dir .. "/ssh-argv") .. "\n"
    .. "prev=; for a in \"$@\"; do [ \"$prev\" = -D ] && port=${a##*:}; prev=$a; done\n"
    .. "PORT=$port exec " .. string.format("%q", bin) .. " --eval " .. string.format("%q", listen) .. "\n")
  f:close()
  sys.chmod(ssh, tonumber("755", 8))
  local function lines(path)
    local fh = io.open(path); local t = {}
    if fh then for l in fh:lines() do t[#t + 1] = l end; fh:close() end
    return t, table.concat(t, "\n")
  end
  local rb, rerr = B.open{ exe = exe, profile = dir .. "/profile-remote", timeout_s = 60, remote = "dev@box", ssh = ssh }
  ok(rb ~= nil, "open through a remote host: " .. tostring(rerr))
  if rb then
    local port = rb.tunnel and rb.tunnel.port
    ok(rb.remote == "dev@box" and port, "the browser records its route")
    local sargv, sall = lines(dir .. "/ssh-argv")
    has(sall, "-D\n127.0.0.1:" .. tostring(port), "ssh opens a SOCKS proxy on a loopback port")
    has(sall, "BatchMode=yes", "ssh never prompts")
    has(sall, "ExitOnForwardFailure=yes", "ssh fails rather than run without its proxy")
    ok(sargv[#sargv] == "dev@box" and sargv[#sargv - 1] == "--", "the host comes after --, never as an option")
    local _, call = lines(dir .. "/chrome-argv")
    has(call, "--proxy-server=socks5://127.0.0.1:" .. tostring(port), "chrome sends everything through the proxy")
    has(call, "--proxy-bypass-list=<-loopback>", "localhost goes through the proxy too, so it is the remote's")
    local loc = rb:navigate("http://localhost:3000/")
    ok(loc and loc.title == "Fake", "the routed browser still drives its page")
    local tunnel = rb.tunnel
    rb:close()
    B._wait(function() return tunnel.dead end, 5)
    ok(tunnel.dead, "closing the browser stops its ssh")
  end
  local _, herr = B.open{ exe = exe, remote = "-oProxyCommand=evil", ssh = ssh }
  has(herr, "ssh destination", "a remote that ssh would read as an option is refused")
  local bad = dir .. "/bad-ssh"
  f = assert(io.open(bad, "w"))
  f:write("#!/bin/sh\necho 'Permission denied (publickey).' >&2\nexit 255\n")
  f:close()
  sys.chmod(bad, tonumber("755", 8))
  local _, serr = B.open{ exe = exe, remote = "dev@box", ssh = bad, timeout_s = 60 }
  has(serr, "Permission denied (publickey)", "an ssh that cannot connect says why")
  has(serr, "exited (255)", "and with its exit status")
else
  io.write("browser: stand-in skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
end

if caps.process_groups then
  local exe = dir .. "/dying-chrome"
  local f = assert(io.open(exe, "w")); f:write("#!/bin/sh\nkill -TRAP $$\n"); f:close()
  assert(uv.fs_chmod(exe, 493))
  local b, err = B.open{ exe = exe }
  ok(b == nil and tostring(err):find("browser exited (signal 5)", 1, true), "a browser that dies says how: " .. tostring(err))
end

-- ---- 4. the P6 gate flow, in a real browser where one is installed -----------------
-- Chrome stops itself on a Mac nobody is logged in to (Browser:_exited). That is
-- the machine's, not ours, but only a Chrome started without any of our code
-- can show it: dies_alone(exe) -> the signal it died of, or nil if it stayed up.
local function dies_alone(exe)
  local profile = dir .. "/alone"
  local signal, done
  local h = assert(uv.spawn(exe, { args = { "--headless=new", "--remote-debugging-port=0", "--user-data-dir=" .. profile,
    "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--password-store=basic", "about:blank" },
    stdio = {} }, function(_, sig) signal, done = sig, true end))
  if not B._wait(function() return done end, 30) then
    signal = nil
    uv.process_kill(h, "sigkill"); B._wait(function() return done end, 10)
  end
  uv.close(h)
  return signal ~= 0 and signal or nil
end
local real, cannot = B.find(), nil
if real then
  local first, why = B.open{}
  if first then first:close()
  else
    local sig = dies_alone(real)
    if sig then cannot = "the installed browser dies of signal " .. sig .. " on this machine without boggart too; " .. tostring(why) end
  end
end
if cannot then
  -- the rest of the suite still counts; the exit code below says skipped
elseif real and serve and serve.listen then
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
  -- the pane reads the page under its own refs; the agent's still work
  local mine = B.act{ action = "snapshot", interactive = true, refs = "p" }
  ok(mine and mine.snapshot:find("[ref=p1]", 1, true) and B.sessions.default.refs[send], "a second reader keeps its own refs")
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
  -- history in a real browser: one way loads, the other may come from its cache
  has(B.run{ action = "navigate", url = url .. "?two" }, "two", "a second page")
  has(B.run{ action = "back" }, "went back to " .. url .. "\n", "back")
  local at = B.act{ action = "info" }
  ok(at and at.can_forward and not at.can_back, "nothing before the first page")
  has(B.run{ action = "forward" }, url .. "?two", "forward")
  has(B.run{ action = "navigate", url = url .. "?two#x" }, "#x", "a move within the page")
  has(B.run{ action = "back" }, "?two\n", "back within the page")
  has(B.run{ action = "reload" }, "reloaded " .. url .. "?two", "reload")
  -- what the page does to itself counts for whoever follows it, in the document
  -- open now and in the next one, and the page cannot see that it is watched
  local followed = B.act{ action = "snapshot", refs = "p", follow = true }
  ok(followed and followed.revision > 0, "a snapshot says which revision it shows")
  for _, where in ipairs{ "the open page", "the next page" } do
    if where == "the next page" then B.run{ action = "navigate", url = url .. "?three" } end
    has(B.run{ action = "eval", js = "typeof boggartPageMoved" }, "undefined", where .. " has no sign of the watcher")
    B._wait(function() return false end, 0.6) -- the page's own start is behind it
    local before = B.sessions.default.revision
    B._wait(function() return false end, 0.6)
    ok(B.sessions.default.revision == before, where .. " at rest is not reported")
    B.run{ action = "eval", js = "setTimeout(() => document.body.append('and more'), 300), 1" }
    before = B.sessions.default.revision
    ok(B._wait(function() return B.sessions.default.revision > before end, 10), where .. " changing itself is")
  end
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
if failed == 0 and cannot then
  io.write("browser: real-browser gate skipped: ", cannot, "\n")
  os.exit(77)
end
os.exit(failed == 0 and 0 or 1)
