-- check.lua -- does `<bin> mcp --code-mode` answer the way a client needs?
--
-- A client that cannot start the server says little more than "failed to
-- connect", and one that started an old boggart sees the full tool list
-- instead of the five code-mode tools. This drives the real server over
-- stdio, as a client would, and names the step that went wrong.
local json = require("json")

local M = {}

M.TOOLS = { "exec", "wait", "cancel", "end_task", "show_required_actions" }

local function quote(s)
  if package.config:sub(1, 1) == "\\" then return '"' .. s:gsub('"', '\\"') .. '"' end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- run(bin) -> report
--   report.ok       every step passed
--   report.steps    { { name, ok, detail } } in order
function M.run(bin)
  local report = { ok = false, steps = {}, bin = bin }
  local function step(name, ok, detail)
    report.steps[#report.steps + 1] = { name = name, ok = ok and true or false, detail = detail }
    return ok
  end
  local msgs = {
    { jsonrpc = "2.0", id = 1, method = "initialize",
      params = { protocolVersion = "2025-06-18", capabilities = {},
                 clientInfo = { name = "boggart-codemode-check", version = "1" } } },
    { jsonrpc = "2.0", method = "notifications/initialized" },
    { jsonrpc = "2.0", id = 2, method = "tools/list", params = {} },
    { jsonrpc = "2.0", id = 3, method = "tools/call", params = { name = "exec", arguments = {
      program = "return 6 * 7", intent = "codemode check", wait_ms = 10000, run_timeout_ms = 20000 } } },
  }
  local input = os.tmpname()
  local f = assert(io.open(input, "wb"))
  for _, m in ipairs(msgs) do f:write(json.encode(m), "\n") end
  f:close()
  -- stderr is the server's log; only stdout is protocol.
  local null = package.config:sub(1, 1) == "\\" and "NUL" or "/dev/null"
  local p = io.popen(string.format("%s mcp --code-mode < %s 2>%s", quote(bin), quote(input), null), "r")
  local out = p and p:read("a") or ""
  if p then p:close() end
  os.remove(input)

  local by_id = {}
  for line in out:gmatch("[^\n]+") do
    local ok, m = pcall(json.decode, line)
    if ok and type(m) == "table" and m.id ~= nil then by_id[m.id] = m end
  end

  local init = by_id[1] and by_id[1].result
  if not step("initialize", init ~= nil,
      init and ((init.serverInfo or {}).name or "?") .. " " .. tostring((init.serverInfo or {}).version)
      or ("no answer from " .. bin .. (out ~= "" and (": " .. out:sub(1, 200)) or ""))) then
    return report
  end

  local listed = {}
  for _, t in ipairs(((by_id[2] or {}).result or {}).tools or {}) do listed[#listed + 1] = t.name end
  table.sort(listed)
  local want = { table.unpack(M.TOOLS) }
  table.sort(want)
  if not step("tools/list", table.concat(listed, ",") == table.concat(want, ","),
      "listed " .. (#listed > 0 and table.concat(listed, ", ") or "nothing")
      .. (#listed > #want and " (not a code-mode server: is this boggart older than --code-mode?)" or "")) then
    return report
  end

  local r = (by_id[3] or {}).result or {}
  local v = r.structuredContent or {}
  local okx = v.status == "done" and tostring(v.output or ""):find("42", 1, true) ~= nil
  if not step("exec", okx, v.status and ("status " .. tostring(v.status) .. ", output " .. tostring(v.output))
      or ("no run: " .. json.encode(by_id[3] or {}):sub(1, 200))) then
    return report
  end
  report.ok = true
  return report
end

function M.format(report)
  local lines = { "boggart code mode: " .. report.bin }
  for _, s in ipairs(report.steps) do
    lines[#lines + 1] = string.format("  %-4s %-10s %s", s.ok and "ok" or "FAIL", s.name, s.detail or "")
  end
  lines[#lines + 1] = report.ok and "ready: register it with `boggart codemode config <client>`"
    or "not ready"
  return table.concat(lines, "\n")
end

return M
