-- toolindex.lua -- hybrid tool retrieval: what tool_search and programs
-- (tools.search / tools.describe inside the generated-tool environment) use to
-- find a tool by what it does.
--
-- Term overlap alone misses the commonest query shapes: a plural or a
-- different verb form ("renders" vs "render"), and a synonym ("photo" for an
-- image tool). So ranking is three steps:
--
--   1. Two candidate lists. A LEXICAL list from an FTS5 index (porter-stemmed,
--      bm25 weighted name words > description > parameter text), and, when a
--      host has set an embedder, a VECTOR list by cosine similarity. The index
--      is private (an in-memory database, not the user's store): it is a
--      derived cache of the live registry, rebuilt when the catalog changes.
--   2. Strong-before-weak fusion. The list whose top hit matched a query word
--      in a tool NAME is the strong one: a name hit is the best evidence there
--      is. Otherwise the vector list is strong (the words only touched
--      descriptions, which is where synonyms fail lexically). Weighted
--      reciprocal-rank fusion then puts the strong list's order first while
--      still letting a tool both lists found rise.
--   3. A rerank on rare name words. A query word that matches a word in a
--      tool's name earns a bonus by how rare that word is among names, so
--      "blender" (two tools) decides more than "execute" (hundreds).
--
-- The embedder is a hook, not a dependency: set_embedder(fn), where
-- fn(texts) -> { vector, ... } or nil. lua/embedsource.lua sets one when the
-- user configured a source. With none set (the default) ranking is lexical +
-- rerank, which tests/toolsearch_eval.lua holds to a hit@10 floor.
local M = {}

M.LIST = 50        -- candidates taken from each list before fusion
M.RRF_K = 10       -- reciprocal-rank constant: small, so rank 1 vs 5 matters
M.STRONG = 1.0     -- fusion weights
M.WEAK = 0.5
M.RARE = 0.012     -- rerank bonus per unit of idf for a matched name word
M.SIG_BYTES = 512  -- one-line signature cap (query-mode results)

local STOP = {}
for w in ("the and for with that this from into your you are can will what when "
  .. "how why use using please just make need want some any all not but have has "
  .. "was were been them then than there here also about which would could should "
  .. "does did done its out get one two tool tools"):gmatch("%S+") do STOP[w] = true end

-- query words: lowercase alphanumerics, 2+ chars, no stop words
local function qwords(text)
  local out, seen = {}, {}
  for w in tostring(text or ""):lower():gmatch("[%w]+") do
    if #w >= 2 and not STOP[w] and not seen[w] then seen[w] = true; out[#out + 1] = w end
  end
  return out
end
M.words = qwords

-- name words: split on punctuation and camelCase ("mcp__gh__createIssue" ->
-- mcp gh create issue)
local function name_words(name)
  local s = tostring(name or ""):gsub("(%l)(%u)", "%1 %2"):lower()
  local out = {}
  for w in s:gmatch("[%w]+") do out[#out + 1] = w end
  return out
end
M.name_words = name_words

-- A crude stem for matching query words against name words in the rerank:
-- FTS5's porter stemmer does the lexical list, this only has to line up
-- "renders"/"render" and "issues"/"issue".
local function stem(w)
  if #w > 5 and w:sub(-3) == "ing" then return w:sub(1, -4) end
  if #w > 4 and w:sub(-2) == "ed" then return w:sub(1, -3) end
  if #w > 4 and w:sub(-2) == "es" and not w:find("[aeiou]ses$") then return w:sub(1, -3) end
  if #w > 3 and w:sub(-1) == "s" and w:sub(-2) ~= "ss" then return w:sub(1, -2) end
  return w
end
M.stem = stem

-- ---- signatures ----------------------------------------------------------
local function type_of(s, depth)
  if type(s) ~= "table" then return "any" end
  depth = depth or 0
  if type(s.enum) == "table" and #s.enum > 0 and #s.enum <= 6 then
    local parts = {}
    for i, v in ipairs(s.enum) do parts[i] = type(v) == "string" and string.format("%q", v) or tostring(v) end
    return table.concat(parts, "|")
  end
  local t = s.type
  if type(t) == "table" then t = t[1] end
  if t == "array" then return type_of(s.items, depth + 1) .. "[]" end
  if t == "object" then
    if depth >= 1 or type(s.properties) ~= "table" or next(s.properties) == nil then return "object" end
    local req, keys, parts = {}, {}, {}
    for _, r in ipairs(s.required or {}) do req[r] = true end
    for k in pairs(s.properties) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
      parts[#parts + 1] = k .. (req[k] and "" or "?") .. ": " .. type_of(s.properties[k], depth + 1)
    end
    return "{" .. table.concat(parts, ", ") .. "}"
  end
  return type(t) == "string" and t or "any"
end

local function first_sentence(s)
  s = tostring(s or ""):gsub("%s+", " "):match("^%s*(.-)%s*$")
  return s:match("^(.-%.)%s") or s
end

-- signature(def, name) -> "name(path: string, limit?: integer) -- Reads a file."
-- Required parameters first, in the schema's `required` order; the line is
-- capped at SIG_BYTES so a search result page stays bounded.
function M.signature(name, def)
  def = type(def) == "table" and def or {}
  local schema = type(def.input_schema) == "table" and def.input_schema or {}
  local props = type(schema.properties) == "table" and schema.properties or {}
  local req, parts, done = {}, {}, {}
  for _, r in ipairs(type(schema.required) == "table" and schema.required or {}) do
    if props[r] and not done[r] then
      done[r] = true; req[r] = true
      parts[#parts + 1] = r .. ": " .. type_of(props[r])
    end
  end
  local rest = {}
  for k in pairs(props) do if not done[k] then rest[#rest + 1] = k end end
  table.sort(rest)
  for _, k in ipairs(rest) do parts[#parts + 1] = k .. "?: " .. type_of(props[k]) end
  local line = name .. "(" .. table.concat(parts, ", ") .. ")"
  local desc = first_sentence(def.description)
  if desc ~= "" then line = line .. " -- " .. desc end
  if #line > M.SIG_BYTES then line = line:sub(1, M.SIG_BYTES - 3) .. "..." end
  return line
end

-- declaration(def, name) -> the tool's whole input type as text, for a caller
-- about to write the call: every field on its own line with its description,
-- and any object shape used more than once (or named with $ref) written once
-- as a named type above the tool and referred to by that name. The one-line
-- signature stops at the first level and SIG_BYTES; this does neither.
--
--   type Point = {
--     x: number
--     y: number
--   }
--   draw(args: {
--     from: Point -- where the line starts
--     to?: Point
--   })
M.DECL_DEPTH = 12

local function camel(s)
  local out = {}
  for w in tostring(s):gmatch("%w+") do out[#out + 1] = w:sub(1, 1):upper() .. w:sub(2) end
  local n = table.concat(out)
  if n == "" or n:match("^%d") then n = "T" .. n end
  return n
end

-- Two objects are the same type when they have the same shape, whatever their
-- descriptions say.
local function shape(s, depth)
  if type(s) ~= "table" then return tostring(s) end
  if depth > M.DECL_DEPTH then return "..." end
  local keys, parts = {}, {}
  for k in pairs(s) do if k ~= "description" and k ~= "title" then keys[#keys + 1] = k end end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do
    -- a property may itself be called description or title
    local v = s[k]
    if k == "properties" and type(v) == "table" then
      local ps, names = {}, {}
      for n in pairs(v) do names[#names + 1] = tostring(n) end
      table.sort(names)
      for i, n in ipairs(names) do ps[i] = string.format("%q", n) .. ":" .. shape(v[n], depth + 1) end
      parts[#parts + 1] = "properties{" .. table.concat(ps, ",") .. "}"
    else
      parts[#parts + 1] = tostring(k) .. "=" .. shape(v, depth + 1)
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function has_fields(s)
  return type(s) == "table" and type(s.properties) == "table" and next(s.properties) ~= nil
end

local COMBINE = { "anyOf", "oneOf", "allOf" }

function M.declaration(name, def)
  def = type(def) == "table" and def or {}
  local root = type(def.input_schema) == "table" and def.input_schema or {}
  local defs = type(root["$defs"]) == "table" and root["$defs"]
    or type(root.definitions) == "table" and root.definitions or {}

  -- first pass: how often each object shape occurs, and the name it was
  -- first seen under
  local count, hint, order = {}, {}, {}
  local function visit(s, as, depth)
    if type(s) ~= "table" or depth > M.DECL_DEPTH then return end
    if has_fields(s) and depth > 0 then
      local k = shape(s, 0)
      if not count[k] then count[k], hint[k] = 0, s.title or as; order[#order + 1] = k end
      count[k] = count[k] + 1
    end
    local names = {}
    for n in pairs(type(s.properties) == "table" and s.properties or {}) do names[#names + 1] = tostring(n) end
    table.sort(names)
    for _, n in ipairs(names) do visit(s.properties[n], n, depth + 1) end
    if type(s.items) == "table" then visit(s.items, (as:gsub("s$", "")), depth + 1) end
    if type(s.additionalProperties) == "table" then visit(s.additionalProperties, as, depth + 1) end
    for _, c in ipairs(COMBINE) do
      for _, alt in ipairs(type(s[c]) == "table" and s[c] or {}) do visit(alt, as, depth + 1) end
    end
  end
  visit(root, "Args", 0)

  local taken, named, types = {}, {}, {}
  local function fresh(want)
    local n, i = camel(want), 2
    local base = n
    while taken[n] do n = base .. i; i = i + 1 end
    taken[n] = true
    return n
  end
  local write
  local function declare(key, want, s)
    if named[key] then return named[key] end
    local n = fresh(want)
    named[key] = n
    local slot = #types + 1
    types[slot] = false              -- its own fields may add types after it
    types[slot] = "type " .. n .. " = " .. write(s, 0, true)
    return n
  end

  local function comment(s)
    local d = type(s) == "table" and s.description
    d = type(d) == "string" and d:gsub("%s+", " "):match("^ ?(.-) ?$") or ""
    return d ~= "" and (" -- " .. d) or ""
  end

  function write(s, depth, inline)
    if type(s) ~= "table" then return "any" end
    if depth > M.DECL_DEPTH then return "any" end
    local ref = type(s["$ref"]) == "string" and s["$ref"]:match("([^/]+)$")
    if ref then
      if type(defs[ref]) ~= "table" then return "any" end
      return declare("$ref " .. ref, ref, defs[ref])
    end
    if type(s.enum) == "table" and #s.enum > 0 then
      local parts = {}
      for i, v in ipairs(s.enum) do parts[i] = type(v) == "string" and string.format("%q", v) or tostring(v) end
      return table.concat(parts, "|")
    end
    if s.const ~= nil then return type(s.const) == "string" and string.format("%q", s.const) or tostring(s.const) end
    if has_fields(s) then
      if not inline then
        local k = shape(s, 0)
        if (count[k] or 0) > 1 then return declare(k, hint[k], s) end
      end
      local req, keys, rest, pad = {}, {}, {}, string.rep("  ", depth + 1)
      for _, r in ipairs(type(s.required) == "table" and s.required or {}) do
        if s.properties[r] ~= nil and not req[r] then req[r] = true; keys[#keys + 1] = r end
      end
      for k in pairs(s.properties) do if not req[k] then rest[#rest + 1] = k end end
      table.sort(rest)
      for _, k in ipairs(rest) do keys[#keys + 1] = k end
      local lines = { "{" }
      for _, k in ipairs(keys) do
        local p = s.properties[k]
        lines[#lines + 1] = pad .. k .. (req[k] and "" or "?") .. ": " .. write(p, depth + 1) .. comment(p)
      end
      lines[#lines + 1] = string.rep("  ", depth) .. "}"
      return table.concat(lines, "\n")
    end
    for _, c in ipairs(COMBINE) do
      if type(s[c]) == "table" and #s[c] > 0 then
        local parts = {}
        for i, alt in ipairs(s[c]) do parts[i] = write(alt, depth) end
        return table.concat(parts, c == "allOf" and " & " or " | ")
      end
    end
    local function one(t)
      if t == "array" then
        local item = write(s.items, depth)
        if item:find("[|&]") and not item:find("^{") then item = "(" .. item .. ")" end
        return item .. "[]"
      end
      if t == "object" then
        if type(s.additionalProperties) == "table" then
          return "{[string]: " .. write(s.additionalProperties, depth) .. "}"
        end
        return "object"
      end
      return type(t) == "string" and t or "any"
    end
    if type(s.type) == "table" then
      local parts = {}
      for i, t in ipairs(s.type) do parts[i] = one(t) end
      return #parts > 0 and table.concat(parts, "|") or "any"
    end
    return one(s.type)
  end

  local call = name .. "(" .. (has_fields(root) and ("args: " .. write(root, 0, true)) or "") .. ")"
  types[#types + 1] = call
  return table.concat(types, "\n")
end

-- ---- the index -------------------------------------------------------------
local function params_text(def)
  local schema = type(def.input_schema) == "table" and def.input_schema or {}
  local out = {}
  for k, p in pairs(type(schema.properties) == "table" and schema.properties or {}) do
    out[#out + 1] = tostring(k):gsub("_", " ")
    if type(p) == "table" and type(p.description) == "string" then out[#out + 1] = p.description end
  end
  table.sort(out)
  return table.concat(out, " ")
end

local function catalog_key(cat)
  local parts = {}
  for i, c in ipairs(cat) do
    parts[i] = c.name .. "\1" .. #tostring(c.description or "")
  end
  return table.concat(parts, "\2")
end

local cache = { key = nil }
local embedder

-- set_embedder(fn|nil): fn(texts, what) -> array of numeric vectors (one per
-- text) or nil when the backend is unavailable; what is "documents" or "query".
-- For documents it may answer the ones it has, with partial = true: a tool
-- without a vector is found by its words, and the rest are asked for again
-- after PARTIAL_S. Clears cached document vectors.
M.PARTIAL_S = 10
function M.set_embedder(fn)
  embedder = fn
  cache.vec, cache.vec_failed, cache.vec_again = nil, nil, nil
end
-- what is embedded of a tool
function M.document(c)
  return table.concat(name_words(c.name), " ") .. ": " .. tostring(c.description or "")
end
function M.embedder() return embedder end

local function build(cat)
  local key = catalog_key(cat)
  if cache.key == key and cache.conn then return cache end
  if cache.conn then pcall(cache.conn.close, cache.conn) end
  local conn = assert(db.open(":memory:"))
  assert(conn:exec("CREATE VIRTUAL TABLE t USING fts5(words, description, params, "
    .. "tokenize='porter unicode61')"))
  local df, N, by, nw = {}, #cat, {}, {}
  for i, c in ipairs(cat) do
    local ws = name_words(c.name)
    assert(conn:run("INSERT INTO t(rowid, words, description, params) VALUES(?,?,?,?)",
      { i, table.concat(ws, " "), tostring(c.description or ""), params_text(c) }))
    local set = {}
    for _, w in ipairs(ws) do set[stem(w)] = true end
    for w in pairs(set) do df[w] = (df[w] or 0) + 1 end
    by[c.name] = i
    nw[i] = set
  end
  cache = { key = key, conn = conn, cat = cat, df = df, N = N, by = by, nw = nw }
  return cache
end

local function lexical(ix, words)
  if #words == 0 then return {} end
  local q = {}
  for i, w in ipairs(words) do q[i] = '"' .. w .. '"' end
  local rows = ix.conn:query("SELECT rowid AS id FROM t WHERE t MATCH ? "
    .. "ORDER BY bm25(t, 6.0, 2.0, 1.0) LIMIT ?", { table.concat(q, " OR "), M.LIST }) or {}
  local out = {}
  for i, r in ipairs(rows) do out[i] = r.id end
  return out
end

local function cosine(a, b)
  local dot, na, nb = 0, 0, 0
  for i = 1, math.min(#a, #b) do
    dot = dot + a[i] * b[i]; na = na + a[i] * a[i]; nb = nb + b[i] * b[i]
  end
  if na == 0 or nb == 0 then return 0 end
  return dot / math.sqrt(na * nb)
end

local function vector(ix, text)
  if not embedder or ix.vec_failed then return {} end
  if not ix.vec or ix.vec_again and os.time() >= ix.vec_again then
    local texts, n = {}, 0
    for i, c in ipairs(ix.cat) do texts[i] = M.document(c) end
    local ok, vs = pcall(embedder, texts, "documents")
    local partial = ok and type(vs) == "table" and vs.partial == true
    if not ok or type(vs) ~= "table" or (#vs ~= #texts and not partial) then ix.vec_failed = true; return {} end
    for i = 1, #texts do if vs[i] then n = n + 1 end end
    ix.vec, ix.vec_again = vs, partial and n < #texts and os.time() + M.PARTIAL_S or nil
    if n == 0 then return {} end
  end
  -- held here: the embedder may wait, and set_embedder clears the cache
  local vecs = ix.vec
  local ok, qv = pcall(embedder, { text }, "query")
  qv = ok and type(qv) == "table" and qv[1] or nil
  if type(qv) ~= "table" then return {} end
  local scored = {}
  for i = 1, #ix.cat do
    local s = vecs[i] and cosine(qv, vecs[i]) or 0
    if s > 0 then scored[#scored + 1] = { id = i, s = s } end
  end
  table.sort(scored, function(x, y) if x.s ~= y.s then return x.s > y.s end return x.id < y.id end)
  local out = {}
  for i = 1, math.min(M.LIST, #scored) do out[i] = scored[i].id end
  return out
end

-- name_hit(ix, id, qstems) -> sum of idf over query words found in the name
local function name_hit(ix, id, qstems)
  local s = 0
  for _, w in ipairs(qstems) do
    if ix.nw[id][w] then s = s + math.log((ix.N + 1) / (ix.df[w] or 1)) end
  end
  return s
end

-- rank(cat, query) -> ordered list of { name=, score= }
--   cat: array of { name=, description=, input_schema= }
function M.rank(cat, query)
  if type(cat) ~= "table" or #cat == 0 then return {} end
  local ix = build(cat)
  local words = qwords(query)
  local qstems = {}
  for i, w in ipairs(words) do qstems[i] = stem(w) end
  local L = lexical(ix, words)
  local V = vector(ix, tostring(query or ""))
  -- which list is strong: lexical when its top hit is a name hit
  local lex_strong = #V == 0 or (L[1] ~= nil and name_hit(ix, L[1], qstems) > 0)
  local ws_l = lex_strong and M.STRONG or M.WEAK
  local ws_v = lex_strong and M.WEAK or M.STRONG
  local score = {}
  for r, id in ipairs(L) do score[id] = (score[id] or 0) + ws_l / (M.RRF_K + r) end
  for r, id in ipairs(V) do score[id] = (score[id] or 0) + ws_v / (M.RRF_K + r) end
  -- an exact name always wins; a rare word in the name lifts a tool
  local exact = ix.by[tostring(query or ""):match("^%s*(.-)%s*$")]
  if exact then score[exact] = (score[exact] or 0) + 10 end
  local out = {}
  for id, s in pairs(score) do
    s = s + M.RARE * name_hit(ix, id, qstems)
    out[#out + 1] = { name = ix.cat[id].name, score = s }
  end
  table.sort(out, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.name < b.name
  end)
  return out
end

-- ---- the program-facing surface ----------------------------------------------
-- The registry as a catalog, filtered by `visible(name)` (policy: a tool this
-- caller may not run is not listed, and describing it answers "not found", so
-- search does not reveal what policy hides).
function M.registry_catalog(visible)
  local tools = bog.tools
  local cat = {}
  for _, name in ipairs(tools.names()) do
    local d = tools.registry[name]
    if d and (not visible or visible(name)) then
      cat[#cat + 1] = { name = name, description = d.description or "", input_schema = d.input_schema }
    end
  end
  return cat
end

local function bounded_int(v, default, lo, hi)
  v = math.tointeger(tonumber(v)) or default
  if v < lo then v = lo end
  if v > hi then v = hi end
  return v
end

-- What a caller choosing between a saved tool and a provider tool needs to
-- know about the saved one (BBONE-141): where it lives, which revision is
-- live, how often it ran and failed, and whether the repository has moved
-- since it was written. nil for every tool that is not model-authored.
local function saved_info(name, d, stats)
  if not d or not d.body then return nil end
  local info = { scope = d.scope or "session", revision = d.revision, calls = 0, failures = 0 }
  local st = stats and stats[name .. "\0" .. info.scope]
  if st then
    info.calls, info.failures = st.calls or 0, st.failures or 0
    info.last_used = st.last_used
  end
  local okn, note = pcall(bog.tools.stale_note, name, d)
  if okn and note then info.stale = note end
  return info
end

local function usage_stats()
  local store = bog.store
  if not bog.db or not store or not store.tool_stats then return nil end
  local okq, rows = pcall(store.tool_stats, bog.tools.repo_root and bog.tools.repo_root() or "")
  if not okq or type(rows) ~= "table" then return nil end
  local by = {}
  for _, r in ipairs(rows) do by[r.name .. "\0" .. (r.scope or "")] = r end
  return by
end

-- call_form(name, def) -> "name(path, limit?)": the arguments by name alone.
function M.call_form(name, def)
  local sig = M.signature(name, { input_schema = type(def) == "table" and def.input_schema or nil })
  local inside = sig:match("^[^(]*%((.*)%)$")
  if not inside then return name .. "(...)" end -- cut at SIG_BYTES
  local args = {}
  for arg in (", " .. inside):gmatch(", ([%w_%-%.]+%??):") do args[#args + 1] = arg end
  return name .. "(" .. table.concat(args, ", ") .. ")"
end

function M.listing(opts, visible)
  local limit, offset = bounded_int(opts.limit, 100, 1, 200), bounded_int(opts.offset, 0, 0, 100000)
  local cat = M.registry_catalog(visible)
  table.sort(cat, function(a, b) return a.name < b.name end)
  local results = {}
  for i = offset + 1, math.min(#cat, offset + limit) do
    results[#results + 1] = { name = cat[i].name, signature = M.call_form(cat[i].name, cat[i]) }
  end
  return { query = "", total = #cat, offset = offset, results = results }
end

-- search(query, opts, visible) -> { query=, total=, offset=, results = {
--   { name=, signature=, score=, saved=? }, ... } }
-- opts.limit (default 10, at most 50), opts.offset (default 0). `saved` is
-- set on tools a model wrote (saved_info above), so they rank in the same list
-- as provider tools but are told apart.
--
-- With no query, or an empty one, it lists the tools instead: it is the first
-- thing a model asks. By name, each with its call and no description (default
-- limit 100, at most 200).
function M.search(query, opts, visible)
  opts = type(opts) == "table" and opts or {}
  if query == nil or type(query) == "string" and not query:find("%S") then
    return M.listing(opts, visible)
  end
  if type(query) ~= "string" then
    error("Tool error: [validation_error] tools.search takes a query string, not a " .. type(query), 0)
  end
  local limit = bounded_int(opts.limit, 10, 1, 50)
  local offset = bounded_int(opts.offset, 0, 0, 100000)
  local cat = M.registry_catalog(visible)
  local by = {}
  for _, c in ipairs(cat) do by[c.name] = c end
  local ranked = M.rank(cat, query)
  local results = {}
  local stats
  for i = offset + 1, math.min(#ranked, offset + limit) do
    local r = ranked[i]
    local d = bog.tools.registry[r.name]
    if d and d.body and stats == nil then stats = usage_stats() or false end
    results[#results + 1] = { name = r.name, signature = M.signature(r.name, by[r.name]),
      score = math.floor(r.score * 10000 + 0.5) / 10000, saved = saved_info(r.name, d, stats or nil) }
  end
  return { query = query, total = #ranked, offset = offset, results = results }
end

-- describe(paths, visible) -> { { name=, description=, signature=,
--   declaration=, input_schema= } | { name=, error="not found" }, ... } in the order asked.
function M.describe(paths, visible)
  if type(paths) == "string" then paths = { paths } end
  if type(paths) ~= "table" then
    error("Tool error: [validation_error] tools.describe needs a name or a list of names", 0)
  end
  local tools = bog.tools
  local live = {}
  for _, n in ipairs(tools.names()) do live[n] = true end
  local out = {}
  for i, n in ipairs(paths) do
    if i > 50 then break end
    n = tostring(n)
    local d = live[n] and tools.registry[n]
    if d and (not visible or visible(n)) then
      out[#out + 1] = { name = n, description = d.description or "",
        signature = M.signature(n, d), declaration = M.declaration(n, d),
        input_schema = d.input_schema or { type = "object", properties = {} } }
    else
      out[#out + 1] = { name = n, error = "not found" }
    end
  end
  return out
end

return M
