-- project.lua -- the unit of context.
--
-- A project is NAMED, not a directory, and owns zero or more roots. Git is used
-- where a root is a repo and everything else still works where it is not, so a
-- story project is as real as a codebase. It scopes memory, chats, skills,
-- tools and search.
--
-- `global` is itself a project rather than a separate tier: the loose chat you
-- have when you are not working on anything in particular. Every project reads
-- it, ranked below its own results; no project reads another. That single rule
-- is the whole isolation model, and it lives in lua/store.lua's SQL rather than
-- being reimplemented per caller.
--
-- The current project defaults to `global`, so someone who never says the word
-- "project" gets exactly today's behaviour with a name attached to it.
--
-- Design and the interview that settled it: docs/projects.md.
local M = {}

M.GLOBAL = "global"

-- ---------------------------------------------------------------------------
-- the current project
-- ---------------------------------------------------------------------------

function M.current()
  if type(bog) ~= "table" then return M.GLOBAL end
  bog.project = bog.project or M.GLOBAL
  return bog.project
end

function M.is_global(name) return (name or M.current()) == M.GLOBAL end

-- Switch. Returns the project row, or nil + why. Never creates: naming a
-- project you have not made is a typo far more often than an intention.
function M.switch(name)
  if not name or name == "" then return nil, "which project?" end
  if name ~= M.GLOBAL and not M.get(name) then
    return nil, "no project called '" .. name .. "' (`/project new " .. name .. "` makes one)"
  end
  local from = M.current()
  bog.project = name
  bog.events.emit("project:switched", { from = from, to = name })
  return M.get(name) or { name = M.GLOBAL, roots = {} }
end

-- ---------------------------------------------------------------------------
-- rows
-- ---------------------------------------------------------------------------

function M.get(name)
  if not (bog.db and name) then return nil end
  if name == M.GLOBAL then
    local ok, row = pcall(bog.store.project_get, M.GLOBAL)
    return (ok and row) or { name = M.GLOBAL, label = "loose chat", roots = {} }
  end
  local ok, row = pcall(bog.store.project_get, name)
  return ok and row or nil
end

function M.list()
  if not bog.db then return {} end
  local ok, rows = pcall(bog.store.project_list)
  return ok and rows or {}
end

-- Names are keys: lowercase, no spaces, so they can be typed, completed and put
-- in a manifest without quoting.
function M.normalize(name)
  return tostring(name or ""):lower():gsub("%s+", "-"):gsub("[^%w%-_.]", "")
end

