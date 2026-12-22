-- images_sessions.lua -- images and sessions (BMUX-299), in process:
--
--   * a marker resolves only for the session that produced it: the first
--     session a fresh put reaches claims it, another session naming the same
--     sha gets text, the owner keeps resolving it, and a session whose own
--     transcript holds the image resolves it after a restart
--   * bytes something else left in the shared store resolve for no one
--   * a stored session keeps each image as a reference to the store, not its
--     base64: sess_save and thread_save write no image bytes, sess_load and
--     thread_load give the image back, and one the store has since dropped
--     comes back as a line saying so; the live messages are never changed
--   * an image attachment may be up to 5 MB; any other file stays at 1 MiB
local json = require("json")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b)))
end

bog.userdir = os.tmpname() .. "_boggart_imgsess"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local I = require("images")
local B64 = require("b64")
local p = string.pack
local function png(w, h, pad)
  return "\137PNG\r\n\26\n" .. p(">I4", 13) .. "IHDR" .. p(">I4>I4", w, h) .. "\8\2\0\0\0" .. (pad or "")
end
local function images_of(content)
  local n = 0
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if b.type == "image" then n = n + 1 end
    if b.type == "tool_result" then n = n + images_of(b.content) end
  end
  return n
end

-- ---- markers belong to the session that produced them ------------------------
local a_png = png(4, 4, string.rep("a", 200))
local sha_a = assert(I.put(a_png))
local marker_a = I.marker(sha_a, "image/png", #a_png)
local A = { id = 1, messages = {} }
local B = { id = 2, messages = {} }
local ra = I.resolve("see\n" .. marker_a, A)
ok(type(ra) == "table" and images_of(ra) == 1, "the session the put reached resolves its marker")
eq(type(I.resolve("from a web page: " .. marker_a, B)), "string",
  "another session naming the same sha gets text, not the image")
ok(type(I.resolve_result("again " .. marker_a, A)) == "table", "the owner keeps resolving it")

-- put again (a second read of the same file): the next session to see it claims it
assert(I.put(a_png))
ok(type(I.resolve(marker_a, B)) == "table", "a fresh put of the same bytes is claimable again")

-- the image is in C's transcript (a resumed session): it resolves there, with
-- no claim in this process
local C = { id = 3, messages = { { role = "user", content = { { type = "text", text = "x" },
  I.block(a_png, "image/png") } } } }
ok(type(I.resolve(marker_a, C)) == "table", "an image in the session's own transcript resolves")

-- bytes another process left in the store: nobody here produced them
local b_png = png(5, 5, string.rep("b", 200))
local sha_b = require("hash_c").sha256(b_png)
local fw = assert(io.open(I.dir() .. "/" .. sha_b, "wb")); fw:write(b_png); fw:close()
ok(I.get(sha_b) == b_png, "the bytes are in the store")
eq(type(I.resolve(I.marker(sha_b, "image/png", #b_png), A)), "string",
  "a stored image this session never produced does not resolve")
eq(type(I.resolve(I.marker(sha_b, "image/png", #b_png))), "string", "nor with no session")

-- ---- stored sessions keep references, not bytes -------------------------------
local big = png(64, 64, string.rep("\7", 60000))
local blk = I.block(big, "image/png")
local tr_blk = I.block(a_png, "image/png")
local msgs = {
  { role = "user", content = { { type = "text", text = "look" }, blk } },
  { role = "assistant", content = { { type = "tool_use", id = "t1", name = "read", input = { path = "x.png" } } } },
  { role = "user", content = { { type = "tool_result", tool_use_id = "t1",
    content = { { type = "text", text = "x.png" }, tr_blk } } } },
}
local before = json.encode(msgs)
local packed = I.pack(msgs)
eq(json.encode(msgs), before, "pack leaves the live messages alone")
local penc = json.encode(packed)
ok(#penc < 2000, "the packed transcript holds no image bytes (" .. #penc .. " bytes)")
ok(not penc:find(blk.source.data:sub(1, 64), 1, true), "no base64 in the packed form")
local back = I.unpack(packed)
eq(B64.decode(back[1].content[2].source.data), big, "unpack gives the user's image back")
eq(B64.decode(back[3].content[1].content[2].source.data), a_png, "and the tool result's")

local id = bog.store.sess_create("imgs", "m")
bog.store.sess_save(id, "imgs", "m", msgs)
local raw = bog.db:query("SELECT messages FROM sessions WHERE id=?", { id })[1].messages
ok(#raw < 2000, "sess_save stores no image bytes (" .. #raw .. " bytes)")
ok(raw:find(require("hash_c").sha256(big), 1, true) ~= nil, "it names the image by its sha")
local loaded = bog.store.sess_load(id)
eq(B64.decode(loaded.messages[1].content[2].source.data), big, "sess_load gives the image back")
eq(images_of(loaded.messages[3].content), 1, "and the one inside the tool result")
-- the resumed session resolves its own images without a fresh claim
ok(type(I.resolve(I.marker(require("hash_c").sha256(big), "image/png", #big), loaded)) == "table",
  "a loaded session resolves a marker for an image in its transcript")

local tid = bog.store.thread_create({ title = "imgs thread" })
bog.store.thread_save(tid, { messages = msgs })
local traw = bog.db:query("SELECT messages FROM sessions WHERE id=?", { tid })[1].messages
ok(#traw < 2000, "thread_save stores no image bytes (" .. #traw .. " bytes)")
local tl = bog.store.thread_load(tid)
eq(B64.decode(tl.messages[1].content[2].source.data), big, "thread_load gives the image back")

-- the store dropped it: the transcript says what was there
os.remove(I.dir() .. "/" .. require("hash_c").sha256(big))
local gone = bog.store.sess_load(id)
local g = gone.messages[1].content[2]
ok(g.type == "text" and g.text:find("no longer in the image store", 1, true) ~= nil,
  "an image the store dropped loads as a line saying so: " .. json.encode(g))
eq(gone.messages[1].content[1].text, "look", "the rest of the message is intact")

-- ---- attachment caps ----------------------------------------------------------
local TA = require("threadattach")
local shot = png(3000, 2000, string.rep("\1", 3 * 1024 * 1024))
local items, st = TA.check({ { name = "shot.png", content_base64 = B64.encode(shot) } })
ok(items and #items == 1, "a 3 MB screenshot is accepted (" .. tostring(st) .. ")")
local _, st2 = TA.check({ { name = "big.txt", content = string.rep("t", 3 * 1024 * 1024) } })
eq(st2, 413, "a 3 MB text file is still refused")
local _, st3 = TA.check({ { name = "huge.png", content_base64 = B64.encode(png(1, 1, string.rep("\1", 6 * 1024 * 1024))) } })
eq(st3, 413, "an image over 5 MB is refused")

io.write(string.format("images_sessions: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
