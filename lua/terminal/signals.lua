-- One drain per server terminal (BMUX-318, BMUX-40).
--
-- term:events() empties the native queue, so two readers would each lose what
-- the other took: the checkpoint journal used to drain it, keep the cwd and
-- drop every title, bell and notification. Every consumer now reads the state
-- folded here instead: checkpoint cwd, attached views, the Fleet roster, and
-- the terminal.* bus, which gets each event once, as it is drained.
local Events = require 'terminal.events'
local M = {}
local TEXT = 4096
-- Strip controls and cap at a whole UTF-8 sequence: titles reach status
-- lines and other terminals, where a raw escape would act, not print.
local function clean(s, n)
  if type(s) ~= 'string' or not utf8.len(s) then return nil end
  s = s:gsub('[%z\1-\31\127]', ' '):gsub('\194[\128-\159]', ' ')
  if #s > n then s = s:sub(1, (utf8.offset(s, 0, n + 1) or n + 1) - 1) end
  return s
end
local function fresh()
  return { seq = 0, bells = 0, notifications = 0, clipboards = 0, cwds = 0, commands = 0, dropped = 0 }
end
-- drain(entry) -> signals: folds whatever the terminal queued since the last
-- drain into entry.signals and publishes each event on terminal.<type>.
-- Counters only grow, so a consumer that remembers the last count it saw
-- knows how many bells or notifications it missed without a queue of its own.
function M.drain(entry)
  local s = entry.signals or fresh(); entry.signals = s
  local term = entry.term
  if not term or entry.frozen then return s end
  local ok, events, dropped = pcall(term.events, term)
  if not ok then return s end
  s.dropped = s.dropped + (dropped or 0)
  for _, event in ipairs(events) do
    if Events.allowed(term, event) then
      local kind = event.type
      if kind == 'title' then s.title = clean(event.text, TEXT)
      elseif kind == 'cwd' then s.cwd = event.text; s.cwds = s.cwds + 1
      elseif kind == 'bell' then s.bells = s.bells + 1
      elseif kind == 'notification' then
        s.notifications = s.notifications + 1
        s.notification = { title = clean(event.title, TEXT), body = clean(event.body, TEXT),
          urgency = math.type(event.urgency) == 'integer' and event.urgency or nil }
      elseif kind == 'shell' then
        -- a finished command (OSC 133 D). A shell also sends D before its
        -- first prompt, when nothing has run: only one after a C counts.
        if event.mark == 'C' then s.command_open = true
        elseif event.mark == 'D' and s.command_open then s.command_open = nil; s.commands = s.commands + 1 end
      elseif kind == 'clipboard' and not event.query then
        -- Queries are not answered for a server pane: the clipboard that
        -- matters is the viewer's, on another machine, and no reply path
        -- carries it back. The core still needs read policy to emit one.
        s.clipboards = s.clipboards + 1
        s.clipboard = { selection = event.selection, text = event.text }
      end
      s.seq = s.seq + 1
      local published, why = pcall(Events.publish, entry.id, event)
      if not published then s.publish_error = tostring(why):sub(1, 256) end
    end
  end
  return s
end
-- wire(signals, clipboard) -> the bounded copy an attached view receives.
-- clipboard is true only when this reader should get the latest OSC 52 text.
function M.wire(s, clipboard)
  local out = { seq = s.seq, bells = s.bells, notifications = s.notifications, title = s.title }
  if s.notification then
    local n = s.notification
    out.notification = { title = n.title, body = n.body, urgency = n.urgency }
  end
  if clipboard and s.clipboard then
    out.clipboard = { seq = s.clipboards, selection = s.clipboard.selection, text = s.clipboard.text }
  end
  return out
end
return M
