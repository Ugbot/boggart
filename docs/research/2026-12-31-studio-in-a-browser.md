# Can Studio run in a browser page?

Spike for the public client only, 2026-12-31. Status: **measured; it runs. A
bounded follow-up is stated below, and whether to do it is the owner's choice.**

## Question

Studio is C on SDL3 with its interface in Lua. Can that same program run in a
browser page as a client of `boggart serve`? Which parts carry over, which work
only through the server, and which belong to a native window? The event loop,
fonts, input and network are the places it could fail. A page has no host file
system, no processes and no PTY, so those were expected to stop at the door.

This is an assessment, not a port. Nothing in the product changed.

## Answer

Yes, for the interface. All of Studio's C but one file compiles with Emscripten,
and the real shell, editor and Fleet view draw in a page in about 0.8 seconds
once the module is loaded. The blocking loop is not an obstacle: three ways of
running it all work. Over a small `fetch()` transport the Threads view and a
server terminal ran against an unchanged `boggart serve`.

What does not carry over is the agent that lives inside the window. It needs
processes, threads, git and sockets. In a page, Studio is a client of a serve or
it is an editor for files the browser holds.

Before anyone could rely on it, three gaps need work: composed text input
(Japanese, Chinese, Korean), the system clipboard, and a transport that does not
insist on a private Unix socket.

## Method

`tools/studio_web/build.sh` builds the page and `tools/studio_web/drive.mjs`
opens it in a headless browser, sends real mouse and key events and takes
captures. To repeat it:

```sh
git clone --branch 7.0.5 https://github.com/emscripten-core/emsdk && emsdk/emsdk install 7.0.5 && emsdk/emsdk activate 7.0.5
source emsdk/emsdk_env.sh
tools/studio_web/build.sh frame
node tools/studio_web/drive.mjs --chrome <chrome-headless-shell> --dir build-studio-web/frame/page --out shots
```

To open it on a serve, mount the page from an extension
([extending.md](../extending.md)) and add the serve's token to the address:

```lua
return function(bog)
  bog.events.on("serve:starting", function(_, d)
    d.control.static("/studio", "<OUT>/page", { public = true, page = "Studio" })
  end)
end
```

`http://127.0.0.1:<port>/studio/#token=<token>` then opens on Threads, and
`WEB.terminal("<directory>")` in Lua opens a shell. The other loops are built with
`build.sh asyncify`, `jspi` or `threads`.

| Piece | Version |
|---|---|
| Emscripten | 7.0.5 (clang 24.0.0git, Node 24.19.0), 2.0 GB installed |
| Browser | Chrome for Testing headless shell 150.0.7871.124 |
| Libraries | the repository's own pins: SDL 3.4.14, FreeType 2.14.3, HarfBuzz 14.4.0, Lua 5.5, libuv 1.52.1 |
| Machine | Intel Mac Pro, macOS 12.7, AMD FirePro D500 |

The native comparison is the same commit, Release build, on the same machine,
with SDL's `dummy` video driver, which means its software renderer. Nobody was
logged in at the screen, so there is no native GPU figure here.

Everything under "Measured" was run. "Read from the code" was not.

## Measured

### It compiles

The project's own `CMakeLists.txt` configures under `emcmake` unchanged. Of 767
build steps, 765 pass with `-D_GNU_SOURCE`; one C file fails, and the link waits
on it.

| Obstacle | What it needs |
|---|---|
| `src/lserve.c:1266` calls `getpeereid` | nothing: a page cannot listen on a port, so the module is replaced by a stub |
| `src/vendor/libuv/src/unix/thread.c` calls `pthread_setname_np` | `-D_GNU_SOURCE`, and two empty functions at link |
| libuv does not know the system | its own `posix-poll.c` backend, plus about ten functions (memory, uptime, CPU list) that answer "none" |

With `web_stubs.c` (60 lines) nothing is left undefined.

### Three event loops work

Studio's `core.run()` (`studio/data/core/init.lua:1183`) blocks: it draws, then
waits for an event or a deadline. A page must return to the browser every frame.

| Variant | Change to Studio | Module | gzip | Ready after | Idle, main thread |
|---|---|---:|---:|---:|---:|
| `frame`: the browser calls one frame at a time | a different `main`, no Lua change | 16.4 MB | 5.3 MB | 0.77 s | 5.6 % |
| `asyncify`: the loop suspended by rewriting the module | none | 19.8 MB | 6.2 MB | 1.10 s | 2.6 % |
| `jspi`: the loop suspended by the browser | none | 16.5 MB | 5.3 MB | 0.75 s | 1.8 % |

