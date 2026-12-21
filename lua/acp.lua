-- acp.lua -- `boggart acp`: Boggart as an Agent Client Protocol agent
-- (BTEAM-59, BTEAM-60; docs/acp.md is the user-facing reference).
--
-- ACP (https://agentclientprotocol.com, protocol version 1) is JSON-RPC 2.0
-- over stdio, one message per line. An editor or t3code starts `boggart acp`
-- as a child process, sends `initialize`, opens sessions with `session/new
-- {cwd}`, and sends prompts; the agent streams `session/update`
-- notifications and asks `session/request_permission` before a gated call.
--
-- There is no second agent loop here. An ACP session IS a thread
-- (lua/threadops.lua), attached to the session's cwd (POST /threads/attach),
-- and everything after that goes through the /threads contract
-- (docs/serve-threads-api.md) on the same in-process serve core that
-- `boggart thread` runs (threadcli.start_local): a prompt is a thread turn
-- on the serve loop (lua/serveloop.lua), its events come off the thread's
-- SSE stream, a gated call parks as an approval ask and the client's answer
-- is POSTed to it, a cancel is the thread's cancel. So the session's cwd is
-- the workspace the permission guards judge against (lua/threadmode.lua),
-- the session id is the thread id, `session/load` reads the thread's
-- transcript, and the session shows up in bmux, the CLI and the console.
--
-- stdout is the protocol and nothing else. src/boggart.c moves the real
-- stdout to a private descriptor (boggart.acp_fd) before any Lua runs and
-- points fd 1 at stderr, so a stray print cannot corrupt the stream; this
-- module writes JSON-RPC to that descriptor only. Logs go to stderr.
local json = require("json")
local uv = require("uv")
local M = {}

M.PROTOCOL_VERSION = 1          -- the ACP version spoken; a v2 ask is answered 1
M.LINE_MAX = 8 * 1024 * 1024    -- longest inbound line
M.CANCEL_GRACE_S = 1.5          -- a cancelled prompt answers within this, ended or not
M.TURN_RETRY_S = 10             -- a prompt waits this long for a cancelled turn to clear
M.HISTORY_PAGE = 500            -- messages per history page on session/load
M.HISTORY_PAGES = 40            -- pages at most (20000 messages)
M.LIST_PAGE = 50                -- sessions per session/list page
M.MODELS_MAX = 100              -- models offered at most
M.APPROVAL_POLL_S = 2           -- asks not seen on the stream are found this often
M.TOOL_TEXT_MAX = 4000          -- bytes of a tool result shown in a tool_call_update
M.DIFF_TEXT_MAX = 256 * 1024    -- largest old file text put in a diff

M.USAGE = [[
usage: boggart acp [--model ID] [--help]

Runs Boggart as an Agent Client Protocol agent on stdin/stdout (JSON-RPC 2.0,
one message per line; protocol version 1). Point an ACP client at this
command: Zed's agent_servers, t3code's "Local ACP command".

Each ACP session is a Boggart thread attached to the session's cwd. Its turns
run in that directory, its gated tool calls ask the client
(session/request_permission), and it is listed by `boggart thread list`.

options:
  --model ID                   the model sessions run on unless they choose one

environment:
  BOGGART_SERVE_PARK_TIMEOUT   seconds a permission request waits (default 600)
  BOGGART_PERM_MODE            the default permission mode of new sessions

docs: docs/acp.md
]]

-- ---- small helpers ------------------------------------------------------------
local function log(s) io.stderr:write("boggart acp: ", tostring(s), "\n"); io.stderr:flush() end
local function isnull(v) return v == nil or v == json.null end
local function clock() return uv.hrtime() / 1e9 end
local function sleep(s) require("proc").sleep(s) end
local function esc(s)
  return (tostring(s):gsub("[^%w%-_%.~]", function(ch) return string.format("%%%02X", ch:byte()) end))
end
local function iso(t)
  t = tonumber(t)
  if not t then return nil end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(t))
end

-- The transport. Tests replace write_out to capture frames.
local out_fd
local out_broken = false
function M.write_out(line)
  if out_broken then return false end
  if not out_fd then io.stdout:write(line); io.stdout:flush(); return true end
  local off = 1
  while off <= #line do
    local n, e = uv.fs_write(out_fd, off == 1 and line or line:sub(off), -1)
    if not n then
      out_broken = true
      log("stdout closed: " .. tostring(e))
      return false
    end
    off = off + n
  end
  return true
end

local function send(msg)
  msg.jsonrpc = "2.0"
  local okj, enc = pcall(json.encode, msg)
  if not okj then
    log("unencodable message dropped: " .. tostring(enc))
    if msg.id ~= nil and msg.method == nil then
      send({ id = msg.id, error = { code = -32603, message = "internal error: unencodable reply" } })
    end
    return
  end
  M.write_out(enc .. "\n")
end
local function reply(id, result) send({ id = id, result = result or {} }) end
local function reply_err(id, code, message, data)
  send({ id = id, error = { code = code, message = tostring(message), data = data } })
end
local function notify(method, params) send({ method = method, params = params }) end

-- An error a handler raises to answer with a JSON-RPC error.
local RpcError = {}
local function fail(code, message, data) error(setmetatable({ code = code, message = message, data = data }, RpcError), 0) end
local INVALID, NOT_FOUND, INTERNAL = -32602, -32002, -32603

