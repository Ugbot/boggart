-- connect.lua -- `boggart connect <url|socket> <verb>`: drive a running serve
-- (BTEAM-21). One boggart drives another this way, and so can a person.
--
--   boggart connect http://127.0.0.1:PORT health
--   boggart connect /path/to/serve.sock prompt "fix the test"
--   boggart connect URL --output-format json prompt -        (text on stdin)
--
-- Verbs: health, sessions [--limit N], transcript <session id>, prompt
-- <text|-> [--sid N] [--timeout S], model [ID], events [--count N]
-- [--timeout S], hook <name> [json].
--
-- The token: --token-file PATH, else BOGGART_SERVE_TOKEN_FILE, else
-- BOGGART_SERVE_TOKEN, else (loopback URL only) the token file the serve on
-- that port wrote under $BOGGART_HOME/serve -- the same rule as `boggart
-- thread` (BMUX-228): a token file is never sent to a host that is not the
-- listener that wrote it, else the one `connect --pair` kept for that exact
-- host and port (BMUX-316). A socket needs no token. --token T still works but
-- puts the bearer in argv, where `ps` shows it to every local user, so it
-- warns (BTEAM-65); a file or the environment does not.
--
-- Output: text for people; --output-format json prints one object per verb
-- (prompt prints the -p result object shape, lua/turnevents.lua). Exit codes:
-- 0 ok, 1 failed (an error, a refused token: "unauthorized", an unreachable
-- serve, a turn that failed), 2 usage. Every request has a deadline; prompt
-- waits --timeout seconds (default 600) for its turn.
local json = require("json")
local M = {}

M.USAGE = [==[usage: boggart connect <url|socket|machine> [--token-file PATH] [--output-format text|json] <verb> [args]
       boggart connect --pair <link>
       boggart connect machines [recover]

token: --token-file PATH, BOGGART_SERVE_TOKEN_FILE, BOGGART_SERVE_TOKEN, the
serve's own token file (loopback), or the one --pair kept for that URL.
--token T works but is visible in ps.

--pair redeems a one-use link from `boggart serve pair` on the other machine
and keeps its token, in a file only you can read, for later calls to that URL.

verbs:
  health                     the serve's version, model and fleet size
  sessions [--limit N]       recent sessions
  transcript <id>            a session's messages
  prompt <text|-> [--sid N] [--timeout S]
                             run a turn on the serve and print its answer
  model [ID]                 the serve's model, or set it
  events [--count N] [--timeout S]
                             follow the serve's event stream (one JSON line
                             each) until N events, S seconds, or interrupted
  hook <name> [json]         deliver an event as hook:<name>

machine: a name from "machines" in config.json (docs/machines.md). `connect
machines` lists them with their state and what their children left behind;
`connect machines recover` fetches that work as branches here.
]==]

local function out(s) io.stdout:write(s); io.stdout:flush() end
local function errw(s) io.stderr:write(s); io.stderr:flush() end

