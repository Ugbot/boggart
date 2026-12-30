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
function M.run_turn(coord, text, opts)
  local first = text ~= nil and not coord._titled
  if first then
    coord._titled = true
    bog.store.thread_save(coord.id, { title = text:gsub("%s+", " "):sub(1, 60) })
  end
  if text ~= nil then store_prompt(coord, text) end
  local sink = function(s) io.write(s); io.flush() end
  local co = coroutine.create(function()
    -- Off main when children are (thread.child_actors, api.agent_free_main):
    -- the coordinator's model loop runs on a worker actor through
    -- workers.coordinator, as a spawned child's does. Its spawn, await and
    -- MCP calls come back to this scheduler actor, so the fleet is still
    -- parented under coord.id and the fleet verdict below counts it.
    if bog.thread.on_actor and bog.thread.on_actor(coord) then
      local ran, why = bog.thread.actor_turn(coord, text, sink)
      if not ran then error(why, 0) end
    else
      bog.api.run_on(coord.session, text, sink, coord.opts)
    end
  end)
  if not (opts and opts.workers_only) then bog.sched.add(coord.id, co) end
  local ok, err = pcall(bog.sched.run)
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
  M.report_fleet(coord)
  bog.store.thread_save(coord.id, { messages = coord.session.messages, status = "idle" })
  if bog.sessionlog then pcall(bog.sessionlog.sync, coord.id, coord.id, coord.session.messages) end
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
  bog.store.thread_set_status(coord.id, "done")
  return 0
end

function M.run()
  -- The runtime is stood up by bog.activate_agents() (the boot dispatch calls it
  -- before us) -- the same activation the REPL and cTUI use.
  --
  local task = boggart.prompt
  if task == "" then task = nil end
  local coord, resumed
  if boggart.resume then
    coord, resumed = require("swarmresume").open(boggart.resume_id, { talk = task ~= nil or term.istty() })
    if not coord then
      io.stderr:write("boggart: ", resumed, "\n")
      return 2
    end
  else
    coord = bog.thread.new_agent{ agent = "coordinator", title = "coordinator", model = bog.session.model }
  end
  bog.swarm_root = coord
  -- a coordinator that was stopped before it was asked anything has no turn
  if resumed and not (resumed.cut or resumed.answer or resumed.running > 0) then resumed = nil end
  -- --tui only: everything else (REPL, oneshot, --headless) stays plain linear
  -- streaming to stdout. The exit code is the same computed fleet verdict.
  if M.wants_tui() and M.open_tui(coord, task, resumed) then
    local v = M.fleet_verdict(coord)
    bog.store.thread_set_status(coord.id, "done")
    if require("tui").exit_code() ~= 0 then return require("tui").exit_code() end
    return v.failed > 0 and 1 or 0
  end
  if task or resumed then
    -- With a text, that is a new message to the resumed coordinator. Without
    -- one its cut-off turn goes on, or, when it had already answered, its
    -- workers finish and the answer is given (again: it may never have shown).
    local idle = not task and not resumed.cut
    if idle and resumed.answer then io.write(resumed.answer) end
    M.run_turn(coord, task, { workers_only = idle })
    -- One-shot exit code reflects the computed fleet verdict: a fan-out where a
    -- child failed is a non-zero exit, so a script/CI can trust the result
    -- without parsing the coordinator's prose.
    local v = coord._fleet
    if task or not term.istty() then return (v and v.failed and v.failed > 0) and 1 or 0 end
  end
  return M.repl(coord)
end

return M
