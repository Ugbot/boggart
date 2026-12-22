# Browser tool (headless, over CDP)

`lua/browser.lua` gives an agent a real browser: an installed Chrome, Chromium,
Edge or Brave, started headless and driven over the Chrome DevTools Protocol.
It is the first slice of the embedded browser pane (BMUX-7): the agent-facing
automation (BMUX-50) without the pane.

Nothing is linked into boggart for this, so there is no build flag. The tool is
offered only where a browser is found; elsewhere a model never sees it.

## Finding the browser

In order: `$BOGGART_BROWSER` (a path to the executable), the usual macOS app
bundles under `/Applications` and `~/Applications`, then `google-chrome`,
`google-chrome-stable`, `chromium`, `chromium-browser`, `microsoft-edge`,
`brave-browser` and `chrome` on `$PATH`.

## How it talks to the browser

Chrome is started with `--remote-debugging-pipe`: it reads NUL-terminated JSON
commands on fd 3 and writes replies and events on fd 4. That needs no WebSocket
client, opens no debugging port another local process could connect to, and
ends with boggart: when boggart exits the pipe closes and Chrome exits with it.

Each session gets its own tab (`Target.createTarget`) attached in flat mode,
and a throwaway profile under the temp dir that is removed on close. Waits run
on the one uv loop: on a scheduler coroutine a call yields, so other agents keep
running; every wait has a timeout (30 s by default).

## The `browser` tool

One tool, an `action` per call. The verbs follow agent-browser's, so scripts
written for it port with little change.

| action | arguments | result |
|---|---|---|
| `open` / `navigate` | `url` | loads the page, waits for its load event, returns URL and title |
| `snapshot` | `interactive` | the accessibility tree, one line per node, with `[ref=eN]` |
| `click` | `ref` | real mouse input at the element's centre (DOM click if it has no box) |
| `fill` | `ref`, `text` | sets the value through the element's own setter, fires `input` and `change` |
| `type` | `text`, `ref` | inserts text at the focus (focusing `ref` first when given) |
| `press` | `key` | `Enter`, `Tab`, `Escape`, `Backspace`, arrows, `Home`/`End`, a single character |
| `eval` | `js` | evaluates in the page; promises are awaited; objects come back as JSON |
| `console` | `clear` | what the page logged: console calls, uncaught exceptions, browser log entries |
| `network` | `clear` | requests made: method, status (or the failure) and URL |
| `screenshot` | `path` | writes a PNG |
| `close` | | ends the session and removes its profile |

`session` names the browser (default `"default"`), so an agent can keep more
than one. Refs come from the last snapshot and reset on every snapshot and
navigation; a stale ref is refused with a message saying to snapshot again.
Console and network keep the last 500 entries each.

A snapshot line looks like this:

```
- heading "Sign up" [level=1] [ref=e2]
- textbox "Email" [ref=e3]: "ada@example.com"
- button "Send" [disabled] [ref=e4]
```

Layout-only roles (`generic`, `none`, layout table parts) are left out and
their children shown in their place; text that only repeats its parent's name
is dropped. `interactive=true` lists only controls, flat.

## Policy

`browser` is an `exec` tool: it starts a program, and a click on a page can do
anything the page can. Smart mode asks before each call ([policy.md](policy.md)).
It is not under the egress policy ([egress.md](egress.md)): the page makes its
own requests, which boggart does not see before they are sent, and reaching a
local dev server is the main use.

From Lua the same calls are methods on a browser object:

```lua
local b = assert(require("browser").open{ headless = true })
b:navigate("http://127.0.0.1:5173/")
print(b:snapshot())
b:fill("e3", "ada@example.com"); b:click("e4")
for _, e in ipairs(b:console()) do print(e.level, e.text) end
b:close()
```

## Not done yet

- The browser pane itself: a pane type in the layout tree with an address bar,
  navigation and devtools (BMUX-49), and the decision on how to show it in the
  SDL window (BMUX-48). Headful mode (`headless = false`) opens a separate
  Chrome window today.
- The same verbs on the control socket, so scripts outside an agent turn can
  drive a pane (the rest of BMUX-50).
- Importing a real browser profile's cookies and history (BMUX-51).
- Routing a pane to a remote machine's localhost over SSH (BMUX-52).
