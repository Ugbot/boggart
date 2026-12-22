-- apiimport.lua -- an OpenAPI document's operations as tools (BBONE-153).
--
-- A service that publishes an OpenAPI (3.x) or Swagger (2.0) document already
-- says, per operation, what it takes and what it answers. normalize() turns
-- that into one tool description per operation; call() performs one. The
-- generation store and registration are lua/apiproviders.lua; the starter
-- catalog is lua/apirecipes.lua.
--
--   normalize(doc, opts) -> { title, base_url, ops = { op, ... } } | nil, err
--   call(op, cfg, args)  -> the result string the model sees
--
-- What the model gets to choose and what it does not:
--   * the effect class comes from the HTTP method, never from the document's
--     prose: GET/HEAD/OPTIONS read, POST/PUT/PATCH write, DELETE destructive.
--     A spec that calls a POST "safe" does not get to skip the permission
--     check, because the server, not the summary, decides what a POST does.
--   * the host is the provider's, fixed at import. Path parameters are
--     percent-encoded whole (a "/" included), so a value cannot climb out of
--     its segment or name another endpoint.
--   * credentials are attached in C from a sealed secret, a key slot bound to
--     the host, or an environment variable; no parameter can set
--     Authorization, Cookie or Host.
--   * a response counts as a success only when its status is one the
--     operation declares (BBONE-153 "declared-success-only"): a 200 from an
--     operation that declares only 201 is reported as an error with its body,
--     because an API answering outside its contract (a login page, a proxy's
--     200 error page) is the case a model most easily mistakes for success.
--     An operation that declares no 2xx at all accepts any 2xx.
local json = require("json")
local M = {}

M.EFFECT = { get = "read", head = "read", options = "read",
  post = "write", put = "write", patch = "write", delete = "destructive" }
M.METHODS = { "get", "put", "post", "delete", "options", "head", "patch" }
M.MAX_RESULT = 64 * 1024     -- bytes of a response body handed to the model
M.MAX_ERROR_BODY = 2048      -- bytes of a failing response quoted in the error
M.MAX_DEPTH = 10             -- schema nesting kept; deeper becomes {}
M.MAX_DESC = 1024
M.TIMEOUT = 30
M.NAME_MAX = 64              -- the model APIs' tool name limit

-- Headers a parameter may never set: the credential is attached in C, and the
-- transport owns the framing ones.
M.RESERVED_HEADERS = { authorization = true, cookie = true, host = true, ["content-type"] = true,
  ["content-length"] = true, ["proxy-authorization"] = true, ["transfer-encoding"] = true }

-- Keys that make a schema longer without telling a model anything it acts on.
local DROP_KEYS = { example = true, examples = true, xml = true, externalDocs = true, discriminator = true }

-- ---- $ref ---------------------------------------------------------------------

local function pointer(doc, ref)
  if type(ref) ~= "string" or ref:sub(1, 2) ~= "#/" then return nil end
  local node = doc
  for raw in ref:sub(3):gmatch("[^/]+") do
    local part = raw:gsub("~1", "/"):gsub("~0", "~")
    if type(node) ~= "table" then return nil end
    node = node[part]
  end
  return node
end

-- A deep copy with local $refs inlined. A ref already being expanded on this
-- path is a recursive schema (a tree node, a comment thread): it becomes a
-- described {} rather than an infinite table. Remote refs are not fetched --
-- importing one document must not reach out to others -- and become {} too.
local function resolve(doc, node, stack, depth)
  if type(node) ~= "table" or node == json.null then return node end
  if depth > M.MAX_DEPTH then return {} end
  local ref = node["$ref"]
  if type(ref) == "string" then
    if stack[ref] then return { description = "(recursive: " .. ref:match("[^/]*$") .. ")" } end
    local target = pointer(doc, ref)
    if type(target) ~= "table" then return { description = "(unresolved: " .. ref .. ")" } end
    stack[ref] = true
    local out = resolve(doc, target, stack, depth + 1)
    stack[ref] = nil
    return out
  end
  local out = {}
  for k, v in pairs(node) do
    if v ~= json.null and not DROP_KEYS[k] and not (type(k) == "string" and k:sub(1, 2) == "x-") then
      out[k] = resolve(doc, v, stack, depth + 1)
    end
  end
  return out
