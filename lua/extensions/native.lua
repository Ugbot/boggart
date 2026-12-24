-- extensions/native.lua -- native (C ABI) extensions, called from Lua.
--
-- The ABI is include/boggart_extension.h; the design is
-- docs/native-extensions.md. Lua stays the caller: a plugin is a set of named
-- operations taking bytes and returning bytes, and this module decides where
-- it runs and whether a call may reach it.
--
--   local native = require("extensions.native")
--   local ext, err, code = native.open(path, {
--     trusted   = false,          -- true: in this process (plugin must agree)
--     timeout_ms = 10000,         -- default per-call deadline
--     allow     = { "echo" },     -- optional: only these ops may be called
--     policy    = function(op, input, info) return ok, why end,  -- optional
--     exe       = path,           -- isolated host binary (default: this one)
--   })
--   ext:call(op, input [, { timeout_ms = n }]) -> output | nil, err, code
--   ext:info()   -> { name, version, abi, flags, inproc_safe, ops, mode, path }
--   ext:stats()  -> { allocs, frees, live, refused, bad_frees }
--   ext:close()
--   native.loaded() -> { { path, mode, name, refs }... }
--
-- Isolated is the default and the only mode for a plugin that has not
-- declared itself in-process safe: it runs in `boggart extension-host`, so a
-- crash or a hang costs that child, never this process. An isolated call
-- yields to the scheduler while it waits, like proc.run, so other agents
-- keep running; at the deadline the child is killed and the handle is dead.
--
-- Error codes: "abi_mismatch", "load", "untrusted", "denied", "unknown_op",
-- "error", "cancelled", "refused", "timeout", "crashed", "closed".
local M = {}

local uv_mod
local function uv()
  uv_mod = uv_mod or require("uv")
  return uv_mod
end

local HOST_REFUSED = 16
local STATUS = { [0] = "ok", [1] = "error", [2] = "cancelled", [3] = "unknown_op",
                 [HOST_REFUSED] = "refused" }

M.DEFAULT_TIMEOUT_MS = 10000
M.HELLO_TIMEOUT_MS = 10000

-- In-process libraries by path. One dlopen per path, counted: a run that
-- opened a library holds a reference, so another caller's close cannot unload
-- code that run is still using.
local inproc = {}
-- Every open handle, for loaded(): which plugins are live and how.
local open_handles = setmetatable({}, { __mode = "k" })

-- ---- policy, shared by both modes --------------------------------------

local function check_policy(self, op, input)
  if type(op) ~= "string" or op == "" then return false, "op must be a non-empty string" end
  if op:sub(1, 1) == "$" then return false, "op names starting with $ are reserved" end
  local declared = false
  for _, o in ipairs(self._info.ops or {}) do if o == op then declared = true; break end end
  if not declared then return false, "op not declared by the plugin: " .. op end
  if self._allow and not self._allow[op] then return false, "op not allowed: " .. op end
  if self._policy then
    local ok, why = self._policy(op, input, self._info)
    if not ok then return false, why or ("policy refused " .. op) end
  end
  return true
end

local function to_set(list)
  if not list then return nil end
  local s = {}
  for _, v in ipairs(list) do s[v] = true end
  return s
end

-- ---- in-process ----------------------------------------------------------

local InProc = {}
InProc.__index = InProc

function InProc:call(op, input, o)
  if self._closed then return nil, "extension is closed", "closed" end
  input = input or ""
  local ok, why = check_policy(self, op, input)
  if not ok then return nil, why, "denied" end
  local t = (o and o.timeout_ms) or self._timeout_ms
  return self._lib.ext:call(op, input, t)
end

function InProc:info() return self._info end
function InProc:stats() return self._lib.ext:stats() end
function InProc:logs() return self._lib.ext:logs() end