-- ---- the connection to the thread loop -----------------------------------------
local conn                      -- threadcli Conn on the in-process serve
local function api(method, path, body, timeout_ms)
  local status, b = conn:call(method, path, body, timeout_ms)
  if not status then return nil, { error = type(b) == "table" and (b.message or b.kind) or tostring(b), code = "unreachable" } end
  return status, b
end
-- api_ok(method, path, body, want) -> body | raises an RpcError
local function api_ok(method, path, body, want)
  local status, b = api(method, path, body)
  if status == want or (want == nil and status and status < 300) then return b end
  local code = type(b) == "table" and b.code or nil
  local msg = type(b) == "table" and (b.error or b.message) or tostring(status)
  fail(status == 404 and NOT_FOUND or (status == 400 and INVALID) or INTERNAL, tostring(msg),
    { status = status, code = code })
end

-- ---- sessions ---------------------------------------------------------------------
-- sessions[id] = {id, cwd, prompting = prompt state | nil, reject_always = {tool = true}}
local sessions = {}
M.sessions = sessions
local client = { caps = {}, info = nil, initialized = false }

local function session_of(params)
  local sid = type(params) == "table" and params.sessionId or nil
  if type(sid) ~= "string" then fail(INVALID, "sessionId required") end
  local s = sessions[sid]
  if not s then fail(NOT_FOUND, "no session " .. sid .. " on this connection (session/new or session/load it first)") end
  return s
end

local function update(s, u) notify("session/update", { sessionId = s.id, update = u }) end

-- The permission modes a session can run in (lua/threadmode.lua), as ACP modes.
M.MODES = {
  { id = "smart", name = "Smart", description = "Reads run; writes, edits and commands ask." },
  { id = "edits", name = "Accept edits", description = "Writes and edits inside the workspace run; commands ask." },
  { id = "manual", name = "Manual", description = "Every tool call asks." },
  { id = "auto", name = "Auto", description = "Tool calls run without asking (guards still refuse credentials and outside writes)." },
  { id = "plan", name = "Plan", description = "Read-only: investigate and end with a plan." },
  { id = "chat", name = "Chat", description = "No tools: conversation only." },
}
local MODE_OK = {}
for _, m in ipairs(M.MODES) do MODE_OK[m.id] = true end

local function modes_of(th)
  local cur = type(th) == "table" and th.effective_mode or nil
  if not MODE_OK[cur] then cur = "smart" end
  return { currentModeId = cur, availableModes = M.MODES }
end

