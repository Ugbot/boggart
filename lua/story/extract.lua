-- story/extract.lua -- write-back (docs/story-model.md, milestone M4): read
-- what the prose now says, anchored to the paragraph that says it, and diff
-- it against the plan and canon.
--
--   story extract run n= | path= [span=A3[-A5]] [all=true] [model=]
--   story extract status n= | path=           which paragraphs changed since they were read
--   story extract import [from=N] [to=N] [chunk=12] [all=true] [dry_run=true] [model=]
--                                             every chapter of an existing book, in order
--
-- WHAT IS READ. Only paragraphs whose text changed since their last
-- extraction (the anchor store keeps the hash each was last read at), unless
-- all=true or a span= is given. The model is asked for entities, events (as
-- deltas in the model's own grammar), facts and knowledge, each with the
-- anchor it is in and an exact quote from that paragraph. An item whose quote
-- is not in its paragraph is dropped and counted: an extraction that cannot
-- point at its source is not evidence.
--
-- NOTHING IS CONFIRMED WITHOUT ASKING (decision 3). Every item arrives as a
-- proposal, grouped by chapter, with its evidence (path, line, quote, anchor);
-- whoever runs the extraction. What the page says that canon already holds is
-- not proposed again; an accepted event is linked to its anchor, so an edit of
-- that paragraph has to keep it.
--
-- THE DIFF AGAINST THE PLAN. A paragraph drafted from a model beat carries the
-- beat (story/anchor.lua). An extracted event whose deltas are all planned for
-- that beat is marked "in plan" (the quick ones to accept) and, accepted,
-- marks the planned event written, so the plan and canon never count it twice.
-- A planned delta or learning that none of the beat's paragraphs shows is a
-- plan-missing finding -- reported only once every paragraph of that beat was
-- read, so a beat half-way through drafting is not flagged.
--
-- THE DIFF AGAINST CANON, deterministic: an event that breaks the world as of
-- its time (someone else holds the item, losing what is not held, an ended
-- character acting) is proposed with the breach on it and also filed as a
-- finding; a fact the page states that canon retconned, the reader learning a
-- fact canon withholds until later, and a character learning a fact before it
-- is true are findings. Findings sit on the anchor in the store and surface
-- through `story detect run` (kind=extraction) until the paragraph is read again.
--
-- IMPORT is the same extraction over every chapter, chunked by chapter then
-- paragraph, with the names already known -- canon entities and those still
-- pending as proposals, including ones this import just proposed -- given to
-- each chunk and checked before anything new is proposed, so the same person
-- is not proposed twice across chunks.
--
-- THE ALIAS PRE-SWEEP. Before a chunk is sent, every capitalised name in it
-- that resolves to nothing known is looked up by BM25 over the entities (name,
-- aliases, description). For each hit the model is asked one yes/no question,
-- in a fresh context: does this name, in this passage, mean that entity? A yes
-- is proposed as an alias (with the paragraph as evidence) and the name counts
-- as that entity for the rest of the run, so "Captain Lind" is not proposed as
-- a new character when canon already has Vera Lind. No hit, no call.
--
-- THE MODEL CHECKS (checks=false turns them off; the deterministic diff above
-- always runs). Each is one question with the facts attached, in a fresh
-- context, and must quote the paragraph; an answer whose quote is not on the
-- page is ignored.
--   canon fact: a new fact about a canon entity against the canon facts on the
--     same subject -> contradicts-fact.
--   POV leak: a paragraph told from a POV against the secrets that POV does not
--     yet hold as of the scene's time -> pov-leak. A run of three content words
--     from such a secret (story/edit.lua's hindsight rule) is a pov-leak with
--     no model call at all.
--
-- GROUPS. Proposals are grouped by chapter and scene (`ch07/S3`, or `ch07`
-- when the paragraph has no scene), then kind; group=ch07 still selects the
-- whole chapter.
--
-- EVENTS COVERED. Which planned deltas and learning each paragraph showed is
-- kept on its anchor, so a beat written over several calls is judged on all of
-- its paragraphs; M.coverage tells drafting whether a finished beat showed
-- everything it planned (a beat that did not is a failed step, story/draft.lua).
local sb = require("story.book")
local si = require("story.index")
local sm = require("story.model")
local an = require("story.anchor")
local dec = require("story.decode")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end
local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function qnorm(s)
  s = tostring(s or ""):gsub("\u{2018}", "'"):gsub("\u{2019}", "'"):gsub("\u{201C}", '"'):gsub("\u{201D}", '"')
  return (s:gsub("%s+", " "):lower())
end

M.SYSTEM = "You read a novel's prose and list only what it states. You never invent, and you quote your evidence exactly."
M.CHECK_SYSTEM = "You check one passage of a novel against facts you are given. Answer only in the format asked, "
  .. "and quote the passage exactly."
M.CHUNK = 12
M.MAX_KNOWN = 200
M.MAX_FACTS = 60

-- ---- what the book is called and where a chapter is ----------------------------------------------------------
local function chapter_of(b, path)
  si.fresh(b)
  for _, c in ipairs(si.chapters(b)) do if c.path == path then return c.n end end
end

local function grp_of(n, path, scene)
  local g = n and string.format("ch%02d", n) or ("extract " .. path)
  return scene and (g .. "/" .. scene) or g
end

-- When a paragraph happens: its beat's scene, else the chapter's first scene,
-- else the chapter's order (t = pos = n, a guess the report says it made).
local function when(b, n, para, k)
  local st = require("story.structure")
  if para.beat then
    local bt = st.beat(b.name, para.beat)
    local sc = bt and st.scene(b.name, bt.scene)
    if sc then return tonumber(sc.t) or tonumber(sc.pos), tonumber(sc.pos), sc.id, bt.id end
  end
  if n then
    local scs = st.scenes(b.name, n)
    if scs[1] then return tonumber(scs[1].t) or tonumber(scs[1].pos), tonumber(scs[1].pos), scs[1].id end
    return n, n + k / 1000, nil, nil, true
  end
  return nil
end

-- ---- names known to this run: canon, and pending proposals ------------------------------------------------------
local function known_names(book)
  -- alias: names the pre-sweep confirmed this run (norm -> entity id);
  -- not_alias: names it asked about and got a no for
  local k = { pending = {}, list = {}, alias = {}, not_alias = {} }
  for _, e in ipairs(sm.q("SELECT id, name, kind FROM st_entity WHERE book = ? AND status != 'retconned' ORDER BY id", { book })) do
    local als = {}
    for _, r in ipairs(sm.q("SELECT alias FROM st_alias WHERE book = ? AND entity = ? AND alias != ?", { book, e.id, e.name })) do
      als[#als + 1] = r.alias
    end
    k.list[#k.list + 1] = e.name .. (#als > 0 and (" (aka " .. table.concat(als, ", ") .. ")") or "") .. " [" .. e.kind .. "]"
  end
  for _, r in ipairs(sm.q([[SELECT id, payload FROM st_proposal WHERE book = ? AND kind = 'entity' AND action = 'add'
                            AND status = 'pending' ORDER BY CAST(SUBSTR(id, 2) AS INTEGER)]], { book })) do
    local ok, p = pcall(json.decode, r.payload)
    if ok and p.name then
      k.pending[sm.norm(p.name)] = r.id
      k.list[#k.list + 1] = p.name .. " [" .. tostring(p.kind) .. ", proposed " .. r.id .. "]"
    end
  end
  return k
end

-- -> "canon", entity | "pending", proposal id | "ambiguous", why | nil
local function name_state(book, known, name)
  local al = known.alias and known.alias[sm.norm(name)]
  if al then return "canon", sm.entity(book, al) end
  local rs = sm.resolve(book, name)
  if #rs == 1 then return "canon", rs[1] end
  if #rs > 1 then local _, why = sm.resolve1(book, name); return "ambiguous", why end
  local q = known.pending[sm.norm(name)]
  if q then return "pending", q end
end

-- ---- the prompt and the answer ------------------------------------------------------------------------------
-- The canon facts about whoever and whatever the paragraphs name, so that what
-- somebody learns can be given as the fact it is: a sentence of the model's own
-- seldom has the words canon has.
local function known_facts(book, paras)
  local text, out = {}, {}
  for _, p in ipairs(paras) do text[#text + 1] = p.text end
  local ids = require("story.canoncheck").named(book, table.concat(text, "\n"))
  for _, f in ipairs(sm.q([[SELECT id, subject, body FROM st_fact WHERE book = ? AND status = 'canon'
                            ORDER BY importance DESC, CAST(SUBSTR(id, 2) AS INTEGER)]], { book })) do
    if f.subject and ids[f.subject] and #out < M.MAX_FACTS then out[#out + 1] = f.id .. ": " .. f.body end
  end
  return out
end

function M.prompt(paras, known, facts)
  local names = {}
  for i = 1, math.min(#known.list, M.MAX_KNOWN) do names[#names + 1] = "- " .. known.list[i] end
  local body = {}
  for _, p in ipairs(paras) do body[#body + 1] = "[" .. p.id .. "] " .. p.text end
  return "## Extraction\nRead the paragraphs below and list what they STATE happens or is true in the story. "
    .. "Nothing implied, nothing you expect to happen later. Use the known names below for anyone or anything "
    .. "already known; name something new only if the paragraph introduces it.\n\n"
    .. (#names > 0 and ("## Known names\n" .. table.concat(names, "\n") .. "\n\n") or "")
    .. (facts and #facts > 0 and ("## Known facts\n" .. table.concat(facts, "\n") .. "\n\n") or "")
    .. "## What goes where\n- event: something happens. What it changes goes in `deltas`.\n"
    .. "- fact: something is true in the story.\n"
    .. "- knows: somebody knows something, or finds it out. \"Anna knew the safe was empty\" is knows, with the holder "
    .. "Anna and the fact \"The safe is empty.\"; it is not a fact about Anna. When the narration tells the reader "
    .. "something that none of the characters know, that is knows with the holder reader. What they know is one of the "
    .. "known facts: give its id. It is not: list it as a fact too, in the same words.\n\n"
    .. "## Answer\nOne JSON object per line, nothing else. `a` is the paragraph's id; `quote` is a short EXACT "
    .. "quote from that paragraph that shows the item.\n"
    .. '{"a":"A3","kind":"entity","type":"character|place|item|faction|group|other","name":"...","quote":"..."}\n'
    .. '{"a":"A3","kind":"event","summary":"...","deltas":["X moves to Y","X acquires Y","X loses Y","end X",'
    .. '"X field=value"],"quote":"..."}\n'
    .. '{"a":"A3","kind":"fact","subject":"a known name or empty","body":"one sentence","modality":"true|claimed|'
    .. 'rumour|belief|joke","holder":"who claims/believes it, if not true","quote":"..."}\n'
    .. '{"a":"A3","kind":"knows","holder":"a name, or reader","fact":"F3, or the fact as one sentence","how":"witnessed|'
    .. 'told|read|inferred|rumour","from":"who told them, if told","quote":"..."}\n\n'
    .. "## Paragraphs\n" .. table.concat(body, "\n\n")
end

-- model text -> items, bad line count
function M.parse(text)
  local items, bad = {}, 0
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local obj = line:match("^%s*(%b{})")
    if obj then
      local ok, v = pcall(json.decode, obj)
      if ok and type(v) == "table" and v.kind then items[#items + 1] = v else bad = bad + 1 end
    elseif line:match("%S") and not line:match("^%s*```") then
      bad = bad + 1
    end
  end
  return items, bad
end

-- ---- plan and canon -----------------------------------------------------------------------------------------
local function dkey(op, e, t) return op .. "|" .. tostring(e or "") .. "|" .. tostring(t or "") end

local function planned_for(book, beat)
  local ev, kn = {}, {}
  if not beat then return ev, kn end
  for _, e in ipairs(sm.q("SELECT id, summary FROM st_event WHERE book = ? AND beat = ? AND status = 'planned'", { book, beat })) do
    for _, d in ipairs(sm.q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { book, e.id })) do
      ev[#ev + 1] = { key = dkey(d.op, d.entity, d.target), event = e.id,
        text = d.entity .. " " .. d.op .. (d.target and (" " .. d.target) or "") }
    end
  end
  for _, k in ipairs(sm.q("SELECT id, holder, fact FROM st_knows WHERE book = ? AND beat = ? AND status = 'planned'", { book, beat })) do
    kn[#kn + 1] = { key = k.holder .. "|" .. k.fact, id = k.id, text = k.holder .. " learns " .. k.fact }
  end
  return ev, kn
end

-- Deltas against canon at t (not the plan: the prose is what happened).
local function canon_breaks(book, deltas, t)
  local out, holders, ended = {}, {}, {}
  for _, d in ipairs(deltas) do
    if d.id then
      local st = ended[d.id]
      if st == nil then st = (sm.state(book, d.id, t).ended or false) end
      if st and d.op ~= "create" then out[#out + 1] = d.id .. " has ended (at t=" .. tostring(st) .. ") before t=" .. t end
      if d.op == "acquire" and d.tid then
        local h = holders[d.tid]
        if h == nil then h = sm.holder(book, d.tid, t) or false end
        if h and h ~= d.id then out[#out + 1] = d.tid .. " is held by " .. h .. " at t=" .. t end
        holders[d.tid] = d.id
      elseif d.op == "lose" and d.tid then
        local h = holders[d.tid]
        if h == nil then h = sm.holder(book, d.tid, t) or false end
        if h ~= d.id then out[#out + 1] = d.id .. " does not hold " .. d.tid .. " at t=" .. t end
        holders[d.tid] = false
      elseif d.op == "end" then ended[d.id] = t
      elseif d.op == "create" then ended[d.id] = false end
    end
  end
  return out
end

local TARGET_KIND = { move = "place", acquire = "item", lose = "item" }

local function fact_by_body(book, body, status)
  local nb = qnorm(body):gsub("[%.%s]+$", "")
  for _, f in ipairs(sm.q("SELECT * FROM st_fact WHERE book = ? AND status = ?", { book, status })) do
    if qnorm(f.body):gsub("[%.%s]+$", "") == nb then return f end
  end
end

-- ---- the alias pre-sweep ----------------------------------------------------------------------------------------
-- Capitalised runs ("Captain Lind", "Moth's" -> "Moth"), minus the words that
-- start sentences without naming anyone.
local NOT_NAMES = {}
for w in ([[a an and as at but by for from he her here his how i if in is it its my no not now of on or our
  she so that the their then there these they this those to up we what when where which who why with yes you
  your mr mrs ms dr sir chapter one two three]]):gmatch("%a+") do NOT_NAMES[w] = true end

function M.candidates(text)
  local out, seen, run = {}, {}, {}
  local function flush()
    while #run > 0 and NOT_NAMES[run[1]:lower()] do table.remove(run, 1) end
    local name = table.concat(run, " ")
    if #name > 1 and not NOT_NAMES[name:lower()] and not seen[name] then seen[name] = true; out[#out + 1] = name end
    run = {}
  end
  local s = tostring(text or ""):gsub("\u{2019}", "'")
  for w, sep in s:gmatch("([%w']+)([^%w']*)") do
    if w:match("^%u") then
      run[#run + 1] = (w:gsub("'s$", ""):gsub("'$", ""))
      -- a name runs over spaces only: punctuation (or the end) closes it
      if sep ~= " " then flush() end
    else
      flush()
    end
  end
  flush()
  return out
end

M.ALIAS_HITS = 2   -- BM25 hits asked about per unknown name

local function yes(out) return tostring(out or ""):match("^%s*[%*\"']*[Yy][Ee][Ss]") ~= nil end

-- -> list of { name, entity, para }: names this chunk uses that the model
-- confirmed are another name for a known entity (also proposed as aliases).
function M.alias_sweep(ctx, paras, propose)
  local book, out = ctx.b.name, {}
  if not ctx.check then return out end
  for _, p in ipairs(paras) do
    for _, name in ipairs(M.candidates(p.text)) do
      local n = sm.norm(name)
      if n ~= "" and not ctx.known.not_alias[n] and not name_state(book, ctx.known, name) then
        local asked, found = 0, nil
        for _, h in ipairs(sm.search(book, name, "entity", "or")) do
          if asked >= M.ALIAS_HITS then break end
          local e = sm.entity(book, h.id)
          if e and e.status ~= "retconned" then
            asked = asked + 1
            local als = {}
            for _, r in ipairs(sm.q("SELECT alias FROM st_alias WHERE book = ? AND entity = ? AND alias != ?", { book, e.id, e.name })) do
              als[#als + 1] = r.alias
            end
            local prompt = "## Alias check\nIn the passage below, does \"" .. name .. "\" refer to " .. e.name .. " ("
              .. e.kind .. (#als > 0 and ("; also called " .. table.concat(als, ", ")) or "") .. ")"
              .. (e.body ~= "" and (": " .. e.body) or "") .. "?\n\n## Passage\n" .. p.text
              .. "\n\nAnswer YES or NO, nothing else."
            local okc, ans = pcall(ctx.check, prompt)
            ctx.stats.checks = (ctx.stats.checks or 0) + 1
            if okc and yes(ans) then found = e; break end
          end
        end
        if found then
          ctx.known.alias[n] = found.id
          ctx.known.list[#ctx.known.list + 1] = name .. " = " .. found.name .. " [" .. found.kind .. ", alias proposed]"
          propose(p, "entity", "alias", { entity = found.id, alias = name, source = ctx.path .. ":" .. p.first },
            "alias: " .. name .. " = " .. found.name .. " (" .. found.id .. ")", { quote = name })
          out[#out + 1] = { name = name, entity = found.id, para = p.id }
        elseif asked > 0 then
          ctx.known.not_alias[n] = true
        end
      end
    end
  end
  return out
end

-- "CONTRADICTS F3: "quote"" | "NO" -> fact id, quote | nil
local function contradiction(ans, ids)
  local id, quote = tostring(ans or ""):match("[Cc][Oo][Nn][Tt][Rr][Aa][Dd][Ii][Cc][Tt][Ss]%s*:?%s*(F%d+)%s*:?%s*\"(.-)\"")
  if id and ids[id] then return id, quote end
end

-- A new fact about a canon entity against the canon facts on that subject.
-- -> fact row, quote | nil
function M.check_fact(ctx, p, body, subject)
  if not ctx.check or not subject then return nil end
  local facts, ids = {}, {}
  for _, f in ipairs(sm.q("SELECT * FROM st_fact WHERE book = ? AND subject = ? AND status = 'canon' ORDER BY id", { ctx.b.name, subject })) do
    facts[#facts + 1] = f.id .. ": " .. f.body
    ids[f.id] = f
  end
  if #facts == 0 then return nil end
  local prompt = "## Canon check\nCanon holds these facts about " .. subject .. ":\n" .. table.concat(facts, "\n")
    .. "\n\nThe passage below states: " .. body .. "\n\n## Passage\n" .. p.text
    .. "\n\nDoes the passage contradict any of the canon facts? Answer CONTRADICTS F<n>: \"<a short exact quote "
    .. "from the passage>\" for the one it contradicts, or NO."
  local okc, ans = pcall(ctx.check, prompt)
  ctx.stats.checks = (ctx.stats.checks or 0) + 1
  if not okc then return nil end
  local id, quote = contradiction(ans, ids)
  if id and quote ~= "" and qnorm(p.text):find(qnorm(quote), 1, true) then return ids[id], quote end
end

-- The POV of a paragraph's scene, and what they do not know as of then.
local function pov_of(b, scene, t)
  if not scene or not t then return nil end
  local sc = require("story.structure").scene(b.name, scene)
  if not sc or not sc.pov or sc.pov == "" then return nil end
  local e = sm.resolve1(b.name, sc.pov)
  if not e then return nil end
  return e, sm.unknown(b.name, e.id, t)
end

-- POV leaks in a set of paragraphs: deterministic trigrams first, then one
-- model question per POV and time. -> list of { para, fact, quote, how }
function M.pov_leaks(ctx, paras)
  local tg = require("story.edit").trigrams
  local out, done, groups, order = {}, {}, {}, {}
  for _, p in ipairs(paras) do
    local t, _, scene = when(ctx.b, ctx.n, p, p.k or 0)
    local pov, unknown = pov_of(ctx.b, scene, t)
    if pov and #unknown > 0 then
      local have = tg(p.text)
      for _, f in ipairs(unknown) do
        for g in pairs(tg(f.body)) do
          if have[g] then
            out[#out + 1] = { para = p, fact = f, pov = pov, t = t, how = "the words of the secret" }
            done[p.id .. ":" .. f.id] = true
            break
          end
        end
      end
      local key = pov.id .. "@" .. tostring(t)
      if not groups[key] then groups[key] = { pov = pov, t = t, unknown = unknown, paras = {} }; order[#order + 1] = key end
      table.insert(groups[key].paras, p)
    end
  end
  if not ctx.check then return out end
  for _, key in ipairs(order) do
    local g = groups[key]
    local facts, ids, body, byid = {}, {}, {}, {}
    for _, f in ipairs(g.unknown) do facts[#facts + 1] = f.id .. ": " .. f.body; ids[f.id] = f end
    for _, p in ipairs(g.paras) do body[#body + 1] = "[" .. p.id .. "] " .. p.text; byid[p.id] = p end
    local prompt = "## POV check\nThese paragraphs are told from " .. g.pov.name .. "'s point of view at story time "
      .. tostring(g.t) .. ". At this point " .. g.pov.name .. " does NOT know:\n" .. table.concat(facts, "\n")
      .. "\n\n## Paragraphs\n" .. table.concat(body, "\n\n")
      .. "\n\nDoes " .. g.pov.name .. " act on, think of or reveal any of these facts? For each one, answer one line "
      .. "LEAK F<n> A<n>: \"<a short exact quote from that paragraph>\". If none, answer NO."
    local okc, ans = pcall(ctx.check, prompt)
    ctx.stats.checks = (ctx.stats.checks or 0) + 1
    if okc then
      for line in tostring(ans or ""):gmatch("[^\n]+") do
        local fid, aid, quote = line:match("[Ll][Ee][Aa][Kk]%s*(F%d+)%s*(A%d+)%s*:?%s*\"(.-)\"")
        local p = aid and byid[aid]
        if p and ids[fid] and quote ~= "" and qnorm(p.text):find(qnorm(quote), 1, true) and not done[aid .. ":" .. fid] then
          done[aid .. ":" .. fid] = true
          out[#out + 1] = { para = p, fact = ids[fid], pov = g.pov, t = g.t, quote = quote, how = "the model's reading" }
        end
      end
    end
  end
  return out
end

-- ---- one extraction over a set of paragraphs ------------------------------------------------------------------
-- ctx = { b, path, n, call, check, known, all_paras } -> stats
function M.extract(ctx, paras)
  local b, book = ctx.b, ctx.b.name
  local stats = { read = #paras, proposed = 0, present = 0, dropped = 0, bad = 0, findings = 0, guessed_t = false,
                  aliases = 0, checks = 0 }
  if #paras == 0 then return stats end
  ctx.stats = stats
  local by = {}
  for k, p in ipairs(paras) do by[p.id] = p; p.k = k end
  local st = an.load(b)
  local found = {}          -- anchor -> findings this run
  for _, p in ipairs(paras) do found[p.id] = {} end
  local seen_plan = {}      -- anchor -> { plan key = true } this run
  local function saw(p, key) seen_plan[p.id] = seen_plan[p.id] or {}; seen_plan[p.id][key] = true end
  local function finding(p, f) f.anchor = p.id; table.insert(found[p.id], f); stats.findings = stats.findings + 1 end
  local function propose(p, kind, action, payload, summary, extra)
    extra = extra or {}
    local _, _, scene = when(b, ctx.n, p, p.k)
    local id, e = sm.propose(book, { kind = kind, action = action, payload = payload, summary = summary,
      grp = grp_of(ctx.n, ctx.path, scene),
      origin = "extract", plan_match = extra.plan_match, result = extra.result,
      evidence = { path = ctx.path, line = p.first, quote = extra.quote, anchor = p.id } }, b.root)
    if id then stats.proposed = stats.proposed + 1 else stats.dropped = stats.dropped + 1 end
    return id, e
  end
  local function new_entity(p, name, kind, quote)
    local id = propose(p, "entity", "add", { kind = kind, name = name, source = ctx.path .. ":" .. p.first },
      "new " .. kind .. ": " .. name, { quote = quote })
    if id then ctx.known.pending[sm.norm(name)] = id; ctx.known.list[#ctx.known.list + 1] = name .. " [" .. kind .. ", proposed " .. id .. "]" end
    return id
  end
  -- a name an item uses: canon id, or a pending/new proposal (nil id), or an error
  local function use_name(p, name, kind, quote)
    local s, v = name_state(book, ctx.known, name)
    if s == "canon" then return v.id end
    if s == "pending" then return nil end
    if s == "ambiguous" then
      finding(p, { kind = "ambiguous-name", key = "ambiguous-name:" .. p.id .. ":" .. sm.slug(name), severity = "warning",
        message = string.format("%s names '%s': %s", p.id, name, v), remedy = "add an alias to the one it means" })
      return nil, true
    end
    new_entity(p, name, kind or "other", quote)
    return nil
  end

  -- what a paragraph states is true. -> the proposal's id, when it is one
  local function state_fact(p, it, quote)
    local body = trim(it.body)
    if body ~= "" then
      local ret = fact_by_body(book, body, "retconned")
      if ret then
        finding(p, { kind = "retconned-on-page", key = "retconned-on-page:" .. p.id .. ":" .. ret.id, severity = "error",
          message = string.format("%s states %s, which canon retconned (now %s): %s", p.id, ret.id,
            tostring(ret.superseded_by), body),
          remedy = "bring the paragraph in line with " .. tostring(ret.superseded_by) .. " (story edit run op=fix span=" .. p.id .. ")" })
      elseif fact_by_body(book, body, "canon") then
        stats.present = stats.present + 1
      else
        local subj = trim(it.subject)
        local sid = subj ~= "" and use_name(p, subj, "other", quote) or nil
        local modality = sm.MODALITY[it.modality or ""] and it.modality or "true"
        local holder = trim(it.holder)
        if (modality == "claimed" or modality == "belief") and holder == "" then modality = "rumour" end
        if holder ~= "" then use_name(p, holder, "character", quote) end
        -- what the page states as true about a canon entity, against canon on it
        local cf, cq
        if modality == "true" and sid then cf, cq = M.check_fact(ctx, p, body, sid) end
        if cf then
          finding(p, { kind = "contradicts-fact", key = "contradicts-fact:" .. p.id .. ":" .. cf.id, severity = "error",
            message = string.format("%s: \"%s\" contradicts %s (%s)", p.id, cq, cf.id, cf.body),
            remedy = "fix the prose (story edit run op=fix span=" .. p.id .. ") or retcon " .. cf.id })
        end
        return (propose(p, "fact", "add", { body = body, subject = subj ~= "" and subj or nil, modality = modality,
            holder = holder ~= "" and holder or nil, source = ctx.path .. ":" .. p.first },
          "fact: " .. body, { quote = quote, result = cf and ("contradicts canon " .. cf.id .. ": " .. cf.body) or nil }))
      end
    end
  end

  -- names the chunk uses for known entities, settled before the model reads it
  stats.aliases = #M.alias_sweep(ctx, paras, propose)
  local okc, text, stop = pcall(ctx.call, M.prompt(paras, ctx.known, known_facts(ctx.b.name, paras)))
  if not okc then return nil, "the extraction call failed: " .. tostring(text) end
  -- used as it stands, the paragraphs after the cut would be marked as read
  if dec.cut(stop) then
    return nil, string.format("%s, so nothing was taken from %s%s", dec.CUT, paras[1].id, #paras > 1
      and string.format("-%s; read fewer paragraphs at a time (chunk=%d)", paras[#paras].id, #paras // 2) or "")
  end
  local items, bad = M.parse(text)
  stats.bad = bad

  -- entities first, so events and facts below see the names they introduce
  local order = { entity = 1, event = 2, fact = 3, knows = 4 }
  table.sort(items, function(x, y)
    local ox, oy = order[x.kind] or 9, order[y.kind] or 9
    if ox ~= oy then return ox < oy end
    return (by[tostring(x.a or ""):upper()] or { k = 0 }).k < (by[tostring(y.a or ""):upper()] or { k = 0 }).k
  end)
  for _, it in ipairs(items) do
    local p = by[tostring(it.a or ""):upper()]
    local quote = trim(it.quote)
    if not p or not order[it.kind] or quote == "" or not qnorm(p.text):find(qnorm(quote), 1, true) then
      stats.dropped = stats.dropped + 1
    else
      local t, pos, scene, beat, guessed = when(b, ctx.n, p, p.k)
      if guessed then stats.guessed_t = true end
      if it.kind == "entity" then
        local kind = sm.ENTITY_KINDS[it.type or ""] and it.type or "other"
        local name = trim(it.name)
        if name ~= "" then
          local s = name_state(book, ctx.known, name)
          if s then stats.present = stats.present + 1 else new_entity(p, name, kind, quote) end
        end
      elseif it.kind == "event" then
        local deltas, texts, unresolved = {}, {}, false
        for _, line in ipairs(type(it.deltas) == "table" and it.deltas or sm.split_deltas(it.deltas)) do
          local d = sm.parse_delta(tostring(line))
          if d then
            local eid, amb = use_name(p, d.entity, "character", quote)
            local tid
            if d.target and (d.op == "move" or d.op == "acquire" or d.op == "lose" or d.op == "relate") then
              local a2
              tid, a2 = use_name(p, d.target, TARGET_KIND[d.op] or "character", quote)
              amb = amb or a2
              if not tid then unresolved = true end
            end
            if not eid then unresolved = true end
            if not amb then
              deltas[#deltas + 1] = { op = d.op, id = eid, tid = tid }
              texts[#texts + 1] = tostring(line)
            end
          end
        end
        if #texts > 0 then
          -- the plan: every delta planned for this paragraph's beat?
          local pev = planned_for(book, p.beat)
          local pk, realizes, in_plan = {}, {}, #pev > 0 and not unresolved
          for _, x in ipairs(pev) do pk[x.key] = x.event end
          for _, d in ipairs(deltas) do
            local key = dkey(d.op, d.id, d.tid)
            saw(p, key)
            if pk[key] then realizes[pk[key]] = true else in_plan = false end
          end
          -- canon: the same event already on this paragraph, or at this time?
          local dup
          if not unresolved and t then
            local want = {}
            for _, d in ipairs(deltas) do want[#want + 1] = dkey(d.op, d.id, d.tid) end
            table.sort(want)
            for _, ev in ipairs(sm.q("SELECT id FROM st_event WHERE book = ? AND status = 'canon' AND t = ?", { book, t })) do
              local have = {}
              for _, d in ipairs(sm.q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { book, ev.id })) do
                have[#have + 1] = dkey(d.op, d.entity, d.target)
              end
              table.sort(have)
              if table.concat(have, ",") == table.concat(want, ",") then dup = ev.id end
            end
          end
          if dup then
            stats.present = stats.present + 1
            an.link(st, p.id, dup)
          elseif not t then
            stats.dropped = stats.dropped + 1
          else
            local breaks = canon_breaks(book, deltas, t)
            if #breaks > 0 then
              finding(p, { kind = "contradicts-canon", key = "contradicts-canon:" .. p.id .. ":" .. sm.slug(it.summary or texts[1]),
                severity = "error", message = string.format("%s: %s -- %s", p.id, it.summary or texts[1], table.concat(breaks, "; ")),
                remedy = "fix the prose (story edit run op=fix span=" .. p.id .. ") or the canon it contradicts" })
            end
            local rl = {}
            for id in pairs(realizes) do rl[#rl + 1] = id end
            table.sort(rl)
            propose(p, "event", "add", { t = t, pos = pos, scene = scene, summary = trim(it.summary ~= nil and it.summary or texts[1]),
                deltas = texts, anchor = p.id, realizes = in_plan and rl or nil, source = ctx.path .. ":" .. p.first },
              "event: " .. trim(it.summary or texts[1]) .. " [" .. table.concat(texts, "; ") .. "]",
              { quote = quote, plan_match = in_plan,
                result = #breaks > 0 and ("contradicts canon: " .. table.concat(breaks, "; ")) or (
                  (#pev > 0 and not in_plan) and ("not in the plan for " .. p.beat) or nil) })
          end
        end
      elseif it.kind == "fact" then
        state_fact(p, it, quote)
      elseif it.kind == "knows" then
        local holder = trim(it.holder)
        local fbody = trim(it.fact)
        local hid = holder:lower() == "reader" and sm.READER or nil
        if not hid and holder ~= "" then hid = use_name(p, holder, "character", quote) end
        local f = fbody:match("^F%d+$") and sm.fact(book, fbody) or fact_by_body(book, fbody, "canon")
        local fq
        if not f then
          -- a fact this run proposed: the learning is resolved when it is accepted
          local nb = qnorm(fbody):gsub("[%.%s]+$", "")
          for _, r in ipairs(sm.q([[SELECT id, payload FROM st_proposal WHERE book = ? AND kind = 'fact' AND action = 'add'
                                    AND status = 'pending']], { book })) do
            local ok, pl = pcall(json.decode, r.payload)
            if ok and pl.body and qnorm(pl.body):gsub("[%.%s]+$", "") == nb then fq = r.id end
          end
        end
        -- new, and not listed as a fact as well: known, so it is true
        if not f and not fq and it.how ~= "rumour" and fbody ~= "" and not fbody:match("^F%d+$") then
          local _, about = require("story.canoncheck").named(book, fbody)
          fq = state_fact(p, { body = fbody, subject = about[1] }, quote)
        end
        if (hid or holder ~= "") and (f or fq) and t then
          local at = hid == sm.READER and pos or t
          local already = false
          if f and hid then
            for _, k in ipairs(sm.known(book, hid, at)) do if k.fact == f.id then already = true end end
          end
          if already then
            stats.present = stats.present + 1
          else
            if f and hid == sm.READER and f.withhold_until and pos and f.withhold_until > pos then
              finding(p, { kind = "reader-early", key = "reader-early:" .. p.id .. ":" .. f.id, severity = "error",
                message = string.format("%s tells the reader %s at pos %s; canon withholds it until pos %s", p.id, f.id,
                  tostring(pos), tostring(f.withhold_until)),
                remedy = "cut the reveal from " .. p.id .. " (story edit run op=fix) or move the withholding" })
            elseif f and hid and f.valid_from and f.valid_from > t then
              finding(p, { kind = "knows-early", key = "knows-early:" .. p.id .. ":" .. f.id, severity = "error",
                message = string.format("%s has %s learn %s at t=%s; it is not true until t=%s", p.id, holder, f.id,
                  tostring(t), tostring(f.valid_from)), remedy = "move the learning or the fact's start" })
            end
            if p.beat and f and hid then saw(p, hid .. "|" .. f.id) end
            local _, pkn = planned_for(book, p.beat)
            local in_plan
            for _, x in ipairs(pkn) do if f and hid and x.key == hid .. "|" .. f.id then in_plan = x.id end end
            local how = sm.HOW[it.how or ""] and it.how or "witnessed"
            local from = trim(it.from)
            if from ~= "" then use_name(p, from, "character", quote) end
            propose(p, "knows", "add", { holder = hid or holder, fact = f and f.id or nil, fact_proposal = fq,
                t = t, pos = pos, how = how, from = from ~= "" and from or nil, source = ctx.path .. ":" .. p.first,
                realizes = in_plan and { in_plan } or nil },
              string.format("%s learns %s", holder, f and (f.id .. " (" .. f.body .. ")") or (fq .. " (" .. fbody .. ")")),
              { quote = quote, plan_match = in_plan ~= nil })
          end
        else
          stats.dropped = stats.dropped + 1
        end
      end
    end
  end

  -- POV leaks: the POV acting on what they do not know yet
  for _, l in ipairs(M.pov_leaks(ctx, paras)) do
    finding(l.para, { kind = "pov-leak", key = "pov-leak:" .. l.para.id .. ":" .. l.fact.id, severity = "error",
      message = string.format("%s is told from %s at t=%s, who does not know %s yet (%s)%s", l.para.id, l.pov.id,
        tostring(l.t), l.fact.id, l.fact.body, l.quote and (": \"" .. l.quote .. "\"") or (" -- " .. l.how)),
      remedy = "cut it from " .. l.para.id .. " (story edit run op=fix span=" .. l.para.id .. ") or have "
        .. l.pov.id .. " learn " .. l.fact.id .. " first" })
  end

  -- plan-missing: a beat whose every paragraph is read -- in this run, or
  -- before it at the text it has now (what those showed is on their anchor)
  local beats = {}
  for _, p in ipairs(paras) do if p.beat then beats[p.beat] = beats[p.beat] or p end end
  for beat, _ in pairs(beats) do
    local all_read, last, seen = true, nil, {}
    for _, q in ipairs(ctx.all_paras or paras) do
      if q.beat == beat then
        if found[q.id] then
          for k in pairs(seen_plan[q.id] or {}) do seen[k] = true end
        elseif q.x == q.h then
          for _, k in ipairs(q.seen or {}) do seen[k] = true end
        else
          all_read = false
        end
        last = q
      end
    end
    if all_read and last then
      -- the beat is judged afresh: earlier verdicts on its other paragraphs go
      for _, q in ipairs(ctx.all_paras or paras) do
        if q.beat == beat and st.findings[q.id] and not found[q.id] then
          local keep = {}
          for _, f in ipairs(st.findings[q.id]) do
            if f.kind ~= "plan-missing" then keep[#keep + 1] = f end
          end
          st.findings[q.id] = #keep > 0 and keep or nil
        end
      end
      -- a paragraph read before keeps its other findings beside the verdict
      if not found[last.id] then
        local keep = {}
        for _, f in ipairs(st.findings[last.id] or {}) do keep[#keep + 1] = f end
        found[last.id] = keep
      end
      local pev, pkn = planned_for(book, beat)
      for _, x in ipairs(pev) do
        if not seen[x.key] then
          finding(last, { kind = "plan-missing", key = "plan-missing:" .. beat .. ":" .. x.event .. ":" .. sm.slug(x.text),
            severity = "warning", message = string.format("%s plans '%s' (%s); its paragraphs do not show it", beat, x.text, x.event),
            remedy = "write it (story edit run op=lengthen span=" .. last.id .. ") or drop it from the plan" })
        end
      end
      for _, x in ipairs(pkn) do
        if not seen[x.key] then
          finding(last, { kind = "plan-missing", key = "plan-missing:" .. beat .. ":" .. x.id, severity = "warning",
            message = string.format("%s plans '%s' (%s); its paragraphs do not show it", beat, x.text, x.id),
            remedy = "show it on the page or drop it from the plan" })
        end
      end
    end
  end

  -- the paragraphs are read: remember at which text, what they showed of the
  -- plan, and what was wrong
  for _, p in ipairs(paras) do
    local _, r = an.where(b, p.id, st)
    if r then
      r.x = p.h
      local ks = {}
      for k in pairs(seen_plan[p.id] or {}) do ks[#ks + 1] = k end
      table.sort(ks)
      r.seen = #ks > 0 and ks or nil
    end
  end
  for id, fs in pairs(found) do st.findings[id] = #fs > 0 and fs or nil end
  an.save(b, st)
  return stats
end

-- ---- events covered ----------------------------------------------------------------------------------------------
-- Did a beat's paragraphs show everything the beat planned? Judged only when
-- every one of them has been read at its current text. -> nil (not judged:
-- unread paragraphs, or nothing planned) | { missing = { message }, planned = n }
function M.coverage(b, path, beat)
  local paras, _, _, st = an.anchored(b, path)
  if not paras or not beat then return nil end
  local any, missing = false, {}
  for _, p in ipairs(paras) do
    if p.beat == beat then
      any = true
      if p.x ~= p.h then return nil end
      for _, f in ipairs(st.findings[p.id] or {}) do
        if f.kind == "plan-missing" then missing[#missing + 1] = f.message end
      end
    end
  end
  if not any then return nil end
  local pev, pkn = planned_for(b.name, beat)
  if #pev + #pkn == 0 and #missing == 0 then return nil end
  return { missing = missing, planned = #pev + #pkn }
end

-- ---- accept: links and the plan follow the canon change ----------------------------------------------------------
-- A learning of a fact proposed in the same extraction names the proposal; by
-- the time it is accepted (proposals apply in id order) the fact has its id.
local knows_add = sm.APPLY["knows.add"]
sm.APPLY["knows.add"] = function(book, p, via)
  if not p.fact and p.fact_proposal then
    local r = sm.q("SELECT status, result FROM st_proposal WHERE book = ? AND id = ?", { book, p.fact_proposal })[1]
    if not r or r.status ~= "accepted" then
      return nil, "the fact it learns (" .. tostring(p.fact_proposal) .. ") is not accepted yet"
    end
    p.fact = tostring(r.result):match("^(F%d+)")
  end
  return knows_add(book, p, via)
end

sm.ON_ACCEPT[#sm.ON_ACCEPT + 1] = function(book, row, payload, res, opts)
  if row.action ~= "add" or type(payload) ~= "table" then return end
  if row.kind == "knows" then
    for _, pk in ipairs(payload.realizes or {}) do
      bog.db:run("UPDATE st_knows SET status = 'written' WHERE book = ? AND id = ? AND status = 'planned'", { book, pk })
    end
    return
  end
  if row.kind ~= "event" then return end
  local ev = tostring(res):match("^(E%d+)")
  if not ev then return end
  for _, pe in ipairs(payload.realizes or {}) do
    bog.db:run("UPDATE st_event SET status = 'written' WHERE book = ? AND id = ? AND status = 'planned'", { book, pe })
  end
  if payload.anchor and opts and opts.root then
    local b = { root = opts.root, name = book }
    local st = an.load(b)
    an.link(st, payload.anchor, ev)
    an.save(b, st)
  end
end

-- ---- running it ---------------------------------------------------------------------------------------------------
local function caller(a)
  return function(user, system)
    return require("story.draft").model_impl(system or M.SYSTEM, user,
      { model = a and a.model, max_tokens = system and 400 or 4000 })
  end
end
M.caller = caller

local function open(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  return b
end

-- The paragraphs to read: a span, all, or those changed since last read.
-- a.ids = { [anchor] = true } reads just those.
local function pick(paras, a)
  if a.ids then
    local out = {}
    for _, p in ipairs(paras) do if a.ids[p.id] then out[#out + 1] = p end end
    return out
  end
  if a.span and tostring(a.span):match("%S") then
    local x, y = tostring(a.span):upper():match("^%s*(A%d+)%s*%-?%s*(A?%d*)%s*$")
    if not x then return nil, "span= is an anchor or a range, e.g. A3 or A3-A5" end
    if y == "" then y = x elseif not y:match("^A") then y = "A" .. y end
    local out, on = {}, false
    for _, p in ipairs(paras) do
      if p.id == x then on = true end
      if on then out[#out + 1] = p end
      if p.id == y then on = false end
    end
    if #out == 0 then return nil, "no anchor " .. x .. " in this chapter" end
    return out
  end
  local out = {}
  for _, p in ipairs(paras) do if a.all or p.x ~= p.h then out[#out + 1] = p end end
  return out
end

local function summary_line(label, s)
  return string.format("%s: read %d paragraph(s); %d proposal(s), %d already canon, %d dropped (no evidence or "
    .. "unusable)%s, %d finding(s)%s", label, s.read, s.proposed, s.present, s.dropped,
    s.bad > 0 and (", " .. s.bad .. " unreadable line(s)") or "", s.findings,
    s.guessed_t and "; no scene, so story time is the chapter number" or "")
    .. ((s.aliases or 0) > 0 and string.format("; %d alias(es) confirmed", s.aliases) or "")
    .. ((s.checks or 0) > 0 and string.format("; %d model check(s)", s.checks) or "")
    .. ((s.cut or 0) > 0 and string.format(", %d of them cut off at the token limit and not counted", s.cut) or "")
end

-- Extract a chapter's paragraphs (opts.span/ids/all as for `pick`). -> report | nil, err
function M.chapter(b, path, call, opts)
  opts = opts or {}
  path = an.rel(b, path)
  local paras, err = an.anchored(b, path)
  if not paras then return nil, err end
  local todo, pe = pick(paras, opts)
  if not todo then return nil, pe end
  local n = opts.n or chapter_of(b, path)
  local ctx = { b = b, path = path, n = n, call = call, known = opts.known or known_names(b.name), all_paras = paras }
  -- the model checks ask in a fresh context with their own system prompt; one
  -- that was cut off found nothing out, and the summary says how many were
  if opts.checks ~= false then
    ctx.check = function(user)
      local ans, stop = call(user, M.CHECK_SYSTEM)
      if dec.cut(stop) then
        ctx.stats.cut = (ctx.stats.cut or 0) + 1
        error(dec.CUT, 0)
      end
      return ans, stop
    end
  end
  local total = { read = 0, proposed = 0, present = 0, dropped = 0, bad = 0, findings = 0 }
  local chunk = math.max(1, math.floor(tonumber(opts.chunk) or M.CHUNK))
  for i = 1, #todo, chunk do
    local part = {}
    for k = i, math.min(i + chunk - 1, #todo) do part[#part + 1] = todo[k] end
    local s, se = M.extract(ctx, part)
    if not s then return nil, se end
    for k, v in pairs(s) do
      if type(v) == "number" then total[k] = (total[k] or 0) + v elseif v then total[k] = v end
    end
  end
  if not opts.no_export then sm.export(b.name, b.root) end
  return total, ctx
end

local function findings_text(b, path)
  local st = an.load(b)
  local out = {}
  for _, r in ipairs(st.files[path] or {}) do
    for _, f in ipairs(st.findings[r.id] or {}) do
      out[#out + 1] = string.format("  [%s] %s  %s", f.severity, f.key, f.message)
    end
  end
  return out
end

-- After a draft write: extract the chapter's new paragraphs when the book
-- asks for it ("extract": "after_write" in its manifest), else say how many
-- are waiting. -> a report line or nil
function M.after_write(b, path, opts)
  local paras = an.anchored(b, path)
  if not paras then return nil end
  local waiting = 0
  for _, p in ipairs(paras) do if p.x ~= p.h then waiting = waiting + 1 end end
  if waiting == 0 then return nil end
  local n = chapter_of(b, an.rel(b, path))
  if b.m.extract ~= "after_write" then
    return string.format("Extraction: %d paragraph(s) not read back yet (story extract run n=%s).", waiting, tostring(n or ""))
  end
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
  local s, e = M.chapter(b, path, caller(opts), {})
  if not s then return "Extraction failed: " .. tostring(e) end
  local out = { summary_line("Extracted", s) }
  for _, l in ipairs(findings_text(b, an.rel(b, path))) do out[#out + 1] = l end
  return table.concat(out, "\n")
end

local function target_path(b, a)
  local ed = require("story.edit")
  return ed.resolve_path(b, a)
end

local function extract_run(a)
  local b, e = open(a); if not b then return E(e) end
  local path, pe = target_path(b, a)
  if not path then return E(pe) end
  local s, err = M.chapter(b, path, caller(a), { span = a.span, all = a.all == true, chunk = a.chunk, checks = a.checks })
  if not s then return E(err) end
  if s.read == 0 then return path .. ": every paragraph has been read since it last changed (all=true to read again)." end
  local out = { summary_line(path, s) }
  for _, l in ipairs(findings_text(b, path)) do out[#out + 1] = l end
  if s.proposed > 0 then
    out[#out + 1] = string.format("Review: /story proposal list group=%s   accept: /story proposal accept group=%s",
      grp_of(chapter_of(b, path), path), grp_of(chapter_of(b, path), path))
  end
  return table.concat(out, "\n")
end

local function extract_status(a)
  local b, e = open(a); if not b then return E(e) end
  local path, pe = target_path(b, a)
  if not path then return E(pe) end
  local paras, err = an.anchored(b, path)
  if not paras then return E(err) end
  local out, waiting = {}, 0
  for _, p in ipairs(paras) do
    local state = p.x == nil and "unread" or (p.x ~= p.h and "changed" or "read")
    if state ~= "read" then waiting = waiting + 1 end
    out[#out + 1] = string.format("  %-5s %-7s %s", p.id, state, (p.text:gsub("%s+", " ")):sub(1, 70))
  end
  table.insert(out, 1, string.format("%s: %d paragraph(s), %d to read", path, #paras, waiting))
  for _, l in ipairs(findings_text(b, path)) do out[#out + 1] = l end
  return table.concat(out, "\n")
end

-- Every chapter, in order, one known-names table across them all.
local function extract_import(a)
  local b, e = open(a); if not b then return E(e) end
  si.fresh(b)
  local from, to = tonumber(a.from), tonumber(a.to)
  local chs = {}
  for _, c in ipairs(si.chapters(b)) do
    if (not from or c.n >= from) and (not to or c.n <= to) then chs[#chs + 1] = c end
  end
  if #chs == 0 then return E("no chapters to import (check the manifest's manuscript glob: story book check_layout)") end
  if a.dry_run then
    local out = { string.format("Would read %d chapter(s):", #chs) }
    for _, c in ipairs(chs) do
      local paras = an.anchored(b, c.path) or {}
      local todo = pick(paras, { all = a.all == true }) or {}
      out[#out + 1] = string.format("  ch %-3s %-30s %d paragraph(s), %d to read", tostring(c.n), c.path, #paras, #todo)
    end
    return table.concat(out, "\n")
  end
  local known = known_names(b.name)
  local call = caller(a)
  local out, total = {}, { read = 0, proposed = 0, present = 0, dropped = 0, bad = 0, findings = 0 }
  for _, c in ipairs(chs) do
    local s, err = M.chapter(b, c.path, call, { all = a.all == true, chunk = a.chunk, known = known, checks = a.checks })
    if not s then
      out[#out + 1] = string.format("  ch %s: stopped -- %s", tostring(c.n), tostring(err))
      break
    end
    for k, v in pairs(s) do if type(v) == "number" then total[k] = (total[k] or 0) + v end end
    out[#out + 1] = "  " .. summary_line("ch " .. tostring(c.n), s)
  end
  table.insert(out, 1, summary_line(string.format("Imported %d chapter(s)", #chs), total))
  out[#out + 1] = "Everything is a proposal, grouped by chapter: /story proposal list, then accept a chapter at a time "
    .. "(/story proposal accept group=ch01). Planning docs come in through /story canon import path=."
  return table.concat(out, "\n")
end

M.ACTIONS = { extract = { run = extract_run, status = extract_status, import = extract_import } }
M.DEFAULT = { extract = "status" }
M.DESCRIPTION = "WRITE-BACK: extract run n= [span=A3-A5] [all=true] [chunk=] (reads the chapter's changed paragraphs back into "
  .. "the model: entities, events, facts, knowledge, each anchored to its paragraph with a quote; all arrive as "
  .. "PROPOSALS marked 'in plan' when the beat planned them; plan-missing, contradicts-canon, retconned-on-page, "
  .. "reader-early, contradicts-fact, pov-leak findings go to detect run; unknown names are checked against known "
  .. "entities first, BM25 then a model yes/no) | extract status n= | extract import [from= to= chunk=] (every chapter "
  .. "of an existing book). checks=false skips the model checks."
M.PROPS = {
  span = { type = "string", description = "edit run / extract run: an anchor or range like A3-A5" },
  all = { type = "boolean", description = "extract: read every paragraph again, not only changed ones; proposal accept: all pending" },
  from = { type = "integer", description = "extract import: first chapter" },
  to = { type = "integer", description = "extract import: last chapter" },
  chunk = { type = "integer", description = "extract: paragraphs per model call (default 12)" },
  checks = { type = "boolean", description = "extract: false skips the model checks (alias yes/no, canon fact, POV leak)" },
}

return M
