-- openapi.lua -- the OpenAPI document of `boggart serve`, built from the
-- route table (BTEAM-83).
--
-- The route table in lua/control.lua (and the modules it installs) is the
-- truth: every route there is an operation here, named, with its path
-- parameters, and nothing else is. A hand-kept spec drifts the week a route
-- is added, so the document is generated: DETAIL below adds the request and
-- response shapes worth writing down for the routes a client starts with,
-- and the rest carry the route's own one-line description.
--
--   spec(routes)  -> the OpenAPI 3.1 document as a table
--   render(doc)   -> stable, indented JSON text (sorted keys)
--   template(pat) -> "/threads/{thread_id}/prompt", params from a route pattern
--
-- docs/openapi.json is `boggart --eval tools/openapi.lua` and
-- tests/openapi_spec.lua fails when the two disagree; a serve also answers
-- GET /openapi.json from its live table.
local json = require("json")
local M = {}

-- What a capture is called, by the literal segment before it. A capture
-- after another capture is a verb when it matches letters only, else a name.
local PARAM_AFTER = {
  threads = "thread_id", projects = "name", hooks = "name", triggers = "name",
  workflows = "name", gc = "op", open = "op", integrate = "op", ops = "op",
  queue = "item_id", commits = "sha", turns = "turn", comments = "comment_id",
  files = "path", approvals = "request_id", questions = "question_id",
  tasks = "key", runs = "run_id", servers = "name", terminals = "terminal_id",
  attachments = "attachment_id", trace = "invocation_id", checkpoints = "host_id",
  saved = "scope",
}

