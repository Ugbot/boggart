-- serve_thread_place: what the system prompt of a thread's turn says of where
-- it works, for threads in different repositories in one serve. The project
-- root was worked out once per process: every thread was told the repository of
-- the first one that asked, or the folder the serve was started in, and read
-- that one's AGENTS.md. Real HTTP against `boggart serve`, the stand-in
-- Messages API.
--
--   * each turn names its thread's worktree and the repository that is of
--   * and has that repository's instructions, not another's
--   * a child thread with a worktree of its own is told that one
--   * so is a thread attached to a directory inside a checkout, with its root
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_thread_place")
local ck, eq = F.ck, F.eq
local uv = require("uv")
local root = assert(uv.fs_realpath(F.root))

-- the serve is started inside a repository, with instructions of its own
F.sh("git init -q -b main " .. F.q(root))
F.write(root .. "/AGENTS.md", "rules of the serve's folder\n")
local repos = {}
for _, name in ipairs({ "alpha", "beta" }) do
  local dir = root .. "/" .. name
  sys.mkdir_p(dir .. "/lib")
  F.write(dir .. "/AGENTS.md", "rules of " .. name .. "\n")
  F.write(dir .. "/lib/x.txt", "x\n")
  F.sh("git init -q -b main " .. F.q(dir))
  local g = "git -C " .. F.q(dir) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  F.sh(g .. "add -A"); F.sh(g .. "commit -q -m init")
  repos[name] = dir
end

F.start_model({ routes = {
  { match = "IN-ALPHA", replies = {
    { tool_use = { id = "toolu_p1", name = "spawn", input = { task = "KID of alpha", name = "kid", worktree = true } } },
    { await_spawned = { id = "toolu_p2", timeout_s = 60 } },
    { text = "alpha done" } } },
  { match = "KID", replies = { { text = "kid done" } } },
}, default = { { text = "ok" }, { text = "ok" }, { text = "ok" }, { text = "ok" } } })
F.env = F.env .. " BOGGART_PERM_MODE=auto"

-- the system prompt of the last request whose first message has `what` in it
local function prompt_of(what)
  local found
  for line in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local ok, b = pcall(json.decode, line)
    if ok and type(b.messages) == "table" and json.encode(b.messages[1] or ""):find(what, 1, true) then
      local parts = {}
      for _, s in ipairs(type(b.system) == "table" and b.system or { { text = b.system } }) do parts[#parts + 1] = s.text end
      found = table.concat(parts, "\n")
    end
  end
  return found or ""
end
local function place(text) return text:match("# Where you are\n(.-)\nRelative paths") or "" end

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local function turn(id, text)
    eq((F.http("POST", "/threads/" .. id .. "/prompt", { text = text })), 202, "prompt " .. text)
    F.wait_for(function()
      local s, b = F.http("GET", "/threads/" .. id)
      return s == 200 and b.thread.active_turn == json.null
    end, 600)
  end
  local function check(what, cwd, repo, rules, not_rules)
    local text = prompt_of(what)
    local at = place(text)
    ck(at:find("Working directory: " .. cwd .. "\n", 1, true), what .. ": names its directory [" .. F.oneline(at) .. "]")
    ck(at:find("Repository: " .. repo .. " ", 1, true), what .. ": names its repository [" .. F.oneline(at) .. "]")
    ck(not at:find("Project root", 1, true), what .. ": and no other")
    ck(text:find("rules of " .. rules, 1, true), what .. ": has its repository's instructions")
    for _, other in ipairs(not_rules) do
      ck(not text:find("rules of " .. other, 1, true), what .. ": not those of " .. other)
    end
  end
  local T = {}
  for _, name in ipairs({ "alpha", "beta" }) do
    local s, b = F.http("POST", "/threads", { repo = repos[name], title = name })
    eq(s, 201, "open a thread in " .. name)
    T[name] = b.thread
  end
  turn(T.alpha.id, "IN-ALPHA"); turn(T.beta.id, "IN-BETA"); turn(T.alpha.id, "AGAIN")
  check("IN-ALPHA", T.alpha.cwd, repos.alpha, "alpha", { "beta", "the serve" })
  check("IN-BETA", T.beta.cwd, repos.beta, "beta", { "alpha", "the serve" })
  local s, c = F.http("GET", "/threads/" .. T.alpha.id .. "/children")
  local kid = s == 200 and c.children and c.children[1] or {}
  ck(kid.cwd and kid.cwd ~= T.alpha.cwd, "the child has a worktree of its own")
  check("KID of alpha", tostring(kid.cwd), repos.alpha, "alpha", { "beta", "the serve" })

  local b
  s, b = F.http("POST", "/threads/attach", { cwd = repos.beta .. "/lib", title = "attached" })
  if ck(s == 201, "attach a directory [" .. F.oneline(json.encode(b)) .. "]") then
    turn(b.thread.id, "ATTACHED")
    local at = place(prompt_of("ATTACHED"))
    ck(at:find("Working directory: " .. repos.beta .. "/lib\n", 1, true), "an attached directory [" .. F.oneline(at) .. "]")
    ck((at .. "\n"):find("Project root (git): " .. repos.beta .. "\n", 1, true), "with the checkout it is in")
  end
end, debug.traceback))
