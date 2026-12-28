-- api_import: OpenAPI documents as tools, stored as immutable generations,
-- and the starter recipe catalog (BBONE-113: BBONE-153, 154, 155).
--   1. an OpenAPI 3 document: one tool per operation, $refs inlined (a
--      recursive schema cut, not looped), effect from the HTTP method,
--      reserved headers and dropped params not offered, include filters;
--   2. a Swagger 2 document: base URL from host/basePath, body and formData;
--   3. a call: path values encoded whole, query arrays, the credential named
--      for C to attach, and only DECLARED success statuses count;
--   4. generations: a re-import of the same document writes nothing, a changed
--      one writes gen 2 and leaves gen 1 byte for byte, UPDATE is refused by
--      the store, `use` rolls the tools back;
--   5. the recipes validate; an MCP recipe yields a server entry; /api works;
--   6. YAML documents import like JSON ones (lua/yaml.lua);
--   7. basic, query and OAuth-discovery credentials are named for C / sealed;
--   8. multipart bodies, OpenAPI 3 and Swagger 2 formData with a file;
--   9. an MCP recipe is added as a configured MCP server, not printed;
--  10. imported tools come back after bog.reload().
-- (tests/api_import_http.lua sends basic, query and multipart over a socket.)
local json = require("json")
bog.userdir = os.tmpname() .. "_boggart_api"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local imp = require("apiimport")
local prov = require("apiproviders")
local recipes = require("apirecipes")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function find(ops, name) for _, o in ipairs(ops) do if o.name == name then return o end end end

local function petstore(extra_summary)
  return {
    openapi = "3.0.3", info = { title = "Pets", version = "1" },
    servers = { { url = "https://{region}.pets.example/v1", variables = { region = { default = "eu" } } } },
    components = {
      schemas = {
        Pet = { type = "object", properties = { name = { type = "string" }, tags = { type = "array",
          items = { type = "string" } }, parent = { ["$ref"] = "#/components/schemas/Pet" } },
          required = { "name" }, example = { name = "rex" }, ["x-internal"] = true },
      },
      parameters = { Limit = { name = "limit", ["in"] = "query", schema = { type = "integer" } } },
    },
    paths = {
      ["/pets"] = {
        get = { operationId = "listPets", summary = extra_summary or "List pets",
          parameters = { { ["$ref"] = "#/components/parameters/Limit" },
            { name = "tag", ["in"] = "query", schema = { type = "array", items = { type = "string" } } },
            { name = "Authorization", ["in"] = "header", schema = { type = "string" } },
            { name = "X-Trace", ["in"] = "header", schema = { type = "string" } },
            { name = "session", ["in"] = "cookie", schema = { type = "string" } } },
          responses = { ["200"] = { description = "ok" } } },
        post = { operationId = "createPet", requestBody = { required = true,
          content = { ["application/json"] = { schema = { ["$ref"] = "#/components/schemas/Pet" } } } },
          responses = { ["201"] = { description = "created" }, default = { description = "error" } } },
      },
      ["/pets/{petId}"] = {
        parameters = { { name = "petId", ["in"] = "path", required = true, schema = { type = "string" } } },
        get = { summary = "One pet", responses = { ["2XX"] = { description = "ok" } } },
        delete = { operationId = "deletePet", responses = { ["204"] = { description = "gone" } } },
        trace = { operationId = "tracePet", responses = { ["200"] = { description = "?" } } },
      },
      ["/legacy"] = { get = { operationId = "legacy", deprecated = true, responses = { ["200"] = {} } } },
    },
  }
end

