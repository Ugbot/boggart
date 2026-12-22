# Workflows and tool revisions in the Library

The Studio Library shows what the agent has learned to do.
Two of its sections have owner actions, not just a listing.

## Tools: test, export, revisions, roll back

`define_tool` writes a generated tool to `<tools dir>/<name>.lua`. Before it
replaces that file, it copies the old one to
`<tools dir>/.revisions/<name>/<seq>-<hash>.lua` (`lua/toolrevisions.lua`). A
revision is named by the hash of its file. The same body saved twice is kept
once, and a revision file is never rewritten. Deleting a tool from the Library
archives it first.

A generated tool's detail pane has these actions:

| Action | What it does |
|---|---|
| Test | Runs the live tool once through the normal invocation path, so permissions, hooks and usage stats apply. Arguments come from each schema property's `default` or first `examples` entry. The result and timing show under the description. |
| Export | Writes the same data file `define_tool` writes to `~/.boggart/exports/<name>.lua` and copies it to the clipboard. Drop it into any tools directory to load it. |
| Roll back to `<id>` | Makes the newest earlier revision live and reloads tools. The revision must compile first. The file it replaces is archived, so you can roll back again to undo it. |

The detail pane lists the revisions, newest first, and marks the one that is live.

This is the file-level history. Immutable published revisions pinned at run
admission (BBONE-138) and the private/shared publish step (BBONE-139) are
still open.

## Workflows: inspect, mode, disable, roll back, compare

Learned workflows live in a learning registry (`lua/learning/registry.lua`,
see `learning-promotion.md`). Any registry the host opens appears in the
Workflows section and on the control plane. Both read the same model,
`lua/learning/inspect.lua`, so Studio and the CLI cannot show different numbers.

A workflow's detail pane shows:

- **Mode.** The effective promotion mode, with project and workflow controls combined.
- **Active version.** The active and previous versions, the generation, and the rollout percentage.
- **Status and cost.** Status is one of `saving`, `amortized-negative`, `not yet paid back`, `unknown` or `not evaluated`.
  - The total cost is the evaluation's `costs.candidate.total_known`, unchanged.
  - Per-task and amortized costs are set against the by-hand baseline.
  - Break-even is shown when it is known.
- **Saved.** Saved work is `(baseline per task - candidate per task) x verified outcomes - learning cost`. Failed and uncertain outcomes are counted apart and are never included in it.
- **Versions.** Each version's state, status and cost, and why it is not eligible when it is not.
- **Why it ran.** The recent runs and the version each one pinned at admission, then the audit history (activate, rollback, control, disable), with the authority reference each activation was checked against.
- **Source.** The selected version's Lua source, with every `ctx:step` and `ctx:call` line marked. These are the lines where a run can have an effect.
- **Compare.** A line diff from the previous version to the active one.

The controls are Mode auto / review / off, Disable the active version,
Roll back to the previous version, and Compare. Each one is a single registry
method (`control`, `set_state`, `rollback`), so the registry's own checks apply.
These are the generation CAS (read fresh for each click), the review/off
controls, current authority and runtime qualification. If a rollback is refused
or queued for review, the Library says so. It does not report that as success.

### Control plane

| Route | |
|---|---|
| `GET /learning` | Every workflow: mode, active version, status, total cost |
| `GET /learning/<project>/<id>` | The summary above, as JSON. Add `?format=text` for the plain text rendering. |
| `GET /learning/<project>/<id>/source?version=V` | Source and step lines |
| `GET /learning/<project>/<id>/source?compare=A&version=B` | A diff, with both versions' costs |
| `POST /learning/<project>/<id>/mode` `{"mode":"auto"\|"review"\|"off"}` | Set the workflow's control |
| `POST /learning/<project>/<id>/disable` `{"version":V,"reason":...}` | Block a version. New runs that would resolve to it are refused. |
| `POST /learning/<project>/<id>/rollback` `{"version":V}` | Roll back. With no version, rolls back to the previous one. |

Rollback and `mode=auto` widen what can run, so a scoped client is refused them,
as it is for `/permissions`. Disable, `review` and `off` only narrow.