function M.create(name, roots, label)
  name = M.normalize(name)
  if name == "" then return nil, "a project needs a name" end
  if M.get(name) then return nil, "'" .. name .. "' already exists" end
  local abs = {}
  for _, r in ipairs(roots or {}) do
    local full = M.canon(r)
    if full then abs[#abs + 1] = full end
  end
  bog.store.project_put(name, { label = label, roots = abs })
  bog.events.emit("project:created", { name = name, roots = abs })
  return M.get(name)
end

function M.delete(name)
  if name == M.GLOBAL then return nil, "global cannot be deleted" end
  if not M.get(name) then return nil, "no project called '" .. name .. "'" end
  -- Its chats and memories come home to global rather than vanishing: deleting
  -- a project must not silently delete a year of conversation.
  local moved = bog.store.project_absorb(name)
  bog.store.project_del(name)
  if M.current() == name then bog.project = M.GLOBAL end
  bog.events.emit("project:deleted", { name = name, absorbed = moved })
  return moved
end

-- ---------------------------------------------------------------------------
-- roots
-- ---------------------------------------------------------------------------

-- Absolute, normalised: relative paths join cwd, and '.', '..', '//' and a
-- trailing '/' fold away, so "/x/repo/../repo-other" is never mistaken for a
-- path under "/x/repo" by the prefix checks below (BMUX-122). Textual only:
-- it does not follow symlinks, so it is not a permission boundary; the
-- workspace guard (perm.outside_workspace) resolves through the filesystem.
function M.abspath(p)
  if type(p) ~= "string" or p == "" then return nil end
  if p:sub(1, 1) ~= "/" then
    local cwd = sys.cwd() or "."
    if p == "." then return cwd end
    p = cwd .. "/" .. p
    if cwd:sub(1, 1) ~= "/" then return (p:gsub("/+$", "")) end
  end
  local out = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #out > 0 then out[#out] = nil end
    elseif seg ~= "." then
      out[#out + 1] = seg
    end
  end
  return "/" .. table.concat(out, "/")
end

-- The one form a root is stored and compared in: absolute, with symlinks
-- resolved. Every root write (create, add_root) stores it and every read
-- (remove_root, owns, for_directory) compares in it, so /tmp/x and
-- /private/tmp/x, or a repo reached through a symlinked directory, are the
-- same root whichever spelling a caller passes. A path that does not exist
-- (a worktree already torn down, a file about to be written) resolves its
-- nearest existing ancestor and keeps the rest as written.
function M.canon(p)
  local full = M.abspath(p)
  if not full then return nil end
  local okuv, uv = pcall(require, "uv")
  if not (okuv and type(uv) == "table" and uv.fs_realpath) then return full end
  local head, tail = full, ""
  while true do
    local r = uv.fs_realpath(head)
    if r then
      if r == "/" and tail ~= "" then return tail end
      return r .. tail
    end
    local parent, base = head:match("^(.*)/([^/]+)$")
    if not parent or base == ".." or base == "." then return full end
    tail = "/" .. base .. tail
    if parent == "" then return full end
    head = parent
  end
end

local function under(full, root)
  return full == root or full:sub(1, #root + 1) == (root .. "/")
end

function M.roots(name)
  local p = M.get(name or M.current())
  return (p and p.roots) or {}
end

function M.add_root(name, dir)
  name = name or M.current()
  if name == M.GLOBAL then return nil, "global has no roots" end
  local p = M.get(name)
  if not p then return nil, "no project called '" .. tostring(name) .. "'" end
  local full = M.canon(dir)
  if not full then return nil, "not a path: " .. tostring(dir) end
  if sys.stat(full) ~= "dir" then return nil, full .. " is not a directory" end
  for _, r in ipairs(p.roots) do if M.canon(r) == full then return p.roots end end
  p.roots[#p.roots + 1] = full
  bog.store.project_put(name, { roots = p.roots })
  if bog.tools then bog.tools.forget_project() end
  bog.events.emit("project:roots", { name = name, roots = p.roots })
  return p.roots
end

function M.remove_root(name, dir)
  name = name or M.current()
  local p = M.get(name)
  if not p then return nil, "no project called '" .. tostring(name) .. "'" end
  local full = M.canon(dir)
  local out = {}
  -- Stored roots are canonicalized too, so a root written before roots were
  -- canonical (or under another spelling) still matches.
  for _, r in ipairs(p.roots) do if M.canon(r) ~= full then out[#out + 1] = r end end
  bog.store.project_put(name, { roots = out })
  if bog.tools then bog.tools.forget_project() end
  return out
end

-- A worktree boggart made is another directory this project works in, so it
-- joins the current project's roots, and leaves them when it is torn down.
-- One pair for every maker (the model's `worktree` tool and managed threads in
-- lua/threadstore.lua) so the two cannot drift. Both go through add_root and
-- remove_root, which store and compare canonical paths, so the spelling the
-- caller tears down with need not be the one it was made with. In `global`
-- there are no roots and both are no-ops. attach_root returns the project name
-- when it attached.
function M.attach_root(dir)
  if M.is_global() then return nil end
  if M.add_root(nil, dir) then return M.current() end
  return nil
end

function M.detach_root(dir)
  if M.is_global() then return nil end
  return M.remove_root(nil, dir)
end

-- Is `path` inside any of this project's roots? Used for the working boundary
-- and for adoption below.
function M.owns(path, name)
  local full = M.canon(path)
  if not full then return false end
  for _, r in ipairs(M.roots(name)) do
    if under(full, M.canon(r) or r) then return true end
  end
  return false
end

-- The project (if exactly one) whose roots contain `dir`.
--
-- Exactly one on purpose: with two projects claiming the same directory there
-- is no right answer, and guessing would put work in the wrong place silently.
-- Ambiguity returns nil and the caller stays where it is.
function M.for_directory(dir)
  local full = M.canon(dir or (sys.cwd() or "."))
  local hits = {}
  for _, p in ipairs(M.list()) do
    if p.name ~= M.GLOBAL then
      for _, r in ipairs(p.roots or {}) do
        if under(full, M.canon(r) or r) then
          hits[#hits + 1] = p.name
          break
        end
      end
    end
  end
  if #hits == 1 then return hits[1] end
  return nil, #hits
end

-- Adopt the project that owns the working directory, at startup. Proposed
-- behaviour from docs/projects.md (BPROJ-8): an unambiguous match switches,
-- anything else leaves you in `global` rather than guessing.
function M.adopt_cwd()
  if not bog.db then return nil end
  -- With auto-sync on, a checkout carrying a manifest (or a team binding with
  -- projects in it) becomes a project here before adoption looks for one.
  if M.auto_sync_enabled() then
    pcall(M.sync_team)
    if not M.for_directory(sys.cwd()) and M.find_manifest_dir() then pcall(M.sync) end
  end
  local name, n = M.for_directory(sys.cwd())
  if name then
    bog.project = name
    bog.events.emit("project:adopted", { name = name })
    return name
  end
  if n and n > 1 then
    bog.events.emit("project:ambiguous", { count = n, dir = sys.cwd() })
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- the manifest: how a project travels between machines
-- ---------------------------------------------------------------------------
--
-- Skills stay in boggart. The project's first root carries a SHOPPING LIST --
-- `.boggart/project.json` -- naming what it expects, so on another machine
-- boggart can say what is missing. The manifest itself never contains skill
-- bodies; `/project manifest carry` writes data-only bodies beside it, which
-- sync (below) installs. Nothing executable ever travels this way: a repo that
-- could silently add executable behaviour to your agent by being cloned is a
-- repo that has taken a decision away from you.
--
-- Same rule as the model catalog: the store is the truth, the file is the
-- exchange format.
M.MANIFEST = ".boggart/project.json"

function M.manifest_path(name)
  local roots = M.roots(name)
  if #roots == 0 then return nil end
  return roots[1] .. "/" .. M.MANIFEST
end

-- Relative roots where they sit under the first one, so a manifest committed on
-- one machine still means something on another where the checkout lives
-- elsewhere.
local function relative_roots(roots)
  local out, base = {}, roots[1]
  for _, r in ipairs(roots) do
    if r == base then out[#out + 1] = "."
    elseif base and r:sub(1, #base + 1) == (base .. "/") then out[#out + 1] = r:sub(#base + 2)
    else out[#out + 1] = r end
  end
  return out
end

function M.write_manifest(name)
  name = name or M.current()
  if name == M.GLOBAL then return nil, "global has no manifest" end
  local p = M.get(name)
  if not p then return nil, "no project called '" .. tostring(name) .. "'" end
  local path = M.manifest_path(name)
  if not path then return nil, "a manifest needs a root to live in" end

  local skills = {}
  local okk, sk = pcall(require, "skills")
  if okk then
    for skname, owners in pairs(sk.project_keys()) do
      for _, o in ipairs(owners) do
        if o == name then skills[#skills + 1] = skname end
      end
    end
  end
  table.sort(skills)

  local doc = { name = name, roots = relative_roots(p.roots), skills = skills }
  -- keys this function does not own (the "worktree" bootstrap block, an
  -- overlay's settings) survive a rewrite
  local old = bog.util.read_file(path)
  local okd, prev = pcall(bog.json.decode, old or "")
  if okd and type(prev) == "table" then
    for k, v in pairs(prev) do if doc[k] == nil then doc[k] = v end end
  end
  sys.mkdir_p(path:gsub("/[^/]+$", ""))
  local f = io.open(path, "w")
  if not f then return nil, "cannot write " .. path end
  f:write(bog.json.encode(doc))
  f:close()
  bog.events.emit("project:manifest", { name = name, path = path, skills = #skills })
  return path, doc
end

function M.read_manifest(dir)
  local path = (dir and (M.abspath(dir) .. "/" .. M.MANIFEST)) or M.manifest_path()
  if not path then return nil end
  local data = bog.util.read_file(path)
  if not data then return nil end
  local ok, doc = pcall(bog.json.decode, data)
  return (ok and type(doc) == "table") and doc or nil
end

-- What this machine has, and what it lacks. Reports; never installs.
function M.reconcile(name)
  name = name or M.current()
  local doc = M.read_manifest()
  if not doc then return nil, "no manifest" end
  local have, missing = {}, {}
  local okk, sk = pcall(require, "skills")
  local known = {}
  if okk then
    -- every skill this machine has, keyed or not -- the question is existence,
    -- not availability in the current project
    for _, row in ipairs(sk.list()) do known[row.name] = true end
    for skname in pairs(sk.project_keys()) do known[skname] = true end
  end
  for _, want in ipairs(doc.skills or {}) do
    if known[want] then have[#have + 1] = want else missing[#missing + 1] = want end
  end
  return { name = doc.name or name, have = have, missing = missing }
end

function M.reconcile_report(name)
  local r, err = M.reconcile(name)
  if not r then return nil, err end
  if #r.missing == 0 then
    return string.format("%s: all %d skill(s) present", r.name, #r.have)
  end
  return string.format("%s expects %d skill(s) -- have %s; missing %s",
    r.name, #r.have + #r.missing,
    #r.have > 0 and table.concat(r.have, ", ") or "none",
    table.concat(r.missing, ", "))
end

-- ---------------------------------------------------------------------------
-- sync: the manifest read the other way (BTEAM-84)
-- ---------------------------------------------------------------------------
--
-- The manifest says what a project expects; sync makes this machine match it.
-- A skill the manifest names is found, in order:
--   1. here already (any source)          -> nothing to do; left unkeyed if it
--      is global, since keying narrows a skill to its projects
--   2. in the team binding, visible to you -> loads from the binding as it is
--   3. carried beside the manifest, as data, in .boggart/skills/<name>.json
--      -> installed into the store and keyed to the project
-- and otherwise reported missing.
--
-- What changed since the manifest was only a shopping list is (3), and it is
-- bounded the way a team skill is (lua/moot.lua): a carried skill is DATA --
-- description, instructions, verify, tool names -- never a tool body. A
-- carried file that provides code is refused, not trimmed. So a cloned repo
-- can hand your agent instructions, which it could already do through
-- AGENTS.md, and nothing executable it did not already have.
--
-- Sync runs when asked (`/project sync`). It also runs on startup, for the
-- checkout you are standing in, when config.project.auto_sync is on (or
-- BOGGART_PROJECT_AUTO_SYNC=1): opt-in, because a repo that changes your
-- agent by being cloned should be a choice you made once, not a default.
M.SKILL_DIR = ".boggart/skills"

local function skill_file(base, sname) return base .. "/" .. M.SKILL_DIR .. "/" .. sname .. ".json" end

-- The project's keyed skills, sorted.
local function keyed_skills(name)
  local out = {}
  local okk, sk = pcall(require, "skills")
  if not okk then return out end
  for skname, owners in pairs(sk.project_keys()) do
    for _, o in ipairs(owners) do if o == name then out[#out + 1] = skname; break end end
  end
  table.sort(out)
  return out
end

local function known_skills()
  local known = {}
  local okk, sk = pcall(require, "skills")
  if okk then
    for _, row in ipairs(sk.list()) do known[row.name] = true end
    for skname in pairs(sk.project_keys()) do known[skname] = true end
  end
  return known
end

local function team_skill(sname)
  local okm, moot = pcall(require, "moot")
  if not okm then return nil end
  local ok, s = pcall(moot.skill, sname)
  return ok and s or nil
end

-- carry(name) -> carried, refused: write each keyed skill's body beside the
-- manifest, so the checkout alone is enough to install it elsewhere. Only
-- skills that can travel as data go; the rest are named in `refused`.
function M.carry_skills(name)
  name = name or M.current()
  local roots = M.roots(name)
  if #roots == 0 then return nil, "a project needs a root to carry skills in" end
  local moot = require("moot")
  local carried, refused = {}, {}
  for _, sname in ipairs(keyed_skills(name)) do
    local body, why = moot.skill_body(sname)
    if body then
      local path = skill_file(roots[1], sname)
      sys.mkdir_p(path:gsub("/[^/]+$", ""))
      local okw, werr = require("util").write_file(path, bog.json.encode(body) .. "\n")
      if okw then carried[#carried + 1] = sname else refused[#refused + 1] = { name = sname, why = werr } end
    else
      refused[#refused + 1] = { name = sname, why = why }
    end
  end
  return carried, refused
end

-- The body a checkout carries for `sname`, as a skill table, or nil + why.
local function carried_skill(base, sname)
  local data = bog.util.read_file(skill_file(base, sname))
  if not data then return nil, nil end
  local ok, body = pcall(bog.json.decode, data)
  if not ok or type(body) ~= "table" then return nil, "not a JSON object" end
  for k in pairs(body) do
    if k ~= "description" and k ~= "instructions" and k ~= "tools" and k ~= "verify" then
      return nil, "carries '" .. tostring(k) .. "', and only data (description, instructions, tools, verify) installs"
    end
  end
  local s, why = require("moot").skill_of(body)
  if not s then return nil, why end
  if type(s.instructions) ~= "string" or not s.instructions:match("%S") then return nil, "no instructions" end
  return s
end

-- The roots a manifest names, resolved against the checkout it was found in.
-- Only directories inside the checkout count: an absolute path in a manifest
-- means a directory on the machine that wrote it, and a path that climbs out
-- of the checkout is not the checkout's to give.
local function manifest_roots(base, doc)
  local out = {}
  for _, r in ipairs(type(doc.roots) == "table" and doc.roots or { "." }) do
    if type(r) == "string" and r:sub(1, 1) ~= "/" then
      local full = M.canon(base .. "/" .. r)
      if full and under(full, base) and sys.stat(full) == "dir" then out[#out + 1] = full end
    end
  end
  if #out == 0 then out[1] = base end
  return out
end

-- Walk up from `dir` to the nearest directory holding a manifest.
function M.find_manifest_dir(dir)
  local cur = M.canon(dir or sys.cwd() or ".")
  for _ = 1, 64 do
    if not cur then return nil end
    if sys.stat(cur .. "/" .. M.MANIFEST) == "file" then return cur end
    local parent = cur:match("^(.*)/[^/]+$")
    if parent == nil or parent == cur then return nil end
    cur = parent ~= "" and parent or "/"
    if cur == "/" then return sys.stat("/" .. M.MANIFEST) == "file" and "/" or nil end
  end
  return nil
end

-- sync(dir?, opts?) -> report | nil, why
--   dir           a checkout holding .boggart/project.json (default: the
--                 nearest one at or above cwd)
--   opts.install  false: report only, install nothing (reconcile, but for a
--                 checkout rather than the current project)
--   opts.switch   switch to the project afterwards
-- report = { name, created, roots, have, team, installed, missing,
--            carried (install=false: what would install),
--            refused = { {name, why} } }
function M.sync(dir, opts)
  opts = opts or {}
  if not bog.db then return nil, "the store is not open" end
  local base = dir and M.canon(dir) or M.find_manifest_dir()
  if not base then return nil, "no " .. M.MANIFEST .. " here or above" end
  local doc = M.read_manifest(base)
  if not doc then return nil, "no readable " .. M.MANIFEST .. " in " .. base end
  local name = M.normalize(type(doc.name) == "string" and doc.name or "")
  if name == "" or name == M.GLOBAL then return nil, "the manifest names no project" end

  local rep = { name = name, created = false, roots = manifest_roots(base, doc),
                have = {}, team = {}, installed = {}, carried = {}, missing = {}, refused = {} }
  if not M.get(name) then
    local p, err = M.create(name, rep.roots, type(doc.label) == "string" and doc.label or nil)
    if not p then return nil, err end
    rep.created = true
  else
    for _, r in ipairs(rep.roots) do M.add_root(name, r) end
  end

  local sk = require("skills")
  local known = known_skills()
  for _, want in ipairs(type(doc.skills) == "table" and doc.skills or {}) do
    local sname = type(want) == "string" and sk.normalize_name(want)
    if not sname then
      rep.refused[#rep.refused + 1] = { name = tostring(want), why = "not a skill name" }
    elseif team_skill(sname) then
      rep.team[#rep.team + 1] = sname
    elseif known[sname] then
      rep.have[#rep.have + 1] = sname
    else
      local s, why = carried_skill(base, sname)
      if s and opts.install ~= false then
        local where, serr = sk.save(sname, s, "project " .. name, "db")
        if where then
          sk.key_to_project(sname, name)
          rep.installed[#rep.installed + 1] = sname
        else
          rep.refused[#rep.refused + 1] = { name = sname, why = serr }
        end
      elseif s then
        rep.carried[#rep.carried + 1] = sname   -- install=false: would install
      elseif why then
        rep.refused[#rep.refused + 1] = { name = sname, why = why }
      else
        rep.missing[#rep.missing + 1] = sname
      end
    end
  end
  if opts.switch then M.switch(name) end
  bog.events.emit("project:synced", { name = name, created = rep.created, installed = #rep.installed,
                                      missing = #rep.missing, refused = #rep.refused })
  return rep
end

-- ---------------------------------------------------------------------------
-- team projects: a project shared through the team binding (BTEAM-84)
-- ---------------------------------------------------------------------------
--
-- A team project is a `project` artifact in .boggart/team/<team>/ (lua/moot.lua,
-- docs/moot.md): its name, label and skill list, and nothing about any one
-- machine. Sharing a project also shares its skills into the same team, as
-- data, so a teammate's sync finds them in the binding. The access rule is
-- moot's: only members of the team see the project or its skills.

-- share(name?, team) -> { project, skills = {..}, refused = { {name, why} } } | nil, why
function M.share(name, team)
  name = name or M.current()
  if name == M.GLOBAL then return nil, "global is everyone's already" end
  local p = M.get(name)
  if not p then return nil, "no project called '" .. tostring(name) .. "'" end
  local moot = require("moot")
  if not moot.valid_scope(team) or team == moot.PRIVATE then return nil, "not a team name: '" .. tostring(team) .. "'" end
  if not moot.valid_id(name) then return nil, "'" .. name .. "' cannot be an artifact id" end
  local skills, shared, refused = keyed_skills(name), {}, {}
  for _, sname in ipairs(skills) do
    local cur = moot.get("skill", sname)
    local already = false
    for _, t in ipairs(cur and cur.teams or {}) do if t == team then already = true end end
    if already then
      shared[#shared + 1] = sname
    else
      local body, why = moot.skill_body(sname)
      local art, werr
      if body then art, werr = moot.write({ kind = "skill", id = sname, body = body, scope = team }) end
      if art then shared[#shared + 1] = sname
      else refused[#refused + 1] = { name = sname, why = why or werr } end
    end
  end
  local art, err = moot.write({ kind = "project", id = name, scope = team,
    body = { name = name, label = p.label, skills = skills } })
  if not art then return nil, err end
  bog.events.emit("project:shared", { name = name, team = team, skills = #shared })
  return { project = name, team = team, skills = shared, refused = refused }
end

-- The team projects you can see: { name, label, skills, teams, from }.
function M.team_projects(opts)
  local okm, moot = pcall(require, "moot")
  if not okm then return {} end
  local ok, rows = pcall(moot.read, { kind = "project", principal = opts and opts.principal,
                                       root = opts and opts.root })
  local out = {}
  for _, m in ipairs(ok and rows or {}) do
    local b = type(m.body) == "table" and m.body or {}
    local skills = {}
    for _, s in ipairs(type(b.skills) == "table" and b.skills or {}) do
      if type(s) == "string" then skills[#skills + 1] = s end
    end
    out[#out + 1] = { name = M.normalize(m.id), label = type(b.label) == "string" and b.label or nil,
                      skills = skills, teams = m.teams, from = m.from }
  end
  return out
end

-- sync_team(opts?) -> { {name, created, have, team, missing} } : make every
-- team project you can see a local project, rooted at the checkout that holds
-- the binding. Its skills load from the binding (that is where share put
-- them), so nothing is copied; what is in neither place is reported missing.
function M.sync_team(opts)
  opts = opts or {}
  if not bog.db then return nil, "the store is not open" end
  local moot = require("moot")
  local troot = moot.root(opts)
  local base = troot:match("^(.*)/%.boggart/team/?$") or troot
  local known = known_skills()
  local out = {}
  for _, tp in ipairs(M.team_projects(opts)) do
    if tp.name ~= "" and tp.name ~= M.GLOBAL then
      local rep = { name = tp.name, created = false, teams = tp.teams, have = {}, team = {}, missing = {} }
      if not M.get(tp.name) then
        M.create(tp.name, sys.stat(base) == "dir" and { base } or {}, tp.label)
        rep.created = true
      elseif sys.stat(base) == "dir" then
        M.add_root(tp.name, base)
      end
      for _, sname in ipairs(tp.skills) do
        if team_skill(sname) then rep.team[#rep.team + 1] = sname
        elseif known[sname] then rep.have[#rep.have + 1] = sname
        else rep.missing[#rep.missing + 1] = sname end
      end
      out[#out + 1] = rep
    end
  end
  return out
end

function M.auto_sync_enabled()
  local env = os.getenv("BOGGART_PROJECT_AUTO_SYNC")
  if env and env ~= "" then return env == "1" or env == "true" or env == "on" end
  local ok, v = pcall(function() return bog.store.kv_get("config.project.auto_sync") end)
  return ok and (v == "1" or v == "true" or v == "on" or v == true)
end

-- One line per part of a sync report, for /project sync.
function M.sync_text(rep)
  local function names(t)
    local o = {}
    for _, x in ipairs(t) do o[#o + 1] = type(x) == "table" and (x.name .. " (" .. tostring(x.why) .. ")") or x end
    return table.concat(o, ", ")
  end
  local lines = { string.format("%s: %s", rep.name, rep.created and "created" or "already here") }
  for _, k in ipairs({ "installed", "carried", "team", "have", "missing", "refused" }) do
    if rep[k] and #rep[k] > 0 then lines[#lines + 1] = string.format("  %-9s %s", k, names(rep[k])) end
  end
  return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- the global row exists from the first run
-- ---------------------------------------------------------------------------
function M.ensure_global()
  if not bog.db then return false end
  if not bog.store.project_get(M.GLOBAL) then
    bog.store.project_put(M.GLOBAL, { label = "loose chat", roots = {} })
    return true
  end
  return false
end

return M
