-- story_canon.lua -- canon import from a planning doc (lua/story/canon.lua,
-- BSTORY-5): entities and facts with file:line provenance, idempotent
-- re-import, the author's import is canon and the model's is proposals.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sm, sc, cn = require("story.model"), require("story.core"), require("story.canon")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/stc-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d .. "/.boggart")
  return d
end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

local PLAN = table.concat({
  "# Book one: planning",                              -- 1
  "",                                                  -- 2
  "## Characters",                                     -- 3
  "",                                                  -- 4
  "### Vera Lind (aka Vera, The Counter)",             -- 5
  "An archivist on Titan Station who counts things.",  -- 6
  "- Aliases: Lind",                                   -- 7
  "- She is left-handed.",                             -- 8
  "- Secret: She forged the ledger in year one.",      -- 9
  "",                                                  -- 10
  "- **Moth** (aka Pavel Sorokin): a station engineer who hums when nervous.", -- 11
  "",                                                  -- 12
  "## Places",                                         -- 13
  "- Titan Station: a mining dome under a hazy sky.",  -- 14
  "",                                                  -- 15
  "## Themes",                                         -- 16
  "- Grief as bookkeeping.",                           -- 17
  "",                                                  -- 18
  "## Lore",                                           -- 19
  "- The dome was sealed in year three.",              -- 20
  "### Moth",                                          -- 21
  "- Moth owes the Guild nine hundred scrip.",         -- 22
}, "\n") .. "\n"

