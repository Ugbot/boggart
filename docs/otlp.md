# OTLP span export

boggart can send its spans to any OpenTelemetry collector over OTLP/HTTP
(JSON). It is off by default. `lua/otlp.lua` holds the exporter.

## Turning it on

| variable | what |
|---|---|
| `BOGGART_OTLP_ENDPOINT` | the collector, e.g. `http://localhost:4318`. Spans are POSTed to `<endpoint>/v1/traces`; an endpoint that already ends in `/v1/traces` is used as given |
| `BOGGART_OTLP_HEADERS` | optional request headers, `k=v,k2=v2` (the `OTEL_EXPORTER_OTLP_HEADERS` syntax), e.g. `authorization=Bearer ...` |

From Lua, `otlp.configure{endpoint, headers, service_name, max_queue,
max_batch, flush_ms, timeout_s}` does the same. `endpoint = false` turns
export off even when the environment sets one.

## What is exported

| span | name | parent | attributes |
|---|---|---|---|
| user turn (`api.run_on`) | `invoke_agent <role>` | the current span on the coroutine, else the caller's span (below), else a root | `gen_ai.operation.name=invoke_agent`, `gen_ai.agent.id`, `gen_ai.request.model`, `boggart.run_id`, `boggart.thread_id`, `boggart.stop`, `boggart.rounds`, and `gen_ai.usage.*` summed over the turn's model calls |
| model call | `chat <model>` | the turn | `gen_ai.operation.name=chat`, `gen_ai.request.model`, `gen_ai.provider.name`, `gen_ai.response.finish_reasons`, `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`, cache and reasoning tokens, `boggart.ttfb_ms` |
| model tool call | `execute_tool <tool>` | the turn | `gen_ai.tool.name`, `gen_ai.tool.call.id`; error status on a `Tool error:` result |
| gated invocation (`invoke.call`) | `invoke <tool>` | the enclosing invocation, else the current span (a tool call, an exec run), else a root in the run's trace | `boggart.invocation.id`, `boggart.call_path`, `boggart.run_id`, `boggart.status`, `error.type` |
| code-mode run (`exec`) | `exec` | root of its task's trace | `boggart.exec.run_id`, `boggart.exec.task_id`, `boggart.exec.caller`, `boggart.exec.intent` (credential-scanned), `boggart.exec.status` |

The trace id is derived from the run id, so every agent of a fan-out (they
share `run_id`) lands in one trace. All the runs of one code-mode task share
a trace too.

### Turns on worker threads

An agent's turn usually runs on a worker thread. Its spans are handed to the
main thread and sent by the exporter there, so there is one queue and one set
of counters per process, and a turn's spans are not lost when its thread ends.

### Across processes

A coding run (`lua/runjob.lua`) works in a child process. It hands the child a
[W3C](https://www.w3.org/TR/trace-context/) `traceparent`: `o.traceparent`
when the caller passes one, else the span that is current where
`runjob.start` was called. In the child, every span that would have been a
root (the agent's turn, a sub-agent's turn) becomes a child of that span, in
the caller's trace instead of the run's own. A malformed value is ignored and
the child starts its own trace. With no context to pass, nothing changes. The
sampled flag is not consulted: the child exports when it has an endpoint. It
reads that from its environment, so an embedder that set the endpoint with
`otlp.configure` passes `BOGGART_OTLP_ENDPOINT` in `o.env`. The child waits up
to 2 s for its last spans to go out before it exits.

From Lua: `otlp.context()` is the traceparent to hand on,
`otlp.traceparent(span)` the one for a given span, and
`otlp.set_remote_parent(tp)` adopts one for the whole process.

Spans carry names, ids, models, token counts, timing and status. They never
carry prompts, tool arguments or tool results. The free text that does go out
(an exec intent, an error message) passes the credential scanner first. The
collector headers are sent with the request and appear nowhere else.

## Delivery

Spans are queued and POSTed in batches (`max_batch`, 256) from a uv timer
(`flush_ms`, 1 s), never from the code that made them, so a slow collector
cannot slow a turn. One POST is in flight at a time. The queue holds
`max_queue` (2048) spans and drops the oldest when full. A batch the
collector refused, or did not answer within `timeout_s` (5 s), is dropped
too; there is no retry. The local `span:*` records (`lua/telemetry.lua`) are
the durable copy.

`otlp.status()` returns `{enabled, endpoint, queued, inflight, exported,
dropped, failed, batches, last_error}`. `dropped` counts every span lost to
a full queue or a failed batch.

The exporter's timers do not keep a finished process alive. A headless or
`-p` run calls `otlp.drain(3000)` before it exits, so its last spans go out;
a dead collector costs at most that wait.

Coverage: `tests/otlp_export.lua`, `tests/runjob_trace.lua`.
