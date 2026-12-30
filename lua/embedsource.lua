-- embedsource.lua -- where embedding vectors come from, and the index of them
-- (BBONE-133; docs/memory.md "Finding by meaning").
--
-- Two searches can use vectors and have none of their own: the tool search
-- (toolindex.set_embedder) and memory recall (recall.set_arm). This gives both
-- one, when `embeddings` in <BOGGART_HOME>/config.json names a source:
--
--   url      an embedding server on this machine that speaks the OpenAI
--            /embeddings shape. Only a loopback address is taken: what is
--            embedded is memories, and they stay on the machine. No key is sent.
--   gguf     an embedding model file, run by llama.cpp's `llama-embedding`
--            (`command` names another program that takes the same options), one
--            short process a batch. Used while the server does not answer.
--
-- With neither, or while neither works, search is by words alone, as it is
-- without this file. Nothing is downloaded, and no server is started.
--
-- Vectors are kept in the store by the text's hash and the source that made
-- them, so an edited or forgotten text can never answer with an old vector, two
-- sources are never compared, and a restart goes on from what is there. A
-- serve fills the index on a timer: a step is at most BATCHES requests of BATCH
-- texts, on the scheduler. A search waits for one vector at most, its query's;
-- a text with none yet is found by its words.
local M = {}

M.FIRST_S, M.EVERY_S = 5, 15
M.RETRY_S = 60            -- before a source that failed is asked again
M.BATCH, M.BATCHES = 16, 8
M.PAGE = 100              -- memories looked at between yields
M.SCAN = 2000             -- newest memories a recall compares
M.TEXT_MAX = 1200         -- bytes of a text: such models read about 512 tokens
M.TEXT_SHORT = 300        -- what is tried of one that is still too long
M.WANTED_MAX = 4000
M.KEEP_S = 30 * 86400     -- a vector no text has asked for goes after this
M.DIMS_MAX = 8192
M.REPLY_MAX = 32 * 1024 * 1024
M.QUERY_S, M.QUERY_GGUF_S, M.BATCH_S = 2, 15, 120
-- Which memories a query is near: of the nearest TOP, those over FLOOR and
-- within BAND of the best. Unrelated texts are not at 0 with these models, so
-- a floor alone would let everything in.
M.TOP, M.FLOOR, M.BAND = 8, 0.3, 0.1

local json = require("json")

local function nonempty(v) return type(v) == "string" and v ~= "" and v or nil end

-- config() -> { url?, model?, gguf?, command }
function M.config()
  -- without a user directory userconfig would read ./config.json, a project's
  local ok, c = pcall(function() return bog.userdir and require("userconfig").read(bog.userdir) end)
  c = ok and type(c) == "table" and type(c.embeddings) == "table" and c.embeddings or {}
  return { url = nonempty(os.getenv("BOGGART_EMBED_URL")) or nonempty(c.url),
           model = nonempty(os.getenv("BOGGART_EMBED_MODEL")) or nonempty(c.model),
           gguf = nonempty(os.getenv("BOGGART_EMBED_GGUF")) or nonempty(c.gguf),
           command = nonempty(os.getenv("BOGGART_EMBED_COMMAND")) or nonempty(c.command) or "llama-embedding" }
end
function M.configured() local c = M.config(); return c.url ~= nil or c.gguf ~= nil end

-- loopback(url) -> bool: http(s) to this machine by address or as localhost
function M.loopback(url)
  local rest = tostring(url or ""):match("^https?://(.+)$")
  local host = rest and rest:match("^[^/?#]+")
  if not host or host:find("[@%s%c]") then return false end
  host = host:match("^(%[::1%])$") or host:match("^(%[::1%]):%d+$") or host:gsub(":%d+$", "")
  return host == "localhost" or host == "[::1]" or host:match("^127%.%d+%.%d+%.%d+$") ~= nil
end

