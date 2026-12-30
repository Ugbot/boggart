-- agentview.lua -- the agent panel.
--
-- A lite View that talks to boggart. The integration rests on one inversion,
-- the same one the cTUI (lua/tui.lua) uses in the terminal: the editor owns
-- the frame loop and pumps the agent, never the other way round. lite calls
-- update() ~60 times a second; each call turns the agent's coroutine a little
-- and returns immediately. Nothing here blocks, so a model thinking for thirty
-- seconds cannot freeze the window.
--
-- The agent runs as a coroutine rather than a thread because boggart's
-- transport was already built to yield: api.stream_async yields ("io", req),
-- proc.run yields ("proc", handle). Resume it, it does a slice and yields, we
-- draw a frame. That is the whole trick, and it is why this needs no locks.
--
-- Approval works the same way. run_tool is a hook boggart already supports, so
-- a gated tool call simply yields ("approve") until the user decides, and the
-- turn continues from exactly where it stopped.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local difflib = require "core.diff"
local marks = require "core.marks"
local command = require "core.command"
local widgets = require "core.widgets"
local tokenizer = require "core.tokenizer"
local syntax = require "core.syntax"

-- The interactive `choose` menu (lua/choose.lua): the agent can raise it
-- mid-turn and the tool PARKS the turn until a front end sets a decision. This
-- view is one such front end. Reachable because boggart's own lua modules are
-- on the require path (registered in C, bogembed) independently of lite's.
local choose = require "choose"
local perm = require "perm"
local serverasks = require "core.serverasks"
local complete = require "core.agentcomplete"
local mention = require "mention"
local take = require "take"
local keymap = require "core.keymap"
local vimmode = require "vimmode"
-- The shared modal-editing grammar (docs/vim-unify.md P2): the composer's own
-- adapter over {lines, cy, cx, edit_mode} lives below (search "Vim adapter"),
-- so normal/visual-mode keys run the SAME engine the cTUI composer uses.
local vim = require "vim"
local grapheme = require "grapheme"
-- Images in the chat (BSTUD-89), maths in replies and the composer's
-- Markdown colouring (BSTUD-99).
local chatimages = require "core.chatimages"
local composermd = require "core.composermd"
local texmath = require "texmath"

local AgentView = View:extend()

-- Caret blink, matched to the editor (docview.lua) so the composer caret looks
-- and behaves like the one in a document: a drawn bar that blinks, not a "|"
-- character wedged into the text (which reflowed the line as it moved).
local blink_period = 0.8

local ROLE = {
  user      = { prefix = "› ", color = "accent" },
  assistant = { prefix = "",   color = "text" },
  -- Tool lines are what the agent did, not what it said: quiet, so the reply
  -- and your own messages stay the loudest things on screen.
  tool      = { prefix = "» ", color = "dim" },
  diff      = { prefix = "",   color = "text" },
  error     = { prefix = "!! ", color = "error" },
  system    = { prefix = "·  ", color = "dim" },
  thinking  = { prefix = "",   color = "dim" },
}

-- Permission modes and the gated-tool list live in lua/perm.lua so a mode
-- means the same thing in the studio, the cTUI and any other front end.
AgentView.MODES = perm.MODES

-- Memory tools fold into one summary line (see note_memory).
local MEMORY_VERB = { remember = "saved", recall = "looked up", forget = "forgot" }

-- lua/speak.lua, when this build has it (nil otherwise, and every read-aloud
-- affordance simply does not appear).
local function speak_mod()
  local ok, m = pcall(require, "speak")
  return ok and type(m) == "table" and m.speak and m or nil
end

function AgentView:new()
  AgentView.super.new(self)
  -- once per process: sent pastes past their keep time (BMUX-312)
  if not AgentView._pastes_pruned then AgentView._pastes_pruned = true; AgentView.prune_pastes() end
  require("core.titlestatus").track(self)
  self.scrollable = true
  self.entries = {}
  self.busy = false
  self.co = nil
  self.status = "idle"
  self.approve_all = false     -- "always allow" for this session
  self.mode = perm.state().mode -- shared with /mode and the cTUI
  self.tool_policy = perm.state().tool_policy
  -- These are process-global hooks that boot.lua's /clear and copy call. Every
  -- AgentView construction used to overwrite them with closures over *its* self,
  -- so a second view left the first one's /clear pointing at a dead view (and
  -- vice versa). Bind late instead: resolve the live agent view (core.studio.view,
  -- kept current by the workspace switch) at call time.
  if bog then
    bog.copy_text = function(s) pcall(system.set_clipboard, s) end
    bog.clear_ui = function()
      local v = (core.studio and core.studio.view) or self
      v.entries = {}
      v:push("system", "conversation cleared")
    end
  end

  -- Read-aloud is driven from here (the reply buttons and auto-read at turn
  -- end), so lua/speak.lua's own turn:end listener stands down and a reply is
  -- never spoken twice. Redraw when speech starts or stops so the buttons flip.
  local okspk, spk = pcall(require, "speak")
  if okspk and spk then
    spk.ui_driven = true
    if bog and bog.events and not AgentView._speak_hook then
      AgentView._speak_hook = true
      bog.events.on("speak:state", function() core.redraw = true end)
    end
  end

  -- Mark and reload files ANY agent writes, not just the coordinator. The
  -- run_tool hook below only wraps this turn's own calls, so a spawned worker's
  -- write produced no mark and no reload -- the fleet's edits were the least
  -- reviewed. file:write/file:edit fire for every agent; relay them to the live
  -- view (subscribed once for the class). queue_dirty dedupes by path, so the
  -- coordinator's own writes -- which the hook also queues -- are not doubled.
  if bog and bog.events and not AgentView._file_hook then
    AgentView._file_hook = true
    local function relay(_, data)
      local v = core.studio and core.studio.view
      if v and data and data.path then v:note_file_write(data.path) end
    end
    pcall(bog.events.on, "file:write", relay)
    pcall(bog.events.on, "file:edit", relay)
  end

  -- vimmode.mode() can flip live (command palette, keybinding, the cTUI) while
  -- this view is open. Only "off" needs a reaction here: it must never leave a
  -- user stuck in normal/visual/vline mode with modal editing turned off.
  -- Registered once per class, resolving the live view at call time, same as
  -- the hook above. Field access only (no method/adapter lookups) -- this
  -- closure is created before the adapter section below is defined, and a
  -- forward local reference from here would resolve to a global, not it.
  if bog and bog.events and not AgentView._vimmode_hook then
    AgentView._vimmode_hook = true
    pcall(bog.events.on, "vimmode:changed", function(_, data)
      local v = core.studio and core.studio.view
      if v and data and data.mode == "off" and v.edit_mode ~= "insert" then
        v.sel_anchor = nil
        if v._va then v._va._vs = nil end -- drop any pending command/selection
        v:set_edit_mode("insert")
      end
    end)
  end
  self.pending = nil           -- { name, input, diff, path, decision }
  self.history, self.hpos = {}, 0
  self.docked = false
  self.mode_hit, self.model_hit, self.role_hit = nil, nil, nil
  self:_sync_history()

  -- The composer's modal context, in the neovim sense -- distinct from
  -- self.mode above, which is the approval policy. "insert" is a text field
  -- (every key types); "normal" turns the whole panel into a viewport the
  -- shell's spine can browse with j/k/gg/G. Escape leaves insert, and
  -- i/a/o/c/: (or a click, or the send key) return to it.
  --
  -- Gated on the shared lua/vimmode.lua setting: "off" is plain insert-only
  -- (the Zed-shaped default, no modal state reachable at all), "on" still
  -- opens in insert, and "mandatory" is the one mode that opens in normal.
  self.edit_mode = vimmode.starts_normal() and "normal" or "insert"

  -- Input state: a line array plus a caret, so this behaves like a text field
  -- rather than a string you can only backspace through.
  self.lines, self.cy, self.cx = { "" }, 1, 1
  self.blink_timer, self.blink_last = 0, nil   -- caret blink, reset on move
  self.last_cx, self.last_cy = 1, 1

  -- Announce an async chooser. With this set the `choose` tool parks the turn
  -- here (like the approval gate) and waits for a decision, instead of degrading
  -- to a text-only fallback. Only ever set it: clearing it would silently turn
  -- the menu back into prose the next time one is raised.
  if bog then bog.choice_ui = true end
  -- and somebody an MCP server can ask
  serverasks.install()

  self:push("system", "boggart " .. (bog and bog.version or "?")
    .. "   model " .. self:model())
  self:push("system", AgentView.KEY_HINT)
  local pnote = perm.state().notice -- a saved permission mode nobody can read
  if pnote then self:push("error", pnote) end
  if bog and not self:has_creds() then
    -- Tag these so welcomeview can retract them once credentials arrive without
    -- matching on their English text (which drifts the moment the copy changes).
    -- The Welcome tab is open right next to this one with two buttons on it,
    -- so sending someone to a command-palette incantation instead was the
    -- application disagreeing with itself. Name the visible thing first.
    self:push("system", "No model configured yet -- the Welcome tab has the two ways to fix that.",
      { hint = "no-creds" })
    self:push("system", "Menu: Agent > Models... to pick one, or Agent > Set API key. "
      .. "boggart knows 16 providers out of the box.",
      { hint = "no-creds" })
  end
end

-- The keys worth knowing on day one, and the door to the rest. It used to list
-- eight shortcuts in one grey run, at the moment the reader had the least
-- context to sort them; the cheatsheet (shell/shortcuts.lua) already holds the
-- full set. F1 rather than "?": "?" opens it only when not typing, and the
-- composer has focus when this line is read, so "?" there types a question mark.
AgentView.KEY_HINT = "enter sends \u{00B7} /commands \u{00B7} F1 all shortcuts"

function AgentView:model()
  return (bog and bog.session and bog.session.model) or "?"
end

function AgentView:has_creds()
  local ok, has = pcall(function() return auth.has_key() or auth.base_url() end)
  return ok and has
end

function AgentView:get_name()
  -- ASCII, because the bundled fonts have no pause or bullet glyph and drew
  -- an empty box in the tab. Unicode *content* renders fine now -- there is a
  -- fallback chain for that -- but a label is chrome, and chrome should not
  -- depend on which fonts a machine happens to have.
  if self.pending or self.server_form then return "Agent [?]" end
  return self.busy and "Agent ..." or "Agent"
end

-- ---------------------------------------------------------------------------
-- Transcript
-- ---------------------------------------------------------------------------

