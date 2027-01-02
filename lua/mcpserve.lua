-- mcpserve.lua -- boggart as an MCP server (BTEAM-57, BTEAM-58).
--
-- lua/mcphost.lua and src/lmcp.c make boggart an MCP *client*. This is the
-- other direction: another agent (Claude Code, Codex, a second boggart) calls
-- boggart's tools, and with BTEAM-58 boggart itself, over MCP.
--
-- One transport-agnostic dispatcher, M.dispatch(msg, ctx) -> reply | nil, used by
-- two transports:
--   * `boggart mcp` (M.stdio_main): newline-delimited JSON-RPC on stdin/stdout.
--     stdout carries protocol and nothing else; everything else goes to stderr.
--   * POST/GET /mcp on `boggart serve` (lua/control.lua): Streamable HTTP, one
--     JSON-RPC message per POST, behind the serve's bearer token.
--
-- Both protocol generations, as src/lmcp.c speaks them as a client:
--   * legacy (2025-11-25 and earlier): initialize + notifications/initialized;
--   * modern (2026-07-28): stateless, server/discover, _meta on every request
--     (protocolVersion, clientCapabilities), resultType on every result, the
--     server's identity in each result's _meta.
-- --protocol auto (the default) answers both; legacy answers server/discover
-- with -32601 (so a client falls back to the handshake); modern refuses
-- initialize and names the versions it speaks.
--
-- What a caller can reach is an allow-list, never more:
--   * default: read-only tools (read, list, code_search, ...) and the read-only
--     boggart_* tools (sessions, transcript, diff);
--   * --allow a,b (repeatable) or config.mcp_serve.allow (kv, comma list) adds
--     names; `*` wildcards as in skill allow sets.
-- A tool that is listed still runs through perm with nobody to ask: gated
-- tools resolve by BOGGART_HEADLESS_POLICY / BOGGART_PERM_MODE (unset policy
-- refuses), so `--allow bash` lists bash but does not make it run. A refusal
-- is an isError result that says so.
--
-- --profile code (or --code-mode, BBONE-108) swaps the whole list for exec,
-- wait, cancel, end_task and show_required_actions (lua/mcpcode.lua): the
-- client sends programs, not tool calls, and the allow-list does not apply
-- because nothing else is listed. Programs still reach gated tools only as
-- the headless rules allow. serve offers the code profile on POST /mcp/code.
--
-- Over stdio the server turns the scheduler while it waits for the next line
-- (stdin is read on the loop, not with a blocking read), so code-mode runs
-- keep going between calls and a notifications/cancelled that arrives while
-- an exec or wait is being held is seen at once.
local json = require("json")
local TR = require("toolresult")
local M = {}

M.LEGACY = "2025-11-25"
M.MODERN = "2026-07-28"
M.LEGACY_VERSIONS = { ["2025-11-25"] = true, ["2025-06-18"] = true, ["2025-03-26"] = true,
                      ["2024-11-05"] = true }
M.SUPPORTED_MODERN = { M.MODERN }

local META_PROTO = "io.modelcontextprotocol/protocolVersion"
local META_CLIENT_CAPS = "io.modelcontextprotocol/clientCapabilities"
local META_SERVER_INFO = "io.modelcontextprotocol/serverInfo"

-- Error codes (JSON-RPC, and the MCP-reserved range lmcp.c reasons about).
local E_PARSE, E_INVALID, E_METHOD, E_PARAMS, E_INTERNAL = -32700, -32600, -32601, -32602, -32603
local E_BAD_VERSION = -32022

-- Tools that only read: listed by default, readOnlyHint set.
M.READ_ONLY = { read = true, list = true, code_search = true, code_index = true,
                symbol_search = true, find_references = true,
                boggart_sessions = true, boggart_transcript = true, boggart_diff = true }

-- Seconds one tools/call may take before it is abandoned (--timeout).
M.CALL_DEADLINE = 300

-- Named headless profiles: what a server offers, chosen by one word rather
-- than a set of flags. `default` is the read-only allow-list; `code` is the
-- code-mode surface. A profile sets only what it names; --allow still adds
-- to the default list.
M.PROFILES = {
  default = {},
  code = { code_mode = true },
}

