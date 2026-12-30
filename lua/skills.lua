-- skills.lua -- a skill is a named bundle of { description, instructions, tools }.
-- Skills live under lua/skills/<name>.lua (embedded defaults, overlay-able under
-- ~/.boggart/lua/skills/). An agent's spec lists skills; resolving them yields
-- the agent's instruction text and its permitted tool allowlist.
--
-- Skills are Lua, and skills added from outside are CONVERTED to Lua rather than
-- interpreted in their original form. The ecosystem ships skills as markdown
-- (SKILL.md with YAML frontmatter), and it would be easy to teach boggart to
-- read that at runtime -- but then boggart would have two extension substrates
-- with different rules, and the markdown one would be inert: not editable by the
-- agent, not hot-reloadable, not able to compute anything. Importing compiles
-- markdown to a Lua skill file once, and from then on it is an ordinary skill
-- the agent can edit, extend and reload like the baked-in ones. One substrate.
--
-- Because it is Lua, `instructions` may also be a function(ctx) computing text
-- per agent, which a static markdown file cannot express.
local M = {}
local util = require("util") -- for to_lua's pure-data serialization of provides

-- A skill name becomes a module name (`skills.<name>`), so it must be a Lua
-- identifier. Markdown skills conventionally use hyphens; normalise them.
function M.normalize_name(name)
  if type(name) ~= "string" then return nil end
  name = name:gsub("[%-%s]+", "_"):gsub("[^%w_]", "")
  if name == "" or name:match("^%d") then return nil end
  return name
end

function M.dir()
  return bog.userdir .. "/lua/skills"
end

-- load(name, pin?) -> skill, provenance. `pin` (lua/extensions/loader.lua)
-- names pack versions: a skill a pack provides comes from the pinned version,
-- not whichever one is active now.
-- A pin handed over from another interpreter (a worker thread) arrives
-- before anything here loaded the pack loader, so a pin loads it.
local function pack_skill(name, pin)
  local ext = package.loaded["extensions.loader"]
  if not ext and pin and pin.packs then ext = require("extensions.loader") end
  if not ext then return nil end
  return ext.skill(name, pin)
end

-- load(name, pin?) -> skill, provenance | nil[, err]. err is set when a pinned
-- revision was refused (missing, or no longer the pinned bytes) and, for a
-- pack's, no other source had the skill.
function M.load(name, pin)
  -- A team skill the run started with: that version, or none.
  local ext = package.loaded["extensions.loader"]
  local team = (pin or (ext and ext.inherited()) or {}).team
  if team and team[name] then return require("moot").pinned_skill(name, team[name]) end
  local ok, mod = pcall(require, "skills." .. name)
  if ok and type(mod) == "table" then return mod, { source = "local" } end
  local ps, prov = pack_skill(name, pin)
  if ps then return ps, prov end
  local refusal = prov
  -- Fall back to a DB-stored skill (store="db"). M.to_lua wrote it as pure data, and
  -- it is loaded as that, with nothing in reach: a row is not a file someone put
  -- in the overlay, and what else can write rows (the kv and sql tools, a synced
  -- store) must not get host code run by it. Positive-cache the compiled table;
  -- M.save drops the entry on edit.
  M._dbcache = M._dbcache or {}
  if M._dbcache[name] then return M._dbcache[name], { source = "local" } end
  local okk, src = pcall(function()
    return bog.store and bog.store.kv_get and bog.store.kv_get("skill:" .. name)
  end)
  if okk and type(src) == "string" and src ~= "" then
    local chunk = load(src, "@skill:" .. name, "t", {})
    if chunk then
      local sok, res = pcall(chunk)
      if sok and type(res) == "table" then M._dbcache[name] = res; return res, { source = "local" } end
    end
  end
  -- A team skill from the repository's .boggart/team/ (lua/moot.lua), only
  -- when the acting principal may see it (lua/access.lua): this is the load
  -- check, so a skill outside your teams is not merely unlisted but unknown,
  -- and an agent naming it fails as for a typo.
  local okm, moot = pcall(require, "moot")
  if okm then
    local ts, tprov = moot.skill(name)
    if ts then return ts, tprov end
  end
  -- A Claude Code skill (lua/claudeskills.lua, BPROJ-19), compiled on first
  -- use. "claude:<name>" is how one is named when a native skill has <name>.
  local e = M.claude_entry(name)
  if e then
    local sk = require("claudeskills").compile(e)
    if sk then return sk, { source = "claude" } end
  end
  return nil, refusal
end

