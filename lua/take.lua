-- take.lua -- one door for a submitted composer line. The REPL, the cTUI and
-- the studio all call parse() so `/commands`, `!bash` and `@file` mentions
-- mean the same thing on every surface.
local mention = require("mention")

local M = {}

-- kind(line) -> "empty" | "bash" | "slash" | "prompt", and the line trimmed
function M.kind(line)
  line = tostring(line or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if line == "" then return "empty", line end
  if line:sub(1, 1) == "!" then return "bash", line end
  if line:match("^/%a") then return "slash", line end
  return "prompt", line
end

function M.parse(line)
  local kind
  kind, line = M.kind(line)
  if kind == "empty" then return { kind = "empty" } end
  if kind == "bash" then
    return { kind = "bash", command = line:sub(2):gsub("^%s+", "") }
  end
  if kind == "slash" then
    return { kind = "slash", line = line }
  end
  local expanded, notes = mention.expand(line)
  return { kind = "prompt", text = expanded, notes = notes }
end

function M.run_bash(command)
  command = tostring(command or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if command == "" then return false, "empty command" end
  if not (bog and bog.tools and bog.tools.run) then
    return false, "bash is unavailable"
  end
  local ok, out = pcall(bog.tools.run, "bash", { command = command })
  -- Every front's !bash comes through here, so this is where @terminal's
  -- shared record is kept.
  mention.record_terminal(command, tostring(out), ok)
  if not ok then return false, tostring(out) end
  return true, tostring(out)
end

-- Last assistant reply in the active session, for /copy.
function M.last_assistant(sess)
  sess = sess or (bog and bog.active_session and bog.active_session())
  local msgs = sess and sess.messages or {}
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if m.role == "assistant" then
      if type(m.content) == "string" then return m.content end
      if type(m.content) == "table" then
        local parts = {}
        for _, b in ipairs(m.content) do
          if type(b) == "table" and b.type == "text" then
            parts[#parts + 1] = b.text or ""
          end
        end
        return table.concat(parts, "\n")
      end
    end
  end
  return ""
end

return M
