-- mcp_tool_result.lua -- typed MCP tool results (BBONE-127).
--
--   parse      "Tool error: [kind] message" -> { ok=false, kind, message, status };
--              an untagged error is a runtime_error; success decodes JSON
--   success    tools/call over `boggart mcp` keeps the text the model reads and
--              adds structuredContent: the tool's JSON object, an array under
--              result, plain text under text
--   failure    a "Tool error:" string, a raise and an agent tool's refusal come
--              back isError=true with structuredContent {kind, message, status,
--              data={tool}}; the content text still starts "Tool error:"
--   dispatch   the JSON-RPC reply carries the same structuredContent
local json = require("json")
local TR = require("toolresult")
local S = require("mcpserve")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- parse ------------------------------------------------------------------
do
  local r = TR.parse("Tool error: [validation_error] read requires 'path'")
  eq(r.ok, false, "parse: an error")
  eq(r.kind, "validation_error", "parse: kind from the tag")
  eq(r.message, "read requires 'path'", "parse: message without the tag")
  eq(r.status, 400, "parse: validation is 400")
  r = TR.parse("Tool error: spawn requires 'task'")
  eq(r.kind, "runtime_error", "parse: untagged is runtime_error")
  eq(r.message, "spawn requires 'task'", "parse: untagged message")
  eq(r.status, 500, "parse: runtime is 500")
  eq(TR.parse("Tool error: [permission_error] no").status, 403, "parse: permission is 403")
  eq(TR.parse("Tool error: [timeout] slow").status, 504, "parse: timeout is 504")
  eq(TR.parse("Tool error: [weird_kind] x").status, 500, "parse: an unknown kind is 500")
  r = TR.parse('{"a":1}')
  ok(r.ok and r.value and r.value.a == 1, "parse: success decodes a JSON object")
  r = TR.parse("hello {not json")
  ok(r.ok and r.value == nil, "parse: plain text has no value")
  eq(TR.error_text("timeout", "x"), "Tool error: [timeout] x", "error_text is parse's inverse")
  eq(TR.kind_for(404), "not_found", "kind_for 404")
  eq(TR.kind_for("stale_request"), "conflict", "kind_for a serve code")
end

-- call_tool through the registry -----------------------------------------
local function reg(name, fn)
  bog.tools.register(name, { description = name, effect = "pure",
    input_schema = { type = "object", properties = {} }, run = fn })
end
reg("t_json", function() return '{"n":3,"items":["a","b"]}' end)
reg("t_array", function() return '[1,2]' end)
reg("t_text", function() return "just text" end)
reg("t_typed", function() return "Tool error: [validation_error] needs 'x'" end)
reg("t_raise", function() error("kaboom", 0) end)

local ctx = S.context({ allow = { "t_json,t_array,t_text,t_typed,t_raise" }, config_allow = false,
                        transport = "http",
                        agent = { TOOLS = { {
                          name = "boggart_fake", description = "fake", input_schema = { type = "object" },
                          run = function() return { content = { { type = "text",
                            text = "Tool error: [not_found] no session 9" } }, isError = true } end,
                        } } } })
ctx.allow.boggart_fake = true

local function call(name)
  local res, err = S.call_tool(ctx, name, {})
  ok(res ~= nil, name .. ": a result (" .. tostring(err and err.message) .. ")")
  return res or {}
end
local function text_of(res) return res.content and res.content[1] and res.content[1].text end

local r = call("t_json")
eq(r.isError, false, "json: not an error")
eq(text_of(r), '{"n":3,"items":["a","b"]}', "json: the text is unchanged")
ok(type(r.structuredContent) == "table" and r.structuredContent.n == 3
   and r.structuredContent.items[2] == "b", "json: structuredContent is the object")

r = call("t_array")
ok(type(r.structuredContent) == "table" and type(r.structuredContent.result) == "table"
   and r.structuredContent.result[2] == 2, "array: carried under result")

r = call("t_text")
eq(r.isError, false, "text: not an error")
eq(r.structuredContent and r.structuredContent.text, "just text", "text: under text")

r = call("t_typed")
eq(r.isError, true, "typed: isError")
eq(text_of(r), "Tool error: [validation_error] needs 'x'", "typed: wire text unchanged")
local sc = r.structuredContent or {}
eq(sc.kind, "validation_error", "typed: kind")
eq(sc.message, "needs 'x'", "typed: message")
eq(sc.status, 400, "typed: status")
eq(type(sc.data) == "table" and sc.data.tool, "t_typed", "typed: data names the tool")

r = call("t_raise")
eq(r.isError, true, "raise: isError")
ok((text_of(r) or ""):find("^Tool error:") and (text_of(r) or ""):find("kaboom", 1, true),
   "raise: text is a Tool error naming the failure [" .. tostring(text_of(r)) .. "]")
eq((r.structuredContent or {}).kind, "runtime_error", "raise: runtime_error")
eq((r.structuredContent or {}).status, 500, "raise: 500")

r = call("boggart_fake")
eq(r.isError, true, "agent tool: isError")
eq((r.structuredContent or {}).kind, "not_found", "agent tool: kind from its text")
eq((r.structuredContent or {}).status, 404, "agent tool: 404")

-- the agent tools' own refusals are typed
do
  local ag = require("mcpagent")
  local trans
  for _, t in ipairs(ag.TOOLS) do if t.name == "boggart_transcript" then trans = t end end
  local res = trans and trans.run({}, { ctx = {} })
  ok(res and res.isError == true, "boggart_transcript with no id is an error")
  eq(res and res.structuredContent and res.structuredContent.kind, "validation_error",
     "boggart_transcript: validation_error")
  ok(res and text_of(res):find("^Tool error: %[validation_error%]"), "boggart_transcript: typed text")
end

-- dispatch: the JSON-RPC reply round-trips the structured error
do
  local reply = S.dispatch({ jsonrpc = "2.0", id = 7, method = "tools/call",
    params = { name = "t_typed", arguments = {} } }, ctx)
  local back = json.decode(json.encode(reply))
  local res = back.result or {}
  eq(res.isError, true, "dispatch: isError")
  eq(res.structuredContent and res.structuredContent.kind, "validation_error", "dispatch: kind survives JSON")
  eq(res.structuredContent and res.structuredContent.status, 400, "dispatch: status survives JSON")
end

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
