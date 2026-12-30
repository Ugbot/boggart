-- trigger_github.lua -- a signed GitHub webhook starts `boggart review` or
-- `boggart build` on a running serve (lua/triggerrun.lua), over HTTP, with a
-- fake gh and a stand-in model:
--   off       with no such trigger a delivery starts nothing
--   refused   a trigger whose options, event or repository do not check; one
--             set by a write token
--   which     an unsigned delivery, another repository, a draft, a fork,
--             another label, a delivery sent twice: nothing starts
--   may it    the start is a `bash` ask in smart mode, a person's "no" and
--             "block" hold, chat mode and a deny policy refuse it, a rule for
--             that command lets it run unattended
--   bounded   two at once, a queue with an end, a newer push in place of the
--             one waiting
--   restart   a stopping serve takes the review down with its worktree; it is
--             listed as interrupted and redelivery starts it again
--   build     a labelled issue becomes a verified commit
local json = require("json")
local H = require("hash_c")
local F = dofile("tests/serve_fixture.lua")("trigger_github")
local ck, eq = F.ck, F.eq
F.model_life = 235
local TR = require("triggerrun")

-- ---- what a trigger may say, and what a delivery asks for ----
local PR = { on = "hook:github.pull_request" }
local good = { command = "review", repo = "/src/r", github = "o/r" }
local function with(t) local c = {}; for k, v in pairs(good) do c[k] = v end; for k, v in pairs(t) do c[k] = v end; return c end
ck(TR.check(good, PR) ~= nil, "a plain review trigger checks")
for what, t in pairs({
  ["an unknown field"] = { args_ = {} }, ["a relative repo"] = { repo = "r" }, ["another command"] = { command = "push" },
  ["a repository that is no owner/name"] = { github = "o" }, ["an unknown option"] = { args = { "--bogus" } },
  ["a second pull request"] = { args = { "8" } }, ["--help"] = { args = { "--help" } },
  ["a line break in an option"] = { args = { "--model", "a\nb" } }, ["a label on a review"] = { label = "x" },
  ["no time limit"] = { timeout_s = 0 },
}) do ck(TR.check(with(t), PR) == nil, what .. " is refused") end
ck(TR.check(good, { on = "hook:github.push" }) == nil, "a review is bound to pull requests")
ck(TR.check({ command = "build", repo = "/src/r", github = "o/r" }, { on = "hook:github.issues" }) == nil,
  "a build needs --verify")
eq(TR.command_line({ command = "build", args = { "--verify", "make 'x' && y" } }, 12),
  "boggart build 12 --verify 'make '\\''x'\\'' && y'", "the command line is quoted for a shell")

