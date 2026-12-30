# Code mode in MCP clients

`boggart mcp --code-mode` ([be-driven.md](be-driven.md#code-mode---profile-code-bbone-108))
serves five tools, `exec`, `wait`, `cancel`, `end_task` and
`show_required_actions`: the client sends
Lua programs instead of calling tools one at a time. This page is how to
register that server with Claude Code, Codex and other clients.

## In a pane of `boggart serve`

With `--pane` as well (`boggart mcp --code-mode --pane`), a client running in a
server pane uses that server's code mode, `POST /mcp/code`, instead of running
programs itself. The server lists its runs under
[`GET /runs`](be-driven.md#watching-runs-runs-bbone-175), a gated call waits in
the [approval inbox](approvals.md) where it would otherwise be refused, and the
trace has every call. Programs work in the directory the client was started in:
a relative path is taken from there, and one outside it asks. Outside a pane,
`--pane` changes nothing.

**New agent** in Bmux (Codex or Claude Code) registers this for the session it
starts, and leaves the client's own configuration alone. The Claude Code plugin
adds `--pane` when it is in a pane, and so do the snippets below. To start a
client without it, choose **Custom agent command**.

An agent started that way with the Claude Code plugin installed has two entries
for the same tools. The plugin's then lists none (`boggart mcp --code-mode --pane
--spare`): the server knows the program it launched, and `--spare` stands back
for that one only. A `claude` you start by hand in a pane, or that an agent
starts, has just the plugin's entry, which lists them all.

The token (`lua/bmux/codetokens.lua`):

- The client's `boggart mcp` asks for it over the pane's private socket, holds
  it in memory, and gives it back when the client closes. It is never on a
  command line, in the environment, in a file or in a log. The server's store
  (`$BOGGART_HOME/serve/tokens.json`, 0600) has its hash.
- Its scope is `code`: `POST /mcp/code` and nothing else. It cannot answer an
  approval, read a thread or start a turn.
- Each client in a pane has its own. `boggart serve tokens` lists them with
  their pane, and `boggart serve tokens rm <id>` ends one at once.
- It ends when its client leaves, its pane's program exits or the server stops,
  and the runs it started end with it. A token left behind by a server that was
  killed is not accepted by the next one.

An agent launched in the [OS sandbox](sandbox.md) gets no token, because the
server would run its calls outside the sandbox. `boggart mcp` says so and runs
the programs itself, inside it.

## Claude Code: the plugin

`editors/claude-code/` is a Claude Code plugin, and the repository root's
`.claude-plugin/marketplace.json` lists it:

```text
/plugin marketplace add <owner>/boggart
/plugin install boggart@boggart
```

It brings:

- `.mcp.json`: a `boggart-code` server, started as
  `bin/boggart-mcp --code-mode`. `exec` and `wait` carry
  `anthropic/alwaysLoad`, so they are offered without a tool search.
- `bin/boggart-mcp`: finds boggart and runs `boggart mcp`. It looks at
  `BOGGART_BIN`, then `PATH`, then `~/.local/bin`,
  `$BOGGART_PREFIX/current/bin` (where `boggart update` installs), then
  `/opt/homebrew/bin` and `/usr/local/bin` (the Homebrew cask). A client
  starts servers with a thinner `PATH` than a login shell, which is why it
  looks past `PATH`. With no boggart found it exits 127 and says where it
  looked; the client shows that message. In a pane of `boggart serve` it adds
  `--pane` and `--spare`, when that boggart knows them.
- `skills/code-mode/SKILL.md`: the exec loop (exec, wait until not
  `running`, page with `next_cursor`, `end_task`).

The plugin does not download boggart. Install a release first
([install.md](install.md)) or set `BOGGART_BIN`.

Without the plugin:

```sh
claude mcp add -s user boggart-code -- "$(command -v boggart)" mcp --code-mode --pane
```

## Codex

In `~/.codex/config.toml`:

```toml
[mcp_servers.boggart-code]
command = "/absolute/path/to/boggart"
args = ["mcp", "--code-mode", "--pane"]
env_vars = ["BOGGART_SOCKET", "BOGGART_PANE_ID", "BOGGART_PANE_TOKEN", "BOGGART_SERVE_SOCKET", "BOGGART_SERVE_URL"]
tool_timeout_sec = 60
```

Codex gives an MCP server only the variables `env_vars` names, and `codex mcp
add` cannot set it. Without them `--pane` finds no pane.

`exec` and `wait` hold a reply for up to 30 s (`wait_ms`), so the client's
per-call limit has to be longer than that.

## Other clients

Cursor, Windsurf, Claude Desktop and most others read an `mcpServers` object:

```json
{ "mcpServers": { "boggart-code": { "command": "/absolute/path/to/boggart", "args": ["mcp", "--code-mode"] } } }
```

## The codemode pack: snippets and a check

`packs/codemode/` is a pack ([extensions.md](extensions.md)) that prints these
snippets with the running binary's absolute path, and checks the server the
way a client would:

```sh
export BOGGART_PACK_PATH=/path/to/boggart/packs   # or install and bless the pack
BOGGART_EXTENSIONS=pack:codemode boggart codemode config codex   # claude | codex | json
BOGGART_EXTENSIONS=pack:codemode boggart codemode check
```

`config` takes `--name` (the server's name in the client, default
`boggart-code`) and `--bin` (another binary). `check` starts
`<bin> mcp --code-mode`, sends `initialize`, `tools/list` and an `exec` of
`return 6 * 7`, and names the step that failed: no answer, the wrong tool
list (a boggart older than `--code-mode` lists every tool), or a run that did
not finish. It exits 0 when all three pass.

The pack also declares a `codemode` skill for boggart's own agents: batch
several tool steps into one `lua` program, the same loop over the `lua` tool.

Its suite is `tests/codemode_pack.lua`.
