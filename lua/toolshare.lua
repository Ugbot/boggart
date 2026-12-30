-- toolshare.lua -- private tools, the shared scope, publishing and removal
-- (BBONE-139, BBONE-140).
--
-- session, project and global tools are private: only this user's agent wrote
-- them and only this user's agent loads them. The shared scope is a tools
-- directory more than one person (or machine) loads, so a tool there runs in
-- sessions its author never sees. Two rules follow:
--
--   * Nothing is written there by define_tool. A tool gets there only through
--     publish: the owner reviews the exact source (the permission ask shows
--     it), names the revision they reviewed, and the tool passes the harden
--     evidence gate (harden.tool_gate). The published file is byte-for-byte
--     the private revision that was reviewed, so the shared revision id equals
--     it. Runs already admitted keep the version they pinned (lua/tools.lua
--     new_run), so a publish mid-run changes only later runs.
--   * A shared tool that another shared tool calls cannot be removed, and a
--     tool cannot be published while it calls a tool that is not shared: in
--     both cases someone else's session would find a call to nothing.
--
-- The shared directory is $BOGGART_SHARED_TOOLS when set (point it at a synced
-- or mounted folder), else <userdir>/shared/tools.
local M = {}

local util = require("util")
local json = require("json")

local function T() return require("tools") end

function M.dir() return T().tools_dir("shared") end

M.PRIVATE = { session = true, project = true, ["global"] = true }

