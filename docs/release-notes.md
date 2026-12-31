# Release notes

Newest first. How to upgrade and go back: [install.md](install.md). What a
fresh install does and does not do: [first-run.md](first-run.md).

## Unreleased

- **Threads.** A conversation with its own worktree and branch, a checkpoint
  after every turn, revert of files and conversation together, and commit, push
  and pull request from any client ([threads.md](threads.md)).
- **One approval inbox** for every client, which survives a restart
  ([approvals.md](approvals.md)).
- **Web Push**, off until a browser subscribes: a notification that something
  waits for an answer, with the page closed ([web-push.md](web-push.md)).
- **A browser pane in Studio**: the page an agent works on, to look at and use
  yourself ([browser.md](browser.md#in-studio)).
- **Learned workflows.** Repeated tasks can be mined into Lua, evaluated,
  promoted and rolled back. Nothing is promoted without passing its gates
  ([learning-promotion.md](learning-promotion.md)).
- **`boggart review` and `boggart build`**, by hand or in CI
  ([review.md](review.md), [build.md](build.md)).
- **`boggart test`**: one verdict from the project's own test suites
  ([testrun.md](testrun.md)).
- **An OS jail** for commands on macOS and Linux ([sandbox.md](sandbox.md)).

Changed: `BOGGART_BACKGROUND` is only the terminal's background now, `light` or
`dark`. To run at low OS priority set `BOGGART_LOW_PRIORITY=1`, or pass
`--background` as before.

Upgrading: the store is copied to `$BOGGART_HOME/snapshots` and then migrated
on the first start. Sessions, memory and skills carry over. Going back needs
that copy: `boggart store snapshots`, then `boggart store restore NAME`.
