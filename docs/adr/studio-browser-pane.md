# ADR: Studio's browser pane draws pictures of the headless browser

## Status

Accepted, 2026-12-31. Made by the agent that built the pane, not by the
maintainer, and meant to be easy to undo: see "What undoing it takes".

## Context

A `browser` view in the shared layout names a browser session. The session is
an installed Chrome (or Chromium, Edge, Brave) that `boggart serve` runs
headless and drives over the DevTools protocol; an agent uses it through the
`browser` tool. The terminal interface shows the page as text. Studio showed a
notice, because it was not decided how a web page gets into an SDL window: link
an engine in, or show what another process draws.

What the pane has to do:

- show the page an agent is working on, not a second copy of it;
- lie in the tree of panes like any other view: under menus and dialogs, in
  tabs and splits, resized with them;
- take the pointer and the keyboard, and give the keyboard back;
- cost nothing while nobody looks at it;
- keep to the rule that Studio is a client of the serve like the others, with
  no route of its own ([t3-loop-home-surface.md](t3-loop-home-surface.md)).

## Decision

Neither engine nor window is embedded. Studio draws the pictures of the
headless browser that is already there.

The serve asks Chrome for a screencast and passes each JPEG on in an event
stream (`POST /browser/<session>/frames`). Studio decodes it on a worker thread
and draws it as an image in its own frame. Pointer, wheel, keys, composed text
and pasted text go back in batches (`POST /browser/<session>/input`). The page is
laid out in the size of the pane that was used last, and drawn at the screen's
pixels per point. [browser.md](../browser.md#the-page-as-pictures) has the format.

The order of drawing, the focus and the resizing are then Studio's own, because
there is only one window and one renderer. The two tests named below check them.

## Alternatives considered

None of these three was built. What is said of them is from how they work, not
from a measurement.

- **Link the Chromium Embedded Framework.** Its windowed mode puts a native
  child view over Studio's. Studio draws everything in one Metal or GL surface,
  so its menus and dialogs would come out under the page. Its windowless mode
  hands over pictures, as here, without the JPEG and with a shared texture. It
  is a second browser of several hundred megabytes to ship, sign and update on
  each platform, with helper processes and a message loop to join to Studio's,
  and boggart links nothing for the browser today.
- **Use the system's web view** (WKWebView, WebView2, WebKitGTK). Small, and
  the best at text input and video. It has the same trouble with what lies over
  it, is three programs instead of one, and on two of the three platforms is
  another engine than the one the agent drives. The person and the agent would
  look at two pages with two sets of cookies.
- **Put a real Chrome window over the pane.** No drawing and no input to write.
  It is another application's window: it covers Studio's menus, comes away when
  the window is moved or changes space, has its own focus, and placing it needs
  the accessibility permission on macOS.

## Evidence and limits

`tools/browserbench.lua` measures the whole path, from an event in Studio to the
present that shows its effect. Page of 1240 x 710 points, an Apple M5 Max with
other work on it (18 cores; load 51 at the start of the first column and 37 of the
second), Chrome 159, 60 samples for each latency and 5 seconds for each rate. Raw
output, with a second run:
[2026-12-31-studio-browser-pane.txt](../benchmarks/2026-12-31-studio-browser-pane.txt).

| | 1 pixel a point | 2 pixels a point |
|---|---|---|
| a page that animates | 60.0 pictures/s | 59.7 pictures/s |
| scrolling with the wheel | 38.7 pictures/s | 37.8 pictures/s |
| press to its effect on screen, median (p90) | 16.3 ms (17.9) | 35.3 ms (47.1) |
| key to its effect on screen, median (p90) | 17.4 ms (19.2) | 34.9 ms (37.1) |
| new size to a picture of it, median of 10 | 80 ms | 80 ms |
| CPU at rest: serve, Chrome, Studio | 0.6, 0.4, 1.8 % | 0.6, 1.2, 2.0 % |
| CPU animating: serve, Chrome, Studio | 3.8, 50, 32 % | 8.2, 153, 92 % |
| CPU scrolling: serve, Chrome, Studio | 7.8, 34, 25 % | 10, 87, 61 % |
| memory of Studio, at rest and animating | 96, 154 MB | 167, 270 MB |

CPU is of one core. Scrolling follows the view's own limit of 40 steps a second.
With a second viewer that reads nothing, the first keeps its 60 pictures a second
and the serve grows by about 6 MB; the serve holds one picture for each viewer
and drops the ones between. No pictures are made for a pane that is hidden, also
when the page animates.

A busy machine shows. At a load of about 110 the medians were 28 and 33 ms at one
pixel a point and 71 and 47 ms at two, and one phase of the animation at two
pixels a point fell to 18 pictures a second; a later phase of the same run was
back at 60, and ten shorter runs at a load of 53 to 103 kept between 55 and 60.

How sharp the text is was judged by eye from screenshots, at both sizes: it is
sharp at two pixels a point, because the page is drawn at that size and not
enlarged. It was not compared by number with a native window.

It is good enough for looking at a page, filling it in and reading it while an
agent works on it. It is not a browser to live in:

- **Cost.** A full pane animating at 2x takes about two and a half cores.
- **Video and sound.** The browser is started muted, and pictures come without a
  clock. Video was not measured, protected video not tried.
- **Selection.** The page's selection is drawn and Copy takes its text. There is
  no selection by the system, no lookup and no services menu.
- **Input methods.** Composed text reaches the page as it is composed, tested
  with the stand-in browser only. The list of candidates is not placed at the
  page's cursor.
- **What Chrome draws outside the page.** The list of a `<select>` does not
  appear on macOS: type its first letters, or use the text view. There is no
  context menu, and the pointer keeps Studio's shape.
- **New windows.** A link that opens a tab opens it where nobody sees it.
- **Not tried.** Drag and drop within a page, screen readers over the picture
  (the text view shows the accessibility tree), and Windows. Studio was measured
  with SDL's software renderer, not on a GPU.
- **Records.** The serve records control requests, about 11 KB each, kept without
  an end. For this input one record stands for half a minute of it, with the
  number of requests that came since the last. A record has the size of a request
  and never what was typed. The view sends at most 20 pointer moves and 40 steps
  of a drag or the wheel a second.

## What would change this

Any one of these is reason to go back to linking an engine, the windowless mode
of the Chromium Embedded Framework first:

- the pane is to be somebody's daily browser: video, sound, protected content;
- text input that needs the candidates at the cursor is a requirement;
- two and a half cores for an animated page is too much, and a faster hand-over
  than JPEG (a shared texture) is not to be had from an installed Chrome.

## What undoing it takes

The view kind, the address bar, the text view and the agent's session do not
depend on it. Removing `studio/data/core/browserview.lua` and its line in
`studio/data/core/bmuxlayout.lua` brings the notice back; `lua/browserlive.lua`
and its two routes are used by nothing else.

Tests: `tests/studio_browser_pane.lua` (menus over the page, dialogs, focus,
tabs, splits, resize, against a stand-in browser), `tests/studio_browser_real.lua`
(an installed Chrome at 2x: layout, pixels, a click, typing, the clipboard, the
wheel, a resize) and `tests/browser_live.lua` (the routes).
