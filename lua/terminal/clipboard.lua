-- OSC 52 clipboard policy for terminal hosts (BMUX-319).
--
-- The native core denies OSC 52 until its host says otherwise; this is the
-- one place a host learns what the user chose. A program may set the
-- clipboard ("write", the default, as most terminals allow); reading it back
-- ("read-write") hands the clipboard to whatever runs in the pane, so it is
-- never the default. "off" leaves the core's denial in place.
--
-- Order: $BOGGART_TERMINAL_CLIPBOARD, then the host's own setting, then
-- "terminal_clipboard" in config.json, then "write".
local M = {}
local modes = {
  off = { read = false, write = false },
  write = { read = false, write = true },
  ["read-write"] = { read = true, write = true },
}
M.DEFAULT = "write"
-- parse(value) -> {read, write, mode} | nil, error
function M.parse(value)
  local mode = modes[value]
  if not mode then return nil, "terminal clipboard must be off, write or read-write" end
  return { read = mode.read, write = mode.write, mode = value }
end
-- policy(setting?) -> {read, write, mode}. An unknown value anywhere falls
-- back to "off": a typo must not widen what a pane can reach.
function M.policy(setting)
  local value = os.getenv("BOGGART_TERMINAL_CLIPBOARD")
  if value == nil or value == "" then value = setting end
  -- Without a user directory userconfig would read ./config.json, which is
  -- whatever project the host happens to run in.
  if value == nil and bog and bog.userdir then
    local ok, config = pcall(function() return require("userconfig").read() end)
    value = ok and type(config) == "table" and config.terminal_clipboard or nil
  end
  if value == nil then value = M.DEFAULT end
  return M.parse(value) or M.parse("off")
end
return M
