---
name: code-mode
description: Use the boggart-code MCP server's exec and wait tools to do multi-step tool work (search, read, filter, summarise) as one Lua program instead of one tool call at a time. Use when a task needs several boggart tool calls whose results only need filtering or joining.
---

# boggart code mode

The `boggart-code` server lists five tools: `exec`, `wait`, `cancel`,
`end_task` and `show_required_actions`. You do the work by sending a Lua program to `exec`.

## The loop

1. `exec` with `program` (Lua source) and `intent` (a few words on what it is
   for). Pass the same `task_id` for every run that serves one task.
2. The reply is a run: `status`, `run_id`, `task_id` and one page of output.
3. While `status` is `running`, call `wait(run_id)` until it is not.
4. If `has_more` is true, call `wait(run_id, cursor = next_cursor)` for the
   next page.
5. When the task is finished, call `end_task(task_id, outcome, feedback)`.
   `cancel(run_id)` stops one run that is no longer wanted.

`status` ends as `done`, `failed`, `cancelled` or `timeout`. A failed run's
`error` (`kind`, `status`, `message`) comes with the last page.

## Inside the program

- `exec`'s description names the tools. `tools.search(query)` finds one,
  `tools.search()` lists them all; `tools.describe(name)` gives a schema.
- No `require`: `tools` and `json` are already there.
- `tools.call(name, args)` runs a tool and returns its text.
- `json.encode` / `json.decode` for structured data.
- `print()` and the returned value are the run's output; a table prints as JSON.

```lua
local listing = tools.call("list", { path = "src" })
local c_files = 0
for name in listing:gmatch("[^\n]+") do
  if name:match("%.c$") then c_files = c_files + 1 end
end
return { c_files = c_files }
```

Filter and count inside the program, and return the answer rather than the
raw output. Gated tools (write, edit, bash, ...) follow the server's
headless permission rules; a refusal is a typed error in the output, so read
it and change course instead of retrying the same call.
