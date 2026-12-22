-- apirecipes.lua -- the provider recipe format and a starter catalog (BBONE-155).
--
-- A recipe is what someone has to know to use a service's API as tools, written
-- down once: where its machine-readable description lives, how it is reached,
-- how it authenticates, and which operations are worth offering by default.
-- `/api import <recipe>` turns one into a provider generation
-- (lua/apiproviders.lua); an MCP-sourced recipe instead prints the server
-- entry to add, since its tools come from the server itself (lua/mcphost.lua).
--
-- Format (every field but name, title and source is optional):
--   name      [a-z0-9_-]+; the provider name and the tool prefix api__<name>__
--   title     one line for /api recipes
--   docs      a human page about the API
--   source    { kind = "openapi", url = <JSON OpenAPI 3 / Swagger 2 document> }
--             { kind = "mcp", url = <streamable-HTTP MCP endpoint> }
--   base_url  where operations are sent; overrides the document's servers
--   auth      { methods = { ... }, default = { type, secret | env | slot, name } }
--             methods are what the service accepts: none | bearer | basic |
--             header | query | oauth_discovery. default is what an import uses
--             unless --auth says otherwise; only none, bearer and header (by
--             secret, env or a host-bound key slot) can be attached today --
--             basic and query would need the value in Lua, and OAuth discovery
--             is the MCP OAuth work (BBONE-112).
--   defaults  { include = { "METHOD /path" | operationId, ... },
--               headers = { Name = value }, drop_params = { name, ... } }
--             include keeps a starter set small: GitHub's document has ~1000
--             operations, and each one offered is a tool definition in every
--             request. --all imports everything; --include picks others.
--
-- Secrets are referred to by NAME only (`boggart mcp secret set NAME` stores
-- one); no recipe carries a credential.
local M = {}

M.AUTH_METHODS = { none = true, bearer = true, basic = true, header = true, query = true, oauth_discovery = true }
M.ATTACHABLE = { none = true, bearer = true, header = true }
M.SOURCE_KINDS = { openapi = true, mcp = true }

M.list = {
  {
    name = "github", title = "GitHub REST API (repositories, issues, pull requests, search)",
    docs = "https://docs.github.com/rest",
    source = { kind = "openapi",
      url = "https://raw.githubusercontent.com/github/rest-api-description/main/descriptions/api.github.com/api.github.com.json" },
    base_url = "https://api.github.com",
    -- the slot `boggart auth github` fills, bound in C to the API it was checked against
    auth = { methods = { "bearer", "none" }, default = { type = "bearer", slot = "github" } },
    defaults = {
      headers = { Accept = "application/vnd.github+json", ["X-GitHub-Api-Version"] = "2022-11-28",
        ["User-Agent"] = "boggart" },
      include = {
        "GET /repos/{owner}/{repo}",
        "GET /repos/{owner}/{repo}/contents/{path}",
        "GET /repos/{owner}/{repo}/issues",
        "POST /repos/{owner}/{repo}/issues",
        "GET /repos/{owner}/{repo}/issues/{issue_number}",
        "POST /repos/{owner}/{repo}/issues/{issue_number}/comments",
        "GET /repos/{owner}/{repo}/pulls",
        "GET /repos/{owner}/{repo}/pulls/{pull_number}",
        "GET /search/issues",
      },
    },
  },
  {
    name = "linear", title = "Linear (issues, projects, cycles) through its hosted MCP server",
    docs = "https://linear.app/docs/mcp",
    -- Linear's public API is GraphQL; its own MCP server is the tool surface.
    source = { kind = "mcp", url = "https://mcp.linear.app/mcp" },
    auth = { methods = { "oauth_discovery", "bearer" }, default = { type = "bearer", secret = "LINEAR_API_KEY" } },
  },
  {
    name = "slack", title = "Slack Web API (post messages, read channels and users)",
    docs = "https://api.slack.com/web",
    source = { kind = "openapi",
      url = "https://raw.githubusercontent.com/slackapi/slack-api-specs/master/web-api/slack_web_openapi_v2.json" },
    base_url = "https://slack.com/api",
    auth = { methods = { "bearer", "query" }, default = { type = "bearer", secret = "SLACK_BOT_TOKEN" } },
    defaults = {
      -- the document has a token parameter on every method; the bearer header replaces it
      drop_params = { "token" },
      include = {
        "POST /chat.postMessage",
        "GET /conversations.list",
        "GET /conversations.history",
        "GET /conversations.replies",
        "GET /users.info",
      },
    },
  },
  {
    name = "cloudflare", title = "Cloudflare API (zones, DNS records, Workers scripts)",
    docs = "https://developers.cloudflare.com/api/",
    source = { kind = "openapi", url = "https://raw.githubusercontent.com/cloudflare/api-schemas/main/openapi.json" },
    base_url = "https://api.cloudflare.com/client/v4",
    auth = { methods = { "bearer", "header" }, default = { type = "bearer", secret = "CLOUDFLARE_API_TOKEN" } },
    defaults = {
      include = {
        "GET /zones",
        "GET /zones/{zone_id}",
        "GET /zones/{zone_id}/dns_records",
        "POST /zones/{zone_id}/dns_records",
        "GET /accounts/{account_id}/workers/scripts",
      },
    },
  },
}