-- The models a session may switch to: its own first, then presets, then the
-- catalog (bounded). The legacy `models` shape t3code reads, and the same list
-- as a `model` config option (the current ACP form).
local function model_list(current)
  local out, seen = {}, {}
  local function add(id, name, desc)
    if type(id) ~= "string" or id == "" or seen[id] or #out >= M.MODELS_MAX then return end
    seen[id] = true
    out[#out + 1] = { modelId = id, name = name or id, description = desc }
  end
  add(current)
  local okp, names = pcall(function() return (require("presets").list()) end)
  for _, n in ipairs(okp and names or {}) do add(n, n, "preset") end
  local okc, rows = pcall(function() return require("catalog").models() end)
  for _, r in ipairs(okc and rows or {}) do
    add(r.id, r.name or r.id, r.provider and ("via " .. tostring(r.provider)) or nil)
  end
  return out
end

local function models_of(th)
  local cur = type(th) == "table" and not isnull(th.effective_model) and th.effective_model or nil
  local list = model_list(cur)
  if not cur and list[1] then cur = list[1].modelId end
  return { currentModelId = cur or "default", availableModels = #list > 0 and list or json.array }
end

local function config_of(models)
  local opts = {}
  for i, m in ipairs(models.availableModels == json.array and {} or models.availableModels) do
    opts[i] = { value = m.modelId, name = m.name, description = m.description }
  end
  return { { id = "model", name = "Model", category = "model", type = "select",
    currentValue = models.currentModelId, options = #opts > 0 and opts or json.array } }
end

-- What session/new and session/load answer with besides the id.
local function setup_state(th)
  local models = models_of(th)
  return { modes = modes_of(th), models = models, configOptions = config_of(models) }
end

M.COMMANDS = {
  { name = "mode", description = "Set this session's permission mode",
    input = { hint = "smart | edits | manual | auto | plan | chat | process" } },
  { name = "model", description = "Switch this session's model", input = { hint = "a model id or preset" } },
  { name = "diff", description = "Summarise what this session has changed" },
}
local function advertise_commands(s)
  update(s, { sessionUpdate = "available_commands_update", availableCommands = M.COMMANDS })
end

local function get_thread(id)
  local b = api_ok("GET", "/threads/" .. esc(id), nil, 200)
  return b.thread
end

-- ---- prompt text -------------------------------------------------------------------
-- ContentBlock[] -> the text of the turn. text blocks verbatim; an embedded
-- resource as its text under its uri; a resource link as its uri. Images and
-- audio are not offered (promptCapabilities), so they are refused.
function M.prompt_text(blocks)
  if type(blocks) ~= "table" then return nil, "prompt must be an array of content blocks" end
  local parts = {}
  for _, b in ipairs(blocks) do
    if type(b) ~= "table" then return nil, "a content block must be an object" end
    if b.type == "text" then
      parts[#parts + 1] = tostring(b.text or "")
    elseif b.type == "resource" and type(b.resource) == "table" then
      local r = b.resource
      if type(r.text) == "string" then
        parts[#parts + 1] = string.format('<resource uri="%s">\n%s\n</resource>', tostring(r.uri or ""), r.text)
      else
        parts[#parts + 1] = "[resource " .. tostring(r.uri or "") .. " (binary, not included)]"
      end
    elseif b.type == "resource_link" then
      parts[#parts + 1] = "[" .. tostring(b.name or b.title or "file") .. "](" .. tostring(b.uri or "") .. ")"
    else
      return nil, "content type " .. tostring(b.type) .. " is not supported by this agent"
    end
  end
  local text = table.concat(parts, "\n\n")
  if not text:find("%S") then return nil, "the prompt is empty" end
  return text
end

-- A slash command: the prompt is "/name args", or t3code's wrapping holds
-- one as the user request. -> name, args | nil
function M.command_of(text)
  local inner = text:match("<user_request>%s*(.-)%s*</user_request>") or text
  local name, args = inner:match("^%s*/([%w_-]+)%s*(.-)%s*$")
  if not name then return nil end
  for _, c in ipairs(M.COMMANDS) do
    if c.name == name then return name, args end
  end
  return nil
end

-- ---- tool calls -------------------------------------------------------------------
local KIND = { read = "read", list = "read", write = "edit", edit = "edit", multi_edit = "edit",
  apply_patch = "edit", bash = "execute",
  grep = "search", glob = "search", search = "search", code_search = "search",
  web_fetch = "fetch", fetch = "fetch", web_search = "fetch", think = "think" }
function M.tool_kind(name) return KIND[name] or "other" end

local function abs_in(cwd, p)
  if type(p) ~= "string" or p == "" then return cwd end
  if p:sub(1, 1) == "/" then return p end
  return (cwd or "") .. "/" .. p:gsub("^%./", "")
end

function M.tool_title(name, input, cwd)
  input = type(input) == "table" and input or {}
  if name == "bash" and type(input.command) == "string" then
    local c = input.command:gsub("%s+", " ")
    return "bash: " .. (#c > 120 and (c:sub(1, 117) .. "...") or c)
  end
  if type(input.path) == "string" then return tostring(name) .. " " .. input.path end
  if type(input.pattern) == "string" then return tostring(name) .. " " .. input.pattern end
  return tostring(name)
end

local function read_bounded(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read(M.DIFF_TEXT_MAX + 1)
  f:close()
  if s and #s > M.DIFF_TEXT_MAX then return nil end
  return s or ""
end

-- old_text(path, cwd) -> state, text. What a write's diff may show of the file
-- it replaces. The tool_call goes out before perm has judged the call (and an
-- ask goes to a client that has not approved anything yet), so the file is
-- read only when it is the session's own: its real path (links followed, as
-- perm resolves a write's target) is under the session's real cwd, it is not
-- a file the credential guard protects, and it is a regular file. Anything
-- else is never opened. state: "file" (text is the old content), "new" (no
-- such file inside cwd), or "hidden" (not shown: outside cwd, a credential,
-- not a regular file, too big, or unreadable).
function M.old_text(path, cwd)
  local okp, perm = pcall(require, "perm")
  if not okp or type(perm) ~= "table" or type(cwd) ~= "string" or cwd == "" then return "hidden" end
  if perm.is_credential(path) then return "hidden" end
  local target = perm.target_of(path, cwd)
  local root = perm.resolve_path(cwd, uv)
  if not target or not root or root == "/" then return "hidden" end
  if target ~= root and target:sub(1, #root + 1) ~= root .. "/" then return "hidden" end
  if perm.is_credential(target) then return "hidden" end
  local st = uv.fs_stat(target)
  if not st then return "new" end
  if st.type ~= "file" then return "hidden" end
  local text = read_bounded(target)
  if not text then return "hidden" end
  return "file", text
end

-- tool_call fields for a call about to run: kind, title, locations, rawInput
-- and, for a write or an edit, the change as an ACP diff. opts.no_read leaves
-- the file alone (a replay shows no content).
function M.tool_fields(name, input, cwd, opts)
  input = type(input) == "table" and input or {}
  opts = opts or {}
  local f = { title = M.tool_title(name, input, cwd), kind = M.tool_kind(name),
    rawInput = next(input) ~= nil and input or nil }
  if type(input.path) == "string" and (name == "read" or name == "write" or name == "edit" or name == "multi_edit" or name == "list") then
    local p = abs_in(cwd, input.path)
    f.locations = { { path = p } }
    if name == "write" and type(input.content) == "string" and not opts.no_read then
      local state, old = M.old_text(input.path, cwd)
      if state == "hidden" then
        -- no diff: an ACP diff with no oldText says "a new file", which this
        -- may not be; the new text alone is the model's own
        local t = input.content
        if #t > M.TOOL_TEXT_MAX then t = t:sub(1, M.TOOL_TEXT_MAX) .. "\n[...]" end
        f.content = { { type = "content", content = { type = "text",
          text = "write " .. p .. " (its current content is not shown):\n" .. t } } }
      else
        f.content = { { type = "diff", path = p, oldText = old or json.null, newText = input.content } }
      end
    elseif name == "edit" and type(input.old) == "string" and type(input.new) == "string" then
      f.content = { { type = "diff", path = p, oldText = input.old, newText = input.new } }
    end
  end
  return f
end

-- ---- client requests (agent -> client) ---------------------------------------------
local outbound = {}             -- id -> {done, result, error}
local out_seq = 0

-- call_client(method, params, opts) -> result | nil, why. Waits for the
-- client's answer until opts.deadline (clock seconds) or until opts.stop()
-- says to give up; a request given up on is withdrawn ($/cancel_request).
local function call_client(method, params, opts)
  opts = opts or {}
  out_seq = out_seq + 1
  local id = "boggart-" .. out_seq
  local rec = {}
  outbound[id] = rec
  send({ id = id, method = method, params = params })
  while not rec.done do
    if M.closing or (opts.deadline and clock() >= opts.deadline) or (opts.stop and opts.stop()) then
      outbound[id] = nil
      notify("$/cancel_request", { requestId = id })
      return nil, M.closing and "closing" or "withdrawn"
    end
    sleep(0.03)
  end
  outbound[id] = nil
  if rec.error then return nil, rec.error end
  return rec.result
end

-- ---- permission asks ------------------------------------------------------------------
M.PERMISSION_OPTIONS = {
  { optionId = "allow_once", name = "Allow", kind = "allow_once" },
  { optionId = "allow_always", name = "Always allow (this tool, inside the workspace)", kind = "allow_always" },
  { optionId = "reject_once", name = "Reject", kind = "reject_once" },
  { optionId = "reject_always", name = "Always reject (this tool, this session)", kind = "reject_always" },
}
local DECISION = { allow_once = "approve", allow_always = "always", reject_once = "deny", reject_always = "deny" }

-- decision_of(result) -> the /threads decision for a request_permission
-- answer. Anything but a selected known option is a deny (the spec: an
-- unrecognised outcome is never approval).
function M.decision_of(result)
  local o = type(result) == "table" and result.outcome or nil
  if type(o) ~= "table" or o.outcome ~= "selected" then return "deny", nil end
  local d = DECISION[o.optionId]
  if not d then return "deny", nil end
  return d, o.optionId
end

local function park_seconds()
  local okS, S = pcall(require, "serveloop")
  if okS and S.seconds then return S.seconds("BOGGART_SERVE_PARK_TIMEOUT", 600) end
  return 600
end

-- One parked ask -> one session/request_permission, answered back to the
-- thread. Runs as its own actor so the prompt keeps streaming meanwhile.
local function ask_client(s, p, ask)
  local rid = ask.request_id or ask.id
  if type(rid) ~= "string" or p.asked[rid] then return end
  p.asked[rid] = true
  local tool = ask.tool or ask.name or "tool"
  local call = p.call_for_ask(tool, ask)
  local function post(decision)
    local st, b = api("POST", "/threads/" .. esc(s.id) .. "/approvals/" .. esc(rid), { decision = decision })
    if st ~= 200 then
      log("answering " .. rid .. ": " .. tostring(st) .. " " .. tostring(type(b) == "table" and (b.error or b.code) or b))
    end
  end
  if s.reject_always[tool] then
    post("deny")
    return
  end
  local actor = "acp:ask:" .. rid
  bog.sched.add(actor, coroutine.create(function()
    local fields = M.tool_fields(tool, ask.input, s.cwd)
    local tc = { toolCallId = call, title = fields.title, kind = fields.kind, status = "pending",
      rawInput = fields.rawInput, locations = fields.locations, content = fields.content }
    if not tc.content and type(ask.summary) == "string" and ask.summary ~= "" then
      tc.content = { { type = "content", content = { type = "text", text = ask.summary } } }
    end
    local res = call_client("session/request_permission",
      { sessionId = s.id, toolCall = tc, options = M.PERMISSION_OPTIONS },
      { deadline = clock() + park_seconds() + 5,
        stop = function() return p.resolved[rid] == true or p.finished end })
    if p.resolved[rid] or p.finished then return end   -- expired or answered elsewhere
    local decision, opt = M.decision_of(res)
    if opt == "reject_always" then s.reject_always[tool] = true end
    post(decision)
  end), { background = true })
end

-- ---- the prompt turn ----------------------------------------------------------------
local function stop_reason_of(turn, last_stop)
  if turn.state == "cancelled" then return "cancelled" end
  if last_stop == "max_tokens" then return "max_tokens" end
  if last_stop == "refusal" then return "refusal" end
  return "end_turn"
end

local function run_command(s, name, args)
  local function say(t) update(s, { sessionUpdate = "agent_message_chunk", content = { type = "text", text = t } }) end
  if name == "mode" then
    local m = args ~= "" and args or nil
    if not m then
      local th = get_thread(s.id)
      say("mode: " .. tostring(th.effective_mode) .. (isnull(th.perm_mode) and " (the process's)" or ""))
      return
    end
    local st, b = api("POST", "/threads/" .. esc(s.id) .. "/mode", { mode = m })
    if st ~= 200 then say("could not set the mode: " .. tostring(type(b) == "table" and b.error or st)); return end
    say("mode: " .. tostring(b.effective))
    if MODE_OK[b.effective] then update(s, { sessionUpdate = "current_mode_update", currentModeId = b.effective }) end
  elseif name == "model" then
    if args == "" then
      local th = get_thread(s.id)
      say("model: " .. tostring(th.effective_model))
      return
    end
    local st, b = api("POST", "/threads/" .. esc(s.id) .. "/model", { model = args })
    if st ~= 200 then say("could not switch the model: " .. tostring(type(b) == "table" and b.error or st)); return end
    say("model: " .. tostring(b.effective))
    local th = get_thread(s.id)
    update(s, { sessionUpdate = "config_option_update", configOptions = config_of(models_of(th)) })
  elseif name == "diff" then
    local st, b = api("GET", "/threads/" .. esc(s.id) .. "/diff?format=stat")
    if st ~= 200 then say("no diff: " .. tostring(type(b) == "table" and b.error or st)); return end
    local lines = {}
    for _, f in ipairs(type(b.files) == "table" and b.files or {}) do
      lines[#lines + 1] = string.format("%s  +%s -%s", tostring(f.path), tostring(f.added or 0), tostring(f.removed or 0))
    end
    say(#lines == 0 and "no changes" or table.concat(lines, "\n"))
  end
end

local function prompt(s, params)
  local text, why = M.prompt_text(params.prompt)
  if not text then fail(INVALID, why) end
  if s.prompting then fail(INVALID, "a prompt is already running in this session") end
  local cname, cargs = M.command_of(text)
  if cname then
    run_command(s, cname, cargs)
    return { stopReason = "end_turn" }
  end
  local p = { cancel = false, asked = {}, resolved = {}, calls = {}, open = {}, finished = false }
  s.prompting = p
  local ok_, res = pcall(function()
    local tid = s.id
    -- 1. where the thread's log is now, so the stream replays nothing older
    local log0 = api_ok("GET", "/threads/" .. esc(tid) .. "/events/log?since=9007199254740991", nil, 200)
    local pending, closed, ready = {}, nil, false
    local stream = conn:stream("/threads/" .. esc(tid) .. "/events?since=" .. tostring(log0.last_seq or 0),
      function(name, ev)
        if name == "message" and ev.type == "replay" then
          ready = true
          for _, e in ipairs(ev.events or {}) do pending[#pending + 1] = e end
        else
          pending[#pending + 1] = ev
        end
      end, function(w) closed = w or true end)
    p.stream = stream
    local t0 = clock()
    while stream and not (ready or closed) and clock() - t0 < 15 do coroutine.yield("proc", stream) end
    -- 2. the turn; a turn still ending from a cancel holds the thread briefly
    local turn
    local deadline = clock() + M.TURN_RETRY_S
    while true do
      if p.cancel then return { stopReason = "cancelled" } end
      local st, b = api("POST", "/threads/" .. esc(tid) .. "/prompt", { text = text, approvals = "park" })
      if st == 202 then turn = b.turn; break end
      if st == 409 and type(b) == "table" and b.code == "turn_active" and clock() < deadline then
        sleep(0.1)
      else
        fail(INTERNAL, type(b) == "table" and (b.error or b.code) or ("prompt refused: " .. tostring(st)),
          { status = st, code = type(b) == "table" and b.code or nil })
      end
    end
    p.turn_id = turn.id
    if p.cancel then api("POST", "/threads/" .. esc(tid) .. "/cancel", { turn = turn.id }) end
    -- 3. events until the turn ends
    local n_call = 0
    local function new_call(name, inv)
      n_call = n_call + 1
      local id = "call_" .. tostring(inv or ("x" .. n_call))
      local c = { id = id, name = name }
      if inv ~= nil then p.calls[tostring(inv)] = c end
      p.open[#p.open + 1] = c
      return c
    end
    local function open_call(name)
      for i = #p.open, 1, -1 do
        if p.open[i].name == name and not p.open[i].ended then return p.open[i] end
      end
    end
    -- an ask belongs to the newest open call of its tool; one with none
    -- (an ask found by polling, a child's) gets its own
    p.call_for_ask = function(tool)
      local c = open_call(tool) or new_call(tool, nil)
      return c.id
    end
    local function end_call(c, status, text)
      if not c or c.ended then return end
      c.ended = true
      local u = { sessionUpdate = "tool_call_update", toolCallId = c.id, status = status }
      if type(text) == "string" and text ~= "" then
        if #text > M.TOOL_TEXT_MAX then text = text:sub(1, M.TOOL_TEXT_MAX) .. "\n[...]" end
        u.content = { { type = "content", content = { type = "text", text = text } } }
      end
      update(s, u)
    end
    local result, last_stop, turn_error
    local function handle(ev)
      local name, d = ev.event, type(ev.data) == "table" and ev.data or {}
      if name == "thread:turn_end" and type(d.turn) == "table" and d.turn.id == turn.id then
        result = d.turn
      elseif name == "turn:text" and type(d.text) == "string" and d.text ~= "" then
        update(s, { sessionUpdate = "agent_message_chunk", content = { type = "text", text = d.text } })
      elseif name == "turn:thinking" and type(d.text) == "string" and d.text ~= "" then
        update(s, { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = d.text } })
      elseif name == "turn:end" then
        last_stop = d.stop
      elseif name == "turn:error" then
        turn_error = d.message
      elseif name == "tool:before" and type(d.name) == "string" then
        local c = new_call(d.name, d.invocation_id)
        local f = M.tool_fields(d.name, d.input, s.cwd)
        update(s, { sessionUpdate = "tool_call", toolCallId = c.id, title = f.title, kind = f.kind,
          status = "pending", rawInput = f.rawInput, locations = f.locations, content = f.content })
      elseif name == "tool:result" then
        local c = d.invocation_id ~= nil and p.calls[tostring(d.invocation_id)] or open_call(d.name)
        end_call(c, d.ok and "completed" or "failed", d.preview)
      elseif name == "tool:refused" then
        end_call(open_call(d.name), "failed", "refused: " .. tostring(d.reason or ""))
      elseif name == "permission:ask" then
        ask_client(s, p, d)
      elseif name == "permission:resolved" and type(d.request_id) == "string" then
        p.resolved[d.request_id] = true
      elseif name == "question:asked" and d.id ~= nil then
        -- ACP v1 has no way to put a question to the person: say what it
        -- was and cancel it, so the turn goes on instead of waiting it out
        update(s, { sessionUpdate = "agent_message_chunk", content = { type = "text",
          text = "\n[question: " .. tostring(d.question or d.text or "") .. " -- this client cannot answer; cancelled]\n" } })
        api("POST", "/threads/" .. esc(tid) .. "/questions/" .. esc(d.id), { cancel = true })
      end
    end
    local next_poll = clock() + M.APPROVAL_POLL_S
    while not result do
      if #pending > 0 then
        local batch = pending; pending = {}
        for _, ev in ipairs(batch) do if not result then handle(ev) end end
      else
        local now = clock()
        if p.cancel and now - (p.cancel_at or now) >= M.CANCEL_GRACE_S then
          -- the turn is being torn down; ACP wants the answer now
          result = { id = turn.id, state = "cancelled" }
          break
        end
        if now >= next_poll then
          -- an ask the stream did not carry (made before it attached, or a
          -- child agent's) is still this turn's to answer
          next_poll = now + M.APPROVAL_POLL_S
          local st, b = api("GET", "/threads/" .. esc(tid) .. "/approvals")
          if st == 200 then
            for _, a in ipairs(b.approvals or {}) do
              -- a fresh ask is still on its way down the stream, which
              -- carries its input (the diff the client is shown)
              local age = os.time() - (tonumber(a.created) or 0)
              if age >= M.APPROVAL_POLL_S then ask_client(s, p, a) end
            end
          end
          -- the thread row says whether the turn is still running. With the
          -- stream gone it is the only word; with the stream open the end
          -- may still be on its way down it, so the row is believed only
          -- when it still says so a poll later (a stream that stays open
          -- but never carries this turn's end cannot hold the prompt)
          local st2, b2 = api("GET", "/threads/" .. esc(tid))
          if st2 == 200 and type(b2.thread) == "table" then
            local at = b2.thread.active_turn
            if isnull(at) or at.id ~= turn.id then
              if closed or not stream or (p.row_ended_at and now - p.row_ended_at >= M.APPROVAL_POLL_S) then
                for _, r in ipairs(b2.thread.recent_turns or {}) do if r.id == turn.id then result = r end end
                result = result or { id = turn.id, state = "failed", error = "the turn's end was not seen" }
              else
                p.row_ended_at = p.row_ended_at or now
              end
            end
          end
        end
        if not result then sleep(0.03) end
      end
    end
    -- every call still open ends with the turn
    for _, c in ipairs(p.open) do
      end_call(c, result.state == "cancelled" and "failed" or "completed", result.state == "cancelled" and "cancelled" or nil)
    end
    if result.state == "failed" then
      fail(INTERNAL, tostring(isnull(result.error) and (turn_error or "the turn failed") or result.error),
        { turn = result.id })
    end
    return { stopReason = p.cancel and "cancelled" or stop_reason_of(result, last_stop) }
  end)
  p.finished = true
  if p.stream then pcall(function() p.stream:cancel() end) end
  s.prompting = nil
  if not ok_ then error(res, 0) end
  return res
end

-- ---- methods ---------------------------------------------------------------------
local H = {}

function H.initialize(params)
  params = type(params) == "table" and params or {}
  client.caps = type(params.clientCapabilities) == "table" and params.clientCapabilities or {}
  client.info = params.clientInfo
  client.initialized = true
  local asked = math.tointeger(tonumber(params.protocolVersion))
  return {
    -- the version asked when this agent speaks it, else the newest it does
    protocolVersion = (asked and asked <= M.PROTOCOL_VERSION and asked >= 1) and asked or M.PROTOCOL_VERSION,
    agentCapabilities = {
      loadSession = true,
      promptCapabilities = { image = false, audio = false, embeddedContext = true },
      mcpCapabilities = { http = false, sse = false },
      sessionCapabilities = { list = {} },
    },
    agentInfo = { name = "boggart", title = "Boggart", version = tostring(bog.version or "0") },
    authMethods = json.array,
  }
end

function H.authenticate() return {} end

local function check_cwd(params)
  local cwd = type(params) == "table" and params.cwd or nil
  if type(cwd) ~= "string" or cwd:sub(1, 1) ~= "/" then fail(INVALID, "cwd must be an absolute path") end
  if type(params.mcpServers) == "table" and #params.mcpServers > 0 then
    log("session mcpServers are not connected by this agent (" .. #params.mcpServers .. " ignored)")
  end
  return cwd
end

H["session/new"] = function(params)
  local cwd = check_cwd(params)
  local title = "acp: " .. (cwd:match("([^/]+)/*$") or cwd)
  local b = api_ok("POST", "/threads/attach", { cwd = cwd, title = title, source = "acp" }, 201)
  local th = b.thread
  local s = { id = th.id, cwd = th.cwd, reject_always = {} }
  sessions[s.id] = s
  local r = setup_state(th)
  r.sessionId = s.id
  -- the commands follow the reply, so the client knows the session first
  s.after_reply = function() advertise_commands(s) end
  return r
end

-- Replay a thread's transcript as session/update notifications, oldest first.
local function replay(s, th)
  local pages, before = {}, nil
  for _ = 1, M.HISTORY_PAGES do
    local q = "?limit=" .. M.HISTORY_PAGE .. (before and ("&before=" .. before) or "")
    local st, b = api("GET", "/threads/" .. esc(s.id) .. "/history" .. q)
    if st ~= 200 then break end   -- a thread with no turn yet has no session
    table.insert(pages, 1, b.items or {})
    if not b.more then break end
    before = b.first
  end
  local open = {}
  for _, items in ipairs(pages) do
    for _, it in ipairs(items) do
      local mid = "m" .. tostring(it.index)
      if it.kind == "user" then
        update(s, { sessionUpdate = "user_message_chunk", messageId = mid, content = { type = "text", text = it.text } })
      elseif it.kind == "text" then
        update(s, { sessionUpdate = "agent_message_chunk", messageId = mid, content = { type = "text", text = it.text } })
      elseif it.kind == "thinking" then
        update(s, { sessionUpdate = "agent_thought_chunk", messageId = mid, content = { type = "text", text = it.text } })
      elseif it.kind == "tool" then
        local id = "call_" .. tostring(it.id)
        open[tostring(it.id)] = id
        local f = M.tool_fields(it.name, it.input, s.cwd, { no_read = true })
        update(s, { sessionUpdate = "tool_call", toolCallId = id, title = f.title, kind = f.kind,
          status = "pending", rawInput = f.rawInput, locations = f.locations })
      elseif it.kind == "tool_result" then
        local id = open[tostring(it.id)] or ("call_" .. tostring(it.id))
        local text = tostring(it.preview or "")
        if #text > M.TOOL_TEXT_MAX then text = text:sub(1, M.TOOL_TEXT_MAX) .. "\n[...]" end
        update(s, { sessionUpdate = "tool_call_update", toolCallId = id, status = it.ok and "completed" or "failed",
          content = text ~= "" and { { type = "content", content = { type = "text", text = text } } } or nil })
      end
    end
  end
end

H["session/load"] = function(params)
  local cwd = check_cwd(params)
  local sid = params.sessionId
  if type(sid) ~= "string" or not sid:match("^t_[2-7a-z]+$") then fail(NOT_FOUND, "no session " .. tostring(sid)) end
  local th = get_thread(sid)
  if isnull(th.cwd) or type(th.cwd) ~= "string" then fail(INVALID, "session " .. sid .. " has no working directory") end
  local real = uv.fs_realpath(cwd) or cwd
  if real ~= th.cwd and cwd ~= th.cwd then
    fail(INVALID, "session " .. sid .. " works in " .. th.cwd .. ", not " .. cwd)
  end
  local s = sessions[sid] or { id = sid, cwd = th.cwd, reject_always = {} }
  if s.prompting then fail(INVALID, "session " .. sid .. " has a prompt running") end
  sessions[sid] = s
  replay(s, th)
  s.after_reply = function() advertise_commands(s) end
  return setup_state(th)
end

H["session/list"] = function(params)
  params = type(params) == "table" and params or {}
  local want
  if type(params.cwd) == "string" then want = uv.fs_realpath(params.cwd) or params.cwd end
  local b = api_ok("GET", "/threads?view=active", nil, 200)
  local all = {}
  for _, th in ipairs(b.threads or {}) do
    if type(th.cwd) == "string" and (not want or th.cwd == want) then all[#all + 1] = th end
  end
  local start = math.tointeger(tonumber(params.cursor or "")) or 0
  local out = {}
  for i = start + 1, math.min(#all, start + M.LIST_PAGE) do
    local th = all[i]
    out[#out + 1] = { sessionId = th.id, cwd = th.cwd, title = th.title,
      updatedAt = iso(th.last_activity or th.updated) }
  end
  return { sessions = #out > 0 and out or json.array,
    nextCursor = (start + M.LIST_PAGE < #all) and tostring(start + M.LIST_PAGE) or nil }
end

H["session/prompt"] = function(params)
  return prompt(session_of(params), params)
end

H["session/set_mode"] = function(params)
  local s = session_of(params)
  if not MODE_OK[params.modeId] then fail(INVALID, "unknown mode " .. tostring(params.modeId)) end
  api_ok("POST", "/threads/" .. esc(s.id) .. "/mode", { mode = params.modeId }, 200)
  s.after_reply = function() update(s, { sessionUpdate = "current_mode_update", currentModeId = params.modeId }) end
  return {}
end

local function set_model(s, model)
  if type(model) ~= "string" or model == "" then fail(INVALID, "a model id is required") end
  api_ok("POST", "/threads/" .. esc(s.id) .. "/model", { model = model }, 200)
  return get_thread(s.id)
end

-- the legacy model switch t3code still sends to v1 agents
H["session/set_model"] = function(params)
  set_model(session_of(params), params.modelId)
  return {}
end

H["session/set_config_option"] = function(params)
  local s = session_of(params)
  if params.configId ~= "model" then fail(INVALID, "unknown config option " .. tostring(params.configId)) end
  local th = set_model(s, params.value)
  return { configOptions = config_of(models_of(th)) }
end

-- notifications
local N = {}
N["session/cancel"] = function(params)
  local sid = type(params) == "table" and params.sessionId or nil
  local s = sid and sessions[sid]
  local p = s and s.prompting
  if not p or p.cancel then return end
  p.cancel, p.cancel_at = true, clock()
  if p.turn_id then api("POST", "/threads/" .. esc(s.id) .. "/cancel", { turn = p.turn_id }) end
end

M.handlers, M.notifications = H, N

-- ---- dispatch ---------------------------------------------------------------------
local req_seq = 0
local inflight = 0

local function dispatch(msg)
  if type(msg) ~= "table" then
    reply_err(json.null, -32600, "invalid request")
    return
  end
  -- a response to one of our requests
  if msg.method == nil and msg.id ~= nil then
    local rec = outbound[msg.id] or outbound[tostring(msg.id)]
    if rec then rec.done, rec.result, rec.error = true, msg.result, msg.error end
    return
  end
  if type(msg.method) ~= "string" then
    if msg.id ~= nil then reply_err(msg.id, -32600, "invalid request") end
    return
  end
  local is_request = msg.id ~= nil and msg.id ~= json.null
  local fn = is_request and H[msg.method] or N[msg.method]
  if not fn then
    if is_request then reply_err(msg.id, -32601, "method not found: " .. msg.method) end
    return
  end
  req_seq = req_seq + 1
  inflight = inflight + 1
  bog.sched.add("acp:req:" .. req_seq, coroutine.create(function()
    local ok_, res = xpcall(fn, function(e)
      if getmetatable(e) == RpcError then return e end
      return debug.traceback(tostring(e), 2)
    end, msg.params)
    inflight = inflight - 1
    if not is_request then
      if not ok_ then log(msg.method .. ": " .. tostring(type(res) == "table" and res.message or res)) end
      return
    end
    if ok_ then
      local after
      local sid = type(msg.params) == "table" and msg.params.sessionId or (type(res) == "table" and res.sessionId)
      local s = sid and sessions[sid]
      if s then after, s.after_reply = s.after_reply, nil end
      reply(msg.id, res)
      if after then pcall(after) end
    elseif getmetatable(res) == RpcError then
      reply_err(msg.id, res.code, res.message, res.data)
    else
      log(msg.method .. " failed: " .. tostring(res))
      reply_err(msg.id, INTERNAL, "internal error: " .. tostring(res):match("^[^\n]*"))
    end
  end), { background = true })
end
M.dispatch = dispatch

-- Feed raw stdin bytes; complete lines are decoded and dispatched.
local buf, skipping = "", false
function M.feed(chunk)
  buf = buf .. chunk
  while true do
    local nl = buf:find("\n", 1, true)
    if not nl then
      if #buf > M.LINE_MAX then
        buf, skipping = "", true
        reply_err(json.null, -32700, "message too long")
      end
      return
    end
    local line = buf:sub(1, nl - 1):gsub("\r$", "")
    buf = buf:sub(nl + 1)
    if skipping then
      skipping = false
    elseif line:find("%S") then
      local okj, msg = pcall(json.decode, line)
      if okj then dispatch(msg) else reply_err(json.null, -32700, "parse error") end
    end
  end
end

-- ---- entry ------------------------------------------------------------------------
local function open_stdin(on_chunk, on_eof)
  local kind = uv.guess_handle(0)
  if kind == "file" then
    -- a file on stdin (a script, a test): read it from an actor
    bog.sched.add("acp:stdin", coroutine.create(function()
      while true do
        local data = uv.fs_read(0, 65536, -1)
        if not data or data == "" then on_eof(true); return end
        on_chunk(data)
        coroutine.yield()
      end
    end), { background = true })
    return function() end
  end
  local h = kind == "tty" and uv.new_tty(0, true) or uv.new_pipe(false)
  if kind ~= "tty" then
    local okp, e = pcall(h.open, h, 0)
    if not okp or e == nil then
      return nil, "cannot read stdin (" .. tostring(kind) .. "): " .. tostring(e)
    end
  end
  h:read_start(function(err, data)
    if err or not data then
      pcall(h.read_stop, h)
      on_eof()
    else
      on_chunk(data)
    end
  end)
  return function() pcall(h.read_stop, h); pcall(h.close, h) end
end

function M.main(args, fd)
  args = args or {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" or a == "help" then io.stderr:write(M.USAGE); return 0 end
    if a == "--model" and type(args[i + 1]) == "string" and args[i + 1] ~= "" then
      -- the model sessions run on unless they pick their own
      -- (not bog.set_model: that persists the choice as the user's default)
      bog.session.model = args[i + 1]
      i = i + 2
    else
      io.stderr:write("boggart acp: unknown argument " .. tostring(a) .. "\n" .. M.USAGE)
      return 2
    end
  end
  out_fd = fd
  bog.sched = bog.sched or require("sched")
  local code = 0
  local co = coroutine.create(function()
    local ok_, e = xpcall(function()
      local c, why = require("threadcli").start_local({})
      if not c then error("could not start the thread loop: " .. tostring(why), 0) end
      conn = c
      local eof, drain = false, false
      local close_stdin, serr = open_stdin(M.feed, function(from_file)
        -- the end of a file is the end of the script, not a client gone:
        -- what it asked for runs to its end (each wait has its own deadline)
        eof, drain = true, from_file == true
      end)
      if not close_stdin then error(serr, 0) end
      local sig = {}
      for _, name in ipairs({ "sigterm", "sigint" }) do
        local okS, h = pcall(uv.new_signal)
        if okS and h then
          pcall(function() h:start(name, function() eof = true end) end)
          sig[#sig + 1] = h
        end
      end
      while not eof and not out_broken do sleep(0.05) end
      -- the client went away: cancel what runs, give it a moment, stop
      close_stdin()
      if drain then
        while inflight > 0 and not out_broken do sleep(0.05) end
      end
      M.closing = true
      for _, s in pairs(sessions) do N["session/cancel"]({ sessionId = s.id }) end
      local t0 = clock()
      while inflight > 0 and clock() - t0 < 5 do sleep(0.05) end
      for _, h in ipairs(sig) do pcall(function() h:stop(); h:close() end) end
      conn.close()
    end, debug.traceback)
    if not ok_ then
      log(e)
      code = 1
      if conn and conn.close then pcall(conn.close) end
    end
  end)
  bog.sched.add("acp:main", co)
  bog.sched.run({ should_stop = function() return bog.sched.by_id["acp:main"] == nil end })
  return code
end

return M
