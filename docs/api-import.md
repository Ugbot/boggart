# Imported APIs: OpenAPI operations as tools

A service that publishes an OpenAPI 3 or Swagger 2 document, in JSON or YAML,
can be imported, and each of its operations becomes a tool named
`api__<provider>__<operationId>`.

```
/api recipes                          the starter catalog
/api import github                    a recipe: its document, base URL, auth and starter operations
/api import pets https://.../openapi.yaml --auth bearer:PETS_TOKEN --include listPets,createPet
/api import linear                    an MCP recipe: added as an MCP server
/api login pets [--device]            sign in to a provider imported with --auth oauth
/api list                             providers, their generation, tool count
/api generations github               every stored generation; * marks the one in use
/api use github 1                     go back to generation 1
/api forget github                    drop the provider and its generations
```

Secrets are stored by name with `boggart mcp secret set NAME` and attached in
C; their values never enter Lua or a tool result. `--auth` takes:

| form | sent as |
|---|---|
| `none` | nothing |
| `bearer:CRED` | `Authorization: Bearer <value>` |
| `basic:CRED` | `Authorization: Basic`, the value being `user:password` (a value without `:` is a key used as the user name with an empty password) |
| `header:NAME:CRED` | `NAME: <value>` |
| `query:NAME:CRED` | `NAME=<value>` appended to the URL in C; an argument cannot set that parameter |
| `oauth` or `oauth:URL` | an OAuth access token, after `/api login NAME` |

`CRED` is a secret name, `env:VAR`, or `slot:SLOT` (a key slot bound to its
host, such as the one `boggart auth github` fills).

OAuth uses the same client as upstream MCP servers (`lua/mcpoauth.lua`): RFC
9728 / 8414 discovery from the provider's base URL (or the `oauth:URL` given),
dynamic client registration, then authorization code with PKCE in a browser,
or the device grant with `--device`. The access and refresh tokens are sealed
secrets bound to that URL, refreshed before they expire and attached by name.

## What an operation becomes

- **Input schema**: path, query and header parameters as properties, and the
  request body under `body`. A `multipart/form-data` body (or Swagger 2
  `formData` with a `file` parameter) is sent as multipart; a binary property
  becomes a file part the model fills with text, or with
  `{filename, content | content_base64, content_type}`. Local `$ref`s are
  inlined; a recursive schema is cut with a note; remote refs are not
  fetched. `Authorization`, `Cookie`, `Host` and the framing headers are never
  parameters.
- **Effect class from the HTTP method**: GET/HEAD/OPTIONS are `read`,
  POST/PUT/PATCH `write`, DELETE `destructive`. The permission check sees that
  effect, whatever the document's prose says about the operation. A TRACE
  operation is not imported: it changes nothing, but its answer is the request
  the server received, so it would hand the model the credential we attached.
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
start-up, and again after `bog.reload()` (the reloaded tools module starts
empty). A base URL override, the credential and default headers are provider
configuration, so changing them makes no new generation.

## Recipes

`lua/apirecipes.lua` holds the format and the starter catalog: GitHub, Slack
and Cloudflare (OpenAPI), and Linear (its hosted MCP server). A recipe names
its source, an icon URL, the auth methods the service accepts, a default
credential by name, default headers, parameters to drop and a starter
`include` list, since these documents have hundreds to thousands of
operations and every tool offered is sent with each request. `--all` imports
every operation.

An MCP recipe is added as an MCP server: `/api import linear` stores its entry
(table `api_mcp`), connects it now, and every later process reads it as the
`api` source of the MCP configuration, after the user's own `mcp_servers.lua`
(which wins on a name clash). Its credential is a sealed secret referenced as
`${NAME}` in the header, or `--auth oauth` and `boggart mcp auth linear`.
`/api forget linear` removes and disconnects it.

## YAML

`lua/yaml.lua` reads the YAML that API descriptions are written in: block and
flow collections, plain and quoted scalars over several lines, literal and
folded block scalars, comments, anchors, aliases and merge keys. Values come
out as JSON would have them (keys are strings, so `200:` is `"200"`), and
scalars resolve by the YAML 1.2 core schema, so `yes` and `no` stay strings.
Complex keys (`? key`) and documents after the first in a stream are not read;
an error names the line.

## Not yet

- The streaming HTTP path (`http.begin`) refuses `query` credentials; imported
  operations use the blocking `http.request`, which supports them.
- Remote `$ref`s are not fetched.
