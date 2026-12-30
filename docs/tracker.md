# The built-in tracker

boggart ships its own project tracker, modelled on ai-grind's devtools-mcp
tracker and LLM Station's native tracker (whose design,
`llm-station/docs/architecture/design-native-tracker.md`, is the spec all
three follow). It is one tool for the model, one command for people, one
subcommand for scripts and CI.

| Where | How |
|---|---|
| model | the `tracker` tool (`noun` + `action`, flat parameters) |
| TUI / REPL | `/tracker` |
| studio | Project → Tracker (list or board, with a ticket card) |
| shell / CI | `boggart tracker …` |

Code: `lua/tracker_core.lua` (store, rules, tool), `lua/tracker_view.lua`
(what tickets look like — shared by TUI and studio), `lua/tracker_import.lua`
(ai-grind import), `lua/tracker_sync.lua` (two-way sync with a peer tracker),
`lua/tracker_file.lua` (the committed file + JUnit),
`lua/tracker_cli.lua`, `studio/data/core/trackerview.lua`. Tests:
`tests/tracker.lua`, `tests/tracker_sync.lua`, `tests/tracker_sync_station.lua`.

## Model

Projects own `KEY-123` keys, allocated atomically. Tasks form a hierarchy up to
six levels (`epic → story → task → subtask`, plus `spike`, `test`), with
priority 1–5 and a status: `open`, `in_progress`, `blocked`, `in_review`,
`done`, `cancelled`.

- **Acceptance criteria** can link a test (`test_ref`). Closing to `done`
  checks them: a *strict* project refuses while any is unmet or unlinked
  (`override=true` closes anyway); an *advisory* one closes and warns.
