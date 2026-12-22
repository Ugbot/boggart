-- tests/front.lua -- shared TUI/studio front-end engines: @mentions, !bash
-- parsing, permission wrap, help overlay, slash commands. No tty, no model.
local mention = require("mention")
local take = require("take")
local perm = require("perm")
local help = require("tui.help")
local C = require("complete")

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end

-- ---- mentions --------------------------------------------------------------
local text, notes = mention.expand("see @lua/complete.lua please")
check(type(text) == "string" and text:find("complete.lua", 1, true),
  "@lua/complete.lua expands to an attachment")
check(#notes == 1 and notes[1].ok, "mention note marks the file as attached")
check(text:find("--- lua/complete.lua ---", 1, true), "attachment is fenced with the path")

local miss, n2 = mention.expand("see @no_such_file_zzz")
check(miss == "see @no_such_file_zzz", "missing @file leaves the prompt unchanged")
check(#n2 == 1 and not n2[1].ok, "missing @file is reported")

local uniq = mention.resolve("lua/complete.lua")
check(uniq == "lua/complete.lua",
  "resolve of an exact path returns that path (got " .. tostring(uniq) .. ")")

-- ---- mention kinds ---------------------------------------------------------
-- The preceded-by rule: an @ inside a word is not a mention at all.
local mail, n3 = mention.expand("mail user@host.com about it")
check(mail == "mail user@host.com about it", "user@host is not a mention")
check(#n3 == 0, "an email address produces no note")

-- Minimum token length: a lone @x is ignored.
local short, n4 = mention.expand("ping @x now")
check(short == "ping @x now" and #n4 == 0, "single-char token is ignored")

-- Classification.
check(mention.classify("problems") == "problems", "@problems is ambient")
check(mention.classify("code:foo") == "code", "@code: prefix classifies")
check(mention.classify("dir:lua") == "folder", "@dir: aliases folder")
check(mention.classify("lua/") == "folder", "trailing slash is a folder")
check(mention.classify("a.lua") == "file", "dot+alpha is a file")
check(mention.classify("bus_emit") == "symbol", "bare word is a symbol")
check(mention.classify("https://x.dev/y") == "url", "bare https url classifies")

-- @git:ref attaches git show output (the tests run inside the repo).
local gt, n5 = mention.expand("what changed in @git:HEAD ?")
check(#n5 == 1 and n5[1].kind == "git", "@git:HEAD is classified git")
check(n5[1].ok and gt:find("--- git:HEAD ---", 1, true) ~= nil,
  "@git:HEAD attaches the commit")

-- @folder: attaches a listing.
local ft, n6 = mention.expand("look in @folder:lua")
check(#n6 == 1 and n6[1].ok and ft:find("complete.lua", 1, true) ~= nil,
  "@folder:lua attaches a listing")

-- Ambient sources resolve through the registry; unregistered stays a note.
local _, n7 = mention.expand("check @problems")
check(#n7 == 1 and not n7[1].ok, "unregistered @problems is an unresolved note")
mention.sources.problems = function() return "E42: something is wrong" end
local pt, n8 = mention.expand("check @problems")
check(n8[1].ok and pt:find("E42", 1, true) ~= nil, "registered @problems attaches")
mention.sources.problems = nil

-- With no front source, @problems answers from the shared records: the
-- diagnostics a front reported, and failed tool calls in the conversation.
mention.report_problems("/w/a.lua", {
  { line = 4, col = 2, severity = "error", message = "undefined global 'x'" } })
local dt, n9 = mention.expand("fix @problems")
check(n9[1].ok and dt:find("/w/a.lua:5:3: error: undefined global 'x'", 1, true) ~= nil,
  "reported diagnostics attach through @problems (1-based line:col)")
mention.report_problems("/w/a.lua", {})
local _, n10 = mention.expand("fix @problems")
check(not n10[1].ok, "an empty report clears that file's problems")
check(mention.miss_text(n10[1]):find("nothing to attach", 1, true) ~= nil,
  "an empty ambient mention is not called a missing file")

local prior_active = bog.active_session
bog.active_session = function() return { messages = {
  { role = "assistant", content = { { type = "tool_use", id = "t1", name = "edit", input = {} } } },
  { role = "user", content = { { type = "tool_result", tool_use_id = "t1", is_error = true,
    content = "old_string not found in lua/x.lua" } } },
} } end
local et, n11 = mention.expand("why @problems")
bog.active_session = prior_active
check(n11[1].ok and et:find("- edit: old_string not found", 1, true) ~= nil,
  "a failed tool call in the conversation is a problem")

-- A front's own source wins; when it has nothing the shared default answers.
mention.report_problems("/w/b.lua", { { line = 0, col = 0, severity = "warning", message = "w1" } })
mention.sources.problems = function() return nil end
local ft2, n12 = mention.expand("see @problems")
check(n12[1].ok and ft2:find("w1", 1, true) ~= nil, "an empty front source falls back to the default")
mention.sources.problems = nil
mention.report_problems("/w/b.lua", nil)

-- @terminal: nothing run yet is unresolved; !bash output then attaches.
local _, n13 = mention.expand("see @terminal")
check(#n13 == 1 and not n13[1].ok, "@terminal with no !bash run is unresolved")

-- ---- take.parse ------------------------------------------------------------
check(take.parse("").kind == "empty", "blank line is empty")
check(take.parse("  ").kind == "empty", "whitespace is empty")
local bash = take.parse("!echo hi")
check(bash.kind == "bash" and bash.command == "echo hi", "!echo hi is a bash line")
local sl = take.parse("/help")
check(sl.kind == "slash" and sl.line == "/help", "/help is a slash line")
local pr = take.parse("hello")
check(pr.kind == "prompt" and pr.text == "hello", "prose is a prompt")

local prior_headless = perm.state().headless
perm.state().headless = "allow" -- intentional echo fixture, no approval UI
local okb, out = take.run_bash("echo front-ok")
perm.state().headless = prior_headless
check(okb and tostring(out):find("front-ok", 1, true),
  "!bash runs through the bash tool (got " .. tostring(out):sub(1, 60) .. ")")
local tt, n14 = mention.expand("explain @terminal")
check(n14[1].ok and tt:find("$ echo front-ok", 1, true) and tt:find("front-ok\n", 1, true),
  "@terminal attaches the !bash command and its output")
for i = 1, mention.TERMINAL_KEEP + 3 do mention.record_terminal("echo " .. i, tostring(i), true) end
check(#mention.terminal_log == mention.TERMINAL_KEEP, "the terminal record is bounded")
mention.record_terminal("big", string.rep("y", mention.TERMINAL_BYTES + 10), true)
check(#mention.terminal_log[#mention.terminal_log].output < mention.TERMINAL_BYTES + 100,
  "one huge output is cut to its tail")

-- ---- permission wrap -------------------------------------------------------
perm.set_mode("chat")
check(perm.policy_for("write") == "deny", "chat mode denies write")
local ran
local deny = perm.wrap_run(function() ran = true; return "ran" end, perm.state())
local msg = deny("write", { path = "x", content = "y" })
check(type(msg) == "string" and msg:find("permission_error", 1, true),
  "wrap_run in chat returns a permission error")
check(not ran, "wrap_run in chat does not call the tool")

perm.set_mode("auto")
ran = nil
local allow = perm.wrap_run(function() ran = true; return "ran" end, perm.state())
check(allow("write", { path = "x", content = "y" }) == "ran" and ran,
  "wrap_run in auto runs the tool")

perm.set_mode("smart")
local rec
local wrapped = perm.wrap_run(function() return "ran" end, perm.state(), {
  on_ask = function(r) rec = r; r.decision = "approve" end,
})
check(wrapped("write", { path = "x", content = "y" }) == "ran",
  "wrap_run in smart asks then runs when approved immediately")
check(rec and rec.name == "write", "on_ask received the write record")

local rejected
local wrap2 = perm.wrap_run(function() rejected = true; return "ran" end, perm.state(), {
  on_ask = function(r) r.decision = "reject" end,
})
local rmsg = wrap2("bash", { command = "rm -rf /" })
check(type(rmsg) == "string" and rmsg:find("rejected", 1, true) and not rejected,
  "wrap_run reject does not run the tool")

-- A parked ask actually yields, so the scheduler can paint the bar.
perm.set_mode("manual")
local parked
local wrap3 = perm.wrap_run(function() return "ran" end, perm.state(), {
  on_ask = function(r) parked = r end,
})
local co = coroutine.create(function() return wrap3("read", {}) end)
local okc, a = coroutine.resume(co)
check(okc and a == "approve" and parked and parked.decision == nil,
  "wrap_run yields 'approve' until the user decides")
parked.decision = "approve"
okc, a = coroutine.resume(co)
check(okc and a == "ran", "wrap_run resumes and runs after approve")

perm.set_mode("smart") -- leave the shared state as the default

-- turn_opts is the shared REPL/cTUI/studio wiring: chat withholds schemas,
-- and wrap_run is installed unless the caller already set run_tool.
perm.set_mode("chat")
local topts = perm.turn_opts()
check(type(topts.tools) == "function" and #(topts.tools()) == 0,
  "turn_opts in chat withholds tool schemas")
check(type(topts.run_tool) == "function", "turn_opts installs wrap_run")
perm.set_mode("smart")
local topts2 = perm.turn_opts({ tools = function() return { "kept" } end })
check(topts2.tools()[1] == "kept", "turn_opts does not overwrite an explicit tools fn")

-- REPL uses the same take.parse door as the TUI and studio.
local mention_line = take.parse("see @lua/complete.lua please")
check(mention_line.kind == "prompt" and mention_line.notes[1] and mention_line.notes[1].ok,
  "REPL @file lines parse as prompts with an attachment")
check(take.parse("!echo hi").kind == "bash", "REPL !bash is not sent to the model")
check(take.parse("/mode chat").kind == "slash", "REPL /mode is a slash command")

-- sched.drive runs a yielding fn from the main thread.
local sched = require("sched")
local drove = 0
check(sched.drive(function() drove = 1; return 7 end) == 7 and drove == 1,
  "sched.drive on a non-yielding fn returns its result")
local inner
check(coroutine.wrap(function()
    return sched.drive(function() inner = true; return 3 end)
  end)() == 3 and inner,
  "sched.drive inside a coroutine just calls through")

-- ---- help overlay ----------------------------------------------------------
check(help.too_small(10, 10), "a 10-col terminal is too small")
check(help.too_small(80, 4), "a 4-row terminal is too small")
check(not help.too_small(80, 24), "80x24 is usable")
local hr = help.runs(80)
check(#hr >= 8 and hr[1][1].text:find("shortcut", 1, true),
  "? overlay starts with a shortcuts header")

-- ---- slash registry --------------------------------------------------------
check(C.map.clear and C.map.compact and C.map.cost and C.map.copy and C.map.mode,
  "registry has /clear /compact /cost /copy /mode")
check(C.help_text():find("/mode", 1, true), "/help lists /mode")

local buf = {}
local real_write, real_print = io.write, print
io.write = function(...)
  for i = 1, select("#", ...) do buf[#buf + 1] = tostring((select(i, ...))) end
end
print = function(...)
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
  buf[#buf + 1] = table.concat(t, "\t") .. "\n"
end
bog.handle_command("/mode")
bog.handle_command("/mode chat")
bog.handle_command("/mode")
bog.handle_command("/mode smart")
io.write, print = real_write, real_print
local dumped = table.concat(buf)
check(dumped:find("chat", 1, true) and dumped:find("Smart", 1, true),
  "/mode reports and sets the shared permission mode")
check(perm.state().mode == "smart", "/mode smart restored the default")

if fails > 0 then
  io.write(string.format("%d front-end checks failed\n", fails))
  os.exit(1)
end
io.write("front: all checks passed\n")
