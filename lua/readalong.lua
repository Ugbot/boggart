-- readalong.lua -- reading along with a session someone shared (BTEAM-32,
-- docs/team.md "Session shares"). The model behind bmux's Ctrl-B F pane
-- (lua/bmux/tuifollow.lua) and Studio's Read along tab (core.readalongview):
-- it opens a #follow link, or a share this machine already follows, holds the
-- hub's stream, and keeps what was said. Read-only: the only thing it ever
-- sends is the acceptance of the link.
--
--   local r = require("readalong").new{ on_change = function(r) end }
--   r:open("http://hub:port/#follow=CODE" | "sh_...")
--   r.status   "connecting" | "replay" | "live" | "waiting" | "ended" | "error"
--   r:rows(width) -> { {text, kind}, ... }   wrapped, control bytes removed
--   r:close()
--
-- A dropped connection is made again from the last message seen, sooner at
-- first and then every RETRY_MAX_S; a share or token that ended is not. All
-- of it runs on uv callbacks: nothing here waits.
local json = require("json")
local transport = require("terminal.transport")
local M = {}
local R = {}; R.__index = R

-- what a view keeps: the newest messages, by count and by bytes
M.ENTRIES_MAX, M.BYTES_MAX, M.LIVE_MAX = 2000, 4 * 1024 * 1024, 256 * 1024
M.RETRY_S, M.RETRY_MAX_S = 1, 15

local function clean(s)
  return (tostring(s or ""):gsub("[%z\1-\8\11-\31\127]", ""):gsub("\194[\128-\159]", ""):gsub("\t", "  "))
end
local function word(s) return (clean(s):gsub("%s+", " "):sub(1, 200)) end

function M.new(opts)
  return setmetatable({ on_change = opts and opts.on_change or function() end, status = "idle", entries = {},
    bytes = 0, dropped = 0, live = "", cursor = 0, tries = 0, version = 0 }, R)
end

