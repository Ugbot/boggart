-- tests/session_export.lua -- /export and `boggart sessions export` (BBENCH-30).
--
--   * a recorded session (text, two tool calls and their results, thinking, an
--     image) exported as JSON reads back with the same roles, the same number
--     of messages and the same blocks; the image is a sha256 reference, not
--     base64, unless images=inline
--   * the Markdown has each user message and exactly one `» <tool>` line per
--     tool call, and no thinking
--   * /export writes the file it names; a stored session exports by id through
--     the CLI entry point
--   * live: a real `-p` run against the stand-in Messages API, then
--     `boggart sessions export` (JSON and Markdown) holds its prompt and its
--     tool call, and `boggart models export` still prints the model catalog
--
-- The live part needs BOGGART_TEST_BIN (set by CMake), python3 and a POSIX
-- shell, and says so when it skips.
local json = require("json")
local X = require("sessexport")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 300)) end
local function count(hay, needle)
  local n, at = 0, 1
  while true do
    local s, e = hay:find(needle, at, true)
    if not s then return n end
    n, at = n + 1, e + 1
  end
end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

-- a 1x1 png, so the image reference has real bytes to hash
local PNG = "\137PNG\r\n\26\n\0\0\0\rIHDR\0\0\0\1\0\0\0\1\8\6\0\0\0\31\21\196\137"
  .. "\0\0\0\rIDATx\156c\0\1\0\0\5\0\1\13\10\45\180\0\0\0\0IEND\174B`\130"
local B64 = require("b64").encode(PNG)

local SESSION = {
  id = 42, title = "fix the parser", model = "claude-test-local", project = "demo",
  messages = {
    { role = "user", content = "the parser drops the last token" },
    { role = "assistant", content = {
      { type = "thinking", thinking = "SECRET-SCRATCH look at lexer first", signature = "sig" },
      { type = "text", text = "Let me look." },
      { type = "tool_use", id = "toolu_1", name = "read", input = { path = "src/parse.c" } },
      { type = "tool_use", id = "toolu_2", name = "bash", input = { command = "make test" } },
    } },
    { role = "user", content = {
      { type = "tool_result", tool_use_id = "toolu_1", content = "int parse(void) { ``` }" },
      { type = "tool_result", tool_use_id = "toolu_2", is_error = true,
        content = { { type = "text", text = "1 test failed" } } },
    } },
    { role = "assistant", content = { { type = "text", text = "The loop stops one short." } } },
    { role = "user", content = {
      { type = "text", text = "here is the screenshot" },
      { type = "image", source = { type = "base64", media_type = "image/png", data = B64 } },
    } },
    { role = "assistant", content = { { type = "text", text = "Fixed in the loop bound." } } },
  },
}