-- ---- texts and vectors ---------------------------------------------------------

local function cut(s, n)
  if #s <= n then return s end
  while n > 0 and (s:byte(n + 1) or 0) & 0xC0 == 0x80 do n = n - 1 end
  return s:sub(1, n)
end

-- A text as it is embedded: one line, valid UTF-8, bounded. Its hash is its name.
function M.text(s)
  s = require("util").to_valid_utf8(tostring(s or "")):gsub("[%s%c]+", " "):gsub("^ ", "")
  s = cut(s, M.TEXT_MAX):gsub(" $", "")
  return s ~= "" and s or "-"
end
function M.memory_text(row) return M.text((row.title or "") .. ". " .. (row.body or "")) end
local function hash(text) return require("hash_c").sha256(text) end

-- a vector of length 1, so that a product is a cosine; nil for a bad one
local function unit(v)
  if type(v) ~= "table" or #v == 0 or #v > M.DIMS_MAX then return nil end
  local sum = 0.0
  for i = 1, #v do
    local x = v[i]
    if type(x) ~= "number" or x ~= x or x == math.huge or x == -math.huge then return nil end
    sum = sum + x * x
  end
  if sum <= 0 or sum == math.huge then return nil end
  local n, out = math.sqrt(sum), {}
  for i = 1, #v do out[i] = v[i] / n end
  return out
end

