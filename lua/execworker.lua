-- execworker.lua -- `boggart exec-worker`: one child of the executor pool
-- (lua/execpool.lua, BBONE-120).
--
-- It runs code-mode programs, and single calls of tools marked CPU-bound, one
-- at a time, in the same sandbox and under the same instruction, memory and
-- running-time budgets as in-process: a program goes to the `lua` tool's own
-- body, a tool's body to tools.build_def and run_def. What it does not have is
-- authority: while a program runs, invoke.forward sends every crossing the
-- program makes -- tools.call, sys.*, tools.search/describe/names -- to the
-- parent as a frame and blocks for the answer. The parent admits it under the
-- run's authority and budgets; this process decides nothing and touches no
-- file, socket or child on the program's behalf.
--
-- stdin/stdout carry u32-framed values (lua/execwire.lua); stderr is for
-- diagnostics. Frames from the parent: {t="run", code, timeout_ms, live} or
-- {t="tool", name, body, args} and, while a call is out, {t="reply",
-- result|err|raise}. Frames to it: {t="ready"} once, {t="call", name, args,
-- string} per crossing, {t="note", text, level} per events.notify, {t="done",
-- text|value, retire} per run, and between them, for a live run, {t="out",
-- text}: what it printed. EOF on stdin means the parent is gone: the worker
-- exits.
local wire = require("execwire")
local M = {}

function M.main()
  -- stdout is frames from the first byte; anything the harness writes goes
  -- to stderr (print included: the program's print is its own, in the
  -- sandbox, and never reaches here)
  io.output(io.stderr)
  rawset(_G, "print", function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    io.stderr:write(table.concat(parts, "\t"), "\n")
  end)
  local out, inp = io.stdout, io.stdin
  out:setvbuf("full")
  local function send(msg)
    local f, why = wire.frame(msg)
    if not f then
      local said = "Tool error: [runtime_error] " .. tostring(why)
      f = assert(wire.frame({ t = "done", text = said, value = said }))
    end
    if not out:write(f) or not out:flush() then os.exit(0) end -- parent gone
  end
  local function read()
    local ok, msg = pcall(wire.read_file, inp)
    if not ok then
      io.stderr:write("exec-worker: ", tostring(msg), "\n")
      os.exit(3)
    end
    if msg == nil then os.exit(0) end -- EOF: the parent is gone
    return msg
  end

  local uv = require("uv")
  local tools = require("tools")
  local invoke = require("invoke")

  -- What a live run prints, on its way to the parent: a frame when 4 KB or
  -- 100 ms have gathered, and before each crossing, so it stays in order with
  -- the calls. There is no timer (this process blocks on its pipe): a program
  -- that prints and then spins sends its last lines with the next print, call
  -- or its end. The first LIVE_MAX bytes only; "done" has the whole text.
  local LIVE_MAX = 64 * 1024
  local live
  local function flush_live()
    if not live or #live.parts == 0 then return end
    local text = table.concat(live.parts, "\n")
    live.parts, live.held, live.at = {}, 0, uv.hrtime()
    send({ t = "out", text = text })
  end
  local function on_print(text)
    if not live or live.sent >= LIVE_MAX then return end
    text = text:sub(1, LIVE_MAX - live.sent)
    live.sent, live.held = live.sent + #text + 1, live.held + #text
    live.parts[#live.parts + 1] = text
    if live.held >= 4096 or uv.hrtime() - live.at >= 100e6 then flush_live() end
  end

  -- One crossing, answered by the parent. -> what invoke.call returns
  local function forward(name, args, options)
    local msg = { t = "call", name = tostring(name), args = args,
                  string = (options and options.legacy_string) and true or false }
    local f, why = wire.frame(msg)
    if not f then
      return nil, { code = "validation_error", retryable = false,
                    message = "arguments cannot leave the program: " .. tostring(why) }
    end
    flush_live()
    local t0 = uv.hrtime()
    if not out:write(f) or not out:flush() then os.exit(0) end
    local reply = read()
    -- the wait was the parent's work, not the program's running time
    tools.note_wait(uv.hrtime() - t0)
    if reply.t ~= "reply" then
      io.stderr:write("exec-worker: expected a reply, got ", tostring(reply.t), "\n")
      os.exit(3)
    end
    if reply.raise ~= nil then error(tostring(reply.raise), 0) end
    if reply.err ~= nil then return nil, reply.err end
    return reply.result
  end

  local lua_tool = tools.registry.lua and tools.registry.lua.run
  if not lua_tool then
    io.stderr:write("exec-worker: no lua tool in this build\n")
    return 1
  end

  -- Run fn to its end with its crossings forwarded. -> what it returned
  local function drive(fn)
    invoke.forward = forward
    local co = coroutine.create(fn)
    local value
    while true do
      local ok, r = coroutine.resume(co)
      if not ok then value = "Tool error: [runtime_error] " .. tostring(r); break end
      if coroutine.status(co) == "dead" then value = r; break end
      -- a bare yield from the program: nothing here waits on a loop, so
      -- it goes straight on (its budgets keep counting)
    end
    invoke.forward = nil
    return value
  end
  local function spent(text)
    return type(text) == "string" and (text:find("^Tool error: %[timeout%]") ~= nil
      or text:find("^Tool error: %[resource_limit%]") ~= nil
      or text:find("^Tool error: lua instruction budget", 1) ~= nil)
  end

  send({ t = "ready", pid = uv.os_getpid and uv.os_getpid() or nil })
  -- what a body tells a person is for the parent's bus; this one has no reader.
  -- The first NOTES_MAX of a run: nothing slows a loop of them on this side.
  local NOTES_MAX, notes = 1000, 0
  require("events").notify = function(msg, level)
    notes = notes + 1
    if notes > NOTES_MAX then return end
    flush_live()
    send({ t = "note", text = tostring(msg):sub(1, LIVE_MAX), level = level ~= nil and tostring(level) or nil })
  end
  local seq = 0
  while true do
    local msg = read()
    notes = 0
    if msg.t == "run" and type(msg.code) == "string" then
      seq = seq + 1
      -- a report of our own, not raising: the parent's report decides what
      -- raises (its reply carries `raise`); ours only lets a raised typed
      -- error come back as itself rather than wrapped in another
      local token = "exec-worker:" .. seq
      live = msg.live and { parts = {}, held = 0, sent = 0, at = 0 } or nil
      tools.open_report(token, { declared_only = false, on_print = live and on_print or nil })
      local text = drive(function()
        return lua_tool({ code = msg.code, timeout_ms = msg.timeout_ms, _report = token })
      end)
      flush_live()
      live = nil
      tools.close_report(token)
      text = type(text) == "string" and text or tostring(text)
      send({ t = "done", text = text, retire = spent(text) })
    elseif msg.t == "tool" and type(msg.name) == "string" and type(msg.body) == "string" then
      local value = drive(function()
        return tools.run_def(tools.build_def(msg.name, "", nil, msg.body), msg.args)
      end)
      send({ t = "done", value = value, retire = spent(value) })
    elseif msg.t == "exit" then
      return 0
    else
      io.stderr:write("exec-worker: unexpected frame ", tostring(msg.t), "\n")
      return 3
    end
  end
end

return M
