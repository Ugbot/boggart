-- prompt.lua -- the project-instructions file loader (lua/prompt.lua): the
-- per-repo steering file (BOGGART.md / AGENTS.md / CLAUDE.md) injected into the
-- system prompt. Driven by pointing project_root_cached at a throwaway dir.
local prompt = require("prompt")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local dir = os.tmpname() .. "_projinstr"
sys.mkdir_p(dir)
local function write(name, s) local f = assert(io.open(dir .. "/" .. name, "w")); f:write(s); f:close() end
local function rm(name) os.remove(dir .. "/" .. name) end

-- Point the project root at our throwaway dir for the duration.
local saved = bog.tools.project_root_cached
bog.tools.project_root_cached = function() return dir end

-- nothing present
ok(prompt.project_instructions() == nil, "no file -> nil")

-- AGENTS.md found and wrapped
write("AGENTS.md", "use tabs")
local text, name = prompt.project_instructions()
ok(text and text:find("use tabs") and name == "AGENTS.md", "finds AGENTS.md")
ok(text:find("Project instructions %(from AGENTS.md%)"), "titled header")

-- every one of them counts (BPROJ-18)
write("BOGGART.md", "native rules")
write("CLAUDE.md", "prefer spaces")
write("CLAUDE.local.md", "my own notes")
text, name = prompt.project_instructions()
ok(name == "BOGGART.md, AGENTS.md, CLAUDE.md, CLAUDE.local.md", "every project file is used: " .. tostring(name))
ok(text:find("native rules", 1, true) and text:find("use tabs", 1, true) and text:find("prefer spaces", 1, true)
  and text:find("my own notes", 1, true), "AGENTS.md and CLAUDE.md are both included")
write("CLAUDE.md", "use tabs\n")
ok(select(2, prompt.project_instructions()) == "BOGGART.md, AGENTS.md, CLAUDE.local.md", "a copy is included once")
os.remove(dir .. "/CLAUDE.md"); os.remove(dir .. "/CLAUDE.local.md")