function M.get(name)
  for _, r in ipairs(M.list) do if r.name == name then return r end end
  return nil
end

-- validate(r) -> true | nil, reason. Checks the shape, and that the default
-- auth is one of the methods the recipe says the service accepts.
function M.validate(r)
  if type(r) ~= "table" then return nil, "a recipe is a table" end
  if type(r.name) ~= "string" or not r.name:match("^[a-z0-9_-]+$") then return nil, "name must be [a-z0-9_-]+" end
  if type(r.title) ~= "string" or r.title == "" then return nil, r.name .. ": title is required" end
  local s = r.source
  if type(s) ~= "table" or not M.SOURCE_KINDS[s.kind] then return nil, r.name .. ": source.kind must be openapi or mcp" end
  if type(s.url) ~= "string" or not s.url:match("^https://") then return nil, r.name .. ": source.url must be https" end
  if r.base_url ~= nil and (type(r.base_url) ~= "string" or not r.base_url:match("^https://")) then
    return nil, r.name .. ": base_url must be https"
  end
  local a = r.auth
  if a ~= nil then
    if type(a) ~= "table" or type(a.methods) ~= "table" or #a.methods == 0 then
      return nil, r.name .. ": auth.methods must list what the service accepts"
    end
    local listed = {}
    for _, m in ipairs(a.methods) do
      if not M.AUTH_METHODS[m] then return nil, r.name .. ": unknown auth method " .. tostring(m) end
      listed[m] = true
    end
    local d = a.default
    if d ~= nil then
      if type(d) ~= "table" or not listed[d.type] then
        return nil, r.name .. ": auth.default.type must be one of auth.methods"
      end
      if d.type ~= "none" and not (d.secret or d.env or d.slot) then
        return nil, r.name .. ": auth.default needs a secret, env or slot name"
      end
    end
  end
  local df = r.defaults
  if df ~= nil and type(df) ~= "table" then return nil, r.name .. ": defaults must be a table" end
  if df and df.include ~= nil and (type(df.include) ~= "table" or #df.include == 0) then
    return nil, r.name .. ": defaults.include must be a non-empty list"
  end
  return true
end

-- The overlay entry (~/.boggart/lua/mcp_servers.lua) that connects an
-- MCP-sourced recipe; a ${NAME} secret in a header is substituted in C.
function M.mcp_spec(r)
  local spec = { name = r.name, transport = "http", url = r.source.url }
  local d = r.auth and r.auth.default
  if d and d.type == "bearer" and d.secret then
    spec.headers = { "Authorization: Bearer ${" .. d.secret .. "}" }
  end
  return spec
end

return M
