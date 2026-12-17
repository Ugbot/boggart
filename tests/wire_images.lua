-- wire_images.lua -- images on the wire (BBENCH-29 #6116, #6117), in process:
--
--   * read of tests/fixtures/x.png returns the image: the tool result in the
--     transcript is a text block plus an Anthropic image block;
--   * a 6 MB image is refused (too_large) before it is read;
--   * /image and a prompt naming a stored image put the image block on the
--     user message; a marker naming bytes nobody stored resolves to nothing;
--   * the same transcript serialises for the anthropic wire (image blocks as
--     they are), openai (image_url parts; a tool's image follows the tool
--     message as a user message) and responses (input_image), and a provider
--     without images (a DeepSeek model, route.images = false) gets a text
--     placeholder while the transcript keeps the image.
local json = require("json")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_wimg"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local I = require("images")
local B64 = require("b64")
local api = bog.api

-- ---- base64 ----
for _, s in ipairs({ "", "f", "fo", "foo", "foob", "fooba", "foobar", "\0\255\1\254" }) do
  eq(B64.decode(B64.encode(s)), s, "base64 round trip of " .. #s .. " bytes")
end
eq(B64.encode("foobar"), "Zm9vYmFy", "base64 of foobar")
eq(B64.encode("fo"), "Zm8=", "base64 padding")
ok(B64.decode("a$==") == nil, "bad base64 is refused")

local f = assert(io.open("tests/fixtures/x.png", "rb")); local png = f:read("a"); f:close()
eq(I.media_type(png), "image/png", "the fixture is a png")

-- ---- read returns an image block (#6117) ----
local out = bog.tools.run("read", { path = "tests/fixtures/x.png" })
ok(type(out) == "string" and out:find("[image sha256=", 1, true) ~= nil, "read names the stored image: " .. tostring(out))
local content = I.resolve_result(out)
ok(type(content) == "table", "the tool result resolves to blocks")
eq(content[1] and content[1].type, "text", "a text block first")
eq(content[2] and content[2].type, "image", "then the image block")
eq(content[2] and content[2].source.media_type, "image/png", "its media type")
eq(content[2] and B64.decode(content[2].source.data), png, "its bytes are the file's")

-- the read tool itself (these files are outside the workspace, which the
-- permission gate would ask about)
local read = bog.tools.registry.read.run
-- 6 MB: refused before it is read
local big = bog.userdir .. "/big.png"
local bf = assert(io.open(big, "wb")); bf:write("\137PNG\r\n\26\n", string.rep("\0", 6 * 1024 * 1024)); bf:close()
local r6 = read({ path = big })
ok(type(r6) == "string" and r6:find("^Tool error:") ~= nil and r6:find("5 MB", 1, true) ~= nil,
  "a 6 MB image is refused: " .. tostring(r6):sub(1, 200))
-- a text file named .png reads as text
local fake = bog.userdir .. "/notreally.png"
local ff = assert(io.open(fake, "w")); ff:write("just text\n"); ff:close()
local rt = read({ path = fake })
ok(type(rt) == "string" and rt:find("just text", 1, true) ~= nil, "a text file named .png reads as text")

-- a marker naming bytes nobody stored is plain text
local bogus = I.resolve("[image sha256=" .. string.rep("ab", 32) .. " image/png 10 bytes]")
eq(type(bogus), "string", "an unknown sha resolves to nothing")

-- ---- a whole turn: the read's image reaches the next request ----
local sent = {}
local step = 0
local function mock(body, sink)
  step = step + 1
  sent[#sent + 1] = body
  if step == 1 then
    return { role = "assistant", content = { { type = "tool_use", id = "toolu_r", name = "read",
      input = { path = "tests/fixtures/x.png" } } } }, "tool_use"
  end
  if sink then sink("a red pixel") end
  return { role = "assistant", content = { { type = "text", text = "a red pixel" } } }, "end_turn"
end
local sess = { id = 9, model = "claude-test", messages = {}, max_tokens = 100, context_limit = 200000 }
-- /image: the user message carries the image too
local h = bog.handle_command("/image tests/fixtures/x.png what is this")
ok(type(h) == "table" and type(h.run) == "string" and h.run:find("what is this", 1, true) ~= nil, "/image runs a prompt")
api.run_on(sess, h.run, nil, { stream = mock, run_tool = bog.tools.run,
  system = function() return "" end, tools = function() return {} end })
eq(step, 2, "two model calls")
local user = sess.messages[1]
ok(type(user.content) == "table" and user.content[2] and user.content[2].type == "image",
  "the /image prompt's user message holds the image block")
local tr
for _, b in ipairs(type(sess.messages[3]) == "table" and sess.messages[3].content or {}) do
  if b.type == "tool_result" then tr = b end
end
ok(tr and type(tr.content) == "table" and tr.content[2] and tr.content[2].type == "image",
  "the read's tool_result holds the image block")
local second = sent[2]
local saw = false
for _, m in ipairs(second and second.messages or {}) do
  for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
    if b.type == "tool_result" and type(b.content) == "table" then
      for _, x in ipairs(b.content) do if x.type == "image" then saw = true end end
    end
  end
end
ok(saw, "the second request carries the image in its tool_result")

-- ---- serialisation per wire (#6116) ----
local body = { model = "claude-test", max_tokens = 100, stream = true, messages = sess.messages }
local A = api._body_for_wire("anthropic", body)
local enc = json.encode(A)
ok(enc:find('"type":"image"', 1, true) ~= nil and enc:find('"media_type":"image/png"', 1, true) ~= nil,
  "anthropic: image blocks as they are")

local O = api._body_for_wire("openai", body)
local o_user, o_tool_img, o_tool
for _, m in ipairs(O.messages) do
  if m.role == "tool" then o_tool = m end
  if m.role == "user" and type(m.content) == "table" then
    for _, p in ipairs(m.content) do
      if p.type == "image_url" and tostring(p.image_url.url):find("^data:image/png;base64,") then
        if o_tool then o_tool_img = m else o_user = m end
      end
    end
  end
end
ok(o_user ~= nil, "openai: the user's image is an image_url part")
ok(o_user and o_user.content[1].type == "text" and o_user.content[1].text:find("what is this", 1, true),
  "openai: with the prompt text first")
ok(o_tool and type(o_tool.content) == "string", "openai: the tool message stays text")
ok(o_tool_img ~= nil, "openai: the tool's image follows as a user message")

local R = api._body_for_wire("responses", body)
local r_user, r_tool_img, after_output = nil, nil, false
for _, it in ipairs(R.input) do
  if it.type == "function_call_output" then after_output = true end
  if it.role == "user" and type(it.content) == "table" then
    for _, p in ipairs(it.content) do
      if p.type == "input_image" and tostring(p.image_url):find("^data:image/png;base64,") then
        if after_output then r_tool_img = it else r_user = it end
      end
    end
  end
end
ok(r_user ~= nil and r_user.content[1].type == "input_text", "responses: the user's image is input_image after input_text")
ok(r_tool_img ~= nil, "responses: the tool's image follows its output")

-- no images: a placeholder, and the transcript keeps the image
local D = api._body_for_wire("anthropic", { model = "deepseek-chat", max_tokens = 10, messages = sess.messages })
local denc = json.encode(D)
ok(denc:find('"type":"image"', 1, true) == nil, "deepseek: no image block sent")
ok(denc:find("this model does not take images", 1, true) ~= nil, "deepseek: a placeholder instead")
local P = api._body_for_wire("openai", body, { images = false })
local penc = json.encode(P)
ok(penc:find("image_url", 1, true) == nil and penc:find("does not take images", 1, true) ~= nil,
  "route.images = false: a placeholder on the openai wire")
ok(sess.messages[1].content[2].type == "image", "the transcript still holds the image")

io.write(string.format("wire_images: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
