-- tests/mcp_code_program.lua -- what a serve shows and keeps of a code-mode
-- program (POST /mcp/code): no more than the approval inbox does, the text
-- with credentials out and cut at 4000 bytes.
--
--   * no frame of GET /events, live or replayed, carries more: the run's own
--     events, its tool:before, tool:authorize and tool:result, and
--     permission:ask when a rule has the program itself approved
--   * nor does anything the serve writes: its database and its log
--   * a program that does not compile is not quoted whole in the error
--   * a tool:authorize handler still reads the whole program: one that refuses
--     what is written past the cut refuses it
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("mcp_code_program")
local ck, eq = F.ck, F.eq

-- built in halves, so that no file of the test's own can be taken for a find
local KEY = "ghp_" .. ("a1B2"):rep(9)
local TAIL = "past" .. "-the-cut-7f3e"
local PAD = "-- padding, so that the end of the program is past the cut\n"

sys.mkdir_p(F.root .. "/bh/lua/events")
F.write(F.root .. "/bh/lua/events/refuse.lua", [[
local events = require("events")
events.on("tool:authorize", function(_, d)
  if d.name == "lua" and type(d.input) == "table" and tostring(d.input.code):find("REFUSE" .. "-ME", 1, true) then
    return { deny = true, reason = "the policy read it" }
  end
end)
]])

