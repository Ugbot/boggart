# Every way to drive Boggart

One page to choose from. Each way has its own document. The ctest
`driving_docs` checks that the routes, commands and options named here exist.

| you have | use | document |
|---|---|---|
| a script or a CI job, one task | `boggart -p` | [be-driven.md](be-driven.md) |
| another agent that speaks MCP | `boggart mcp`, or `POST /mcp` on a serve | [be-driven.md](be-driven.md) |
| an editor or app that speaks ACP | `boggart acp` | [acp.md](acp.md) |
| a program that keeps state, or several clients at once | `boggart serve` over HTTP | [serve-threads-api.md](serve-threads-api.md) |
| a shell, on threads | `boggart thread` | [thread-cli.md](thread-cli.md) |
| a shell, on a running serve | `boggart connect` | [be-driven.md](be-driven.md) |
| a shell or an agent, on a Bmux workspace | `boggart ctl` | [bmux-agent-channel.md](bmux-agent-channel.md) |
| another machine | `boggart ssh` | [bmux-ssh.md](bmux-ssh.md) |

Whichever it is, permissions are the same: a gated call is answered by a
person, a policy or a provider ([approvals.md](approvals.md)), and with none of
them it is refused and reported.

## One task: `boggart -p`

`boggart -p "TASK" --output-format json` prints one result object;
`stream-json` prints a line per event and the result last; `text`, the default,
is for people. `--deadline S` bounds it. Exit codes: 0 done, 1 failed, 2 bad
flags, 3 a gated call was refused.

## A task for several agents: `boggart swarm`

`boggart swarm -p "TASK"` gives the task to a coordinator, which may start other
agents; the run ends when all of them have. It exits 1 when any agent failed,
or when the coordinator itself did: it crashed (an endpoint nobody answers on),
ran out of its rounds or its budget, or was stopped. With `--output-format json`
the result object is the one above, with `fleet` (`{total, ok, failed}`) added,
the tokens of the whole swarm in `usage`, and in `diff.files` only what
`git status` shows. Calls the coordinator was refused are in `refused`; on their
own they do not fail the run.

### A swarm that was cut off

`boggart swarm --resume` goes on with the newest swarm of this project that did
not finish, because its process was killed or its coordinator failed;
`--resume ID` names one. The coordinator and every worker that had not
finished go on under the same ids, from their stored transcripts, with the
limits they were started with (tools, permissions, sandbox, what they must
deliver).

- With `-p TEXT`, the text is a new message to the resumed coordinator. Without
  it, the coordinator goes on with the turn that was cut off, and at a terminal
  you then have its prompt.
- No tool call is run a second time. One that was waiting for an approval still
  waits for it. One that had started, and may have changed something, is given
  to the model as "outcome unknown". One that had not started, or only reads, is
  given as "not executed".
- An answer a worker had given and the coordinator had not read still reaches it.
- `deadline_s`, `budget` and `budget_usd` count again from the resume.
- A worker run by another program (`backend`) or on another machine is not
  continued, nor is one started by a version of Boggart that did not store its
  limits. The coordinator is told that it failed, and why.
- With nothing to go on with it says so, exits 2 and starts nothing. So does an
  id that is not a swarm's, or a swarm another process is running. A finished
  swarm named by its id takes a new message.

## A running serve

`boggart serve` listens on loopback, or on a private unix socket with
`--socket PATH`. On TCP every route wants a bearer token. A serve that made its
own token writes it to `$BOGGART_HOME/serve/<port>.token` (0600) while it runs;
`BOGGART_SERVE_TOKEN` sets one instead. A socket needs none: whoever can open
it is let in, except a command in an agent's
[sandbox](sandbox.md#boggarts-own-serve).

```sh
curl -H "Authorization: Bearer $(cat "$BOGGART_HOME/serve/$PORT.token")" \
     "http://127.0.0.1:$PORT/health"
```

| route | what it does |
|---|---|
| `GET /health` | is it up, and which version |
| `GET /routes` | every route it has |
| `GET /openapi.json` | the same as an OpenAPI document |
| `POST /prompt` | queue a turn in the serve's own session |
| `POST /cancel` | stop it |
| `GET /events` | everything that happens (server-sent events) |
| `GET /sessions`, `GET /sessions/search` | stored conversations, or the ones with the words in `?q=` |
| `GET /sessions/:id` | one's messages; `?since=` and `?max_bytes=` page |
| `POST /sessions/:id/resume` | make it the serve's own session; 409 while a turn runs |
| `POST /sessions/:id/model` | the model of that session only |
| `GET /model` | the model in use |
| `POST /model` | switch it |
| `POST /models/default` | what new sessions and threads start on; the one in use stays |
| `GET /threads` | the threads; [threads.md](threads.md) has the rest |
| `POST /threads` | open one |
| `POST /threads/:id/prompt` | run a turn in one |
| `GET /threads/:id/events` | follow one |
| `GET /approvals` | what is waiting for a yes |
| `POST /approvals/:id` | answer it |
| `POST /push/subscriptions` | tell a browser when something waits, its page closed or not; [web-push.md](web-push.md) |
| `POST /mcp` | the MCP server, over HTTP |
| `POST /pair` | swap a pairing code for a token of its own |

## Commands

`boggart COMMAND --help` prints each one's own help.

| command | what it is |
|---|---|
| `boggart mcp` | an MCP server on stdin and stdout; read-only tools unless `--allow` adds more |
| `boggart acp` | an Agent Client Protocol agent on stdin and stdout; each session is a thread |
| `boggart thread` | open, prompt, review and ship threads; uses a running serve or its own |
| `boggart connect` | `health`, `prompt`, `model`, `events` and `transcript` on a serve, by URL or socket |
| `boggart ctl` | the panes, tabs and agents of a Bmux workspace |
| `boggart ssh` | start or find a serve on another machine, forward its socket and attach |