-- ---- 1. OpenAPI 3 ------------------------------------------------------------------
local n = assert(imp.normalize(petstore(), { prefix = "api__pets__" }))
eq(n.base_url, "https://eu.pets.example/v1", "server variables take their defaults")
eq(#n.ops, 4, "get/post/get/delete; trace is not an HTTP method we offer and deprecated ops are skipped")
-- TRACE answers with the request it got, the attached credential included, so
-- it is not a read we can offer (BBONE-143)
ck(imp.EFFECT.trace == nil, "TRACE has no effect class")
for _, m in ipairs(imp.METHODS) do ck(m ~= "trace", "TRACE is not an imported method") end
for _, m in ipairs({ "get", "head", "options" }) do eq(imp.EFFECT[m], "read", m .. " is read") end
local list = find(n.ops, "api__pets__listPets")
ck(list ~= nil, "operationId names the tool")
eq(list and list.effect, "read", "GET is read")
eq(find(n.ops, "api__pets__createPet").effect, "write", "POST is write")
eq(find(n.ops, "api__pets__deletePet").effect, "destructive", "DELETE is destructive")
local one = find(n.ops, "api__pets__get_pets_petId")
ck(one ~= nil, "no operationId: the name comes from method and path")
eq(one and one.input_schema.required[1], "petId", "a path-level parameter applies and is required")
local props = list.input_schema.properties
ck(props.limit and props.limit.type == "integer", "a $ref parameter is inlined")
ck(props.Authorization == nil, "an Authorization header parameter is never offered")
ck(props.session == nil, "cookie parameters are not offered")
ck(props["X-Trace"] ~= nil, "an ordinary header parameter is offered")
local create = find(n.ops, "api__pets__createPet")
local body = create.input_schema.properties.body
ck(body and body.type == "object" and body.properties.name, "the request body schema is inlined under body")
ck(body.example == nil and body["x-internal"] == nil, "examples and x- extensions are dropped")
ck(body.properties.parent.description and body.properties.parent.description:find("recursive"),
  "a recursive $ref is cut with a note")
eq(create.input_schema.required[1], "body", "a required body is required")
local inc = assert(imp.normalize(petstore(), { include = { "deletePet", "get /pets" } }))
eq(#inc.ops, 2, "include selects by operationId and by METHOD /path")
local long = imp.op_name("api__x__", string.rep("a", 80))
ck(#long <= 64, "a long operationId is cut to 64 characters")
ck(imp.op_name("api__x__", string.rep("a", 80)) ~= imp.op_name("api__x__", string.rep("a", 79) .. "b"),
  "two long ids that share a prefix stay distinct")
ck(select(2, imp.normalize({ paths = {} })) ~= nil, "a document with no version is refused")

-- ---- 2. Swagger 2 -------------------------------------------------------------------
local s2 = assert(imp.normalize({
  swagger = "2.0", host = "api.example.com", basePath = "/api", schemes = { "http", "https" },
  paths = {
    ["/chat.postMessage"] = { post = { operationId = "chat_postMessage", consumes = { "application/x-www-form-urlencoded" },
      parameters = { { name = "token", ["in"] = "formData", type = "string" },
        { name = "channel", ["in"] = "formData", type = "string", required = true },
        { name = "text", ["in"] = "formData", type = "string" } },
      responses = { ["200"] = { description = "ok" } } } },
    ["/things"] = { put = { operationId = "putThing",
      parameters = { { name = "thing", ["in"] = "body", required = true, schema = { type = "object" } } },
      responses = { ["200"] = { description = "ok" } } } },
  },
}, { drop_params = { "token" } }))
eq(s2.base_url, "https://api.example.com/api", "Swagger 2: https preferred, host + basePath")
local pm = find(s2.ops, "chat_postMessage")
ck(pm.form and pm.input_schema.properties.token == nil and pm.input_schema.properties.channel,
  "formData parameters are fields; a dropped param is not offered")
local put = find(s2.ops, "putThing")
ck(put.body and put.body.content_type == "application/json" and put.input_schema.properties.body,
  "an in:body parameter becomes the body")

-- ---- 3. calls ------------------------------------------------------------------------
local sent
imp.request = function(req) sent = req; return sent.answer_status or 200, sent.answer_body or '{"ok":true}' end
local function answer(status, b)
  imp.request = function(req) sent = req; return status, b end
end
local cfg = { base_url = "https://h.example", auth = { type = "bearer", env = "API_IMPORT_TEST_TOKEN" },
  headers = { ["User-Agent"] = "t" } }
local r = imp.call(one, cfg, { petId = "a/b c" })
ck(r:find("API_IMPORT_TEST_TOKEN", 1, true), "an unset env credential refuses before sending: " .. r)
cfg.auth = { type = "bearer", slot = "pets" }
answer(200, '{"id":1}')
r = imp.call(one, { base_url = "https://h.example", auth = cfg.auth }, { petId = "a/b c" })
eq(sent.url, "https://h.example/pets/a%2Fb%20c", "a path value is encoded whole, '/' included")
eq(sent.auth_style, "bearer", "the credential style is named for C")
ck(sent.auth == true and sent.key_slot == "pets" and not sent.auth_key, "a slot credential is attached in C")
eq(r, '{"id":1}', "a declared 2XX answer is the result")
answer(200, "[]")
imp.call(list, { base_url = "https://h.example" }, { limit = 5, tag = { "a", "b" }, ["X-Trace"] = "z" })
eq(sent.url, "https://h.example/pets?limit=5&tag=a&tag=b", "query arrays repeat the key")
ck(sent.auth_style == nil and sent.auth_secret == nil, "no auth configured: none attached")
local hdrs = table.concat(sent.headers, "|")
ck(hdrs:find("X-Trace: z", 1, true), "a header parameter is sent")
r = imp.call(list, { base_url = "https://h.example" }, { ["X-Trace"] = "a\r\nAuthorization: x" })
ck(r:find("^Tool error"), "a header value with a line break is refused")
r = imp.call(create, { base_url = "https://h.example", auth = { type = "bearer", secret = "PETS_UNSET" } },
  { body = { name = "rex" } })
ck(r:find("PETS_UNSET is not set", 1, true), "a secret that is not stored refuses before sending: " .. r)
assert(auth.set_secret("PETS", "pets-secret-value"))
answer(201, '{"name":"rex"}')
r = imp.call(create, { base_url = "https://h.example", auth = { type = "header", name = "X-Api-Key", secret = "PETS" } },
  { body = { name = "rex" } })
eq(sent.method, "POST", "the method is the operation's")
eq(sent.body, '{"name":"rex"}', "a JSON body is encoded")
eq(sent.auth_secret, "PETS", "a secret is named, not read")
eq(sent.auth_style, "header:X-Api-Key", "header auth names its header")
eq(r, '{"name":"rex"}', "201 is the declared success")
ck(not table.concat(sent.headers, "|"):find("pets-secret-value", 1, true), "the secret value never enters the request in Lua")
answer(200, "<html>login</html>")
r = imp.call(create, { base_url = "https://h.example" }, { body = { name = "rex" } })
ck(r:find("^Tool error: %[http_200%]") and r:find("login", 1, true),
  "a 200 from an operation that declares only 201 is an error, with the body: " .. r)
answer(404, "nope")
r = imp.call(find(n.ops, "api__pets__deletePet"), { base_url = "https://h.example" }, { petId = "1" })
ck(r:find("[http_404]", 1, true), "an undeclared failure is an error")
answer(204, "")
r = imp.call(find(n.ops, "api__pets__deletePet"), { base_url = "https://h.example" }, { petId = "1" })
eq(r, "HTTP 204 (no content)", "an empty declared answer says so")
r = imp.call(create, { base_url = "https://h.example" }, {})
ck(r:find("missing required: body", 1, true), "a missing required body is refused before sending")
imp.request = function(req) sent = req; return nil, "connection reset" end
r = imp.call(create, { base_url = "https://h.example" }, { body = { name = "x" } })
ck(r:find("may or may not have taken effect", 1, true), "a write lost in transit says the outcome is unknown")
answer(200, string.rep("x", imp.MAX_RESULT + 10))
r = imp.call(one, { base_url = "https://h.example" }, { petId = "1" })
ck(#r < imp.MAX_RESULT + 200 and r:find("truncated", 1, true), "a large body is bounded")
answer(200, "ok")
imp.call(pm, { base_url = "https://h.example" }, { channel = "C1", text = "hi there" })
eq(sent.body, "channel=C1&text=hi%20there", "Swagger 2 formData is form-encoded")

-- ---- 4. generations --------------------------------------------------------------------
local res = assert(prov.import("pets", { doc = petstore(), source = "fixture" }))
ck(res.gen == 1 and res.new and res.tools == 4, "the first import is generation 1 with 4 tools")
eq((bog.tools.declared_effect("api__pets__deletePet")), "destructive", "registered tools declare the method's effect")
eq(bog.tools.effect_of("api__pets__createPet"), "write", "a POST is an effect")
eq(bog.tools.effect_of("api__pets__listPets"), "read", "and a GET is read")
local g1 = bog.db:query("SELECT * FROM api_generations WHERE provider='pets' AND gen=1")[1]
res = assert(prov.import("pets", { doc = petstore(), source = "fixture" }))
ck(res.gen == 1 and not res.new, "the same document again writes no generation")
eq(#prov.generations("pets"), 1, "still one generation")
res = assert(prov.import("pets", { doc = petstore("List all pets"), source = "fixture2", include = { "listPets" } }))
ck(res.gen == 2 and res.new and res.tools == 1, "a changed document is generation 2")
ck(bog.tools.registry["api__pets__deletePet"] == nil, "tools not in the new generation are dropped")
local g1b = bog.db:query("SELECT * FROM api_generations WHERE provider='pets' AND gen=1")[1]
ck(g1b.ops == g1.ops and g1b.digest == g1.digest and g1b.created == g1.created, "generation 1 is untouched")
local okU, e1, e2 = pcall(bog.db.run, bog.db, "UPDATE api_generations SET ops='[]' WHERE provider='pets'")
ck(not okU or e1 == nil, "the store refuses to UPDATE a generation (" .. tostring(e2 or e1) .. ")")
eq(bog.db:query("SELECT ops FROM api_generations WHERE gen=1")[1].ops, g1.ops, "and it stays as it was")
local names = assert(prov.use("pets", 1))
eq(#names, 4, "use NAME 1 rolls the tools back")
ck(bog.tools.registry["api__pets__deletePet"] ~= nil, "the old generation's tools are back")
res = assert(prov.import("pets", { doc = petstore(), source = "fixture" }))
ck(res.gen == 1 and not res.new, "re-importing gen 1's document finds gen 1, not a gen 3")
-- registered tools run through the stored configuration
prov.import("pets", { doc = petstore(), source = "fixture", base_url = "https://stored.example" })
answer(204, "")
eq(bog.tools.registry["api__pets__deletePet"].run({ petId = "9" }), "HTTP 204 (no content)", "a registered tool runs")
eq(sent.url, "https://stored.example/pets/9", "with the provider's base URL")
bog.tools.registry["api__pets__deletePet"] = nil
eq(prov.register_all(), 4, "register_all brings a provider's tools back from the store")
ck(prov.import("Bad Name", { doc = petstore() }) == nil, "a provider name is checked")
ck(select(2, prov.import("pets", { doc = petstore(), include = { "nothing" } })):find("no operations"),
  "an include that selects nothing is refused")
ck(prov.forget("pets") and #prov.generations("pets") == 0 and bog.tools.registry["api__pets__listPets"] == nil,
  "forget drops the provider, its generations and its tools")

-- ---- 5. recipes and /api ------------------------------------------------------------------
local want = { github = "openapi", linear = "mcp", slack = "openapi", cloudflare = "openapi" }
for name, kind in pairs(want) do
  local rc = recipes.get(name)
  ck(rc and rc.source.kind == kind, name .. " is in the catalog as " .. kind)
  local ok, err = recipes.validate(rc)
  ck(ok, name .. " validates: " .. tostring(err))
end
ck(not recipes.validate({ name = "x", title = "x", source = { kind = "openapi", url = "http://insecure" } }),
  "a plain-http source is refused")
ck(not recipes.validate({ name = "x", title = "x", source = { kind = "openapi", url = "https://a" },
  auth = { methods = { "bearer" }, default = { type = "basic", secret = "S" } } }),
  "a default auth outside the recipe's methods is refused")
local spec = recipes.mcp_spec(recipes.get("linear"))
ck(spec.url == "https://mcp.linear.app/mcp" and spec.headers[1] == "Authorization: Bearer ${LINEAR_API_KEY}",
  "an MCP recipe yields a server entry with the secret as a reference")
ck(recipes.mcp_spec(recipes.get("linear"), { type = "oauth_discovery" }).headers == nil,
  "an OAuth MCP entry carries no header: the host signs in on the 401")
ck(recipes.mcp_spec(recipes.get("linear"), { type = "bearer", env = "X" }) == nil,
  "an MCP credential must be a sealed secret, never an env value written into the entry")
for _, r0 in ipairs(recipes.list) do ck(type(r0.icon) == "string" and r0.icon:match("^https://"), r0.name .. " has an icon") end
ck(not recipes.validate({ name = "x", title = "x", icon = "javascript:alert(1)", source = { kind = "openapi", url = "https://a" } }),
  "an icon that is not an https URL is refused")
ck(not recipes.validate({ name = "x", title = "x", source = { kind = "openapi", url = "https://a" },
  auth = { methods = { "query" }, default = { type = "query", secret = "S" } } }),
  "query auth must name its parameter")
ck(recipes.validate({ name = "x", title = "x", source = { kind = "openapi", url = "https://a" },
  auth = { methods = { "oauth_discovery" }, default = { type = "oauth_discovery" } } }),
  "an oauth_discovery default needs no secret")
local out = prov.cli("recipes")
ck(out:find("github", 1, true) and out:find("cloudflare", 1, true), "/api recipes lists the catalog")
eq(prov.parse_auth("header:X-Key:env:K").env, "K", "--auth header:NAME:env:VAR")
eq(prov.parse_auth("bearer:slot:github").slot, "github", "--auth bearer:slot:SLOT")
local pa = prov.parse_auth("basic:S")
ck(pa and pa.type == "basic" and pa.secret == "S", "--auth basic:SECRET")
pa = prov.parse_auth("query:api_key:env:K")
ck(pa and pa.type == "query" and pa.name == "api_key" and pa.env == "K", "--auth query:NAME:env:VAR")
pa = prov.parse_auth("oauth")
ck(pa and pa.type == "oauth_discovery" and pa.url == nil, "--auth oauth")
pa = prov.parse_auth("oauth:https://auth.example/api")
ck(pa and pa.url == "https://auth.example/api", "--auth oauth:URL names the resource")
ck(prov.parse_auth("digest:S") == nil, "an unknown auth type is refused")
-- a recipe imported from a file stands in for the network: the include list is the recipe's
local path = bog.userdir .. "/slack.json"
local f = assert(io.open(path, "w"))
f:write(json.encode({ swagger = "2.0", host = "slack.com", basePath = "/api", schemes = { "https" },
  paths = { ["/chat.postMessage"] = { post = { operationId = "chat_postMessage",
    parameters = { { name = "channel", ["in"] = "formData", type = "string" } },
    responses = { ["200"] = { description = "ok" } } } } } }))
f:close()
out = prov.cli("import slack2 " .. path .. " --auth bearer:SLACK_BOT_TOKEN")
ck(out:find("generation 1 (new), 1 tools", 1, true), "/api import NAME FILE: " .. out)
out = prov.cli("list")
ck(out:find("slack2", 1, true) and out:find("gen 1 of 1", 1, true), "/api list: " .. out)
out = prov.cli("generations slack2")
ck(out:find("*1", 1, true), "/api generations marks the current one: " .. out)

-- ---- 6. YAML ----------------------------------------------------------------------------
local Y = require("yaml")
local yaml_doc = [[
# a petstore, as most API descriptions are published
openapi: 3.1
info:
  title: Pets (YAML)
  description: |
    Pets.
    Two lines.
servers:
  - url: https://{region}.pets.example/v1
    variables:
      region: {default: eu}
components:
  parameters:
    Limit: &limit
      name: limit
      in: query
      schema: {type: integer, maximum: 100}
paths:
  /pets:
    get:
      operationId: listPets
      summary: >-
        List the
        pets
      parameters:
        - $ref: '#/components/parameters/Limit'
        - name: tag
          in: query
          schema:
            type: array
            items: {type: string}
      responses:
        200:
          description: ok
  "/pets/{petId}":
    delete:
      operationId: deletePet
      parameters: [{name: petId, in: path, required: true, schema: {type: string}}]
      responses:
        '204': {description: gone}
]]
local yd = assert(Y.decode(yaml_doc))
eq(yd.paths["/pets"].get.responses["200"].description, "ok", "a numeric YAML key reads as the string JSON would have")
eq(yd.paths["/pets"].get.summary, "List the pets", "a folded scalar folds")
eq(yd.info.description, "Pets.\nTwo lines.\n", "a literal scalar keeps its lines")
local yn = assert(imp.normalize(yd, { prefix = "api__ypets__" }))
eq(yn.base_url, "https://eu.pets.example/v1", "YAML: server variables from a flow mapping")
eq(#yn.ops, 2, "YAML: an unquoted 'openapi: 3.1' (a number) is still OpenAPI 3")
local ylist = find(yn.ops, "api__ypets__listPets")
ck(ylist and ylist.input_schema.properties.limit.maximum == 100, "YAML: a $ref in a quoted scalar resolves")
eq(find(yn.ops, "api__ypets__deletePet").effect, "destructive", "YAML: the effect is still the method's")
ck(select(2, Y.decode("a: 1\n  b: 2\n")):find("line 2", 1, true), "bad YAML names its line")
ck(select(2, Y.decode("a: [1, 2\n")) ~= nil, "an unterminated flow is an error")
eq(Y.decode("a: &x {k: 1}\nb:\n  <<: *x\n  j: 2\n").b.k, 1, "anchors, aliases and merge keys")
eq(Y.decode("on: yes\n").on, "yes", "yes/no stay strings (YAML 1.2 core)")
eq(Y.decode('s: "a\\u00e9\\tb"\n').s, "a\u{e9}\tb", "double-quoted escapes")
eq(Y.decode("s: 'it''s'\n").s, "it's", "single-quoted '' is a quote")
local yaml = bog.userdir .. "/pets.yaml"
f = assert(io.open(yaml, "w")); f:write(yaml_doc); f:close()
out = prov.cli("import ypets " .. yaml)
ck(out:find("generation 1 (new), 2 tools", 1, true), "/api import of a YAML file: " .. out)
f = assert(io.open(bog.userdir .. "/bad.yaml", "w")); f:write("<html>\n  <body>nope</body>\n</html>\n"); f:close()
out = prov.cli("import bad " .. bog.userdir .. "/bad.yaml")
ck(out:find("import failed", 1, true), "a page that is neither JSON nor an API mapping is refused: " .. out)

-- ---- 7. basic, query and OAuth credentials ---------------------------------------------
answer(200, "[]")
r = imp.call(ylist, { base_url = "https://h.example", auth = { type = "basic", secret = "PETS" } }, {})
ck(sent.auth_style == "basic" and sent.auth_secret == "PETS", "basic auth names its secret for C: " .. r)
local qop = assert(imp.normalize({ openapi = "3.0.0", paths = { ["/q"] = { get = { operationId = "q",
  parameters = { { name = "api_key", ["in"] = "query", schema = { type = "string" } },
    { name = "n", ["in"] = "query", schema = { type = "integer" } } },
  responses = { ["200"] = { description = "ok" } } } } } })).ops[1]
r = imp.call(qop, { base_url = "https://h.example", auth = { type = "query", name = "api_key", secret = "PETS" } },
  { api_key = "chosen-by-the-model", n = 2 })
eq(sent.auth_query, "api_key", "query auth names the parameter C fills")
eq(sent.auth_secret, "PETS", "and the secret, not its value")
eq(sent.url, "https://h.example/q?n=2", "an argument cannot set the credential's own query parameter")
ck(sent.auth_style == nil, "query auth adds no header")
r = imp.call(qop, { base_url = "https://h.example", auth = { type = "query", secret = "PETS" } }, {})
ck(r:find("[auth]", 1, true), "query auth without a parameter name is refused: " .. r)
-- OAuth discovery: the token mcpoauth keeps, by name, refreshed before use
local real_oauth = package.loaded.mcpoauth
local fresh_for
package.loaded.mcpoauth = {
  secret_names = function(u) return { at = "MCPOAUTH_T_AT", rt = "MCPOAUTH_T_RT" } end,
  has_token = function(u) return u == "https://h.example" end,
  ensure_fresh = function(u) fresh_for = u; return true end,
  login = function(name, u, o) return { name = name, url = u } end,
}
r = imp.call(ylist, { base_url = "https://h.example", auth = { type = "oauth_discovery" } }, {})
ck(sent.auth_secret == "MCPOAUTH_T_AT" and sent.auth_style == "bearer", "an OAuth token is attached by its sealed name")
eq(fresh_for, "https://h.example", "and refreshed for the provider's base URL first")
r = imp.call(ylist, { base_url = "https://other.example", auth = { type = "oauth_discovery" } }, {})
ck(r:find("/api login", 1, true), "not signed in says how to sign in: " .. r)
assert(prov.import("opets", { doc = yd, base_url = "https://h.example", auth = { type = "oauth_discovery" } }))
local lg = prov.login("opets", {})
ck(lg and lg.url == "https://h.example", "/api login signs in to the provider's base URL")
ck(select(2, prov.login("ypets")):find("does not use OAuth", 1, true), "login on a non-OAuth provider says so")
package.loaded.mcpoauth = real_oauth

-- ---- 8. multipart ------------------------------------------------------------------------
imp.boundary = function() return "BOUNDARY" end
local mp = assert(imp.normalize({ openapi = "3.0.0", paths = { ["/upload"] = { post = { operationId = "upload",
  requestBody = { content = { ["multipart/form-data"] = { schema = { type = "object", properties = {
    note = { type = "string" }, file = { type = "string", format = "binary" } } } } } },
  responses = { ["200"] = { description = "ok" } } } } } })).ops[1]
local fprop = mp.input_schema.properties.body.properties.file
ck(fprop.anyOf and fprop.description:find("content_base64", 1, true), "a binary property is offered as a file part")
answer(200, "{}")
imp.call(mp, { base_url = "https://h.example" }, { body = { note = "hi", file = { filename = "a.txt",
  content_type = "text/plain", content = "hello\n" } } })
local mct = table.concat(sent.headers, "|")
ck(mct:find("Content-Type: multipart/form-data; boundary=BOUNDARY", 1, true), "the multipart content type carries the boundary")
eq(sent.body, '--BOUNDARY\r\nContent-Disposition: form-data; name="file"; filename="a.txt"\r\nContent-Type: text/plain\r\n\r\n'
  .. 'hello\n\r\n--BOUNDARY\r\nContent-Disposition: form-data; name="note"\r\n\r\nhi\r\n--BOUNDARY--\r\n',
  "a multipart body: a file part and a text part")
imp.call(mp, { base_url = "https://h.example" }, { body = { file = { filename = "b.bin", content_base64 = "AAEC/w==" } } })
ck(sent.body:find("\0\1\2\255", 1, true) and sent.body:find("application/octet-stream", 1, true),
  "content_base64 sends the bytes")
local r8 = imp.call(mp, { base_url = "https://h.example" }, { body = { file = { filename = 'x"\r\ny', content = "z" } } })
ck(not sent.body:find('x"\r\n', 1, true), "a file name cannot break out of its header: " .. r8)
local nb = 0
imp.boundary = function() nb = nb + 1; return nb == 1 and "CLASH" or "OTHER" end
imp.call(mp, { base_url = "https://h.example" }, { body = { note = "contains CLASH" } })
ck(sent.body:find("--OTHER--", 1, true), "a boundary that occurs in the content is drawn again")
imp.boundary = function() return "BOUNDARY" end
local s2f = assert(imp.normalize({ swagger = "2.0", host = "h.example", paths = { ["/files"] = { post = {
  operationId = "files_upload", parameters = { { name = "file", ["in"] = "formData", type = "file" },
    { name = "channels", ["in"] = "formData", type = "string" } },
  responses = { ["200"] = { description = "ok" } } } } } })).ops[1]
eq(s2f.form, "multipart", "a Swagger 2 file parameter makes the form multipart")
imp.call(s2f, { base_url = "https://h.example" }, { file = "text body", channels = "C1" })
ck(sent.body:find('name="file"\r\n\r\ntext body', 1, true) and sent.body:find('name="channels"', 1, true),
  "Swagger 2 multipart formData: " .. tostring(sent.body))

-- ---- 9. an MCP recipe becomes a configured MCP server ---------------------------------------
local real_host = bog.mcphost
local reconnected, dropped
bog.mcphost = { reconnect = function(name) reconnected = name; return { "mcp__linear__a", "mcp__linear__b" } end,
  drop = function(name) dropped = name end }
out = prov.cli("import linear")
ck(out:find("added as an MCP server", 1, true) and out:find("connected, 2 tools", 1, true), "/api import linear adds it: " .. out)
ck(out:find("boggart mcp secret set LINEAR_API_KEY", 1, true), "and says which secret it needs: " .. out)
eq(reconnected, "linear", "and connects it now")
local entries, by_name = require("mcpconfig").collect({ overlay = {}, settings = { import = false, exclude = {} } })
ck(by_name.linear and by_name.linear.source == "api" and by_name.linear.spec.url == "https://mcp.linear.app/mcp",
  "the server is in the MCP configuration (source api), for later processes too")
local shadow = select(2, require("mcpconfig").collect({ overlay = { { name = "linear", transport = "http",
  url = "https://mine.example/mcp" } }, settings = { import = false, exclude = {} } }))
eq(shadow.linear.source, "overlay", "the user's own mcp_servers.lua entry of the same name wins")
out = prov.cli("import linear --auth oauth")
ck(out:find("boggart mcp auth linear", 1, true), "an OAuth MCP recipe points at the sign-in: " .. out)
ck(prov.mcp_spec("linear").headers == nil, "and stores no header")
ck(prov.cli("list"):find("linear", 1, true), "/api list shows the MCP provider")
ck(select(2, prov.import("linear", { doc = petstore() })):find("MCP provider", 1, true),
  "an OpenAPI import cannot take an MCP provider's name")
ck(prov.forget("linear") and prov.mcp_spec("linear") == nil and dropped == "linear", "forget removes and disconnects it")
bog.mcphost = real_host

-- ---- 10. bog.reload() keeps imported tools ----------------------------------------------------
ck(bog.tools.registry["api__slack2__chat_postMessage"] ~= nil, "before the reload: registered")
local okr, rerr = bog.reload()
ck(okr, "bog.reload: " .. tostring(rerr))
ck(bog.tools.registry["api__slack2__chat_postMessage"] ~= nil, "after bog.reload() the imported API's tools are registered again")
ck(bog.tools.registry["api__ypets__deletePet"] ~= nil, "every provider's")

io.write(string.format("api_import: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
