-- store_save.lua -- saving a session encodes once and decodes never (BOG-13):
-- the search index is built from the messages the caller already holds, and
-- search results are what they were.
local json = require("json")
local store = bog.store
local t = bog.test
local ok = t.ok
local enc, dec = 0, 0
-- the store outlives a run, so each case looks for words of its own
local n = 0
local function word() n = n + 1; return string.format("w%dx%d", require("uv").hrtime(), n) end
local real_enc, real_dec = json.encode, json.decode

t.describe("a saved session", function()
  local id, title, said
  t.before_each(function()
    json.encode = function(...) enc = enc + 1; return real_enc(...) end
    json.decode = function(...) dec = dec + 1; return real_dec(...) end
    title, said = "Kettle " .. word(), "stamped cards " .. word()
    id = store.sess_create(title, "m")
    local msgs = {
      { role = "user", content = { { type = "text", text = "the eleven-minute kettle in the archive" } } },
      { role = "assistant", content = { { type = "text", text = "Viktor counted the " .. said } } },
    }
    enc, dec = 0, 0
    store.sess_save(id, title, "m", msgs)
  end)
  t.after_each(function() json.encode, json.decode = real_enc, real_dec end)
  t.it("is encoded once and never decoded", function()
    t.eq(enc, 1, "one encode per save")
    t.eq(dec, 0, "and no decode")
  end)
  t.it("is found by its title and its text", function()
    local function hits(q)
      local r = store.sess_search(q, 10) or {}
      for _, row in ipairs(r) do if row.id == id then return true end end
      return false
    end
    ok(hits(title), "the title/body is searchable")
    ok(hits(said), "message text is searchable")
  end)
  t.it("has the same index body built from the table or read back", function()
    local fts1 = bog.db:query("SELECT body FROM sessions_fts WHERE rowid=?", { id })[1].body
    store._fts_index_session(id)   -- the read-back path
    local fts2 = bog.db:query("SELECT body FROM sessions_fts WHERE rowid=?", { id })[1].body
    t.eq(fts1, fts2)
  end)
  t.it("whose status alone changes does not touch the index", function()
    local tid = store.thread_create({ title = "worker thread", model = "m" })
    dec = 0
    store.thread_save(tid, { status = "done" })
    ok(dec == 0, "a status update decodes nothing -- got " .. dec)
    local seen = "zeppelin " .. word()
    store.thread_save(tid, { messages = { { role = "user", content = seen } } })
    ok(dec == 0, "a messages update decodes nothing")
    local found = false
    for _, row in ipairs(store.sess_search(seen, 10) or {}) do if row.id == tid then found = true end end
    ok(found, "thread messages are searchable")
  end)
end)
return t.finish()
