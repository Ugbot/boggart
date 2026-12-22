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
--   5. the recipes validate; an MCP recipe yields a server entry; /api works.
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
local out = prov.cli("recipes")
ck(out:find("github", 1, true) and out:find("cloudflare", 1, true), "/api recipes lists the catalog")
out = prov.cli("import linear")
ck(out:find("mcp_servers.lua", 1, true) and out:find("LINEAR_API_KEY", 1, true), "/api import linear prints the server entry")
eq(prov.parse_auth("header:X-Key:env:K").env, "K", "--auth header:NAME:env:VAR")
eq(prov.parse_auth("bearer:slot:github").slot, "github", "--auth bearer:slot:SLOT")
ck(prov.parse_auth("basic:S") == nil, "--auth basic is refused until it can be attached in C")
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
local yaml = bog.userdir .. "/x.yaml"
f = assert(io.open(yaml, "w")); f:write("openapi: 3.0.0\n"); f:close()
ck(prov.cli("import y " .. yaml):find("YAML", 1, true), "a YAML document is refused with a reason")

io.write(string.format("api_import: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
