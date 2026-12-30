-- inboxlink.lua -- bmux://inbox/<id>, the link an inbox notice carries.
--
-- It names one item of the approval inbox (GET /approvals) or one open
-- question (GET /questions), and `bmux://inbox` the inbox itself. Following
-- it shows the item and nothing more: there is no verb, no answer and no
-- parameter in it, and a link with anything after the id is refused, so a
-- page that gets somebody to click one can only open a list they already
-- have. The id is text from outside until a list the server sent has it.
local M = {}
M.PREFIX = 'bmux://inbox'
M.ID_MAX = 128

-- the characters an ask's or a question's id is made of
function M.valid(id)
  return type(id) == 'string' and #id <= M.ID_MAX and id:match('^[%w][%w%.:_%-]*$') ~= nil
end

-- url(id?) -> the link, or nil for an id that cannot be in one
function M.url(id)
  if id == nil then return M.PREFIX end
  return M.valid(id) and M.PREFIX .. '/' .. id or nil
end

function M.is_link(text) return type(text) == 'string' and text:lower():find('^bmux:') ~= nil end

-- parse(text) -> { id = string|nil } | nil, why
function M.parse(text)
  if type(text) ~= 'string' or #text > 1024 then return nil, 'not a bmux link' end
  -- a browser may lower-case the scheme and host, or escape the id's colon
  local rest = text:match('^[bB][mM][uU][xX]://[iI][nN][bB][oO][xX](.*)$')
  if not rest then return nil, 'a bmux link is ' .. M.PREFIX .. '/<id>' end
  if rest == '' or rest == '/' then return {} end
  local id = rest:match('^/(.+)$')
  id = id and id:gsub('%%3[aA]', ':')
  if not M.valid(id) then return nil, 'that link names no inbox item' end
  return { id = id }
end
return M