end
M.resolve = function(doc, node) return resolve(doc, node, {}, 0) end

-- ---- names ------------------------------------------------------------------------

local function short_hash(s)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
  return string.format("%06x", h % 16777216)
end

-- A tool name from the operation: its operationId when it has one, else
-- method + path. Anything outside [A-Za-z0-9_-] is "_"; too long keeps its
-- head and gains a hash of the whole, so two long ids sharing a prefix differ.
function M.op_name(prefix, raw, max)
  max = max or M.NAME_MAX
  local body = (raw:gsub("[^%w_%-]", "_"):gsub("_+", "_"))
  body = (body:gsub("^_", ""):gsub("_$", ""))
  local s = prefix .. body
  if #s > max then s = s:sub(1, max - 7) .. "_" .. short_hash(prefix .. raw) end
  return s
end

-- ---- normalize ----------------------------------------------------------------------

local function str(v) return type(v) == "string" and v or nil end

local function clip(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  return s:sub(1, n - 3) .. "..."
end

-- A Swagger 2 parameter carries its schema inline (type, items, enum...).
local SCHEMA_KEYS = { "type", "format", "items", "enum", "default", "minimum", "maximum",
  "minLength", "maxLength", "pattern", "collectionFormat" }
local function param_schema(doc, p)
  if type(p.schema) == "table" then return resolve(doc, p.schema, {}, 1) end
  local s = {}
  for _, k in ipairs(SCHEMA_KEYS) do if p[k] ~= nil and k ~= "collectionFormat" then s[k] = resolve(doc, p[k], {}, 1) end end
  if s.type == "file" then s.type = "string" end
  return s
end

-- The base URL an operation is sent to. A relative server URL is resolved
-- against the document's own URL when it came from one.
local function server_url(doc, servers, source)
  if type(servers) == "table" and type(servers[1]) == "table" and str(servers[1].url) then
    local s = servers[1]
    local url = s.url:gsub("{([^}]+)}", function(v)
      local var = type(s.variables) == "table" and s.variables[v]
      return type(var) == "table" and str(var.default) or ("{" .. v .. "}")
    end)
    if url:match("^https?://") then return (url:gsub("/+$", "")) end
    local origin = type(source) == "string" and source:match("^(https?://[^/]+)")
    if origin and url:sub(1, 1) == "/" then return (origin .. url):gsub("/+$", "") end
    return nil
  end
  if str(doc.host) then
    local scheme = type(doc.schemes) == "table" and doc.schemes[1] or "https"
    for _, sc in ipairs(type(doc.schemes) == "table" and doc.schemes or {}) do
      if sc == "https" then scheme = "https" end
    end
    return (scheme .. "://" .. doc.host .. (str(doc.basePath) or "")):gsub("/+$", "")
  end
  return nil
end

local function success_codes(responses)
  local out = {}
  for code in pairs(type(responses) == "table" and responses or {}) do
    local c = tostring(code)
    if c:match("^2%d%d$") or c:upper() == "2XX" then out[#out + 1] = c:upper() end
  end
  table.sort(out)
  return out
end

-- Does an include entry select this operation? Entries are an operationId or
-- "METHOD /path" exactly as the document writes the path.
local function selector(include)
  if not include then return function() return true end end
  local set = {}
  for _, e in ipairs(include) do
    local m, p = e:match("^(%a+)%s+(/.*)$")
    set[m and (m:upper() .. " " .. p) or e] = true
  end
  return function(method, path, id)
    return (id and set[id]) or set[method:upper() .. " " .. path] or false
  end
end

-- normalize(doc, opts): opts.include (list of selectors; nil = every
-- operation), opts.drop_params (names never offered, e.g. a token parameter
-- the credential replaces), opts.source (where the document came from),
-- opts.prefix (prepended to each tool name).
function M.normalize(doc, opts)
  opts = opts or {}
  if type(doc) ~= "table" then return nil, "the document is not a JSON object" end
  local v3 = str(doc.openapi) and doc.openapi:match("^3") ~= nil
  local v2 = doc.swagger == "2.0"
  if not (v3 or v2) then return nil, "not an OpenAPI 3.x or Swagger 2.0 document (no openapi/swagger version)" end
  if type(doc.paths) ~= "table" then return nil, "the document has no paths" end
  local info = type(doc.info) == "table" and doc.info or {}
  local base = server_url(doc, doc.servers, opts.source)
  local wanted = selector(opts.include)
  local drop = {}
  for _, n in ipairs(opts.drop_params or {}) do drop[n] = true end
  local consumes = type(doc.consumes) == "table" and doc.consumes or nil

  local ops, used, paths = {}, {}, {}
  for p in pairs(doc.paths) do paths[#paths + 1] = p end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local item = doc.paths[path]
    if type(item) == "table" and item["$ref"] then item = M.resolve(doc, item) end
    for _, method in ipairs(M.METHODS) do
      local o = type(item) == "table" and item[method]
      if type(o) == "table" and wanted(method, path, str(o.operationId)) and not o.deprecated then
        local op = { method = method:upper(), path = path, effect = M.EFFECT[method],
          operation_id = str(o.operationId), params = {}, success = success_codes(o.responses) }
        op.base_url = server_url(doc, o.servers, opts.source) or server_url(doc, item.servers, opts.source)
        -- path-level parameters, overridden by the operation's own (same name and in)
        local merged, order = {}, {}
        -- (two slots, not ipairs: a path with no parameters is a nil first slot)
        for slot = 1, 2 do
          local list = slot == 1 and item.parameters or o.parameters
          for _, raw in ipairs(type(list) == "table" and list or {}) do
            local prm = M.resolve(doc, raw)
            if type(prm) == "table" and str(prm.name) and str(prm["in"]) then
              local k = prm["in"] .. "\0" .. prm.name
              if not merged[k] then order[#order + 1] = k end
              merged[k] = prm
            end
          end
        end
        local props, required, body_param, form = {}, {}, nil, {}
        for _, k in ipairs(order) do
          local prm = merged[k]
          local where = prm["in"]
          local skip = drop[prm.name] or where == "cookie"
            or (where == "header" and M.RESERVED_HEADERS[prm.name:lower()])
          if not skip and where == "body" then
            body_param = prm
          elseif not skip then
            local prop = prm.name
            if props[prop] then prop = prm.name .. "_" .. where end
            local sch = param_schema(doc, prm)
            sch.description = sch.description or (str(prm.description) and clip(prm.description, 300)) or nil
            props[prop] = sch
            local req = prm.required == true or where == "path"
            if req then required[#required + 1] = prop end
            op.params[#op.params + 1] = { name = prm.name, ["in"] = where, prop = prop, required = req,
              explode = prm.explode ~= false and prm.collectionFormat ~= "csv" }
            if where == "formData" then form[#form + 1] = prop end
          end
        end
        -- the request body, under one property so it cannot collide with a parameter
        local bprop = props.body and "request_body" or "body"
        if v3 and type(o.requestBody) == "table" then
          local rb = M.resolve(doc, o.requestBody)
          local content = type(rb.content) == "table" and rb.content or {}
          local ctype
          for _, c in ipairs({ "application/json", "application/x-www-form-urlencoded" }) do
            if content[c] then ctype = c; break end
          end
          if not ctype then
            local cs = {}
            for c in pairs(content) do cs[#cs + 1] = c end
            table.sort(cs)
            for _, c in ipairs(cs) do if c:match("json") then ctype = c; break end end
            ctype = ctype or cs[1]
          end
          if ctype then
            local sch = type(content[ctype]) == "table" and content[ctype].schema or {}
            props[bprop] = type(sch) == "table" and sch or {}
            if str(rb.description) then props[bprop].description = clip(rb.description, 300) end
            op.body = { prop = bprop, content_type = ctype, required = rb.required == true }
            if rb.required then required[#required + 1] = bprop end
          end
        elseif body_param then
          local sch = param_schema(doc, body_param)
          props[bprop] = sch
          local oc = type(o.consumes) == "table" and o.consumes or consumes
          op.body = { prop = bprop, content_type = (oc and oc[1]) or "application/json",
            required = body_param.required == true }
          if body_param.required then required[#required + 1] = bprop end
        elseif #form > 0 then
          op.form = true
        end

        local id = op.operation_id or (method .. "_" .. path)
        local name = M.op_name(opts.prefix or "", id, opts.name_max)
        if used[name] then name = M.op_name(opts.prefix or "", id .. "_" .. method .. path, opts.name_max) end
        used[name] = true
        op.name = name
        local head = str(o.summary) or ""
        local desc = str(o.description) or ""
        if desc ~= "" and desc ~= head then head = head ~= "" and (head .. "\n" .. desc) or desc end
        op.description = clip(op.method .. " " .. path .. (head ~= "" and (" -- " .. head) or ""), M.MAX_DESC)
        local schema = { type = "object", properties = props }
        if #required > 0 then schema.required = required end
        op.input_schema = schema
        ops[#ops + 1] = op
      end
    end
  end
  return { title = str(info.title), version = str(info.version), base_url = base, ops = ops }
end

-- ---- call ------------------------------------------------------------------------------

local function pct(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end
M.pct = pct

local function scalar(v)
  if type(v) == "boolean" then return v and "true" or "false" end
  if type(v) == "table" then return json.encode(v) end
  if math.type(v) == "float" and v == math.floor(v) and v >= -2^53 and v <= 2^53 then
    return string.format("%d", v)
  end
  return tostring(v)
end

local function form_encode(pairs_list)
  local out = {}
  for _, kv in ipairs(pairs_list) do out[#out + 1] = pct(kv[1]) .. "=" .. pct(kv[2]) end
  return table.concat(out, "&")
end

-- The request performer. Tests replace it; it is called with lhttp's request
-- table and returns (status, body) or (nil, reason).
function M.request(req)
  if not (http and http.request) then return nil, "http is unavailable" end
  local ok, status, body = pcall(http.request, req)
  if not ok then return nil, tostring(status) end
  return status, body
end

-- The credential for one request, as lhttp fields; the value of a sealed
-- secret or a slot never passes through here.
local function attach_auth(req, a)
  if type(a) ~= "table" or a.type == nil or a.type == "none" then return true end
  local style
  if a.type == "bearer" then style = "bearer"
  elseif a.type == "header" and type(a.name) == "string" then style = "header:" .. a.name
  else return nil, "auth type '" .. tostring(a.type) .. "' is not supported for imported APIs" end
  req.auth_style = style
  if a.secret then
    local has = auth and auth.has_secret
    if has and not has(a.secret) then
      return nil, "the stored secret " .. a.secret .. " is not set (boggart mcp secret set " .. a.secret .. ")"
    end
    req.auth_secret = a.secret
  elseif a.slot then
    req.auth, req.key_slot = true, a.slot
  elseif a.env then
    local v = os.getenv(a.env)
    if not v or v == "" then return nil, "the environment variable " .. a.env .. " is not set" end
    req.auth_key = v
  else
    return nil, "auth needs a secret, a slot or an env variable"
  end
  return true
end

local function status_ok(op, status)
  if #op.success == 0 then return status >= 200 and status < 300 end
  for _, c in ipairs(op.success) do
    if c == "2XX" and status >= 200 and status < 300 then return true end
    if tonumber(c) == status then return true end
  end
  return false
end
M.status_ok = status_ok

-- call(op, cfg, args): cfg = { base_url, auth, headers = {Name = value}, timeout }.
function M.call(op, cfg, args)
  cfg = cfg or {}
  args = type(args) == "table" and args or {}
  local base = cfg.base_url or op.base_url
  if not base then return "Tool error: [config] this API has no base URL; re-import it with --base URL" end
  local byname, missing = {}, {}
  for _, p in ipairs(op.params) do
    if p["in"] == "path" then byname[p.name] = p end
    if p.required and args[p.prop] == nil then missing[#missing + 1] = p.prop end
  end
  if op.body and op.body.required and args[op.body.prop] == nil then missing[#missing + 1] = op.body.prop end
  if #missing > 0 then
    return "Tool error: [invalid_args] missing required: " .. table.concat(missing, ", ")
  end
  local path = op.path:gsub("{([^}]+)}", function(n)
    local p = byname[n]
    return p and pct(scalar(args[p.prop])) or ("{" .. n .. "}")
  end)
  local query, form, headers = {}, {}, {}
  for k, v in pairs(cfg.headers or {}) do headers[#headers + 1] = k .. ": " .. tostring(v) end
  table.sort(headers)
  for _, p in ipairs(op.params) do
    local v = args[p.prop]
    if v ~= nil and v ~= json.null then
      local list = (type(v) == "table" and #v > 0) and v or nil
      if p["in"] == "query" or p["in"] == "formData" then
        local dest = p["in"] == "query" and query or form
        if list and p.explode then
          for _, x in ipairs(list) do dest[#dest + 1] = { p.name, scalar(x) } end
        elseif list then
          local parts = {}
          for i, x in ipairs(list) do parts[i] = scalar(x) end
          dest[#dest + 1] = { p.name, table.concat(parts, ",") }
        else
          dest[#dest + 1] = { p.name, scalar(v) }
        end
      elseif p["in"] == "header" then
        local s = scalar(v)
        if s:find("[\r\n]") then return "Tool error: [invalid_args] header " .. p.name .. " has a line break" end
        headers[#headers + 1] = p.name .. ": " .. s
      end
    end
  end
  local url = base .. path
  if #query > 0 then url = url .. (url:find("?", 1, true) and "&" or "?") .. form_encode(query) end
  local req = { url = url, method = op.method, headers = headers, timeout = cfg.timeout or M.TIMEOUT }
  if op.body and args[op.body.prop] ~= nil then
    local b, ct = args[op.body.prop], op.body.content_type
    if ct == "application/x-www-form-urlencoded" and type(b) == "table" then
      local keys, kv = {}, {}
      for k in pairs(b) do keys[#keys + 1] = k end
      table.sort(keys)
      for _, k in ipairs(keys) do kv[#kv + 1] = { k, scalar(b[k]) } end
      req.body = form_encode(kv)
    elseif type(b) == "string" and not ct:match("json") then
      req.body = b
    else
      req.body = json.encode(b)
    end
    headers[#headers + 1] = "Content-Type: " .. ct
  elseif op.form then
    req.body = form_encode(form)
    headers[#headers + 1] = "Content-Type: application/x-www-form-urlencoded"
  end
  local ok, why = attach_auth(req, cfg.auth)
  if not ok then return "Tool error: [auth] " .. why end

  local status, body = M.request(req)
  if not status then
    -- Nothing says whether the server acted on an effectful call that died in
    -- transit; say so, as the MCP path does.
    local maybe = op.effect ~= "read" and " -- the call may or may not have taken effect; check before retrying" or ""
    return "Tool error: [transport] " .. op.method .. " " .. op.path .. ": " .. tostring(body) .. maybe
  end
  body = type(body) == "string" and body or ""
  if not status_ok(op, status) then
    return string.format("Tool error: [http_%d] %s %s answered %d, which is not a success this operation "
      .. "declares (%s): %s", status, op.method, op.path, status,
      #op.success > 0 and table.concat(op.success, ", ") or "2XX", clip(body, M.MAX_ERROR_BODY))
  end
  if body == "" then return string.format("HTTP %d (no content)", status) end
  if #body > M.MAX_RESULT then
    return body:sub(1, M.MAX_RESULT) .. string.format("\n[...truncated: %d of %d bytes shown]", M.MAX_RESULT, #body)
  end
  return body
end

return M
