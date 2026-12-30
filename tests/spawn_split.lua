-- spawn_split: one goal in three parts, a child here and one on each of two
-- other machines at the same time; each part comes back as a branch, the
-- parent merges the three and the repository's own check passes here.
--
-- The other machines are two more serves with homes of their own. With
-- BOGGART_DRILL_MACHINES="HOST PATH HOST PATH" they are real ones, reached by
-- ssh, where PATH is a boggart of the same version: the serve's socket and the
-- stand-in model's port are carried by ssh, and each part must then come from a
-- computer with another name.
local json = require("json")
local proc = require("proc")
local F = dofile("tests/serve_fixture.lua")("spawn_split")
local ck, eq, q = F.ck, F.eq, F.q

local far = { { name = "attic" }, { name = "cellar" } }
local h1, b1, h2, b2 = (os.getenv("BOGGART_DRILL_MACHINES") or ""):match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)$")
local real = h1 ~= nil
if real then far[1].host, far[1].bin, far[2].host, far[2].bin = h1, b1, h2, b2 end

local function part(name)
  return { match = "PART-" .. name, replies = {
    { tool_use = { id = "toolu_w" .. name, name = "write",
      input = { path = "parts/" .. name .. ".sh", content = "echo part " .. name .. "\n" } } },
    { tool_use = { id = "toolu_h" .. name, name = "bash", input = { command = "hostname > parts/" .. name .. ".host" } } },
    { text = "part " .. name .. " is written" } } }
end
local function spawn(name, extra)
  local input = { task = "PART-" .. name .. " of the goal", name = name }
  for k, v in pairs(extra) do input[k] = v end
  return { tool_use = { id = "toolu_s" .. name, name = "spawn", input = input } }
end
F.start_model({ routes = {
  { match = "GOAL", replies = {
    spawn("here", { worktree = true }),
    spawn("attic", { placement = { machine = "attic" } }), spawn("cellar", { placement = { machine = "cellar" } }),
    { await_spawned = { id = "toolu_await", timeout_s = 300 } },
    { tool_use = { id = "toolu_join", name = "bash", input = { command =
      "for b in $(git for-each-ref --format='%(refname:short)' refs/heads/); do "
      .. "git merge-base --is-ancestor $b HEAD || git merge -q --no-edit $b || exit 1; done; sh check.sh" } } },
    { text = "the three parts are joined" } } },
  part("here"), part("attic"), part("cellar"),
} })

-- a command on that machine; its directories and files are under m.dir
local function on(m, cmd)
  if m.host then cmd = "ssh -o BatchMode=yes " .. q(m.host) .. " " .. q(cmd) end
  return F.shc(cmd)
end