-- Apply profile `name` onto context options `o`. -> o | nil, err
function M.apply_profile(o, name)
  local p = M.PROFILES[name]
  if not p then
    local names = {}
    for k in pairs(M.PROFILES) do names[#names + 1] = k end
    table.sort(names)
    return nil, "unknown profile " .. tostring(name) .. " (have: " .. table.concat(names, ", ") .. ")"
  end
  for k, v in pairs(p) do o[k] = v end
  o.profile = name
  return o
end

local function server_info()
  return { name = "boggart", version = tostring(bog and bog.version or "?") }
end

local function arr(t) if #t == 0 then return json.array end return t end

local function split_list(s, into)
  into = into or {}
  for w in tostring(s or ""):gmatch("[^,%s]+") do into[w] = true end
  return into
end

-- ctx: { protocol = auto|legacy|modern, allow = {name=true|pattern}, deadline_s,
--        agent = { ...boggart_* implementations, see lua/mcpagent.lua } }
function M.context(o)
  o = o or {}
  local allow = {}
  for k in pairs(M.READ_ONLY) do allow[k] = true end
  for _, a in ipairs(o.allow or {}) do split_list(a, allow) end
  if o.config_allow ~= false and bog and bog.store and bog.store.kv_get then
    local ok, v = pcall(bog.store.kv_get, "config.mcp_serve.allow")
    if ok and type(v) == "string" then split_list(v, allow) end
  end
  local agent = o.agent
  if o.none then allow, agent = {}, {} end   -- a server with nothing to offer (--spare)
  if o.code_mode then
    -- Only the code-mode tools: the registry is reached from inside programs.
    allow = {}
    agent = require("mcpcode")
    for _, n in ipairs(agent.NAMES) do allow[n] = true end
  end
  return { protocol = o.protocol or "auto", allow = allow, transport = o.transport or "stdio",
           deadline_s = tonumber(o.deadline_s) or M.CALL_DEADLINE,
           agent = agent, none = o.none, code_mode = o.code_mode and true or nil, legacy_ready = false,
           profile = o.profile or (o.code_mode and "code") or "default" }
end

local INSTRUCTIONS = "boggart: allow-listed tools; gated tools follow the headless permission rules."
local function instructions(ctx)
  if ctx.code_mode then return require("mcpcode").INSTRUCTIONS end
  if ctx.none then return "No tools here: this session's own boggart-code server has them." end
  return INSTRUCTIONS
end

local function allowed(ctx, name)
  return bog.tools.allowed(ctx.allow, name)
end

-- The boggart_* tools (lua/mcpagent.lua) for this context, by name.
local function agent_tools(ctx)
  if ctx.agent == nil then
    local ok, ag = pcall(require, "mcpagent")
    ctx.agent = ok and ag or {}
  end
  return ctx.agent.TOOLS or {}
end

local function annotations(name)
  local ro = M.READ_ONLY[name] == true
  return { readOnlyHint = ro, destructiveHint = not ro,
           openWorldHint = false }
end

-- Every tool the caller may see: built-ins and MCP-imported ones in the
-- registry, plus the boggart_* agent tools, filtered by the allow-list.
function M.list_tools(ctx)
  local out = {}
  local seen = {}
  for _, name in ipairs(ctx.code_mode and {} or bog.tools.names()) do
    local d = bog.tools.registry[name]
    if d and not d.graph_only and name:sub(1, 7) ~= "skill__" and allowed(ctx, name) then
      seen[name] = true
      out[#out + 1] = { name = name, description = d.description or "",
                        inputSchema = d.input_schema or { type = "object", properties = {} },
                        annotations = annotations(name) }
    end
  end
  for _, t in ipairs(agent_tools(ctx)) do
    if not seen[t.name] and allowed(ctx, t.name) then
      out[#out + 1] = { name = t.name, description = t.describe and t.describe() or t.description,
                        inputSchema = t.input_schema, annotations = annotations(t.name),
                        _meta = t.meta }
    end
  end
  return out
end

local function agent_tool(ctx, name)
  for _, t in ipairs(agent_tools(ctx)) do if t.name == name then return t end end
end

-- Run fn on the scheduler with a deadline, from outside or inside a coroutine.
-- -> ok, result | false, err
function M.drive(fn, deadline_s)
  if coroutine.isyieldable() then return pcall(fn) end
  bog.activate_agents()
  local uv = require("uv")
  local id = "mcp:" .. tostring({})
  local pack
  local co = coroutine.create(function() pack = table.pack(pcall(fn)) end)
  bog.sched.add(id, co)
  local timed_out = false
  local timer
  if deadline_s and deadline_s > 0 then
    timer = uv.new_timer()
    timer:start(math.floor(deadline_s * 1000), 0, function() timed_out = pack == nil end)
  end
  pcall(bog.sched.run, { should_stop = function()
    return bog.sched.by_id[id] == nil or timed_out
  end })
  if timer then pcall(function() timer:stop(); timer:close() end) end
  if pack == nil then
    pcall(bog.sched.kill, id)
    return false, timed_out and string.format("timed out after %ds", deadline_s) or "the call did not finish"
  end
  if not pack[1] then return false, pack[2] end
  return true, pack[2], pack[3]
end

-- A call that raised or did not finish. The error may already be typed
-- ("Tool error: [kind] ..."); a deadline is a timeout; anything else is the
-- tool's own code failing.
local function failed(err, data)
  local text = tostring(err)
  if not TR.is_error(text) then
    local kind = text:find("^timed out after") and "timeout" or TR.UNTAGGED
    text = TR.error_text(kind, text)
  end
  return TR.mcp(text, data)
end

-- tools/call -> an MCP CallToolResult table. The content text is what it has
-- always been (a model reads it); structuredContent carries the same answer
-- typed: the tool's JSON on success, { kind, message, status, data } on
-- failure (lua/toolresult.lua).
function M.call_tool(ctx, name, args, notify, request_id)
  if type(name) ~= "string" or name == "" then
    return nil, { code = E_PARAMS, message = "tools/call needs params.name" }
  end
  if type(args) ~= "table" then args = {} end
  if not allowed(ctx, name) then
    return nil, { code = E_PARAMS, message = "tool not available: " .. name }
  end
  -- Over HTTP the handler runs on serve's loop, inside its scheduler: a call
  -- runs inline (the tools here are bounded by their own timeouts) and must
  -- not start a second scheduler run. Over stdio it runs on the scheduler with
  -- the call deadline; a tool that drives the scheduler itself runs direct.
  local data = { tool = name }
  local inline = ctx.transport == "http"
  -- Inline on serve's loop a subprocess could only be waited for by turning
  -- the loop from inside its own callback, so a tool that needs one is
  -- refused there with a reason (lua/proc.lua spawn_blocked).
  local proc = require("proc")
  local function inline_call(fn, ...)
    local prev = proc.spawn_blocked
    proc.spawn_blocked = "this tool runs a subprocess, which serve's HTTP /mcp cannot wait for; "
      .. "use `boggart mcp` (stdio) or the /threads routes"
    local r = table.pack(pcall(fn, ...))
    proc.spawn_blocked = prev
    return table.unpack(r, 1, r.n)
  end
  local at = agent_tool(ctx, name)
  if at then
    local env = { ctx = ctx, notify = notify, request_id = request_id, inline = inline }
    local ok, res, err
    if inline then ok, res, err = inline_call(at.run, args, env)
    elseif at.direct then ok, res, err = pcall(at.run, args, env)
    else ok, res, err = M.drive(function() return at.run(args, env) end, ctx.deadline_s) end
    if not ok then return failed(res, data) end
    if res == nil then return failed(err, data) end
    return TR.complete(res, data)
  end
  if ctx.code_mode or not bog.tools.registry[name] then
    return nil, { code = E_PARAMS, message = "tool not available: " .. name }
  end
  -- Through perm, with no approver: the headless rules decide gated tools.
  local perm = require("perm")
  local run = perm.wrap_run(bog.tools.run, perm.state())
  local ok, res
  if inline then ok, res = inline_call(run, name, args)
  else ok, res = M.drive(function() return run(name, args) end, ctx.deadline_s) end
  if not ok then return failed(res, data) end
  return TR.mcp(type(res) == "string" and res or tostring(res), data)
end

local function reply(id, result) return { jsonrpc = "2.0", id = id, result = result } end
local function fail(id, code, message, data)
  local e = { code = code, message = message }
  if data ~= nil then e.data = data end
  return { jsonrpc = "2.0", id = id == nil and json.null or id, error = e }
end

-- A modern result carries resultType and the server's identity in _meta.
local function modern_result(r)
  r = r or {}
  if r.resultType == nil then r.resultType = "complete" end
  r._meta = r._meta or {}
  r._meta[META_SERVER_INFO] = server_info()
  return r
end

local function versions_list()
  local t = {}
  for _, v in ipairs(M.SUPPORTED_MODERN) do t[#t + 1] = v end
  return t
end

-- Which generation this message speaks: "modern" when it carries the modern
-- _meta, else "legacy".
local function era_of(msg)
  local p = type(msg.params) == "table" and msg.params or {}
  local meta = type(p._meta) == "table" and p._meta or nil
  if meta and meta[META_PROTO] ~= nil then return "modern", meta end
  return "legacy", meta
end

-- One JSON-RPC message in, one reply (or nil for a notification) out.
-- `notify(obj)` sends a server notification (progress) when the transport can.
function M.dispatch(msg, ctx, notify)
  if type(msg) ~= "table" then return fail(nil, E_INVALID, "not a JSON-RPC object") end
  local method, id = msg.method, msg.id
  if type(method) ~= "string" then
    if id ~= nil then return fail(id, E_INVALID, "no method") end
    return nil -- a response to something we never sent: ignore
  end
  local is_note = id == nil
  local proto = ctx.protocol

  if method == "initialize" then
    if proto == "modern" then
      return fail(id, E_METHOD, "this server speaks " .. table.concat(versions_list(), ", ") .. " only",
        { supported = versions_list() })
    end
    local p = type(msg.params) == "table" and msg.params or {}
    local asked = p.protocolVersion
    local v = (type(asked) == "string" and M.LEGACY_VERSIONS[asked]) and asked or M.LEGACY
    ctx.era, ctx.version = "legacy", v
    return reply(id, { protocolVersion = v, capabilities = { tools = { listChanged = false } },
                       serverInfo = server_info(),
                       instructions = instructions(ctx) })
  end

  if method == "server/discover" then
    if proto == "legacy" then return fail(id, E_METHOD, "method not found") end
    ctx.era = "modern"
    return reply(id, modern_result({ supportedVersions = versions_list(),
      capabilities = { tools = { listChanged = false } },
      instructions = instructions(ctx) }))
  end

  if method:sub(1, 14) == "notifications/" then
    if method == "notifications/initialized" then ctx.legacy_ready = true end
    if method == "notifications/cancelled" and ctx.code_mode then
      local p = type(msg.params) == "table" and msg.params or {}
      pcall(require("mcpcode").cancel_request, ctx, p.requestId, p.reason)
    end
    return nil
  end
  if is_note then return nil end

  local era, meta = era_of(msg)
  if era == "modern" then
    if proto == "legacy" then return fail(id, E_METHOD, "method not found") end
    local v = meta[META_PROTO]
    local okv = false
    for _, s in ipairs(M.SUPPORTED_MODERN) do if s == v then okv = true end end
    if not okv then
      return fail(id, E_BAD_VERSION, "Unsupported protocol version",
        { supported = versions_list(), requested = v })
    end
    if meta[META_CLIENT_CAPS] == nil then
      return fail(id, E_PARAMS, "request is missing required _meta fields")
    end
  elseif proto == "modern" then
    return fail(id, E_PARAMS, "request is missing required _meta fields")
  end
  local wrap = era == "modern" and modern_result or function(r) return r end

  if method == "ping" then return reply(id, wrap({})) end
  if method == "tools/list" then
    return reply(id, wrap({ tools = arr(M.list_tools(ctx)) }))
  end
  if method == "tools/call" then
    local p = type(msg.params) == "table" and msg.params or {}
    local token = type(p._meta) == "table" and p._meta.progressToken or nil
    local progress = 0
    local function note(message)
      if not (notify and token ~= nil) then return end
      progress = progress + 1
      pcall(notify, { jsonrpc = "2.0", method = "notifications/progress",
                      params = { progressToken = token, progress = progress,
                                 message = message and tostring(message):sub(1, 200) or nil } })
    end
    local res, err = M.call_tool(ctx, p.name, p.arguments, note, id)
    if not res then return fail(id, err.code, err.message) end
    return reply(id, wrap(res))
  end
  return fail(id, E_METHOD, "method not found")
end

-- Parse one line and dispatch it. -> reply table | nil
function M.handle_line(line, ctx, notify)
  if line == nil or line:match("^%s*$") then return nil end
  local ok, msg = pcall(json.decode, line)
  if not ok or type(msg) ~= "table" then return fail(nil, E_PARSE, "parse error") end
  local okd, r = pcall(M.dispatch, msg, ctx, notify)
  if not okd then return fail(msg.id, E_INTERNAL, "internal error: " .. tostring(r):sub(1, 300)) end
  return r
end

local USAGE = [==[usage: boggart mcp [--protocol auto|legacy|modern] [--allow name[,name...]] [--timeout SECONDS]
                   [--profile default|code] [--code-mode] [--pane [--spare]]

Serve boggart's tools over MCP on stdin/stdout (newline-delimited JSON-RPC).
Read-only tools are offered by default; --allow (repeatable, `*` wildcards) or
the kv key config.mcp_serve.allow adds more. A listed tool still runs through
the permission gate with nobody to ask: gated tools (write, edit, bash, ...)
follow BOGGART_HEADLESS_POLICY and BOGGART_PERM_MODE, so with neither set they
are refused and the result says so. boggart_run (run a whole agent turn) and
boggart_approve are opt-in the same way.

--profile code (or --code-mode) lists exec, wait, cancel, end_task and
show_required_actions instead: the client sends a Lua program that calls
boggart's tools (tools.call) and follows the run by its run_id. Runs keep
going between calls; notifications/cancelled on an exec cancels its run.
`boggart serve` offers the same surface on POST /mcp/code.

--pane, with code mode, uses the boggart serve whose terminal pane this runs
in: its runs, its approval inbox, in this directory. Outside a pane it changes
nothing. With --spare too it lists no tools to a client that serve started with
code mode registered already (the Claude Code plugin's entry beside the pane's).

  claude mcp add boggart -- boggart mcp
]==]

-- Parse `boggart mcp` arguments. -> opts | nil, err (usage error) | "help"
function M.parse_args(args)
  local o = { allow = {}, protocol = "auto" }
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then return "help"
    elseif a == "--protocol" then
      local v = args[i + 1]
      if v ~= "auto" and v ~= "legacy" and v ~= "modern" then
        return nil, "--protocol must be auto, legacy or modern"
      end
      o.protocol = v; i = i + 1
    elseif a:match("^%-%-protocol=") then
      local v = a:match("=(.*)$")
      if v ~= "auto" and v ~= "legacy" and v ~= "modern" then
        return nil, "--protocol must be auto, legacy or modern"
      end
      o.protocol = v
    elseif a == "--allow" then
      if not args[i + 1] then return nil, "--allow needs a tool name" end
      o.allow[#o.allow + 1] = args[i + 1]; i = i + 1
    elseif a:match("^%-%-allow=") then
      o.allow[#o.allow + 1] = a:match("=(.*)$")
    elseif a == "--pane" then
      o.pane = true
    elseif a == "--spare" then
      o.spare = true
    elseif a == "--code-mode" then
      M.apply_profile(o, "code")
    elseif a == "--profile" or a:match("^%-%-profile=") then
      local v = a == "--profile" and args[i + 1] or a:match("=(.*)$")
      if a == "--profile" then i = i + 1 end
      local okp, perr = M.apply_profile(o, v)
      if not okp then return nil, perr end
    elseif a == "--timeout" then
      local n = tonumber(args[i + 1])
      if not n or n <= 0 then return nil, "--timeout needs a positive number of seconds" end
      o.deadline_s = n; i = i + 1
    else
      return nil, "unknown argument: " .. tostring(a)
    end
    i = i + 1
  end
  if o.pane and not o.code_mode then return nil, "--pane goes with --code-mode" end
  if o.spare and not o.pane then return nil, "--spare goes with --pane" end
  return o
end

-- `boggart mcp`: serve until stdin closes. -> exit code
function M.stdio_main(args)
  local o, err = M.parse_args(args or {})
  if o == "help" then io.stderr:write(USAGE); return 0 end
  if not o then io.stderr:write("boggart mcp: ", err, "\n", USAGE); return 2 end
  local out = io.stdout
  local function send(obj)
    out:write(json.encode(obj), "\n")
    out:flush()
  end
  if o.pane then
    local P = require("mcppane")
    local conn, why = P.open(o.spare)
    if conn and conn.registered then
      o.code_mode, o.profile, o.none = nil, "none", true
    elseif conn then
      return require("turnevents").with_protocol_stdout(function()
        P.relay(conn, function(line) out:write(line, "\n"); out:flush() end)
        P.close(conn)
        return 0
      end)
    end
    if not conn and P.env() then io.stderr:write("boggart mcp: running programs here, not on this pane's server: ", why, "\n") end
  end
  local ctx = M.context(o)
  -- a worker booting while the client says hello, so the first exec does not
  -- wait for one (lua/execpool.lua)
  if ctx.code_mode then require("mcpcode").prewarm() end
  return require("turnevents").with_protocol_stdout(function()
    if not M.serve_loop(ctx, send) then
      -- stdin is a file (a script, a test): nothing arrives later, so a
      -- blocking read loses nothing
      while true do
        local line = io.stdin:read("l")
        if line == nil then break end
        local r = M.handle_line(line, ctx, send)
        if r ~= nil then send(r) end
      end
    end
    if ctx.code_mode then require("mcpcode").shutdown(ctx) end
    return 0
  end)
end

-- Is this line a notifications/cancelled? Cheap test first: most lines are not.
local function cancel_note(line)
  if not line:find("notifications/cancelled", 1, true) then return nil end
  local ok, msg = pcall(json.decode, line)
  if ok and type(msg) == "table" and msg.method == "notifications/cancelled" and msg.id == nil then return msg end
end

-- Serve stdin from the event loop: lines are read by a uv handle and queued,
-- and between messages the scheduler turns, so code-mode runs go on while
-- the client is quiet (BBONE-124). A notifications/cancelled is acted on as
-- it arrives, even while an exec or wait is holding its reply (BBONE-125);
-- every other message is handled in order. -> false when stdin is not a pipe
-- or terminal (the caller reads it with a blocking loop instead).
function M.serve_loop(ctx, send, fd)
  local uv = require("uv")
  fd = fd or 0
  local kind = uv.guess_handle(fd)
  if kind ~= "pipe" and kind ~= "tty" then return false end
  local h = kind == "tty" and uv.new_tty(fd, true) or uv.new_pipe(false)
  if kind ~= "tty" then
    local okp, e = pcall(h.open, h, fd)
    if not okp or e == nil then pcall(h.close, h); return false end
  end
  local queue, buf, eof = {}, "", false
  local function take(line)
    line = line:gsub("\r$", "")
    local note = cancel_note(line)
    if note then pcall(M.dispatch, note, ctx, send) else queue[#queue + 1] = line end
  end
  h:read_start(function(err, data)
    if err or not data then
      eof = true
      pcall(h.read_stop, h)
      if buf ~= "" then take(buf); buf = "" end
      return
    end
    buf = buf .. data
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then break end
      take(buf:sub(1, nl - 1))
      buf = buf:sub(nl + 1)
    end
  end)
  bog.sched = bog.sched or require("sched")
  local code = ctx.code_mode and require("mcpcode") or nil
  local wake = uv.new_timer()
  while true do
    if #queue > 0 then
      local r = M.handle_line(table.remove(queue, 1), ctx, send)
      if r ~= nil then send(r) end
    elseif eof then
      break
    else
      -- Nothing to answer: let running work go on until a line arrives or
      -- the next run deadline, which the wake timer turns into an event.
      local next_ms = code and code.poll(ctx)
      if next_ms then wake:start(math.floor(next_ms) + 1, 0, function() end) end
      local stepped = false
      if #bog.sched.actors > 0 then
        if type(bog.activate_agents) == "function" then pcall(bog.activate_agents) end
        local okst, more = pcall(bog.sched.step, true)
        stepped = okst and more
      end
      -- No actor can move (none, or all wedged): sleep until stdin or the timer.
      if not stepped and #queue == 0 and not eof then uv.run("once") end
      pcall(wake.stop, wake)
    end
  end
  pcall(wake.close, wake)
  pcall(h.close, h)
  return true
end

return M
