-- complete.lua -- the REPL command registry and the completion engine.
--
-- One source of truth for three things that used to drift: what /help prints,
-- what Tab completes, and (via a test) what handle_command is allowed to
-- dispatch. The dispatch itself still lives in boot.lua -- those handlers close
-- over REPL-local state (print_help, do_reset, the auth closures) and dragging
-- them out here would be churn for no gain -- but the *names*, the one-line
-- help, and the per-argument completers live here, so a command cannot exist in
-- one of those three places and be missing from another.
--
-- The C side (src/lterm.c) owns the isocline machinery; it calls M.complete with
-- the input up to the cursor and feeds the result to the completion menu. This
-- module is pure Lua and pure data-in/data-out: no terminal, no globals touched,
-- so tests/complete.lua exercises every branch with no tty and no model.
local M = {}

-- ---- dynamic candidate sources ---------------------------------------------
-- Each is wrapped so a failure (no store yet, a provider that will not load)
-- degrades to "no candidates" rather than throwing into the completer, which
-- runs inside a keystroke and must never raise.

local function safe(fn)
  local ok, v = pcall(fn)
  return ok and v or nil
end

local function tool_names()
  local out = {}
  local schemas = safe(function() return bog.tools.schemas() end) or {}
  for _, t in ipairs(schemas) do if t.name then out[#out + 1] = t.name end end
  table.sort(out)
  return out
end

-- Every model any known provider offers, plus whatever is running now, deduped.
-- The running model matters because a user who has switched to something the
-- provider table does not list should still see it offered back.
local function model_names()
  local seen, out = {}, {}
  local function add(m) if m and m ~= "" and not seen[m] then seen[m] = true; out[#out + 1] = m end end
  local provs = safe(function() return bog.api.providers() end) or {}
  for _, p in pairs(provs) do
    for _, m in ipairs(p.models or {}) do add(m) end
  end
  local st = safe(function() return bog.api.status() end)
  if st then add(st.model) end
  table.sort(out)
  return out
end

-- Sessions as completion items: the id is what /resume takes, the title is what
-- makes it recognisable, so the id is the completion and the title is the help.
-- An interrupted session comes first (BSWARM-41): its thread was cut off by a
-- shutdown or crash, or its transcript still holds a tool call that was
-- running when the process stopped.
local function session_items()
  local out, rest = {}, {}
  local rows = safe(function() return bog.store.sess_list(20) end) or {}
  local cut = safe(function() return bog.store.sess_interrupted(rows) end) or {}
  for _, s in ipairs(rows) do
    local why = cut[s.id]
    local item = { text = tostring(s.id),
      display = tostring(s.id) .. "  " .. (s.title or "(untitled)") .. (why and "  [interrupted]" or ""),
      help = safe(function()
        return os.date("%Y-%m-%d %H:%M", s.updated) .. (why and (" interrupted (" .. why .. ")") or "")
      end) }
    if why then out[#out + 1] = item else rest[#rest + 1] = item end
  end
  for _, it in ipairs(rest) do out[#out + 1] = it end
  return out
end
M.session_items = session_items

-- Skills as slash completions. Names collide with commands are skipped so /help
-- and /model stay commands; everything else is offered as /<skill>.
local function skill_items()
  local out = {}
  local rows = safe(function() return require("skills").list() end) or {}
  for _, r in ipairs(rows) do
    if r.name and not M.map[r.name] then
      out[#out + 1] = { text = "/" .. r.name, help = "skill" }
    end
  end
  table.sort(out, function(a, b) return a.text < b.text end)
  return out
end

-- Overlay files under ~/.boggart/lua, which is what /reset deletes. Names only,
-- without the .lua, because that is how /reset names them.
local function overlay_names()
  local out = {}
  local dir = (bog.userdir or "") .. "/lua"
  if sys.stat(dir) == "dir" then
    for _, f in ipairs(sys.listdir(dir) or {}) do
      local n = f:match("^(.+)%.lua$")
      if n then out[#out + 1] = n end
    end
  end
  table.sort(out)
  return out
end

-- ---- the registry ----------------------------------------------------------
-- name : the command, without the slash.
-- help : one line, printed by /help and shown as completion help.
-- args : optional. Either a fixed list of tokens, or a function() returning
--        either a list of strings or a list of {text, display, help} items.
--        Called with no argument; filtering against the typed prefix happens in
--        M.complete, so a source just returns everything it knows.
M.commands = {
  { name = "help",     help = "this help" },
  { name = "tools",    help = "list tools with scope + usage; a name shows its source",
                       args = tool_names },
  { name = "auth",     help = "show or set stored credentials (key / url / model)",
                       args = { "show", "key", "url", "model", "clear" } },
  { name = "doctor",   help = "check the install: paths, store, credentials, overlays" },
  { name = "mcp",      help = "MCP servers: list, reconnect, approve or deny a repository's .mcp.json server; auth NAME (OAuth sign-in); prompts NAME",
                       args = { "list", "reconnect", "approve", "deny", "auth", "prompts" } },
  { name = "api",      help = "imported OpenAPI providers: recipes, import, list, generations, use, forget",
                       args = { "recipes", "import", "list", "generations", "use", "forget" } },
  { name = "memory",   help = "list stored memories" },
  { name = "sessions", help = "list recent saved sessions" },
  { name = "handoff",  help = "handoffs: inbox, accept <id>, decline <id> <reason>, to <who> <title>",
                       args = { "inbox", "accept", "decline", "to" } },
  { name = "resume",   help = "resume a saved session", args = session_items },
  { name = "reload",   help = "hot-reload the harness Lua" },
  { name = "ext",      help = "extensions: list (with what each registered), unload NAME, reload NAME",
                       args = function()
                         local out = { "list", "unload", "reload" }
                         local ok, ext = pcall(require, "ext")
                         if ok then
                           local names = {}
                           for n in pairs(ext.live) do names[#names + 1] = n end
                           table.sort(names)
                           for _, n in ipairs(names) do out[#out + 1] = n end
                         end
                         return out
                       end },
  { name = "trust",    help = "how model-authored skill code runs (sandboxed | full)",
                       args = { "sandboxed", "full" } },
  { name = "reset",    help = "delete an overlay file (or all with no arg), then reload",
                       args = overlay_names },
  { name = "model",    help = "list models (numbered), or switch by number / name / preset", args = model_names },
  { name = "models",   help = "the model catalog: providers, which have a key, and what each role points at" },
  { name = "project",  help = "the unit of context: list, switch, new <name> [dir], root, assign, forget, promote, manifest [carry], sync [dir], share <team>, team",
                       args = function()
                         local out = { "new", "root", "assign", "forget", "promote", "delete", "manifest", "sync", "share", "team" }
                         local ok, proj = pcall(require, "project")
                         if ok then for _, p in ipairs(proj.list()) do out[#out + 1] = p.name end end
                         return out
                       end },
  { name = "endpoint", help = "saved endpoint presets: list, save <name>, <name> to switch, rm <name>" },
  { name = "effort",   help = "reasoning effort: minimal|low|medium|high|xhigh|max|none (xhigh/max are Anthropic-only)" },
  { name = "agents",   help = "live fleet status: how many agents are running and what each is doing" },
  { name = "kpis",     help = "reliability scoreboard for this run: deliverable rate, tokens, think:output" },
  { name = "trace",    help = "tail the fabric bus live: /trace [pattern] to start, /trace off to stop" },
  { name = "tracker",  help = "the built-in tracker: /tracker [projects] | backend native|station | import [path]" },
  { name = "perf",     help = "event-loop lag, what held the loop, and memory (the numbers perf work is judged by)" },
  { name = "story",    help = "the book you are writing: /story [chapters [book] | <noun> <action> key=value ...]" },
  { name = "station",  help = "LLM Station link: /station [status|start|stop|restart|autostart on|off]" },
  { name = "judge",    help = "where small decisions go: /judge [auto|jev|chat|off] | /judge min <0..1> | /judge backend auto|hosted|local | /judge local <url> [model]|off" },
  { name = "harden",   help = "fold proven ladder decisions into code: /harden [on|off [site]] | /harden clear <site> | /harden obs <n>" },
  { name = "learn",    help = "learn from this session's workflow runs into inactive candidates: /learn [on|off|status] | /learn runs <n>" },
  { name = "ladder",   help = "tier ladder sites: /ladder [on|off [site]] | /ladder threshold|sample <site> <0..1>" },
  { name = "fork",     help = "branch the active session into a new one seeded with its transcript" },
  { name = "export",   help = "write this session to a file: /export [md|json] [path]",
                       args = { "md", "json" } },
  { name = "turns",    help = "this thread's turns: n, checkpoint sha, messages" },
  { name = "image",    help = "send an image (png, jpeg, gif, webp; up to 5 MB) with a prompt: /image <path> [prompt]" },
  { name = "revert",   help = "files and conversation back to a turn: /revert [N] [force] [files]" },
  { name = "until",    help = "run turns until a goal is met, or the budget is spent" },
  { name = "react",    help = "ReAct loop: Thought → Act → Observe until the goal is met" },
  { name = "goal",     help = "stored goals: /goal | /goal status <id> | /goal resume <id> [rerun N...] [turns N] | /goal replan <id> [steps; ...] | /goal split GOAL; TASK; TASK [; verify CMD] | /goal retry <id> [TASK]",
                       args = { "status", "resume", "replan", "split", "retry" } },
  { name = "new",      help = "start a fresh conversation (new saved session)" },
  { name = "clear",    help = "clear the conversation (same as /new, also wipes the transcript)" },
  { name = "compact",  help = "summarise the conversation to free context" },
  { name = "cost",     help = "show estimated token spend for this conversation" },
  { name = "usage",    help = "tokens and estimated cost by provider, model and thread: /usage [24h|7d|30d]",
                       args = { "24h", "7d", "30d" } },
  { name = "test",     help = "the test run going on, or the last one: a line a suite" },
  { name = "ledger",   help = "model calls per task shape, their trend, and shapes ready to compile: /ledger [24h|7d|30d|all], /ledger compile <shape>",
                       args = { "24h", "7d", "30d", "all" } },
  { name = "copy",     help = "copy the last assistant reply" },
  { name = "imagine",  help = "generate a picture into ~/ConceptArt: /imagine <prompt> | provider openai|comfyui | status",
                       args = { "status", "provider", "model", "size", "url", "comfy", "checkpoint", "checkpoints", "area", "topic" } },
  { name = "websearch", help = "web_search provider and web_fetch reach: /websearch anthropic | brave | searxng <url> | http <url> | key <k> | none | private on|off | status",
                       args = { "status", "anthropic", "brave", "searxng", "http", "key", "auth", "none", "private" } },
  { name = "egress",   help = "where agent fetches may reach: /egress status | private allow|deny | allow <host> | disallow <host> | proxy ignore|env | header <Name>|off | session ...",
                       args = { "status", "private", "allow", "disallow", "proxy", "header", "session" } },
  { name = "speak",    help = "read replies aloud (ElevenLabs, else the system voice): /speak on|off|stop|test|voices|rate|status",
                       args = { "on", "off", "stop", "test", "status", "voices", "engine", "voice", "model", "say-voice", "rate" } },
  { name = "toolpolicy", help = "standing per-tool Allow/Ask/Block: /toolpolicy [project] allow|ask|block|clear <[provider/]tool> | check <tool>",
                       args = { "allow", "ask", "block", "clear", "check", "project", "global", "list" } },
  { name = "mode",     help = "approval mode: auto | smart | manual | chat",
                       args = { "auto", "smart", "manual", "chat" } },
  { name = "dispatch", help = "optional auto-routing: hand different-enough requests to a specialist",
                       args = { "on", "off" } },
  { name = "role",     help = "run this conversation as a role bundle: /role NAME | off (boggart role list)" },
  { name = "autoskills", help = "pick each turn's skills by what it asks (BM25 over the skills)",
                       args = { "on", "off" } },
  -- common git tasks: run directly, fall back to the model on failure
  { name = "status",   help = "git status (short)" },
  { name = "diff",     help = "git diff of the working tree: [ref] [-- path...]" },
  { name = "commit",   help = "stage all + commit (with a message, or let the model write one)" },
  { name = "push",     help = "git push; hands a rejection to the agent to resolve" },
  { name = "pr",       help = "push the branch and open a pull request with gh: /pr [title]" },
  { name = "sync",     help = "git pull --rebase [remote [branch]]; hands conflicts to the agent" },
  { name = "quit",     help = "exit" },
  { name = "wq",       help = "save and exit; in the TUI, prints `boggart --tui --resume <id>` to reopen here" },
}

-- name -> entry, built once. Alias exit->quit so both dispatch and completion
-- agree the pair exists without listing it twice in /help.
M.map = {}
for _, c in ipairs(M.commands) do M.map[c.name] = c end
M.aliases = { exit = "quit" }

-- ---- /help -----------------------------------------------------------------
-- Generated from the registry so it cannot describe a command that is gone or
-- omit one that is new. boot.lua prints this.
-- /help, grouped.
--
-- There are forty-odd commands, and printed as one flat list they read as a
-- wall: a new user cannot tell which three they need today from the thirty they
-- will never type. The groups are the questions people actually arrive with --
-- how do I talk to it, which model, what is it allowed to do, what is it doing
-- now -- and anything not claimed by a group still appears, under "more", so a
-- command can never be added and silently vanish from the help.
M.GROUPS = {
  { title = "the conversation",
    names = { "new", "clear", "compact", "cost", "usage", "copy", "export", "speak", "imagine", "fork", "turns", "revert", "sessions", "handoff", "resume", "project" } },
  { title = "model and credentials",
    names = { "model", "models", "auth", "endpoint", "effort" } },
  { title = "what it may do",
    names = { "mode", "toolpolicy", "trust", "tools", "websearch", "egress" } },
  { title = "running work",
    names = { "until", "react", "goal", "agents", "test", "dispatch", "autoskills", "role", "kpis", "ledger", "trace", "judge", "ladder", "harden", "learn", "station", "tracker", "story", "perf" } },
  { title = "git",
    names = { "status", "diff", "commit", "push", "pr", "sync" } },
  { title = "the harness itself",
    names = { "reload", "ext", "reset", "memory", "doctor", "help" } },
}

function M.help_text()
  local by_name, claimed = {}, {}
  for _, c in ipairs(M.commands) do by_name[c.name] = c end

  local L = { "boggart commands:" }
  local function line(c)
    local arg = c.args and " <arg>" or ""
    L[#L + 1] = string.format("  /%-14s %s", c.name .. arg, c.help)
  end
  for _, g in ipairs(M.GROUPS) do
    local rows = {}
    for _, n in ipairs(g.names) do
      if by_name[n] then rows[#rows + 1] = by_name[n]; claimed[n] = true end
    end
    if #rows > 0 then
      L[#L + 1] = ""
      L[#L + 1] = g.title
      for _, c in ipairs(rows) do line(c) end
    end
  end
  local rest = {}
  for _, c in ipairs(M.commands) do
    if not claimed[c.name] then rest[#rest + 1] = c end
  end
  if #rest > 0 then
    L[#L + 1] = ""
    L[#L + 1] = "more"
    for _, c in ipairs(rest) do line(c) end
  end
  L[#L + 1] = ""
  L[#L + 1] = "Anything else is sent to the agent. @path references a file. /<skill> follows a named skill."
  return table.concat(L, "\n") .. "\n"
end

-- ---- completion ------------------------------------------------------------
-- Keep only items whose text starts with the typed word. Forward-declared as a
-- local so the functions below can call it; a global would trip strict.lua.
local filter

-- Files under a word, used for the @file references the agent understands and
-- for path arguments. The '@' (when present) is kept on the returned text so the
-- token round-trips; a directory gets a trailing '/'. Dotfiles are hidden unless
-- the leaf being typed already starts with a dot.
--
-- `@lua/comp` is path-shaped: list that directory. `@complete` has no slash, so
-- also search the tree by basename (lua/complete.lua), which is what people
-- mean by "at-symbol autocomplete".
local SKIP_WALK = {
  [".git"] = true, [".hg"] = true, [".svn"] = true, [".cache"] = true,
  node_modules = true, __pycache__ = true, CMakeFiles = true,
  vendor = true, build = true,
}
local WALK_CAP, WALK_DEPTH = 48, 8

local function expand_path(p)
  if p == "" or p == "." then return "." end
  if p == "~" then return (sys.home and sys.home()) or "." end
  if p:sub(1, 2) == "~/" then
    return ((sys.home and sys.home()) or ".") .. p:sub(2)
  end
  return p
end

local function file_items(word)
  local at = word:sub(1, 1) == "@"
  local raw = at and word:sub(2) or word
  local prefix = at and "@" or ""
  local dir, leaf = raw:match("^(.*/)([^/]*)$")
  if not dir then dir, leaf = "", raw end
  local hide_dot = leaf:sub(1, 1) ~= "."
  local out, seen = {}, {}

  local function add(rel, isdir)
    if isdir and rel:sub(-1) ~= "/" then rel = rel .. "/" end
    local text = prefix .. rel
    if seen[text] then return end
    seen[text] = true
    out[#out + 1] = { text = text, help = isdir and "dir" or "file" }
  end

  local function list_dir(typed, real, leaf_pfx)
    real = expand_path(real)
    local names = safe(function() return sys.listdir(real) end) or {}
    table.sort(names)
    for _, f in ipairs(names) do
      if f:sub(1, #leaf_pfx) == leaf_pfx and (not hide_dot or f:sub(1, 1) ~= ".") then
        local disk = (real == "." and f) or (real:gsub("/$", "") .. "/" .. f)
        add(typed .. f, sys.stat(disk) == "dir")
      end
    end
  end

  list_dir(dir, dir == "" and "." or dir, leaf)

  -- `@name` with no slash: cwd listing is not enough. Walk for a basename or
  -- relative-path prefix, skipping build/vcs trees so Tab stays snappy.
  if dir == "" and leaf ~= "" then
    local q = leaf:lower()
    local function walk(base, depth)
      if #out >= WALK_CAP or depth > WALK_DEPTH then return end
      local names = safe(function() return sys.listdir(base) end) or {}
      for _, f in ipairs(names) do
        if #out >= WALK_CAP then return end
        if not SKIP_WALK[f] and not (hide_dot and f:sub(1, 1) == ".") then
          local rel = (base == "." and f) or (base .. "/" .. f)
          local kind = sys.stat(rel)
          local fl, rl = f:lower(), rel:lower()
          if fl:sub(1, #q) == q or rl:sub(1, #q) == q then
            add(rel, kind == "dir")
          end
          if kind == "dir" then walk(rel, depth + 1) end
        end
      end
    end
    walk(".", 0)
  end

  table.sort(out, function(a, b)
    local da, db = a.text:sub(-1) == "/", b.text:sub(-1) == "/"
    if da ~= db then return da end
    if #a.text ~= #b.text then return #a.text < #b.text end
    return a.text < b.text
  end)
  return out
end

-- Normalise an args source (list or function, of strings or items) to a list of
-- {text, display?, help?} items.
local function items_of(spec)
  local raw = type(spec) == "function" and (safe(spec) or {}) or (spec or {})
  local out = {}
  for _, v in ipairs(raw) do
    if type(v) == "table" then out[#out + 1] = v
    else out[#out + 1] = { text = tostring(v) } end
  end
  return out
end

-- M.complete(prefix) -> { {text, display?, help?}, ... }
--
-- prefix is the input up to the cursor. The current *word* is the trailing run
-- of non-space characters (isocline replaces exactly that, so every returned
-- text is a full-word replacement). Context is decided from what precedes it:
-- first word -> a command (or an @file); a later word -> that command's args.
function M.complete(prefix)
  prefix = tostring(prefix or "")
  local word = prefix:match("(%S*)$") or ""
  local before = prefix:sub(1, #prefix - #word)
  local first_word = not before:find("%S")     -- nothing but space before us

  -- An @file reference is completed wherever it appears -- as a command
  -- argument, or in free prose the agent will read. file_items already
  -- filters (including basename search), so a second prefix filter would
  -- drop `@lua/complete.lua` when the user typed `@complete`.
  if word:sub(1, 1) == "@" then return file_items(word) end

  if first_word then
    -- Completing the command itself. Only offer when it looks like a command;
    -- free prose (the common case) returns nothing so Tab stays out of the way.
    if word:sub(1, 1) ~= "/" and word ~= "" then return {} end
    local out = {}
    for _, c in ipairs(M.commands) do out[#out + 1] = { text = "/" .. c.name, help = c.help } end
    for _, s in ipairs(skill_items()) do out[#out + 1] = s end
    return filter(out, word)
  end

  -- An argument. The command is the first token, without its slash.
  local cmd = before:match("^%s*/?(%S+)")
  local entry = cmd and (M.map[cmd] or M.map[M.aliases[cmd] or ""])
  if entry and entry.args then return filter(items_of(entry.args), word) end
  return {}
end

-- (forward-declared local above)
function filter(items, word)
  if word == "" then return items end
  local out = {}
  for _, it in ipairs(items) do
    if it.text:sub(1, #word) == word then out[#out + 1] = it end
  end
  return out
end

-- ---- highlighting ----------------------------------------------------------
-- M.style(line) -> { {pos, len, style}, ... }, the spans src/lterm.c colours as
-- the line is edited. pos is a 0-based byte offset (what isocline wants); style
-- is a named style defined in l_enable. The point of it: a leading /command is
-- coloured good when it exists and error when it does not, so a typo is visible
-- before Enter -- and @file references stand out wherever they appear.
function M.style(line)
  line = tostring(line or "")
  local spans = {}
  local cmd = line:match("^/(%S+)")
  if cmd then
    local known = M.map[cmd] or M.map[M.aliases[cmd] or ""]
    spans[#spans + 1] = { pos = 0, len = #cmd + 1, style = known and "bog-cmd" or "bog-bad" }
  end
  local init = 1
  while true do
    local s, e = line:find("@%S+", init)
    if not s then break end
    spans[#spans + 1] = { pos = s - 1, len = e - s + 1, style = "bog-file" }
    init = e + 1
  end
  return spans
end

return M
