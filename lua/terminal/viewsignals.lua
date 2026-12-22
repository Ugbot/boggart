-- What a terminal view does with its pane's typed OSC events (BMUX-318/319).
-- Studio's pane and any other view share it, local or attached: a local
-- terminal's events() and an attached one's (lua/terminal/remote.lua) have
-- the same shape.
local Events = require 'terminal.events'
local M = {}
-- apply(view, term, events, host): view gets title/cwd/bell/notification.
-- host = {clipboard = {read, write}, set_clipboard = fn(text),
--   get_clipboard = fn() -> text, pane_id = id | nil}
-- pane_id is given for a pane whose events no server already published, so
-- the terminal.* bus hears each event exactly once (BMUX-40).
function M.apply(view, term, events, host)
  host = host or {}
  local policy = host.clipboard or {}
  for _, event in ipairs(events) do
    local kind = event.type
    if kind == 'title' and not view.custom_title then view.title = event.text
    elseif kind == 'cwd' then view.cwd = event.text
    elseif kind == 'bell' then view.bell = true; view.bells = (view.bells or 0) + 1
    elseif kind == 'notification' then view.notification = event
    elseif kind == 'clipboard' then
      if event.query then
        -- Answer only what the user allowed; the reply goes through the
        -- terminal's own reply queue, which checks the policy again.
        if policy.read and host.get_clipboard and term.clipboard_reply then
          local ok, text = pcall(host.get_clipboard)
          if ok and type(text) == 'string' then pcall(term.clipboard_reply, term, event.selection, event.bel, text) end
        end
      elseif policy.write and host.set_clipboard and type(event.text) == 'string' then
        pcall(host.set_clipboard, event.text)
      end
    end
    if host.pane_id ~= nil then
      local copy = {}; for k, v in pairs(event) do copy[k] = v end
      pcall(Events.publish, host.pane_id, copy)
    end
  end
end
return M