-- calls(body) -> sorted list of the tool names a body calls by literal name.
-- tools.call is the only way a body reaches another tool; a name computed at
-- run time cannot be seen here, which is why publish also tests the tool.
function M.calls(body)
  local seen, out = {}, {}
  for _, n in tostring(body or ""):gmatch("tools%s*%.%s*call%s*%(%s*([\"'])([%a_][%w_]*)%1") do
    if not seen[n] then seen[n] = true; out[#out + 1] = n end
  end
  table.sort(out)
  return out
end

-- The shared tool files, as { name -> { text, def } }. Read from disk, not
-- the registry: a private tool of the same name may be shadowing one.
function M.shared_tools()
  local dir, out = M.dir(), {}
  if sys.stat(dir) ~= "dir" then return out end
  for _, f in ipairs(sys.listdir(dir) or {}) do
    local name = f:match("^([%a_][%w_]*)%.lua$")
    if name then
      local text = util.read_file(dir .. "/" .. f)
      local chunk = text and load(text, "@" .. dir .. "/" .. f, "t", {})
      local okd, def = false, nil
      if chunk then okd, def = pcall(chunk) end
      if okd and type(def) == "table" and type(def.body) == "string" then
        out[name] = { text = text, def = def }
      end
    end
  end
  return out
end

-- dependents(name) -> sorted names of the shared tools whose body calls `name`.
function M.dependents(name)
  local out = {}
  for other, t in pairs(M.shared_tools()) do
    if other ~= name then
      for _, c in ipairs(M.calls(t.def.body)) do
        if c == name then out[#out + 1] = other; break end
      end
    end
  end
  table.sort(out)
  return out
end

-- The private source of `name` in `scope`: the exact tool file text, its
-- revision and the def it decodes to. A session tool has no file, so its text
-- is rendered the way define_tool would have written it, which is also how
-- its revision was computed.
function M.private_source(name, scope)
  local tools = T()
  if scope == "session" then
    local d = tools.registry[name]
    if not (d and d.body and d.scope == "session") then return nil, "no session tool " .. name end
    -- The shared copy would be a plain tool, free of the manifest that holds
    -- the pack it came from (lua/packtrust.lua).
    if d.subject then return nil, name .. " belongs to the shared pack " .. d.subject.id .. "; share the pack" end
    local text = tools.render_tool_file(name, d.description or name,
      d.input_schema or { type = "object", properties = {} }, d.body, d.cpu)
    return { text = text, revision = tools.revision_of(text), body = d.body,
      description = d.description, input_schema = d.input_schema }
  end
  local path = tools.tools_dir(scope) .. "/" .. name .. ".lua"
  local text = util.read_file(path)
  if not text then return nil, string.format("no %s tool %s", scope, name) end
  local chunk = load(text, "@" .. path, "t", {})
  local okd, def = false, nil
  if chunk then okd, def = pcall(chunk) end
  if not (okd and type(def) == "table" and type(def.body) == "string") then
    return nil, path .. " is not a tool file"
  end
  return { text = text, revision = tools.revision_of(text), body = def.body, path = path,
    description = def.description, input_schema = def.input_schema }
end

-- Which private scope holds `name`: the registry's when it is private, else
-- the first of project, global that has a file.
local function find_scope(name)
  local tools = T()
  local d = tools.registry[name]
  if d and d.body and M.PRIVATE[d.scope or ""] then return d.scope end
  for _, s in ipairs({ "project", "global" }) do
    if sys.stat(tools.tools_dir(s) .. "/" .. name .. ".lua") == "file" then return s end
  end
  return nil
end

-- review(input) -> { old, new, summary, label } for the permission ask: the
-- exact source that would be published, against what is shared now. The run
-- refuses unless that source is still at expected_revision, so a source that
-- changes after the ask was answered is never what gets published.
function M.review(input)
  input = type(input) == "table" and input or {}
  local name = input.name
  if type(name) ~= "string" or not name:match("^[%a_][%w_]*$") then return nil end
  local scope = input.from or find_scope(name)
  if not M.PRIVATE[scope or ""] then return nil end
  local src = M.private_source(name, scope)
  if not src then return nil end
  local old = util.read_file(M.dir() .. "/" .. name .. ".lua") or ""
  local note = ""
  if input.expected_revision ~= nil and tostring(input.expected_revision) ~= src.revision then
    note = string.format(" [source is at %s, not %s: will be refused]", src.revision,
      tostring(input.expected_revision))
  end
  return { old = old, new = src.text, label = "shared/" .. name .. ".lua",
    summary = string.format("publish %s tool '%s' revision %s to shared%s", scope, name,
      src.revision, note) }
end

-- Run the publish cases against the exact source under review, compiled
-- afresh. Not through the registry: the live entry may be another scope's
-- copy, and a calling run's pins may hold an older revision, and either would
-- make the evidence about other code. The body's own tools.call crossings are
-- admitted as usual. Off the loop: a case may compute up to its deadline, and
-- every other agent's turn and request would wait for each one.
local function run_cases(name, src, cases)
  local tools = T()
  local out = {}
  if type(cases) ~= "table" or #cases == 0 then return out end
  local okb, def = pcall(tools.build_def, name, src.description or name, src.input_schema, src.body)
  if not okb then
    out[1] = { passed = false, detail = "the source does not compile: " .. tostring(def) }
    return out
  end
  for i, c in ipairs(cases) do
    local args = type(c) == "table" and c.args or nil
    if args == nil or args == json.null then args = {} end
    if type(args) ~= "table" then
      out[#out + 1] = { passed = false, detail = "case " .. i .. ": args must be an object" }
    else
      local okr, res = pcall(tools.run_apart, name, def, args)
      local text = okr and (type(res) == "string" and res or json.encode(res)) or tostring(res)
      local passed = okr and not text:match("^Tool error:")
      local expect = type(c) == "table" and c.expect or nil
      if passed and type(expect) == "string" and not text:find(expect, 1, true) then
        passed = false
        text = "expected the result to contain " .. string.format("%q", expect) .. ", got: " .. text
      end
      out[#out + 1] = { passed = passed, detail = text:sub(1, 300) }
    end
  end
  return out
end

local function usage_stats(name, scope)
  local tools = T()
  if not bog.db or not bog.store or not bog.store.tool_stats then return nil end
  local project = scope == "project" and tools.project_root() or ""
  local okq, rows = pcall(bog.store.tool_stats, project)
  if not okq then return nil end
  for _, r in ipairs(rows) do
    if r.name == name and r.scope == scope and (r.project or "") == project then
      return { calls = r.calls or 0, failures = r.failures or 0 }
    end
  end
  return nil
end

-- Remove the private copy once it is shared: keeping it would shadow the
-- shared tool for its owner, who would then test and fix a copy nobody else
-- runs. It is archived first, so the move can be undone from the Library.
local function retire_private(name, scope)
  local tools = T()
  if scope == "session" then
    tools.registry[name] = nil
    return true
  end
  local dir = tools.tools_dir(scope)
  pcall(require("toolrevisions").archive, dir, name)
  local ok, err = os.remove(dir .. "/" .. name .. ".lua")
  if not ok then return nil, err end
  if bog.store and bog.store.tool_forget then
    pcall(bog.store.tool_forget, name, scope, scope == "project" and tools.project_root() or "")
  end
  local d = tools.registry[name]
  if d and d.scope == scope then tools.registry[name] = nil end
  return true
end

-- publish(args) -> message | Tool error string
--   args = { name=, from=session|project|global, expected_revision=,
--            shared_revision=, cases={ {args=, expect=}... } }
function M.publish(a)
  local tools = T()
  a = type(a) == "table" and a or {}
  local name = a.name
  if type(name) ~= "string" or not name:match("^[%a_][%w_]*$") then
    return tools.err(tools.ERR.validation, "publish_tool needs a 'name' matching [A-Za-z_][A-Za-z0-9_]*")
  end
  local scope = (a.from ~= nil and a.from ~= json.null) and a.from or find_scope(name)
  if not M.PRIVATE[scope or ""] then
    return tools.err(tools.ERR.validation, "publish_tool publishes a session, project or global tool "
      .. "(from=%s); no private tool '%s' was found", tostring(scope), name)
  end
  local src, why = M.private_source(name, scope)
  if not src then return tools.err(tools.ERR.not_found, "%s", why) end

  -- The owner names the revision they reviewed; anything else is refused, so
  -- what is published is exactly what was read.
  local expected = a.expected_revision
  if type(expected) ~= "string" or expected == "" then
    return tools.err(tools.ERR.validation, "publish_tool needs expected_revision: the revision of "
      .. "'%s' you reviewed (it is at %s now)", name, src.revision)
  end
  if expected ~= src.revision then
    return tools.err(tools.ERR.validation, "revision conflict: %s (scope=%s) is at revision %s, not %s; "
      .. "review it again and publish that", name, scope, src.revision, expected)
  end

  -- Replacing a shared tool is an update to something others run: the caller
  -- says which shared revision they are replacing.
  local shared_cur = tools.current_revision("shared", name)
  local sr = a.shared_revision
  if sr == json.null then sr = nil end
  if shared_cur ~= "none" and sr == nil then
    return tools.err(tools.ERR.validation, "a shared '%s' already exists at revision %s; pass "
      .. "shared_revision=%q to replace it", name, shared_cur, shared_cur)
  end
  if sr ~= nil and tostring(sr) ~= shared_cur then
    return tools.err(tools.ERR.validation, "revision conflict: shared %s is at revision %s, not %s",
      name, shared_cur, tostring(sr))
  end

  -- Every tool it calls must be one that every session loading shared tools
  -- has: another shared tool or a built-in.
  local shared = M.shared_tools()
  local missing = {}
  for _, c in ipairs(M.calls(src.body)) do
    local d = tools.registry[c]
    if c ~= name and not shared[c] and not (d and not d.body) then missing[#missing + 1] = c end
  end
  if #missing > 0 then
    return tools.err(tools.ERR.validation, "'%s' calls %s, which %s not shared; publish %s first",
      name, table.concat(missing, ", "), #missing == 1 and "is" or "are",
      #missing == 1 and "it" or "them")
  end

  local evidence = { cases = run_cases(name, src, a.cases),
    stats = usage_stats(name, scope), min_obs = a.min_obs }
  local okg, gerr = require("harden").tool_gate(evidence)
  if not okg then
    return tools.err(tools.ERR.validation, "evidence gate refused '%s' [%s]: %s", name,
      gerr.code, gerr.detail)
  end

  -- the loop went on while the cases ran: what was checked above must still hold
  local now_src = M.private_source(name, scope)
  local now_shared = tools.current_revision("shared", name)
  if not now_src or now_src.revision ~= src.revision or now_shared ~= shared_cur then
    return tools.err(tools.ERR.validation, "revision conflict: %s changed while its cases ran "
      .. "(%s is at %s, shared at %s); nothing was published", name, scope,
      now_src and now_src.revision or "none", now_shared)
  end

  local dir = M.dir()
  sys.mkdir_p(dir)
  require("toolrevisions").archive(dir, name)
  local okw, werr = util.write_file(dir .. "/" .. name .. ".lua", src.text)
  if not okw then return tools.err(tools.ERR.capability, "could not publish: %s", tostring(werr)) end
  local okr, rerr = retire_private(name, scope)
  if not okr then
    return tools.err(tools.ERR.capability, "published, but could not remove the %s copy: %s",
      scope, tostring(rerr))
  end
  tools.reload_tools()
  local d = tools.registry[name]
  if d and d.scope == "shared" then tools.record_provenance(name, d) end
  local passed = 0
  for _, c in ipairs(evidence.cases) do if c.passed then passed = passed + 1 end end
  return string.format("Published tool '%s' to shared (revision=%s, from %s; replaced %s). "
    .. "Evidence: %d passing case(s), %d recorded call(s). Persisted to %s/%s.lua",
    name, src.revision, scope, shared_cur, passed, evidence.stats and evidence.stats.calls or 0,
    dir, name)
end

-- remove(name, scope) -> true | nil, why
-- Deletes a saved tool from one scope, archiving it first. A shared tool that
-- another shared tool calls is refused, with the callers named.
function M.remove(name, scope)
  local tools = T()
  if type(name) ~= "string" or not name:match("^[%a_][%w_]*$") then return nil, "bad tool name" end
  if scope == "shared" then
    local deps = M.dependents(name)
    if #deps > 0 then
      return nil, string.format("shared tool '%s' is called by shared tool%s %s; remove or "
        .. "republish %s first", name, #deps == 1 and "" or "s", table.concat(deps, ", "),
        #deps == 1 and "it" or "them")
    end
  elseif not M.PRIVATE[scope or ""] then
    return nil, "scope must be session, project, global or shared"
  end
  if scope == "session" then
    local d = tools.registry[name]
    if not (d and d.body and d.scope == "session") then return nil, "no session tool " .. name end
    tools.registry[name] = nil
    if bog.store and bog.store.tool_forget then pcall(bog.store.tool_forget, name, "session", "") end
    return true
  end
  local dir = scope == "shared" and M.dir() or tools.tools_dir(scope)
  local path = dir .. "/" .. name .. ".lua"
  if sys.stat(path) ~= "file" then return nil, string.format("no %s tool %s", scope, name) end
  pcall(require("toolrevisions").archive, dir, name)
  local ok, err = os.remove(path)
  if not ok then return nil, "could not delete " .. path .. ": " .. tostring(err) end
  -- The usage row goes too: those counts describe a procedure that no longer
  -- exists, and would otherwise attach to the next tool that takes the name.
  if bog.store and bog.store.tool_forget then
    pcall(bog.store.tool_forget, name, scope, scope == "project" and tools.project_root() or "")
  end
  local d = tools.registry[name]
  if d and d.scope == scope then tools.registry[name] = nil end
  -- A tool this one shadowed (a global under a project tool, a shared one
  -- under either) is the one in effect now.
  tools.reload_tools()
  return true
end

return M
