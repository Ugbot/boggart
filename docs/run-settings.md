# Settings for one run

A scripted run (`--headless`, `-p`, a bare prompt, `swarm`) has nobody to
type `/effort`, so the session settings that matter for an unattended task
are flags, each with an environment variable for when the command line is not
yours to change (a flag beats its variable):

```sh
echo "task" | ./boggart --headless --effort high --context-window 131072 --max-output 32000
BOGGART_EFFORT=high BOGGART_CONTEXT_WINDOW=131072 BOGGART_MAX_OUTPUT=32000 ./boggart -p "task"
```

| flag | variable | meaning |
|---|---|---|
| `--effort <level>` | `BOGGART_EFFORT` | reasoning effort: `minimal`, `low`, `medium`, `high`, `xhigh`, `max` |
| `--context-window <n>` | `BOGGART_CONTEXT_WINDOW` | the model's window in tokens; compaction runs at the window minus 15% (at least 16k tokens) |
| `--max-output <n>` | `BOGGART_MAX_OUTPUT` | longest reply in tokens; default the catalog's figure for the model, else 16,000 |
| `--max-rounds <n>` | `BOGGART_MAX_ROUNDS` | tool rounds one turn may take; default 80 |
| `--perm <mode>` | `BOGGART_PERM_MODE` | [permission mode](policy.md#non-interactive-defaults): `auto`, `edits`, `smart` (default), `manual`, `chat` |
| `--memory <tier>` | `BOGGART_MEMORY` | how a long conversation is compacted: `summary` (default), `local`, or a registered backend's name |

Without `--context-window` the window is the model catalog's. A provider that
refuses a request as too long and states its window ("prompt is too long:
230000 tokens > 200000 maximum") is believed: the number is kept for that model
(kv `learned.context`; an entry in `config.context` overrides it), the
conversation is compacted, and the request is sent once more. `/doctor` prints
the window in force and where it came from.

`boggart config set compact_at_tokens 200000` compacts at that many tokens when
the window would allow more, for cheaper turns on a 1M-token model.

Each request's reply limit is lowered to the room the prompt leaves in the
window (never below 1,024), so a provider that enforces prompt + reply <=
window is never sent a request it must refuse. Sub-agents inherit all four.

A turn ends when the model stops asking for tools. `--max-rounds` is the
backstop for one that never does: after that many rounds it is stopped. Five
rounds before, the model is told to save its work, commit it if it was asked
to, and say what is left; the last round is named as the last one. A long task needs more than the default 80; give it
a wall clock too (`--deadline`, with `--output-format json`). A run cut off by
its rounds, its output tokens, its deadline or its budget exits 1, and its
result object has `ok: false` and the limit as `stop`.

A value that is not a known level, a known mode or a positive whole number
stops the run with exit status 2 before any request is sent. `--perm` holds for
an interactive session too, without being saved; the variable does not.

## Memory tiers

`BOGGART_MEMORY` (or `--memory`) picks what happens when the
conversation reaches the compaction threshold. `summary` asks the model for a
prose summary of everything but the recent tail. `local` makes no model call:
the old part is collapsed into a graph in the local store (steps, spans,
files with their versions, packages, commands, tests, errors, claims) and
replaced by an outline of one-line stubs with ids; the model gets `expand`,
`graph_recall` and `note` to bring records back, search them and add facts
(and `note_state` to say a fact was shown true or false, which asks),
and the harness expands a collapsed file, package or error itself when a new
step names it (`BOGGART_GRAPH_AUTOEXPAND=0` turns that off). Any other value
names a graph backend an extension registered at runtime; asking for one that
is not installed stops a headless run with exit 2 (the REPL stays on
`summary`). See [graph-memory.md](graph-memory.md).

## Which tools are offered

By default every agent is offered the whole tool registry. `BOGGART_TOOLS=coding`
opts into a short list instead (bash, read, write, edit, list, code_search,
spawn, await, define_tool) plus `load_tools`, which lists the other tools and
adds the ones the agent asks for. Loaded tools are appended to the end of the
list, so the start of the prompt stays byte-identical and prefix caches keep
hitting. Agents whose skills name their tools are not affected.

## Request timeouts

A model request has no limit on its total length: a slow local model or a long
reasoning phase may stream for as long as it keeps producing. It ends when the
endpoint goes silent for `BOGGART_IDLE_TIMEOUT` seconds (default 600, and this
includes the wait for the first byte while a large prompt is processed).
`BOGGART_REQUEST_TIMEOUT` sets a total limit in seconds (default 0, none) and
`BOGGART_CONNECT_TIMEOUT` the connection limit (default 30).
