-- apiproviders.lua -- imported APIs as provider generations (BBONE-154), and
-- the /api command.
--
-- An import (lua/apiimport.lua over a document, usually a recipe's from
-- lua/apirecipes.lua) is stored as a GENERATION: the normalized operations,
-- their digest, where they came from and when. A generation is immutable --
-- the table refuses UPDATE with a trigger, so not even a later bug in this
-- file can rewrite one. Importing again either finds a generation with the
-- same digest (nothing new is written) or writes the next one. A provider
-- points at one generation; its tools are registered from that one only.
--
-- Why: an API document changes under you. A session that ran yesterday's
-- tools should be able to say exactly which operations it was offered, and a
-- re-import that broke something (an operation renamed, a parameter made
-- required) should be undone with `/api use NAME GEN`, not by finding the old
-- document again.
--
-- The provider row holds what is configuration rather than catalog: the base
-- URL override, which credential to attach (by name, never a value), default
-- headers. Changing those does not make a new generation.
--
--   import(name, opts)    -> { gen, new, tools } | nil, err
--   use(name, gen)        point the provider at an existing generation
--   register(name)        (re)register its tools from its generation
--   register_all()        every provider, at boot
--   cli(line)             /api ...
local json = require("json")
local imp = require("apiimport")
local recipes = require("apirecipes")
local M = {}

M.now = os.time
M.tools = {}          -- provider -> { tool name, ... } registered now
M.FETCH_TIMEOUT = 120

local ready = setmetatable({}, { __mode = "k" })
local function db()
  local c = bog and bog.db
  if not c then return nil end
  if not ready[c] then
    c:exec([[
CREATE TABLE IF NOT EXISTS api_generations (
  provider TEXT NOT NULL,
  gen INTEGER NOT NULL,
  digest TEXT NOT NULL,
  source TEXT,
  title TEXT,
  base_url TEXT,
  ops TEXT NOT NULL,             -- JSON: the normalized operations
  created INTEGER NOT NULL,
  PRIMARY KEY (provider, gen)
);
CREATE TRIGGER IF NOT EXISTS api_generations_immutable BEFORE UPDATE ON api_generations
BEGIN SELECT RAISE(ABORT, 'api generations are immutable: import again to make a new one'); END;
CREATE TABLE IF NOT EXISTS api_providers (
  provider TEXT PRIMARY KEY,
  gen INTEGER NOT NULL,
  recipe TEXT,
  config TEXT NOT NULL,          -- JSON: base_url, auth (names only), headers, timeout
  updated INTEGER NOT NULL
);
]])
    ready[c] = true
  end
  return c
end

-- Sorted-key JSON, so a digest does not depend on table order.
local function canon(v)
  if type(v) ~= "table" or v == json.null then return json.encode(v) end
  if #v > 0 then
    local parts = {}
    for i = 1, #v do parts[i] = canon(v[i]) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  local parts = {}
  for i, k in ipairs(keys) do parts[i] = json.encode(k) .. ":" .. canon(v[k]) end
  return "{" .. table.concat(parts, ",") .. "}"
end
M.canon = canon

local function sha256(s)
  local ok, h = pcall(require, "hash_c")
  if ok and type(h) == "table" and h.sha256 then return h.sha256(s) end
  return require("workflow").hash(s)
end

local function name_ok(n) return type(n) == "string" and n:match("^[a-z0-9_-]+$") ~= nil and #n <= 24 end

-- fetch(source) -> decoded document | nil, err. source is an http(s) URL or a
-- file path. The URL is the user's (a recipe or their argument), so it is not
-- held to the model egress policy.
function M.fetch(source)
  local text
  if source:match("^https?://") then
    local status, body = imp.request({ url = source, method = "GET", timeout = M.FETCH_TIMEOUT,
      headers = { "Accept: application/json", "User-Agent: boggart" } })
    if not status then return nil, "cannot fetch " .. source .. ": " .. tostring(body) end
    if status ~= 200 then return nil, "GET " .. source .. " answered " .. tostring(status) end
    text = body
  else
    local f, e = io.open(source, "rb")
    if not f then return nil, "cannot read " .. source .. ": " .. tostring(e) end
    text = f:read("a"); f:close()
  end
  if type(text) ~= "string" or not text:match("^%s*{") then
    return nil, "only JSON OpenAPI documents are read (this one does not start with '{': YAML?)"
  end
  local ok, doc = pcall(json.decode, text)
  if not ok or type(doc) ~= "table" then return nil, "the document is not valid JSON" end
  return doc