function AgentView:push(role, text, extra)
  local e = { role = role, text = text or "" }
  if type(extra) == "table" then for k, v in pairs(extra) do e[k] = v end end
  self.entries[#self.entries + 1] = e
  self.scroll_to_end = true
  core.redraw = true
  return e
end

-- A failed turn, as one line with the rest folded away. api.summarize decides
-- the split: "API key rejected (HTTP 401)." is what most people can act on,
-- and the request id and the provider's JSON are for whoever fixes it --
-- kept, and copyable once opened, but not in the face of everyone else.
function AgentView:push_error(err)
  local head, detail = tostring(err), nil
  if bog and bog.api and bog.api.summarize then
    local ok, h, d = pcall(bog.api.summarize, err)
    if ok and h then head, detail = h, d end
  end
  if detail and detail ~= "" then
    return self:push("error", head, { details = detail, collapsed = true })
  end
  return self:push("error", head)
end

function AgentView:stream(chunk)
  -- The answer has started, so a reasoning model's live thinking is done: tuck
  -- it away collapsed rather than leaving it open above the reply.
  self:collapse_open_thinking()
  local last = self.entries[#self.entries]
  if last and last.role == "assistant" and last.open then
    last.text = last.text .. chunk
  else
    last = { role = "assistant", text = chunk, open = true }
    self.entries[#self.entries + 1] = last
  end
  -- The reply's entry is the reading's key, so its button shows Stop.
  if self.read_token then
    local spk = speak_mod()
    if spk then spk.stream_feed(self.read_token, chunk, last) end
  end
  self.scroll_to_end = true
  core.redraw = true
end

-- Live extended-thinking. Reasoning models (deepseek-flash, o-series, qwen3,
-- extended-thinking Claude) stream a reasoning phase before the answer. Without
-- this the panel sits silent at "streaming" for the whole phase, which reads as
-- stuck. Show it live and open; stream() collapses it when the answer begins.
function AgentView:stream_thinking(chunk)
  local last = self.entries[#self.entries]
  if last and last.role == "thinking" and last.open then
    last.text = last.text .. chunk
  else
    self.entries[#self.entries + 1] =
      { role = "thinking", text = chunk, open = true, collapsed = false }
  end
  self.scroll_to_end = true
  core.redraw = true
end

function AgentView:collapse_open_thinking()
  local last = self.entries[#self.entries]
  if last and last.role == "thinking" and last.open then
    last.open = nil
    last.collapsed = true
  end
end

function AgentView:close_stream()
  self:collapse_open_thinking()
  local last = self.entries[#self.entries]
  if last then last.open = nil end
end

-- @terminal in the studio is the pane the user last worked in; with no pane
-- open it falls back to the shared !bash record (mention.defaults.terminal).
mention.sources.terminal = function()
  local ok, TerminalView = pcall(require, "core.terminalview")
  local view = ok and TerminalView.last_focused and TerminalView.last_focused()
  if not view then return nil end
  local okt, text = pcall(view.tail_text, view, 200)
  if okt and text then return "terminal: " .. view:get_name() .. "\n" .. text end
  return nil
end

-- @-mentions: "explain @src/lauth.c" attaches the file. Expanded at send
-- time via lua/mention.lua so the cTUI and the studio attach the same files.
function AgentView:expand_mentions(text)
  local expanded, notes = mention.expand(text)
  for _, n in ipairs(notes) do
    if n.ok then
      self:push("system", string.format("attached %s (%d bytes)", n.path, n.bytes))
    else
      self:push("error", mention.miss_text(n))
    end
  end
  return expanded
end

-- Repaint the panel from a stored transcript.
--
-- Resuming a session restores the messages the model will see; without this
-- you get a panel that claims to have resumed and shows nothing, which is a
-- worse experience than not resuming at all. Tool results are truncated
-- because the point of scrollback is to remind you what happened, not to
-- replay a 200 KB file read.
local RESULT_PREVIEW = 400

local function brief(v)
  local s = type(v) == "table" and (v.command or v.path or v.pattern or v.file_path)
            or tostring(v)
  s = tostring(s or ""):gsub("%s+", " ")
  if #s > 120 then s = s:sub(1, 120) .. "..." end
  return s
end

function AgentView:repaint(messages)
  self.entries = {}
  local tool_names = {}
  for _, m in ipairs(messages or {}) do
    local c = m.content
    if type(c) == "string" then
      self:push(m.role == "user" and "user" or "assistant", c)
    elseif type(c) == "table" then
      -- Image blocks whose text names them by marker show from the store;
      -- the rest (a transcript from another machine) from the block itself.
      local marked = false
      for _, b in ipairs(c) do
        if type(b) == "table" and b.type == "text" and #chatimages.refs(b.text) > 0 then marked = true end
      end
      if not marked then
        local blocks = {}
        for _, b in ipairs(c) do
          if type(b) == "table" and b.type == "image" then blocks[#blocks + 1] = b end
        end
        local refs = chatimages.from_blocks(blocks)
        if #refs > 0 then
          self:push(m.role == "user" and "user" or "assistant", "[image]", { images = refs })
        end
      end
      for _, b in ipairs(c) do
        if type(b) ~= "table" then
          -- nothing to render
        elseif b.type == "text" then
          if (b.text or ""):match("%S") then
            self:push(m.role == "user" and "user" or "assistant", b.text)
          end
        elseif b.type == "thinking" then
          -- The model's reasoning (extended-thinking, or an OpenAI server's
          -- reasoning_content). It can run to paragraphs, so it lands collapsed
          -- -- a "thought" header you click to expand -- rather than burying the
          -- answer under the working.
          if (b.thinking or ""):match("%S") then
            self:push("thinking", b.thinking, { collapsed = true })
          end
        elseif b.type == "tool_use" then
          if b.id then tool_names[b.id] = b.name end
          self:push("tool", (b.name or "?") .. " " .. brief(b.input), { tool_name = b.name })
        elseif b.type == "tool_result" then
          local text = b.content
          if type(text) == "table" then
            local parts = {}
            for _, blk in ipairs(text) do
              parts[#parts + 1] = type(blk) == "table" and (blk.text or "") or tostring(blk)
            end
            text = table.concat(parts, "\n")
          end
          text = tostring(text or "")
          -- what an image tool saved, and the pictures a result carries,
          -- before the text is cut to its preview
          local imgs = {}
          for _, r in ipairs(chatimages.refs(text)) do imgs[#imgs + 1] = r end
          if tool_names[b.tool_use_id or ""] == "generate_image" then
            for _, r in ipairs(chatimages.paths(text)) do imgs[#imgs + 1] = r end
          end
          if #imgs == 0 and type(b.content) == "table" then imgs = chatimages.from_blocks(b.content) end
          if #text > RESULT_PREVIEW then
            text = text:sub(1, RESULT_PREVIEW)
              .. string.format("\n... (%d more bytes)", #text - RESULT_PREVIEW)
          end
          if text:match("%S") or #imgs > 0 then
            self:push("system", text, #imgs > 0 and { images = imgs } or nil)
          end
        end
      end
    end
  end
  core.redraw = true
end

-- ---------------------------------------------------------------------------
-- Approval
-- ---------------------------------------------------------------------------

-- Build the record the UI shows and the coroutine waits on.
-- Diffs use the studio differ (patience); the mode/policy decision is perm's.
function AgentView:request_approval(name, input)
  local rec = perm.request(name, input)
  -- An edit whose `old` is not unique is left for the tool to refuse; parking
  -- a review of "we don't know what would change" is worse than letting it
  -- fail with the normal validation error.
  if (name == "write" or name == "edit") and rec.path and not rec.diff then
    return nil
  end
  return rec
end

-- What should happen when the model calls `name`: "allow", "ask" or "deny".
-- An explicit per-tool policy always wins over the mode, which is the point of
-- having one -- "manual approval, except never ask about read" is a reasonable
-- thing to want and a mode alone cannot express it.
function AgentView:policy_for(name, input)
  return perm.policy_for(name, self, input)
end

function AgentView:mode_label()
  return perm.mode_at(self.mode).label
end

function AgentView:set_mode(id)
  local found
  for _, m in ipairs(perm.MODES) do if m.id == id then found = m end end
  if not found then return false end
  perm.set_mode(id)
  self.mode = id
  self.approve_all = false   -- a mode change is an explicit re-decision
  perm.state().approve_all = false
  self:push("system", "mode: " .. found.label .. " -- " .. found.help)
  self:reconsider_pending()
  core.redraw = true
  return true
end

-- A mode change has to reach a question that is already on screen. Switching to
-- Autonomous while an approval is parked used to leave the bar up until it was
-- clicked, so the switch looked like it had not taken; Chat-only likewise left
-- a destructive call waiting to be approved. Re-ask the policy for the parked
-- call and settle it when the new mode has an answer.
function AgentView:reconsider_pending()
  local p = self.pending
  if not p or p.decision ~= nil then return end
  -- decide, not policy_for: the mode alone would wave through a call that a
  -- guard (outside the workspace) or a rule still wants a human to see.
  local verdict = perm.decide(p.name, p.input)
  -- a yes from the mode is not a person's (invoke.approval), and a mode is no
  -- answer to an ask that a provider decides (perm.answer)
  if verdict == "allow" and not p.claim then p.decision, p.approval = "approve", { kind = "policy" }
  elseif verdict == "deny" then perm.answer(p, "reject") end
end

-- Mode, "always allow" and per-tool policy live in perm.state() and are shared
-- by every front end and every agent view. The view keeps a copy for drawing;
-- this pulls it back in line, so a change made anywhere (another panel, /mode in
-- the composer, the cTUI) is in force on the next frame rather than the next
-- time this view happens to be the one that was toggled.
function AgentView:sync_permissions()
  local st = perm.state()
  if self.mode ~= st.mode or self.approve_all ~= st.approve_all then
    self.mode, self.approve_all = st.mode, st.approve_all
    self:reconsider_pending()
    core.redraw = true
  end
  self.tool_policy = st.tool_policy
end

function AgentView:cycle_mode()
  return self:set_mode((perm.cycle(self.mode)))
end

function AgentView:decide(decision)
  if not self.pending then return end
  -- "always" is about what the agent does. A server asking for a model call
  -- does not get everything else allowed with it.
  if decision == "always" and self.pending.server_ask then return end
  local always = decision == "always"
  local ok, why = perm.answer(self.pending, always and "approve" or decision, { always = always })
  if ok and always then
    self.approve_all = true
    perm.state().approve_all = true
  end
  if why and self.pending.claim then
    self:push("system", ok and "answer sent to " .. self.pending.claim.name .. ", which decides" or why)
  end
  core.redraw = true
end

-- ---------------------------------------------------------------------------
-- Running a turn
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- Pasted attachments (BMUX-219, the Studio half of #6262)
-- ---------------------------------------------------------------------------
-- A paste over PASTE_INLINE_MAX bytes is held as a chip in the composer, not
-- spliced into it: unreadable as text, and a composer of 40 KB lays out
-- slowly. On send it is written under $BOGGART_HOME/attachments/studio
-- (0700, a stamped safe name, never the project) and the prompt carries its
-- path and its text, as a thread prompt's attachments do (lua/threadattach).
AgentView.PASTE_INLINE_MAX = 32768

local function kib(n) return math.max(1, math.ceil(n / 1024)) .. " KiB" end

function AgentView:attach_paste(text)
  local A = require("threadattach")
  self.attachments = self.attachments or {}
  if #text > A.FILE_MAX then
    self:push("error", "paste of " .. kib(#text) .. " is over the " .. kib(A.FILE_MAX) .. " attachment limit; not attached")
  elseif #self.attachments >= A.FILES_MAX then
    self:push("error", "at most " .. A.FILES_MAX .. " attachments on one prompt")
  else
    self.paste_seq = (self.paste_seq or 0) + 1
    local name = "paste-" .. self.paste_seq .. ".txt"
    self.attachments[#self.attachments + 1] = { name = name, data = text }
    if core.status_view and core.status_view.show_message then
      core.status_view:show_message("i", style.dim, "paste attached as " .. name .. " (" .. kib(#text) .. ")")
    end
  end
  core.redraw = true
end

-- Images and dropped files (BSTUD-89/99). An image rides on the prompt as an
-- image block: threadattach stores it, puts its marker in the prompt, and
-- the wire carries the block (lua/images.lua). Its cap is the wire's (5 MB),
-- not the 1 MiB a text attachment may be.
local IMAGE_EXT = { ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/gif"] = "gif", ["image/webp"] = "webp" }

function AgentView:attach_image(data, name)
  local A = require("threadattach")
  local I = require("images")
  self.attachments = self.attachments or {}
  local mt = I.media_type(data)
  if not mt then
    self:push("error", "not a png, jpeg, gif or webp image; not attached")
  elseif #data > I.MAX then
    self:push("error", "image of " .. kib(#data) .. " is over the " .. kib(I.MAX) .. " image limit; not attached")
  elseif #self.attachments >= A.FILES_MAX then
    self:push("error", "at most " .. A.FILES_MAX .. " attachments on one prompt")
  else
    self.image_seq = (self.image_seq or 0) + 1
    name = name or ("image-" .. self.image_seq .. "." .. IMAGE_EXT[mt])
    self.attachments[#self.attachments + 1] = { name = name, data = data, media_type = mt }
    if core.status_view and core.status_view.show_message then
      core.status_view:show_message("i", style.dim, "image attached as " .. name .. " (" .. kib(#data) .. ")")
    end
    core.redraw = true
    return true
  end
  core.redraw = true
  return false
end

-- attach_file(path) -> true when the file joined the prompt. An image goes
-- as an image; any other regular file as a text attachment, like a paste.
function AgentView:attach_file(path)
  local info = system.get_file_info(path)
  if not info or info.type ~= "file" then return false end
  local name = path:match("([^/\\]+)$") or path
  local I = require("images")
  local A = require("threadattach")
  local limit = I.is_image_path(path) and I.MAX or A.FILE_MAX
  if (info.size or 0) > limit then
    self:push("error", name .. " is " .. kib(info.size) .. ", over the " .. kib(limit) .. " limit; not attached")
    return true
  end
  local f = io.open(path, "rb")
  if not f then self:push("error", "cannot read " .. path); return true end
  local data = f:read("a"); f:close()
  if I.media_type(data) then return self:attach_image(data, name) end
  self.attachments = self.attachments or {}
  if #self.attachments >= A.FILES_MAX then
    self:push("error", "at most " .. A.FILES_MAX .. " attachments on one prompt")
    return true
  end
  self.attachments[#self.attachments + 1] = { name = name, data = data }
  core.redraw = true
  return true
end

-- A file dropped on the chat joins the next prompt instead of opening in an
-- editor tab (core's filedropped asks the view under the pointer first).
function AgentView:on_file_dropped(path)
  return self:attach_file(path)
end

function AgentView:remove_attachment(i)
  if self.attachments and self.attachments[i] then table.remove(self.attachments, i) end
  core.redraw = true
end

-- the chips: one per attachment, clicking removes it
function AgentView:attachment_items()
  local out = {}
  for i, a in ipairs(self.attachments or {}) do
    out[#out + 1] = { label = a.name .. " " .. kib(#a.data) .. " \u{00D7}", attachment = i,
      action = function() self:remove_attachment(i) end }
  end
  return out
end

-- Where sent pastes are kept, and for how long. The transcript keeps a
-- paste's first INLINE_MAX bytes; the file is only for the model to read the
-- rest during the conversation, so after STUDIO_KEEP_S it goes. Nothing
-- prunes these by thread: they belong to no thread (BMUX-312).
AgentView.STUDIO_KEEP_S = require("threadattach").UNOWNED_KEEP_S
function AgentView.paste_dir() return (bog and bog.userdir or ".") .. "/attachments/studio" end

function AgentView.prune_pastes(now)
  local okp, n = pcall(require("threadattach").prune, AgentView.paste_dir(), AgentView.STUDIO_KEEP_S, now)
  return okp and n or 0
end

-- prompt_with_attachments(text) -> the prompt carrying them, the transcript
-- line, the stored files | nil, why. Stores the files; the chips clear once
-- stored, and come back if the prompt is not sent (restore_attachments).
function AgentView:prompt_with_attachments(text)
  local list = self.attachments or {}
  if #list == 0 then return text, text end
  local A = require("threadattach")
  AgentView.prune_pastes()
  local items = {}
  for _, a in ipairs(list) do items[#items + 1] = { name = A.safe_name(a.name), data = a.data } end
  local stored, why = A.store_at(AgentView.paste_dir(), items, (bog and bog.userdir or ".") .. "/attachments")
  if not stored then return nil, why end
  self.sent_chips = list
  self.attachments = {}
  local names = {}
  for _, a in ipairs(stored) do names[#names + 1] = a.name .. " (" .. kib(a.bytes) .. ")" end
  return A.text(text, stored, nil, "[Attached files: pasted into the composer, stored outside the project]"),
    text .. "\n[attached: " .. table.concat(names, ", ") .. "]", stored
end

-- A prompt stored its attachments and then was not sent (a turn already
-- running, no harness): delete the files it wrote and put the chips back,
-- so the paste is neither lost nor left behind on disk.
function AgentView:restore_attachments(stored)
  require("threadattach").remove(stored)
  if self.sent_chips then
    for _, a in ipairs(self.sent_chips) do table.insert(self.attachments, a) end
  end
  self.sent_chips = nil
  core.redraw = true
end

-- submit(text, shown?): shown is what the transcript and history keep when
-- the prompt carries attachments
-- Returns true once the turn is started; the caller undoes anything it did
-- for a prompt that was never sent.
function AgentView:submit(text, shown)
  if self.busy or text == "" then return false end
  if not bog or not bog.api then
    self:push("error", "the agent harness is not available in this build")
    return false
  end
  -- Options belong to the reply they answered; once anything is sent they
  -- are history, not buttons.
  for _, en in ipairs(self.entries) do en.choices = nil end
  -- The first message is the answer the Welcome tab was waiting for: close it
  -- and mark it seen, rather than leaving a setup screen open beside the chat.
  local okw, W = pcall(require, "core.welcomeview")
  local wv = okw and W.instance
  local wnode = wv and core.root_view.root_node:get_node_for_view(wv)
  if wnode then
    W.mark_seen()
    pcall(function()
      wnode:set_active_view(wv)
      wnode:close_active_view(core.root_view.root_node)
      -- closing it brings the next tab forward, which need not be this one
      local node = core.root_view.root_node:get_node_for_view(self)
      if node then node:set_active_view(self) end
      core.set_active_view(self)
    end)
  end
  self:_sync_history()
  self.history[#self.history + 1] = shown or text
  self.hpos = 0
  self:_save_history()
  local ue = self:push("user", shown or text)
  -- the pictures the prompt carries, shown under it (BSTUD-89)
  if shown and shown ~= text then
    local refs = chatimages.refs(text)
    if #refs > 0 then ue.images = refs end
  end
  self.busy, self.status = true, "thinking"
  self.busy_since = system.get_time()
  self.tool_running = nil
  -- With Read aloud on, the reply is spoken as it streams: open the reading
  -- now, before turn:start, so speak.lua knows this turn already has one.
  local spk = speak_mod()
  -- In talk mode it is read whatever that setting says (core/talk.lua).
  if self.talk then self.talk:asked(ue, shown or text, self.by_hand) end
  self.read_token = spk and (self.talk or spk.settings().enabled) and spk.stream_begin() or nil

  local fn = function()
    local extra, role_rec, agent_rec = {}, nil, nil
    -- Same agent record the cTUI/REPL build: skills filter the tool set and
    -- agent_system lands in the prompt. Empty skills still means the whole
    -- registry, including studio-only drawing tools.
    if bog.thread and bog.thread.session_agent then
      local okag, rec = pcall(bog.thread.session_agent, bog.session, nil, text)
      if okag and rec and rec.opts then extra, agent_rec = rec.opts, rec end
      if bog.session.role then
        -- A role narrows: when its record cannot be built (the role is gone, or
        -- is for other teams) the turn stops rather than run with every tool.
        if okag and rec and rec.role then role_rec = rec
        else extra.refused = okag and "role '" .. tostring(bog.session.role) .. "' could not be applied" or tostring(rec) end
      elseif not okag and #(bog.session.skills or {}) > 0 then
        -- the chat's skills narrow it the same way: one that is gone stops the
        -- turn instead of offering everything
        extra.refused = tostring(rec)
      end
    end
    local okrun, err = pcall(extra.refused and function() error(extra.refused, 0) end or bog.api.run_on, bog.session, text,
      function(chunk) self:stream(chunk) end,
      {
        async = true,
        system = extra.system,
        checkpoint = extra.checkpoint,
        -- Stream a reasoning model's thinking live, so the panel shows progress
        -- during the reasoning phase instead of sitting silent at "streaming".
        on_think = function(chunk) self:stream_thinking(chunk) end,

        -- Chat-only withholds the schemas rather than only refusing the calls.
        -- Denying a tool the model can see invites it to keep trying; a model
        -- that was never offered one simply answers.
        tools = (self.mode == "chat") and function() return {} end or extra.tools,

        -- Compaction is not a silent event. Losing the earlier conversation
        -- without being told is how you end up puzzled that the agent forgot
        -- something you definitely said.
        on_compact = function()
          self:push("system", string.format(
            "context compacted (%d/%d tokens) -- earlier turns replaced by a summary",
            select(2, bog.api.context_fraction(bog.session)),
            bog.api.context_limit(bog.session)))
        end,

        on_tool = function(name, input)
          self.tool_running = name
          local hint = ""
          if type(input) == "table" then
            local h = input.command or input.path or input.query or input.name
            if h then hint = ": " .. tostring(h):gsub("%s+", " "):sub(1, 90) end
          end
          self:close_stream()
          -- Memory bookkeeping (remember/recall/forget) folds into one quiet
          -- line per run of calls -- "saved 2 notes" -- rather than a line
          -- each, which in a story buried the scene under its own filing.
          if MEMORY_VERB[name] then
            self:note_memory(name)
            self.live_tool = nil
            return
          end
          -- Keep the entry: run_tool hangs the tool's OUTPUT on it the moment
          -- the call returns, so a live turn shows what happened, not just a name.
          self.live_tool = self:push("tool", name .. hint, { tool_name = name })
        end,

        -- The approval gate. Yielding here suspends the whole turn mid-tool,
        -- which is exactly right: nothing has happened yet, and resuming
        -- continues from the same place whichever way the user decides.
        run_tool = function(name, input)
          input = input or {}
          -- outside the chat's role: refused before anything can ask or run
          if role_rec and not bog.tools.allowed(role_rec.allow, name) then
            return "Tool error: [permission_error] '" .. tostring(name) .. "' is not in role '" .. role_rec.role .. "'"
          end
          -- A swarm orchestration tool (spawn/await/send/...) needs the bus and
          -- journal actually attached; stand the engine up the first time one is
          -- used. Lazy on purpose: a turn that never spawns never pays for it.
          if core.studio and core.studio.is_swarm_tool
             and core.studio.is_swarm_tool(name) then
            core.studio.ensure_engine()
          end
          -- What the file said before the tool touched it, so the marks can be
          -- a real diff rather than a guess. Captured here and not from `rec`
          -- because `rec` only exists when the call was gated: an approved-by-
          -- policy write deserves the same annotation as one you clicked.
          local was = (name == "write" or name == "edit" or name == "multi_edit") and input.path
            and bog.util.read_file(input.path) or nil

          -- pcall so a raising tool still records its error inline on the entry
          -- rather than vanishing into the harness's catch. The harness treats a
          -- returned "Tool error: ..." string exactly as it would a raise, so
          -- catching here changes nothing the model sees.
          -- A command that needs a terminal (a pager, an editor, `tail -f`)
          -- would only hang captured; once the gate has said yes it runs in a
          -- live PTY pane instead (core/agentpanes.lua). Wrapping the runner,
          -- not the gate, keeps the ask exactly as it was.
          local function runner(n, i)
            if n == "bash" and type(i) == "table" and config.agent_pty_handoff then
              local okp, panes = pcall(require, "core.agentpanes")
              if okp and panes.needs_terminal(i.command) then
                local out = panes.handoff(i.command)
                if out then return out end
              end
            end
            return bog.tools.run(n, i)
          end
          local gated = perm.wrap_run(runner, self, {
            context=extra.invocation_context,
            on_ask=function(rec)
              if rec.diff and rec.path then self:push("diff", "", {diff=rec.diff,path=rec.path}) end
              self.pending=rec; self.status="waiting for approval"
              self:announce_pending(rec)
            end,
            on_done=function() self.pending=nil; self:clear_announce() end,
            on_deny=function(n) self:push("system", "blocked: " .. n) end,
          })
          -- at the pack versions this turn started with: one switched in the
          -- Library while it runs is for the next turn (lua/thread.lua under_pin)
          local ok, out
          if agent_rec then ok, out = pcall(bog.thread.under_pin, agent_rec, gated, name, input)
          else ok, out = pcall(gated, name, input) end
          if not ok then out = "Tool error: " .. tostring(out) end
          if self.live_tool then
            self.live_tool.output = type(out) == "string" and out or tostring(out)
            self.live_tool.tool_ok = not (type(out) == "string" and out:find("^Tool error:"))
            self.live_tool = nil
            core.redraw = true
          end
          if (name == "write" or name == "edit") and input.path then
            self:queue_dirty(input.path, was)
          end
          if (name == "write" or name == "edit" or name == "multi_edit") and input.path then
            self.turn_edited = true
          end
          -- Route the result into a pane beside the chat (docs/studio-panels.md
          -- phase 5): the edited file, scrolled to the change, or the command's
          -- output in the agent shell pane. Presentation only, so a failure
          -- here never becomes the tool's result.
          local okp, panes = pcall(require, "core.agentpanes")
          if okp then
            local okpull, perr = pcall(panes.pull, name, input, out, was)
            if not okpull then core.log_quiet("agent pull: %s", tostring(perr)) end
          end
          return out
        end,
      })
    self:close_stream()
    if not okrun then self:push_error(err) end
    -- The turn's edits end in the cross-file review beside the chat
    -- (docs/studio-panels.md phase 5): marks first, so the list is complete.
    if self.turn_edited then
      self.turn_edited = nil
      self:reload_dirty()
      local okp, panes = pcall(require, "core.agentpanes")
      if okp and config.agent_pull_review then
        local okr, rerr = pcall(panes.show_review)
        if not okr then core.log_quiet("agent pull review: %s", tostring(rerr)) end
      end
    end
    -- Always ends the read-aloud stream the turn opened, failed or not.
    self:auto_read()
    if self.talk then self.talk:answered() end
    self.busy, self.status, self.pending = false, "idle", nil
    self:clear_announce()
    self.turn_id = nil
    if bog.save_session then pcall(bog.save_session) end
    self:maybe_capture_question()
    core.redraw = true
  end

  -- Swarm mode by default: run the turn as coordinator actor 0 in the shared
  -- scheduler. That is the whole integration -- while the scheduler resumes this
  -- coroutine, bog.sched.current() is the turn's id, so the swarm tools resolve
  -- "self" to it and anything it spawns is an actor the studio is already
  -- pumping. The turn's id is its session row's id (sessions and threads are one
  -- table), so a spawned child's result routes back to it over the bus.
  --
  -- tick() must then NOT resume this coroutine -- the studio's pump does, and
  -- resuming a coroutine the scheduler also resumes is an error. Registering it
  -- with the scheduler instead of storing it in self.co is what tells tick which
  -- world it is in.
  --
  -- Fallback: if the engine could not be set up (no store, a require failed), a
  -- turn still runs as a bare coroutine that tick() drives, exactly as before.
  -- A studio that cannot start a scheduler is still a chat window; it just
  -- cannot spawn.
  local id = (core.studio and core.studio.swarm_ok and bog.sched)
    and core.studio.ensure_session() or nil
  if id then
    self.turn_id = id
    self.co = nil
    bog.sched.fatal = nil
    bog.sched.add(id, coroutine.create(fn))
  else
    self.turn_id = nil
    self.co = coroutine.create(fn)
  end
  return true
end

-- One path for "send this", whether it came from the return key or the button.
-- The composer's own selection, from a shift-held anchor to the caret.
function AgentView:composer_selection()
  local a = self.sel_anchor
  if not a then return nil end
  local ay, ax, by, bx = a.cy, a.cx, self.cy, self.cx
  if ay > by or (ay == by and ax > bx) then ay, ax, by, bx = by, bx, ay, ax end
  ax=grapheme.snap(self.lines[ay] or '',ax);bx=grapheme.snap(self.lines[by] or '',bx,true)
  if ay == by then return (self.lines[ay] or ""):sub(ax, bx - 1) end
  local parts = { (self.lines[ay] or ""):sub(ax) }
  for i = ay + 1, by - 1 do parts[#parts + 1] = self.lines[i] or "" end
  parts[#parts + 1] = (self.lines[by] or ""):sub(1, bx - 1)
  return table.concat(parts, "\n")
end

function AgentView:delete_composer_selection()
  local a = self.sel_anchor
  if not a then return false end
  local ay, ax, by, bx = a.cy, a.cx, self.cy, self.cx
  if ay > by or (ay == by and ax > bx) then ay, ax, by, bx = by, bx, ay, ax end
  ax=grapheme.snap(self.lines[ay] or '',ax);bx=grapheme.snap(self.lines[by] or '',bx,true)
  local head = (self.lines[ay] or ""):sub(1, ax - 1)
  local tail = (self.lines[by] or ""):sub(bx)
  for _ = ay + 1, by do table.remove(self.lines, ay + 1) end
  self.lines[ay] = head .. tail
  self.cy, self.cx = ay,grapheme.snap(self.lines[ay],ax)
  self.sel_anchor = nil
  core.redraw = true
  return true
end

-- A reply that ends in options (any reply, any skill, any model: detection is
-- choose.detect over the text) makes those options clickable in place. The
-- reply's own option lines become the buttons -- the options used to be
-- repeated in a card underneath, so every choice was on screen twice. The card
-- remains for the mid-turn `choose` tool, which has no list in the transcript.
function AgentView:maybe_capture_question()
  if not bog or bog.choice or self.busy then return end
  local rec = choose.capture_from_session(bog.session)
  if not rec then return end
  for i = #self.entries, 1, -1 do
    local e = self.entries[i]
    if e.role == "user" then break end
    if e.role == "assistant" then
      e.choices = rec
      core.redraw = true
      return
    end
  end
  -- No reply on screen to hang them on (a resumed session): the card.
  choose.present_after_turn(rec, function(decision, r)
    local reply = choose.format_user_reply(r, decision)
    self.by_hand = true
    if reply then self:submit(reply) end
    self.by_hand = nil
  end)
end

-- Answer a reply's options with option k.
function AgentView:pick_choice(e, k)
  local rec = e.choices
  if not rec or self.busy then return end
  local reply = choose.format_user_reply(rec, { index = k })
  self.by_hand = true
  if reply then self:submit(reply) end
  self.by_hand = nil
end



function AgentView:send()
  -- Sending ends dictation: the recognised text is already in the composer, so
  -- just close the mic and forget the span before the input is read/cleared.
  -- Talk mode keeps an open mic that has heard nothing yet.
  if not (self.talk and self.voice and self.voice.len == 0 and not self.voice.taken) then
    if voice and voice.listening and voice.listening() then voice.stop() end
    self.voice = nil
  end
  -- A pending choose menu claims the composer: submitting text while it is up is
  -- the user's typed answer, handed to the parked turn via choose.decide, not a
  -- new turn (unless after_turn -- then it starts the next turn). Checked before
  -- the busy guard below, because the turn IS busy when parked inside the choose
  -- tool waiting on exactly this. The tool clears bog.choice and resumes on its
  -- own; we only deliver the text and clear input.
  if bog and bog.choice then
    local a = self:input_text():gsub("^%s+", ""):gsub("%s+$", "")
    if a ~= "" then
      choose.decide(bog.choice, { text = a })
      self:set_input("")
      core.redraw = true
    end
    return
  end
  if self.busy then return end
  local t = self:input_text():gsub("^%s+", ""):gsub("%s+$", "")
  if t == "" and #(self.attachments or {}) > 0 then
    local only_images = true
    for _, a in ipairs(self.attachments) do if not a.media_type then only_images = false end end
    t = only_images and "Look at the attached image." or "See the attached paste."
  end
  if t == "" then return end
  self:set_input("")
  self.sel_anchor = nil
  if self._va then self._va._vs = nil end -- drop any pending vim command/selection
  self:set_edit_mode("insert")   -- sending is composing; land ready to type again
  complete.dismiss(self)
  local p = take.parse(t)
  if p.kind == "slash" then
    self:run_slash(p.line)
    return
  end
  if p.kind == "bash" then
    self:push("user", "!" .. p.command)
    local okb, out = take.run_bash(p.command)
    self:push(okb and "system" or "error", out)
    return
  end
  for _, n in ipairs(p.notes or {}) do
    if n.ok then
      self:push("system", string.format("attached %s (%d bytes)", n.path, n.bytes))
    else
      self:push("error", mention.miss_text(n))
    end
  end
  local full, shown, stored = self:prompt_with_attachments(p.text)
  if not full then
    self:push("error", "could not store the attachments: " .. tostring(shown))
    return
  end
  -- the person's own words, for talk mode: a prompt a recipe, an automation or
  -- another program sends is not
  self.by_hand = not self.canned
  local went = self:submit(full, shown)
  self.by_hand = nil
  if went then
    self.sent_chips = nil
  elseif stored then
    self:restore_attachments(stored)
  end
end

-- Put `text` in the composer and send it, so recipes, automations and the
-- "@ file" picker share slash commands, @-mentions and history with typing
-- Enter. send() is the one door.
function AgentView:send_prompt(text)
  text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return end
  self:set_input(text)
  self.canned = true
  self:send()
  self.canned = nil
end

-- Run a `/command` and capture io.write/print into a system transcript entry,
-- the same trick the cTUI uses so a cell-grid (or here, a GUI) is not shredded
-- by REPL output. Git, compact and /until yield; they run on a studio thread
-- so the SDL frame loop keeps pumping.
function AgentView:run_slash(line)
  local cmd = line:match("^/(%S+)")
  if cmd == "exit" or cmd == "quit" then
    self:push("system", "this is the studio -- close the window to quit")
    return
  end
  if cmd == "voice" then
    self:voice_command(line:match("^/%S+%s*(.*)$"))
    return
  end
  if not (bog and bog.handle_command) then
    self:push("system", "commands are unavailable")
    return
  end
  if self.busy then
    self:push("system", "busy -- cancel the turn first")
    return
  end
  local function body()
    local buf = {}
    local real_write, real_print = io.write, print
    io.write = function(...)
      for i = 1, select("#", ...) do buf[#buf + 1] = tostring((select(i, ...))) end
    end
    print = function(...)
      local t = {}
      for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
      buf[#buf + 1] = table.concat(t, "\t") .. "\n"
    end
    local ok, brk = pcall(bog.handle_command, line)
    io.write, print = real_write, real_print
    local out = table.concat(buf):gsub("\27%[[%d;]*m", ""):gsub("%s+$", "")
    if not ok then out = "command error: " .. tostring(brk) end
    if cmd == "new" or cmd == "clear" or cmd == "resume" or cmd == "until"
        or cmd == "react" or cmd == "compact" then
      self:repaint((bog.session and bog.session.messages) or {})
    end
    if out ~= "" then self:push("system", out) end
    if cmd == "mode" then
      self.mode = perm.state().mode
      self.approve_all = perm.state().approve_all
    end
    self.busy, self.status = false, "idle"
    if type(brk) == "table" and brk.run then self:submit(brk.run) end
  end
  -- Already on a studio thread: run here so sys.exec/compact can yield.
  -- Live frame loop: hop off the SDL thread. Headless tests stub add_thread
  -- as a no-op, so we detect that and run inline.
  if coroutine.isyieldable() then
    self.busy, self.status = true, "command"
    body()
    return
  end
  self.busy, self.status = true, "command"
  -- core.add_thread returns a truthy handle when it actually schedules; the
  -- headless test stub is a no-op that returns nil, so fall back to running
  -- inline. (Was a before/after count of core.threads -- same intent, but it
  -- broke the moment anything else touched the table between the two counts.)
  if core.add_thread(body) then return end
  self.busy, self.status = false, "idle"
  body()
end

function AgentView:cancel()
  if self.pending then self:decide("reject"); return end
  if not self.busy then return end
  -- A scheduler-driven turn is stopped by the scheduler forgetting its actors --
  -- there is no way to unwind a suspended coroutine in Lua, so anything already
  -- in flight (an HTTP request, a child process) is abandoned when it next
  -- reports. Every actor is reaped, not just the coordinator: in the studio the
  -- chat turn is the root of everything running, so a cancelled turn must take
  -- its sub-agents with it rather than leave workers running with nobody
  -- watching. The store rows read "error" because that is the truth -- those
  -- agents did not finish.
  if self.turn_id and bog.sched then
    for i = #bog.sched.actors, 1, -1 do
      local aid = bog.sched.actors[i].id
      if bog.supervisor then bog.supervisor.kill(aid) else bog.sched.kill(aid) end
      if aid ~= self.turn_id then pcall(bog.store.thread_set_status, aid, "error") end
    end
    pcall(bog.store.thread_set_status, self.turn_id, "idle")
  end
  self.co, self.turn_id, self.busy, self.status = nil, nil, false, "idle"
  self.busy_since, self.tool_running = nil, nil
  self:close_stream()
  -- A cancelled reply stops being read, too.
  local spk = speak_mod()
  if spk and self.read_token then spk.cancel(self.read_token) end
  self.read_token = nil
  self:push("system", "cancelled")
end

-- Reload a buffer the agent just wrote, so you are never reading a stale file
-- while the agent works in it. Runs every frame from tick(), whichever world
-- the turn is in, because run_tool records the write and this retires it.
-- Record a file the agent just wrote so tick() can reload it. A queue, not a
-- single slot: the coordinator can land two writes in one scheduler slice, and
-- a lone slot dropped all but the last. A repeat write to the same path keeps
-- the earliest `was` (the pre-first-write text) so the marks describe the net
-- change, and reloads it once.
function AgentView:queue_dirty(path, was)
  self.dirty_queue = self.dirty_queue or {}
  for _, it in ipairs(self.dirty_queue) do
    if it.path == path then return end
  end
  self.dirty_queue[#self.dirty_queue + 1] = { path = path, was = was }
end

-- A file:write/file:edit event landed (possibly from a sub-agent). The buffer,
-- if open, still holds the pre-write text -- capture it now as the mark's
-- pre-image, since tick()'s reload_dirty will replace it shortly.
function AgentView:note_file_write(path)
  if not path then return end
  local abs = system.absolute_path(path) or path
  local was
  for _, d in ipairs(core.docs) do
    if d.filename and (system.absolute_path(d.filename) or d.filename) == abs then
      was = table.concat(d.lines)
      break
    end
  end
  self:queue_dirty(path, was)
end

function AgentView:reload_dirty()
  local q = self.dirty_queue
  if not q or #q == 0 then return end
  self.dirty_queue = {}
  for _, it in ipairs(q) do
    local path, was = it.path, it.was
    -- Match on the absolute path, not a substring: d.filename:find(path) reloaded
    -- "data.c" when the agent wrote "a.c" (one name contains the other).
    local abs = system.absolute_path(path) or path
    for _, d in ipairs(core.docs) do
      if d.filename and (system.absolute_path(d.filename) or d.filename) == abs
         and not d:is_dirty() then
        pcall(function() d:reload() end)
      end
    end
    -- Mark after the reload, never before: reloading replaces the buffer's lines
    -- outright, and marks laid down first would describe text just thrown away.
    if was then
      pcall(marks.from_edit, path, was, bog.util.read_file(path) or "",
        { path = path, tool = "agent" })
    end
  end
end

-- One slice of agent work per frame. Must always return quickly.
function AgentView:tick()
  -- Scheduler-driven turn (the default). The studio's pump resumes the
  -- coordinator actor, so tick only OBSERVES: it maps the actor's yield-state to
  -- a status word (the pump has no view to talk to) and does the dirty-file
  -- reload. It must never resume the coroutine -- that is the scheduler's job,
  -- and doing it here as well is the single error this whole design avoids.
  if self.turn_id then
    local a = bog.sched and bog.sched.by_id and bog.sched.by_id[self.turn_id]
    if a and not self.pending then
      if a.status == "io" then self.status = "streaming"
      elseif a.status == "proc" then self.status = "running a command"
      elseif a.status == "recv" then self.status = "waiting for sub-agents" end
    end
    -- Safety net. The coroutine body clears busy before it returns, so normally
    -- the actor is already gone by the time busy is false. If it instead
    -- crashed inside the scheduler (an uncaught error past the body's own
    -- pcall), the actor vanishes with busy still set; retire the turn rather
    -- than leave the panel wedged "thinking" with nothing running.
    if self.busy and not a
       and not (self.pending and self.pending.decision == nil) then
      self.busy, self.status, self.turn_id = false, "idle", nil
    end
    self:reload_dirty()
    return
  end

  -- Fallback turn: no scheduler, so tick drives the bare coroutine itself,
  -- exactly as the studio did before the swarm was unified.
  if not self.co then return end
  if coroutine.status(self.co) == "dead" then self.co = nil; return end
  -- While a decision is outstanding there is nothing to advance, and resuming
  -- would spin the coroutine at frame rate for no reason.
  if self.pending and self.pending.decision == nil then return end

  local ok, kind = coroutine.resume(self.co)
  if not ok then
    self:push("error", tostring(kind))
    self.co, self.busy, self.status = nil, false, "idle"
    return
  end

  if kind == "io" then
    self.status = "streaming"
    pcall(http.pump, 0)
  elseif kind == "proc" then
    self.status = "running a command"
    local okuv, uv = pcall(require, "uv")
    if okuv then pcall(uv.run, "nowait") end
  end

  self:reload_dirty()
end

function AgentView:get_target_size(axis)
  if axis ~= "x" then return nil end
  if not self.docked then return nil end
  if self.visible == false then return 0 end
  return config.chat_dock_size or (360 * SCALE)
end

function AgentView:update()
  self:sync_permissions()
  if self.docked then
    local dest = self:get_target_size("x") or 0
    self.size.x = dest
    self.init_size = false
  end
  self:tick()
  serverasks.sync(self)
  -- Caret blink, the same real-elapsed-time advance DocView uses (the idle loop
  -- wakes about once per half-period, so a fixed 1/fps step would blink far too
  -- slowly). Reset the moment the caret moves, so it is solid while you type.
  if self.cx ~= self.last_cx or self.cy ~= self.last_cy then
    self.blink_timer, self.last_cx, self.last_cy = 0, self.cx, self.cy
  end
  if core.active_view == self then
    local half = blink_period / 2
    local now = system.get_time()
    local dt = self.blink_last and (now - self.blink_last) or (1 / config.fps)
    self.blink_last = now
    local prev = self.blink_timer
    self.blink_timer = (self.blink_timer + dt) % blink_period
    if (self.blink_timer > half) ~= (prev > half) then core.redraw = true end
  else
    self.blink_last = nil
  end
  -- One place that retires the progress state, rather than a clear beside
  -- every path that can end a turn -- there are several, and the one I missed
  -- left the widget's start time and the tool it was running set after the
  -- answer had arrived. Nothing draws them then, which is exactly why it would
  -- have gone unnoticed until something else read them.
  if not self.busy and (self.busy_since or self.tool_running) then
    self.busy_since, self.tool_running = nil, nil
  end
  -- A choose menu is born at the bottom of a transcript that may already be
  -- scrolled to the last message; nudge the follow once, on the transition, so
  -- the card the user has to act on is not below the fold. Only on the change,
  -- so scrolling up to read the conversation while it waits still sticks.
  local ch = (bog and bog.choice) or nil
  if ch and ch ~= self.saw_choice then self.scroll_to_end = true end
  self.saw_choice = ch
  if self.busy then core.redraw = true end
  AgentView.super.update(self)
end

-- ---------------------------------------------------------------------------
-- Input
-- ---------------------------------------------------------------------------

function AgentView:input_text()
  return table.concat(self.lines, "\n")
end

function AgentView:set_input(s)
  self.lines = difflib.lines(s)
  if #self.lines == 0 then self.lines = { "" } end
  self.cy = #self.lines
  self.cx = #self.lines[self.cy] + 1
  complete.dismiss(self)
end

-- ---- voice dictation -------------------------------------------------------
-- "Speak and/or type." The mic button (or agent:voice-toggle) starts dictation;
-- recognised text is inserted at the caret as a tracked span that each streamed
-- partial rewrites in place -- so text typed before and after it stays put and
-- the composer remains editable. Dictation never sends anything; talk mode,
-- which is off until somebody turns it on, does (core/talk.lua).
--
-- The span is kept as a byte offset into the whole composer text (lines joined
-- by "\n"), not as a line/column, because the user keeps typing while partials
-- arrive: a newline or a word typed before the span moves it, and a fixed
-- line/column would then overwrite the user's text. Rather than hook every edit
-- path (keys, vim, paste, set_input), each write first diffs the composer
-- against what it looked like after the previous write and moves the span by
-- whatever changed in between.
function AgentView:voice_listening()
  return self.voice ~= nil and voice and voice.listening and voice.listening()
end

local function flat_offset(lines, cy, cx)
  local off = 0
  for i = 1, cy - 1 do off = off + #(lines[i] or "") + 1 end
  return off + cx
end

local function from_flat(lines, pos)
  for i, l in ipairs(lines) do
    if pos <= #l + 1 then return i, pos end
    pos = pos - #l - 1
  end
  return #lines, #(lines[#lines] or "") + 1
end

-- Where old became now: returns p (bytes unchanged at the front) and the old
-- and new lengths of the changed run after it. A typed character next to an
-- identical one is ambiguous (typing "h" before "hi"), so the alignment that
-- ends at the caret wins -- the user edits where the caret is.
local function edit_region(old, now, caret)
  local n = math.min(#old, #now)
  local p = 0
  while p < n and old:byte(p + 1) == now:byte(p + 1) do p = p + 1 end
  local s = 0
  while s < n - p and old:byte(#old - s) == now:byte(#now - s) do s = s + 1 end
  local delta = #now - #old
  if caret and (s + p == #old or s + p == #now) then
    local q = caret - 1 - math.max(delta, 0)
    if q >= 0 and q <= p
       and now:sub(q + math.max(delta, 0) + 1) == old:sub(q + math.max(-delta, 0) + 1) then
      return q, math.max(-delta, 0), math.max(delta, 0)
    end
  end
  return p, #old - s - p, #now - s - p
end

-- After the user edits inside the span, the words they touched are theirs; the
-- recogniser still re-sends the whole utterance, so only what it adds past the
-- point they took over is new. Cut at a word boundary so a re-recognised last
-- word is not split.
local function fresh_tail(taken, text)
  if taken == "" then return text end
  local n = 0
  while n < #taken and n < #text and taken:byte(n + 1) == text:byte(n + 1) do n = n + 1 end
  if n < #taken then n = (text:sub(1, n):match("^.*()%s") or 1) - 1 end
  return (text:sub(n + 1):gsub("^%s+", ""))
end

-- Move the span by whatever the user did since the last write.
function AgentView:voice_rebase()
  local v = self.voice
  local now = table.concat(self.lines, "\n")
  if now == v.snap then return now end
  local caret = flat_offset(self.lines, self.cy, self.cx)
  local p, olen, nlen = edit_region(v.snap, now, caret)
  local e1, e2 = p + 1, p + 1 + olen            -- changed run in the old text
  local a, b = v.pos, v.pos + v.len
  if e2 <= a then
    v.pos = a + nlen - olen                     -- wholly before (typing at its start too): shift
  elseif e1 >= b then
    -- wholly after: the span is untouched
  else
    -- Inside (or across) the span: keep what is there as the user's text and
    -- carry on dictating after it.
    v.taken = v.text
    v.pos = (b >= e2) and (b + nlen - olen) or (e1 + nlen)
    v.len = 0
  end
  v.snap = now
  return now
end

function AgentView:voice_replace_span(text)
  local v = self.voice
  if not v then return end
  self:voice_rebase()
  local said = text
  text = fresh_tail(v.taken or "", text)
  if v.taken and text ~= "" then
    -- Dictation resumed after the user's edit: keep the words apart.
    local before = table.concat(self.lines, "\n"):sub(v.pos - 1, v.pos - 1)
    if before ~= "" and not before:match("%s") then text = " " .. text end
  end
  local caret = flat_offset(self.lines, self.cy, self.cx)
  local a, b = v.pos, v.pos + v.len
  local follow = caret == b                     -- the caret rides the span only if it was there
  local all = table.concat(self.lines, "\n")
  all = all:sub(1, a - 1) .. text .. all:sub(b)
  local lines = {}
  for l in (all .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
  self.lines = lines
  v.len, v.text, v.snap = #text, said, all
  if follow then caret = a + #text
  elseif caret > b then caret = caret + #text - (b - a) end
  local cy, cx = from_flat(self.lines, caret)
  self.cy, self.cx = cy, grapheme.snap(self.lines[cy], cx, true)
  complete.dismiss(self)
  core.redraw = true
end

-- Stop capture and apply the authoritative final transcript over the span,
-- leaving plain editable text. Safe to call when idle.
function AgentView:voice_stop_apply()
  if voice and voice.listening and voice.listening() then
    local final, lost = voice.stop()
    local v = self.voice
    if v then
      final = (final or ""):gsub("^%s+", "")
      if self.talk then final = self.talk:mine(final, "stop") end
      self:voice_replace_span(final)
    end
    -- Audio the recogniser could not keep up with is gone; say so once.
    if lost and not (v and v.lost_said) then
      self:push("system", string.format("voice: %.1f s of audio was not transcribed", lost))
    end
  elseif self.voice then
    voice.stop()   -- the recogniser ended by itself; the microphone has not
  end
  self.voice = nil
end

-- Can this build listen here? Says why not in the chat.
function AgentView:voice_ready()
  if not (voice and voice.built and voice.built()) then
    self:push("system", "voice input is not built (configure with -DBOGGART_VOICE=ON)")
    core.redraw = true; return false
  end
  if not voice.available() then
    self:push("system", "no whisper model at " .. (voice.model_path() or "?")
      .. " -- run `/voice download` or set BOGGART_WHISPER_MODEL")
    core.redraw = true; return false
  end
  return true
end

function AgentView:voice_toggle()
  if self.talk then self.talk:stop(); return end   -- the mic button closes the mic
  if voice and voice.listening and voice.listening() then self:voice_stop_apply(); return end
  if not self:voice_ready() then return end
  self:set_edit_mode("insert")               -- dictating is composing
  local ok, err = self:voice_open()
  if not ok then self:push("error", "voice: " .. tostring(err)) end
  core.redraw = true
end

-- Put the span, still empty, at the caret.
function AgentView:voice_anchor()
  local v = self.voice
  v.pos, v.len, v.text = flat_offset(self.lines, self.cy, self.cx), 0, ""
  v.snap = table.concat(self.lines, "\n")
end

-- Open the microphone; what it hears is written at the caret. opts go to
-- voice.start (talk mode ends an utterance at a pause). -> true | nil, err
function AgentView:voice_open(opts)
  self.voice = { active = true }
  self:voice_anchor()
  local view = self
  opts = opts or {}
  -- the saved microphone and language (/voice device, /voice language)
  opts.on_event = function(kind, text)
    if not (view.voice and view.voice.active) then return end
    if kind == "notice" then                -- a message for the user, not transcript
      view.voice.lost_said = true
      view:push("system", text)
      return
    end
    -- whisper prepends a space per segment; drop it so dictation composes with
    -- the user's own spacing instead of doubling it.
    text = (text or ""):gsub("^%s+", "")
    local talk = view.talk
    if talk then text = talk:mine(text, kind) end
    -- nothing said and nothing to take back: leave the composer alone
    if not (talk and text == "" and view.voice.len == 0) then view:voice_replace_span(text) end
    if kind == "final" then                 -- VAD auto-stop: apply, then tear the mic down
      local v = view.voice
      view.voice = nil
      -- always: the recogniser has ended by itself, so listening() is already
      -- false, but the microphone stays open until it is closed
      voice.stop()
      if talk then talk:utterance(v) end
    end
  end
  -- a recogniser that ended by itself left its microphone open
  if not voice.listening() then voice.stop() end
  local ok, err = voice.start(require("voiceprefs").start_opts(opts))
  if not ok then
    self.voice = nil
    return nil, err
  end
  -- Pump luv while listening so partials arrive every frame even when the
  -- scheduler is idle (no active turn -- the always-on pump only steps uv when
  -- there are actors). The thread exits the moment listening stops.
  local ok_uv, uv = pcall(require, "uv")
  if ok_uv and uv and not self.voice_pump then
    self.voice_pump = true
    core.add_thread(function()
      while voice.listening() do
        pcall(uv.run, "nowait")
        coroutine.yield(0)
      end
      self.voice_pump = nil
    end)
  end
  core.redraw = true
  return true
end

-- Push-to-talk: with /voice ptt on, holding space dictates and releasing it
-- applies the final transcript at the caret, the same gesture as the cTUI's.
-- The cTUI has to guess the release from a gap in key repeat; the studio gets
-- a real key-up, so the mic closes the moment the key comes up.
function AgentView:ptt_press()
  if self.ptt_rec then return true end       -- key repeat while held
  if not (voice and voice.built and voice.built() and voice.available()) then
    self:push("system", "ptt: voice not ready (`/voice status`)")
    self.ptt = nil
    core.redraw = true
    return true
  end
  if not voice.listening() then self:voice_toggle() end
  if self.voice then self.ptt_rec = true end -- else the mic failed; voice_toggle said why
  core.redraw = true
  return true
end

function AgentView:ptt_release()
  if not self.ptt_rec then return end
  self.ptt_rec = nil
  self:voice_stop_apply()
  core.redraw = true
end

function AgentView:on_key_released(key)
  if self.ptt_rec and key == "space" then self:ptt_release() end
end

-- A key-up that happens while another window has focus never arrives here, so
-- losing focus counts as letting go; otherwise the mic would stay open.
function AgentView:on_window_focus(focused)
  if not focused and self.ptt_rec then self:ptt_release() end
end

-- /voice download: fetch the whisper model in the background. The composer
-- and the agent keep running; one transcript line shows the progress and is
-- replaced by the outcome. voice.available() looks at the file each time, so
-- dictation works as soon as the model lands, with no restart.
function AgentView:voice_download()
  if self.voice_dl then
    self:push("system", "voice: already downloading (" .. self.voice_dl:progress()
      .. "); `/voice download cancel` stops it")
    return
  end
  if not (voice and voice.built and voice.built()) then
    self:push("system", "voice input is not built (configure with -DBOGGART_VOICE=ON)")
    return
  end
  local path = voice.model_path()
  if not path then
    self:push("error", "voice: no model path (set BOGGART_WHISPER_MODEL or HOME)")
    return
  end
  if voice.available() then
    self:push("system", "voice: the model is already at " .. path)
    return
  end
  local job, err = require("voice_download").start{ path = path }
  if not job then self:push("error", "voice: " .. tostring(err)); return end
  self.voice_dl = job
  self.voice_dl_line = self:push("system", "voice: downloading the whisper model to " .. path)
  local view = self
  core.add_thread(function()
    while view:voice_download_tick() do coroutine.yield(0.1) end
  end)
end

-- One step of the download; false once it has finished either way.
function AgentView:voice_download_tick()
  local job = self.voice_dl
  if not job then return false end
  -- Drive the transfer even when no agent turn is pumping the loop.
  if http and http.pump then pcall(http.pump, 0) end
  local st, err = job:step()
  local line = self.voice_dl_line
  if st == "running" then
    local text = "voice: downloading the whisper model \u{2014} " .. job:progress()
    if line.text ~= text then line.text = text; core.redraw = true end
    return true
  end
  self.voice_dl, self.voice_dl_line = nil, nil
  if st == "done" then
    line.text = "voice: model ready at " .. job.path .. " \u{2014} dictation is available now"
  else
    line.role, line.text = "error", "voice: " .. tostring(err)
  end
  core.redraw = true
  return false
end

-- /voice [toggle|start|stop|ptt|status|download] -- same surface as the cTUI,
-- plus talk and keep (core/talk.lua), which only Studio has.
function AgentView:voice_command(rest)
  rest = (rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local function listening() return voice and voice.listening and voice.listening() end
  if rest == "" or rest == "toggle" then self:voice_toggle()
  elseif rest == "start" then if not listening() then self:voice_toggle() end
  elseif rest == "stop" then
    if self.talk then self.talk:stop() else self:voice_stop_apply() end
  elseif rest == "talk" then require("core.talk").toggle(self)
  elseif rest == "keep" then require("core.talk").keep_now(self)
  elseif rest == "ptt" then
    if self.talk then self.talk:stop() end   -- space cannot both type and talk
    if self.ptt then
      self:ptt_release()
      self.ptt = nil
      self:push("system", "push-to-talk off")
    elseif not (voice and voice.built and voice.built()) then
      self:push("system", "voice input is not built (configure with -DBOGGART_VOICE=ON)")
    else
      self.ptt = true
      self:push("system", "push-to-talk on: hold space to talk, release to insert. Space no "
        .. "longer types; `/voice ptt` again to turn it off.")
    end
  elseif rest == "download" then self:voice_download()
  elseif rest == "download cancel" then
    if self.voice_dl then self.voice_dl:cancel() else self:push("system", "voice: no download running") end
  else
    -- status, devices, device, language: shared with the cTUI
    local prefs = require("voiceprefs")
    self:push("system", prefs.command(rest) or ("usage: " .. prefs.USAGE))
  end
  core.redraw = true
end

-- The composer's up/down history is PER CHAT: one JSON file per session
-- under <userdir>/history.d/, so recalling a message never brings back one
-- from a different conversation, and a multi-line message comes back whole.
-- (It used to be one shared <userdir>/history file, which the TUI also writes.)
function AgentView:_hist_sid()
  return bog and bog.session and bog.session.id or nil
end

function AgentView:_hist_path(sid)
  sid = sid or self:_hist_sid()
  if sid == nil then return nil end
  return (bog and bog.userdir or "") .. "/history.d/" .. tostring(sid):gsub("[^%w%-_]", "_") .. ".json"
end

-- Reload when the chat has changed under the view (new, resume, fork).
function AgentView:_sync_history()
  local sid = self:_hist_sid()
  if self._hist_for == sid and self._hist_loaded then return end
  self._hist_for, self._hist_loaded = sid, true
  self.history, self.hpos = {}, 0
  self:_load_history()
end

function AgentView:_load_history()
  local p = self:_hist_path()
  local f = p and io.open(p, "r")
  if not f then return end
  local raw = f:read("a"); f:close()
  local ok, list = pcall(bog.json.decode, raw)
  if ok and type(list) == "table" then
    for _, s in ipairs(list) do
      if type(s) == "string" and s ~= "" then self.history[#self.history + 1] = s end
    end
  end
end

function AgentView:_save_history()
  local h = self.history
  while #h > 200 do table.remove(h, 1) end
  local p = self:_hist_path()
  if not p then return end
  pcall(sys.mkdir_p, p:match("^(.*)/[^/]+$"))
  local f = io.open(p, "w")
  if not f then return end
  f:write(bog.json.encode(#h > 0 and h or bog.json.array or {}))
  f:close()
end

-- Previous/next turn: the user prompt above or below what is on screen now.
-- Measured from the scroll target rather than a remembered index, so a turn
-- jump after scrolling by hand starts from where the reader actually is, and
-- repeated presses chain before the scroll animation has caught up. Past the
-- newest prompt, "next" goes to the end of the transcript (the live answer).
function AgentView:jump_user(dir)
  local at = self.scroll.to.y
  local slack = 2
  local target
  if dir < 0 then
    for i = #self.entries, 1, -1 do
      local e = self.entries[i]
      if e.role == "user" and e.content_y and e.content_y < at - slack then target = e; break end
    end
  else
    for _, e in ipairs(self.entries) do
      if e.role == "user" and e.content_y and e.content_y > at + slack then target = e; break end
    end
  end
  self.scroll_to_end = false
  if target then
    self.scroll.to.y = math.max(0, target.content_y)
  elseif dir > 0 then
    self.scroll.to.y = math.max(0, (self.content_height or 0) - self.size.y)
  else
    return false
  end
  core.redraw = true
  return true
end

-- Caret arithmetic. self.cx is a byte offset into the line -- the same index
-- string.sub wants -- but it must always sit on a native cluster boundary.
function AgentView:prev_char(line, i)
  return grapheme.prev(line,i)
end

function AgentView:next_char(line, i)
  return grapheme.next(line,i)
end

-- Keep the caret inside the current line and on a boundary, after a move that
-- changed which line it is on.
function AgentView:clamp_caret()
  local l = self.lines[self.cy] or ""
  self.cx=grapheme.snap(l,self.cx)
  if self.edit_mode=='normal' or self.edit_mode=='visual' or self.edit_mode=='vline' then
    self.cx=math.min(self.cx,grapheme.prev(l,#l+1))
  end
end

-- ---------------------------------------------------------------------------
-- Vim adapter (docs/vim-unify.md P2): presents this composer's own
-- {lines, cy, cx, edit_mode} buffer to the shared modal grammar in lua/vim.lua,
-- so normal/visual-mode keys run the SAME engine the cTUI composer drives
-- (lua/tui/vim.lua is the sibling adapter over codepoint-indexed fields).
-- Both expose virtual grapheme columns to the grammar while preserving their
-- original public cursor fields. One adapter per view is cached on self._va
-- so the grammar's own pending-command state (attached to the adapter as
-- a._vs -- counts, a half-typed operator, the "/"/":" prompt) persists across
-- keystrokes. Snapshot undo (self._undo/._redo), since the draft is short
-- text, not a document; the unnamed register mirrored to the system
-- clipboard, matching studio/data/core/vim.lua's DocView engine.
local Adapter = {}
Adapter.__index = Adapter

local function get_adapter(view)
  view._va = view._va or setmetatable({ buf = view }, Adapter)
  return view._va
end

-- reading
function Adapter:line_count() return #self.buf.lines end
function Adapter:get_line(y) return self.buf.lines[y] or "" end
function Adapter:line_len(y) return grapheme.count(self.buf.lines[y] or "") end
function Adapter:first_nonblank(y)
  local line = self.buf.lines[y] or ""
  for i = 1, grapheme.count(line) do
    local b = grapheme.char(line,i):byte(1)
    if b ~= 32 and b ~= 9 then return i end
  end
  return 1
end
function Adapter:get_char(y, x)
  local line = self.buf.lines[y] or ""
  if x < 1 or x > grapheme.count(line) then return "" end
  return grapheme.char(line,x)
end
function Adapter:next_pos(y, x)
  local buf, line = self.buf, self.buf.lines[y] or ""
  if x <= grapheme.count(line) then return y,x+1 end
  if y < #buf.lines then return y + 1, 1 end
  return nil
end
function Adapter:prev_pos(y, x)
  local buf = self.buf
  if x > 1 then return y,x-1 end
  if y > 1 then return y-1,grapheme.count(buf.lines[y-1] or '')+1 end
  return nil
end
function Adapter:get_text(l1, c1, l2, c2)
  local buf = self.buf
  c1=grapheme.byte(buf.lines[l1] or '',c1);c2=grapheme.byte(buf.lines[l2] or '',c2)
  if l1 == l2 then return (buf.lines[l1] or ""):sub(c1, c2 - 1) end
  local parts = { (buf.lines[l1] or ""):sub(c1) }
  for i = l1 + 1, l2 - 1 do parts[#parts + 1] = buf.lines[i] or "" end
  parts[#parts + 1] = (buf.lines[l2] or ""):sub(1, c2 - 1)
  return table.concat(parts, "\n")
end
function Adapter:pattern_units(pat) return grapheme.units(pat) end

-- cursor and mode -- proxies onto the fields draw() and the mouse code
-- already read directly, so a visual selection paints and copies with no
-- more plumbing than a normal-mode caret move needed.
function Adapter:get_cursor()
  local buf=self.buf;return buf.cy,grapheme.index(buf.lines[buf.cy] or '',buf.cx)
end
function Adapter:set_cursor(y, x)
  local buf=self.buf;buf.cy,buf.cx=y,grapheme.byte(buf.lines[y] or '',x)
end
function Adapter:clamp_caret() self.buf:clamp_caret() end
function Adapter:mode() return self.buf.edit_mode end
function Adapter:set_mode(m) self.buf:set_edit_mode(m) end
-- self.sel_anchor is the field draw()'s selection highlight and
-- composer_selection()/delete_composer_selection() already read; the cursor
-- itself is tracked by get_cursor/set_cursor above, so only the anchor half
-- of the pair needs setting here.
function Adapter:set_selection(ay, ax)
  self.buf.sel_anchor={cy=ay,cx=grapheme.byte(self.buf.lines[ay] or '',ax)}
end
function Adapter:clear_selection() self.buf.sel_anchor = nil end

-- mutation (all ranges half-open [start, end), per the interface)
function Adapter:delete_range(l1, c1, l2, c2)
  local buf = self.buf
  c1=grapheme.byte(buf.lines[l1] or '',c1);c2=grapheme.byte(buf.lines[l2] or '',c2)
  if l1 == l2 then
    local line = buf.lines[l1] or ""
    local n = #line
    c1 = math.max(1, math.min(c1, n + 1))
    c2 = math.max(c1, math.min(c2, n + 1))
    buf.lines[l1] = line:sub(1, c1 - 1) .. line:sub(c2)
  else
    local first,last=buf.lines[l1] or '',buf.lines[l2] or ''
    local head = first:sub(1, c1 - 1)
    local tail = last:sub(c2)
    buf.lines[l1] = head .. tail
    for i = l2, l1 + 1, -1 do table.remove(buf.lines, i) end
  end
end
-- Beyond the base interface: returns the position right after the inserted
-- text (lua/vim.lua's do_paste wants it), so the core can place the paste
-- cursor without measuring an arbitrary string in byte-column units itself.
function Adapter:insert_at(y, x, text)
  local buf = self.buf
  local line = buf.lines[y] or ""
  local ic = grapheme.byte(line,x)
  local before, tail = line:sub(1, ic - 1), line:sub(ic)
  local parts = {}
  for ln in (text .. "\n"):gmatch("(.-)\n") do parts[#parts + 1] = ln end
  if #parts == 1 then
    buf.lines[y] = before .. parts[1] .. tail
    return y,grapheme.index(buf.lines[y],ic+#parts[1],true)
  end
  buf.lines[y] = before .. parts[1]
  for i = 2, #parts - 1 do table.insert(buf.lines, y + i - 1, parts[i]) end
  table.insert(buf.lines, y + #parts - 1, parts[#parts] .. tail)
  return y+#parts-1,grapheme.index(buf.lines[y+#parts-1],#parts[#parts]+1,true)
end
-- Replace whole lines [y1, y2] (inclusive) with `list`, the linewise
-- primitive; y2 < y1 inserts `list` before y1 without removing anything.
-- Never leaves the buffer with zero lines.
function Adapter:set_lines(y1, y2, list)
  local buf = self.buf
  for i = math.min(y2, #buf.lines), y1, -1 do table.remove(buf.lines, i) end
  for i = #list, 1, -1 do table.insert(buf.lines, y1, list[i]) end
  if #buf.lines == 0 then buf.lines[1] = "" end
end

-- undo/redo -- a bounded snapshot stack, the same shape lua/tui/vim.lua
-- uses: the draft is short-lived text, not a document, so this is simpler
-- than a real undo tree and good enough.
local COMPOSER_UNDO_MAX = 100
local function composer_snapshot(buf)
  local lines = {}
  for i, l in ipairs(buf.lines) do lines[i] = l end
  return { lines = lines, cy = buf.cy, cx = buf.cx }
end
local function composer_restore(buf, snap)
  buf.lines, buf.cy, buf.cx = snap.lines, snap.cy, snap.cx
  buf.edit_mode = "normal"
  buf:clamp_caret()
end
function Adapter:begin_undo()
  local buf = self.buf
  buf._undo = buf._undo or {}
  buf._undo[#buf._undo + 1] = composer_snapshot(buf)
  if #buf._undo > COMPOSER_UNDO_MAX then table.remove(buf._undo, 1) end
  buf._redo = nil -- a new change invalidates the redo stack
end
function Adapter:end_undo() end
function Adapter:undo()
  local buf, stack = self.buf, self.buf._undo
  if not stack or #stack == 0 then return end
  local snap = table.remove(stack)
  buf._redo = buf._redo or {}
  buf._redo[#buf._redo + 1] = composer_snapshot(buf)
  composer_restore(buf, snap)
end
function Adapter:redo()
  local buf, stack = self.buf, self.buf._redo
  if not stack or #stack == 0 then return end
  local snap = table.remove(stack)
  buf._undo = buf._undo or {}
  buf._undo[#buf._undo + 1] = composer_snapshot(buf)
  composer_restore(buf, snap)
end

-- registers -- only the unnamed one (docs/vim-unify.md section 2), mirrored
-- to the system clipboard so a yank in the composer is pasteable elsewhere
-- too, and a system copy is pasteable back with "p".
function Adapter:get_register()
  local r = self.buf._reg
  if r and r.text ~= "" then return r.text, r.linewise end
  local ok, clip = pcall(system.get_clipboard)
  return (ok and clip or ""), false
end
function Adapter:set_register(_, text, linewise)
  self.buf._reg = { text = text, linewise = linewise }
  pcall(system.set_clipboard, text)
end

-- The glue this file calls: wraps `view` in its (persistent, cached) adapter
-- and drives lua/vim.lua. Also echoes a live ":"/"/"/"?" prompt to the status
-- line -- vs.prompt.text otherwise lives entirely off to the side, per
-- lua/vim.lua's own comment, and a composer (unlike the cTUI's command row
-- or DocView's CommandView) has no line of its own to show it typing into.
local function vim_key(view, ev)
  local handled, action = vim.key(get_adapter(view), ev)
  local vs = get_adapter(view)._vs
  if vs and vs.prompt and core.status_view and core.status_view.show_message then
    local glyph = ({ ex = ":", fwd = "/", bwd = "?" })[vs.prompt.kind] or ":"
    core.status_view:show_message(glyph, style.accent, glyph .. vs.prompt.text)
  end
  return handled, action
end

-- Switch the composer's modal context. Kept separate from set_mode (approval)
-- on purpose: they share the word "mode" but nothing else, and folding them
-- would let a normal-mode toggle rewrite the approval policy.
-- The modal spine (shell/modal.lua) asks every focused view whether it is a
-- text input right now. Only insert mode is a text field that owns every
-- key; normal, visual and vline are all a viewport/grammar the spine's own
-- j/k/gg/G can drive, same as DocView's is_text_input (studio/data/core/
-- vim.lua) already treats visual mode. The find field is a text field in every
-- mode.
function AgentView:is_text_input()
  return self.edit_mode == "insert" or self:finding()
end

function AgentView:set_edit_mode(m)
  if m ~= "insert" and m ~= "normal" and m ~= "visual" and m ~= "vline" then return end
  -- The one gate: with vim mode off there is no modal state to enter, so a
  -- stray non-insert request (a leftover keybinding, a race with the live
  -- toggle) is a no-op rather than trapping a plain-insert user.
  if m ~= "insert" and not vimmode.enabled() then return end
  if self.edit_mode == m then return end
  self.edit_mode = m
  -- A one-line affordance in the status bar, the same place the leader menu
  -- announces itself. The border colour (draw()) carries it while you look at
  -- the panel; this carries it at the moment of the switch.
  if core.status_view and core.status_view.show_message then
    if m == "insert" then
      core.status_view:show_message("i", style.dim, "insert -- esc for normal mode")
    elseif m == "normal" then
      core.status_view:show_message("N", style.accent,
        "normal -- j/k scroll, gg/G ends, i/a/o/c or : to edit")
    else -- visual / vline
      core.status_view:show_message("V", style.accent,
        "visual -- y/d/c act on the selection, esc cancels")
    end
  end
  core.redraw = true
end

function AgentView:on_text_input(text)
  if serverasks.on_text(self, text) then return end
  if self:finding() then
    self:find_set_query(self.find.query .. text)
    return
  end
  -- "{"/"}" jump between transcript turns when normal mode is otherwise idle
  -- (the composer's own feature, nothing to do with the buffer). With a vim
  -- command mid-flight (a pending operator/count/find/g), they are its real
  -- paragraph motion instead -- e.g. "d}" -- so only claim them here first.
  if self.edit_mode == "normal" and (text == "{" or text == "}") then
    local vs = get_adapter(self)._vs
    local pending = vs and (vs.op or vs.opcount or vs.await or vs.find or vs.g or vs.count)
    if not pending then
      self:jump_user(text == "{" and -1 or 1)
      return
    end
  end
  -- The shared grammar claims every other key in normal/visual/vline mode
  -- (motions, operators, text objects, search, i/a/o/c/v/V, :/ / ?); a plain
  -- char in insert mode -- or with vim mode off, which never leaves insert --
  -- is never claimed, so this only ever falls through to plain typing below.
  if vimmode.enabled() and vim_key(self, { type = "key", key = "char", char = text }) then
    core.redraw = true
    complete.refresh(self)
    return
  end
  -- Typing over a selection replaces it, which is what every text field does
  -- and therefore what fingers expect; without it the new text lands beside
  -- the highlighted text and the selection silently survives.
  if self.sel_anchor then self:delete_composer_selection() end
  local l = self.lines[self.cy]
  self.lines[self.cy] = l:sub(1, self.cx - 1) .. text .. l:sub(self.cx)
  self.cx = self.cx + #text
  self.cx=grapheme.snap(self.lines[self.cy],self.cx,true)
  complete.refresh(self)
  core.redraw = true
end

-- Word and line motion for the composer. Pure functions over (lines, cy, cx) so
-- the key table below stays a table; each returns the new (cy, cx). A "word" is
-- a run of one class (word characters, or punctuation) and bytes >= 0x80 count as
-- word characters so UTF-8 text is never split mid-codepoint.
local function char_class(c)
  if c:match("%s") then return "space" end
  if c:match("[%w_\128-\255]") then return "word" end
  return "punct"
end

local function caret_word_left(lines, cy, cx)
  local l = lines[cy]
  if cx <= 1 then
    if cy > 1 then return cy - 1, #lines[cy - 1] + 1 end
    return cy, 1
  end
  local i = cx - 1
  while i >= 1 and char_class(l:sub(i, i)) == "space" do i = i - 1 end
  if i >= 1 then
    local cls = char_class(l:sub(i, i))
    while i >= 1 and char_class(l:sub(i, i)) == cls do i = i - 1 end
  end
  return cy, grapheme.snap(l, i + 1)
end

local function caret_word_right(lines, cy, cx)
  local l = lines[cy]
  if cx > #l then
    if cy < #lines then return cy + 1, 1 end
    return cy, cx
  end
  local i = cx
  while i <= #l and char_class(l:sub(i, i)) == "space" do i = i + 1 end
  if i <= #l then
    local cls = char_class(l:sub(i, i))
    while i <= #l and char_class(l:sub(i, i)) == cls do i = i + 1 end
  end
  return cy, grapheme.snap(l, i, true)
end

local COMPOSER_MOTIONS = {
  word_left  = caret_word_left,
  word_right = caret_word_right,
  line_start = function(lines, cy) return cy, 1 end,
  line_end   = function(lines, cy) return cy, #lines[cy] + 1 end,
  doc_start  = function() return 1, 1 end,
  doc_end    = function(lines) return #lines, #lines[#lines] + 1 end,
}

-- key -> { motion, extend }. Option moves by word, Command by line/document, and
-- Ctrl does the same on the other platforms; shift extends a selection.
local COMPOSER_KEYS = {
  ["alt+left"]  = { "word_left" },  ["ctrl+left"]  = { "word_left" },
  ["alt+right"] = { "word_right" }, ["ctrl+right"] = { "word_right" },
  ["cmd+left"]  = { "line_start" }, ["cmd+right"]  = { "line_end" },
  ["cmd+up"]    = { "doc_start" },  ["cmd+down"]   = { "doc_end" },
  ["ctrl+home"] = { "doc_start" },  ["ctrl+end"]   = { "doc_end" },
  ["alt+shift+left"]  = { "word_left", true },  ["ctrl+shift+left"]  = { "word_left", true },
  ["alt+shift+right"] = { "word_right", true }, ["ctrl+shift+right"] = { "word_right", true },
  ["cmd+shift+left"]  = { "line_start", true }, ["cmd+shift+right"]  = { "line_end", true },
  ["cmd+shift+up"]    = { "doc_start", true },  ["cmd+shift+down"]   = { "doc_end", true },
  ["ctrl+shift+home"] = { "doc_start", true },  ["ctrl+shift+end"]   = { "doc_end", true },
}

function AgentView:composer_motion(name, extend)
  if extend then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
  else
    self.sel_anchor = nil
  end
  self.cy, self.cx = COMPOSER_MOTIONS[name](self.lines, self.cy, self.cx)
  self:clamp_caret()
  core.redraw = true
end

function AgentView:on_key_pressed(key)
  -- An outstanding approval owns the keyboard: nothing else can be typed
  -- while a destructive change is waiting on a yes or no.
  -- A server's question has it only once it has been handed over
  -- (core/serverasks.lua).
  local asked = serverasks.on_key(self, key)
  if asked ~= nil then return asked end
  if self.pending and self.pending.decision == nil
     and (self.pending.keys or not self.pending.server_ask) then
    -- y/enter approve this call; a approves it and everything after it, which
    -- is what the prompt's "a always" hint and the Always-allow button promise.
    -- "a" used to approve once, so the same question came straight back.
    if key == "y" or key == "return" or key == "keypad enter" then self:decide("approve"); return true end
    if key == "a" or key == "shift+a" then self:decide("always"); return true end
    if key == "r" or key == "n" or key == "escape" then self:decide("reject"); return true end
    return true
  end

  -- The transcript's find field, while it has focus, takes the keyboard the
  -- way the composer otherwise would (BSTUD-91).
  if self:finding() then return self:find_key(key) end

  -- Push-to-talk owns space. Claiming the stroke also stops the keypress's
  -- text event, so the space is not typed into the composer.
  if self.ptt and key == "space" then return self:ptt_press() end

  -- A pending choose menu takes letter keys and Escape the way the approval gate
  -- above takes yes/no -- but only when the composer is a viewport, not a
  -- half-typed draft: with text in it a letter IS that text, and Enter sends it
  -- as a typed answer (see send()). Escape always dismisses the menu. A key that
  -- matches no option falls through, so a non-option letter starts a typed reply.
  if bog and bog.choice then
    local rec = bog.choice
    if key == "escape" then
      choose.decide(rec, { cancel = true }); core.redraw = true; return true
    end
    if #key == 1 and (self.edit_mode ~= "insert" or self:input_text() == "") then
      local i = choose.index_for_key(rec, key)
      if i then
        choose.decide(rec, { index = i }); core.redraw = true; return true
      end
    end
  end

  -- Tab completion overlay (and Shift-Tab mode cycle when the menu is closed).
  -- Claimed before clipboard/history so a visible menu owns up/down/enter/esc.
  if complete.on_key(self, key) then core.redraw = true; return true end
  if key == "shift+tab" then
    self:cycle_mode()
    return true
  end

  -- ---- clipboard ---------------------------------------------------------
  --
  -- Copy takes the transcript selection when there is one and the composer's
  -- otherwise, which is what the eye expects: whatever is highlighted.
  if key == "ctrl+c" or key == "cmd+c" then
    local text = self:selected_text() or self:composer_selection()
    if text and text ~= "" then system.set_clipboard(text) end
    return true

  elseif key == "ctrl+x" or key == "cmd+x" then
    local text = self:composer_selection()
    if text and text ~= "" then
      system.set_clipboard(text)
      self:delete_composer_selection()
    end
    return true

  elseif key == "ctrl+v" or key == "cmd+v" then
    local text = system.get_clipboard()
    -- A copied screenshot or picture offers no text. Text wins when both are
    -- there: a word processor's copy carries a PNG rendering of the words too,
    -- and the words are what was meant.
    if not text or text == "" then
      local data = chatimages.clipboard()
      if data then
        self:attach_image(data)
        return true
      end
    end
    if text and #text > AgentView.PASTE_INLINE_MAX then
      -- a large paste joins as a file attachment chip, not composer text (BMUX-219)
      self:attach_paste(text)
      return true
    end
    if text and text ~= "" then
      self:delete_composer_selection()
      -- Paste is multi-line more often than not -- a stack trace, a diff, a
      -- log. Splitting it into the composer's lines keeps the caret arithmetic
      -- and the height calculation honest; a newline left inside one line
      -- would render as a glyph and never wrap.
      local lines = {}
      for piece in (text:gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do
        lines[#lines + 1] = piece
      end
      if #lines > 0 and lines[#lines] == "" then table.remove(lines) end
      if #lines == 0 then return true end
      local cur = self.lines[self.cy] or ""
      local head, tail = cur:sub(1, self.cx - 1), cur:sub(self.cx)
      if #lines == 1 then
        self.lines[self.cy] = head .. lines[1] .. tail
        self.cx = #head + #lines[1] + 1
      else
        self.lines[self.cy] = head .. lines[1]
        for i = 2, #lines do
          table.insert(self.lines, self.cy + i - 1, lines[i])
        end
        self.cy = self.cy + #lines - 1
        self.lines[self.cy] = self.lines[self.cy] .. tail
        self.cx = #lines[#lines] + 1
      end
      self.sel_anchor = nil
      self.cx=grapheme.snap(self.lines[self.cy],self.cx,true)
      complete.refresh(self)
      core.redraw = true
    end
    return true

  elseif key == "ctrl+a" or key == "cmd+a" then
    -- One selection at a time. Two highlighted regions means copy has to guess
    -- which you meant, and it will guess wrong half the time.
    self:clear_selection()
    self.sel_anchor = { cy = 1, cx = 1 }
    self.cy = #self.lines
    self.cx = #(self.lines[self.cy] or "") + 1
    core.redraw = true
    return true

  elseif key == "escape" and (self.sel or self.sel_anchor)
      and self.edit_mode ~= "visual" and self.edit_mode ~= "vline" then
    -- Visual/vline's own selection is vim's to clear (below), via the same
    -- Escape that also has to drop it back to normal mode -- clearing
    -- self.sel_anchor here and leaving edit_mode at "visual" would strand
    -- the composer in a mode whose grammar assumes an anchor that is gone.
    self:clear_selection()
    self.sel_anchor = nil
    return true
  end

  if key == "return" then
    -- A live ":"/"/"/"?" prompt claims Enter first (runs the ex command or
    -- jumps to the search hit); an idle composer -- the common case, and
    -- always the case with vim mode off -- falls through to send(), so
    -- Enter still sends in every mode.
    if vimmode.enabled() then
      local handled, action = vim_key(self, { type = "key", key = "enter" })
      if handled then
        core.redraw = true
        if action == "submit" then self:send() end
        return true
      end
    end
    self:send()
    return true

  elseif key == "shift+return" or key == "ctrl+j" then
    local l = self.lines[self.cy]
    local rest = l:sub(self.cx)
    self.lines[self.cy] = l:sub(1, self.cx - 1)
    table.insert(self.lines, self.cy + 1, rest)
    self.cy, self.cx = self.cy + 1, 1
    core.redraw = true
    return true

  elseif key == "backspace" then
    if self.sel_anchor then self:delete_composer_selection(); return true end
    if self.cx > 1 then
      local l = self.lines[self.cy]
      local prev = self:prev_char(l, self.cx)
      self.lines[self.cy] = l:sub(1, prev - 1) .. l:sub(self.cx)
      self.cx = prev
    elseif self.cy > 1 then
      local prev = self.lines[self.cy - 1]
      self.cx = #prev + 1
      self.lines[self.cy - 1] = prev .. self.lines[self.cy]
      table.remove(self.lines, self.cy)
      self.cy = self.cy - 1
    end
    self.cx=grapheme.snap(self.lines[self.cy],self.cx)
    complete.refresh(self)
    core.redraw = true
    return true

  elseif key == 'delete' then
    if self.sel_anchor then self:delete_composer_selection();return true end
    local line=self.lines[self.cy]
    if self.cx<=#line then
      self.lines[self.cy]=line:sub(1,self.cx-1)..line:sub(self:next_char(line,self.cx))
    elseif self.cy<#self.lines then
      self.lines[self.cy]=line..self.lines[self.cy+1];table.remove(self.lines,self.cy+1)
    end
    self.cx=grapheme.snap(self.lines[self.cy],self.cx)
    complete.refresh(self);core.redraw=true;return true

  elseif COMPOSER_KEYS[key] then
    self:composer_motion(COMPOSER_KEYS[key][1], COMPOSER_KEYS[key][2])
    return true

  -- Delete to a boundary: Cmd+Backspace to the start of the line, Cmd+Delete /
  -- Ctrl+K to its end, Option+Delete to the end of the word. With a selection
  -- they delete the selection, like every other text field.
  elseif key == "cmd+backspace" or key == "cmd+delete" or key == "ctrl+k"
      or key == "alt+delete" or key == "ctrl+delete" then
    if self.sel_anchor then self:delete_composer_selection(); return true end
    local l = self.lines[self.cy]
    if key == "cmd+backspace" then
      self.lines[self.cy] = l:sub(self.cx)
      self.cx = 1
    elseif key == "cmd+delete" or key == "ctrl+k" then
      if self.cx > #l and self.cy < #self.lines then
        self.lines[self.cy] = l .. self.lines[self.cy + 1]
        table.remove(self.lines, self.cy + 1)
      else
        self.lines[self.cy] = l:sub(1, self.cx - 1)
      end
    else
      local ncy, ncx = caret_word_right(self.lines, self.cy, self.cx)
      if ncy ~= self.cy then
        self.lines[self.cy] = l .. self.lines[self.cy + 1]
        table.remove(self.lines, self.cy + 1)
      else
        self.lines[self.cy] = l:sub(1, self.cx - 1) .. l:sub(ncx)
      end
    end
    complete.refresh(self)
    core.redraw = true
    return true

  elseif key == "ctrl+backspace" or key == "alt+backspace" then
    -- The tail has to be taken before the caret moves. Reading l:sub(self.cx)
    -- after reassigning self.cx put the deleted word straight back: this key
    -- did nothing at all except walk the caret backwards, so a second press
    -- silently left the caret in the middle of the line.
    local l = self.lines[self.cy]
    local head = l:sub(1, self.cx - 1):gsub("%s*%S+%s*$", "")
    head=l:sub(1,grapheme.snap(l,#head+1)-1)
    self.lines[self.cy] = head .. l:sub(self.cx)
    self.cx = #head + 1
    complete.refresh(self)
    core.redraw = true
    return true

  -- Shift+motion extends a keyboard selection in the composer. Without this the
  -- ONLY way to select was a mouse drag, so a keyboard user could never cmd+c /
  -- cmd+x typed text. The anchor drops on the first shift-move and is kept across
  -- further shift-moves; a plain motion (below) collapses it.
  elseif key == "shift+left" then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
    if self.cx > 1 then self.cx = self:prev_char(self.lines[self.cy], self.cx)
    elseif self.cy > 1 then self.cy = self.cy - 1; self.cx = #self.lines[self.cy] + 1 end
    core.redraw = true; return true

  elseif key == "shift+right" then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
    if self.cx <= #self.lines[self.cy] then self.cx = self:next_char(self.lines[self.cy], self.cx)
    elseif self.cy < #self.lines then self.cy = self.cy + 1; self.cx = 1 end
    core.redraw = true; return true

  elseif key == "shift+up" then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
    if self.cy > 1 then self.cy = self.cy - 1; self:clamp_caret() end
    core.redraw = true; return true

  elseif key == "shift+down" then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
    if self.cy < #self.lines then self.cy = self.cy + 1; self:clamp_caret() end
    core.redraw = true; return true

  elseif key == "shift+home" then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
    self.cx = 1; core.redraw = true; return true

  elseif key == "shift+end" then
    self.sel_anchor = self.sel_anchor or { cy = self.cy, cx = self.cx }
    self.cx = #self.lines[self.cy] + 1; core.redraw = true; return true

  -- Caret motion steps whole characters. Stepping bytes let the caret settle
  -- inside a codepoint, where backspace would delete half of one and the drawn
  -- line -- which splices the caret glyph in at that offset -- became invalid
  -- UTF-8 for the renderer. A plain motion also collapses any shift-selection.
  elseif key == "left" then
    self.sel_anchor = nil
    if self.cx > 1 then self.cx = self:prev_char(self.lines[self.cy], self.cx)
    elseif self.cy > 1 then self.cy = self.cy - 1; self.cx = #self.lines[self.cy] + 1 end
    core.redraw = true; return true

  elseif key == "right" then
    self.sel_anchor = nil
    if self.cx <= #self.lines[self.cy] then
      self.cx = self:next_char(self.lines[self.cy], self.cx)
    elseif self.cy < #self.lines then self.cy = self.cy + 1; self.cx = 1 end
    core.redraw = true; return true

  elseif key == "home" then
    self.sel_anchor = nil
    self.cx = 1; core.redraw = true; return true

  elseif key == "end" or key == "ctrl+e" then
    self.sel_anchor = nil
    self.cx = #self.lines[self.cy] + 1; core.redraw = true; return true

  elseif key == "ctrl+u" then
    self.lines[self.cy] = self.lines[self.cy]:sub(self.cx)
    self.cx = 1; core.redraw = true; return true

  -- History, but only from a single-line input, so up/down move the caret in a
  -- multi-line draft. They used to do nothing there at all -- the comment
  -- claimed the caret moved and no branch ever moved it, so a shift+enter draft
  -- could only be navigated with left and right.
  elseif key == "up" then
    if #self.lines > 1 then
      if self.cy > 1 then self.cy = self.cy - 1; self:clamp_caret() end
      core.redraw = true
      return true
    end
    self:_sync_history()   -- the chat may have changed since the last recall
    if #self.history > 0 then
      self.hpos = math.min(self.hpos + 1, #self.history)
      self:set_input(self.history[#self.history - self.hpos + 1] or "")
    end
    return true

  elseif key == "down" then
    if #self.lines > 1 then
      if self.cy < #self.lines then self.cy = self.cy + 1; self:clamp_caret() end
      core.redraw = true
      return true
    end
    if self.hpos > 1 then
      self.hpos = self.hpos - 1
      self:set_input(self.history[#self.history - self.hpos + 1] or "")
    else
      self.hpos = 0; self:set_input("")
    end
    return true

  elseif key == "ctrl+g" then
    self:set_mode(self.mode == "auto" and "smart" or "auto")
    return true

  elseif key == "escape" then
    -- A turn in flight is what Escape cancels first (the system hint promises
    -- "esc cancels"). With nothing to interrupt -- the pending gate and any
    -- selection were handled above, and we are not busy -- Escape is the
    -- neovim "leave insert" gesture (or, mid-command, "cancel the pending
    -- operator/count", or, in visual/vline, "drop the selection"), but only
    -- when vim mode is on: with it off the composer is plain insert
    -- throughout, and Escape has nothing else to do here.
    if self.busy then self:cancel()
    elseif vimmode.enabled() then
      if vim_key(self, { type = "key", key = "escape" }) then core.redraw = true end
    end
    return true
  end
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- Layout: markdown-ish, with real syntax highlighting inside fences
-- ---------------------------------------------------------------------------
--
-- The panel is where a coding agent's output actually lands, and most of that
-- output is code. lite already ships a tokenizer and a set of language
-- definitions, so highlighting a fenced block costs a table lookup rather than
-- a new dependency: map the fence's language onto a filename the syntax table
-- already recognises, then run the same tokenizer a DocView runs.
--
-- Everything here draws in style.code_font, which is monospace, so widths are
-- counted in grid cells. That is what makes wrapping a token row cheap.
--
-- Three measures have been tried here and only the third is right. Bytes came
-- first: "café" measured five cells wide, and a word too long for the column
-- was cut with string.sub at a byte offset, which lands in the middle of a
-- codepoint -- the renderer got a fragment starting with a continuation byte,
-- so a wrapped run of "é" grew a stray "À" at each break, and in C the decoder
-- produced a negative codepoint and indexed the glyphset array below zero.
--
-- Codepoints came second and fixed all of that, but a Japanese ideograph is
-- one codepoint and two cells. A paragraph of Japanese wrapped at 96 codepoints
-- drew 192 cells wide and ran off the right of the panel with no way to scroll
-- to it.
--
-- Native cell metrics and grid paint share the pinned terminal profile.
-- Styled runs are partitioned across their original boundaries: the token at
-- a cluster's head owns its color/bold/link metadata. Source text stays exact
-- for selection, including suffixes beyond the native paint retention cap.

-- Display cells occupied by s, which is not #s (bytes) and not utf8.len(s)
-- (characters).
local function cols_of(s) return sys.cell_width(s) end

-- Split s at n cells: the part that fits, the rest, and the cells that part
-- took.
--
-- The head comes back empty when the next character is two cells wide and only
-- one cell is left, and callers have to treat that as "start a new row" rather
-- than as "no progress" -- a loop that waits for a wide glyph to fit in one
-- cell does not end. See first_char for the case where there is no new row to
-- start either.
local function split(s, n)
  local head, w = sys.cell_take(s, n)
  return head, s:sub(#head + 1), w
end

-- The first character of s whatever it costs. The escape hatch for a two-cell
-- glyph in a one-cell column: it overflows by a cell, which is visible, and
-- the alternative is a hang, which is not.
local function first_char(s) return sys.cell_first(s) end

-- Everything past the first n cells of s.
local function cdrop(s, n) return select(2, split(s, n)) end

-- A laid-out row's plain text, and the pieces selection needs from it. Rows
-- are lists of coloured tokens; the text is their concatenation, and every
-- measurement is in display cells because that is the unit the layout wrapped
-- in and the unit a column on screen corresponds to.
local function row_text(row)
  local parts = {}
  for _, t in ipairs(row or {}) do parts[#parts + 1] = t[2] end
  return table.concat(parts)
end

-- Which rows of a reply are which option: the last #options rows that read as
-- options are options 1..n, and a wrapped option's continuation rows (up to a
-- blank row or the next option) belong to it. -> { [row index] = option }.
local function choice_rows(rows, rec)
  local starts = {}
  for ri, row in ipairs(rows) do
    if choose.option_label(row_text(row)) then starts[#starts + 1] = ri end
  end
  local n = #rec.options
  if #starts < n then return {} end
  local map = {}
  for k = 1, n do
    local first = starts[#starts - n + k]
    local stop = (k < n) and (starts[#starts - n + k + 1] - 1) or #rows
    for ri = first, stop do
      if ri > first and not row_text(rows[ri]):find("%S") then break end
      map[ri] = k
    end
  end
  return map
end

local function cell_len(str) return cols_of(str) end

-- s, from cell `from` up to cell `to` (or the end).
local function cell_slice(str, from, to)
  local rest = (from and from > 0) and cdrop(str, from) or str
  if not to then return rest end
  local take = to - (from or 0)
  if take <= 0 then return "" end
  return (split(rest, take))
end

local EXT = {
  lua = "lua", c = "c", h = "h", cpp = "cpp", cc = "cpp", ["c++"] = "cpp",
  py = "py", python = "py", js = "js", javascript = "js", jsx = "js",
  ts = "js", json = "json", sh = "sh", bash = "sh", zsh = "sh", shell = "sh",
  html = "html", xml = "xml", css = "css", md = "md", markdown = "md",
}

local function syntax_for(lang)
  if not lang or lang == "" then return nil end
  local ext = EXT[lang:lower()] or lang:lower():match("^%w+$")
  if not ext then return nil end
  local syn = syntax.get("code." .. ext)
  -- syntax.get falls back to a plain-text table rather than failing, and
  -- tokenizing with that is pure waste, so no patterns means no highlighter.
  if syn and syn.patterns and #syn.patterns > 0 then return syn end
  return nil
end

local function cell_tokens(tokens)
  local parts,ends={},{};local bytes=0
  for i,t in ipairs(tokens) do parts[i]=t[2];bytes=bytes+#t[2];ends[i]=bytes end
  local out={}
  for _,span in ipairs(sys.cell_partition(table.concat(parts),ends)) do
    local head=tokens[span[1]]
    out[#out+1]={head[1],span[2],bold=head.bold,link=head.link}
  end
  return out
end

-- Break a coloured token row to fit `cols` cells, splitting between tokens
-- where possible and inside one only when a single token is too wide.
local function fit(tokens, cols)
  tokens=cell_tokens(tokens)
  local rows, cur, used = {}, {}, 0
  for _, t in ipairs(tokens) do
    local col, text = t[1], t[2]
    while #text > 0 do
      if used >= cols then rows[#rows + 1] = cur; cur, used = {}, 0 end
      local room = cols - used
      local n = cols_of(text)
      if n <= room then
        cur[#cur + 1] = { col, text, bold=t.bold, link=t.link }; used = used + n; text = ""
      else
        local head, tail, w = split(text, room)
        if head == "" and used > 0 then
          -- A wide glyph with one cell left. The row is done; the next one
          -- has the whole column to offer it.
          rows[#rows + 1] = cur; cur, used = {}, 0
        else
          -- `used` becomes what was actually taken, not `cols`. Assuming the
          -- row filled exactly is what let a wide glyph left out of one row be
          -- accounted for as though it had been drawn in it.
          if head == "" then
            head = first_char(text)
            tail = text:sub(#head + 1)
            w = cols_of(head)
          end
          cur[#cur + 1] = { col, head, bold=t.bold, link=t.link }
          text, used = tail, used + w
        end
      end
    end
  end
  rows[#rows + 1] = cur
  return rows
end

-- ---- inline markdown -------------------------------------------------------
--
-- Models write markdown, so the panel reads markdown. Deliberately a scanner
-- rather than a parser: it finds the earliest of a handful of spans, emits it,
-- and continues. No nesting, no reference links, no tables. The failure mode of
-- a scanner is that unusual markup renders as its own source, which is exactly
-- what you want here -- the text is still there and still legible. The failure
-- mode of a half-finished parser is swallowed text.
--
-- Bold is drawn by stamping the glyphs twice a pixel apart. There is one
-- monospace font in this application and no bold cut of it, and faux-bold is
-- more honest than pretending emphasis does not exist.
local SPANS = {
  { pat = "`([^`]+)`",                    kind = "code"   },
  { pat = "%*%*([^*]+)%*%*",              kind = "bold"   },
  { pat = "__([^_]+)__",                  kind = "bold"   },
  { pat = "%[([^%]]+)%]%(([^)]+)%)",      kind = "link"   },
  { pat = "%*([^*]+)%*",                  kind = "italic" },
}

-- Maths ($x^2$, \(..\)) is found by texmath.spans rather than a pattern:
-- "costs $5 and $10" is prose, and telling the two apart needs Pandoc's
-- neighbour rules, which a Lua pattern cannot say. A span is drawn as its
-- Unicode rendering (x²), in the maths colour.
local function math_color() return (style.syntax and style.syntax["number"]) or style.accent end

local function inline(text, base)
  local toks, i = {}, 1
  local maths = text:find("[$\\]") and texmath.spans(text) or {}
  local mi = 1
  while i <= #text do
    local best
    for _, sp in ipairs(SPANS) do
      local s1, e1, cap = text:find(sp.pat, i)
      if s1 and (not best or s1 < best.s) then
        best = { s = s1, e = e1, cap = cap, kind = sp.kind }
      end
    end
    while maths[mi] and maths[mi].s < i do mi = mi + 1 end
    local m = maths[mi]
    -- maths wins a tie and an overlap that starts first: "$a*b*c$" is maths,
    -- not an italic b
    if m and (not best or m.s <= best.s) then
      best = { s = m.s, e = m.e, cap = m.src, kind = "math" }
    end
    if not best then
      toks[#toks + 1] = { base, text:sub(i) }
      break
    end
    if best.s > i then toks[#toks + 1] = { base, text:sub(i, best.s - 1) } end
    if best.kind == "code" then
      toks[#toks + 1] = { style.inline_code or style.error, best.cap }
    elseif best.kind == "bold" then
      toks[#toks + 1] = { base, best.cap, bold = true }
    elseif best.kind == "italic" then
      toks[#toks + 1] = { style.dim, best.cap }
    elseif best.kind == "math" then
      toks[#toks + 1] = { math_color(), texmath.render(best.cap) }
    else
      toks[#toks + 1] = { style.link or style.accent, best.cap, link = true }
    end
    i = best.e + 1
  end
  return toks
end

-- Word-wrap a coloured token row. Breaks at spaces where it can and inside a
-- token only when a single word is wider than the column.
-- `hang` is an optional {color, text} prefix: it leads the first wrapped row
-- and a blank indent of the same width leads continuations, so numbered and
-- lettered lists keep their marker in a column instead of wrapping into the
-- body. Matches termrender's wrap_runs hanging indent.
local function wrap_tokens(tokens, cols, hang)
  tokens=cell_tokens(tokens)
  local hang_w = (hang and hang[2] and cols_of(hang[2])) or 0
  if hang_w >= cols then hang, hang_w = nil, 0 end
  local inner = math.max(1, cols - hang_w)
  local rows, cur, used = {}, {}, 0
  local function flush()
    if #cur > 0 then rows[#rows + 1] = cur; cur, used = {}, 0 end
  end
  for _, t in ipairs(tokens) do
    -- Whitespace-only tokens still occupy a column. Dropping them is what ate
    -- the space between an inline span and the word after it -- "**bounded**
    -- retry" rendered as "boundedretry", because the span ended the token and
    -- the next token began with the space that got skipped.
    if t[2] ~= "" and t[2]:match("^%s*$") then
      cur[#cur + 1] = { t[1], t[2] }
      used = used + cols_of(t[2])
    end
    for lead, chunk in t[2]:gmatch("(%s*)(%S+)") do
      -- Copied out of the loop variable: Lua 5.5 makes the control variable
      -- read-only, and this loop consumes it.
      local word = lead .. chunk
      local wlen = cols_of(word)
      if used + wlen > inner and used > 0 then
        flush()
        word = word:gsub("^%s+", "")   -- no leading space at the start of a row
        wlen = cols_of(word)
      end
      while wlen > inner do   -- a single word longer than the column
        local head, tail = split(word, inner)
        -- Only when the column is one cell wide and the character is two.
        -- Without it this loop takes nothing and runs forever.
        if head == "" then head = first_char(word); tail = word:sub(#head + 1) end
        cur[#cur + 1] = { t[1], head, bold = t.bold, link = t.link }
        rows[#rows + 1] = cur; cur, used = {}, 0
        word = tail; wlen = cols_of(word)
      end
      if word ~= "" then
        cur[#cur + 1] = { t[1], word, bold = t.bold, link = t.link }
        used = used + wlen
      end
    end
    -- ...and the trailing whitespace, which gmatch never yields either. That
    -- is the space *before* the next span: "add a **bounded**" would otherwise
    -- come out as "add abounded".
    local tail = t[2]:match("%s+$")
    if tail and t[2]:match("%S") then
      cur[#cur + 1] = { t[1], tail }
      used = used + cols_of(tail)
    end
  end
  flush()
  if #rows == 0 then rows[1] = { { style.text, "" } } end
  if hang then
    local hung = {}
    for i, row in ipairs(rows) do
      local nr = {}
      if i == 1 then nr[1] = hang
      else nr[1] = { hang[1], string.rep(" ", hang_w) } end
      for j, tok in ipairs(row) do nr[#nr + 1] = tok end
      hung[i] = nr
    end
    rows = hung
  end
  return rows
end

-- Rows for one entry, cached against (cols, text). Keyed on the string itself
-- rather than its length: identical strings are the same object here, so the
-- comparison is a pointer test in the common case, and a rewritten entry of the
-- same length -- which a length key silently kept stale -- invalidates. Streams
-- append constantly, and re-laying-out a growing reply sixty times a second is
-- exactly what this cache exists to avoid.
function AgentView:layout(e, cols)
  local c = e._layout
  if c and c.cols == cols and c.text == e.text
     and c.out == e.output and c.collapsed == e.collapsed then return c.rows end

  -- Thinking collapses to a one-line "thought" header (click to expand): a
  -- model's reasoning can dwarf its answer, so it must not bury the reply, but
  -- it should still be there to read.
  if e.role == "thinking" then
    local rows = {}
    local words = select(2, (e.text or ""):gsub("%S+", ""))
    local head = e.collapsed and ("\u{25b8} thought (" .. words .. " words)") or "\u{25be} thought"
    for _, row in ipairs(wrap_tokens({ { style.dim, head } }, cols)) do
      row.thinking_head = true
      rows[#rows + 1] = row
    end
    if not e.collapsed then
      for line in ((e.text or "") .. "\n"):gmatch("(.-)\n") do
        for _, row in ipairs(wrap_tokens({ { style.dim, line } }, cols)) do
          rows[#rows + 1] = row
        end
      end
    end
    e._layout = { cols = cols, text = e.text, out = e.output, collapsed = e.collapsed, rows = rows }
    return rows
  end

  local r = ROLE[e.role] or ROLE.assistant
  local base = style[r.color] or style.text
  -- an image marker is for the wire; the reader gets a label and, below the
  -- entry, the picture (BSTUD-89)
  local text = chatimages.display(e.text)

  -- Incremental layout for the append-only common case: a streaming reply grows
  -- one chunk at a time, and re-tokenising + re-wrapping the whole entry every
  -- frame is O(n) per frame, O(n^2) over a long reply. Instead keep the rows for
  -- the text up to the last "safe" line boundary -- one where no code block is
  -- open, so no earlier row can still be mutated (the copy-button finalise) --
  -- and only lay out the growing tail past it. `inc.rows` is the very array we
  -- return, grown in place; `nrows`/`bytes` mark how far is finalised.
  local inc = e._inc
  if not (inc and inc.cols == cols and inc.role == e.role
          and inc.collapsed == e.collapsed and inc.base == base
          and #text >= inc.bytes and text:sub(1, inc.bytes) == inc.prefix) then
    inc = nil
  end

  local rows, startpos
  local in_code, syn, state, fence_len, first, code_lines, code_first
  local in_math = false
  if inc then
    rows = inc.rows
    for i = #rows, inc.nrows + 1, -1 do rows[i] = nil end   -- drop the stale tail
    in_code, syn, state = inc.in_code, inc.syn, inc.state
    in_math = inc.in_math or false
    fence_len, first = inc.fence_len, inc.first
    code_lines, code_first = inc.code_lines, inc.code_first
    startpos = inc.bytes + 1
  else
    rows = {}
    in_code, syn, state = false, nil, nil
    fence_len, first = 0, true
    -- Per code block: accumulate the raw lines and remember the first drawn row,
    -- so the draw loop can hang a "copy" button on the block (the defining
    -- affordance of a coding chat -- otherwise the only way to lift a snippet is
    -- a careful drag-select). Finalised onto the first row when the fence closes.
    code_lines, code_first = nil, nil
    startpos = 1
  end

  local commit_bytes = inc and inc.bytes or 0
  local commit_rows  = inc and inc.nrows or 0
  -- The finalised parser state at commit_bytes. Seeded from inc when resuming,
  -- else the initial state (bytes 0 -> first line still pending, first == true).
  local commit_state = inc or {
    in_code = false, syn = nil, state = nil, fence_len = 0,
    first = true, code_lines = nil, code_first = nil,
  }

  local pos = startpos
  while true do
    local nl = text:find("\n", pos, true)
    local terminated = nl ~= nil
    local line = text:sub(pos, terminated and nl - 1 or #text)
    local fence, lang = line:match("^%s*(```+)%s*([%w_+#%-]*)")
    local mdelim, mbody
    if not in_code then mdelim, mbody = texmath.block_delim(line) end
    -- A fence only closes one at least as long as the one that opened it,
    -- which is how a ````-fenced markdown block can contain a ``` block. Any
    -- fence closing any other ate the inner block's contents: they rendered as
    -- prose, with the markers gone and no sign anything had been dropped.
    if fence and (not in_code or #fence >= fence_len) then
      -- The fence is markup, not content. Every chat UI worth using shows the
      -- block, not the backticks that delimit it; a band behind the code says
      -- the same thing without spending three rows on punctuation.
      if in_code then
        in_code, syn, state, fence_len = false, nil, nil, 0
        -- Fence closed: finalise the block's copy text onto its first row.
        if code_first then code_first.copy_block = table.concat(code_lines or {}, "\n") end
        code_lines, code_first = nil, nil
      else
        in_code, syn, state, fence_len = true, syntax_for(lang), nil, #fence
        code_lines, code_first = {}, nil
      end
    elseif in_code and syn then
      -- The newline matters. Several of lite's patterns are anchored to it --
      -- Lua's line comment is "%-%-.-\n" -- because a DocView's lines keep
      -- their terminator. Tokenize without it and a trailing comment comes
      -- back as an operator followed by symbols.
      local res, next_state = tokenizer.tokenize(syn, line .. "\n", state)
      state = next_state
      local toks = {}
      for _, type, text in tokenizer.each_token(res) do
        text = text:gsub("\n$", "")
        if text ~= "" then toks[#toks + 1] = { style.syntax[type] or style.text, text } end
      end
      if #toks == 0 then toks[1] = { style.text, "" } end
      if code_lines then code_lines[#code_lines + 1] = line end
      for _, row in ipairs(fit(toks, cols)) do
        row.code = true
        if code_lines and not code_first then code_first = row end
        rows[#rows + 1] = row
      end
    elseif in_code then
      if code_lines then code_lines[#code_lines + 1] = line end
      for _, row in ipairs(fit({ { style.text, line } }, cols)) do
        row.code = true
        if code_lines and not code_first then code_first = row end
        rows[#rows + 1] = row
      end
    elseif in_math or mdelim then
      -- Display maths ($$ .. $$, \[ .. \]): the delimiters are markup and
      -- draw nothing; each line of the block is rendered and indented, in
      -- the maths colour, the way a typeset equation sits apart from prose.
      local body
      if in_math then
        if mdelim == "toggle" or mdelim == "close" then in_math = false
        else body = line end
      elseif mdelim == "oneline" then body = mbody
      elseif mdelim == "toggle" or mdelim == "open" then in_math = true end
      if body and body:match("%S") then
        -- \\ ends a row of an aligned block; & is alignment, already spacing
        for part in (body .. "\\\\"):gmatch("(.-)\\\\") do
          if part:match("%S") then
            for _, row in ipairs(wrap_tokens({ { math_color(), texmath.render(part) } }, cols,
                { base, "    " })) do
              row.math = true
              rows[#rows + 1] = row
            end
          end
        end
      end
    elseif line:match("^%s*[-*_][-*_ ]*$") and #line:gsub("%s", "") >= 3 then
      -- A horizontal rule, drawn as one.
      rows[#rows + 1] = { rule = true }
    else
      -- Block markup first: it decides the colour and the prefix. Then the
      -- rest of the line goes through the inline scanner.
      local col, bold, prefix = base, false, nil
      local body = line
      local hashes, htext = line:match("^(#+)%s+(.*)$")
      local quote = line:match("^%s*>%s?(.*)$")
      local ind, bullet = line:match("^(%s*)[-*+]%s+()")
      local numlead, numbody = line:match("^(%s*%d+[.)]%s+)(.*)$")
      local letlead, letbody = line:match("^(%s*%l[.)]%s+)(.*)$")

      if hashes then
        body, col, bold = htext, style.accent, true
      elseif quote then
        body, col = quote, style.dim
        prefix = { style.divider, "| " }
      elseif bullet then
        body = line:sub(bullet)
        prefix = { style.accent, ind .. "- " }
      elseif numlead then
        body = numbody
        prefix = { style.accent, numlead }
      elseif letlead then
        body = letbody
        prefix = { style.accent, letlead }
      end

      local toks = inline(body, col)
      if bold then for _, t in ipairs(toks) do t.bold = true end end
      local hang = prefix
      -- Role prefix (› etc.) only on the first wrapped row of the entry, and
      -- not mixed into a list hang -- lists already have their marker.
      local role_prefix = (first and r.prefix ~= "") and { col, r.prefix } or nil
      local wrap_hang = hang or role_prefix
      if hang and role_prefix then
        -- Keep the role glyph on the first list row by widening the hang.
        wrap_hang = { hang[1], role_prefix[2] .. hang[2] }
      end
      for _, row in ipairs(wrap_tokens(toks, cols, wrap_hang)) do rows[#rows + 1] = row end
      if hashes and #hashes <= 2 then rows[#rows + 1] = { rule = true, thin = true } end
    end
    first = false

    -- A completed line (real newline) with no open code block is a safe cut:
    -- every row so far is final. Snapshot the parser state and how far we got so
    -- the next frame resumes from here instead of re-parsing the whole entry.
    if terminated and not in_code and not in_math then
      commit_bytes, commit_rows = nl, #rows
      commit_state = {
        in_code = in_code, in_math = in_math, syn = syn, state = state, fence_len = fence_len,
        first = first, code_lines = code_lines, code_first = code_first,
      }
    end
    if not terminated then break end
    pos = nl + 1
  end

  e._inc = {
    cols = cols, role = e.role, collapsed = e.collapsed, base = base,
    rows = rows, bytes = commit_bytes, nrows = commit_rows,
    prefix = text:sub(1, commit_bytes),
    in_code = commit_state.in_code, in_math = commit_state.in_math, syn = commit_state.syn,
    state = commit_state.state, fence_len = commit_state.fence_len,
    first = commit_state.first,
    code_lines = commit_state.code_lines, code_first = commit_state.code_first,
  }

  -- Tool entries carry their result inline: the whole point of watching a turn
  -- is seeing what a call RETURNED, not just that it ran (and not only after a
  -- session resume). Rendered in the code band, monospace; capped so a huge log
  -- or file read can't flood the transcript, with a tail note of what was elided.
  -- Error output (a raised or "Tool error:" result) draws in the error colour.
  -- An error's detail sits under a toggle row (push_error). Drawn in the code
  -- band, like tool output, so a raw body reads as quoted rather than as prose.
  if e.role == "error" and e.details then
    local head = e.collapsed and "\u{25b8} details" or "\u{25be} details"
    for _, row in ipairs(wrap_tokens({ { style.dim, head } }, cols)) do
      row.details_head = true
      rows[#rows + 1] = row
    end
    if not e.collapsed then
      for line in (e.details:gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do
        for _, row in ipairs(fit({ { style.dim, line } }, cols)) do
          row.code = true
          rows[#rows + 1] = row
        end
      end
    end
  end

  if e.role == "tool" and e.output and e.output ~= "" and not e.collapsed then
    local MAX = 24
    local out_col = (e.tool_ok == false) and style.error or style.dim
    local body = chatimages.display(e.output):gsub("\r\n", "\n"):gsub("\n$", "")
    local total = 0
    for line in (body .. "\n"):gmatch("(.-)\n") do
      total = total + 1
      if total <= MAX then
        for _, row in ipairs(fit({ { out_col, line } }, cols)) do
          row.code = true
          rows[#rows + 1] = row
        end
      end
    end
    if total > MAX then
      for _, row in ipairs(fit({ { style.dim, ("  … +%d more lines"):format(total - MAX) } }, cols)) do
        rows[#rows + 1] = row
      end
    end
  end

  self:image_rows(e, cols, rows)

  e._layout = { cols = cols, text = e.text, out = e.output, collapsed = e.collapsed, rows = rows }
  return rows
end

-- ---- the composer's Markdown (BSTUD-99) ---------------------------------------
local MD_COLOR = {
  marker  = function() return style.dim end,
  heading = function() return style.accent end,
  quote   = function() return style.dim end,
  list    = function() return style.accent end,
  code    = function() return style.inline_code or (style.syntax and style.syntax["string"]) or style.text end,
  fence   = function() return style.dim end,
  bold    = function() return style.text end,
  italic  = function() return (style.syntax and style.syntax["comment"]) or style.dim end,
  link    = function() return style.link or style.accent end,
  math    = function() return math_color() end,
}

-- composer_runs() -> composermd.runs over the draft, recomputed only when the
-- draft changes (the composer redraws every caret blink)
function AgentView:composer_runs()
  local src = table.concat(self.lines, "\n")
  if self._md_src ~= src then
    self._md_src, self._md_runs = src, composermd.runs(self.lines)
  end
  return self._md_runs
end

-- ---- attachment previews (BSTUD-99) ------------------------------------------
--
-- One card per attachment above the draft: an image shows its thumbnail, a
-- text file its first lines, each under its name with an x that drops it.
AgentView.PREVIEW_ROWS = 4
AgentView.PREVIEW_COLS = 26

function AgentView:draw_attachment_previews(x, y, w, h, font, lh)
  local charw = font:get_grid_width("0")
  local gy = function(row) return common.round(y + (row - 1) * lh + (lh - font:get_height()) / 2) end
  local cx = x
  for i, a in ipairs(self.attachments or {}) do
    if cx >= x + w then break end
    local img, iw, ih
    if a.media_type then
      a.ref = a.ref or { data = a.data }
      img, iw, ih = chatimages.thumb(a.ref, self.THUMB_W * SCALE, h - lh - 4)
    end
    local cw = img and math.max(iw, 12 * charw) or (self.PREVIEW_COLS * charw)
    cw = math.min(cw, x + w - cx)
    renderer.draw_rect(cx, y, cw, h, style.background)
    renderer.draw_rect(cx, y, cw, 1, style.divider)
    renderer.draw_rect(cx, y + h - 1, cw, 1, style.divider)
    renderer.draw_rect(cx, y, 1, h, style.divider)
    renderer.draw_rect(cx + cw - 1, y, 1, h, style.divider)
    local inner = math.max(1, math.floor(cw / charw) - 3)
    local name = (split(a.name, inner))
    renderer.draw_grid(font, name, cx + charw / 2, gy(1), style.dim)
    -- the x: a hit over the card's top-right cell
    local xr = { x = cx + cw - charw * 2, y = y, w = charw * 2, h = lh }
    local hov = self.mouse and widgets.inside(xr, self.mouse.x, self.mouse.y)
    renderer.draw_grid(font, "\u{00D7}", xr.x + charw / 2, gy(1), hov and style.error or style.dim)
    xr.item = { label = "remove " .. a.name, attachment = i, action = function() self:remove_attachment(i) end }
    self.hits[#self.hits + 1] = xr
    local kind
    if img then
      kind = "image"
      renderer.draw_image(img, cx + (cw - iw) / 2, y + lh + 2, iw, ih)
    else
      kind = "text"
      local row = 2
      for line in (a.data:sub(1, 4096) .. "\n"):gmatch("(.-)\n") do
        if row > self.PREVIEW_ROWS then break end
        local shown = line:gsub("\t", "  "):gsub("[%c]", "")
        if utf8.len(shown) == nil then shown = "(binary)" end
        renderer.draw_grid(font, (split(shown, inner + 2)), cx + charw / 2, gy(row), style.text)
        row = row + 1
      end
    end
    self.preview_cards[#self.preview_cards + 1] = { attachment = i, kind = kind, x = cx, y = y, w = cw, h = h }
    cx = cx + cw + charw
  end
end

-- ---- images in the transcript (BSTUD-89) -------------------------------------
--
-- The pictures an entry carries: those attached to it (e.images), those its
-- text or tool output names by marker (an attachment, `read` of a png), and
-- the files an image tool reports it saved. Each becomes a thumbnail under the
-- entry, a block of blank rows the draw loop paints the image over, so the
-- fixed-row-height scrolling and culling keep working unchanged.
AgentView.THUMB_W = 320
AgentView.THUMB_H = 200
local IMAGE_TOOLS = { generate_image = true }

function AgentView:entry_images(e)
  local refs, seen = {}, {}
  local function add(list)
    for _, r in ipairs(list) do
      local k = r.sha or r.path or r
      if not seen[k] then seen[k] = true; refs[#refs + 1] = r end
    end
  end
  add(e.images or {})
  add(chatimages.refs(e.text))
  if e.output then
    add(chatimages.refs(e.output))
    if IMAGE_TOOLS[e.tool_name or ""] and e.tool_ok ~= false then add(chatimages.paths(e.output)) end
  end
  return refs
end

function AgentView:image_rows(e, cols, rows)
  if e.collapsed and e.role == "tool" then return end
  local refs = self:entry_images(e)
  if #refs == 0 then return end
  local font = style.code_font
  local lh = font:get_height() * config.line_height
  local charw = font:get_grid_width("0")
  local max_w = math.min(cols * charw, self.THUMB_W * SCALE)
  local max_h = self.THUMB_H * SCALE
  for _, ref in ipairs(refs) do
    local img, w, h = chatimages.thumb(ref, max_w, max_h)
    if img then
      local n = math.max(1, math.ceil((h + 4) / lh))
      rows[#rows + 1] = { image = img, img_w = w, img_h = h, img_rows = n, img_ref = ref }
      for _ = 2, n do rows[#rows + 1] = { image_pad = true } end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Mouse
-- ---------------------------------------------------------------------------
--
-- The buttons' rects are rebuilt by draw() every frame and hit-tested here.
-- Recomputing them on click instead would mean duplicating the layout, and two
-- copies of a layout drift apart the first time one is edited.

-- ---- selecting text in the transcript --------------------------------------
--
-- The panel could not be selected from at all: a transcript you cannot copy an
-- error message out of is a transcript you end up retyping.
--
-- A position is (entry index, row within that entry, column), not a pixel or a
-- screen row. Screen rows move when the view scrolls or the window resizes, and
-- a selection anchored to one would slide off the text it was made on. Columns
-- are display cells, the same unit the layout wraps in, so a CJK character
-- counts as the two it occupies.
--
-- draw() records the rectangle of every row it puts on screen; hit-testing and
-- highlighting both read that, so what you can select is exactly what you can
-- see, and neither can drift from the layout.

local function pos_le(a, b)
  if a.e ~= b.e then return a.e < b.e end
  if a.r ~= b.r then return a.r < b.r end
  return a.c <= b.c
end

-- The row under a point, and the column within it.
function AgentView:pos_at(x, y)
  local best, best_dy
  for _, r in ipairs(self.rows_drawn or {}) do
    local dy = (y < r.y) and (r.y - y) or ((y > r.y + r.h) and (y - r.y - r.h) or 0)
    if not best_dy or dy < best_dy then best, best_dy = r, dy end
  end
  if not best then return nil end
  local col = math.floor((x - best.x) / self.char_w + 0.5)
  if col < 0 then col = 0 end
  if col > best.cells then col = best.cells end
  if best.text then local _,used=sys.cell_take(best.text,col);col=used end
  return { e = best.e, r = best.r, c = col }
end

-- Soft-wrap the composer's logical lines into visual rows for drawing. Each row
-- is { i = logical line index, byte0 = 1-based byte offset of the slice within
-- that line, text = the slice }, wrapped to `cols` display columns (the composer
-- is monospace). A long line therefore fills several rows instead of running off
-- the right edge, and byte0 lets the caret, selection and mouse hit-test map a
-- visual row back to a logical (line, byte) position.
function AgentView:composer_visual_rows(cols)
  local rows = {}
  for i, line in ipairs(self.lines) do
    local rest, byte0 = line, 1
    while true do
      local head, tail = split(rest, cols)
      if head == "" and tail ~= "" then head=first_char(rest);tail=rest:sub(#head+1) end
      -- Break at a word boundary, not mid-word. Slices stay contiguous (the
      -- break goes AFTER the space), which is what byte0 and the caret mapping
      -- rely on. A word wider than the whole row still hard-splits.
      if tail ~= "" then
        if tail:sub(1, 1) == " " then
          -- The word ended exactly at the edge: let the spaces trail this row.
          local sp = tail:match("^ +")
          head, tail = head .. sp, tail:sub(#sp + 1)
        else
          local last = head:match(".*() ")
          if last and last > 1 then
            head, tail = rest:sub(1, last), rest:sub(last + 1)
          end
        end
      end
      rows[#rows + 1] = { i = i, byte0 = byte0, text = head }
      if tail == "" then break end
      byte0 = byte0 + #head
      rest = tail
    end
  end
  if #rows == 0 then rows[1] = { i = 1, byte0 = 1, text = "" } end
  return rows
end

-- The composer position under a point: which line, and the byte offset that
-- the display column corresponds to. Columns are cells and self.cx is a byte
-- index, so the conversion goes through the same cell-splitting the layout
-- uses rather than assuming one byte per column. Rows carry byte0 (the slice's
-- start within its logical line) so a click on a wrapped row lands correctly.
function AgentView:composer_pos_at(x, y)
  local rows = self.composer_rows
  if not rows or #rows == 0 then return nil end
  local best, best_dy
  for _, r in ipairs(rows) do
    local dy = (y < r.y) and (r.y - y) or ((y > r.y + r.h) and (y - r.y - r.h) or 0)
    if not best_dy or dy < best_dy then best, best_dy = r, dy end
  end
  if not best then return nil end
  local cells = math.floor((x - best.x) / self.char_w + 0.5)
  if cells < 0 then cells = 0 end
  local head = (split(best.line, cells))
  return best.i, (best.byte0 or 1) + #head
end

-- Is this point inside the composer box at all?
function AgentView:in_composer(x, y)
  local rows = self.composer_rows
  if not rows or #rows == 0 then return false end
  local first, last = rows[1], rows[#rows]
  return y >= first.y - self.char_w and y <= last.y + last.h + self.char_w
end

function AgentView:clear_selection()
  if self.sel then self.sel = nil; core.redraw = true end
end

-- The selected text, in reading order.
function AgentView:selected_text()
  if not self.sel or not self.sel.b then return nil end
  local a, b = self.sel.a, self.sel.b
  if not pos_le(a, b) then a, b = b, a end
  local parts = {}
  for ei = a.e, b.e do
    local e = self.entries[ei]
    if e then
      local rows = e._layout and e._layout.rows
      if rows then
        local r1 = (ei == a.e) and a.r or 1
        local r2 = (ei == b.e) and b.r or #rows
        for ri = r1, math.min(r2, #rows) do
          local text = row_text(rows[ri])
          local from = (ei == a.e and ri == a.r) and a.c or 0
          local to = (ei == b.e and ri == b.r) and b.c or nil
          parts[#parts + 1] = cell_slice(text, from, to)
        end
      end
    end
  end
  return table.concat(parts, "\n")
end

function AgentView:on_mouse_moved(x, y, dx, dy)
  AgentView.super.on_mouse_moved(self, x, y, dx, dy)
  local was = self.hover_id
  self.mouse = { x = x, y = y }
  local item = widgets.hit(self.hits, x, y)
  self.hover_id = item and item.label or nil
  if self.hover_id ~= was then core.redraw = true end
  self.cursor = item and "arrow" or "ibeam"
  if self.selecting then
    local p = self:pos_at(x, y)
    if p then self.sel.b = p; core.redraw = true end
  elseif self.composer_selecting then
    local cy, cx = self:composer_pos_at(x, y)
    if cy then self.cy, self.cx = cy, cx; core.redraw = true end
  end
end

function AgentView:on_mouse_pressed(button, x, y, clicks)
  if AgentView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local item = widgets.hit(self.hits, x, y)
  -- A click anywhere but the find bar hands the keyboard back to the composer;
  -- the bar stays open, so F3 still steps through the matches.
  if self.find and self.find.editing
     and not (item and type(item.label) == "string" and item.label:find("^find:")) then
    self.find.editing = false
  end
  if not (item and type(item.label) == "string" and item.label:find("^server:")) then serverasks.blur(self) end
  if item then
    core.set_active_view(self)
    if item.action then item.action() elseif item.command then
      command.perform(item.command)
    end
    return true
  end
  core.set_active_view(self)

  -- The composer is checked first: its rows overlap the region the transcript
  -- hit-test would otherwise claim, and a click in the box means the box.
  if self:in_composer(x, y) then
    self:set_edit_mode("insert")      -- clicking into the draft is editing it
    local cy, cx = self:composer_pos_at(x, y)
    if cy then
      self:clear_selection()          -- one selection at a time
      if clicks and clicks >= 2 then
        -- Word, which is the unit for editing a draft, rather than the whole
        -- row the transcript uses for copying one out.
        local line = self.lines[cy] or ""
        local from, to = cx, cx
        while from > 1 and line:sub(from - 1, from - 1):match("[%w_]") do
          from = from - 1
        end
        while to <= #line and line:sub(to, to):match("[%w_]") do to = to + 1 end
        self.sel_anchor = { cy = cy, cx = from }
        self.cy, self.cx = cy, to
        self.composer_selecting = false
      else
        self.sel_anchor = { cy = cy, cx = cx }
        self.cy, self.cx = cy, cx
        self.composer_selecting = true
      end
      core.redraw = true
    end
    return true
  end

  local p = self:pos_at(x, y)
  if p then
    self.sel_anchor = nil   -- selecting the transcript drops the composer's
    if clicks and clicks >= 2 then
      -- Double click takes the whole row, which is the unit people want out of
      -- a transcript far more often than a word: a path, a command, an error.
      local e = self.entries[p.e]
      local rows = e and e._layout and e._layout.rows
      local cells = rows and rows[p.r] and cell_len(row_text(rows[p.r])) or 0
      self.sel = { a = { e = p.e, r = p.r, c = 0 },
                   b = { e = p.e, r = p.r, c = cells } }
      self.selecting = false
    else
      self.sel = { a = p, b = p }
      self.selecting = true
    end
    core.redraw = true
  else
    self:clear_selection()
  end
  return true
end

function AgentView:on_mouse_released(button, x, y)
  AgentView.super.on_mouse_released(self, button, x, y)
  self.selecting = false
  self.composer_selecting = false
  -- A drag that went nowhere is a click, and a click should not leave an empty
  -- selection behind for copy to find.
  local a = self.sel_anchor
  if a and a.cy == self.cy and a.cx == self.cx then self.sel_anchor = nil end
end

function AgentView:get_scrollable_size()
  return self.content_height or self.size.y
end

-- ---------------------------------------------------------------------------
-- Find in the transcript (BSTUD-91)
-- ---------------------------------------------------------------------------
--
-- Matches are found in the laid-out rows, not in the raw entry text, because a
-- row is what is drawn and what scrolling moves: a match knows its entry, its
-- row and its cell span, so highlighting it and scrolling to it use the same
-- coordinates the draw pass records. Case-insensitive, plain text (a chat is
-- searched for words, not patterns). lower() only touches ASCII bytes, so the
-- byte offsets it returns are offsets into the drawn text.

-- The rows `e` draws, as plain strings, in the order drawn.
function AgentView:entry_row_texts(e, cols)
  local out = {}
  if e.role == "diff" and e.diff then
    out[1] = difflib.summary(e.diff, e.path or "")
    for _, row in ipairs(e.diff.hunk) do out[#out + 1] = row[1] .. " " .. row[2] end
  else
    for _, row in ipairs(self:layout(e, cols)) do out[#out + 1] = row_text(row) end
  end
  return out
end

-- Every match of the current query, oldest first: { e=, r=, c0=, c1= }.
-- Cached on what can change it: the query, the wrap width and the transcript
-- (its length and the size of the entry still streaming).
function AgentView:find_matches()
  local f = self.find
  if not f or f.query == "" then return {} end
  local cols = self.find_cols or 80   -- set by the first draw with the bar open
  local last = self.entries[#self.entries]
  local key = table.concat({ f.query, cols, #self.entries,
    last and #(last.text or "") or 0, last and #(last.output or "") or 0 }, "\0")
  if f.key == key then return f.matches end
  local needle = f.query:lower()
  local out = {}
  for ei, e in ipairs(self.entries) do
    for ri, text in ipairs(self:entry_row_texts(e, cols)) do
      local hay = text:lower()
      local from = 1
      while true do
        local s, t = hay:find(needle, from, true)
        if not s then break end
        out[#out + 1] = { e = ei, r = ri, c0 = cell_len(text:sub(1, s - 1)), c1 = cell_len(text:sub(1, t)) }
        from = t + 1
      end
    end
  end
  f.key, f.matches = key, out
  if f.i and f.i > #out then f.i = #out > 0 and #out or nil end
  return out
end

function AgentView:find_open()
  self.find = self.find or { query = "", matches = {} }
  self.find.open = true
  self.find.editing = true
  core.redraw = true
end

-- The find field has the keyboard.
function AgentView:finding()
  return self.find ~= nil and self.find.open and self.find.editing or false
end

function AgentView:find_close()
  if self.find then self.find.open = false; self.find.editing = false end
  core.redraw = true
end

-- Put match i on screen, a third of the way down the transcript band so the
-- lines before it give it context.
function AgentView:find_show(i)
  local m = self:find_matches()[i]
  if not m then return end
  self.find.i = i
  local e = self.entries[m.e]
  if e and e.content_y then
    local lh = self.find_lh or 0
    local band = self.find_band or self.size.y
    self.scroll.to.y = math.max(0, e.content_y + (m.r - 1) * lh - band / 3)
    self.scroll_to_end = false
  end
  core.redraw = true
end

-- Next (dir 1) or previous (dir -1) match, wrapping. With no current match it
-- starts from what is on screen, so the first Enter lands near the reader
-- rather than at the top of a long session.
function AgentView:find_step(dir)
  local ms = self:find_matches()
  if #ms == 0 then return false end
  local f = self.find
  local i
  if f.i then
    i = (f.i - 1 + dir) % #ms + 1
  else
    local at = self.scroll.to.y
    local lh = self.find_lh or 0
    local function y_of(m)
      local e = self.entries[m.e]
      return (e and e.content_y or 0) + (m.r - 1) * lh
    end
    if dir > 0 then
      i = 1
      for k, m in ipairs(ms) do if y_of(m) >= at then i = k; break end end
    else
      i = #ms
      for k = #ms, 1, -1 do if y_of(ms[k]) < at then i = k; break end end
    end
  end
  self:find_show(i)
  return true
end

function AgentView:find_set_query(q)
  self.find.query = q
  self.find.i = nil
  self.find.key = nil
  -- Incremental: each keystroke shows the first match from where the reader is.
  if q ~= "" then self:find_step(1) end
  core.redraw = true
end

-- Keys while the find field has focus. true: claimed. false: the key may be
-- text, which arrives through on_text_input; claiming it would stop that.
function AgentView:find_key(key)
  local f = self.find
  if key == "escape" then self:find_close(); return true end
  if key == "return" or key == "keypad enter" or key == "f3" or key == "down" then self:find_step(1); return true end
  if key == "shift+return" or key == "shift+keypad enter" or key == "shift+f3" or key == "up" then self:find_step(-1); return true end
  if key == "backspace" then
    -- drop one whole UTF-8 character, not a byte
    self:find_set_query((f.query:gsub("[\0-\x7F\xC2-\xFD][\x80-\xBF]*$", "")))
    return true
  end
  -- Nothing else reaches the composer draft underneath, whichever answer.
  return key:match("^ctrl%+") ~= nil or key:match("^cmd%+") ~= nil
end

-- The find bar: a band under the toolbar with the field, the count and the
-- controls. Returns its height.
function AgentView:draw_find_bar(top, font, lh)
  local f = self.find
  local pad, vpad = style.padding.x, style.padding.y
  local h = lh + vpad * 2
  renderer.draw_rect(self.position.x, top, self.size.x, h, style.background2)
  renderer.draw_rect(self.position.x, top + h - 1, self.size.x, 1, style.divider)
  local ms = self:find_matches()
  local count = (f.query == "" and "") or (#ms == 0 and "no matches")
    or string.format("%d of %d", f.i or 0, #ms)
  local x = self.position.x + pad
  local label = "Find: "
  x = common.draw_grid(font, style.dim, label, "left", x, top + vpad, 0, lh)
  x = common.draw_grid(font, (f.query ~= "" and #ms == 0) and (style.error or style.text) or style.text,
    f.query, "left", x, top + vpad, 0, lh)
  if f.editing then
    renderer.draw_rect(x, top + vpad, math.max(1, style.caret_width or 2), lh, style.caret or style.text)
  end
  local items = {
    { label = "\u{2191}", action = function() self:find_step(-1) end },
    { label = "\u{2193}", action = function() self:find_step(1) end },
    { label = "\u{00D7}", action = function() self:find_close() end },
  }
  local bw = 0
  for _, it in ipairs(items) do bw = bw + widgets.width(font, it.label) + pad / 2 end
  local cx = self.position.x + self.size.x - pad - bw
  common.draw_grid(font, style.dim, count, "left", cx - font:get_grid_width(count) - pad, top + vpad, 0, lh)
  for _, it in ipairs(items) do
    local iw = widgets.width(font, it.label)
    local rect = { x = cx, y = top + vpad, w = iw, h = lh }
    local hit = widgets.button(font, it.label, cx, top + (h - widgets.height(font)) / 2,
      { w = iw, hover = self.mouse and widgets.inside(rect, self.mouse.x, self.mouse.y) })
    hit.item = { label = "find:" .. it.label, action = it.action }
    self.hits[#self.hits + 1] = hit
    cx = cx + iw + pad / 2
  end
  -- the field itself: a click puts the focus back in it
  self.hits[#self.hits + 1] = { x = self.position.x, y = top, w = cx - self.position.x, h = h,
    item = { label = "find:field", action = function() f.editing = true; core.redraw = true end } }
  return h
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------
--
-- The shape is a chat application's, not an editor's: a toolbar of the things
-- you can do, a centred column of conversation, and a composer at the bottom
-- with its controls inside it. The column is capped because a chat line
-- stretched across a 2000px monitor is hard to read -- the limit is
-- the same reason a newspaper has columns, not a stylistic tic.

local COLUMN_COLS = 96   -- widest the conversation column gets, in characters

-- One memory call: extend the summary line if it is the latest entry, else
-- start one. "saved 2 notes, looked up 1".
function AgentView:note_memory(name)
  local last = self.entries[#self.entries]
  local m = last and last.memory
  if not m then
    m = {}
    last = self:push("tool", "")
    last.memory = m
  end
  m[name] = (m[name] or 0) + 1
  local parts = {}
  for _, verb in ipairs({ "remember", "recall", "forget" }) do
    local n = m[verb]
    if n then
      parts[#parts + 1] = MEMORY_VERB[verb] .. " " .. n .. (n == 1 and " note" or " notes")
    end
  end
  last.text = "memory: " .. table.concat(parts, ", ")
  last._layout, last._inc = nil, nil
  core.redraw = true
end

-- Read one reply aloud, or stop it if it is the one already speaking.
function AgentView:read_aloud(e)
  local spk = speak_mod()
  if not spk then return end
  if spk.speaking() == e then spk.stop()
  else spk.speak(e.text or "", nil, e) end
  core.redraw = true
end

-- At the end of a turn, close the reading the turn opened: what is still
-- held back (the last sentence, text after a closed fence) is spoken too.
function AgentView:auto_read()
  local spk, token = speak_mod(), self.read_token
  self.read_token = nil
  if spk and token then spk.stream_end(token) end
end

-- The action row under a finished reply: Read aloud / Stop, and Copy.
function AgentView:draw_reply_actions(e, x, y, font)
  local spk = speak_mod()
  local pad = style.padding.x
  local bx = x
  local function button(label, tone, action, key)
    local bw = font:get_grid_width(label) + pad
    local hov = self.mouse and widgets.inside({ x = bx, y = y, w = bw, h = font:get_height() * config.line_height },
      self.mouse.x, self.mouse.y)
    local rct = widgets.button(font, label, bx, y, { w = bw, hover = hov, tone = tone or style.dim })
    rct.item = { label = key, action = action }
    self.hits[#self.hits + 1] = rct
    bx = bx + bw + pad / 2
  end
  if spk then
    local mine = spk.speaking() == e
    button(mine and "\u{1F507} Stop" or "\u{1F50A} Read aloud", mine and (style.warn or style.accent) or nil,
      function() self:read_aloud(e) end, "reply-read")
  end
  local copied = self.copied_reply == e
  button(copied and "Copied" or "Copy", nil, function()
    system.set_clipboard(e.text or "")
    self.copied_reply = e
    core.redraw = true
  end, "reply-copy")
  if e.choices and not self.busy then
    common.draw_text(font, style.dim, "click an option above, or type your own answer",
      "left", bx + pad / 2, y, self.size.x, widgets.height(font))
  end
end

function AgentView:toolbar_items()
  local busy = self.busy
  local studio = core.studio
  -- Legacy keeps the long strip that used to be the only way to reach those
  -- surfaces; the shell (studio.legacy nil) falls through to the full toolbar
  -- below, prefixed with its sidebar toggle.
  if studio and studio.legacy then
    local sidebar = studio.sidebar
    return {
      { label = (sidebar and sidebar.visible) and "<" or ">",
        command = "studio:toggle-sidebar" },
      { label = "New chat", command = "agent:new-session" },
      { label = "Chats",    command = "agent:resume-session" },
      { label = "Automations", command = "agent:run-recipe" },
      { label = "Files",    command = "studio:toggle-files" },
      { label = "Open",     command = "studio:open-folder" },
      { label = "Tools",    command = "agent:show-tools" },
      { label = "MCP",      command = "agent:list-mcp-servers" },
      { label = "Settings", command = "agent:settings" },
      { label = busy and "Stop" or "Compact",
        command = busy and "agent:cancel" or "agent:compact-now",
        tone = busy and (style.warn or style.accent) or nil },
    }
  end
  local sidebar = studio and studio.sidebar
  local items = {}
  if sidebar then
    items[#items + 1] = { label = sidebar.visible and "<" or ">",
      command = "studio:toggle-sidebar" }
  end
  -- The shell already has a menu bar and a sidebar; this row repeated both
  -- (nine buttons, four of them also in the sidebar), so it said everything
  -- and nothing stood out. It keeps what a conversation needs within reach:
  -- start one, find one, the files, and Stop. Automations, Open, Tools, MCP and
  -- Settings are in the menus (shell/registry.lua) and the sidebar.
  --
  -- New chat only while the rail is hidden: the rail's "+ New" is the same
  -- command, and two equal buttons for one act on one screen made the row read
  -- as a list of everything rather than of what matters (docs/ux-review.md 2.2).
  -- Hide the rail and this becomes the only visible way in, so it comes back.
  local rest = {}
  if not (sidebar and sidebar.visible) then
    rest[#rest + 1] = { label = "New chat", command = "agent:new-session" }
  end
  for _, it in ipairs({
    { label = "Chats",    command = "agent:resume-session" },
    { label = "Files",    command = "studio:toggle-files" },
    { label = busy and "Stop" or "Compact",
      command = busy and "agent:cancel" or "agent:compact-now",
      tone = busy and (style.warn or style.accent) or nil },
  }) do rest[#rest + 1] = it end
  for i = 1, #rest do items[#items + 1] = rest[i] end
  return items
end

-- The role this chat runs as (lua/roles.lua, BTEAM-76), beside its model: it
-- bounds the tools the next turn is offered.
function AgentView:role_item()
  local role = bog and bog.session and bog.session.role
  return { label = role and ("Role: " .. role) or "No role", command = "agent:set-role",
    tone = role and style.accent or nil, dim = not role }
end

function AgentView:composer_items()
  local items = self:attachment_items()
  for _, it in ipairs({
    { label = "@ file",   command = "agent:attach-file" },
    { label = self:mode_label(), command = "agent:set-mode",
      tone = (self.mode == "auto") and (style.warn or style.accent) or nil },
    { label = self:model(), command = "agent:set-model", dim = true },
    self:role_item(),
  }) do items[#items + 1] = it end
  -- Read aloud: on, every finished reply is spoken (per project, the same
  -- setting as /speak on). While something is being read the pill becomes
  -- Stop, so silencing it is one click wherever the reply scrolled to.
  local spk = speak_mod()
  if spk then
    local speaking = spk.speaking()
    if speaking then
      items[#items + 1] = { label = "\u{1F507} Stop reading", command = "agent:speak-stop",
        tone = style.warn or style.accent }
    elseif not self.talk then
      local on = spk.settings().enabled
      items[#items + 1] = { label = on and "\u{1F50A} Read aloud: on" or "\u{1F508} Read aloud: off",
        command = "agent:speak-toggle", tone = on and style.accent or nil, dim = not on }
    end
  end
  -- The mic appears only when this binary was built with voice; otherwise the
  -- affordance would toggle nothing. Recording state reads red.
  if voice and voice.built and voice.built() then
    items[#items + 1] = require("core.talk").item(self)
  end
  if voice and voice.built and voice.built() and not self.talk then
    local on = self:voice_listening()
    items[#items + 1] = {
      -- "Dictate", not "speak": Read aloud sits beside it, and two buttons
      -- both reading as "speak" left it a coin-toss which one talks.
      label = on and "\u{25CF} rec" or (self.ptt and "\u{1F3A4} Hold space" or "\u{1F3A4} Dictate"),
      command = "agent:voice-toggle",
      tone = on and (style.warn or style.accent) or nil,
    }
  end
  return items
end

-- What the agent is doing, while it is doing it.
--
-- The panel showed a word in the Send button and nothing else, so a turn that
-- thought for thirty seconds was indistinguishable from a turn that had died.
-- The bar is indeterminate on purpose: nothing here knows how long a model
-- will take, and a progress bar that invents a percentage is worse than none
-- -- it makes a promise the program cannot keep. A moving segment says "still
-- working" and claims nothing else.
--
-- Drawn rather than spun from characters because the bundled fonts have no
-- spinner glyphs, and this renderer draws rectangles well.
function AgentView:draw_working(x, y, w, font)
  local lh = font:get_height() * config.line_height
  local elapsed = self.busy_since and (system.get_time() - self.busy_since) or 0

  local what = self.status or "working"
  if self.pending then what = "waiting for you to approve " .. (self.pending.server_ask
    and "a model call for " .. self.pending.server or self.pending.name)
  elseif self.server_form then what = "waiting for your answer to " .. self.server_form.server
  elseif self.tool_running then what = "running " .. self.tool_running end

  local label = string.format("%s  %.0fs", what, elapsed)
  common.draw_grid(font, style.dim, label, "left", x, y, w, lh)

  -- The track, and a segment sliding along it. Two seconds a lap: fast enough
  -- to read as alive, slow enough not to nag.
  local track_y = y + lh
  local h = math.max(2, SCALE * 2)
  renderer.draw_rect(x, track_y, w, h, style.background2)
  if not self.pending then
    local period = 2.0
    local t = (system.get_time() % period) / period
    local seg = w * 0.18
    -- Ease at the ends so it looks like motion rather than a jump.
    local travel = (w + seg) * t - seg
    local sx = math.max(x, x + travel)
    local sw = math.min(x + w, x + travel + seg) - sx
    if sw > 0 then
      renderer.draw_rect(sx, track_y, sw, h, style.accent)
    end
  else
    -- Nothing is moving while it waits for a person; a bar that kept sliding
    -- would say the opposite.
    renderer.draw_rect(x, track_y, w, h, style.warn or style.accent)
  end
  return lh + h + style.padding.y
end

-- ---------------------------------------------------------------------------
-- Making a parked turn impossible to miss
-- ---------------------------------------------------------------------------
--
-- The approval bar below is only seen by someone looking at this panel. A turn
-- that asks while the panel is on another workspace, behind a tab, or in a
-- window behind another app just sits there -- which, from the chair, is
-- indistinguishable from "the model never answered". So an ask is announced
-- everywhere that does not steal the keyboard: the window title, the status
-- bar, and -- when the window is not focused -- the dock and a notification.
-- It deliberately does NOT move focus: with focus here, a "y" typed into a
-- file would approve the call.

-- What the call is about, in one short line.
local function ask_summary(rec)
  if rec.server_ask then return (sys.cell_take((rec.summary:gsub("%s+", " ")), 80)) end
  local input = rec.input or {}
  local what = input.command or input.path or input.url or input.name or ""
  what = tostring(what):gsub("%s+", " ")
  if #what > 80 then what = what:sub(1, 77) .. "..." end
  return (rec.name or "tool") .. (what ~= "" and (": " .. what) or "")
end

-- The OS notification goes through the shared notifier (lua/notifier.lua):
-- the same sinks, argv-only spawning and BOGGART_NOTIFY=off as the server's
-- needs-you notifications.
local function notify(title, body)
  pcall(function() require("notifier").notify(title, body) end)
end

function AgentView:announce_pending(rec)
  local summary = ask_summary(rec)
  self.announced = true
  core.redraw = true -- the title says "Needs approval" (core/titlestatus.lua)
  if core.status_view and core.status_view.show_message then
    local visible = core.root_view and core.root_view.root_node
      and core.root_view.root_node:get_node_for_view(self)
      and self.visible ~= false
    core.status_view:show_message("!", style.warn or style.accent,
      (rec.form and "" or "agent is waiting for approval -- ") .. summary
      .. (visible and "" or "  (ctrl+shift+a to open the agent panel)"))
  end
  if not system.window_has_focus() then
    if system.request_attention then pcall(system.request_attention) end
    notify(rec.form and "boggart is waiting for an answer" or "boggart is waiting for approval", summary)
  end
end

function AgentView:clear_announce()
  if not self.announced then return end
  self.announced = nil
  core.redraw = true
end

-- The approval bar. The one piece of the UI that must be read rather than
-- glanced at, so its buttons are buttons: clicking Approve should not require
-- knowing that "a" means approve.
function AgentView:draw_pending(x, y, w, font)
  local p = self.pending
  local lh = font:get_height() * config.line_height
  local pad = style.padding.y
  local bh = widgets.height(font)
  local h = lh + bh + pad * 3

  renderer.draw_rect(self.position.x, y, self.size.x, h, style.selection)
  renderer.draw_rect(self.position.x, y, math.max(2, style.padding.x / 3), h,
    style.warn or style.accent)

  -- Truncated from the left, keeping the tail. This is a security question --
  -- "apply what, to which file?" -- and the answer lives at the end of a path,
  -- so a long one used to run off the right edge of the panel and hide exactly
  -- the filename you were being asked to approve.
  local verb = p.server_ask and "" or (p.name == "bash" and "run: " or "apply: ")
  local body = p.summary or p.name
  local room = math.floor(w / font:get_grid_width("0")) - #verb
  if room > 4 and cols_of(body) > room then
    -- a server's question starts with which server it is
    body = p.server_ask and (sys.cell_take(body, room - 3)) .. "..."
      or "..." .. cdrop(body, cols_of(body) - (room - 3))
  end
  common.draw_grid(font, style.accent, verb .. body, "left", x, y + pad, w, lh)

  local items = {
    { label = "Approve", action = function() self:decide("approve") end },
    { label = "Reject",  action = function() self:decide("reject") end },
    { label = "Always allow", action = function() self:decide("always") end },
  }
  if p.server_ask then items[3] = nil end
  local hits = widgets.row(font, items, x, y + pad * 2 + lh, self.mouse)
  if p.server_ask then
    local last = hits[#hits]
    common.draw_grid(font, style.dim, p.keys and "y approves, n rejects"
      or serverasks.KEY .. " to answer from the keyboard", "left", last.x + last.w + style.padding.x, last.y, w, last.h)
  end
  for _, hit in ipairs(hits) do self.hits[#self.hits + 1] = hit end
  return h
end

-- The choose menu. Where the approval bar above is a yes/no on something about
-- to happen, this is a fork the model handed back to you mid-turn, so it reads
-- as a card in the conversation column rather than a bar: the prompt, then one
-- clickable row per option with its letter in accent, and -- when free input is
-- allowed -- a hint that the composer below will carry a typed answer. Answering
-- is choose.decide(rec, ...); lua/choose.lua clears bog.choice and resumes the
-- parked turn itself, so nothing here executes the outcome. Drawn inside the
-- transcript's clip band (the caller's push_clip_rect), so it wraps, clips and
-- scrolls like every other entry. Returns the height it consumed.
function AgentView:draw_choice(rec, x, y, w, cols, font, visible)
  local lh = font:get_height() * config.line_height
  local voff = (lh - font:get_height()) / 2
  local pad = style.padding.x
  local vpad = style.padding.y

  -- Measured up front: the card gets one background band the height of all its
  -- rows, so the rect needs the total before any row is drawn. Labels can wrap,
  -- so an option is however many rows wrap_tokens gives it, not always one.
  local prompt_rows = wrap_tokens(inline(rec.prompt or "Choose:", style.accent), cols)
  local opt_rows = {}
  for _, o in ipairs(rec.options) do
    opt_rows[#opt_rows + 1] = wrap_tokens(
      inline(o.label, style.text), cols,
      { style.accent, o.key .. ") " })
  end
  local nrows = #prompt_rows
  for _, rs in ipairs(opt_rows) do nrows = nrows + #rs end
  if rec.allow_input then nrows = nrows + 1 end
  local h = nrows * lh + vpad * 2

  -- The card: a tinted fill so it lifts out of the transcript, and a rule down
  -- the left edge -- the approval bar's "this one is yours" signal, in accent
  -- rather than warn because a choice is a fork, not a hazard.
  renderer.draw_rect(x - pad / 2, y, w + pad, h, style.background2)
  renderer.draw_rect(x - pad / 2, y, math.max(2, pad / 3), h, style.accent)

  local ty = y + vpad
  local function draw_row(row)
    local tx = x
    for _, t in ipairs(row) do
      tx = renderer.draw_grid(font, t[2], tx, ty + voff, t[1])
    end
    ty = ty + lh
  end

  for _, row in ipairs(prompt_rows) do draw_row(row) end

  for i, rs in ipairs(opt_rows) do
    local oy, oh = ty, #rs * lh
    -- Only a row actually on screen is a hover/hit target. The card is clipped
    -- to the band, but a hit rect is not: one left below the fold would sit over
    -- the composer and steal that click. (The code-block copy button hedges the
    -- same way -- register the hit only when the row is visible.)
    local shown = visible(oy)
    if shown and self.mouse and self.mouse.x and widgets.inside(
        { x = x - pad / 2, y = oy, w = w + pad, h = oh }, self.mouse.x, self.mouse.y) then
      renderer.draw_rect(x - pad / 2, oy, w + pad, oh, style.line_highlight)
    end
    for _, row in ipairs(rs) do draw_row(row) end
    if shown then
      self.hits[#self.hits + 1] = {
        x = x - pad / 2, y = oy, w = w + pad, h = oh,
        item = { label = "choose-" .. i, action = function()
          choose.decide(rec, { index = i })
          core.redraw = true
        end },
      }
    end
  end

  if rec.allow_input then
    common.draw_grid(font, style.dim,
      "(click one, press its letter, or type your own answer below)",
      "left", x, ty, w, lh)
  end

  return h
end

function AgentView:draw()
  self.hits = {}
  if self.docked and self.size.x < 20 then return end
  self:draw_background(style.background)
  local font = style.code_font
  local lh = font:get_height() * config.line_height
  local pad = style.padding.x
  local vpad = style.padding.y
  local charw = font:get_grid_width("0")

  -- The composer wraps to this many monospace columns. Computed up front so the
  -- box height (input_lines, below) and the draw loop share ONE wrapped layout:
  -- a long line fills several visual rows instead of overflowing the right edge.
  local cols = math.max(20, math.min(COLUMN_COLS,
    math.floor((self.size.x - pad * 4) / charw)))
  local vis_rows = self:composer_visual_rows(cols)

  -- ---- toolbar ------------------------------------------------------------
  local bh = widgets.height(font)
  local top = self.position.y
  local toolbar_h = bh + vpad * 2
  renderer.draw_rect(self.position.x, top, self.size.x, toolbar_h, style.background2)
  renderer.draw_rect(self.position.x, top + toolbar_h - 1, self.size.x, 1, style.divider)
  for _, hit in ipairs(widgets.row(font, self:toolbar_items(),
      self.position.x + pad, top + vpad, self.mouse)) do
    self.hits[#self.hits + 1] = hit
  end

  -- ---- composer -----------------------------------------------------------
  local input_lines = math.min(math.max(#vis_rows, 1), 8)
  -- Controls wrap onto a second row when the pickers and Send cannot share
  -- one. Height has to be reserved up front: body_bottom is derived from it,
  -- and a wrap that grew after the transcript was clipped would draw the
  -- extra row over the last message.
  local send_label = (self.busy and not (bog and bog.choice))
    and (self.status or "working") or "Send"
  local send_w = widgets.width(font, send_label)
  local gap = style.padding.x * widgets.GAP
  local col_w = math.max(20, math.min(COLUMN_COLS,
    math.floor((self.size.x - pad * 4) / charw))) * charw
  local one_row_w, wrap_rows, row_w = 0, 1, 0
  for _, it in ipairs(self:composer_items()) do
    local iw = widgets.width(font, it.label)
    one_row_w = one_row_w + iw + gap
    if row_w > 0 and row_w + iw > col_w then
      wrap_rows = wrap_rows + 1
      row_w = 0
    end
    row_w = row_w + iw + gap
  end
  local controls_wrap = one_row_w + send_w > col_w
  -- One shared row when everything fits; otherwise pickers wrap and Send
  -- sits on a row of its own so the two never share pixels.
  local control_rows = controls_wrap and (wrap_rows + 1) or 1
  -- Attachments preview above the draft (BSTUD-99): what will go with the
  -- prompt, seen before it is sent rather than named by a chip alone.
  local preview_h = (#(self.attachments or {}) > 0) and (lh * AgentView.PREVIEW_ROWS + vpad) or 0
  local composer_h = lh * input_lines + vpad * 4 + preview_h
    + control_rows * bh + (control_rows - 1) * gap
  local pending_h = self.pending
    and (lh + widgets.height(font) + vpad * 3) or 0
  -- The find bar, when open, is a band of its own under the toolbar; the
  -- transcript starts below it and the scroll arithmetic counts it like the
  -- toolbar (BSTUD-91).
  local find_h = 0
  if self.find and self.find.open then
    self.find_cols = cols
    self.find_lh = lh
    find_h = self:draw_find_bar(top + toolbar_h, font, lh)
  end
  local body_top = top + toolbar_h + find_h
  local body_bottom = self.position.y + self.size.y - composer_h - pending_h

  -- ---- the conversation column -------------------------------------------
  -- (`cols` was computed up front, above, so the composer wrap and the column
  -- share one width.)
  local colw = cols * charw
  local x = self.position.x + math.max(pad, (self.size.x - colw) / 2)
  local w = colw
  local voff = (lh - font:get_height()) / 2

  local y = body_top + vpad - self.scroll.y

  local function visible(yy) return yy + lh > body_top and yy < body_bottom end

  -- The transcript is clipped to the band between the toolbar and the composer.
  -- Without this a row straddling either edge is drawn whole -- half of it over
  -- the toolbar's buttons, or sliced through the middle where the composer's
  -- fill happens to end.
  core.push_clip_rect(self.position.x, body_top, self.size.x,
    math.max(0, body_bottom - body_top))

  -- Selection bounds, ordered once per frame rather than per row.
  local sel_lo, sel_hi
  if self.sel and self.sel.b then
    sel_lo, sel_hi = self.sel.a, self.sel.b
    if not pos_le(sel_lo, sel_hi) then sel_lo, sel_hi = sel_hi, sel_lo end
  end
  self.rows_drawn = {}
  self.images_drawn = {}
  self.char_w = charw

  -- Find hits by (entry, row), so each drawn row looks up only its own.
  local find_at, find_cur = nil, nil
  if self.find and self.find.open and self.find.query ~= "" then
    find_at = {}
    local ms = self:find_matches()
    for k, m in ipairs(ms) do
      local key = m.e * 65536 + m.r
      local list = find_at[key] or {}
      find_at[key] = list
      list[#list + 1] = m
      if k == self.find.i then find_cur = m end
    end
  end
  local acc = style.accent
  local find_col = { acc[1], acc[2], acc[3], 70 }
  local find_cur_col = { acc[1], acc[2], acc[3], 160 }
  local function draw_find_hits(ei, ri, rx, ry)
    local list = find_at and find_at[ei * 65536 + ri]
    if not list then return end
    for _, m in ipairs(list) do
      renderer.draw_rect(rx + m.c0 * charw, ry, math.max(1, (m.c1 - m.c0)) * charw, lh,
        m == find_cur and find_cur_col or find_col)
    end
  end

  for ei, e in ipairs(self.entries) do
    e.content_y = (y + self.scroll.y) - body_top
    if e.role == "diff" and e.diff then
      if visible(y) then
        draw_find_hits(ei, 1, x, y)
        common.draw_grid(font, style.dim, difflib.summary(e.diff, e.path or ""),
          "left", x, y, w, lh)
      end
      y = y + lh
      for hi, row in ipairs(e.diff.hunk) do
        local kind, text = row[1], row[2]
        local col = (kind == "+" and style.good) or (kind == "-" and style.error)
                    or style.dim
        if visible(y) then
          renderer.draw_rect(x - pad / 2, y, w + pad, lh, style.background2)
          draw_find_hits(ei, hi + 1, x, y)
          common.draw_grid(font, col or style.text, kind .. " " .. text,
            "left", x, y, w, lh)
        end
        y = y + lh
      end
    else
      local rows = self:layout(e, cols)

      -- Rows are a fixed height, so an entry that is entirely above or below
      -- the band can be stepped over in one addition. That is what keeps a
      -- thousand-turn transcript at frame rate: the per-frame cost follows what
      -- is on screen, not what is in the session. It also replaces a hard stop
      -- at 600 rows, which quietly dropped the rest of a long entry *and* left
      -- content_height too small to scroll to it.
      local eh = #rows * lh
      if y + eh < body_top or y > body_bottom then
        y = y + eh
      else
        -- A user turn is a bubble, sized to its own text and pushed to the
        -- right; everything the agent says is plain and full width. That
        -- asymmetry is what makes a transcript skimmable -- the eye finds
        -- "where did I last say something" by shape, without reading a word.
        local ex = x
        if e.role == "user" then
          local widest = 0
          for _, row in ipairs(rows) do
            local n = 0
            for _, t in ipairs(row) do n = n + cols_of(t[2]) end
            if row.image then n = math.ceil(row.img_w / charw) end
            widest = math.max(widest, n)
          end
          local bw = math.min(w, widest * charw + pad)
          ex = x + w - bw
          -- Drawn whenever any part of the bubble is in the band, not only
          -- when its first row is: a bubble scrolled halfway off the top used
          -- to lose its background entirely and read as an agent message.
          renderer.draw_rect(ex - pad / 2, y - vpad / 2, bw + pad,
            eh + vpad, style.selection)
        end

        local cmap = (e.choices and not self.busy) and choice_rows(rows, e.choices) or nil
        for ri, row in ipairs(rows) do
          -- A thumbnail spans img_rows rows; it is painted from its first row
          -- whenever any of them is in the band, so one scrolled half off the
          -- top is cut by the clip rect rather than vanishing.
          if row.image and y + row.img_rows * lh > body_top and y < body_bottom then
            local iy0 = y + 2
            renderer.draw_rect(ex - 1, iy0 - 1, row.img_w + 2, row.img_h + 2, style.divider)
            renderer.draw_image(row.image, ex, iy0, row.img_w, row.img_h)
            self.images_drawn[#self.images_drawn + 1] = { e = ei, ref = row.img_ref,
              x = ex, y = iy0, w = row.img_w, h = row.img_h }
          end
          if visible(y) then
            if row.code then
              renderer.draw_rect(x - pad / 2, y, w + pad, lh, style.background2)
            end
            local ck = cmap and cmap[ri]
            if ck then
              -- An option row is a button: a tinted band that brightens and
              -- gains the accent edge under the pointer; a click sends it.
              local rect = { x = x - pad / 2, y = y, w = w + pad, h = lh }
              local hov = self.mouse and widgets.inside(rect, self.mouse.x, self.mouse.y)
              renderer.draw_rect(rect.x, y, rect.w, lh, hov and style.line_highlight or style.background2)
              if hov then renderer.draw_rect(rect.x, y, math.max(2, pad / 3), lh, style.accent) end
              rect.item = { label = "reply-choice", action = function() self:pick_choice(e, ck) end }
              self.hits[#self.hits + 1] = rect
            end
            if row.copy_block then
              -- A copy affordance at the block's top-right: the fast path for
              -- lifting a snippet, brightening on hover, flips to "copied" after
              -- a click. Registered as a hit so on_mouse_pressed dispatches it.
              local label = (self.copied_block == row.copy_block) and "copied" or "copy"
              local bw = font:get_grid_width(label) + pad
              local bx = x + w - bw
              local hov = self.mouse and widgets.inside(
                { x = bx, y = y, w = bw, h = lh }, self.mouse.x, self.mouse.y)
              local rct = widgets.button(font, label, bx, y,
                { w = bw, hover = hov, tone = style.dim })
              rct.item = { label = "copy-code", action = function()
                system.set_clipboard(row.copy_block)
                self.copied_block = row.copy_block
                core.redraw = true
              end }
              self.hits[#self.hits + 1] = rct
            end
            if row.details_head then
              self.hits[#self.hits + 1] = {
                x = ex, y = y, w = w, h = lh,
                item = { label = "toggle-details", action = function()
                  e.collapsed = not e.collapsed
                  e._layout, e._inc = nil, nil
                  core.redraw = true
                end },
              }
            end
            if row.thinking_head then
              -- The whole header row toggles the thought open/closed.
              self.hits[#self.hits + 1] = {
                x = ex, y = y, w = w, h = lh,
                item = { label = "toggle-think", action = function()
                  e.collapsed = not e.collapsed
                  e._layout = nil
                  core.redraw = true
                end },
              }
            end
            -- What is on screen, in the coordinates selection works in.
            -- Recorded rather than recomputed, so hit-testing cannot disagree
            -- with the layout it is testing against.
            local rtext = row_text(row)
            local cells = cell_len(rtext)
            self.rows_drawn[#self.rows_drawn + 1] = {
              e = ei, r = ri, x = ex, y = y, h = lh, cells = cells, text = rtext,
            }
            if sel_lo then
              -- The part of this row inside the selection, as two columns.
              local from, to = 0, cells
              local before = (ei < sel_lo.e) or (ei == sel_lo.e and ri < sel_lo.r)
              local after = (ei > sel_hi.e) or (ei == sel_hi.e and ri > sel_hi.r)
              if not before and not after then
                if ei == sel_lo.e and ri == sel_lo.r then from = sel_lo.c end
                if ei == sel_hi.e and ri == sel_hi.r then to = sel_hi.c end
                if to > from then
                  renderer.draw_rect(ex + from * charw, y,
                    (to - from) * charw, lh, style.selection)
                end
              end
            end
            draw_find_hits(ei, ri, ex, y)
            if row.rule then
              renderer.draw_rect(ex, y + lh / 2, row.thin and (w / 3) or w,
                math.max(1, SCALE), style.divider)
            end
            local tx = ex
            for _, t in ipairs(row) do
              local nx = renderer.draw_grid(font, t[2], tx, y + voff, t[1])
              -- Faux-bold: the same glyphs a pixel to the right. Cheap, and the
              -- only way to show emphasis with one font cut.
              if t.bold then
                renderer.draw_grid(font, t[2], tx + math.max(1, SCALE * 0.5),
                  y + voff, t[1])
              end
              if t.link then
                renderer.draw_rect(tx, y + voff + font:get_height(),
                  nx - tx, math.max(1, SCALE), t[1])
              end
              tx = nx
            end
          end
          y = y + lh
        end
      end
      -- Per-reply actions under every finished answer, the way chat apps put
      -- them: read this reply aloud (or stop it), copy it. A row of its own so
      -- it never sits on top of the reply's text.
      if e.role == "assistant" and not e.open and (e.text or ""):find("%S") then
        y = y + lh * 0.3   -- a little air, so the row reads as the reply's own
        if visible(y) then self:draw_reply_actions(e, x, y, font) end
        y = y + lh
      end
    end
    y = y + lh * 0.4
  end

  -- The pending choose menu (lua/choose.lua parked the turn on it) draws here,
  -- inside the transcript band, right where the reply will resume -- so it
  -- clips and scrolls like every other entry. It clears itself once answered,
  -- so this simply stops drawing then; no bookkeeping beyond rendering it.
  local pending_choice = bog and bog.choice or nil
  if pending_choice then
    y = y + vpad
    y = y + self:draw_choice(pending_choice, x, y, w, cols, font, visible)
  end
  if self.server_form then
    y = y + vpad
    y = y + serverasks.draw(self, x, y, w, cols, font, body_top, body_bottom,
      function(text, colour) return wrap_tokens({ { colour, text } }, cols) end)
  end

  core.pop_clip_rect()

  -- The working indicator sits where the answer will appear, so the eye is
  -- already in the right place when it does. While a choose menu is up the turn
  -- is parked on the user, not on the model, so the card above stands in for the
  -- indeterminate bar rather than sliding away beside it.
  if self.busy and not pending_choice then
    if visible(y) then
      self:draw_working(x, y + vpad, w, font)
    end
    y = y + lh * 2 + vpad
  end

  -- An empty panel should say what to do, not sit there blankly.
  if #self.entries == 0 then
    common.draw_grid(font, style.dim, "Ask boggart anything about this project.",
      "center", self.position.x, body_top, self.size.x, body_bottom - body_top)
  end

  -- The scrollable height, in the terms lite's View uses: it clamps scrolling
  -- at get_scrollable_size() - size.y, so this must be the height that makes
  -- that expression the real maximum.
  --
  -- The body is not the view. Three bands are subtracted from it -- the
  -- toolbar above, the composer below, and the approval bar when there is one
  -- -- so the visible body is size.y - toolbar_h - composer_h - pending_h, and
  -- the maximum scroll is the content height minus THAT. This line used to
  -- omit toolbar_h, which made the maximum short by exactly the toolbar's
  -- height: the last inch of the transcript could not be scrolled to, and the
  -- newest message sat under the composer no matter how far you scrolled. The
  -- trailing vpad is so the final line clears the composer instead of touching
  -- it.
  -- Where the transcript actually ended this frame, in screen coordinates, and
  -- the band it had to fit inside. Recorded rather than recomputed by the
  -- checks: a test that derives these from the same arithmetic it is testing
  -- agrees with a wrong answer. tools/uishot.lua asserts the first is above
  -- the second once scrolled to the end.
  self.content_bottom_y = y
  self.body_bottom_y = body_bottom

  -- "Were we at the bottom?" has to be asked of the layout the user was
  -- looking at, which is last frame's, not the one just computed.
  --
  -- This compared the scroll position against the NEW maximum, after the new
  -- content had already made it taller. Anything arriving that was taller than
  -- the six-line slack -- a code block, a diff, most real answers -- moved the
  -- bottom further than the test allowed, so the panel decided the user had
  -- scrolled away and stopped following, exactly when the newest text was the
  -- thing worth seeing. Streaming hid it, because chunks arrive a few
  -- characters at a time; a message pushed whole did not.
  local prev_max = math.max(0, (self.content_height or 0) - self.size.y)
  local was_at_bottom = self.scroll.to.y >= prev_max - lh * 2

  self.content_height = (y + self.scroll.y) - body_top
    + toolbar_h + find_h + composer_h + pending_h + vpad
  self.find_band = body_bottom - body_top

  if self.scroll_to_end then
    self.scroll_to_end = false
    -- While a turn is running, follow regardless: the user has not scrolled,
    -- they are watching it arrive.
    if was_at_bottom or self.busy then
      self.scroll.to.y = math.max(0, self.content_height - self.size.y)
    end
  end

  if self.pending then
    self:draw_pending(x, body_bottom, w, font)
  end

  -- ---- composer box -------------------------------------------------------
  local iy = self.position.y + self.size.y - composer_h
  local focused = core.active_view == self
  -- Normally the composer looks disabled while a turn runs -- dim text, no
  -- caret -- because there is nothing to send to. A pending choose menu is the
  -- exception: the turn is parked waiting for a typed answer, so the box has to
  -- read as live even though we are busy.
  local composing = not self.busy or (bog and bog.choice)
  renderer.draw_rect(self.position.x, iy, self.size.x, composer_h, style.background)
  local bx, bw = x - pad / 2, w + pad
  renderer.draw_rect(bx, iy + vpad, bw, composer_h - vpad * 2, style.background2)
  -- A border rather than a fill change, so focus is visible without the box
  -- appearing to change size. Any non-insert mode (normal, visual, vline)
  -- borrows the warn colour, the same signal the approval bar uses, so "the
  -- composer is not taking text right now" reads at a glance without a label.
  local border = focused
    and (self.edit_mode ~= "insert" and (style.warn or style.accent) or style.accent)
    or style.divider
  renderer.draw_rect(bx, iy + vpad, bw, 1, border)
  renderer.draw_rect(bx, iy + composer_h - vpad - 1, bw, 1, border)
  renderer.draw_rect(bx, iy + vpad, 1, composer_h - vpad * 2, border)
  renderer.draw_rect(bx + bw - 1, iy + vpad, 1, composer_h - vpad * 2, border)

  -- The box shows at most `input_lines` VISUAL rows (the wrapped layout), and a
  -- longer draft scrolls to keep the caret's row on screen. Drawing the wrapped
  -- rows -- rather than one logical line per row -- is what stops a long line
  -- running off the right edge.
  self.composer_rows = {}
  local csel_lo, csel_hi
  if self.sel_anchor then
    local a = self.sel_anchor
    csel_lo, csel_hi = a, { cy = self.cy, cx = self.cx }
    if csel_lo.cy > csel_hi.cy
       or (csel_lo.cy == csel_hi.cy and csel_lo.cx > csel_hi.cx) then
      csel_lo, csel_hi = csel_hi, csel_lo
    end
  end

  -- The visual row the caret sits on: the slice of logical line self.cy whose
  -- byte span [byte0, byte0+#text] contains self.cx (a boundary picks the
  -- earlier row). Scroll so that row is on screen.
  local caret_vr = 1
  for vr, r in ipairs(vis_rows) do
    if r.i == self.cy and self.cx >= r.byte0 and self.cx <= r.byte0 + #r.text then
      caret_vr = vr; break
    end
    if r.i > self.cy then break end
  end
  local top_row = math.max(1, math.min(caret_vr - input_lines + 1,
    #vis_rows - input_lines + 1))

  local ty = iy + vpad * 2
  self.preview_cards = {}
  if preview_h > 0 then
    self:draw_attachment_previews(x, ty, w, lh * AgentView.PREVIEW_ROWS, font, lh)
    ty = ty + preview_h
  end
  local empty_composer = (#self.lines == 1 and self.lines[1] == "")
  local md_runs = (not empty_composer) and self:composer_runs() or nil
  for vr = top_row, math.min(#vis_rows, top_row + input_lines - 1) do
    local r = vis_rows[vr]
    local i, byte0, slice = r.i, r.byte0, r.text
    local crow_rec = { i = i, byte0 = byte0, x = x, y = ty, h = lh, line = slice }
    self.composer_rows[#self.composer_rows + 1] = crow_rec

    -- Highlight before the text. Selection is logical (line, byte); clip it to
    -- this slice's byte span so a wrapped selection paints across its rows.
    if csel_lo and i >= csel_lo.cy and i <= csel_hi.cy then
      local logical = self.lines[i] or ""
      local lo_b = (i == csel_lo.cy) and csel_lo.cx or 1
      local hi_b = (i == csel_hi.cy) and csel_hi.cx or (#logical + 1)
      local a = math.max(lo_b, byte0)
      local b = math.min(hi_b, byte0 + #slice)
      local from = cols_of(slice:sub(1, math.max(0, a - byte0)))
      local to = cols_of(slice:sub(1, math.max(0, b - byte0)))
      -- A selection that runs through a line's newline shows a sliver past the
      -- last glyph -- but only on the row that actually ends the logical line.
      if i < csel_hi.cy and (byte0 + #slice > #logical) then to = to + 1 end
      if to > from then
        renderer.draw_rect(x + from * charw, ty, (to - from) * charw, lh,
          style.selection)
      end
    end

    local shown = slice
    -- Caret as a drawn bar, not a "|" spliced into the text (which reflowed the
    -- line as it moved). A thin blinking bar in insert mode; a solid block
    -- otherwise (normal, visual, vline), the vim convention. Blink is gated
    -- on the timer so it pulses, and reset-on-move (update) keeps it solid
    -- while you type.
    local caret_col, caret_block
    if vr == caret_vr and i == self.cy and composing and focused then
      local off = math.max(0, self.cx - byte0)
      caret_col = cols_of(slice:sub(1, off))
      caret_block = (self.edit_mode ~= "insert")
    end
    -- Normal-mode block caret goes BEHIND the text so the char on it stays
    -- readable (the insert bar sits between chars and draws on top, below).
    if caret_col and caret_block then
      renderer.draw_rect(x + caret_col * charw, ty, charw, lh, style.caret or style.accent)
    end
    if vr == top_row and empty_composer and composing then
      -- "Reply to boggart..." is right mid-conversation and wrong on an empty
      -- one, where there is nothing to reply to. An empty chat asks for the
      -- thing a person is actually here to do.
      local placeholder
      local last = self.entries and self.entries[#self.entries]
      if bog and bog.choice and bog.choice.allow_input then
        placeholder = "Type your own answer..."
      elseif last and last.choices and not self.busy then
        placeholder = "Click an option above, or type your own answer..."
      elseif #(self.entries or {}) <= 4 then
        placeholder = "Ask boggart to change something in this project..."
      else
        placeholder = "Reply to boggart..."
      end
      common.draw_grid(font, style.dim, placeholder, "left", x, ty, w, lh)
    elseif not composing or not md_runs then
      common.draw_grid(font, (not composing) and style.dim or style.text,
        shown, "left", x, ty, w, lh)
    else
      -- Markdown colouring: the slice's bytes cut along the line's runs.
      -- Nothing is hidden or moved, so cells still line up with the caret.
      local gy = common.round(ty + (lh - font:get_height()) / 2)
      local gx = x
      local kinds = {}
      local last = byte0 + #slice - 1
      for _, run in ipairs(md_runs[i] or {}) do
        local a, b = math.max(run.from, byte0), math.min(run.to, last)
        if a <= b then
          local piece = (self.lines[i] or ""):sub(a, b)
          local col = MD_COLOR[run.kind] and MD_COLOR[run.kind]() or style.text
          local nx = renderer.draw_grid(font, piece, gx, gy, col)
          if run.kind == "bold" or run.kind == "heading" then
            renderer.draw_grid(font, piece, gx + math.max(1, SCALE * 0.5), gy, col)
          end
          kinds[#kinds + 1] = { kind = run.kind, text = piece }
          gx = nx
        end
      end
      crow_rec.kinds = kinds
    end
    -- The insert-mode bar sits on top of the text, between glyphs, and blinks.
    if caret_col and not caret_block and self.blink_timer < blink_period / 2 then
      renderer.draw_rect(x + caret_col * charw, ty, math.max(1, style.caret_width or 2),
        lh, style.caret or style.text)
    end
    ty = ty + lh
  end

  -- controls inside the box: attachments and pickers left, send right.
  -- When they cannot share a row, the pickers wrap and Send sits on the
  -- next row -- never drawn on top of a picker.
  local crow = iy + composer_h - vpad * 2
    - control_rows * bh - (control_rows - 1) * gap
  local sw = send_w
  local sx = x + w - sw
  local limit = controls_wrap and (x + w) or (sx - gap)
  local chits, below = widgets.wrap_row(font, self:composer_items(), x, crow,
    self.mouse, limit)
  for _, hit in ipairs(chits) do
    self.hits[#self.hits + 1] = hit
    if hit.item and hit.item.command == "agent:set-mode" then
      self.mode_hit = hit
    elseif hit.item and hit.item.command == "agent:set-model" then
      self.model_hit = hit
    elseif hit.item and hit.item.command == "agent:set-role" then
      self.role_hit = hit
    end
  end
  local send_y = controls_wrap and below + gap or crow
  local shit = widgets.button(font, send_label, sx, send_y, {
    w = sw,
    active = composing and self:input_text() ~= "",
    dim = not composing,
    hover = self.mouse and widgets.inside({ x = sx, y = send_y, w = sw, h = bh },
      self.mouse.x, self.mouse.y),
  })
  shit.item = { label = send_label, action = function()
    -- A typed answer to a pending choose menu goes through send() even though
    -- the turn is busy; otherwise the busy branch would cancel it instead.
    if bog and bog.choice then self:send()
    elseif self.busy then self:cancel()
    else self:send() end
  end }
  self.hits[#self.hits + 1] = shit

  complete.draw(self, {
    font = font, x = x, w = w, y = iy, lh = lh, pad = pad,
  })

  self:draw_scrollbar()
end

command.add(AgentView, {
  ["agent:history-search"] = function()
    local v = core.active_view
    if not v or not v.history then return end
    local items = {}
    for i = #v.history, 1, -1 do items[#items + 1] = v.history[i] end
    core.command_view:enter("History:", function(text, item)
      v:set_input(item or text or "")
      core.set_active_view(v)
    end, function(text)
      return common.fuzzy_match(items, text)
    end)
  end,
})
keymap.add { ["ctrl+r"] = "agent:history-search" }

-- Find in the transcript and turn navigation (BSTUD-91). Bound on the panel
-- only (the AgentView predicate), so the editor keeps its own Ctrl/Cmd-F and
-- F3. Alt-Up/Down step between the prompts you sent; in vim normal mode "{"
-- and "}" do the same.
command.add(AgentView, {
  ["agent:find"] = function() core.active_view:find_open() end,
  ["agent:find-next"] = function()
    local v = core.active_view
    if v.find and v.find.open then v:find_step(1) else v:find_open() end
  end,
  ["agent:find-previous"] = function()
    local v = core.active_view
    if v.find and v.find.open then v:find_step(-1) else v:find_open() end
  end,
  ["agent:previous-turn"] = function() core.active_view:jump_user(-1) end,
  ["agent:next-turn"] = function() core.active_view:jump_user(1) end,
})
keymap.add {
  ["ctrl+f"] = "agent:find", ["cmd+f"] = "agent:find",
  ["f3"] = "agent:find-next", ["shift+f3"] = "agent:find-previous",
  ["cmd+g"] = "agent:find-next", ["cmd+shift+g"] = "agent:find-previous",
  ["alt+up"] = "agent:previous-turn", ["alt+down"] = "agent:next-turn",
}

return AgentView
