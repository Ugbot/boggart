-- tmux-style named-session verbs for saved bmux sessions (BMUX-325):
--
--   boggart bmux ls                 every saved session: name, live or saved, size
--   boggart bmux rename OLD NEW     rename a saved session no live server owns
--   boggart bmux kill NAME          delete a saved session no live server owns
--
-- A session is the layout and recipes a `boggart serve` saves under a name
-- (docs/bmux-journal.md). The verbs work on the store in BOGGART_HOME and take
-- the same owner claim a starting server takes, so a running server's session
-- is never changed under it: stop that server first. Choosing a name at start
-- is `boggart serve --socket PATH --bmux-session NAME`.
local Journal = require 'bmux.journal'
local M = {}

M.VERBS = { ls = true, list = true, rename = true, kill = true }

local USAGE = 'usage: boggart bmux ls | rename OLD NEW | kill NAME\n'

-- one line per name; names come from the store, so no control bytes reach the terminal
local function clean(s) return (tostring(s):gsub('[%z\1-\31\127]', '?')) end

-- run(args, out, err) -> exit code. args are the words after `bmux`.
function M.run(args, out, err)
  out = out or function(s) io.stdout:write(s) end
  err = err or function(s) io.stderr:write(s) end
  local verb = args[1]
  if verb == 'ls' or verb == 'list' then
    if #args ~= 1 then err(USAGE); return 2 end
    local rows = Journal.list()
    if #rows == 0 then out('no saved bmux sessions\n'); return 0 end
    for _, r in ipairs(rows) do
      out(string.format('%s\t%s\t%d bytes\n', clean(r.name),
        r.live and ('live (pid ' .. r.pid .. ')') or 'saved', r.bytes))
    end
    return 0
  end
  local result, why
  if verb == 'rename' then
    if #args ~= 3 then err(USAGE); return 2 end
    result, why = Journal.rename(args[2], args[3])
    if result then out('renamed ' .. clean(args[2]) .. ' to ' .. clean(result.name) .. '\n') end
  elseif verb == 'kill' then
    if #args ~= 2 then err(USAGE); return 2 end
    result, why = Journal.remove(args[2])
    if result then out('killed ' .. clean(result.name) .. '\n') end
  else
    err(USAGE); return 2
  end
  if not result then
    err('boggart bmux ' .. verb .. ': ' .. clean(why and why.message or 'failed') .. '\n')
    return 1
  end
  return 0
end

return M
