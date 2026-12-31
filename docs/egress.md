# Egress policy for agent fetches

A model that can name a URL can point the agent at anything the agent's
machine can reach: a loopback admin port, a cloud metadata address, a box on
the LAN. `lua/egress.lua` is the policy for HTTP requests whose URL the model
chose. Today that is `web_fetch`; any new tool that takes a URL from the model
should build its request through `egress.request_opts`. The `browser` tool is
the exception: the pages it loads make their own requests, so it is gated as an
`exec` tool instead ([browser.md](browser.md)).

Endpoints the user configured (model providers, the `web_search` provider, MCP
servers) are not model-chosen and do not go through it. Commands run by the
bash tool are held by the OS jail's network rule instead ([sandbox.md](sandbox.md)).

| field | values | default | effect |
|---|---|---|---|
| `private` | `deny` \| `allow` | `deny` | refuse loopback, private, link-local and other non-public addresses |
| `allow_hosts` | `host`, `host:port`, `*.suffix` | none | hosts reachable even when `private` is `deny` |
| `proxy` | `ignore` \| `env` | `ignore` | `ignore` connects direct whatever `http_proxy` / `https_proxy` / `ALL_PROXY` say |
| `run_header` | a header name, or off | off | send the session id under that name |

The private check runs twice: on the URL text, for a clear message, and in C
(`src/lhttp.c`, `public_only`) on the address curl connects to after DNS, so a
public name that resolves to `127.0.0.1` is refused too. Such a request always
opens its own connection, so it cannot ride on one that was never checked, and
the IPv6 forms that carry an IPv4 address are refused with the rest. Every
redirect hop is judged on its own host. An allowed host is matched by the name in the URL: a
different name for the same address is still checked. A request with the
private check on never uses a proxy, since the check would then be checking
the proxy's address.

The run header is off by default because it hands an identifier to every site
fetched. Turn it on when a gateway or your own server needs to tie requests to
the run that made them.

## Choosing the policy

Each field is resolved on its own, highest first:

1. `egress.set_session(id, {...})`: one session (a front end, or `/egress session ...`)
2. `egress.set{...}`: this process (a front end)
3. `BOGGART_NET_PRIVATE`, `BOGGART_NET_ALLOW_HOSTS`, `BOGGART_NET_PROXY`,
   `BOGGART_NET_RUN_HEADER`
4. the saved defaults, set with `/egress` (`/websearch private on|off` sets the
   same private switch)
5. the defaults in the table

```
/egress status
/egress private allow|deny
/egress allow localhost:3000        /egress disallow localhost:3000
/egress proxy ignore|env
/egress header X-Boggart-Run        /egress header off
/egress session private allow       /egress session allow 10.0.0.5
/egress session clear
```

## Not covered yet

- Commands run by bash get the jail's `allow | loopback | deny`, not "public
  only": Seatbelt cannot filter by address range.
- The proxy and run-header rules do not reach programs bash starts.