-- template(pattern) -> path, params: pattern is a route's Lua pattern
-- without its anchors; params is { {name=, lua=, integer=, rest=} } in order.
function M.template(pat)
  local parts, params, i = {}, {}, 1
  local prev_literal, prev_was_param = nil, false
  local seg = {}
  local function flush_literal(s)
    -- %-escapes in a pattern are literal characters in the path
    return (s:gsub("%%(.)", "%1"))
  end
  while i <= #pat do
    local c = pat:sub(i, i)
    if c == "(" then
      local j = assert(pat:find(")", i, true), "unbalanced capture in route " .. pat)
      local cls = pat:sub(i + 1, j - 1)
      local name
      if cls == ".+" then name = "path"
      elseif prev_was_param then name = (cls == "%a+") and "verb" or "name"
      else name = PARAM_AFTER[prev_literal or ""] or ((prev_literal or "p"):gsub("s$", "") .. "_id") end
      params[#params + 1] = { name = name, lua = cls, integer = cls == "%d+" or nil, rest = cls == ".+" or nil }
      seg[#seg + 1] = "{" .. name .. "}"
      prev_was_param = true
      i = j + 1
    elseif c == "%" then
      seg[#seg + 1] = flush_literal(pat:sub(i, i + 1)); i = i + 2
    elseif c == "/" then
      parts[#parts + 1] = table.concat(seg); seg = {}
      i = i + 1
    else
      local j = i
      while j <= #pat and not pat:sub(j, j):match("[(/%%]") do j = j + 1 end
      local lit = pat:sub(i, j - 1)
      seg[#seg + 1] = lit
      prev_literal, prev_was_param = lit, false
      i = j
    end
  end
  parts[#parts + 1] = table.concat(seg)
  return table.concat(parts, "/"), params
end

local function obj(props, required)
  return { type = "object", properties = props, required = required }
end
local STR, INT, BOOL = { type = "string" }, { type = "integer" }, { type = "boolean" }
local ANY_OBJ = { type = "object" }
local function body(schema) return { required = true, content = { ["application/json"] = { schema = schema } } } end
local function reply(desc, schema)
  return { description = desc, content = { ["application/json"] = { schema = schema or ANY_OBJ } } }
end

local THREAD_REF = { ["$ref"] = "#/components/schemas/Thread" }
local PUSH_SUB = obj({ id = STR, label = STR, service = { type = "string", description = "the push service's host" },
  created = INT, renewed = INT, last = obj({ at = INT, ok = BOOL, error = STR }) })

-- Shapes for the routes a client starts with. Keyed "METHOD template".
M.DETAIL = {
  ["GET /health"] = { responses = { ["200"] = reply("the serve is up", obj({
    ok = BOOL, version = STR, build = STR, mode = STR, model = STR, session = INT,
    agents = INT, clients = INT, integrations = ANY_OBJ })) } },
  ["GET /routes"] = { responses = { ["200"] = reply("every route", obj({
    routes = { type = "array", items = obj({ method = STR, path = STR, desc = STR }) },
    mounts = { type = "array", items = ANY_OBJ } })) } },
  ["GET /openapi.json"] = { responses = { ["200"] = reply("this document") } },
  ["POST /prompt"] = {
    requestBody = body(obj({ text = STR, prompt = { type = "string", description = "alias of text" },
      sid = { description = "run in this session; \"new\" starts one", oneOf = { STR, INT } },
      session = { description = "alias of sid", oneOf = { STR, INT } },
      thread = { type = "string", description = "run in this thread (as POST /threads/{thread_id}/prompt)" },
      approvals = { type = "string", enum = { "park", "headless" } } })),
    responses = { ["200"] = reply("queued; serve:running and serve:done on /events follow it",
      obj({ accepted = BOOL, id = STR, session_id = INT })),
      ["202"] = reply("queued in a thread; behind an older prompt the thread held: delivery \"queue\", item and running, no id or turn",
        obj({ accepted = BOOL, id = STR, thread_id = STR, turn = ANY_OBJ, delivery = STR, item = ANY_OBJ, running = ANY_OBJ })),
      ["400"] = reply("no text, or a bad field"), ["404"] = reply("no such session or thread") } },
  ["GET /threads"] = {
    parameters = {
      { name = "view", ["in"] = "query", schema = { type = "string",
        enum = { "active", "all", "archived", "settled", "removed" } } },
      { name = "repo", ["in"] = "query", schema = STR },
      { name = "state", ["in"] = "query", schema = STR },
      { name = "limit", ["in"] = "query", schema = INT },
      { name = "q", ["in"] = "query", schema = STR } },
    responses = { ["200"] = reply("threads, newest first",
      obj({ threads = { type = "array", items = THREAD_REF } })) } },
  ["POST /threads"] = {
    requestBody = body(obj({ repo = STR, project = STR, title = STR, task = STR, base = STR,
      branch = STR, model = STR, provider = STR, mode = STR, prompt = STR, run = BOOL,
      approvals = { type = "string", enum = { "park", "headless" } },
      setup = BOOL, trust_setup = BOOL, task_key = STR, pr = INT, issue = INT })),
    responses = { ["201"] = reply("the thread, a managed worktree on a new branch", obj({ thread = THREAD_REF })),
      ["202"] = reply("{pr} or {issue}: an operation; GET /threads/open/{op} for the thread",
        obj({ op = STR })) } },
  ["GET /threads/{thread_id}"] = { responses = { ["200"] = reply("the thread", obj({ thread = THREAD_REF })),
    ["404"] = reply("no such thread") } },
  ["POST /threads/{thread_id}/prompt"] = {
    requestBody = body(obj({ text = STR, approvals = { type = "string", enum = { "park", "headless" } },
      seed = BOOL, delivery = { type = "string", enum = { "queue", "steer" } },
      attachments = { type = "array", items = obj({ name = STR, content = STR, content_base64 = STR }) } },
      { "text" })),
    responses = { ["202"] = reply("the turn is queued; or, with delivery \"queue\", the prompt waits as item and "
      .. "the turn that sends it carries that item's id", obj({ accepted = BOOL, id = STR, thread_id = STR,
      turn = ANY_OBJ, delivery = STR, item = ANY_OBJ, running = ANY_OBJ })), ["409"] = reply("a turn is active and no delivery was given") } },
  ["POST /threads/{thread_id}/approvals/{request_id}"] = {
    requestBody = body(obj({ decision = { type = "string", enum = { "approve", "allow", "deny", "reject", "always", "block" } },
      scope = { type = "string", enum = { "thread", "process", "project", "global" },
        description = "where always or block keeps its rule; one of the ask's scopes" } }, { "decision" })),
    responses = { ["200"] = reply("answered; scope says where the rule was kept, rule_error why it was not",
      obj({ request_id = STR, decision = STR, outcome = STR, scope = STR, rule_error = STR, decided_by = ANY_OBJ })),
      ["400"] = reply("a bad decision, or a scope the ask does not offer"), ["403"] = reply("always or block with a scoped token"),
      ["404"] = reply("no such pending ask in the thread"), ["409"] = reply("already decided") } },
  ["POST /push/key"] = { responses = { ["200"] = reply("applicationServerKey, in base64url", obj({ key = STR })),
    ["403"] = reply("a read-only or an agent's token"), ["503"] = reply("no key can be made here") } },
  ["GET /push/subscriptions"] = { responses = { ["200"] = reply("the caller's own; an endpoint is never shown again",
    obj({ subscriptions = { type = "array", items = PUSH_SUB } })) } },
  ["POST /push/subscriptions"] = {
    requestBody = body(obj({ endpoint = { type = "string", description = "https, on the default port" },
      keys = obj({ p256dh = STR, auth = STR }, { "p256dh", "auth" }), label = STR }, { "endpoint", "keys" })),
    responses = { ["201"] = reply("subscribed, or renewed", PUSH_SUB), ["400"] = reply("a bad endpoint or key"),
      ["403"] = reply("a read-only or an agent's token"), ["409"] = reply("too many subscriptions") } },
  ["POST /push/subscriptions/{subscription_id}/test"] = { responses = {
    ["200"] = reply("the push service took it", obj({ sent = BOOL })), ["404"] = reply("no such subscription"),
    ["429"] = reply("one was sent a moment ago"), ["502"] = reply("it did not; error says why") } },
  ["GET /threads/{thread_id}/history"] = {
    parameters = { { name = "before", ["in"] = "query", schema = INT }, { name = "limit", ["in"] = "query", schema = INT } } },
  ["POST /mcp"] = {
    requestBody = { required = true, content = { ["application/json"] = { schema = {
      type = "object", description = "one JSON-RPC 2.0 message (MCP Streamable HTTP)",
      properties = { jsonrpc = { const = "2.0" }, id = { oneOf = { STR, INT } }, method = STR, params = ANY_OBJ },
      required = { "jsonrpc", "method" } } } } },
    responses = { ["200"] = reply("the JSON-RPC response; boggart_run waits for the answer up to wait_s"),
      ["202"] = { description = "a notification: no response" } } },
  ["GET /team/shares/{share_id}/stream"] = {
    parameters = { { name = "cursor", ["in"] = "query", schema = INT, description = "the last message already seen" },
      { name = "Last-Event-ID", ["in"] = "header", schema = STR } },
    responses = { ["200"] = { description = "server-sent events",
      content = { ["text/event-stream"] = { schema = STR } } },
      ["410"] = reply("the share was revoked or has expired"), ["503"] = reply("too many streams are open") } },
  ["GET /events"] = {
    parameters = { { name = "topics", ["in"] = "query", schema = STR, description = "comma-separated event globs" },
      { name = "last_event_id", ["in"] = "query", schema = STR },
      { name = "Last-Event-ID", ["in"] = "header", schema = STR } },
    responses = { ["200"] = { description = "server-sent events",
      content = { ["text/event-stream"] = { schema = STR } } } } },
}

-- operationId: the method and the path's words, so a generated client gets
-- stable names ("post_threads_thread_id_prompt").
local function operation_id(method, path)
  local s = path:gsub("[{}]", ""):gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", "")
  return method:lower() .. (s ~= "" and ("_" .. s) or "")
end

local function copy(v)
  if type(v) ~= "table" or v == json.array or v == json.null then return v end
  local t = {}
  for k, x in pairs(v) do t[k] = copy(x) end
  return t
end

function M.spec(routes)
  local paths = {}
  for _, r in ipairs(routes) do
    local path, params = M.template(r.pattern:sub(2, -2))
    local method = r.method:lower()
    local item = paths[path] or {}
    paths[path] = item
    local d = copy(M.DETAIL[r.method .. " " .. path]) or {}
    local op = { operationId = operation_id(method, path), summary = r.desc or (r.method .. " " .. path),
      tags = { (path:match("^/([^/{]+)") or "root") } }
    local ps = {}
    for _, p in ipairs(params) do
      ps[#ps + 1] = { name = p.name, ["in"] = "path", required = true,
        schema = { type = p.integer and "integer" or "string" },
        description = p.rest and "the rest of the path; may hold '/'" or nil }
    end
    for _, p in ipairs(d.parameters or {}) do ps[#ps + 1] = p end
    if #ps > 0 then op.parameters = ps end
    op.requestBody = d.requestBody
    op.responses = d.responses or { ["200"] = reply("success") }
    op.responses["401"] = op.responses["401"] or { description = "no or a wrong bearer token" }
    item[method] = op
  end
  return {
    openapi = "3.1.0",
    info = { title = "boggart serve", version = "1",
      description = "The HTTP control surface of `boggart serve`, generated from its route table "
        .. "(lua/openapi.lua). Every route needs the serve's bearer token unless a static mount "
        .. "makes it public." },
    servers = { { url = "http://127.0.0.1:{port}", variables = { port = { default = "7777" } } } },
    security = { { bearer = json.array } },
    components = {
      securitySchemes = { bearer = { type = "http", scheme = "bearer" } },
      schemas = { Thread = { type = "object", description = "a thread (docs/serve-threads-api.md)",
        properties = { id = STR, title = STR, repo = STR, branch = STR, base = STR, cwd = STR,
          sid = { description = "its session", oneOf = { STR, INT } }, state = STR,
          active_turn = { description = "the running or queued turn, null when idle" } } } },
    },
    paths = paths,
  }
end

-- render: indented JSON with sorted keys, so the committed file diffs well
-- and two renders of one table are the same bytes.
local function is_array(t)
  if t == json.array then return true end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n > 0 and #t == n
end

local function emit(v, ind, out)
  if type(v) ~= "table" or v == json.null then out[#out + 1] = json.encode(v); return end
  local pad, inner = string.rep("  ", ind), string.rep("  ", ind + 1)
  if is_array(v) then
    if #v == 0 then out[#out + 1] = "[]"; return end
    out[#out + 1] = "[\n"
    for i, x in ipairs(v) do
      out[#out + 1] = inner; emit(x, ind + 1, out)
      out[#out + 1] = i < #v and ",\n" or "\n"
    end
    out[#out + 1] = pad .. "]"
    return
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = tostring(k) end
  if #keys == 0 then out[#out + 1] = "{}"; return end
  table.sort(keys)
  out[#out + 1] = "{\n"
  for i, k in ipairs(keys) do
    out[#out + 1] = inner .. json.encode(k) .. ": "
    emit(v[k], ind + 1, out)
    out[#out + 1] = i < #keys and ",\n" or "\n"
  end
  out[#out + 1] = pad .. "}"
end

function M.render(doc)
  local out = {}
  emit(doc, 0, out)
  out[#out + 1] = "\n"
  return table.concat(out)
end

return M
