-- integrations.lua -- one answer to "what is this boggart connected to?":
-- the MCP servers it is a client of, the LLM Station link, and the tracker
-- backend. /health and GET /integrations on the control plane carry it, and
-- the cTUI status row shows the one-line form.
--
-- It is read by anything that can reach the control plane, so it is built from
-- an allow-list of fields. An MCP server's env and headers hold tokens; a
-- command line or URL can too. None of them is copied, whatever mcphost keeps.
local M = {}

-- The MCP row fields that are safe to publish. `reason` is already cleaned
-- by mcpconfig.clean before mcphost stores it.
local MCP_FIELDS = { "name", "source", "state", "tools", "era", "reason" }

local function mcp()
  local host = bog and bog.mcphost
  local ok, rows = pcall(function() return host and host.servers() or {} end)
  if not ok or type(rows) ~= "table" then rows = {} end
  local out, connected = {}, 0
  for _, r in ipairs(rows) do
    if type(r) == "table" then
      local row = {}
      for _, k in ipairs(MCP_FIELDS) do
        local v = r[k]
        if type(v) == "string" or type(v) == "number" or type(v) == "boolean" then row[k] = v end
      end
      if row.state == "connected" then connected = connected + 1 end
      out[#out + 1] = row
    end
  end
  return { servers = out, total = #out, connected = connected }
end

-- enabled()/up() and not stationlink.status(): status() also looks for the
-- station binary on disk, and the cTUI asks for this on every paint.
local function station()
  local stn = bog and bog.station
  if not (stn and stn.enabled and stn.up) then return { built = false, enabled = false, up = false } end
  local okd, en, why = pcall(stn.enabled)
  local oku, up = pcall(stn.up)
  en = okd and en and true or false
  up = oku and up and true or false
  return { built = en or why ~= "not built", enabled = en, up = up,
    why = (not en) and why or ((not up) and stn.why or nil) }
end

local function tracker()
  local t = bog and bog.tracker
  local ok, b = pcall(function() return t and t.backend and t.backend() end)
  -- the mcp backend's server is a configured name, never a command or URL
  local oks, server = pcall(function() return b == "mcp" and t.mcp_server and t.mcp_server() or nil end)
  return { backend = ok and b or nil, server = oks and server or nil }
end

function M.status()
  return { mcp = mcp(), station = station(), tracker = tracker() }
end

-- "mcp 1 · station down · tracker native": connected MCP servers, the station
-- link (off when this build or session cannot use it at all), the backend.
function M.line(s)
  s = s or M.status()
  local mc = s.mcp or {}
  local m = "mcp " .. tostring(mc.connected or 0)
  if (mc.total or 0) > (mc.connected or 0) then m = m .. "/" .. tostring(mc.total) end
  local st = s.station or {}
  local sword = st.up and "up" or ((st.built and st.enabled) and "down" or "off")
  local parts = { m, "station " .. sword }
  if s.tracker and s.tracker.backend then
    parts[#parts + 1] = "tracker " .. s.tracker.backend .. (s.tracker.server and (" " .. s.tracker.server) or "")
  end
  return table.concat(parts, " \u{00B7} ")
end

return M