-- the shares this machine has accepted: { {share, url, session_id, title}, ... }
function M.follows()
  local out = {}
  for id, f in pairs(require("teamhub").state().follows) do
    if type(f) == "table" and type(f.url) == "string" then
      out[#out + 1] = { share = word(id), url = word(f.url), session_id = word(f.session_id), title = word(f.title) }
    end
  end
  table.sort(out, function(a, b) return a.share < b.share end)
  return out
end

function R:changed() self.version = self.version + 1; self.on_change(self) end

function R:stop(status, why)
  self.status, self.error, self.live, self.turn, self.tool = status, why and word(why), "", nil, nil
  self:changed()
end

local function address(url)
  local host, port = require("threadcli").parse_url(url)
  return host and { host = host, port = port } or nil
end

-- one request; every callback is dropped once another open() or close() came
function R:request(opts, done)
  local gen = self.gen
  local function live(fn) return function(...) if self.gen == gen then fn(...) end end end
  if opts.on_event then opts.on_event = live(opts.on_event) end
  opts.timeout_ms = 15000
  local ok, op = pcall(transport.request, opts, live(done))
  if not ok then return self:stop("error", "cannot open " .. tostring(self.url) .. ": " .. tostring(op):gsub("^.-:%d+: ", "")) end
  if self.gen == gen then self.op = op else pcall(op.cancel, op) end
end

function R:open(target)
  self:close()
  self.gen, self.closed = {}, false
  self.entries, self.bytes, self.dropped, self.live, self.cursor, self.tries = {}, 0, 0, "", 0, 0
  self.title, self.session_id, self.error, self.ended = nil, nil, nil, nil
  self.status = "connecting"
  target = tostring(target or ""):match("^%s*(.-)%s*$")
  local hub = require("teamhub")
  local base, code = hub.split_url(target, "follow")
  if not base then
    local f = hub.state().follows[target]
    if type(f) ~= "table" then
      return self:stop("error", "paste a follow link (http://HOST:PORT/#follow=CODE), or a share this machine follows")
    end
    self.url, self.token, self.share = f.url, f.token, target
    self:changed()
    return self:connect()
  end
  self.url = base
  local tcp = address(base)
  if not tcp then return self:stop("error", "the link must start http://HOST:PORT") end
  self:changed()
  self:request({ tcp = tcp, token = code, method = "POST", path = "/team/follow", body = "{}" }, function(why, raw, status)
    local okj, res = pcall(json.decode, raw or "")
    res = okj and type(res) == "table" and res or {}
    if why then return self:stop("error", "cannot reach the hub: " .. tostring(why.message)) end
    if status ~= 201 or type(res.token) ~= "string" or type(res.share) ~= "string" or not res.share:match("^[%w_]+$") then
      return self:stop("error", status == 401 and "this link was used, ended or has expired"
        or type(res.error) == "string" and res.error or ("the hub answered " .. tostring(status)))
    end
    -- kept as `boggart team follow` keeps it, so either opens it again
    local st = hub.state()
    st.follows[res.share] = { url = base, token = res.token, share = res.share, session_id = res.session_id, cursor = res.cursor }
    hub.save_state(st)
    self.token, self.share = res.token, res.share
    self:connect()
  end)
end

function R:connect()
  local tcp = address(self.url)
  if not tcp or not tostring(self.share):match("^[%w_]+$") then return self:stop("error", "not a share to follow") end
  self.live = ""
  self:request({ tcp = tcp, token = self.token, method = "GET", stream = true,
    path = "/team/shares/" .. self.share .. "/stream?cursor=" .. self.cursor,
    on_event = function(name, raw)
      local okj, d = pcall(json.decode, raw)
      if okj and type(d) == "table" then self:event(name, d) end
    end,
  }, function(why, raw, status)
    if self.status == "ended" then return end
    if self.ended then return self:stop("ended", self.ended) end
    if status and status ~= 503 then
      local okj, res = pcall(json.decode, raw or "")
      local said = okj and type(res) == "table" and type(res.error) == "string" and res.error
      return self:stop("ended", status == 401 and "the share ended, or this machine's access to it" or said or ("the hub answered " .. status))
    end
    self:retry(why and why.message or "the hub is busy")
  end)
end

function R:retry(why)
  local uv = require("uv")
  local wait = math.min(M.RETRY_MAX_S, M.RETRY_S * 2 ^ math.min(self.tries, 10))
  self.tries = self.tries + 1
  self:stop("waiting", why)
  local t = uv.new_timer()
  self.timer = t
  t:start(math.floor(wait * 1000), 0, function()
    t:close()
    if self.timer ~= t then return end
    self.timer = nil
    self:connect()
  end)
end

function R:add(e)
  self.entries[#self.entries + 1] = e
  self.bytes = self.bytes + #e.text
  while #self.entries > 1 and (#self.entries > M.ENTRIES_MAX or self.bytes > M.BYTES_MAX) do
    self.bytes = self.bytes - #table.remove(self.entries, 1).text
    self.dropped = self.dropped + 1
  end
end

function R:event(name, d)
  if self.ended then return end
  if name == "share" then
    self.title, self.session_id = word(d.title), word(d.session_id)
    self.status, self.error = "replay", nil
  elseif name == "message" then
    local seq = math.tointeger(tonumber(d.seq))
    if not seq or seq <= self.cursor then return end
    self.cursor, self.tries = seq, 0
    self:add({ seq = seq, role = word(d.role), text = clean(d.text) .. (d.truncated == true and "\n[cut]" or "") })
    self.live = ""
  elseif name == "live" then self.status, self.tries = "live", 0
  elseif name == "turn" then
    self.turn, self.tool = d.state == "start", nil
    if d.state == "start" then self.live = "" end
  elseif name == "delta" then
    self.turn, self.tool = true, nil
    if #self.live < M.LIVE_MAX then self.live = self.live .. clean(d.text) end
  elseif name == "tool" then self.turn, self.tool = true, word(d.name)
  elseif name == "reset" then
    self.cursor = math.max(0, math.tointeger(tonumber(d.cursor)) or 0)
    self:add({ role = "note", text = "the session was compacted or rewound here" })
  elseif name == "end" then
    self.ended = word(d.reason)
    return self:stop("ended", self.ended)
  else return end
  self:changed()
end

-- text cut into lines of at most width cells, at a space where there is one
local function wrap(text, width, kind, out)
  for whole in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = whole
    repeat
      local part = sys.cell_take(line, width)
      if part == "" and line ~= "" then part = line:match("^[%z\1-\127\194-\244][\128-\191]*") or line:sub(1, 1) end
      if #part < #line and line:sub(#part + 1, #part + 1) ~= " " then
        local sp = part:match("^.*() ")
        if sp and sp > 1 then part = part:sub(1, sp) end
      end
      out[#out + 1] = { text = part, kind = kind }
      line = line:sub(#part + 1)
    until line == ""
  end
end

function R:rows(width)
  width = math.max(8, math.floor(width))
  if self.cache and self.cache.version == self.version and self.cache.width == width then return self.cache.rows end
  local out = {}
  if self.dropped > 0 then out[1] = { text = "(" .. self.dropped .. " earlier messages not kept)", kind = "dim" } end
  for _, e in ipairs(self.entries) do
    if not e.rows or e.width ~= width then
      e.rows, e.width = {}, width
      if e.role ~= "note" then e.rows[1] = { text = "[" .. e.seq .. "] " .. e.role, kind = e.role == "user" and "user" or "assistant" } end
      wrap(e.text, width, e.role == "note" and "dim" or "text", e.rows)
      e.rows[#e.rows + 1] = { text = "", kind = "text" }
    end
    for _, r in ipairs(e.rows) do out[#out + 1] = r end
  end
  if self.live ~= "" then
    out[#out + 1] = { text = "assistant, writing", kind = "assistant" }
    wrap(self.live, width, "live", out)
  end
  if self.tool then out[#out + 1] = { text = "running " .. self.tool, kind = "dim" }
  elseif self.turn and self.live == "" then out[#out + 1] = { text = "working", kind = "dim" } end
  self.cache = { version = self.version, width = width, rows = out }
  return out
end

-- one line: where this is
function R:headline()
  local what = self.title and self.title ~= "" and self.title or self.session_id and ("session " .. self.session_id) or tostring(self.url or "")
  local how = ({ connecting = "connecting", replay = "catching up", live = "live", waiting = "reconnecting: " .. tostring(self.error),
    ended = "ended: " .. tostring(self.error), error = tostring(self.error) })[self.status] or ""
  return clean(what) .. " | read-only | " .. how
end

function R:close()
  self.gen, self.closed = {}, true
  if self.timer then self.timer:stop(); self.timer:close(); self.timer = nil end
  local op = self.op
  self.op = nil
  if op and not op.done then pcall(op.cancel, op) end
end

return M
