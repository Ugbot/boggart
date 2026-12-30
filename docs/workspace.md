# Workspace — git for coders, the same safety without it

Agentic tools are built for coders: they assume a git repo, and their whole
safety story (undo, review, branch isolation) is git. boggart wants to serve both
domains (`comparisons.md` §4) — a coder in a repo *and* a non-coder in a folder of
contracts, spreadsheets and notes — so it needs those guarantees for **both**,
and the non-coder must never have to learn git to get them. **That is the massive
gap in other tools, and closing it is the point of this document.**

The move: treat what git gives a coder as four **capabilities**, not one tool,
and give each a git backend *and* a git-free backend behind one interface. A
non-coder gets versioned, undoable, collision-safe editing of ordinary files;
git is simply the backend that kicks in when there's a repo.

| Capability | git backend (a repo) | git-free backend (any folder) |
|---|---|---|
| **Isolation** — agents don't share a tree | a **worktree per agent** | a per-agent working copy (shadow dir) or a scoped subtree |
| **Checkpoint / undo** — turn it back | hidden-ref snapshot per turn | content-addressed snapshot of touched files in the store |
| **Review** — what changed | `git diff` vs the checkpoint | line diff of snapshot vs current |
| **Collision-avoidance** — two agents, one file | worktrees (physical) + claims | **claims** (the shared edit blackboard) |

Same tools regardless of backend: `checkpoint` / `restore` / `history` / `diff`
and `claim` / `release` / `claims`. A `workspace` capability detects the backend
(`.git` present → git; else → snapshots) and dispatches. The coder gets native
git semantics; the non-coder gets the same safety and never sees a commit.

---

## 1. Collision-avoidance — the shared edit blackboard (built)

`lua/claims.lua` ships now, with `tests/claims.lua` and `tests/claims_xproc.lua`.
It is the backend-agnostic piece, so it was built first: a registry of which
agent is editing which file, kept in the local store (`file_claims` in
`boggart.db`), so the coroutines of one swarm and every other boggart process on
the machine (bmux server agents, Studio, workers, the CLI) read the same claims.
Claims are also the lease part of the shared blackboard (`lua/bb.lua`,
`bb.claim(res, mode, ttl, intent)`), which adds versioned facts and work items;
see `docs/runtime-plan.md` §1.

- `claim(path, mode)` — `write` is exclusive, `read` is shared; a conflict
  returns the current holder so the agent picks other work instead of colliding.
- `release(path)` / `release_all(agent)` — the latter wired to
  `swarm:actor_stopped` so a dead agent never holds a file hostage.
- Paths are normalised so `./src/a` and `src/a` are the same claim.
- A claim records its owner process (pid, host, start token) and a lease
  (`BOGGART_CLAIMS_LEASE`, default 60 s) that the process renews on every tool
  call. A claim whose owner died (probed when it is on this machine, judged by
  `threadstore.same_machine` as a thread's owner is, so not in a container that
  only shares the machine id) or whose lease ran out is free; the next claim, list or holder query that meets it deletes it.
  The same agent name in two processes is two holders, and a refusal names the
  other process's pid. Claims take the store's write lock (`BEGIN IMMEDIATE`)
  before reading, so two processes cannot both take a free path.
- A *detached* claim (`claim(path, mode, agent, { detached = true, lease = s,
  ticket = KEY })`) outlives the process that made it and belongs to its holder
  name in any process; `tracker claim add` makes these, linked to a ticket
  (docs/tracker.md).
- Before the store is open (a bare `--eval` script) a private in-memory
  database stands in, and claims are process-local.

It is **advisory** — it coordinates, it does not physically lock. Physical
isolation is a worktree (§2). Claims cover what worktrees do not: agents
deliberately sharing one tree, and **non-git files, where there are no worktrees
to hand out** — which is exactly the non-coder case. This is the shared sibling
of the per-agent blackboard (`lua/blackboard.lua`): that one holds an agent's
private beliefs, this one holds the shared truth every agent reads.

The `edit`/`write` tools take the write claim themselves and warn on a foreign
holder (or refuse, with `BOGGART_CLAIMS=refuse`).

---

## 2. The git backend lives in C; the workflow is Lua

The split matters, and it is deliberate. **Git tooling is a C capability**
(`src/lgit.c`, the `git` global) — *not* Lua shelling out. Everything else
async in boggart is Lua "where the agent can rewrite it"; git is the exception,
because git *is the safety net* (checkpoints, undo), and a safety net the agent
can rewrite is not one. So the operations and their policy are fixed below that
line:

