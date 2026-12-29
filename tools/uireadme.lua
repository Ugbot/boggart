-- uireadme.lua -- the README's screenshots, taken in the default window.
--
--   H=$(mktemp -d); env -i PATH=/usr/bin:/bin HOME=$H BOGGART_HOME=$H/.boggart \
--     TERM=xterm-256color SHELL=/bin/sh PS1='$ ' BOGGART_STUDIO_SHOT=$H/readme.bmp \
--     BOGGART_STUDIO_SCRIPT=$PWD/tools/uireadme.lua ./boggart-studio "$PWD"
--
-- The empty home and bare environment keep everybody's sessions, paths and
-- prompt out of the pictures. No model is called: the conversation and the
-- fleet are staged. The terminals, the panel and the library are live.
local core = require "core"
local command = require "core.command"
local studio = require "core.studio"
local difflib = require "core.diff"

local OUT = (os.getenv("BOGGART_STUDIO_SHOT") or "/tmp/readme.bmp"):gsub("%.bmp$", "")

local PANEL = [[
function draw(ctx)
  local x, y = ctx.x + 60, ctx.y + 100
  local function box(name, col, row) ctx.box(name, x + col * 330, y + row * 230, 230, 90, style.text) end
  local function arrow(c1, dx1, r1, dy1, c2, dx2, r2, dy2)
    ctx.arrow(x + c1 * 330 + dx1, y + r1 * 230 + dy1, x + c2 * 330 + dx2, y + r2 * 230 + dy2, style.accent, 2)
  end
  ctx.text("one turn", x, ctx.y + 40, style.dim)
  box("your prompt", 0, 0) box("model", 1, 0) box("tool call", 2, 0) box("approval", 3, 0)
  box("reply", 1, 1) box("tool result", 3, 1)
  for col = 0, 2 do arrow(col, 238, 0, 45, col + 1, -8, 0, 45) end
  arrow(1, 115, 0, 98, 1, 115, 1, -8)
  arrow(3, 115, 0, 98, 3, 115, 1, -8)
  arrow(3, -8, 1, 45, 1, 238, 0, 80)
end
]]

local function frame(n)
  core.redraw = true
  for _ = 1, n or 6 do coroutine.yield(0.08) end
end

local function shot(name)
  frame()
  assert(system.save_screenshot(OUT .. "-" .. name .. ".bmp"))
end

local function chat()
  command.perform("shell:workspace-agent")
  local v = studio.open_agent()
  v.entries = {}
  v:push("user", "add a bounded retry to lua/api.lua and show me the diff")
  v:push("assistant", table.concat({
    "## Retry with jittered backoff", "",
    "I'll retry only `429` and `5xx`, and give up after **four** attempts.",
    "Jitter stops a fleet of agents resynchronising after a rate limit.", "",
    "```lua",
    "local function backoff_ms(attempt)",
    "  local base = M.RETRY.base_ms * (2 ^ (attempt - 1))",
    "  return math.min(base, M.RETRY.max_ms) * (0.5 + math.random())",
    "end", "```" }, "\n"))
  v:push("tool", "read lua/api.lua", "read")
  local old = "local M = {}\n\nfunction M.endpoint()\n  return auth.base_url()\nend\n"
  local new = old:gsub("\n\n", "\n\nM.RETRY = { attempts = 4, base_ms = 500, max_ms = 8000 }\n\n", 1)
  v:push("diff", "", { path = "lua/api.lua", diff = difflib.compute(old, new) })
  v:set_input("now run the tests")
  v.pending = { name = "write", summary = "lua/api.lua  +2 -0  at line 3" }
  shot("chat")
  v.pending, v.entries = nil, {}
  v:set_input("")
end

local function panel()
  sys.mkdir_p(bog.userdir .. "/ui")
  local f = assert(io.open(bog.userdir .. "/ui/one_turn.lua", "wb"))
  f:write(PANEL)
  f:close()
  local pv = require("core.panelview")("one_turn")
  core.root_view:get_primary_node():add_view(pv)
  core.set_active_view(pv)
  shot("panel")
end

local function library()
  local out = bog.tools.registry.define_tool.run {
    name = "changed_files", scope = "session",
    description = "List the files changed since a git revision, one per line.",
    input_schema = { type = "object", properties = { since = { type = "string", description = "a git revision" } },
      required = { "since" } },
    lua = 'return sys.exec({ "git", "diff", "--name-only", args.since })',
  }
  assert(not tostring(out):find("^Tool error"), out)
  studio.open_library("tools")
  frame(12)
  for _, e in ipairs(studio.library:list()) do
    if e.name == "changed_files" or e.key == "changed_files" then studio.library:select(e.key) end
  end
  shot("library")
end

local function fleet()
  local feed, store, model = require("swarmfeed"), bog.store, bog.session.model
  local lead = store.thread_create { title = "coordinator", model = model }
  local cast = {
    { "coordinator", "runnable", "three findings in; the critic is checking the second" },
    { "researcher", "io", "reading the changelog for 8.20" },
    { "coder", "runnable", "edit lua/api.lua: cap the delay at max_ms" },
    { "critic", "recv", "waiting for the coder's diff" },
  }
  for i, c in ipairs(cast) do
    local id = i == 1 and lead or store.thread_create { title = c[1], model = model, parent_id = lead }
    store.thread_set_status(id, "running")
    bog.sched.add(id, coroutine.create(function() while true do coroutine.yield() end end))
    feed.touch(id).bytes = 9000 - i * 1900
    feed.emit(id, c[3])
    c.id = id
  end
  command.perform("shell:workspace-fleet")
  local view = require("core.swarmview").ensure()
  frame(8)
  for _, c in ipairs(cast) do bog.sched.by_id[c.id].status = c[2] end
  view.selected = cast[3].id
  shot("swarm")
end

local function bmux()
  local M = require "shell.workspaces.bmux"
  command.perform("shell:workspace-bmux")
  frame(12)
  local function run(line) frame(8); M.focused:send(line .. "\n"); frame(12) end
  run("clear; ./boggart --help | head -40")
  M.open("right")
  run("clear; ls lua/skills lua/agents")
  M.open("down")
  run("clear; git log --oneline -12 --no-decorate | cat")
  shot("bmux")
end

core.add_thread(function()
  frame()
  local bad = 0
  for _, scene in ipairs {
    { "chat", chat }, { "panel", panel }, { "library", library }, { "swarm", fleet }, { "bmux", bmux } } do
    local ok, err = xpcall(scene[2], debug.traceback)
    if not ok then bad = bad + 1; io.stderr:write("uireadme: ", scene[1], ": ", tostring(err), "\n") end
  end
  os.exit(bad == 0 and 0 or 1)
end)
