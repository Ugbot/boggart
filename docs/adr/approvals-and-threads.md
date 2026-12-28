# ADR: one approval core, and one meaning of "thread"

## Status

Proposed, 2026-12-28. It records a design that is already in the code; the
decision waits for the owner's sign-off.

## Context

Several features need a person's yes: an interactive prompt, a serve job
parked in an inbox, a Fleet agent's own ask, a chat bridge. Each could easily
have grown its own list, its own answer format and its own route, and a
decision's reason would be lost on the way. "Thread" had the same trouble. It
named a row in the thread store, an actor in a swarm and an agent in the Fleet.

## Decision

### One approval core

- `lua/perm.lua` decides whether a call is gated and holds the ask's record.
  No other module gates a call.
- Whoever answers, without being the turn's own prompt, is a provider:
  `perm.add_provider(name, {on_ask = ...})`. An answer is
  `{decision, reason, actor}`, and a refusal's reason reaches the model in the
  tool result. Explicit hooks win over providers, and providers over the
  headless policy.
- `GET /approvals` and `POST /approvals/:id` ([approvals.md](../approvals.md))
  are the inbox for every ask, whatever raised it. The per-thread routes
  (`/threads/:id/approvals`) answer the same records, narrowed to a thread.
- An ask parked by a serve is stored before it is announced, so it survives a
  restart.
- `/waitpoints` ([durability.md](../durability.md)) is for work that waits on
  something that is not an approval: CI, a review, a timer, an outside system.
  It never lists `kind=approval`, and refuses to answer one.

### One thread

The thread store's id (`t_...`) is the only thread id. Anything else is named
by the word in this table.

| word | what it is | id | where |
|---|---|---|---|
| thread | a conversation with a directory (usually its own worktree and branch), turns, approvals and a pull request | `t_...` | `lua/threadstore.lua`, `/threads` |
| session | a stored transcript; a thread has one once its first turn has run, and a plain chat is a session with no thread | a number | `lua/store.lua`, `/sessions` |
| agent | something that runs turns: a model, tools and a prompt; the main one or one it spawned | `agent_id` | `lua/thread.lua` |
| actor | an agent seen as a scheduled coroutine with a mailbox, in the swarm's runtime | the agent's `agent_id` | `lua/thread.lua`, [actors-and-bus.md](../actors-and-bus.md) |
| `agent_id` | the handle of a live agent, or of a Fleet row. It names something that runs, not a conversation, and is never accepted where a thread id is expected | itself | `lua/fleet.lua`, `/approvals` items |

`lua/thread.lua` keeps its name: renaming a module that extensions load would
break them for the sake of a word.

## Alternatives considered

- **An approval route per feature.** Each would be simpler alone. A person
  would have to know which feature stopped before finding the ask.
- **Approvals as ordinary waitpoints, answered through `/waitpoints`.** One
  table fewer, but an approval replays a stored tool call and checks its hash,
  target and owner first. A generic resolve would skip that.

## Evidence

`tests/perm_providers.lua` (a provider's reason reaches the tool result),
`tests/approvals_inbox.lua` and `tests/waitpoint.lua`.
