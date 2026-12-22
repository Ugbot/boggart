-- secretscan.lua -- credentials in tool output are redacted before the result
-- reaches the model (lua/secretscan.lua, wired in lua/invoke.lua). BSWARM-67.
--
-- Two halves. The scanner on its own: each key format is caught, and ordinary
-- output (code, hashes, `max_tokens = 4096`) comes back as the same string.
-- Then the wiring, through the real tools: a bash command, a read of a file
-- nobody put on the SECRETS list, and an MCP server's reply. Each of those
-- returned the key verbatim before the scan existed.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_secretscan"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
require("perm").state().headless = "allow"
require("perm").state().mode = "auto"

local scan = require("secretscan")

-- Fixtures are assembled at run time so this file is not itself a hit for a
-- repository secret scanner. None of these are real credentials.
local function rep(s, n) return s:rep(n) end
local K = {
  aws        = "AKIA" .. "Q7XK2M4R9TZB3W5N",
  github     = "ghp" .. "_" .. "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8",
  github_pat = "github" .. "_pat_" .. "11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123",
  anthropic  = "sk-" .. "ant-api03-" .. "Zx9Qw8Er7Ty6Ui5Op4As3Df2Gh1Jk0LzXcVbNm",
  openai     = "sk-" .. "proj-" .. "Ab3dE5gH7jK9mN1pQ3sT5vW7yZ9bC1dE3",
  slack      = "xox" .. "b-" .. "1234567890-0987654321-AbCdEfGhIjKl",
  google     = "AIza" .. "SyD3x9K2mP7qR4tV8wZ1bN5cF6hJ0kL2sAq",
}
local PEM = "-----BEGIN " .. "RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA7x\nq9Zr2Lk\n-----END "
  .. "RSA PRIVATE KEY-----"

-- ---- each known format is redacted ----------------------------------------
for kind, key in pairs(K) do
  local text = "before " .. key .. " after"
  local out, n = scan.redact(text)
  ok(not out:find(key, 1, true), kind .. ": the key is gone")
  ok(n >= 1 and out:find("[REDACTED:", 1, true), kind .. ": a marker says why")
  ok(out:find("^before ") and out:find(" after$"), kind .. ": the text around it survives")
end

do
  local out, n, kinds = scan.redact("key follows\n" .. PEM .. "\ndone\n")
  ok(not out:find("MIIEow", 1, true), "pem: the key body is gone")
  ok(kinds.private_key and n == 1, "pem: reported as private_key")
  ok(out:find("^key follows\n") and out:find("\ndone\n$"), "pem: the lines around it survive")
  local cut = scan.redact("-----BEGIN " .. "OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEA")
  ok(not cut:find("b3BlbnNz", 1, true), "pem: a block with no END (truncated output) is cut to the end")
end

do
  local out = scan.redact("Authorization: Bearer " .. "eyJhbGciOi.JIUzI1NiJ9.dGVzdHRva2VuMTIz")
  ok(out:find("Bearer [REDACTED:bearer_token]", 1, true), "bearer token in a header")
  local env = scan.redact("export DB_PASSWORD=Xk9vQ2mL7pR4tZ8w\nAWS_SECRET_ACCESS_KEY="
    .. "wJalrXUtnFEMI/K7MDENG/bPxRfiCYzEXAMPLEKEY\n")
  ok(env:find("DB_PASSWORD=[REDACTED:secret]", 1, true), "an env assignment named password")
  ok(env:find("AWS_SECRET_ACCESS_KEY=[REDACTED:secret]", 1, true), "an aws secret access key assignment")
  local js = scan.redact('{"client_secret": "' .. "q8Zr2Lk5Vb9Nm3Xc7Wd1" .. '", "id": 7}')
  ok(js:find('"client_secret": "[REDACTED:secret]"', 1, true), "a JSON field named client_secret")
end

-- ---- ordinary output passes through unchanged -------------------------------
local CLEAN = {
  "max_tokens = 4096",
  "local token = read_token_from_disk(path)",
  "password: ********",
  "api_key = os.getenv(\"ANTHROPIC_API_KEY\")",
  "commit 3f9a1c2b7d4e5f60718293a4b5c6d7e8f9012345",
  "sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  "the task-runner-and-scheduler-component is ready",
  "desk-sk-holder-thing",
  "skip-unit-tests-for-the-integration-build",
  "SECRET_PATH=/home/user/project/config/settings/production.yaml",
  "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqh\n-----END PUBLIC KEY-----",
  "Bearer token required",
  "",
}
for _, text in ipairs(CLEAN) do
  local out, n = scan.redact(text)
  ok(rawequal(out, text) and n == 0, "clean output unchanged: " .. text:sub(1, 40))
