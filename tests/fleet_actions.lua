-- tests/fleet_actions.lua -- Fleet diff, commit and push run by the server
-- against the agent's own cwd (BMUX-158), and a pull request opened from it
-- (BTEAM-54), over real HTTP against
-- `boggart serve` (tests/serve_fixture.lua). No model is started: these verbs
-- never call one.
--
--   * in-process: commit and push on a running agent -> 409 "agent busy";
--     a scoped caller may diff but not commit or push; bad bodies are 400
--   * a Fleet agent (a provider='claude' terminal row, cwd = the scratch repo)
--     with an untracked file: diff -> files[1] is that file, status A (#5730)
--   * commit without confirm -> confirm_required (perm asks, the person
--     confirms); with confirm -> one commit "feat: C" carrying Boggart-Agent:
--     <agent id>; no approval was parked (#5730, #5731, #5732)
--   * push on main is refused; on a work branch it reaches the bare origin
--   * a write-scoped serve token cannot commit (403) (BMUX-217)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("fleet_actions")
local ck, eq, git = F.ck, F.eq, F.git

local result_ok, err = xpcall(function()
  -- ---- in-process refusals --------------------------------------------------
  local ops = require("fleetops")
  local rec = { id = "external:x:1", generation = 1, provider = "claude", state = "running", cwd = F.repo }
  local reg = { agents = { [rec.id] = rec } }
  local function start(b, o) return ops.start(reg, b, o) end
  local op, st, msg = start({ agent_id = rec.id, generation = 1, action = "commit", message = "x" })
  eq(st, 409, "commit on a running agent is refused")
  ck(type(msg) == "string" and msg:find("agent busy", 1, true), "with 'agent busy' [" .. tostring(msg) .. "]")
  rec.state = "waiting_for_approval"
  op, st = start({ agent_id = rec.id, generation = 1, action = "push" })
  eq(st, 409, "push while the agent waits on an approval is refused")
  rec.state = "idle"
  op, st = start({ agent_id = rec.id, generation = 1, action = "commit", message = "x" }, { scoped = true })
  eq(st, 403, "a scoped caller cannot commit")
  op, st = start({ agent_id = rec.id, generation = 1, action = "pr" }, { scoped = true })
  eq(st, 403, "nor open a pull request")
  op, st = start({ agent_id = rec.id, generation = 2, action = "diff" })
  eq(st, 409, "a stale generation is refused")
  op, st = start({ agent_id = rec.id, generation = 1, action = "commit" })
  eq(st, 400, "a commit needs a message")
  op, st = start({ agent_id = rec.id, generation = 1, action = "rm" })
  eq(st, 400, "an unknown action is 400")
  op, st = start({ agent_id = rec.id, generation = 1, action = "diff", path = "/etc" })
  eq(st, 400, "an unknown field is 400")
  op, st = start({ agent_id = "nope", generation = 1, action = "diff" })
  eq(st, 404, "an unknown agent is 404")

  -- op ids carry this process's tag, so an id from before a restart is never
  -- another op's (BMUX-308)
  op, st = start({ agent_id = rec.id, generation = 1, action = "diff" })
  local tag = require("perm").process_tag()
  ck(op and op.id:match("^fop_" .. tag .. "_%d+$"), "the op id names the process [" .. tostring(op and op.id) .. "]")

  -- ---- over HTTP --------------------------------------------------------------
  if not F.start_serve() then return end
  local s, b = F.http("GET", "/fleet")
  eq(s, 200, "GET /fleet")
  local raw = F.sh(string.format("curl -s --max-time 10 -H %s %s", F.q("Authorization: Bearer " .. F.token), F.q(F.base .. "/agents")))
  ck(raw:find('"agents":[]', 1, true), "GET /agents with no agents is an empty list [" .. F.oneline(raw) .. "]")
  local host_id = type(b) == "table" and b.host_id
  local seq = 0
  local function launch(fields)
    seq = seq + 1
    local body = { host_id = host_id, client_id = "fleettest", command_seq = seq }
    for k, v in pairs(fields) do body[k] = v end
    return F.http("POST", "/fleet/launch", body)
  end
  s, b = launch({ provider = "claude", name = "stub-claude", cmd = "/bin/sh", args = { "-c", "sleep 60" },
    cwd = F.repo, history = 0 })
  eq(s, 200, "launch a claude stub row [" .. F.oneline(json.encode(b)) .. "]")
  local agent = type(b) == "table" and b.agent_id
  local gen = type(b) == "table" and b.generation
  ck(agent, "the row has an id")

  local function run(fields)
    local body = { agent_id = agent, generation = gen }
    for k, v in pairs(fields) do body[k] = v end
    local s2, b2 = F.http("POST", "/fleet/ops", body)
    if s2 ~= 202 then return nil, s2, b2 end
    local id = b2.op and b2.op.id
    local done = F.wait_for(function()
      local s3, b3 = F.http("GET", "/fleet/ops/" .. tostring(id))
      return s3 == 200 and b3.op.state ~= "running" and b3.op
    end, 300)
    return done, s2, b2
  end

  F.write(F.repo .. "/c.txt", "C\n")
  local d, ds, db = run({ action = "diff" })
  eq(ds, 202, "diff accepted [" .. F.oneline(json.encode(db)) .. "]")
  eq(d and d.state, "done", "diff done [" .. F.oneline(json.encode(d)) .. "]")
  local f1 = d and d.result and d.result.files and d.result.files[1] or {}
  eq(f1.path, "c.txt", "files[1] is the untracked file")
  eq(f1.status, "A", "with status A")

  local c = run({ action = "commit", message = "feat: C" })
  ck(c and c.state == "failed" and c.code == "confirm_required",
    "commit without confirm asks first [" .. F.oneline(json.encode(c)) .. "]")
  local s4, b4 = F.http("GET", "/approvals")
  eq(#(type(b4) == "table" and b4.approvals or { 1 }), 0, "no approval parked by a Fleet commit")
  c = run({ action = "commit", message = "feat: C", confirm = true })
  eq(c and c.state, "done", "commit with confirm [" .. F.oneline(json.encode(c)) .. "]")
  eq(git(F.repo, "log -1 --format=%s"), "feat: C", "the commit subject is the message")
  local body = git(F.repo, "log -1 --format=%B")
  ck(body:find("Boggart-Agent: " .. tostring(agent), 1, true), "the commit carries Boggart-Agent [" .. F.oneline(body) .. "]")
  ck(not body:find("Co-Authored-By: Boggart", 1, true), "a claude row's commit names no Boggart co-author")
  eq(git(F.repo, "status --porcelain"), "", "the work tree is clean")
  s4, b4 = F.http("GET", "/approvals")
  eq(#(type(b4) == "table" and b4.approvals or { 1 }), 0, "still nothing parked")
  ck(not F.read(F.reqlog), "no model request was made")

  local p = run({ action = "push", confirm = true })
  ck(p and p.state == "failed" and p.code == "forbidden", "push on main is refused [" .. F.oneline(json.encode(p)) .. "]")
  F.sh(F.G .. "checkout -q -b work")
  F.write(F.repo .. "/d.txt", "D\n")
  c = run({ action = "commit", message = "feat: D", confirm = true })
  eq(c and c.state, "done", "commit on the work branch")
  p = run({ action = "push", confirm = true })
  eq(p and p.state, "done", "push the work branch [" .. F.oneline(json.encode(p)) .. "]")
  eq(git(F.origin, "rev-parse refs/heads/work"), git(F.repo, "rev-parse HEAD"), "the origin has the work branch")

  -- a pull request from the agent's branch (BTEAM-54)
  p = run({ action = "pr", title = "My title" })
  eq(p and p.code, "confirm_required", "pr without confirm asks first")
  p = run({ action = "pr", title = "My title", confirm = true })
  eq(p and p.state, "done", "pr with confirm [" .. F.oneline(json.encode(p)) .. "]")
  eq(p and type(p.result) == "table" and p.result.url, "https://github.com/o/r/pull/7", "the result has the PR's URL")
  ck((F.read(F.D .. "/create.log") or ""):find("pr create --head work --base main --title My title", 1, true),
    "gh pr create got the branch, the base and the title")

  -- a write-scoped token may not commit
  local out = F.eval([[ local tok = require("servetokens").mint("write", "fleet"); print("TOKEN=" .. tostring(tok)) ]])
  local wtok = out:match("TOKEN=(%S+)")
  if ck(wtok and wtok ~= "nil", "a write token minted") then
    local admin = F.token
    F.token = wtok
    F.write(F.repo .. "/e.txt", "E\n")
    local s5 = F.http("POST", "/fleet/ops", { agent_id = agent, generation = gen, action = "commit",
      message = "nope", confirm = true })
    eq(s5, 403, "a scoped token cannot commit")
    s5 = F.http("POST", "/fleet/ops", { agent_id = agent, generation = gen, action = "diff" })
    eq(s5, 202, "but may diff")
    F.token = admin
  end
end, debug.traceback)
F.finish(result_ok, err)