function InProc:close()
  if self._closed then return end
  self._closed = true
  open_handles[self] = nil
  local lib = self._lib
  lib.refs = lib.refs - 1
  if lib.refs == 0 then
    inproc[lib.path] = nil
    lib.ext:close()
  end
end

local function open_inproc(path, o)
  local lib = inproc[path]
  if not lib then
    local c = require("extension_c")
    local ext, err, code = c.load(path, "trusted")
    if not ext then return nil, err, code end
    lib = { ext = ext, refs = 0, path = path }
    inproc[path] = lib
  end
  lib.refs = lib.refs + 1
  local info = lib.ext:info()
  info.mode, info.path = "in_process", path
  local self = setmetatable({ _lib = lib, _info = info, _allow = to_set(o.allow),
    _policy = o.policy, _timeout_ms = o.timeout_ms or M.DEFAULT_TIMEOUT_MS }, InProc)
  open_handles[self] = true
  return self
end

-- ---- isolated --------------------------------------------------------------

local Iso = {}
Iso.__index = Iso

local function u32(n) return string.pack("<I4", n) end

-- Pop one complete frame off the read buffer: status, payload.
local function take_frame(self)
  local buf = self._buf
  if #buf < 4 then return nil end
  local len = string.unpack("<I4", buf)
  if #buf < 4 + len then return nil end
  local status = buf:byte(5)
  local payload = buf:sub(6, 4 + len)
  self._buf = buf:sub(5 + len)
  return status, payload
end

-- The child is gone or must go: kill it and close every handle.
function Iso:_kill(reason)
  if self._dead then return end
  self._dead = reason or "closed"
  open_handles[self] = nil
  local u = uv()
  if self._proc and not self._exited then pcall(self._proc.kill, self._proc, "sigkill") end
  for _, h in ipairs({ self._stdin, self._stdout, self._stderr, self._timer }) do
    if h and not h:is_closing() then h:close() end
  end
  u.run("nowait")
end

-- Wait for the next frame, or the child's death, or the deadline. Yields to
-- the scheduler when running under it; otherwise turns the loop itself.
function Iso:_await(timeout_ms)
  local u = uv()
  local fired = false
  self._timer:start(timeout_ms, 0, function() fired = true end)
  while true do
    local status, payload = take_frame(self)
    if status then self._timer:stop(); return status, payload end
    if self._exited then
      self._timer:stop()
      local why = self._exit_signal and self._exit_signal ~= 0
        and ("plugin host died (signal " .. self._exit_signal .. ")")
        or ("plugin host exited (code " .. tostring(self._exit_code) .. ")")
      return nil, why, "crashed"
    end
    if fired then return nil, "plugin did not answer within " .. timeout_ms .. " ms", "timeout" end
    if coroutine.isyieldable() then
      -- "proc": parked on a child, so the scheduler keeps turning the loop.
      coroutine.yield("proc", self)
    else
      require("proc").turn()
    end
  end
end