The three draw the same pixels: the first frame of `asyncify`, and the editor
after typing in all three, are identical to `frame`.

- `frame` needs no suspension because `core.step()` is already one frame and
  `run_threads` already returns when it next wants to run. Lua coroutines are not
  C stacks, so none has to survive a return to the browser. It costs more at rest
  only because it runs every frame; it could skip frames until something is due.
- `jspi` needs WebAssembly exceptions for Lua's `longjmp`, since a JavaScript
  frame on the stack cannot be suspended. MDN's data lists it from Chrome 137,
  Firefox 153 and Safari 27. Only Chrome was run. The JavaScriptCore of macOS
  26.6 does not have it.
- "Ready" counts from the page's first script with the files on the same machine.
  A download of 5.3 MB comes on top.

`frame` is the one to build on. It needs nothing beyond WebAssembly and WebGL 2, is
no larger, and does not depend on suspending C.

### Studio's frame, native and in the page

At 1280x800 with the same project, the layout is the same. Outside the Welcome
column no pixel differs by more than 3 of 255. In that column the text sits one
pixel to the right in the page, and the data directory it prints differs.

| 200 redraws, 4,000-line file | Native, software renderer | Page, Metal | Page, software GL |
|---|---:|---:|---:|
| nothing moving, median | 1.6 ms | 2.1 ms | 2.1 ms |
| scrolling three lines a frame, median | 10.1 ms | 5.5 ms | 5.9 ms |
| scrolling, 95th percentile | 12.5 ms | 6.3 ms | 7.2 ms |
| a plain Lua loop, 20 million turns | 264 ms | 608 ms | 713 ms |

These are main-thread times, and the renderers differ, so only the last row
compares like with like: Lua runs at a bit under half native speed. A frame still
fits well inside 16 ms. The baked fonts, FreeType rasterising and glyph
atlas work as they are, and a pixel density of 2 gives a sharp 2560x1600 canvas.

### What the native modules do in a page

`bog` boots in `embedded` mode with the real SQLite, so every module opens. What
each does when called, in the `frame` build:

| Module | In a page |
|---|---|
| `db` (SQLite), `json_c`, plain file calls | work; files live in memory and go when the page does |
| `repo`, `hash_c`, `obs`, `frame`, `planner_c` | open; plain C with nothing to block them, but not exercised beyond start-up |
| `swarm` (the journal) | its writer thread cannot start (`src/jwriter.c:302`), so it writes on the main thread |
| `terminal` | the emulator is plain C; `terminal.open` fails cleanly, as there is no PTY |
| `sys.exec`, `system.exec`, `uv.spawn` | fail cleanly: `ENOSYS: function not implemented`. `git` and stdio `mcp` start processes the same way (`src/lgit.c`, `src/lmcp.c`) |
| `worker`, `uv.new_thread` | fail cleanly: `thread creation failed` |
| `uv` file watches | none; Studio already falls back to scanning |
| `http` (curl) | cannot connect. `http.begin` says so at once; `http.request` holds the page for its whole timeout |
| `serve` | stubbed: a page cannot listen |

Two failures are not clean, and a port has to design them out:

- **Any asynchronous libuv file call ends the page.** libuv's thread pool calls
  `abort()` when it cannot start a thread (`src/vendor/libuv/src/threadpool.c:246`).
  One `uv.fs_stat` with a callback did it, and `lua/watch.lua:115` makes that call.
- **`uv.run("once")` spins.** `poll` returns at once in a page, so a 200 ms timer
  took 132,849 turns of the loop with the page frozen. Studio's own frame uses
  `nowait` and is safe. `lua/sched.lua:366` and `lua/proc.lua:166` are not.

A build with threads clears the first: `worker.spawn`, `uv.new_thread` and
asynchronous file calls all worked. It does not clear the second. It also needs a
page served with `Cross-Origin-Opener-Policy` and `Cross-Origin-Embedder-Policy`,
and without them it does not start. `boggart serve` cannot send those today.

### Input and windows

| | In a page |
|---|---|
| Keys, mouse, control shortcuts, find-file, editing | work |
| Window resize, pixel density | work |
| Dropping a file | works: it is copied into the page's memory and opened |
| Composed text (an input method) | **lost**: the text never reaches Studio |
| Clipboard | **private to the page**: neither copy nor paste reaches the system's |
| Quit with unsaved files (`system.show_confirm_dialog`) | **freezes the `frame` build**, as SDL waits in a loop for the answer |
| Pop-out window | reports success, then draws over the main canvas and throws |

### What `boggart serve` gives a page today

Checked with curl and from the page, against a serve from the same commit with a
scratch home and the repository's stand-in model
(`tests/fixtures/http/messages_server.py`).

