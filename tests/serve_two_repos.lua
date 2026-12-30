-- serve_two_repos: threads of two repositories in one serve, each with a
-- project tool of the same name (BSWARM-118). The project was worked out once
-- per process, so both threads' tools, and what was counted about them, were
-- filed under the folder the serve was started in: the second definition took
-- the first one's place, and a thread ran the other repository's tool. Real
-- HTTP against `boggart serve`, the stand-in Messages API.
--
--   * each thread is offered and runs its own repository's tool, before and
--     after a restart, with its turn on a worker thread and on the main loop
--   * so does another thread, and a child, each in a worktree of its own
--   * a thread of a third repository is offered neither, and can run neither
--   * the files, the counts and the revision are each repository's own
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_two_repos")
local ck, eq = F.ck, F.eq
local uv = require("uv")
local root = assert(uv.fs_realpath(F.root))

F.sh("git init -q -b main " .. F.q(root))   -- the serve's own folder is one more
local repos, revs = {}, {}
for _, name in ipairs({ "alpha", "beta", "gamma" }) do
  local dir = root .. "/" .. name
  sys.mkdir_p(dir)
  F.write(dir .. "/x.txt", name .. "\n")
  F.sh("git init -q -b main " .. F.q(dir))
  local g = "git -C " .. F.q(dir) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  F.sh(g .. "add -A"); F.sh(g .. "commit -q -m init")
  repos[name], revs[name] = dir, F.git(dir, "rev-parse --short HEAD")
end

local n = 0
local function call(name, input) n = n + 1; return { tool_use = { id = "toolu_r" .. n, name = name, input = input } } end
local function define(name)
  return call("define_tool", { name = "where_am_i", description = "says " .. name, lua = "return 'the tool of " .. name .. "'" })
end
local function run() return call("where_am_i", { x = n }) end
local done = { text = "done" }
F.start_model({ routes = {
  { match = "KID", replies = { run(), done } },
  { match = "IN-ALPHA", replies = { define("alpha"), run(), done, run(), done,
    call("spawn", { task = "KID of alpha", name = "kid", worktree = true }),
    { await_spawned = { id = "toolu_await", timeout_s = 60 } }, done, run(), done } },
  { match = "IN-BETA", replies = { define("beta"), run(), done, run(), done } },
  { match = "SECOND", replies = { run(), done, run(), done } },
  { match = "IN-GAMMA", replies = { run(), done, run(), done } },
}, default = { done } })
F.env = F.env .. " BOGGART_PERM_MODE=auto BOGGART_TOOL_SEARCH=off"

-- the requests whose first message has `what` in it, in order
local function requests(what)
  local out = {}
  for line in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local ok, b = pcall(json.decode, line)
    if ok and type(b.messages) == "table" and json.encode(b.messages[1] or ""):find(what, 1, true) then out[#out + 1] = b end
  end
  return out
end
-- what each where_am_i call of that conversation answered
local function answers(what)
  local reqs = requests(what)
  local named, out = {}, {}
  for _, m in ipairs(#reqs > 0 and reqs[#reqs].messages or {}) do
    for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
      if b.type == "tool_use" and b.name == "where_am_i" then named[b.id] = true end
      if b.type == "tool_result" and named[b.tool_use_id] then
        out[#out + 1] = type(b.content) == "string" and b.content or json.encode(b.content)
      end
    end
  end
  return out
end
-- the descriptions it was last offered the tool with
local function offered(what)
  local reqs, out = requests(what), {}
  for _, t in ipairs(#reqs > 0 and reqs[#reqs].tools or {}) do
    if t.name == "where_am_i" then out[#out + 1] = t.description end
  end
  return table.concat(out, ",")
end

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local function turn(id, text)
    eq((F.http("POST", "/threads/" .. id .. "/prompt", { text = text })), 202, "prompt " .. text)
    F.wait_for(function()
      local s, b = F.http("GET", "/threads/" .. id)
      return s == 200 and b.thread.active_turn == json.null
    end, 600)
  end
  local T = {}
  local function open(key, name)
    local s, b = F.http("POST", "/threads", { repo = repos[name], title = key })
    eq(s, 201, "open a thread in " .. name .. " [" .. F.oneline(json.encode(b)) .. "]")
    T[key] = b.thread.id
  end
  local function check(what, name, times)
    local got = answers(what)
    eq(#got, times, what .. ": called it")
    for i, a in ipairs(got) do
      if name then eq(a, "the tool of " .. name, what .. ", call " .. i)
      else ck(a:find("unknown tool", 1, true), what .. ", call " .. i .. ": there is none [" .. F.oneline(a) .. "]") end
    end
    eq(offered(what), name and "says " .. name or "", what .. ": offered")
  end
  open("alpha", "alpha"); open("beta", "beta"); open("second", "alpha"); open("gamma", "gamma")
  turn(T.alpha, "IN-ALPHA"); turn(T.beta, "IN-BETA")
  turn(T.alpha, "again")
  check("IN-ALPHA", "alpha", 2); check("IN-BETA", "beta", 1)
  turn(T.alpha, "with a child"); check("KID", "alpha", 1)
  turn(T.second, "SECOND"); check("SECOND", "alpha", 1)
  turn(T.gamma, "IN-GAMMA"); check("IN-GAMMA", nil, 1)

  -- started again, from what was saved, with turns on the main loop
  F.stop_serve()
  F.env = F.env .. " BOGGART_SERVE_ACTOR_TURNS=0"
  if not F.start_serve() then return end
  turn(T.gamma, "again"); turn(T.beta, "again"); turn(T.alpha, "again"); turn(T.second, "again")
  check("IN-ALPHA", "alpha", 3); check("IN-BETA", "beta", 2)
  check("SECOND", "alpha", 2); check("IN-GAMMA", nil, 2)
  F.stop_serve()

  local files = {}
  for _, slug in ipairs(sys.listdir(root .. "/bh/projects") or {}) do
    local text = F.read(root .. "/bh/projects/" .. slug .. "/tools/where_am_i.lua")
    if text then files[#files + 1] = slug:match("^(.*)%-%x+$") .. ": " .. tostring(text:match("the tool of %a+")) end
  end
  table.sort(files)
  eq(table.concat(files, "; "), "alpha: the tool of alpha; beta: the tool of beta", "each saved for its own repository")

  local out = F.eval([[
    if not bog.db then bog.store.open() end
    for _, r in ipairs(bog.db:query("SELECT project, scope, calls, failures, git_rev FROM tools WHERE name='where_am_i' ORDER BY project")) do
      print("row " .. table.concat({ r.project, r.scope, r.calls, r.failures, tostring(r.git_rev) }, " "))
    end]])
  local rows = {}
  for r in out:gmatch("row ([^\n]+)") do rows[#rows + 1] = r end
  eq(rows[1], repos.alpha .. " project 6 0 " .. revs.alpha, "alpha's count: its two threads and the child")
  eq(rows[2], repos.beta .. " project 2 0 " .. revs.beta, "beta's count")
  eq(#rows, 2, "and nobody else's [" .. F.oneline(out) .. "]")
end, debug.traceback))
