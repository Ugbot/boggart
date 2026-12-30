-- testrun/confine.lua -- a step inside the OS sandbox agents' commands have
-- (lua/jail.lua), and what of it the verdict may claim (docs/testrun.md,
-- "Confinement").
--
--   ctx.sandbox = confine.ready(plan)              -- once a run: nil, { name, held } or { why, infra }
--   local box, why = confine.box(ctx, step, run, vars)
--   box.wrap(argv)  box.name  box.network          -- "seatbelt" | "landlock:vN"; true when held
--
-- A step the manifest confines writes to its run dir, to the declared outputs (a
-- build's own, a suite's needs') and to project.caches, and nowhere else. It reads
-- everything but the user's credential files.
--
-- What the caller's own commands run in (jail.settings: the process's sandbox,
-- narrowed by its thread's and its agent's) is the least every step gets, whatever the
-- manifest says: the tests are as the agent left them. The two are stated as one
-- policy and applied once, since macOS puts no sandbox in a sandbox.
local uv = require("uv")
local dsl = require("testrun.dsl")

local M = {}

-- wants(plan, step): the profile decides for every step; without its word, a
-- suite asks by saying what network it may use.
function M.wants(plan, step)
  local level = plan.profile and plan.profile.sandbox
  if level then return level ~= "none" end
  return step.network == "none" or step.network == "localhost"
end

-- available() -> name | nil, why. Asked of the OS: a process that is itself in
-- a sandbox can be refused another one, and macOS does refuse it.
function M.available()
  local jail = require("jail")
  local name = jail.backend()
  if not name then return nil, "this platform has none" end
  if name == "landlock" then name = "landlock:v" .. tostring(sys.caps().jail_abi or "?") end
  local prof, why = jail.policy({ mode = "read-only", network = "deny" })
  if not prof then return nil, tostring(why) end
  local r = require("proc").run{ argv = jail.argv(prof, { "/bin/sh", "-c", ":" }), timeout_s = 10, grace_s = 1 }
  if r.code ~= 0 then
    return nil, "the OS did not apply one (already in a sandbox?): " .. tostring(r.out):gsub("%c+", " "):sub(1, 200)
  end
  return name
end

-- The jail's network word for a step, whether it holds what the step declared,
-- and why not. held: the caller's own sandbox, whose network is the most there is.
local function network(name, step, held)
  local word = step.network == "none" and "deny" or step.network == "localhost" and "loopback" or "allow"
  if held then word = require("jail").narrow({ network = word }, { network = held.network }).network end
  if word ~= "loopback" or not name:find("^landlock") then return word, word ~= "allow" end
  if held and held.network == "loopback" then
    return word, false, "Landlock holds TCP by port, not by address: the ports the sandbox allows are open on every host"
  end
  return "allow", false, "Landlock holds TCP by port, not by address, so localhost cannot be stated: the suite ran with the host's network"
end

-- workspace() -> where the caller's commands may write: where its bash starts (its
-- worktree, its thread's, the project's root), else the process's directory. A plan's
-- root or a skill's `dir` is a folder somebody named, and does not move it.
function M.workspace()
  local okt, tools = pcall(require, "tools")
  if okt and tools.bash_dir then
    local okr, root = pcall(tools.bash_dir)
    if okr and root and root ~= "" and sys.stat(root) == "dir" then return root end
  end
  return sys.cwd and sys.cwd() or nil
end

-- A sandbox that only the environment asks for, in a shell an agent drives, is the
-- one that shell is in already.
local function around(s)
  return s.source == "BOGGART_SANDBOX" and require("jail").floor() == nil and require("story.view").agent_invoked()
end

