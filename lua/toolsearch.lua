-- toolsearch.lua -- deferred tool schemas, loaded on demand.
--
-- Every tool's full JSON schema used to ride along on every request: 60-odd
-- tools, ~35 KB, three times the size of the system prompt, most of it for tools
-- a given turn never touches (the planner, GOAP, story and campaign tools, MCP
-- servers). This is the 2026 consensus fix -- Claude Code's ToolSearch, the
-- "deferred tools" pattern -- done on boggart's terms:
--
--   * A small CORE set is always offered in full.
--   * Everything else is DEFERRED: offered only as a one-line stub inside the
--     `tool_search` tool's description, so the model knows it exists.
--   * `tool_search` (by exact name or keywords) returns the matching schemas,
--     and those tools join the offer from the next request on.
--
-- What is "loaded" is derived from the transcript, not stored beside it: a
-- tool_search call loads what its query resolves to, a direct call loads the
-- tool it named, and define_tool loads the tool it just made. So a resumed
-- session comes back with the same offer, a compaction that drops the call
-- drops the load with it, and there is no per-agent state to keep in step.
--
-- Deferring only narrows what is OFFERED. Dispatch still goes through the
-- registry, so a model that calls a deferred tool by name straight from its
-- stub still gets it run (and validation errors tell it the arguments).
--
-- Not worth it for small surfaces (the Skill Blocks result: a load round-trip
-- erases the saving when little is optional), so a list at or under THRESHOLD
-- -- typically a skill-scoped agent -- is offered whole.
local json = require("json")

local M = {}

M.NAME = "tool_search"
M.THRESHOLD = 16
M.STUB_CHARS = 90
M.DEFAULT_RESULTS = 5

-- Always offered in full: the file/shell primitives, code search, memory, the
-- self-modification pair the system prompt leads with, and the actor tools
-- SWARM_BASE tells a spawning agent it has. Not the safety net (checkpoint,
-- restore, history, git_diff): every turn is checkpointed by itself, a prompt
-- that asks to undo or compare selects them, and they were a tenth of the bytes.
M.CORE = {
  read = true, write = true, edit = true, bash = true, list = true, lua = true,
  code_search = true, symbol_search = true, find_references = true,
  remember = true, recall = true,
  choose = true, define_tool = true, reload = true,
  spawn = true, await = true, send = true, publish = true, subscribe = true,
  inbox = true, threads = true,
  [M.NAME] = true,
}

-- Hosted and local endpoints get the same default ("select", M.mode below). A
-- load changes the offered tool list and so moves the cached prompt prefix,
-- which a llama.cpp-style server pays for at prefill speed: a server whose
-- built-ins should stay put can be run with BOGGART_TOOL_SEARCH=mcp, which
-- defers only MCP tools.
local function is_local(url)
  local rest = tostring(url or ""):match("^%a+://(.*)$") or ""
  local host = rest:match("^%[([^%]]+)%]") or rest:match("^([^/:]+)") or ""
  return host == "localhost" or host == "::1" or host:match("^127%.") ~= nil
end
M.is_local = is_local

-- "select" (default: live per-turn selection, below), "all" (defer every
-- non-core tool behind stubs), "mcp" (defer only mcp__* tools) or false (send
-- everything). BOGGART_TOOL_SEARCH = off | all | mcp | select overrides.
--
-- Why select is the default: with Claude Code's MCP servers imported, a turn
-- offered ~740 tools -- ~450 KB, ~114k tokens of schemas on every request to
-- a hosted model ("reply PONG" re-read 151k cached tokens), and even deferral
-- listed every deferred tool as a stub line (~96 KB) for a local one.
function M.mode(route)
  local v = tostring(os.getenv("BOGGART_TOOL_SEARCH") or ""):lower()
  if v == "0" or v == "off" or v == "false" then return false end
  if v == "1" or v == "on" or v == "true" or v == "all" then return "all" end
  if v == "mcp" then return "mcp" end
  return "select"
end

function M.enabled(route) return M.mode(route) ~= false end

local function first_line(s, cap)
  s = tostring(s or ""):gsub("%s+", " ")
  local sentence = s:match("^(.-%.)%s") or s
  if #sentence > cap then sentence = sentence:sub(1, cap - 3) .. "..." end
  return sentence
