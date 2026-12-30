-- tui_retry_notice.lua -- a request that is retried says so in the activity
-- strip of the full-screen chat. The turn runs on a worker thread, whose own
-- bog.log wrote the notice straight to the terminal: it landed wherever the
-- cursor stood and stayed there over the frame.
-- Drives the real `boggart --tui` in a terminal against the stand-in Messages
-- API, which refuses the first request and answers the second.
local uv = require("uv")
if package.config:sub(1, 1) == "\\" then os.exit(77) end
if not os.execute("command -v python3 >/dev/null 2>&1") then
  io.write("tui_retry_notice: skipped (needs python3)\n"); os.exit(77)
end
local terminal, json, proc = require("terminal"), require("json"), require("proc")
local SG = dofile("tests/scratch_guard.lua")("retry")
local root = SG.root
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local child, server

local function rows()
  local out = {}
  if not child then return out end
  local _, n = child:geometry()
  for y = 1, n do
    local line = {}
    for _, c in ipairs(child:row(y).cells) do if c.width > 0 then line[#line + 1] = c.text end end
    out[y] = (table.concat(line):gsub("%s+$", ""))
  end
  return out
end
local function on_screen(text)
  for y, line in ipairs(rows()) do if line:find(text, 1, true) then return y, line end end
end
local function await(check, label)
  local deadline = uv.hrtime() + 60e9
  repeat
    uv.run("nowait")
    local v = check()
    if v then return v end
    uv.sleep(10)
  until uv.hrtime() > deadline
  error(label .. "\n" .. table.concat(rows(), "\n"), 0)
end

local ok, why = xpcall(function()
  local release = root .. "/answer"
  local f = assert(io.open(root .. "/script.json", "w"))
  f:write(json.encode({ { status = 503, message = "busy" }, { wait_file = release, text = "ANSWERED" } })); f:close()
  server = proc.start("exec python3 tests/fixtures/http/messages_server.py " .. q(root .. "/requests")
    .. " 200 " .. q(root .. "/script.json"), 220)
  SG.track(server.pid)
  local port = await(function() return server:result().out:match("(%d+)") end, "the stand-in API names its port")
  assert(uv.fs_mkdir(root .. "/home", 448))
  child = assert(terminal.open{ cmd = uv.exepath(), args = { "--tui", "--model", "stand-in" },
    cwd = root .. "/home", cols = 100, rows = 30, history = 0,
    env = { "HOME=" .. root .. "/home", "BOGGART_HOME=" .. root .. "/home/.boggart", "ANTHROPIC_API_KEY=x",
      "ANTHROPIC_BASE_URL=http://127.0.0.1:" .. port, "BOGGART_BASE_URL=" } })
  await(function() return on_screen("stand-in") end, "the chat is up")
  child:write("hello\r")

  -- while the second request is held, the notice is the strip's own line
  await(function() return on_screen("retrying in") end, "the retry is shown")
  local y = await(function()
    local at, text = on_screen("retrying in")
    return at and text:sub(1, #"\u{00B7} ") == "\u{00B7} " and at
  end, "the notice starts its own line")
  local line = rows()[y]
  assert(line:find("(1/3)", 1, true), "it says which retry it is: " .. line)
  assert(rows()[y - 1]:find("activity", 1, true), "it is in the activity strip:\n" .. table.concat(rows(), "\n"))
  assert(io.open(release, "w")):close()

  await(function() return on_screen("ANSWERED") and not on_screen("coordinator") end, "the answer arrives and the turn ends")
  local seen = 0
  for at, text in ipairs(rows()) do
    if text:find("retrying", 1, true) then
      seen = seen + 1
      assert(rows()[at - 1]:find("activity", 1, true), "nothing of it is left elsewhere: " .. text)
    end
  end
  assert(seen <= 1, "and it is there once")
end, debug.traceback)
if child then child:close() end
if server and not server.done then server:kill("sigterm"); server:wait() end
for _, p in ipairs(SG.finish()) do ok, why = false, tostring(why) .. "\nleft behind: " .. p end
if not ok then io.stderr:write(tostring(why), "\n"); os.exit(1) end
io.write("tui_retry_notice: ok\n")
os.exit(0)
