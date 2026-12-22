-- Explicit batch boundary: feeding never calls Lua or subscribers.
local bus = require "bus"
local json = require "json"
local M = {}
local function identity(pane_id)
  assert((math.type(pane_id) == "integer" and pane_id > 0)
    or (type(pane_id) == "string" and #pane_id > 0 and #pane_id <= 256 and not pane_id:find("%z")),
    "trusted pane identity required")
end
-- A clipboard request is checked against the policy now, not when it was
-- parsed: an earlier subscriber may have revoked permission or closed the
-- terminal, and a revoked request must not be delivered.
function M.allowed(term, event)
  if event.type ~= "clipboard" then return true end
  local ok, policy = pcall(term.clipboard_policy, term)
  return ok and policy.generation == event.clipboard_generation
    and (event.query and policy.read or not event.query and policy.write) or false
end
-- publish(pane_id, event): one typed event on terminal.<type>.
function M.publish(pane_id, event)
  identity(pane_id)
  event.pane_id = pane_id
  bus.publish("terminal." .. event.type, json.encode(event))
end
function M.drain(term, pane_id)
  identity(pane_id)
  local events, dropped = term:events()
  local published = 0
  for _, event in ipairs(events) do
    if M.allowed(term, event) then M.publish(pane_id, event); published = published + 1 end
  end
  return published, dropped
end
return M
