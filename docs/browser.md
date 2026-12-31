# Browser tool (headless, over CDP)

`lua/browser.lua` gives an agent a real browser: an installed Chrome, Chromium,
Edge or Brave, started headless and driven over the Chrome DevTools Protocol.
It is the agent-facing half of the embedded browser pane (BMUX-7): the
automation verbs (BMUX-50) for agents and for scripts on the control socket,
and routing through a remote host over ssh (BMUX-52). The
[browser pane](#the-browser-pane) (BMUX-49) puts a session in the bmux layout.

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

A call to a browser that has gone says how it ended: its signal or exit code.
On a Mac nobody is logged in to (a server reached over ssh, say) headless Chrome
can stop itself about ten seconds after it starts, because there is no login
session: seen with Chrome 122 on macOS 12. The error then says that nobody is
logged in to the screen.

## The `browser` tool

One tool, an `action` per call. The verbs follow agent-browser's, so scripts
written for it port with little change.

| action | arguments | result |
|---|---|---|
| `open` / `navigate` | `url` | loads the page, waits for its load event, returns URL and title |
| `back` / `forward` / `reload` | | moves through the session's history, waits for the page, returns URL and title |
| `info` | | URL, title, and whether there is anywhere to go back or forward to |
| `snapshot` | `interactive`, `refs` | the accessibility tree, one line per node, with `[ref=eN]` |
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
Two readers of one session would renumber each other's refs, so on the control
routes a second one passes its own `refs` prefix (1 to 8 lowercase letters):
its snapshots number `[ref=<prefix>N]` and leave the others' alone.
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

## On the control socket

The same verbs are routes on `boggart serve`, so a script outside any agent
turn drives the same named sessions an agent in that serve does, with the same
refs and the same answers:

| route | |
|---|---|
| `GET /browser` | `{sessions: [{session, product, remote}], available}` |
| `POST /browser/<session>/<action>` | body = the tool's arguments; answers `{ok, text, ...}` |
| `GET /browser/events` | which sessions changed, as they change |
| `POST /browser/<session>/frames` | [the page as pictures](#the-page-as-pictures), a stream |
| `POST /browser/<session>/input` | a person's pointer, wheel and keys |

`text` is exactly what the agent's tool returns; the other fields are the same
answer structured (`url`/`title`, `snapshot`, `value`, `entries`, `requests`,
`path`). A missing argument, unknown ref or unknown key is 400, a session that
is not open 404, and anything the browser or page refused 502, each with
`{error, code}`. The call waits on the page on a scheduler coroutine, so the
serve keeps answering other requests meanwhile.

`boggart ctl browser` speaks these routes over the serve's private socket
(`--socket` or `$BOGGART_SERVE_SOCKET`) and prints `text`, or the whole answer
with `--json`:

```
boggart ctl browser open http://127.0.0.1:5173/
boggart ctl browser snapshot -i
boggart ctl browser fill e3 ada@example.com
boggart ctl browser click e4
boggart ctl browser console --clear
boggart ctl browser --session docs --json eval 'document.title'
boggart ctl browser close
```

Read-only tokens can list sessions but not drive them (every `POST` needs a
write token).

## The page as pictures

A pane that shows the page itself reads it from the same serve
(`lua/browserlive.lua`). It is the page the agent drives, not a second one:
headless Chrome draws it anyway and hands the pictures over (`Page.startScreencast`).

`POST /browser/<session>/frames` answers with an event stream that lasts as long
as somebody reads it. The body may give `{width, height, scale}`. Each message is
one of:

| message | |
|---|---|
| `{seq, width, height, scale, format: "jpeg", data}` | the page as it is now: `width` and `height` in points, `data` base64, `scale` pixels to a point |
| `{watching, dialog}` | the first message |
| `{dialog: {type, message, default}}`, `{dialog: false}` | the page asks something (`alert`, `confirm`, `prompt`, `beforeunload`), or has its answer |
| `{problem}` | the page cannot be shown |
| `{closed: true}` | the session ended; the stream ends too |

What it costs:

- Nobody watching: Chrome makes no pictures, and none is kept.
- A page at rest sends none. (A blinking text cursor is a change, twice a second.)
- One picture is on its way to each viewer. The next goes when the socket has
  taken all of the last, and it is then the newest; those between are dropped.
  When every viewer is behind, Chrome is not told that its pictures were taken
  and stops making them. A viewer that takes nothing for 30 seconds is let go.
- A picture too large for a client (3.5 MB) is made again at a lower JPEG quality.
- At most 16 viewers of one session.

**One page, one size.** The page has the size the last viewer to ask gave it. A
viewer asks when its pane opens, when the pane changes size and when somebody
uses it; every other viewer shows the same picture smaller or larger. The page
keeps that size when nobody is watching, so an agent's work is not laid out anew
under it. For about two seconds after a change of size, pictures of the old size are
passed over and Chrome is asked again, because it may send no new one of a page on
which nothing moves. `scale` is 2 on a Retina screen: text is then drawn with twice the
pixels, not enlarged. Above 8.5 million pixels (a 4K screen) `scale` is reduced.

`POST /browser/<session>/input` takes `{events: [{kind, value}]}`, 1 to 64 in the
order they happened and at most 64 KiB of text:

| kind | value |
|---|---|
| `mouse` | `{action, x, y, button, buttons, clicks, modifiers}`; `action` is `move`, `press`, `release` or `wheel` (with `dx`, `dy`); positions in points of the page |
| `key` | `{action, key, text, modifiers, unshifted, base_layout, command}`, as terminal input has it; `command` names an editing command (`selectAll`, `undo`, ...) |
| `paste` | text, put in at the cursor |
| `compose` | what an input method is composing; `paste` commits it |
| `size` | `{width, height, scale}` |
| `dialog` | `{accept, text}`: the answer to the page's question |

All of a request is checked before any of it reaches the page. It is answered
when the page has taken every event, or after a quarter of a second when the page
is busy, so a client that waits for the answer before it sends more goes no faster
than the page. Both routes are `POST`, as powerful as `click` and `snapshot`: a
read-only token gets neither, nor does a token for a team, a shared session or a
pane's code mode.

What somebody types may be a password. The serve's record of the request has its
method, path and size, not its body, and an error names what is accepted without
repeating what was sent. A hand on a page makes many requests, so one record
stands for what a token sends to a session in half a minute, and the next one says
how many came in between; a refused request always has its own. Studio sends at
most 20 a second for a pointer that moves and 40 for a drag or the wheel.

## The browser pane

The shared layout has a `browser` view kind beside `terminal` and `agent`:
`{"kind": "browser", "session": "docs", "url": "http://localhost:5173/"}`. It
names a session and, optionally, the page to open in it; both the pane and an
agent told the same `session` see one page. Showing a view never starts a
browser. Opening its page does, so a pane restored after a restart says the
session is not running and waits for Enter.

In `boggart bmux`, **Ctrl-B U** asks for an address and opens a pane beside
the focused one (`@name` shows a session that is already running). From a
script:

```
boggart ctl new-split --browser docs --url http://localhost:5173/ right
boggart ctl attach --browser docs
```

Run in a terminal pane, those open the page beside the script that asked. A
script can then drive the page it put there, taking each reference from the
snapshot (`tests/browser_split.lua` does this in the terminal interface, with an
installed browser where there is one):

```
boggart ctl new-split --browser dev --url http://localhost:5173/ right
b() { boggart ctl browser --session dev "$@"; }
b open http://localhost:5173/
b snapshot -i                 # - textbox "Name" [ref=e1]   - button "Go" [ref=e2]
b fill e1 Ada
b click e2
b console                     # what the page logged
```

The pane follows: it shows what the script did to the page, and what the page
then did by itself, within about half a second. A pane in a hidden tab waits
until it is shown.

`localhost`, `127.*`, `[::1]` and `*.localhost` default to `http`, everything
else to `https`. Only `http`, `https` and `about:blank` open, an address with a
user name or password in it is refused, and text that is not an address is
refused rather than sent to a search engine. The `url` of a view is part of the
layout, so it is in every layout snapshot and saved session: keep secrets out
of its query string.

The page is shown as its accessibility snapshot, the text an agent reads. Keys
in the pane:

| key | |
|---|---|
| `o` | edit the address (Ctrl-U clears it, Enter opens it) |
| `b` / `f` / `r` | back, forward, reload |
| `u` | read the page again now |
| Tab / Shift-Tab, Enter | step through links, buttons and fields; use one (a field asks for its text) |
| `s` | press Enter in the page, to submit the field just filled |
| `/`, `n`, `N` | find in the page's text |
| `d` | devtools below the page: console, then network, then closed |
| `j` `k`, arrows, Space, PageUp/PageDown, `g` / `G`, wheel | scroll |

The pane reads the page again when an agent, a script or the page itself changed
it (at most twice a second, and never while you type an address or fill a
field). The control you selected stays selected while it is there. What a page
draws without changing its document, such as a canvas or a style sheet's
animation, does not count as a change. Programs can watch the same news at
`GET /browser/events`.

A click on the bar goes back, forward, reloads or edits the address; a click on
a control uses it. **Ctrl-B x** closes the tab and leaves the browser running;
**Ctrl-B X** stops the session after a `y`.

`lua/bmux/browserpane.lua` is the pane: state and lines of text, with the
browser verbs passed in as a function. It knows neither what draws it nor which
engine answers.

### In Studio

Studio shows the page itself. **+ Browser** in the Bmux toolbar of a
[joined layout](bmux-studio-layout.md) (or the command `bmux:new-browser`) asks
for an address, or `@name` for a session that is already running. The bar above
the page has back, forward, reload, the address, **Text** (the page as its
accessibility snapshot, with the keys of the table above) and **Console** (then
the network, then closed). A question the page asks is shown over it and answered
there.

A click on the page, or Enter, gives the page the keyboard. **Shift+Escape** takes
it back; the line below the page says who has it. While the page has it:

| macOS | elsewhere | |
|---|---|---|
| Cmd+L | Ctrl+L | the address |
| Cmd+R | Ctrl+R, F5 | reload |
| Cmd+[ and Cmd+] | Alt+Left, Alt+Right | back, forward |
| Cmd+F, Cmd+G, Cmd+Shift+G | Ctrl+F, Ctrl+G, Ctrl+Shift+G | find, next, previous |
| Cmd+Alt+I | Ctrl+Shift+I | console, network, closed |
| Cmd+C, Cmd+X, Cmd+V | Ctrl+C, Ctrl+X, Ctrl+V | the system's clipboard |

Copy takes the page's selection, but never from a password field. Studio's other
Cmd chords and all of Ctrl+Alt stay Studio's. A paste is at most 1 MB.

The page takes the size of the pane that was used last. A pane in a hidden tab,
beside a zoomed one or in another mode of Studio gets no pictures, and Chrome
makes none when nobody else watches.

What the pictures do not give: sound, the list of a `<select>` on macOS (type its
first letters, or use **Text**), the browser's context menu, the shape of the
pointer, and an input method's candidates at the page's cursor. A link that opens
a new tab opens it out of sight. [Why pictures](adr/studio-browser-pane.md), with
what they cost and what would change the choice.

## A remote machine's localhost (`remote`)

`open` with `remote=HOST` (`--remote HOST` on `ctl`) starts
`ssh -N -D 127.0.0.1:PORT -o ExitOnForwardFailure=yes -o BatchMode=yes -- HOST`
and points the browser at that SOCKS5 proxy with
`--proxy-bypass-list=<-loopback>`. Chrome resolves names on the proxy's side
for socks5, and the bypass rule stops it sending loopback addresses direct, so
`http://localhost:3000/` is the remote machine's dev server. The ssh client is
`$BOGGART_SSH` (else `ssh`) with your own config and keys; BatchMode means a
host that needs a password fails with ssh's message instead of hanging. The
host must not start with `-`. Closing the session stops its ssh. A session's
route is fixed when it opens: asking an open session for a different `remote`
is refused.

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

- The rendered page in the terminal interface, which shows its text. Headful
  mode (`headless = false`) opens a separate Chrome window.
- New tabs a page opens, drag and drop between Studio and a page, and the
  candidates of an input method at the page's cursor.
- Importing a real browser profile's cookies and history (BMUX-51).
