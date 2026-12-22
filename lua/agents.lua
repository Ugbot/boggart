-- agents.lua -- standard agent specs. A spec is { system?, model?, skills={} }.
-- Standard agents live under lua/agents/<name>.lua (embedded defaults,
-- overlay-able under ~/.boggart/lua/agents/). Spawn one by name.
--
-- A spec may also come from the team binding (.boggart/team/<scope>/agent/,
-- lua/moot.lua): data only, and only when the acting principal may see it.
-- A module of the same name comes first.
local M = {}

function M.load(name)
  local ok, mod = pcall(require, "agents." .. name)
  if ok and type(mod) == "table" then return mod end
  local okm, moot = pcall(require, "moot")
  if okm then
    local okt, spec = pcall(moot.agent, name)
    if okt and spec then return spec end
  end
  return nil
end

function M.list()
  -- known embedded standard agents (overlay may add more, not enumerated here)
  return { "coordinator", "planner", "researcher", "coder", "critic" }
end

return M