-- ---- JSON round trip ---------------------------------------------------------
do
  local text = X.json(SESSION)
  local back, why = X.from_json(text)
  ck(back ~= nil, "from_json reads a JSON export (" .. tostring(why) .. ")")
  back = back or { messages = {} }
  eq(#back.messages, #SESSION.messages, "JSON: same number of messages")
  for i, m in ipairs(SESSION.messages) do
    eq((back.messages[i] or {}).role, m.role, "JSON: message " .. i .. " role")
  end
  eq(back.id, 42, "JSON: the session id is kept")
  eq(back.title, "fix the parser", "JSON: the title is kept")
  eq(back.model, "claude-test-local", "JSON: the model is kept")
  eq(back.messages[1].content, "the parser drops the last token", "JSON: string content as is")
  local a = back.messages[2].content
  eq(#a, 4, "JSON: the assistant's blocks are all there, thinking included")
  eq(a[3].type, "tool_use", "JSON: tool_use block")
  eq(a[3].input.path, "src/parse.c", "JSON: tool input kept")
  eq(back.messages[3].content[2].is_error, true, "JSON: is_error kept on a tool result")
  local img = back.messages[5].content[2]
  eq(img.type, "image", "JSON: the image block is there")
  eq(img.source.type, "reference", "JSON: the image is a reference")
  eq(img.source.data, nil, "JSON: no base64 in the export")
  eq(img.source.bytes, #PNG, "JSON: the reference gives the image's size")
  ck(type(img.source.sha256) == "string" and #img.source.sha256 == 64, "JSON: the reference names the sha256")
  ck(not text:find(B64, 1, true), "JSON: the base64 is nowhere in the file")
  eq(SESSION.messages[5].content[2].source.data, B64, "exporting did not change the live session")

  local inline = X.from_json(X.json(SESSION, { images = "inline" }))
  eq(inline.messages[5].content[2].source.data, B64, "JSON images=inline keeps the bytes")

  ck(X.from_json('{"messages": []}') == nil, "from_json refuses a file that is not a session export")
end

-- ---- Markdown ------------------------------------------------------------------
do
  local md = X.markdown(SESSION)
  ck(md:find("# fix the parser", 1, true), "md: title heading")
  for _, want in ipairs({ "the parser drops the last token", "here is the screenshot" }) do
    ck(md:find(want, 1, true), "md: has the user message '" .. want .. "'")
  end
  for _, want in ipairs({ "Let me look.", "The loop stops one short.", "Fixed in the loop bound." }) do
    ck(md:find(want, 1, true), "md: has the reply '" .. want .. "'")
  end
  eq(count(md, "» "), 2, "md: one '»' line per tool call")
  eq(count(md, "» read src/parse.c"), 1, "md: read call with its path")
  eq(count(md, "» bash make test"), 1, "md: bash call with its command")
  ck(md:find("1 test failed", 1, true), "md: the tool result is shown")
  ck(md:find("````\nint parse(void) { ``` }\n````", 1, true), "md: a result holding ``` gets a longer fence")
  ck(not md:find("SECRET-SCRATCH", 1, true), "md: thinking is left out")
  ck(md:find("[image sha256=", 1, true) and md:find("image/png " .. #PNG .. " bytes]", 1, true),
     "md: the image is a sha256 marker [" .. oneline(md:match("%[image[^%]]*%]")) .. "]")
  eq(count(md, "## User"), 2, "md: a user heading per user turn, none for a results-only message")
  eq(count(md, "## Assistant"), 2, "md: a reply after tool results continues under the same heading")
end

-- ---- /export and the CLI entry on a stored session --------------------------
do
  local dir = os.tmpname(); os.remove(dir); sys.mkdir_p(dir)
  local path = dir .. "/out.json"
  local msg = X.command("json " .. path, SESSION)
  ck(msg:find("exported 6 messages", 1, true), "/export reports what it wrote [" .. msg .. "]")
  local back = X.from_json(read_file(path) or "")
  eq(back and #back.messages, 6, "/export json wrote a readable export")
  msg = X.command(path .. ".md", SESSION)
  ck((read_file(path .. ".md") or ""):find("» bash make test", 1, true), "/export defaults to Markdown")
  eq(X.command("", { messages = {} }), "nothing to export.", "/export on an empty session says so")
  ck(X.command("md a b", SESSION):find("usage", 1, true), "/export with too many words prints usage")

  local id = bog.store.sess_create("stored one", "m")
  bog.store.sess_save(id, "stored one", "m", SESSION.messages)
  local out, code = X.cli({ "export", tostring(id), "--format", "json" })
  eq(code, 0, "sessions export <id> exits 0 [" .. oneline(out) .. "]")
  back = X.from_json(out)
  eq(back and #back.messages, 6, "sessions export <id> --format json prints the export")
  eq(back and back.id, id, "sessions export: the stored id")
  out, code = X.cli({ "export", "999999" })
  eq(code, 1, "sessions export of a missing id exits 1")
  out, code = X.cli({ "export", "--format", "pdf", tostring(id) })
  eq(code, 2, "an unknown format is a usage error")
  out, code = X.cli({ "frobnicate" })
  eq(code, 2, "an unknown verb is a usage error")
end

-- ---- live: a -p session, exported from a shell ------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix and has_python()) then
  io.write("session_export: live part skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
else
  local root = os.tmpname(); os.remove(root)
  local work, home = root .. "/work", root .. "/home"
  sys.mkdir_p(work)
  local f = assert(io.open(work .. "/notes.txt", "w")); f:write("alpha\n"); f:close()
  local log, sfile = root .. "/requests.jsonl", root .. "/script.json"
  f = assert(io.open(sfile, "w"))
  f:write(json.encode({ { tool_use = { id = "toolu_r1", name = "read", input = { path = "notes.txt" } } },
                        { text = "it says alpha" } }))
  f:close()
  local cwd = io.popen("pwd"):read("l")
  local srv = io.popen(string.format("python3 %q %q 60 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", log, sfile), "r")
  local port = tonumber(srv:read("l"))
  ck(port ~= nil, "stand-in server started")
  local env = string.format("env BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:%d",
    home, port or 0)
  local function run(args)
    local p = io.popen(string.format("cd %q && %s %q %s </dev/null 2>&1; echo \"EXIT=$?\"", work, env, bin, args), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end
  local PROMPT = "what does notes.txt say, zebra-marker"
  local out, code = run(string.format("-p %q --model claude-test-local", PROMPT))
  eq(code, 0, "-p run exits 0 [" .. oneline(out) .. "]")

  out, code = run("sessions export --format json")
  eq(code, 0, "sessions export (latest) exits 0 [" .. oneline(out) .. "]")
  local back = X.from_json((out:gsub("EXIT=%d+%s*$", "")))
  ck(back ~= nil, "the live JSON export parses")
  back = back or { messages = {} }
  ck(#back.messages >= 4, "live export: prompt, tool call, result, reply (" .. #back.messages .. ")")
  eq((back.messages[1] or {}).role, "user", "live export starts with the user's turn")
  ck(json.encode(back.messages[1] or {}):find("zebra-marker", 1, true), "live JSON export holds the prompt")

  out, code = run("sessions export --out " .. root .. "/live.md")
  eq(code, 0, "sessions export --out exits 0 [" .. oneline(out) .. "]")
  local md = read_file(root .. "/live.md") or ""
  ck(md:find("zebra-marker", 1, true), "live Markdown holds the prompt")
  eq(count(md, "» read notes.txt"), 1, "live Markdown has the one tool call")
  ck(md:find("it says alpha", 1, true), "live Markdown has the reply")

  -- `boggart models export` is still the model catalog
  out, code = run("models export")
  eq(code, 0, "models export exits 0")
  local okc, cat = pcall(json.decode, (out:gsub("EXIT=%d+%s*$", "")))
  ck(okc and type(cat) == "table" and type(cat.models) == "table" and type(cat.providers) == "table",
     "models export still prints the catalog [" .. oneline(out) .. "]")

  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  srv:close()
end

if fails > 0 then io.write("session_export: ", fails, " failure(s)\n"); return 1 end
io.write("session_export: ok\n")
return 0
