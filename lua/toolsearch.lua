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
-- safety net, the self-modification pair the system prompt leads with, and the
-- actor tools SWARM_BASE tells a spawning agent it has.
M.CORE = {
  read = true, write = true, edit = true, bash = true, list = true, lua = true,
  code_search = true, symbol_search = true, find_references = true,
  remember = true, recall = true,
  checkpoint = true, restore = true, git_diff = true,
  choose = true, define_tool = true, reload = true,
  spawn = true, await = true, send = true, publish = true, subscribe = true,
  inbox = true, threads = true,
  [M.NAME] = true,
}

-- Off by default for a hosted endpoint: loading a deferred tool changes the
-- offered tool list mid-session, which moves the cached prompt prefix outside
-- compactions (tests/ctxgraph_compact), and Anthropic-style caching already
-- makes a stable 35 KB of schemas cheap. BOGGART_TOOL_SEARCH=1 turns it on.
-- A local endpoint defers only MCP tools. A llama.cpp-style server renders the
-- tool list near the front of the prompt and caches by prefix, so each load
-- re-reads everything after it at prefill speed (6k tokens = 30s on a 49B), and
-- the local model tried (Valkyrie) never called tool_search for a built-in,
-- falling back to a core tool instead -- so built-ins stay offered in full. MCP
-- servers are the bulk though (devtools alone took a one-line prompt to 30k
-- tokens, 170s of prefill), so those still go behind tool_search.
-- BOGGART_TOOL_SEARCH=1 defers everything, =0 nothing.
local function is_local(url)
  local rest = tostring(url or ""):match("^%a+://(.*)$") or ""
  local host = rest:match("^%[([^%]]+)%]") or rest:match("^([^/:]+)") or ""
  return host == "localhost" or host == "::1" or host:match("^127%.") ~= nil
end
M.is_local = is_local

-- "all" (defer every non-core tool), "mcp" (defer only mcp__* tools) or false
function M.mode(route)
  local v = os.getenv("BOGGART_TOOL_SEARCH")
  if v == "0" or v == "off" or v == "false" then return false end
  if v == "1" or v == "on" or v == "true" then return "all" end
  return (type(route) == "table" and is_local(route.url)) and "mcp" or false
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
--   "words..."    ranked by term hits, name hits weighing more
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
  local scored = {}
  for _, c in ipairs(cands) do
    local name, desc = c.name:lower(), tostring(c.description or ""):lower()
    if not must or name:find(must, 1, true) then
      local s = must and 1 or 0
      for _, t in ipairs(terms) do
        if name == t then s = s + 10
        elseif name:find(t, 1, true) then s = s + 4 end
        if desc:find(t, 1, true) then s = s + 1 end
      end
      if s > 0 then scored[#scored + 1] = { name = c.name, s = s } end
    end
  end
  table.sort(scored, function(a, b)
    if a.s ~= b.s then return a.s > b.s end
    return a.name < b.name
  end)
  local out = {}
  for i = 1, math.min(max, #scored) do out[i] = scored[i].name end
  return out, {}
end

local function registry_cands()
  local tools = bog.tools
  local out = {}
  for _, name in ipairs(tools.names()) do
    if name ~= M.NAME and not name:find("^skill__") then
      out[#out + 1] = { name = name, description = tools.registry[name].description }
    end
  end
  return out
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
            cands = cands or registry_cands()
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

local function stub_schema(deferred)
  local lines = {
    "Load tools that are available but not yet in your tool list. Each line below is "
      .. "one such tool. Query with \"select:name1,name2\" for exact names, or with "
      .. "keywords (\"+prefix words\" requires the name to contain prefix). The "
      .. "matching tools' full schemas come back and they are callable from then on. "
      .. "Load before calling one so you know its arguments.",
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

-- The per-request tool offer: `list` (the schemas this agent may use) narrowed
-- to the core, whatever the transcript has loaded, and a tool_search carrying
-- stubs for the rest. Order follows `list`, so the offer only changes when a
-- load does.
function M.offer(list, sess)
  if type(list) ~= "table" then return list end
  local mode = M.mode(sess and sess.resolved_route)
  local defer = mode and #list > M.THRESHOLD
  local loaded = defer and M.loaded(sess) or {}
  local keep, deferred = {}, {}
  for _, t in ipairs(list) do
    if t.name ~= M.NAME and not defer then
      keep[#keep + 1] = t
    elseif t.name ~= M.NAME then
      local def = bog.tools and bog.tools.registry[t.name]
      local pinned = M.CORE[t.name] or loaded[t.name] or (def and def.defer == false)
        or (mode == "mcp" and t.name:sub(1, 5) ~= "mcp__")
      if pinned then keep[#keep + 1] = t else deferred[#deferred + 1] = t end
    end
  end
  if #deferred == 0 then return keep end
  keep[#keep + 1] = stub_schema(deferred)
  return keep
end

function M.run(a)
  a = type(a) == "table" and a or {}
  if type(a.query) ~= "string" or a.query:match("^%s*$") then
    return "Tool error: [validation_error] tool_search needs a 'query' "
      .. "(\"select:name\" or keywords)"
  end
  local names, missing = resolve(a.query, registry_cands(), a.max_results)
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