-- An OpenAI-shaped reply's vectors, in the order they were asked for.
local function decode(raw, n)
  local ok, t = pcall(json.decode, raw)
  local data = ok and type(t) == "table" and t.data
  if type(data) ~= "table" or #data ~= n then return nil, "the reply is not " .. n .. " embeddings" end
  local out, dims = {}, nil
  for i, d in ipairs(data) do
    local at = type(d) == "table" and math.tointeger(d.index)
    local v = unit(type(d) == "table" and d.embedding)
    at = at and at + 1 or i
    if not v or at < 1 or at > n or out[at] or (dims and #v ~= dims) then return nil, "the reply has a malformed embedding" end
    out[at], dims = v, #v
  end
  return out, nil, nonempty(t.model)
end

-- ---- the two sources ------------------------------------------------------------
-- embed(src, texts, timeout_s) -> vectors | nil, why, down. down: the source did
-- not answer at all, as against not taking these texts.

-- answers that say nothing about the texts: no such route, not let in, or busy
local AWAY = { [401] = true, [403] = true, [404] = true, [429] = true, [502] = true, [503] = true, [504] = true }

local function from_server(src, texts, timeout)
  local body = { model = src.model or "local", input = texts, encoding_format = "float" }
  local ok, req = pcall(http.begin, { url = src.url:gsub("/+$", "") .. "/embeddings", method = "POST",
    headers = { "content-type: application/json", "accept: application/json" }, body = json.encode(body),
    timeout = timeout, connect_timeout = 2, proxy = "", max_bytes = M.REPLY_MAX })
  if not ok then return nil, tostring(req), true end
  local raw, status, err = {}, nil, nil
  while true do
    coroutine.yield("io", req)
    local chunk = req:take()
    if chunk ~= "" then raw[#raw + 1] = chunk end
    local st, extra = req:status()
    if st == "done" then status = extra; break elseif st == "error" then err = tostring(extra); break end
  end
  pcall(function() req:close() end)
  if err then return nil, err, true end
  if status ~= 200 then return nil, "the embedding server answered " .. tostring(status), AWAY[status] or false end
  local vs, why, model = decode(table.concat(raw), #texts)
  return vs, why, false, model
end

local function from_gguf(src, texts, timeout)
  local uv = require("uv")
  local dir, derr = uv.fs_mkdtemp((sys.tmpdir and sys.tmpdir() or "/tmp"):gsub("/+$", "") .. "/boggart-embed-XXXXXX")
  if not dir then return nil, tostring(derr), true end
  local path = dir .. "/texts"
  local f, ferr = io.open(path, "wb")
  if f then f:write(table.concat(texts, "\n")); f:close() end
  local ok, res = pcall(function()
    if not f then error(ferr, 0) end
    return require("proc").run({ argv = { src.command, "-m", src.gguf, "-f", path, "--no-escape",
      "--embd-output-format", "json" }, timeout_s = timeout, split_err = true })
  end)
  uv.fs_unlink(path); uv.fs_rmdir(dir)
  if not ok then return nil, tostring(res), true end
  if res.code ~= 0 then return nil, src.command .. " exited " .. tostring(res.code), res.code == 127 or res.timed_out end
  -- the object, whatever else the program printed around it
  local from = res.out:find('{%s*"object"%s*:%s*"list"')
  return decode(from and res.out:match("%b{}", from) or "", #texts)
end

function M.embed(src, texts, timeout)
  if not coroutine.isyieldable() then return nil, "embedding waits, and this caller may not", false end
  return (src.kind == "server" and from_server or from_gguf)(src, texts, timeout)
end

-- ---- which one ----------------------------------------------------------------------

local current            -- the source in use, or nil
local failed = {}        -- [source name] = when it last failed
local said = {}          -- what was logged since a source last worked, once each

local function now() return os.time() end
local function log(msg)
  if said[msg] then return end
  said[msg] = true
  if bog.log then bog.log("embeddings: " .. msg) end
end
local function name_of(src) return src.kind .. "\0" .. (src.url or src.gguf) .. "\0" .. (src.model or src.command) end

local install
local function use(src)
  local id = src and src.id
  if (current and current.id) == id then current = src; return src end
  current = src
  if src then said = {} end
  log(src and "using " .. src.label or "no source answers; search is by words")
  install()
  return src
end

local function gone(src, why)
  failed[name_of(src)] = now()
  if current and current.id == src.id then use(nil) end
  log(src.label .. " does not work: " .. tostring(why):sub(1, 200))
end

local function sources()
  local c, out = M.config(), {}
  if c.url then
    if M.loopback(c.url) then
      out[1] = { kind = "server", url = c.url, model = c.model, label = "the embedding server at " .. c.url }
    else
      log("the url in the settings is not on this machine, so it is not used")
    end
  end
  if c.gguf then
    local st = require("uv").fs_stat(c.gguf)
    if st and st.type == "file" then
      out[#out + 1] = { kind = "gguf", gguf = c.gguf, command = c.command, label = "the model file " .. c.gguf,
        id = table.concat({ "gguf", c.gguf:match("[^/\\]+$"), st.size, st.mtime.sec }, ":") }
    else
      log("there is no model file at " .. c.gguf)
    end
  end
  return out
end

-- pick(wait_s?) -> the first source that answers, asked now | nil. Yields.
function M.pick(wait_s)
  for _, src in ipairs(sources()) do
    if current and name_of(current) == name_of(src) and (src.id == nil or current.id == src.id) then return current end
    if now() - (failed[name_of(src)] or -M.RETRY_S) >= M.RETRY_S then
      local vs, why, _, model = M.embed(src, { "boggart" }, src.kind == "server" and (wait_s or 10) or M.QUERY_GGUF_S)
      if vs then
        -- the size is in the name: another model behind one name is another source
        src.id = src.id or table.concat({ "server", src.model or model or "local", #vs[1] }, ":")
        failed[name_of(src)] = nil
        return use(src)
      end
      gone(src, why)
    end
  end
  return use(nil)
end

local picking = 0        -- until when one search is taken to be asking; it may have been cut short
-- the source for a search: the one in use, or in a turn one found now
local function source()
  if current then return current end
  if now() < picking or not coroutine.isyieldable() then return nil end
  for _, src in ipairs(sources()) do
    if now() - (failed[name_of(src)] or -M.RETRY_S) >= M.RETRY_S then
      picking = now() + 30
      local ok, got = pcall(M.pick, M.QUERY_S)
      picking = 0
      return ok and got or nil
    end
  end
end
function M.current() return current end

-- ---- the store -------------------------------------------------------------------------

local ready = setmetatable({}, { __mode = "k" })
local function db()
  local c = bog.db
  if c and not ready[c] then
    assert(c:exec("CREATE TABLE IF NOT EXISTS embeddings(source TEXT NOT NULL, hash TEXT NOT NULL, vec BLOB, "
      .. "used INTEGER NOT NULL, PRIMARY KEY(source, hash)) WITHOUT ROWID"))
    ready[c] = true
  end
  return c
end

local function pack(v) return string.pack("<" .. ("f"):rep(#v), table.unpack(v)) end
local function unpack(s)
  local v = table.pack(string.unpack("<" .. ("f"):rep(#s // 4), s))
  v[v.n], v.n = nil, nil -- the position after the last
  return v
end

-- rows_for(src, hashes) -> { [hash] = packed vector | false }: false is a text
-- this source does not take
local function rows_for(src, hashes)
  local out = {}
  for from = 1, #hashes, M.PAGE do
    local args = { src.id }
    for i = from, math.min(from + M.PAGE - 1, #hashes) do args[#args + 1] = hashes[i] end
    for _, r in ipairs(db():query("SELECT hash, vec FROM embeddings WHERE source=? AND hash IN ("
        .. ("?,"):rep(#args - 1):sub(1, -2) .. ")", args)) do
      out[r.hash] = r.vec or false
    end
  end
  return out
end

local function keep(src, items, vs)
  local c, t = db(), now()
  assert(c:exec("BEGIN IMMEDIATE"))
  local ok, err = pcall(function()
    for i, it in ipairs(items) do
      if vs and vs[i] then
        c:run("INSERT OR REPLACE INTO embeddings(source,hash,vec,used) VALUES(?,?,?,?)", { src.id, it.hash, pack(vs[i]), t })
      else
        c:run("INSERT OR REPLACE INTO embeddings(source,hash,vec,used) VALUES(?,?,NULL,?)", { src.id, it.hash, t })
      end
    end
  end)
  c:exec(ok and "COMMIT" or "ROLLBACK")
  if not ok then error(err, 0) end
end

-- ---- filling the index -------------------------------------------------------------------

local wanted, nwanted = {}, 0   -- [hash] = text a search asked for and did not find
local function want(h, text)
  if not wanted[h] and nwanted < M.WANTED_MAX then wanted[h] = text; nwanted = nwanted + 1 end
end

-- fill(src, items, out) -> true | nil when the source is gone
local function fill(src, items, out)
  local texts = {}
  for i, it in ipairs(items) do texts[i] = it.text end
  local vs, why, down = M.embed(src, texts, M.BATCH_S)
  if not vs and not down and #items > 1 then
    -- one of them is what it will not take: each by itself
    for _, it in ipairs(items) do if not fill(src, { it }, out) then return nil end end
    return true
  end
  if not vs and not down then
    vs, why, down = M.embed(src, { cut(texts[1], M.TEXT_SHORT) }, M.BATCH_S)
    -- it takes others and not this: noted, so it is not asked for ever
    if not vs and not down and M.embed(src, { "boggart" }, M.BATCH_S) then
      keep(src, items)
      out.refused = out.refused + 1
      return true
    end
  end
  if not vs then gone(src, why); return nil end
  keep(src, items, vs)
  out.embedded = out.embedded + #items
  return true
end

local pass               -- { id, sig, settled, cursor }: how far a walk of the memories got
local done               -- the signature of the last one that finished

local function signature(src)
  local r = db():query("SELECT count(*) AS n, max(id) AS id, max(updated) AS at FROM memory")[1]
  return table.concat({ src.id, #bog.tools.names(), r.n, r.id or 0, r.at or 0 }, "\0"), r.at or 0
end

local function finish(out)
  if out.embedded + out.refused > 0 and bog.events then pcall(bog.events.emit, "embeddings:indexed", out) end
  return out
end

-- run() -> { source, embedded, refused, left } | nil. One step, on the
-- scheduler. left: there is more for the next one.
function M.run()
  local src = M.pick()
  if not src then return nil end
  local out = { source = src.kind, embedded = 0, refused = 0, left = false }
  local batch, requests = {}, 0
  local function flush()
    if #batch == 0 then return true end
    local items = batch
    batch, requests = {}, requests + 1
    return fill(src, items, out)
  end
  -- add(items) -> true | nil when this step is over; items in no larger lots than PAGE
  local function add(items)
    local hashes = {}
    for i, it in ipairs(items) do hashes[i] = it.hash end
    local have = rows_for(src, hashes)
    local old = { now(), src.id, now() - 86400 }
    for _, it in ipairs(items) do
      if have[it.hash] == nil then
        have[it.hash] = false
        batch[#batch + 1] = it
        if #batch == M.BATCH then
          if not flush() then return nil end
          if requests >= M.BATCHES then out.left = true; return nil end
        end
      else old[#old + 1] = it.hash end
    end
    if #old > 3 then
      db():run("UPDATE embeddings SET used=? WHERE source=? AND used<? AND hash IN (" .. ("?,"):rep(#old - 3):sub(1, -2) .. ")", old)
    end
    return true
  end

  local sig, at = signature(src)
  if sig ~= done and (not pass or pass.id ~= src.id) then
    pass = { id = src.id, sig = sig, settled = at < now() - 1, cursor = 0 }
    -- a search in another process finds the tools' vectors in the store
    local TI = require("toolindex")
    for _, c in ipairs(TI.registry_catalog()) do local t = M.text(TI.document(c)); want(hash(t), t) end
  end

  -- what was asked for stays asked for until a step got through all of it
  local asked, lot = {}, {}
  for h, text in pairs(wanted) do asked[#asked + 1] = { hash = h, text = text } end
  for i, it in ipairs(asked) do
    lot[#lot + 1] = it
    if #lot == M.PAGE or i == #asked then
      if not add(lot) then return finish(out) end
      lot = {}
      require("proc").sleep(0.001)
    end
  end
  if not flush() then return finish(out) end
  for _, it in ipairs(asked) do
    if wanted[it.hash] then wanted[it.hash] = nil; nwanted = nwanted - 1 end
  end

  while pass do
    if requests >= M.BATCHES then out.left = true; return finish(out) end
    local rows = db():query("SELECT id,title,body FROM memory WHERE id>? ORDER BY id LIMIT ?", { pass.cursor, M.PAGE })
    local items = {}
    for i, r in ipairs(rows) do local t = M.memory_text(r); items[i] = { hash = hash(t), text = t } end
    -- a step that ends inside a page looks at that page again
    if (#items > 0 and not add(items)) or not flush() then return finish(out) end
    if #rows < M.PAGE then
      -- one written in the second the walk began has the same signature
      if pass.settled then done = pass.sig end
      pass = nil
      db():run("DELETE FROM embeddings WHERE used<?", { now() - M.KEEP_S })
    else
      pass.cursor = rows[#rows].id
      require("proc").sleep(0.001)
    end
  end
  return finish(out)
end

-- ---- the searches ---------------------------------------------------------------------------

local queries, order = {}, {}   -- the last vectors made for a query
local function query_vector(src, text)
  text = M.text(text)
  local key = src.id .. "\0" .. text
  if queries[key] then return queries[key] end
  local vs, why, down = M.embed(src, { text }, src.kind == "server" and M.QUERY_S or M.QUERY_GGUF_S)
  if not vs then
    -- a server that is slow now, filling the index say, is not one that is gone
    if down and not tostring(why):lower():find("time") then gone(src, why) end
    return nil
  end
  queries[key] = vs[1]
  order[#order + 1] = key
  if #order > 100 then queries[table.remove(order, 1)] = nil end
  return vs[1]
end

-- The tool search's embedder: the query's vector, made now; the tools', as far
-- as the index has them (lua/toolindex.lua takes a partial list).
local function embedder(texts, what)
  local src = source()
  if not src then return what == "documents" and { partial = true } or nil end
  if what ~= "documents" then
    local out = {}
    for i, t in ipairs(texts) do
      out[i] = query_vector(src, t)
      if not out[i] then return nil end
    end
    return out
  end
  local hashes, clean = {}, {}
  for i, t in ipairs(texts) do clean[i] = M.text(t); hashes[i] = hash(clean[i]) end
  local have, out = rows_for(src, hashes), { partial = true }
  for i, h in ipairs(hashes) do
    if have[h] then out[i] = unpack(have[h]) elseif have[h] == nil then want(h, clean[i]) end
  end
  return out
end

-- Recall's vector arm: the memories this project may see that are near the query.
-- Compared a page at a time, so a large store holds nobody else up.
local function arm(query, project, limit)
  local src = coroutine.isyieldable() and source()
  local q = src and query_vector(src, query)
  if not q then return {} end
  local rows, near = bog.store.mem_list(project), {}
  for from = 1, math.min(#rows, M.SCAN), M.PAGE do
    local hashes = {}
    for i = from, math.min(from + M.PAGE - 1, #rows, M.SCAN) do hashes[#hashes + 1] = hash(M.memory_text(rows[i])) end
    local have = rows_for(src, hashes)
    for i, h in ipairs(hashes) do
      local v = have[h] and #have[h] == 4 * #q and unpack(have[h])
      if v then
        local dot = 0.0
        for k = 1, #q do dot = dot + q[k] * v[k] end
        if dot >= M.FLOOR then near[#near + 1] = { id = rows[from + i - 1].id, similarity = math.min(1, dot) } end
      end
    end
    require("proc").sleep(0.001)
  end
  table.sort(near, function(a, b)
    if a.similarity ~= b.similarity then return a.similarity > b.similarity end
    return a.id < b.id
  end)
  local out = {}
  for i = 1, math.min(#near, limit or M.TOP, M.TOP) do
    if near[i].similarity >= near[1].similarity - M.BAND then out[i] = near[i] end
  end
  return out
end

-- Into the hooks, unless an extension has put its own there. Again when the
-- source changes: the tool index keeps the vectors it was given.
local ours
install = function()
  local TI, R = require("toolindex"), require("recall")
  if TI.embedder() == nil or TI.embedder() == ours then ours = embedder; TI.set_embedder(embedder) end
  if R.arm_name() == nil or R.arm_name() == "embeddings" then R.set_arm(arm, "embeddings") end
end

-- attach() -> bool: at start, in every process; nothing is asked of a source yet
function M.attach()
  if not M.configured() then return false end
  install()
  return true
end

-- ---- the serve's timer -------------------------------------------------------------------------

local timer
local ACTOR = "embeddings:index"

function M.tick()
  local sched = bog.sched or require("sched")
  if not bog.db or sched.by_id[ACTOR] or not M.configured() then return false end
  if not ours then install() end
  sched.add(ACTOR, coroutine.create(function()
    local ok, err = pcall(M.run)
    if not ok then log("indexing: " .. tostring(err)) end
  end), { background = true })
  return true
end

function M.start()
  if timer then return timer end
  timer = require("uv").new_timer()
  timer:start(M.FIRST_S * 1000, M.EVERY_S * 1000, function() pcall(M.tick) end)
  timer:unref()
  return timer
end

function M.stop()
  if not timer then return false end
  pcall(timer.stop, timer); pcall(timer.close, timer)
  timer = nil
  return true
end

return M