end

-- Large output: still linear, and a clean megabyte comes back as itself.
do
  local line = "src/module_name.c:120: local value = compute(alpha, beta) -- ok\n"
  local big = rep(line, math.floor(2 * 1024 * 1024 / #line))
  local t0 = os.clock()
  local out, n = scan.redact(big)
  local dt = os.clock() - t0
  ok(rawequal(out, big) and n == 0, "a clean 2 MB output is returned as the same string")
  ok(dt < 2.0, string.format("scanning 2 MB stays bounded (%.3fs)", dt))
  local hostile = rep("a", 1024 * 1024) .. "=" .. rep("b", 1024 * 1024)
  t0 = os.clock()
  scan.redact(hostile)
  ok(os.clock() - t0 < 2.0, "one 2 MB word with an = is not quadratic")
  local dashed = rep("a-", 512 * 1024)
  t0 = os.clock()
  ok(rawequal(scan.redact(dashed), dashed) and os.clock() - t0 < 2.0, "a 1 MB a-a-a- run is not quadratic")
end

-- Structured results keep their shape; a clean table keeps its identity.
do
  local clean = { content = { { type = "text", text = "nothing here" } } }
  local same, n = scan.redact_value(clean)
  ok(rawequal(same, clean) and n == 0, "a clean table is returned as itself")
  local dirty = { content = { { type = "text", text = "key " .. K.github } }, id = 3 }
  local out, m = scan.redact_value(dirty)
  ok(m == 1 and not out.content[1].text:find(K.github, 1, true), "a key inside a table is redacted")
  ok(dirty.content[1].text:find(K.github, 1, true), "the caller's table is not mutated")
  eq(out.id, 3, "other fields are kept")
end

-- ---- wiring: bash, read and MCP results ------------------------------------
-- The key is split in the bash command so the command itself does not carry it.
do
  local half = #K.aws // 2
  local cmd = string.format("printf '%%s%%s\\n' '%s' '%s'; echo plain-line",
    K.aws:sub(1, half), K.aws:sub(half + 1))
  local out = tostring(bog.tools.run("bash", { command = cmd }))
  ok(not out:find(K.aws, 1, true), "bash: the key printed by a command is not in the result")
  ok(out:find("[REDACTED:aws_access_key]", 1, true), "bash: the marker is there instead")
  ok(out:find("plain-line", 1, true), "bash: the rest of the output is kept")

  local clean = tostring(bog.tools.run("bash", { command = "echo hello-world" }))
  ok(clean:find("hello-world", 1, true) and not clean:find("REDACTED", 1, true),
    "bash: clean output is untouched")
end

do
  -- notes.txt is not a SECRETS path: the guard lets the read through, so only
  -- the content scan stands between the key and the transcript.
  local path = bog.userdir .. "/notes.txt"
  bog.util.write_file(path, "deploy notes\ntoken in use: " .. K.anthropic .. "\nend\n")
  local out = tostring(bog.tools.run("read", { path = path }))
  ok(out:find("deploy notes", 1, true), "read: the file was read")
  ok(not out:find(K.anthropic, 1, true), "read: the key in an unlisted file is redacted")
  ok(out:find("[REDACTED:anthropic_key]", 1, true), "read: the marker is there instead")
end

do
  local names, err = bog.mcphost.add{ name = "scan", command = "python3",
    args = { "tests/mock_mcp.py", "--era", "v1" } }
  ok(names ~= nil, "mcp: mock server connected (" .. tostring(err) .. ")")
  if names then
    local out = tostring(bog.tools.run("mcp__scan__echo", { text = "creds " .. K.openai }))
    ok(not out:find(K.openai, 1, true), "mcp: the key in a server reply is redacted")
    ok(out:find("echo: creds [REDACTED:openai_key]", 1, true), "mcp: the marker is there instead")
    eq(bog.tools.run("mcp__scan__echo", { text = "hi" }), "echo: hi", "mcp: a clean reply is unchanged")
    bog.mcphost.drop("scan")
  end
end

-- The switch exists for a user who needs raw output, and it does turn it off.
do
  scan.enabled = false
  local text = "x " .. K.aws
  ok(rawequal(scan.redact(text), text), "disabled: output passes through")
  scan.enabled = true
end

io.write(string.format("secretscan: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
