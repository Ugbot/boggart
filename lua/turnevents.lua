-- turnevents.lua -- one turn as a machine-readable record (BTEAM-56).
--
-- `boggart -p ... --output-format json|stream-json` is how another program
-- (Claude Code, Codex, a CI job, `boggart mcp`'s boggart_run) uses boggart as a
-- sub-agent. Text output is for people; this is the contract for programs:
--
--   json          one line on stdout: the result object, and nothing else
--   stream-json   NDJSON on stdout, one object per line:
--                   {type="system", subtype="init", session_id, cwd, model, version, tools}
--                   {type="text_delta", text}
--                   {type="tool_call", name, input}
--                   {type="tool_result", name, ok, preview}
--                   {type="approval_refused", tool, reason}
--                   {type="result", ...}            always the last line
--
-- The result object (stable: fields are added, never renamed or removed):
--
--   type        "result"
--   ok          true when the turn ran to its end with no error
--   answer      the assistant's text for this turn
--   verdict     "done" | "refused" (a gated call was refused) | "error" | "cancelled"
--   stop        the model's last stop reason (end_turn, max_tokens, ...) or null
--   usage       { input, output, cached } tokens this turn
--   session_id  the stored session (`boggart --resume <id>`), or null
--   thread_id   the /threads thread the turn ran on, or null
--   role        the role bundle the session ran as (--role, lua/roles.lua), or null
--   cwd         where the turn ran
--   diff        { files = [paths the turn wrote or edited, and paths whose git
--                 status changed during the turn; a file already dirty before
--                 the turn and left with the same status is not listed] }
--   refused     [ { tool, reason } ] every gated call refused for want of an approver
--   choices     [ { key, label } ] options the answer ends with (choose.detect, the
--               same detector Studio makes clickable), [] when it offers none: a
--               caller can answer with a label instead of parsing prose
--   error       the error message, or null
--   fleet       `boggart swarm` only: { total, ok, failed } agents it spawned
--   exit_code   what the process exits with: 0 ok, 1 failed, 2 bad flags, 3 a
--               gated call was refused (the same as text -p/--headless, BSWARM-30)
--
-- Everything that is not the contract goes to stderr while a structured run is
-- in progress (io.output and print are pointed there), so stdout is only
-- protocol. A refusal is never silent: it is in refused[] and, in stream-json,
-- an approval_refused line at the moment it happened.
local M = {}

M.FORMATS = { text = true, json = true, ["stream-json"] = true }
M.FORMAT_LIST = "text|json|stream-json"

-- The run's output format from --output-format (boggart.output_format) or
-- BOGGART_OUTPUT_FORMAT; a flag beats the variable. -> fmt | nil, err
function M.check_format(flag, getenv)
  local raw = flag
  if raw == nil or raw == "" then raw = getenv and getenv("BOGGART_OUTPUT_FORMAT") or nil end
  if raw == nil or raw == "" then return "text" end
  if M.FORMATS[raw] then return raw end
  return nil, string.format("--output-format: %q is not a format (%s)", tostring(raw), M.FORMAT_LIST)
end

-- The wall clock for a structured run (BTEAM-65). A program that drives
-- boggart as a sub-agent waits on it; a model that never answers must not
-- park that caller for ever, so there is a default and it takes an explicit
-- 0 (or none/off) to wait without one. A flag beats BOGGART_DEADLINE.
-- -> seconds (0 = none) | nil, err
M.DEFAULT_DEADLINE_S = 3600
function M.check_deadline(flag, getenv)
  local raw = flag
  if raw == nil or raw == "" then raw = getenv and getenv("BOGGART_DEADLINE") or nil end
  if raw == nil or raw == "" then return M.DEFAULT_DEADLINE_S end
  local w = tostring(raw):lower()
  if w == "none" or w == "off" then return 0 end
  local n = tonumber(raw)
  if not n or n < 0 or n ~= n or n == math.huge then
    return nil, string.format("--deadline: %q is not a number of seconds (0 = none)", tostring(raw))
  end
  return n
end

-- A list for JSON: an empty one must still encode as [] (json.array).
local function arr(t)
  if #t == 0 then return require("json").array end
  return t
end
M.arr = arr

local function now_ms()
  local ok, uv = pcall(require, "uv")
  if ok and uv and uv.hrtime then return math.floor(uv.hrtime() / 1e6) end
  return math.floor(os.time() * 1000)
end

-- A bounded, single-string preview of a tool result for the stream.
local PREVIEW = 2000
local function preview(s)
  s = tostring(s or "")
  if #s > PREVIEW then return s:sub(1, PREVIEW), true end
  return s, false
end

-- Shell quoting, not Lua's %q: inside double quotes the shell still expands
-- $(...) and backticks, and the working directory's name is not ours to trust.
local function shq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
M.shq = shq

-- git's status lines under `cwd` as { [path] = "XY" }, capped, or nil when it is
-- not a work tree. Bounded: a 10 s deadline, porcelain only, at most
-- STATUS_PATHS paths; capped is true when there were more.
-- git.read runs none of the commands git's config names: reporting what a turn
-- changed must not start one.
M.STATUS_PATHS = 500
local function git_status(cwd)
  if type(git) ~= "table" or cwd == nil then return nil end
  local ok, out, code = pcall(git.read, cwd, { "status", "--porcelain=v1", "--untracked-files=all" }, { timeout_s = 10 })
  if not ok or type(out) ~= "string" or code ~= 0 then return nil end
  local st, n = {}, 0
  for line in out:gmatch("[^\n]+") do
    if n >= M.STATUS_PATHS then return st, true end
    local p = line:sub(4)
    local to = p:match(" %-> (.+)$")
    st[to or p] = line:sub(1, 2)
    n = n + 1
  end
  return st, false
end
M.git_status = git_status

-- A collector for one turn. `on_line(obj)` receives each stream object as it
-- happens (stream-json writes it; json and MCP ignore or forward it).
function M.collector(o)
  o = o or {}
  local c = {
    answer = {}, refused = {}, files = {}, seen_file = {}, calls = 0,
    on_line = o.on_line or function() end, t0 = now_ms(),
  }
  function c.emit(obj) pcall(c.on_line, obj) end
  function c.system(info)
    local obj = { type = "system", subtype = "init" }
    for k, v in pairs(info or {}) do obj[k] = v end
    c.emit(obj)
  end
  function c.text(chunk)
    if chunk == nil or chunk == "" then return end
    c.answer[#c.answer + 1] = chunk
    c.emit({ type = "text_delta", text = chunk })
  end
  function c.tool_call(name, input)
    c.calls = c.calls + 1
    c.emit({ type = "tool_call", name = name, input = type(input) == "table" and input or {} })
  end
  function c.tool_result(name, ok, content)
    local p, cut = preview(content)
    c.emit({ type = "tool_result", name = name, ok = ok and true or false, preview = p,
             truncated = cut or nil })
  end
  function c.refuse(tool, reason)
    local r = { tool = tostring(tool), reason = tostring(reason or "refused") }
    c.refused[#c.refused + 1] = r
    c.emit({ type = "approval_refused", tool = r.tool, reason = r.reason })
  end
  function c.file(path)
    if type(path) ~= "string" or path == "" or c.seen_file[path] then return end
    c.seen_file[path] = true
    c.files[#c.files + 1] = path
  end
  -- The result object. f: { ok, stop, error, usage, session_id, thread_id, cwd,
  -- role, cancelled, exit_code, fleet }.
  function c.finish(f)
    f = f or {}
    local json = require("json")
    -- git's view counts only when a turn ran and its status changed during
    -- it: a file dirty before the turn is not the turn's change, unless the
    -- turn made it clean. Two lists cut at the cap may differ by paths the turn
    -- never touched, so they are not compared and the result says so.
    local truncated = c.git_capped == true
    if c.git_before and f.cwd then
      local after, capped = git_status(f.cwd)
      truncated = truncated or capped == true
      local changed = {}
      if after and not truncated then
        for p, xy in pairs(after) do
          if c.git_before[p] ~= xy then changed[#changed + 1] = p end
        end
        for p in pairs(c.git_before) do
          if after[p] == nil then changed[#changed + 1] = p end
        end
      end
      table.sort(changed)
      for _, p in ipairs(changed) do c.file(p) end
    end
    local verdict = "done"
    if f.cancelled then verdict = "cancelled"
    elseif f.error ~= nil then verdict = "error"
    elseif #c.refused > 0 then verdict = "refused" end
    local refused = {}
    for i, r in ipairs(c.refused) do refused[i] = r end
    local files = {}
    for i, p in ipairs(c.files) do files[i] = p end
    local choices = {}
    local okc, choose = pcall(require, "choose")
    local found = okc and choose.detect(table.concat(c.answer)) or nil
    for i, o in ipairs(found and found.options or {}) do
      choices[i] = { key = o.key or json.null, label = o.label }
    end
    local res = {
      type = "result",
      choices = arr(choices),
      ok = f.ok and f.error == nil and not f.cancelled or false,
      answer = table.concat(c.answer),
      verdict = verdict,
      stop = f.stop or json.null,
      usage = f.usage or { input = 0, output = 0, cached = 0 },
      session_id = f.session_id or json.null,
      thread_id = f.thread_id or json.null,
      role = f.role or json.null,
      cwd = f.cwd or json.null,
      diff = { files = arr(files), truncated = truncated },
      refused = arr(refused),
      tool_calls = c.calls,
      fleet = f.fleet,
      error = f.error ~= nil and tostring(f.error) or json.null,
      duration_ms = now_ms() - c.t0,
      exit_code = f.exit_code or ((f.ok and f.error == nil and not f.cancelled) and 0 or 1),
    }
    c.result = res
    c.emit(res)
    return res
  end
  return c
end

local function usage_of(S)
  local u = S and S.usage or {}
  return { input = u.input or 0, output = u.output or 0, cached = u.cached or 0 }
end
local function usage_delta(before, after)
  return { input = after.input - before.input, output = after.output - before.output,
           cached = after.cached - before.cached }
end

-- Run one turn on session S with the collector `c`, unattended: nothing is
-- written to stdout, gated tools resolve by the headless policy (no prompts),
-- every refusal lands in c.refused. Must be called outside a running scheduler
-- (a one-shot run, `boggart mcp`). -> result object
--
-- o: { cwd, deadline_s (wall clock for the whole turn; 0/nil = none),
--      thread_id, system_info (extra fields for the init line) }
function M.run(S, text, c, o)
  o = o or {}
  local json = require("json")
  local perm = require("perm")
  local ev = bog.events
  bog.title_session(S, text)
  bog.activate_agents()
  if bog.ensure_session then pcall(bog.ensure_session, S) end
  local myid = S.id or 1
  local cwd = o.cwd or (sys.cwd and sys.cwd()) or os.getenv("PWD") or "."

  local tool_names = {}
  pcall(function()
    -- A role session is offered its role's set, not the registry (BTEAM-69).
    local list
    local role = S.role and require("roles").get(S.role)
    if role then
      local _, allow = require("roles").resolve(role)
      list = bog.tools.schemas_for(allow)
    else
      list = bog.tools.offered(S)
    end
    for _, t in ipairs(list or {}) do tool_names[#tool_names + 1] = t.name end
  end)
  local info = { session_id = S.id or json.null, cwd = cwd, model = S.model,
                 version = bog.version, tools = arr(tool_names), role = S.role or json.null }
  for k, v in pairs(o.system_info or {}) do info[k] = v end
  c.system(info)

  -- Refusals, files written: from the harness's own events, for this session.
  local handles = {}
  local function mine(d) return d == nil or d.session == nil or d.session == S.id end
  handles[#handles + 1] = ev.on("tool:refused", function(_, d)
    if mine(d) then c.refuse(d.name, d.reason) end
  end)
  handles[#handles + 1] = ev.on("file:write", function(_, d) if d then c.file(d.path) end end)
  handles[#handles + 1] = ev.on("file:edit", function(_, d) if d then c.file(d.path) end end)
  local refused_before = #perm.refused
  c.git_before, c.git_capped = git_status(cwd)

  local st = perm.state()
  local opts = perm.turn_opts({}, nil)
  local inner = opts.run_tool
  opts.run_tool = function(name, input)
    local ok, res = pcall(inner, name, input)
    if not ok then c.tool_result(name, false, "Tool error: " .. tostring(res)); error(res, 0) end
    local s = type(res) == "string" and res or tostring(res)
    c.tool_result(name, s:sub(1, 11) ~= "Tool error:", s)
    return res
  end
  opts.on_tool = function(name, input) c.tool_call(name, input) end
  if bog.thread and bog.thread.adopt_session_agent then
    -- Only a session with a role or skills raises here (one is gone): the
    -- result says so and the turn does not run with every tool.
    local okadopt, aerr = pcall(bog.thread.adopt_session_agent, opts, S, text, st)
    if not okadopt then
      for _, h in ipairs(handles) do pcall(ev.off, h) end
      return c.finish({ ok = false, error = tostring(aerr), session_id = S.id, thread_id = o.thread_id,
        cwd = cwd, role = S.role, exit_code = 1 })
    end
  end
  if opts.checkpoint == nil then opts.checkpoint = function() pcall(bog.save_session) end end

  local u0 = usage_of(S)
  local turn_err, stop, finished = nil, nil, false
  local co = coroutine.create(function()
    local ok, _, s = pcall(bog.api.run_on, S, text, function(t) c.text(t) end, opts)
    if not ok then turn_err = _ else stop = s end
    finished = true
  end)
  bog.sched.add(myid, co)

  -- Every wait has a deadline: o.deadline_s bounds the whole turn.
  local uv = require("uv")
  local deadline = tonumber(o.deadline_s) or 0
  local t_end = deadline > 0 and (now_ms() + deadline * 1000) or nil
  local timed_out = false
  -- A timer, not only a check between steps: a step sleeps in the loop until
  -- IO, and a model that never answers is no IO. The timer is that wake-up.
  local timer
  -- The same deadline on the session (lua/limits.lua), for this turn only, so
  -- every agent the turn spawns inherits what is left of it rather than being
  -- cut off mid-flight by the kill below.
  local limits = require("limits")
  local prev_deadline = S.deadline_at
  local _deadline <close> = setmetatable({}, { __close = function() S.deadline_at = prev_deadline end })
  if t_end then
    S.deadline_at = limits.deadline_for(deadline, S)
    timer = uv.new_timer()
    timer:start(deadline * 1000, 0, function() timed_out = not finished end)
  end
  local ok = pcall(bog.sched.run, {
    should_stop = function()
      uv.run("nowait")
      if t_end and not finished and now_ms() > t_end then timed_out = true end
      return timed_out
    end,
  })
  if timer then pcall(function() timer:stop(); timer:close() end) end
  -- the turn may have stopped itself at the session deadline a moment before
  -- the timer: still a timeout, never an ok answer
  if stop == "deadline" then timed_out = true end
  if timed_out then
    if bog.supervisor then pcall(bog.supervisor.kill_all)
    else for _, a in ipairs(bog.sched.actors) do pcall(bog.sched.kill, a.id) end end
    -- a child on another machine is told to stop before this process exits
    if package.loaded.machines then pcall(package.loaded.machines.flush, 3000) end
    pcall(bog.api.repair_history, S)
    turn_err = string.format("timed out after %ds", deadline)
  elseif not ok and turn_err == nil then
    turn_err = "scheduler error"
  end
  for _, h in ipairs(handles) do pcall(ev.off, h) end
  -- Inbox-policy refusals outside serve are noted by perm, not as tool errors
  -- the model saw with a permission_error marker in every case: report any the
  -- events did not already carry.
  for i = refused_before + 1, #perm.refused do
    local name, dup = perm.refused[i], false
    for _, r in ipairs(c.refused) do if r.tool == name then dup = true; break end end
    if not dup then c.refuse(name, "needed approval and only `boggart serve` has an approval inbox") end
  end
  if bog.thread and bog.thread.session_finished then
    pcall(bog.thread.session_finished, S, turn_err and "error" or "done")
  end
  pcall(bog.save_session)

  local err_text = turn_err
  if type(turn_err) == "table" and turn_err.boggart_error then err_text = tostring(turn_err) end
  -- cut off by a limit: it did not run to its end, whatever it answered
  if err_text == nil and limits.CUT[stop] then err_text = "the turn was stopped by its limit: " .. stop end
  local exit_code = 0
  if err_text ~= nil then exit_code = 1
  elseif #c.refused > 0 then exit_code = 3 end
  return c.finish({
    ok = err_text == nil, stop = stop, error = err_text,
    usage = usage_delta(u0, usage_of(S)),
    session_id = S.id, thread_id = o.thread_id, cwd = cwd, role = S.role,
    exit_code = exit_code,
  })
end

-- While fn runs, stdout belongs to `out` alone: io.write and print go to
-- stderr, so a tool or a log line cannot corrupt the protocol stream.
function M.with_protocol_stdout(fn)
  local out = io.stdout
  local prev_out = io.output()
  local prev_print = print
  io.output(io.stderr)
  rawset(_G, "print", function(...)
    local n = select("#", ...)
    local parts = {}
    for i = 1, n do parts[i] = tostring((select(i, ...))) end
    io.stderr:write(table.concat(parts, "\t"), "\n")
  end)
  local res = table.pack(pcall(fn, out))
  io.output(prev_out)
  rawset(_G, "print", prev_print)
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

-- One line of protocol on `out`.
function M.write_line(out, obj)
  local json = require("json")
  out:write(json.encode(obj), "\n")
  out:flush()
end

-- The -p / --headless driver for json and stream-json. deadline_s bounds the
-- turn (check_deadline; 0 = none). -> exit code
function M.headless_main(fmt, text, deadline_s)
  return M.with_protocol_stdout(function(out)
    local c = M.collector({ on_line = function(obj)
      if fmt == "stream-json" then M.write_line(out, obj) end
    end })
    local res
    if text == nil or text == "" then
      res = c.finish({ ok = false, error = "no prompt (pass -p <text>, or the task on stdin with --headless)",
                       cwd = (sys.cwd and sys.cwd()) or os.getenv("PWD"), exit_code = 2 })
    else
      local okr, r = pcall(M.run, bog.active_session(), text, c, { deadline_s = deadline_s })
      res = okr and r or c.finish({ ok = false, error = tostring(r),
                                    cwd = (sys.cwd and sys.cwd()) or os.getenv("PWD"), exit_code = 1 })
    end
    if fmt == "json" then M.write_line(out, res) end
    return res.exit_code
  end)
end

-- A run that failed before a turn could start (the harness or the store would
-- not open) still owes a json caller one result object.
function M.early_failure(fmt, err, code)
  if fmt ~= "json" and fmt ~= "stream-json" then return end
  local c = M.collector({})
  local res = c.finish({ ok = false, error = tostring(err), cwd = os.getenv("PWD"), exit_code = code or 1 })
  M.write_line(io.stdout, res)
end

return M
