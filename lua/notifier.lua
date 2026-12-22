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
  return { title = name .. ' needs you', body = clean(why, 400) }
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

M.sinks = {
  -- the text travels as `on run argv` arguments, not inside the script
  osascript = function(n)
    spawn('/usr/bin/osascript', { '-e', 'on run argv', '-e',
      'display notification (item 2 of argv) with title (item 1 of argv)',
      '-e', 'end run', n.title, n.body })
  end,
  notify_send = function(n)
    spawn('notify-send', { '--app-name=boggart', n.title, n.body })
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

-- notify(title, body): one notification through the default sink, for a
-- caller with its own reason to interrupt (Studio's approval ask).
function M.notify(title, body)
  local sink = M.default_sink()
  if not sink then return false end
  return (pcall(sink, { title = clean(title, 120), body = clean(body, 400) }))
end
return M
