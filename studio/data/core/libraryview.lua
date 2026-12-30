-- libraryview.lua -- the Library: everything the agent has learned to do.
--
-- boggart accumulates capability in four places and shows none of it. Tools it
-- wrote for itself live in ~/.boggart (per scope, with provenance and a
-- staleness hint), skills are bundles of tool grants, memory is a SQLite table
-- with an FTS5 index over it, and MCP servers contribute more tools still.
-- Every one of those is reachable today only by knowing a command name and
-- reading a wall of text in the log. That is a poor deal for the person whose
-- machine this is running on: the interesting question about a self-modifying
-- agent is "what has it done to itself", and the answer should be a screen.
--
-- So this is a browser over the registries that already exist -- it defines no
-- storage of its own. bog.tools.registry is the tool list, bog.store.tool_stats
-- is the provenance, bog.tools.stale_note is the staleness verdict,
-- bog.store.mem_search is the FTS5 query, bog.mcphost.list is the server list.
-- If this view and `tools`/`recall`/`mcp` ever disagree, this view is wrong.
--
-- Shape: a section selector, a search box, a list, and a detail pane. Flat
-- rectangles and text, because that is all this renderer draws.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local View = require "core.view"
local widgets = require "core.widgets"

local LibraryView = View:extend()

local SECTIONS = { "tools", "skills", "memory", "mcp", "workflows", "roles", "teams", "packs" }
local LABEL = {
  tools = "Tools", skills = "Skills", memory = "Memory", mcp = "MCP",
  workflows = "Workflows", roles = "Roles", teams = "Teams", packs = "Packs",
}

-- What each section is, said once. This is the signpost the owner could not find
-- -- particularly for skills, which are always present but were never explained.
-- Drawn as a fixed banner under the tabs, so every section teaches what it holds
-- and how one comes to exist. ASCII only: the bundled monospace font draws these,
-- and a stray glyph outside Latin renders as an empty box in the chrome.
local EXPLAIN = {
  tools =
    "A tool is a small Lua function the agent wrote for itself with define_tool: "
    .. "code it can call to get the same answer every time, with a scope and "
    .. "provenance. Ask the agent to build one and it appears here.",
  skills =
    "A skill is a named bundle of instructions plus the tools an agent is allowed "
    .. "to use -- the thing that scopes what a swarm agent can do. Built-in skills "
    .. "ship in the binary; overlay your own under ~/.boggart/lua/skills/, or store "
    .. "them in the database with the skills tool.",
  memory =
    "Memory is what the agent keeps across sessions: durable facts it saves with "
    .. "`remember` and searches with `recall`. Tell it something worth keeping and "
    .. "it lands here.",
  mcp =
    "MCP servers are external tool servers the agent connects to; each contributes "
    .. "its tools as mcp__<server>__<tool>. They come from ~/.boggart/lua/mcp_servers.lua, "
    .. "your Claude Code config, and a repository's .mcp.json once approved. Each row shows "
    .. "its state; switch one off or on for this project here.",
  workflows =
    "A workflow is Lua the agent mined from its own repeated runs and proved on "
    .. "held-out examples. Here: why each run used it, its source and steps, what it "
    .. "costs against doing the work by hand (verified outcomes only), and the "
    .. "controls -- mode, disable, roll back.",
  roles =
    "A role is a named, versioned bundle of skills, tools and MCP servers. A chat "
    .. "that runs as one is offered nothing else: pick it on the Role chip beside the "
    .. "model. Make one with `boggart role create NAME skill:... tool:... mcp:...`.",
  teams =
    "A team is a set of people and agents. A role or a shared artifact that names "
    .. "teams is seen only by their members. Change one with "
    .. "`boggart team add|remove TEAM PRINCIPAL`.",
  packs =
    "A pack is skills, tools, workflows and hooks from one author, installed as one "
    .. "version with `boggart pack install DIR`. Until you trust a pack you did not sign, "
    .. "it may use only what it asks for. What is already running keeps the version it "
    .. "started with.",
}
-- Said as well when this Studio has joined a server: that server runs its own packs,
-- and none of its routes lists them (docs/openapi.json).
local EXPLAIN_JOINED = " These are the packs of this Studio. The server it has joined "
  .. "has its own and does not list them here: use `boggart pack` on that machine."

-- How long a snapshot is trusted. The data behind this view is SQLite queries
-- and directory scans; update() runs ~60 times a second and must return
-- immediately, so nothing here is read per frame. Three seconds is short enough
-- that a tool the agent defines while you are looking at the screen shows up on
-- its own, and long enough that the database is not being asked the same
-- question sixty times a second for a list that changes once an hour.
local REFRESH_SECS = 3

local MAX_SOURCE_ROWS = 400   -- a tool body longer than this is pathological