function Iso:call(op, input, o)
  if self._dead then return nil, "extension is closed (" .. self._dead .. ")", "closed" end
  if self._busy then return nil, "a call is already in flight on this extension", "refused" end
  input = input or ""
  local ok, why = check_policy(self, op, input)
  if not ok then return nil, why, "denied" end
  local t = (o and o.timeout_ms) or self._timeout_ms
  local body = u32(t) .. u32(#op) .. op .. input
  self._busy = true
  self._stdin:write(u32(#body) .. body)
  local status, payload, code = self:_await(t + 1000)
  self._busy = false
  if not status then
    -- A hung or dead host takes no more calls: its state is unknown.
    self:_kill(code)
    return nil, payload, code
  end
  if status == 0 then return payload end
  return nil, payload, STATUS[status] or "error"
end

function Iso:stats()
  if self._dead then return nil, "extension is closed", "closed" end
  local body = u32(0) .. u32(6) .. "$stats"
  self._stdin:write(u32(#body) .. body)
  local status, payload, code = self:_await(self._timeout_ms)
  if not status then self:_kill(code); return nil, payload, code end
  local s = {}
  for k, v in payload:gmatch("(%w[%w_]*)=(%d+)") do s[k] = tonumber(v) end
  return s
end

function Iso:info() return self._info end
function Iso:alive() return not self._dead end
function Iso:stderr() return table.concat(self._errbuf) end

function Iso:close()
  if self._dead then return end
  -- EOF on stdin is the host's cue to run shutdown and exit by itself.
  if self._stdin and not self._stdin:is_closing() then self._stdin:close() end
  local u = uv()
  local deadline = u.now() + 2000
  while not self._exited and u.now() < deadline do
    u.run("once")
    u.update_time()
  end
  self:_kill("closed")
end

local function parse_hello(text)
  local info = {}
  for k, v in text:gmatch("(%w+)=([^\n]*)") do info[k] = v end
  local ops = {}
  for op in (info.ops or ""):gmatch("[^,]+") do ops[#ops + 1] = op end
  local flags = tonumber(info.flags) or 0
  return { name = info.name, version = info.version, abi = tonumber(info.abi),
           flags = flags, inproc_safe = flags & 1 ~= 0, ops = ops }
end

local function open_isolated(path, o)
  local u = uv()
  local exe = o.exe or os.getenv("BOGGART_EXTENSION_HOST") or u.exepath()
  local self = setmetatable({ _buf = "", _errbuf = {}, _allow = to_set(o.allow),
    _policy = o.policy, _timeout_ms = o.timeout_ms or M.DEFAULT_TIMEOUT_MS }, Iso)
  self._stdin, self._stdout, self._stderr = u.new_pipe(false), u.new_pipe(false), u.new_pipe(false)
  self._timer = u.new_timer()
  local proc, pid = u.spawn(exe, {
    args = { "extension-host", path },
    stdio = { self._stdin, self._stdout, self._stderr },
  }, function(code, signal)
    self._exited, self._exit_code, self._exit_signal = true, code, signal
    if self._proc and not self._proc:is_closing() then self._proc:close() end
  end)
  if not proc then
    self:_kill("load")
    return nil, "cannot start extension host: " .. tostring(pid), "load"
  end
  self._proc, self.pid = proc, pid
  self._stdout:read_start(function(err, data)
    if data then self._buf = self._buf .. data end
  end)
  self._stderr:read_start(function(err, data)
    -- Kept small: it is for diagnosing a dead host, not a log sink.
    if data and #self._errbuf < 64 then self._errbuf[#self._errbuf + 1] = data end
  end)
  local status, payload, code = self:_await(o.hello_timeout_ms or M.HELLO_TIMEOUT_MS)
  if not status then
    local why = payload
    local err = table.concat(self._errbuf)
    if err ~= "" then why = why .. ": " .. err end
    self:_kill(code)
    return nil, why, "load"
  end
  if status ~= 0 then
    local kind, msg = payload:match("^([%w_]+)\n(.*)$")
    self:close()
    return nil, msg or payload, kind or "load"
  end
  self._info = parse_hello(payload)
  self._info.mode, self._info.path = "isolated", path
  open_handles[self] = true
  return self
end

-- ---- entry points --------------------------------------------------------

function M.open(path, o)
  o = o or {}
  if type(path) ~= "string" or path == "" then return nil, "path required", "load" end
  if o.trusted then return open_inproc(path, o) end
  return open_isolated(path, o)
end

-- What is loaded right now, and how. Trust is visible here: a plugin running
-- inside this process says so.
function M.loaded()
  local out = {}
  for h in pairs(open_handles) do
    local i = h._info
    out[#out + 1] = { path = i.path, mode = i.mode, name = i.name, version = i.version,
                      refs = h._lib and h._lib.refs or 1, pid = h.pid }
  end
  table.sort(out, function(a, b) return (a.path or "") < (b.path or "") end)
  return out
end

return M