- **Provenance.** Every recorded result says who recorded it (`source`), and a
  runner's result carries the sha256 of the `verdict.json` it came from
  (`verdict_digest`):

  | Source | Written by | Closes a strict task |
  |---|---|---|
  | `runner` | `boggart tracker prove`, the `test_run{criterion=N}` tool (Boggart's test runner) | yes |
  | `ci` | `boggart tracker record-junit` | yes |
  | `human` | `boggart tracker criteria record ...` at a terminal (in a shell an agent drives it counts as `agent`) | yes |
  | `agent` | the `tracker` tool (whatever source a model passes) | no: shown as `[agent]`, and the close names it |
  | `legacy` | results recorded before provenance existed | yes, with a warning |
  | `peer` | `tracker sync`, copying a result from another tracker | no: proven, if at all, over there |

  A model checking its own work cannot mark it proven; it can run
  `tracker prove`, whose result is the runner's. A tracker made before this
  gains the two columns on first open, keeps every row and stamps them
  `legacy`; `import-file` does the same for a file without `source`.
  `boggart tracker criteria update criterion_id=N tests_may_change=true` lets
  the work on that ticket change existing protected tests (docs/testrun.md,
  "Protected paths"); a model cannot set it.
- **Dependencies** are cycle-checked and stay inside a project. The resolver
  sorts open tickets into ready / blocked (and on what) / waiting on subtasks,
  and orders them into layers that can run in parallel
  (`deps resolve`, `format=json` for machines).
- **Tags**, with auto-tag rules (by kind, parent kind or a regex over title and
  description) applied at creation.
- **Commits** linked by hand or by scanning `git log` for keys.
- **GitHub issues** created, linked, synced and closed through the `gh` CLI.

## The tool

```
noun      actions
project   create | list | get | set_policy
task      create | get | update | move | breakdown
status    (key, status[, override])
criteria  add | update | record | remove | list
tag       add | remove | rule_add | rule_list | rule_remove
commits   link | scan            (scan: close_keywords=true)
deps      add | remove | list | resolve
issue     create | link | sync | close
claim     add | release | list   (file claims linked to a ticket)
query     view=tasks|tree|rollup|criteria|commits|tags|deps|issues|claims
import    one-shot import from ai-grind (path=, project=)
sync      two-way sync of a project with a peer tracker (project=, prefer=, dry_run=, server=;
          every=SECONDS|off schedules it, scheduled=true lists schedules)
```

The names and parameters are LLM Station's `tracker` tool's, so a skill or a
model uses one vocabulary whichever store answers. Errors are returned as
`Error: …` strings, never raised.

`task create` first asks the installed context provider, if there is one
(`lua/context_hook.lua`, docs/agent-planning.md), what is already known about
the title, and appends the ids it cites to the description, whichever backend
stores the ticket. A provider that fails records an "unreachable" line and the
ticket is still created.

### Sync with a peer tracker

`import` copies a project once. `sync` keeps it in step afterwards with the
same project on another tracker: the MCP server named by
`/tracker backend mcp <server>` (or `server=` for one call), such as ai-grind's
devtools-mcp tracker. The native store stays the backend; sync reads the peer
through its `tracker_query` tables (tasks, criteria, deps, commits) and writes
through its `tracker_status`, `tracker_task`, `tracker_criteria`, `tracker_tag`,
`tracker_deps` and `tracker_commits` tools, never its database file.

The peer can also be LLM Station's tracker over the ZMQ link: `peer=station`,
or the station backend selected (`/tracker backend station`) and no `server=`.
Station prints markdown lists rather than tables and its list views leave
fields out, so sync reads `query view=tree` for every key, status and parent,
then `task get` and `criteria list` per ticket for the rest, and writes through
the same `tracker` tool with the same nouns. Station prints no creation time,
so a key made on both sides between syncs is not split against it: it goes
through the first-sync rule and its differing fields are conflicts. A link that
is down is an error, never an empty peer.

```
tracker sync project=AIG [dry_run=true] [prefer=native|peer] [peer=station|mcp]
boggart tracker sync project=AIG
tracker sync project=AIG every=600 [prefer=] [server=] [peer=]    (every=off stops it)
tracker sync scheduled=true
```

- **What moves:** status, title, priority, description, parent (a move);
  acceptance criteria (matched by text within a ticket) and their pass/fail
  results; tags; dependencies; commit links; sibling order; tickets made on
  either side; deletions. Not comments: none of the trackers stores any.
- **Sibling order** (`task move before=`) is merged per parent, over the
  children that parent has on both sides, against the last agreed order.
  Reordered on one side: the other side is moved to match with `before=`
  moves (only the tickets out of place move). Reordered on both sides
  differently: a conflict, as for a field. A ticket made or moved in on one
  side since the last sync keeps the place that side gave it, so new tickets
  from both sides sit where each was put. The first sync of a parent whose
  orders differ has nothing to go on and reports a conflict until `prefer=`.
- **Tags and dependencies** are sets merged per element against the last
  agreed set: added on one side is added on the other, removed on one side is
  removed on the other. They never conflict. A dependency the other side
  refuses (a cycle) is reported and retried.
- **Commit links** only accumulate (neither tracker unlinks), so each side gets
  the other's. Hashes match by prefix, since the peer may print them short.
- **Deletions.** A ticket or criterion gone from one side that both had agreed
  on is deleted on the other side, unless that side changed it since (the edit
  wins and it is reported) or, for a ticket, it still has children here. A
  ticket deleted here is cancelled on the peer, which has no delete, and is
  reported once.
- **The same key made on both sides** between syncs is two tickets, not one:
  an imported ticket keeps the peer's creation time to the second, so a pair
  with no agreed base whose creation times differ is told apart. The native
  one moves to a key neither side has handed out (reported as re-keyed) and is
  then created on the peer like any new ticket. A peer that does not print
  creation times leaves such a pair as a conflict.
- **Automatic sync.** `every=SECONDS` (at least 30) saves a schedule for the
  project and puts it on the trigger clock (lua/triggers.lua), which runs in
  `boggart serve`; the serve re-arms saved schedules at start. Setting a
  schedule is gated like a sync, since it consents to the writes each run
  makes; the runs do not ask again. Each run is a background actor and emits
  `tracker:synced` with its summary line; `scheduled=true` lists schedules and
  the last run in this process.
- **Three-way merge.** `trk_sync_base` keeps, per peer, the value both sides
  last agreed on. Changed on one side: copied to the other. Changed on both to
  the same value: agreement. Changed on both differently: a **conflict**,
  reported and left alone on both sides (every run reports it again) until
  `prefer=native` or `prefer=peer` picks a side. A ticket's first sync has no
  base, so unequal values are conflicts.
- **Refusals** are reported and retried: a close the native strict gate
  refuses, a status the peer lacks (`in_review` on ai-grind). A result copied
  from the peer is stamped `source=peer` and does not satisfy a strict close.
- **New tickets** keep their key on both sides. One made on the peer is
  created here and native keys continue after it. One made here is created on
  the peer only when the peer's next key is the same; otherwise sync says so
  and leaves it, since the key would name two tickets.
- Writes land on the other side before the base moves, so a sync cut off half
  way is finished by the next run. `dry_run=true` writes nothing; any other
  sync is a remote write and asks in smart mode like the mcp backend's writes.

### File claims

`claim` says who is changing which files for which ticket:

```
boggart tracker claim add key=BOG-12 paths=src/parser.c,src/parser.h holder=ana lease=7200
boggart tracker claim list key=BOG-12        (or query view=claims key=BOG-12)
boggart tracker claim release key=BOG-12 [paths=src/parser.h]
```

A ticket claim is a row in the shared claims table (lua/claims.lua,
docs/workspace.md §1), so it is advisory exactly as an agent's edit claim is:
another agent's `edit`/`write` on a claimed path is told "held for write by ana
for BOG-12" and warns or refuses by `BOGGART_CLAIMS`. It belongs to its holder
name (default: the calling agent), not to the process that made it, so a CLI
call can make one. `add` is all or nothing: a path someone else holds refuses
the batch. A claim lives until its `lease` (seconds, default 4 hours) runs out,
it is released, or the ticket moves to done or cancelled. Claims are about this
machine's files, so the noun always answers from the local store, whichever
backend holds the tickets.

## Backends

```
/tracker backend native          boggart.db (trk_* tables) — the default
/tracker backend station         LLM Station's tracker, over the ZMQ link
/tracker backend mcp <server>    a tracker another MCP server serves
```

With `station`, a call is passed through unchanged. If the link is down the
call is an **error**, never a quiet write to the native store: they are
separate stores, and a ticket filed in the wrong one is lost to whoever looks
in the right one. `backend=` on a single call overrides the setting.

With `mcp`, the server is any configured MCP server (see `/mcp`) that offers
the `tracker_<noun>` tool family — `tracker_project`, `tracker_task`,
`tracker_status`, `tracker_criteria`, `tracker_tag`, `tracker_commits`,
`tracker_deps`, `tracker_issue`, `tracker_query` — each taking `action` and the
same flat parameters as this tool. A call on noun N goes to `tracker_N`
(`status` and `query` without an action; breakdown titles as a list). The
server name is kept in `config.tracker.mcp_server`, so switching to native and
back keeps it. A server that is down is an error, as with station.

That store is shared with whoever else uses it, so in smart mode a call that
changes it (anything but `query`, `get` and `list`-style reads) asks first,
like any other outside write, and a headless run whose policy denies asks is
refused before the server sees the call. Writes to the native store are
boggart's own working record and still run unasked, but for `issue`: `create`,
`sync` and `close` act on GitHub, so they ask whichever store has the ticket.
`issue link` only reads the issue it links to.

The ask names the account: the MCP server and how it is signed in to, or the
login `gh` uses for the repository's host. A call approved for one is refused if
it would go out as another by the time it runs ([approvals.md](approvals.md)).
What LLM Station signs in with is its own, and is not shown.

## Reading tickets

Readability over decoration. Status is a glyph *and* a place or a word, never
colour alone: `○` open, `◐` in progress, `⊘` blocked, `◑` in review, `✓` done,
`×` cancelled. Keys lead every row; long titles wrap under themselves; no line
is ever wider than the terminal (a test checks 40, 60 and 100 columns).

```
/tracker                 projects, with open/done counts
/tracker BRAIN           what's next: in progress, in review, ready,
                         blocked (and what each waits on), waiting on subtasks
/tracker BRAIN done      finished, most recent first
/tracker BRAIN tree      the hierarchy
/tracker BRAIN-35 [full] one ticket: header, description (trimmed unless
                         `full`), acceptance, waits on, blocks, tags,
                         commits, subtasks
```

The studio's tracker tab draws the same models: the "what's next" list or a
board (a column per status; blocked cards still say what they wait on), with
the selected ticket's card beside either. `j`/`k` or the wheel move, `b`
toggles the board, `p` picks a project, `r` refreshes; everything is clickable,
including the keys under *Waits on* and *Blocks*. `ninja ui-tracker` renders it
to screenshots.

Under the `mcp` backend these screens, in the terminal and the studio, draw
the server's tickets (lua/tracker_source.lua): the rows come from its
`tracker_query` tables (tasks, deps, rollup), its project list and its
criteria lines, and are cached for 15 seconds. `/tracker refresh` (or `r`, or
the tab's Refresh button) re-reads at once. The views only read; changes go
through the `tracker` tool, which asks first. Tickets carry no close time
there, so *done* lists the newest keys first. A serve's read-only
`GET /tracker/projects`, `/tracker/tasks` and `/tracker/tasks/:key`
(docs/serve-threads-api.md) read the same server, so the cTUI pane and other
clients see the tickets the agent works on.

## Importing from ai-grind

```
/tracker import [~/.devtools-mcp/tracker.db]
```

One transaction, read-only on the source. Keys, uids and each project's next
key are kept, so `PROJ-123` means the same ticket in both. A project that
already exists is **skipped, not merged**: the stores are independent
afterwards.

## GitHub

Through the `gh` CLI, which already handles login (keychain locally,
`GH_TOKEN` in CI), Enterprise hosts and token scopes. boggart stores only the
link.

```
tracker issue create key=BOG-7 [repo=owner/name]   title "[BOG-7] …", body =
                                                   description + criteria
                                                   checklist + back-reference;
                                                   labels from tags that exist
tracker issue link   key=BOG-7 number=12           an issue (or PR) you already have
tracker issue sync   key=BOG-7 | project=BOG       refresh, and report drift:
                                                   closed on GitHub but open
                                                   here, or the other way round
tracker issue close  key=BOG-7 [message=…]         close with a comment
```

`repo` defaults to the checkout's (`gh repo view`). A merged pull request
counts as closed.

## CI: the tracker in the repository

A CI runner has no `~/.boggart`, so the tracker for a repository lives in it,
as `.boggart/tracker.jsonl`:

- one JSON object per line, keys sorted, records in a fixed order;
- references by key and uid — never database ids;
- no volatile fields (last-run and last-synced times), so re-running a job
  with the same results changes nothing, and a real change is a one-line diff.

`import-file` replaces exactly the projects the file contains, in one
transaction; `export-file` writes atomically. `export → import → export` is
byte-identical (tested).

```
boggart tracker export-file [path] [project=K,…]   default .boggart/tracker.jsonl
boggart tracker import-file [path]
boggart tracker record-junit results.xml [project=K,…]     source=ci
boggart tracker prove KEY [root=DIR] [profile=P] [criterion=N]   source=runner
boggart tracker commits scan repo=. close_keywords=true
boggart tracker <noun> <action> key=value …        any tool call
boggart tracker BRAIN | BRAIN-35                   the same text /tracker prints
```

Exit status is 1 whenever the answer is an error, so a step fails when the
tracker says no. No first-run banner is printed for this subcommand.

`record-junit` fills acceptance results from JUnit XML — what most test
runners emit, including `ctest --output-junit`. A criterion's `test_ref`
matches a testcase by `name`, `classname::name` or `path::name`; any failing
match fails it; skipped cases are ignored.

`prove` runs a ticket's criteria (or one, `criterion=N`) through the project's
`boggart.tests.lua` under `root` (default `.`, see docs/testrun.md) and records
what the verdict shows, as `runner` with the verdict's digest. When every
`test_ref` is written `<suite>::<test>` and names a declared suite, only those
suites run, each cut to the tests its refs name where the adapter can filter
(`ctest -R`, `pytest -k`, `go test -run`, `nextest -E`; a suite that already
selects its own tests, and the other adapters, run whole); otherwise the whole
plan does. A failed or errored matching test
fails the criterion. A pass needs a passing match in a suite the verdict
believed (pass or fail); a ref that matches no collected test, matches only
skips, or sits in a suite judged inconclusive or infra is **inconclusive** and
nothing is recorded. Exit 0 when every criterion passed, 1 on a failure, 2 when
any is inconclusive. The run's `merged.junit.xml` also reads back through
`record-junit`.

`close_keywords=true` makes `commits scan` treat GitHub's closing keywords
(`fix`/`fixes`/`fixed`, `close…`, `resolve…`, then a key) as a move to `done`
— still through the close gate, so a strict project with failing criteria
stays open and the scan says why.

### A GitHub Actions workflow

Not installed by default (a file under `.github/workflows/` runs on the next
push); copy it in when you want it:

```yaml
# .github/workflows/tracker.yml
name: tracker
on:
  push:
    branches: [main]
permissions:
  contents: write        # push the updated tracker file
  issues: write          # issue sync/close
jobs:
  tracker:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 200 }
      - name: Build
        run: cmake -S . -B build -G Ninja && cmake --build build --target boggart
      - name: Test
        run: cd build && ctest --output-junit ../junit.xml || true
      - name: Update the tracker
        env: { GH_TOKEN: "${{ github.token }}" }
        run: |
          ./boggart tracker import-file
          ./boggart tracker record-junit junit.xml
          ./boggart tracker commits scan repo=. close_keywords=true
          ./boggart tracker issue sync project=BOG || true
          ./boggart tracker export-file
      - name: Commit the tracker if it changed
        run: |
          git diff --quiet .boggart/tracker.jsonl && exit 0
          git config user.name  "boggart-tracker"
          git config user.email "tracker@users.noreply.github.com"
          git commit -am "tracker: sync from ${GITHUB_SHA::7}" && git push
```

## Not done yet

- `prove` narrows pytest and nextest by test function name (`-k`,
  `test(~name)`), which can run a few same-named tests besides the one a ref
  names; tap, vitest, jest, busted, cargo and exit suites run whole.

- Sync with a Station peer reads two calls per ticket (Station's list views
  carry too few fields), and cannot split a same-key pair (no creation time).
  When a sync moves tickets under a new parent on the peer, it reads the peer
  once more to see where they landed before merging the order. Automatic sync
  runs only in `boggart serve`, where the trigger clock ticks.
- The studio tab shows the native store under the station backend, and says
  so rather than drawing station's. (Under the mcp backend it draws the
  server's tickets, read-only, with a Refresh button.)
