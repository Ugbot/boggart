-- tests/cli_namespace.lua -- the reserved subcommand words.
--   * every word C dispatches is refused to an extension, and docs/be-driven.md
--     lists each of them
--   * `boggart review the auth code` runs the command but says on stderr how to
--     send it as a prompt; a command's own words do not draw that line
--   * -p "review ..." and `-- review ...` run a one-shot with those words
-- The last part needs BOGGART_TEST_BIN (set by CMake), python3 and a POSIX
-- shell, and says so when it skips.
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/cli_namespace.lua
local json = require("json")
local modes = require("modes")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

local reserved = {}
for _, w in ipairs(boggart.builtin_subcommands) do reserved[w] = true end
for _, w in ipairs({ "review", "sessions", "test", "export", "role", "team", "auth", "jail" }) do
  local ok, err = pcall(modes.register, w, { run = function() end })
  ck(not ok and tostring(err):find("reserved", 1, true), "an extension cannot take '" .. w .. "': " .. tostring(err))
end

-- every word the C parser compares argv[1] with is in the table
do
  local f = assert(io.open("src/boggart.c")); local src = f:read("a"); f:close()
  local n = 0
  local first = src:match("static void configure%b()%s*(%b{})"):match("^(.-)\n  for %(; i < argc")
  for w in first:gmatch('strcmp%(argv%[i%], "([%w%-]+)"%)') do
    n = n + 1
    ck(reserved[w], "'" .. w .. "' is dispatched by C and reserved")
  end
  for w in src:gmatch('strcmp%(argv%[1%],%s*"([%w%-]+)"%)') do ck(reserved[w], "'" .. w .. "' is dispatched by main and reserved") end
  ck(n > 20, "found the parser's words (" .. n .. ")")
  local d = assert(io.open("docs/be-driven.md")); local doc = d:read("a"); d:close()
  for w in pairs(reserved) do ck(doc:find("`" .. w .. "`", 1, true), "docs/be-driven.md lists `" .. w .. "`") end
end

-- ---- when the hint is given ------------------------------------------------------
local function hint(line)
  local argv = {}
  for w in line:gmatch("%S+") do argv[#argv + 1] = w end
  return modes.prompt_hint({ subcommand = argv[1]:sub(1, 1) ~= "-" and argv[1] or nil, argv = argv })
end
for _, l in ipairs({ "review the auth code", "test whether the parser works", "build me a small game",
                     "tracker the bug down please", "store this in memory" }) do
  local h = hint(l)
  ck(h and h:find("boggart -- " .. l:match("^%S+ %S+"), 1, true), "'" .. l .. "' draws the hint: " .. tostring(h))
end
for _, l in ipairs({ "review 123 --model strong", "review 123", "test unit --json", "bmux rename old new",
                     "tracker add my new task", "models role critic grok-4.6", "swarm fix it all now",
                     "-p review the auth code", "explain the auth code" }) do
  ck(hint(l) == nil, "'" .. l .. "' does not: " .. tostring(hint(l)))
end

-- ---- end to end ------------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if bin and bin ~= "" and package.config:sub(1, 1) == "/" and has_python() then
  local dir = os.tmpname(); os.remove(dir)
  sys.mkdir_p(dir .. "/home")
  sys.chmod(dir .. "/home", 0x1C0)
  local log = dir .. "/requests.jsonl"
  local srv = io.popen(string.format("python3 tests/fixtures/http/messages_server.py %q 120", log), "r")
  local port = tostring(srv:read("l"))
  local function run(args)
    local p = io.popen(string.format("HOME=%q BOGGART_HOME=%q ANTHROPIC_BASE_URL=http://127.0.0.1:%s "
      .. "ANTHROPIC_API_KEY=test-key BOGGART_NO_EXTENSIONS=1 %q %s </dev/null 2>&1; echo \"EXIT=$?\"",
      dir .. "/home", dir .. "/home", port, bin, args), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end
  local function last_prompt()
    local line
    local f = io.open(log, "r"); if not f then return nil end
    for l in f:lines() do line = l end
    f:close()
    local msgs = json.decode(line).messages
    local c = msgs[#msgs].content
    return type(c) == "table" and c[#c].text or c
  end
  local out = run("review the auth code")
  ck(out:find("boggart -- review the auth", 1, true), "`boggart review the auth code` prints the hint: " .. out)
  ck(io.open(log, "r") == nil, "and no model was asked")
  for _, args in ipairs({ '-p "review the auth code" --model claude-test-local',
                          "--model claude-test-local -- review the auth code" }) do
    local o, code = run(args)
    ck(code == 0 and o:find("done", 1, true), args .. " runs a one-shot (exit " .. tostring(code) .. "): " .. o)
    ck(not o:find("is a command here", 1, true), args .. " draws no hint")
    ck(tostring(last_prompt()):find("review the auth code", 1, true), args .. " sends those words: " .. tostring(last_prompt()))
  end
  pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", method = "GET", timeout = 5 })
  srv:close()
else
  io.write("cli_namespace: end-to-end half skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
end

if fails == 0 then
  io.write("ok  cli_namespace: reserved words are refused, hinted at and documented\n")
else
  io.write(string.format("FAIL cli_namespace: %d check(s) failed\n", fails))
  os.exit(1)
end
