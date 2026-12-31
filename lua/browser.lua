-- browser.lua -- a headless Chromium driven over the DevTools protocol (CDP),
-- and the agent's `browser` tool on top of it (BMUX-7, BMUX-50), the same verbs as
-- control routes (M.install), and routing through a remote host (BMUX-52).
--
-- Why a separate browser process and not a webview: boggart links no web
-- engine and should not have to. Any installed Chrome, Chromium, Edge or Brave
-- already speaks CDP, so the agent gets a real browser (JS, layout, a11y tree)
-- for the price of a pipe.
--
-- Why --remote-debugging-pipe and not the WebSocket port: the pipe needs no
-- WebSocket client, opens no TCP port another local process could drive, and
-- closes when boggart dies, which makes Chrome exit with it. Chrome reads
-- NUL-terminated JSON on fd 3 and writes it on fd 4; luv's spawn hands it those.
--
-- Everything is on the one uv loop. A call waits by yielding "proc" when it
-- runs on a scheduler coroutine (so other agents keep turning) and by running
-- the loop itself otherwise; a timer bounds every wait.
--
--   local b = browser.open{ exe=, headless=true, profile=dir, timeout_s=n, remote=host }
--   b:call(method, params[, timeout_s])  -> result | nil, err   (page session)
--   b:navigate(url)                      -> { url=, title= } | nil, err
--   b:back() / b:forward() / b:reload()  -> { url=, title= } | nil, err
--   b:info()                             -> { url=, title=, can_back=, can_forward= } | nil, err
--   b:snapshot{ interactive=bool, refs=prefix } -> text with [ref=eN] | nil, err
--   b:follow()                           from now on b.revision also grows when the page changes by itself
--   b:click(ref) / b:fill(ref, text) / b:type(text[, ref]) / b:press(key)
--   b:eval(js)                           -> value | nil, err
--   b:console{ clear=bool } / b:network{ clear=bool }  -> list of entries
--   b:screenshot(path)                   -> path | nil, err
--   b:post(method, params[, done])       -> true | nil, err   (sent, not waited for)
--   b:close()
--
-- Element refs come from the last snapshot: e1, e2, ... name accessibility
-- nodes, mapped to their DOM node, the way agent-browser scripts address them.
local uv = require("uv")
local json = require("json")

local M = {}

M.TIMEOUT_S = 30          -- one CDP call or one page load
M.MAX_LOG = 500           -- console and network entries kept per browser
M.MAX_TEXT = 200          -- longest name or value shown in a snapshot line
M.MAX_DIALOG = 2000       -- longest message of an alert, confirm or prompt

-- ---- finding a browser ------------------------------------------------------

local function is_file(p)
  local st = p and sys.stat(p)
  return st ~= nil and st ~= false
end

local MAC_APPS = {
  "Google Chrome.app/Contents/MacOS/Google Chrome",
  "Chromium.app/Contents/MacOS/Chromium",
  "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
  "Brave Browser.app/Contents/MacOS/Brave Browser",
}
local PATH_NAMES = { "google-chrome", "google-chrome-stable", "chromium", "chromium-browser",
  "microsoft-edge", "brave-browser", "chrome" }

-- find([exe]) -> path | nil, err. An explicit exe, then $BOGGART_BROWSER, then
-- the usual install places, then $PATH.
function M.find(exe)
  exe = exe or os.getenv("BOGGART_BROWSER")
  if exe and exe ~= "" then
    if is_file(exe) then return exe end
    return nil, "browser not found at " .. exe
  end
  local home = sys.home and sys.home() or os.getenv("HOME") or ""
  for _, root in ipairs{ "/Applications/", home .. "/Applications/" } do
    for _, app in ipairs(MAC_APPS) do
      if is_file(root .. app) then return root .. app end
    end
  end
  local sep = package.config:sub(1, 1) == "\\" and ";" or ":"
  for dir in (os.getenv("PATH") or ""):gmatch("[^" .. sep .. "]+") do
    for _, name in ipairs(PATH_NAMES) do
      local p = dir .. "/" .. name
      if is_file(p) then return p end
    end
  end
  return nil, "no Chrome, Chromium, Edge or Brave found (set BOGGART_BROWSER to its executable)"
end

-- ---- waiting on the loop ----------------------------------------------------

-- Wait until done() is true or timeout_s passes. The timer is what guarantees
-- uv.run("once") returns even when the browser says nothing.
local function wait(done, timeout_s)
  if done() then return true end
  local fired = false
  local t = uv.new_timer()
  uv.timer_start(t, math.floor((timeout_s or M.TIMEOUT_S) * 1000), 0, function() fired = true end)
  local tick = uv.new_timer()
  -- a short repeating tick so a coroutine waiter is resumed promptly
  uv.timer_start(tick, 20, 20, function() end)
  while not done() and not fired do
    if coroutine.isyieldable() then coroutine.yield("proc", t) else require("proc").turn() end
  end
  pcall(uv.timer_stop, t); pcall(uv.close, t)
  pcall(uv.timer_stop, tick); pcall(uv.close, tick)
  return done()
end
M._wait = wait

-- ---- the browser ------------------------------------------------------------

local Browser = {}
Browser.__index = Browser

local seq = 0

-- text from a page, on one line and no longer than most bytes
local function brief(s, most)
  s = tostring(s or ""):gsub("%c+", " ")
  return #s > most and s:sub(1, (utf8.offset(s, 0, most + 1) or most + 1) - 1) .. "..." or s
end

