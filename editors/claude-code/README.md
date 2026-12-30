# boggart for Claude Code

A Claude Code plugin that registers `boggart mcp --code-mode` as the
`boggart-code` MCP server and ships a skill for its exec loop. See
[docs/code-mode-clients.md](../../docs/code-mode-clients.md).

    /plugin marketplace add <owner>/boggart
    /plugin install boggart@boggart

boggart itself must be installed ([docs/install.md](../../docs/install.md));
`bin/boggart-mcp` finds it on PATH, in `~/.local/bin`, under
`$BOGGART_PREFIX/current/bin` or in Homebrew's prefix, or wherever
`BOGGART_BIN` points. In a pane of `boggart serve` the programs run on that
server. Tested by `tests/codemode_pack.lua`.