local function body()
  F.start_model({ { text = "ok" } })
  F.env = F.env:gsub("BOGGART_HEADLESS_POLICY=deny ", "")
  if not F.start_serve() then return end
  local seen = F.root .. "/events.txt"
  local function follow(file, query)
    os.execute(string.format("curl -s -N --max-time 150 -H %s %s >%s 2>/dev/null </dev/null &",
      F.q("Authorization: Bearer " .. F.token), F.q(F.base .. "/events" .. query), F.q(file)))
  end
  follow(seen, "")
  local id = 0
  local function call(name, args)
    id = id + 1
    local s, b = F.http("POST", "/mcp/code", { jsonrpc = "2.0", id = id, method = "tools/call",
      params = { name = name, arguments = args } }, 60)
    local sc = type(b) == "table" and b.result and b.result.structuredContent
    ck(s == 200 and type(sc) == "table", name .. " answers a run [" .. F.oneline(type(b) == "table" and json.encode(b) or b) .. "]")
    return type(sc) == "table" and sc or {}
  end
  local function ended(run)
    return F.wait_for(function()
      local v = call("wait", { run_id = run.run_id, wait_ms = 5000 })
      return v.status ~= "running" and v or nil
    end) or {}
  end
  -- the frames of one event about the program, decoded
  local function frames(file, name)
    local out = {}
    for payload in ((F.read(file) or "") .. "\n"):gmatch("data: ([^\n]*)\n") do
      local okj, f = pcall(json.decode, payload)
      local d = okj and type(f) == "table" and f.event == name and f.data
      if type(d) == "table" and (d.name == "lua" or d.tool == "lua") then out[#out + 1] = d end
    end
    return out
  end
  -- the stream is up before the run it is to show: it has a whole one, since it
  -- can come up in the middle of a warm-up and have only the end of it
  ck(F.wait_for(function()
    F.http("GET", "/health")
    call("exec", { program = "return 1", intent = "warm up" })
    return (F.read(seen) or ""):find('"event":"run:start".*"event":"run:end"')
  end), "the event stream is up")

  local function clean(file, what)
    local text = F.read(file) or ""
    ck(#text > 0, what .. " was written")
    ck(not text:find(KEY, 1, true), what .. " has no credential from the program")
    ck(not text:find(TAIL, 1, true), what .. " has nothing from past the cut")
  end

  -- a program that runs
  local v = ended(call("exec", { intent = "runs", task_id = "t1",
    program = "local k = '" .. KEY .. "'\n" .. PAD:rep(200) .. "local tail = '" .. TAIL .. "'\nreturn 'ran ' .. #tail" }))
  eq(v.status, "done", "the program runs [" .. F.oneline(json.encode(v)) .. "]")
  eq(v.output, "ran " .. #TAIL, "whole")
  -- one that does not compile: Lua quotes the token it stopped at, here a
  -- string that is most of the program
  v = ended(call("exec", { intent = "does not compile", task_id = "t1",
    program = "local k = '" .. KEY .. (" padding"):rep(1500) .. TAIL .. "\nreturn k" }))
  eq(v.status, "failed", "a program that does not compile fails")
  local why = json.encode(v)
  ck(why:find("unfinished string", 1, true), "saying what is wrong [" .. F.oneline(why) .. "]")
  ck(#why < 2000, "and not quoting the program [" .. #why .. " bytes]")
  -- one a policy refuses for what is past the cut
  local last = call("exec", { intent = "refused", task_id = "t1",
    program = "local k = '" .. KEY .. "'\n" .. PAD:rep(200) .. "-- REFUSE" .. "-ME " .. TAIL .. "\nreturn 'ran'" })
  v = ended(last)
  eq(v.status, "failed", "a policy that reads the program can refuse it")
  ck(json.encode(v):find("the policy read it", 1, true), "and says why [" .. F.oneline(json.encode(v)) .. "]")

  -- every run has ended on the stream: the last one has. By its id, since how
  -- many warm-ups are on it depends on when it came up
  local function all_in(file)
    return F.wait_for(function()
      for payload in ((F.read(file) or "") .. "\n"):gmatch("data: ([^\n]*)\n") do
        local okj, f = pcall(json.decode, payload)
        if okj and type(f) == "table" and f.event == "run:end" and type(f.data) == "table"
          and f.data.run_id == last.run_id then return true end
      end
    end)
  end
  ck(all_in(seen), "the stream has the runs to their end")
  ck(#frames(seen, "tool:authorize") >= 3, "tool:authorize is on the stream")
  local before = frames(seen, "tool:before")
  ck(#before >= 4, "tool:before is on the stream")
  local shown
  for _, d in ipairs(before) do
    local code = type(d.input) == "table" and tostring(d.input.code) or ""
    if code:find("local k = '", 1, true) then shown = code end
  end
  ck(shown and shown:find("[REDACTED", 1, true), "with the program, redacted [" .. F.oneline(shown) .. "]")
  ck(shown and #shown > 3000 and #shown <= 4010, "and cut [" .. #(shown or "") .. " bytes]")
  clean(seen, "GET /events")
  local again = F.root .. "/replayed.txt"
  follow(again, "?topics=tool:*,run:*&last_event_id=0-0")
  ck(all_in(again) and #frames(again, "tool:before") >= 4, "a client that comes late is sent them again")
  clean(again, "the replay")
  F.stop_serve()

  -- a rule that has every program approved: the ask is announced and listed
  F.write(F.root .. "/bh/lua/permissions.lua", 'return { lua = "ask" }\n')
  F.write(F.out, "")
  if not F.start_serve() then return end
  local asks = F.root .. "/asks.txt"
  follow(asks, "")
  F.wait_for(function()
    F.http("GET", "/health")
    local r = call("exec", { program = "return 1", intent = "warm up", wait_ms = 0 })
    call("cancel", { run_id = r.run_id })
    return (F.read(asks) or ""):find("run:end", 1, true)
  end)
  local run = call("exec", { intent = "asked", task_id = "t2", wait_ms = 30000,
    program = "local k = '" .. KEY .. "'\n" .. PAD:rep(200) .. "local tail = '" .. TAIL .. "'\nreturn 'ran ' .. #tail" })
  local ask = type(run.approvals) == "table" and run.approvals[1] or {}
  eq(ask.tool, "lua", "the program itself waits for a person [" .. F.oneline(json.encode(run)) .. "]")
  local _, list = F.http("GET", "/approvals")
  ck(not json.encode(list):find(KEY, 1, true), "the inbox shows it redacted")
  F.wait_for(function() return #frames(asks, "permission:ask") > 0 end)
  ck(#frames(asks, "permission:ask") > 0, "permission:ask is on the stream")
  eq((F.http("POST", "/approvals/" .. tostring(ask.id), { decision = "allow" })), 200, "a person allows it")
  v = ended(run)
  eq(v.output, "ran " .. #TAIL, "and it runs, whole [" .. F.oneline(json.encode(v)) .. "]")
  clean(asks, "GET /events with the ask")
  F.stop_serve()

  -- what is left on the disk: the database (with its journal) and the log.
  -- LC_ALL=C: in a UTF-8 locale a BSD grep passes over a database without a word
  local function kept(text)
    return F.oneline(F.sh("LC_ALL=C grep -rlaF -e " .. F.q(text) .. " " .. F.q(F.root .. "/bh") .. " " .. F.q(F.out)))
  end
  ck(kept("invocation.start") ~= "", "the evidence is where this looks")
  eq(kept(KEY), "", "the credential is in no file the serve wrote")
  eq(kept(TAIL), "", "nor the program's end")
  -- the calls are still on record
  local rows = F.eval([[
    local n = 0
    for _, r in ipairs(bog.db:query("SELECT args_json FROM invocation_log WHERE name='lua'") or {}) do
      if tostring(r.args_json):find("REDACTED", 1, true) then n = n + 1 end
    end
    io.write("ROWS=", n, "\n")]])
  ck((tonumber(rows:match("ROWS=(%d+)")) or 0) >= 4, "the invocation log has the programs as shown [" .. F.oneline(rows) .. "]")
end

F.finish(xpcall(body, debug.traceback))