local function push_capped(list, entry)
  list[#list + 1] = entry
  if #list > M.MAX_LOG then table.remove(list, 1) end
end

local function remote_value(o)
  if type(o) ~= "table" then return tostring(o) end
  if o.value ~= nil and o.value ~= json.null then
    return type(o.value) == "table" and json.encode(o.value) or tostring(o.value)
  end
  return o.description or o.unserializableValue or o.type or "?"
end

-- ---- telling who watches (GET /browser/events) ----------------------------------
--
-- A browser's revision grows with everything that may have changed its page: an
-- action somebody took, a navigation, and, once someone follows it, what the
-- page did to itself. The numbers come from one counter, so a session closed
-- and opened again under its name never goes back to a smaller one.
local clock = 0
M.TELL_MS = 150           -- a change is told this much later, with what came of it
M.GAP_MS = 500            -- and a page that never rests is told of this often at most
M.on_change = nil         -- fn(name, browser): set by M.install

function Browser:_moved()
  clock = clock + 1
  self.revision = clock
  if not (self.name and M.on_change) or self.telling or self.closed then return end
  local now = uv.hrtime() / 1e6
  local t = uv.new_timer()
  self.telling = t
  t:start(math.ceil(math.max(M.TELL_MS, (self.told or -1e9) + M.GAP_MS - now)), 0, function()
    t:close()
    self.telling, self.told = nil, uv.hrtime() / 1e6
    if M.on_change and M.sessions[self.name] == self then M.on_change(self.name, self) end
  end)
  t:unref()
end

-- The page's own changes are seen by an observer in a world of its own: it
-- shares the document with the page's scripts and nothing else, so a page can
-- neither find it nor call it. It says only that something changed.
local BINDING = "boggartPageMoved"
local OBSERVER = [[(() => {
  if (window !== window.top) return;
  let waiting = false;
  const tell = () => {
    if (waiting) return;
    waiting = true;
    setTimeout(() => { waiting = false; ]] .. BINDING .. [[(''); }, 100);
  };
  new MutationObserver(tell).observe(document, { subtree: true, childList: true, characterData: true,
    attributes: true, attributeFilter: ['hidden', 'disabled', 'checked', 'value', 'href', 'alt', 'title', 'open', 'class', 'style',
      'role', 'aria-label', 'aria-hidden', 'aria-expanded', 'aria-checked', 'aria-selected', 'aria-disabled'] });
  for (const e of ['input', 'change']) document.addEventListener(e, tell, true);
})()]]

function Browser:follow()
  if self.following then return true end
  self.following = true
  local ok, err = self:call("Runtime.addBinding", { name = BINDING, executionContextName = "boggart" })
  if ok then
    ok, err = self:call("Page.addScriptToEvaluateOnNewDocument",
      { source = OBSERVER, worldName = "boggart", runImmediately = true })
  end
  if not ok then return nil, err end -- actions and navigations still count
  return true
end

-- Events the browser keeps for the agent. Everything else is counted only.
local MOVES = { ["Page.loadEventFired"] = true, ["Page.frameNavigated"] = true, ["Page.navigatedWithinDocument"] = true }
function Browser:_event(msg)
  local m, p = msg.method, msg.params or {}
  self.events[m] = (self.events[m] or 0) + 1
  if MOVES[m] or m == "Runtime.bindingCalled" and p.name == BINDING then self:_moved() end
  if m == "Runtime.consoleAPICalled" then
    local parts = {}
    for i, a in ipairs(p.args or {}) do parts[i] = remote_value(a) end
    push_capped(self.console_log, { level = p.type or "log", text = table.concat(parts, " ") })
  elseif m == "Runtime.exceptionThrown" then
    local d = p.exceptionDetails or {}
    local text = d.exception and d.exception.description or d.text or "exception"
    push_capped(self.console_log, { level = "error", text = text })
  elseif m == "Log.entryAdded" then
    local e = p.entry or {}
    push_capped(self.console_log, { level = e.level or "info", text = (e.text or "")
      .. (e.url and e.url ~= "" and (" (" .. e.url .. ")") or "") })
  elseif m == "Network.requestWillBeSent" then
    local r = { id = p.requestId, method = p.request and p.request.method, url = p.request and p.request.url,
      type = p.type }
    self.net_by_id[p.requestId] = r
    push_capped(self.network_log, r)
  elseif m == "Network.responseReceived" then
    local r = self.net_by_id[p.requestId]
    if r and p.response then r.status = p.response.status; r.mime = p.response.mimeType end
  elseif m == "Network.loadingFailed" then
    local r = self.net_by_id[p.requestId]
    if r then r.failed = p.errorText or "failed" end
  elseif m == "Page.frameNavigated" and p.type == "BackForwardCacheRestore" then
    -- a page brought back whole from the cache never fires its load event again
    self.arrivals = self.arrivals + 1
  elseif m == "Page.loadEventFired" then self.arrivals = self.arrivals + 1
  elseif m == "Page.navigatedWithinDocument" and p.frameId == self.main_frame then
    self.same_document = self.same_document + 1
  elseif m == "Page.screencastFrame" then
    if self.live then self.live:frame(p) end
  elseif m == "Page.javascriptDialogOpening" then
    -- until somebody answers it the page runs nothing and answers no call
    self.dialog = { type = p.type, message = brief(p.message, M.MAX_DIALOG), default = brief(p.defaultPrompt, M.MAX_DIALOG) }
    if self.live then self.live:dialog(self.dialog) end
  elseif m == "Page.javascriptDialogClosed" then
    self.dialog = nil
    if self.live then self.live:dialog(nil) end
  elseif m == "Target.detachedFromTarget" and p.sessionId == self.session_id then
    self.session_id = nil
  end
end

-- Messages end in a NUL. One can be megabytes long (a picture of the page) and
-- comes in pieces of 64 KiB, so the pieces are kept apart until its end arrives
-- and only what is new is searched.
function Browser:_on_data(data)
  local from = 1
  while true do
    local z = data:find("\0", from, true)
    if not z then break end
    local frame = data:sub(from, z - 1)
    from = z + 1
    if #self.pieces > 0 then
      self.pieces[#self.pieces + 1] = frame
      frame, self.pieces = table.concat(self.pieces), {}
    end
    local ok, msg = pcall(json.decode, frame)
    if ok and type(msg) == "table" then
      local done = msg.id and self.calls[msg.id]
      if done then self.calls[msg.id] = nil; done(msg)
      elseif msg.id then self.replies[msg.id] = msg
      elseif msg.method then self:_event(msg) end
    end
  end
  if from <= #data then self.pieces[#self.pieces + 1] = data:sub(from) end
end

-- Nothing more will be answered: say so to whoever posted, and to who watches.
function Browser:_gone()
  local calls = self.calls
  self.calls, self.dialog = {}, nil
  for _, done in pairs(calls) do done{ error = { message = "browser exited" } } end
  if self.live then self.live:close() end
end

-- ---- routing a browser through a remote machine (BMUX-52) --------------------
--
-- A dev server on a remote machine listens on that machine's localhost, which
-- a local browser cannot reach. `ssh -D` gives a SOCKS5 proxy whose far end is
-- the remote host, and Chrome resolves names through a socks5 proxy on the far
-- side, so "localhost" in the address bar means the remote machine's. Chrome
-- normally sends loopback addresses direct whatever the proxy says;
-- `<-loopback>` in the bypass list turns that off, which is the whole point
-- here. The ssh client is $BOGGART_SSH (else ssh) with the user's own config
-- and keys; BatchMode keeps it from prompting on a terminal nobody watches.

local function free_port()
  local t = uv.new_tcp()
  local okb = t and uv.tcp_bind(t, "127.0.0.1", 0)
  local addr = okb and uv.tcp_getsockname(t)
  if t then uv.close(t) end
  return addr and addr.port
end

local function port_open(port, timeout_s)
  local done, ok = false, false
  local c = uv.new_tcp()
  uv.tcp_connect(c, "127.0.0.1", port, function(cerr) ok = cerr == nil; done = true end)
  wait(function() return done end, timeout_s or 1)
  if not uv.is_closing(c) then uv.close(c) end
  return ok
end

-- tunnel(host, opts) -> { port=, handle=, pid= } | nil, err
function M.tunnel(host, opts)
  opts = opts or {}
  if type(host) ~= "string" or host == "" or host:sub(1, 1) == "-" or host:find("[%s%c]") then
    return nil, "remote must be an ssh destination (host or user@host)"
  end
  local ssh = opts.ssh or os.getenv("BOGGART_SSH") or "ssh"
  local port = free_port()
  if not port then return nil, "no free local port for the ssh proxy" end
  local t = { port = port, host = host, err = {} }
  local errpipe = uv.new_pipe(false)
  local handle, pid = uv.spawn(ssh, { args = { "-N", "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes",
    "-D", "127.0.0.1:" .. port, "--", host }, stdio = { nil, nil, errpipe } }, function(code)
    t.dead, t.code = true, code
  end)
  if not handle then
    pcall(uv.close, errpipe)
    return nil, "could not start " .. ssh .. ": " .. tostring(pid)
  end
  t.handle, t.pid, t.errpipe = handle, pid, errpipe
  uv.read_start(errpipe, function(_, d) if d and #t.err < 64 then t.err[#t.err + 1] = d end end)
  local deadline = uv.hrtime() + (opts.timeout_s or M.TIMEOUT_S) * 1e9
  while not t.dead and uv.hrtime() < deadline do
    if port_open(port, 1) then return t end
    wait(function() return t.dead end, 0.1)
  end
  local ended = t.dead and t.code -- read before it is stopped, or that reads as its own exit
  M.untunnel(t)
  local why = table.concat(t.err):gsub("%s+$", "")
  return nil, "ssh -D to " .. host .. (ended and (" exited (" .. tostring(ended) .. ")") or " did not open its proxy in time")
    .. (why ~= "" and (": " .. why) or "")
end

function M.untunnel(t)
  if not t or t.closed then return end
  t.closed = true
  -- Waited for, not just signalled: closing the handle first would leave an
  -- ssh nobody reaps holding the port.
  if not t.dead and t.handle then
    pcall(uv.process_kill, t.handle, "sigterm")
    wait(function() return t.dead end, 2)
    if not t.dead then pcall(uv.process_kill, t.handle, "sigkill"); wait(function() return t.dead end, 2) end
  end
  for _, h in ipairs{ t.errpipe, t.handle } do
    if h and not uv.is_closing(h) then pcall(uv.close, h) end
  end
end

-- open(opts) -> browser | nil, err
-- opts.remote = "host": route every request, localhost included, through an
-- ssh SOCKS proxy on that host (BMUX-52).
function M.open(opts)
  opts = opts or {}
  local exe, err = M.find(opts.exe)
  if not exe then return nil, err end
  local tunnel
  if opts.remote then
    tunnel, err = M.tunnel(opts.remote, { ssh = opts.ssh, timeout_s = opts.timeout_s })
    if not tunnel then return nil, err end
  end
  seq = seq + 1
  local profile, temp = opts.profile, false
  if not profile then
    profile = sys.tmpdir() .. "/boggart-browser-" .. sys.pid() .. "-" .. seq
    temp = true
  end
  local args = {
    "--remote-debugging-pipe",
    "--user-data-dir=" .. profile,
    "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
    "--disable-sync", "--disable-component-update", "--mute-audio",
    -- A throwaway profile has no business in the user's keychain: without
    -- these, macOS Chrome can block its network service on a keychain prompt
    -- nobody will answer, and Linux Chrome asks the desktop's secret store.
    "--use-mock-keychain", "--password-store=basic",
  }
  if opts.headless ~= false then args[#args + 1] = "--headless=new" end
  if tunnel then
    args[#args + 1] = "--proxy-server=socks5://127.0.0.1:" .. tunnel.port
    args[#args + 1] = "--proxy-bypass-list=<-loopback>"
  end
  for _, a in ipairs(opts.args or {}) do args[#args + 1] = a end
  args[#args + 1] = "about:blank"

  local self = setmetatable({
    exe = exe, profile = profile, temp_profile = temp, pieces = {}, next_id = 0,
    replies = {}, calls = {}, events = {}, console_log = {}, network_log = {}, net_by_id = {},
    refs = {}, arrivals = 0, same_document = 0, revision = 0, timeout_s = opts.timeout_s or M.TIMEOUT_S,
    tunnel = tunnel, remote = tunnel and opts.remote or nil,
  }, Browser)
  self.to_browser, self.from_browser = uv.new_pipe(false), uv.new_pipe(false)
  -- fd 3 is what Chrome reads, fd 4 what it writes. Its stdout and stderr go
  -- nowhere: headless Chrome is chatty and none of it is for the agent.
  local handle, pid = uv.spawn(exe, { args = args,
    stdio = { nil, nil, nil, self.to_browser, self.from_browser } }, function(code, signal)
    self.dead = true
    self.exit_code, self.exit_signal = code, signal
    self:_gone()
    if self.name and M.on_change and M.sessions[self.name] == self then M.on_change(self.name, nil) end
  end)
  if not handle then
    pcall(uv.close, self.to_browser); pcall(uv.close, self.from_browser)
    M.untunnel(tunnel)
    return nil, "could not start " .. exe .. ": " .. tostring(pid)
  end
  self.handle, self.pid = handle, pid
  uv.read_start(self.from_browser, function(rerr, data)
    if data then self:_on_data(data)
    else self.eof = true end
  end)

  local version, verr = self:call_browser("Browser.getVersion", {})
  if not version then self:close(); return nil, "browser did not answer: " .. tostring(verr) end
  self.product = version.product
  local target, terr = self:call_browser("Target.createTarget", { url = "about:blank" })
  if not target then self:close(); return nil, terr end
  self.target_id = target.targetId
  local att, aerr = self:call_browser("Target.attachToTarget", { targetId = target.targetId, flatten = true })
  if not att then self:close(); return nil, aerr end
  self.session_id = att.sessionId
  for _, domain in ipairs{ "Page", "Runtime", "Network", "Log" } do
    local ok, derr = self:call(domain .. ".enable", {})
    if not ok then self:close(); return nil, derr end
  end
  return self
end

-- How a browser that is gone ended. A Mac nobody is logged in to has no login
-- session, and Chrome then stops itself about ten seconds after it starts:
-- AppKit asks that session for a service, waits, and raises (seen with Chrome
-- 122 on macOS 12). The console belongs to root while nobody is logged in.
function Browser:_exited()
  wait(function() return self.dead end, 2) -- its pipe closes before its exit is known
  local how = "browser exited"
  if (self.exit_signal or 0) ~= 0 then how = how .. " (signal " .. self.exit_signal .. ")"
  elseif (self.exit_code or 0) ~= 0 then how = how .. " (exit code " .. self.exit_code .. ")" end
  local console = uv.os_uname().sysname == "Darwin" and uv.fs_stat("/dev/console")
  if console and console.uid == 0 then
    how = how .. "; nobody is logged in to this Mac's screen, which Chrome can need even headless"
  end
  return how
end

local function ignore() end
function Browser:_send(method, params, session, timeout_s)
  if self.dead or self.closed then return nil, "browser is not running" end
  self.next_id = self.next_id + 1
  local id = self.next_id
  local msg = { id = id, method = method, params = params or {} }
  if session then msg.sessionId = session end
  uv.write(self.to_browser, json.encode(msg) .. "\0")
  local got = wait(function() return self.replies[id] ~= nil or self.dead or self.eof end,
    timeout_s or self.timeout_s)
  local reply = self.replies[id]
  self.replies[id] = nil
  if not got or not reply then
    self.calls[id] = ignore -- an answer that comes after all is not kept
    if self.dead or self.eof then return nil, method .. ": " .. self:_exited() end
    return nil, method .. ": no answer within " .. tostring(timeout_s or self.timeout_s) .. "s"
  end
  if reply.error then
    return nil, method .. ": " .. tostring(reply.error.message or json.encode(reply.error))
  end
  return reply.result or {}
end

-- A browser-level command (Target.*, Browser.*).
function Browser:call_browser(method, params, timeout_s) return self:_send(method, params, nil, timeout_s) end

-- A command to the page this browser drives.
function Browser:call(method, params, timeout_s)
  if not self.session_id then return nil, "the page is gone (its tab was closed)" end
  return self:_send(method, params, self.session_id, timeout_s)
end

-- post sends a command to the page and goes on. done(reply) gets the whole
-- answer, { result = } or { error = { message = } }, on the loop: it must not
-- wait. For what is sent many times a second (browserlive.lua).
function Browser:post(method, params, done)
  if self.dead or self.closed or self.eof then return nil, "browser is not running" end
  if not self.session_id then return nil, "the page is gone (its tab was closed)" end
  self.next_id = self.next_id + 1
  self.calls[self.next_id] = done or ignore
  uv.write(self.to_browser, json.encode{ id = self.next_id, method = method, params = params or {},
    sessionId = self.session_id } .. "\0")
  return true
end

function Browser:eval(expr)
  local r, err = self:call("Runtime.evaluate", { expression = expr, returnByValue = true,
    awaitPromise = true, userGesture = true })
  if not r then return nil, err end
  if r.exceptionDetails then
    local d = r.exceptionDetails
    return nil, "page threw: " .. tostring(d.exception and d.exception.description or d.text)
  end
  local v = r.result and r.result.value
  if v == json.null then v = nil end
  return v, nil, r.result
end

function Browser:location()
  local v = self:eval("({url: location.href, title: document.title})")
  return type(v) == "table" and v or { url = "?", title = "" }
end

function Browser:navigate(url)
  if type(url) ~= "string" or url == "" then return nil, "navigate needs a url" end
  -- Counted before the command goes: the load event can come right behind the
  -- reply and must not be missed.
  local loads = self.events["Page.loadEventFired"] or 0
  local r, err = self:call("Page.navigate", { url = url })
  if not r then return nil, err end
  if r.errorText and r.errorText ~= "" then return nil, "navigate " .. url .. ": " .. r.errorText end
  self.main_frame = r.frameId
  -- No loaderId means a same-document navigation (a #fragment): no load event.
  if r.loaderId then
    if not wait(function() return (self.events["Page.loadEventFired"] or 0) > loads or self.dead end,
        self.timeout_s) then
      return nil, "navigate " .. url .. ": page did not finish loading within " .. self.timeout_s .. "s"
    end
  end
  self.refs = {}
  return self:location()
end

-- The page's own history: the entries, the current one's position and whether
-- there is anywhere to go. The blank page every session starts on is not a
-- place a person went to, so going back stops before it.
function Browser:_history()
  local r, err = self:call("Page.getNavigationHistory", {})
  if not r then return nil, err end
  local entries, at = r.entries or {}, (r.currentIndex or 0) + 1
  local first = entries[1] and entries[1].url == "about:blank" and 2 or 1
  return { entries = entries, at = at, can_back = at > first, can_forward = at < #entries }
end

function Browser:info()
  local h, err = self:_history()
  if not h then return nil, err end
  local loc = self:location()
  return { url = loc.url, title = loc.title, can_back = h.can_back, can_forward = h.can_forward }
end

function Browser:_go(step)
  local h, err = self:_history()
  if not h then return nil, err end
  if not (step < 0 and h.can_back or step > 0 and h.can_forward) then
    return nil, "nothing to go " .. (step < 0 and "back" or "forward") .. " to"
  end
  -- counted before the command goes, as in navigate. Unlike navigate the reply
  -- does not say which kind of arrival to expect: a load, a page restored
  -- from the back/forward cache, or a move within the same document.
  local seen, within = self.arrivals, self.same_document
  local r, nerr = self:call("Page.navigateToHistoryEntry", { entryId = h.entries[h.at + step].id })
  if not r then return nil, nerr end
  if not wait(function() return self.arrivals > seen or self.same_document > within or self.dead end,
      self.timeout_s) then
    return nil, "page did not finish loading within " .. self.timeout_s .. "s"
  end
  if self.dead then return nil, "browser exited" end
  self.refs = {}
  return self:location()
end
function Browser:back() return self:_go(-1) end
function Browser:forward() return self:_go(1) end

function Browser:reload()
  local seen = self.arrivals
  local r, err = self:call("Page.reload", {})
  if not r then return nil, err end
  if not wait(function() return self.arrivals > seen or self.dead end, self.timeout_s) then
    return nil, "page did not finish loading within " .. self.timeout_s .. "s"
  end
  if self.dead then return nil, "browser exited" end
  self.refs = {}
  return self:location()
end

-- ---- snapshot ---------------------------------------------------------------

-- Roles that are layout, not content: their children are shown in their place.
local TRANSPARENT = { generic = true, none = true, presentation = true, LineBreak = true,
  InlineTextBox = true, LayoutTable = true, LayoutTableRow = true, LayoutTableCell = true }
local TEXT = { StaticText = true }
M.INTERACTIVE = { button = true, link = true, textbox = true, searchbox = true, checkbox = true,
  radio = true, combobox = true, listbox = true, option = true, menuitem = true,
  menuitemcheckbox = true, menuitemradio = true, tab = true, switch = true, slider = true,
  spinbutton = true, treeitem = true }

local function clip(s)
  s = tostring(s or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #s > M.MAX_TEXT then s = s:sub(1, M.MAX_TEXT) .. "..." end
  return s
end

local function axval(v)
  if type(v) ~= "table" then return nil end
  local x = v.value
  if x == nil or x == json.null then return nil end
  return x
end

-- render(nodes, opts) -> text, refs. Pure: takes Accessibility.getFullAXTree's
-- node list, so it is tested without a browser. refs maps "eN" to the node's
-- backendDOMNodeId.
function M.render(nodes, opts)
  opts = opts or {}
  local by_id, root = {}, nil
  for _, n in ipairs(nodes or {}) do
    by_id[n.nodeId] = n
    if not root and (n.parentId == nil or n.parentId == json.null) then root = n end
  end
  local lines, refs, count = {}, {}, 0
  local function walk(n, depth, parent_name)
    local role = axval(n.role) or ""
    local name = clip(axval(n.name))
    local show = not n.ignored and not TRANSPARENT[role] and role ~= ""
    if show and TEXT[role] then
      -- text that only repeats its parent's accessible name says nothing new
      if name ~= "" and name ~= parent_name and not opts.interactive then
        lines[#lines + 1] = string.rep("  ", depth) .. "- text: " .. json.encode(name)
      end
      return
    end
    if show and opts.interactive and not M.INTERACTIVE[role] then show = false end
    local child_depth = depth
    if show then
      local line = string.rep("  ", opts.interactive and 0 or depth) .. "- " .. role
      if name ~= "" then line = line .. " " .. json.encode(name) end
      local props = {}
      for _, p in ipairs(n.properties or {}) do
        local v = axval(p.value)
        if p.name == "level" and v then props[#props + 1] = "level=" .. tostring(v)
        elseif (p.name == "checked" or p.name == "pressed") and (v == true or v == "true" or v == "mixed") then
          props[#props + 1] = v == "mixed" and p.name .. "=mixed" or p.name
        elseif (p.name == "disabled" or p.name == "focused" or p.name == "required") and v == true then
          props[#props + 1] = p.name
        elseif p.name == "expanded" and v ~= nil then props[#props + 1] = "expanded=" .. tostring(v)
        end
      end
      if n.backendDOMNodeId and n.backendDOMNodeId ~= json.null then
        count = count + 1
        local ref = (opts.refs or "e") .. count
        refs[ref] = n.backendDOMNodeId
        props[#props + 1] = "ref=" .. ref
      end
      for _, p in ipairs(props) do line = line .. " [" .. p .. "]" end
      local value = axval(n.value)
      if value ~= nil and value ~= "" then line = line .. ": " .. json.encode(clip(value)) end
      lines[#lines + 1] = line
      child_depth = depth + 1
    end
    for _, cid in ipairs(n.childIds or {}) do
      local c = by_id[cid]
      if c then walk(c, child_depth, show and name or parent_name) end
    end
  end
  if root then walk(root, 0, nil) end
  return table.concat(lines, "\n"), refs
end

function Browser:snapshot(opts)
  local r, err = self:call("Accessibility.getFullAXTree", {})
  if not r then return nil, err end
  local text, refs = M.render(r.nodes, opts)
  -- Only this reader's refs are replaced. Someone watching the page in a pane
  -- re-reads it whenever they like, and must not renumber the elements an
  -- agent is about to click.
  local prefix = opts and opts.refs or "e"
  for ref in pairs(self.refs) do if ref:match("^%a+") == prefix then self.refs[ref] = nil end end
  for ref, id in pairs(refs) do self.refs[ref] = id end
  local loc = self:location()
  return string.format("page: %s\ntitle: %s\n%s", tostring(loc.url), tostring(loc.title),
    text ~= "" and text or "(empty page)"), nil, loc
end

-- ---- acting on elements -----------------------------------------------------

function Browser:_node(ref)
  if type(ref) ~= "string" then return nil, "a ref (e.g. e3) from the last snapshot is needed" end
  ref = ref:gsub("^@", ""):gsub("^ref=", "")
  local id = self.refs[ref]
  if not id then return nil, "unknown ref " .. ref .. ": take a new snapshot (refs reset on each one and on navigate)" end
  return id
end

function Browser:_object(ref)
  local id, err = self:_node(ref)
  if not id then return nil, err end
  local r, rerr = self:call("DOM.resolveNode", { backendNodeId = id })
  if not r then return nil, rerr end
  local obj = r.object and r.object.objectId
  if not obj then return nil, "element is gone: take a new snapshot" end
  return obj
end

function Browser:_on(ref, fn, ...)
  local obj, err = self:_object(ref)
  if not obj then return nil, err end
  local args = {}
  for i, v in ipairs{ ... } do args[i] = { value = v } end
  local r, cerr = self:call("Runtime.callFunctionOn", { objectId = obj, functionDeclaration = fn,
    arguments = args, returnByValue = true, awaitPromise = true, userGesture = true })
  if not r then return nil, cerr end
  if r.exceptionDetails then
    local d = r.exceptionDetails
    return nil, "page threw: " .. tostring(d.exception and d.exception.description or d.text)
  end
  return r.result and r.result.value
end

-- A click is real mouse input at the element's centre, so handlers that check
-- isTrusted or hit-testing behave as they do for a person. When the element
-- has no box (hidden, zero-size) the DOM click is the fallback.
function Browser:click(ref)
  local id, err = self:_node(ref)
  if not id then return nil, err end
  self:call("DOM.scrollIntoViewIfNeeded", { backendNodeId = id })
  local q = self:call("DOM.getContentQuads", { backendNodeId = id })
  local quad = q and q.quads and q.quads[1]
  if quad and #quad >= 8 then
    -- a page drawn larger for a viewer's screen takes positions in its own pixels
    local scale = self.size and self.size.scale or 1
    local x = (quad[1] + quad[3] + quad[5] + quad[7]) / 4 * scale
    local y = (quad[2] + quad[4] + quad[6] + quad[8]) / 4 * scale
    for _, kind in ipairs{ "mouseMoved", "mousePressed", "mouseReleased" } do
      local ok, merr = self:call("Input.dispatchMouseEvent", { type = kind, x = x, y = y,
        button = kind == "mouseMoved" and "none" or "left", clickCount = kind == "mouseMoved" and 0 or 1 })
      if not ok then return nil, merr end
    end
    return true
  end
  local ok, cerr = self:_on(ref, "function(){ this.click(); return true }")
  if ok == nil then return nil, cerr end
  return true
end

-- fill sets the value through the element's own prototype setter and fires
-- input and change, which is what frameworks that track the value (React's
-- controlled inputs) listen for; assigning .value alone is invisible to them.
local FILL = [[function(v){
  this.scrollIntoView({block: 'center'}); this.focus();
  if (this.isContentEditable) { this.textContent = v; }
  else {
    const d = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(this), 'value');
    if (d && d.set) d.set.call(this, v); else this.value = v;
  }
  this.dispatchEvent(new Event('input', {bubbles: true}));
  this.dispatchEvent(new Event('change', {bubbles: true}));
  return true }]]

function Browser:fill(ref, text)
  local ok, err = self:_on(ref, FILL, tostring(text or ""))
  if ok == nil then return nil, err end
  return true
end

-- type inserts text at the focus (after focusing ref when given), as typing would.
function Browser:type(text, ref)
  if ref then
    local ok, err = self:_on(ref, "function(){ this.focus(); return true }")
    if ok == nil then return nil, err end
  end
  local ok, err = self:call("Input.insertText", { text = tostring(text or "") })
  if not ok then return nil, err end
  return true
end

local KEYS = {
  Enter = { code = "Enter", vk = 13, text = "\r" }, Tab = { code = "Tab", vk = 9 },
  Escape = { code = "Escape", vk = 27 }, Backspace = { code = "Backspace", vk = 8 },
  Delete = { code = "Delete", vk = 46 }, Space = { key = " ", code = "Space", vk = 32, text = " " },
  ArrowUp = { code = "ArrowUp", vk = 38 }, ArrowDown = { code = "ArrowDown", vk = 40 },
  ArrowLeft = { code = "ArrowLeft", vk = 37 }, ArrowRight = { code = "ArrowRight", vk = 39 },
  Home = { code = "Home", vk = 36 }, End = { code = "End", vk = 35 },
  PageUp = { code = "PageUp", vk = 33 }, PageDown = { code = "PageDown", vk = 34 },
}

function Browser:press(key)
  if type(key) ~= "string" or key == "" then return nil, "press needs a key (Enter, Tab, Escape, a letter...)" end
  local k = KEYS[key]
  local down
  if k then
    down = { key = k.key or key, code = k.code, windowsVirtualKeyCode = k.vk, text = k.text }
  elseif #key == 1 then
    down = { key = key, text = key, windowsVirtualKeyCode = key:upper():byte() }
  else
    return nil, "unknown key " .. key
  end
  down.type = down.text and "keyDown" or "rawKeyDown"
  local ok, err = self:call("Input.dispatchKeyEvent", down)
  if not ok then return nil, err end
  ok, err = self:call("Input.dispatchKeyEvent", { type = "keyUp", key = down.key, code = down.code,
    windowsVirtualKeyCode = down.windowsVirtualKeyCode })
  if not ok then return nil, err end
  return true
end

local function take(list, clear)
  local out = {}
  for i, e in ipairs(list) do out[i] = e end
  if clear then for i = #list, 1, -1 do list[i] = nil end end
  return out
end

-- A page logs asynchronously: the message from a click's handler can still be
-- on its way when the click's own reply lands. Replies and events share one
-- ordered pipe, so the answer to a no-op evaluated in the page arrives after
-- everything the page said before it.
function Browser:_flush()
  self:call("Runtime.evaluate", { expression = "0", returnByValue = true }, 5)
end

function Browser:console(opts)
  self:_flush()
  return take(self.console_log, opts and opts.clear)
end

function Browser:network(opts)
  self:_flush()
  local out = take(self.network_log, opts and opts.clear)
  if opts and opts.clear then self.net_by_id = {} end
  return out
end

function Browser:screenshot(path)
  if type(path) ~= "string" or path == "" then return nil, "screenshot needs a path" end
  local r, err = self:call("Page.captureScreenshot", { format = "png" })
  if not r then return nil, err end
  local f, ferr = io.open(path, "wb")
  if not f then return nil, ferr end
  f:write(require("b64").decode(r.data or ""))
  f:close()
  return path
end

function Browser:close()
  if self.closed then return end
  if not self.dead then
    -- Browser.close lets Chrome flush the profile; the kill is the backstop.
    pcall(self._send, self, "Browser.close", {}, nil, 5)
    wait(function() return self.dead end, 5)
    if not self.dead and self.handle then pcall(uv.process_kill, self.handle, "sigkill") end
    wait(function() return self.dead end, 2)
  end
  self.closed = true
  self:_gone()
  if self.telling then self.telling:close(); self.telling = nil end
  for _, h in ipairs{ self.to_browser, self.from_browser, self.handle } do
    if h and not uv.is_closing(h) then pcall(uv.close, h) end
  end
  M.untunnel(self.tunnel)
  if self.temp_profile then pcall(sys.rmtree, self.profile) end
end

-- ---- the agent tool -----------------------------------------------------------

-- One browser per name, kept between tool calls so a sequence of calls drives
-- the same page.
M.sessions = {}

function M.close_all()
  for name, b in pairs(M.sessions) do pcall(b.close, b); M.sessions[name] = nil end
end

local opening = {}

local function get(name, a, create)
  local b = M.sessions[name]
  if b and (b.dead or b.closed) then M.sessions[name] = nil; b = nil end
  local remote = type(a.remote) == "string" and a.remote ~= "" and a.remote or nil
  if b and remote and b.remote ~= remote then
    return nil, "browser session " .. name .. " is already open"
      .. (b.remote and (" through " .. b.remote) or " locally") .. ": close it first or use another session"
  end
  if b or not create then return b end
  -- The tool and the control routes share these sessions, and opening yields
  -- to the loop: a second open of the same name meanwhile would start a
  -- second browser and leak the first.
  if opening[name] then return nil, "browser session " .. name .. " is still starting" end
  opening[name] = true
  local err
  -- Which program runs is the user's choice ($BOGGART_BROWSER), never the
  -- model's: the tool takes no exe. The ssh client is the user's too
  -- ($BOGGART_SSH); only the host is an argument.
  local okp, ob, oerr = pcall(M.open, { remote = remote })
  opening[name] = nil
  if not okp then return nil, tostring(ob) end
  b, err = ob, oerr
  if not b then return nil, err end
  M.sessions[name] = b
  b.name = name
  b:_moved()
  return b
end

local function fmt_console(list)
  if #list == 0 then return "(no console output)" end
  local lines = {}
  for i, e in ipairs(list) do lines[i] = "[" .. tostring(e.level) .. "] " .. tostring(e.text) end
  return table.concat(lines, "\n")
end

local function fmt_network(list)
  if #list == 0 then return "(no requests)" end
  local lines = {}
  for i, r in ipairs(list) do
    lines[i] = string.format("%s %s %s%s", tostring(r.method or "?"),
      r.failed and ("FAILED(" .. r.failed .. ")") or tostring(r.status or "..."),
      tostring(r.url), r.type and (" (" .. r.type .. ")") or "")
  end
  return table.concat(lines, "\n")
end

local ACTIONS = { open = true, navigate = true, back = true, forward = true, reload = true, info = true, snapshot = true, click = true, fill = true,
  type = true, press = true, eval = true, console = true, network = true, screenshot = true, close = true }
M.ACTIONS = ACTIONS
-- What may leave the page different, whether or not it answered well.
local CHANGES = { navigate = true, open = true, back = true, forward = true, reload = true,
  click = true, fill = true, type = true, press = true, eval = true }

-- act(args) -> result | nil, err, code. One verb on a named session, as data:
-- the agent tool (M.run) and the control routes (M.install) are two faces of
-- this, so a script on the control socket and an agent in a turn see the same
-- page, the same refs and the same answers. result.text is what the tool
-- returns; the other fields are the same thing structured. code says why it
-- failed: bad_request, not_found (no such session) or browser (the browser or
-- the page refused).
local act
function M.act(a)
  a = type(a) == "table" and a or {}
  local r, err, code = act(a)
  if CHANGES[a.action] then
    local b = M.sessions[type(a.session) == "string" and a.session ~= "" and a.session or "default"]
    if b then b:_moved() end
  end
  return r, err, code
end
function act(a)
  local action = a.action
  if not ACTIONS[action] then
    return nil, "unknown action " .. tostring(action)
      .. " (open, navigate, back, forward, reload, info, snapshot, click, fill, type, press, eval, console, network, screenshot, close)",
      "bad_request"
  end
  local name = type(a.session) == "string" and a.session ~= "" and a.session or "default"
  if action == "close" then
    local b = M.sessions[name]
    if not b then return nil, "no browser session " .. name, "not_found" end
    b:close(); M.sessions[name] = nil
    if M.on_change then M.on_change(name, nil) end
    return { session = name, closed = true, text = "closed browser session " .. name }
  end
  local create = action == "open" or action == "navigate"
  local b, err = get(name, a, create)
  if not b then
    if err then return nil, err, create and "browser" or "bad_request" end
    return nil, "no browser session " .. name .. ": start one with action=open", "not_found"
  end
  local res, rerr
  if action == "open" or action == "navigate" then
    if not a.url then
      return { session = name, product = b.product, remote = b.remote,
        text = "browser session " .. name .. " ready (" .. tostring(b.product) .. ")"
          .. (b.remote and (", routed through " .. b.remote) or "") }
    end
    res, rerr = b:navigate(a.url)
    if res then
      return { session = name, url = res.url, title = res.title,
        text = "navigated to " .. tostring(res.url) .. "\ntitle: " .. tostring(res.title) }
    end
  elseif action == "back" or action == "forward" or action == "reload" then
    res, rerr = b[action](b)
    if res then
      return { session = name, url = res.url, title = res.title,
        text = (action == "reload" and "reloaded " or "went " .. action .. " to ") .. tostring(res.url)
          .. "\ntitle: " .. tostring(res.title) }
    end
  elseif action == "info" then
    local revision = b.revision
    res, rerr = b:info()
    if res then
      return { session = name, url = res.url, title = res.title, can_back = res.can_back,
        can_forward = res.can_forward, revision = revision, text = "page: " .. tostring(res.url) .. "\ntitle: " .. tostring(res.title) }
    end
  elseif action == "snapshot" then
    if a.refs ~= nil and (type(a.refs) ~= "string" or #a.refs > 8 or not a.refs:match("^%l+$")) then
      return nil, "refs must be 1 to 8 lowercase letters", "bad_request"
    end
    if a.follow == true then b:follow() end
    -- read first: what changes while the tree is taken is news to the reader
    local loc, revision = nil, b.revision
    res, rerr, loc = b:snapshot{ interactive = a.interactive == true, refs = a.refs }
    if res then
      return { session = name, snapshot = res, url = loc.url, title = loc.title, revision = revision, text = res }
    end
  elseif action == "click" then
    res, rerr = b:click(a.ref)
    if res then return { session = name, ref = a.ref, text = "clicked " .. tostring(a.ref) } end
  elseif action == "fill" then
    res, rerr = b:fill(a.ref, a.text)
    if res then return { session = name, ref = a.ref, text = "filled " .. tostring(a.ref) } end
  elseif action == "type" then
    res, rerr = b:type(a.text, a.ref)
    if res then
      return { session = name, typed = #tostring(a.text or ""),
        text = "typed " .. #tostring(a.text or "") .. " characters" }
    end
  elseif action == "press" then
    res, rerr = b:press(a.key)
    if res then return { session = name, key = a.key, text = "pressed " .. tostring(a.key) } end
  elseif action == "eval" then
    local v
    v, rerr = b:eval(a.js or a.expression or "")
    if not rerr then
      local text = type(v) == "table" and json.encode(v) or (v == nil and "undefined" or tostring(v))
      return { session = name, value = v == nil and json.null or v, text = text }
    end
  elseif action == "console" then
    local list = b:console{ clear = a.clear == true }
    return { session = name, entries = #list == 0 and json.array or list, text = fmt_console(list) }
  elseif action == "network" then
    local list = b:network{ clear = a.clear == true }
    return { session = name, requests = #list == 0 and json.array or list, text = fmt_network(list) }
  elseif action == "screenshot" then
    res, rerr = b:screenshot(a.path)
    if res then return { session = name, path = res, text = "saved " .. res } end
  end
  -- A missing argument is the caller's mistake; anything else came from the page.
  local code = (type(rerr) == "string" and (rerr:find(" needs ", 1, true) or rerr:find("is needed", 1, true)
    or rerr:find("nothing to go", 1, true) or rerr:find("unknown ref", 1, true) or rerr:find("unknown key", 1, true))) and "bad_request" or "browser"
  return nil, tostring(rerr), code
end

-- run(args) -> text. The tool's body, also usable from Lua scripts.
function M.run(a)
  local r, err = M.act(a)
  if r then return r.text end
  return "Tool error: " .. tostring(err)
end

M.tool = {
  description = "Drive a headless browser (an installed Chrome, Chromium, Edge or Brave). "
    .. "action=open|navigate with url loads a page; back, forward and reload move through its "
    .. "history; info says where it is; snapshot returns the page's accessibility "
    .. "tree with element refs like [ref=e3] (interactive=true lists only controls); click, fill "
    .. "(set a field's value) and type take a ref from the last snapshot; press sends a key "
    .. "(Enter, Tab, Escape...); eval runs JavaScript and returns the result; console and network "
    .. "return what the page logged and requested (clear=true empties them); screenshot saves a "
    .. "PNG to path; close ends the session. Refs reset on every snapshot and navigation. "
    .. "open with remote=HOST routes the session through ssh so localhost means that host.",
  input_schema = {
    type = "object",
    properties = {
      action = { type = "string", enum = { "open", "navigate", "back", "forward", "reload", "info", "snapshot", "click", "fill", "type",
        "press", "eval", "console", "network", "screenshot", "close" } },
      url = { type = "string", description = "open/navigate: the page to load." },
      ref = { type = "string", description = "click/fill/type: element ref from the last snapshot, e.g. e3." },
      text = { type = "string", description = "fill/type: the text." },
      key = { type = "string", description = "press: Enter, Tab, Escape, Backspace, ArrowDown, a letter..." },
      js = { type = "string", description = "eval: a JavaScript expression; promises are awaited." },
      path = { type = "string", description = "screenshot: where to write the PNG." },
      interactive = { type = "boolean", description = "snapshot: only interactive elements." },
      clear = { type = "boolean", description = "console/network: empty the log after reading it." },
      session = { type = "string", description = "Name of the browser session (default \"default\")." },
      remote = { type = "string", description = "open: an ssh host (host or user@host) to route the "
        .. "session through, so localhost URLs reach that machine's dev servers." },
    },
    required = { "action" },
  },
  -- It starts a program and acts on web pages for the user, so smart mode asks.
  effect = "exec",
  -- Offered only where a browser is installed, so a model never sees a tool
  -- that can only fail.
  available = function() return M.find() ~= nil end,
  run = M.run,
}

-- ---- the control routes (BMUX-50) ---------------------------------------------
--
-- The same verbs on the control socket, so a script outside any agent turn
-- (`boggart ctl browser ...`, curl on the serve socket) drives the same named
-- sessions an agent does and can watch what it did. A browser call waits on
-- the page, so the route runs it on a scheduler coroutine and answers later
-- (threadapi.offloop_route): the serve loop keeps serving meanwhile.
local STATUS = { bad_request = 400, not_found = 404, busy = 429, browser = 502 }

local function respond(status, body)
  return status, json.encode(body), { content_type = "application/json" }
end

function M.install(C)
  local function told(name, b)
    return { session = name, running = b ~= nil, revision = b and b.revision or nil }
  end
  M.on_change = function(name, b)
    if C.server then pcall(C.server.broadcast, C.server, "message", json.encode{ sessions = { told(name, b) } }, "browser") end
  end
  C.route("GET", "/browser/events", function()
    local list = {}
    for name, b in pairs(M.sessions) do
      if not (b.dead or b.closed) then list[#list + 1] = told(name, b) end
    end
    table.sort(list, function(x, y) return x.session < y.session end)
    return "stream", "browser", json.encode{ all = true, sessions = #list == 0 and json.array or list }
  end, "SSE: which browser sessions changed: {sessions: [{session, running, revision}]}, all of them first (all: true). "
    .. "A snapshot answers with the revision it shows; {follow: true} in one also reports what the page changes by itself")
  C.route("GET", "/browser", function()
    local list = {}
    for name, b in pairs(M.sessions) do
      if not (b.dead or b.closed) then
        list[#list + 1] = { session = name, product = b.product, remote = b.remote }
      end
    end
    table.sort(list, function(x, y) return x.session < y.session end)
    return respond(200, { sessions = #list == 0 and json.array or list, available = M.find() ~= nil })
  end, "browser sessions open in this process (BMUX-50)")
  local function body(req)
    if not req.body or req.body == "" then return {} end
    local okj, t = pcall(json.decode, req.body)
    return okj and type(t) == "table" and t or nil
  end
  local not_an_object = { error = "body must be a JSON object", code = "bad_request" }
  -- The page itself, for a pane that shows it and a person who uses it
  -- (browserlive.lua). Both are POST: a token that may only read gets no more
  -- of a page this way than it does from snapshot, which is nothing.
  local function live(session)
    local b = M.sessions[session]
    if not b or b.dead or b.closed then
      return nil, respond(404, { error = "no browser session " .. session, code = "not_found" })
    end
    return require("browserlive").of(b)
  end
  C.route("POST", "/browser/([%w_.-]+)/frames", function(req, session)
    local a = body(req)
    if not a then return respond(400, not_an_object) end
    local page, status, answer, opts = live(session)
    if not page then return status, answer, opts end
    if not C.server then return respond(503, { error = "no stream without a server", code = "browser" }) end
    local channel, first, code = page:watch(C.server, a)
    if not channel then return respond(STATUS[code], { error = first, code = code }) end
    return "stream", channel, json.encode(first)
  end, "SSE: the page as pictures, for as long as the stream is open: {seq, width, height, scale, format: \"jpeg\", data: base64} "
    .. "for every change, the newest only when the reader is slow; also {dialog: {type, message, default}|false}, {problem} and {closed: true}. "
    .. "Body {width, height, scale}, optional: set the page's size in points and the pixels per point")
  C.route("POST", "/browser/([%w_.-]+)/input", function(req, session)
    local a = body(req)
    if not a then return respond(400, not_an_object) end
    local page, status, answer, opts = live(session)
    if not page then return status, answer, opts end
    if type(req.reply) ~= "userdata" then return respond(503, { error = "no input without a server", code = "browser" }) end
    local ok, err, code = page:input(a.events, function(n, why)
      if n then pcall(req.reply.send, req.reply, respond(200, { ok = true, session = session, accepted = n }))
      else pcall(req.reply.send, req.reply, respond(STATUS.browser, { error = why, code = "browser" })) end
    end)
    if not ok then return respond(STATUS[code], { error = err, code = code }) end
    return "defer"
  end, "a person's hands on the page: {events: [{kind, value}]}, 1 to 64 in order. mouse {action: move|press|release|wheel, x, y, button, "
    .. "buttons, clicks, dx, dy, modifiers}, key {action, key, text, modifiers, unshifted, base_layout, command}, paste and compose (text), "
    .. "size {width, height, scale}, dialog {accept, text}", { burst_s = 30 })
  C.route("POST", "/browser/([%w_.-]+)/(%a+)", function(req, session, action)
    local a = body(req)
    if not a then return respond(400, not_an_object) end
    a.action, a.session = action, session
    if not ACTIONS[action] then
      return respond(404, { error = "unknown browser action " .. action, code = "bad_request" })
    end
    return require("threadapi").offloop_route(req, "browser " .. action, function()
      local r, err, code = M.act(a)
      if not r then return respond(STATUS[code] or 500, { error = err, code = code or "browser" }) end
      r.ok = true
      return respond(200, r)
    end)
  end, "drive a browser session: open|navigate|back|forward|reload|info|snapshot|click|fill|type|press|eval|console|network|screenshot|close; "
    .. "body = the tool's arguments ({url}, {ref}, {ref, text}, {key}, {js}, {interactive, refs, follow}, {clear}, {path}, {remote})")
end

return M
