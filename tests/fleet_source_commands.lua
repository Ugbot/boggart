-- fleet_source_commands: POST /fleet/commands reaches rows a source lists
-- (registry:set_source, roster.register) through the source's own command
-- handler (BBONE-205). Before, the command route looked only at the server's
-- own agents, so a stop for a sourced row answered 404 or 403.
local Fleet = require("fleet")
local Agents = require("bmux.agents")
local roster = require("roster")
local fails = 0
local function ck(c, msg) if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

-- A host over a private registry, with no terminals and no clients: the
-- command route and the snapshot are all this suite drives.
local server = { clients = function() return 0 end, close_streams = function() end, broadcast = function() end }
local terminals = { status = function() return {} end, observe = function() return true end }
local registry = Fleet.new({ prefix = "t" })
local host = Agents.new(terminals, server, "host-a", { registry = registry })
local seq = 0
local function command(fields)
  seq = seq + 1
  local b = { host_id = "host-a", client_id = "tester", command_seq = seq }
  for k, v in pairs(fields) do b[k] = v end
  return host:submit("commands", b)
end
local function row_of(id)
  for _, r in ipairs(host:snapshot().agents) do if r.id == id then return r end end
end

-- 1. registry:set_source with a command handler --------------------------------
local calls = {}
local rows = {
  { id = "ext:1", generation = 3, provider = "custom", name = "far worker", state = "running",
    capabilities = { stop = true, interrupt = true } },
  { id = "ext:2", generation = 1, provider = "custom", name = "watch only", state = "running", capabilities = {} },
}
registry:set_source("fake", function() return rows end, {
  command = function(row, action, payload)
    calls[#calls + 1] = { id = row.id, action = action, payload = payload }
    if action == "interrupt" then return nil, "worker is between steps" end
    return true, "cmd-" .. #calls
  end,
})

local listed = row_of("ext:1")
ck(listed, "the sourced row is in the snapshot")
eq(listed and listed.capabilities.stop, true, "it offers stop, which its row and owner allow")
eq(listed and listed.capabilities.prompt, nil, "and not prompt, which its row does not")
eq(listed and listed.structured, true, "it is marked as controlled through the command route")
eq(row_of("ext:2") and row_of("ext:2").capabilities.stop, nil, "a row with no capabilities offers none")

local out, why = command({ agent_id = "ext:1", generation = 3, action = "stop" })
ck(out and out.accepted, "a stop for a sourced row is accepted: " .. tostring(why and why.status) .. " " .. tostring(why and why.message))
eq(out and out.command_id, "cmd-1", "with the command id the owner gave")
eq(#calls, 1, "the source's handler ran once")
eq(calls[1] and calls[1].action, "stop", "for the stop")
eq(calls[1] and calls[1].id, "ext:1", "on the row it was sent to")

out, why = command({ agent_id = "ext:1", generation = 2, action = "stop" })
eq(why and why.status, 409, "a stale generation is refused")
out, why = command({ agent_id = "ext:1", generation = 3, action = "interrupt" })
eq(why and why.status, 409, "the owner's refusal is a 409")
eq(why and why.message, "worker is between steps", "with the owner's reason")
out, why = command({ agent_id = "ext:1", generation = 3, action = "prompt", text = "hi", input_revision = 0 })
eq(why and why.status, 409, "an action the row does not offer is refused")
out, why = command({ agent_id = "ext:2", generation = 1, action = "stop" })
eq(why and why.status, 409, "a row without the capability is refused")
out, why = command({ agent_id = "ext:404", generation = 1, action = "stop" })
eq(why and why.status, 404, "an id nobody lists is still unknown")
eq(#calls, 2, "refused commands never reached the handler (only the interrupt the owner refused did)")

-- a thread id names a sourced row too
rows[1].thread_id = "th_far"
out, why = command({ agent_id = "thread:th_far", generation = 3, action = "stop" })
ck(out and out.accepted and out.agent_id == "ext:1", "a command by thread id reaches the sourced row")

-- a source with no owner: the server does not run that row
registry:set_source("ownerless", function()
  return { { id = "own:1", generation = 1, provider = "custom", name = "x", state = "running", capabilities = { stop = true } } }
end)
out, why = command({ agent_id = "own:1", generation = 1, action = "stop" })
eq(why and why.status, 403, "a row whose source has no owner is not this server's to command")
registry:set_source("ownerless", nil)

-- a remote host's rows are never commanded through this server
registry:set_source("remote", function()
  return { { id = "remote:1", generation = 1, provider = "custom", name = "r", state = "running",
    fleet_remote = true, capabilities = { stop = true } } }
end, { command = function() error("must not run") end })
out, why = command({ agent_id = "remote:1", generation = 1, action = "stop" })
eq(why and why.status, 404, "a remote row is unknown to this host's command route")
registry:set_source("remote", nil)
registry:set_source("fake", nil)

-- 2. roster.register with command --------------------------------------------
roster.install({}, registry)
local rcalls = {}
roster.register({ name = "fakesrc",
  list = function()
    return { { id = "rs:1", generation = 1, provider = "custom", name = "rs", state = "running",
      capabilities = { stop = true, prompt = true, focus = true }, input_revision = 4 } }
  end,
  command = function(row, action, payload)
    rcalls[#rcalls + 1] = { action = action, text = payload and payload.text }
    return true
  end })
local r = row_of("rs:1")
eq(r and r.capabilities.stop, true, "a registered source's row offers stop")
eq(r and r.capabilities.prompt, true, "and prompt, with an input revision")
out, why = command({ agent_id = "rs:1", generation = 1, action = "prompt", text = "go", input_revision = 3 })
eq(why and why.status, 409, "a prompt against a changed input revision is refused")
out, why = command({ agent_id = "rs:1", generation = 1, action = "prompt", text = "go", input_revision = 4 })
ck(out and out.accepted, "a prompt reaches the registered source")
eq(rcalls[1] and rcalls[1].text, "go", "with its text")
roster.unregister("fakesrc")
-- without a command handler a registered source's rows offer nothing
roster.register({ name = "plainsrc", list = function()
  return { { id = "ps:1", generation = 1, provider = "custom", name = "ps", state = "running", capabilities = { stop = true } } }
end })
eq(row_of("ps:1") and row_of("ps:1").capabilities.stop, nil, "a source with no handler offers no control")
out, why = command({ agent_id = "ps:1", generation = 1, action = "stop" })
eq(why and why.status, 403, "and its rows are not commanded")
roster.unregister("plainsrc")
roster.uninstall(registry)

host:close()
if fails > 0 then io.write(fails, " failure(s)\n"); os.exit(1) end
io.write("fleet_source_commands: ok\n")
