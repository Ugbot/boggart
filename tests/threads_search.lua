-- threads_search.lua -- thread search (BMUX-210 #6243), in process against a
-- throwaway store: lua/threadsearch.lua matches title, branch, a linked PR
-- number and message text (the store's FTS5 sessions index); a "quoted
-- phrase" matches exactly; every term must match; FTS operators and SQL in a
-- query are text. The HTTP route and the CLI over a real serve are in
-- tests/threads_breadth.lua.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_tsearch"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local TS = require("threadstore")
local S = require("threadsearch")

-- a thread with a session whose transcript holds `msgs`
local function thread(title, branch, msgs, meta)
  local sid = bog.store.thread_create({ title = title })
  bog.store.thread_save(sid, { title = title, messages = msgs })
  return TS.create({ title = title, branch = branch, session_id = sid, repo = "/r", meta = meta or {} })
end

local A = thread("Fix the lexer", "boggart/fix-lexer-aaaa",
  { { role = "user", content = "please fix the tokenizer for unicode identifiers" },
    { role = "assistant", content = { { type = "text", text = "The tokenizer now accepts them." } } } },
  { prs = { { number = 42, url = "https://github.com/o/r/pull/42", state = "open" } } })
local B = thread("Docs pass", "boggart/docs-bbbb",
  { { role = "user", content = "tokenizer for unicode is mentioned in the docs; fix the typo" } },
  { pr_source = { number = 7, url = "https://github.com/o/r/pull/7" } })
local C = thread("Parser speedup", "boggart/parser-cccc",
  { { role = "user", content = "make the parser faster; it's \"slow\" (quoted) and OR-heavy" } })

local function ids(q)
  local rows = S.filter(TS.list({}), q)
  if not rows then return nil end
  local out = {}
  for _, r in ipairs(rows) do out[#out + 1] = r.id end
  table.sort(out)
  return table.concat(out, ",")
end
local function set(...) local t = { ... }; table.sort(t); return table.concat(t, ",") end

-- ---- the fields ----
eq(ids("lexer"), set(A.id), "title matches (case-insensitive)")
eq(ids("docs-bbbb"), set(B.id), "branch matches")
eq(ids("#42"), set(A.id), "a linked PR number with #")
eq(ids("42"), set(A.id), "a linked PR number without #")
eq(ids("#7"), set(B.id), "a PR thread's source PR")
eq(ids("identifiers"), set(A.id), "message text, a user message")
eq(ids("accepts"), set(A.id), "message text, an assistant text block")
eq(ids("tokeniz"), set(A.id, B.id), "a bare word is also a prefix")
eq(ids(""), set(A.id, B.id, C.id), "an empty query keeps every thread")
eq(ids("   "), set(A.id, B.id, C.id), "a blank query keeps every thread")

-- ---- phrases are exact ----
eq(ids('"tokenizer for unicode identifiers"'), set(A.id), "a quoted phrase matches its words in order")
eq(ids('"tokenizer for unicode"'), set(A.id, B.id), "both threads hold that phrase")
eq(ids('"unicode tokenizer"'), "", "words out of order are not the phrase")
eq(ids('"tokeniz"'), "", "a quoted word is not a prefix")
eq(ids([["fix the"]]), set(A.id, B.id), "a phrase in a title (case-insensitive) or in message text")

-- ---- every term must match, across fields ----
eq(ids("tokenizer #42"), set(A.id), "message text AND a PR number")
eq(ids("tokenizer docs"), set(B.id), "message text AND a title word")
eq(ids("tokenizer nothinglikethis"), "", "one term missing: no match")

-- ---- nothing a person types is an operator or SQL ----
eq(ids("OR"), set(C.id), "OR is a word, not an FTS operator")
eq(ids('parser AND NOT x'), "", "AND/NOT are words (x is nowhere)")
eq(ids("slow"), set(C.id), "a word that was quoted in the text")
ok(ids("'; DROP TABLE threads; --") ~= nil, "SQL in a query is only text")
eq(#TS.list({}), 3, "the threads table is intact")
ok(ids('"unbalanced') ~= nil, "an unpaired quote is not an error")
ok(ids("col:umn*") ~= nil, "column filters and stars are text")
ok(ids("NEAR(a b)") ~= nil, "NEAR is text")
local long = string.rep("x", S.Q_MAX + 1)
local r, why = S.filter(TS.list({}), long)
ok(r == nil and tostring(why):find("longer") ~= nil, "an over-long query is refused: " .. tostring(why))

-- ---- an image's bytes are not indexed (they would crowd out the text) ----
local D = thread("Screenshot", "boggart/shot-dddd", {
  { role = "user", content = { { type = "text", text = "what is in this?" },
    { type = "image", source = { type = "base64", media_type = "image/png", data = string.rep("QUFB", 80 * 1024) } } } },
  { role = "assistant", content = { { type = "text", text = "zebracrossing after the image" } } } })
eq(ids("zebracrossing"), set(D.id), "text after a large image is still found")
eq(ids("QUFBQUFB"), "", "the image's base64 is not searchable")

-- ---- the FTS expression is one quoted string ----
eq(S.fts_expr({ text = 'a"b', phrase = true }), '"a""b"', "an embedded quote is doubled")
eq(S.fts_expr({ text = "pars", phrase = false }), '"pars"*', "a bare word is a prefix")

io.write(string.format("threads_search: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