-- ---- the parser: only what the doc states, each with its line -----------------------------------
local doc = cn.parse(PLAN)
local by = {}
for _, it in ipairs(doc.items) do by[#by + 1] = it.type .. ":" .. (it.name or it.alias or it.body) .. "@" .. it.line end
local got = table.concat(by, " | ")
has(got, "entity:Vera Lind@5", "a ### heading is an entity")
has(got, "alias:Lind@7", "an Aliases: bullet is an alias")
has(got, "fact:She is left-handed.@8", "a bullet under an entity is a fact about it")
has(got, "fact:She forged the ledger in year one.@9", "Secret: is stripped from the body")
has(got, "entity:Moth@11", "a bold bullet is an entity")
has(got, "entity:Titan Station@14", "a 'Name: profile' bullet in Places is a place")
has(got, "fact:The dome was sealed in year three.@20", "a bullet in Lore is a fact")
has(got, "fact:Moth owes the Guild nine hundred scrip.@22", "a ### in a fact section names the subject")
hasnt(got, "Grief", "an unknown section is not guessed at")
ok(doc.skipped[1] == "Themes (line 16)", "and it is reported as skipped: " .. tostring(doc.skipped[1]))
ok(doc.items[1].body == "An archivist on Titan Station who counts things.", "the paragraph is the profile")
ok(doc.items[1].aliases[2] == "The Counter", "aka parenthetical aliases")
local secret
for _, it in ipairs(doc.items) do if it.line == 9 then secret = it end end
ok(secret and secret.visibility == "secret", "a Secret: fact is secret")

-- ---- the author imports: canon, with provenance ---------------------------------------------------
local B = fresh_dir("book")
put(B .. "/.boggart/story.json", '{"title":"Canon Test"}')
put(B .. "/plan/book1.md", PLAN)
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end
local name = require("story.book").load(B).name

iserr(A{ noun = "canon", action = "import" }, "import needs path=")
iserr(A{ noun = "canon", action = "import", path = "plan/nope.md" }, "a missing doc is an error")
local dry = A{ noun = "canon", action = "import", path = "plan/book1.md", dry_run = true }
has(dry, "8 would add", "dry run counts what it would add")
ok(#sm.q("SELECT id FROM st_entity WHERE book = ?", { name }) == 0, "and writes nothing")

local r1 = A{ noun = "canon", action = "import", path = "plan/book1.md" }
has(r1, "Canon import from plan/book1.md: 8 added, 0 already present, 0 not imported.", "first import adds everything")
has(r1, "Skipped sections", "the skipped section is in the report")
local vera = sm.entity(name, "vera-lind")
ok(vera and vera.kind == "character" and vera.source == "plan/book1.md:5", "entity provenance is file:line -- got "
  .. tostring(vera and vera.source))
ok(vera and vera.body:find("counts things", 1, true), "the profile is the paragraph")
ok(sm.resolve1(name, "The Counter") and sm.resolve1(name, "Lind") and sm.resolve1(name, "Lind").id == "vera-lind",
  "aliases from the heading and the Aliases: bullet resolve")
ok(sm.resolve1(name, "Pavel Sorokin") and sm.resolve1(name, "Pavel Sorokin").id == "moth", "bullet entity aliases")
ok(sm.entity(name, "titan-station").kind == "place", "a place")
local facts = sm.q("SELECT * FROM st_fact WHERE book = ? ORDER BY id", { name })
ok(#facts == 4, "four facts -- got " .. #facts)
local fsrc = {}
for _, f in ipairs(facts) do fsrc[f.body] = f end
ok(fsrc["She is left-handed."].subject == "vera-lind" and fsrc["She is left-handed."].source == "plan/book1.md:8",
  "a fact about an entity, with its line")
ok(fsrc["She forged the ledger in year one."].visibility == "secret", "a secret fact")
ok(fsrc["The dome was sealed in year three."].subject == nil, "a fact with no subject")
ok(fsrc["Moth owes the Guild nine hundred scrip."].subject == "moth", "a subject heading resolves to the entity")
ok(fsrc["She is left-handed."].status == "canon", "the author's import is canon")
local mirror = require("story.book").read(B .. "/.boggart/story/facts.jsonl") or ""
has(mirror, "plan/book1.md:8", "the mirror carries the provenance")

-- ---- re-import is idempotent; changes are additive; removals are listed, not applied ---------------
local r2 = A{ noun = "canon", action = "import", path = "plan/book1.md" }
has(r2, "0 added, 8 already present", "re-import adds nothing")
ok(#sm.q("SELECT id FROM st_fact WHERE book = ?", { name }) == 4, "still four facts")
ok(#sm.q("SELECT id FROM st_entity WHERE book = ?", { name }) == 3, "still three entities")
put(B .. "/plan/book1.md", (PLAN:gsub("%- The dome was sealed in year three%.\n", "- The dome was sealed in year four.\n")))
local r3 = A{ noun = "canon", action = "import", path = "plan/book1.md" }
has(r3, "1 added", "an edited line is a new fact")
has(r3, "No longer in the doc", "the old one is listed")
has(r3, "year three", "by its body")
ok(#sm.q("SELECT id FROM st_fact WHERE book = ? AND status = 'canon' AND body LIKE '%year three%'", { name }) == 1,
  "and kept: dropping canon is the author's retcon")

-- a fact about someone the model has never heard of is refused, not invented
put(B .. "/plan/extra.md", "## Facts\n### Nobody Known\n- Has a cat.\n")
has(A{ noun = "canon", action = "import", path = "plan/extra.md" }, "who is not in the model or this doc",
  "an unknown subject is reported")

-- ---- the model's import is proposals with the doc line as evidence ---------------------------------
put(B .. "/plan/book2.md", "## Items\n- **Brass Key** (aka the key): opens the red door.\n\n## Facts\n### Brass Key\n- It is older than the station.\n")
local p1 = Mdl{ noun = "canon", action = "import", path = "plan/book2.md" }
has(p1, "2 proposed", "the model proposes")
has(p1, "proposal accept group=canon:plan/book2.md", "grouped by the doc")
ok(sm.entity(name, "brass-key") == nil, "canon is unchanged until the author accepts")
local ev = sm.q("SELECT evidence FROM st_proposal WHERE book = ? AND kind = 'fact' AND status = 'pending'", { name })[1]
has(ev and ev.evidence, '"line":6', "the evidence is the doc line")
has(Mdl{ noun = "canon", action = "import", path = "plan/book2.md" }, "0 proposed, 2 already present",
  "re-proposing the same doc is idempotent too")
has(A{ noun = "proposal", action = "accept", group = "canon:plan/book2.md" }, "accepted", "the author accepts the group")
ok(sm.entity(name, "brass-key") ~= nil, "now canon")
ok(#sm.q("SELECT id FROM st_fact WHERE book = ? AND subject = 'brass-key'", { name }) == 1, "with its fact")
has(A{ noun = "canon", action = "import", path = "plan/book2.md" }, "0 added, 2 already present",
  "and an author re-import after accepting finds it present")

io.write(string.format("story_canon: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
