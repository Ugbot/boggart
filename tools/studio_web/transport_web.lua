-- Studio's control transport over the browser's fetch(), for the probe in this
-- directory. loadfile(this)(token) replaces lua/terminal/transport.lua with one
-- of the same contract, so the Threads view and the server terminal panes run
-- unchanged against the `boggart serve` that served the page. Returns
-- { threads = fn(), terminal = fn(cwd) }: what to open.
local token = ...
local fetch = require("webfetch")
local native = require("terminal.transport")
local core = require("core")
local uv = require("uv")

local M = { MAX_BODY = native.MAX_BODY, MAX_HEADERS = native.MAX_HEADERS, parser = native.parser }
local active = {}
local Op = {}; Op.__index = Op

function Op:finish(why, body, status)
  if self.done then return end
  self.done = true
  active[self] = nil
  fetch.close(self.id)
  local callback = self.callback
  self.callback = nil
  if callback then core.try(callback, why, body, status) end
end
function Op:cancel() self:finish({ kind = "cancelled", message = "request cancelled" }) end

function M.request(opts, callback)
  local op = setmetatable({ callback = callback, body = {}, deadline = system.get_time() + (opts.timeout_ms or 5000) / 1000 }, Op)
  op.id = fetch.start(opts.method, opts.path, opts.token, opts.body)
  if opts.stream then
    op.parser = native.parser(true, function(event, data)
      if op.done then return end
      op.deadline = nil
      opts.on_event(event, data)
    end, function(status, body) op:finish(nil, body, status) end)
    -- fetch has read the status line and headers already
    op.parser.headers, op.parser.streaming, op.parser.status = {}, true, 200
  end
  active[op] = true
  return op
end

function M.shutdown()
  local ops = {}
  for op in pairs(active) do ops[#ops + 1] = op end
  for _, op in ipairs(ops) do op:cancel() end
end

local function pump(op)
  while not op.done do
    local status, chunk, done, problem = fetch.poll(op.id)
    local streaming = op.parser and status == 200
    if chunk and streaming then
      local ok, why = pcall(op.parser.feed, op.parser, chunk)
      if not ok then op:finish({ kind = "protocol", message = tostring(why) }) end
    elseif chunk then op.body[#op.body + 1] = chunk
    elseif problem then op:finish({ kind = "transport", message = problem })
    elseif done and streaming then op:finish({ kind = "protocol", message = "stream disconnected" })
    elseif done then op:finish(nil, table.concat(op.body), status)
    elseif op.deadline and system.get_time() > op.deadline then
      op:finish({ kind = "timeout", message = "control request deadline exceeded" })
    else return end
  end
end
core.add_thread(function()
  while true do
    local ops = {}   -- a callback may start another request
    for op in pairs(active) do ops[#ops + 1] = op end
    for _, op in ipairs(ops) do pump(op) end
    coroutine.yield(1 / 60)
  end
end)

package.loaded["terminal.transport"] = M

-- lua/terminal/client.lua takes a private unix socket and nothing else. A page
-- has none, so one name is made to pass its check; the transport ignores it.
local SOCKET = "/web/serve.sock"
local lstat = uv.fs_lstat
uv.fs_lstat = function(path, ...)
  if path == SOCKET then return { type = "socket", uid = uv.getuid(), mode = 384 } end
  if path == "/web" then return { type = "directory", uid = uv.getuid(), mode = 448 } end
  return lstat(path, ...)
end

local function threads()
  -- a joined session, as far as studio/data/core/threadstore.lua looks at one
  require("shell.workspaces.bmux").session = setmetatable({ socket = SOCKET, token = token, closed = false },
    { __index = function() return function() end end })
  return require("core.threadsview").open()
end

local function terminal(cwd)
  local client = require("terminal.client").new { socket = SOCKET, token = token }
  client:request("POST", "/terminals", { cols = 80, rows = 24, history = 2000, cwd = cwd }, function(why, record)
    if why then core.error("Terminal: %s", why.message); return end
    require("shell").switch("bmux")
    require("core.terminalattach").open(SOCKET, record, token)
  end)
end

return { threads = threads, terminal = terminal }
