-- skill: codemode -- do several tool steps as one program, not one call each.
-- The same loop the MCP code-mode server teaches its clients (exec, wait),
-- for an agent whose own `lua` tool already runs programs against the tools.
return {
  description = "Batch tool work into one Lua program: search, read, filter and "
    .. "summarise in a single lua call instead of a round trip per tool.",
  tools = { "lua" },
  instructions = [[
# Code mode

When a step needs more than two or three tool calls whose results you would
only filter or join, write one program for the `lua` tool instead:

- `tools.search(query)` and `tools.describe(name)` find a tool and its schema;
  `tools.search()` lists them all. No `require`: `tools` and `json` are there.
- `tools.call(name, args)` runs it and returns its text.
- `json.encode` / `json.decode` move structured data; `print()` and the
  returned value are what you get back.

Keep what comes back small: filter and count inside the program and return
the answer, not the raw output. A refusal from a gated tool comes back as a
typed error in the output; read it and change course rather than retrying
the same call. Over MCP (`boggart mcp --code-mode`) the same program goes to
`exec`; while its status is `running`, call `wait(run_id)` until it is not,
and page long output with `wait(run_id, cursor = next_cursor)`.
]],
}
