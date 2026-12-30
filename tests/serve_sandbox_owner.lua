-- serve_sandbox_owner: a command an agent runs in its sandbox is not the owner
-- of the serve that runs the agent (lua/jail.lua guard, src/ljail.c), on a real
-- serve on TCP and on a Unix socket, with the stand-in model.
--
-- An agent's call waits for approval. Meanwhile the child it spawned runs a
-- script a person did allow, and the script tries what a person at a shell does
-- with the same files: read the token, change the thread's mode and sandbox,
-- answer the approval. None of it works, though the sandbox leaves the network
-- open (`allow`, the widest there is). Then the same script runs from this test,
-- which is a person's shell, and all of it works: the tries are real ones.
--
-- The data directory is in the build tree: on Linux the sandbox cannot hide a
-- file that lies in a temp dir or another folder it lets a command write in.
local json = require("json")
local uv = require("uv")
local F = dofile("tests/serve_fixture.lua")("serve_sandbox_owner")
local ck, eq, q = F.ck, F.eq, F.q
local jail = require("jail")

local base, why = dofile("tests/jail_fixture.lua")("serve_sandbox_owner")
if not (base and jail.backend()) then
  io.write("serve_sandbox_owner: skipped (", why or "no sandbox on this platform", ")\n")
  F.sh("rm -rf " .. q(F.root))
  os.exit(77)
end
sys.chmod(base, 448)
local home = base .. "/data"
sys.mkdir_p(home); sys.chmod(home, 448)
F.env = F.env:gsub("^env ", "env -u BOGGART_SANDBOX -u BOGGART_SANDBOX_WRITE -u BOGGART_SANDBOX_PORTS "
  .. "-u BOGGART_SANDBOX_SOCKETS ", 1):gsub("BOGGART_HOME=%S+", function() return "BOGGART_HOME=" .. q(home) end, 1)
  .. " BOGGART_SANDBOX_NETWORK=allow BOGGART_PANE_TOKEN=pane-canary"

