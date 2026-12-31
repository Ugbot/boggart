# Remote and team support

Boggart works alone on one machine, and it works in a team: several people
and their agents, each on their own machine, sharing skills, roles, secrets
and work. Nothing here is needed to use Boggart locally. Client connection
code and the documentation for supported integrations are part of this
repository; [control surfaces](control-surfaces.md) is the API.

This page covers: who did something ([principals](#principals)), which teams
they are in and what that lets them see ([teams](#teams)), passing work from
one to another ([handoffs](#handoffs)), and [the hub](#the-hub), a serve that
carries all of it between machines over HTTP. Team artifacts and the
`.boggart/team/` folder that carries them through git are in
[moot](moot.md).

## What is built

| piece | where | test | ticket |
|---|---|---|---|
| principals, surface bindings, sponsorship | `lua/principals.lua` | `tests/principals.lua` | BTEAM-7 done |
| attribution columns, agent commit authorship | `lua/principals.lua`, `lua/ship.lua`, `lua/trailers.lua` | `tests/principals.lua` | BTEAM-8 built, BTEAM-10 done (see [attribution](#attribution)) |
| suspend, expiry, an agent's keys | `lua/principals.lua`, `lua/principalcli.lua` | `tests/principal_standing.lua` | BBONE-150 (see [suspend and expiry](#suspend-and-expiry)) |
| provider accounts | `lua/provideraccounts.lua`, `src/lauth.c` | `tests/provider_accounts.lua` | BBONE-150 (see [provider accounts](#provider-accounts)) |
| the moot artifact and its file/git binding | `lua/moot.lua`, [moot.md](moot.md) | `tests/moot.lua` | BTEAM-9, BTEAM-17 done |
| signed moot versions, checked at read and on push | `lua/moot.lua`, [moot.md](moot.md#signatures) | `tests/moot.lua` | BTEAM-78 |
| teams and the access rule | `lua/access.lua` | `tests/access.lua`, `tests/mcp_teams.lua` | BTEAM-70 done, BTEAM-72 done |
| roles as bundles, `--role`, `/role` | `lua/roles.lua`, [roles.md](roles.md) | `tests/roles.lua`, `tests/roles_bundles.lua` | BTEAM-69 done |
| portable export (SKILL.md, AGENTS.md, .mcp.json) | `lua/portable.lua` | `tests/export_round_trip.lua` | BTEAM-71 done |
| team secrets, sealed per member on sync | `lua/teamsecrets.lua`, `src/lauth.c` | `tests/team_secrets.lua`, `tests/teamhub.lua` | BTEAM-75 done |
| handoffs, and handoffs between machines | `lua/handoff.lua` | `tests/handoff.lua`, `tests/team_handoffs.lua` | BTEAM-20 done, BTEAM-78 |
| the hub: `/team` routes, invitations, watermark sync | `lua/teamhub.lua` | `tests/teamhub.lua`, `tests/teamhub_drill.lua` | BTEAM-22 done |
| a hub upgraded, rolled back and restored | [running a hub](#running-a-hub-upgrading-going-back-restoring) | `tests/team_rollout_drill.lua` | done |
| a role and its skills shared with one team, seen by its members only | the [team quickstart](#team-quickstart-a-shared-role) | `tests/team_roles_drill.lua` | BTEAM-77 done, on two machines on 2026-12-30 |
| two people, each with a serve of their own: who may answer an ask, the hub gone and back, a key taken away | [two people at work](#two-people-at-work) | `tests/team_roles_drill.lua` | done, on two machines on 2026-12-30 |
| a skill from the hub: pinned while a run uses it, its source readable, a changed one refused | [versions of a shared skill](#versions-of-a-shared-skill) | `tests/team_skill_pin.lua` | done |
| a swarm with no hub and no daemon | [without a hub](#without-a-hub) | `tests/swarm_alone.lua` | done |
| session shares and followers | `lua/teamhub.lua` | `tests/teamhub.lua` | BTEAM-31 done |
| a share read along with, live, in bmux and Studio | `lua/teamhub.lua`, `lua/readalong.lua` | `tests/team_readalong.lua`, `tests/bmux_ctui_follow.lua`, `tests/studio_readalong.lua` | BTEAM-32 done |
| signed skill packs | `lua/skillpack.lua`, `lua/packcli.lua` | `tests/skillpack.lua` | BTEAM-18 done |
| pack trust tiers, blessings | `lua/packtrust.lua`, [extensions.md](extensions.md#trust-what-a-pack-may-do) | `tests/packtrust.lua` | BTEAM-19 |
| domain-packs shared through moot | `lua/domainpack.lua`, [moot.md](moot.md#domain-packs) | `tests/domainpack_share.lua` | BCALL-4 |
| expired working memories summarised on a serve's timer | `lua/consolidate.lua`, [memory.md](memory.md#consolidation) | `tests/memory_consolidate.lua` | BTEAM-29 done |
| memories shared with a team, over git or a hub | `lua/memory.lua`, [memory.md](memory.md#shared-memories) | `tests/team_memory.lua` | BTEAM-30 done |
| recall scoring by tier, recency and importance, and by meaning where an embedding source is set | `lua/recall.lua`, `lua/embedsource.lua`, [memory.md](memory.md) | `tests/recall_scoring.lua`, `tests/embedsource.lua` | BTEAM-28 done |
| Slack, Telegram, DingTalk | `lua/chatsurface.lua` and one module each, [slack.md](slack.md), [telegram.md](telegram.md), [dingtalk.md](dingtalk.md) | `tests/slack.lua`, `tests/telegram.lua`, `tests/dingtalk.lua` | BTEAM-33, BTEAM-85 done, against stand-ins |
| `boggart review <pr>` | `lua/prreview.lua`, [review.md](review.md) | `tests/review_cmd.lua` | BTEAM-13 in progress |
| `boggart build <issue>` | `lua/build.lua`, [build.md](build.md) | `tests/build_cmd.lua`, `tests/build_workers.lua` | BTEAM-14 in progress |
| the CI home: review and build as ephemeral jobs | `examples/ci/boggart.yml`, [review.md](review.md#in-ci) | `tests/ci_home.lua` | BTEAM-15 done |
| webhook signatures on `/hooks` | `lua/control.lua` (`hook_signature_ok`) | `tests/control.lua` | BTEAM-12 done |
| GitHub credentials | `lua/githubauth.lua` | `tests/github_auth.lua` | BTEAM-55 done |
| `boggart connect` | `lua/connect.lua` | `tests/connect.lua` | BTEAM-21 done |

Still open, each with its own ticket:

- **GitHub client and the daemon home**: a native `lua/github.lua` (BTEAM-11)
  and the daemon home (BTEAM-16).
- **Sync and the hub**: the station sync-engine port (BTEAM-23), the hosted
  hub on Postgres (BTEAM-26), and team folders beyond one repository
  (BTEAM-73).

## Principals

A principal is whoever acts through Boggart: a person (`human:<name>`) or an
agent (`agent:<name>`). The kind is part of the id, so an id in a column, a
log or a commit trailer says which it is. They live in the store
(`lua/principals.lua`, tables `principals`, `surface_bindings`,
`sponsorships`).

- **The local principal** is `BOGGART_PRINCIPAL`, else the setting
  `config.principal` (kv; joining a hub sets it when nothing else has), else
  the OS user. It is recorded on first use, and
  the OS account is bound to it on the `local` surface.
- **Surface bindings** map an identity a surface knows to a principal: a serve
  token (`token`, by token id), a Fleet agent (`agent`, by agent id), an
  account on a forge or chat. One identity names one principal; rebinding
  moves it. `principals.bind(surface, id, principal)` and
  `principals.resolve(surface, id)`.
- **Sponsorship**: every agent principal has at most one human who answers
  for it. A named swarm agent (`spec.agent`) becomes `agent:<name>`, sponsored
  by the human behind the session that started it.

### Attribution

`sessions`, `memory` and `records` carry a `principal` column:

| row | principal |
|---|---|
| session | who started it; a named agent's session is the agent; an unnamed child works as its parent |
| memory | the last principal to write it |
| record | the producing agent session's principal, so a permission decision (`kind = decision`) names who it was for |

The journal has no column: its sender is the `from_id` session, and
`store.journal_list` / `journal_for` return that session's principal. A
claim's holder is a session, and `claims.list()` adds `writer_principal` and
`reader_principals`. Rows written before principals existed stay `NULL`.

### Commits

When a commit belongs to an agent principal (`ship.commit{principal=...}`,
else the principal bound to its `agent_id` on the `agent` surface, else the
agent's or session's principal), the agent is the author and its sponsor a
co-author:

```
Author: reviewer <reviewer@agents.boggart.invalid>

    fix the parser

    Co-Authored-By: Ana <ana@example.com>
    Boggart-Principal: agent:reviewer
```

The committer stays the repository's identity, and a human principal's commit
is left as the repository would make it. A sponsor with no email of its own
uses the repository's `user.email`.

The other ways an agent's work is committed follow the same rule: a coding
job (`runjob`, the job's session), a worktree child (its own session) and a
thread's `commit` verb (the thread's session).

### Suspend and expiry

A principal may act until it is suspended or its time is up:

```sh
boggart team principal                       # who is here, and who may act
boggart team principal suspend agent:ci      # at once, until it is resumed
boggart team principal resume agent:ci
boggart team principal expire agent:ci 30d   # or a date, or never
```

On a hub the owner can do the same with `POST /team/principals`. Only a
person can: an agent's tool call or shell is refused. The principal of the
machine itself cannot be suspended there, since nobody would be left to
resume it.

One that is suspended or expired is refused wherever a principal is checked.
Each of these asks `principals.refused(id)`:

| where | what happens |
|---|---|
| a serve token, a pairing or an invitation bound to it | 401, as for a token that was removed |
| a socket or an event stream its token opened | closed within two seconds |
| a tool call, on any thread, and each call of a code-mode program | refused, with the reason |
| a model request, and any other made with a provider's key (an image, a search) | refused before it is sent |
| starting an agent as it | refused |
| [the access rule](#teams), so skills, tools, MCP servers and team artifacts | it is in no team, and sees nothing that has an owner |
| [team secrets](#team-secrets) | none reach it, on this machine or by sync |
| [handoffs](#handoffs) | it can neither hand off, nor be handed to, nor answer |
| [the hub](#the-hub): sync, invitations, sessions it shared | nothing in, nothing out; its shares end |
| an approval | it cannot answer one |
| Slack | its messages and buttons are refused, and so is a bot that is it |
| [trust in a signer](extensions.md#trust-what-a-pack-may-do) | a pack it signed counts as one from a stranger |

What it does not do: a member keeps the copies already on its own machine;
work it did keeps its name; and suspending a person leaves the agents that
person answers for as they are.

### An agent's key

An agent that reaches `boggart serve` from outside, a CI job or a script, can
have a key of its own:

```sh
boggart team principal add agent:ci
boggart team principal key agent:ci --out ci.key --scope write --ttl 30d
```

The key goes to a new file only you can read, and is not shown. It is a
[serve token](control-surfaces.md) bound to the agent: a session it starts is
the agent's, the access rule and the provider account are the agent's, and it
stops when the agent is suspended or expires. It answers no approvals,
whatever its scope: a person does. `boggart serve tokens` lists keys and
`boggart serve tokens rm ID` ends one.

### Provider accounts

A model provider has one key for the machine, and every session uses it. An
account changes whose key a request is made with:

```sh
boggart auth account set anthropic individual
boggart auth account key anthropic --for agent:ci < ci-anthropic.key
boggart auth account set openai shared --teams eng
boggart auth account key openai < eng-openai.key
boggart auth account set deepseek none
boggart auth account                          # who has a key, never the key
```

| account | the key |
|---|---|
| `none` | none is sent, though there may be one |
| `individual` | the principal's own; one that has none is refused, and does not fall back to the machine's |
| `shared --teams a,b` | the teams' key, for a principal in one of them; anyone else is refused |
| `shared` | the machine's, as without an account |

The principal is the one whose session it is, so a named agent uses its own
key and not that of the person who started it. A [credential
provider](extending.md) that an extension registered decides before the
accounts do. Keys are sealed in the credential store and read there in C as
the request is made: an MCP server or an API tool that names one gets
nothing. A key shared by teams is a [team secret](#team-secrets), so it
reaches members' machines on sync; the setting does not, and each machine
sets its own.

## Teams

A team is a name (`eng`, `ops`) and the principals in it (`lua/access.lua`,
table `team_members`). The local principal's teams are its memberships plus
the user setting `teams` (`BOGGART_TEAMS` overrides); any other principal is
in only the teams it was made a member of.

```sh
boggart team join eng [PRINCIPAL]     # the local principal when none is named
boggart team leave eng [PRINCIPAL]
boggart team list | mine [PRINCIPAL]
```

**The access rule** is one function, `access.visible(principal, artifact)`:
an artifact is visible iff its owner is the principal, or its teams and the
principal's teams share one. There is no "shared" flag: an artifact in no
team is its owner's alone. Teams are bits over an append-only index (kv
`team.index`), so the check is one AND. Something with neither an owner nor
teams (a built-in tool, a server in your own config) is not a team artifact
and the rule does not apply to it.

It is checked where an artifact becomes usable, not only where it is listed:

| where | what a principal outside it gets |
|---|---|
| the skill loader | the skill is unknown: not listed, not loadable, an agent naming it fails as for a typo |
| the tools offered to a model | a tool with `access = {owner, teams}` in its registry entry is not in the list |
| dispatch | calling such a tool by name is `unknown tool`, as if it did not exist |
| MCP servers | a server tagged with teams connects only for a member ([servers per team](use-what-you-have.md)) |
| the file binding | `moot.read` (what `boggart team artifacts` shows, and what a sync serves) leaves it out |

A membership change applies at the next check; nothing has to restart.

### Team secrets

A team secret is a token that belongs to teams rather than to one person:
the team's key for a service its MCP servers call (`lua/teamsecrets.lua`,
`src/lauth.c`; test `tests/team_secrets.lua`).

```sh
echo "$TOKEN" | boggart mcp secret set OPS_TOKEN --team ops
boggart mcp secret list                    # names and teams, never values
boggart mcp secret rm OPS_TOKEN --team
```

A server's `env` or `headers` use it as `${OPS_TOKEN}`, the same as a
personal secret. When a server starts, the teams of the principal starting it
are checked against the secret's. A member's server gets the value. A
non-member's server gets an empty string, not the value and not the
reference. A personal secret of the same name wins for whoever has one.

The value is sealed in the credential store, with its team list inside the
seal, so the teams cannot be widened by editing the file. It goes from the
store to the child's environment or the header line in C. It never enters
Lua, the transcript, the store's tables or a file in the repository.

**On sync.** A team secret set on the hub reaches every member whose teams
meet its own, on `boggart team sync`. Each machine has a **box key** (P-256,
made on first use and kept sealed in its credential store, apart from its
signing key). The member sends its public box key to `POST /team/secrets`;
the hub seals, in C, each secret the member may use to that key: a fresh
ECDH P-256 key per blob, AES-256-GCM under a key derived from the shared
secret, with the secret's name and team list bound into the seal. The member
opens each blob, again in C, straight into its own sealed store, where its
MCP servers find it as above. Lua and HTTP only ever carry blobs that open
for that one member; a secret for a team the member is not in is never
sealed for it. A secret the hub delivered before and no longer does (the
member left the team, or it was removed on the hub) is removed from the
member's machine on the next sync, and so are all of them on `team hub
leave`; one set on the member's machine by hand is left alone. Test:
`tests/teamhub.lua` (section 4b).

Not built yet: rotating a member's box key, and a Windows build (no ECDH
there) neither sends nor receives team secrets.

## Handoffs

A handoff passes a piece of work to another principal, or to anyone
(`lua/handoff.lua`). It names who it is from, who it is for, a title, an
optional body (what is done, what is left), and what it points at: a thread, a
session, and free-form `refs`.

- `open -> accepted | declined | expired`. Only the addressee answers; a
  handoff to anyone can be taken by anyone but its sender. A decline needs a
  reason. Of two answers, one lands.
- Each has a TTL (default 7 days, at most 90). One nobody answers expires and
  leaves the inbox, including a deadline that passed while nothing was running.
- **The inbox** is the open handoffs for a principal: the ones addressed to
  them first, then the ones to anyone.

Where it shows:

| surface | |
|---|---|
| `/handoff` | the inbox; `accept <id> [note]`, `decline <id> <reason>`, `to <principal\|*> <title>` |
| `/sessions` | the inbox above the session list |
| the `handoff` tool | `create`, `accept`, `decline`, `inbox`, `show` (effect `record`) |
| the prompt frame | `# Handoffs waiting for you` at the start of a turn; nothing when the inbox is empty |
| the thread sidebar | `h<n>` on a thread with open handoffs (`handoffs` in threads/1) |
| serve | `GET /handoffs` (`?state= ?to= ?from= ?thread= ?inbox=1`), `POST /handoffs`, `POST /handoffs/:id/accept`, `POST /handoffs/:id/decline`; `GET /sessions` adds the caller's `handoffs` |

Over HTTP the caller acts as the principal bound to its token on the `token`
surface, else as the serve's own principal. Events: `handoff:new`,
`handoff:accepted`, `handoff:declined`, `handoff:expired`.

## The hub

Any `boggart serve` can be a team hub (`lua/teamhub.lua`): the place members
push their `.boggart/team` versions to and pull the others' from, without a
shared git remote. The person running it is the **owner**; everyone else
gets a key of their own through an invitation.

```sh
# on the hub
boggart team hub invite bo --team eng          # prints http://hub:port/#join=CODE
# on bo's machine
boggart team hub join 'http://hub:port/#join=CODE'   # or: boggart team join '<the link>'
boggart team sync                              # push what is new here, pull what is new there
```

### Quickstart: a second machine

The second machine needs Boggart, the link and nothing else.

1. On the hub, start a serve the other machine can reach
   (`boggart serve --host ADDR --port N --token SECRET`), then `boggart team join eng` and
   `boggart team hub invite bo --team eng`. It prints a one-time link.
2. On the second machine, in a clone of the repository:
   `boggart team join '<the link>'`, then `boggart team sync`. The team's
   skills load by name from now on, and `boggart team handoff inbox` lists the
   work waiting for you.
3. Answer (`boggart team handoff accept ho_...`) or hand something back
   (`boggart team handoff to ana review the parser --team eng`), then
   `boggart team sync` again. It is in ana's inbox.

A sync that is cut off, by the network or by the hub going down, is safe to
repeat. Each page pulled is kept with its watermark, and a batch whose answer
was lost is sent again and found to be there already. Versions you wrote
before you joined are pushed; an edit of an artifact the team also edited is
kept beside theirs as a conflict ([moot](moot.md)), and nothing you have is
overwritten. Tests: `tests/teamhub_drill.lua` kills the hub during a pull and
during a push; `tests/teamhub.lua` (section 4c) joins with local edits.

### Team quickstart: a shared role

Two machines, two teams. Ana is in `eng` and `ops`; bo is invited into `eng`
only and sees `eng`'s role and skills, not `ops`' and not ana's own.
`tests/team_roles_drill.lua` runs these steps, with bo's machine over ssh when
`BOGGART_DRILL_SECOND="HOST PATH-TO-BOGGART"` is set.

1. Ana, in the repository, with a skill body such as
   `{"description": "...", "instructions": "...", "tools": ["read"]}`:

   ```sh
   boggart team join eng
   boggart team share skill checklist --team eng --file checklist.json
   boggart team share skill diary --file diary.json      # no --team: hers alone
   boggart role create reviewer skill:checklist tool:list
   boggart team share role reviewer --team eng
   boggart serve --host ADDR --port N --token SECRET     # leave it running
   boggart team hub invite bo --team eng                 # prints bo's link
   ```

   ADDR is an IP address bo's machine can reach. The link may name the machine
   instead (`http://build-host.example:N/#join=...`): the name is looked up
   when bo joins.

2. Bo, in a clone of the repository:

   ```sh
   boggart team join '<the link>'
   boggart team sync
   boggart team artifacts        # role reviewer, skill checklist
   boggart --role reviewer       # a session with the role's skills and tools
   ```

   The invitation says who bo is. On a machine where nobody set a principal the
   join sets it, so an account called `dev7` acts as `human:bo` from then on;
   `boggart team hub leave` undoes that. Where `BOGGART_PRINCIPAL` or the
   setting names someone else, the join keeps it and says that this person will
   see none of the team's work.

3. Either edits the shared skill and syncs:

   ```sh
   boggart team share skill checklist --team eng --file checklist.json
   boggart team sync
   ```

   If ana edited it meanwhile, both versions are kept. Each machine reads the
   later one and `boggart team artifacts` shows `conflicts: 1`. Share the text
   you want, then `boggart team move skill checklist --team eng` records it as
   the merge of both.

A role may name a skill its reader cannot see. The name shows in `boggart role
show`; the skill does not load, and the role is narrower there by what it gave.

### Two people at work

Each person runs a serve of their own, on their own machine, as their own
account. The hub carries what they share; it does not run their work, and it is
not a way into it. `tests/team_roles_drill.lua` does all of this with two serves
and one hub.

- **Asks.** An agent's ask waits in the [inbox](approvals.md) of the serve that
  runs it, and no other. Who may answer is that serve's to say:

  | with | on bo's serve | on ana's, the hub |
  |---|---|---|
  | bo's own token | sees and answers | refused (`401`) |
  | ana's own token | refused (`401`) | sees and answers |
  | the key the hub gave bo | refused (`401`) | `/team/` only: neither sees nor answers (`403`) |
  | `boggart serve pair --scope read`, run by bo | sees, cannot answer (`403`) | refused (`401`) |
  | `boggart serve pair --scope write`, run by bo | sees, may allow or deny one call; `always` is refused (`403`) | refused (`401`) |

  `decided_by` on the answer names the token it came with, and
  `boggart serve tokens rm ID` takes a pairing back at once.
- **An update of a skill** is there from the next sync. An agent started after it
  works from the new text; one already running keeps the version it started
  with ([versions of a shared skill](#versions-of-a-shared-skill)).
- **With the hub gone** a sync says it cannot reach it, and everything else goes on:
  sessions, serves, swarms, and the skills already pulled. What is written
  meanwhile goes up once, on the first sync after it is back.
- **Taking a key back** (`boggart serve tokens rm ID` on the hub) ends that
  person's syncs. Nothing made afterwards reaches them. It cannot recall what
  they already pulled: those are files on their machine, and their own serve
  and agents go on working.

### Running a hub: upgrading, going back, restoring

A hub is a serve. What it knows is in two places, which belong together:
`$BOGGART_HOME` (the store and `serve/tokens.json`) and the `.boggart/team`
folder of the repository it runs in.

- **Upgrade**: stop it, copy both, start the new version on the same port. The
  members' keys go on working, and members on another version can sync.
- **Go back**: stop it and start the version you had, on the files as they are.
- **Restore**: stop it, put both copies back, start it. The hub has then
  forgotten what came after the copy. At their next sync each member's machine
  notices, sends again what its person wrote, and says "the hub went back to an
  older copy". What the hub's owner shared from the hub itself after the copy is
  not sent by anyone: take those files from a member's `.boggart/team/TEAM` and
  put them into the hub's.
- **The keys go back too.** One taken back after the copy works again, and
  somebody who joined after it needs a new invitation. Take back again what you
  had taken back (`boggart serve tokens`) before the hub can be reached. A team
  secret set after the copy is gone from the members at their next sync.

`tests/team_rollout_drill.lua` does all of this with two members.
`BOGGART_DRILL_OLD=PATH` names the older program, so that a real upgrade can be
tried before it is done.

### Versions of a shared skill

A run that uses a team's skill keeps the version it started with until it ends,
however often the skill is published in between. That holds for what the run
reads again, for the `skills` tool and for the worker threads it starts. A
session starts a new run at every prompt, and an agent it spawns starts on the
newest version. If the file of the version a run started with is changed or
taken away, the run fails and names it; it is never moved to another version.

Where the skill came from can be read:

- the `skills` tool with a name: team, version, author, and whether the
  signature is by the key recorded for them;
- `skill_sources` of an agent in `GET /agents`, while it runs;
- `skill_sources` in the `agent:exit` record it leaves in the store: the same,
  with a hash of what the version says, equal on every machine that has it.

`tests/team_skill_pin.lua` shows this through a hub.

### Without a hub

Nothing on this page is needed for a swarm. One `boggart` process runs an agent and
every agent it spawns, talks to the model you chose, listens on nothing and
starts nothing that outlives it (`tests/swarm_alone.lua`). A hub is a serve you
or a teammate runs. Boggart comes with no address of one, and looks for none.

### What a member's files hold

| file | what is in it |
|---|---|
| `$BOGGART_HOME/team/hub.json` (0600) | the hub's address, the member's own key, who they are there, the teams it put them in, how far each repository has synced, and the shares they follow. `boggart team hub leave` removes the key |
| `.boggart/team/TEAM/` in the repository | every version of what those teams share, as plain JSON |
| `.boggart/team/_private/` | what the member wrote for themselves. A sync sends it to the hub, which gives it back to them alone; the hub's owner has the file on disk |
| the credential store | their signing key, their box key, and the team secrets they were sent, sealed |

There is nothing there of a team they are not in, no other member's private
artifacts, no other member's key, and not the hub's own token. A role may name a
skill they cannot see, and the hub's register lists its people and teams.

- **Invitations** are one-time codes in a URL fragment, with a deadline
  (`--ttl`, default a day). The code is only a bearer for `POST /team/join`.
  Accepting it records the principal, puts it in the invited teams, and
  answers a **key**: a token of scope `team`, bound to that principal on the
  `token` surface. The serve's own bearer is never given out; `boggart serve
  tokens rm <id>` shuts out one person.
- **A key** reaches `/team/` routes and nothing else on the serve (`403`).
  Inviting, registering and sharing sessions are the owner's.
- **Push** (`POST /team/artifacts`) writes each version as the file the git
  binding would hold. A member writes only as itself (`from` is its
  principal) and only into its own teams or `_private`; anything else comes
  back in `rejected`. A version already there is `have`.
- **Pull** (`GET /team/artifacts?since=W`) answers the versions the caller
  may see that arrived after the watermark `W`, and the next watermark. The
  watermark is the hub's arrival number, not a version's clock, so a version
  written offline last week still reaches everyone who pulled yesterday. A
  version in a team folder goes to that team's members, one in `_private` to
  its author. `at` marks what the hub has at that number; sent back as `?at=`, it
  shows a hub that was restored from a copy, and the answer then starts at the
  beginning with `reset`.
- **Teams** are the hub's to give: the member's machine mirrors the teams the
  hub lists for it on join and on every sync, so what it pulled is visible
  there by the same rule.
- `team sync` pushes only this principal's own versions that did not come
  from the hub, and keeps both watermarks per repository in
  `$BOGGART_HOME/team/hub.json` (0600, with the key).
- **A version that is refused** ([signatures](moot.md#signatures)) is not
  written here. The hub checks the signature of what it hands out, so a file
  changed on its disk goes to nobody and is named in `withheld`; the member's
  machine checks again, by its own keys and its own `team.require_signed`. `team
  sync` lists what it did not take and why, and exits 1. The next sync asks for
  it again, so it comes once the file or the recorded key is put right, and it
  is no longer listed once a newer version that is good has replaced it.

| route | who | |
|---|---|---|
| `GET /team/whoami` | any key | `{principal, owner, teams}` |
| `GET /team/principals` | any key | the registry: `{id, kind, name, teams, expires_at?, refused?}` |
| `POST /team/principals` | owner | `{id, name?, email?, teams?, suspended?, expires_at?}` |
| `POST /team/invites` | owner | `{principal, teams?, ttl_s?, url?}` -> `{code, url, expires_at}` |
| `POST /team/join` | an invitation | -> `{token, id, principal, teams}`, once |
| `GET /team/artifacts` | any key | `?since= ?at= ?limit=` -> `{versions:[{seq, scope, art}], watermark, at?, more, reset?, withheld?}` |
| `POST /team/artifacts` | any key | `{versions:[{scope, art}]}` -> `{accepted, have, rejected}` |
| `POST /team/secrets` | any key | `{box_key}` -> `{secrets:[{name, teams, blob}]}`, each sealed to that key |

Events: `team:joined`, `team:pushed`.

### Session shares

The owner can let someone watch a session, read-only:

```sh
boggart team share-session 42 [--from-now] [--ttl S]   # prints http://hub:port/#follow=CODE
boggart team follow 'http://hub:port/#follow=CODE'      # waits on the hub, printing each new message
boggart team follow sh_... --once --json                # later, from where it stopped
boggart team shares | unshare sh_...
```

A share is an invitation plus a **cursor**: the number of the last message
read, `0` or (with `--from-now`) the session's current end. A follower
never reads before it. A message keeps its number when the session is
compacted, so a follower goes on with the next one; a follower who was behind
reads the summary in place of what it missed, and a share made `--from-now`
never shows the summary, which tells of what came before it. When a session is
cut back (a revert), its followers go on from the new end, and a share made
`--from-now` once it is past its own start again. Accepting the link (`POST /team/follow`) attaches a
follower: a token of scope `follow` that can read that share's events and
nothing else. `GET /team/shares/<id>/events?cursor=N` answers the messages
after `N` (`{seq, role, text, content}`), the next cursor, and the session's
status. With `&wait=S` (at most 25) and nothing new, the hub holds the
request until a message is saved, the share ends, or the wait runs out, and
`team follow` (without `--once`) asks that way: one request per change
rather than one a second. The follower's machine keeps its token and cursor,
so the next request continues where the last stopped. A share whose TTL has run out answers
`410`; ending one (`DELETE /team/shares/<id>`, `boggart team unshare`) also
revokes its followers' tokens. Events: `share:created`, `share:attached`,
`share:revoked`.

#### Reading along

`Ctrl-B F` in bmux and `Team: Read Along` (`team:read-along`) in Studio open a
follow link, or a share this machine already follows, as a read-only page:
what was said, then the running turn as the model writes it. A lost connection
is made again from the last message seen. Nothing typed there reaches the
session, and closing the page ends the stream.

Both read `GET /team/shares/<id>/stream?cursor=N` (or `Last-Event-ID`),
server-sent events for the owner or that share's followers:

| event | data |
|---|---|
| `share` | `{share, session_id, title, cursor, total, expires_at}`, first |
| `message` | `{seq, role, text, truncated?}`: a saved message; the frame's `id` is `seq` |
| `live` | `{cursor}`: the replay is over |
| `turn` | `{state}`: `start`, `end` or `error` |
| `delta` | `{text}`: a preview of the reply; its saved `message` replaces it |
| `tool` | `{name}`: a tool is called; its input is not sent |
| `reset` | `{cursor}`: the session was compacted or rewound |
| `end` | `{reason}`: the share was revoked or expired, or this token was revoked; the stream closes |

Limits: 16 streams per share and 64 in all (`503` past that), and 256 KiB of
text per message. A reader over 1 MiB behind misses previews, not messages.
Previews come from turns the hub itself runs; a session another process runs is
followed message by message. A page keeps the newest 2000 messages.

`boggart team follow` still prints saved messages only. A hub serves one
repository's `.boggart/team`.