-- ready(plan, workspace) -> nil: no step is confined
--   { name, held, workspace }   the sandbox, and the caller's own settings when it has one
--   { why, infra, around }      there is none; infra: so nothing may run
function M.ready(plan, workspace)
  local jail = require("jail")
  workspace = workspace or M.workspace()
  local probe, refused = jail.wrap("true", workspace)      -- what a command of the caller's would get
  if not probe then return { why = refused, infra = refused } end
  local held = jail.settings()
  if not held or held.mode == "off" then held = nil end
  local any = held ~= nil
  for _, list in ipairs({ plan.builds, plan.suites }) do
    for _, s in ipairs(list) do any = any or M.wants(plan, s) end
  end
  if not any then return nil end
  local required = plan.profile and plan.profile.sandbox == "required"
  local name, why = M.available()
  if not name and held and not around(held) then
    why = string.format("sandbox: %s was asked for (%s) and could not be applied; nothing was run: %s", held.mode, held.source, why)
    return { why = why, infra = why }
  end
  if not name then return { why = why, infra = required and "the profile requires a sandbox: " .. why or nil, around = held } end
  for _, s in ipairs(required and plan.suites or {}) do
    local _, ok, unheld = network(name, s, held)
    if unheld and not ok then return { why = unheld, infra = string.format("suite '%s' under a required sandbox: %s", s.name, unheld) } end
  end
  return { name = name, held = held, workspace = workspace }
end

-- ---- where it may write ------------------------------------------------------------

