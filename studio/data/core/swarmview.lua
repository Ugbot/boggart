-- swarmview.lua -- boggart's multi-agent mode, live, in the window.
--
-- The swarm is real and has always been headless: `boggart swarm` builds a
-- coordinator, the coordinator spawns sub-agents, they message each other over
-- the fabric bus (src/lswarm.c on src/lbus.c), and everything crossing it is journalled to
-- SQLite. In a terminal the cTUI's agents pane (lua/tui.lua) shows it. This is
-- that information in the window, plus the two things a terminal pane cannot
-- reasonably offer: buttons, and a swarm you can start without leaving the app.
--
-- THE EDITOR OWNS THE LOOP -- and here it owns it in the harder direction.
-- The cTUI can leave the loop with the scheduler and paint one frame from its
-- should_stop hook. lite owns the process, so the inversion runs the
-- other way: update() calls bog.sched.step(false) once per frame, which
-- advances every actor by one slice, polls curl and libuv without waiting on
-- either, and returns. That non-blocking half of the scheduler is why
-- lua/sched.lua grew a `step` -- the CLI still calls step(true) and is still
-- allowed to sleep inside libuv, because nothing is drawing sixty times a
-- second behind it.
--
-- OBSERVATION, NOT PLUMBING. The shared Fleet registry combines native agent
-- processes with lua/swarmfeed.lua's scheduler records. The engine learns
-- what each agent is doing by wrapping three bog.* entry points and
-- attributing every chunk to whichever actor's coroutine is running, into one
-- record store (tested in tests/swarmfeed.lua); a second store would guarantee
-- the views eventually disagreed about the same swarm.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local widgets = require "core.widgets"
local actions = require "core.fleetactions"
local threadview = require "bmux.threadview"

local feed = require "swarmfeed"

local SwarmView = View:extend()

-- One view per window. The swarm is process-global -- one bus, one scheduler,
-- one journal -- so a second view would be a second set of controls for the
-- same thing, and two update()s stepping the same scheduler would silently
-- double its rate.
local instance = nil

local JOURNAL_ROWS = 200   -- bus entries held in memory; only the tail is drawn
local WIDE_COLS    = 106   -- roster gets its full column set above this width
local SPLIT_COLS   = 116   -- ...and the lower pane splits into two columns
local TRANSCRIPT_LINES = 400

-- The scheduler's yield kinds, in words. swarmfeed.status_word maps them to
-- the short forms a terminal row has space for; a window has space for the
-- sentence, and "io" meaning "parked on an HTTP request" is not guessable.
--
-- "waiting on approval" is now a state a sub-agent can really be in. The swarm
-- approval gate (shell/agent/approval.lua) parks a worker whose gated tool
-- needs a yes/no and registers the request in bog.approvals; state_of reads
-- that registry and reports this word, because lua/sched.lua classes the gate's
-- "approve" yield as runnable and would otherwise say "running". The request
-- itself, with Approve/Reject, is drawn in the roster and the detail pane.
local STATE = {
  run      = { "running",             "good"    },
  io       = { "waiting on io",       "link"    },
  mail     = { "waiting on mail",     "warn"    },
  proc     = { "running a command",   "keyword" },
  approve  = { "waiting on approval", "warn"    },
  stopping = { "stopping",            "warn"    },
  paused   = { "paused",              "warn"    },
  stopped  = { "stopped",             "dim"     },
  done     = { "done",                "dim"     },
  err      = { "crashed",             "error"   },
  idle     = { "idle",                "dim"     },
  new      = { "new",                 "dim"     },
  alive    = { "alive / unknown",     "link"    },
  starting = { "starting",            "dim"     },
  exited   = { "exited",              "dim"     },
  failed   = { "failed",              "error"   },
  unreachable = { "unreachable",      "warn"    },
  running = { "running",             "good"    },
  waiting_for_approval = { "waiting on approval", "warn" },
  waiting_for_answer = { "waiting for answer", "warn" },
  waiting = { "waiting",              "warn"    },
  interrupted = { "interrupted",      "warn"    },
}

function SwarmView:new()
  SwarmView.super.new(self)
  if not instance then instance = self end
  -- A scroll surface for the shell's spine: typing() is already false here (this
  -- is no DocView and no composer), so j/k/Ctrl-d/u reach it -- see
  -- on_spine_scroll, which turns them into roster movement.
  self.scrollable = true
  self.hits = {}
  self.action_focus = require('actionfocus').new()
  self.action_items = {}
  self.journal = {}        -- bus entries, oldest first (newest last on screen)
  self.transcripts = {}    -- id -> persisted transcript lines, for dead agents
  self.killed = {}         -- ids this view stopped, so they don't read "crashed"
  self.last_poll = 0
  self.selected = nil
  self.t0 = nil
end

-- attention(rec) -> an external agent's attention state (BMUX-41): the joined
-- server's own word for its rows, computed the same way for local ones.
SwarmView.MARK = { needs_you = '! ', unread = '• ', error = 'x ' }
function SwarmView.attention(rec)
  if rec.fleet_origin ~= 'external' then return nil end
  if rec.fleet_remote then return rec.attention_state or rec.attention and 'needs_you' or nil end
  return require('fleet').attention_state(rec)
end

