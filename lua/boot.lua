-- boot.lua -- entry point run by the C core. Installs the overlay module
-- system, builds the `bog` app context, wires the harness, and dispatches on
-- boggart.mode. The modules it wires can be overridden: edit one under
-- ~/.boggart/lua/ and call reload. This file, and what it loads before that
-- directory is on the path, cannot (bog.early).

-- Install the embedded-module fallback searcher FIRST, so require() can find
-- our baked-in modules (strict, json, ...) before anything else runs. The
-- userdir overlay is prepended to package.path a bit later, once bog exists.
table.insert(package.searchers, function(name)
  local path = name:gsub("%.", "/")
  -- A package directory: require("testrun") finds lua/testrun/init.lua, as
  -- the path searcher's ?/init.lua does for an overlay.
  local src = boggart.embedded(path) or boggart.embedded(path .. "/init")
  if not src then return "\n\tno embedded module '" .. name .. "'" end
  local chunk, err = load(src, "@embedded:" .. name)
  if not chunk then error(err) end
  return chunk
end)

local strict = require("strict")
-- sys.view(path): a lazy view of a file of any size (src/lview.c, BOG-23)
if package.loaded.fileview and sys then sys.view = package.loaded.fileview.open end
-- sys.work(kind, ...): file reads, writes and hashes on libuv's threadpool,
-- awaited by an actor without stopping the loop (lua/work.lua, src/lwork.c);
-- sys.watch(path, fn): a file watcher on the loop (lua/watch.lua). The git
-- capability's slow ops go to the pool the same way on an actor.
if sys then
  local work = require("work")
  sys.work = work.run
  sys.watch = function(...) return require("watch").watch(...) end
  if type(_G.git) == "table" then work.wrap_git(_G.git) end
end

-- ---- app context ----------------------------------------------------------
-- Declared as a real global (strict-friendly) so every module can reach it.
declare{ bog = {} }
bog.version = boggart.version
-- Where everything lives is decided in C (src/lsys.c, and see src/bogpaths.h
-- for why): $BOGGART_HOME, else an existing ~/.boggart, else the platform
-- location. Lua asks and does not infer. The one failure is having no home
-- directory at all, and it gets a sentence rather than a stack.
do
  local p, err = require("lifecycle").paths()
  if not p then
    io.stderr:write("boggart: ", err, "\n")
    return 1
  end
  bog.userdir = p.data
end
bog.mode = boggart.mode
bog.session = {
  model = boggart.model or "claude-opus-5-5",
  messages = {},
  -- No max_tokens: unset means "the catalog's longest reply for the model,
  -- else 16,000" (api.reply_limit), lowered per request to the room left in
  -- the window. Setting it here would make every session look explicit.
}

