# Use what you already have: MCP servers and skills from Claude Code

Boggart connects the MCP servers and offers the skills you already set up for
Claude Code, with no second config to keep in step. Tickets: BPROJ-11
(user-scope MCP import), BPROJ-12 (a repository's `.mcp.json` behind an
approval), BPROJ-19 (Claude Code skills), BMUX-224 (per-project switch-off and
`${VAR}` secrets), BTEAM-71 (exporting a role the other way), BTEAM-72
(servers per team).

## MCP servers

Where they come from, highest precedence first. The first source to use a name
keeps it; a later one with the same name is listed as `shadowed`.

| source | file | notes |
|---|---|---|
| `overlay` | `~/.boggart/lua/mcp_servers.lua` | yours, used as written |
| `project` | `<repo>/.mcp.json` | needs a one-time approval (below) |
| `claude-project` | `~/.claude.json` `projects[<repo>].mcpServers` | |
| `claude` | `~/.claude.json` `mcpServers` | user scope |
| `plugin <name>` | `<installPath>/.mcp.json` of each installed, enabled Claude plugin | named `plugin_<plugin>_<server>` |

Claude's format is translated: `stdio` (`command`, `args`, `env`), `http`
(`url`, `headers`) and the legacy `sse` (`url`, `headers`). `${VAR}` and
`${VAR:-default}` expand from the environment and `${CLAUDE_PLUGIN_ROOT}` to the
plugin's directory; an unset variable with no default skips the server and
names the variable. Names are reduced to `[A-Za-z0-9_-]`. An `llm-station`
entry is skipped because boggart starts its own (`lua/llmstation.lua`).

Each connect has a deadline (`mcp.connect_timeout_s`, 5 s): a server that is
down is marked `down` and start-up moves on. Scripted commands (`boggart
tracker`, `story`, `models`, `config`) connect none of them.

```
boggart mcp servers [--probe] [--json]   # every server: source, state, why
boggart config set mcp.import off        # only the overlay
boggart config set mcp.exclude a,b       # never connect these
boggart config set mcp.connect_timeout_s 10
```

In a session, `/mcp` lists them and `/mcp reconnect NAME` reconnects one.
`boggart doctor` lists every source and connects each server that may connect.
A serve lists them at `GET /mcp/servers` (`GET /mcp` stays the MCP transport's
405) and takes `POST /mcp/servers/NAME/reconnect|approve|deny`. The answer
comes when the connect is over; the serve goes on serving meanwhile. A deny
during a connect wins over it.

A server a project switches off in `.boggart/project.json` is off for the
whole of a turn there: its tools are not offered, not run, and skipped where a
tool falls back from one implementation to the next.

No listing, log line or route shows an env value or a header value; an http
URL is shown without its query or user info.

### Servers per team

A server may say which teams it is for: `teams = { "infra" }` on an overlay
spec, or a `"teams"` key on a Claude-format entry (an array, or `"a, b"`).
It connects iff one of its teams is one of yours; a server with no teams is
everyone's. Your teams are the teams you joined (`boggart team join`, see
[team](team.md#teams)) and a user setting (a repository cannot set it;
`BOGGART_TEAMS` overrides):

```
boggart config set teams infra,web
```

A server for other teams is listed as `team-hidden` with its teams and
yours. It is not connected, its tools are not offered, connecting it by name
fails, and `boggart export --role` leaves it out of `.mcp.json` (the
`teams` key is never exported). It does not hold its name: a server of the
same name further down the list that you may use still connects.

### A repository's `.mcp.json`

A file in a clone that names a command is code execution. A server from
`<repo>/.mcp.json` never spawns until you approve it, for that root, that name
and that exact spec (sha256 of its JSON): a changed spec asks again, and an
approval in one clone is not one in another. Until then start-up logs

An entry can hold a secret as it is, so nothing of it is stored but a digest
salted with a value of the store's own (`mcpconfig.salted`). The same goes for
the tool lists Boggart keeps to offer a server before it connects. The salt is in
the store as well, so someone who has the whole store can still test guesses at a
short secret: name it as `${VAR}` instead.

```
mcp: 'name' needs approval: approve with `boggart mcp approve name` or /mcp approve name (...)
```

and a headless run (`-p`, serve) spawns nothing. `boggart mcp deny NAME` keeps
it off for that root.

### Secrets

```
printf '%s\n' "$TOKEN" | boggart mcp secret set GITHUB_TOKEN
boggart mcp secret list        # names only
boggart mcp secret rm GITHUB_TOKEN
```

A server's `env` value or header may say `${GITHUB_TOKEN}`; when the credential
store holds that name, the C side substitutes it into the child's environment
or the header line, so the value never enters Lua, the store, a listing or a
log. A stored secret named in `command`, `args` or `url` is refused (it would
show in `ps` or in a listing).

