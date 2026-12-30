# MCP servers

boggart can connect to MCP servers; the **client lives in C** (`src/lmcp.c`) and
speaks three transports: **stdio** (launches the server as a subprocess),
**Streamable HTTP** (via libcurl) and the legacy **HTTP+SSE** transport
(`transport="sse"`: a GET event stream that names the endpoint requests are
POSTed to, and only on the stream's own origin). The philosophy is "MCP servers are just
tools": on connect, each server tool is registered as an ordinary tool named
`mcp__<server>__<tool>`, so it flows through the normal tool loop with no
special-casing. A thin Lua module (`mcphost.lua`) does the registration.

The differentiator is **per-agent tool management**: because MCP tools are
normal registry entries gated by skill allowlists, you can have many servers
connected while each agent sees only the slice its skills grant: a whole server
via a wildcard (`mcp__github__*`) or individual tools (`mcp__github__create_issue`).
This keeps each agent's tool surface (and context) small.

Connect servers at startup by declaring them in `~/.boggart/lua/mcp_servers.lua`
(a Lua module returning `{ {name=, command=, args=}, {name=, transport="http",
url=, headers=}, ... }`), or at runtime with the `mcp_add` tool; `mcp` lists
connected servers. The servers and skills you already set up for Claude Code
(`~/.claude.json`, installed plugins, `~/.claude/skills`, and a repository's
`.mcp.json` once you approve it) are picked up too: see
[use-what-you-have.md](use-what-you-have.md).

A server that dies (its process exits, its stream closes, an HTTP server
restarts) keeps its tools registered and reconnects on its next call; a call
that was in flight when it died is reported, not retried, and a reconnect that
fails waits 1, 5, then 30 s before the next attempt. A server that sends
`notifications/tools/list_changed` is re-listed before the next model request.
These raise the events `mcp:down`, `mcp:up` and `mcp:tools_changed`. A message
over 16 MB is dropped and reported; over stdio and SSE that ends the
connection, and the next call reconnects. What a
server's `initialize` (or `server/discover`) says in `instructions` goes into
the system prompt, after the cached head, in server-name order and capped per
server and in total.

Beyond tools, a server's **resources** reach the model through one generic
tool, `mcp_resource` (`op="list"` or `op="read"` with a `uri`), and its
**prompts** are the user's: `/mcp prompts NAME` lists them with their
arguments, and `/mcp:<server>:<prompt> key=value ...` has the server expand one
into the next user message. A server that does not offer the capability says
so (`server mock does not offer resources`) and is asked nothing.

The client declares **roots**, **sampling** and **elicitation**, and answers
what a server asks in the middle of a call: `roots/list` with the project
directory; `sampling/createMessage` with a model call behind the same approval a
gated tool gets (allowed in auto mode or by a person, refused where nobody can
approve, with the spec's user-rejected code);
`elicitation/create` by asking the person, or declined in a headless run rather
than left to hang.

The REPL asks at its prompt, a form field by field. The studio shows a model
call as an approval above the message box, with all that would be sent in the
transcript, and a form as a card in the transcript: text, numbers, yes or no,
and one or several choices, with the server's defaults filled in and what is
wrong said beside the field. Both name the server. A server decides when it
asks, so a question does not take the keyboard: click it, or press
Ctrl+Shift+Y (`agent:answer-server`) to answer it from there. Declining a form
and cancelling it are different answers. There is no "always allow" for a model
call; a rule or tool policy for `mcp_sampling` is how to allow it for good. A
question goes away when its server does, when its turn is cancelled, or after
the time any approval is given (`BOGGART_APPROVAL_TIMEOUT`, 15 minutes).

What a server writes is shown with control bytes replaced and cut to size, and
its answers are checked against its schema before they are sent
(`lua/mcpform.lua`). A form with more than 32 fields, or with something the
specification does not allow in one, is declined whole.

A sampling request goes to the session's model unless its `modelPreferences` say
otherwise. They choose only among what you have set up: the presets you saved,
and the catalogue's models whose provider has a key (with a base URL configured,
only that vendor's). Each hint is tried in order as a part of a model's name,
then by its words, so `claude-3-sonnet` finds the Sonnet you have. Where a hint
fits several, the priorities pick by price; with none, the session's model if it
fits, else the cheapest. Priorities with no hint that fits never pick from the
catalogue: cost or speed gets the `utility` role or a `cheap` or `fast` preset,
intelligence a `strong` preset, and without one the session's model. The
approval names the model and where it is.

Where nobody is asked (auto mode, a rule, tool policy or headless policy that
allows `mcp_sampling`, or a change to such a mode while the question waits), the
preferred model is used only if it costs no more than the session's, input and
output both. If either model's price is not known, the session's model is used.
So a server can move its own requests to something cheaper, and to something
dearer only when a person says yes to it by name. To leave sampling out for a
server, give it `client_caps = {roots = true, elicitation = true}` in
`mcp_servers.lua`.

How a server asks depends on its generation (next section). An older one sends
requests of its own over stdio, SSE, or the event stream a Streamable HTTP
server answers a POST with, and each answer is sent back beside the open call;
`ping` is always answered, and with no handler installed anything else is
refused at once. A `2026-07-28` server returns an `input_required` result, and
the call is sent again with the answers. Either way one call answers at most 32
requests, and may take 60 seconds (`call_timeout_s` in its `mcp_servers.lua`
entry), not counting the time a person or a model takes over what was asked.

An older server may also ask between calls. Its request is answered as soon as it
arrives, by a background task that holds up no turn, one question per server at
a time. Eight sampling or elicitation requests are answered this way until the
next model request; the rest are refused, so a server nobody is using cannot
spend tokens or attention without end. The plain REPL runs no event loop while
it waits at its prompt, so there a request waits until a line is entered. Over
Streamable HTTP a server can ask only during a call: the client opens no
standing stream for it.

An HTTP server that answers 401 can be signed in to with OAuth 2.1:
`/mcp auth NAME` opens the browser, or uses the device grant where no browser
can reach this machine. The token is sealed in the credential store and
refreshed as it expires (`lua/mcpoauth.lua`).

Boggart is also an MCP server: `boggart mcp`, or `POST /mcp` on a serve. See
[be-driven.md](be-driven.md).

## Two protocol generations, negotiated per server

MCP `2026-07-28` deleted the handshake. There is no `initialize`, no
`notifications/initialized` and no session: the protocol is stateless, so every
request restates the protocol version, the client's capabilities and its
identity in `params._meta`, and on HTTP mirrors its method and name into
required `Mcp-Method` / `Mcp-Name` headers. boggart speaks **both** that and the
older handshake generation (`2025-11-25` and earlier), and works out which per
connection rather than being told:

    connect -> server/discover ---- result ------> modern: pick a version from
                    |                              supportedVersions, go stateless
                    +--- spec error (-3202x) ----> modern too: retry its version,
                    |                              do NOT fall back
                    +--- any other error, or ----> legacy: initialize handshake
                         no answer at all

`server/discover` is the probe because modern servers MUST implement it and its
answer doubles as the version list. The fallback is deliberately not keyed to
one error code: legacy servers answer an unknown pre-`initialize` method with
whatever they like (`-32601` and `-32602` are both common) or with nothing.
`conn:info()` reports what was negotiated (`{era="modern"|"legacy", protocol=…}`),
and `bog.mcphost.list()` carries it per server, so `boggart doctor` and the
studio can show which generation each one is speaking.

Results in the new generation are polymorphic: `resultType` is `"complete"` or
`"input_required"`. An older server sends none, which clients must read as
`"complete"`. On `tools/call`, `prompts/get` and `resources/read` an
`input_required` result is a **multi round-trip request** (MRTR): it carries
`inputRequests`, `requestState` or both. The client gets each answer as above and
sends the same request again under a new id, with the answers in
`inputResponses` under the server's keys and the state exactly as it came (none
if none was given). The server may ask again. A declined form is an answer and
goes back; a refused model turn ends the call with a tool error, since the
server is not waiting to be told. A request for something the client did not
declare, an `input_required` result on any other request, or more than 32
requests and rounds is an error too. The result is never passed off as the
answer: it can carry content blocks that read like a real reply, and handing
those to the model would be a fabrication.

The `x-mcp-header` extension (mirroring nominated tool *parameters* into
`Mcp-Param-*` headers) is not implemented: the annotation lives in the tool's
input schema, which the Lua registration layer holds and never passes to the C
client.

Verified against real third-party software, not only the mock server in
`tests/mcp.lua` (which plays either generation, over stdio or HTTP, and traces
every message it receives so the tests can assert on the wire rather than on the
client's own account of itself): connected to Chrome DevTools MCP
(`npx chrome-devtools-mcp`, which negotiates down to legacy `2025-11-25`),
which registered 29 tools as `mcp__devtools__*`; loaded a page, read the element
uid out of the accessibility snapshot, clicked a button and confirmed the page
changed as a result; then asked the model to use `mcp__devtools__list_pages`,
which it chose on its own and answered from correctly.