-- Paths are the longest thing on this screen and the home prefix is the least
-- informative part of them.
local HOME = (sys and sys.home and sys.home()) or ""
local function short_path(p)
  p = tostring(p)
  if HOME ~= "" and p:sub(1, #HOME) == HOME then return "~" .. p:sub(#HOME + 1) end
  return p
end

-- ---------------------------------------------------------------------------
-- Reading the registries
-- ---------------------------------------------------------------------------

-- A tool's scope tag, kept to four characters so the list column stays narrow.
local SCOPE_TAG = {
  session = "sess", project = "proj", ["global"] = "glob",
}

-- `may_block` is true only when a person asked for this -- opening the view, or
-- pressing Refresh -- and never on the three-second timer or from a draw.
-- project_root() and stale_note() shell out to git; on the main thread that
-- froze the first paint of the view for as long as git took, and the pcall is
-- no protection because pcall in Lua 5.5 is yieldable.
local function tool_entries(may_block)
  local out = {}
  local reg = (bog and bog.tools and bog.tools.registry) or {}

  -- Provenance and usage come from the tools table, keyed by (name, scope):
  -- tool_stats already returns the rows for this project plus the global ones.
  local stats, root = {}, ""
  pcall(function()
    root = (may_block and bog.tools.project_root()
            or bog.tools.project_root_cached()) or ""
  end)
  if bog.store and bog.store.tool_stats then
    local ok, rows = pcall(bog.store.tool_stats, root)
    if ok then
      for _, r in ipairs(rows) do stats[r.name .. "\0" .. r.scope] = r end
    end
  end

  for name, d in pairs(reg) do
    local kind = (d.body and "generated") or (d.mcp and "mcp") or "built-in"
    local e = {
      key = name, name = name, def = d, kind = kind,
      scope = d.scope, sub = d.description or "",
      stat = stats[name .. "\0" .. tostring(d.scope)],
    }
    -- Staleness is asked of tools.lua rather than recomputed here: it is a
    -- judgement about procedural memory, and two copies of it would drift.
    if d.body and d.scope == "project" and may_block then
      local ok, note = pcall(bog.tools.stale_note, name, d)
      e.stale = ok and note or nil
    end
    out[#out + 1] = e
  end

  -- Generated tools first: they are what this screen exists to show. Built-ins
  -- next, then the MCP surface, which is usually the longest and the least
  -- surprising.
  local rank = { generated = 1, ["built-in"] = 2, mcp = 3 }
  table.sort(out, function(a, b)
    if rank[a.kind] ~= rank[b.kind] then return rank[a.kind] < rank[b.kind] end
    return a.name < b.name
  end)
  return out
end

-- Learned workflows from every registry this process has open. Reading them
-- is a handful of SQLite queries per registry, so it rides the same timer.
local function workflow_entries()
  local out = {}
  local okm, I = pcall(require, "learning.inspect")
  if not okm then return out end
  for _, r in ipairs(I.registries()) do
    for _, id in ipairs(r:ids() or {}) do
      local ok, s = pcall(I.summary, r, id, { evidence = false })
      if ok then
        local active
        for _, v in ipairs(s.versions) do if v.active then active = v end end
        out[#out + 1] = {
          key = r.project .. "/" .. id, project = r.project, id = id, registry = r,
          summary = s, active = active,
          sub = active and active.costs.verdict or "inactive",
        }
      end
    end
  end
  table.sort(out, function(a, b) return a.key < b.key end)
  return out
end

local function skills_module()
  if bog and bog.skills then return bog.skills end
  local ok, mod = pcall(require, "skills")
  return ok and mod or nil
end

-- Skills come from bog.skills.list() so builtins, overlays and database
-- skills (and overlay shadowing) match what the agent actually loads.
local function skill_entries()
  local skills = skills_module()
  if not (skills and skills.list) then return {} end
  local origin_from = {
    builtin = "built-in",
    overlay = "user",
    ["overlay (shadows builtin)"] = "overridden",
    database = "database",
  }
  local out = {}
  for _, row in ipairs(skills.list() or {}) do
    local name = row.name
    local from = origin_from[row.source] or row.source or "built-in"
    local mod = skills.load and skills.load(name) or nil
    out[#out + 1] = {
      key = name, name = name, origin = from,
      description = (mod and (mod.description or "(no description)"))
                    or "(will not load)",
      instructions = mod and mod.instructions or "",
      tools = (mod and mod.tools) or {},
      sub = (mod and mod.description) or "",
    }
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

local function memory_entries(query)
  if not (bog and bog.store and bog.store.mem_search) then return {} end
  -- mem_search is the same call recall() makes: FTS5 when the query has word
  -- tokens, a LIKE fallback when it does not, everything when it is empty.
  local ok, rows = pcall(bog.store.mem_search, query or "")
  if not ok then return {} end
  local out = {}
  for _, r in ipairs(rows) do
    out[#out + 1] = { key = r.title, title = r.title, body = r.body or "",
                      sub = r.body or "" }
  end
  return out
end

-- Every MCP server this process knows (bog.mcphost.servers: configured,
-- imported, a repository's .mcp.json, added at runtime) with its state, and
-- whether this project's .boggart/project.json switches it off (BMUX-224).
-- A server switched off here that this process never loaded is still listed,
-- so it can be switched back on. Never an env or header value.
local function mcp_entries()
  if not (bog and bog.mcphost) then return {} end
  local okc, C = pcall(require, "mcpconfig")
  local root = okc and C.root_of(C.cwd()) or nil
  local off = {}
  if okc and root then
    local okd, set = pcall(C.project_disabled, root)
    if okd and type(set) == "table" then off = set end
  end
  local servers
  if bog.mcphost.servers then
    local ok, v = pcall(bog.mcphost.servers)
    if ok then servers = v end
  end
  if not servers then
    -- an older host: connected servers only
    servers = {}
    local ok, v = pcall(bog.mcphost.list)
    for _, s in ipairs(ok and v or {}) do servers[#servers + 1] = { name = s.server, state = "connected" } end
  end
  local out, seen = {}, {}
  for _, s in ipairs(servers) do
    local name = tostring(s.name or "?")
    local tools = (bog.mcphost.tools and bog.mcphost.tools[name]) or {}
    seen[name] = true
    out[#out + 1] = { key = name, server = name, tools = tools, state = tostring(s.state or "?"),
      source = s.source and tostring(s.source) or nil, where = s.where and tostring(s.where) or nil,
      reason = s.reason and tostring(s.reason) or nil, off = off[name] == true, root = root,
      sub = tostring(s.state or "") .. " " .. table.concat(tools, " ") }
  end
  for name in pairs(off) do
    if not seen[name] then
      out[#out + 1] = { key = name, server = name, tools = {}, state = "not loaded", off = true, root = root, sub = "" }
    end
  end
  table.sort(out, function(a, b) return a.key < b.key end)
  return out
end

-- The roles this person may see and the machine's teams (BTEAM-76): the same
-- lists `boggart role list` and `boggart team list` print.
local function role_entries()
  local ok, roles = pcall(function() return require("roles").list() end)
  local out = {}
  for _, r in ipairs(ok and roles or {}) do
    out[#out + 1] = { key = r.name, role = r,
      sub = table.concat(r.members, " ") .. " " .. table.concat(r.teams or {}, " ") }
  end
  return out
end
local function team_entries(roles)
  local ok, teams = pcall(function() return require("access").list() end)
  local out = {}
  for _, t in ipairs(ok and teams or {}) do
    local held = {}
    for _, e in ipairs(roles) do
      for _, n in ipairs(e.role.teams or {}) do if n == t.team then held[#held + 1] = e.key end end
    end
    out[#out + 1] = { key = t.team, members = t.members, roles = held, sub = table.concat(t.members, " ") }
  end
  return out
end

-- Installed packs (BSTUD-102): the rows `boggart pack list` prints. What a pack
-- says about itself (its description, the names it asks for) is its author's text:
-- hidden and control characters are spelled out, and it is held to one line.
local PACK_NAMES = 100          -- names shown of a list a pack asks for
local PACK_REVIEW_ROWS = 20000  -- a longer review is read in a terminal
local function pack_text(s, cells)
  s = require("packtrust").visible(s):gsub("%s+", " ")
  if sys.cell_width(s) > cells then s = sys.cell_take(s, cells - 3) .. "..." end
  return s
end
local function pack_key(r) return r.id .. " " .. tostring(r.version) .. (r.project and (" (" .. r.project .. ")") or "") end
local function pack_trusted(r) return r.trust ~= nil and r.trust.authority == "full" end

-- pack_asks(capabilities) -> { { label, text, wide }, ... }: what a manifest asks
-- for. The three switches come first, so no list of names can push them away.
local function pack_asks(c)
  c = c or {}
  local out = {}
  for _, f in ipairs({ { "programs", c.exec, "may run programs", "may not run programs" },
                       { "files", c.write, "may write files", "may not write files" },
                       { "network", c.network, "may use the network", "may not use the network" } }) do
    out[#out + 1] = { f[1], f[2] == true and f[3] or f[4], f[2] == true }
  end
  for _, l in ipairs({ { "tools", c.tools }, { "MCP", c.mcp } }) do
    local names = {}
    for i, n in ipairs(l[2] or {}) do
      if i > PACK_NAMES then names[#names + 1] = "and " .. (#l[2] - PACK_NAMES) .. " more"; break end
      names[#names + 1] = pack_text(n, 60)
    end
    out[#out + 1] = { l[1], #names > 0 and table.concat(names, ", ") or "none beyond its own", #names > 0 }
  end
  return out
end

local function pack_entries(rows)
  local out = {}
  for _, r in ipairs(rows) do
    local about = r.description and pack_text(r.description, 400) or ""
    out[#out + 1] = { key = pack_key(r), row = r, about = about, trusted = pack_trusted(r),
      bad = r.error or r.problem, sub = about .. " " .. (r.signature and r.signature.principal or "unsigned") }
  end
  return out
end

-- Every signature is checked again and every file read, so this runs on a studio
-- thread and lets a frame go by after each pack.
function LibraryView:load_packs()
  if self.packs_loading then self.packs_again = true; return end
  self.packs_loading, self.packs_again = true, nil
  core.add_thread(function()
    local ok, rows = pcall(function() return require("packcli").rows(function() coroutine.yield(0) end) end)
    self.packs = ok and pack_entries(rows) or {}
    self.packs_error = not ok and pack_text(rows, 300) or nil
    self.data.packs = self.packs
    self.packs_loading = false
    self.rev = self.rev + 1
    core.redraw = true
    if self.packs_again then self:load_packs() end
  end)
end

-- What a review or a blessing is about: the pack the row names.
local function pack_subject(r)
  if r.name then return require("domainpack").subject(r.name, { project = r.project }) end
  return require("extensions.loader").subject(r.id, r.version)
end

function LibraryView:pack_result(ok, said, err)
  self.notice = { text = ok and said or pack_text(err, 300), bad = not ok }
  self.pack_ask, self.pack_review = nil, nil
  self.rev = self.rev + 1
  self:load_packs()
  core.redraw = true
end

function LibraryView:pack_activate(e)
  local r = e.row
  local rec, err = require("extensions.loader").activate(r.id, r.version)
  self:pack_result(rec, "switched on " .. e.key .. "; what is running keeps the version it started with", err)
end

function LibraryView:pack_disable(e)
  local ok, err = require("extensions.loader").disable(e.row.id)
  self:pack_result(ok, "switched off " .. e.row.id .. "; what is running keeps the version it started with", err)
end

-- Switch a version on. When that would start any pack nobody here trusts, this one
-- or one it needs, what each asks for is shown first and it takes a second click.
-- shown: the ask that click answers; if the packs are no longer those, it asks again.
function LibraryView:pack_switch(e, shown)
  local plan, err = require("extensions.loader").plan(e.row.id, e.row.version)
  if not plan then return self:pack_result(false, nil, err) end
  local held, names = {}, {}
  for _, p in ipairs(plan) do
    if not p.active and p.trust.authority ~= "full" then
      held[#held + 1], names[#names + 1] = p, p.id .. "@" .. p.version
    end
  end
  names = table.concat(names, " ")
  if names == (shown and shown.names or "") then return self:pack_activate(e) end
  self:select(e.key)
  self.pack_ask = { key = e.key, held = held, names = names }
  self.notice = nil
end

-- The review `boggart pack review` prints, with the token that says it was shown.
-- Trusting is offered under its last line, and only to the person packtrust says
-- may do it (packtrust.person, asked again by bless).
function LibraryView:pack_read(e)
  local T = require("packtrust")
  local s, err = pack_subject(e.row)
  local r
  if s then r, err = T.review(s) end
  if not r then return self:pack_result(false, nil, err) end
  local who, why = T.person()
  self.pack_ask = nil
  self.pack_review = { key = e.key, subject = s, text = r.text, token = r.token, refused = not who and why or nil }
  self.notice = nil
  self.rev = self.rev + 1
  core.redraw = true
end

function LibraryView:pack_trust(e, review)
  local rec, err = require("packtrust").bless(review.subject, { reviewed = review.token })
  self:pack_result(rec, "you trust " .. e.key .. ": it now has the authority of your own tools", err)
end

function LibraryView:pack_untrust(e)
  local s, err = pack_subject(e.row)
  local rec
  if s then rec, err = require("packtrust").unbless(s) end
  self:pack_result(rec, "took back your trust in " .. e.key .. ": it is held to what it asks for", err)
end

-- Switch a server off or on for this project (.boggart/project.json): a
-- turn here then neither sees nor calls its tools (lua/thread.lua).
function LibraryView:toggle_mcp(e)
  local okc, C = pcall(require, "mcpconfig")
  if not (okc and e and e.root) then return end
  local ok, why = C.set_project_enabled(e.root, e.server, e.off)
  if ok then
    self.notice = { text = string.format("%s '%s' in this project (%s/.boggart/project.json)",
      e.off and "switched on" or "switched off", e.server, short_path(e.root)) }
  else
    self.notice = { text = tostring(why), bad = true }
  end
  self.last_refresh = 0
  self:refresh()
end

-- ---------------------------------------------------------------------------
-- The view
-- ---------------------------------------------------------------------------

function LibraryView:new()
  LibraryView.super.new(self)
  self.scrollable = true
  self.section = "tools"
  self.query = ""        -- what is in the search box
  self.committed = ""    -- the query the memory search actually ran with
  self.searching = false
  self.sel = {}          -- section -> selected key, so going back returns you
  self.hits = {}
  self.data = { tools = {}, skills = {}, memory = {}, mcp = {}, workflows = {}, roles = {}, teams = {}, packs = {} }
  self.packs = {}        -- the last list of packs read (load_packs)
  self.pack_ask = nil    -- { key, held, names }: a switch waiting for its second click
  self.pack_review = nil -- { key, subject, text, token }: the review on screen
  self.test_result = nil -- tool name -> {ok, text, ms} from the last Test
  self.compare = nil     -- workflow key whose detail shows a diff, not source
  self.jumped = nil      -- { key, line, end_line }: the outline entry last jumped to
  self.rev = 0           -- bumped on every refresh; invalidates layout caches
  self.last_refresh = 0
  self.confirm = nil     -- a delete waiting for its second, explicit click
  self.notice = nil
  self:refresh(true)
end

function LibraryView:get_name() return "Library" end

function LibraryView:get_scrollable_size()
  return self.content_height or self.size.y
end

function LibraryView:refresh(force)
  local now = os.time()
  if not force and now - self.last_refresh < REFRESH_SECS then return end
  -- Force-refresh shells out to git. On the SDL thread that froze the window;
  -- hop onto a studio thread when the frame loop will resume us.
  if force and not coroutine.isyieldable() and not self.refreshing then
    self.refreshing = true
    local n = 0
    for _ in pairs(core.threads or {}) do n = n + 1 end
    core.add_thread(function()
      self.refreshing = false
      self:refresh(true)
    end)
    local n2 = 0
    for _ in pairs(core.threads or {}) do n2 = n2 + 1 end
    if n2 > n then
      force = false
    else
      self.refreshing = false
    end
  elseif force and self.refreshing and not coroutine.isyieldable() then
    force = false
  end
  self.last_refresh = now
  local roles = role_entries()
  self.data = {
    tools = tool_entries(force),
    skills = skill_entries(),
    memory = memory_entries(self.committed),
    mcp = mcp_entries(),
    workflows = workflow_entries(),
    roles = roles,
    teams = team_entries(roles),
    packs = self.packs,
  }
  if force or self.section == "packs" then self:load_packs() end
  self.rev = self.rev + 1
  core.redraw = true
end

function LibraryView:update()
  -- Only while this view has the keyboard. lite updates every view in a node,
  -- including the tabs behind the visible one, so without this a Library left
  -- open in a background tab would keep querying the database forever for a
  -- screen nobody is looking at. Coming back to it refreshes on the first
  -- frame, because the timer below is already expired by then.
  if core.active_view == self then self:refresh() end
  LibraryView.super.update(self)
end

function LibraryView:set_section(s)
  if self.section == s then return end
  self.section = s
  self.confirm = nil
  self.pack_ask, self.pack_review = nil, nil
  -- The notice belongs to the thing you just did, not the session; it was only
  -- ever set and never cleared, so a deletion banner stayed up for good and
  -- cost a row of the list below it for good too.
  self.notice = nil
  self.scroll.to.y = 0
  -- The query does not follow you between sections. It filters different
  -- things in each one, and a leftover query silently rendering an empty list
  -- reads as "there are no skills", which would be a lie.
  if self.query ~= "" or self.committed ~= "" then
    self.query, self.committed = "", ""
    if s == "memory" then self:refresh(true) end
  end
  core.redraw = true
end

function LibraryView:select(key)
  self.sel[self.section] = key
  self.confirm = nil
  self.pack_ask, self.pack_review = nil, nil
  core.redraw = true
end

-- The filtered list, cached against (section, query, rev): rebuilding it is a
-- string scan over every memory body, and doing that per frame is the waste
-- this whole file is careful about.
function LibraryView:list()
  local key = self.section .. "\0" .. self.query .. "\0" .. self.rev
  local c = self._items
  if not (c and c.key == key) then
    local src = self.data[self.section] or {}
    local out = {}
    local q = self.query:lower()
    -- Memory is filtered by SQLite, not here: the committed query already ran
    -- through FTS5, and a second substring pass would quietly drop the rows
    -- FTS matched on a stem rather than a literal.
    if q == "" or self.section == "memory" then
      for _, e in ipairs(src) do out[#out + 1] = e end
    else
      for _, e in ipairs(src) do
        if e.key:lower():find(q, 1, true) or (e.sub or ""):lower():find(q, 1, true) then
          out[#out + 1] = e
        end
      end
    end
    c = { key = key, list = out }
    self._items = c
  end
  -- Something is always selected, so the detail pane is never blank for want
  -- of a click.
  local sel = self.sel[self.section]
  local found = false
  for _, e in ipairs(c.list) do if e.key == sel then found = true; break end end
  if not found then self.sel[self.section] = c.list[1] and c.list[1].key or nil end
  return c.list
end

function LibraryView:selected()
  local sel = self.sel[self.section]
  for _, e in ipairs(self:list()) do if e.key == sel then return e end end
  return nil
end

-- ---------------------------------------------------------------------------
-- Search box
-- ---------------------------------------------------------------------------

-- For shell/modal.lua, which otherwise takes g, j, k and space as its own keys.
-- Until a search has started they still scroll the list.
function LibraryView:is_text_input() return self.searching == true end

function LibraryView:on_text_input(text)
  self.searching = true
  self.query = self.query .. text
  -- Typing filters tools, skills and servers immediately -- that is a table
  -- scan over a few hundred strings. Memory waits for enter, because it is a
  -- database query and running one per keystroke is how a UI starts to stutter.
  core.redraw = true
end

function LibraryView:commit_search()
  self.committed = self.query
  self.searching = false
  if self.section == "memory" then self:refresh(true) end
  core.redraw = true
end

function LibraryView:cancel_search()
  if self.query ~= "" or self.committed ~= "" then
    self.query, self.committed = "", ""
    if self.section == "memory" then self:refresh(true) end
  end
  self.searching = false
  core.redraw = true
end

function LibraryView:backspace()
  -- By character, not by byte: one backspace over a non-ASCII character used to
  -- leave a dangling continuation byte, drawn and handed to SQLite as a term.
  local i = #self.query
  while i > 1 and common.is_utf8_cont(self.query:sub(i, i)) do i = i - 1 end
  self.query = self.query:sub(1, i - 1)
  core.redraw = true
end

-- ---------------------------------------------------------------------------
-- Deleting a generated tool
-- ---------------------------------------------------------------------------
--
-- Two clicks, and the scope is in the label of both of them. Deleting a session
-- tool costs nothing, deleting a global one removes a capability from every
-- project on the machine, and a UI that renders those as the same button is
-- lying about what the second one does.

-- Called from draw(), so it must not discover the project root: tools_dir
-- ("project") calls project_root(), and a git rev-parse reachable from a
-- repaint is a frozen window. A project tool can only have been loaded through
-- the same tools_dir, so by now the root is cached; if not, say so.
function LibraryView:tool_path(e)
  if not (e.def and e.def.body) or not e.scope or e.scope == "session" then return nil end
  if e.scope == "project" and not bog.tools.project_root_cached() then return nil end
  local ok, dir = pcall(bog.tools.tools_dir, e.scope)
  if not ok or not dir then return nil end
  return dir .. "/" .. e.name .. ".lua"
end

function LibraryView:delete_tool(e)
  if not (e and e.def and e.def.body) then return end
  -- Where it sat, so the selection lands on its neighbour rather than the top
  -- of the list.
  local at
  for i, x in ipairs(self:list()) do if x.key == e.key then at = i; break end end
  local path = self:tool_path(e)
  if path then
    -- toolshare.remove archives the file first, so a deletion is not the one
    -- change to a tool that cannot be undone, and refuses a shared tool that
    -- another shared tool still calls (BBONE-140).
    local ok, err = require("toolshare").remove(e.name, e.scope)
    if not ok and sys.stat(path) == "file" then
      self.notice = { text = "could not delete " .. short_path(path) .. ": " .. tostring(err),
                      bad = true }
      self.confirm = nil
      return
    end
    self.notice = { text = string.format("deleted the %s tool '%s' (%s)",
                                         e.scope, e.name, short_path(path)) }
  else
    self.notice = { text = string.format("dropped the session tool '%s'", e.name) }
  end
  -- Only the entry for the scope deleted: toolshare.remove reloaded the
  -- tools, and a tool the deleted one shadowed is the live one now.
  local live = bog.tools.registry[e.name]
  if live and (live == e.def or live.scope == e.scope) then bog.tools.registry[e.name] = nil end
  -- The provenance row goes with it. Those counts describe a procedure that no
  -- longer exists, and leaving them behind would silently attach this tool's
  -- history to the next tool that happens to take the name.
  if bog.store and bog.store.tool_forget then
    pcall(bog.store.tool_forget, e.name, e.scope or "global", e.def.project or "")
  end
  self.confirm = nil
  self.sel[self.section] = nil
  self:refresh(true)
  if at then
    local list = self:list()
    local pick = list[math.min(at, #list)]
    self.sel[self.section] = pick and pick.key or nil
  end
end

-- ---------------------------------------------------------------------------
-- Tool revisions, export and test (BBONE-110)
-- ---------------------------------------------------------------------------

function LibraryView:tool_dir(e)
  local path = self:tool_path(e)
  return path and path:match("^(.*)/[^/]+$") or nil
end

function LibraryView:tool_revisions(e)
  local dir = self:tool_dir(e)
  if not dir then return {} end
  local ok, list = pcall(require("toolrevisions").list, dir, e.name)
  return ok and list or {}
end

-- Roll back to revision `id`, or to the newest one that is not live.
function LibraryView:rollback_tool(e, id)
  local dir = self:tool_dir(e)
  if not dir then return end
  if not id then
    for _, r in ipairs(self:tool_revisions(e)) do
      if not r.current then id = r.id; break end
    end
  end
  if not id then
    self.notice = { text = "no earlier revision of '" .. e.name .. "'", bad = true }
    return
  end
  local r, err = require("toolrevisions").restore(dir, e.name, id)
  if not r then
    self.notice = { text = "could not roll back '" .. e.name .. "': " .. tostring(err), bad = true }
    return
  end
  bog.tools.reload_tools()
  self.test_result = nil
  self.notice = { text = string.format("rolled '%s' back to revision %s; the version it replaced is kept", e.name, id) }
  self:refresh(true)
end

function LibraryView:export_tool(e)
  local path, text = require("toolrevisions").export(e.name, e.def)
  if not path then
    self.notice = { text = "could not export '" .. e.name .. "': " .. tostring(text), bad = true }
    return
  end
  if system and system.set_clipboard then system.set_clipboard(text) end
  self.notice = { text = string.format("exported '%s' to %s (and copied it)", e.name, short_path(path)) }
  core.redraw = true
end

-- One call with sample arguments, on a studio thread: a tool body may wait on a
-- process or the network, and the frame loop must not wait with it.
function LibraryView:test_tool(e)
  local name, args = e.name, require("toolrevisions").sample_args(e.def.input_schema)
  self.test_result = { name = name, running = true }
  self.rev = self.rev + 1
  core.add_thread(function()
    local ok, text, ms = require("toolrevisions").test(name, args)
    self.test_result = { name = name, ok = ok, text = text, ms = ms,
                         args = require("json").encode(args) }
    self.notice = { text = string.format("tested '%s': %s in %.0f ms", name,
      ok and "ok" or "failed", ms), bad = not ok }
    self.rev = self.rev + 1
    core.redraw = true
  end)
  core.redraw = true
end

-- ---------------------------------------------------------------------------
-- Workflow controls (BRAIN-36)
-- ---------------------------------------------------------------------------
--
-- Each is one registry method through learning/inspect.lua, so the registry's
-- generation check, mode controls and authority apply here as everywhere.

local function refusal(why)
  return type(why) == "table" and (why.code or (why.record and why.record.action)) or tostring(why)
end

function LibraryView:workflow_result(e, what, value, why)
  if value then
    local action = type(value) == "table" and value.action
    -- A refusal recorded in the audit ("queued" under review, "off") is not a
    -- failure, but it is not the thing asked for either: say which it was.
    local text = string.format("%s %s: %s", e.key, what, action or "done")
    self.notice = { text = text, bad = (action == "off") or nil }
  else
    self.notice = { text = string.format("%s %s refused: %s", e.key, what, refusal(why)), bad = true }
  end
  self:refresh(true)
end

function LibraryView:workflow_mode(e, mode)
  self:workflow_result(e, "mode " .. mode, require("learning.inspect").set_mode(e.registry, e.id, mode))
end

function LibraryView:workflow_disable(e)
  if not e.active then return end
  self:workflow_result(e, "disable v" .. e.active.version,
    require("learning.inspect").disable(e.registry, e.id, e.active.version, "disabled from the Library"))
end

-- Production qualification (BRAIN-52): runs a plan the host registered for
-- this workflow; Studio only names it, as the control route does.
function LibraryView:workflow_qualify(e, version, plan)
  local record, why = require("learning.inspect").qualify(e.registry, e.id, version, plan)
  if record and not record.qualified then
    local r = record.reasons and record.reasons[1]
    why = { code = "not qualified" .. (r and (": " .. tostring(r.code)) or "") }
    record = nil
  end
  self:workflow_result(e, "qualify v" .. version .. " (" .. plan .. ")", record and { action = "qualified" }, why)
end

function LibraryView:workflow_rollback(e, target)
  self:workflow_result(e, "roll back", require("learning.inspect").rollback(e.registry, e.id, target))
end

-- The version a comparison is against: the one before the active one, or the
-- one before the newest when nothing is active.
local function compare_pair(s)
  local vs = s.versions
  local shown = s.head.version
  if not shown and vs[#vs] then shown = vs[#vs].version end
  local before = s.head.previous
  if not before then
    for i, v in ipairs(vs) do if v.version == shown and i > 1 then before = vs[i - 1].version end end
  end
  return before, shown
end
LibraryView.compare_pair = compare_pair

function LibraryView:workflow_compare(e)
  self.compare = (self.compare ~= e.key) and e.key or nil
  self.rev = self.rev + 1
  core.redraw = true
end

-- ---------------------------------------------------------------------------
-- Detail layout
-- ---------------------------------------------------------------------------
--
-- A row is a list of { colour, text } segments, drawn left to right. Rows are
-- built once per (section, selection, width, revision) and cached: the detail
-- pane can hold a whole tool body, and re-wrapping it sixty times a second for
-- a pane that changes when you click is exactly the cost worth avoiding.

local function seg(color, text) return { { color, text } } end

local function blank(out) out[#out + 1] = seg(style.text, "") end

local FIELD_W = 11

-- A labelled line. The value wraps under itself rather than running off the
-- pane: the values here are paths and provenance, and a path clipped by the
-- window edge is the one that was worth reading.
local function field(out, cols, label, value, color)
  local room = math.max(12, cols - FIELD_W)
  local text = tostring(value)
  local first = true
  local function emit(chunk)
    out[#out + 1] = {
      { style.dim, first and string.format("%-" .. FIELD_W .. "s", label)
        or string.rep(" ", FIELD_W) },
      { color or style.text, chunk },
    }
    first = false
  end
  while #text > room do
    local cut = room
    local sp = text:sub(1, room + 1):match("^.*()%s")
    if sp and sp > room / 2 then cut = sp - 1 end
    emit(text:sub(1, cut))
    text = text:sub(cut + 1):gsub("^%s+", "")
  end
  emit(text)
end

-- Wrap `text` into rows of at most `cols` characters. `hard` breaks anywhere,
-- which is what source code wants; otherwise the break prefers a space.
local function wrap(out, text, color, cols, hard)
  for line in (tostring(text) .. "\n"):gmatch("(.-)\n") do
    local s = line:gsub("\t", "  ")
    while #s > cols do
      local cut = cols
      while cut > 1 and common.is_utf8_cont(s:sub(cut + 1, cut + 1)) do cut = cut - 1 end
      if not hard then
        local sp = s:sub(1, cols + 1):match("^.*()%s")
        if sp and sp > cols / 2 then cut = sp - 1 end
      end
      out[#out + 1] = seg(color, s:sub(1, cut))
      s = s:sub(cut + 1)
      if not hard then s = s:gsub("^%s+", "") end
    end
    out[#out + 1] = seg(color, s)
  end
end

local function when(ts)
  if not ts or ts == 0 then return "unknown" end
  return os.date("%Y-%m-%d %H:%M", ts)
end

function LibraryView:tool_detail(e, cols, head, body)
  field(head, cols, "tool", e.name, style.accent)
  field(head, cols, "kind", e.kind == "generated" and "generated by the agent"
    or (e.kind == "mcp" and ("from the MCP server '" .. (e.def.mcp and e.def.mcp.server or "?") .. "'"))
    or "built in to the harness")
  if e.kind == "generated" then
    local path = self:tool_path(e)
    field(head, cols, "scope", e.scope or "?", style.keyword)
    if e.scope == "session" then
      field(head, cols, "stored", "nowhere -- it dies with this process", style.dim)
    elseif e.scope == "global" then
      field(head, cols, "stored", short_path(path or "?"), style.dim)
      field(head, cols, "reach", "every project on this machine", style.warn)
    else
      field(head, cols, "stored", short_path(path or "?"), style.dim)
      field(head, cols, "project", e.def.project or "?", style.dim)
    end

    local st = e.stat
    if st then
      field(head, cols, "defined", string.format("%s%s%s", when(st.created),
        st.created_session and (" by session " .. st.created_session) or "",
        st.version and (", boggart " .. st.version) or ""))
      if st.git_rev then field(head, cols, "git rev", st.git_rev) end
      local calls = st.calls or 0
      field(head, cols, "used", string.format("%d call%s, %d failure%s%s",
        calls, calls == 1 and "" or "s", st.failures or 0,
        (st.failures or 0) == 1 and "" or "s",
        calls > 0 and string.format(", %.1f ms average", (st.total_ms or 0) / calls) or ""))
      if st.last_used then field(head, cols, "last used", when(st.last_used)) end
    else
      field(head, cols, "defined", "no provenance recorded", style.dim)
    end
    if e.stale then
      blank(head)
      wrap(head, "stale: " .. e.stale, style.warn, cols)
    end
  end

  blank(body)
  wrap(body, e.def.description or "(no description)", style.text, cols)

  local t = self.test_result
  if t and t.name == e.name then
    blank(body)
    if t.running then
      body[#body + 1] = seg(style.dim, "-- test: running --")
    else
      body[#body + 1] = seg(t.ok and style.good or style.error,
        string.format("-- test %s (%.0f ms, args %s) --", t.ok and "passed" or "failed", t.ms or 0, t.args or "{}"))
      wrap(body, t.text or "", style.text, cols, true)
    end
  end

  if e.kind == "generated" then
    local revs = self:tool_revisions(e)
    if #revs > 0 then
      blank(body)
      body[#body + 1] = seg(style.dim, "-- revisions (newest first) --")
      for _, r in ipairs(revs) do
        body[#body + 1] = {
          { r.current and style.accent or style.keyword, r.id },
          { style.dim, string.format("  #%d  %s%s", r.seq, when(r.time), r.current and "  (live)" or "") },
        }
      end
    end
  end

  if e.def.body then
    blank(body)
    body[#body + 1] = seg(style.dim, "-- source --")
    local rows = {}
    wrap(rows, e.def.body, style.inline_code or style.text, cols, true)
    for i, r in ipairs(rows) do
      if i > MAX_SOURCE_ROWS then
        body[#body + 1] = seg(style.dim, string.format("... %d more lines",
          #rows - MAX_SOURCE_ROWS))
        break
      end
      body[#body + 1] = r
    end
  end
end

function LibraryView:skill_detail(e, cols, head, body)
  field(head, cols, "skill", e.name, style.accent)
  field(head, cols, "source", e.origin == "overridden"
    and "overridden by ~/.boggart/lua/skills/" .. e.name .. ".lua"
    or (e.origin == "user" and ("~/.boggart/lua/skills/" .. e.name .. ".lua")
        or (e.origin == "database" and "database"
        or "built in")))
  field(head, cols, "grants", string.format("%d tool pattern%s",
    #e.tools, #e.tools == 1 and "" or "s"))
  blank(head)
  wrap(head, e.description or "", style.text, cols)

  blank(body)
  body[#body + 1] = seg(style.dim, "-- tools granted --")
  local reg = (bog and bog.tools and bog.tools.registry) or {}
  for _, pat in ipairs(e.tools) do
    -- A skill's allowlist is patterns, not names: "mcp__github__*" grants
    -- whatever that server happens to expose today, so the count is the honest
    -- thing to show next to it.
    if pat:sub(-1) == "*" then
      local n, pre = 0, pat:sub(1, #pat - 1)
      for name in pairs(reg) do
        if name:sub(1, #pre) == pre then n = n + 1 end
      end
      body[#body + 1] = {
        { style.keyword, pat },
        { style.dim, string.format("   (%d matching tool%s now)", n, n == 1 and "" or "s") },
      }
    else
      -- Some grants name tools that only exist in a particular mode. The swarm
      -- messaging and orchestration tools (send/publish/subscribe/inbox/spawn/
      -- await/threads) are registered when swarm mode starts, so a skill that
      -- grants them looks broken in a plain window when it is not -- the tool
      -- is real, it just is not loaded right now.
      local SWARM_ONLY = {
        send = true, publish = true, subscribe = true, inbox = true,
        spawn = true, await = true, threads = true,
      }
      local d = reg[pat]
      local desc = SWARM_ONLY[pat] and "   (swarm tool -- loaded in swarm mode)"
        or "   (no such tool)"
      local colour = d and style.text or (SWARM_ONLY[pat] and style.dim or style.error)
      if d then
        local room = math.max(0, cols - #pat - 3)
        desc = d.description or ""
        if #desc > room then desc = desc:sub(1, math.max(0, room - 3)) .. "..." end
        desc = "   " .. desc
      end
      body[#body + 1] = {
        { colour, pat },
        { style.dim, desc },
      }
    end
  end

  if e.instructions ~= "" then
    blank(body)
    body[#body + 1] = seg(style.dim, "-- instructions --")
    wrap(body, e.instructions, style.text, cols)
  end
end

function LibraryView:memory_detail(e, cols, head, body)
  field(head, cols, "memory", e.title, style.accent)
  field(head, cols, "size", string.format("%d bytes", #e.body))
  blank(body)
  wrap(body, e.body, style.text, cols)
end

function LibraryView:mcp_detail(e, cols, head, body)
  field(head, cols, "server", e.server, style.accent)
  local state = e.state
  if e.state == "connected" then state = state .. " (" .. #e.tools .. " tools)" end
  field(head, cols, "state", state, (e.state == "connected") and style.good or style.warn)
  field(head, cols, "here", e.off and "switched off in this project" or "on in this project",
    e.off and style.warn or style.dim)
  if e.source then field(head, cols, "source", e.source) end
  if e.where then field(head, cols, "runs", e.where, style.dim) end
  if e.reason then field(head, cols, "reason", e.reason, style.dim) end
  blank(head)
  wrap(head, "Its tools register as mcp__" .. e.server .. "__<tool>, so skills can grant the "
    .. "whole server with mcp__" .. e.server .. "__*. Switching it off for this project "
    .. "writes mcp.servers in .boggart/project.json; turns here then neither see nor call it.",
    style.dim, cols)

  local reg = (bog and bog.tools and bog.tools.registry) or {}
  blank(body)
  for _, name in ipairs(e.tools) do
    local d = reg[name]
    body[#body + 1] = seg(style.keyword, name)
    if d and d.description then
      wrap(body, (d.description:gsub("^%[[^%]]*%]%s*", "")), style.dim, cols)
    end
  end
end

function LibraryView:role_detail(e, cols, head, body)
  local r = e.role
  field(head, cols, "role", r.name, style.accent)
  field(head, cols, "version", "v" .. r.version)
  field(head, cols, "teams", r.teams and table.concat(r.teams, ", ") or (r.owner and "private" or "everyone here"))
  if r.model then field(head, cols, "model", r.model) end
  if r.agent then field(head, cols, "agent", r.agent) end
  if r.source == "team" then field(head, cols, "source", "team binding, by " .. tostring(r.owner), style.dim) end
  local here = bog and bog.session and bog.session.role == r.name
  field(head, cols, "this chat", here and "runs as this role" or "does not run as it", here and style.good or style.dim)
  blank(body)
  if #r.members == 0 then wrap(body, "No members: a chat running as it is offered nothing.", style.dim, cols) end
  for _, kind in ipairs({ { "skills", r.skills }, { "tools", r.tools }, { "MCP servers", r.mcp }, { "memory scopes", r.memory } }) do
    if #kind[2] > 0 then
      body[#body + 1] = seg(style.dim, "-- " .. kind[1] .. " --")
      for _, n in ipairs(kind[2]) do body[#body + 1] = seg(style.text, n) end
      blank(body)
    end
  end
end

function LibraryView:team_detail(e, cols, head, body)
  field(head, cols, "team", e.key, style.accent)
  field(head, cols, "roles", #e.roles > 0 and table.concat(e.roles, ", ") or "none")
  blank(body)
  body[#body + 1] = seg(style.dim, "-- members --")
  if #e.members == 0 then body[#body + 1] = seg(style.dim, "none") end
  for _, m in ipairs(e.members) do body[#body + 1] = seg(style.text, m) end
end

function LibraryView:pack_detail(e, cols, head, body)
  local r = e.row
  field(head, cols, "pack", r.id, style.accent)
  field(head, cols, "version", tostring(r.version))
  if r.project then field(head, cols, "project", r.project) end
  local on
  for _, x in ipairs(self.packs) do if x.row.id == r.id and x.row.project == r.project and x.row.active then on = x.row end end
  field(head, cols, "state", r.active and "on" or (on and ("off; " .. on.version .. " is on") or "off"),
    r.active and style.good or style.dim)
  local sig = r.signature
  field(head, cols, "author", sig and (sig.principal .. (sig.trusted and "" or " (their key is not recorded here)"))
    or "unknown: it is not signed", sig and sig.trusted and style.text or style.warn)
  if e.bad then
    field(head, cols, "refused", pack_text(e.bad, 400), style.error)
    return
  end
  local t = r.trust
  if e.trusted then
    field(head, cols, "trust", t.blessed_by and ("trusted by " .. t.blessed_by .. ", " .. when(t.blessed_at))
      or "trusted: you signed it", style.good)
  else
    field(head, cols, "trust", "not trusted: it is held to what it asks for", style.warn)
  end
  local n = r.brings or {}
  local brings = {}
  for _, k in ipairs({ "skills", "tools", "workflows", "hooks" }) do
    if (n[k] or 0) > 0 then brings[#brings + 1] = n[k] .. " " .. (n[k] == 1 and k:sub(1, -2) or k) end
  end
  field(head, cols, "brings", #brings > 0 and table.concat(brings, ", ") or "nothing to switch on")
  if e.about ~= "" then blank(head); wrap(head, e.about, style.text, cols) end
  blank(head)
  head[#head + 1] = seg(style.dim, r.capabilities and "-- it asks for --"
    or (e.trusted and "-- it does not say what it asks for --" or "-- it asks for nothing beyond its own tools --"))
  if r.capabilities then
    for _, a in ipairs(pack_asks(r.capabilities)) do
      field(head, cols, a[1], a[2], a[3] and style.keyword or style.dim)
    end
  end

  local v = self.pack_review
  if v and v.key == e.key then
    blank(body)
    local rows = {}
    for line in (v.text .. "\n"):gmatch("(.-)\n") do
      local c = line:sub(1, 1)
      wrap(rows, line, c == "+" and style.good or (c == "-" and style.error or style.text), cols, true)
      if #rows > PACK_REVIEW_ROWS then break end
    end
    v.long = #rows > PACK_REVIEW_ROWS
    if v.long then
      wrap(body, "It is too long to read here. In a terminal: boggart pack review "
        .. (r.name and (r.id .. " --project " .. r.project) or (r.id .. "@" .. r.version)), style.warn, cols)
    else
      body[#body + 1] = seg(style.dim, "-- what it holds --")
      for _, row in ipairs(rows) do body[#body + 1] = row end
      blank(body)
      if v.refused then wrap(body, "You cannot trust it from here. " .. pack_text(v.refused, 300), style.warn, cols)
      elseif not e.trusted then
        wrap(body, "Trusting it gives it the authority of your own tools: your permission rules, and no longer "
          .. "only what it asks for. It covers this version and no other.", style.text, cols)
      end
    end
  end
end

local function cost_line(c)
  if c.verdict == "not evaluated" then return "not evaluated" end
  local num = require("learning.inspect").num
  local unit = c.unit and (" " .. c.unit) or ""
  return string.format("%s total%s; %s/task vs %s by hand", num(c.total_cost), unit,
    num(c.per_task), num(c.baseline_per_task))
end

function LibraryView:workflow_detail(e, cols, head, body)
  local I = require("learning.inspect")
  local s = e.summary
  field(head, cols, "workflow", e.id, style.accent)
  field(head, cols, "project", e.project, style.dim)
  field(head, cols, "mode", s.mode or "?", s.mode == "auto" and style.warn or style.keyword)
  if e.active then
    field(head, cols, "active", string.format("v%s (generation %d%s)", e.active.version,
      s.head.generation or 0, (s.head.percent or 100) < 100 and (", " .. s.head.percent .. "% rollout") or ""))
  else
    field(head, cols, "active", "nothing -- no version is in service", style.dim)
  end
  if s.head.previous then field(head, cols, "previous", "v" .. s.head.previous) end
  local c = e.active and e.active.costs
  if c then
    field(head, cols, "status", c.verdict,
      (c.verdict == "saving") and style.good or style.warn)
    field(head, cols, "cost", cost_line(c))
    if c.complete then
      field(head, cols, "amortized", string.format("%s/task vs %s by hand over %s tasks",
        I.num(c.amortized_per_task), I.num(c.baseline_amortized_per_task), I.num(c.horizon)))
      field(head, cols, "saved", string.format("%s (%d verified outcome%s, learning cost %s counted)",
        I.num(c.saved), c.outcomes.verified, c.outcomes.verified == 1 and "" or "s", I.num(c.learning_cost)),
        c.saved > 0 and style.good or style.warn)
      if c.break_even_tasks then field(head, cols, "break-even", I.num(c.break_even_tasks) .. " tasks") end
    end
    if c.outcomes.failed > 0 or c.outcomes.uncertain > 0 then
      field(head, cols, "not counted", string.format("%d failed, %d uncertain", c.outcomes.failed, c.outcomes.uncertain), style.warn)
    end
    if c.unknowns and #c.unknowns > 0 then
      field(head, cols, "unknown", table.concat(c.unknowns, ", "), style.warn)
    end
  end

  blank(body)
  body[#body + 1] = seg(style.dim, "-- versions --")
  for i = #s.versions, 1, -1 do
    local v = s.versions[i]
    local vc = v.costs
    body[#body + 1] = {
      { v.active and style.accent or style.keyword, "v" .. v.version },
      { style.text, "  " .. v.state },
      { (vc.verdict == "saving") and style.good or style.dim, "  " .. vc.verdict },
      { style.dim, "  " .. cost_line(vc) .. (vc.outcomes.uncertain > 0
          and string.format("  (%d uncertain)", vc.outcomes.uncertain) or "") },
    }
    if not vc.eligible and #vc.reasons > 0 then
      wrap(body, "    not eligible: " .. table.concat(vc.reasons, ", "), style.dim, cols)
    end
  end

  -- The same component table and per-example reasons `boggart learning show`
  -- prints, so the pane explains its headline cost the way the CLI does
  -- instead of the two drifting apart.
  local av = e.active
  if av and av.breakdown then
    local bd = av.breakdown
    blank(body)
    body[#body + 1] = seg(style.dim, string.format("-- cost of v%s (%s): candidate / baseline / delta --",
      av.version, bd.unit or "?"))
    for _, row in ipairs(bd.rows) do
      if row.candidate or row.baseline then
        local worse = row.delta and row.delta > 0
        body[#body + 1] = {
          { style.text, string.format("  %-9s %-12s", row.kind, row.component) },
          { style.dim, string.format(" %10s %10s", I.num(row.candidate), I.num(row.baseline)) },
          { worse and style.warn or style.good, string.format(" %10s", I.num(row.delta)) },
        }
      end
    end
    body[#body + 1] = { { style.keyword, string.format("  %-22s", "total") },
      { style.text, string.format(" %10s %10s", I.num(bd.totals.candidate), I.num(bd.totals.baseline)) } }
    if av.examples and #av.examples > 0 then
      body[#body + 1] = seg(style.dim, "-- examples --")
      for _, ex in ipairs(av.examples) do
        local good = ex.verified and ex.status ~= "uncertain"
        body[#body + 1] = { { style.text, "  " .. tostring(ex.id) },
          { good and style.good or style.warn, "  " .. tostring(ex.reason) } }
      end
    end
  end

  blank(body)
  body[#body + 1] = seg(style.dim, "-- why it ran --")
  if #s.runs == 0 then body[#body + 1] = seg(style.dim, "no runs yet") end
  -- Read here, not with the list: it is several queries per run, and only the
  -- workflow being looked at needs them.
  I.attach_evidence(s)
  for _, r in ipairs(s.runs) do
    body[#body + 1] = { { style.text, r.run_id }, { style.dim, "  pinned v" .. tostring(r.version) .. " at admission" } }
    for _, l in ipairs(I.evidence_lines(r.evidence)) do wrap(body, "    " .. l, style.dim, cols) end
  end
  for _, h in ipairs(s.history) do
    local what = h.action .. (h.version and (" v" .. h.version) or "") .. (h.mode and (" " .. h.mode) or "")
    local why = h.authority and ("  authority " .. h.authority) or (h.reason and ("  " .. h.reason) or "")
    body[#body + 1] = { { style.keyword, "#" .. tostring(h.sequence) .. " " .. what }, { style.dim, why } }
  end

  local before, shown = compare_pair(s)
  if self.compare == e.key and before and shown then
    local ok, d = pcall(I.compare, e.registry, e.id, before, shown)
    blank(body)
    body[#body + 1] = seg(style.dim, string.format("-- v%s -> v%s --", before, shown))
    if ok then
      if d.unchanged then body[#body + 1] = seg(style.dim, "(same source)") end
      for _, l in ipairs(d.hunk) do
        local col = l[1] == "+" and style.good or (l[1] == "-" and style.error or style.text)
        body[#body + 1] = seg(col, l[1] .. " " .. tostring(l[2]))
      end
    else
      body[#body + 1] = seg(style.error, tostring(d))
    end
  elseif shown then
    local ok, src = pcall(I.source, e.registry, e.id, shown)
    if ok then
      blank(body)
      body[#body + 1] = seg(style.dim, "-- outline (click to jump) --")
      if src.outline_error then
        body[#body + 1] = seg(style.warn, "outline unavailable: " .. tostring(src.outline_error.code))
      elseif #src.outline == 0 then
        body[#body + 1] = seg(style.dim, "no functions, steps or calls")
      end
      for _, it in ipairs(src.outline) do
        body[#body + 1] = {
          { style.dim, string.format("%4d  %s", it.line, ("  "):rep(it.depth)) },
          { style.keyword, string.format("%-8s ", it.kind) },
          { style.accent, it.name },
          jump = { key = e.key .. "@" .. shown, line = it.line, end_line = it.end_line },
        }
      end
      blank(body)
      body[#body + 1] = seg(style.dim, string.format("-- v%s source, %d step%s --", shown,
        #src.steps, #src.steps == 1 and "" or "s"))
      local marks = {}
      for _, st in ipairs(src.steps) do marks[st.line] = st end
      local n = 0
      for line in (src.source .. "\n"):gmatch("(.-)\n") do
        -- Not cut at MAX_SOURCE_ROWS: every outline entry must have a line to
        -- land on, and evaluation refuses a source over 256 KB.
        n = n + 1
        local st = marks[n]
        body[#body + 1] = {
          source = { key = e.key .. "@" .. shown, line = n },
          { st and style.accent or style.dim, string.format("%4d%s ", n, st and ">" or " ") },
          { style.inline_code or style.text, line },
        }
      end
    end
  end
end

function LibraryView:detail(cols)
  local e = self:selected()
  local key = string.format("%s\0%s\0%d\0%d", self.section,
    tostring(self.sel[self.section]), cols, self.rev)
  local c = self._detail
  if c and c.key == key then return c.head, c.body end

  local head, body = {}, {}
  if not e then
    head[#head + 1] = seg(style.dim, self.section == "packs" and self.packs_error
      or (self.section == "packs" and self.packs_loading and "reading the packs" or "nothing here yet"))
  elseif self.section == "tools" then
    self:tool_detail(e, cols, head, body)
  elseif self.section == "skills" then
    self:skill_detail(e, cols, head, body)
  elseif self.section == "memory" then
    self:memory_detail(e, cols, head, body)
  elseif self.section == "workflows" then
    self:workflow_detail(e, cols, head, body)
  elseif self.section == "roles" then
    self:role_detail(e, cols, head, body)
  elseif self.section == "teams" then
    self:team_detail(e, cols, head, body)
  elseif self.section == "packs" then
    self:pack_detail(e, cols, head, body)
  else
    self:mcp_detail(e, cols, head, body)
  end
  self._detail = { key = key, head = head, body = body }
  return head, body
end

-- ---------------------------------------------------------------------------
-- Mouse
-- ---------------------------------------------------------------------------
--
-- Hit rects are rebuilt by draw() every frame and tested here, the same
-- arrangement the agent panel uses: one layout, so the two cannot drift.

function LibraryView:on_mouse_moved(x, y, dx, dy)
  LibraryView.super.on_mouse_moved(self, x, y, dx, dy)
  self.mouse = { x = x, y = y }
  local item = widgets.hit(self.hits, x, y)
  local was = self.hover
  self.hover = item and item.id or nil
  if was ~= self.hover then core.redraw = true end
  self.cursor = "arrow"
end

function LibraryView:on_mouse_pressed(button, x, y, clicks)
  if LibraryView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local item = widgets.hit(self.hits, x, y)
  -- Clicking outside the search box takes the keyboard back, so the next
  -- keystroke does not silently extend a query you have stopped thinking about.
  if not (item and item.id == "search") then self.searching = false end
  if item and item.action then item.action() end
  core.redraw = true
  return true
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------

function LibraryView:draw()
  self:draw_background(style.background)
  local font = style.code_font
  local lh = font:get_height() * config.line_height
  local pad, vpad = style.padding.x, style.padding.y
  local charw = font:get_width("0")
  local voff = (lh - font:get_height()) / 2
  local bh = widgets.height(font)
  self.hits = {}

  local function add(hit, id, action)
    hit.item = { id = id, action = action }
    self.hits[#self.hits + 1] = hit
  end
  local function hovered(x, y, w, h)
    return self.mouse and widgets.inside({ x = x, y = y, w = w, h = h },
                                         self.mouse.x, self.mouse.y)
  end

  -- ---- header: sections, the search box, then the section signpost --------
  local top = self.position.y
  local x0 = self.position.x + pad
  local full = self.size.x - pad * 2

  -- The signpost for the current section, wrapped to the full width and computed
  -- before the header rect so the rect is tall enough to hold it. Fixed in the
  -- header rather than scrolled with the list, because "what is a skill" should
  -- not scroll away the moment you look at one.
  local ex_cols = math.max(20, math.floor(full / charw))
  local ex_rows = {}
  local explain = EXPLAIN[self.section] or ""
  if self.section == "packs" and require("core.threadstore").session() then explain = explain .. EXPLAIN_JOINED end
  wrap(ex_rows, explain, style.dim, ex_cols)

  local tabs = {}
  for _, s in ipairs(SECTIONS) do
    tabs[#tabs + 1] = { label = string.format("%s (%d)", LABEL[s], #(self.data[s] or {})),
                        active = self.section == s, id = s }
  end
  -- Refresh is pinned right, so the tabs get an explicit limit: without one a
  -- narrow window laid the last tab under Refresh, and widgets.hit answers with
  -- whichever rect was registered first -- the tab -- so clicking Refresh
  -- changed section instead.
  local rl = "Refresh"
  local rw = widgets.width(font, rl)
  local rx = self.position.x + self.size.x - pad - rw
  -- Tabs that do not fit beside Refresh go on a further row: a section must be
  -- reachable at any width.
  local _, tabs_bottom = widgets.wrap_layout(font, tabs, x0, top + vpad, rx - style.padding.x)
  local tabs_h = tabs_bottom - top - vpad

  local header_h = tabs_h + bh + vpad * 4 + #ex_rows * lh + vpad / 2
  renderer.draw_rect(self.position.x, top, self.size.x, header_h, style.background2)
  renderer.draw_rect(self.position.x, top + header_h - 1, self.size.x, 1, style.divider)

  for _, hit in ipairs(widgets.wrap_row(font, tabs, x0, top + vpad, self.mouse,
                                   rx - style.padding.x)) do
    local id = hit.item.id
    add(hit, id, function() self:set_section(id) end)
  end

  add(widgets.button(font, rl, rx, top + vpad,
        { w = rw, dim = true, hover = hovered(rx, top + vpad, rw, bh) }),
      "refresh", function() self:refresh(true) end)

  -- The search box. Typing anywhere in the view lands here, so it is focused by
  -- use rather than by ceremony; the border says whether it has the keyboard.
  local sy = top + vpad * 2 + tabs_h
  local sh = bh
  renderer.draw_rect(x0, sy, full, sh, style.background)
  local border = self.searching and style.accent or style.divider
  renderer.draw_rect(x0, sy, full, 1, border)
  renderer.draw_rect(x0, sy + sh - 1, full, 1, border)
  renderer.draw_rect(x0, sy, 1, sh, border)
  renderer.draw_rect(x0 + full - 1, sy, 1, sh, border)
  local shown, scol = self.query, style.text
  local placeholder = shown == "" and not self.searching
  if placeholder then
    shown = (self.section == "memory")
      and "type to search memory, enter to run it (FTS5)"
      or  "type to filter"
    scol = style.dim
  end
  common.draw_text(font, scol, shown, "left", x0 + pad / 2, sy, full - pad, sh)
  -- Caret as a drawn bar, not a "|" spliced into the text (see sidebarview.lua).
  if self.searching then
    local cx = x0 + pad / 2 + (placeholder and 0 or font:get_width(shown))
    renderer.draw_rect(cx, sy + (sh - lh) / 2 + 2, math.max(1, SCALE), lh - 4,
      style.caret or style.text)
  end
  add({ x = x0, y = sy, w = full, h = sh }, "search", function()
    self.searching = true
  end)

  -- The section signpost, drawn under the search box. Each row is a single
  -- coloured segment (see wrap), so one draw_text per line is enough.
  local ey = sy + sh + vpad / 4
  for _, r in ipairs(ex_rows) do
    common.draw_text(font, r[1][1], r[1][2], "left", x0, ey, full, lh)
    ey = ey + lh
  end

  -- ---- panes ---------------------------------------------------------------
  local body_top = top + header_h
  local body_bottom = self.position.y + self.size.y
  if self.notice then body_bottom = body_bottom - lh - vpad end

  local list_w = math.max(18 * charw, math.min(34 * charw, (self.size.x - pad * 3) * 0.36))
  local lx = self.position.x + pad
  local dx = lx + list_w + pad
  local dw = self.position.x + self.size.x - pad - dx
  local dcols = math.max(20, math.floor(dw / charw))
  renderer.draw_rect(dx - pad / 2, body_top, 1, body_bottom - body_top, style.divider)

  local function visible(yy) return yy + lh > body_top and yy < body_bottom end
  -- a row that is half scrolled out is cut at the header, not drawn over it
  core.push_clip_rect(self.position.x, body_top, self.size.x, math.max(0, body_bottom - body_top))

  -- ---- the list ------------------------------------------------------------
  local list = self:list()
  local sel = self.sel[self.section]
  local y = body_top + vpad - self.scroll.y
  local list_chars = math.max(8, math.floor((list_w - pad) / charw))

  if #list == 0 then
    common.draw_text(font, style.dim, "(nothing)", "left", lx, y, list_w, lh)
    y = y + lh
  end
  for i, e in ipairs(list) do
    if visible(y) then
      local is_sel = (e.key == sel)
      if is_sel then
        renderer.draw_rect(lx, y, list_w, lh, style.selection)
      elseif hovered(lx, y, list_w, lh) then
        renderer.draw_rect(lx, y, list_w, lh, style.line_highlight)
      end

      -- Right-hand tag: the one fact that distinguishes entries of a kind.
      local tag = ""
      if self.section == "tools" then
        tag = e.stale and "stale" or (SCOPE_TAG[e.scope] or (e.kind == "mcp" and "mcp") or "core")
      elseif self.section == "skills" then
        tag = (e.origin == "built-in") and "" or e.origin
      elseif self.section == "workflows" then
        tag = e.active and ("v" .. e.active.version) or "off"
      elseif self.section == "roles" then
        tag = "v" .. e.role.version
      elseif self.section == "teams" then
        tag = tostring(#e.members)
      elseif self.section == "packs" then
        tag = e.bad and "refused" or (e.row.active and "on" or "off")
      elseif self.section == "mcp" then
        tag = e.off and "off here" or (e.state == "connected" and tostring(#e.tools) or e.state)
      end

      local label = e.key
      local room = list_chars - (#tag > 0 and (#tag + 1) or 0)
      if #label > room then label = label:sub(1, math.max(1, room - 1)) .. "~" end

      local col = style.text
      if self.section == "tools" then
        if e.stale then col = style.warn
        elseif e.kind == "built-in" then col = style.dim
        elseif e.kind == "mcp" then col = style.keyword end
      elseif self.section == "packs" then
        if e.bad then col = style.error elseif not e.trusted then col = style.warn end
      end
      common.draw_text(font, is_sel and style.accent or col, label, "left",
        lx + pad / 4, y, list_w, lh)
      if tag ~= "" then
        common.draw_text(font, e.stale and style.warn or style.dim, tag, "right",
          lx, y, list_w - pad / 2, lh)
      end
      add({ x = lx, y = y, w = list_w, h = lh }, "row" .. i,
          function() self:select(e.key) end)
    end
    y = y + lh
  end
  local list_bottom = y

  -- ---- the detail ----------------------------------------------------------
  local head, body = self:detail(dcols)
  local dy = body_top + vpad - self.scroll.y

  -- Where each source line sits in the scrolled content, for the outline's
  -- jumps. The outline is laid out above the source, so a jump reads this when
  -- clicked, by which time the whole pane has been measured.
  local source_y = {}
  local outlined = 0

  local function draw_rows(rows, yy)
    for _, row in ipairs(rows) do
      if row.source then source_y[row.source.line] = yy + self.scroll.y end
      if row.jump then outlined = outlined + 1 end
      if visible(yy) then
        local tx = dx
        local at, to = self.jumped, row.source
        if at and to and at.key == to.key and to.line >= at.line and to.line <= at.end_line then
          renderer.draw_rect(dx, yy, dw, lh, style.line_highlight)
        end
        if row.jump then
          if hovered(dx, yy, dw, lh) then renderer.draw_rect(dx, yy, dw, lh, style.line_highlight) end
          add({ x = dx, y = yy, w = dw, h = lh }, "wf-outline-" .. outlined, function()
            self.jumped = row.jump
            local target = source_y[row.jump.line]
            if target then self.scroll.to.y = math.max(0, target - body_top - vpad) end
            core.redraw = true
          end)
        end
        for _, s in ipairs(row) do
          tx = renderer.draw_text(font, s[2], tx, yy + voff, s[1])
        end
      end
      yy = yy + lh
    end
    return yy
  end

  dy = draw_rows(head, dy)

  -- Actions sit between the header and the body, high enough that deleting a
  -- tool never means scrolling past its own source to find the button.
  -- A row of buttons that stacks one per line when it would not fit: widgets.row
  -- clips, and a clipped button cannot be clicked.
  local function buttons(items, on)
    local total = 0
    for _, it in ipairs(items) do total = total + widgets.width(font, it.label) + style.padding.x * widgets.GAP end
    local rows = (total > dw) and {} or { items }
    if total > dw then for _, it in ipairs(items) do rows[#rows + 1] = { it } end end
    for _, r in ipairs(rows) do
      if visible(dy) then
        for _, hit in ipairs(widgets.row(font, r, dx, dy, self.mouse)) do
          local id = hit.item.id
          add(hit, id, function() on(id) end)
        end
      end
      dy = dy + bh
    end
  end

  local e = self:selected()
  if e and self.section == "tools" and e.kind == "generated" then
    dy = dy + vpad
    local scope = e.scope or "global"
    local path = self:tool_path(e)
    local items = {
      { label = "Test", id = "tool-test" },
      { label = "Export", id = "tool-export" },
    }
    for _, r in ipairs(self:tool_revisions(e)) do
      if not r.current then
        items[#items + 1] = { label = "Roll back to " .. r.id, id = "tool-rollback" }
        break
      end
    end
    buttons(items, function(id)
      if id == "tool-test" then self:test_tool(e)
      elseif id == "tool-export" then self:export_tool(e)
      else self:rollback_tool(e) end
    end)
    dy = dy + vpad / 2
    if self.confirm == e.name then
      -- The confirmation names the scope and the file, because "are you sure"
      -- on its own does not tell you what you are about to lose.
      if visible(dy) then
        common.draw_text(font, style.error, (scope == "global")
          and "This removes the tool from EVERY project on this machine."
          or  ("This removes the " .. scope .. " tool."),
          "left", dx, dy, dw, lh)
      end
      dy = dy + lh
      if visible(dy) then
        if path then
          -- Truncated from the left: the end of a path is the part that says
          -- which file this is.
          local shown = short_path(path)
          if #shown > dcols then shown = "..." .. shown:sub(#shown - dcols + 4) end
          common.draw_text(font, style.dim, shown, "left", dx, dy, dw, lh)
        else
          common.draw_text(font, style.dim, "(session tool: nothing on disk)",
            "left", dx, dy, dw, lh)
        end
      end
      dy = dy + lh + vpad / 2
      if visible(dy) then
        for _, hit in ipairs(widgets.row(font, {
          { label = "Delete the " .. scope .. " tool '" .. e.name .. "'",
            tone = style.error, id = "do-delete" },
          { label = "Cancel", id = "cancel-delete" },
        }, dx, dy, self.mouse)) do
          local id = hit.item.id
          add(hit, id, function()
            if id == "do-delete" then self:delete_tool(e) else self.confirm = nil end
          end)
        end
      end
      dy = dy + bh
    else
      local del = { label = "Delete the " .. scope .. " tool...", id = "ask-delete" }
      local open = path and { label = "Open the file", id = "open" } or nil
      -- widgets.row clips rather than wraps, and a clipped "Open the file" is a
      -- control you cannot click. In a narrow pane they stack instead.
      local rows = { { del, open } }
      if open and widgets.width(font, del.label) + widgets.width(font, open.label)
          + style.padding.x * widgets.GAP > dw then
        rows = { { del }, { open } }
      end
      for _, r in ipairs(rows) do
        if visible(dy) then
          for _, hit in ipairs(widgets.row(font, r, dx, dy, self.mouse)) do
            local id = hit.item.id
            add(hit, id, function()
              if id == "ask-delete" then
                self.confirm = e.name
              else
                core.root_view:open_doc(core.open_doc(path))
              end
            end)
          end
        end
        dy = dy + bh
      end
    end
    dy = dy + vpad
  end

  -- A learned workflow: its mode, and disable / roll back / compare (BRAIN-36).
  if e and self.section == "workflows" then
    dy = dy + vpad
    local s = e.summary
    local modes = {}
    for _, m in ipairs({ "auto", "review", "off" }) do
      modes[#modes + 1] = { label = (s.mode == m and "* " or "") .. "Mode " .. m, id = "wf-mode-" .. m,
        tone = (m == "auto") and style.warn or nil }
    end
    buttons(modes, function(id) self:workflow_mode(e, id:match("^wf%-mode%-(%a+)$")) end)
    local acts = {}
    if e.active and e.active.state ~= "disabled" then
      acts[#acts + 1] = { label = "Disable v" .. e.active.version, id = "wf-disable", tone = style.error }
    end
    if s.head.previous then acts[#acts + 1] = { label = "Roll back to v" .. s.head.previous, id = "wf-rollback" } end
    if compare_pair(s) then
      acts[#acts + 1] = { label = self.compare == e.key and "Show source" or "Compare versions", id = "wf-compare" }
    end
    -- The newest evaluated version can be qualified by any plan the host
    -- registered; a version past evaluation keeps the record it was activated on.
    local evaluated
    for _, v in ipairs(s.versions) do if v.state == "evaluated" then evaluated = v end end
    local quals = {}
    if evaluated then
      for i, plan in ipairs(s.plans or {}) do
        quals[i] = plan
        acts[#acts + 1] = { label = "Qualify v" .. evaluated.version .. " (" .. plan .. ")", id = "wf-qualify-" .. i }
      end
    end
    if #acts > 0 then
      buttons(acts, function(id)
        local qi = tonumber(id:match("^wf%-qualify%-(%d+)$"))
        if qi then self:workflow_qualify(e, evaluated.version, quals[qi])
        elseif id == "wf-disable" then self:workflow_disable(e)
        elseif id == "wf-rollback" then self:workflow_rollback(e)
        else self:workflow_compare(e) end
      end)
    end
    dy = dy + vpad
  end

  -- An MCP server: switch it off or on for this project (BMUX-224).
  if e and self.section == "mcp" and e.root then
    dy = dy + vpad
    if visible(dy) then
      for _, hit in ipairs(widgets.row(font, {
        { label = e.off and "Enable in this project" or "Disable in this project",
          tone = (not e.off) and style.warn or nil, id = "mcp-toggle" },
      }, dx, dy, self.mouse)) do
        add(hit, "mcp-toggle", function() self:toggle_mcp(e) end)
      end
    end
    dy = dy + bh + vpad
  end

  -- A pack: on, off, back a version, and what it holds (BSTUD-102). Each button
  -- acts on the row it was drawn for.
  if e and self.section == "packs" and not e.bad then
    dy = dy + vpad
    local r, acts, older = e.row, {}, nil
    if not r.project then
      if r.active then
        for _, x in ipairs(self.packs) do
          if x.row.id == r.id and not x.row.project and not x.bad and x ~= e then
            if require("extensions.loader").compare(x.row.version, r.version) < 0 then older = x end
          end
        end
        acts[#acts + 1] = { label = "Switch off", id = "pack-off", tone = style.warn }
        if older then acts[#acts + 1] = { label = "Back to " .. older.row.version, id = "pack-back" } end
      else
        acts[#acts + 1] = { label = "Switch on " .. r.version, id = "pack-on" }
      end
    end
    if not e.trusted then acts[#acts + 1] = { label = "Read what it holds", id = "pack-read" }
    elseif r.trust.blessed_by then acts[#acts + 1] = { label = "Take back trust", id = "pack-untrust", tone = style.warn } end
    local ask = self.pack_ask
    if ask and ask.key == e.key then
      for _, p in ipairs(ask.held) do
        local rows = {}
        wrap(rows, p.id .. " " .. p.version .. " is not trusted. Once on, it is held to what it asks for:", style.warn, dcols)
        for _, a in ipairs(pack_asks(p.capabilities)) do field(rows, dcols, a[1], a[2], a[3] and style.keyword or style.dim) end
        dy = draw_rows(rows, dy)
      end
      dy = dy + vpad / 2
      acts = { { label = "Switch it on", id = "pack-on-held", tone = style.warn }, { label = "Cancel", id = "pack-cancel" } }
    end
    buttons(acts, function(id)
      if id == "pack-off" then self:pack_disable(e)
      elseif id == "pack-back" then self:pack_switch(older)
      elseif id == "pack-on" then self:pack_switch(e)
      elseif id == "pack-on-held" then self:pack_switch(e, ask)
      elseif id == "pack-read" then self:pack_read(e)
      elseif id == "pack-untrust" then self:pack_untrust(e)
      else self.pack_ask = nil end
    end)
    dy = dy + vpad
  end

  dy = draw_rows(body, dy)

  -- Under the last line of the review, so it is reached by going past all of it.
  local review = self.pack_review
  if e and review and review.key == e.key and not (e.trusted or review.long or review.refused) then
    dy = dy + vpad
    buttons({ { label = "Trust " .. e.row.id .. " " .. e.row.version, id = "pack-trust", tone = style.warn } },
      function() self:pack_trust(e, review) end)
    dy = dy + vpad
  end

  core.pop_clip_rect()

  -- ---- notice --------------------------------------------------------------
  if self.notice then
    local ny = self.position.y + self.size.y - lh - vpad / 2
    renderer.draw_rect(self.position.x, ny - vpad / 2, self.size.x, 1, style.divider)
    local text = self.notice.text
    local room = math.floor(full / charw)
    if #text > room then text = text:sub(1, math.max(1, room - 3)) .. "..." end
    common.draw_text(font, self.notice.bad and style.error or style.good,
      text, "left", x0, ny, full, lh)
  end

  -- Measured from the top of the VIEW, not body_top: clamp_scroll_position
  -- subtracts the whole view height, so measuring from body_top left the
  -- maximum scroll short by the header and the last entries unreachable.
  self.content_height = math.max(list_bottom, dy) + self.scroll.y
    - self.position.y + vpad * 2
  self:draw_scrollbar()
end

-- ---------------------------------------------------------------------------
-- Keys
-- ---------------------------------------------------------------------------
--
-- lite routes key presses through the keymap to *commands*; a plain View's
-- on_key_pressed is never called (only on_text_input reaches one). So the
-- search box's enter, escape and backspace are commands whose predicate is
-- "this view, with the search box focused". keymap.add prepends, so they are
-- tried before command:submit and doc:newline and fall through to them
-- everywhere else. Guarded because command.add asserts on a duplicate name and
-- this module can be required again after a reload.

local function in_library()
  local v = core.active_view
  return (v and v.is and v:is(LibraryView)) and true or false
end

-- Enter and backspace only mean something while the box has the keyboard, so
-- they fall through when it does not. Escape is different: committing a search
-- takes the focus away, and "escape clears the search" has to keep working
-- afterwards or the only way back to the full list is to delete the query by
-- hand.
local function typing()
  return in_library() and core.active_view.searching and true or false
end

if not command.map["library:search-commit"] then
  command.add(typing, {
    ["library:search-commit"] = function() core.active_view:commit_search() end,
    ["library:search-backspace"] = function() core.active_view:backspace() end,
  })
  command.add(in_library, {
    ["library:search-cancel"] = function() core.active_view:cancel_search() end,
  })
  keymap.add {
    ["return"] = "library:search-commit",
    ["escape"] = "library:search-cancel",
    ["backspace"] = "library:search-backspace",
  }
end

return LibraryView
