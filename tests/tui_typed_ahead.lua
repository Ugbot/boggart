-- tui_typed_ahead.lua -- what is typed in the full-screen chat while a turn runs.
-- A command is for the program: it used to go to the model as words, and now
-- waits for the turn to end. A message that came after the turn's last request
-- lay unread until the next one was typed; it now gets a turn of its own.
-- Drives the real `boggart --tui` in a terminal against the stand-in Messages API.
local uv = require("uv")
if package.config:sub(1, 1) == "\\" then os.exit(77) end
if not os.execute("command -v python3 >/dev/null 2>&1") then
  io.write("tui_typed_ahead: skipped (needs python3)\n"); os.exit(77)
end
local terminal, json, proc = require("terminal"), require("json"), require("proc")
local SG = dofile("tests/scratch_guard.lua")("ahead")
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
  f:write(json.encode({ { wait_file = release, text = "FIRST" }, { text = "SECOND" }, { hang = true } })); f:close()
  server = proc.start("exec python3 tests/fixtures/http/messages_server.py " .. q(root .. "/requests")
    .. " 200 " .. q(root .. "/script.json"), 220)
  SG.track(server.pid)
  local port = await(function() return server:result().out:match("(%d+)") end, "the stand-in API names its port")
  local function requests()
    local out, file = {}, io.open(root .. "/requests")
    for line in file and file:lines() or function() end do out[#out + 1] = line end
    if file then file:close() end
    return out
  end
  assert(uv.fs_mkdir(root .. "/home", 448))
  child = assert(terminal.open{ cmd = uv.exepath(), args = { "--tui", "--model", "stand-in" },
    cwd = root .. "/home", cols = 100, rows = 40, history = 0,
    env = { "HOME=" .. root .. "/home", "BOGGART_HOME=" .. root .. "/home/.boggart", "ANTHROPIC_API_KEY=x",
      "ANTHROPIC_BASE_URL=http://127.0.0.1:" .. port, "BOGGART_BASE_URL=" } })
  await(function() return on_screen("stand-in") end, "the chat is up")

  -- while the only request of the turn is held: a command, and a message
  child:write("hello\r")
  await(function() return #requests() == 1 end, "the turn's request is out")
  child:write("/find\r")
  await(function() return on_screen("/find  runs when this turn ends") end, "the command says that it waits")
  child:write("and another thing\r")
  await(function() return on_screen("and another thing") end, "the message is on the screen")
  assert(not on_screen("usage: /find"), "the command has not run yet")
  assert(io.open(release, "w")):close()
  await(function() return on_screen("SECOND") end, "a message that came after the last request is answered in a turn of its own")
  await(function() return on_screen("usage: /find") end, "and the command runs once the turns are over")
  assert(on_screen("FIRST") < on_screen("SECOND") and on_screen("SECOND") < on_screen("usage: /find"), "in that order")
  local sent = requests()
  assert(#sent == 2, "two requests, not " .. #sent)
  assert(sent[2]:find("and another thing", 1, true), "the second has the message")
  for i, r in ipairs(sent) do
    assert(not json.encode(json.decode(r).messages):find("/find", 1, true), "request " .. i .. " does not have the command")
  end
  local shown = 0
  for _, line in ipairs(rows()) do if line:find("and another thing", 1, true) then shown = shown + 1 end end
  assert(shown == 1, "the message is shown once, not " .. shown .. " times")

  -- a turn that is interrupted does not go on to what was typed for after it
  child:write("again\r")
  await(function() return #requests() == 3 end, "another turn")
  child:write("/find x\r")
  await(function() return on_screen("/find x  runs when this turn ends") end, "its command waits")
  child:write("\27")
  await(function() return on_screen("not run: /find x") end, "an interrupted turn says what it did not run")
end, debug.traceback)
if child then child:close() end
if server and not server.done then server:kill("sigterm"); server:wait() end
for _, p in ipairs(SG.finish()) do ok, why = false, tostring(why) .. "\nleft behind: " .. p end
if not ok then io.stderr:write(tostring(why), "\n"); os.exit(1) end
io.write("tui_typed_ahead: ok\n")
os.exit(0)
