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

## A running serve

`boggart serve` listens on loopback, or on a private unix socket with
`--socket PATH`. On TCP every route wants a bearer token. A serve that made its
own token writes it to `$BOGGART_HOME/serve/<port>.token` (0600) while it runs;
`BOGGART_SERVE_TOKEN` sets one instead. A socket needs none: whoever can open
it is let in.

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