-- How model-authored skill code (a skill's `provides` body) runs: "sandboxed"
-- (default -- the define_tool capability sandbox + instruction/memory budget) or
-- "full" (real Lua, full io/os/network, no budget). Built-in in-repo skills carry
-- trusted `run` functions regardless. Env sets the default; `/trust` flips it.
bog.skill_trust = (os.getenv("BOGGART_SKILL_TRUST") == "full") and "full" or "sandboxed"

-- ---- logging (kept tiny; ds4/lite both keep this modest) ------------------
-- Colour per stream, decided once: on a terminal unless NO_COLOR is set
-- (util.color_ok). Tool markers and turn errors used to carry escape codes into
-- every piped headless/-p transcript, NO_COLOR or not.
local COL = require("util").palette(require("util").color_ok(1))    -- stdout
local ECOL = require("util").palette(require("util").color_ok(2))   -- stderr
function bog.log(msg)
  io.stderr:write(ECOL.dim, "· ", tostring(msg), ECOL.reset, "\n")
end
function bog.log_tool(name, input)
  -- one-line semantic preview of the call (ds4's two-layer idea, minimal form)
  local preview = ""
  if type(input) == "table" then
    local hint = input.command or input.path or input.query or input.name or input.title
    if hint then preview = ": " .. tostring(hint):gsub("\n", " "):sub(1, 80) end
  end
  io.write("\n", COL.tool, "» ", name, preview, COL.reset, "\n")
  io.flush()
end

-- ---- overlay module system -----------------------------------------------
-- Highest priority: ~/.boggart/lua/?.lua (the model's / user's edits). The
-- embedded fallback searcher was installed at the top of this file.
--
-- Safe mode (`boggart --safe`, BOGGART_SAFE=1) skips it, and with it every
-- piece of Lua from the data directory: overlay modules, extensions
-- (lua/ext.lua), and the event files under lua/events (lua/events.lua). It is
-- how to start a boggart that a broken overlay or extension stops from
-- starting, and how to tell whether one is to blame. Doctor says when it is on.
bog.safe_mode = require("ext").safe() or nil
local life = require("lifecycle")
-- Read once, before the searcher below needs json to read it. Safe mode reads
-- nothing from that directory. The two modules this loaded are let go again, so
-- that an edited one is used from here on.
local base = not bog.safe_mode and life.read_overlay_base(bog.userdir .. "/lua") or { modules = {} }
package.loaded.lifecycle, package.loaded.json = nil, nil
-- Built-ins that are loaded already, and that wire() does not load again: a
-- file in the overlay is too late for them (lifecycle.fixed).
bog.early = { boot = true }
for name in pairs(package.loaded) do
  local mod = name:gsub("%.", "/")
  if boggart.embedded(mod) then bog.early[mod] = true end
end
if not bog.safe_mode then
  local dir = bog.userdir .. "/lua"
  local path = dir .. "/?.lua;" .. dir .. "/?/init.lua"
  package.path = path .. ";" .. package.path
  -- Ahead of the path: a copy `boggart init` wrote and nobody edited is not an
  -- override, so the built-in it was copied from is loaded instead.
  table.insert(package.searchers, 2, function(name)
    local file = package.searchpath(name, path)
    local mod = file and file:sub(#dir + 2, -5):gsub("\\", "/")
    if not (mod and life.untouched(dir, mod, base)) then return nil end
    return assert(load(boggart.embedded(mod), "@embedded:" .. name))
  end)
end

-- `--background` / BOGGART_LOW_PRIORITY: lower the OS priority before any real
-- work starts (lua/priority.lua).
require("priority").startup((rawget(_G, "boggart") or {}).background)

-- The subcommand and flag registries extensions fill (lua/modes.lua, lua/ext.lua).
bog.modes = require("modes").modes
bog.flags = require("modes").flags

-- The --help pass: src/boggart.c printed the core text (or left it to us when
-- the first word might be an extension mode); this adds what extensions
-- register. Nothing below runs: no wiring, no store, nothing written.
if bog.mode == "help" then return require("modes").help(bog) end

-- sys.exec used to be a fork/execl/poll/waitpid implementation in C. It is now
-- lua/proc.lua on the libuv loop: portable to Windows, and able to yield to the
-- cooperative scheduler instead of freezing it. Installed here under the old
-- name so every existing caller (api.lua's auth probe, gold.sh, the tests) is
-- unchanged, and lazily so a run that never shells out does not pay for
-- creating the loop.
--
-- Same contract as before: { out = <stdout+stderr>, code, timed_out, truncated }.
function sys.exec(cmd, timeout_sec)
  return require("proc").run(cmd, timeout_sec)
end

-- Universal error funnel (from lite's core.try): returns (ok, result_or_err)
-- and never lets a failure unwind past the caller.
function bog.try(fn, ...)
  local err
  local ok, res = xpcall(fn, function(msg)
    -- A diagnosed condition (no credentials, unreachable endpoint) is not a
    -- bug, and a traceback into embedded:api:74 tells the user nothing they
    -- can act on. Pass those through untouched so the caller can print the
    -- explanation on its own; keep the traceback for everything else, where
    -- it is the whole point.
    if type(msg) == "table" and msg.boggart_error then err = msg; return msg end
    err = tostring(msg) .. "\n" .. debug.traceback(nil, 2)
    return err
  end, ...)
  if ok then return true, res end
  return false, err
end

-- ---- wiring & hot reload ---------------------------------------------------
-- events is first: tools.lua and api.lua emit at load-independent points, and
-- putting it in the reload set means an edited ~/.boggart/lua/events.lua takes
-- effect like any other module. Registrations themselves survive the reload --
-- they live on bog.__events, not in the module (see lua/events.lua).
local CORE = { "events", "json", "util", "lifecycle", "store", "memory", "mcphost", "prompt", "tools", "api", "workers", "complete", "perm", "diff", "goal", "termrender", "telemetry", "sessionlog" }
for _, m in ipairs(CORE) do bog.early[m] = nil end

local function wire()
  for _, m in ipairs(CORE) do package.loaded[m] = nil end
  bog.events = require("events")
  bog.json = require("json")
  -- The placer registry (lua/tools_swarm.lua) is reachable from boot, before
  -- the agent runtime loads that module, so an extension's init can register.
  if type(swarm) == "table" then
    swarm.add_placer = function(...) return require("tools_swarm").add_placer(...) end
    swarm.remove_placer = function(...) return require("tools_swarm").remove_placer(...) end
  end
  bog.util = require("util")
  bog.lifecycle = require("lifecycle")
  bog.store = require("store")
  bog.memory = require("memory")
  bog.mcphost = require("mcphost")
  bog.prompt = require("prompt")
  bog.tools = require("tools")
  bog.api = require("api")
  bog.worker = require("workers")
  -- Coordination surfaces, so a front end can draw them and the scheduler can
  -- release an agent's claims when it exits. Reachable as tools already; on
  -- bog so Lua that is not the model can read them too.
  bog.claims = require("claims")
  bog.blackboard = require("blackboard")
  -- What has been handed to the acting principal goes in front of the model
  -- at the start of a turn (lua/handoff.lua); an empty inbox adds nothing.
  bog.prompt.add_frame_contributor("handoffs", function() return require("handoff").frame() end,
    { order = 50 })
  -- The completion engine. bog.complete is the *function* src/lterm.c calls on
  -- Tab (with the input up to the cursor); the module also owns /help's text and
  -- the command registry, so the three cannot drift.
  bog.complete = require("complete").complete
  -- repl_style is the highlighter policy src/lterm.c calls per keystroke; it and
  -- complete come from the same registry, so a command is completed and coloured
  -- from one source.
  bog.repl_style = require("complete").style
  -- Shared permission modes (auto/smart/manual/chat). The studio and the cTUI
  -- both call perm.policy_for so a mode means the same thing on every surface.
  bog.perm = require("perm")
  -- and the rules the user wrote, on every surface and in every worker state
  bog.perm.load_rules()
  -- Run-until-a-goal: the supervisor that runs turns toward an objective until a
  -- done-check passes or the turn budget is spent.
  bog.goal = require("goal")
  -- Terminal transcript rendering (markdown, code, diffs) for the REPL's output.
  bog.termrender = require("termrender")
  -- Agent telemetry: the append-only span log + KPI scoreboard over the record
  -- envelope. A no-op until the store is open; instrumented from api.run_on.
  bog.telemetry = require("telemetry")
  -- Liveness watchdog: nudges an agent that burns tokens without acting. Armed
  -- by bog.activate_agents (the runtime the REPL/cTUI/swarm all go through).
  bog.watchdog = require("watchdog")
  -- Event-sourced session log (Phase 2 foundation): append/replay/fork over the
  -- record envelope, with a corruption-rejecting reducer.
  bog.sessionlog = require("sessionlog")
end

-- Session lifecycle (persisted in the SQLite store; bog.db survives reloads).
-- The session a turn actually runs on. In the cTUI/swarm the chat is a
-- coordinator agent with its OWN session (bog.swarm_root.session); in the studio
-- and the plain REPL it is bog.session. `/model`, `/auth model` and preset
-- switches must mutate THAT session -- otherwise the status bar (which reads the
-- persisted auth.model()) shows the new model while the request body keeps the
-- coordinator's stale one, and the API rejects the mismatch (HTTP 400).
function bog.active_session()
  local root = bog.swarm_root
  return (root and root.session) or bog.session
end
function bog.set_model(m)
  if not m or m == "" then return end
  local s = bog.active_session()
  local was = (s and s.model) or (bog.session and bog.session.model)
  if s then s.model = m end
  if bog.session then bog.session.model = m end   -- keep the default seed in sync
  if auth and auth.set then pcall(auth.set, "model", m) end  -- persist for restart / new agents
  -- The old model's thinking signatures will not validate under the new
  -- one; reload now rather than 400 on the next message.
  if was and was ~= m and bog.reload_session then
    bog.reload_session("model swap")
  end
end

-- Starting a new conversation does NOT create a row.
--
-- It used to, and the result was a store full of empty sessions: every launch
-- of the REPL, every `/new`, every `boggart serve`, every studio "new session"
-- left a titleless, messageless row behind whether or not anyone typed
-- anything. The recents list filled up with nothing.
--
-- A session row now appears the moment there is something to put in it -- see
-- bog.ensure_session, which the first turn calls. studio/data/core/engine.lua
-- already worked this way and said so ("the studio creates no session until a
-- turn actually needs one"); this is the same rule everywhere else.
function bog.new_session()
  local S = bog.active_session()
  S.messages = {}
  S.title = nil
  S.id = nil
  if bog.session and bog.session ~= S then
    bog.session.id, bog.session.messages, bog.session.title = nil, S.messages, S.title
  end
  bog.events.emit("session:new", {})
end

-- The row, created on demand. Idempotent: a session that already has an id --
-- resumed, or already saved once -- is returned untouched, so callers can ask
-- for this freely at the start of any turn.
function bog.ensure_session(S)
  S = S or bog.active_session()
  if S.id then return S.id end
  if not (bog.store and bog.store.sess_create) then return nil end
  local okp, proj = pcall(require, "project")
  local ok, id = pcall(bog.store.sess_create, S.title, S.model,
                       okp and proj.current() or nil)
  if not ok or not id then return nil end
  S.id = id
  if bog.session and bog.session ~= S then bog.session.id = id end
  bog.events.emit("session:created", { id = id })
  return id
end

function bog.save_session()
  local S = bog.active_session()
  -- Nothing said, nothing stored. This is the other half of the lazy row: a
  -- session that was created (because a turn started) but then produced no
  -- messages must not be written back into existence either.
  if not S.messages or #S.messages == 0 then return end
  if not bog.ensure_session(S) then return end
  bog.store.sess_save(S.id, S.title, S.model, S.messages)
  -- the event-sourced log keeps pace with the blob: only the new messages
  -- are appended (sessionlog.sync), and a failure never fails the save
  if bog.sessionlog then pcall(bog.sessionlog.sync, S.id, S.id, S.messages) end
  bog.events.emit("session:saved", { id = S.id, count = #S.messages })
end
-- Re-baseline the active conversation's history for new provenance (see
-- lua/transcript.lua). Called on resume and model swap; public so a wire
-- change or a migration can call it too.
function bog.reload_session(reason)
  local transcript = require("transcript")
  local function one(S)
    if not (S and S.messages) then return 0, 0 end
    local msgs, stats = transcript.reload(S.messages)
    S.messages = msgs
    return stats.thinking, stats.dropped
  end
  local t1, d1 = one(bog.session)
  local active = bog.active_session()
  local t2, d2 = 0, 0
  if active ~= bog.session then t2, d2 = one(active) end
  local thinking, dropped = t1 + t2, d1 + d2
  if thinking > 0 or dropped > 0 then
    bog.log(string.format("reloaded transcript (%s): %d thinking block(s) scrubbed%s",
      tostring(reason or "reload"), thinking,
      dropped > 0 and (", " .. dropped .. " empty turn(s) dropped") or ""))
  end
  bog.events.emit("session:reloaded",
    { reason = reason, thinking = thinking, dropped = dropped })
  return thinking, dropped
end

function bog.resume_session(id)
  local s = bog.store.sess_load(id)
  if not s then return false end
  -- the session log when it is ahead of the blob; a corrupt log falls back
  -- to the blob with a logged line (BSWARM-41, sessionlog.for_resume)
  if bog.sessionlog and bog.sessionlog.for_resume then
    local okr, msgs = pcall(bog.sessionlog.for_resume, s.id, s.messages)
    if okr and type(msgs) == "table" then s.messages = msgs end
  end
  -- Same session, same model: keep the model's own unsigned reasoning so the
  -- next request can send it back (lua/transcript.lua, keep_unsigned).
  s.messages = require("transcript").reload(s.messages, { keep_unsigned = true })
  local function apply(S)
    if not S then return end
    S.id = s.id
    S.title = s.title
    S.model = s.model or S.model
    S.messages = s.messages or {}
  end
  apply(bog.session)
  local active = bog.active_session()
  if active ~= bog.session then apply(active) end
  -- Resuming a chat resumes its project: session is the unit of
  -- conversation, project the unit of context. A deleted project falls
  -- back to global rather than failing the resume.
  local want = s.project or require("project").GLOBAL
  if want ~= require("project").current() then
    local okp = require("project").switch(want)
    if not okp and want ~= require("project").GLOBAL then
      require("project").switch(require("project").GLOBAL)
    end
  end
  bog.events.emit("session:resumed", { id = s.id, count = #s.messages })
  return true
end

-- `--resume [id]`: continue where you left off. With an id, that session; bare,
-- the most recently updated one (sess_list is ORDER BY updated DESC). Loads it
-- into bog.session in place of a fresh one. Returns the resumed session, or nil
-- (flag not set, no sessions yet, or a bad id) so the caller can fall back to
-- bog.new_session().
function bog.resume_startup()
  if not boggart.resume then return nil end
  local id = boggart.resume_id and tonumber(boggart.resume_id)
  if not id then
    local recent = bog.store.sess_list(1)
    id = recent and recent[1] and recent[1].id
  end
  if id and bog.resume_session(id) then
    if bog.mode ~= "serve" then require("threadmode").hold_session(id) end
    return bog.session
  end
  return nil
end

-- The session an unattended run (--headless, -p) talks in. With --resume it
-- continues a saved one, so a script or a time-limited runner can carry a
-- conversation across processes: `-p "next step" --resume <id>`. An id that
-- names no session is an error (exit 2), never a quiet fresh start a script
-- would take for a continuation; a bare --resume with nothing saved starts
-- fresh, as the REPL does. Returns the resumed session (nil when fresh), or
-- nil plus the reason to fail.
local function headless_session()
  if boggart.resume then
    local s = bog.resume_startup()
    if s then return s end
    if boggart.resume_id then
      return nil, "--resume " .. tostring(boggart.resume_id) .. ": no such session"
    end
  end
  bog.new_session()
  return nil
end

function bog.reload()
  -- require() is allowed to run ordinary Lua, and several core modules register
  -- callbacks while loading.  Snapshot the actual publication surfaces before
  -- wiring a candidate generation: CORE names are not bog field names
  -- (`workers` is deliberately exposed as `bog.worker`), and dependencies may
  -- add package.loaded entries beyond CORE.
  local function shallow_copy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
  end
  local function restore(t, snap)
    for k in pairs(t) do if snap[k] == nil then t[k] = nil end end
    for k, v in pairs(snap) do t[k] = v end
  end

  local snap_bog = shallow_copy(bog)
  local snap_loaded = shallow_copy(package.loaded)
  -- events registrations intentionally live outside package.loaded so runtime
  -- subscriptions survive successful reloads.  Preserve the table identity
  -- captured by the previous events module while restoring its contents on a
  -- failed candidate load.
  local event_state = rawget(bog, "__events")
  local snap_events
  if event_state then
    snap_events = shallow_copy(event_state)
    snap_events.handlers = shallow_copy(event_state.handlers or {})
  end

  local ok, err = bog.try(wire)
  if not ok then
    restore(package.loaded, snap_loaded)
    restore(bog, snap_bog)
    if event_state and snap_events then restore(event_state, snap_events) end
    return false, err
  end
  -- The new tools module starts with an empty registry, so imported APIs'
  -- tools (lua/apiproviders.lua) are registered into it again, from the same
  -- stored generations. Only when this process had them: a mode that never
  -- registered them at boot does not gain them by reloading.
  local apis = package.loaded.apiproviders
  if apis then bog.try(apis.register_all) end
  return true
end

-- ---- modes that don't need the API/harness --------------------------------
local function do_init()
  -- `init` is often the first command a new user runs, so it is also the first
  -- thing that can discover an unwritable or occupied data directory. Same
  -- diagnosis as a normal start rather than a silent mkdir failure followed by
  -- a confusing write error per file.
  local dok, derr = bog.try(require("lifecycle").ensure_dir, bog.userdir)
  if not dok then
    io.stderr:write("boggart: ", tostring(derr), "\n")
    return 1
  end
  local dir = bog.userdir .. "/lua"
  sys.mkdir_p(dir)
  local n, written, fixed = 0, {}, {}
  for _, name in ipairs(boggart.embedded_names()) do
    local src = boggart.embedded(name)
    local target = dir .. "/" .. name .. ".lua"
    local sub = target:match("^(.*)/[^/]+$")
    if sub then sys.mkdir_p(sub) end
    if require("lifecycle").fixed(name) then
      fixed[#fixed + 1] = name
    elseif sys.stat(target) == "file" then
      io.write("kept existing ", target, "\n")
    else
      bog.util = bog.util or require("util")
      bog.util.write_file(target, src)
      io.write("wrote ", target, "\n")
      n = n + 1
      written[#written + 1] = name
    end
  end
  -- Which core these copies came from, so doctor can flag one whose built-in
  -- changes in a later upgrade (lifecycle.stale_overlays).
  if #written > 0 then require("lifecycle").record_overlay_base(dir, written) end
  io.write("not written, because a file cannot override them: ", table.concat(fixed, ", "), "\n")
  io.write(string.format("boggart init: %d files materialized under %s\n", n, dir))
  return 0
end

local function do_reset()
  local target = boggart.reset_target or ""
  local dir = bog.userdir .. "/lua"
  if target == "" then
    -- sys.rmtree, not a `rm -rf` shell-out: there is no rm on native Windows,
    -- and interpolating a path into a shell command was never a good idea even
    -- where there is. The C side also refuses "/", "", "." and "..", and uses
    -- lstat so a symlink in the overlay dir is unlinked rather than followed.
    local ok, err = sys.rmtree(dir)
    if ok then io.write("removed overlay dir ", dir, "\n")
    else io.write("could not remove ", dir, ": ", tostring(err), "\n") end
  else
    local p = dir .. "/" .. target .. ".lua"
    os.remove(p)
    require("lifecycle").forget_overlay_base(dir, target)
    io.write("removed ", p, "\n")
  end
  return 0
end

-- ---- REPL ------------------------------------------------------------------
local function print_help()
  -- Generated from the command registry (lua/complete.lua) so /help, Tab
  -- completion and the dispatch below all describe the same set of commands.
  io.write(require("complete").help_text())
end

-- Compact, /until and anything else that yields the IO protocol cannot run on
-- the main thread. Already inside a coroutine we just call through.
local function drive(fn)
  bog.activate_agents()
  return bog.sched.drive(fn)
end

local function handle_command(line)
  local cmd, rest = line:match("^/(%S+)%s*(.*)$")
  if cmd == "help" then print_help()
  elseif cmd == "quit" or cmd == "exit" or cmd == "wq" or cmd == "sq" then return true
  elseif cmd == "tools" then
    io.write(bog.tools.report(rest ~= "" and { name = rest } or {}), "\n")
  elseif cmd == "doctor" then
    io.write((bog.lifecycle.doctor()))
  elseif cmd == "memory" then
    io.write(bog.memory.index_text(), "\n")
  elseif cmd == "handoff" then
    io.write(require("handoff").command(rest), "\n")
  elseif cmd == "sessions" then
    -- Grouped by project, the sidebar's shape: each chat appears once, the
    -- open one starred. Opening a chat switches to its project.
    local proj = require "project"
    -- what is waiting to be taken comes first: it is work, not history
    local okh, inbox = pcall(function() return require("handoff").inbox() end)
    if okh and #inbox > 0 then
      io.write("handoffs for you\n")
      for _, h in ipairs(inbox) do io.write("  ", require("handoff").line(h), "\n") end
      io.write("(`/handoff accept <id>` takes one)\n\n")
    end
    local cur = (bog.active_session() or {}).id
    local function row(s)
      io.write(string.format("  %s%4d  %s  %s\n", s.id == cur and "*" or " ",
        s.id, os.date("%m-%d %H:%M", s.updated), s.title or "(untitled)"))
    end
    for _, p in ipairs(proj.list()) do
      if p.name ~= proj.GLOBAL then
        local rows = bog.store.sess_list_in(p.name, 10)
        if #rows > 0 then
          local label = (p.label and p.label ~= "" and p.label) or p.name
          io.write(label, p.name == proj.current() and "   <- current\n" or "\n")
          for _, s in ipairs(rows) do row(s) end
        end
      end
    end
    local loose = bog.store.sess_list_in(nil, 10)
    if #loose > 0 then
      io.write("loose chats\n")
      for _, s in ipairs(loose) do row(s) end
    end
    io.write("(`/resume <id>` opens one and switches to its project)\n")
  elseif cmd == "resume" then
    local id = tonumber(rest)
    if id and require("sessionend").switch(id, bog.resume_session) then
      io.write("resumed session ", id, " (", tostring(#bog.active_session().messages), " messages)\n")
    else
      io.write("no such session: ", tostring(rest), "\n")
    end
  elseif cmd == "reload" then
    local ok, err = bog.reload()
    io.write(ok and "reloaded.\n" or ("reload failed:\n" .. err .. "\n"))
  elseif cmd == "ext" then
    -- /ext [list] | unload NAME | reload NAME (lua/ext.lua): an extension's
    -- registrations go with it, and a reload that fails keeps the old copy.
    local ext = require("ext")
    local verb, name = rest:match("^(%S*)%s*(.-)%s*$")
    if verb == "unload" or verb == "reload" then
      local ok, err = ext[verb](name, bog)
      io.write(ok and (verb .. "ed " .. name .. (err and (" (" .. err .. ")") or "") .. "\n")
        or (verb .. " failed: " .. tostring(err) .. "\n"))
    else
      if bog.safe_mode then io.write("safe mode: no extensions are loaded this run\n") end
      local any = false
      for _, r in ipairs(bog.extensions or {}) do
        any = true
        io.write(string.format("  %-20s %s (%s)%s\n", r.name,
          r.unloaded and "unloaded" or (r.ok and ("gen " .. tostring(r.generation)) or "FAILED"),
          r.source, r.ok and not r.unloaded and ext.summary(r.name) and (": " .. ext.summary(r.name))
            or (r.error and (": " .. r.error) or "")))
      end
      if not any then io.write("no extensions loaded\n") end
    end
  elseif cmd == "trust" then
    -- /trust [sandboxed|full] -- how model-authored skill code runs.
    local no = rest == "full" and bog.events and bog.events.ask("skill:trust", { trust = rest }, { fail_closed = true })
    if no == "deny" or type(no) == "table" and no.deny then
      io.write(COL.err, "skill trust stays ", bog.skill_trust, COL.reset, ": ",
        tostring(type(no) == "table" and no.reason or "refused by a handler"), "\n")
    elseif rest == "full" or rest == "sandboxed" then
      bog.skill_trust = rest
      pcall(function() require("tools").materialize_skills() end) -- recompile at the new trust
      if rest == "full" then
        io.write(COL.err, "skill trust = FULL", COL.reset,
          ": model-authored skill code now runs with full io/os/network, no budget.\n")
      else
        io.write("skill trust = sandboxed (model skill code is capability-limited + budgeted).\n")
      end
    else
      io.write("skill trust = ", bog.skill_trust,
        "   (/trust full  |  /trust sandboxed)\n")
    end
  elseif cmd == "reset" then
    boggart.reset_target = rest ~= "" and rest or ""
    do_reset()
    bog.reload()
  elseif cmd == "mcp" then
    -- /mcp [list] | reconnect NAME | approve NAME | deny NAME | auth NAME (BPROJ-11/12):
    -- the configured servers and their state, never env or header values.
    local what, val = rest:match("^(%S*)%s*(%S*)")
    if what == "" or what == "list" then
      local rows = bog.mcphost.servers()
      if #rows == 0 then io.write("(no MCP servers configured)\n") end
      for _, r in ipairs(rows) do
        io.write(string.format("  %-28s %-16s %s%s  %s\n", tostring(r.name), tostring(r.source),
          tostring(r.state), r.tools and (" " .. r.tools .. " tools") or "", r.where or ""))
        if r.reason and r.state ~= "connected" then io.write("      ", r.reason, "\n") end
        if r.review and r.state ~= "connected" then io.write("      ", r.review, "\n") end
      end
    elseif what == "reconnect" and val ~= "" then
      local names, err = bog.mcphost.reconnect(val)
      io.write(names and string.format("reconnected '%s' (%d tools)\n", val, #names)
        or ("reconnect failed: " .. tostring(err) .. "\n"))
    elseif (what == "approve" or what == "deny") and val ~= "" then
      local ok, names, why = bog.mcphost.decide(val, what)
      if not ok then io.write(tostring(names), "\n")
      elseif what == "deny" then io.write("denied '", val, "' for this repository\n")
      elseif names then io.write(string.format("approved '%s'; connected (%d tools)\n", val, #names))
      else io.write("approved '", val, "'; connect failed: ", tostring(why), "\n") end
    elseif what == "auth" and val ~= "" then
      -- OAuth sign-in without leaving the session (BBONE-151): the browser or
      -- the device code finishes it while the session keeps running, and the
      -- server reconnects when it does. --logout revokes and forgets.
      local flags = rest:match("^%S+%s+%S+%s*(.*)$") or ""
      if flags:find("%-%-logout") or flags:find("%-%-status") then
        local cli = require("mcpcli")
        local spec, why = cli.oauth_server(val)
        if not spec then io.write("mcp auth: ", tostring(why), "\n")
        elseif flags:find("%-%-status") then
          io.write(val, ": ", require("mcpoauth").status(spec.url), "\n")
        else
          local had, revoked, failed = require("mcpoauth").logout(spec.url)
          if had == nil then io.write("mcp auth: ", tostring(revoked), "\n")
          else
            pcall(bog.mcphost.signed_out, val)
            io.write(cli.logout_line(val, had, revoked, failed), "\n")
          end
        end
      else
        local h, why = bog.mcphost.start_auth(val, { device = flags:find("%-%-device") ~= nil })
        if not h then io.write("mcp auth: ", tostring(why), "\n")
        elseif h.user_code then
          io.write(string.format("To sign in to %s, open %s and enter the code %s\n"
            .. "(the session keeps running; '%s' reconnects when you finish)\n", val, h.verification_uri, h.user_code, val))
        else
          io.write("To sign in to ", val, ", open this URL in a browser (trying to open it for you):\n  ",
            h.authorize_url, "\n(the session keeps running; '", val, "' reconnects when you finish)\n")
          require("mcpoauth").open_browser(h.authorize_url)
        end
      end
    elseif what == "prompts" and val ~= "" then
      -- a server's prompts, each run as /mcp:<server>:<prompt> key=value ...
      local list, err = bog.mcphost.prompts(val)
      if not list then io.write(tostring(err), "\n")
      elseif #list == 0 then io.write("(server ", val, " offers no prompts)\n") end
      for _, pr in ipairs(list or {}) do
        local args = {}
        for _, a in ipairs(type(pr.arguments) == "table" and pr.arguments or {}) do
          args[#args + 1] = tostring(a.name) .. (a.required and "=" or "=?")
        end
        io.write(string.format("  /mcp:%s:%s %s  %s\n", val, tostring(pr.name), table.concat(args, " "),
          tostring(pr.description or "")))
      end
    else
      io.write("usage: /mcp [list] | /mcp reconnect NAME | /mcp approve NAME | /mcp deny NAME"
        .. " | /mcp auth NAME [--device|--status|--logout]"
        .. " | /mcp prompts NAME | /mcp:<server>:<prompt> key=value ...\n")
    end
  elseif cmd == "api" then
    -- /api: imported OpenAPI providers and the recipe catalog (BBONE-113).
    io.write(require("apiproviders").cli(rest), "\n")
  elseif cmd:match("^mcp:") then
    -- An MCP prompt (BPROJ-14): the server expands it, and the expansion is
    -- the next user message -- prompts are the user's to pick, not the model's.
    local text, err = bog.mcphost.prompt_command(line)
    if not text then io.write(tostring(err), "\n")
    else return { run = text } end
  elseif cmd == "auth" then
    local what, val = rest:match("^(%S*)%s*(.*)$")
    local MAP = { key = "api_key", url = "base_url", model = "model", wire = "wire" }
    if what == "" or what == "show" then
      -- Credentials live in C (src/lauth.c); the key is write-only from here,
      -- so this shows a mask the C side produces rather than the value.
      local masked, src = auth.masked()
      io.write("credentials (", auth.path(), ", chmod 0600):\n")
      io.write(string.format("  key    %s%s\n", masked,
        src == "environment" and "  (from ANTHROPIC_API_KEY)" or ""))
      io.write(string.format("  url    %s\n", auth.base_url() or "(unset)"))
      io.write(string.format("  model  %s\n", auth.model() or "(unset)"))
      io.write(string.format("  wire   %s\n", auth.wire() or "anthropic (default)"))
      if auth.storage then
        local st = auth.storage()
        io.write(string.format("  store  %s%s\n", st.format,
          st.locked and ("  LOCKED: " .. tostring(st.reason))
          or (st.format == "encrypted" and ("  (key: " .. st.key .. ")") or "")))
      end
      io.write("environment overrides anything stored here.\n")
      io.write("  /auth key <k> | /auth key <provider> <k> | /auth url <u> | /auth model <m> | /auth wire <openai|anthropic|responses> | /auth clear [what]\n")
    elseif what == "clear" then
      if val ~= "" and MAP[val] then auth.clear(MAP[val]); io.write("cleared ", val, "\n")
      else auth.clear(); io.write("cleared all stored credentials\n") end
      bog.api.forget_auth()
    elseif what == "wire" and val ~= "" and val ~= "openai" and val ~= "anthropic" and val ~= "responses" then
      io.write("usage: /auth wire <openai|anthropic|responses>\n")
    elseif what == "key" then
      -- `/auth key <k>` stores for the CURRENT endpoint; naming a provider stores
      -- for one you are not pointed at. The provider may be EITHER token, since
      -- the hint has read both ways: `/auth key deepseek <k>` and `/auth key <k>
      -- deepseek` both work. Without a named provider the slot is the current
      -- endpoint, so a bare DeepSeek key on Anthropic lands in the wrong slot.
      local provs = (bog.api.providers and bog.api.providers()) or {}
      local a, b = val:match("^(%S+)%s+(%S+)%s*$")
      local prov, key
      if a and b then
        if provs[a] then prov, key = a, b
        elseif provs[b] then prov, key = b, a end
      end
      if prov then
        auth.set("api_key", key, provs[prov].key_slot or prov)
        bog.api.forget_auth()
        io.write("stored key for ", prov, "\n")
      elseif val == "" then
        io.write("usage: /auth key <k>   (current endpoint)  |  /auth key <provider> <k>\n")
      else
        auth.set("api_key", val)
        bog.api.forget_auth()
        io.write("stored key for the current endpoint (",
          auth.base_url() or "Anthropic default", ")\n")
        io.write("  for another provider: /auth key <provider> <key>\n")
      end
    elseif MAP[what] then
      if val == "" then io.write("usage: /auth ", what, " <value>\n")
      else
        auth.set(MAP[what], val)
        -- Headers are cached after the first request, so a credential set
        -- mid-session would otherwise not take effect until restart.
        bog.api.forget_auth()
        io.write("stored ", what, " = ", val, "\n")
        if what == "model" then bog.set_model(val) end
      end
    else
      io.write("usage: /auth [show] | /auth key <k> | /auth url <u> | /auth model <m> | /auth clear\n")
    end
  elseif cmd == "model" or cmd == "models" then
    -- The offered list: provider-table models + the running one + preset models,
    -- deduped and sorted, so you can pick by NUMBER.
    local function model_list()
      local seen, out = {}, {}
      local function add(m) if type(m) == "string" and m ~= "" and not seen[m] then seen[m] = true; out[#out + 1] = m end end
      -- The catalog first: it is where models live now, and a REPL that offered
      -- a different set from `boggart models` and the studio picker was the
      -- kind of inconsistency that makes an app feel unfinished.
      local okc, cat = pcall(require, "catalog")
      if okc then for _, m in ipairs(cat.models{}) do add(m.id) end end
      local ok, provs = pcall(bog.api.providers)
      if ok then for _, p in pairs(provs or {}) do for _, m in ipairs(p.models or {}) do add(m) end end end
      add(bog.api.status().model)
      local okp, ps = pcall(function() return require("presets").load() end)
      if okp then for _, p in pairs(ps or {}) do add(p.model) end end
      table.sort(out); return out
    end
    local list = model_list()
    -- `/models` (plural) is the CATALOG: providers, which of them you can
    -- actually use, and what each role points at -- the same three questions
    -- `boggart models` answers, because asking them from inside the REPL should
    -- not need a second program.
    if cmd == "models" then
      local okc, cat = pcall(require, "catalog")
      if okc then
        local roles = cat.roles()
        local rnames = {}
        for n in pairs(roles) do rnames[#rnames + 1] = n end
        table.sort(rnames)
        if #rnames > 0 then
          io.write("roles\n")
          for _, n in ipairs(rnames) do
            io.write(string.format("  %-12s %s\n", n, table.concat(roles[n], " -> ")))
          end
        end
        io.write("providers  (key = a credential is stored)\n")
        for _, p in ipairs(cat.providers()) do
          local keyed = auth.has_key and auth.has_key(p.key_slot or p.name)
          io.write(string.format("  %-14s %-9s %-4s %s\n",
            p.name, p.wire or "?", keyed and "key" or "-", p.url or ""))
        end
        io.write(string.format("\n%d models catalogued -- /model to switch, "
          .. "`boggart models refresh` to update\n", #cat.models{}))
      end
    elseif rest == "" then
      local cur = bog.api.status().model
      io.write("models (", #list, ") -- /model <n> to jump, or /model <name|preset>:\n")
      for i, m in ipairs(list) do
        io.write(string.format("  %2d. %s%s\n", i, m, (m == cur) and "   <- current" or ""))
      end
    else
      -- A NUMBER jumps to that entry; else a saved preset; else a raw model id.
      local n = tonumber(rest)
      if n and list[n] then bog.set_model(list[n])
      elseif require("presets").load()[rest] then
        local presets = require("presets")
        local up, why = presets.check(presets.load()[rest])
        if not up then
          io.write(why, "\nstill on ", tostring(bog.api.status().model),
            "; `/endpoint ", rest, "` switches without asking\n")
          return
        end
        presets.apply(rest); io.write("switched to preset '", rest, "'\n", why and why .. "\n" or "")
      else
        local route = require("route")
        if not route.known(rest) then
          local near = route.nearest(rest, 3)
          io.write("no provider or preset here has a model called ", rest, "; it is sent as it is",
            #near > 0 and ". Closest: " .. table.concat(near, ", ") or "", "\n")
        end
        bog.set_model(rest)
      end
      local s = bog.api.status()
      local where = s.is_local and ("local  " .. s.host) or (s.provider .. "  (remote)")
      io.write(string.format("model     %s\nrunning   %s\nendpoint  %s\n", s.model, where, s.endpoint))
    end
  elseif cmd == "project" or cmd == "projects" then
    -- The unit of context: what boggart knows and where it works.
    -- docs/projects.md has the model; this is the door to it in the REPL and
    -- the cTUI (both take slash commands through the same registry).
    local proj = require "project"
    local sub, arg = rest:match("^(%S*)%s*(.*)$")

    if sub == "" or sub == "list" then
      local cur = proj.current()
      for _, p in ipairs(proj.list()) do
        local mark = (p.name == cur) and " <- current" or ""
        local where = (#p.roots > 0) and ("  " .. table.concat(p.roots, ", ")) or ""
        io.write(string.format("  %-16s %s%s\n", p.name, p.label or "", where .. mark))
      end
      if cur == proj.GLOBAL then
        io.write("\nin `global` -- loose chat, readable from every project.\n"
          .. "`/project new <name> [dir]` starts one; `/project <name>` switches.\n")
      end

    elseif sub == "new" then
      local name, dirs = arg:match("^(%S+)%s*(.*)$")
      if not name then io.write("usage: /project new <name> [dir ...]\n")
      else
        local roots = {}
        for d in (dirs or ""):gmatch("%S+") do roots[#roots + 1] = d end
        if #roots == 0 and dirs == "" then roots = { "." } end
        local p, err = proj.create(name, roots)
        if not p then io.write("cannot: ", tostring(err), "\n")
        else
          proj.switch(p.name)
          io.write("created and switched to '", p.name, "'",
            #p.roots > 0 and ("  roots: " .. table.concat(p.roots, ", ")) or "", "\n")
        end
      end

    elseif sub == "root" then
      local roots, err = proj.add_root(nil, arg ~= "" and arg or ".")
      if not roots then io.write("cannot: ", tostring(err), "\n")
      else io.write("roots: ", table.concat(roots, ", "), "\n") end

    elseif sub == "assign" then
      -- Move a chat into this project, retroactively.
      local id = tonumber(arg) or (bog.active_session() or {}).id
      if not id then io.write("usage: /project assign [session-id]\n")
      elseif bog.store.sess_assign(id, proj.current()) then
        io.write("session ", tostring(id), " -> ", proj.current(), "\n")
      else io.write("no session ", tostring(id), "\n") end

    elseif sub == "forget" then
      if arg == "" then io.write("usage: /project forget <memory title>\n")
      elseif bog.memory.forget(arg) then
        io.write("forgotten in ", proj.current(), ": ", arg, "\n")
      else io.write("no memory called '", arg, "' in ", proj.current(), "\n") end

    elseif sub == "promote" then
      if arg == "" then io.write("usage: /project promote <memory title>\n")
      elseif bog.memory.promote(arg) then
        io.write("promoted to global: ", arg, "\n")
      else io.write("no memory called '", arg, "' in this project\n") end

    elseif sub == "manifest" then
      if arg == "read" or arg == "check" then
        local rep, err = proj.reconcile_report()
        io.write(rep or ("no manifest: " .. tostring(err)), "\n")
      else
        local path, err = proj.write_manifest()
        if not path then io.write("cannot: ", tostring(err), "\n")
        else io.write("wrote ", path, "\n") end
        -- `carry`: the keyed skills' bodies go beside it, so a clone alone
        -- is enough for `/project sync` to install them (BTEAM-84)
        if path and arg == "carry" then
          local carried, refused = proj.carry_skills()
          io.write("carried ", #(carried or {}), " skill(s)",
            #(carried or {}) > 0 and (": " .. table.concat(carried, ", ")) or "", "\n")
          for _, r in ipairs(refused or {}) do io.write("  not carried: ", r.name, " (", tostring(r.why), ")\n") end
        end
      end

    elseif sub == "sync" then
      -- This machine made to match a checkout's manifest: the project, its
      -- roots, and the skills it names (installed when carried as data).
      local rep, err = proj.sync(arg ~= "" and arg or nil, { switch = true })
      if not rep then io.write("cannot: ", tostring(err), "\n")
      else io.write(proj.sync_text(rep), "\n") end

    elseif sub == "share" then
      -- Share the current project with a team through the team binding.
      if arg == "" then io.write("usage: /project share <team>\n")
      else
        local r, err = proj.share(nil, arg)
        if not r then io.write("cannot: ", tostring(err), "\n")
        else
          io.write("shared '", r.project, "' with ", r.team, "; skills: ",
            #r.skills > 0 and table.concat(r.skills, ", ") or "none", "\n")
          for _, x in ipairs(r.refused) do io.write("  not shared: ", x.name, " (", tostring(x.why), ")\n") end
          io.write("commit .boggart/team so your team's next pull brings it\n")
        end
      end

    elseif sub == "team" then
      -- The team projects you can see, made local (rooted at this checkout).
      local reps, err = proj.sync_team()
      if not reps then io.write("cannot: ", tostring(err), "\n")
      elseif #reps == 0 then io.write("no team projects visible to you in this checkout's .boggart/team\n")
      else
        for _, r in ipairs(reps) do
          io.write(string.format("  %-16s %s  teams: %s%s\n", r.name, r.created and "created" or "here",
            table.concat(r.teams or {}, ","), #r.missing > 0 and ("  missing: " .. table.concat(r.missing, ", ")) or ""))
        end
      end

    elseif sub == "skill" then
      -- Key a skill to this project, so it travels in the manifest.
      if arg == "" then
        local sk = require("skills")
        for name, owners in pairs(sk.project_keys()) do
          io.write(string.format("  %-20s %s\n", name, table.concat(owners, ", ")))
        end
      else
        local list = require("skills").key_to_project(arg, proj.current())
        io.write(arg, " -> ", table.concat(list or {}, ", "), "\n")
      end

    elseif sub == "delete" or sub == "rm" then
      local moved, err = proj.delete(arg)
      if not moved then io.write("cannot: ", tostring(err), "\n")
      else io.write("deleted '", arg, "'; ", tostring(moved),
        " chat(s)/memory(ies) moved to global\n") end

    else
      local p, err = proj.switch(sub)
      if not p then io.write(tostring(err), "\n")
      else
        io.write("project: ", p.name,
          #(p.roots or {}) > 0 and ("  " .. table.concat(p.roots, ", ")) or "", "\n")
      end
    end

  elseif cmd == "endpoint" or cmd == "preset" then
    local sub, arg = rest:match("^(%S*)%s*(.*)$")
    local presets = require("presets")
    if sub == "" or sub == "list" then
      local names, t = presets.list()
      local cur = auth.base_url()
      io.write("endpoint presets (", #names, "):\n")
      for _, n in ipairs(names) do
        local p = t[n]
        io.write(string.format("  %-14s %-26s wire=%-9s model=%s%s%s\n", n,
          p.url or "(anthropic cloud)", p.wire or "anthropic", p.model or "?",
          (p.url == cur) and "  *" or "",
          p.readonly and string.format("  (from %s, active: %s)", p.source, tostring(p.active)) or ""))
      end
      if #names == 0 then io.write("  (none yet)\n") end
      io.write("  /endpoint save <name>   store the current url+wire+model\n")
      io.write("  /endpoint <name>        switch to it   |   /endpoint rm <name>\n")
    elseif sub == "save" then
      if arg == "" then io.write("usage: /endpoint save <name>\n")
      else
        local p = presets.put(arg)
        io.write(string.format("saved '%s' = %s  wire=%s  model=%s\n", arg,
          p.url or "(anthropic cloud)", p.wire, p.model or "?"))
      end
    elseif sub == "rm" or sub == "remove" or sub == "delete" then
      io.write(presets.remove(arg) and ("removed '" .. arg .. "'\n")
        or presets.load()[arg] and ("'" .. arg .. "' comes from " .. presets.load()[arg].source .. ", not from your presets\n")
        or ("no such preset: " .. arg .. "\n"))
    else
      local p = presets.apply(sub)
      if p then
        bog.api.forget_auth()
        io.write(string.format("switched to '%s': %s  wire=%s  model=%s\n", sub,
          p.url or "(anthropic cloud)", p.wire or "anthropic", p.model or "?"))
      else
        io.write("no such preset: ", sub, "  (/endpoint list)\n")
      end
    end
  elseif cmd == "effort" then
    -- Reasoning effort for models that support it (deepseek, gpt-oss, o-series).
    -- Session-scoped; a preset can carry one so it restores on switch.
    -- minimal|low|medium|high everywhere; xhigh|max are Anthropic-only (Sonnet 5
    -- et al.) and clamp to high on the OpenAI/Responses wires.
    local LEVELS = { minimal = true, low = true, medium = true, high = true, xhigh = true, max = true }
    local v = rest:lower()
    if rest == "" then
      io.write("reasoning effort: ", tostring(bog.session.effort or "(server default)"),
        "\n  /effort <minimal|low|medium|high|xhigh|max>   (or 'none' to clear)\n")
    elseif v == "none" or v == "off" or v == "default" or v == "clear" then
      bog.session.effort = nil; io.write("effort cleared (server default)\n")
    elseif LEVELS[v] then
      bog.session.effort = v; io.write("effort -> ", v, "\n")
    else
      io.write("usage: /effort <minimal|low|medium|high|xhigh|max|none>\n")
    end
  elseif cmd == "agents" or cmd == "fleet" or cmd == "swarm" then
    -- Live fleet status. The scheduler's actors ARE the agents (the coordinator
    -- plus any spawned sub-agents); the store carries their title + model. When
    -- nothing is mid-turn there are no actors, which is the honest answer.
    local actors = (bog.sched and bog.sched.actors) or {}
    if #actors == 0 then
      io.write("no agents running.\n")
    else
      local meta = {}
      pcall(function()
        for _, r in ipairs(bog.store.thread_list(true) or {}) do meta[r.id] = r end
      end)
      -- io/proc/runnable = doing work (a request in flight or ready to run);
      -- recv = idle, waiting on a bus message. paused / approve? are user-gated.
      local WORKING = { io = true, proc = true, runnable = true }
      local nwork, nwait, npause, napprove = 0, 0, 0, 0
      local out = {}
      for _, a in ipairs(actors) do
        local ap = bog.approvals and bog.approvals.get and bog.approvals.get(a.id)
        local state
        if a.paused then state, npause = "paused", npause + 1
        elseif ap and ap.decision == nil then state, napprove = "approve?", napprove + 1
        elseif WORKING[a.status] then state, nwork = "working", nwork + 1
        else state, nwait = "waiting", nwait + 1 end
        local m = meta[a.id] or {}
        out[#out + 1] = string.format("  %-10s %-9s %-16s %s%s",
          tostring(a.id):sub(1, 10), state, tostring(m.model or "-"),
          m.title and ('"' .. tostring(m.title):gsub("%s+", " "):sub(1, 40) .. '"') or "",
          m.parent_id and ("  \u{2514} child of " .. tostring(m.parent_id):sub(1, 8)) or "")
      end
      io.write(string.format("agents: %d total  --  %d working, %d waiting, %d paused%s\n",
        #actors, nwork, nwait, npause,
        napprove > 0 and string.format(", %d awaiting approval", napprove) or ""))
      for _, line in ipairs(out) do io.write(line, "\n") end
    end
  elseif cmd == "perf" then
    -- How long the shared event loop is being held, by what, and memory
    -- (lua/looplag.lua): the numbers every perf change is judged by.
    io.write(require("looplag").report(), "\n")
  elseif cmd == "kpis" then
    -- The reliability scoreboard for the active run: computed from the telemetry
    -- records, so "how good was that" is a number, not a vibe.
    local sess = (bog.active_session and bog.active_session()) or bog.session
    local k = bog.telemetry and sess and bog.telemetry.kpis(sess.id)
    if not k or ((k.turns or 0) == 0 and (k.agents or 0) == 0) then
      io.write("no telemetry recorded yet for this run.\n")
    else
      io.write(string.format("run %s: %d turns, %d tool-calls, %d output tokens%s\n",
        tostring(sess.id), k.turns or 0, k.tool_calls or 0, k.out_tokens or 0,
        k.think_output_ratio and string.format("  (think:output %.1f)", k.think_output_ratio) or ""))
      if k.cache_hit_rate then
        io.write(string.format("prompt cache: %.0f%% of prompt tokens from cache  (%d read, %d written, %d fresh)\n",
          100 * k.cache_hit_rate, k.cache_read or 0, k.cache_write or 0, k.in_tokens or 0))
      end
      if (k.agents or 0) > 0 then
        io.write(string.format("fleet: %d agents  --  %d delivered (%.0f%%), %d false-success, %s tokens/artifact\n",
          k.agents, k.delivered or 0, 100 * (k.deliverable_rate or 0), k.false_success or 0,
          k.tokens_per_artifact and string.format("%.0f", k.tokens_per_artifact) or "-"))
      end
      local d = k.decisions or {}
      if (d.allow or 0) + (d.deny or 0) > 0 then
        io.write(string.format("gated decisions: %d allowed, %d denied\n", d.allow or 0, d.deny or 0))
      end
    end
  elseif cmd == "trace" then
    -- Watch the fabric bus live: /trace [pattern]  (default "*"),  /trace off.
    local tr = require("trace")
    if rest == "off" or rest == "stop" then
      io.write(string.format("trace off -- %d event%s seen\n", tr.count(),
        tr.count() == 1 and "" or "s"))
      tr.stop()
    else
      local pat = (rest ~= "" and rest) or "*"
      local h, err = tr.start(pat)
      if h then io.write("tracing " .. pat .. " -- /trace off to stop\n")
      else io.write("trace: " .. tostring(err) .. "\n") end
    end
  elseif cmd == "tracker" then
    -- The built-in tracker, drawn for reading (lua/tracker_view.lua):
    -- /tracker, /tracker <PROJECT> [done|tree], /tracker <KEY-1>,
    -- /tracker backend native|station, /tracker import [path].
    local w = 80
    local okt, tw = pcall(function() return rawget(_G, "term") and term.size and term.size() end)
    if okt and tonumber(tw) then w = math.max(40, math.min(tonumber(tw), 120)) end
    local okv, out = pcall(require("tracker_view").command, rest, w)
    io.write(okv and out or ("tracker: " .. tostring(out)), "\n")
  elseif cmd == "story" then
    -- The story module (lua/story/): /story, /story chapters [book],
    -- /story <noun> <action> key=value ... (any `story` tool call).
    local w = 80
    local okt, tw = pcall(function() return rawget(_G, "term") and term.size and term.size() end)
    if okt and tonumber(tw) then w = math.max(40, math.min(tonumber(tw), 120)) end
    -- typed at the prompt, so the author's -- unless this whole process was
    -- started from an agent's shell (`boggart -p "/story ..."` via bash)
    local okv, out = pcall(function()
      return require("story").command(rest, w, { author = not require("story.view").agent_invoked() })
    end)
    io.write(okv and out or ("story: " .. tostring(out)), "\n")
  elseif cmd == "station" then
    -- LLM Station over ZMQ (lua/stationlink.lua): /station shows the link;
    -- start|stop|restart manage this workspace's daemon; autostart on|off
    -- has boggart launch it the first time anything wants it.
    local stn = require("stationlink")
    local a, b = rest:match("^(%S*)%s*(.*)$")
    local function show()
      local s = stn.status()
      io.write(string.format("station: %s%s\n", s.up and "up " or "down",
        s.up and ("(" .. tostring(s.endpoint) .. ")")
          or (" -- " .. tostring(s.why_disabled or s.why_down or "?"))))
      io.write(string.format("  binary: %s   autostart: %s   search routing: %s\n",
        s.binary and (s.binary .. " (" .. tostring(s.source) .. ")") or "llm-station not installed",
        s.autostart and "on" or "off",
        (s.up and os.getenv("BOGGART_STATION_SEARCH") ~= "0") and "on" or "off"))
      local d = s.daemon
      if d and d.pid then
        io.write(string.format("  daemon: %s, pid %d%s\n",
          d.owner == "boggart" and "Boggart-owned" or "external (not stopped or restarted by boggart)",
          d.pid, d.cmdline and ("  " .. d.cmdline) or ""))
      end
      io.write(string.format("  requests: %d in flight, %d cancelled, %d uncertain, %d reconciled\n",
        s.inflight or 0, s.cancelled or 0, s.uncertain or 0, s.reconciled or 0))
      local st = require("searchroute").stats
      io.write(string.format("  searches this session: %d via station, %d fell back\n", st.routed, st.failed))
    end
    if a == "" or a == "status" then show()
    elseif a == "start" or a == "restart" then
      local refused
      if a == "restart" then
        local ok, why = stn.stop()
        -- an external daemon is never restarted: other clients share it
        if not ok and tostring(why):match("^refusing") then refused = why end
      end
      if refused then io.write("station: " .. refused .. "\n") else
      io.write("station: starting llm-station for " .. sys.cwd() .. " ...\n")
      local ok, how = stn.start()
      io.write(ok and ("station: " .. how .. "\n") or ("station: " .. tostring(how) .. "\n"))
      end
    elseif a == "stop" then
      local ok, why = stn.stop()
      io.write(ok and "station: stopped\n" or ("station: " .. tostring(why) .. "\n"))
    elseif a == "autostart" and (b == "on" or b == "off") then
      local ok, why = stn.set_autostart(b == "on")
      io.write(ok ~= nil and ("station autostart " .. b .. "\n") or ("station: " .. tostring(why) .. "\n"))
    else
      io.write("usage: /station [status|start|stop|restart|autostart on|off]\n")
    end
  elseif cmd == "judge" then
    -- The decision router (lua/judge.lua): /judge shows where small discrete
    -- decisions go; /judge auto|jev|chat|off picks; /judge min <0..1> sets the
    -- confidence below which a jev answer is re-asked of the chat model.
    local jd = bog.judge
    local a, b = rest:match("^(%S+)%s*(.*)$")
    if not a or a == "" then
      io.write(jd.describe(), "\n")
    elseif a == "min" then
      local v, e = jd.set_min_confidence(b)
      io.write(v and ("judge min_confidence = " .. tostring(v) .. "\n") or ("judge: " .. e .. "\n"))
    elseif a == "backend" then
      -- which model answers as jev: TypeSafe's hosted one or a local server
      local v, e = jd.set_jev_backend(b)
      io.write(v and (jd.describe() .. "\n") or ("judge: " .. e .. "\n"))
    elseif a == "local" then
      local url, model, wire = b:match("^(%S*)%s*(%S*)%s*(%S*)")
      -- a lone wire name after the url is the wire, not a model called that
      if wire == "" and (model == "logprobs" or model == "systemone") then model, wire = "", model end
      local v, e = jd.set_local(url, model ~= "" and model or nil, wire ~= "" and wire or nil)
      io.write(v and (jd.describe() .. "\n") or ("judge: " .. e .. "\n"))
    else
      local v, e = jd.set_backend(a)
      io.write(v and (jd.describe() .. "\n") or ("judge: " .. e .. "\n"))
    end
  elseif cmd == "ladder" then
    -- The tier ladder (lua/ladder.lua): which decision sites may be answered
    -- below the chat model. Every site is off until switched on.
    io.write(bog.ladder.command(rest), "\n")
  elseif cmd == "harden" then
    io.write(bog.harden.command(rest), "\n")
  elseif cmd == "learn" then
    -- The learning pipeline's switch (lua/learning/runtime.lua): off by default.
    io.write(bog.learning.command(rest), "\n")
  elseif cmd == "image" then
    -- /image <path> [prompt]: send an image with the prompt (BBENCH-29). The
    -- bytes go to the image store; the turn's user message carries the image
    -- block (a model without images gets a placeholder on its wire).
    local path, text = rest:match("^(%S+)%s*(.*)$")
    if not path then io.write("usage: /image <path> [prompt]\n"); return false end
    local marker, mt, n = require("images").load_file(path)
    if not marker then io.write("image: " .. tostring(n) .. "\n"); return false end
    io.write(string.format("attached %s (%s, %d bytes)\n", path, mt, n))
    return { run = (text ~= "" and text or "Look at this image.") .. "\n" .. marker }
  elseif cmd == "turns" or cmd == "revert" then
    -- The turns of the thread this conversation belongs to, and revert
    -- (BMUX-141): files and conversation back to the end of a turn together,
    -- through the same threadops.revert the serve's route uses.
    --   /turns                     each turn: n, checkpoint sha, messages
    --   /revert [N] [force] [discard] [files] back to turn N (default: the
    --                              turn before the newest); force drops unpushed
    --                              commits, discard drops edits no turn made
    --                              (BMUX-269: separate answers), files restores
    --                              the files alone
    --                              when the conversation was compacted or
    --                              rewritten since
    local T, TS = require("threadops"), require("threadstore")
    local sess = (bog.active_session and bog.active_session()) or bog.session
    local row = T.current() and TS.get(T.current())
    if not row and sess and sess.id ~= nil then row = TS.by_session(tonumber(sess.id) or sess.id) end
    if not row then
      io.write("this conversation is not a thread (boggart thread new opens one)\n")
    else
      local list = T.turns(row.id) or {}
      if cmd == "turns" then
        if #list == 0 then io.write("no turns recorded for thread " .. row.id .. "\n") end
        for _, t in ipairs(list) do
          io.write(string.format("  turn %d  %s  %d message%s%s\n", t.n, tostring(t.sha or ""):sub(1, 7),
            t.messages or 0, t.messages == 1 and "" or "s", t.n == 0 and "  (start)" or ""))
        end
      else
        local args = {}
        for w in rest:gmatch("%S+") do args[w] = true; args[#args + 1] = w end
        local last = list[#list] and list[#list].n or 0
        local n = math.tointeger(tonumber(args[1] or "")) or (last - 1)
        if n < 0 then
          io.write("nothing to revert: thread " .. row.id .. " has no finished turn\n")
        else
          local r, code, why = T.revert(row.id, n, { force = args.force, discard_foreign = args.discard, files_only = args.files })
          if r then
            io.write(string.format("reverted to turn %d (%s)%s; the state before is kept at %s\n", n,
              tostring(r.sha or ""):sub(1, 7), r.files_only and ", files only (the conversation is kept)" or "",
              tostring(r.safety_ref)))
          else
            io.write("revert: " .. tostring(why) .. " (" .. tostring(code) .. ")\n")
            if code == "tree_changed" then io.write("  /revert " .. n .. " discard reverts anyway (drops those edits)\n")
            elseif code == "unpushed" then io.write("  /revert " .. n .. " force reverts anyway (drops those commits)\n")
            elseif code == "compacted" or code == "rewritten" then io.write("  /revert " .. n .. " files restores the files alone\n") end
          end
        end
      end
    end
  elseif cmd == "fork" then
    -- Branch the active session: a new session seeded with a copy of this one's
    -- transcript, so you can explore a divergent path without disturbing the
    -- original. Recorded as an event-sourced lane (bog.sessionlog).
    local sess = (bog.active_session and bog.active_session()) or bog.session
    if not (sess and sess.messages) then
      io.write("nothing to fork.\n")
    else
      local title = "fork of " .. tostring(sess.title or sess.id or "session")
      local new_id = bog.store.sess_create(title, sess.model)
      pcall(bog.store.sess_save, new_id, title, sess.model, sess.messages)
      if bog.sessionlog then pcall(bog.sessionlog.append_all, new_id, new_id, sess.messages) end
      io.write(string.format("forked to session %s (%d message%s) -- resume it with /resume %s\n",
        tostring(new_id), #sess.messages, #sess.messages == 1 and "" or "s", tostring(new_id)))
    end
  elseif cmd == "export" then
    -- /export [md|json] [path] (lua/sessexport.lua, BBENCH-30): the open
    -- session as a file; `boggart sessions export` does the same from a shell.
    io.write(require("sessexport").command(rest, bog.active_session and bog.active_session() or bog.session), "\n")
  elseif cmd == "until" or cmd == "react" then
    -- /until <task>                    -- run until the model judges it done
    -- /until <shell-check> :: <task>   -- run until the shell command exits 0
    -- /react is the same supervisor with ReAct-shaped prompts (Thought → Act →
    -- Observe). The inner turn is already that loop via tools; this is the
    -- outer one, with a budget.
    -- Leading --deadline <seconds> / --usd <dollars> bound the goal by wall
    -- clock and estimated spend as well as by turns (BSWARM-46/47).
    local deadline_s, budget_usd
    while true do
      local flag, val, tail = rest:match("^%-%-(%a+)%s+([%d.]+)%s*(.*)$")
      if flag == "deadline" then deadline_s, rest = tonumber(val), tail
      elseif flag == "usd" then budget_usd, rest = tonumber(val), tail
      else break end
    end
    if rest == "" then
      io.write("usage: /" .. cmd .. " [--deadline S] [--usd N] <task>   |   /" .. cmd
        .. " [--deadline S] [--usd N] <shell-check> :: <task>\n")
    else
      local shell, task = rest:match("^(.-)%s*::%s*(.+)$")
      local spec = { task = task or rest, react = (cmd == "react"),
                     deadline_s = deadline_s, budget_usd = budget_usd,
                     on_text = function(t) io.write(t); io.flush() end,
                     -- before the first turn: what it may cost (BMUX-338)
                     on_estimate = function(e)
                       io.write("[", bog.goal.estimate_line(e), "]\n"); io.flush()
                     end }
      if shell and shell ~= "" then spec.done = { shell = shell } end
      -- Stored, so a crash or an unmet goal can be reopened with /goal
      -- (BSWARM-13).
      spec.persist = true
      local r = drive(function() return bog.goal.run(spec) end)
      local why = r.stop == "deadline" and "not met -- deadline passed"
        or r.stop == "budget_usd" and "not met -- USD budget spent"
        or "not met -- budget spent"
      io.write(string.format("\n[goal %s after %d/%d turn(s)]%s\n",
        r.met and "met" or why, r.turns, r.budget,
        r.goal_id and ("  /goal status " .. r.goal_id) or ""))
      if not r.met and r.detail then io.write(tostring(r.detail):sub(1, 300), "\n") end
      bog.save_session()
    end
  elseif cmd == "goal" then
    -- /goal [status|resume|replan] <id>: reopen a stored goal (BSWARM-13/15);
    -- /goal split|retry: one run as independent tasks (BSWARM-11).
    -- Resume and replan are always this explicit act; nothing resumes a goal
    -- on its own.
    local r = require("goalstore").command(rest, function(spec)
      spec.on_text = function(t) io.write(t); io.flush() end
      spec.on_estimate = function(e) io.write("[", bog.goal.estimate_line(e), "]\n"); io.flush() end
      return drive(function() return bog.goal.run(spec) end)
    end)
    io.write(r, "\n")
    if bog.save_session then pcall(bog.save_session) end
  elseif cmd == "status" or cmd == "diff" or cmd == "commit"
      or cmd == "push" or cmd == "pr" or cmd == "sync" then
    -- Common git tasks as slash commands: run git directly, and only fall back
    -- to the model when it fails (see lua/gitcmd.lua). A { run = prompt } return
    -- asks the REPL/cTUI turn driver to hand the failure to the agent.
    local r = drive(function() return require("gitcmd").run(cmd, rest) end)
    if r and r.run then return { run = r.run } end
    if r and r.text and r.text ~= "" then io.write(r.text, "\n") end
  elseif cmd == "dispatch" then
    -- /dispatch [on|off] -- optional auto-routing: hand a request that is
    -- "different enough" to a specialist sub-agent (lua/dispatch.lua).
    if rest == "on" or rest == "off" then bog.dispatch.set(rest == "on") end
    io.write("auto-dispatch = ", bog.dispatch.enabled() and "on" or "off",
      "   (/dispatch on | /dispatch off)\n")
  elseif cmd == "role" then
    -- /role [NAME|off] (lua/roles.lua, BTEAM-69): run this conversation as a
    -- role bundle; the next turn is offered only the role's set.
    io.write(require("roles").command(bog.active_session and bog.active_session() or bog.session, rest), "\n")
  elseif cmd == "autoskills" then
    -- /autoskills [on|off] -- pick each turn's skills by BM25 over its text
    -- when the session has none set (lua/skillrouter.lua). Persists.
    if rest == "on" or rest == "off" then bog.skillrouter.set_auto(rest == "on") end
    local S = bog.active_session and bog.active_session()
    local r = S and S.routed
    io.write("skill auto-routing = ", bog.skillrouter.auto_enabled() and "on" or "off",
      "   (/autoskills on | /autoskills off)\n")
    if r and r.skills then
      io.write("  this session: ", table.concat(r.skills, ", "), "  (", tostring(r.why), ")\n")
    end
  elseif cmd == "new" then
    require("sessionend").leave("new")
    bog.new_session()
    if bog.clear_ui then pcall(bog.clear_ui) end
    io.write("started a new session.\n")
  elseif cmd == "clear" then
    local S = bog.active_session()
    if S then S.messages = {} end
    if bog.clear_ui then pcall(bog.clear_ui) end
    io.write("conversation cleared.\n")
  elseif cmd == "compact" then
    local S = bog.active_session()
    if not S or #(S.messages or {}) == 0 then
      io.write("nothing to compact.\n")
    else
      local okc, err = pcall(drive, function() return bog.api.compact(S, {}) end)
      if not okc then io.write("compaction failed: ", tostring(err), "\n")
      else
        local frac, used = bog.api.context_fraction(S)
        io.write(string.format("compacted -- now %d tokens (%.0f%%)\n",
          used or 0, (frac or 0) * 100))
      end
    end
  elseif cmd == "cost" then
    local S = bog.active_session()
    local frac, used = 0, 0
    pcall(function() frac, used = bog.api.context_fraction(S) end)
    local limit = bog.api.context_limit and bog.api.context_limit(S)
    local dollars
    if bog.api.cost then
      local okd, d = pcall(bog.api.cost, S)
      if okd then dollars = d end
    end
    local money = (dollars == nil) and "local (no per-token cost)"
      or string.format("$%.4f", dollars)
    io.write(string.format("context %s / %s tokens (%d%%) -- %s\n",
      tostring(used or "?"), tostring(limit or "?"),
      math.floor((frac or 0) * 100 + 0.5), money))
    -- where a compaction of this conversation would be summarised (and billed)
    local okc, line = pcall(require("route").compaction_line, S)
    if okc and line then io.write(line, "\n") end
    io.write(require("limits").render_breakdown(S))
  elseif cmd == "usage" then
    -- the same fold GET /usage answers with (BMUX-212, lua/usage.lua)
    local U = require("usage")
    local range = rest:match("^(%S+)")
    local s, why = U.summary({ range = range })
    io.write(s and U.render(s) or ("usage: " .. tostring(why)), "\n")
  elseif cmd == "test" then
    io.write(require("testrun.live").text(), "\n")
  elseif cmd == "ledger" then
    -- model calls per task shape and the shapes ready to compile (BCALL-3)
    local CL = require("costledger")
    local target = rest:match("^compile%s+(%S+)")
    if target then
      -- draft code for one ready shape now, with the built-in model drafter
      -- unless an extension set its own, and check it before it answers
      local okd, c, why = pcall(drive, function() return CL.draft(target) end)
      if not okd then io.write("ledger compile: ", tostring(c), "\n")
      elseif not c then io.write("ledger compile: ", tostring(why), "\n")
      elseif c.promoted then
        io.write(string.format("compiled %s: matches the model on %d recorded inputs; code answers it from now on\n",
          target, c.report.total))
      else
        io.write("compiled ", target, ": not promoted: ", tostring(c.report and c.report.reason), "\n")
      end
      return
    end
    local l, why = CL.ledger({ range = rest:match("^(%S+)") })
    if not l then io.write("ledger: ", tostring(why), "\n")
    else io.write(CL.render(l, CL.candidates({ ledger = l })), "\n") end
  elseif cmd == "copy" then
    local text = require("take").last_assistant()
    if text == "" then io.write("nothing to copy.\n")
    else
      if bog.copy_text then pcall(bog.copy_text, text) end
      io.write("copied last assistant reply (", #text, " bytes)\n")
    end
  elseif cmd == "speak" then
    io.write(require("speak").command(rest), "\n")
  elseif cmd == "imagine" then
    io.write(require("imagegen").command(rest), "\n")
  elseif cmd == "websearch" then
    io.write(require("web").command(rest), "\n")
  elseif cmd == "egress" then
    io.write(require("egress").command(rest), "\n")
  elseif cmd == "toolpolicy" then
    io.write(require("toolpolicy").command(rest), "\n")
  elseif cmd == "mode" then
    local id = rest:match("^(%S*)") or ""
    if id == "" then
      local m = bog.perm.mode_at(bog.perm.state().mode)
      io.write("mode: ", m.id, " (", m.label, ") -- ", m.help, "\n")
      local sb, sbwhy = require("jail").settings()
      io.write("  sandbox: ", require("jail").text(sb or { refused = sbwhy }), "\n")
      io.write("  /mode ", bog.perm.mode_names(" | "), "\n")
    else
      local m, okm = bog.perm.set_mode(id)
      if not okm then io.write("unknown mode: ", id, "  (", bog.perm.mode_names("|"), ")\n")
      else io.write("mode: ", m.label, " -- ", m.help, "\n") end
    end
  else
    -- A skill name as a slash command: hand its instructions to the agent as
    -- the next turn. Commands always win the name; see lua/complete.lua.
    local skill = bog.skills and bog.skills.load and bog.skills.load(cmd)
    if skill then
      local instr = skill.instructions
      if type(instr) == "function" then
        local ok, r = pcall(instr)
        instr = ok and r or skill.description
      end
      local prompt = "Follow the `" .. cmd .. "` skill.\n\n"
        .. tostring(instr or skill.description or "")
      if rest ~= "" then prompt = prompt .. "\n\n" .. rest end
      return { run = prompt }
    end
    io.write("unknown command: /", tostring(cmd), " (try /help)\n")
  end
  return false
end
-- Exposed so the cTUI can run the same slash commands the scrolling REPL does
-- (it captures the io.write output into the frame). Returns true for /exit|/quit.
bog.handle_command = handle_command

local function print_turn_error(ok, err)
  if ok then return end
  -- A boggart_error is already a complete, actionable explanation; do not prefix.
  local msg = (type(err) == "table" and err.boggart_error) and tostring(err)
    or ("error: " .. tostring(err))
  io.write(COL.err, msg, COL.reset, "\n")
end

local SPIN = { "\u{280B}", "\u{2819}", "\u{2839}", "\u{2838}", "\u{283C}",
               "\u{2834}", "\u{2826}", "\u{2827}", "\u{2807}", "\u{280F}" }

-- The status line repaints in place with a carriage return (\r) every ~120ms.
-- With the cursor visible that reads as a flicker -- it snaps to column 0 and
-- back on every tick. So we hide the cursor for the duration of a turn's
-- animation and restore it before the next prompt: the terminal's own cursor is
-- meaningless while output streams, and this is what every solid TUI does.
local CURSOR_HIDE, CURSOR_SHOW = "\27[?25l", "\27[?25h"

-- A persistent stdin TTY handle for in-turn control keys. Created once and
-- reused: closing a uv_tty bound to fd 0 can take the fd down with it, which
-- would leave isocline (the between-turns line editor) with nothing to read. So
-- it is only ever read_start/read_stop'd and mode-toggled, never closed.
local repl_input, repl_input_tried
local function control_input()
  if repl_input_tried then return repl_input end
  repl_input_tried = true
  local uv = require("uv")
  if uv.guess_handle(0) == "tty" then
    local ok, h = pcall(uv.new_tty, 0, true)
    repl_input = ok and h or nil
  end
  return repl_input
end

-- Display columns the scrolling REPL wraps printed output to. term.size() is
-- the live tty (or COLUMNS). On a real terminal a line that fills every column
-- plus a newline autowraps then advances -- a blank row between wrapped lines
-- -- so we keep one column spare. Pipes and logs wrap at the full width.
-- Whether to decorate the scrolling REPL (spinner, status row, logo colour):
-- a real terminal, unless --plain asked for what a pipe would get.
local function deco_tty()
  return (term and term.istty and term.istty()) and not require("util").plain()
end

local function repl_wrap_width()
  local width = 80
  if term and term.size then
    local ok, w = pcall(term.size)
    if ok and w and w > 0 then width = w end
  end
  local tty = term and term.istty and term.istty()
  if tty and width > 1 then width = width - 1 end
  return width
end

-- Run a turn on the libuv loop rather than blocking in a read().
--
-- The old path called the blocking transport (stream_once): the whole process
-- sat in a socket read for the length of the turn, so a model that paused
-- mid-generation froze the REPL outright -- no activity, no clean Ctrl-C. Here
-- the turn is the (async) transport driven as a scheduler coroutine, so the uv
-- loop keeps running: tokens stream in as they arrive, a uv timer
-- animates a "thinking" indicator through the initial latency and any pause, and
-- the loop is alive to catch a signal. Tokens are streamed live (a scrolling
-- terminal cannot re-flow printed text, so live beats post-hoc rendering);
-- termrender stays wired into the cTUI, which repaints each frame.
-- text == nil resumes an interrupted turn (finish its tool round, then run on)
-- rather than starting a new one.
-- Whether the last run_one_turn ended in an error (the request failed, the
-- turn raised, the scheduler broke) or was cancelled. Headless and -p exit
-- non-zero on it, so a script can tell a failed run from a finished one.
local last_turn_failed = false

-- A session with no title takes one from its first prompt: whitespace
-- collapsed, the first 60 characters. Shared by the REPL/headless driver and
-- the serve queue so a conversation is named the same whichever door it came in.
function bog.title_session(S, text)
  S = S or bog.active_session()
  if type(text) == "string" and text ~= "" and (not S.title or S.title == "") then
    S.title = text:gsub("%s+", " "):sub(1, 60)
  end
  return S.title
end

local function run_one_turn(text)
  local S = bog.active_session()
  bog.title_session(S, text)
  -- The runtime, stood up once: the turn runs as a scheduler coroutine that can
  -- spawn a fleet of more, and the whole tree drains on the same uv loop.
  bog.activate_agents()
  local uv = require("uv")
  local tty = term and term.istty and term.istty()
  -- tty still means "someone can answer an approval or press Esc"; deco is
  -- the painting, which --plain turns off.
  local deco = tty and not require("util").plain()
  -- The row first, before anything takes the session's id: the session's own
  -- agent record and its checkpoint below, and the scheduler actor. Left to
  -- api.run_on (which creates it lazily), a new conversation reached them with
  -- no id, so the agent record could not be built, no checkpoint was set, and
  -- a turn killed part way (a harness's time limit) left an empty transcript.
  if bog.ensure_session then pcall(bog.ensure_session, S) end
  local myid = S.id or 1

  -- A single rewritable activity line at the cursor: "thinking" until the first
  -- token, then -- if the turn spawned a fleet -- the live roster of sub-agents,
  -- which shrinks as each finishes. Every token clears it first, so streamed
  -- text is never clobbered. This is the scrolling REPL's window onto the one
  -- swarm; the cTUI draws the same fleet as a pane. Sub-agents are just the
  -- scheduler's other actors -- there is no second bookkeeping.
  local started, si, turn_err, shown = false, 0, nil, false
  local abort, paused = false, false
  local function clear_status() if shown then io.write("\r\27[K"); shown = false end end

  -- Column width, read FRESH each turn (not cached at start-up) so a terminal
  -- resized between prompts -- or a COLUMNS override -- is honoured. term.size()
  -- asks the tty via TIOCGWINSZ and falls back to COLUMNS/80 (src/lterm.c).
  local width = repl_wrap_width()

  -- Assistant text is rendered through termrender at the real terminal width
  -- instead of echoed raw -- raw streaming dumped the model's markdown verbatim,
  -- so tables never aligned and code ran past the margin. But rendering does NOT
  -- mean buffering the whole turn: prose reflows fine line by line, so we stream
  -- BLOCK by block. A markdown block (paragraph, list, table, fenced code) ends
  -- at a blank line that is not inside a code fence; each completed block is
  -- rendered and printed as it arrives, so output appears live. Only multi-line
  -- constructs that need the whole block to lay out -- a table's columns, a
  -- fence's gutter -- are held back until their closing blank line, which is
  -- exactly what keeps them aligned. A partial line and any open block are
  -- flushed at a tool marker (rounds complete before their tools run, see
  -- api.run_on) and at turn end.
  local line_buf = ""    -- bytes of the current, not-yet-terminated source line
  local block = {}       -- completed source lines of the block being accumulated
  local in_fence = false
  local function render_block()
    if #block == 0 then return end
    local md = table.concat(block, "\n"); block = {}
    if deco then clear_status() end
    local ok, out = pcall(bog.termrender.assistant,
      { role = "assistant", text = md }, { width = width, color = deco })
    io.write(ok and out or md, "\n"); io.flush()
  end
  local function feed_line(line)
    if line:match("^%s*```") then in_fence = not in_fence; block[#block + 1] = line
    elseif not in_fence and line:match("^%s*$") then render_block()  -- blank => block end
    else block[#block + 1] = line end
  end
  local function on_delta(t)
    line_buf = line_buf .. t
    local nl = line_buf:find("\n", 1, true)
    while nl do
      feed_line(line_buf:sub(1, nl - 1))
      line_buf = line_buf:sub(nl + 1)
      nl = line_buf:find("\n", 1, true)
    end
  end
  local function flush_render()   -- emit any trailing partial line + open block
    if line_buf ~= "" then feed_line(line_buf); line_buf = "" end
    render_block()
  end

  local function status()
    local ids = {}
    if bog.sched and bog.sched.actors then
      for _, a in ipairs(bog.sched.actors) do
        if a.id ~= myid then ids[#ids + 1] = "#" .. a.id end
      end
    end
    local frame = SPIN[(si % #SPIN) + 1]
    if #ids > 0 then
      return string.format("%s  %d agent%s %s: %s   [^C cancel  p %s  k kill]",
        frame, #ids, #ids == 1 and "" or "s", paused and "paused" or "working",
        table.concat(ids, " "), paused and "resume" or "pause")
    elseif not started then
      return frame .. "  thinking\u{2026}"
    elseif line_buf ~= "" or #block > 0 then
      return frame .. "  responding\u{2026}"
    end
  end

  local perm = require("perm")
  local st = perm.state()
  -- Ask on the terminal only when there is someone at one. A headless run has
  -- already read its task from stdin (now at EOF) and -p has nobody typing, so
  -- a prompt there read EOF as "no" and refused every gated tool, whatever
  -- BOGGART_HEADLESS_POLICY said. With no approver, gated tools resolve
  -- through perm.headless_decision instead (default deny), the same governed
  -- point serve and swarm use.
  local ask_on_stdin = tty and bog.mode ~= "headless" and bog.mode ~= "oneshot"
  local opts = perm.turn_opts({}, ask_on_stdin and {
    on_ask = function(rec)
      -- Blocking readline, same contract as bog.choose_ask: this runs from the
      -- turn coroutine, sets rec.decision, and wrap_run therefore never parks
      -- on "approve". Chat mode never reaches here (schemas are empty).
      io.write("\napprove ", tostring(rec.name),
        (rec.summary and rec.summary ~= "") and (": " .. rec.summary) or "", "\n")
      io.write("[y]es  [n]o  [a]lways: ")
      io.flush()
      local ans = (sys.readline("approve") or "n"):gsub("^%s+", ""):gsub("%s+$", ""):lower()
      local always = ans == "a" or ans == "always"
      local ok, why = perm.answer(rec, ans:sub(1, 1) == "n" and "reject" or "approve", { always = always })
      if ok and always then st.approve_all = true end
      if not ok then   -- only a provider that decides this ask says no: nobody asks here again
        io.write(COL.err, tostring(why), COL.reset, "\n")
        perm.answer(rec, "expired", { reason = why })
      elseif why == "sent" then
        io.write("sent to ", rec.claim.name, ", which decides\n")
      end
    end,
  } or {})
  opts.on_tool = function(name, input)
    flush_render()           -- emit the round's prose before its tool marker
    bog.log_tool(name, input)
  end
  if bog.thread and bog.thread.adopt_session_agent then
    -- Only a session with a role or skills raises here (one is gone): the turn
    -- does not run rather than run with every tool.
    local okadopt, aerr = pcall(bog.thread.adopt_session_agent, opts, S, text, st)
    if not okadopt then
      io.stderr:write("boggart: ", tostring(aerr), "\n")
      last_turn_failed = true
      return
    end
  end
  -- No agent record (no store, or it failed): still checkpoint the session.
  if opts.checkpoint == nil then opts.checkpoint = function() pcall(bog.save_session) end end

  local cut -- the limit that stopped the turn before it was done
  local co = coroutine.create(function()
    local ok, e, stop = pcall(bog.api.run_on, S, text, function(t)
      started = true
      on_delta(t)                -- stream block by block, rendered at each boundary
    end, opts)
    if not ok then turn_err = e else cut = require("limits").CUT[stop] end
  end)
  bog.sched.add(myid, co)

  -- Foreground control: read single keys off stdin on the SAME uv loop the fleet
  -- runs on, so you can steer it while it works. Raw mode turns Ctrl-C into a
  -- byte we interpret (a graceful cancel) rather than a signal that kills
  -- boggart. Sub-agents are the scheduler's other actors, acted on through its
  -- own pause/kill -- no separate control plane.
  local input = tty and control_input() or nil
  if input then
    pcall(function() input:set_mode(1) end) -- 1 = raw
    input:read_start(function(err, data)
      if err or not data then return end
      for i = 1, #data do
        local b = data:byte(i)
        if b == 3 or b == 27 then -- Ctrl-C / Esc: cancel the whole turn
          abort = true
        elseif b == 32 or b == 112 then -- space / p: pause or resume the fleet
          paused = not paused
          if bog.supervisor then pcall(bog.supervisor.pause_fleet, myid, paused)
          else for _, a in ipairs(bog.sched.actors) do
            if a.id ~= myid then pcall(bog.sched.pause, a.id, paused) end
          end end
        elseif b == 107 then -- k: kill the newest sub-agent (await unblocks)
          local newest
          for _, a in ipairs(bog.sched.actors) do
            if a.id ~= myid and (not newest or a.id > newest) then newest = a.id end
          end
          if newest then pcall(bog.thread.kill, newest) end
        end
      end
    end)
  end

  -- The timer fires on the loop the scheduler is already running, so it only
  -- ticks while the turn is in flight, repainting the activity line in place.
  local timer
  if deco then
    io.write(CURSOR_HIDE); io.flush() -- steady cursor while the status line repaints
    timer = uv.new_timer()
    timer:start(120, 120, function()
      si = si + 1
      clear_status()
      local line = status()
      if line then io.write(COL.dim, "  ", line, COL.reset); io.flush(); shown = true end
    end)
  end

  -- should_stop pumps the uv loop itself so control keys land promptly even in
  -- the one state the scheduler does not pump it: a fully paused fleet (nothing
  -- runnable, nothing in flight). uv.run("once") there blocks on the roster
  -- timer/keypress instead of busy-spinning; "nowait" otherwise keeps input snappy.
  local ok = pcall(bog.sched.run, {
    should_stop = function()
      uv.run("nowait")
      if paused and not abort then uv.run("once") end
      return abort
    end,
  })

  if input then
    pcall(function() input:read_stop() end)
    pcall(function() input:set_mode(0) end) -- restore cooked mode for isocline
  end
  if timer then timer:stop(); timer:close() end
  if deco then clear_status() end
  flush_render() -- emit the final round's prose (or a partial turn on abort)
  if abort then
    if bog.supervisor then pcall(bog.supervisor.kill_all)
    else for _, a in ipairs(bog.sched.actors) do pcall(bog.sched.kill, a.id) end end
    -- Heal a dangling tool_use / bare user turn the kill may have left, so the
    -- next turn and any --resume start from a sendable transcript rather than a
    -- permanent HTTP 400.
    pcall(bog.api.repair_history, S)
    io.write(COL.dim, "  (cancelled)", COL.reset, "\n")
  else
    io.write("\n")
  end
  if deco then io.write(CURSOR_SHOW); io.flush() end -- restore the cursor for the prompt
  print_turn_error(ok and turn_err == nil, turn_err or (not ok and "scheduler error") or nil)
  last_turn_failed = abort or not ok or turn_err ~= nil or cut == true
  if bog.thread and bog.thread.session_finished then
    pcall(bog.thread.session_finished, S,
      abort and "killed" or (last_turn_failed and "error" or "done"))
  end
  bog.save_session() -- persist transcript for /resume and crash recovery
  if not abort then
    return require("choose").capture_after_turn(S)
  end
end

-- The dim status row printed above each prompt: which model, local or remote
-- (remote flagged amber -- it is the one that spends money), how full the
-- context is, and how many worker agents are live. The terminal equivalent of
-- the studio's status bar, from the same bog.api.status().
local function status_line()
  local ok, s = pcall(bog.api.status)
  if not ok or not s then return nil end
  local frac = 0
  pcall(function() frac = bog.api.context_fraction(bog.session) or 0 end)
  local running = 0
  pcall(function() running = bog.worker.count() or 0 end)
  local amber, sep = COL.amber, COL.dim .. " \u{00B7} " .. COL.reset
  local prov = (s.is_local and COL.dim or amber) .. s.provider .. COL.reset
  local line = prov .. sep .. COL.dim .. s.model .. COL.reset
  if s.is_local then line = line .. sep .. COL.dim .. s.host .. COL.reset end
  line = line .. sep .. COL.dim .. string.format("ctx %d%%", math.floor(frac * 100 + 0.5)) .. COL.reset
  line = line .. sep .. COL.dim .. string.format("%d agent%s", running, running == 1 and "" or "s") .. COL.reset
  return line
end

local function do_repl()
  local tty = deco_tty()
  io.write(require("logo").render(tty and COL.on), "\n")
  io.write("boggart ", bog.version, "  model=", bog.session.model,
    "  (/help for commands)\n")
  -- Persist REPL history across sessions. isocline handles the file; linenoise
  -- never had this wired up.
  if sys.history_file then sys.history_file(bog.userdir .. "/history", 500) end
  -- Stand the agent runtime up now, so the spawn/await tools are live and a turn
  -- can fan out a fleet from the very first message -- the scrolling REPL is a
  -- coordinator like every other mode, not a lesser one.
  bog.activate_agents()
  -- The REPL's synchronous resolver for the `choose` tool: print the menu, read
  -- one line (a letter picks; anything else is a typed answer). See lua/choose.lua.
  -- An MCP server's requests that need a person (BSWARM-80): approving a
  -- sampling turn, and answering an elicitation form field by field. An empty
  -- answer to a required field declines the whole form.
  bog.mcphost.ui.confirm = function(server, summary, ask)
    io.write("\n", tostring(summary), "\n", ask and ask.detail or "", "\n")
    local a = sys.readline("allow this model call for " .. tostring(server) .. "? [y/N] ")
    return a ~= nil and a:lower():match("^%s*y") ~= nil
  end
  bog.mcphost.ui.elicit = function(server, form)
    local F = require("mcpform")
    io.write("\n[", tostring(server), "] ", form.message, "\n")
    if #form.fields == 0 then
      local a = sys.readline("accept? [y/N] ")
      if a == nil then return "cancel" end
      return a:lower():match("^%s*y") and {} or "decline"
    end
    local out = {}
    for _, f in ipairs(form.fields) do
      while true do
        local a = sys.readline(F.prompt(f))
        if a == nil then return "cancel" end
        if a == "" then
          if f.required and f.default == nil then return "decline" end
          out[f.key] = f.default
          break
        end
        local fine, v = F.check(f, a)
        if fine then out[f.key] = v; break end
        io.write("  this wants ", v, "\n")
      end
    end
    return out
  end
  bog.choose_ask = function(rec)
    local choose = require("choose")
    local tty = deco_tty()
    io.write("\n", choose.render(rec, repl_wrap_width(), tty), "\n")
    local line = sys.readline("choose> ")
    return choose.parse_line(rec, line or "")
  end
  -- Tab completion, hints and (later) highlighting. `term` is a CLI-only C
  -- module (src/lterm.c); it is absent in the studio, so the call is guarded.
  if term and term.enable then pcall(term.enable) end
  local tty = deco_tty()
  while true do
    -- A fresh status row above each prompt keeps "which model am I about to
    -- spend on, and how full is the context" always in view. Interactive only,
    -- so piped output stays clean.
    if tty then local sl = status_line(); if sl then io.write(sl, "\n") end end
    local line = sys.readline("boggart")
    if line == nil then io.write("\n"); break end
    if line ~= "" then sys.add_history(line) end
    local p = require("take").parse(line)
    if p.kind == "slash" then
      -- Looked up on bog at each line, not the local: an extension adds or
      -- overrides a command by wrapping bog.handle_command, and its wrapper has
      -- to see what is typed here as it does in the cTUI. That puts extension
      -- code on this path, so a raise is reported and the session goes on.
      local ok, r = pcall(bog.handle_command, p.line)
      if not ok then
        print_turn_error(ok, r)
      elseif r == true then break
      elseif type(r) == "table" and r.run then
        local captured = run_one_turn(r.run)
        while captured do captured = run_one_turn(captured) end
      end
    elseif p.kind == "bash" then
      local okb, out = require("take").run_bash(p.command)
      io.write(tostring(out or ""), "\n")
      if not okb then io.write("(command failed)\n") end
    elseif p.kind == "prompt" then
      for _, n in ipairs(p.notes or {}) do
        if n.ok then
          io.write(string.format("attached %s (%d bytes)\n", n.path, n.bytes))
        else
          io.write("no such file: ", n.path, "\n")
        end
      end
      local captured = run_one_turn(p.text)
      while captured do captured = run_one_turn(captured) end
    end
  end
  return 0
end

-- ---- dispatch --------------------------------------------------------------
if bog.mode == "init" then return do_init() end
if bog.mode == "reset" then return do_reset() end

-- everything below needs the harness wired
-- Expose json and the gold stdlib as real globals *before* wire(): wire
-- requires tools.lua, which loads user tool files, and those bodies capture
-- `gold` from the global at load time. Declaring it after wire() meant every
-- file-backed tool ran with gold == nil. The declare at the end of this file
-- (before strict.enable) is the worker/embedded-equivalent point; here it must
-- come first so tool loading sees it.
declare{ json = require("json"), gold = require("gold") }
-- --output-format / BOGGART_OUTPUT_FORMAT (lua/turnevents.lua, BTEAM-56): text
-- for people, json or stream-json for programs. Read before anything can fail,
-- so even a run whose store will not open owes a json caller one result
-- object; a format nobody knows is a usage error (exit 2) before any request.
local output_format = "text"
-- `boggart mcp` (lua/mcpserve.lua): stdout is JSON-RPC from the first byte.
-- Anything start-up prints goes to stderr; the server writes on io.stdout.
if bog.mode == "mcp" then io.output(io.stderr) end
if bog.mode == "headless" or bog.mode == "oneshot" or bog.mode == "swarm" then
  local fmt, ferr = require("turnevents").check_format(boggart.output_format, os.getenv)
  if not fmt then
    io.stderr:write("boggart: ", ferr, "\n")
    return 2
  end
  output_format = fmt
end
-- The structured run's wall clock (BTEAM-65), checked with the format so a
-- bad value is a usage error before any request.
local headless_deadline
if (bog.mode == "headless" or bog.mode == "oneshot" or bog.mode == "swarm") and output_format ~= "text" then
  local d, derr = require("turnevents").check_deadline(boggart.deadline, os.getenv)
  if not d then
    io.stderr:write("boggart: ", derr, "\n")
    require("turnevents").early_failure(output_format, derr, 2)
    return 2
  end
  headless_deadline = d
end
local ok, err = bog.try(wire)
if not ok then
  io.stderr:write("boggart: failed to load harness:\n", err, "\n")
  require("turnevents").early_failure(output_format, "failed to load harness", 1)
  return 1
end

-- A worker thread's interpreter (src/lworker.c): the full harness is wired --
-- same modules, same vocabulary -- but the store is NOT opened. Opening it
-- here would have every worker racing the same migration path at spawn, and
-- more importantly a worker must never share the main thread's SQLite
-- connection; a worker that wants the store calls bog.store.open() itself,
-- which opens its own connection (legal: WAL + SQLITE_THREADSAFE=2, one
-- connection per thread -- the same discipline as src/jwriter.c). No MCP
-- servers either: those subprocesses belong to the main loop.
if bog.mode == "worker" then
  declare{ json = bog.json, gold = require("gold") }
  strict.enable()
  return 0
end

-- `boggart exec-worker` (lua/execworker.lua, BBONE-120): a child of the
-- code-mode executor pool. It runs programs and holds no authority: every
-- effect goes back to its parent. So it stops here -- no extensions, no
-- store, no MCP servers -- and its stdout is frames from the first byte.
if boggart.subcommand == "exec-worker" then
  return require("execworker").main()
end

-- Session end (lua/sessionend.lua): subscribed before extensions load, so an
-- extension's init can register a finisher and have serve threads honour it.
pcall(function() require("sessionend").install() end)

-- Packs (lua/extensions/loader.lua): put back the versions that were active
-- when this home last changed them. Before extensions, so a `pack:<id>`
-- extension finds its version already active and leaves it be. Only when
-- some were: a home with no packs never loads the loader. Not in a test
-- (eval) or a worker, for the same reason ext.lua narrows those.
if bog.mode ~= "eval" and bog.mode ~= "worker" and bog.mode ~= "help"
   and sys.stat(bog.userdir .. "/packs/active.json") == "file" then
  local pok, failures = bog.try(function() return require("extensions.loader").restore() end)
  if not pok then
    io.stderr:write("boggart: packs not restored: ", tostring(failures), "\n")
  else
    for _, f in ipairs(failures or {}) do
      io.stderr:write("boggart: pack ", tostring(f.id), "@", tostring(f.version), " not activated: ", tostring(f.error), "\n")
    end
  end
end
-- Extensions (lua/ext.lua): after wiring, so an init can register tools, and
-- before anything is dispatched, so a mode or flag it registers is seen by
-- this run. Doctor loads them too, so it can say which ones failed.
do
  local eok, eerr = bog.try(function() return require("ext").load(bog, { mode = bog.mode }) end)
  if not eok then io.stderr:write("boggart: extensions not loaded: ", tostring(eerr), "\n") end
end
-- `boggart pack ...` (lua/packcli.lua, BTEAM-18): export, sign, verify,
-- trust and install skill packs. A mode for the same reason as learning: it
-- needs the store (recorded keys) and the credential store (signing).
pcall(bog.modes.register, "pack", {
  help = "skill packs: export, sign, verify, install, review, bless, unbless, activate, disable, uninstall, list, key, trust, keys",
  usage = "export|sign|verify|install|review|bless|unbless|activate|disable|uninstall|list|key|trust|keys ...",
  flags = { dir = { value = true, help = "export: where to write the pack" },
            id = { value = true, help = "export: pack id (default: the skill name)" },
            ["pack-version"] = { value = true, help = "export: pack version (default 1.0.0)" },
            project = { value = true, help = "domain:NAME: the project it is installed in" },
            reviewed = { value = true, help = "bless: the token the pack's review ended with" },
            ["no-sign"] = { help = "export: leave the pack unsigned" },
            json = { help = "print JSON" } },
  run = function(ctx)
    local argv = {}
    for _, a in ipairs(ctx.args) do argv[#argv + 1] = a end
    for k, v in pairs(ctx.flags) do
      argv[#argv + 1] = "--" .. k
      if v ~= true then argv[#argv + 1] = tostring(v) end
    end
    local out, code = require("packcli").main(argv)
    local w = (code or 0) == 0 and io.stdout or io.stderr
    w:write(out or "", "\n")
    w:flush()
    return code or 0
  end,
})
-- `boggart learning ...` (lua/learning/cli.lua, BRAIN-36): learned workflows
-- from a shell. Registered as a mode, not a C subcommand: it needs the store
-- open, and a mode gets exactly that.
pcall(bog.modes.register, "learning", {
  help = "learned workflows: list, show, source, compare, mode, disable, rollback",
  flags = { project = { value = true, help = "registry project (default session)" },
            version = { value = true, help = "version for source" },
            json = { help = "print JSON" } },
  run = function(ctx)
    local argv = {}
    for i = 2, #ctx.argv do argv[#argv + 1] = ctx.argv[i] end
    local out, code = require("learning.cli").main(argv)
    local w = (code or 0) == 0 and io.stdout or io.stderr
    w:write(out or "", "\n")
    w:flush()
    return code or 0
  end,
})
do
  local modes = require("modes")
  local ext_mode = modes.resolve(boggart)
  if ext_mode then
    bog.mode = "extension"
    bog.extension_mode = ext_mode
  else
    -- A core mode: parse flags extensions declared, warn about the rest, and
    -- take back a prompt C mistook a declared flag's value for.
    local fixed = modes.apply_core(boggart, bog.mode)
    bog.mode = fixed.mode
    boggart.prompt = fixed.prompt
    local hint = modes.prompt_hint(boggart)
    if hint then io.stderr:write(hint, "\n") end
  end
end

-- `doctor` runs before the store is opened, and opens nothing itself. It is
-- what you run *because* boggart will not start, so it must not need a healthy
-- install -- and a diagnosis that repairs what it is diagnosing is not one.
if bog.mode == "doctor" then return bog.lifecycle.main() end

-- `update` and `uninstall` (lua/update.lua, BMUX-173) also run before the
-- store opens: they must work when this binary would refuse the store (after
-- a rollback, say), and they must not hold it open while a preflight copies
-- it. Exit 1 on an error, 2 on a usage error.
if bog.mode == "update" or bog.mode == "uninstall" then
  local u = require("update")
  local okc, out, code = pcall(bog.mode == "update" and u.main or u.uninstall, boggart.args or {})
  if not okc then out, code = bog.mode .. ": " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  return code or 0
end

-- `store snapshots | restore` (lua/storesnap.lua, BMUX-171) before the store
-- opens too: a restore must not race this process's own connection, and the
-- snapshot it brings back may be one this build would migrate on open.
if bog.mode == "store" then
  local okc, out, code = pcall(require("storesnap").cli, boggart.args or {})
  if not okc then out, code = "store: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  return code or 0
end

-- `boggart service install|status|uninstall` (lua/service.lua, BMUX-218):
-- serve as a launchd agent or a systemd user unit. Exit 1 on an error, 2 on
-- a usage error. A --dry-run changes nothing, so it runs here, before a store
-- is made; the rest runs with the other commands below.
local function run_service()
  local okc, out, code = pcall(function() return require("service").cli(boggart.args or {}) end)
  if not okc then out, code = "service: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
end
if bog.mode == "service" then
  for _, a in ipairs(boggart.args or {}) do if a == "--dry-run" then run_service() end end
end

-- Open the local SQLite store (memory, sessions, kv, metadata), creating the
-- directory, the database and the schema if this is a new machine. A damaged
-- store is moved aside and recreated here, loudly; anything
-- unfixable arrives as a diagnosed error carrying its own explanation.
local sok, serr = bog.try(bog.store.open)
if not sok and boggart.args then
  -- help is read when an install is broken: a command that prints its own does
  -- it with a store of its own when the data directory cannot be used
  for _, a in ipairs(boggart.args) do
    if a == "--" then break end
    if a == "--help" or a == "-h" then sok, serr = bog.try(bog.store.open, ":memory:"); break end
  end
end
if not sok then
  if type(serr) == "table" and serr.boggart_error then
    io.stderr:write("boggart: ", tostring(serr), "\n",
      "Run `boggart doctor` for the full picture.\n")
  else
    io.stderr:write("boggart: failed to open local store:\n", tostring(serr), "\n")
  end
  require("turnevents").early_failure(output_format, "failed to open local store: " .. tostring(serr), 1)
  return 1
end

-- One name for "this start created the database", so the CLI's welcome and the
-- studio's welcome screen agree about what a first run is. Without it the
-- studio has to guess -- "no credentials and no marker" -- which is a different
-- question with a different answer: someone who cleared their key is not a new
-- install, and someone who set one before ever launching the GUI is.
bog.first_run = (bog.store.state and bog.store.state.first_run) or false

-- The welcome, on a new install only: store.state.first_run is true
-- exactly when this start created the database. Not in eval (tests) or
-- embedded (the studio draws its own), nor for the scripted subcommands
-- (tracker, models, sessions): a CI runner is ALWAYS a new install, and "point it at a
-- model" in every job log is noise. On stderr so a piped one-shot run still
-- emits only the model's answer on stdout.
if bog.store.state and bog.store.state.first_run
   and bog.mode ~= "eval" and bog.mode ~= "embedded"
   and bog.mode ~= "tracker" and bog.mode ~= "test" and bog.mode ~= "story" and bog.mode ~= "models" and bog.mode ~= "sessions" and bog.mode ~= "bmux"
   and bog.mode ~= "thread" and bog.mode ~= "mcp" and bog.mode ~= "connect" and bog.mode ~= "acp"
   and bog.mode ~= "servetokens" and bog.mode ~= "service" and bog.mode ~= "mcpconfig"
   and bog.mode ~= "hooks" and bog.mode ~= "export" and bog.mode ~= "role" and bog.mode ~= "team" and bog.mode ~= "authcli" and bog.mode ~= "review" and bog.mode ~= "build" and bog.mode ~= "keys" and bog.mode ~= "extension" and bog.mode ~= "ssh" then
  io.stderr:write(bog.lifecycle.welcome(), "\n")
end

-- The permission mode this run was given: a name nobody knows stops it here,
-- before a server starts or a model is asked (perm.check_start).
do
  local okm, merr = bog.perm.check_start(bog.mode)
  if not okm then
    io.stderr:write("boggart: ", merr, "\n")
    require("turnevents").early_failure(output_format, merr, 2)
    return 2
  end
end

-- "Update available", for an interactive start of an install made by
-- `boggart update` whose update.json opted in (lua/update.lua). Never in
-- scripted modes: their output is someone else's input.
if bog.mode == "repl" then
  local okn, notice = bog.try(function() return require("update").launch_check() end)
  if okn and notice then io.stderr:write(notice, "\n") end
end

-- Expose json and the gold stdlib as real globals so define_tool bodies can use
-- them (the system prompt tells the model they may) without tripping strict.
declare{ json = bog.json, gold = require("gold") }

-- Lock globals now that libs + bog are in place -- except when embedded in the
-- editor, where lite sets its own globals (SCALE, PATHSEP, EXEDIR, VERSION...)
-- after we return, and has its own strict guard for them. Enabling ours here
-- would reject lite's assignments and take the editor down at startup.
if bog.mode ~= "embedded" then strict.enable() end

-- Connect any declared MCP servers (~/.boggart/lua/mcp_servers.lua). Skipped in
-- eval mode so tests don't spawn subprocesses.
-- A model stored via /auth applies once the store is open. Precedence matches
-- the credentials: an explicit --model beats it, so an override needs no undo.
-- A model stored via /auth applies unless --model overrode it, so a one-off
-- override needs no undo. Same precedence as the credentials themselves.
if not boggart.model then
  local m = auth.model()
  if m and m ~= "" then bog.session.model = m end
end

-- Read replies aloud when /speak is on for the project (lua/speak.lua). A few
-- turn listeners; the per-delta one exists only while a reply is being read.
pcall(function() require("speak").attach() end)

-- Vectors for tool search and recall, when the user configured a source
-- (lua/embedsource.lua). Nothing is asked of it before the first search.
pcall(function() require("embedsource").attach() end)

bog.llmstation = require("llmstation")
bog.station = require("stationlink") -- ZMQ transport policy; dormant unless built
bog.gestalt = require("gestalt") -- data plane for graph/SQL; off unless GESTALT_URL
bog.typesafe = require("typesafe") -- System One typed judge; dormant without a key
bog.judge = require("judge") -- decision router: simple choices to jev, else the utility model
bog.ladder = require("ladder") -- tier ladder: code -> jev -> llm per decision site; every site opt-in
require("toolroute").install() -- tool choice sites (tool.triage|narrow|force|skip) on the ladder
bog.harden = require("harden") -- /harden: fold proven decisions into the code tier, roll back on disagreement
bog.learning = require("learning.runtime") -- /learn: mine this session's workflow runs into inactive candidates (off by default)
pcall(bog.learning.boot)
require("ladder_sites").install() -- swarm.supervise, coding.verify, tracker.classify, story.judge
bog.tracker = require("tracker_core") -- the built-in tracker (station-compatible `tracker` tool)
-- The story module (lua/story/, pure Lua): optional -- if it fails to load,
-- boggart runs without it and /story says why.
do
  local ok, m = pcall(require, "story")
  bog.story = ok and m or nil
end
-- Eval skips MCP so tests do not spawn subprocesses. Embedded (studio)
-- skips it here too: connect/handshake block the thread, and the window
-- stays hidden until boot returns. Studio starts the same load after the
-- first present, from a core thread that yields between servers.
-- `boggart mcp` skips them too: an MCP server should answer its first probe
-- quickly, and re-exporting someone else's servers is not what it is for.
-- `boggart serve pair|tokens` (servetokens) is a one-shot command on the
-- token store: it starts no servers, and their start-up lines would land in
-- its output.
-- Scripted commands (tracker, story, models, config, mcpconfig) connect no
-- configured server at boot: with Claude's servers imported (BPROJ-11) that
-- would spawn every one of them for a `boggart tracker list`. What such a
-- command needs it connects by name (bog.mcphost.ensure). `boggart test`
-- starts none of these: it runs the project's declared commands and nothing
-- else, so a CI step's processes are exactly the manifest's. `boggart
-- export` only reads the server configuration; it connects nothing.
-- An extension mode is scripted unless it registered with mcp = true.
-- `boggart thread` is a client; when it runs a turn itself it loads them then
-- (threadcli.start_local).
local SCRIPTED_MCP = { tracker = true, thread = true, story = true, models = true, config = true, mcpconfig = true,
  extension = not (bog.extension_mode and bog.modes.get(bog.extension_mode).mcp) }
if bog.mode ~= "eval" and bog.mode ~= "embedded" and bog.mode ~= "bmux" and bog.mode ~= "mcp"
   and bog.mode ~= "ssh" and bog.mode ~= "connect" and bog.mode ~= "servetokens" and bog.mode ~= "service"
   and bog.mode ~= "hooks" and bog.mode ~= "mcpconfig" and bog.mode ~= "export" and bog.mode ~= "role" and bog.mode ~= "team"
   and bog.mode ~= "authcli" and bog.mode ~= "test" and bog.mode ~= "review" and bog.mode ~= "build"
   and bog.mode ~= "keys" then
  if not SCRIPTED_MCP[bog.mode] then bog.try(bog.mcphost.load) end
  -- Best-effort: if a local LLM Station is installed, expose its deterministic
  -- code-intelligence tools over MCP. Dormant (a no-op) when it is not.
  bog.try(bog.llmstation.autostart)
  -- Opt-in: with GESTALT_URL set and its daemon answering, expose
  -- graph/SQL/lineage tools so deep data questions are computed, not guessed.
  -- Unset, this sends nothing and logs nothing. `boggart thread` talks to
  -- a serve and runs no tool itself; without one it is the serve, and
  -- registers then (threadcli.start_local).
  if bog.mode ~= "thread" then bog.try(bog.gestalt.register) end
  -- Opt-in: out-of-process plugins over ZMQ (docs/zmq-plugins.md). Each
  -- endpoint in kv config.plugins.zmq gets a ROUTER; a plugin's tools join
  -- the registry when it says hello. Nothing configured, nothing bound.
  bog.try(function()
    local zp = require("zplugin")
    local eps = zp.configured()
    if #eps > 0 then
      for _, r in ipairs(zp.start(eps, bog.tools)) do
        if not r.host then bog.log("plugins: cannot serve " .. r.endpoint .. ": " .. tostring(r.why)) end
      end
    end
  end)
  -- Imported APIs (/api import, lua/apiproviders.lua): each provider's tools
  -- from the generation it points at. Store reads only; nothing is fetched.
  bog.try(function() require("apiproviders").register_all() end)
end

-- The agent layer, in every mode: everything is a swarm, and a lone agent is a
-- swarm whose fanout is capped at one. Skills, agent specs and the agent record
-- are therefore not swarm-only any more -- they are how *any* agent is built, so
-- skills work in the default REPL exactly as they do for a spawned child.
--
-- These three are pure Lua with no load-time cost. The scheduler is not: it
-- requires uv, which allocates a loop, so it stays lazy and swarm-only -- and it
-- is only needed once the cap allows more than one agent.
bog.skills = require("skills")
bog.call = require("callable")
-- Wire the eval primitive: callable.model{} runs one scoped model turn through
-- the same transport the agent uses (api.stream_async), no tools, returning
-- the assistant text. This is the interpreter of last resort for the Callable
-- language (docs/callables.md); everything else in a skill is compiled Lua.
bog.call.evaluator = function(prompt, opts)
  opts = opts or {}
  if not (bog.api and bog.api.stream_async) then
    error("no model transport (bog.api.stream_async) for callable.model", 0)
  end
  local body = {
    model = opts.model or (bog.session and bog.session.model),
    max_tokens = opts.max_tokens or 4096,
    system = opts.system or "",
    messages = { { role = "user", content = prompt } },
    stream = true,
  }
  local msg = bog.api.stream_async(body, function() end)
  return bog.api.msg_text(msg)
end
-- bog.C(name) -> a Callable for a skill or a tool, by name. The one resolver
-- for "call this thing from anywhere": chain them, invoke them, attach to them,
-- the same objects the model reaches by name.
function bog.C(name)
  if bog.skills and bog.skills.as_callable then
    local node, why = bog.skills.as_callable(name)
    if node then return node end
    -- the version this run is pinned to is refused: not whatever else has the name
    if why then error(why, 0) end
  end
  return bog.tools.get(name)
end
bog.agents = require("agents")
bog.thread = require("thread")
bog.supervisor = require("supervisor") -- the bus control plane (installed in activate_agents)
bog.skillrouter = require("skillrouter") -- FTS5 skill search (also feeds dispatch)
bog.dispatch = require("dispatch")       -- optional auto-routing heuristic
bog.thread.max_agents = tonumber(os.getenv("BOGGART_MAX_AGENTS"))
  or (bog.mode == "swarm" and 16 or 1)

-- Activate the agent runtime: the scheduler (which allocates the uv loop), the
-- coordination tools, the bus, and a raised fanout cap. Idempotent, and the SAME
-- setup for every mode that runs turns -- the scrolling REPL, the cTUI and swarm
-- mode all run a turn as a libuv-driven scheduler coroutine that may spawn a
-- fleet of more coroutines. There is one way to stand the runtime up, not three.
function bog.activate_agents()
  bog.sched = bog.sched or require("sched")
  -- The fabric's cross-thread drain: once the main loop exists, a worker thread
  -- can bus.publish and it dispatches here on the main state. Idempotent.
  if rawget(_G, "bus") and bus.attach_main then pcall(bus.attach_main) end
  -- The control plane over the bus: pause/kill/steer route through here so every
  -- surface drives one observable path instead of poking sched directly.
  bog.supervisor = bog.supervisor or require("supervisor")
  pcall(bog.supervisor.install)
  bog.tools_swarm = bog.tools_swarm or require("tools_swarm")
  if swarm and swarm.attach then pcall(swarm.attach, bog.db) end
  pcall(bog.tools_swarm.register)
  pcall(function() require("machines").install() end) -- children on the user's other machines
  pcall(bog.judge.register) -- the `judge` tool; routes per /judge
  pcall(bog.tracker.register) -- the `tracker` tool; native or station per /tracker backend
  pcall(function() require("testrun.tool").register() end) -- the `test_run` tool
  pcall(function() require("testrun.live").start() end) -- its runs, for /test
  pcall(function() require("looplag").start() end) -- loop-lag metrics for /perf
  if bog.story then pcall(bog.story.register) end -- the `story` tool
  bog.thread.max_agents = tonumber(os.getenv("BOGGART_MAX_AGENTS")) or 16
  -- Arm the liveness watchdog for the whole runtime (idempotent).
  if bog.watchdog and bog.watchdog.start then pcall(bog.watchdog.start) end
  -- BOGGART_TRACE=<pattern> (or =1 for everything) tails the fabric bus to
  -- stderr for the whole run -- the always-on form of the /trace command.
  local tr = os.getenv("BOGGART_TRACE")
  if tr and tr ~= "" and tr ~= "0" then
    pcall(function() require("trace").start(tr == "1" and "*" or tr) end)
  end
end

-- A mode an extension registered (lua/modes.lua): the harness is wired, the
-- store is open and the agent layer is built; the mode decides the rest
-- (bog.activate_agents() if it runs turns).
if bog.mode == "extension" then
  return require("modes").run(bog.extension_mode, bog)
end

-- --effort / --context-window / --max-output / --max-rounds (or BOGGART_EFFORT,
-- BOGGART_CONTEXT_WINDOW, BOGGART_MAX_OUTPUT, BOGGART_MAX_ROUNDS): the session settings an
-- interactive user sets with slash commands, for a run that has nobody to type
-- them (lua/runflags.lua). Every mode that runs a conversation reads them; a
-- spawned agent or a swarm coordinator inherits them from this session. A bad
-- value stops the run before any request rather than being quietly ignored.
if bog.mode == "headless" or bog.mode == "oneshot" or bog.mode == "swarm" or bog.mode == "repl" then
  local okf, err = require("runflags").setup(bog.session, boggart, os.getenv)
  if not okf then
    io.stderr:write("boggart: ", tostring(err), "\n")
    require("turnevents").early_failure(output_format, err, 2)
    return 2
  end
end

-- --role NAME (BTEAM-69): the session runs as a role bundle, offered and
-- allowed only the role's skills, tools and MCP servers (lua/roles.lua). An
-- unknown role stops the run before any request, as a bad flag does; the
-- role's model applies unless --model named one.
if boggart.role and (bog.mode == "headless" or bog.mode == "oneshot" or bog.mode == "repl") then
  local S = bog.active_session and bog.active_session() or bog.session
  local okr, err = require("roles").use(S, boggart.role, { keep_model = boggart.model ~= nil, mirror = true })
  if not okr then
    io.stderr:write("boggart: ", tostring(err), "\n")
    require("turnevents").early_failure(output_format, err, 2)
    return 2
  end
end

-- A plain REPL or headless session checkpoints the working tree at every turn
-- end (lua/gittools.lua, BPROJ-24), as a thread does under serve, so "undo the
-- last change" works without the model having called `checkpoint`. Not in
-- swarm/serve/embedded: serve's thread turns have their own, and the others
-- drive many sessions whose turns are not the user's.
if bog.mode == "headless" or bog.mode == "oneshot" or bog.mode == "repl" then
  pcall(require("gittools").install_auto_checkpoint)
end

if bog.mode == "embedded" then
  -- Embedded in boggart-studio: the harness is wired and the store is open;
  -- the editor drives it from here. No REPL, no dispatch, no reading stdin.
  -- lua/studio.lua is the UI side and is loaded by the editor, not by us.
  return 0

elseif bog.mode == "swarm" then
  -- Same activation as every other mode; swarm mode differs only in its front
  -- end (a coordinator + the optional --tui dashboard), not its runtime.
  bog.activate_agents()
  return require("swarmmode").run(output_format, headless_deadline) -- "swarm" is the C bus global; the mode lives in swarmmode.lua

elseif bog.mode == "bmux" then
  -- the named-session verbs need no server and no terminal (BMUX-325)
  local words = boggart.args or {}
  if require('bmux.named').VERBS[words[1]] then return require('bmux.named').run(words) end
  -- an inbox notice's link, before or after the options: it is opened, never
  -- answered (lua/inboxlink.lua)
  local link, skip
  for _, word in ipairs(words) do
    if skip then skip = false
    elseif word == '--socket' or word == '--token' then skip = true
    elseif require('inboxlink').is_link(word) then
      local why; link, why = require('inboxlink').parse(word)
      if not link then io.stderr:write('boggart bmux: ' .. why .. '\n'); return 2 end
    end
  end
  return require('bmux.tui').run{socket=boggart.socket,token=boggart.token or os.getenv('BOGGART_SERVE_TOKEN'),link=link}

elseif bog.mode == "serve" then
  -- `boggart serve` -- the same runtime as every other mode, with the inbound
  -- control plane up and the process staying alive instead of running to
  -- quiescence. This is the "always-on daemon" every comparison study in
  -- docs/comparisons.md kept naming as the missing piece: with a listener, a
  -- webhook can start work, a second client can watch a running fleet, and a
  -- schedule can fire without anybody sitting at a terminal.
  --
  -- The split, once more, because it is the point: the socket, the framing and
  -- the bind/token rules are C (src/lserve.c) because Lua cannot open a port
  -- and because those rules must not be rewritable; the routes, the queue and
  -- everything below are Lua (lua/control.lua) because they should be.
  bog.activate_agents()
  bog.new_session()
  local control = require "control"
  local srv, url = control.start{
    host = boggart.host, port = boggart.port, token = boggart.token, socket=boggart.socket,
    session=boggart['bmux-session']or (boggart.socket and (boggart.socket:sub(1,1)=='/'and boggart.socket or require('uv').cwd()..'/'..boggart.socket)),
  }
  if not srv then
    io.stderr:write("boggart serve: " .. tostring(url) .. "\n")
    return 1
  end
  io.write("boggart " .. boggart.version .. " serving on " .. url .. "\n")
  -- BMUX-175: the generated token is the key to a TCP listener; print it and
  -- where it is kept.
  local tok = control.client_token()
  local with_token = false -- in the addresses of the pages below
  local tfile = os.getenv("BOGGART_SERVE_TOKEN_FILE")
  -- The token opens this serve to whoever reads it, so it is written to a
  -- person's terminal only (BBONE-222). Output that goes anywhere else is a
  -- service's log, which others may read and which outlives the token's use:
  -- there its file is named. BOGGART_SERVE_PRINT_TOKEN=1 prints it regardless,
  -- for a script that starts a serve and reads its output.
  local show = os.getenv("BOGGART_SERVE_PRINT_TOKEN") == "1" or require("uv").guess_handle(1) == "tty"
  if tok and not boggart.socket and not boggart.token and not os.getenv("BOGGART_SERVE_TOKEN")
      and tfile and tfile ~= "" then
    -- a service's fixed token (BMUX-218): its file is named, the token is not
    -- written to a log that outlives it
    io.write("token file: " .. tfile .. "\n")
  elseif tok and not boggart.socket then
    if show then io.write("token: " .. tok .. "\n") end
    local cfile = control.credential_file()
    if cfile then
      io.write("token file: " .. cfile .. "\n")
    elseif not show then
      io.write("token: not shown, because the output is not a terminal (BOGGART_SERVE_PRINT_TOKEN=1 prints it)\n")
    end
    with_token = show
  elseif boggart.socket then
    io.write("socket: " .. tostring(boggart.socket) .. "\n")
  end
  -- the pages something mounted, if any: this build has none of its own
  for _, p in ipairs(control.pages(with_token)) do io.write(p.name .. ": " .. p.url .. "\n") end
  io.write("routes: " .. url .. "/routes   events: " .. url .. "/events\n")
  if control.journal then
    local status=control.journal:status()
    io.write('bmux session: '..status.name..(status.blocked and ('; recovery required: '..status.error)or status.restored and '; restored'or '; new')..'\n')
  end

  -- Triggers: schedules restored from the store, plus the one uv timer that
  -- drives them. This is what makes the daemon act on its own rather than only
  -- answer -- 9am, every five minutes, or "whenever hook:push arrives".
  local triggers = require "triggers"
  local restored = triggers.load()
  triggers.start()
  if restored > 0 then io.write("triggers: " .. restored .. " restored\n") end
  -- expired working memories are summarised and forgotten on a timer
  pcall(function() require("consolidate").start() end)
  -- and what a search by meaning needs is made on another, a little at a time
  pcall(function() require("embedsource").start() end)
  -- Automatic tracker syncs (lua/tracker_sync.lua) ride the trigger clock;
  -- their runs are functions, which the trigger table does not persist, so
  -- they are re-armed from their own saved schedule.
  do
    local oks, n = pcall(function() return require("tracker_sync").restore() end)
    if oks and n > 0 then io.write("tracker sync: " .. n .. " automatic sync(s) armed\n") end
  end
  -- Declared workflow bindings (lua/workflow_bindings.lua) are rebound here,
  -- once the learning registries and the control client's authority exist;
  -- one that cannot be stays unavailable and is named rather than skipped.
  do
    local okb, wb = pcall(function() return require("workflow_bindings").restore() end)
    if okb and #wb.bound > 0 then io.write("workflow bindings: " .. #wb.bound .. " restored\n") end
    if okb then
      for _, u in ipairs(wb.unavailable) do io.write("workflow binding " .. u.id .. " unavailable: " .. tostring(u.code) .. "\n") end
    end
  end
  -- Sessions a dead process left 'running' (BSWARM-39): the store reaped them
  -- at open; reap again here for an owner that died since, and say how many,
  -- so a crash before this start is visible rather than silent.
  do
    local okr, n = pcall(bog.store.reap_orphans)
    local total = (bog.store.reaped_on_open or 0) + (okr and n or 0)
    bog.store.reaped_on_open = 0
    if total > 0 then
      io.write(string.format("%d interrupted thread%s\n", total, total == 1 and "" or "s"))
    end
  end
  io.flush()

  -- The job loop (lua/serveloop.lua): inbound prompts and workflow occasions
  -- run one at a time, in arrival order, as a scheduler actor. The in-process
  -- `boggart thread` CLI runs the same loop.
  -- resume_on_start (BSWARM-55): continue the threads the last drain cut
  -- off. BOGGART_SERVE_RESUME_ON_START=1 (a service unit sets it).
  local ros = os.getenv("BOGGART_SERVE_RESUME_ON_START")
  local resume_on_start = ros == "1" or ros == "true"
  local serveloop = require("serveloop")
  local loop = serveloop.start{ control = control, triggers = triggers, resume_on_start = resume_on_start }
  if loop.resumed and #loop.resumed.queued > 0 then
    io.write("resumed on start: " .. table.concat(loop.resumed.queued, ", ") .. "\n"); io.flush()
  end
  -- SIGTERM/SIGINT drain (BSWARM-55): nothing new starts, the running turn
  -- is checkpointed and marked interrupted, parked approvals stay parked for
  -- the next serve; past the drain deadline the stragglers are killed and the
  -- process exits. A second signal exits at once.
  local shutdown_signals, drain = {}, nil
  local function hard_exit()
    -- a second signal skips the drain deadline, so it kills the children the
    -- deadline would have (a bash child in its own process group would
    -- otherwise outlive the serve)
    pcall(function() require("proc").kill_all("sigkill") end)
    pcall(bog.save_session)
    pcall(control.stop)
    os.exit(1)
  end
  if sys.caps().process_groups then
    local uv=require 'uv'
    for _,name in ipairs{'sigint','sigterm'}do
      local signal=uv.new_signal();signal:start(name,function()
        if drain then return hard_exit() end
        io.stderr:write("boggart serve: draining (" .. name .. ")\n")
        drain = serveloop.drain(loop, control, { reason = "shutdown",
          on_drain = function() triggers.stop(); require("consolidate").stop(); require("embedsource").stop() end, on_timeout = hard_exit })
        if not drain then loop:stop("shutdown") end
      end)
      shutdown_signals[#shutdown_signals+1]=signal
    end
  end
  bog.sched.run()

  if drain then drain:cancel() end
  for _,signal in ipairs(shutdown_signals)do signal:stop();signal:close()end
  if package.loaded.machines then pcall(package.loaded.machines.flush, 3000) end
  triggers.stop()
  control.stop()
  control.draining = nil
  return 0

elseif bog.mode == "mcp" then
  -- `boggart mcp` (lua/mcpserve.lua, BTEAM-57): newline-delimited JSON-RPC on
  -- stdin/stdout until stdin closes. Exit 2 on a usage error.
  return require("mcpserve").stdio_main(boggart.args or {})

elseif bog.mode == "connect" then
  -- `boggart connect <url|socket> <verb>` (lua/connect.lua, BTEAM-21)
  return require("connect").main(boggart.args or {})

elseif bog.mode == "thread" then
  -- `boggart thread ...` (lua/threadcli.lua, docs/thread-cli.md): a client of
  -- the /threads contract, on a running serve or on the same serve core run
  -- in this process. Its exit codes are the verb's exit contract.
  return require("threadcli").main(boggart.args or {})

elseif bog.mode == "acp" then
  -- `boggart acp` (lua/acp.lua, docs/acp.md): an Agent Client Protocol agent
  -- on stdio for editors and t3code. Each ACP session is a thread, run by the
  -- same in-process serve core `boggart thread` uses.
  return require("acp").main(boggart.args or {}, boggart.acp_fd)

elseif bog.mode == "tracker" then
  -- `boggart tracker ...` (lua/tracker_cli.lua): exit 1 on an error, so a CI
  -- step fails when the tracker says no.
  local out, code = require("tracker_cli").run(boggart.args or {})
  io.write(out or "", "\n")
  io.stdout:flush()
  os.exit(code or 0)
elseif bog.mode == "test" then
  -- `boggart test ...` (lua/testrun/cli.lua, docs/testrun.md): the exit code
  -- is the verdict (0 pass, 1 fail, 2 inconclusive, 3 infra), so a CI step
  -- needs nothing but the code.
  local okc, out, code = pcall(function() return require("testrun.cli").main(boggart.args or {}) end)
  if not okc then out, code = "boggart test: " .. tostring(out), 3 end
  io.write(out or "", "\n")
  io.stdout:flush()
  os.exit(code or 0)
elseif bog.mode == "servetokens" then
  -- `boggart serve pair` / `boggart serve tokens [list | rm ID]`
  -- (lua/servetokens.lua, BMUX-217). Exit 1 on an error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("servetokens").cli(boggart.args or {}) end)
  if not okc then out, code = "serve: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "hooks" then
  -- `boggart ctl hooks setup|remove [--dir DIR]` (lua/agenthooks.lua, BMUX-47):
  -- persistent agent wrappers in <data dir>/bin. Writes no provider config.
  local uv = require "uv"
  local okc, out, code = pcall(function()
    return require("agenthooks").cli(boggart.args or {}, { home = bog.userdir, exe = uv.exepath(),
      path = os.getenv("PATH"), cwd = uv.cwd(), previous_bin = os.getenv("BOGGART_AGENT_BIN") })
  end)
  if not okc then out, code = "hooks: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "ssh" then
  -- `boggart ssh HOST` (lua/sshroute.lua, BMUX-56): ensure a serve on HOST,
  -- forward its socket, attach bmux. Exit 2 on a usage error.
  local okc, out, code = pcall(function()
    return require("sshroute").cli(boggart.args or {}, {
      home = bog.userdir, exe = require("uv").exepath(),
      out = function(s) io.stdout:write(s); io.stdout:flush() end,
      err = function(s) io.stderr:write(s); io.stderr:flush() end,
    })
  end)
  if not okc then out, code = "boggart ssh: " .. tostring(out) .. "\n", 1 end
  if out then ((code or 0) == 0 and io.stdout or io.stderr):write(out) end
  io.stdout:flush(); io.stderr:flush()
  os.exit(code or 0)
elseif bog.mode == "service" then
  run_service()
elseif bog.mode == "mcpconfig" then
  -- `boggart mcp servers|approve|deny|secret ...` (lua/mcpcli.lua,
  -- BPROJ-11/12, BMUX-224): the configured MCP servers, a repository's
  -- approvals and the secrets their env and headers name. Exit 1 on an
  -- error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("mcpcli").main(boggart.args or {}) end)
  if not okc then out, code = "mcp: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "export" then
  -- `boggart export --role R [--dir D]` (lua/portable.lua, BTEAM-71): a role
  -- in the formats other agents read. Exit 1 on an error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("portable").main(boggart.args or {}) end)
  if not okc then out, code = "export: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "role" then
  -- `boggart role list|show|create|add|remove|set|delete` (lua/roles.lua,
  -- BTEAM-69). Exit 1 on an error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("roles").main(boggart.args or {}) end)
  if not okc then out, code = "role: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "team" then
  -- `boggart team ...` (lua/access.lua, lua/moot.lua; BTEAM-70, BTEAM-9).
  -- Exit 1 on an error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("access").main(boggart.args or {}) end)
  if not okc then out, code = "team: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "authcli" then
  -- `boggart auth github` (lua/githubauth.lua, BTEAM-55): the token from
  -- stdin into the "github" key slot. Exit 1 on an error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("githubauth").cli(boggart.args or {}) end)
  if not okc then out, code = "auth: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "review" then
  -- `boggart review <pr>` (lua/prreview.lua, BTEAM-13): one GitHub review
  -- with line comments. Exit 1 on an error, 2 on a usage error.
  require("proc").stop_with_children(function()
    local P = require("prreview")
    if P.abandon then P.abandon() end
  end)
  local okc, out, code = pcall(function() return require("prreview").main(boggart.args or {}) end)
  if not okc then out, code = "review: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "build" then
  -- `boggart build <issue>` (lua/build.lua, BTEAM-14): issue to a PR with
  -- green CI. Exit 1 on an error or a failed build, 2 on a usage error.
  require("proc").stop_with_children(function()
    local B = require("build")
    if B.abandon then B.abandon() end
  end)
  local okc, out, code = pcall(function() return require("build").main(boggart.args or {}) end)
  if not okc then out, code = "build: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "keys" then
  -- `boggart keys list` (lua/keyslist.lua, BMUX-216). Exit 2 on a usage error.
  local okc, out, code = pcall(function() return require("keyslist").main(boggart.args or {}) end)
  if not okc then out, code = "keys: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "config" then
  -- `boggart config ...` (lua/threadconfig.lua, BMUX-215): the defaults a new
  -- thread opens with and the layer that set each one. Exit 1 on an error,
  -- 2 on a usage error.
  local okc, out, code = pcall(function() return require("threadconfig").cli(boggart.args or {}) end)
  if not okc then out, code = "config: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "story" then
  -- `boggart story ...` (lua/story/cli.lua): exit 1 on an error.
  local okc, out, code = pcall(function() return require("story").cli(boggart.args or {}) end)
  if not okc then out, code = "story: the story module failed to load: " .. tostring(out), 1 end
  io.write(out or "", "\n")
  io.stdout:flush()
  os.exit(code or 0)
elseif bog.mode == "sessions" then
  -- `boggart sessions [list | export ...]` (lua/sessexport.lua, BBENCH-30).
  -- Exit 1 on an error, 2 on a usage error.
  local okc, out, code = pcall(function() return require("sessexport").cli(boggart.args or {}) end)
  if not okc then out, code = "sessions: " .. tostring(out), 1 end
  local w = (code or 0) == 0 and io.stdout or io.stderr
  w:write(out or "", (out or ""):sub(-1) == "\n" and "" or "\n")
  w:flush()
  os.exit(code or 0)
elseif bog.mode == "models" then
  -- `boggart models ...` -- the catalog, from the command line. The store is
  -- already open (and seeded) by this point, so every subcommand is a query or
  -- an import against real rows.
  local C = require "catalog"
  local args = boggart.args or {}
  local cmd = args[1] or "list"

  if cmd == "list" or cmd == "ls" then
    local roles = C.roles()
    local rnames = {}
    for name in pairs(roles) do rnames[#rnames + 1] = name end
    table.sort(rnames)
    if #rnames > 0 then
      io.write("roles\n")
      for _, name in ipairs(rnames) do
        io.write(string.format("  %-12s %s\n", name, table.concat(roles[name], " -> ")))
      end
      io.write("\n")
    end
    io.write("providers\n")
    for _, p in ipairs(C.providers()) do
      -- whether a key exists is the thing you actually want to know here
      local keyed = auth.has_key and auth.has_key(p.key_slot or p.name)
      io.write(string.format("  %-14s %-9s %-9s %-3s %s\n",
        p.name, p.wire or "?", p.auth or "?", keyed and "key" or "-", p.url or ""))
    end
    io.write("\nmodels\n")
    for _, m in ipairs(C.models{}) do
      local caps = {}
      if m.tools then caps[#caps + 1] = "tools" end
      if m.vision then caps[#caps + 1] = "vision" end
      if m.effort then caps[#caps + 1] = "effort" end
      io.write(string.format("  %-38s %-12s %10s  %s\n",
        m.id, m.provider or "?",
        m.context and tostring(math.floor(m.context / 1000)) .. "k" or "",
        table.concat(caps, ",")))
    end
    return 0

  elseif cmd == "export" then
    local text = C.export_json()
    local path = args[2]
    if path then
      local f = io.open(path, "w")
      if not f then io.stderr:write("cannot write " .. path .. "\n"); return 1 end
      f:write(text); f:close()
      io.write("wrote " .. path .. "\n")
    else
      io.write(text, "\n")
    end
    return 0

  elseif cmd == "import" then
    local path = args[2]
    if not path then io.stderr:write("usage: boggart models import <file>\n"); return 1 end
    local n, err = C.import_file(path)
    if not n then io.stderr:write("import failed: " .. tostring(err) .. "\n"); return 1 end
    io.write(string.format("imported %d providers, %d models, %d roles\n",
      n.providers, n.models, n.roles))
    return 0

  elseif cmd == "sync" then
    -- the built-in catalog merged in, then every keyed provider's live list
    io.write(C.sync_summary(C.sync()), "\n")
    return 0

  elseif cmd == "refresh" then
    local who = args[2]
    local targets = {}
    if who then targets = { who }
    else
      for _, p in ipairs(C.providers()) do
        if p.catalog_url and p.catalog_url ~= "" then targets[#targets + 1] = p.name end
      end
    end
    if #targets == 0 then io.write("no provider publishes a catalog\n"); return 0 end
    local rc = 0
    for _, name in ipairs(targets) do
      local n, err = C.refresh(name)
      if n then io.write(string.format("%s: %d models\n", name, n.models))
      else io.stderr:write(string.format("%s: %s\n", name, tostring(err))); rc = 1 end
    end
    return rc

  elseif cmd == "role" then
    local name, spec = args[2], args[3]
    if not name then
      for rname, chain in pairs(C.roles()) do
        io.write(string.format("%-12s %s\n", rname, table.concat(chain, " -> ")))
      end
      return 0
    end
    if not spec then
      local chain = C.role(name)
      io.write(chain and table.concat(chain, " -> ") .. "\n" or "unbound\n")
      return 0
    end
    -- a comma-separated list is a fallback chain
    local list = {}
    for one in spec:gmatch("[^,]+") do list[#list + 1] = (one:gsub("^%s+", ""):gsub("%s+$", "")) end
    local bound, err = C.bind_role(name, list)
    if not bound then io.stderr:write(tostring(err) .. "\n"); return 1 end
    io.write(string.format("%s -> %s\n", name, table.concat(bound, " -> ")))
    return 0
  end

  local asked = cmd == "help"
  (asked and io.stdout or io.stderr):write(C.USAGE, "\n")
  return asked and 0 or 1

elseif bog.mode == "eval" then
  local chunk = assert(loadfile(boggart.eval_file))
  bog.test = require("testkit").new()
  local rc = chunk()
  if bog.test.unfinished() then rc = bog.test.finish() end   -- a file that forgot to run its cases
  return type(rc) == "number" and rc or 0

elseif (bog.mode == "headless" or bog.mode == "oneshot") and output_format ~= "text" then
  -- json / stream-json: stdout is the contract and nothing else (BTEAM-56).
  local _, rerr = headless_session()
  if rerr then
    require("turnevents").early_failure(output_format, rerr, 2)
    return 2
  end
  local text = boggart.prompt
  if bog.mode == "headless" then text = (io.read("*a") or ""):gsub("%s+$", "") end
  local rc = require("turnevents").headless_main(output_format, text, headless_deadline)
  require("sessionend").finish(require("sessionend").current_id(), "headless")
  return rc

elseif bog.mode == "headless" or bog.mode == "oneshot" then
  local resumed, rerr = headless_session()
  if rerr then
    io.stderr:write("boggart: " .. rerr .. "\n")
    return 2
  end
  -- A denied call printed nothing, so a script saw a clean run that never did
  -- what it asked. Say each refusal on stderr as it happens and exit 3 at the
  -- end, the same contract as --output-format json (BSWARM-30).
  local refusals = 0
  local refused_h = bog.events.on("tool:refused", function(_, d)
    if type(d) ~= "table" then return end
    refusals = refusals + 1
    local why = tostring(d.reason or "refused"):gsub("^Tool error: %[permission_error%]%s*", "")
    why = why:match("^[^\n]*"):sub(1, 200)
    io.stderr:write("refused: " .. tostring(d.name) .. " (" .. (why ~= "" and why or "refused") .. ")\n")
  end)
  -- a resumed session cut off mid-tool finishes that round first, as the REPL
  -- does, so the new prompt follows a whole transcript
  if resumed and bog.api.incomplete_turn and bog.api.incomplete_turn(resumed) then
    run_one_turn(nil)
  end
  if bog.mode == "headless" then
    local input = io.read("*a") or ""
    input = input:gsub("%s+$", "")
    if input ~= "" then run_one_turn(input) end
  else
    run_one_turn(boggart.prompt or "")
  end
  require("sessionend").finish(require("sessionend").current_id(), "headless")
  -- The loop stops with the process, so spans still queued for an OTLP
  -- collector go now, bounded: a dead collector costs at most this wait.
  pcall(function() require("otlp").drain(3000) end)
  pcall(bog.events.off, refused_h)
  -- BOGGART_HEADLESS_POLICY=inbox parks asks in serve's approval inbox; a run
  -- outside serve has no inbox, so its gated calls were refused. Say why
  -- (BMUX-165).
  local perm = require("perm")
  if perm.headless_policy() == "inbox" and #perm.refused > 0 then
    io.stderr:write("boggart: refused: " .. table.concat(perm.refused, ", ")
      .. " needed approval and only `boggart serve` has an approval inbox\n")
    return 3
  end
  if last_turn_failed then return 1 end
  return refusals > 0 and 3 or 0

else
  -- `boggart --tui` (no subcommand) opens the full-screen chat cTUI. It manages
  -- its own session and bows out (returns false) when there is no real terminal,
  -- so a pipe or a dumb term falls straight through to the scrolling REPL.
  -- `boggart swarm --tui` opens the same screen from swarmmode.lua.
  if boggart.tui and tc and not require("util").plain() then
    local ok, tui = pcall(require, "tui")
    if ok and tui and tui.run() then
      require("sessionend").finish(require("sessionend").current_id(), "tui")
      return tui.exit_code() -- 128+signal when a signal ended it
    end
  end
  local resumed = bog.resume_startup()
  if resumed then
    io.write(string.format("resumed session %d (%d message%s)%s\n",
      resumed.id, #resumed.messages, #resumed.messages == 1 and "" or "s",
      (resumed.title and resumed.title ~= "") and (": " .. resumed.title) or ""))
    -- If the session was interrupted mid-tool (a crash or Ctrl-C during a tool
    -- call), finish that tool round and continue the turn before prompting --
    -- durable checkpointing means the work already done is on disk to build on.
    if bog.api.incomplete_turn and bog.api.incomplete_turn(resumed) then
      io.write(COL.dim, "continuing an interrupted turn...", COL.reset, "\n")
      pcall(run_one_turn, nil)
    end
  else
    bog.new_session()
  end
  local rc = do_repl()
  require("sessionend").finish(require("sessionend").current_id(), "repl")
  return rc
end
