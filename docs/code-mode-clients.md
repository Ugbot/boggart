# Code mode in MCP clients

`boggart mcp --code-mode` ([be-driven.md](be-driven.md#code-mode---profile-code-bbone-108))
serves five tools, `exec`, `wait`, `cancel`, `end_task` and
`show_required_actions`: the client sends
Lua programs instead of calling tools one at a time. This page is how to
register that server with Claude Code, Codex and other clients.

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
  looked; the client shows that message.
- `skills/code-mode/SKILL.md`: the exec loop (exec, wait until not
  `running`, page with `next_cursor`, `end_task`).

The plugin does not download boggart. Install a release first
([install.md](install.md)) or set `BOGGART_BIN`.

Without the plugin:

```sh
claude mcp add -s user boggart-code -- "$(command -v boggart)" mcp --code-mode
```

## Codex

```sh
codex mcp add boggart-code -- "$(command -v boggart)" mcp --code-mode
```

or in `~/.codex/config.toml`:

```toml
[mcp_servers.boggart-code]
command = "/absolute/path/to/boggart"
args = ["mcp", "--code-mode"]
tool_timeout_sec = 60
```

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