end

-- ---- generations ------------------------------------------------------------------

function M.generations(name)
  local c = db()
  if not c then return {} end
  return c:query("SELECT provider, gen, digest, source, title, base_url, created, "
    .. "length(ops) AS bytes FROM api_generations WHERE provider=? ORDER BY gen", { name }) or {}
end

function M.generation(name, gen)
  local c = db()
  local row = c and c:query("SELECT * FROM api_generations WHERE provider=? AND gen=?", { name, gen })[1]
  if not row then return nil end
  local ok, ops = pcall(json.decode, row.ops)
  row.ops = ok and ops or {}
  return row
end

function M.provider(name)
  local c = db()
  local row = c and c:query("SELECT * FROM api_providers WHERE provider=?", { name })[1]
  if not row then return nil end
  local ok, cfg = pcall(json.decode, row.config)
  row.config = ok and type(cfg) == "table" and cfg or {}
  return row
end

function M.providers()
  local c = db()
  return c and c:query("SELECT provider, gen, recipe, updated FROM api_providers ORDER BY provider") or {}
end

-- import(name, opts): opts.doc (a decoded document) or opts.source (URL or
-- path); opts.include, opts.drop_params; config: opts.base_url, opts.auth,
-- opts.headers, opts.timeout; opts.recipe names the recipe it came from.
function M.import(name, opts)
  opts = opts or {}
  if not name_ok(name) then return nil, "provider name must be [a-z0-9_-]+, at most 24 characters" end
  local c = db()
  if not c then return nil, "no store is open" end
  local doc, err = opts.doc, nil
  if not doc then
    if not opts.source then return nil, "nothing to import: give a recipe, a URL or a file" end
    doc, err = M.fetch(opts.source)
    if not doc then return nil, err end
  end
  local norm, nerr = imp.normalize(doc, { include = opts.include, drop_params = opts.drop_params,
    source = opts.source, prefix = "api__" .. name .. "__" })
  if not norm then return nil, nerr end
  if #norm.ops == 0 then
    return nil, "no operations selected" .. (opts.include and " (check the include list against the document)" or "")
  end
  -- The document's own server is catalog; a --base override is configuration
  -- and lives on the provider row, so changing it makes no new generation.
  local base = norm.base_url
  local digest = sha256(canon({ base_url = base or "", ops = norm.ops }))
  local same = c:query("SELECT gen FROM api_generations WHERE provider=? AND digest=?", { name, digest })[1]
  local gen, new = same and same.gen, false
  if not gen then
    local last = c:query("SELECT MAX(gen) AS g FROM api_generations WHERE provider=?", { name })[1]
    gen = ((last and tonumber(last.g)) or 0) + 1
    local ok, e = c:run("INSERT INTO api_generations(provider,gen,digest,source,title,base_url,ops,created) "
      .. "VALUES(?,?,?,?,?,?,?,?)", { name, gen, digest, opts.source or "", norm.title or "", base or "",
        json.encode(norm.ops), M.now() })
    if not ok then return nil, "could not store the generation: " .. tostring(e) end
    new = true
  end
  local cfg = { base_url = opts.base_url, auth = opts.auth, headers = opts.headers, timeout = opts.timeout }
  local ok, e = c:run("INSERT INTO api_providers(provider,gen,recipe,config,updated) VALUES(?,?,?,?,?) "
    .. "ON CONFLICT(provider) DO UPDATE SET gen=excluded.gen, recipe=excluded.recipe, "
    .. "config=excluded.config, updated=excluded.updated",
    { name, gen, opts.recipe or "", json.encode(cfg), M.now() })
  if not ok then return nil, "could not store the provider: " .. tostring(e) end
  local names = M.register(name)
  return { gen = gen, new = new, tools = #names, names = names }
end

function M.use(name, gen)
  local c = db()
  if not (c and M.provider(name)) then return nil, "no imported API named " .. tostring(name) end
  if not M.generation(name, gen) then return nil, name .. " has no generation " .. tostring(gen) end
  c:run("UPDATE api_providers SET gen=?, updated=? WHERE provider=?", { gen, M.now(), name })
  return M.register(name)
end

local function unregister(name)
  local reg = bog and bog.tools and bog.tools.registry
  for _, t in ipairs(M.tools[name] or {}) do if reg then reg[t] = nil end end
  M.tools[name] = nil
end

-- forget(name): the provider and every generation of it. The one way rows
-- leave the table; a generation is never edited in place.
function M.forget(name)
  local c = db()
  if not (c and M.provider(name)) then return nil, "no imported API named " .. tostring(name) end
  unregister(name)
  c:run("DELETE FROM api_providers WHERE provider=?", { name })
  c:run("DELETE FROM api_generations WHERE provider=?", { name })
  return true
end

function M.register(name)
  unregister(name)
  local p = M.provider(name)
  local g = p and M.generation(name, p.gen)
  if not (g and bog and bog.tools and bog.tools.register) then return {} end
  local cfg = p.config
  if cfg.base_url == nil and g.base_url ~= "" then cfg.base_url = g.base_url end
  local names = {}
  for _, op in ipairs(g.ops) do
    if type(op) == "table" and type(op.name) == "string" then
      bog.tools.register(op.name, {
        description = "[" .. name .. " API] " .. (op.description or ""),
        input_schema = op.input_schema or { type = "object", properties = {} },
        effect = imp.EFFECT[(op.method or ""):lower()] or "unknown",
        api = { provider = name, gen = g.gen, method = op.method, path = op.path }, -- provenance
        run = function(a) return imp.call(op, cfg, a) end,
      })
      names[#names + 1] = op.name
    end
  end
  M.tools[name] = names
  return names
end

function M.register_all()
  local n = 0
  for _, p in ipairs(M.providers()) do n = n + #M.register(p.provider) end
  return n
end

-- ---- /api ---------------------------------------------------------------------------

M.USAGE = [[usage:
  /api recipes                       the starter catalog
  /api list                          imported APIs, their generation and tool count
  /api import RECIPE [flags]         import a recipe (an MCP recipe prints its server entry)
  /api import NAME URL|FILE [flags]  import any JSON OpenAPI 3 / Swagger 2 document
      --base URL                     send operations here instead of the document's server
      --auth none|bearer:SECRET|bearer:env:VAR|bearer:slot:SLOT|header:NAME:SECRET|header:NAME:env:VAR
      --include A,B                  operationIds or "METHOD /path" (replaces the recipe's)
      --all                          every operation in the document
  /api generations NAME              every generation of NAME
  /api use NAME GEN                  point NAME at an earlier generation
  /api forget NAME                   drop NAME and all its generations
secrets are stored by name: boggart mcp secret set NAME]]

-- "bearer:GH" -> {type=bearer, secret=GH}; "header:X-Key:env:K" -> {type=header, name=X-Key, env=K}
function M.parse_auth(s)
  if s == "none" then return { type = "none" } end
  local t, rest = s:match("^(%a+):(.+)$")
  if not t then return nil, "bad --auth " .. s end
  local a = { type = t }
  if t == "header" then
    a.name, rest = rest:match("^([%w_-]+):(.+)$")
    if not a.name then return nil, "header auth is header:NAME:SECRET" end
  elseif t ~= "bearer" then
    return nil, "--auth supports none, bearer and header (" .. t .. " is not attachable yet)"
  end
  local kind, v = rest:match("^(env):(.+)$")
  if not kind then kind, v = rest:match("^(slot):(.+)$") end
  if kind then a[kind] = v else a.secret = rest end
  return a
end

local function split(s)
  local out = {}
  for x in s:gmatch("[^,]+") do out[#out + 1] = x:match("^%s*(.-)%s*$") end
  return out
end

local function import_cmd(words)
  local pos, flags = {}, {}
  local i = 1
  while i <= #words do
    local w = words[i]
    if w == "--all" then flags.all = true
    elseif w == "--base" or w == "--auth" or w == "--include" then flags[w:sub(3)] = words[i + 1]; i = i + 1
    else pos[#pos + 1] = w end
    i = i + 1
  end
  local name, source = pos[1], pos[2]
  if not name then return M.USAGE end
  local r = not source and recipes.get(name) or nil
  if not source and not r then return "no recipe named " .. name .. " (/api recipes); give a URL or file to import one" end
  if r and r.source.kind == "mcp" then
    local spec = recipes.mcp_spec(r)
    local hdr = spec.headers and (", headers = { " .. string.format("%q", spec.headers[1]) .. " }") or ""
    return string.format("%s is an MCP server; its tools come from the server. Add to ~/.boggart/lua/mcp_servers.lua:\n"
      .. "  { name = %q, transport = \"http\", url = %q%s },\n%s", r.name, spec.name, spec.url, hdr,
      spec.headers and ("then: boggart mcp secret set " .. r.auth.default.secret) or "")
  end
  local opts = { recipe = r and r.name or nil, source = source or r.source.url }
  if r then
    local d = r.defaults or {}
    opts.include, opts.headers, opts.drop_params = d.include, d.headers, d.drop_params
    opts.base_url = r.base_url
    opts.auth = r.auth and r.auth.default
  end
  if flags.all then opts.include = nil end
  if flags.include then opts.include = split(flags.include) end
  if flags.base then opts.base_url = (flags.base:gsub("/+$", "")) end
  if flags.auth then
    local a, e = M.parse_auth(flags.auth)
    if not a then return e end
    opts.auth = a
  end
  local res, err = M.import(name, opts)
  if not res then return "import failed: " .. tostring(err) end
  return string.format("%s: generation %d (%s), %d tools as api__%s__*", name, res.gen,
    res.new and "new" or "unchanged, already stored", res.tools, name)
end

function M.cli(line)
  local words = {}
  for w in tostring(line or ""):gmatch("%S+") do words[#words + 1] = w end
  local cmd = table.remove(words, 1) or "list"
  if cmd == "recipes" then
    local out = {}
    for _, r in ipairs(recipes.list) do
      local d = r.auth and r.auth.default
      out[#out + 1] = string.format("  %-11s %-7s %s%s", r.name, r.source.kind, r.title,
        d and d.secret and ("  [secret " .. d.secret .. "]") or d and d.slot and ("  [boggart auth " .. d.slot .. "]") or "")
    end
    return table.concat(out, "\n")
  elseif cmd == "list" then
    local rows = M.providers()
    if #rows == 0 then return "(no imported APIs; /api recipes)" end
    local out = {}
    for _, p in ipairs(rows) do
      local gens = #M.generations(p.provider)
      out[#out + 1] = string.format("  %-14s gen %d of %d  %d tools%s", p.provider, p.gen, gens,
        #(M.tools[p.provider] or {}), p.recipe ~= "" and ("  (recipe " .. p.recipe .. ")") or "")
    end
    return table.concat(out, "\n")
  elseif cmd == "import" then
    return import_cmd(words)
  elseif cmd == "generations" and words[1] then
    local rows = M.generations(words[1])
    if #rows == 0 then return "no imported API named " .. words[1] end
    local cur = (M.provider(words[1]) or {}).gen
    local out = {}
    for _, g in ipairs(rows) do
      out[#out + 1] = string.format("  %s%d  %s  %s  %s", g.gen == cur and "*" or " ", g.gen,
        os.date("!%Y-%m-%d %H:%M", g.created), g.digest:sub(1, 12), g.source)
    end
    return table.concat(out, "\n")
  elseif cmd == "use" and words[1] and tonumber(words[2]) then
    local names, err = M.use(words[1], math.tointeger(tonumber(words[2])))
    if not names then return err end
    return string.format("%s now at generation %s: %d tools", words[1], words[2], #names)
  elseif cmd == "forget" and words[1] then
    local ok, err = M.forget(words[1])
    return ok and ("forgot " .. words[1]) or err
  end
  return M.USAGE
end

return M
