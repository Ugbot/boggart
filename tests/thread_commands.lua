-- tests/thread_commands.lua -- project commands for a thread (BMUX-53, #6370)
-- over real HTTP (tests/serve_fixture.lua).
--
--   * GET /threads/:id/commands lists the source checkout's .boggart/project.json
--     commands with whether each is trusted; malformed entries are named
--   * POST .../commands/run refuses an untrusted command (409, nothing runs),
--     runs it after trust: true (through perm: 428 until confirm when perm asks)
--     in a terminal in the worktree; trust holds for that exact text only
--   * a command perm denies never runs and leaves no trust behind; a thread in
--     plan mode runs none
--   * a scoped token may not trust (control.mode_changing)
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("thread_commands")
local ck, eq = F.ck, F.eq

-- trusting is a lasting widening: a scoped client may not do it
local C = require("control")
ck(C.mode_changing({ method = "POST", path = "/threads/t_abc/commands/run", body = '{"name":"x","trust":true}' }),
  "trust: true is authority-changing for a scoped token")
ck(not C.mode_changing({ method = "POST", path = "/threads/t_abc/commands/run", body = '{"name":"x"}' }),
  "running an already trusted command is not")

local function manifest(cmds)
  F.sh("mkdir -p " .. F.q(F.repo .. "/.boggart"))
  F.write(F.repo .. "/.boggart/project.json", json.encode({ commands = cmds }))
  F.git(F.repo, "add .boggart/project.json")
  F.git(F.repo, "commit -q -m commands")
end

local result_ok, err = xpcall(function()
  manifest({
    { name = "hello", run = "echo hi > ran.txt" },
    { name = "bad\27[31m", run = "true" },
    { name = "secret", run = "echo nope > leak.txt" },
  })
  F.start_model({ { text = "ok" } })
  if not F.start_serve() then return end
  -- the person's rules: perm denies any command that mentions leak
  local ps = F.http("POST", "/permissions", { rules = { bash = { ["*leak*"] = "deny" } } })
  eq(ps, 200, "a deny rule set")
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "Cmds" })
  eq(s, 201, "open a thread [" .. F.oneline(json.encode(b)) .. "]")
  local t = type(b) == "table" and b.thread or {}
  local base = "/threads/" .. tostring(t.id) .. "/commands"

  s, b = F.http("GET", base)
  eq(s, 200, "GET commands")
  local names = {}
  for _, c in ipairs(b.commands or {}) do names[c.name] = c end
  ck(names.hello and names.hello.run == "echo hi > ran.txt" and names.hello.trusted == false, "hello listed, untrusted")
  eq(names["bad\27[31m"], nil, "a name with control bytes is not a command")
  ck(#(b.problems or {}) == 1 and not json.encode(b.problems):find("\27", 1, true), "the bad entry is named without its bytes")

  -- untrusted: refused, nothing runs
  s, b = F.http("POST", base .. "/run", { name = "hello" })
  eq(s, 409, "an untrusted command is refused")
  eq(b.code, "untrusted", "code untrusted")
  eq(b.command and b.command.run, "echo hi > ran.txt", "the refusal shows the exact text a person trusts")
  F.sleep(0.3)
  ck(not F.read(t.cwd .. "/ran.txt"), "nothing ran")
  eq(select(1, F.http("POST", base .. "/run", { name = "nope", trust = true })), 404, "an unknown command is 404")
  eq(select(1, F.http("POST", base .. "/run", { name = "hello", extra = 1 })), 400, "unknown fields are 400")

  -- a yes names the text it was given for (BMUX-304): a checkout between the
  -- listing and the yes is not trusted unseen
  s, b = F.http("POST", base .. "/run", { name = "hello", trust = true, confirm = true })
  eq(s, 400, "trust without the text shown is refused [" .. F.oneline(json.encode(b)) .. "]")
  manifest({ { name = "hello", run = "echo swapped > ran.txt" }, { name = "secret", run = "echo nope > leak.txt" } })
  s, b = F.http("POST", base .. "/run", { name = "hello", trust = true, confirm = true, run = "echo hi > ran.txt" })
  eq(s, 409, "a command changed since it was shown is refused [" .. F.oneline(json.encode(b)) .. "]")
  eq(b.code, "changed", "... code changed")
  eq(type(b.command) == "table" and b.command.run, "echo swapped > ran.txt", "... with the text it has now")
  s, b = F.http("GET", base)
  for _, c in ipairs(b.commands or {}) do ck(c.trusted == false, c.name .. " is still untrusted") end
  ck(not F.read(t.cwd .. "/ran.txt"), "... and nothing ran")
  manifest({ { name = "hello", run = "echo hi > ran.txt" }, { name = "secret", run = "echo nope > leak.txt" } })

  -- trusted (and confirmed if perm asks): runs in a terminal in the worktree
  s, b = F.http("POST", base .. "/run", { name = "hello", trust = true, run = "echo hi > ran.txt" })
  if s == 428 then
    eq(b.code, "confirm_required", "perm asks")
    s, b = F.http("POST", base .. "/run", { name = "hello", trust = true, confirm = true, run = "echo hi > ran.txt" })
  end
  eq(s, 201, "trusted: it runs [" .. F.oneline(json.encode(b)) .. "]")
  ck(b.terminal and b.terminal.id, "in a server terminal")
  ck(F.wait_for(function() return (F.read(t.cwd .. "/ran.txt") or "") == "hi\n" end, 100), "it ran in the thread's worktree")
  ck(not F.read(F.repo .. "/ran.txt"), "not in the source checkout")
  s, b = F.http("GET", base)
  for _, c in ipairs(b.commands or {}) do if c.name == "hello" then ck(c.trusted == true, "hello is trusted now") end end
  s = F.http("POST", base .. "/run", { name = "hello", confirm = true })
  eq(s, 201, "a trusted command runs without trust: true")

  -- the text changed: untrusted again
  manifest({ { name = "hello", run = "echo changed > ran.txt" }, { name = "secret", run = "echo nope > leak.txt" } })
  s, b = F.http("POST", base .. "/run", { name = "hello", confirm = true })
  eq(s, 409, "a changed command is untrusted again")

  -- perm denies: never runs, no trust left behind
  s, b = F.http("POST", base .. "/run", { name = "secret", trust = true, confirm = true, run = "echo nope > leak.txt" })
  eq(s, 403, "perm denies it (a user deny rule) [" .. F.oneline(json.encode(b)) .. "]")
  s, b = F.http("GET", base)
  for _, c in ipairs(b.commands or {}) do if c.name == "secret" then ck(c.trusted == false, "a denied command was not trusted") end end
  ck(not F.read(t.cwd .. "/leak.txt"), "the denied command did not run")

  -- trust is per name: the same text under another name is not trusted
  manifest({ { name = "hello", run = "echo changed > ran.txt" }, { name = "twin", run = "echo changed > ran.txt" } })
  s = F.http("POST", base .. "/run", { name = "hello", trust = true, confirm = true, run = "echo changed > ran.txt" })
  eq(s, 201, "the changed hello, trusted again")
  s, b = F.http("POST", base .. "/run", { name = "twin", confirm = true })
  eq(s, 409, "a twin with the same text is its own trust decision")

  -- plan mode runs nothing
  s = F.http("POST", "/threads/" .. t.id .. "/mode", { mode = "plan" })
  eq(s, 200, "thread to plan mode")
  s, b = F.http("POST", base .. "/run", { name = "hello", trust = true, confirm = true })
  eq(s, 403, "plan mode: refused")
end, debug.traceback)

F.finish(result_ok, err)