F.finish(xpcall(function()
  local D = F.D
  local SECRET = "hook-secret-1"
  -- gh: `pr view N` answers for any N; the environment it got is kept
  F.write(F.root .. "/gh.sh", "#!/bin/sh\nenv > \"$FAKEGH_DIR/env.txt\"\n"
    .. "if [ \"$1 $2\" = \"pr view\" ]; then sed \"s/@N@/$3/g\" \"$FAKEGH_DIR/view.tmpl\"; exit 0; fi\n"
    .. "exec sh " .. F.q(F.cwd .. "/tests/fixtures/fake_gh.sh") .. " \"$@\"\n")
  F.sh("chmod +x " .. F.q(F.root .. "/gh.sh"))
  F.env = F.env:gsub(" BOGGART_HEADLESS_POLICY=deny", ""):gsub("BOGGART_GH=%S+", function() return "BOGGART_GH=" .. F.root .. "/gh.sh" end)
    .. " BOGGART_HOOK_SECRET=" .. SECRET
  local base_env = F.env
  local function view(title)
    F.write(D .. "/view.tmpl", json.encode({ number = 0, url = "https://github.com/o/r/pull/@N@", title = title,
      body = "", headRefName = "feat", baseRefName = "main" }):gsub('"number":0', '"number":@N@'))
  end
  view("Add b")
  F.write(D .. "/issue.json", json.encode({ number = 12, title = "make fix.txt", body = "please",
    state = "OPEN", url = "https://github.com/o/r/issues/12", labels = {}, comments = {} }))

  -- a pull request's commit, under three numbers
  F.sh(F.G .. "checkout -q -b feat")
  F.write(F.repo .. "/b.txt", "one\ntwo\n")
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m feat")
  for _, n in ipairs({ 7, 8, 9 }) do F.sh(F.G .. "push -q origin HEAD:refs/pull/" .. n .. "/head") end
  local HEAD = F.git(F.repo, "rev-parse HEAD")
  F.sh(F.G .. "checkout -q main")

  local release = F.root .. "/release"
  local answer = json.encode({ summary = "Adds b.", findings = {
    { file = "b.txt", line = 2, severity = "low", title = "two", body = "x" } } })
  F.start_model({ routes = {
    { match = "PR-HANG", ["repeat"] = true, replies = { { wait_file = release, text = answer } } },
    { match = "Add b", ["repeat"] = true, replies = { { text = answer } } },
    { match = "make fix.txt", replies = {
      { tool_use = { id = "toolu_b1", name = "write", input = { path = "fix.txt", content = "fixed\n" } } },
      { text = "wrote it" } } },
  } })

  local function deliver(event, payload, o)
    o = o or {}
    local text = json.encode(payload)
    F.write(F.root .. "/delivery.json", text)
    local auth = o.bearer and ("-H 'Authorization: Bearer " .. F.token .. "' ") or ""
    if o.secret ~= false then
      auth = auth .. "-H 'X-Hub-Signature-256: sha256=" .. H.hmac_sha256(o.secret or SECRET, text) .. "' "
    end
    local out = F.sh(string.format("curl -s --max-time 30 -o /dev/null -w '%%{http_code}' -X POST %s-H 'X-GitHub-Event: %s' "
      .. "--data-binary @%s %s", auth, event, F.q(F.root .. "/delivery.json"), F.q(F.base .. "/hooks/gh")))
    return tonumber(out:match("(%d+)%s*$"))
  end
  local function pr(n, o)
    o = o or {}
    return { action = o.action or "opened", number = n, repository = { full_name = o.repository or "O/r" },
      sender = { login = "u" }, pull_request = { number = n, state = o.state or "open", draft = o.draft == true,
        head = { sha = o.sha or HEAD, repo = { full_name = o.from or "o/r" } } } }
  end
  local function trigger(name)
    local _, b = F.http("GET", "/triggers")
    for _, t in ipairs(b.triggers or {}) do if t.name == name then return t end end
    return {}
  end
  local function runs(name) return trigger(name).runs or {} end
  local function latest(name, state)
    return F.wait_for(function()
      local r = runs(name)[1]
      return r and r.state == state and r
    end, 900) or runs(name)[1] or {}
  end
  local function asks()
    local _, b = F.http("GET", "/approvals")
    return b.approvals or b.items or {}
  end
  local function ask() return F.wait_for(function() return asks()[1] end) or {} end
  local function reviews()
    local n = 0
    for _ in (F.read(D .. "/review.log") or ""):gmatch("[^\n]+") do n = n + 1 end
    return n
  end
  local REVIEW = { name = "reviews", when = PR,
    run = { command = "review", repo = F.repo, github = "o/r", args = { "--model", "claude-test-local" } } }

  -- ---- off, and what is refused ----
  F.start_serve()
  eq(deliver("pull_request", pr(7)), 200, "a delivery is taken")
  eq(#asks(), 0, "and with no trigger it starts nothing")
  local s, b = F.http("POST", "/triggers", { name = "x", when = PR, run = with({ repo = F.root .. "/none" }) })
  eq(s, 400, "a clone that is not there is refused")
  s = F.http("POST", "/triggers", { name = "x", when = PR, run = with({ repo = F.repo, args = { "--bogus" } }) })
  eq(s, 400, "and an option the command does not have")
  local minted = F.eval([[print("TOKEN=" .. tostring((require("servetokens").mint("write", "w"))))]])
  local wtok = minted:match("TOKEN=(%S+)")
  ck(wtok and wtok ~= "nil", "a write token was made [" .. F.oneline(minted) .. "]")
  local full = F.token
  F.token = wtok
  eq((F.http("GET", "/triggers")), 200, "a write token reads triggers")
  eq((F.http("POST", "/triggers", REVIEW)), 403, "but may not set one that runs a command")
  F.token = full
  eq((F.http("POST", "/triggers", REVIEW)), 201, "the serve's own token may")

  -- ---- which deliveries ----
  eq(deliver("pull_request", pr(7), { secret = "wrong" }), 401, "a wrong signature is refused")
  eq(deliver("pull_request", pr(7), { secret = false, bearer = true }), 401, "so is none at all")
  for what, p in pairs({ ["another repository"] = pr(7, { repository = "o/other" }), ["a draft"] = pr(7, { draft = true }),
      ["a fork's"] = pr(7, { from = "someone/r" }), ["a closed one"] = pr(7, { state = "closed" }),
      ["an edited title"] = pr(7, { action = "edited" }) }) do
    eq(deliver("pull_request", p), 200, "a delivery for " .. what .. " is taken")
    eq(#runs("reviews"), 0, "and starts nothing: " .. what)
    ck(type(trigger("reviews").last_skip) == "string", "with the reason on the trigger")
  end
  eq(trigger("reviews").fired, 0, "none of them counts as a firing")
  eq((F.http("POST", "/triggers/reviews/fire")), 409, "nor can it be fired by hand, which names no pull request")

  -- ---- may it: a person is asked ----
  eq(deliver("pull_request", pr(7)), 200, "a pull request is opened")
  local a = ask()
  eq(a.tool, "bash", "the start is a bash ask")
  ck(tostring(a.summary):find("boggart review 7 --model claude-test-local", 1, true), "naming the command [" .. tostring(a.summary) .. "]")
  ck(tostring(a.why):find("reviews", 1, true), "and the trigger")
  eq(runs("reviews")[1].state, "asking", "the run waits for the answer")
  eq(reviews(), 0, "and nothing is posted meanwhile")
  s, b = F.http("POST", "/approvals/" .. a.id, { decision = "allow" })
  eq(s, 200, "allow it")
  local r = latest("reviews", "done")
  eq(r.state, "done", "the review ran [" .. tostring(r.why) .. " " .. F.oneline(r.output) .. "]")
  eq(r.exit, 0, "and exited 0"); eq(r.number, 7, "for the pull request that was opened")
  ck(tostring(r.output):find("posted: https://github.com/", 1, true), "its output is kept")
  eq(reviews(), 1, "one review was posted")
  local env = F.read(D .. "/env.txt") or ""
  ck(#env > 0 and not env:find(SECRET, 1, true), "the hook's secret is not in the command's environment")
  eq(deliver("pull_request", pr(7)), 200, "the same delivery again")
  eq(#runs("reviews"), 1, "starts no second review")

  eq(deliver("pull_request", pr(7, { action = "synchronize", sha = ("ab"):rep(20) })), 200, "a push")
  a = ask()
  F.http("POST", "/approvals/" .. a.id, { decision = "deny" })
  r = latest("reviews", "refused")
  eq(r.state, "refused", "a no is a no"); eq(reviews(), 1, "and nothing more was posted")
  eq(deliver("pull_request", pr(7, { action = "synchronize", sha = ("ab"):rep(20) })), 200, "a refused one is sent again")
  a = ask()
  s, b = F.http("POST", "/approvals/" .. a.id, { decision = "block" })
  eq(s, 200, "and blocked")
  ck(F.wait_for(function() return trigger("reviews").enabled == false end), "which turns the trigger off")
  eq(deliver("pull_request", pr(8)), 200, "a delivery after that")
  eq(#asks(), 0, "asks nobody")

  -- chat mode does not even ask
  eq((F.http("POST", "/triggers", REVIEW)), 201, "the trigger is set again")
  F.http("POST", "/permissions", { mode = "chat" })
  eq(deliver("pull_request", pr(8)), 200, "a delivery in chat mode")
  r = latest("reviews", "refused")
  eq(r.number, 8, "is refused"); ck(tostring(r.why):find("chat mode", 1, true), "for that reason [" .. tostring(r.why) .. "]")
  F.http("POST", "/permissions", { mode = "smart" })

  -- ---- bounded: two hold a slot, the rest queue ----
  local function count(state)
    local n = 0
    for _, x in ipairs(runs("reviews")) do if x.state == state then n = n + 1 end end
    return n
  end
  for n = 21, 23 do deliver("pull_request", pr(n)) end
  ck(F.wait_for(function() return count("asking") == 2 end), "two run at once")
  eq(count("queued"), 1, "the third waits")
  deliver("pull_request", pr(23, { action = "synchronize", sha = ("cd"):rep(20) }))
  eq(count("queued"), 1, "a newer push takes its place"); eq(count("superseded"), 1, "and is not a second one")
  for n = 24, 38 do deliver("pull_request", pr(n)) end
  eq(trigger("reviews").error, nil, "sixteen may wait")
  deliver("pull_request", pr(39))
  ck(tostring(trigger("reviews").error):find("queue is full", 1, true), "a seventeenth is refused")
  eq((F.http("DELETE", "/triggers/reviews")), 200, "removing the trigger")
  ck(F.wait_for(function() return #asks() == 0 end), "ends what it had waiting")
  eq(reviews(), 1, "none of which ran")

  -- ---- unattended, by a rule; and a serve that stops half-way ----
  sys.mkdir_p(F.root .. "/bh/lua")
  F.write(F.root .. "/bh/lua/permissions.lua", 'return { bash = { ["boggart review *"] = "allow", '
    .. '["boggart build * --verify \'test -f fix.txt\'"] = "allow" }, write = "allow" }\n')
  eq((F.http("POST", "/triggers", REVIEW)), 201, "set it once more")
  F.stop_serve(); F.start_serve()
  eq(trigger("reviews").command and trigger("reviews").command.github, "o/r", "the trigger is there after a restart")
  view("PR-HANG")
  eq(deliver("pull_request", pr(9)), 200, "a pull request while the model is slow")
  local function trees() return F.git(F.repo, "worktree list") end
  ck(F.wait_for(function() return trees():find("review%-worktrees") end), "a review starts with nobody asked")
  eq(#asks(), 0, "no ask was made")
  F.stop_serve()
  ck(F.wait_for(function() return not trees():find("review%-worktrees") end), "stopping the serve stops the review, and its worktree goes")
  eq(F.git(F.repo, "for-each-ref refs/boggart/review"), "", "with what it fetched")
  F.start_serve()
  eq((runs("reviews")[1] or {}).state, "interrupted", "it is listed as interrupted")
  F.write(release, "")
  eq(deliver("pull_request", pr(9)), 200, "GitHub sends it again")
  eq(latest("reviews", "done").number, 9, "and it is reviewed")
  eq(reviews(), 2, "once")

  -- ---- a labelled issue ----
  local function issue(label, at)
    return { action = "labeled", repository = { full_name = "o/r" }, label = { name = label },
      issue = { number = 12, state = "open", title = "x", updated_at = at or "2026-01-01T00:00:00Z" } }
  end
  eq((F.http("POST", "/triggers", { name = "builds", when = { on = "hook:github.issues" }, run = { command = "build",
    repo = F.repo, github = "o/r", args = { "--no-plan", "--dry-run", "--model", "claude-test-local",
      "--verify", "test -f fix.txt" } } })), 201, "set a build trigger")
  eq(deliver("issues", issue("bug")), 200, "another label")
  eq(#runs("builds"), 0, "builds nothing")
  eq(deliver("issues", issue("boggart-build")), 200, "the label")
  r = latest("builds", "done")
  eq(r.state, "done", "is built [" .. tostring(r.why) .. " " .. F.oneline(r.output) .. "]")
  local branch = F.git(F.repo, "branch --list " .. F.q("build/issue-12*") .. " --format=%\\(refname:short\\)")
  eq(F.git(F.repo, "show " .. F.q(branch) .. ":fix.txt"), "fixed", "to a verified commit on a branch of its own")

  -- ---- a serve that lets nothing in unasked ----
  F.stop_serve()
  F.write(F.root .. "/bh/lua/permissions.lua", "return {}\n")
  F.env = base_env .. " BOGGART_HEADLESS_POLICY=deny ANTHROPIC_BASE_URL=http://127.0.0.1:" .. F.mport
  F.start_serve()
  eq(deliver("pull_request", pr(8)), 200, "a delivery under a deny policy")
  eq(latest("reviews", "refused").number, 8, "is refused without an ask")
  eq(#asks(), 0, "nobody was asked"); eq(reviews(), 2, "and nothing posted")
end, debug.traceback))