local function inside(p, dir) return p == dir or dir == "/" or p:sub(1, #dir + 1) == dir .. "/" end

-- Links resolved, also of a path whose end does not exist yet.
local function real(p)
  local rest = ""
  while true do
    local r = uv.fs_realpath(p)
    if r then return (r == "/" and rest ~= "") and rest or r .. rest end
    local up, leaf = p:match("^(.*)/([^/]+)$")
    if not up then return p .. rest end
    p, rest = up == "" and "/" or up, "/" .. leaf .. rest
  end
end

local function home() return os.getenv("HOME") or uv.os_homedir() end

-- The directory or file a declared output names: what stands before its first
-- wildcard. dir: it can only be a directory.
local function literal(path)
  local head = path:match("^([^*?%[]*)[*?%[]")
  if head then return head:match("^(.*)/[^/]*$") or "", true end
  return (path:gsub("/+$", "")), path:sub(-1) == "/"
end

-- output(root, declared, globs) -> path | nil, why. An output is in the checkout
-- and holds neither its .git nor a file that judges the work.
local function output(root, declared, globs)
  local protect = require("testrun.protect")
  local path, dir = literal(declared)
  path = real(require("perm").normalise(path, root))
  if not inside(path, root) then return nil, "is outside the project: a directory there is declared in project.caches" end
  if path == root then return nil, "is the whole project" end
  local rel = path:sub(#root + 2)
  if inside(rel:lower(), ".git") then return nil, "is the repository's .git" end
  if protect.is_config(rel) or protect.match(rel, globs) then return nil, "is a protected path" end
  for _, g in ipairs(globs) do
    local at = literal(tostring(g):gsub("^%./", ""))
    if at ~= "" and inside(at:lower(), rel:lower()) then return nil, "holds the protected " .. g end
  end
  return path, dir
end

-- cache(ctx, declared) -> path | nil, why. Never the checkout or a part of it (that is
-- an output, with its rules), the home itself or where Boggart keeps verdicts and its store.
local function cache(ctx, root, declared)
  local path = declared:gsub("^~/", function() return home() .. "/" end)
  if path:sub(1, 1) ~= "/" then return nil, "is not an absolute path or one under ~/" end
  path = real(require("perm").normalise(path))
  for _, keep in ipairs({ root, real(home()), ctx.base and real(ctx.base), bog and bog.userdir and real(bog.userdir) }) do
    if keep and inside(keep, path) then return nil, "holds " .. keep end
  end
  if inside(path, root) then return nil, "is in the project: a directory there is declared in a build's outputs" end
  for _, keep in ipairs({ ctx.base and real(ctx.base), bog and bog.userdir and real(bog.userdir) }) do
    if keep and inside(path, keep) then return nil, "is in " .. keep end
  end
  return path, true
end

-- box(ctx, step, run, vars) -> box | nil, why (a policy that cannot be stated:
-- the step does not start). Without a sandbox, a box that wraps nothing.
-- box.info: the caller's own sandbox, for jail.denial to explain a failure with.
function M.box(ctx, step, run, vars)
  local jail = require("jail")
  local sb, plan = ctx.sandbox or {}, ctx.plan
  local held, asks = sb.held, M.wants(plan, step)
  -- A person can make a thread's sandbox stricter while its tests run.
  local now, nwhy = jail.settings()
  if not now then return nil, nwhy end
  if now.mode ~= "off" and not jail.at_least(held or sb.around, now) then
    return nil, "the caller's own became stricter while the run was going (" .. jail.text(now) .. "): run it again"
  end
  if not (sb.name and (held or asks)) then
    return { wrap = function(argv) return argv end, network = false, why = asks and sb.why and ("no sandbox: " .. sb.why) or nil }
  end
  local root, roots = real(plan.root), { real(run.dir) }
  -- where the caller's own commands may write; ctx.own: a folder the runner made for the run
  local most = held and jail.profile(held, sb.workspace)
  if most and ctx.own then most.write_roots[#most.write_roots + 1] = ctx.own end
  local function allowed(path)
    if not most or most.tmp and jail.in_temp(path) then return true end
    for _, r in ipairs(most.write_roots) do if inside(path, real(r)) then return true end end
    return false
  end
  if held and not asks then
    for _, r in ipairs(most.write_roots) do roots[#roots + 1] = r end
    if most.tmp then roots[#roots + 1] = sys.tmpdir() end
  end
  local globs = plan.project and plan.project.protect or {}
  local function add(what, declared, path, dir)
    if not path then return string.format("%s %q %s", what, declared, dir) end
    if not allowed(path) then return end
    -- Landlock ties a rule to a file that is there; Seatbelt to its name.
    if sb.name:find("^landlock") and sys.stat(path) == nil then
      if not dir then return string.format("%s %q does not exist: Landlock needs a directory, declared as %q", what, declared, declared .. "/") end
      local okm, merr = sys.mkdir_p(path)
      if not okm then return string.format("%s %q: %s", what, declared, tostring(merr)) end
    end
    roots[#roots + 1] = path
  end
  local declares = asks and step.outputs and { step } or {}
  for _, n in ipairs(asks and step.needs or {}) do
    for _, b in ipairs(plan.builds) do if b.name == n then declares[#declares + 1] = b end end
  end
  for _, b in ipairs(declares) do
    for _, o in ipairs(b.outputs or {}) do
      local why = add("output", o, output(root, dsl.expand(o, vars), globs))
      if why then return nil, why end
    end
  end
  for _, c in ipairs(asks and plan.project and plan.project.caches or {}) do
    local why = add("cache", c, cache(ctx, root, c))
    if why then return nil, why end
  end
  local word, ok, unheld = network(sb.name, step, held)
  local prof, why = jail.policy({ mode = "workspace-write", network = word, write_roots = roots,
    tmp = held and not asks and most.tmp or false, ports = held and held.ports })
  if not prof then return nil, tostring(why) end
  -- The credential files, where the user has them: the jail reads "~" from the
  -- step's own HOME. A suite may write a .env of its own in its run dir, unless the
  -- caller's own commands could not read one either.
  for i, g in ipairs(prof.read_deny) do
    if not held then g = g:gsub("^%*%*/", "~/") end
    prof.read_deny[i] = g:gsub("^~/", function() return real(home()) .. "/" end)
  end
  -- what the manifest confined is the manifest's to explain
  local info = held and (not asks or held.mode == "read-only") and { mode = held.mode, network = word, root = sb.workspace, source = held.source }
  return { name = sb.name, network = ok, why = unheld, info = info or nil, wrap = function(argv) return jail.argv(prof, argv) end }
end

-- What the jail said when it did not start the program, or nil. Its exit codes
-- are also a program's own, so its message has to be there too.
function M.unstarted(code, log)
  if code ~= 2 and code ~= 125 and code ~= 127 then return nil end
  local f = log and io.open(log, "rb")
  local line = f and f:read("l")
  if f then f:close() end
  return line and line:find("^jail: ") and "did not start in its sandbox: " .. line:sub(1, 300) or nil
end

return M