-- capping
rm("BOGGART.md")
write("AGENTS.md", string.rep("x", 40 * 1024))
text = prompt.project_instructions()
ok(#text < 34 * 1024 and text:find("truncated"), "huge file capped with a marker")

-- whitespace-only ignored
rm("AGENTS.md")
write("BOGGART.md", "  \n\n ")
ok(prompt.project_instructions() == nil, "whitespace-only ignored")

-- system() includes the block only when a file exists
rm("BOGGART.md")
local function has_proj(blocks)
  for _, b in ipairs(blocks) do if b.text and b.text:find("Project instructions") then return true end end
  return false
end
ok(not has_proj(prompt.system()), "system() omits the block with no file")
write("AGENTS.md", "team conventions")
ok(has_proj(prompt.system()), "system() includes the block when present")

-- ---- user files, nesting, @imports (BPROJ-18) --------------------------------
do
  local uv = require("uv")
  local home = os.getenv("HOME")
  local cwd, userdir = uv.cwd(), bog.userdir
  dir = uv.fs_realpath(dir)
  local function put(path, s)
    sys.mkdir_p(path:match("^(.*)/"))
    local f = assert(io.open(path, "wb")); f:write(s); f:close()
  end
  local function at(needle) return (text or ""):find(needle, 1, true) end
  bog.userdir = dir .. "/userdir"
  put(bog.userdir .. "/BOGGART.md", "USER-BOGGART")
  put(home .. "/.claude/CLAUDE.md", "USER-CLAUDE @shared.md @../imported-home.md")
  put(home .. "/.claude/shared.md", "USER-SHARED")
  put(home .. "/imported-home.md", "USER-HOME")
  put(home .. "/.codex/AGENTS.md", "USER-CODEX")
  put(home .. "/.aws/credentials", "HOME-SECRET")
  put(dir .. "/AGENTS.md", "ROOT-RULES")
  put(dir .. "/a/AGENTS.md", "A-RULES")
  put(dir .. "/a/b/CLAUDE.md", "B-RULES")
  put(dir .. "/a/b/c/CLAUDE.md", "BELOW-CWD")
  put(dir .. "/other/AGENTS.md", "ELSEWHERE")
  uv.chdir(dir .. "/a/b")
  text, name = prompt.project_instructions()
  local last, sorted = 0, true
  for _, n in ipairs({ "USER-BOGGART", "USER-CLAUDE", "USER-SHARED", "USER-HOME", "USER-CODEX",
      "ROOT-RULES", "A-RULES", "B-RULES" }) do
    local p = at(n)
    if not p or p < last then sorted = false else last = p end
  end
  ok(sorted, "the user's files first, then the root down to the working directory: " .. tostring(name))
  ok(not at("BELOW-CWD") and not at("ELSEWHERE"), "only directories on the way to the working directory")
  ok(at("(from a/b/CLAUDE.md)") and at("(from ~/.claude/CLAUDE.md)"), "each file is under a header naming it")
  ok(text == prompt.project_instructions(), "two builds are byte-identical")

  bog.store.kv_set("config.instructions.import_foreign", "false")
  text = prompt.project_instructions()
  ok(not at("USER-CLAUDE") and not at("USER-CODEX") and at("USER-BOGGART") and at("ROOT-RULES"),
    "import_foreign=false drops the other agents' user files only")

  -- imports in a project file
  put(dir .. "/docs/extra.md", "EXTRA-TEXT\n@more.md\n@../a/b/CLAUDE.md")
  put(dir .. "/docs/more.md", "MORE-TEXT @extra.md")
  put(dir .. "/notes.md", "NOTES-TEXT")
  put(dir .. "/AGENTS.md", table.concat({ "ROOT-RULES", "See @docs/extra.md, and @nobody or me@example.invalid.",
    "Not `@notes.md` in code.", "```", "@notes.md", "```", "@/etc/passwd", "@~/imported-home.md",
    "@~/.aws/credentials", "TAIL" }, "\n"))
  uv.fs_symlink("/etc/passwd", dir .. "/link.md")
  put(dir .. "/a/AGENTS.md", "A-RULES @../link.md")
  text = prompt.project_instructions()
  ok(at("EXTRA-TEXT") and at("MORE-TEXT") and at("TAIL"),
    "@docs/extra.md expands, and what it imports from its own directory")
  ok(select(2, text:gsub("EXTRA%-TEXT", "")) == 1 and select(2, text:gsub("B%-RULES", "")) == 1,
    "a cycle stops, and a file reached twice is there once")
  ok(at("@nobody or me@example.invalid"), "a mention that is no file is left alone")
  ok(not at("NOTES-TEXT"), "an @path in code is not an import")
  ok(not at("root:") and at("@/etc/passwd not imported"), "@/etc/passwd is refused, and says so")
  ok(at("@../link.md not imported"), "so is a link that leaves the project")
  ok(not at("USER-HOME") and not at("HOME-SECRET"), "a project file imports nothing from the home directory")

  -- a credential is refused even to the user's own file
  bog.store.kv_del("config.instructions.import_foreign")
  put(home .. "/.claude/CLAUDE.md", "USER-CLAUDE @~/.aws/credentials")
  text = prompt.project_instructions()
  ok(at("USER-CLAUDE") and not at("HOME-SECRET"), "a credential is never imported")

  for i = 1, 7 do put(dir .. "/d" .. i .. ".md", "DEPTH-" .. i .. " @d" .. (i + 1) .. ".md") end
  put(dir .. "/AGENTS.md", "@d1.md")
  text = prompt.project_instructions()
  ok(at("DEPTH-5") and not at("DEPTH-6"), "imports nest five deep")

  -- a project file that is itself a link out of the project
  os.remove(dir .. "/AGENTS.md")
  uv.fs_symlink(home .. "/imported-home.md", dir .. "/AGENTS.md")
  text = prompt.project_instructions()
  ok(not at("USER-HOME"), "a project file linked to one outside the project is not read")
  os.remove(dir .. "/AGENTS.md")

  -- the budget: what is nearest the working directory stays
  put(home .. "/.claude/CLAUDE.md", "USER-CLAUDE " .. string.rep("u", 30000))
  put(dir .. "/AGENTS.md", "ROOT-RULES " .. string.rep("\u{e9}", 20000))
  put(dir .. "/a/AGENTS.md", "A-RULES " .. string.rep("a", 25000))
  text = prompt.project_instructions()
  ok(#text <= 65 * 1024 and at("B-RULES") and at("A-RULES") and not at("USER-CLAUDE u"),
    "64 KB in all, the least specific left out: " .. #text)
  ok(at("left out") and at("~/.claude/CLAUDE.md"), "and named")
  ok(utf8.len(text) ~= nil, "a cut does not split a character")
  uv.chdir(cwd)
  bog.userdir = userdir

  -- live: the file reaches the request (against the stand-in Messages API)
  local py = io.popen("command -v python3 2>/dev/null")
  local has = py and py:read("l")
  if py then py:close() end
  if has and package.config:sub(1, 1) == "/" then
    local json = require("json")
    put(home .. "/.claude/CLAUDE.md", "SENTINEL-FROM-CLAUDE-HOME")
    local log = dir .. "/requests.jsonl"
    local srv = io.popen(string.format("python3 %q %q 60",
      cwd .. "/tests/fixtures/http/messages_server.py", log), "r")
    local port = srv:read("l")
    local p = io.popen(string.format("cd %q && env -u BOGGART_HOME -u CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY=test-key "
      .. "ANTHROPIC_BASE_URL=http://127.0.0.1:%s %q -p hello --model claude-test-local </dev/null 2>&1",
      dir .. "/a", port, uv.exepath()), "r")
    local out = p:read("a"); p:close()
    pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
    srv:close()
    local f = io.open(log, "r")
    local line = f and f:read("l") or "{}"
    if f then f:close() end
    local system = json.encode(json.decode(line).system or "")
    ok(system:find("SENTINEL-FROM-CLAUDE-HOME", 1, true),
      "live: ~/.claude/CLAUDE.md is in the system field sent: " .. out:sub(1, 300))
    ok(system:find("A-RULES", 1, true), "live: and so is the project's")
  end
  for _, f in ipairs({ "/.claude/CLAUDE.md", "/.claude/shared.md", "/imported-home.md", "/.codex/AGENTS.md",
      "/.aws/credentials" }) do
    os.remove(home .. f)
  end
end


bog.tools.project_root_cached = saved
sys.rmtree(dir)

-- ---- one shared, stable head (prefix caching) -------------------------------
-- Providers that cache by exact prompt prefix (vLLM, SGLang, llama.cpp, and
-- Anthropic's breakpoints) only share work up to the first differing byte. A
-- coordinator and its children must therefore start with the same bytes, and
-- the role- and turn-specific parts must come after.
local function concat(blocks, upto)
  local parts = {}
  for i = 1, (upto or #blocks) do parts[#parts + 1] = blocks[i].text end
  return table.concat(parts)
end
local function head_end(blocks)
  -- the head is everything up to and including the first cache breakpoint
  for i, b in ipairs(blocks) do if b.cache_control then return i end end
end

local coord = prompt.agent_system({ may_spawn = true,
  sys_override = "You are the coordinator for a refactor." })
local child = prompt.agent_system({ may_spawn = false,
  instructions = "## reviewer\nOnly real defects." })
local plain = prompt.agent_system(nil)

local hc, hk, hp = head_end(coord), head_end(child), head_end(plain)
ok(hc and hk and hp, "every agent's system carries a head breakpoint")
local head = concat(coord, hc)
ok(head == concat(child, hk) and head == concat(plain, hp),
   "coordinator, child and plain agent share the head byte-for-byte")
ok(concat(coord):sub(1, #head) == head and concat(child):sub(1, #head) == head,
   "the shared head is a byte prefix of each agent's full system text")
ok(coord[1].text == prompt.discipline(), "the head opens with the discipline block")
ok(not head:find("boggart swarm", 1, true) and not head:find("# Memory", 1, true)
   and not head:find("# Where you are", 1, true),
   "the head carries no role-specific or per-turn text")

-- role-specific parts come after the head, per-turn parts last
local function index_of(blocks, needle)
  for i, b in ipairs(blocks) do if b.text:find(needle, 1, true) then return i end end
end
local swarm_i = index_of(coord, "boggart swarm")
local over_i = index_of(coord, "coordinator for a refactor")
local mem_i = index_of(coord, "# Memory (durable")
local place_i = index_of(coord, "# Where you are")
ok(swarm_i and swarm_i > hc, "the swarm preamble sits after the head")
ok(over_i and over_i > hc, "sys_override sits after the head")
local skills_i = index_of(child, "# Skills")
ok(skills_i and skills_i > hk, "skills sit after the head")
ok(mem_i and place_i and mem_i > over_i and place_i == #coord,
   "memory follows the role parts and place is last")
for _, b in ipairs({ swarm_i, over_i }) do
  ok(b < mem_i, "role part precedes the per-turn parts")
end

-- the role part may carry a second 1h breakpoint; Anthropic allows four in
-- all (the request's automatic breakpoint is one), and every 1h breakpoint
-- must precede the 5m one, which sits on the conversation.
local marks = 0
for i, b in ipairs(coord) do
  if b.cache_control then
    marks = marks + 1
    ok(b.cache_control.ttl == "1h", "system breakpoints are 1h")
    ok(i < mem_i, "no breakpoint on a per-turn block")
  end
end
ok(marks >= 1 and marks <= 2, "one or two system breakpoints")

-- two consecutive builds of one agent's system are identical in the head and,
-- with nothing changed in between, in full: no timestamps, counters or live
-- status leak in.
local again = prompt.agent_system({ may_spawn = true,
  sys_override = "You are the coordinator for a refactor." })
ok(concat(again, head_end(again)) == head, "consecutive builds produce the same head")
ok(concat(again) == concat(coord), "consecutive builds produce the same system text")

-- the wire bodies keep the shape: Anthropic keeps the blocks (and breakpoints)
-- in order, OpenAI-compatible flattens them so the head is the string prefix.
local api = require("api")
local function body(sys)
  return { model = "claude-sonnet-5", max_tokens = 100, system = sys,
           messages = { { role = "user", content = "hi" } } }
end
local ab = api._body_for_wire("anthropic", body(coord))
ok(ab.system == coord or concat(ab.system) == concat(coord),
   "anthropic body carries the system blocks unchanged")
local seen_marks, last_ttl_rank = 0, 0
for _, b in ipairs(ab.system) do
  if b.cache_control then
    seen_marks = seen_marks + 1
    local rank = (b.cache_control.ttl == "1h") and 1 or 2
    ok(rank >= last_ttl_rank, "breakpoints in valid TTL order (1h before 5m)")
    last_ttl_rank = rank
  end
end
ok(ab.cache_control and ab.cache_control.ttl == nil,
   "the conversation breakpoint is the request's automatic 5m one")
ok(seen_marks + 1 <= 4, "at most four breakpoints in all")
local oc = api._body_for_wire("openai", body(coord))
local ok2 = api._body_for_wire("openai", body(child))
ok(oc.messages[1].role == "system" and oc.messages[1].content:sub(1, #head) == head
   and ok2.messages[1].content:sub(1, #head) == head,
   "openai system string: coordinator and child share the head as a prefix")

-- ---- the memory index is frozen per session (prefix-cache stability) -------
local function memblock(blocks)
  for _, b in ipairs(blocks) do
    if b.text:find("^# Memory") then return b.text end
  end
end
local saved_index = bog.memory.index_text
local index = "- first: one"
bog.memory.index_text = function() return index end
local msess = { messages = {} }
local first = memblock(prompt.agent_system({ session = msess }))
index = "- first: one\n- second: two"
ok(memblock(prompt.agent_system({ session = msess })) == first,
   "a memory saved mid-session does not change the system prompt")
ok(memblock(prompt.agent_system({ session = { messages = {} } })):find("second"),
   "a new session sees it")
local proj = require("project")
local saved_current = proj.current
proj.current = function() return "some-other-project" end
ok(memblock(prompt.agent_system({ session = msess })):find("second"),
   "a project switch rebuilds the index")
proj.current = saved_current
bog.memory.index_text = saved_index

io.write(string.format("prompt: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