### Servers that need OAuth

```
boggart mcp auth NAME                 # browser sign-in through a loopback redirect
boggart mcp auth NAME --device        # a code to enter on another machine
boggart mcp auth NAME --status        # signed in, expires in 52m, refreshable | none
boggart mcp auth NAME --logout        # revoke at the server, then forget
```

In a session the same sign-in is `/mcp auth NAME [--device|--status|--logout]`,
and under `boggart serve` it is `POST /mcp/servers/NAME/auth` (body
`{"device": true}` for a code) and `POST /mcp/servers/NAME/logout`. Neither
waits for the browser: the reply is the URL to open or the code to enter, the
session keeps running, and when the sign-in finishes the server reconnects and
an `mcp:auth` event says so. The loopback redirect only reaches a browser on
the machine boggart runs on; from anywhere else use the device grant.

An http server that answers 401 is shown as down with "requires
authorization" and the command that signs in. `boggart mcp auth`
(lua/mcpoauth.lua) finds the authorization server from the server's
protected-resource metadata (RFC 9728): first where the 401's
`WWW-Authenticate: Bearer resource_metadata="..."` points, then the
well-known paths; then RFC 8414. A server with neither gets the 2025-03-26
`/authorize` `/token` `/register` defaults. The client is, in order: the
`clientId` the entry names; a client ID metadata document (CIMD) where the
authorization server says it accepts one and a document URL is configured
(the entry's `"clientMetadataUrl"`, or `BOGGART_OAUTH_CLIENT_METADATA_URL`);
else a public client registered on the spot (RFC 7591). `boggart mcp
auth --client-metadata URL` prints the document to host at that https URL: the
URL as `client_id`, and a loopback redirect with no port. With `--check` it
fetches the URL and lists what is wrong. boggart has no document of its own
hosted, so there is no default URL (`DEFAULT_CLIENT_METADATA_URL` in
lua/mcpoauth.lua is unset). Sign-in is the
authorization code grant with PKCE S256, or the device grant. Every request
names the server as `resource` (RFC 8707). An entry can carry Claude's
settings: `"oauth": {"clientId": "...", "callbackPort": 8765, "scope": "...",
"clientMetadataUrl": "https://..."}`.

The access and refresh tokens are sealed in the credential store under names
bound to the server's URL (`MCPOAUTH_<hash>_AT`/`_RT`), and never enter Lua:
the token endpoint's answer is stored in C and Lua sees `[sealed]`, the
refresh token is put into the refresh request in C, and the access token into
the `Authorization` header in C. `mcp-oauth.json` beside the auth file (0600)
keeps the rest: endpoints, client id, scope, expiry. A token within 60 s of
expiry is refreshed before a connect, and a 401 to a token gets one forced
refresh and one retry. Inside a session the refresh request runs on the event
loop and yields, so it does not hold up the other agents. A refresh first
takes a claim (a lock directory) so two processes do not both spend a rotating
refresh token; one that finds the claim held waits and uses the holder's
token, and a claim older than 60 s is a dead process's and is taken over. A
refused refresh token is forgotten and the server asks for a sign-in again.
`--logout` revokes the refresh token and then the access token at the
authorization server's revocation endpoint (RFC 7009) where it has one, and
forgets them either way. A header the entry sets itself (`Authorization`)
wins over a stored token. `boggart doctor` prints how many servers are signed
in; `boggart mcp servers` prints each one's state. A token can be up to
16383 bytes, so the several-KiB JWTs some identity providers issue fit. From
serve, `POST /mcp/servers/NAME/auth` (with `{"device": true}` for a code)
answers 202 at once and the serve finishes the sign-in itself; `POST
/mcp/servers/NAME/logout` revokes, and the server's row then reads `down`.

### A GitHub token for boggart itself

```
printf '%s\n' "$TOKEN" | boggart auth github            # or run it and paste: input is hidden
printf '%s\n' "$TOKEN" | boggart auth github --host ghe.example.com
boggart auth github --status                            # github: token (user LOGIN) | gh fallback | none
boggart auth github --logout
```

`boggart auth github` (lua/githubauth.lua) reads the token from stdin, never
from the command line, checks it with `GET /user` and only then stores it,
sealed, in the credential store's `github` slot; a 401 stores nothing. It
binds the slot to the API it checked (`api.github.com`, or
`https://HOST/api/v3` for Enterprise), so a request naming the slot gets the
header attached in C for that host and no other. `boggart doctor` prints the
login, or `gh fallback` when only the gh CLI is there. A secret for an MCP
server's env stays `boggart mcp secret set`.

### Switching a server off for one project

```json
{ "mcp": { "servers": { "github": { "enabled": false } } } }
```

in `<repo>/.boggart/project.json`. The server stays connected for the process;
a turn whose workspace (a thread's worktree, else the current directory) is in
that project is not offered its tools, and a call to one is refused.

In Studio, the Library's MCP section lists every server with its state
(connected, down, needs-approval, denied, or "not loaded" for one switched off
here that this process never loaded) and its detail has **Disable in this
project** / **Enable in this project**, which writes that entry (other keys are
kept; a file holding an empty list is refused rather than rewritten, since the
JSON codec would turn `[]` into `{}`).

## Skills

Claude Code skills are offered as boggart skills, read from

- `~/.claude/skills/<dir>/SKILL.md`
- `<repo>/.claude/skills/<dir>/SKILL.md`
- `<installPath>/skills/<dir>/SKILL.md` of each installed, enabled plugin
  (from `~/.claude/plugins/installed_plugins.json`; never a glob over
  `~/.claude/plugins`, so `.trash/` and uninstalled marketplaces are not read)

Listing reads only the frontmatter. A skill is compiled to a boggart skill the
first time it is used and again when its file changes. It is prose only: no
provided code. Its `allowed-tools` becomes the skill's boggart allow-list:
`Read` -> `read`, `Write` -> `write`, `Edit` -> `edit`, `MultiEdit` ->
`multi_edit`, `Bash` and `Bash(<pattern>)` -> `bash`, `Grep` -> `code_search`,
`Glob` and `LS` -> `list`, `WebFetch` -> `web_fetch`, `WebSearch` ->
`web_search`, `Task` -> `spawn`; `mcp__*` names and lowercase boggart names
are kept as written. If any name has no boggart counterpart (`TodoWrite`,
`NotebookEdit`, ...) the skill gets no allow-list at all, so it never narrows
an agent to only part of what it asked for. Command patterns such as
`Bash(git:*)` are not enforced by the allow-list; the permission gate decides
which commands run. A name a native skill already has is listed as `claude:<name>`.
`boggart config set skills.import_claude off` turns this off.

## Instruction files

The system prompt carries every instruction file that applies, least specific
first, each under a header naming it (BPROJ-18):

1. yours: `~/.boggart/BOGGART.md`, then `~/.claude/CLAUDE.md` and
   `~/.codex/AGENTS.md` (`CLAUDE_CONFIG_DIR` and `CODEX_HOME` are honoured).
   `boggart config set instructions.import_foreign off` leaves those two out;
2. the project's: `BOGGART.md`, `AGENTS.md`, `CLAUDE.md` and `CLAUDE.local.md`
   in each directory from the project root down to the working directory.

A file with the same text as one already there is included once. `@path` on a
line, outside code, imports a file in place: relative to the file that says
it, five levels deep, each file once. A project's files, and what they import,
must be inside the project once links are resolved; yours may import from your
home directory. A credential file is never imported. A refused import says so
in the prompt.

One file counts for at most 32 KB with its imports, all of them for 64 KB.
Over that the least specific files are left out and named.

## Export: a role in the same formats

`boggart export --role ROLE [--dir DIR] [--json]` (lua/portable.lua) writes a
role (a role bundle from `boggart role list`, see [roles](roles.md), else an
agent spec such as `coder` or `researcher`, or one of your own under
`~/.boggart/lua/agents/`) in the formats Claude Code and AGENTS.md agents read:

- each of its skills as `DIR/.claude/skills/<name>/SKILL.md`: the description,
  the instructions (a computed one rendered as an agent would get it), the
  allow-list as `allowed-tools` in Claude's names where Claude has one,
  `disable-model-invocation: true` for a user-only skill, `verify`, and each
  sandboxed provided tool as a `## Tools` section that imports back as code.
  A provided tool written as a Lua function cannot travel and is listed as
  skipped.
- the role as a section of `DIR/AGENTS.md`, between
  `<!-- boggart:role ROLE -->` markers, so a second export replaces it and
  the rest of the file is kept.
- only the MCP servers its skills grant (`mcp__<server>__*`), and a role
  bundle's `mcp:` members, in
  `DIR/.mcp.json`, merged into any servers already there. No secret value is
  written: every env and header value becomes a `${VAR}` reference (one the
  source already wrote as a reference keeps its name, any other is named
  `${<SERVER>_<KEY>}`), as does the value of a flag or query parameter whose
  name says token, key, secret, password or auth. The variables to set are
  printed.

These are the paths boggart reads, so a role exported into a repository is
imported again there: the skills through the rules above, the servers behind
the repository approval.