end

-- Resolve a query against a list of candidate { name, description } entries.
--   "select:a,b"  exact names, in the order given
--   "+prefix rest" names must contain "prefix"; rest ranks
--   "words..."    hybrid ranking (lua/toolindex.lua): stemmed bm25 over name
--                 words, description and parameters, fused with an embedding
--                 list when one is configured, reranked on rare name words
local function resolve(query, cands, max)
  query = tostring(query or ""):match("^%s*(.-)%s*$")
  max = tonumber(max) or M.DEFAULT_RESULTS
  local by = {}
  for _, c in ipairs(cands) do by[c.name] = c end

  local sel = query:match("^select:(.*)$")
  if sel then
    local out, missing = {}, {}
    for n in sel:gmatch("[^,%s]+") do
      if by[n] then out[#out + 1] = n else missing[#missing + 1] = n end
    end
    return out, missing
  end

  local must
  local terms = {}
  for w in query:lower():gmatch("%S+") do
    if w:sub(1, 1) == "+" and #w > 1 then must = w:sub(2) else terms[#terms + 1] = w end
  end
  local pool = cands
  if must then
    pool = {}
    for _, c in ipairs(cands) do
      if c.name:lower():find(must, 1, true) then pool[#pool + 1] = c end
    end
  end
  local names = {}
  if #terms > 0 then
    for _, r in ipairs(require("toolindex").rank(pool, table.concat(terms, " "))) do
      names[#names + 1] = r.name
    end
  end
  -- a bare "+prefix" (or one whose words matched nothing) lists the prefix's
  -- tools by name
  if must and #names == 0 then
    for _, c in ipairs(pool) do names[#names + 1] = c.name end
    table.sort(names)
  end
  local out = {}
  for i = 1, math.min(max, #names) do out[i] = names[i] end
  return out, {}
end
M.resolve = resolve

-- Every tool there is to load for a turn working in `workdir` (nil: the
-- process's directory). An MCP server its project switches off is left out,
-- as it is of the offer (thread.without_hidden_mcp).
local function registry_cands(workdir)
  local tools = bog.tools
  local out = {}
  for _, name in ipairs(tools.names()) do
    if name ~= M.NAME and not name:find("^skill__") then
      local d = tools.registry[name]
      out[#out + 1] = { name = name, description = d.description, input_schema = d.input_schema }
    end
  end
  return require("thread").without_hidden_mcp(out, workdir)
end

-- Names the transcript has loaded. Cached on the session by how far it has
-- scanned; a transcript that shrank (compaction, rewind) is rescanned whole.
function M.loaded(sess)
  if type(sess) ~= "table" or type(sess.messages) ~= "table" then return {} end
  local c = sess._tool_offer
  local n = #sess.messages
  if not c or c.scanned > n then c = { scanned = 0, names = {} } end
  local cands
  for i = c.scanned + 1, n do
    local m = sess.messages[i]
    if m and m.role == "assistant" and type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if type(b) == "table" and b.type == "tool_use" and type(b.name) == "string" then
          local input = type(b.input) == "table" and b.input or {}
          if b.name == M.NAME then
            cands = cands or registry_cands(sess.agent and sess.agent.workdir)
            for _, name in ipairs((resolve(input.query, cands, input.max_results))) do
              c.names[name] = true
            end
          else
            c.names[b.name] = true
            if b.name == "define_tool" and type(input.name) == "string" then
              c.names[input.name] = true
            end
          end
        end
      end
    end
  end
  c.scanned = n
  sess._tool_offer = c
  return c.names
end

-- ---- live selection ------------------------------------------------------------
-- Each user turn the offer is: the CORE set, every tool this transcript has
-- loaded or called, and the tools most relevant to what the user just asked
-- (BM25-style term overlap over names and descriptions, rarer words weighing
-- more). The rest are reachable through tool_search, indexed compactly by
-- server. The selection only grows within a session and is decided once per
-- user turn, so the tool list -- the front of the prompt -- is stable across a
-- turn's tool loop and settles across turns, which keeps prefix caches warm.
M.SELECT_K = 8        -- relevant tools added per user turn
M.SELECT_MAX = 48     -- ceiling on what selection adds over a session
M.INDEX_NAMES = 6     -- example names per server in the compact index
M.JEV_CANDIDATES = 40 -- BM25's top candidates put to the optional Jev selector

local STOP = {}
for w in ("the and for with that this from into your you are can will what when "
  .. "how why use using please just make need want some any all not but have has "
  .. "was were been them then than there here also about which would could should "
  .. "does did done its it's out get set new one two"):gmatch("%S+") do STOP[w] = true end

-- Verbs that half the tool names share: a match on one says little about
-- which tool is meant, so it adds to a score but never qualifies a tool alone.
local VERB = {}
for w in ("open close get list set run show read write start stop status create add "
  .. "remove update delete find search check execute call send post fetch load save "
  .. "apply plan enable disable info state view edit move copy test gate"):gmatch("%S+") do VERB[w] = true end

local function words(text)
  local out = {}
  for w in tostring(text or ""):lower():gmatch("[%w]+") do
    if #w >= 3 and not STOP[w] then out[#out + 1] = w end
  end
  return out
end
M.words = words

local function last_user(sess)
  local msgs = type(sess) == "table" and type(sess.messages) == "table" and sess.messages or {}
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if m.role == "user" then
      local text = m.content
      if type(text) == "table" then
        local parts = {}
        for _, b in ipairs(text) do
          if type(b) == "table" and b.type == "text" then parts[#parts + 1] = b.text or "" end
        end
        text = table.concat(parts, " ")
      end
      -- a tool_result-only user message is not the user speaking; keep looking
      if type(text) == "string" and text:find("%S") then return i, text end
    end
  end
  return 0, ""
end
M.last_user = last_user

-- rank(list, text) -> names ordered by relevance to text (score > 0 only)
function M.rank(list, text)
  local q = words(text)
  if #q == 0 then return {} end
  local docs, df = {}, {}
  for _, t in ipairs(list) do
    local nameset, descset = {}, {}
    for _, w in ipairs(words((t.name or ""):gsub("_", " "))) do nameset[w] = true end
    for _, w in ipairs(words(t.description)) do descset[w] = true end
    docs[#docs + 1] = { name = t.name, n = nameset, d = descset }
    local seen = {}
    for w in pairs(nameset) do seen[w] = true end
    for w in pairs(descset) do seen[w] = true end
    for w in pairs(seen) do df[w] = (df[w] or 0) + 1 end
  end
  local N = #docs
  local scored = {}
  local seen_q = {}
  for _, d in ipairs(docs) do
    local s, strong_name, strong_desc = 0, false, 0
    for k in pairs(seen_q) do seen_q[k] = nil end
    for _, w in ipairs(q) do
      if (d.n[w] or d.d[w]) and not seen_q[w] then
        seen_q[w] = true
        local idf = math.log((N + 1) / ((df[w] or 0) + 0.5))
        s = s + (d.n[w] and 3 or 1) * idf * (VERB[w] and 0.3 or 1)
        if not VERB[w] then
          if d.n[w] then strong_name = true else strong_desc = strong_desc + 1 end
        end
      end
    end
    -- qualifies on a distinctive word in its name, or two in its description
    if s > 0 and (strong_name or strong_desc >= 2) then
      scored[#scored + 1] = { name = d.name, s = s }
    end
  end
  table.sort(scored, function(a, b)
    if a.s ~= b.s then return a.s > b.s end
    return a.name < b.name
  end)
  local out = {}
  for i, x in ipairs(scored) do out[i] = x.name end
  return out
end

-- What a tool says of its own deferral, `defer` or what that function answers
-- now. false: never deferred (web_search under the anthropic provider is a
-- server tool: a few bytes, and callable only when declared, so it is always
-- offered). true: only ever loaded through tool_search, whatever the words of
-- the prompt (story outside a book). nil: no say.
local function deferral(name)
  local def = bog.tools and bog.tools.registry[name]
  if not def then return nil end
  if type(def.defer) == "function" then
    local ok, v = pcall(def.defer)
    if ok then return v end
    return nil
  end
  return def.defer
end

-- The tools selection has chosen for this session so far (grow-only), updated
-- once per user turn.
function M.selected(list, sess)
  sess = type(sess) == "table" and sess or {}
  local st = sess._tool_select or { turn = -1, names = {}, added = 0 }
  sess._tool_select = st
  local turn, text = last_user(sess)
  -- a fork's selection is its parent's, frozen (lua/fork.lua)
  if not st.frozen and turn ~= st.turn then
    st.turn = turn
    local cands = {}
    for _, t in ipairs(list) do
      if t.name ~= M.NAME and not M.CORE[t.name] and not st.names[t.name]
        and deferral(t.name) ~= true then cands[#cands + 1] = t end
    end
    local ranked = M.rank(cands, text)
    -- Optional Jev selector (/ladder on tool.select, lua/toolroute.lua): Jev
    -- chooses among BM25's top candidates. nil -> BM25's order stands.
    local okr, TR = pcall(require, "toolroute")
    if okr and #ranked > 0 and TR.select_enabled() then
      local by = {}
      for _, t in ipairs(cands) do by[t.name] = t end
      local pool = {}
      for i = 1, math.min(M.JEV_CANDIDATES, #ranked) do pool[i] = by[ranked[i]] end
      local state = (TR.state and TR.state(sess)) or text
      local picked = TR.select(state, pool, M.SELECT_K)
      if picked then ranked = picked; st.via = "jev" else st.via = "bm25" end
    else
      st.via = "bm25"
    end
    local added = 0
    for _, name in ipairs(ranked) do
      if added >= M.SELECT_K or st.added >= M.SELECT_MAX then break end
      st.names[name] = true
      added, st.added = added + 1, st.added + 1
    end
  end
  return st.names
end

-- A child agent (spawned or forked) is offered its parent's tools: the parent's
-- selection, frozen, so its own task does not select more and the request head
-- matches the parent's (the prefix cache is shared). Anything else the child
-- needs is one tool_search away.
function M.inherit(child, parent)
  if type(child) ~= "table" then return end
  local ps = type(parent) == "table" and parent._tool_select or nil
  local names = {}
  for k, v in pairs(ps and ps.names or {}) do names[k] = v end
  child._tool_select = { turn = -1, names = names, added = ps and ps.added or 0, frozen = true }
end

-- A compact index of what tool_search can load: built-ins by name, MCP tools
-- grouped by server with a count and a few examples -- not one line per tool.
local function index_schema(deferred)
  local builtins, servers, order = {}, {}, {}
  for _, t in ipairs(deferred) do
    local srv = t.name:match("^mcp__(.-)__")
    if srv then
      if not servers[srv] then servers[srv] = {}; order[#order + 1] = srv end
      local g = servers[srv]
      g[#g + 1] = t.name:gsub("^mcp__" .. srv:gsub("%p", "%%%0") .. "__", "")
    else
      builtins[#builtins + 1] = t.name
    end
  end
  local lines = {
    "Load tools that are not in your tool list yet: query with keywords for what you "
      .. "need done, or \"select:name1,name2\". Their full schemas come back and they are "
      .. "callable from then on. \"select:\" also gives the full notes on a tool you have. "
      .. "Available:",
  }
  if #builtins > 0 then lines[#lines + 1] = "- built-in: " .. table.concat(builtins, ", ") end
  for _, srv in ipairs(order) do
    local g = servers[srv]
    local ex = {}
    for i = 1, math.min(M.INDEX_NAMES, #g) do ex[i] = g[i] end
    lines[#lines + 1] = string.format("- mcp__%s__* (%d tools): %s%s", srv, #g,
      table.concat(ex, ", "), #g > #ex and ", ..." or "")
  end
  return {
    name = M.NAME,
    description = table.concat(lines, "\n"),
    input_schema = {
      type = "object",
      properties = {
        query = { type = "string", description = "keywords, or \"select:a,b\"" },
        max_results = { type = "integer", description = "default 5" },
      },
      required = { "query" },
    },
  }
end
M.index_schema = index_schema

local function stub_schema(deferred)
  local lines = {
    "Load tools that are available but not yet in your tool list. Each line below is "
      .. "one such tool. Query with \"select:name1,name2\" for exact names, or with "
      .. "keywords (\"+prefix words\" requires the name to contain prefix). The "
      .. "matching tools' full schemas come back and they are callable from then on. "
      .. "Load before calling one so you know its arguments. \"select:\" also gives the "
      .. "full notes on a tool you have.",
    "",
  }
  for _, t in ipairs(deferred) do
    lines[#lines + 1] = "- " .. t.name .. ": " .. first_line(t.description, M.STUB_CHARS)
  end
  return {
    name = M.NAME,
    description = table.concat(lines, "\n"),
    input_schema = {
      type = "object",
      properties = {
        query = { type = "string",
          description = "\"select:a,b\" for exact names, or keywords" },
        max_results = { type = "integer", description = "keyword results (default 5)" },
      },
      required = { "query" },
    },
  }
end


-- With tool_search in the offer the core tools carry their short texts
-- (lua/toolbrief.lua): the whole ones are one "select:NAME" away.
local function briefly(keep)
  local B = require("toolbrief")
  for i, t in ipairs(keep) do keep[i] = B.schema(t) end
end

-- The per-request tool offer: `list` (the schemas this agent may use) narrowed
-- to the core, whatever the transcript has loaded, and a tool_search carrying
-- stubs for the rest. Order follows `list`, so the offer only changes when a
-- load does.
function M.offer(list, sess)
  if type(list) ~= "table" then return list end
  local mode = M.mode(sess and sess.resolved_route)
  if mode == "select" and #list > M.THRESHOLD then
    local loaded = M.loaded(sess)
    local chosen = M.selected(list, sess)
    local keep, deferred = {}, {}
    for _, t in ipairs(list) do
      if t.name ~= M.NAME then
        if M.CORE[t.name] or loaded[t.name] or chosen[t.name] or deferral(t.name) == false then
          keep[#keep + 1] = t
        else
          deferred[#deferred + 1] = t
        end
      end
    end
    if #deferred > 0 then
      briefly(keep)
      keep[#keep + 1] = index_schema(deferred)
    end
    return keep
  end
  local defer = mode and mode ~= "select" and #list > M.THRESHOLD
  local loaded = defer and M.loaded(sess) or {}
  local keep, deferred = {}, {}
  for _, t in ipairs(list) do
    if t.name ~= M.NAME and not defer then
      keep[#keep + 1] = t
    elseif t.name ~= M.NAME then
      local pinned = M.CORE[t.name] or loaded[t.name] or deferral(t.name) == false
        or (mode == "mcp" and t.name:sub(1, 5) ~= "mcp__")
      if pinned then keep[#keep + 1] = t else deferred[#deferred + 1] = t end
    end
  end
  if #deferred == 0 then return keep end
  briefly(keep)
  keep[#keep + 1] = stub_schema(deferred)
  return keep
end

function M.run(a)
  a = type(a) == "table" and a or {}
  if type(a.query) ~= "string" or a.query:match("^%s*$") then
    return "Tool error: [validation_error] tool_search needs a 'query' "
      .. "(\"select:name\" or keywords)"
  end
  -- What the caller may not run is not offered (invoke.permits): an agent
  -- with an allow set, or a tool policy deny, sees no schema for it.
  local cands = {}
  local permits = require("invoke").permits
  local turn = require("invoke").turn()
  for _, c in ipairs(registry_cands(turn and turn.workdir)) do
    if permits(c.name) then cands[#cands + 1] = c end
  end
  local names, missing = resolve(a.query, cands, a.max_results)
  if #names == 0 then
    local msg = "No tools matched " .. string.format("%q", a.query) .. "."
    if #missing > 0 then msg = msg .. " Unknown: " .. table.concat(missing, ", ") .. "." end
    return msg .. " The tool_search description lists every deferred tool."
  end
  local out = { string.format("Loaded %d tool(s); callable now:", #names) }
  for _, n in ipairs(names) do
    local d = bog.tools.registry[n]
    out[#out + 1] = json.encode({
      name = n,
      description = d.description or "",
      input_schema = d.input_schema or { type = "object", properties = {} },
    })
  end
  if #missing > 0 then out[#out + 1] = "Unknown: " .. table.concat(missing, ", ") end
  return table.concat(out, "\n")
end

M.def = {
  description = "Load deferred tools by name (\"select:a,b\") or keywords.",
  input_schema = {
    type = "object",
    properties = {
      query = { type = "string" },
      max_results = { type = "integer" },
    },
    required = { "query" },
  },
  run = function(a) return M.run(a) end,
}

return M
