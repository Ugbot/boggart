-- swarm.lua -- the swarm mode entry point. Builds the coordinator (actor #0),
-- wires the swarm tools, and drives the cooperative scheduler either as a
-- one-shot orchestration (`boggart swarm "task"`) or an interactive coordinator
-- REPL (`boggart swarm`). Everything crossing the bus is journalled to SQLite.
--
-- `--tui` (or /tui from the REPL) hands the coordinator to the full-screen cTUI
-- (lua/tui.lua), whose agents pane is the live view of the fan-out. The cTUI
-- keeps the scheduler-owns-the-loop rule: one frame per scheduler turn.
local M = {}
local util = require("util")
local COL = util.palette(util.color_ok(1))   -- off when piped or under NO_COLOR

-- The coordinator's row says what it was asked from the start: a checkpoint
-- comes only with the first reply, and a swarm that is stopped before then is
-- to be resumed with its task (lua/swarmresume.lua). A copy, because run_on
-- adds the text to the live transcript itself.
local function store_prompt(coord, text)
  local msgs, n = {}, #coord.session.messages
  for i, m in ipairs(coord.session.messages) do msgs[i] = m end
  if n > 0 and msgs[n].role == "user" then msgs[n] = require("fork").copy(msgs[n]) end
  bog.api.append_user({ id = coord.id, messages = msgs }, text)
  bog.store.thread_save(coord.id, { messages = msgs, status = "running" })
end

-- Run one coordinator turn (and drain all agents it spawns) to completion.
-- text nil goes on with the turn a resume took up. opts.workers_only: the
-- coordinator has nothing to go on with, only its workers have.
-- -> nil | why the coordinator failed (also on coord.failure)
function M.run_turn(coord, text, opts)
  local first = text ~= nil and not coord._titled
  if first then
    coord._titled = true
    bog.store.thread_save(coord.id, { title = text:gsub("%s+", " "):sub(1, 60) })
  end
  if text ~= nil then store_prompt(coord, text) end
  local out = opts and opts.collector
  local sink = function(s)
    io.write(s); io.flush()
    if out then out.text(s) end
  end
  coord.failure = nil
  local finished, failure, stop = opts ~= nil and opts.workers_only == true, nil, nil
  local function turn()
    -- Off main when children are (thread.child_actors, api.agent_free_main):
    -- the coordinator's model loop runs on a worker actor through
    -- workers.coordinator, as a spawned child's does. Its spawn, await and
    -- MCP calls come back to this scheduler actor, so the fleet is still
    -- parented under coord.id and the fleet verdict below counts it.
    if bog.thread.on_actor and bog.thread.on_actor(coord) then
      local ran, why, st = bog.thread.actor_turn(coord, text, sink)
      if not ran then error(why, 0) end
      return st
    end
    local _, st = bog.api.run_on(coord.session, text, sink, coord.opts)
    return st
  end
  if not finished then
    bog.sched.add(coord.id, coroutine.create(function()
      local okt, r = pcall(turn)
      finished = true
      if not okt then failure = r; error(r, 0) end -- the scheduler logs it
      stop = r
      failure = bog.thread.stop_failure(r)
    end))
  end
  -- a structured run's wall clock: it also bounds every worker (lua/limits.lua),
  -- and past it the fleet is stopped, as turnevents.run stops a turn
  local deadline, late, timer = opts and opts.deadline_s or 0, false, nil
  local uv = require("uv")
  if deadline > 0 then
    coord.session.deadline_at = require("limits").deadline_for(deadline)
    timer = uv.new_timer()
    timer:start(math.ceil(deadline * 1000), 0, function() late = true end)
  end
  local ok, err = pcall(bog.sched.run, timer and { should_stop = function() uv.run("nowait"); return late end } or nil)
  if timer then timer:stop(); timer:close() end
  if late and #bog.sched.actors > 0 then bog.supervisor.kill_all() else late = false end
  io.write("\n")
  if not ok then
    if type(err) == "table" and err.boggart_error then
      io.write(COL.err, tostring(err), COL.reset, "\n")
    else
      io.write(COL.err, "swarm error: ", tostring(err), COL.reset, "\n")
    end
  elseif bog.sched.fatal then
    -- The scheduler stopped the run because a condition would have failed every
    -- agent the same way. It logged one line per agent; print the actionable
    -- explanation once, here, where the user is looking.
    io.write(COL.err, tostring(bog.sched.fatal), COL.reset, "\n")
  end
  -- The coordinator's own end counts as much as its children's (BSWARM-113): a
  -- run whose coordinator crashed, ran out of what it was allowed, or never got
  -- to its end did not do what was asked, whatever the fleet did.
  if late then failure = string.format("timed out after %gs", deadline)
  elseif not ok then failure = err
  elseif bog.sched.fatal then failure = bog.sched.fatal
  elseif not finished then failure = "it was stopped before it finished" end
  coord.stop = stop
  M.report_fleet(coord)
  bog.store.thread_save(coord.id, { messages = coord.session.messages, status = failure and "error" or "idle" })
  if bog.sessionlog then pcall(bog.sessionlog.sync, coord.id, coord.id, coord.session.messages) end
  if failure ~= nil then
    coord.failure = tostring(failure)
    io.stderr:write(string.format("boggart: the coordinator failed: %s\nboggart: boggart swarm --resume %d goes on from here\n",
      coord.failure, coord.id))
  end
  return coord.failure
end

-- What the run exits with: 1 when the coordinator or any child failed.
function M.exit_code(coord)
  if coord.failure then return 1 end
  local v = coord._fleet or M.fleet_verdict(coord)
  return v.failed > 0 and 1 or 0
end

-- Computed fleet verdict: count the coordinator's children by recorded status,
-- independent of whatever the coordinator narrated. A model can call a 3-of-14
-- fan-out "success"; these numbers cannot. (Phase 1's exit contract makes "done"
-- mean delivered + verified; today it means the child did not crash. In the
-- REPL the count is cumulative across turns. coord.earlier: the agents of a
-- finished swarm that was given a new message are not counted against that.)
function M.fleet_verdict(coord)
  local total, okc, failed = 0, 0, 0
  for _, r in ipairs(bog.store.thread_list(true)) do
    if r.parent_id == coord.id and not (coord.earlier and coord.earlier[r.id]) then
      total = total + 1
      if r.status == "done" then okc = okc + 1
      elseif r.status == "error" or r.status == "killed" then failed = failed + 1 end
    end
  end
  coord._fleet = { total = total, ok = okc, failed = failed }
  return coord._fleet
end

function M.report_fleet(coord)
  local v = M.fleet_verdict(coord)
  local total, okc, failed = v.total, v.ok, v.failed
  if total > 0 then
    io.write(string.format("%sfleet: %d agent(s) — %d ok, %d failed%s\n",
      failed > 0 and COL.err or COL.dim, total, okc, failed, COL.reset))
    -- The scoreboard: the computed KPIs for this fan-out, so "how good was that"
    -- is a number, not the coordinator's prose.
    if bog.telemetry then
      local k = bog.telemetry.kpis(coord.id)
      if k and (k.agents or 0) > 0 then
        io.write(string.format(
          "%sKPIs: deliverable %.0f%%  false-success %d  tokens/artifact %s  think:output %s%s\n",
          COL.dim, 100 * (k.deliverable_rate or 0), k.false_success or 0,
          k.tokens_per_artifact and string.format("%.0f", k.tokens_per_artifact) or "-",
          k.think_output_ratio and string.format("%.1f", k.think_output_ratio) or "-",
          COL.reset))
      end
    end
  end
  return v
end

-- Whether --tui was asked for: `boggart swarm --tui` (src/boggart.c parses it
-- into boggart.tui), `boggart swarm -- --tui` (lands in boggart.args), or
-- BOGGART_TUI=1 for scripts. --plain already cleared boggart.tui in C.
function M.wants_tui()
  if boggart.tui then return true end
  for _, a in ipairs(boggart.args or {}) do
    if a == "--tui" or a == "-tui" or a == "tui" then return true end
  end
  local e = os.getenv("BOGGART_TUI")
  return e ~= nil and e ~= "" and e ~= "0" and e ~= "false"
end

-- Hand the coordinator to the full-screen cTUI. Returns false when there is no
-- terminal it can drive (a pipe, a dumb term, --plain), so the caller carries
-- on with plain streaming -- the same bow-out `boggart --tui` relies on.
function M.open_tui(coord, prompt, resumed)
  if not tc or require("util").plain() then return false end
  local okr, tui = pcall(require, "tui")
  -- a resumed turn goes on at once; a coordinator that had answered is told
  -- about the workers that go on, as nothing else would start them
  if not prompt and resumed and not resumed.cut and resumed.note then
    prompt, coord.session.inbox = resumed.note, {}
  end
  if not (okr and tui and tui.run{ coord = coord, prompt = prompt, go_on = resumed and resumed.cut }) then return false end
  bog.swarm_root = coord -- the REPL goes on with this coordinator
  return true
end

local function print_help()
  io.write([[
swarm commands:
  /help           this help
  /threads        list agents/threads and status
  /journal [n]    show the last n bus messages (default 20)
  /agents         list standard agents you can spawn
  /tui            continue this swarm full-screen (the cTUI); quit it to return
  /model <id>     set the coordinator model
  /quit           exit
Anything else is a task for the coordinator (it will fan out as needed).
]])
end

function M.command(line, coord)
  local cmd, rest = line:match("^/(%S+)%s*(.*)$")
  if cmd == "quit" or cmd == "exit" then return true
  elseif cmd == "help" then print_help()
  elseif cmd == "threads" then
    for _, r in ipairs(bog.store.thread_list(true)) do
      io.write(string.format("  %d  %-7s  %s\n", r.id, r.status or "?", r.title or ""))
    end
  elseif cmd == "journal" then
    local n = tonumber(rest) or 20
    local rows = bog.store.journal_list(n)
    for i = #rows, 1, -1 do
      local r = rows[i]
      local dst = r.to_id and ("->" .. r.to_id) or (r.topic and ("#" .. r.topic) or "")
      io.write(string.format("  %d\t%s %s\t%s\t%s\n", r.id, r.kind or "?", (r.from_id or 0) .. dst,
        r.processed_at and "done" or "pending", (r.payload or ""):gsub("%s+", " "):sub(1, 60)))
    end
  elseif cmd == "agents" then
    io.write("  ", table.concat(bog.agents.list(), ", "), "\n")
  elseif cmd == "tui" then -- the same coordinator, full-screen, then back here
    if not M.open_tui(coord) then
      io.write("no full-screen terminal here (piped, dumb term or --plain)\n")
    end
  elseif cmd == "model" then
    if rest ~= "" then coord.session.model = rest end
    io.write("model = ", coord.session.model, "\n")
  else
    io.write("unknown command: /", tostring(cmd), " (try /help)\n")
  end
  return false
end

function M.repl(coord)
  io.write("boggart swarm  ", bog.version, "  model=", coord.session.model, "  (/help)\n")
  while true do
    local line = sys.readline(COL.bold .. "swarm>" .. COL.reset .. " ")
    if line == nil then io.write("\n"); break end
    if line ~= "" then sys.add_history(line) end
    if line:sub(1, 1) == "/" then
      if M.command(line, coord) then break end
    elseif line:match("%S") then
      M.run_turn(coord, line)
    end
  end
  if coord.failure then return 1 end -- its row says error, so --resume finds it
  bog.store.thread_set_status(coord.id, "done")
  return 0
end

-- The run itself. c: the collector of a structured run, nil for text.
-- -> exit code, coord | nil, why it could not start
local function run(c, deadline_s)
  -- The runtime is stood up by bog.activate_agents() (the boot dispatch calls it
  -- before us) -- the same activation the REPL and cTUI use.
  --
  local task = boggart.prompt
  if task == "" then task = nil end
  local coord, resumed
  if boggart.resume then
    coord, resumed = require("swarmresume").open(boggart.resume_id, { talk = task ~= nil or (not c and term.istty()) })
    if not coord then
      io.stderr:write("boggart: ", resumed, "\n")
      return 2, nil, resumed
    end
  else
    coord = bog.thread.new_agent{ agent = "coordinator", title = "coordinator", model = bog.session.model }
  end
  bog.swarm_root = coord
  -- a coordinator that was stopped before it was asked anything has no turn
  if resumed and not (resumed.cut or resumed.answer or resumed.running > 0) then resumed = nil end

  if c then
    if not (task or resumed) then return 2, coord, "no prompt (pass -p <text>)" end
    coord.opts.on_tool = function(name, input) c.tool_call(name, input); bog.log_tool(name, input) end
    coord.opts.report_refused = true
    require("events").on("tool:refused", function(_, d)
      if d.session == coord.id then c.refuse(d.name, d.reason) end
    end, { desc = "swarm: calls refused, for the result object" })
    c.system({ session_id = coord.id, cwd = sys.cwd(), model = coord.session.model, version = bog.version })
  end
  -- --tui only: everything else (REPL, oneshot, --headless) stays plain linear
  -- streaming to stdout. The exit code is the same computed fleet verdict.
  if not c and M.wants_tui() and M.open_tui(coord, task, resumed) then
    M.fleet_verdict(coord)
    if not coord.failure then bog.store.thread_set_status(coord.id, "done") end
    if require("tui").exit_code() ~= 0 then return require("tui").exit_code() end
    return M.exit_code(coord)
  end
  if task or resumed then
    -- With a text, that is a new message to the resumed coordinator. Without
    -- one its cut-off turn goes on, or, when it had already answered, its
    -- workers finish and the answer is given (again: it may never have shown).
    local idle = not task and not resumed.cut
    if idle and resumed.answer then
      io.write(resumed.answer)
      if c then c.text(resumed.answer) end
    end
    M.run_turn(coord, task, { collector = c, workers_only = idle, deadline_s = deadline_s })
    -- One-shot exit code reflects the coordinator's own end and the computed
    -- fleet verdict: a fan-out where a child failed is a non-zero exit, so a
    -- script/CI can trust the result without parsing the coordinator's prose.
    if task or c or not term.istty() then return M.exit_code(coord), coord end
  end
  return M.repl(coord), coord
end

-- run(fmt, deadline_s): "text" (the default) for people; "json" and
-- "stream-json" put one result object on stdout (lua/turnevents.lua) and
-- everything else on stderr. Its tokens are the whole fleet's.
function M.run(fmt, deadline_s)
  -- BOGGART_OUTPUT_FORMAT is for runs with something to do; it does not close
  -- the interactive coordinator to somebody who has it set
  local asked = boggart.output_format or boggart.prompt or boggart.resume
  if fmt == nil or fmt == "text" or not asked then return (run()) end
  local T = require("turnevents")
  return T.with_protocol_stdout(function(out)
    local c = T.collector({ on_line = function(obj)
      if fmt == "stream-json" then T.write_line(out, obj) end
    end })
    local used = { input = 0, output = 0, cached = 0 }
    require("events").on("model:usage", function(_, d)
      used.input = used.input + (tonumber(d.input_tokens) or 0)
      used.output = used.output + (tonumber(d.output_tokens) or 0)
      used.cached = used.cached + (tonumber(d.cache_read_input_tokens) or 0)
    end, { desc = "swarm: tokens, for the result object" })
    c.git_before, c.git_capped = T.git_status(sys.cwd())
    local code, coord, why = run(c, deadline_s)
    why = why or (coord and coord.failure)
    local fleet = coord and coord._fleet or nil
    if not why and code ~= 0 and fleet then why = string.format("%d of %d agents failed", fleet.failed, fleet.total) end
    local res = c.finish({ ok = code == 0, error = why, stop = coord and coord.stop,
      session_id = coord and coord.id, cwd = sys.cwd(), exit_code = code, fleet = fleet, usage = used })
    if fmt == "json" then T.write_line(out, res) end
    return code
  end)
end

return M
