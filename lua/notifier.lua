-- OS notifications when an agent starts needing you (BMUX-42).
--
-- "Needs you" is a Fleet record's attention flag (lua/fleet.lua): set by a
-- provider hook (Stop, an approval ask, a Notification) or by a pane's bell
-- or OSC 9/777 notification (lua/bmux/agents.lua), cleared when the person
-- looks at it. The notifier turns the false -> true edge into one
-- notification. It does not decide what needs you; it only decides whether
-- interrupting the person is worth it:
--
--   * one notification per edge, not per poll: a record that stays flagged
--     with the same reported_at is the same event;
--   * not while the person is already looking at that agent (opts.focused);
--   * not twice for one agent inside the debounce window, so a pane ringing
--     its bell in a loop costs one notification, not a stream of them.
--
-- The sink is injected. The default (M.default_sink) is osascript on macOS
-- and notify-send elsewhere, spawned with a real argv (no shell, so nothing
-- in an agent's text needs escaping). BOGGART_NOTIFY=off turns it off.
local M = {}
M.DEBOUNCE = 30
local N = {}; N.__index = N

local function clean(s, limit)
  s = tostring(s or ''):gsub('[%z\1-\31\127]', ' '):gsub('\xC2[\x80-\x9F]', ' ')
  if #s > limit then
    local stop = limit + 1
    -- never cut inside a UTF-8 sequence
    while stop > 1 and (s:byte(stop) or 0) >= 128 and s:byte(stop) < 192 do stop = stop - 1 end
    s = s:sub(1, stop - 1)
  end
  return s
end

-- message(rec) -> {title, body}: the agent's name, and the most specific
-- reason it has for wanting the person.
function M.message(rec)
  local name = clean(rec.name or rec.kind or rec.provider or 'agent', 80)
  local why
  if type(rec.request) == 'table' then
    why = rec.request.summary or rec.request.name
    why = why and ('waiting for approval: ' .. tostring(why)) or 'waiting for approval'
  elseif type(rec.notification) == 'table' and (rec.notification.title or rec.notification.body) then
    local n = rec.notification
    why = n.title and n.body and (n.title .. ': ' .. n.body) or n.title or n.body
  elseif rec.reported_event == 'bell' then why = 'rang the bell'
  elseif rec.state == 'waiting_for_approval' then why = 'waiting for approval'
  elseif rec.state == 'waiting_for_answer' then why = 'waiting for an answer'
  else why = rec.activity end
  if why == nil or why == '' then why = 'finished its turn' end
  return { title = name .. ' needs you', body = clean(why, 400), link = M.link(rec) }
end

-- link(rec) -> bmux://inbox/<id> for an agent whose own ask is in the inbox,
-- else nil. A waiting thread's row names an ask the inbox watcher announces.
function M.link(rec)
  if type(rec.request) ~= 'table' or rec.request.id == nil or rec.source == 'thread' then return nil end
  local ok, id = pcall(function() return require('approvals').fleet_id(rec) end)
  return ok and require('inboxlink').url(id) or nil
end

-- new{sink=fn(n), focused=fn(rec)->bool, debounce=seconds, clock=fn()->seconds}
function M.new(opts)
  opts = opts or {}
  assert(opts.sink == nil or type(opts.sink) == 'function', 'invalid notifier sink')
  assert(opts.focused == nil or type(opts.focused) == 'function', 'invalid notifier focus test')
  local debounce = opts.debounce or M.DEBOUNCE
  assert(type(debounce) == 'number' and debounce >= 0, 'invalid notifier debounce')
  return setmetatable({ sink = opts.sink, focused = opts.focused, debounce = debounce,
    clock = opts.clock or os.time, agents = {}, sent = 0, suppressed = 0, errors = 0 }, N)
end

-- check(records): look at every record once and notify on new edges.
-- Returns how many notifications went to the sink.
function N:check(records)
  local now, sent, present = self.clock(), 0, {}
  for _, rec in ipairs(records) do
    local id = rec.id
    if id ~= nil then
      present[id] = true
      local st = self.agents[id]
      if rec.attention == true then
        local key = tostring(rec.reported_at or rec.reported_event or 'attention')
        if not st or not st.on or st.key ~= key then
          st = st or {}; self.agents[id] = st
          st.on, st.key = true, key
          if self.focused and self.focused(rec) then
            self.suppressed = self.suppressed + 1
          elseif st.last and now - st.last < self.debounce then
            self.suppressed = self.suppressed + 1
          else
            st.last = now
            if self.sink then
              local n = M.message(rec); n.agent_id = id; n.event = rec.reported_event
              local ok = pcall(self.sink, n)
              if ok then sent = sent + 1; self.sent = self.sent + 1 else self.errors = self.errors + 1 end
            end
          end
        end
      elseif st then
        st.on = false
      end
    end
  end
  -- a retired record leaves the roster; keep the table bounded by the roster
  for id in pairs(self.agents) do if not present[id] then self.agents[id] = nil end end
  return sent
end

-- observe(registry): check on every Fleet change. A second notifier on the
-- same registry replaces the first (one observer key).
function N:observe(registry)
  self.registry = registry
  registry:watch('notifier', function(r) self:check(r:records()) end)
  self:check(registry:records())
  return self
end
function N:close()
  if self.registry then self.registry:watch('notifier', nil); self.registry = nil end
end

-- ---- inbox asks nobody has answered (BBONE-147) --------------------------------
-- An approval or question parked by this serve (a thread's turn, a plain serve
-- job) or left by one that stopped. Whoever is at a client answers it in
-- seconds, so it is announced only once it has waited M.INBOX_AFTER seconds,
-- and once. The notice says that something waits and carries the link that
-- opens it (lua/inboxlink.lua); it carries no decision and no way to make one.
-- A Fleet agent's own ask has the edge above instead.
M.INBOX_AFTER = 10
M.INBOX_EVENTS = { 'approval:new', 'approval:resolved', 'question:asked', 'question:resolved' }
local I = {}; I.__index = I

-- inbox_items() -> { {id, thread_id?, what, agent?, summary}, ... }
function M.inbox_items()
  local out = {}
  local function str(v) return type(v) == 'string' and v or nil end
  for _, it in ipairs(require('approvals').parked()) do
    out[#out + 1] = { id = it.id, thread_id = str(it.child_thread_id) or str(it.thread_id), what = 'approval',
      agent = str(it.agent), summary = str(it.summary) or str(it.tool) }
  end
  for _, q in ipairs(require('questions').list()) do
    out[#out + 1] = { id = q.id, thread_id = str(q.thread_id), what = 'answer', summary = str(q.prompt) }
  end
  return out
end

-- inbox{sink=fn(n), emit=fn(n), items=fn, after=seconds, clock=fn()->ms} ->
-- watcher. sink is the desktop; emit is every client of the event stream.
function M.inbox(opts)
  opts = opts or {}
  local uv = require('uv')
  return setmetatable({ sink = opts.sink, emit = opts.emit, items = opts.items or M.inbox_items,
    after = (opts.after or M.INBOX_AFTER) * 1000, clock = opts.clock or uv.now, seen = {}, handles = {} }, I)
end

-- check() -> ms until the next ask is due, or nil. Announces what is due now:
-- one ask by name, several at once as one count, never one notice each.
function I:check()
  local now, present, due, wait = self.clock(), {}, {}, nil
  for _, it in ipairs(self.items()) do
    present[it.id] = true
    local st = self.seen[it.id]
    if not st then st = { at = now }; self.seen[it.id] = st end
    if not st.told then
      local left = st.at + self.after - now
      if left <= 0 then st.told = true; due[#due + 1] = it
      elseif not wait or left < wait then wait = left end
    end
  end
  for id in pairs(self.seen) do if not present[id] then self.seen[id] = nil end end
  if #due > 0 then
    local n
    if #due == 1 then
      local it = due[1]
      n = { title = clean((it.agent or 'boggart') .. ' waits for ' .. (it.what == 'answer' and 'an answer' or 'approval'), 120),
        body = clean(it.summary, 400), id = it.id, thread_id = it.thread_id }
    else
      n = { title = 'boggart waits for you', body = #due .. ' asks in the inbox' }
    end
    n.count, n.open = #due, 'inbox'
    n.link = require('inboxlink').url(n.id)
    if self.sink then pcall(self.sink, n) end
    if self.emit then pcall(self.emit, n) end
  end
  return wait
end

-- waiting() -> the items that were announced and are still unanswered
function I:waiting()
  local out = {}
  for _, it in ipairs(self.items()) do
    if self.seen[it.id] and self.seen[it.id].told then out[#out + 1] = it end
  end
  return out
end

-- look again now, and when the next ask is due
function I:arm()
  if self.closed then return end
  local ok, wait = pcall(self.check, self)
  if self.timer then self.timer:stop() end
  if not ok or not wait then return end
  local uv = require('uv')
  if not self.timer then self.timer = uv.new_timer(); uv.unref(self.timer) end
  self.timer:start(math.ceil(wait), 0, function() self:arm() end)
end

function I:observe(events)
  self.events = events
  for _, name in ipairs(M.INBOX_EVENTS) do
    self.handles[#self.handles + 1] = events.on(name, function() self:arm() end,
      { desc = 'notifier: unanswered inbox asks', source = 'notifier.lua' })
  end
  self:arm()
  return self
end
function I:close()
  if self.closed then return end
  self.closed = true
  for _, h in ipairs(self.handles) do pcall(self.events.off, h) end
  if self.timer then self.timer:stop(); self.timer:close(); self.timer = nil end
end

local function spawn(file, args)
  local okuv, uv = pcall(require, 'uv')
  if not okuv then return end
  local handle
  handle = uv.spawn(file, { args = args }, function()
    if handle and not handle:is_closing() then handle:close() end
  end)
  -- a notification must never keep the loop (or a quitting server) alive
  if handle then uv.unref(handle) end
end

-- Not every desktop can say what a click does, so the link is the body's last line.
local function body_of(n) return n.link and n.body .. '\n' .. n.link or n.body end

-- ask(file, args, ms, done(code, out, late)): one child, what it prints, and
-- a deadline after which it is stopped. Holds no loop open either.
local function ask(file, args, ms, done)
  local uv = require('uv')
  local pipe, timer, out, code, late, h = uv.new_pipe(false), uv.new_timer(), '', nil, false, nil
  local function over() if code and pipe:is_closing() then done(code, out, late) end end
  h = uv.spawn(file, { args = args, stdio = { nil, pipe, nil } }, function(c)
    code = c; h:close(); timer:close(); over()
  end)
  if not h then pipe:close(); timer:close(); return done(-1, '', false) end
  uv.unref(h); uv.unref(pipe); uv.unref(timer)
  pipe:read_start(function(_, chunk)
    if chunk then out = (out .. chunk):sub(1, 200) else pipe:close(); over() end
  end)
  timer:start(ms, 0, function() late = true; h:kill('sigterm') end)
end

-- A click can open the inbox where notify-send takes an action and the desktop
-- knows what opens a bmux:// link. notify-send then stays until the notice is
-- gone, so only a few wait at a time and none for longer than this.
M.CLICK_MAX, M.CLICK_WAIT_MS = 4, 10 * 60 * 1000
local clickable = 0

M.sinks = {
  -- the text travels as `on run argv` arguments, not inside the script
  osascript = function(n)
    spawn('/usr/bin/osascript', { '-e', 'on run argv', '-e',
      'display notification (item 2 of argv) with title (item 1 of argv)',
      '-e', 'end run', n.title, body_of(n) })
  end,
  notify_send = function(n)
    local function plain() spawn('notify-send', { '--app-name=boggart', n.title, body_of(n) }) end
    if not n.link or clickable >= M.CLICK_MAX then return plain() end
    clickable = clickable + 1
    ask('xdg-mime', { 'query', 'default', 'x-scheme-handler/bmux' }, 5000, function(code, app)
      if code ~= 0 or not app:find('%S') then clickable = clickable - 1; return plain() end
      ask('notify-send', { '--app-name=boggart', '--action=default=Open the inbox', n.title, body_of(n) }, M.CLICK_WAIT_MS,
        function(status, said, late)
          clickable = clickable - 1
          if said:find('^default%s*$') then spawn('xdg-open', { n.link })
          -- one from before actions refuses the option and shows nothing
          elseif status ~= 0 and not late then plain() end
        end)
    end)
  end,
}

local function on_path(name)
  for dir in (os.getenv('PATH') or ''):gmatch('[^:]+') do
    local f = io.open(dir .. '/' .. name, 'rb')
    if f then f:close(); return true end
  end
  return false
end

-- default_sink() -> sink or nil: nil when turned off or when this OS has no
-- notifier we know how to reach.
function M.default_sink()
  local env = (os.getenv('BOGGART_NOTIFY') or ''):lower()
  if env == 'off' or env == '0' or env == 'false' or env == 'no' then return nil end
  local okuv, uv = pcall(require, 'uv')
  local sys = okuv and uv.os_uname and select(2, pcall(uv.os_uname)) or nil
  local name = type(sys) == 'table' and sys.sysname or ''
  if name == 'Darwin' then return M.sinks.osascript end
  if name ~= '' and not name:find('Windows', 1, true) and on_path('notify-send') then return M.sinks.notify_send end
  return nil
end
M.body_of = body_of

-- notify(title, body): one notification through the default sink, for a
-- caller with its own reason to interrupt (Studio's approval ask).
function M.notify(title, body)
  local sink = M.default_sink()
  if not sink then return false end
  return (pcall(sink, { title = clean(title, 120), body = clean(body, 400) }))
end
return M
