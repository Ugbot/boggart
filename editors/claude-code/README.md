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
server, and an agent that server started with code mode already registered is
not given the tools a second time. Tested by `tests/codemode_pack.lua` and
`tests/mcp_pane.lua`.