- `git.checkpoint`, `git.snapshot`, `git.restore`, `git.diff`, `git.diff_stat`,
  `git.worktree_add/remove/list`, `git.is_repo`, `git.current_branch`, and a
  `git.run` escape hatch. `git.snapshot(dir)` returns the working tree (tracked
  and untracked, minus ignored) as a tree sha and writes no ref; checkpoint is
  snapshot plus `commit-tree` and `update-ref`.
- The throwaway index lives in a private `mkdtemp` directory, is seeded from the
  checkout's own index (`git rev-parse --git-path index`, so linked worktrees
  work and the stat cache is reused) and is removed on every exit path.
  `tests/gitws.lua` runs all of this against a real repo and worktree.
- `git.diff(dir, ref?, paths?)` is a two-tree diff: `ref` (default HEAD; an
  unborn HEAD is the empty tree) against the same snapshot tree of the working
  tree. Untracked files show as new, a checkpoint that captured untracked
  files does not report them as deleted, and the user's index is never
  written. `git.diff_stat(dir, ref?, opts?)` gives the
  `--name-status` lines, or with `{numstat = true}` a table
  `{ files = { {path, added, removed, binary} }, added, removed }`. Refs that
  start with `-` are refused.
- Called from a scheduler actor, `git.run`, `snapshot`, `checkpoint`,
  `restore`, `diff` and `diff_stat` run on libuv's threadpool and the actor
  yields until git is done (`git.start`, `lua/work.lua`), so a slow git no
  longer stops the other agents, the TUI and the serve. The top level, a serve
  route handler and anything inside `work.atomic` still run git inline. The
  results and errors are the same either way (`tests/lgit_async.lua`).
- Policy in C: checkpoints only ever write hidden refs under `refs/boggart/`,
  never HEAD/branches/index; a checkpoint goes through a throwaway index so
  untracked files are captured (`git stash create` drops them, §4); worktrees are
  ours to add and remove.
- `lua/threadstore.lua` `create_worktree{repo, title?, base?, branch?, path?}`
  makes a **managed thread**: a worktree (default
  `$BOGGART_HOME/worktrees/<repo>-<hash8>/<id>`) on a new branch
  `boggart/<slug>-<shortid>`, a `threads` row (managed, draft), a turn-0
  checkpoint at `refs/boggart/<id>/turn-0` and a root of the current project,
  all or nothing: a failure once the worktree exists removes the worktree, the
  branch, the ref and the row. A base that does not resolve is refused before
  anything is made, and a dirty source checkout is a warning (its changes are
  not carried). The `worktree` tool's `op=add` goes through it unless
  `detach=true`; `op=remove` marks the thread removed and drops the root.