-- -> opts, positional | nil, err
function M.parse(args)
  local o, pos = { format = "text" }, {}
  local i = 1
  local function val(name)
    local v = args[i + 1]
    if v == nil then error({ usage = name .. " needs a value" }) end
    i = i + 1
    return v
  end
  local ok, e = pcall(function()
    while i <= #args do
      local a = args[i]
      if a == "--token" then o.token = val(a); o.token_on_argv = true
      elseif a == "--pair" then o.pair = val(a)
      elseif a == "--token-file" then o.token_file = val(a)
      elseif a == "--output-format" then o.format = val(a)
      elseif a == "--json" then o.format = "json"
      elseif a == "--sid" then o.sid = val(a)
      elseif a == "--limit" then o.limit = val(a)
      elseif a == "--count" then o.count = val(a)
      elseif a == "--timeout" then o.timeout = val(a)
      elseif a == "--help" or a == "-h" then o.help = true
      else pos[#pos + 1] = a end
      i = i + 1
    end
  end)
  if not ok then return nil, type(e) == "table" and e.usage or tostring(e) end
  if o.format ~= "text" and o.format ~= "json" then
    return nil, "--output-format must be text or json"
  end
  for _, k in ipairs({ "limit", "count", "timeout", "sid" }) do
    if o[k] ~= nil then
      local n = tonumber(o[k])
      if not n or n < 0 then return nil, "--" .. k .. " needs a number" end
      o[k] = n
    end
  end
  return o, pos
end

local function read_token(path)
  local f = io.open(path, "r")
  if not f then return nil, "cannot read the token file " .. path end
  local t = f:read("l"); f:close()
  t = t and t:match("^%s*(%S+)%s*$")
  if not t then return nil, "the token file " .. path .. " holds no token" end
  return t
end

-- -> token | nil (none given), or nil, err for a named file that fails. A
-- file someone named is never skipped in favour of a weaker source: a typo
-- in the path should say so, not quietly try another token.
function M.explicit_token(o)
  if o.token and o.token ~= "" then return o.token end
  local path = o.token_file
  if not path or path == "" then path = os.getenv("BOGGART_SERVE_TOKEN_FILE") end
  if path and path ~= "" then return read_token(path) end
  local env = os.getenv("BOGGART_SERVE_TOKEN")
  if env and env ~= "" then return env end
  return nil
end

-- The connection: a socket path, or a URL with its token.
local function open(target, o)
  local T = require("threadcli")
  if target:sub(1, 1) == "/" or target:sub(1, 2) == "./" then
    if target:sub(1, 1) ~= "/" then target = require("uv").cwd() .. "/" .. target:sub(3) end
    if #target > 91 then return nil, "socket path too long (91 bytes at most)" end
    return T.new_conn({ socket = target, where = target })
  end
  local host, port = T.parse_url(target)
  if not host then
    -- a machine from config.json, with the token file it names there
    local machines = require("machines")
    local m = machines.load()[target]
    if m then return machines.open(m) end
    return nil, "the target must be a socket path, http://127.0.0.1:PORT or the name of a machine in config.json"
  end
  local token, terr = M.explicit_token(o)
  if terr then return nil, terr end
  if not token then token = T.url_token(host, port) end
  return T.new_conn({ tcp = { host = host, port = port }, token = token, where = target })
end

local function fail(o, msg, code)
  if o.format == "json" then out(json.encode({ ok = false, error = msg, code = code }) .. "\n")
  else errw("boggart connect: " .. msg .. "\n") end
  return 1
end

-- GET/POST with the status mapped to an exit: -> body | nil, exit code
local function call(ctx, method, path, body, timeout_ms)
  local status, dec = ctx.conn:call(method, path, body, timeout_ms or 15000)
  if not status then
    return nil, fail(ctx.o, "cannot reach " .. tostring(ctx.conn.where) .. ": "
      .. tostring(type(dec) == "table" and dec.message or dec), "unreachable")
  end
  if status == 401 then return nil, fail(ctx.o, "unauthorized: the serve refused the token", "unauthorized") end
  if status < 200 or status >= 300 then
    return nil, fail(ctx.o, tostring(type(dec) == "table" and dec.error or ("HTTP " .. status)), "http_" .. status)
  end
  return dec
end

local function emit(ctx, body, text)
  if ctx.o.format == "json" then out(json.encode(body) .. "\n") else out(text .. "\n") end
  return 0
end

-- An MCP tools/call over the serve's /mcp (the read-only boggart_* tools).
local function mcp_tool(ctx, name, args)
  local b, code = call(ctx, "POST", "/mcp", { jsonrpc = "2.0", id = 1, method = "tools/call",
    params = { name = name, arguments = args } })
  if not b then return nil, code end
  if b.error then return nil, fail(ctx.o, tostring(b.error.message), "mcp") end
  local r = b.result or {}
  if r.isError then
    local t = r.content and r.content[1] and r.content[1].text or "tool error"
    return nil, fail(ctx.o, tostring(t), "tool_error")
  end
  return r.structuredContent or {}
end

local V = {}

function V.health(ctx)
  local b, code = call(ctx, "GET", "/health")
  if not b then return code end
  local m = call(ctx, "GET", "/model")
  if m then b.model = m.model end
  return emit(ctx, b, string.format("boggart %s  model %s  agents %s", tostring(b.version),
    tostring(b.model or "?"), tostring(b.agents or 0)))
end

function V.sessions(ctx)
  local b, code = call(ctx, "GET", "/sessions?limit=" .. math.floor(ctx.o.limit or 20))
  if not b then return code end
  local lines = {}
  for _, s in ipairs(b.sessions or {}) do
    lines[#lines + 1] = string.format("%6s  %-24s  %s", tostring(s.id), tostring(s.model or ""),
      tostring(s.title ~= json.null and s.title or ""))
  end
  return emit(ctx, b, #lines > 0 and table.concat(lines, "\n") or "(no sessions)")
end

function V.transcript(ctx, pos)
  local id = tonumber(pos[1])
  if not id then errw("boggart connect: transcript needs a session id\n"); return 2 end
  local r, code = mcp_tool(ctx, "boggart_transcript", { session_id = id, limit = 500 })
  if not r then return code end
  local lines = { string.format("session %d  model %s", id, tostring(r.model)) }
  for _, m in ipairs(r.messages or {}) do lines[#lines + 1] = tostring(m.role) .. ": " .. tostring(m.text) end
  return emit(ctx, r, table.concat(lines, "\n"))
end

function V.model(ctx, pos)
  if pos[1] then
    local b, code = call(ctx, "POST", "/model", { model = pos[1] })
    if not b then return code end
    return emit(ctx, b, "model " .. tostring(b.model))
  end
  local b, code = call(ctx, "GET", "/model")
  if not b then return code end
  return emit(ctx, b, tostring(b.model))
end

function V.hook(ctx, pos)
  local name = pos[1]
  if not name or not name:match("^[%w_%-%.]+$") then errw("boggart connect: hook needs a name\n"); return 2 end
  local body = {}
  if pos[2] then
    local ok, t = pcall(json.decode, pos[2])
    if not ok or type(t) ~= "table" then errw("boggart connect: the hook body must be a JSON object\n"); return 2 end
    body = t
  end
  local b, code = call(ctx, "POST", "/hooks/" .. name, body)
  if not b then return code end
  return emit(ctx, b, "delivered " .. tostring(b.delivered))
end

-- Open the event stream and call on_event(name, data) for each frame until it
-- returns true, the deadline passes or the stream ends. -> "done"|"timeout"|"closed", why
local function tail(ctx, on_event, deadline_s, started, check)
  local proc = require("proc")
  local state, why = nil, nil
  local op = ctx.conn:stream("/events", function(name, dec)
    if state then return end
    local d = type(dec) == "table" and dec.data or dec
    if on_event(type(dec) == "table" and dec.event or name, d, dec) then state = "done" end
  end, function(w) if not state then state, why = "closed", w end end)
  if not op then return "closed", why end
  if started then started() end
  local t0 = os.time()
  while not state do
    if check and check() then state = "done" end
    if not state and deadline_s and deadline_s > 0 and os.time() - t0 >= deadline_s then state = "timeout" end
    if not state then proc.sleep(0.05) end
  end
  pcall(function() op:close() end)
  return state, why
end

function V.events(ctx)
  local n, max = 0, ctx.o.count
  local state = tail(ctx, function(_, _, raw)
    out(json.encode(raw) .. "\n")
    n = n + 1
    return max ~= nil and n >= max
  end, ctx.o.timeout)
  if state == "closed" and (max == nil or n < max) then return fail(ctx.o, "the event stream closed", "closed") end
  return 0
end

function V.prompt(ctx, pos)
  local text = pos[1]
  if text == "-" then text = io.read("a") end
  if type(text) ~= "string" or text:match("^%s*$") then errw("boggart connect: prompt needs text\n"); return 2 end
  local deadline = ctx.o.timeout or 600
  local job, item, done, posted_err
  local t0 = os.time()
  -- serve:done may come before POST /prompt has answered with the job id:
  -- every done is kept by id and matched once the id is known.
  -- A prompt queued behind an older one (`item`) has no job until the turn
  -- that sends it starts and names it.
  local seen, jobs = {}, {}
  local state = tail(ctx, function(name, d)
    if name == "serve:done" and type(d) == "table" and d.id ~= nil then seen[d.id] = d end
    if name == "thread:turn_start" and type(d) == "table" and type(d.turn) == "table" and d.turn.item then
      jobs[tostring(d.thread_id) .. " " .. tostring(d.turn.item)] = d.turn.id
    end
    return false
  end, deadline, function()
    local body = { text = text }
    if ctx.o.sid then body.sid = math.floor(ctx.o.sid) end
    local b, code = call(ctx, "POST", "/prompt", body)
    if not b then posted_err = code; return end
    job = b.id
    if type(b.item) == "table" then item = tostring(b.thread_id) .. " " .. tostring(b.item.id) end
  end, function()
    job = job or (item and jobs[item])
    if job and seen[job] then done = seen[job]; return true end
    return posted_err ~= nil
  end)
  if posted_err then return posted_err end
  local res = {
    type = "result", ok = done ~= nil and done.ok == true, answer = done and done.text or "",
    verdict = done == nil and "error" or (done.cancelled and "cancelled" or (done.ok and "done" or "error")),
    stop = json.null, usage = json.null,
    session_id = ctx.o.sid and math.floor(ctx.o.sid) or json.null,
    thread_id = done and done.thread_id or json.null, cwd = json.null,
    diff = { files = json.array }, refused = json.array,
    job_id = job or json.null,
    error = done == nil and (state == "timeout" and ("timed out after " .. deadline .. "s") or "the event stream closed")
      or (done.ok and json.null or tostring(done.result)),
    duration_ms = (os.time() - t0) * 1000,
  }
  res.exit_code = res.ok and 0 or 1
  if ctx.o.format == "json" then out(json.encode(res) .. "\n")
  elseif res.ok then out(res.answer .. "\n")
  else errw("boggart connect: " .. tostring(res.error) .. "\n") end
  return res.exit_code
end

-- `connect machines [recover]`: the machines in config.json, and the work their
-- children left there when the side that followed them went away (lua/machines.lua)
local function machines_cmd(o, verb)
  local machines = require("machines")
  if verb == "recover" then
    local rows, failed = machines.recover(), 0
    for _, r in ipairs(rows) do
      if r.why then failed = failed + 1 end
      if o.format == "json" then out(json.encode(r) .. "\n")
      elseif r.why then out(string.format("%s: agent %s (%s): %s\n", r.machine, tostring(r.id), tostring(r.name), r.why))
      else
        out(string.format("%s: agent %s (%s): %s\n", r.machine, tostring(r.id), tostring(r.name),
          r.branch and ("its changes are on branch " .. r.branch .. ":" .. tostring(r.stat)) or "it changed no files"))
      end
    end
    if #rows == 0 and o.format ~= "json" then out("nothing to recover\n") end
    return failed == 0 and 0 or 1
  end
  local rows, bad = machines.status()
  local left = machines.leftovers()
  local code = #bad == 0 and 0 or 1
  if o.format == "json" then
    out(json.encode({ machines = #rows > 0 and rows or json.array, errors = #bad > 0 and bad or json.array,
      left = #left > 0 and left or json.array }) .. "\n")
    return code
  end
  for _, r in ipairs(rows) do
    local n = 0
    for _ in pairs(r.repos) do n = n + 1 end
    out(string.format("%-16s %-12s %s  %d %s%s\n", r.name, r.state, r.where, n, n == 1 and "repository" or "repositories",
      r.why and ("  (" .. r.why .. ")") or r.version and ("  " .. r.version) or ""))
  end
  if #rows == 0 and #bad == 0 then out("no machines: add them to config.json (docs/machines.md)\n") end
  for _, l in ipairs(left) do
    out(string.format("left on %s: %s, agent %s (%s); `boggart connect machines recover` fetches it\n", l.machine, l.thread,
      tostring(l.id), tostring(l.name)))
  end
  for _, why in ipairs(bad) do errw("boggart connect: config.json machines: " .. why .. "\n") end
  return code
end

-- `connect --pair http://host:port/#pair=<code>` (BMUX-316): the code buys a
-- token once, so the file it goes to is made (0600, in a 0700 directory)
-- before the code is spent, and replaces an older one only when it is whole.
local function pair(ctx, host, port)
  local uv = require("uv")
  local path = require("threadcli").paired_token_path(host, port)
  if not path then return fail(ctx.o, "there is no data directory to keep the token in", "no_store") end
  local dir = path:match("^(.*)/")
  pcall(sys.mkdir_p, dir)
  pcall(sys.chmod, dir, 448)            -- 0700
  local tmp = path .. ".tmp." .. uv.os_getpid()
  os.remove(tmp)
  local fd, why = uv.fs_open(tmp, "wx", 384)     -- 0600
  if not fd then return fail(ctx.o, "cannot keep a token there: " .. tostring(why), "no_store") end
  local status, b = ctx.conn:call("POST", "/pair", {}, 15000)
  local tok = status == 201 and type(b) == "table" and b.token
  local function stop(msg, code)
    pcall(uv.fs_close, fd); os.remove(tmp)
    return fail(ctx.o, msg, code)
  end
  if not status then
    return stop("cannot reach " .. ctx.conn.where .. ": " .. tostring(type(b) == "table" and b.message or b), "unreachable")
  elseif status == 401 or status == 410 then
    return stop("the pairing code was refused: used, expired or revoked. Make another with `boggart serve pair`", "unauthorized")
  elseif type(tok) ~= "string" or #tok > 512 or not tok:match("^[%w_%-%.]+$") then
    return stop("the serve did not answer with a token (HTTP " .. tostring(status) .. ")", "http_" .. tostring(status))
  end
  local n, werr = uv.fs_write(fd, tok .. "\n")
  if n ~= #tok + 1 then return stop("the token could not be written: " .. tostring(werr), "no_store") end
  uv.fs_close(fd)
  local okr, rerr = os.rename(tmp, path)
  if not okr then os.remove(tmp); return fail(ctx.o, "the token could not be kept: " .. tostring(rerr), "no_store") end
  local scope = (b.scope == "read" or b.scope == "write") and b.scope or "?"
  return emit(ctx, { ok = true, url = ctx.conn.where, scope = scope, token_file = path },
    "paired with " .. ctx.conn.where .. " (" .. scope .. " scope); the token is in " .. path)
end

function M.main(args)
  local o, pos = M.parse(args or {})
  if not o then errw("boggart connect: " .. tostring(pos) .. "\n" .. M.USAGE); return 2 end
  if o.help then out(M.USAGE); return 0 end
  if o.token_on_argv then
    errw("boggart connect: warning: --token is visible to other local users in ps; "
      .. "use --token-file PATH or BOGGART_SERVE_TOKEN\n")
  end
  if o.pair then
    local T = require("threadcli")
    local base, code = o.pair:match("^(http://[^#]*)#pair=([%w_%-]+)$")
    local host, port = T.parse_url(base or "")
    if #pos > 0 or not host then
      errw("boggart connect: --pair takes the link `boggart serve pair` printed: http://HOST:PORT/#pair=CODE\n")
      return 2
    end
    local conn = T.new_conn({ tcp = { host = host, port = port }, token = code, where = (base:gsub("/+$", "")) })
    return M.drive(o, function(ctx) return pair(ctx, host, port) end, conn, nil, pos)
  end
  local target, verb = table.remove(pos, 1), table.remove(pos, 1)
  local fn, conn, why
  if target == "machines" then
    if verb ~= nil and verb ~= "recover" then errw(M.USAGE); return 2 end
    fn, conn = function() return machines_cmd(o, verb) end, {}
  else
    if not target or not verb then errw(M.USAGE); return 2 end
    fn = V[verb]
    if not fn then errw("boggart connect: unknown verb " .. verb .. "\n" .. M.USAGE); return 2 end
    conn, why = open(target, o)
  end
  return M.drive(o, fn, conn, why, pos)
end

function M.drive(o, fn, conn, why, pos)
  if not conn then errw("boggart connect: " .. tostring(why) .. "\n"); return 2 end
  local code = 1
  bog.sched = bog.sched or require("sched")
  local co = coroutine.create(function()
    local ok, e = xpcall(fn, debug.traceback, { o = o, conn = conn }, pos)
    if not ok then errw("boggart connect: " .. tostring(e) .. "\n"); code = 1 else code = e or 0 end
  end)
  bog.sched.add("connect:cli", co)
  bog.sched.run({ should_stop = function() return bog.sched.by_id["connect:cli"] == nil end })
  return code
end

return M