local function start(m)
  m.dir = m.host and F.root or (F.root .. "/" .. m.name)
  local dirs = {}
  for _, d in ipairs({ "", "/home", "/bh", "/run" }) do dirs[#dirs + 1] = q(m.dir .. d) end
  on(m, "mkdir -p " .. table.concat(dirs, " ") .. " && chmod 700 " .. table.concat(dirs, " "))
  local bundle = F.root .. "/repo.bundle"
  if m.host then
    F.sh("scp -q -o BatchMode=yes " .. q(bundle) .. " " .. q(m.host .. ":" .. bundle))
  end
  local out, code = on(m, "git clone -q -b main " .. q(bundle) .. " " .. q(m.dir .. "/src"))
  if not ck(code == 0, m.name .. " has a clone: " .. F.oneline(out)) then return end
  m.sock = m.dir .. "/run/s.sock"
  local mport = F.mport
  if m.host then
    -- one connection carries the serve's socket here and the model's port there
    mport = 20000 + math.random(20000)
    local near = F.root .. "/" .. m.name .. ".sock"
    m.tunnel = proc.start({ argv = { "ssh", "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
      "-L", near .. ":" .. m.sock, "-R", "127.0.0.1:" .. mport .. ":127.0.0.1:" .. F.mport, m.host } })
    m.near = near
  else m.near = m.sock end
  -- auto there too: a serve left at smart caps the child, and its writes would
  -- wait for a person here
  local env = "env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_URL -u BOGGART_SERVE_SOCKET BOGGART_DEFAULT_EXTENSIONS= "
    .. "HOME=" .. q(m.dir .. "/home") .. " BOGGART_HOME=" .. q(m.dir .. "/bh")
    .. " GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
    .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_PERM_MODE=auto ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:" .. mport
  local pid = on(m, string.format("cd %s && { %s %s serve --socket %s --model claude-test-local >%s 2>&1 </dev/null & echo $!; }",
    q(m.dir), env, q(m.bin or F.bin), q(m.sock), q(m.dir .. "/serve.log")))
  m.pid = tonumber(pid:match("(%d+)%s*$"))
  return ck(F.wait_for(function()
    return F.sh("curl -s --max-time 20 --unix-socket " .. q(m.near) .. " http://localhost/threads"):find('"threads"', 1, true)
  end), m.name .. " came up: " .. F.oneline((on(m, "tail -5 " .. q(m.dir .. "/serve.log")))))
end

local function body()
  sys.mkdir_p(F.repo .. "/parts")
  F.write(F.repo .. "/parts/README", "one file for each part\n")
  F.write(F.repo .. "/check.sh", "set -e\nfor p in here attic cellar; do test \"$(sh parts/$p.sh)\" = \"part $p\"; done\necho all three parts pass\n")
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m goal")
  F.sh(F.G .. "bundle create " .. q(F.root .. "/repo.bundle") .. " main")
  local machines = {}
  for _, m in ipairs(far) do
    if not start(m) then return end
    machines[m.name] = { socket = m.near, repos = { [F.repo] = m.dir .. "/src" } }
  end
  F.write(F.root .. "/bh/config.json", json.encode({ machines = machines }))
  if not F.start_serve() then return end

  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "GOAL", mode = "auto" })
  if not ck(s == 201, "thread opened: " .. F.oneline(json.encode(b))) then return end
  local id = b.thread.id
  eq((F.http("POST", "/threads/" .. id .. "/prompt", { text = "GOAL in three parts" })), 202, "the goal is taken")
  local turn = F.wait_for(function()
    local st, r = F.http("GET", "/threads/" .. id)
    local t = st == 200 and r.thread.recent_turns or {}
    return t[#t]
  end, 4000)
  eq(turn and turn.state, "done", "the parent's turn ends")

  local _, kids = F.http("GET", "/threads/" .. id .. "/children")
  local where = {}
  for _, c in ipairs(kids.children or {}) do
    where[tostring(c.name)] = c.machine or "here"
    eq(c.outcome, "ok", tostring(c.name) .. " ended well")
    ck(c.branch, tostring(c.name) .. " has a branch here")
  end
  eq(where.attic, "attic", "one part was done on attic")
  eq(where.cellar, "cellar", "one on cellar"); eq(where.here, "here", "and one here")

  local _, r = F.http("GET", "/threads/" .. id)
  local cwd = r.thread.cwd
  local out, code = F.shc("cd " .. q(cwd) .. " && sh check.sh")
  ck(code == 0 and out:find("all three parts pass", 1, true), "the parts work together in the parent's tree: " .. F.oneline(out))
  ck((F.read(F.reqlog) or ""):find("all three parts pass", 1, true), "and the parent saw its check pass")
  eq(F.git(cwd, "status --porcelain"), "", "with everything committed")
  if real then
    local names = {}
    for _, n in ipairs({ "here", "attic", "cellar" }) do
      local h = (F.read(cwd .. "/parts/" .. n .. ".host") or ""):gsub("%s+", "")
      ck(h ~= "" and not names[h], n .. "'s part came from a computer of its own: " .. h)
      names[h] = true
      io.write("  ", n, ": ", h, "\n")
    end
  end
  for _, m in ipairs(far) do
    local left = F.sh("curl -s --max-time 20 --unix-socket " .. q(m.near) .. " 'http://localhost/threads?view=all'")
    ck(left:find('"threads":%[%]'), "nothing is left on " .. m.name .. ": " .. F.oneline(left))
  end
end

local ok, err = xpcall(body, debug.traceback)
for _, m in ipairs(far) do
  if m.pid then
    on(m, string.format("kill -TERM %d 2>/dev/null; for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 %d 2>/dev/null || break; sleep 1; done; "
      .. "kill -KILL %d 2>/dev/null; true", m.pid, m.pid, m.pid))
  end
  if m.tunnel then m.tunnel:kill("sigterm") end
end
F.finish(ok, err)
