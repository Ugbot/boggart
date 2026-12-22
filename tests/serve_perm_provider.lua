-- tests/serve_perm_provider.lua -- approval providers in a live serve (BBONE-66).
--
-- A serve thread turn prompted with approvals="headless" has no explicit
-- approval hooks, so a gated write falls to the headless policy (deny here)
-- unless an extension registered with perm.add_provider answers it. Over real
-- HTTP, with the stand-in Messages API asking for a `write`:
--   1. no extension: the write is refused and no file appears
--   2. an approving extension (loaded from BOGGART_EXTENSIONS): the file is
--      written, and the provider saw the ask
--   3. a refusing extension: its reason reaches the model in the tool_result
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_perm_provider")
local root = F.root

local function write_call(id, path)
  return { tool_use = { id = id, name = "write", input = { path = path, content = "from " .. id .. "\n" } } }
end
F.start_model({
  write_call("toolu_none", "none.txt"), { text = "none done" },
  write_call("toolu_yes", "yes.txt"), { text = "yes done" },
  write_call("toolu_no", "no.txt"), { text = "no done" },
})

-- each extension leaves a line per ask it answered, so the test can tell the
-- provider (and not some other path) decided
local seen = root .. "/asks.txt"
local function ext(name, answer)
  local path = root .. "/" .. name .. ".lua"
  F.write(path, string.format([[
return function(bog)
  require("perm").add_provider(%q, { on_ask = function(rec)
    local f = io.open(%q, "a"); if f then f:write(%q, " ", tostring(rec.tool or rec.name), "\n"); f:close() end
    return %s
  end })
end
]], name, seen, name, answer))
  return path
end
local approve = ext("approver", '{ decision = "approve", actor = "test-ext" }')
local refuse = ext("refuser", '{ decision = "deny", reason = "the policy service says no to ledger writes" }')

local function requests()
  local out = {}
  for line in ((F.read(F.reqlog) or "")):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, line)
    out[#out + 1] = okj and r or {}
  end
  return out
end
local function result_for(tid)
  for _, req in ipairs(requests()) do
    for _, m in ipairs(req.messages or {}) do
      if m.role == "user" and type(m.content) == "table" then
        for _, b in ipairs(m.content) do
          if b.type == "tool_result" and b.tool_use_id == tid then
            local c = b.content
            if type(c) == "table" then
              local parts = {}
              for _, p in ipairs(c) do parts[#parts + 1] = tostring(p.text or "") end
              c = table.concat(parts)
            end
            return tostring(c)
          end
        end
      end
    end
  end
end

local base_env = F.env
-- one serve per case: the extension set is fixed at boot
local function turn(extension, file, tid)
  F.env = base_env .. (extension and (" BOGGART_EXTENSIONS=" .. F.q(extension)) or "")
  -- start_serve appends to one log and reads the banner from it: a fresh log
  -- keeps it from finding the previous serve's port and token
  F.write(root .. "/serve.log", "")
  if not F.start_serve() then return "", false end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = tid })
  F.eq(s, 201, "open a thread for " .. tid)
  local th = type(b) == "table" and b.thread or {}
  s = F.http("POST", "/prompt", { thread = th.id, text = "write " .. file, approvals = "headless" })
  F.ck(s == 200 or s == 202, "prompt the thread for " .. tid .. " (got " .. tostring(s) .. ")")
  local res = F.wait_for(function() return result_for(tid) end, 300)
  F.ck(res ~= nil, "the model got a tool_result for " .. tid .. " [" .. F.oneline(F.read(F.out)) .. "]")
  F.stop_serve()
  local f = th.cwd and io.open(th.cwd .. "/" .. file, "r")
  if f then f:close() end
  return res or "", f ~= nil
end

F.finish(xpcall(function()
  local res, made = turn(nil, "none.txt", "toolu_none")
  F.ck(res:find("permission_error", 1, true), "with no provider the write is refused: " .. F.oneline(res))
  F.eq(made, false, "and no file is written")

  res, made = turn(approve, "yes.txt", "toolu_yes")
  F.ck(not res:find("permission_error", 1, true), "the approving extension lets the write run: " .. F.oneline(res))
  F.eq(made, true, "and the file is in the thread's worktree")
  F.ck((F.read(seen) or ""):find("approver write", 1, true), "the extension's provider answered the ask")

  res, made = turn(refuse, "no.txt", "toolu_no")
  F.ck(res:find("the policy service says no to ledger writes", 1, true),
    "a provider's refusal reason reaches the tool_result: " .. F.oneline(res))
  F.eq(made, false, "and the refused file is not written")
end, debug.traceback))