| Request | Answer |
|---|---|
| token, same origin | 200 |
| no token | 401 |
| token, another origin, or `https` for the same host | 403, `src/lserve.c:998` |
| `OPTIONS` preflight | 403; no `Access-Control-*` header exists |
| `GET` with `?token=` | 401; only a WebSocket upgrade may carry it there |
| event stream | works through `fetch`; `EventSource` cannot send the token |
| public static mount, no token | 200 |
| a static file over 4 MiB | 413, `lua/control.lua:101` |

So a page has to come from the serve it talks to, and it can: a public mount
([control-surfaces.md](../control-surfaces.md)) carried this one. The module went
in five parts to pass the 4 MiB limit. Mounts send no compressed form, so all
16.4 MB crosses the network.

`tools/studio_web/transport_web.lua` (102 lines) keeps the contract of
`lua/terminal/transport.lua` and reuses its event-stream parser. With it, and with
Studio's own views unchanged:

- **Threads**: the live feed opened, a thread was created and prompted, its row
  followed the turn as events arrived, the write it asked for was allowed from the
  Asks tab, and Review showed the new file's diff. The script called the view's own
  methods for this and did not click its buttons.
- **A terminal**: Studio opened a shell on the server, showed it, took control of
  it, and ran a command typed at the keyboard. The PTY was the server's.

