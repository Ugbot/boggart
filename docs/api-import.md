# Imported APIs: OpenAPI operations as tools

A service that publishes an OpenAPI 3 or Swagger 2 document (JSON) can be
imported, and each of its operations becomes a tool named
`api__<provider>__<operationId>`.

```
/api recipes                          the starter catalog
/api import github                    a recipe: its document, base URL, auth and starter operations
/api import pets https://.../openapi.json --auth bearer:PETS_TOKEN --include listPets,createPet
/api list                             providers, their generation, tool count
/api generations github               every stored generation; * marks the one in use
/api use github 1                     go back to generation 1
/api forget github                    drop the provider and its generations
```

Secrets are stored by name with `boggart mcp secret set NAME` and attached in
C; their values never enter Lua or a tool result. `--auth` takes `none`,
`bearer:SECRET`, `bearer:env:VAR`, `bearer:slot:SLOT` (a key slot bound to its
host, such as the one `boggart auth github` fills), `header:NAME:SECRET` or
`header:NAME:env:VAR`.

## What an operation becomes

- **Input schema**: path, query and header parameters as properties, and the
  request body under `body`. Local `$ref`s are inlined; a recursive schema is
  cut with a note; remote refs are not fetched. `Authorization`, `Cookie`,
  `Host` and the framing headers are never parameters.
- **Effect class from the HTTP method**: GET/HEAD/OPTIONS are `read`,
  POST/PUT/PATCH `write`, DELETE `destructive`. The permission check sees that
  effect, whatever the document's prose says about the operation.
- **Declared-success-only responses**: a status counts as success only when
  the operation declares it (`200`, `201`, `2XX`...). Anything else, a 200
  from an operation that declares only 201 included, is a tool error carrying
  the status and the start of the body. An operation that declares no 2xx
  accepts any 2xx.
- Path values are percent-encoded whole, so a value cannot add a segment; the
  host is the provider's, fixed at import. Results are capped at 64 KiB.

## Generations

An import is stored as a generation: the normalized operations, their digest,
the source and the time (tables `api_generations` and `api_providers` in the
session store). A generation is never edited: the table has a trigger that
refuses UPDATE. Importing a document whose operations are unchanged finds the
existing generation; a changed one writes the next. The provider points at
one generation and its tools are registered from that one, at import and at
start-up. A base URL override, the credential and default headers are
provider configuration, so changing them makes no new generation.

## Recipes

`lua/apirecipes.lua` holds the format and the starter catalog: GitHub, Slack
and Cloudflare (OpenAPI), and Linear (its hosted MCP server, for which
`/api import linear` prints the `mcp_servers.lua` entry to add). A recipe names
its source, the auth methods the service accepts, a default credential by
name, default headers, parameters to drop and a starter `include` list, since
these documents have hundreds to thousands of operations and every tool
offered is sent with each request. `--all` imports every operation.

## Not yet

- YAML documents (convert to JSON first).
- `basic` and `query` auth (the value would have to pass through Lua) and
  OAuth discovery (the MCP OAuth work).
- Multipart bodies; a non-JSON body is sent as given.