-- request_lines(request) -> { {kind, text} }: the change an external agent's
-- approval would allow, with its +/- marks, or the shell command's lines.
-- kind: file, add, del, ctx. Texts are cleaned again: a row may come from a
-- joined server.
function SwarmView.request_lines(request)
  local out = {}
  if type(request) ~= "table" then return out end
  local clean = require("bmux.threadview").clean_text
  local function add(kind, text) out[#out + 1] = { kind, clean((text:gsub("\t", "  "))) } end
  local d = type(request.diff) == "table" and request.diff or nil
  if d and type(d.hunk) == "table" then
    add("file", string.format("%s  +%d -%d", tostring(d.target or d.path or ""), d.added or 0, d.removed or 0))
    for _, row in ipairs(d.hunk) do
      add(row[1] == "+" and "add" or row[1] == "-" and "del" or "ctx", row[1] .. " " .. tostring(row[2]))
    end
    if d.truncated then add("file", "... cut short: this is not the whole change") end
  elseif type(request.input_preview) == "string" then
    for line in (request.input_preview .. "\n"):gmatch("(.-)\n") do add("ctx", "$ " .. line) end
  end
  return out
end

function SwarmView:get_name()
  return self:live() and "Fleet *" or "Fleet"
end

-- Closing is just closing now. This view no longer owns the run -- the studio's
-- pump drives the scheduler and the chat panel owns the coordinator -- so a
-- swarm keeps running whether or not this tab is on screen. Nothing to stop.
function SwarmView:try_close(do_close)
  if instance == self then instance = nil end
  do_close()
end

-- ---------------------------------------------------------------------------
-- A dashboard, not a mode
-- ---------------------------------------------------------------------------
--
-- The engine lives in studio.lua now. The chat turn is coordinator actor 0, the
-- studio pumps the scheduler every frame, and the swarm tools are always
-- registered so the model can reach for them. This view owns none of that: it
-- does not build a coordinator, install the observation wrappers, or step the
-- scheduler -- stepping from here as well would double the scheduler's rate,
-- which is the one bug a second frame loop over one engine is guaranteed to
-- introduce. It reads the swarmfeed records the studio's wrappers populate and
-- offers the per-agent controls the scheduler already supports (pause, kill).

function SwarmView:note(text, bad)
  self.notice = { text = text, bad = bad }
  core.redraw = true
end

-- Is a swarm running -- i.e. are there live actors to display? "Running" is no
-- longer a flag this view sets; it is a fact about the shared scheduler.
function SwarmView:live()
  return bog.sched and #bog.sched.actors > 0 or false
end

-- Fan work out from here by handing the task to the chat coordinator, because
-- the chat agent IS the coordinator now. It runs as an ordinary chat turn; if
-- the model decides to spawn, the sub-agents show up in this view. agent_view()
-- rather than open_agent() so watching the dashboard does not yank focus to the
-- chat -- the point of typing the task here is to stay here and watch it.
function SwarmView:ask_task()
  core.command_view:enter("Task for the coordinator:", function(text)
    if text == "" then return end
    local studio = core.studio
    local v = studio and (studio.agent_view() or studio.open_agent())
    if not v then self:note("no chat panel to coordinate through", true); return end
    v:submit(text)
    self:note("sent to the coordinator: " .. text:gsub("%s+", " "):sub(1, 60))
    self.t0 = self.t0 or os.time()
  end, function() return {} end)
end

-- Stop everything. Cancelling the chat turn is the honest way -- it owns the
-- coordinator -- and its cancel already reaps every sub-agent. Fall back to
-- forgetting the actors directly if there is no busy turn (e.g. orphans left by
-- a closed panel). The store rows read "error" because that is the truth: those
-- agents did not finish.
function SwarmView:stop()
  local v = core.studio and core.studio.agent_view and core.studio.agent_view()
  if v and v.busy then v:cancel() end
  for i = #(bog.sched and bog.sched.actors or {}), 1, -1 do
    local id = bog.sched.actors[i].id
    -- Through the supervisor: one observable control path (ctl:kill on the bus).
    if bog.supervisor then bog.supervisor.kill(id) else bog.sched.kill(id) end
    self.killed[id] = true
    pcall(bog.store.thread_set_status, id, "error")
  end
  self:note("stopped")
  self:refresh(true)
end

function SwarmView:kill(id)
  -- Existence check first (supervisor.kill always returns true), then the
  -- observable operator kill -- which also tells the parent, so a coordinator
  -- awaiting this child unblocks at once instead of waiting for the tick net.
  if not (bog.sched and bog.sched.alive and bog.sched.alive(id)) then return end
  if bog.supervisor then bog.supervisor.kill(id) else bog.sched.kill(id) end
  self.killed[id] = true
  pcall(bog.store.thread_set_status, id, "error")
  self:note("killed agent " .. tostring(id))
  -- If this was the coordinator (the chat turn's actor), the chat panel is left
  -- thinking with nothing running; its tick() safety net notices the vanished
  -- actor and retires the turn. Nothing to finish here.
  self:refresh(true)
end

function SwarmView:toggle_pause(id)
  local a = bog.sched and bog.sched.by_id and bog.sched.by_id[id]
  if not a then return end
  -- Read before the flip: `a` is the scheduler's own record, so asking it
  -- afterwards reports the state we just set and the message comes out
  -- inverted. (It did.)
  local was = a.paused
  bog.sched.pause(id, not was)
  self:note((was and "resumed " or "paused ") .. "agent " .. tostring(id))
end

-- ---------------------------------------------------------------------------
-- Polling
-- ---------------------------------------------------------------------------

-- The bus journal, and the thread rows behind the roster.
--
-- Once a second, not once a frame, for two reasons. It is a SQLite query, like
-- SidebarView's session list. And reading the journal means flushing first:
-- src/lswarm.c hands rows to the writer thread in src/jwriter.c, which batches
-- them into one transaction, so a message sent a millisecond ago may not be in
-- the table yet -- store.journal_list calls swarm.flush() for exactly that
-- reason, and that call waits on the writer's semaphore until the batch
-- commits. It is short, but it is a wait, and a wait has no business in a
-- frame that is drawn sixty times a second.
function SwarmView:refresh(force)
  local now = os.time()
  if not force and now == self.last_poll then return end
  self.last_poll = now

  local ok, rows = pcall(bog.store.journal_list, JOURNAL_ROWS)
  if ok and type(rows) == "table" then
    -- journal_list is newest-first (ORDER BY id DESC); the pane reads like a
    -- log, so reverse it once here rather than counting backwards when drawing.
    local out = {}
    for i = #rows, 1, -1 do out[#out + 1] = rows[i] end
    self.journal = out
  end
end

function SwarmView:update()
  -- Observe only -- never step. The studio's pump (studio.start_pump) is the
  -- one and only frame loop over the scheduler; a second one here would advance
  -- every actor twice per frame.
  local studio = core.studio
  if studio and studio.swarm_ok then
    -- Cheap: it walks the actor list, and its own store poll is already limited
    -- to once a wall second (feed.observe's _polled guard). A new actor's kind
    -- and model only exist in its thread row, though, so when the roster grows
    -- we clear that guard and let it read once now -- otherwise a freshly
    -- spawned agent sits there as an anonymous "agent  ?" for up to a second,
    -- which is exactly the second you are watching it.
    if #feed.order ~= self._seen_n then
      self._seen_n = #feed.order
      feed._polled = nil
    end
    pcall(feed.observe, os.time())
    -- The journal only exists once the bus is attached (first spawn); refresh
    -- calls swarm.flush, so gate it on the engine being up.
    if studio.engine then self:refresh() end
    if self:live() then core.redraw = true end
  end
  SwarmView.super.update(self)
end

-- ---------------------------------------------------------------------------
-- What a row says
-- ---------------------------------------------------------------------------

function SwarmView:state_of(rec)
  if rec.fleet_origin == "external" then return rec.state end
  if self.killed[rec.id] then return "stopped" end
  -- The swarm gate holds approval requests out of band in bog.approvals; if one
  -- is outstanding for this agent it is waiting on approval, whatever its
  -- scheduler status. (The in-process turn parks as "blocked" now, which the
  -- scheduler reports honestly, but the swarm gate is a separate request queue.)
  if self:pending_for(rec.id) then return "approve" end
  local a = bog.sched and bog.sched.by_id and bog.sched.by_id[rec.id]
  if a and a.paused then return "paused" end
  return feed.status_word(rec)
end

-- The outstanding approval request for one agent, or nil. bog.approvals is set
-- by the studio's swarm gate (shell/agent/approval.lua) and is absent in the
-- CLI, so this is nil-safe by construction.
function SwarmView:pending_for(id)
  local a = bog.approvals
  local rec = a and a.get and a.get(id)
  if rec and rec.decision == nil then return rec end
end

local function state_word(s)
  local e = STATE[s]
  return e and e[1] or s, style[(e and e[2]) or "text"] or style.text
end

-- Shared with core.workerview, so a worker pane says what its Fleet row says.
SwarmView.state_word = state_word

-- What a row has spent so far, as the roster shows it ("~$0.12"), or nil
-- (BMUX-338). A Fleet row carries cost_usd (serve, server-launched and
-- structured agents, a TUI over its control channel); an in-process swarm
-- agent's spend is read off its live session, as the serve's roster does.
function SwarmView.spend(rec)
  local usd = rec and rec.cost_usd
  if type(usd) ~= "number" and rec and rec.fleet_origin ~= "external" then
    local okt, T = pcall(require, "thread")
    local live = okt and type(T) == "table" and type(T.live_recs) == "table" and T.live_recs[rec.id]
    local okl, L = pcall(require, "limits")
    if live and okl then usd = L.spent(live.session) end
  end
  if type(usd) ~= "number" or usd ~= usd or usd < 0 or usd >= 1e9 then return nil end
  return string.format(usd < 0.01 and usd > 0 and "~$%.4f" or "~$%.2f", usd)
end

-- The OS jail a row's agent runs in ("workspace-write, network deny"), or nil.
function SwarmView.jail(rec)
  local sb = rec and rec.sandbox
  if type(sb) == "string" then return sb ~= "off" and sb or nil end   -- a spawned child: its mode
  if type(sb) ~= "table" or type(sb.mode) ~= "string" or sb.mode == "off" then return nil end
  return sb.mode .. (sb.network and ", network " .. tostring(sb.network) or "")
end

function SwarmView:records()
  return require("core.fleetagents").registry:records()
end

function SwarmView:selected_record()
  for _, rec in ipairs(self:records()) do
    if rec.id == self.selected then return rec end
  end
end

-- What a dead agent said, from the store. Live agents never come through here:
-- their output is in swarmfeed's record, streamed. This is for the ones that
-- finished (lua/thread._run persists the transcript on the way out) and for
-- anything left over from an earlier run.
function SwarmView:transcript(id)
  local cached = self.transcripts[id]
  if cached then return cached end
  local out = {}
  local ok, t = pcall(bog.store.thread_load, id)
  if ok and t then
    for _, m in ipairs(t.messages or {}) do
      local c = m.content
      if type(c) == "string" then
        for _, l in ipairs(feed.lines_of(feed.strip(c))) do out[#out + 1] = l end
      elseif type(c) == "table" then
        for _, b in ipairs(c) do
          if type(b) == "table" then
            if b.type == "text" and (b.text or ""):match("%S") then
              for _, l in ipairs(feed.lines_of(feed.strip(b.text))) do out[#out + 1] = l end
            elseif b.type == "tool_use" then
              out[#out + 1] = "> " .. tostring(b.name or "?")
            end
          end
        end
      end
      while #out > TRANSCRIPT_LINES do table.remove(out, 1) end
    end
  end
  if #out > 0 then self.transcripts[id] = out end
  return out
end

-- ---------------------------------------------------------------------------
-- Mouse and keys
-- ---------------------------------------------------------------------------
--
-- The hit rects are rebuilt by draw() every frame and tested here, the same
-- contract AgentView uses: two copies of a layout drift apart the first time
-- one of them is edited.

function SwarmView:on_mouse_moved(x, y, dx, dy)
  SwarmView.super.on_mouse_moved(self, x, y, dx, dy)
  local was = self.hover
  self.mouse = { x = x, y = y }
  local item = widgets.hit(self.hits, x, y)
  self.hover = item and (item.id or item.label) or nil
  if self.hover ~= was then core.redraw = true end
  self.cursor = "arrow"
end

function SwarmView:on_mouse_pressed(button, x, y, clicks)
  if SwarmView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local item = widgets.hit(self.hits, x, y)
  if item then
    self.action_focus.key=item.key
    if item.action then item.action()
    elseif item.command then command.perform(item.command) end
  end
  return true
end

function SwarmView:select_delta(d)
  local recs = self:records()
  if #recs == 0 then return end
  local i = 1
  for k, rec in ipairs(recs) do if rec.id == self.selected then i = k end end
  self.selected = recs[common.clamp(i + d, 1, #recs)].id
  self.action_focus:clear()
  core.redraw = true
end

function SwarmView:on_key_pressed(key)
  if self:on_action_key(key)then return true end
  if key == "up" then self:select_delta(-1); return true end
  if key == "down" then self:select_delta(1); return true end
end

function SwarmView:on_action_key(key)
  local shell=package.loaded['shell']
  if shell and shell.menubar and shell.menubar.open then return end
  if key=='tab' or key=='shift+tab'then
    self.action_focus:move(self.action_items,key=='tab' and 1 or -1);core.redraw=true;return true
  end
  if key=='escape'then self.action_focus:clear();core.redraw=true;return true end
  local item=self.action_focus:current(self.action_items)
  if item and (key=='return' or key=='keypad enter' or key=='space')then
    if item.action then item.action()elseif item.command then command.perform(item.command)end
    core.redraw=true;return true
  end
end

function SwarmView:draw_actions(font,items,x,y,limit)
  local hits,bottom=widgets.wrap_row(font,items,x,y,self.mouse,limit)
  for _,hit in ipairs(hits)do
    if hit.x+hit.w<=limit and hit.y+hit.h<=(self.detail_bottom or math.huge)then self.hits[#self.hits+1]=hit end
  end
  return bottom
end

function SwarmView:draw_action_focus()
  self.action_items={}
  for _,hit in ipairs(self.hits)do
    if hit.item.key and hit.x>=self.position.x and hit.x+hit.w<=self.position.x+self.size.x
      and hit.y>=self.position.y and hit.y+hit.h<=self.action_bottom then
      self.action_items[#self.action_items+1]=hit.item
    end
  end
  local item=self.action_focus:current(self.action_items)
  if not item or core.active_view~=self then return end
  for _,hit in ipairs(self.hits)do if hit.item==item then
    local x,y,w,h=hit.x,hit.y,hit.w,hit.h;local line=math.max(1,SCALE)
    renderer.draw_rect(x,y,w,line,style.accent);renderer.draw_rect(x,y+h-line,w,line,style.accent)
    renderer.draw_rect(x,y,line,h,style.accent);renderer.draw_rect(x+w-line,y,line,h,style.accent)
    break
  end end
end

-- The spine's j/k/Ctrl-d/u, mapped onto the roster instead of a pixel scroll.
-- The dashboard is fixed panes over a process-global swarm -- there is no single
-- scrollable body to pan -- so "down" means "the next agent", which is what a
-- keyboard reader actually wants here. gg/G arrive as ±1e9 and select_delta
-- clamps them to the ends. This is what the spine calls once the view is
-- scrollable and not classified as typing.
function SwarmView:on_spine_scroll(lines)
  self:select_delta(lines)
end

-- The wheel moves the selection too, for the same reason on_spine_scroll does:
-- there is no pixel body to pan, so a wheel notch is "next / previous agent".
-- Overriding it also keeps the base View from banking a dead scroll offset now
-- that this view is scrollable but never draws from self.scroll.
function SwarmView:on_mouse_wheel(y)
  self:select_delta(y > 0 and -1 or 1)
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------
--
-- Laid out in character columns, because style.code_font is monospace and
-- every pane here is a table. Same limitation the terminal panes have for the
-- same reason: a multi-byte character measures as its byte length, which is exact
-- for the ASCII this renders and slightly narrow for anything else.

local function cell(font, charw, x, y, col, text, colour, width)
  if width then text = feed.clip(text, width) end
  renderer.draw_text(font, text, x + col * charw, y, colour or style.text)
end

function SwarmView:toolbar_items()
  local items = {}
  local workspace=package.loaded['shell.workspaces.bmux'];local joined=workspace and workspace.session
  if joined then
    items[#items+1]={key='toolbar:new-server-agent',label='New server agent',action=function()joined.agents:choose()end}
    items[#items+1]={key='toolbar:new-thread',label='New thread',action=function()require('core.threadsview').open():new_thread()end}
    items[#items+1]={key='toolbar:threads',label='Threads',action=function()require('core.threadsview').open()end}
    items[#items+1]={key='toolbar:new-local-agent',label='New local agent',action=function()require('core.agentlauncher').choose()end}
  else
    items[#items + 1] = { key='toolbar:new-agent',label = "New agent", action = function() require("core.agentlauncher").choose() end }
  end
  -- every pending approval across agents, this Studio's and the joined
  -- serve's, in one place (BMUX-164)
  local iv=package.loaded['core.inboxview'];local open_inbox=iv and iv.instance
  local pending=open_inbox and #open_inbox:items() or (bog.approvals and bog.approvals.list and #bog.approvals.list()) or 0
  items[#items+1]={key='toolbar:inbox',label=pending>0 and ('Inbox ('..pending..')') or 'Inbox',
    action=function()require('core.inboxview').open()end}
  if self:live() then
    items[#items + 1] = { key='toolbar:stop',label = "Stop", tone = style.warn,
                          action = function() self:stop() end }
  else
    items[#items + 1] = { key='toolbar:new-task',label = "New task",
                          action = function() self:ask_task() end }
  end
  items[#items + 1] = { key='toolbar:model',label = (bog.session and bog.session.model) or "?",
                        command = "agent:set-model", dim = true }
  items[#items + 1] = { key='toolbar:close',label = "Close", action = function()
    local node = core.root_view:get_primary_node()
    node:close_active_view(core.root_view.root_node)
  end }
  return items
end

function SwarmView:draw_roster(font, charw, x, y, lh, voff, cols, rows)
  local recs = self:records()
  local wide = cols >= WIDE_COLS
  -- Column starts, in characters. Two sets: the full table, and one that keeps
  -- id / agent / state / activity when the pane is narrow.
  local C = wide and { id = 1, kind = 6, state = 19, model = 40, time = 58, out = 65, cost = 72, act = 82 }
                  or { id = 1, kind = 6, state = 17, act = 38 }

  cell(font, charw, x, y + voff, C.id, "id", style.dim)
  cell(font, charw, x, y + voff, C.kind, "agent", style.dim)
  cell(font, charw, x, y + voff, C.state, "state", style.dim)
  if wide then
    cell(font, charw, x, y + voff, C.model, "model", style.dim)
    cell(font, charw, x, y + voff, C.time, "time", style.dim)
    cell(font, charw, x, y + voff, C.out, "out", style.dim)
    cell(font, charw, x, y + voff, C.cost, "spent", style.dim)
  end
  cell(font, charw, x, y + voff, C.act, "activity", style.dim)
  y = y + lh

  if #recs == 0 then
    cell(font, charw, x, y + voff, C.id,
      (core.studio and core.studio.engine) and "(no agents yet)"
        or "(no swarm running -- ask the chat to spawn, or New task)", style.dim)
    return y + lh
  end

  -- Window the list around the selection when there are more agents than rows,
  -- so the one you are reading about cannot scroll out from under you.
  local start = 1
  if #recs > rows then
    local i = 1
    for k, rec in ipairs(recs) do if rec.id == self.selected then i = k end end
    start = common.clamp(i - rows // 2, 1, #recs - rows + 1)
  end

  local now = os.time()
  for n = 1, math.min(rows, #recs) do
    local rec = recs[start + n - 1]
    if not rec then break end
    local sel = rec.id == self.selected
    local hov = self.mouse and widgets.inside(
      { x = x, y = y, w = self.size.x - (x - self.position.x) * 2, h = lh },
      self.mouse.x, self.mouse.y)
    if sel or hov then
      renderer.draw_rect(x, y, self.size.x - (x - self.position.x) * 2, lh,
        sel and style.selection or style.line_highlight)
    end
    local word, colour = state_word(self:state_of(rec))
    local el = (rec.t_end or now) - (rec.t0 or now)
    -- style.dim is chosen to recede against style.background; on the selection
    -- fill it recedes all the way out of legibility, so the secondary columns
    -- step up a shade on the row you are actually reading.
    local quiet = sel and style.text or style.dim
    if sel and colour == style.dim then colour = style.text end
    cell(font, charw, x, y + voff, C.id, rec.short_id or tostring(rec.id), style.text, 4)
    cell(font, charw, x, y + voff, C.kind, (rec.worker and '↳ ' or '')..(rec.kind or "agent"), style.accent,
         (C.state - C.kind) - 1)
    cell(font, charw, x, y + voff, C.state, word, colour,
         ((wide and C.model or C.act) - C.state) - 1)
    if wide then
      cell(font, charw, x, y + voff, C.model, rec.model or "?", quiet, 17)
      cell(font, charw, x, y + voff, C.time, feed.mmss(el), quiet, 6)
      cell(font, charw, x, y + voff, C.out, feed.human(rec.bytes), quiet, 6)
      cell(font, charw, x, y + voff, C.cost, SwarmView.spend(rec) or "", quiet, 9)
    end
    -- the narrow table has no spent column: the activity leads with it, and
    -- with the jail the agent runs in, which has no column at all
    local spent = not wide and SwarmView.spend(rec)
    spent = (spent and (spent .. "  ") or "") .. (SwarmView.jail(rec) and ("[" .. SwarmView.jail(rec) .. "] ") or "")
    -- A row waiting on approval says so where its activity would be, in warn,
    -- so the request is legible from the index without opening the detail pane.
    -- The state column already reads "waiting on approval"; this is the what.
    local pend = rec.fleet_origin=='external' and rec.request or self:pending_for(rec.id)
    if pend then
      cell(font, charw, x, y + voff, C.act,
        spent .. (threadview.wait_text(rec.wait) and threadview.wait_text(rec.wait) .. ": " or "approve? ") .. pend.name .. " " .. (pend.summary or ""):gsub("%s+", " "),
        style.warn, cols - C.act)
    else
      -- a stopped thread: what it waits on and for how long, as the cTUI says it (BSWARM-45)
      local activity=threadview.wait_text(rec.wait) or rec.activity==rec.state and word or rec.activity or feed.activity(rec)
      cell(font, charw, x, y + voff, C.act, spent..(SwarmView.MARK[SwarmView.attention(rec)] or '')..activity, rec.attention and style.warn or style.text, cols - C.act)
    end
    local id = rec.id
    self.hits[#self.hits + 1] = {
      x = x, y = y, w = self.size.x - (x - self.position.x) * 2, h = lh,
      item = { id = "agent" .. id, action = function()
        self.selected = id
        self.action_focus:clear()
        core.redraw = true
      end },
    }
    y = y + lh
  end
  if #recs > rows then
    cell(font, charw, x, y + voff, 1,
      string.format("... %d more agent(s)", #recs - rows), style.dim)
    y = y + lh
  end
  return y
end

-- Who holds what and which work is waiting: the shared blackboard (lua/bb.lua
-- over src/lbb.c), the same rows every agent and every boggart process on the
-- machine reads, drawn so a fleet's contention and stuck work are visible
-- before they become a conflict or a stall.
--
-- Claims are advisory: agents announce a claim on what they touch (the edit
-- tools do it for files; bb.claim for anything else), so this is "who says they
-- are on what", not a lock. A claim with a lease shows the time it has left.
-- Work is one line per queue (an HTN plan's unordered group, a worker pool)
-- with its counts, then the items someone holds and the lease each has left;
-- an item whose holder stopped renewing says "lease expired", since the next
-- take hands it on.
local BOARD_REFRESH_S = 1   -- the board is SQL; read it once a second, not per frame

local function secs(n)
  if n >= 3600 then return string.format("%dh%02dm", n // 3600, (n % 3600) // 60) end
  if n >= 60 then return string.format("%dm%02ds", n // 60, n % 60) end
  return string.format("%ds", n)
end

-- board_rows(board) -> { {text, tone} }: the lines the board section draws, as
-- plain data so a test can read what the view shows. tone is a style key.
function SwarmView.board_rows(board)
  local rows = {}
  if #board.claims > 0 then
    rows[#rows + 1] = { "CLAIMS", "dim" }
    for _, c in ipairs(board.claims) do
      local who = c.holder .. (c.mode == "read" and " (read)" or "")
      if c.ticket then who = who .. " [" .. c.ticket .. "]" end
      local tail = c.ttl_left and ("  " .. secs(c.ttl_left) .. " left") or ""
      rows[#rows + 1] = { string.format("%s  %s%s%s", c.resource, who,
        c.intent and ("  " .. c.intent) or "", tail), "text" }
    end
  end
  if #board.queues > 0 then
    rows[#rows + 1] = { "WORK", "dim" }
    for _, q in ipairs(board.queues) do
      local parts = {}
      for _, k in ipairs({ "open", "claimed", "expired", "done", "failed", "cancelled" }) do
        if q[k] > 0 then parts[#parts + 1] = q[k] .. " " .. (k == "claimed" and "held" or k) end
      end
      rows[#rows + 1] = { q.queue .. "  " .. table.concat(parts, ", "),
        q.failed > 0 and "warn" or (q.live > 0 and "text" or "dim") }
      for _, h in ipairs(q.held) do
        local lease = h.status == "expired" and "lease expired"
          or (secs(h.lease_left) .. " left")
        rows[#rows + 1] = { string.format("  %s  %s  %s%s", h.title, h.owner or "?", lease,
          (h.attempts or 1) > 1 and ("  attempt " .. h.attempts) or ""),
          h.status == "expired" and "warn" or "accent" }
      end
    end
  end
  return rows
end

function SwarmView:board_snapshot()
  local now = system.get_time()
  if not self.board_at or now - self.board_at >= BOARD_REFRESH_S then
    self.board_at = now
    local ok, board = pcall(function() return require("bb").board() end)
    self.board_rows_cache = ok and SwarmView.board_rows(board) or {}
  end
  return self.board_rows_cache
end

-- Returns the y it consumed; draws nothing and consumes nothing when the
-- board is empty.
function SwarmView:draw_board(font, charw, x, y, lh, voff, cols, max_rows)
  local rows = self:board_snapshot()
  self.board_drawn = {}
  if #rows == 0 then return y end
  local shown = math.min(#rows, math.max(2, max_rows))
  if #rows > shown then shown = shown - 1 end
  for i = 1, shown do
    local r = rows[i]
    local text = feed.strip(r[1]):gsub("%s+$", "")
    cell(font, charw, x, y + voff, 0, text, style[r[2]] or style.text, cols)
    self.board_drawn[#self.board_drawn + 1] = text
    y = y + lh
  end
  self.board_more = #rows - shown
  if #rows > shown then
    cell(font, charw, x, y + voff, 0, string.format("... and %d more", #rows - shown), style.dim)
    y = y + lh
  end
  return y
end

-- The bus. Journal rows carry the payload the C bus wrote, which the Lua layer
-- JSON-encodes, so the interesting part is one decode away; a row that will
-- not decode is shown raw rather than dropped.
function SwarmView:draw_journal(font, charw, x, y, lh, voff, cols, rows)
  cell(font, charw, x, y + voff, 0, "BUS", style.dim)
  y = y + lh
  local n = #self.journal
  if n == 0 then
    cell(font, charw, x, y + voff, 0, "(nothing on the bus yet)", style.dim)
    return
  end
  for i = math.max(1, n - rows + 1), n do
    local r = self.journal[i]
    local route = (r.from_id or 0) .. (r.to_id and ("->" .. r.to_id)
                  or (r.topic and (" #" .. r.topic) or ""))
    local text = r.payload or ""
    local ok, m = pcall(bog.json.decode, text)
    if ok and type(m) == "table" then
      text = tostring(m.text or m.kind or "")
      if m.kind == "result" then
        text = string.format("result%s: %s", m.ok == false and " [error]" or "",
          tostring(m.text or ""))
      end
    end
    text = feed.strip(text):gsub("%s+", " ")
    -- A row still waiting to be marked processed is a message in flight; dim
    -- is for the ones the receiving agent has already consumed.
    local colour = r.processed_at and style.dim or style.text
    cell(font, charw, x, y + voff, 0, os.date("%H:%M:%S", r.ts or 0), style.dim, 8)
    cell(font, charw, x, y + voff, 9, r.kind or "?", style.keyword, 10)
    cell(font, charw, x, y + voff, 20, route, style.accent, 10)
    cell(font, charw, x, y + voff, 31, text, colour, math.max(4, cols - 31))
    y = y + lh
  end
end

function SwarmView:draw_detail(font, charw, x, y, lh, voff, cols, rows)
  local rec = self:selected_record()
  if not rec then
    cell(font, charw, x, y + voff, 0, "AGENT", style.dim)
    cell(font, charw, x, y + lh + voff, 0,
      "(click an agent above to read what it is saying)", style.dim)
    return
  end

  if rec.fleet_origin == "external" then
    local registry = require("core.fleetagents").registry
    local phase=select(1,state_word(rec.state))
    cell(font, charw, x, y + voff, 0, rec.name .. "  " .. rec.provider .. "  " .. phase, style.accent, cols)
    y = y + lh
    y=self:draw_actions(font,actions.external(self,rec),x,y,x+cols*charw)
    for _,text in ipairs { rec.worker and ("owning TUI: "..tostring((registry:get(rec.parent) or {}).short_id or rec.parent)) or ("pane: " .. (rec.pane_id or rec.short_id or rec.id)), "cwd: " .. (rec.cwd or "?"),
      "session: " .. tostring(rec.session_id or "?") .. "  model: " .. tostring(rec.model or "?")
        .. (SwarmView.spend(rec) and ("  spent: " .. SwarmView.spend(rec)) or "")
        .. (SwarmView.jail(rec) and ("  jail: " .. SwarmView.jail(rec)) or ""),
      rec.worker and ("parent session: "..tostring(rec.parent_session_id or '?')) or ("process: " .. tostring(rec.pid or "?") .. (rec.exit_status and rec.exit_status>=0 and ("  exit: " .. rec.exit_status) or "")),
      threadview.wait_text(rec.wait) or rec.activity==rec.state and phase or rec.activity or "agent activity unknown",
      rec.reported_event and ('Last provider event: '..rec.reported_event) or '',
      rec.wait and '' or SwarmView.attention(rec)=='needs_you' and 'Needs you: focus the pane to respond' or rec.attention and 'Attention: focus the pane to respond' or '',
      rec.request and ('Approval: '..rec.request.summary) or '',
      rec.control_result and (rec.control_result.accepted and 'Action accepted' or 'Action rejected: '..(rec.control_result.error or 'unknown reason')) or '',
      rec.error or "" } do
      if y + lh > self.position.y + self.size.y - style.padding.y then break end
      cell(font,charw,x,y+voff,0,text,style.text,cols);y=y+lh
    end
    -- the hunk or command the approval is about (BMUX-157)
    -- a long line is folded, and what does not fit is counted: the buttons
    -- above must not stand over a change that only looks whole
    local asked={}
    for _,line in ipairs(SwarmView.request_lines(rec.request)) do
      for _,piece in ipairs(feed.wrap(line[2],cols)) do asked[#asked+1]={line[1],piece} end
    end
    local fit=math.floor((self.position.y+self.size.y-style.padding.y-y)/lh)
    for i=1,math.min(#asked,fit) do
      local line=asked[i]
      if i==fit and fit<#asked then line={'file','... '..(#asked-i+1)..' more lines: make this pane taller to read them'} end
      cell(font,charw,x,y+voff,0,line[2],line[1]=='add' and style.good or line[1]=='del' and style.error or style.dim,cols);y=y+lh
    end
    return
  end

  local word = select(1, state_word(self:state_of(rec)))
  cell(font, charw, x, y + voff, 0, string.format(
    "AGENT %d  %s  %s%s  %s out  %d tool call%s%s", rec.id, rec.kind or "agent", word,
    rec.parent and ("  parent " .. rec.parent) or "", feed.human(rec.bytes),
    rec.tools or 0, (rec.tools or 0) == 1 and "" or "s",
    SwarmView.spend(rec) and ("  " .. SwarmView.spend(rec) .. " spent") or ""), style.dim, cols)
  y = y + lh

  -- If this agent failed its exit contract, say WHY -- the deliverable it did not
  -- produce, the verify that failed, the budget it hit -- not just "error".
  -- agent_status scans the record log, so memoize per wall-second (keyed on
  -- last_poll) rather than reading SQLite every frame while the store is busiest.
  if self._astatus_at ~= self.last_poll then self._astatus, self._astatus_at = {}, self.last_poll end
  local xs = self._astatus[rec.id]
  if xs == nil then
    xs = (bog.telemetry and bog.telemetry.agent_status and bog.telemetry.agent_status(rec.id)) or false
    self._astatus[rec.id] = xs
  end
  if xs and xs.delivered == false and xs.reason then
    cell(font, charw, x, y + voff, 0, "failed: " .. tostring(xs.reason):sub(1, math.max(1, cols - 8)),
      style.error, cols)
    y = y + lh
    rows = rows - 1
  end

  -- The interactive approval surface. A sub-agent whose gated tool needs a
  -- yes/no parks in shell/agent/approval.lua and registers the request here;
  -- this is where it is read and answered. Approve lets the call through,
  -- Reject returns the model a permission error, and "Approve all" grants this
  -- agent a blanket allow so it stops asking. The decision resolves the parked
  -- coroutine within a frame or two -- the gate is polling for exactly this.
  local pend = self:pending_for(rec.id)
  if pend then
    cell(font, charw, x, y + voff, 0, string.format("wants to run '%s': %s",
      pend.name, ((pend.summary or ""):gsub("%s+", " "))), style.warn, cols)
    y = y + lh
    local before=y;y=self:draw_actions(font,actions.approvals(self,rec,pend),x,y,x+cols*charw)
    rows = rows - math.ceil((y-before) / lh) - 1
  end

  -- Per-actor controls, and only the ones the engine actually has: pause and
  -- kill are lua/sched.lua's; approval, when one is pending, is the block above.
  local a = bog.sched and bog.sched.by_id and bog.sched.by_id[rec.id]
  if a then
    local before=y;y=self:draw_actions(font,actions.actor(self,rec,a),x,y,x+cols*charw)
    rows = rows - math.ceil((y-before) / lh)
  end

  local src = rec.lines or {}
  if #src == 0 and (rec.partial or "") == "" then src = self:transcript(rec.id) end
  -- Only the last few source lines can survive the tail once wrapped, so wrap
  -- those rather than the whole scrollback.
  local tail = feed.tail(src, rows * 2 + 4)
  if rec.partial and rec.partial ~= "" then tail[#tail + 1] = rec.partial end
  local wrapped = {}
  for _, line in ipairs(tail) do
    for _, piece in ipairs(feed.wrap(line, cols)) do wrapped[#wrapped + 1] = piece end
  end
  if #wrapped == 0 then wrapped = { "(nothing yet)" } end
  for _, line in ipairs(feed.tail(wrapped, rows)) do
    local colour = style.text
    if line:sub(1, 2) == "> " then colour = style.keyword
    elseif line:sub(1, 2) == "* " then colour = style.dim end
    cell(font, charw, x, y + voff, 0, line, colour)
    y = y + lh
  end
end

-- Short forms for the totals bar, where "3 waiting on io" would crowd out
-- everything else.
local TALLY = {
  { "run", "running" }, { "io", "io" }, { "mail", "mail" },
  { "proc", "in a command" }, { "paused", "paused" }, { "stopped", "stopped" },
  { "done", "done" }, { "err", "crashed" },
  { "alive", "alive (activity unknown)" }, { "starting", "starting" },
  { "exited", "exited" }, { "failed", "failed" }, { "unreachable", "unreachable" },
  { "idle", "idle" }, { "approve", "waiting on approval" }, { "waiting_for_answer", "waiting for answer" },
}
local ALWAYS = { run = true, io = true, mail = true, done = true, err = true }

function SwarmView:draw_totals(font, charw, x, y, cols)
  local t = feed.totals(self:records())
  -- The states are counted from the same state_of() the roster rows use, so
  -- the bar and the rows cannot disagree. feed.totals counts only the five it
  -- has words for, which is why a stopped swarm read "3 done, 1 crashed" under
  -- four rows that all said "stopped".
  local n = {}
  for _, rec in ipairs(self:records()) do
    local s = self:state_of(rec)
    if s=='running' then s='run' elseif s=='waiting_for_approval' then s='approve' end
    n[s] = (n[s] or 0) + 1
  end
  local parts = { { string.format("%d agent%s", t.n, t.n == 1 and "" or "s"), style.text } }
  for _, e in ipairs(TALLY) do
    local c = n[e[1]] or 0
    if c > 0 or ALWAYS[e[1]] then
      local colour = select(2, state_word(e[1]))
      parts[#parts + 1] = { string.format("%d %s", c, e[2]),
                            c > 0 and colour or style.dim }
    end
  end
  -- Reliability scoreboard (computed telemetry), so the fleet's QUALITY is in
  -- view, not just a count of states: what fraction actually delivered, whether
  -- any agent falsely reported success, and whether the fleet is over-thinking.
  -- kpis() reads + JSON-decodes the record log, so memoize per wall-second
  -- (keyed on last_poll) rather than every frame while a fleet is running.
  local run_id = bog.session and bog.session.id
  if self._kpis_at ~= self.last_poll then
    self._kpis = (run_id and bog.telemetry and bog.telemetry.kpis and bog.telemetry.kpis(run_id)) or false
    self._kpis_at = self.last_poll
  end
  local k = self._kpis or nil
  if k and (k.agents or 0) > 0 then
    parts[#parts + 1] = { string.format("%.0f%% delivered", 100 * (k.deliverable_rate or 0)),
      (k.deliverable_rate or 0) >= 0.999 and style.good or style.error }
    if (k.false_success or 0) > 0 then
      parts[#parts + 1] = { string.format("%d false-ok", k.false_success), style.error }
    end
  end
  if k and k.think_output_ratio and k.think_output_ratio > 12 then
    parts[#parts + 1] = { string.format("think:out %.0f", k.think_output_ratio), style.error }
  end
  parts[#parts + 1] = { feed.human(t.bytes) .. " out", style.dim }
  parts[#parts + 1] = { feed.mmss(self.t0
    and ((self:live() and os.time() or self.last_poll) - self.t0) or 0), style.dim }
  local col = 0
  for _, p in ipairs(parts) do
    if col >= cols then break end
    cell(font, charw, x, y, col, p[1], p[2], cols - col)
    col = col + #p[1] + 2
  end
  -- The last thing that happened, in the space that is left. Clipped rather
  -- than allowed to run off the window: a message that leaves the frame is a
  -- message nobody can read the end of.
  if self.notice and col + 8 < cols then
    cell(font, charw, x, y, col + 1, self.notice.text,
      self.notice.bad and style.error or style.good, cols - col - 1)
  end
end

function SwarmView:draw()
  self:draw_background(style.background)
  local font = style.code_font
  local lh = font:get_height() * config.line_height
  local voff = (lh - font:get_height()) / 2
  local charw = font:get_width("0")
  local pad, vpad = style.padding.x, style.padding.y
  local bh = widgets.height(font)
  self.hits = {}

  -- ---- toolbar ------------------------------------------------------------
  local top = self.position.y
  local toolbar=self:toolbar_items()
  local _,tb_bottom=widgets.wrap_layout(font,toolbar,self.position.x+pad,top+vpad,self.position.x+self.size.x-pad)
  local tb_h = tb_bottom-top+vpad
  renderer.draw_rect(self.position.x, top, self.size.x, tb_h, style.background2)
  renderer.draw_rect(self.position.x, top + tb_h - 1, self.size.x, 1, style.divider)
  local endx = self.position.x + pad
  for _, hit in ipairs(widgets.wrap_row(font, toolbar,
      self.position.x + pad, top + vpad, self.mouse,self.position.x+self.size.x-pad)) do
    self.hits[#self.hits + 1] = hit
    endx = math.max(endx, hit.x + hit.w)
  end
  -- What this swarm can spawn, stated rather than offered: nothing here is
  -- pressable because there is nothing to press -- the coordinator decides
  -- what to spawn, not the person watching.
  local names = bog.agents and table.concat(bog.agents.list(), " ")
  if names then
    endx = endx + pad
    local room = math.floor((self.position.x + self.size.x - pad - endx) / charw)
    renderer.draw_text(font, feed.clip("spawns: " .. names, room), endx,
      top + vpad + (bh - font:get_height()) / 2, style.dim)
  end

  -- ---- totals bar ---------------------------------------------------------
  local sb_h = lh + vpad
  local sb_y = self.position.y + self.size.y - sb_h
  self.action_bottom=sb_y
  renderer.draw_rect(self.position.x, sb_y, self.size.x, sb_h, style.background2)
  renderer.draw_rect(self.position.x, sb_y, self.size.x, 1, style.divider)
  local x = self.position.x + pad
  local w = self.size.x - pad * 2
  local cols = math.max(20, math.floor(w / charw))
  self:draw_totals(font, charw, x, sb_y + vpad / 2 + voff, cols)
  local body_y = top + tb_h + vpad
  local body_h = math.max(lh * 3, sb_y - body_y - vpad)

  -- ---- roster -------------------------------------------------------------
  -- Capped at just under half the body: the roster is the index, and the pane
  -- underneath is where the reading happens.
  local n = math.max(#self:records(), 1)
  local roster_rows = math.max(1, math.min(n, math.floor(body_h * 0.45 / lh) - 1))
  local y = self:draw_roster(font, charw, x, body_y, lh, voff, cols, roster_rows)

  y = y + vpad / 2
  renderer.draw_rect(x, y, w, math.max(1, SCALE), style.divider)
  y = y + vpad

  -- ---- claims and work on the shared board (only when there are any) ------
  -- At most a third of what is left, so the detail and bus panes keep room.
  local board_before = y
  local left = self.position.y + self.size.y - sb_h - y
  y = self:draw_board(font, charw, x, y, lh, voff, cols, math.max(4, math.floor(left / 3 / lh)))
  if y > board_before then
    renderer.draw_rect(x, y, w, math.max(1, SCALE), style.divider)
    y = y + vpad
  end

  -- ---- detail + bus -------------------------------------------------------
  -- Side by side when there is room for two readable columns, stacked when
  -- there is not. Nothing here scrolls: both panes show their tail, which is
  -- the part of a live log anyone is actually looking at.
  local pane_h = math.max(lh * 2, self.position.y + self.size.y - sb_h - vpad - y)
  local pane_rows = math.max(1, math.floor(pane_h / lh))
  if cols >= SPLIT_COLS then
    local left_cols = math.floor(cols * 0.55)
    local right_x = x + (left_cols + 2) * charw
    renderer.draw_rect(right_x - charw, y, math.max(1, SCALE), pane_h, style.divider)
    self.detail_bottom=y+pane_h
    core.push_clip_rect(x,y,(left_cols-1)*charw,pane_h)
    self:draw_detail(font, charw, x, y, lh, voff, left_cols - 1, pane_rows - 1)
    core.pop_clip_rect()
    self:draw_journal(font, charw, right_x, y, lh, voff, cols - left_cols - 2, pane_rows - 1)
  else
    local half = math.max(1, pane_rows - 3)
    self.detail_bottom=y+half*lh
    core.push_clip_rect(x,y,w,half*lh)
    self:draw_detail(font, charw, x, y, lh, voff, cols, half - 1)
    core.pop_clip_rect()
    self:draw_journal(font, charw, x, y + half * lh, lh, voff, cols,
      pane_rows - half - 1)
  end
  self:draw_action_focus()
end

-- The FLEET workspace and `swarm:open` must share one roster: constructing
-- a second SwarmView over the same scheduler is two UIs on one fleet.
function SwarmView.ensure()
  if not instance then instance = SwarmView() end
  return instance
end

function SwarmView.open()
  local studio = core.studio
  if studio and not studio.legacy and studio.switch_workspace then
    studio.switch_workspace("fleet")
    return SwarmView.ensure()
  end
  -- Singleton, reused wherever it lives -- see studio.open_settings for why the
  -- search is over the whole root and not just the primary node. A workspace can
  -- stash a view OUT of the live tree, so a cross-workspace reopen used to
  -- build a SECOND roster over the one process-global swarm.
  SwarmView.ensure()
  local node = core.root_view.root_node:get_node_for_view(instance)
  if node then
    node:set_active_view(instance)
  else
    core.root_view:get_primary_node():add_view(instance)
  end
  core.set_active_view(instance)
  return instance
end

function SwarmView.current() return instance end

command.add(nil, {
  ["swarm:open"] = function() SwarmView.open() end,
  -- Pin the selected worker in its own pane (core.workerview, BSTUD-98).
  ["fleet:open-worker-pane"] = function()
    local rec = instance and instance:selected_record()
    local _, err = require("core.workerview").open(rec and rec.id)
    if err then core.log("no running worker selected in Fleet") end
  end,
  ["swarm:start"] = function() SwarmView.open():ask_task() end,
  ["swarm:stop"] = function()
    if instance and instance:live() then instance:stop()
    else core.log("no swarm running") end
  end,
})

return SwarmView
