-- toolsave.lua -- tools.save: keep a function a program wrote as a tool
-- (BBONE-136, BBONE-137, BBONE-138).
--
-- define_tool takes the body as a string, and a model writing Lua inside a
-- JSON string inside a Lua program gets the escaping wrong often enough that
-- it stops trying. tools.save takes the function itself: the program that
-- just used `function(args) ... end` successfully saves that same function.
--
-- A function value has no source of its own, so the host recovers it. Every
-- restricted program is compiled from a string the host kept (the sources
-- table tools.lua fills per program), and debug.getinfo says which lines of
-- that string the function spans. The span is cut down to exactly the
-- function expression by compiling candidates until one yields a function
-- with the same shape. Locals the function reaches (helpers, constants) come
-- along: each upvalue that is another function from the same program is
-- captured the same way, and each plain value is written out as a literal.
-- Anything else (a coroutine, a table holding functions) cannot be written
-- out, and saving fails with the name of the upvalue to fix.
--
-- Validation is advisory (BBONE-137): a missing description, a schema that is
-- not an object, or an example call that returns something other than a
-- string or JSON data comes back as warnings next to the saved revision. They
-- never stop the save; the evidence gate is where a tool earns trust, not here.
local M = {}

local function lines_of(text)
  local out = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do out[#out + 1] = line end
  return out
end

local function positions(line, word)
  local out, init = {}, 1
  while true do
    local s, e = line:find("%f[%w_]" .. word .. "%f[^%w_]", init)
    if not s then return out end
    out[#out + 1] = { s, e }
    init = e + 1
  end
end

-- The text of `fn` as an anonymous function expression, or nil, why.
local function expression(fn, sources)
  local info = debug.getinfo(fn, "Su")
  if info.what ~= "Lua" then return nil, "it is not a Lua function" end
  local src = sources[info.source]
  if not src then return nil, "its source is not one this program was compiled from" end
  if info.linedefined == 0 then return nil, "it is a whole chunk, not a function" end
  local L = lines_of(src)
  local first, last = info.linedefined, info.lastlinedefined
  local head, tail = L[first], L[last]
  if not head or not tail then return nil, "its lines are outside the source" end
  local middle = {}
  for i = first + 1, last - 1 do middle[#middle + 1] = L[i] end
  for _, s in ipairs(positions(head, "function")) do
    for _, e in ipairs(positions(tail, "end")) do
      local text
      if first == last then
        if e[1] > s[2] then text = head:sub(s[1], e[2]) end
      else
        local parts = { head:sub(s[1]) }
        for _, m in ipairs(middle) do parts[#parts + 1] = m end
        parts[#parts + 1] = tail:sub(1, e[2])
        text = table.concat(parts, "\n")
      end
      if text then
        -- `local function name(...)` and `function a.b(...)`: the name is the
        -- declaration's, not the function's; the expression drops it.
        text = text:gsub("^function%s+[%a_][%w_%.]*%s*%(", "function(", 1)
        -- An empty environment: constructing the closure runs none of its body.
        local chunk = load("return " .. text, "=toolsave", "t", {})
        if chunk then
          local okc, f = pcall(chunk)
          if okc and type(f) == "function" then
            local pi = debug.getinfo(f, "Su")
            if pi.nparams == info.nparams and pi.isvararg == info.isvararg
              and pi.lastlinedefined - pi.linedefined == last - first then
              return text
            end
          end
        end
      end
    end
  end
  return nil, "its source span could not be isolated (put the function on lines of its own)"
end

-- Plain data only: what restricted_data admits, and what util.serialize can
-- write back as a literal that rebuilds the same value.
local function plain(v, seen)
  local t = type(v)
  if t == "nil" or t == "boolean" or t == "number" or t == "string" then return true end
  if t ~= "table" then return false end
  seen = seen or {}
  if seen[v] then return false end
  seen[v] = true
  for k, x in next, v do
    if not plain(k, seen) or not plain(x, seen) then return false end
  end
  seen[v] = nil
  return true
end

local function literal(v)
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) == "number" then
    if math.type(v) == "integer" then return tostring(v) end
    if v ~= v then return "(0/0)" end
    if v == math.huge then return "math.huge" end
    if v == -math.huge then return "(-math.huge)" end
    return string.format("%.17g", v)
  end
  if type(v) == "table" then return require("util").serialize(v) end
  return tostring(v)
end

-- capture(fn, sources) -> body | nil, why. The body define_tool stores: the
-- locals fn reaches, then fn itself, called with the tool's args.
function M.capture(fn, sources)
  if type(fn) ~= "function" then return nil, "fn must be a function" end
  local names, order, defs, alias = {}, {}, {}, {}
  local MAIN = "__saved"
  local function declare(name, text)
    if defs[name] ~= nil and defs[name] ~= text then
      return nil, "two different values are both named " .. name .. "; rename one"
    end
    if defs[name] == nil then order[#order + 1] = name; defs[name] = text end
    return true
  end
  local visit
  visit = function(f, name)
    if names[f] then
      if name and name ~= names[f] then alias[#alias + 1] = { name, names[f] } end
      return true
    end
    names[f] = name or MAIN
    local text, why = expression(f, sources)
    if not text then return nil, (name and ("helper " .. name) or "fn") .. ": " .. why end
    local i = 1
    while true do
      local up, v = debug.getupvalue(f, i)
      if not up then break end
      if up ~= "_ENV" then
        if type(v) == "function" then
          local ok, err = visit(v, up)
          if not ok then return nil, err end
        elseif plain(v) then
          local ok, err = declare(up, literal(v))
          if not ok then return nil, err end
        else
          return nil, "upvalue " .. up .. " is a " .. type(v)
            .. " holding more than data; only functions from this program and plain data can be saved"
        end
      end
      i = i + 1
    end
    local ok, err = declare(names[f], text)
    if not ok then return nil, err end
    return true
  end
  local ok, err = visit(fn, nil)
  if not ok then return nil, err end
  local out = { "local " .. table.concat(order, ", ") }
  for _, n in ipairs(order) do out[#out + 1] = n .. " = " .. defs[n] end
  for _, a in ipairs(alias) do
    if defs[a[1]] == nil then out[1] = out[1] .. ", " .. a[1] end
    out[#out + 1] = a[1] .. " = " .. a[2]
  end
  out[#out + 1] = "return " .. MAIN .. "(args)"
  return table.concat(out, "\n")
end

-- Advisory checks on a save (BBONE-137). Returns a list of warning strings.
function M.check(spec, fn)
  local w = {}
  if type(spec.description) ~= "string" or spec.description == "" then
    w[#w + 1] = "no description: tools.search finds a tool by what it says it does"
  end
  local schema = spec.input_schema or spec.schema
  if schema == nil then
    w[#w + 1] = "no input schema: callers will see no parameters"
  elseif type(schema) ~= "table" or schema.type ~= "object" then
    w[#w + 1] = "the input schema is not a JSON object schema ({type='object', properties=...})"
  else
    local props = type(schema.properties) == "table" and schema.properties or {}
    for k, p in pairs(props) do
      if type(p) ~= "table" or p.type == nil then
        w[#w + 1] = "property " .. tostring(k) .. " has no type"
      end
    end
    for _, r in ipairs(type(schema.required) == "table" and schema.required or {}) do
      if props[r] == nil then w[#w + 1] = "required " .. tostring(r) .. " is not a property" end
    end
  end
  local info = debug.getinfo(fn, "u")
  if info.nparams ~= 1 or info.isvararg then
    w[#w + 1] = "a tool is called with one table, args; this function takes "
      .. info.nparams .. (info.isvararg and " and varargs" or "")
  end
  -- One trial call when the caller gave an example: the only way to learn
  -- what it returns without guessing. It runs inside the saving program's own
  -- budget and authority, so it can do nothing the program could not.
  if spec.example ~= nil then
    local okr, res = pcall(fn, spec.example)
    if not okr then
      w[#w + 1] = "the example call raised: " .. tostring(res)
    elseif type(res) ~= "string" then
      -- plain(), not the sandbox's restricted_data: that one marks the
      -- calling coroutine failed, and a warning must not fail the program.
      if type(res) ~= "table" or not plain(res) then
        w[#w + 1] = "the example call returned a " .. type(res) .. ", not a string or JSON data"
      end
    end
  end
  return w
end

-- save(spec, sources, call) -> result table for the program.
-- `call` is the program's tools.call, so the write goes through define_tool
-- under the program's own policy: saving is a write like any other.
function M.save(spec, sources, call)
  if type(spec) ~= "table" then
    return { ok = false, error = "tools.save takes a table {name=, fn=, description=, input_schema=, scope=}" }
  end
  if type(spec.name) ~= "string" or not spec.name:match("^[%a_][%w_]*$") then
    return { ok = false, error = "tools.save needs a name matching [A-Za-z_][A-Za-z0-9_]*" }
  end
  if type(spec.fn) ~= "function" then
    return { ok = false, error = "tools.save needs fn, the function itself (not its source)" }
  end
  local body, why = M.capture(spec.fn, sources)
  if not body then return { ok = false, error = "cannot save " .. spec.name .. ": " .. why } end
  local warnings = M.check(spec, spec.fn)
  local schema = spec.input_schema or spec.schema
  if type(schema) ~= "table" then schema = nil end
  local args = { name = spec.name, lua = body, input_schema = schema,
    description = (type(spec.description) == "string" and spec.description ~= "") and spec.description or spec.name,
    scope = spec.scope or "project", expected_revision = spec.expected_revision,
    cpu = spec.cpu == true or nil }
  local text = call("define_tool", args)
  text = type(text) == "string" and text or tostring(text)
  if text:match("^Tool error:") then return { ok = false, error = text, warnings = warnings } end
  return { ok = true, name = spec.name, scope = args.scope,
    revision = text:match("revision=(%x+)"), warnings = warnings, message = text, source = body }
end

return M