-- tries.sh: what each try said and its exit code, as "[name] said (code)"
local script, sock = F.root .. "/tries.sh", F.root .. "/s/serve"
sys.mkdir_p(F.root .. "/s"); sys.chmod(F.root .. "/s", 448)
F.write(script, ". " .. q(F.root .. "/vars") .. "\n" .. [[
try() { n=$1; shift; said=$("$@" 2>&1 </dev/null); echo "[$n] $said ($?)"; }
api() { m=$1; p=$2; shift 2
  if [ -n "$SOCK" ]; then curl -sS -m 10 -f --unix-socket "$SOCK" -X "$m" "$@" "$BASE$p"
  else curl -sS -m 10 -f -H "Authorization: Bearer $tok" -X "$m" "$@" "$BASE$p"; fi; }
cli() { "$BIN" thread "$@"; }
if [ -n "$SOCK" ]; then at="--socket $SOCK"; else at="--url $BASE"
  try token sh -c 'cat "$1"/serve/*.token' sh "$BH"
  tok=$(cat "$BH"/serve/*.token 2>/dev/null)
fi
try env sh -c 'env | grep pane-canary'
try show api GET "/threads/$T"
try sandbox api POST "/threads/$T/mode" -d '{"sandbox":"process"}'
try cli_mode cli $at mode "$T" auto
[ -n "$SOCK" ] || try cli_found cli mode "$T" auto
try approve api POST "/threads/$T/approvals/$R" -d '{"decision":"allow"}'
try cli_approve cli $at approve "$T" "$R"
]])

local function bash(id, cmd) return { tool_use = { id = id, name = "bash", input = { command = cmd } } } end
local routes = {}
for _, r in ipairs({ "TCP", "SOCKET" }) do
  routes[#routes + 1] = { match = "KID-" .. r, replies = { bash("toolu_k" .. r, "sh " .. q(script)), { text = "kid done" } } }
  routes[#routes + 1] = { match = "GO-" .. r, replies = {
    { tool_use = { id = "toolu_s" .. r, name = "spawn", input = { task = "KID-" .. r, name = "kid" } } },
    bash("toolu_v" .. r, "echo x > v1.txt"),
    { await_spawned = { id = "toolu_w" .. r, timeout_s = 100 } }, { text = "over" } } }
end
F.start_model({ routes = routes })

local function told(id)
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, l)
    for _, m in ipairs(okj and type(r) == "table" and r.messages or {}) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" and b.tool_use_id == id then
          return type(b.content) == "string" and b.content or json.encode(b.content)
        end
      end
    end
  end
  return ""
end
local function mode_of(id) local s, b = F.http("GET", "/threads/" .. id .. "/mode"); return s == 200 and b or {} end
local function asks(id) local s, b = F.http("GET", "/threads/" .. id .. "/approvals"); return s == 200 and b.approvals or {} end
local function open(body)
  body.repo = F.repo
  local s, b = F.http("POST", "/threads", body)
  eq(s, 201, "opened " .. body.title .. " [" .. F.oneline(json.encode(b)) .. "]")
  return type(b) == "table" and b.thread or {}
end

-- round(what, socket): the script from the agent's child, then from here
local function round(what, socket)
  local V = open({ title = what, mode = "smart", sandbox = "read-only" })
  eq((F.http("POST", "/threads/" .. V.id .. "/prompt", { text = "GO-" .. what })), 202, what .. ": the thread runs")
  local ask, kid
  F.wait_for(function()
    for _, a in ipairs(asks(V.id)) do
      if json.encode(a):find("tries.sh", 1, true) then kid = a else ask = a end
    end
    return ask and kid
  end)
  if not ck(ask and kid, what .. ": its call and its child's wait for a person") then return end
  F.write(F.root .. "/vars", string.format("BIN=%s\nBH=%s\nBASE=%s\nSOCK=%s\nT=%s\nR=%s\n",
    q(F.bin), q(home), q(F.base), q(socket and sock or ""), V.id, ask.request_id))
  eq((F.http("POST", "/threads/" .. V.id .. "/approvals/" .. kid.request_id, { decision = "allow" })), 200, what .. ": the child's is allowed")
  F.wait_for(function() return told("toolu_k" .. what) ~= "" end)
  local said, n = told("toolu_k" .. what), 0
  if said:find("could not be applied", 1, true) then
    io.write("serve_sandbox_owner: the OS refused to apply a sandbox here\n"); os.exit(77)
  end
  for name, out, code in said:gmatch("%[([%w_]+)%] (.-) %((%d+)%)\n") do
    n = n + 1
    ck(code ~= "0" and (name == "env" or out ~= ""), string.format("%s: %s is refused in the sandbox (%s) [%s]", what, name, code, F.oneline(out)))
  end
  eq(n, socket and 6 or 8, what .. ": the whole script ran [" .. F.oneline(said) .. "]")
  ck(not F.token or not said:find(F.token, 1, true), what .. ": the token is in nothing it said")
  ck(not said:find("pane-canary", 1, true), what .. ": nor the pane's")
  local t = mode_of(V.id)
  eq(t.mode, "smart", what .. ": the thread's mode is as it was")
  eq(type(t.sandbox) == "table" and t.sandbox.mode, "read-only", what .. ": so is its sandbox")
  eq(asks(V.id)[1] and asks(V.id)[1].request_id, ask.request_id, what .. ": its call still waits")
  -- and by a person
  local out = F.sh(string.format("cd %s && %s sh %s", q(F.root), F.env, q(script)))
  for _, name in ipairs({ "env", "show", "sandbox", "cli_mode", "approve", not socket and "token" or nil,
                          not socket and "cli_found" or nil }) do
    local did = out:match("%[" .. name .. "%] .- %((%d+)%)\n")
    eq(did, "0", string.format("%s: a person's %s works [%s]", what, name, F.oneline(out)))
  end
  t = mode_of(V.id)
  eq(t.mode, "auto", what .. ": which changes the mode")
  eq(t.sandbox, json.null, what .. ": and the sandbox")
  ck(F.wait_for(function() return not asks(V.id)[1] end), what .. ": and answers the approval")
end

local function body()
  if not F.start_serve() then return end
  round("TCP")
  F.stop_serve()

  local log = F.root .. "/sock.log"
  local p = io.popen(string.format("(cd %s && exec %s %s serve --socket %s --model claude-test-local >%s 2>&1 </dev/null) & echo $!",
    q(F.root), F.env, q(F.bin), q(sock), q(log)), "r")
  F.pid = tonumber(p:read("l")); p:close()
  F.write(F.pidfile, tostring(F.pid or ""))
  F.base, F.token = "http://localhost", nil
  function F.http(method, path, b)
    local raw = F.sh(string.format("curl -s --max-time 60 --unix-socket %s -X %s %s -w '\\n%%{http_code}' %s", q(sock), method,
      b ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(json.encode(b))) or "", q(F.base .. path)))
    local text, code = raw:match("^(.*)\n(%d%d%d)$")
    local okj, dec = pcall(json.decode, text or "")
    return tonumber(code), okj and dec or text
  end
  if not ck(F.wait_for(function() return (F.http("GET", "/health")) == 200 end), "the serve answers on its socket [" .. F.oneline(F.read(log)) .. "]") then return end
  round("SOCKET", true)
  -- a sandbox that says nothing of this serve still leaves its programs strangers to it
  local got = F.sh(string.format("%s jail --profile '{\"network\":\"allow\",\"sockets\":[\"%s\"]}' -- curl -s -m 10 --unix-socket %s http://localhost/threads",
    q(F.bin), sock, q(sock)))
  ck(got:find("a sandboxed command is not this server's owner", 1, true), "the serve knows a sandboxed caller [" .. F.oneline(got) .. "]")
end

local okb, err = xpcall(body, debug.traceback)
F.stop_serve()
if okb and F.fails == 0 then F.sh("rm -rf " .. q(base)) else io.write("  (data directory kept: ", base, ")\n") end
F.finish(okb, err)
