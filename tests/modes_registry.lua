-- tests/modes_registry.lua -- the subcommand and flag registry (lua/modes.lua).
--
-- Subcommands were a strcmp chain in src/boggart.c and an elseif chain in
-- lua/boot.lua, and an unknown flag vanished silently. Checked here:
--   * `boggart hello a b` runs an extension's mode with args {"a","b"}
--   * a declared value flag (--node-id 7) is parsed; a boolean flag keeps the
--     next word positional; an undeclared flag warns and is ignored
--   * with no mode registered, `boggart "fix the bug"` is still a one-shot,
--     and `--bogus` warns while the turn completes (exit 0)
--   * a declared global flag's value is not mistaken for the prompt
--   * --help is byte-for-byte unchanged without extensions, lists extension
--     modes with them, and `boggart hello --help` is the mode's own help
-- Needs BOGGART_TEST_BIN (set by CMake), python3 and a POSIX shell for the
-- end-to-end part, and says so when it skips.
-- Run: BOGGART_TEST_BIN=$PWD/build/boggart boggart --eval tests/modes_registry.lua
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 400)) end

local modes = require("modes")

-- ---- parse (in process) -----------------------------------------------------
do
  local specs = { ["node-id"] = { value = true }, verbose = { value = false } }
  local r = modes.parse({ "hello", "a", "--node-id", "7", "b" }, 2, specs)
  eq(table.concat(r.args, ","), "a,b", "positionals around a value flag")
  eq(r.flags["node-id"], "7", "declared --node-id takes the next word")
  r = modes.parse({ "hello", "--node-id=9" }, 2, specs)
  eq(r.flags["node-id"], "9", "--name=value form")
  r = modes.parse({ "hello", "--verbose", "x" }, 2, specs)
  eq(r.flags.verbose, true, "boolean flag is true")
  eq(table.concat(r.args, ","), "x", "a boolean flag keeps the next word positional")
  r = modes.parse({ "hello", "--bogus", "x" }, 2, specs)
  eq(table.concat(r.unknown, ","), "--bogus", "undeclared flag is reported")
  eq(table.concat(r.args, ","), "x", "an undeclared flag's arity is not guessed")
  r = modes.parse({ "hello", "--model", "m", "a", "--resume", "-v" }, 2, specs)
  eq(table.concat(r.args, ","), "a", "core flag values are not positionals")
  eq(#r.unknown, 1, "only -v is unknown")
  r = modes.parse({ "hello", "--", "--verbose" }, 2, specs)
  eq(table.concat(r.args, ","), "--verbose", "-- ends flags")
  local _, err = modes.parse({ "hello", "--node-id" }, 2, specs)
  ck(err and err:find("needs a value", 1, true), "a value flag at the end is an error")

  ck(not pcall(modes.register, "serve", { run = function() end }), "a built-in subcommand cannot be registered")
  ck(not pcall(modes.register, "two words", { run = function() end }), "a mode name is one word")
  ck(not pcall(modes.register, "nofn", {}), "a mode needs a run function")
  ck(not pcall(bog.flags.declare, { name = "model" }), "a core flag cannot be redeclared")

  -- the prompt C mistook for a declared flag's value is taken back
  bog.flags.declare{ name = "trace-id", value = true }
  local fixed = modes.apply_core({ argv = { "--trace-id", "7", "fix it" }, prompt = "7", prompt_index = 2 }, "oneshot")
  eq(fixed.prompt, "fix it", "a declared flag's value is not the prompt")
  eq(modes.values["trace-id"], "7", "the global flag's value is kept")
  fixed = modes.apply_core({ argv = { "--trace-id", "7" }, prompt = "7", prompt_index = 2 }, "oneshot")
  eq(fixed.mode, "repl", "no prompt left: the REPL, not a one-shot of the flag's value")
  -- `--trace-id abc -- review the auth code`: C stopped at "abc", so the words
  -- after `--` are joined here, as C joins them when it reads `--` itself
  fixed = modes.apply_core({ argv = { "--trace-id", "abc", "--", "review", "the", "auth", "code" },
    prompt = "abc", prompt_index = 2 }, "oneshot")
  eq(fixed.mode, "oneshot", "words after -- are a one-shot prompt")
  eq(fixed.prompt, "review the auth code", "every word after -- is the prompt")
  fixed = modes.apply_core({ argv = { "swarm", "--trace-id", "abc", "--", "split", "the", "task" },
    prompt = "abc", prompt_index = 3 }, "swarm")
  eq(fixed.prompt, "split the task", "a swarm's task after -- is every word too")
  fixed = modes.apply_core({ argv = { "--trace-id", "abc", "fix", "--", "more", "words" },
    prompt = "abc", prompt_index = 2 }, "oneshot")
  eq(fixed.prompt, "fix", "a bare word before -- is the prompt, as without the flag")
  fixed = modes.apply_core({ argv = { "tracker", "list", "--json" }, prompt = nil }, "tracker")
  eq(fixed.mode, "tracker", "a verb's own flags are left to the verb")
end

-- ---- end to end -------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/" and has_python()) then
  io.write("modes_registry: end-to-end part skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
else
  local cwd = io.popen("pwd"):read("l")
  local root = os.tmpname(); os.remove(root)
  local n = 0
  local function home(with_hello)
    n = n + 1
    local h = root .. "/h" .. n
    sys.mkdir_p(h .. "/lua/ext")
    sys.chmod(h, 0x1C0)
    if with_hello then
      local f = assert(io.open(cwd .. "/tests/fixtures/ext/hello.lua", "rb")); local s = f:read("a"); f:close()
      local o = assert(io.open(h .. "/lua/ext/hello.lua", "wb")); o:write(s); o:close()
    end
    return h
  end
  local function run(h, envs, args, stdout_only)
    local p = io.popen(string.format("cd %q && env -u BOGGART_EXTENSIONS -u BOGGART_NO_EXTENSIONS BOGGART_DEFAULT_EXTENSIONS= BOGGART_HOME=%q %s %q %s %s </dev/null; echo \"EXIT=$?\"",
      cwd, h, envs or "", bin, args, stdout_only and "2>/dev/null" or "2>&1"), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end

  local h = home(true)
  local out, code = run(h, "", "hello a b")
  eq(code, 0, "`boggart hello a b` exits 0 [" .. oneline(out) .. "]")
  ck(out:find("ARGS=a,b\n", 1, true), "the mode got {'a','b'}")
  ck(out:find("MODE=extension/hello\n", 1, true), "bog.mode is 'extension', bog.extension_mode the name")
  out, code = run(h, "", "hello --node-id 7 a --verbose b")
  ck(out:find("ARGS=a,b\n", 1, true) and out:find("FLAGS=node-id=7,verbose=true\n", 1, true),
     "declared flags parsed, positionals kept [" .. oneline(out) .. "]")
  out, code = run(h, "", "hello --bogus x")
  eq(code, 0, "an undeclared flag does not stop the mode")
  ck(out:find("boggart: hello: unknown option --bogus (ignored)", 1, true) and out:find("ARGS=x\n", 1, true),
     "an undeclared flag warns and its next word stays positional [" .. oneline(out) .. "]")
  out, code = run(h, "", "hello --trace-id t1 a")
  ck(out:find("FLAGS=trace-id=t1\n", 1, true) and out:find("ARGS=a\n", 1, true), "a global declared flag reaches the mode")
  out, code = run(h, "", "hello --exit 3")
  ck(out:find("unknown option --exit", 1, true), "flags are only what was declared")

  -- help
  local bare = home(false)
  local plain = run(bare, "", "--help", true)
  local off = run(bare, "BOGGART_NO_EXTENSIONS=1", "--help", true)
  eq(plain, off, "--help is unchanged without extensions")
  ck(not plain:find("extension commands", 1, true), "no extension section without extensions")
  local withext = run(h, "", "--help", true)
  ck(withext:sub(1, #plain - 8) == plain:sub(1, #plain - 8), "with extensions the core text is unchanged")
  ck(withext:find("\nextension commands:\n  boggart hello%s+say hello"), "--help lists the extension mode [" .. oneline(withext:sub(-300)) .. "]")
  ck(withext:find("--trace-id <value>", 1, true), "--help lists the extension's global flag")
  local mh = run(h, "", "hello --help", true)
  ck(mh:find("usage: boggart hello [words...]", 1, true) and mh:find("--node-id <value>", 1, true)
     and not mh:find("environment:", 1, true), "`boggart hello --help` is the mode's help [" .. oneline(mh) .. "]")
  local nh = run(bare, "", "something --help", true)
  eq(nh, plain, "`boggart <not-a-mode> --help` is the core help")

  -- no mode: a one-shot, and --bogus warns while the turn completes
  local log = root .. "/requests.jsonl"
  local srv = io.popen(string.format("python3 %q %q 60", cwd .. "/tests/fixtures/http/messages_server.py", log), "r")
  local port = tonumber(srv:read("l"))
  ck(port ~= nil, "stand-in server started")
  local envs = string.format("ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:%d", port or 0)
  out, code = run(bare, envs, "--bogus 'fix the bug' --model claude-test-local")
  eq(code, 0, "a one-shot with --bogus completes [" .. oneline(out) .. "]")
  ck(out:find("boggart: unknown option --bogus (ignored)", 1, true), "--bogus warns")
  out, code = run(h, envs, "--trace-id 7 'fix the other bug' --model claude-test-local")
  eq(code, 0, "a one-shot with a declared global flag completes [" .. oneline(out) .. "]")
  ck(not out:find("unknown option", 1, true), "a declared flag does not warn")
  local prompts = {}
  local f = io.open(log, "r")
  for line in (f and f:lines() or function() end) do
    local ok, t = pcall(json.decode, line)
    if ok and type(t) == "table" and t.messages then
      local c = t.messages[1] and t.messages[1].content
      if type(c) == "table" then c = c[1] and c[1].text end
      prompts[#prompts + 1] = tostring(c)
    end
  end
  if f then f:close() end
  ck(prompts[1] and prompts[1]:find("fix the bug", 1, true), "'fix the bug' went to the model [" .. tostring(prompts[1]) .. "]")
  ck(prompts[2] and prompts[2]:find("fix the other bug", 1, true), "the prompt, not the flag's value, went to the model [" .. tostring(prompts[2]) .. "]")
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  srv:close()
end

if fails == 0 then
  io.write("ok  modes_registry: extension modes dispatch with declared flags; unknown flags warn\n")
else
  io.write(string.format("FAIL modes_registry: %d check(s) failed\n", fails))
  os.exit(1)
end
