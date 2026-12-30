-- modes.lua -- the subcommand and flag registry (bog.modes, bog.flags).
--
-- `boggart <word>` used to mean one of the strcmp branches in src/boggart.c or
-- a one-shot prompt, so a new subcommand (a worker, a daemon, a sync job) was
-- a patch to C and to boot.lua's dispatch chain. An extension (lua/ext.lua)
-- now registers one here instead:
--
--   bog.modes.register("hello", {
--     help  = "say hello",
--     flags = { ["node-id"] = { value = true, help = "which node" },
--               verbose     = { help = "say more" } },
--     run   = function(ctx) ... return 0 end,   -- ctx.args, ctx.flags, ctx.argv
--   })
--   bog.flags.declare{ name = "trace-id", value = true, help = "..." }  -- any mode
--
-- C does not guess flag arity (it cannot know an extension's flags): it hands
-- over the raw words (boggart.argv), the first bare word (boggart.subcommand)
-- and the arity of its own flags (boggart.core_flags), and the parse happens
-- here against what was declared. A flag nobody declared is a warning, never an
-- exit: a typo in a long unattended run should not throw the run away.
local M = {}

local registry, order = {}, {}
local declared = {}          -- global flags: name -> spec
M.values = {}                -- parsed global flag values for this run

-- Words a mode may not take: C dispatches the builtins itself and would never
-- hand the word over, and the method names below would shadow the API.
local METHODS = { register = true, get = true, list = true, unregister = true }

local function cli() return rawget(_G, "boggart") or {} end

local function builtin(name)
  for _, w in ipairs(cli().builtin_subcommands or {}) do
    if w == name then return true end
  end
  return false
end
M.builtin = builtin

-- A flag spec is { value = bool, help = string }; `true` alone means a boolean.
local function norm_flags(flags, where)
  local out = {}
  for name, given in pairs(flags or {}) do
    local f = given
    if type(name) ~= "string" or not name:match("^[%w][%w%-_]*$") then
      error(where .. ": bad flag name " .. tostring(name), 3)
    end
    if f == true then f = {} end
    if type(f) ~= "table" then error(where .. ": flag --" .. name .. " must be a table", 3) end
    out[name] = { name = name, value = f.value and true or false, help = f.help }
  end
  return out
end

function M.register(name, spec)
  if type(name) ~= "string" or not name:match("^[%w][%w%-_]*$") then
    error("bog.modes: a mode name is one word of letters, digits, - or _ (got " .. tostring(name) .. ")", 2)
  end
  if builtin(name) then error("bog.modes: '" .. name .. "' is reserved (a built-in subcommand)", 2) end
  if METHODS[name] then error("bog.modes: '" .. name .. "' is reserved", 2) end
  if type(spec) == "function" then spec = { run = spec } end
  if type(spec) ~= "table" or type(spec.run) ~= "function" then
    error("bog.modes: mode '" .. name .. "' needs a run function", 2)
  end
  if not registry[name] then order[#order + 1] = name end
  registry[name] = {
    name = name, run = spec.run, help = spec.help, usage = spec.usage,
    flags = norm_flags(spec.flags, "bog.modes '" .. name .. "'"),
    mcp = spec.mcp and true or false,
  }
  return registry[name]
end

function M.unregister(name)
  if not registry[name] then return end
  registry[name] = nil
  for i, n in ipairs(order) do if n == name then table.remove(order, i); break end end
end

function M.get(name) return registry[name] end

function M.list()
  local out = {}
  for _, n in ipairs(order) do out[#out + 1] = registry[n] end
  return out
end

-- bog.modes: methods, plus `bog.modes.hello = spec` / `bog.modes.hello` as
-- sugar for register/get.
M.modes = setmetatable({}, {
  __index = function(_, k)
    if METHODS[k] then return M[k] end
    return registry[k]
  end,
  __newindex = function(_, k, v)
    if v == nil then return M.unregister(k) end
    M.register(k, v)
  end,
})

-- ---- flags ------------------------------------------------------------------
local flags = {}
function flags.declare(spec)
  if type(spec) ~= "table" or type(spec.name) ~= "string" then
    error("bog.flags.declare{ name = ..., value = bool, help = ... }", 2)
  end
  local name = spec.name:gsub("^%-%-", "")
  if cli().core_flags and cli().core_flags["--" .. name] then
    error("bog.flags: --" .. name .. " is a core flag", 2)
  end
  local f = norm_flags({ [name] = spec }, "bog.flags")[name]
  declared[name] = f
  return f
end
function flags.get(name) return M.values[name] end
function flags.declared() return declared end
M.flags = flags

-- parse(argv, from, specs) -> result | nil, err
--   result.args       positional words, in order
--   result.positions  their indexes in argv
--   result.ended      the index of the `--` that ended the flags, if any
--   result.flags      declared flags: name -> value (true for a boolean)
--   result.unknown    flags nobody declared, as written
--   result.consumed   set of argv indexes taken as a flag's value
-- `specs` is name -> {value=bool}. Core flags (boggart.core_flags) are
-- recognised so their values are not mistaken for positionals; they are C's,
-- so they do not appear in result.flags.
function M.parse(argv, from, specs, core)
  core = core or cli().core_flags or {}
  local r = { args = {}, positions = {}, flags = {}, unknown = {}, consumed = {} }
  local i = from or 1
  local n = #argv
  while i <= n do
    local a = argv[i]
    if a == "--" then
      r.ended = i
      for j = i + 1, n do r.args[#r.args + 1] = argv[j]; r.positions[#r.positions + 1] = j end
      break
    elseif a:sub(1, 1) == "-" and #a > 1 then
      local name, inline = a:match("^%-%-?([^=]+)=(.*)$")
      if not name then name = a:gsub("^%-%-?", "") end
      local spec = specs[name]
      local arity = core[a] or (name and core["--" .. name])
      if spec then
        if spec.value then
          if inline then r.flags[name] = inline
          elseif i < n then r.flags[name] = argv[i + 1]; r.consumed[i + 1] = true; i = i + 1
          else return nil, "--" .. name .. " needs a value" end
        else
          r.flags[name] = (inline == nil) and true or inline
        end
      elseif arity and not inline then
        local nxt = argv[i + 1]
        if arity == "value" and nxt then r.consumed[i + 1] = true; i = i + 1
        elseif arity == "optional" and nxt and nxt:sub(1, 1) ~= "-" then r.consumed[i + 1] = true; i = i + 1 end
      elseif not arity then
        -- Nobody declared it: a boolean we know nothing about. The next word
        -- stays positional, because guessing it is a value is how a prompt
        -- silently disappeared.
        r.unknown[#r.unknown + 1] = a
      end
    else
      r.args[#r.args + 1] = a; r.positions[#r.positions + 1] = i
    end
    i = i + 1
  end
  return r
end

local function warn_unknown(who, unknown)
  for _, a in ipairs(unknown) do
    io.stderr:write("boggart: ", who, "unknown option ", a, " (ignored)\n")
  end
end

-- The extension mode this command line asks for, or nil.
function M.resolve(b)
  b = b or cli()
  local sub = b.subcommand
  if sub and not builtin(sub) and registry[sub] then return sub end
end

-- A prompt that starts with a command's name runs the command: `boggart review
-- the auth code` asks to review the pull request "the". Returns one line saying
-- how to send it as a prompt when the words read like one -- three or more
-- plain words after the command's name -- else nil. Commands that take verbs or
-- free text of their own (`boggart tracker add my new task`) are left alone
-- unless the first of those words is one no verb is spelled like.
local TAKES_WORDS = { swarm = true, bmux = true, models = true, tracker = true, story = true,
  config = true, thread = true, threads = true, export = true, role = true, team = true,
  auth = true, store = true, keys = true, connect = true, service = true, mcp = true,
  ctl = true, ssh = true, jail = true, ["exec-limits"] = true, ["extension-host"] = true }
local PROSE = {}
for w in ("the a an this that these those my our your all every some to for in on if and how why "
  .. "what when where which is are it whether"):gmatch("%S+") do PROSE[w] = true end

function M.prompt_hint(b)
  b = b or cli()
  local sub, argv = b.subcommand, b.argv or {}
  if not sub or not builtin(sub) then return nil end
  local n = 0
  for i = 2, #argv do
    if not argv[i]:match("^%a[%a']*[,.?!]?$") then break end
    n = n + 1
  end
  if n < 3 then return nil end
  if TAKES_WORDS[sub] and not PROSE[argv[2]:lower()] then return nil end
  return string.format("boggart: '%s' is a command here; to send these words as a prompt: boggart -- %s ...",
    sub, table.concat(argv, " ", 1, 3))
end

-- Core modes whose words are the run's own (not a verb's): where an
-- undeclared flag gets a warning and a declared global flag gets parsed.
local CORE_FLAG_MODES = { repl = true, oneshot = true, headless = true, swarm = true,
                          serve = true, doctor = true }

-- For a core mode: parse the declared global flags, warn about the rest, and
-- repair the prompt when C took a declared flag's value for it (C saw
-- `--trace-id 7 "fix it"` and, not knowing --trace-id, read "7" as the
-- prompt). Returns the corrected { mode, prompt }.
function M.apply_core(b, mode)
  b = b or cli()
  if not CORE_FLAG_MODES[mode] then return { mode = mode, prompt = b.prompt } end
  local r, err = M.parse(b.argv or {}, 1, declared)
  if not r then
    io.stderr:write("boggart: ", err, "\n")
    return { mode = mode, prompt = b.prompt }
  end
  for k, v in pairs(r.flags) do M.values[k] = v end
  warn_unknown("", r.unknown)
  local out = { mode = mode, prompt = b.prompt }
  local pi = b.prompt_index
  if pi and r.consumed[pi] then
    local skip = (mode == "swarm") and 1 or 0   -- argv[1] is the word "swarm"
    out.prompt = nil
    for k, pos in ipairs(r.positions) do
      if pos > skip then
        -- after `--` the prompt is every word that is left, joined with
        -- spaces: what C does when it is C that reaches the `--`
        out.prompt = r.ended and pos > r.ended and table.concat(r.args, " ", k) or r.args[k]
        break
      end
    end
    if not out.prompt and mode == "oneshot" then out.mode = "repl" end
  end
  return out
end

-- Run extension mode `name`: parse its words against its own flags plus the
-- global ones, then call it. Returns the process exit code.
function M.run(name, bog)
  local spec = registry[name]
  local b = cli()
  local specs = {}
  for k, v in pairs(declared) do specs[k] = v end
  for k, v in pairs(spec.flags) do specs[k] = v end
  local r, err = M.parse(b.argv or {}, 2, specs)
  if not r then
    io.stderr:write("boggart ", name, ": ", err, "\n")
    return 2
  end
  for k in pairs(declared) do M.values[k] = r.flags[k] end
  warn_unknown(name .. ": ", r.unknown)
  local ctx = { mode = name, args = r.args, flags = r.flags, argv = b.argv or {}, bog = bog }
  local ok, rc = xpcall(spec.run, debug.traceback, ctx)
  if not ok then
    io.stderr:write("boggart ", name, ": ", tostring(rc), "\n")
    return 1
  end
  if rc == nil or rc == true then return 0 end
  if rc == false then return 1 end
  return tonumber(rc) or 0
end

-- ---- help -------------------------------------------------------------------
local function flag_lines(fl)
  local names = {}
  for n in pairs(fl) do names[#names + 1] = n end
  table.sort(names)
  local out = {}
  for _, n in ipairs(names) do
    local f = fl[n]
    local left = "--" .. n .. (f.value and " <value>" or "")
    out[#out + 1] = string.format("      %-21s %s\n", left, f.help or "")
  end
  return table.concat(out)
end

function M.mode_help(name)
  local m = registry[name]
  local s = { "usage: boggart " .. name .. (m.usage and (" " .. m.usage) or " [args]") .. "\n" }
  if m.help then s[#s + 1] = "\n" .. m.help .. "\n" end
  local fl = flag_lines(m.flags)
  if fl ~= "" then s[#s + 1] = "\noptions:\n" .. fl end
  local gl = flag_lines(declared)
  if gl ~= "" then s[#s + 1] = "\nextension options (every mode):\n" .. gl end
  return table.concat(s)
end

-- The section `boggart --help` appends; "" when no extension registered
-- anything, so --help is unchanged without extensions.
function M.help_section()
  local s = {}
  if #order > 0 then
    s[#s + 1] = "\nextension commands:\n"
    for _, n in ipairs(order) do
      s[#s + 1] = string.format("  boggart %-17s %s\n", n, registry[n].help or "")
    end
  end
  local gl = flag_lines(declared)
  if gl ~= "" then s[#s + 1] = "\nextension options:\n" .. gl end
  return table.concat(s)
end

-- Built-in commands whose usage is in Lua and that C hands to the help pass:
-- the module, and the function that answers {"--help"} with it. The others are
-- answered in src/boggart.c, or by the command itself (thread_verb there).
local COMMANDS = {
  auth = { "githubauth", "cli" }, config = { "threadconfig", "cli" }, export = { "portable", "main" },
  models = { "catalog", "help" }, role = { "roles", "main" }, sessions = { "sessexport", "cli" },
  story = { "story.cli", "run" }, team = { "access", "main" }, test = { "testrun.cli", "main" },
  tracker = { "tracker_cli", "run" },
}

local function command_help(name)
  local c = builtin(name) and COMMANDS[name]
  if not c then return nil end
  local ok, text = pcall(function() return (require(c[1])[c[2]]({ "--help" })) end)
  return ok and type(text) == "string" and text or nil
end

-- The --help pass (src/boggart.c runs boot.lua in mode "help"). C has already
-- printed the core text unless there is a first word that is not a flag.
function M.help(bog)
  local b = cli()
  local sub = b.subcommand
  local own = sub and command_help(sub)
  if own then
    io.write(own, "\n")
    io.flush()
    return 0
  end
  require("ext").load(bog, { mode = "help", quiet = true })
  if sub and not builtin(sub) and registry[sub] then
    io.write(M.mode_help(sub))
    io.flush()
    return 0
  end
  if sub and b.core_help then b.core_help() end
  io.write(M.help_section())
  io.flush()
  return 0
end

return M
