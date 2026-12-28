-- tests/serve_overlay_rules.lua -- the rules in $BOGGART_HOME/lua/permissions.lua
-- apply in every process that boots, serve included. The loader existed and
-- nothing called it, so a `git push *` deny there was ignored and pushes went
-- ahead. Real HTTP against `boggart serve`, a scratch repo and a bare origin.
local F = dofile("tests/serve_fixture.lua")("serve_overlay_rules")
local ck, eq = F.ck, F.eq

local RULES = F.root .. "/bh/lua/permissions.lua"
sys.mkdir_p(F.root .. "/bh/lua")
F.write(RULES, 'return { bash = { ["git push *"] = "deny", ["gh pr create *"] = "deny" } }\n')
F.start_model({ { tool_use = { id = "toolu_1", name = "bash", input = { command = "git push origin HEAD" } } },
  { text = "done" } })

F.finish(xpcall(function()
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "rules" })
  eq(s, 201, "open a thread")
  local T = type(b) == "table" and b.thread or {}
  local path = "/threads/" .. tostring(T.id)
  F.write(T.cwd .. "/a.txt", "two\n")
  s, b = F.http("POST", path .. "/commit", { message = "change", confirm = true })
  eq(s, 202, "a commit, which no rule names, starts")
  local op = b.op and F.wait_op(path .. "/ops/" .. b.op.id)
  eq(op and op.state, "done", "and lands")
  for _, verb in ipairs({ "push", "pr" }) do
    s, b = F.http("POST", path .. "/" .. verb, { confirm = true, title = "t", body = "b" })
    local code = type(b) == "table" and (type(b.error) == "table" and b.error.code or b.code)
    eq(s, 403, verb .. " is refused, confirmed or not [" .. F.oneline(require("json").encode(b)) .. "]")
    eq(code, "forbidden", verb .. " says forbidden")
  end
  -- a model turn is held to the same rules, whatever the thread's mode
  eq((F.http("POST", path .. "/mode", { mode = "auto" })), 200, "auto mode")
  eq((F.http("POST", path .. "/prompt", { text = "push it" })), 202, "prompt")
  ck(F.wait_for(function() return (F.read(F.reqlog) or ""):find("permission_error", 1, true) end, 300),
    "the turn's own git push is refused")
  eq(F.git(F.origin, "branch --list " .. F.q(tostring(T.branch))), "", "nothing reached the origin")
  F.stop_serve()

  -- the other modes boot the same way; a file that does not load is said
  -- aloud and every call asks, rather than running with no rules at all
  local probe = 'local v = require("perm").decide("bash", {command = "git push x"}, {mode = "auto", tool_policy = {}})\n'
    .. 'io.write("VERDICT=", v, "\\n")\n'
  ck(F.eval(probe):find("VERDICT=deny", 1, true), "--eval has the rules")
  -- a reload, which the model can call, does not read the file again: a deny
  -- taken out of it holds until the next start
  local rewritten = F.eval('local f = io.open(bog.userdir .. "/lua/permissions.lua", "w"); f:write("return {}"); f:close()\n'
    .. 'local ok, err = bog.reload(); io.write("RELOADED=", tostring(ok ~= false), "\\n")\n' .. probe)
  ck(rewritten:find("RELOADED=true", 1, true) and rewritten:find("VERDICT=deny", 1, true),
    "a reload keeps the rules the process started with: " .. F.oneline(rewritten))
  ck(F.eval(probe):find("VERDICT=allow", 1, true), "a new process reads the changed file")
  F.write(RULES, "return { bash = \n")
  local out = F.eval(probe)
  ck(out:find("VERDICT=ask", 1, true) and out:find("permissions.lua", 1, true), "a broken file asks and is named: " .. F.oneline(out))
  local safe = F.shc("cd " .. F.q(F.root) .. " && " .. F.env .. " BOGGART_SAFE=1 " .. F.q(F.bin) .. " --eval " .. F.q(F.root .. "/eval.lua") .. " </dev/null")
  ck(safe:find("VERDICT=allow", 1, true), "safe mode loads no overlay, this file included: " .. F.oneline(safe))
end, debug.traceback))