-- pin_team(pin, provenance) -> pin with the version of every team skill in
-- `provenance` (resolve's fourth value) added, so what loads them again under
-- it gets the versions this run started with. Unchanged when there is none.
function M.pin_team(pin, provenance)
  for n, p in pairs(provenance or {}) do
    if p.source == "team" then
      pin = pin or require("extensions.loader").pin()   -- what carries it to tool calls and workers
      pin.team = pin.team or {}
      pin.team[n] = { root = p.root, scope = p.scope, version = p.version, hash = p.hash }
    end
  end
  return pin
end

-- sources(provenance) -> { [name] = where it came from } for the skills that are
-- not this machine's own, or nil: what a record or a listing of a run says.
function M.sources(provenance)
  local out
  for n, p in pairs(provenance or {}) do
    if p.source ~= "local" then
      out = out or {}
      out[n] = { source = p.source, pack = p.pack, teams = p.teams and #p.teams > 0 and p.teams or nil,
                 from = p.from, version = p.version, signed = p.signed, hash = p.hash }
    end
  end
  return out
end

-- The Claude skills on offer, by the name they are listed under.
-- M.claude_opts ({home=, root=}) overrides where they are looked for (tests).
function M.claude_index(native)
  local okc, CS = pcall(require, "claudeskills")
  if not okc then return {}, {} end
  local list = CS.discover(M.claude_opts)
  local by, rows = {}, {}
  for _, e in ipairs(list) do
    local listed = (native and native[e.name]) and ("claude:" .. e.name) or e.name
    e.listed = listed
    by[listed] = e
    rows[#rows + 1] = e
  end
  return by, rows
end

function M.claude_entry(name)
  if type(name) ~= "string" then return nil end
  local native = {}
  if name:sub(1, 7) ~= "claude:" then
    -- a plain name is a Claude skill only when nothing native has it; reaching
    -- here means require and the database both missed, so it is not native
    native = {}
  else
    native[name:sub(8)] = true
  end
  local by = M.claude_index(native)
  return by[name]
end

-- Shape check. Returns nil when valid, else a reason -- so a malformed skill is
-- a loud error at author/import time rather than a silently missing tool later.
function M.validate(s)
  if type(s) ~= "table" then return "a skill must be a table" end
  if s.description ~= nil and type(s.description) ~= "string" then
    return "'description' must be a string"
  end
  local it = s.instructions
  if it ~= nil and type(it) ~= "string" and type(it) ~= "function" then
    return "'instructions' must be a string or a function"
  end
  if s.tools ~= nil then
    if type(s.tools) ~= "table" then return "'tools' must be a list of tool names" end
    for i, t in ipairs(s.tools) do
      if type(t) ~= "string" or t == "" then
        return "tools[" .. i .. "] must be a non-empty string"
      end
    end
  end
  -- keywords: extra routing words for the skill router (lua/skillrouter.lua).
  if s.keywords ~= nil then
    if type(s.keywords) ~= "table" then return "'keywords' must be a list of words" end
    for i, k in ipairs(s.keywords) do
      if type(k) ~= "string" or k == "" then return "keywords[" .. i .. "] must be a non-empty string" end
    end
  end
  -- invocation: who may reach for this skill.
  --   "model" -- the agent (and find_skill) may adopt it when the task fits
  --   "user"  -- only when the user explicitly grants it (slash / spawn skills=)
  -- Absent means "model" for discoverability; capability packs (core, …) omit it.
  if s.invocation ~= nil then
    if s.invocation ~= "model" and s.invocation ~= "user" then
      return "'invocation' must be \"model\" or \"user\""
    end
  end
  -- fallback: another skill (or list of skills) whose tools are granted as
  -- backups when this one's preferred tools are unavailable.
  if s.fallback ~= nil then
    if type(s.fallback) == "table" then
      for i, f in ipairs(s.fallback) do
        if type(f) ~= "string" or f == "" then
          return "fallback[" .. i .. "] must be a non-empty skill name"
        end
      end
    elseif type(s.fallback) ~= "string" then
      return "'fallback' must be a skill name or a list of skill names"
    end
  end
  -- lifecycle: before/run/finally are Lua functions boggart calls directly
  -- (the code path). `components` is a list of attached behaviors, Unity-style.
  -- Only meaningful in a trusted (builtin) skill; a sandboxed import cannot
  -- carry raw functions, only `body` strings via provides.
  for _, h in ipairs({ "before", "run", "finally" }) do
    if s[h] ~= nil and type(s[h]) ~= "function" then
      return "'" .. h .. "' must be a function"
    end
  end
  -- prefer: the before is a soft code path; the model still runs when it
  -- declines, errors or answers something the skill's verify rejects
  if s.prefer ~= nil and type(s.prefer) ~= "boolean" then
    return "'prefer' must be true or false"
  end
  if s.origin ~= nil and (type(s.origin) ~= "table" or type(s.origin.id) ~= "string" or type(s.origin.hash) ~= "string") then
    return "'origin' must name the pack the skill came from { id, hash }"
  end
  if s.components ~= nil and type(s.components) ~= "table" then
    return "'components' must be a list of component tables"
  end
  -- provides: the described table of callable tools the skill carries. Each entry
  -- has a name and exactly one of `body` (a Lua source string, sandboxed) or
  -- `run` (a function, trusted -- only meaningful in a builtin skill file).
  -- provides is a TABLE KEYED BY TOOL NAME (like a described namespace); each
  -- value is { description, input_schema, run|body }. This mirrors how MCP tools
  -- are managed -- namespaced and registered as ordinary tools, granted with a
  -- wildcard -- only here the namespace is skill__<skill>__<tool>.
  if s.provides ~= nil then
    if type(s.provides) ~= "table" then
      return "'provides' must be a table of tool defs keyed by name"
    end
    for tname, p in pairs(s.provides) do
      if type(tname) ~= "string" or not tname:match("^[%a_][%w_]*$") then
        return "provides key '" .. tostring(tname) .. "' must match [A-Za-z_][A-Za-z0-9_]*"
      end
      if type(p) ~= "table" then return "provides['" .. tname .. "'] must be a table" end
      local hasbody = type(p.body) == "string" and p.body ~= ""
      local hasrun = type(p.run) == "function"
      if hasbody == hasrun then -- both or neither
        return "provides['" .. tname .. "'] needs exactly one of 'body' (string) or 'run' (function)"
      end
      if p.description ~= nil and type(p.description) ~= "string" then
        return "provides['" .. tname .. "'].description must be a string"
      end
      if p.input_schema ~= nil and type(p.input_schema) ~= "table" then
        return "provides['" .. tname .. "'].input_schema must be a JSON object"
      end
      -- saves: the argument that names the file this tool writes. A unit
      -- invocation records it (ctx.saved_path) so a verify FUNCTION can check
      -- the file the model chose instead of nudging the model to.
      if p.saves ~= nil and (type(p.saves) ~= "string" or p.saves == "") then
        return "provides['" .. tname .. "'].saves must be the name of the path argument"
      end
      if p.cpu ~= nil and type(p.cpu) ~= "boolean" then
        return "provides['" .. tname .. "'].cpu must be true or false"
      end
    end
  end

  -- verify: names a tool (usually one this skill `provides`) that CHECKS the
  -- skill's outcome -- the mechanical "did it actually work?" pass. resolve()
  -- appends a standard "run it before you finish, and fix what it flags" nudge
  -- to the skill's instructions, so verification is a first-class part of a
  -- skill rather than prose each one hand-writes. String = the tool name;
  -- { tool = <name>, nudge? = <custom text> } to override the wording.
  -- A verify FUNCTION is a code check of the skill's own output (docs/callables.md);
  -- it wires as a finally component in as_callable and needs no tool name.
  if type(s.verify) == "function" then
    -- nothing to validate: the function is the check
  elseif s.verify ~= nil then
    local v = s.verify
    local vtool = (type(v) == "string" and v) or (type(v) == "table" and v.tool)
    if type(vtool) ~= "string" or vtool == "" then
      return "'verify' must be a function, a tool name (string), or { tool = <name>, nudge? = <text> }"
    end
    if type(v) == "table" and v.nudge ~= nil and type(v.nudge) ~= "string" then
      return "verify.nudge must be a string"
    end
    -- code = true: the tool is also run in code on the answer of a unit run
    -- of this skill (skills.unit), not only offered to the model to run
    if type(v) == "table" and v.code ~= nil and type(v.code) ~= "boolean" then
      return "verify.code must be true or false"
    end
    -- The named tool must be one the skill actually carries, so the agent can
    -- call it: either a provided tool or something in the granted tools list.
    local known = type(s.provides) == "table" and s.provides[vtool] ~= nil
    if not known and type(s.tools) == "table" then
      for _, t in ipairs(s.tools) do if t == vtool then known = true break end end
    end
    if not known then
      return "verify tool '" .. vtool .. "' is not in this skill's provides or tools"
    end
  end
  return nil
end

-- Every skill available, baked-in and overlay, with where it came from. Without
-- this nothing can list skills: load() needs a name you already know.
function M.list()
  local out, seen = {}, {}
  for _, mod in ipairs(boggart.embedded_names and boggart.embedded_names() or {}) do
    local n = mod:match("^skills/(.+)$")
    if n and n ~= "init" then
      out[#out + 1] = { name = n, source = "builtin" }
      seen[n] = #out
    end
  end
  -- Not in safe mode, which loads none of these files.
  local dir = M.dir()
  if not bog.safe_mode and sys.stat(dir) == "dir" then
    local life = require("lifecycle")
    for _, fname in ipairs(sys.listdir(dir) or {}) do
      local n = fname:match("^(.+)%.lua$")
      if n and not seen[n] then out[#out + 1] = { name = n, source = "overlay" }
      elseif n and life.overridden("skills/" .. n) then out[seen[n]].source = "overlay (shadows builtin)" end
    end
  end
  -- DB-stored skills (store="db"). A file/builtin of the same name shadows them
  -- (M.load tries require first), so only surface DB skills without a file.
  local okk, rows = pcall(function()
    return bog.store and bog.store.kv_list and bog.store.kv_list("skill:")
  end)
  if okk and type(rows) == "table" then
    for _, r in ipairs(rows) do
      local n = tostring(r.key):match("^skill:(.+)$")
      if n and not seen[n] then
        out[#out + 1] = { name = n, source = "database" }
        seen[n] = #out
      end
    end
  end
  -- Skills from active packs (lua/extensions/loader.lua). Activation refuses
  -- a name any other source has, so these never shadow or get shadowed.
  local ext = package.loaded["extensions.loader"]
  if ext then
    for _, r in ipairs(ext.skill_names()) do
      if not seen[r.name] then
        out[#out + 1] = { name = r.name, source = "pack:" .. r.pack .. "@" .. r.version }
        seen[r.name] = #out
      end
    end
  end
  -- Team skills (lua/moot.lua) the acting principal may see. A local skill of
  -- the same name shadows one (M.load asks the binding after its own sources).
  do
    local okm, moot = pcall(require, "moot")
    local okr, list = false, nil
    if okm then okr, list = pcall(moot.read, { kind = "skill" }) end
    for _, m in ipairs(okr and list or {}) do
      if not seen[m.id] then
        out[#out + 1] = { name = m.id, source = "team:" .. (#m.teams > 0 and table.concat(m.teams, ",") or "private"),
                          description = type(m.body) == "table" and type(m.body.description) == "string"
                            and m.body.description or nil, from = m.from, version = m.version, signed = m.signed }
        seen[m.id] = #out
      end
    end
  end
  -- Claude Code skills (BPROJ-19): frontmatter only, compiled on first load.
  -- A name a native skill has is listed as claude:<name>.
  do
    local native = {}
    for n in pairs(seen) do native[n] = true end
    for _, r in ipairs(out) do native[r.name] = true end
    local _, rows = M.claude_index(native)
    for _, e in ipairs(rows) do
      out[#out + 1] = { name = e.listed, source = "claude", origin = e.origin, lazy = true,
                        description = e.description, invocation = e.invocation, path = e.path }
    end
  end
  -- Project keying. A skill row in the store may name the projects it serves;
  -- a skill with no row is global and available everywhere, which is what every
  -- skill that exists today is. The BODY is still a file -- only the keying
  -- lives in the store, so nothing about how skills are written changes.
  local keyed = M.project_keys()
  local here = M.current_project()
  local kept = {}
  for _, sk in ipairs(out) do
    local owners = keyed[sk.name]
    if owners and #owners > 0 then
      sk.projects = owners
      for _, o in ipairs(owners) do
        if o == here then kept[#kept + 1] = sk; break end
      end
    else
      kept[#kept + 1] = sk         -- global: available in every project
    end
  end
  table.sort(kept, function(a, b) return a.name < b.name end)
  return kept
end

-- Every skill that is keyed to at least one project: name -> { project, ... }.
function M.project_keys()
  local out = {}
  if not (bog.db and bog.store and bog.store.skill_projects_all) then return out end
  local ok, rows = pcall(bog.store.skill_projects_all)
  if ok then for name, list in pairs(rows) do out[name] = list end end
  return out
end

function M.current_project()
  local ok, proj = pcall(require, "project")
  return ok and proj.current() or "global"
end

-- Key a skill to a project (or unkey it with no project, making it global).
function M.key_to_project(name, project)
  if not bog.db then return nil, "no store" end
  local list = M.project_keys()[name] or {}
  if project == nil or project == "" then
    bog.store.skill_projects_put(name, {})
    return {}
  end
  for _, p in ipairs(list) do if p == project then return list end end
  list[#list + 1] = project
  bog.store.skill_projects_put(name, list)
  return list
end

-- A skill is "builtin" (trusted) only when it loads from the baked source with no
-- overlay file shadowing it -- the trust boundary for a provided `run` function.
-- An unedited copy that `boggart init` wrote shadows nothing: the baked source is
-- what boot loads for it (lifecycle.untouched).
function M.is_builtin(name)
  for _, r in ipairs(M.list()) do
    if r.name == name then return r.source == "builtin" end
  end
  return false
end

-- resolve(names) -> instructions_text, allow_set, unknown_names
--
-- The third return is the point: a misspelled skill name used to vanish -- the
-- agent silently ran without the tools it asked for, which is the hardest kind
-- of failure to notice. Callers surface `unknown` instead.
-- Grant a skill's tool allow-list + its provided-tools namespace wildcard.
local function grant_tools(s, n, allow)
  for _, t in ipairs(s.tools or {}) do allow[t] = true end
  -- Grant this skill's own provided tools with ONE wildcard over its namespace
  -- -- exactly how a skill grants a whole MCP server (mcp__<server>__*). resolve
  -- stays pure: it only grants; the separate materialize step (lua/tools.lua)
  -- compiles the bodies, so a bad body can never break an agent spawn.
  if type(s.provides) == "table" and next(s.provides) then
    allow["skill__" .. n .. "__*"] = true
  end
end

-- resolve(names, opts?) -> instructions, allow, unknown, provenance
--   opts.pin    a pack pin (extensions.pin()): pack skills resolve at the
--               versions it holds, so a run keeps the skill it started with
--               while a newer version goes live for work started later.
--   opts.ctx    the facts a unit invocation's `before` set. A function
--               `instructions` renders them; without ctx it renders its
--               ambient prose.
--   provenance  [skill] = { source, pack?, version?, hash?, grants = {tool} }:
--               where each skill came from and which tools it granted, so a
--               grant is attributable to one revision across a refresh.
function M.resolve(names, opts)
  local pin = type(opts) == "table" and opts.pin or nil
  local ctx = type(opts) == "table" and opts.ctx or nil
  local instr, allow, unknown = {}, {}, {}
  local provenance = {}
  local seen = {}

  -- A skill may name FALLBACK skills (`fallback = "x"` or `{ "x", "y" }`). Their
  -- tools are also granted, as backups: if a preferred tool is absent (an MCP
  -- server that is down, a binary not installed), the agent still has a built-in
  -- path. A fallback contributes TOOLS, not a second set of instructions the
  -- model would have to reconcile. Cycles and repeats are guarded by `seen`.
  local function fold(n, is_fallback)
    if seen[n] then return end
    seen[n] = true
    local s, prov = M.load(n, pin)
    if not s then
      if not is_fallback then unknown[#unknown + 1] = n end
      return
    end
    if not is_fallback then
      local it = s.instructions
      if type(it) == "function" then
        local ok, res = pcall(it, ctx)
        it = ok and res or nil
      end
      if type(it) == "string" and it ~= "" then
        instr[#instr + 1] = "## Skill: " .. n .. "\n" .. it
      end
      -- Verification is first-class. Three forms:
      --   verify = "tool"        the agent runs that tool on its output (model)
      --   verify = { tool=, nudge= }  same, with a custom nudge
      --   verify = function       CODE: runs automatically when the skill is
      --                           invoked as a unit (skills.invoke / bog.C /
      --                           the callable combinators, docs/callables.md).
      -- A function verify is not a tool the model runs, so it gets a note that
      -- the output is checked in code rather than a "run `<tool>`" nudge (which
      -- would name a nil tool).
      local v = s.verify
      if type(v) == "function" then
        instr[#instr + 1] = "### Verify \u{2014} " .. n
          .. "\nThis skill's output is checked in code before it returns; a "
          .. "failed check is raised, not ignored. Produce a result that passes."
      elseif v then
        local vtool = (type(v) == "string" and v) or v.tool
        local nudge = (type(v) == "table" and v.nudge)
          or ("Before you report this skill's work as done, run `" .. vtool
              .. "` on your output and FIX everything it flags; re-run until it "
              .. "passes. Never claim success on an unverified result.")
        if type(v) == "table" and v.code then
          nudge = nudge .. " The same check also runs in code on your answer before it "
            .. "is accepted; a failure fails the run."
        end
        instr[#instr + 1] = "### Verify \u{2014} " .. n .. "\n" .. nudge
      end
    end
    local granted = {}
    grant_tools(s, n, granted)
    for t in pairs(granted) do allow[t] = true end
    local p = {}
    for k, v in pairs(prov or { source = "local" }) do p[k] = v end
    p.grants = {}
    for t in pairs(granted) do p.grants[#p.grants + 1] = t end
    table.sort(p.grants)
    p.fallback = is_fallback or nil
    provenance[n] = p
    local fb = s.fallback
    if type(fb) == "string" then fold(fb, true)
    elseif type(fb) == "table" then for _, f in ipairs(fb) do fold(f, true) end end
  end

  for _, n in ipairs(names or {}) do fold(n, false) end
  return table.concat(instr, "\n\n"), allow, unknown, provenance
end

-- lint(name) -> { name, ok, issues, has_checker, has_verify }. Checks a skill
-- against the canonical template (docs/skills-and-tools.md): a real description,
-- instructions, and -- the point -- that a skill which PROVIDES a checker also
-- names it as `verify`, and that `verify` names a tool the skill actually
-- carries. Pure-capability skills (no checker) legitimately have no verify.
local CHECKER_PAT = { "check", "verify", "audit", "lint", "validate", "^test", "score", "grade" }
local function looks_like_checker(tname)
  for _, p in ipairs(CHECKER_PAT) do if tname:match(p) then return true end end
  return false
end
function M.lint(name)
  local s = M.load(name)
  if not s then return { name = name, ok = false, issues = { "skill not found" } } end
  local issues = {}
  if type(s.description) ~= "string" or #s.description < 12 then
    issues[#issues + 1] = "description missing or too terse (say WHAT it is and WHEN to use it)"
  end
  local it = s.instructions
  if type(it) == "function" then local ok, r = pcall(it); it = ok and r or "" end
  if type(it) ~= "string" or not it:match("%S") then
    issues[#issues + 1] = "instructions missing or empty"
  end
  local checker
  if type(s.provides) == "table" then
    for tname in pairs(s.provides) do if looks_like_checker(tname) then checker = checker or tname end end
  end
  local vtool = (type(s.verify) == "string" and s.verify)
             or (type(s.verify) == "table" and s.verify.tool) or nil
  if checker and not vtool then
    issues[#issues + 1] = "provides a checker ('" .. checker .. "') but has no `verify` slot"
  end
  if vtool then
    local ok = type(s.provides) == "table" and s.provides[vtool] ~= nil
    if not ok and type(s.tools) == "table" then
      for _, t in ipairs(s.tools) do if t == vtool then ok = true break end end
    end
    if not ok then issues[#issues + 1] = "verify names '" .. vtool .. "' which the skill neither provides nor grants" end
  end
  return { name = name, ok = #issues == 0, issues = issues,
           has_checker = checker ~= nil, has_verify = vtool ~= nil }
end

-- ---- importing: markdown (SKILL.md) -> a Lua skill --------------------------

-- A frontmatter value without its quotes. A double-quoted one has YAML's \"
-- and \\ escapes undone, because export (lua/portable.lua) writes a
-- description that way so a quote or a colon in it survives the trip.
function M.unquote(v)
  local dq = v:match('^"(.*)"$')
  if dq then return (dq:gsub('\\(["\\])', "%1")) end
  return (v:gsub("^'(.*)'$", "%1"))
end

-- A deliberately small frontmatter reader: `key: value` pairs between --- lines,
-- which is all the Agent Skills fields use. Not a YAML parser, and not pretending
-- to be one -- anything more exotic should be edited in the Lua it compiles to.
local function parse_frontmatter(text)
  local fm, body = text:match("^%-%-%-%s*\n(.-)\n%-%-%-%s*\n(.*)$")
  if not fm then return {}, text end
  local meta = {}
  for line in (fm .. "\n"):gmatch("(.-)\n") do
    local k, v = line:match("^([%w_%-]+)%s*:%s*(.-)%s*$")
    if k then meta[k:lower()] = M.unquote(v) end
  end
  return meta, body
end

-- allowed-tools as a list. Claude Code writes it comma-separated, the Agent
-- Skills spec space-separated; either splits, but never inside parentheses,
-- where `Bash(git status:*)` keeps its space.
local function split_list(v)
  if type(v) ~= "string" or v == "" then return nil end
  v = v:gsub("^%[(.*)%]$", "%1")
  local out, cur, depth = {}, {}, 0
  local function flush()
    local item = table.concat(cur):match("^%s*(.-)%s*$")
    item = item:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
    if item ~= "" then out[#out + 1] = item end
    cur = {}
  end
  for ch in v:gmatch(".") do
    if ch == "(" then depth = depth + 1 elseif ch == ")" and depth > 0 then depth = depth - 1 end
    if depth == 0 and (ch == "," or ch:match("%s")) then flush() else cur[#cur + 1] = ch end
  end
  flush()
  return #out > 0 and out or nil
end

-- Claude Code's tool names and the boggart tool that does the same job
-- (BCALL-6). A SKILL.md's allowed-tools becomes the skill's boggart allow-list
-- through this map, so a skill that names Read and Bash(git:*) scopes an agent
-- to read and bash, as it scopes Claude. Bash(<pattern>) maps to all of bash:
-- the allow-list is per tool, and the command patterns are the permission
-- gate's business, not the skill's.
M.CLAUDE_TOOLS = {
  Read = "read", Write = "write", Edit = "edit", MultiEdit = "multi_edit",
  Bash = "bash", Grep = "code_search", Glob = "list", LS = "list",
  WebFetch = "web_fetch", WebSearch = "web_search", Task = "spawn", Agent = "spawn",
}
-- And back, for export: what a boggart tool is called in a SKILL.md, so the
-- file means the same to Claude Code. A tool not here keeps its own name.
M.TO_CLAUDE = {
  read = "Read", write = "Write", edit = "Edit", multi_edit = "MultiEdit",
  bash = "Bash", code_search = "Grep", list = "LS",
  web_fetch = "WebFetch", web_search = "WebSearch", spawn = "Task",
}

-- map_allowed_tools(names) -> tools, unmapped. A lowercase name is already a
-- boggart tool (or a wildcard such as mcp__github__* or skill__x__*) and is
-- kept; a Claude name is translated; anything else is unmapped. One unmapped
-- name and the skill gets NO allow-list (tools = {}): an allow-list narrows
-- the agent, and narrowing it to the names that did map would quietly take
-- away a tool the skill said it needs (TodoWrite, NotebookEdit, ...). The
-- unmapped names come back so a caller can say which ones they were.
function M.map_allowed_tools(names)
  local tools, seen, unmapped = {}, {}, {}
  for _, raw in ipairs(names or {}) do
    local t
    if raw:match("^mcp__") or raw:match("^[%l_][%w_]*%*?$") then
      t = raw
    else
      t = M.CLAUDE_TOOLS[raw:match("^([%a_]+)%(.*%)$") or raw]
    end
    if t then
      if not seen[t] then seen[t] = true; tools[#tools + 1] = t end
    else
      unmapped[#unmapped + 1] = raw
    end
  end
  if #unmapped > 0 then return {}, unmapped end
  return tools, unmapped
end

-- Pull a "## Tools" section out of the markdown body into a `provides` map. Each
-- "### <name>" subsection becomes a tool: its prose is the description, its fenced
-- ```lua block is the body (sandboxed like any model-authored code). Returns
-- (provides, body_without_the_tools_section). This is the markdown convention that
-- lets an imported .md skill carry code, not just prose.
local function extract_tools(body)
  local hs, he = body:find("\n?##%s+[Tt]ools%s*\n")
  if not hs then return {}, body end
  local rest = body:sub(he + 1)
  local nexth = rest:find("\n##%s+%S")           -- a later level-2 heading ends the section
  local section = nexth and rest:sub(1, nexth - 1) or rest
  local tail = nexth and rest:sub(nexth) or ""
  local instructions = (body:sub(1, hs - 1) .. "\n" .. tail):gsub("^%s+", ""):gsub("%s+$", "")

  local provides = {}
  local i = 1
  while true do
    local ns, ne, nm = section:find("###%s+([%w_%- ]-)%s*\n", i)
    if not ns then break end
    local srest = section:sub(ne + 1)
    local nn = srest:find("\n###%s")
    local sub = nn and srest:sub(1, nn - 1) or srest
    i = ne + (nn or #srest)
    local lua = sub:match("```lua%s*\n(.-)\n```") or sub:match("```%s*\n(.-)\n```")
    if lua and lua:match("%S") then
      -- description = the prose in the subsection, with the code fence removed
      local desc = sub:gsub("```.-```", ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
      local tname = M.normalize_name(nm)
      if tname then
        provides[tname] = { description = (desc ~= "" and desc) or tname, body = lua }
      end
    end
  end
  return provides, instructions
end

-- parse_markdown(text) -> skill_table, suggested_name
function M.parse_markdown(text)
  if type(text) ~= "string" or not text:match("%S") then
    return nil, "empty skill document"
  end
  local meta, body = parse_frontmatter(text)
  body = (body or ""):match("^%s*(.-)%s*$")
  local name = M.normalize_name(meta.name or "")
  local desc = meta.description
  if not desc or desc == "" then
    -- Fall back to the first heading or line, so a frontmatter-less file still
    -- imports with something useful in listings.
    desc = body:match("^#+%s*(.-)%s*\n") or body:match("^(.-)\n") or "imported skill"
  end
  local tools, unmapped = M.map_allowed_tools(split_list(meta["allowed-tools"] or meta.tools or meta.allowed_tools))
  -- A "## Tools" section becomes the skill's `provides` (code); the rest is prose.
  local provides, instructions = extract_tools(body)
  if instructions == "" then return nil, "skill document has no instructions" end
  -- `verify: <tool>` frontmatter makes outcome-checking first-class (usually one
  -- of the ## Tools this document provides); resolve appends the standard nudge.
  local verify = meta.verify
  if verify == "" then verify = nil end
  -- Matt Pocock / Agent Skills: disable-model-invocation: true => user-only.
  local invocation
  local dmi = meta["disable-model-invocation"] or meta.disable_model_invocation
  if dmi == "true" or dmi == true or dmi == "yes" then
    invocation = "user"
  elseif meta.invocation == "model" or meta.invocation == "user" then
    invocation = meta.invocation
  end
  return { description = desc, instructions = instructions, tools = tools,
           unmapped_tools = #unmapped > 0 and unmapped or nil,
           provides = provides, verify = verify, invocation = invocation }, name
end

-- Render a skill as a Lua module. This is the "turned into Lua" step: the result
-- is an ordinary skill file, editable and hot-reloadable like the baked ones.
-- The header comment carries the skill's name and where it came from. Both
-- can come from outside (a cloned repo names the directory a Claude skill is
-- in, BPROJ-19), and a newline or carriage return there would end the comment
-- and run the rest as Lua when the skill compiles. So the comment gets them
-- with every control byte turned into a space; only %q-quoted fields carry
-- data through as-is.
local function comment_text(s)
  return (tostring(s):gsub("[%c\127]", " "))
end
M._comment_text = comment_text

function M.to_lua(name, skill, origin)
  local parts = {
    "-- skill: " .. comment_text(name) .. (origin and (" -- imported from " .. comment_text(origin)) or ""),
    "-- Compiled to Lua by skills.import so it is an ordinary boggart skill:",
    "-- edit it, add computed instructions, and `reload` to hot-swap it.",
    "return {",
    "  description = " .. string.format("%q", skill.description or name) .. ",",
  }
  if skill.invocation == "model" or skill.invocation == "user" then
    parts[#parts + 1] = "  invocation = " .. string.format("%q", skill.invocation) .. ","
  end
  local it = skill.instructions
  if type(it) == "string" and it ~= "" then
    -- A long block reads far better as [[...]] than an escaped one-liner, but
    -- only when the text cannot close the bracket itself.
    if not it:find("]]", 1, true) and not it:find("\\", 1, true) then
      parts[#parts + 1] = "  instructions = [[\n" .. it .. "\n]],"
    else
      parts[#parts + 1] = "  instructions = " .. string.format("%q", it) .. ","
    end
  end
  local tools = skill.tools or {}
  if #tools > 0 then
    local q = {}
    for i, t in ipairs(tools) do q[i] = string.format("%q", t) end
    parts[#parts + 1] = "  tools = { " .. table.concat(q, ", ") .. " },"
  else
    parts[#parts + 1] = "  tools = {},"
  end
  -- fallback skills (backup tool sources), if declared
  local fb = skill.fallback
  if type(fb) == "string" then
    parts[#parts + 1] = "  fallback = " .. string.format("%q", fb) .. ","
  elseif type(fb) == "table" and #fb > 0 then
    local q = {}
    for i, f in ipairs(fb) do q[i] = string.format("%q", f) end
    parts[#parts + 1] = "  fallback = { " .. table.concat(q, ", ") .. " },"
  end
  -- verify: the outcome-check tool (string), or { tool, nudge } for custom wording.
  local vf = skill.verify
  if type(vf) == "string" then
    parts[#parts + 1] = "  verify = " .. string.format("%q", vf) .. ","
  elseif type(vf) == "table" and type(vf.tool) == "string" then
    parts[#parts + 1] = "  verify = { tool = " .. string.format("%q", vf.tool)
      .. (vf.nudge and (", nudge = " .. string.format("%q", vf.nudge)) or "")
      .. (vf.code and ", code = true" or "") .. " },"
  end
  -- provides: emitted as PURE DATA -- `body` as a quoted string, schema via
  -- util.serialize. A `run` function is not serializable, so a saved/round-tripped
  -- skill can only ever carry sandboxed bodies (raw closures live solely in the
  -- baked, in-repo skill files). This is the structural half of the trust boundary.
  -- Keyed by name, sorted so the file is stable across saves.
  local provides = skill.provides or {}
  local names = {}
  for tname, p in pairs(provides) do
    if type(p) == "table" and type(p.body) == "string" then names[#names + 1] = tname end
  end
  table.sort(names)
  if #names > 0 then
    parts[#parts + 1] = "  provides = {"
    for _, tname in ipairs(names) do
      local p = provides[tname]
      parts[#parts + 1] = "    [" .. string.format("%q", tname) .. "] = {"
      parts[#parts + 1] = "      description = " .. string.format("%q", p.description or tname) .. ","
      parts[#parts + 1] = "      input_schema = " ..
        util.serialize(p.input_schema or { type = "object", properties = {} }) .. ","
      parts[#parts + 1] = "      body = " .. string.format("%q", p.body) .. ","
      if p.cpu == true then parts[#parts + 1] = "      cpu = true," end
      parts[#parts + 1] = "    },"
    end
    parts[#parts + 1] = "  },"
  end
  -- origin: the shared pack this skill's tools came from, which decides what
  -- they may do (lua/packtrust.lua). Kept with the bodies it is about.
  if type(skill.origin) == "table" then
    parts[#parts + 1] = "  origin = " .. util.serialize(skill.origin) .. ","
  end
  parts[#parts + 1] = "}"
  parts[#parts + 1] = ""
  return table.concat(parts, "\n")
end

-- Persist a skill as Lua, and make it live immediately. `store` is "file" (the
-- default -- a Lua file under the overlay, editable + hot-reloadable) or "db"
-- (the same Lua source in the SQLite kv store, under key skill:<name> -- portable,
-- travels with the store, no stray files). Either way the payload is the SAME
-- pure-data Lua the skill is compiled from, so the two backends are interchangeable.
function M.save(name, skill, origin, store)
  local err = M.validate(skill)
  if err then return nil, err end
  local src = M.to_lua(name, skill, origin)
  -- Compile before persisting: never store a skill that will not load.
  local chunk, cerr = load(src, "@skill:" .. name)
  if not chunk then return nil, "generated skill does not compile: " .. tostring(cerr) end

  local where
  if store == "db" then
    if not (bog.store and bog.store.kv_set) then return nil, "the store is not open" end
    bog.store.kv_set("skill:" .. name, src)
    M._dbcache = M._dbcache or {}; M._dbcache[name] = nil -- drop the cached table
    where = "Stored skill '" .. name .. "' in the database."
  else
    local dir = M.dir()
    sys.mkdir_p(dir)
    local path = dir .. "/" .. name .. ".lua"
    local f, ferr = io.open(path, "w")
    if not f then return nil, "cannot write " .. path .. ": " .. tostring(ferr) end
    f:write(src); f:close()
    where = "Written as Lua to " .. path
  end
  package.loaded["skills." .. name] = nil
  -- Make provided tools live immediately: re-materialize this one skill (compiles
  -- new/changed bodies into the registry and prunes any it dropped). Guarded --
  -- during early boot `tools` may not be wired yet; the load-time materialize
  -- covers that case.
  local ok, T = pcall(require, "tools")
  if ok and T and T.materialize_skill then pcall(T.materialize_skill, name) end
  return where
end

-- import(text, name_hint, origin, store) -> name, where | nil, err
function M.import(text, name_hint, origin, store)
  local skill, name_or_err = M.parse_markdown(text)
  if not skill then return nil, name_or_err end
  local name = M.normalize_name(name_hint or "") or name_or_err
  if not name then return nil, "could not determine a skill name; pass one" end
  local where, err = M.save(name, skill, origin, store)
  if not where then return nil, err end
  return name, where
end

-- ---- the tools the model is offered ----------------------------------------

M.tools = {
  skills = {
    description = "List available skills (baked-in and your own), with where each came "
      .. "from. A skill bundles instructions plus the tools an agent is allowed to use; "
      .. "name them when you spawn a sub-agent.",
    input_schema = { type = "object",
      properties = { name = { type = "string", description = "show one skill in full" },
        lint = { type = "boolean", description = "instead of listing, report each skill's "
          .. "conformance to the skill template (docs/skills-and-tools.md): description, "
          .. "instructions, and whether a skill that provides a checker names it as `verify`" } } },
    run = function(a)
      if a.lint then
        local names = {}
        if type(a.name) == "string" and a.name ~= "" then names = { a.name }
        else for _, r in ipairs(M.list()) do names[#names + 1] = r.name end; table.sort(names) end
        local out = {}
        for _, n in ipairs(names) do
          local r = M.lint(n)
          out[#out + 1] = string.format("%-4s %-16s %s", r.ok and "OK" or "FAIL", n,
            (#r.issues > 0) and table.concat(r.issues, "; ")
              or (r.has_verify and "[verify]" or (r.has_checker and "[checker]" or "")))
        end
        return table.concat(out, "\n")
      end
      if type(a.name) == "string" and a.name ~= "" then
        -- at the version the calling run started with, if it has the skill
        local ext = package.loaded["extensions.loader"]
        local pin = ext and ext.current_pin()
        local s, prov = M.load(a.name, pin)
        if not s and pin and not prov then s, prov = M.load(a.name) end
        if not s then return "Tool error: [tool_not_found] " .. (prov or "no skill named '" .. a.name .. "'") end
        local it = s.instructions
        if type(it) == "function" then it = "(computed at resolve time)" end
        local src = (M.sources({ [a.name] = prov }) or {})[a.name]
        if src then
          src = string.format("\nfrom: %s %s, version %s%s", src.source,
            src.pack or (src.teams and table.concat(src.teams, ", ")) or "", tostring(src.version),
            src.from and (", by " .. src.from .. " (" .. tostring(src.signed) .. ")") or "")
        end
        return string.format("%s\n%s%s\n\ntools: %s\n\n%s", a.name,
          s.description or "", src or "", table.concat(s.tools or {}, ", "), tostring(it or ""))
      end
      local rows = M.list()
      if #rows == 0 then return "(no skills)" end
      local out = {}
      for _, r in ipairs(rows) do
        -- a Claude skill is listed from its frontmatter, not compiled
        local s = r.lazy and { invocation = r.invocation, description = r.description } or M.load(r.name)
        local inv = (s and s.invocation) or "model"
        local src = r.lazy and (r.source .. " (" .. tostring(r.origin) .. ")") or r.source
        out[#out + 1] = string.format("%-16s %-6s %-22s %s", r.name, inv, src,
          (s and s.description) or "?")
      end
      return table.concat(out, "\n")
    end,
  },

  define_skill = {
    description = "Author a skill and persist it as Lua: a name, a description, the "
      .. "instructions an agent following it should have, the tools it may use, and "
      .. "optionally `provides` -- its OWN callable tools, so a skill is a code "
      .. "package, not just prose. `provides` is an object KEYED BY TOOL NAME; each "
      .. "value is { description, input_schema, body } where body is Lua that receives "
      .. "`args` and returns a string. Provided tools compile through the same sandbox "
      .. "as define_tool and are offered to any agent granted the skill as "
      .. "skill__<skill>__<tool> (granted with a wildcard, like an MCP server). Pass "
      .. "`verify` = the name of a check tool (usually one you provide) to make outcome "
      .. "verification a first-class part of the skill. A provided tool's body can share "
      .. "state with a skill's instructions via the `data` capability (data.put/get over "
      .. "~/.boggart/data), e.g. the rules live once and both the writer and the checker "
      .. "read them -- the single-source pattern. Pass store=\"db\" to persist into the "
      .. "database instead of a Lua file. Follow the canonical anatomy in "
      .. "docs/skills-and-tools.md (run the `skills` tool with lint=true to check "
      .. "conformance).",
    input_schema = { type = "object",
      properties = {
        name = { type = "string" },
        description = { type = "string" },
        instructions = { type = "string" },
        tools = { type = "array", items = { type = "string" } },
        provides = { type = "object", description = "tools keyed by name",
          additionalProperties = { type = "object", properties = {
            description = { type = "string" },
            input_schema = { type = "object" },
            body = { type = "string", description = "Lua body; receives `args`, returns a string" },
          }, required = { "body" } } },
        verify = { type = "string", description = "name of a tool (usually one this "
          .. "skill `provides`) that CHECKS the skill's outcome -- the mechanical "
          .. "'did it actually work?' pass. boggart appends a standard 'run it and fix "
          .. "everything it flags before you finish' nudge to the instructions, so "
          .. "verification is part of the skill, not prose you rewrite each time." },
        invocation = { type = "string", enum = { "model", "user" },
          description = "who may reach for this skill: \"model\" (default discoverable "
            .. "via find_skill) or \"user\" (only when explicitly granted)" },
        store = { type = "string", enum = { "file", "db" },
          description = "where to persist (default file)" },
      }, required = { "name", "instructions" } },
    run = function(a)
      local name = M.normalize_name(a.name)
      if not name then return "Tool error: [validation_error] invalid skill name" end
      -- Compile-check each provided body up front, so a broken body is fixable
      -- input to define_skill (like tool_define), never a persisted dud.
      local T, nprov = require("tools"), 0
      for tname, p in pairs(a.provides or {}) do
        nprov = nprov + 1
        if type(p) ~= "table" or type(p.body) ~= "string" then
          return "Tool error: [validation_error] provides '" .. tostring(tname)
            .. "' must be a table with a Lua 'body'"
        end
        local ok, err = pcall(T.build_def, tname, p.description or tname, p.input_schema, p.body)
        if not ok then
          return "Tool error: [validation_error] provides '" .. tostring(tname) .. "': "
            .. (tostring(err):gsub("^.-tool body compile error: ", ""))
        end
      end
      local skill = { description = a.description or name, instructions = a.instructions,
                      tools = a.tools or {}, provides = a.provides or {}, verify = a.verify,
                      invocation = a.invocation }
      local path, err = M.save(name, skill, nil, a.store)
      if not path then return "Tool error: [validation_error] " .. tostring(err) end
      return string.format("Defined skill '%s' (%d tools, %d provided). %s",
        name, #(a.tools or {}), nprov, path)
    end,
  },

  import_skill = {
    description = "Import a skill written as markdown (a SKILL.md with YAML frontmatter, "
      .. "the ecosystem's format) by COMPILING it to a boggart Lua skill -- one substrate. "
      .. "A `## Tools` section becomes the skill's code: each `### <name>` subsection with a "
      .. "```lua fenced block becomes a provided tool (its prose is the description, the fence "
      .. "is the body, compiled sandboxed). Give a 'path' to read or the 'text' itself; pass "
      .. "store=\"db\" to keep it in the database. After import it is an ordinary editable skill.",
    input_schema = { type = "object",
      properties = {
        path = { type = "string", description = "path to a SKILL.md" },
        text = { type = "string", description = "the markdown itself" },
        name = { type = "string", description = "override the skill name" },
        store = { type = "string", enum = { "file", "db" }, description = "where to persist (default file)" },
      } },
    run = function(a)
      local text, origin = a.text, "text"
      if type(a.path) == "string" and a.path ~= "" then
        local f = io.open(a.path, "r")
        if not f then return "Tool error: [host_capability_error] cannot read " .. a.path end
        text = f:read("a"); f:close(); origin = a.path
      end
      if type(text) ~= "string" or text == "" then
        return "Tool error: [validation_error] import_skill needs 'path' or 'text'"
      end
      local name, where = M.import(text, a.name, origin, a.store)
      if not name then return "Tool error: [validation_error] " .. tostring(where) end
      local s = M.load(name)
      local nprov = 0
      for _ in pairs((s and s.provides) or {}) do nprov = nprov + 1 end
      return string.format("Imported skill '%s' (%d provided tool%s). %s",
        name, nprov, nprov == 1 and "" or "s", where)
    end,
  },
}

-- ---- saved paths: which file did this invocation write? -------------------
--
-- A draft->checker skill writes to a file the model names at run time, so an
-- arg-free verify FUNCTION cannot know which file to check. A provided tool
-- that declares `saves = "<arg>"` (or calls record_saved itself) records the
-- path into the ctx of the unit invocation that owns it: ctx.saved_path is the
-- last one, ctx.saved_paths all of them in order. The built-in file tools
-- (write, edit, multi_edit, apply_patch) record what they wrote too, so a skill
-- with no save tool of its own still gets its file checked. Units are kept per actor, so
-- two swarm children running the same skill never see each other's files.
-- Outside a unit invocation (a skill merely granted to a chat) nothing is
-- recorded: there is no ctx and no verify waiting on one.
local units = {}   -- actor key -> stack of { ctx =, names = { [skill] = true } }

local function actor_key()
  local okc, id = pcall(function() return bog.sched and bog.sched.current() end)
  if okc and id ~= nil then return id end
  return "main"
end

local function unit_push(ctx, names)
  local key = actor_key()
  local stack = units[key] or {}
  units[key] = stack
  stack[#stack + 1] = { ctx = ctx, names = names }
  ctx.saved_paths = ctx.saved_paths or {}
  ctx.__unit_key = key
end

-- Popped by identity, not position: a finally can run after a nested unit
-- raised past its own pop, and must still remove exactly its own entry.
local function unit_pop(ctx)
  local key = ctx.__unit_key
  local stack = key ~= nil and units[key]
  if not stack then return end
  for i = #stack, 1, -1 do
    if stack[i].ctx == ctx then table.remove(stack, i); break end
  end
  if #stack == 0 then units[key] = nil end
end

-- unit_ctx(skill?) -> the ctx of the innermost unit invocation on this actor
-- running `skill` (any skill when nil), or nil outside one. A provided tool
-- uses it to leave its structured result where its skill's verify reads it.
function M.unit_ctx(skill)
  local stack = units[actor_key()]
  if not stack then return nil end
  for i = #stack, 1, -1 do
    local u = stack[i]
    if skill == nil or u.names[skill] then return u.ctx end
  end
  return nil
end

-- record_saved(path, skill?, builtin?) -> true when a unit took it. `builtin`
-- marks a write by a general file tool: it lands in saved_paths, but it never
-- displaces a path the skill's own save tool declared. That tool says which file
-- is the deliverable; a notes file written afterwards is not.
function M.record_saved(path, skill, builtin)
  if type(path) ~= "string" or path == "" then return false end
  local ctx = M.unit_ctx(skill)
  if not ctx then return false end
  if not builtin then ctx.__saved_declared = true end
  if not (builtin and ctx.__saved_declared) then ctx.saved_path = path end
  -- A save tool whose body goes through `write` reports the one write twice.
  if ctx.saved_paths[#ctx.saved_paths] ~= path then ctx.saved_paths[#ctx.saved_paths + 1] = path end
  return true
end

-- The current actor's open units, for tests and diagnostics.
function M.open_units() return #(units[actor_key()] or {}) end

-- The first component of every unit: opens the saved-path scope before any
-- skill's own before runs and closes it after every finally (finally runs in
-- reverse, so the first component's runs last; verifiers run before both).
local function unit_scope(names)
  return {
    name = "unit_scope",
    before = function(ctx) unit_push(ctx, names) end,
    finally = function(ctx) unit_pop(ctx) end,
  }
end

-- A `verify` FUNCTION is a verifier, not cleanup. Callable runs it after the
-- body and before finalizers, and retains its failure alongside cleanup errors.
local function verify_component(name, fn)
  return {
    name = "verify",
    verify = function(ctx, res)
      local ok = fn(res, ctx)
      if ok == true then return true end
      -- verify_cmd.green's "nothing to run" is not a pass and not a red run:
      -- say so in words, so the caller supplies a command instead of looping.
      if type(ok) == "table" and ok.unverified then
        return "skill '" .. name .. "': unverified: no test command found; pass one explicitly"
      end
      return "skill '" .. name .. "': " ..
        (type(ok) == "string" and ok or tostring(ok))
    end,
  }
end

-- A verify TOOL marked code = true, run as a verifier on a unit's answer.
-- A stored skill cannot hold a verify function (it is pure data), so a skill
-- whose check is a sandboxed tool body (a domain-pack verifier, a provided
-- checker) gets the same code check this way. The tool is called with
-- { output = the answer as text, task, path = the file the unit saved last,
-- paths = every file it saved }.
-- Its verdict is strict: a plain string passes only when it says ok/pass or
-- its last `VERDICT:` line does, so a verifier that answers "total must be
-- positive" fails the run with that reason instead of passing because it
-- printed something. The VERDICT form is what checkers written for a model to
-- run already print; without it their PASS would fail the run.
local PASS_WORDS = { ok = true, pass = true, passed = true, ["true"] = true }
function M.tool_verdict(out)
  if out == true then return true end
  if type(out) == "table" then return require("verify_cmd").judge(out) end
  if type(out) ~= "string" then return false, "the verifier answered nothing" end
  local word = out:match("^%s*(.-)%s*$"):lower():gsub("[%.!]$", "")
  if PASS_WORDS[word] then return true end
  if out:match("^%[exit=") then return require("verify_cmd").judge(out) end
  -- Line-anchored, and never from a tool that failed to run: an error or a
  -- finding may quote the text being checked.
  if not out:find("^%s*Tool error") then
    local line
    for l in out:gmatch("[^\r\n]+") do
      if l:find("^%s*VERDICT:") then line = l:match("^%s*(.-)%s*$") end
    end
    if line then
      if PASS_WORDS[(line:match("^VERDICT:%s*(%a+)") or ""):lower()] then return true end
      return false, line:sub(1, 300)
    end
  end
  return false, out:sub(1, 300)
end

local function verify_tool_component(name, sk)
  local v = sk.verify
  local vtool = type(v) == "table" and v.tool
  if not (vtool and v.code) then return nil end
  -- a provided tool is registered under the skill's namespace
  if type(sk.provides) == "table" and sk.provides[vtool] then
    vtool = "skill__" .. name .. "__" .. vtool
  end
  return {
    name = "verify_tool",
    verify = function(ctx, res)
      local text = res
      if type(text) ~= "string" then
        local okj, enc = pcall(require("json").encode, res)
        text = okj and enc or tostring(res)
      end
      local args = { output = text, task = ctx.args and ctx.args.task, path = ctx.saved_path,
        paths = ctx.saved_paths and #ctx.saved_paths > 0 and ctx.saved_paths or nil }
      local value, err = require("invoke").call(nil, vtool, args,
        { registry = rawget(_G, "bog") and bog.tools or require("tools") })
      if err then
        return "skill '" .. name .. "': " .. vtool .. ": " .. tostring(err.message or err.code)
      end
      local passed, why = M.tool_verdict(value)
      if passed then return true end
      return "skill '" .. name .. "': " .. tostring(why)
    end,
  }
end

-- A component whose steps run at `pin`: what they call by name (a verify tool)
-- is the version that came with the skill, also outside the agent's tool calls.
local function pinned(pin, c)
  local ext = package.loaded["extensions.loader"]
  if not (pin and ext) then return c end
  local out = {}
  for k, v in pairs(c) do
    out[k] = type(v) == "function" and function(...) return ext.with_pin(pin, v, ...) end or v
  end
  return out
end

-- as_callable(name) -> a Callable GameObject for the skill: its before/run/
-- finally become the main component, and any `components` list on the skill is
-- attached in order. Nil for an unknown skill. This is how a skill runs as
-- CODE -- before can short-circuit the model with { done = ... }, finally
-- always runs the verify/teardown -- callable from anywhere, the same object
-- the model adopts as prose. The version is the one the run calling it is
-- pinned to (pin, else loader.run_pin). A pack the pin does not name is taken
-- as it is, as its tools are; nil, why when the pinned version is refused or
-- has no such skill.
function M.as_callable(name, pin)
  local ext = package.loaded["extensions.loader"]
  pin = pin or (ext and ext.run_pin()) or nil
  local sk, prov = M.load(name, pin)
  if not sk and pin and not prov then
    sk, prov = M.load(name)
    local held = sk and prov and prov.pack and (pin.packs or {})[prov.pack]
    if held then
      return nil, prov.pack .. "@" .. held.version .. ", which this run is pinned to, has no skill " .. name
    end
  end
  if not sk then return nil, type(prov) == "string" and prov or nil end
  local callable = require("callable")
  local node = callable.new({ name = name })
  node:attach(unit_scope({ [name] = true }))
  node:attach(pinned(pin, { name = name, before = sk.before, run = sk.run, finally = sk.finally,
    prefer = sk.prefer }))
  for _, c in ipairs(sk.components or {}) do node:attach(pinned(pin, c)) end
  if type(sk.verify) == "function" then node:attach(pinned(pin, verify_component(name, sk.verify))) end
  local vt = verify_tool_component(name, sk)
  if vt then node:attach(pinned(pin, vt)) end
  return node
end

-- unit(names, body) -> a Callable running the named skills' lifecycle around
-- `body`, and whether any of them has a lifecycle at all. This is a spawned
-- child whose job IS these skills (spawn{ skills = {...} }): every skill's
-- before (in the order named) can short-circuit the child or set facts, the
-- body is the child's own turn, and every verify FUNCTION and finally gates
-- what it hands back. A skill's code `run` is not used here: its input is the
-- skill's own args, and the child's input is a task in prose. Unknown names
-- are skipped (new_agent has already refused them). opts.resumed: the child
-- is in the middle of its work, so a before gathers its facts again and no
-- longer answers in its place ("nothing to do" was judged when it started).
-- opts.pin: the child's; a skill whose pinned version is refused fails it.
function M.unit(names, body, opts)
  local pin = opts and opts.pin
  local function setup(fn)
    if not (fn and opts and opts.resumed) then return fn end
    return function(ctx)
      local pre = fn(ctx)
      return type(pre) == "table" and { set = pre.set } or nil
    end
  end
  local callable = require("callable")
  local set = {}
  for _, n in ipairs(names or {}) do set[n] = true end
  local node = callable.new({ name = "unit:" .. table.concat(names or {}, "+") })
  node:attach(unit_scope(set))
  local any = false
  for _, n in ipairs(names or {}) do
    local sk, why = M.load(n, pin)
    if not sk and type(why) == "string" then   -- refused since the child was made: its checks would be missing
      node:attach({ name = n, before = function() error(why, 0) end }); any = true
    end
    if sk then
      if sk.before or sk.finally then
        node:attach(pinned(pin, { name = n, before = setup(sk.before), finally = sk.finally })); any = true
      end
      for _, c in ipairs(sk.components or {}) do
        local copy = {}
        for k, v in pairs(c) do if k ~= "run" then copy[k] = v end end
        copy.before = setup(copy.before)
        node:attach(pinned(pin, copy)); any = true
      end
      if type(sk.verify) == "function" then node:attach(pinned(pin, verify_component(n, sk.verify))); any = true end
      local vt = verify_tool_component(n, sk)
      if vt then node:attach(pinned(pin, vt)); any = true end
    end
  end
  node:attach({ name = "body", run = body })
  return node, any
end

-- invoke(name, ctx) -> run the skill's code path directly. The deterministic
-- door: no model turn unless a run demands one. Raises for an unknown skill so
-- a typo is loud.
function M.invoke(name, ctx)
  local node, why = M.as_callable(name)
  if not node then error("unknown skill: " .. tostring(name) .. (why and ": " .. why or ""), 0) end
  return node(ctx)
end

return M
