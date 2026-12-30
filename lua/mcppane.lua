-- mcppane.lua -- `boggart mcp --code-mode --pane`: the code mode of the server
-- this pane belongs to, for an MCP client that talks to a program (BBONE-176).
--
-- Claude Code and Codex start their MCP servers as children. In a pane of
-- `boggart serve` (lua/bmux/panes.lua) this child does not run programs: it
-- passes each JSON-RPC line on stdin to the server's POST /mcp/code and writes
-- the answer to stdout. So a run is one of the server's runs: it is listed
-- under GET /runs, a gated call waits in the approval inbox, and the trace has
-- it.
--
-- The token is asked for over the pane's private socket at the start
-- (lua/bmux/codetokens.lua) and lives in this process's memory only. It is
-- given back when the client closes stdin, which ends the runs it left going.
-- Outside a server pane, and in a sandboxed one, there is no such server to
-- use: M.open says why and `boggart mcp` runs the programs itself, as it does
-- without --pane.
local json = require("json")
local M = {}

M.HOLD_MS = 60000        -- an exec or wait is held up to 30 s (mcpcode.MAX_WAIT_MS)
M.MAX_OPEN = 32          -- requests passed on at a time
M.MAX_LINE = 1024 * 1024

local function set(name) local v = os.getenv(name); return v and v ~= "" and v or nil end

-- env() -> what the pane's environment names, or nil outside a server pane
function M.env()
  local socket, id, token = set("BOGGART_SOCKET"), set("BOGGART_PANE_ID"), set("BOGGART_PANE_TOKEN")
  if not (socket and id and token) then return nil end
  local e = { socket = socket, pane = id, pane_token = token, serve_socket = set("BOGGART_SERVE_SOCKET") }
  if not e.serve_socket then
    local host, port = require("threadcli").parse_url(set("BOGGART_SERVE_URL") or "")
    if not host then return nil end
    e.tcp = { host = host, port = port }
  end
  return e
end

-- One request on the pane's socket, waited for. -> table | nil, why
local function pane_call(e, path, fields)
  local done, why, raw, status = false, nil, nil, nil
  fields.pane, fields.pane_token = e.pane, e.pane_token
  local ok, err = pcall(require("terminal.transport").request,
    { socket = e.socket, method = "POST", path = path, body = json.encode(fields), timeout_ms = 10000 },
    function(w, body, st) done, why, raw, status = true, w, body, st end)
  if not ok then return nil, tostring(err) end
  while not done do require("uv").run("once") end
  if why then return nil, why.message end
  local okj, v = pcall(json.decode, raw or "")
  v = okj and type(v) == "table" and v or {}
  if status == 404 then return nil, "this pane's server is older than --pane" end
  if status ~= 200 then return nil, type(v.error) == "string" and v.error or ("HTTP " .. tostring(status)) end
  return v
end

-- open(spare?) -> conn | nil, why. A spare server (`--spare`, the Claude Code
-- plugin's) stands back when the server started this very client with its code
-- mode registered: the client would list every tool twice. conn.registered is
-- then true, with no token.
function M.open(spare)
  local e = M.env()
  if not e then return nil, "not in a pane of boggart serve" end
  local uv = require("uv")
  local v, why = pane_call(e, "/bmux/code-token", { cwd = uv.cwd(), unless_client = spare and uv.os_getppid() or nil })
  if not v then return nil, why end
  if spare and v.registered == true then return { env = e, registered = true } end
  if type(v.token) ~= "string" or type(v.id) ~= "string" then return nil, "the pane's server gave no token" end
  return { env = e, token = v.token, id = v.id }
end

function M.close(conn)
  if conn.closed then return end
  conn.closed = true
  pane_call(conn.env, "/bmux/code-token/end", { id = conn.id })
end

local function refusal(id, message)
  return json.encode({ jsonrpc = "2.0", id = id, error = { code = -32000, message = message } })
end

-- relay(conn, write, fd?): pass lines on until stdin ends and every request is
-- answered. write(text) puts one line on stdout.
function M.relay(conn, write, fd)
  local uv, transport = require("uv"), require("terminal.transport")
  local queue, open, eof, starting = {}, 0, false, false
  local function send(line)
    local okj, msg = pcall(json.decode, line)
    msg = okj and type(msg) == "table" and msg or {}
    local id = msg.id
    if id == nil then id = json.null end
    local function no(message) if msg.id ~= nil or not okj then write(refusal(id, message)) end end
    if #line > M.MAX_LINE then return no("the message is over " .. M.MAX_LINE .. " bytes") end
    open = open + 1
    -- a client's first call sets up the rest, so nothing overtakes it
    local first = msg.method == "initialize"
    starting = starting or first
    local ok = pcall(transport.request, { socket = conn.env.serve_socket, tcp = conn.env.tcp, token = conn.token,
      method = "POST", path = "/mcp/code", body = line, timeout_ms = M.HOLD_MS }, function(why, body, status)
      open = open - 1
      if first then starting = false end
      if why then return no("boggart serve does not answer: " .. tostring(why.message)) end
      if status == 401 or status == 403 then
        return no("boggart serve refused this pane's token; it was revoked, or the pane has closed")
      end
      if status < 200 or status >= 300 then return no("boggart serve answered HTTP " .. status) end
      if body and body ~= "" then write((body:gsub("[\r\n]+", " "))) end
    end)
    if not ok then open = open - 1; no("the request could not be sent") end
  end
  local function turn()
    while #queue > 0 and open < M.MAX_OPEN and not starting do send(table.remove(queue, 1)) end
  end
  local function take(line)
    line = line:gsub("\r$", "")
    if line:find("%S") then queue[#queue + 1] = line end
  end

  fd = fd or 0
  local kind, h = uv.guess_handle(fd), nil
  if kind == "pipe" or kind == "tty" then
    h = kind == "tty" and uv.new_tty(fd, true) or uv.new_pipe(false)
    if kind == "pipe" then assert(h:open(fd)) end
    local buf = ""
    h:read_start(function(err, data)
      if err or not data then
        eof = true
        pcall(h.read_stop, h)
        if buf ~= "" then take(buf) end
        return
      end
      buf = buf .. data
      while true do
        local nl = buf:find("\n", 1, true)
        if not nl then break end
        take(buf:sub(1, nl - 1))
        buf = buf:sub(nl + 1)
      end
      -- a line that never ends is not a message
      if #buf > 4 * M.MAX_LINE then buf = ""; eof = true; pcall(h.read_stop, h) end
    end)
  else -- a file: nothing arrives later
    for line in io.stdin:lines() do take(line) end
    eof = true
  end
  turn()
  while not (eof and open == 0 and #queue == 0) do
    uv.run("once")
    turn()
  end
  if h then pcall(h.close, h) end
end

return M