![Studio's Threads view in a browser page, reviewing a file the thread wrote](../images/studio-in-a-browser-review.png)

`lua/terminal/client.lua:16` accepts only a private Unix socket. The probe gets
past it by faking one file name. A real client needs that check to have a second,
honest form.

## Read from the code, not run

- The browser keeps some shortcuts for itself, such as closing a tab or opening a
  window. Studio binds several of them (`studio/data/core/keymap.lua`).
- A canvas has no accessibility tree, so a screen reader finds nothing in it.
  Find-in-page and the browser's own text selection do not work on it either.
- SDL reads typed text from `keypress` and ignores composition events, which is
  why input methods fail; dead keys should fail the same way. It has no clipboard
  or second-window support on this platform (`src/video/emscripten` in SDL 3.4.14).
- Chromium browsers can hand a page a folder that a person picks. That interface is
  asynchronous and Studio's file calls are not, so using it would take a layer of
  its own.
- `lserve.c` implements WebSocket, but no route in this repository uses it. Event
  streams and requests are enough for what was tried.

## Capability matrix

**Portable**: runs in a page as it is. **Through serve**: runs in a page if its
data comes over the HTTP contract. **Native only**: needs the host. File names
without a folder are in `studio/data/core`. Rows marked "run here" were run in the
page; the rest are from reading the code.

| Surface | Where it lands | Why, and where |
|---|---|---|
| Shell, menus, layout, command box, status bar | portable | run here; Lua over `renderer`: `studio/data/core/rootview.lua`, `studio/data/shell/` |
| Editor: text, syntax, folds, vim keys, undo, minimap | portable | typing, syntax and minimap run here; `docview.lua`, `doc/`, `studio/data/plugins/minimap.lua` |
| Markdown, diagrams, diffs, sketches | portable | `markdownview.lua`, `diagram.lua`, `diff.lua` |
| Fonts, shaping, emoji | portable | Latin text run here; baked into the binary; `studio/src/assets.c`, FreeType and HarfBuzz |
| Opening and saving project files | native only | `io.open` in `doc/init.lua:106`; a page has only files dropped or fetched into it. A thread's files can be read through serve |
| File tree, project search, reload on change | native only | scan and watch the host's disk; `init.lua`, `studio/data/plugins/treeview.lua`, `projectsearch.lua` |
| Git gutter | native only | `sys.exec` of git; `studio/data/plugins/gitgutter.lua:72`. Thread diffs come through serve |
| Chat in the window (Agent) | native only | the turn runs in this process: `bog.api.run_on`, `agentview.lua:750`. A page's chat is a thread |
| Threads: prompt, queue, steer, approve, review, commit | through serve | `threadsview.lua`, `threadstore.lua`; run here from a new thread to its diff |
| Inbox and approvals | through serve | `GET /approvals`; its local half (`bog.approvals`) has nothing to show |
| Goals | through serve | `/goals`; `goalsview.lua` |
| Fleet | native only today | `swarmview.lua` reads the scheduler in this process (`bog.sched`). It drew, empty. The server has `/fleet` and `/agents`, so it could be moved |
| Terminal pane, server-owned | through serve | `terminalattach.lua`, `lua/terminal/remote.lua`; run here |
| Terminal pane, local | native only | `openpty`, `forkpty`; `src/bpty.c:353` |
| Bmux layout: tabs, splits, shared panes | through serve | `/layout`; `bmuxlayout.lua`. Not run here |
| Starting a project server | native only | spawns `boggart serve`; `bmuxlocal.lua` |
| Browser pane | neither | Studio shows only a notice for it (`bmuxlayout.lua:52`). The browser it names is driven over a pipe by the host (`lua/browser.lua:271`) |
| Settings: theme, fonts, keys | portable | kept in page memory unless storage is added |
| Settings: models and API keys | native only | keys are held by `src/lauth.c` on the host and should stay there; `/models` covers the choice of model |
| Library: tools, memory, integrations | native only today | `libraryview.lua` reads `bog.*`; `/tools` and `/integrations` cover part, memory has no route |
| Story | native only | local store and files, `storyview.lua`; no route |
| Tracker | native only today | `trackerview.lua` reads the local store; `/tracker` can read, not write |
| System notifications | native only | `osascript` or `notify-send`; `lua/notifier.lua:230`. A page could use the browser's own |
| Voice | native only | host audio and a worker thread; `src/lvoice.c:1482` |
| Clipboard | needs a bridge | SDL's stays in the page; `studio/src/api/system.c:586` |
| Drag and drop | portable | run here |
| Input methods | needs a bridge | SDL's events never arrive; `studio/src/api/system.c:237` |
| Pop-out windows | native only | one canvas is one window; `popout.lua:70` |

## A bounded follow-up, if one is wanted

**A page for threads and server terminals, served by `boggart serve`, built from
Studio's own views.** The evidence supports this and nothing wider.

| Step | Size (an estimate) |
|---|---|
| Split `core.run()` so a host can call one frame; native keeps its loop | about 20 lines of Lua |
| A CMake option for the page, from `build.sh`, and a page `main` | about 250 lines, mostly in the probe already |
| The `fetch` transport, and a same-origin form in `terminal/client.lua` | about 200 lines, mostly in the probe already |
| Hidden text field for composed text, clipboard both ways | about 200 lines of C and JavaScript; the riskiest step |
| Hide what a page cannot do; refuse quit, pop-out and asynchronous file calls | about 150 lines of Lua |
| Tests: the views' existing suites, plus one headless run of the page | about 200 lines |

It would not run an agent in the page, open the host's files, start a process or
a local terminal, run voice, open second windows, work offline, or support a
serve on another origin. It would not need a change to serve: the module can go in
parts. Compression, or a higher limit for mounts, would be a separate and useful
change.

Two things to settle before starting:

- [The home-surface decision](../adr/t3-loop-home-surface.md) (proposed) says a
  web client is built outside this repository. This page would be inside it.
- A build with Emscripten is one more toolchain to keep working. An SDL, libuv or
  Emscripten upgrade can break it, and no test here would notice until one is added.

### The alternative: an ordinary web client over the same contract

| | Studio in a page | A web client over serve's contract |
|---|---|---|
| Server work | none | none; same routes, same origin rule |
| First load | 5.3 MB compressed, 16.4 MB from a mount today | set by its author; tens or hundreds of KB is usual |
| Views to write | none for threads, review and terminals | all of them. Studio's Threads view, store and client are 1,650 lines of Lua |
| Terminal | Studio's own | draw the cells the server sends, or use a terminal library |
| Text input, clipboard, selection, find | to be bridged, never complete | the browser's own |
| Screen readers, phones | no | yes, with ordinary care |
| Looks and behaves like Studio | exactly | only as far as it is made to |
| Upkeep | one interface, two builds | two interfaces, one contract |

Studio in a page is the cheaper way to the interface that already exists, for
someone at a desk. A web client is the better way to reach a phone, a screen
reader or a slow link, and the contract for it is already there.

## Not checked

- Any browser but Chrome 150, and any phone. Firefox and Safari were not run.
- A native frame drawn by the GPU, or on Retina hardware.
- Committing, pushing, queueing, steering and the timeline from the page.
- The confirm dialog under `jspi` or `asyncify`, where SDL should be able to wait.
- After an uncaught Lua error, the `asyncify` page stopped answering. It happened
  once, and the cause was not looked for.
- Files kept across reloads. Emscripten has storage for this; it was not tried.
- A long session: memory growth, a sleeping tab, a lost connection.

## Found on the way

Moving the pointer over the Threads view raises an error in native Studio too.
`threadsview.lua:63` keeps the review position in `self.cursor`, a table, and
`rootview.lua:472` passes that field to `system.set_cursor` as the pointer's name.
Not fixed here.
