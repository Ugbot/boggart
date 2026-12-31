-- goal_station: a goal split between agents, with LLM Station absent, there,
-- down, and failing. Station is optional: the same goal is met in every case,
-- in bounded time, and an agent that asks a Station that cannot answer is told
-- so and goes on (BSWARM-17).
--
-- Station here is a stand-in for `llm-station mcp`, named by
-- BOGGART_LLM_STATION, with one tool. The model is the stand-in too: each agent
-- first looks something up in Station and then writes its file.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("goal_station")
local ck, eq = F.ck, F.eq
F.model_life = 700

-- MODE is there, down (it ends at once), dies (when its tool is called) or
-- refuses (the call is answered with an error)
local STATION = [[
#!/usr/bin/env python3
import json, os, sys
MODE = "%s"
with open("%s", "a") as f:
    f.write(" ".join(sys.argv[1:2]) + "\n")
if sys.argv[1:2] != ["mcp"] or MODE == "down":
    sys.exit(1)
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m:
        continue
    out = {"jsonrpc": "2.0", "id": m["id"]}
    if m["method"] == "initialize":
        out["result"] = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}},
                         "serverInfo": {"name": "llm-station", "version": "1"}}
    elif m["method"] == "tools/list":
        out["result"] = {"tools": [{"name": "where_is", "description": "Where a symbol is defined.",
                                    "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}}}]}
    elif m["method"] == "tools/call" and MODE == "dies":
        os._exit(1)
    elif m["method"] == "tools/call" and MODE == "refuses":
        out["error"] = {"code": -32000, "message": "the index is not ready"}
    elif m["method"] == "tools/call":
        out["result"] = {"content": [{"type": "text", "text": "STATION-SAYS a.txt:1"}]}
    else:
        out["error"] = {"code": -32601, "message": "no such method"}
    print(json.dumps(out), flush=True)
]]

local TOOL = "mcp__llm-station__where_is"
local yes = { text = json.encode({ accept = true, summary = "as asked", findings = json.array }) }
local function agent(file)
  local out = {}
  for i = 1, 5 do   -- once for each case below
    out[#out + 1] = { tool_use = { id = "toolu_s" .. i .. file, name = TOOL, input = { name = "one" } } }
    out[#out + 1] = { tool_use = { id = "toolu_w" .. i .. file, name = "write", input = { path = file .. ".txt", content = file .. "\n" } } }
    out[#out + 1] = { text = file .. " done" }
  end
  return out
end

F.finish(xpcall(function()
  F.start_model({ routes = {
    { match = "Review one task's work", replies = { yes }, ["repeat"] = true },
    { match = "- task-2: ", replies = agent("one") },
    { match = "- task-1: ", replies = agent("two") },
  } })
  F.write(F.root .. "/typed", "/mode auto\n/goal split two files; write one.txt; write two.txt; "
    .. "verify test -f one.txt && test -f two.txt\n/exit\n")

  -- what the model was told its call to Station came to, in the requests of one case
  local seen = 0
  local function answers()
    local n, out, offered = 0, {}, false
    for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
      n = n + 1
      if n > seen then
        local okj, r = pcall(json.decode, l)
        for _, t in ipairs(okj and type(r.tools) == "table" and r.tools or {}) do offered = offered or t.name == TOOL end
        for _, m in ipairs(okj and type(r.messages) == "table" and r.messages or {}) do
          for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
            if b.type == "tool_result" and tostring(b.tool_use_id):find("^toolu_s") then
              local c = b.content
              out[b.tool_use_id] = type(c) == "table" and c[1] and c[1].text or tostring(c)
            end
          end
        end
      end
    end
    seen = n
    local list = {}
    for _, text in pairs(out) do list[#list + 1] = text end
    return list, offered
  end

  local cases = {
    { mode = "absent" },
    { mode = "there", says = "STATION-SAYS a.txt:1", starts = 1, offered = true },
    { mode = "down", starts = 1 },
    { mode = "dies", starts = 1, offered = true },
    { mode = "refuses", says = "the index is not ready", starts = 1, offered = true },
  }
  if sys.stat("/opt/homebrew/bin/llm-station") or sys.stat("/usr/local/bin/llm-station") then
    io.write("goal_station: Station is installed for the whole machine, so there is no case without it\n")
    table.remove(cases, 1)
  end
  for _, c in ipairs(cases) do
    local bin, log = F.root .. "/llm-station-" .. c.mode, F.root .. "/started-" .. c.mode
    if c.mode ~= "absent" then
      F.write(bin, (STATION:format(c.mode, log)))
      F.sh("chmod 755 " .. F.q(bin))
    end
    -- a Station of the machine's own must not be found where there is to be none
    local path = os.getenv("PATH")
    if c.mode == "absent" then
      path = F.sh("dirname \"$(command -v git)\"; dirname \"$(command -v python3)\""):gsub("%s+", ":") .. "/usr/bin:/bin"
    end
    local t0 = os.time()
    local said, code = F.shc(string.format("cd %s && %s PATH=" .. F.q(path) .. " BOGGART_STATION_FORCE_MCP=1 BOGGART_LLM_STATION=%s %s --model claude-test-local <%s",
      F.q(F.repo), F.env, F.q(bin), F.q(F.bin), F.q(F.root .. "/typed")))
    local took = os.time() - t0
    eq(code, 0, c.mode .. ": Boggart ends well")
    ck(said:find("goal t_%w+  met") and said:find("merged 2 of 2 on branch", 1, true),
      c.mode .. ": the goal is met: " .. F.oneline(said:sub(-1200)))
    ck(took < 200, c.mode .. ": in bounded time (" .. took .. " s)")
    local _, starts = (F.read(log) or ""):gsub("mcp\n", "")
    if c.starts then ck(starts >= c.starts, c.mode .. ": Station was tried") else eq(starts, 0, c.mode .. ": there was none to start") end
    local got, offered = answers()
    eq(#got, 2, c.mode .. ": both agents were told what came of asking Station")
    eq(offered, c.offered == true, c.mode .. ": and were offered it only where it answered")
    for _, text in ipairs(got) do
      if c.says then ck(text:find(c.says, 1, true), c.mode .. ": the answer is Station's: " .. F.oneline(text))
      else ck(text:find("error", 1, true), c.mode .. ": it is an error they can go on from: " .. F.oneline(text)) end
    end
  end
end, debug.traceback))