- Checkout modes (BSWARM-89, `ship.worktree_open`), options of
  `create_worktree` and of `POST /threads`; the row's `meta.checkout` records
  what happened:
  - `cow = true` clones the source checkout copy-on-write (`sys.clonefile`,
    APFS `clonefile(2)`, one call per top-level entry) into a `--no-checkout`
    worktree, then makes it exactly the base commit: tracked files the source
    changed or deleted are restored from the index (only those are written),
    untracked files removed. Ignored files (build outputs, dependency folders)
    stay, which is the point. Cloned submodule checkouts are dropped (they
    would point at the source's `.git/modules`). Where cloning is unsupported
    (not macOS, not APFS, another volume) it is a normal checkout and
    `meta.checkout.fallback` says why. Reflink copies on Linux are not
    implemented.
  - `sparse = {dirs}` is a cone-mode sparse checkout of those directories;
    the setting lives in the worktree's own config, so the source checkout
    is untouched. Checkpoints and restores respect the cone: absent files are
    not deletions. Not combined with `cow`.
  - `submodules = true` runs `git submodule update --init --recursive` in the
    new worktree (off the loop with the network deadline when opened from an
    actor).
- Paths have one identity: repo, cwd and project roots are stored canonical
  (`project.canon`: absolute, symlinks resolved, a missing tail kept as
  written) and compared that way, so a worktree made as `/tmp/x` is removed as
  `/private/tmp/x`, or through any symlink, and the bookkeeping still matches.
- Implemented with **`uv_spawn`** (libuv is already linked — no new dependency,
  keeps the single tiny binary) running the system `git`, synchronously on a
  private short-lived loop, rather than vendoring **libgit2** (a heavy dep that
  would break that binary). `git` must be on PATH, which any worktree workflow
  already assumes.

Above that line, in Lua:

- **Model-facing tools** (`lua/gittools.lua`): `checkpoint`, `restore`,
  `git_diff`, `history`, `worktree` — thin wrappers so the model, which calls tools not C
  functions, can use the capability. Thin on purpose: the policy is in C.
- **`skills/git_worktree.lua`** — the *workflow*: the coordinator↦child pattern
  (a worktree per child; work isolated; always remove on completion or failure so
  an agent cannot leak worktrees) and the checkpoint-before-risk discipline.
  Run as a unit, it notes the worktrees there were at the start and names in
  its result each one its run added and left, on a branch or detached. The
  skill gates exactly the tools above plus the claim/release tools.

Worktrees and claims compose: worktrees remove collisions *physically* for code;
claims coordinate the cases that remain (a shared tree, or non-git files).

---

## 3. Checkpoint / undo — the same guarantee, two backends

Every turn ends with a checkpoint so any change is reversible — the idea worth
borrowing from t3code, generalised so it does not require git.

- **git backend (implemented in C, §2).** `git.checkpoint` snapshots the working
  tree to a **hidden ref** (`refs/boggart/checkpoints/<label>`) without touching
  HEAD, the branch, the index or the working tree — through a **temp index**
  (`GIT_INDEX_FILE` + `git add -A` + `write-tree` + `commit-tree`) so untracked
  files are captured, which `git stash create` would drop. Store the sha per turn
  in the session/journal. `git.diff` diffs against it. Hidden refs keep
  `git branch` and the user's history clean.
- `git.restore(dir, ref)` puts the whole working tree back to exactly what the
  checkpoint holds: changed and deleted files are written, files added since
  are removed with the directories that empties, and ignored files, the index,
  HEAD and the branch are left alone. The tree as it was is saved first on
  `refs/boggart/checkpoints/pre-restore-<time>`, a file ignored since the
  checkpoint and about to be overwritten included (also one standing where the
  checkpoint has a directory), so a restore can be undone by restoring that
  ref. It returns `{removed, written, safety}`; the counts are of files, and a
  repository or worktree nested inside is neither touched nor counted. A bad ref, or
  a directory holding ignored files where the checkpoint has a file, is refused
  with nothing changed. The `restore` and `git_diff` tools take a checkpoint's
  label too, in either backend; it wins over a branch of the same name.
- **git-free backend (built, `lua/snapshot.lua`).** For a folder with no repo,
  a checkpoint is a manifest of `path → content-hash` (plus size, mtime and
  mode) for every file under the root, with the contents content-addressed
  under `<data>/snapshots/<root-hash>/objects/` and the refs, named as in git
  (`refs/boggart/checkpoints/<label>`, `refs/boggart/sessions/<sid>/turn-<n>`),
  as files beside them. The whole tree rather than only the files a turn
  touched, because a shell command changes files the journal never sees; it
  stays cheap because a file whose size and mtime match the previous snapshot
  is not re-read (unless its mtime is not older than that snapshot, so a
  same-second edit is still caught) and identical contents are stored once.
  `restore` rewrites changed and deleted files, removes files made since and
  resets modes, after checkpointing the tree it replaces
  (`refs/boggart/checkpoints/pre-restore-<time>`, with `-2`, `-3` for more in
  the same second); `diff` is a line diff of the
  snapshot against the tree. Symlinks are never followed; `.git`, `.hg`,
  `.svn`, `node_modules` and a data directory inside the root are skipped;
  files over 16 MB are left out and left alone; a tree of more than 20,000
  files or 512 MB is refused rather than half-snapshotted; the home directory
  and `/` are refused outright.

Both surface as the same `checkpoint`/`restore`/`history`/`git_diff` tools,
and the per-turn checkpoint uses whichever the root has. The backend is chosen
by capability detection (`snapshot.backend`): git when the `git` capability is
there and the root is a work tree, the file store otherwise; `boggart doctor`
prints the one in use under "workspace". The non-coder types "undo the last
change" or "what changed since this morning" and never learns that one backend
is git and the other is a blob store.

---

## 4. Verified plumbing

Run against a throwaway repo, so the gold skill rests on real commands:

- **Non-destructive checkpoint**: `git stash create` captures the dirty tree to a
  commit object; `git update-ref refs/boggart/ckpt/<id> <sha>` stores it. HEAD,
  the branch, the index and the working tree are all untouched, and the ref does
  **not** appear in `git branch -a`.
- **Restore**: `git restore --source=<sha> --worktree --staged -- .` returns the
  tree to the checkpoint (including re-adding a file deleted since).
- **Diff**: `git diff <sha>` / `--stat` against the checkpoint.
- **Worktree**: `git worktree add/list/remove` create and tear down an isolated
  checkout cleanly.
- **Caveat**: `git stash create` captures tracked + staged changes but **not
  purely-untracked files**. To checkpoint a brand-new file, snapshot through a
  temp index (`GIT_INDEX_FILE=<tmp> git add -A && git write-tree && git
  commit-tree`) instead — `gold.git.checkpoint` should do this so "undo" never
  silently drops a newly-created file.

---

## 5. The non-coder experience (why this matters)

Concretely, a non-coder points boggart at `~/Contracts/` and says "tidy up the Q3
agreements." With this layer and *no git, no repo, no commits*:

- every turn is checkpointed, so "undo that" and "put the pricing table back how
  it was" just work;
- "what did you change?" is a plain diff;
- if two agents run (one normalising formatting, one fixing figures), the **claims
  blackboard** stops them both writing `invoice-Q3.xlsx` at once;
- nothing above required the user to know what a branch, a commit, or a worktree
  is.

That is the capability parity: the safety a coder takes for granted, delivered to
someone who has never opened a terminal — which is the part other agentic tools,
being git-first, simply do not offer.

---

## Running the loop today

What a session does with no setup, in a repo or a plain folder:

1. **Every turn is checkpointed.** At each top-level `turn:end` the tree is
   saved to `refs/boggart/sessions/<sid>/turn-<n>` (git) or the snapshot store
   (no repo). Set `BOGGART_AUTO_CHECKPOINT=0` to turn it off.
2. **Edits take a claim.** `write`, `edit`, `multi_edit` and `apply_patch`
   claim the file for the calling agent; a file another agent holds gets a
   note (`warn`) or is refused (`BOGGART_CLAIMS=refuse`). The `claim`,
   `release` and `claims` tools do the same by hand.
3. **Review and undo.** `history` lists the checkpoints (filter by `path` or
   `session`), `git_diff` shows what changed since one, `restore` puts the
   tree back after checkpointing the tree it replaces.
4. **Isolate when it matters.** `checkpoint` names a point before a risky
   step; `worktree` (and the `git_worktree` skill) gives a child agent its own
   checkout in a repo.

`boggart doctor` prints the backend in use under "workspace".

---

## 6. Status and phasing

- **Built:** the **`git` C capability** (`src/lgit.c`, via `uv_spawn`; compiles
  clean, wired into both front ends and the parity fingerprint); the model-facing
  **git tools** (`lua/gittools.lua`) and the **`git_worktree` skill**
  (`lua/skills/`); the **claims** shared edit blackboard (`lua/claims.lua` +
  `tests/claims.lua`). Git checkpoint/worktree plumbing verified against a real
  repo (§4); the tool wrappers tested with a stubbed capability. The C module and
  in-binary suites need the CLI to build to run end-to-end (no libcurl-dev here).
- **Built since:** auto-claim on `write`/`edit`/`multi_edit`/`apply_patch`
  (`claim_note` in `lua/tools.lua`): the edit takes the caller's write claim,
  and when another agent holds the file it either lands with a note (`warn`,
  the default) or is refused untouched (`refuse`, set with
  `BOGGART_CLAIMS=refuse` or `claims.MODE`). `release_all` runs when an actor
  stops (`lua/sched.lua`). A plain REPL or headless session checkpoints the
  tree at every top-level `turn:end` to
  `refs/boggart/sessions/<sid>/turn-<n>` (`lua/gittools.lua`; a no-op turn
  reuses the previous commit, the newest 200 are kept, and
  `BOGGART_AUTO_CHECKPOINT=0` turns it off); thread turns under serve keep
  their own checkpoints (`lua/threadops.lua`). The `history` tool lists every
  checkpoint under `refs/boggart/` newest first, with the files each changed
  since the previous one in its series, filtered by `path` or `session`.
- **Built since (git-free backend, BPROJ-26):** the snapshot store
  (`lua/snapshot.lua`, §3) behind the same tools and the per-turn checkpoint,
  picked by capability detection; doctor reports it. Not yet: collecting
  objects no ref reaches (pruned turns leave their blobs in the store).
- **Studio (BSTUD-81/82/85):** the Threads view (`studio/data/core/threadsview.lua`)
  lists a joined serve's threads (also in the sidebar), reviews a thread's diff
  with comment, discard, commit, push and PR, and shows the per-turn checkpoint
  timeline with a turn's diff and Restore. It calls the same `/threads` routes
  as the bmux cTUI (`lua/bmux/threadclient.lua`).
  Pop out (`threads:pop-out`, BSTUD-100) opens the shown thread in a second
  OS window that holds that one thread's view, live on the same store; the
  main view shows Bring back in its place, and closing the window puts the
  thread back in the main view. The window draws through the main window's
  renderer and is presented by a CPU readback (`studio/src/renderer.h`,
  `studio/data/core/popout.lua`). The next thread window opens where the
  last one was closed (or the app quit), at its size; the place is kept in
  the store under `studio.popout.thread`, and one that is no longer on any
  display (a monitor since unplugged) is dropped for the default. Not yet: a
  pop-out has no command line of its own, so Prompt, Comment and the other
  text entries still open in the main window.
- **Later:** a live view of the claims blackboard during a swarm run
  (`draw_panel`).
