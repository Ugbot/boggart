/*
 * termctl.c -- see termctl.h for the API and the ownership model.
 *
 * A single-instance, hand-rolled terminal-control layer:
 *   - termios raw mode + alternate screen + hidden cursor, restored on
 *     shutdown, atexit, and via signal handlers (crash-safe tty).
 *   - a double-buffered cell grid; tc_flush diffs and emits only deltas.
 *   - one-poll-per-call non-blocking input with ANSI escape decoding.
 *
 * C11 + POSIX, libuv and the shared Unicode tables.
 */
#define _GNU_SOURCE
#include "termctl.h"
#include "bunicode.h"
#include "btunicode.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "uv.h"

/* ------------------------------------------------------------------ cell -- */
/* Fields are compared explicitly (never memcmp) so struct padding cannot
 * produce phantom diffs. fg/bg are int32_t to carry the -1 "default" sentinel
 * and 24-bit TC_RGB values alongside palette indices.
 * A cell with ch == 0 is a wide continuation owned by the cell to its left.
 * Single scalars are inline; longer clusters share an immutable payload
 * between front/back buffers until repaint, clear, resize or shutdown. */
typedef struct {
    size_t refs, length;
    char text[];
} tc_cluster;
typedef struct {
    uint32_t ch;    /* Unicode scalar; ' ' when blank; 0 = wide continuation */
    tc_cluster *cluster; /* shared immutable UTF-8 for multiple scalars */
    int32_t  fg;    /* 0..255 palette index, TC_RGB value, or -1 = default   */
    int32_t  bg;
    uint8_t  attr;  /* TC_* bitflags                                         */
    uint8_t  width; /* explicit source width; 0 for continuation */
} tc_cell;

static int cell_eq(const tc_cell *a, const tc_cell *b) {
    if (a->ch != b->ch || a->fg != b->fg || a->bg != b->bg ||
        a->attr != b->attr || a->width != b->width) return 0;
    if (a->cluster == b->cluster) return 1;
    return a->cluster && b->cluster &&
           a->cluster->length == b->cluster->length &&
           !memcmp(a->cluster->text, b->cluster->text, a->cluster->length);
}

static void release_cell(tc_cell *c) {
    if (c->cluster && !--c->cluster->refs) free(c->cluster);
    c->cluster = NULL;
}
static void copy_cell(tc_cell *dst, const tc_cell *src) {
    if (src->cluster) src->cluster->refs++;
    release_cell(dst);
    *dst = *src;
}
static void free_grid(tc_cell *grid, size_t length) {
    if (grid) for (size_t i = 0; i < length; i++) release_cell(&grid[i]);
    free(grid);
}

/* ----------------------------------------------------------------- state -- */
static struct {
    int              inited;
    int              infd, outfd;
    int              tty_in, tty_out;    /* isatty() results                 */
    int              raw_active;         /* termios was switched to raw      */
    struct termios   orig;               /* saved cooked-mode settings       */

    int              w, h;
    tc_cell         *front, *back;       /* w*h cells each                    */

    /* output assembly buffer (one write() per flush) */
    char            *ob;
    size_t           oblen, obcap;

    /* input buffer: bytes read but not yet parsed into events */
    unsigned char    inbuf[4096];
    int              inlen;
    int              eof;                /* stdin reached EOF                */
    int              pasting;            /* inside ESC[200~ ... ESC[201~     */
    char            *paste;
    size_t           pastelen, pastecap;

    volatile sig_atomic_t resized;       /* SIGWINCH flag                    */

    /* When attached to a uv loop, stdin is a handle on that loop: its
     * callback reads bytes into inbuf and, by firing, wakes whatever uv.run the
     * front end is asleep in. tc_poll then stops owning the fd -- it only parses
     * what the callback has buffered. This is what lets the cTUI sleep in ONE
     * uv.run for keyboard AND http AND timers, instead of polling.
     *
     * A terminal is read through a uv_tty (BSWARM-90): libuv reopens the tty
     * as a fresh file description and makes only that one non-blocking, so
     * stdout -- which shares fd 0's description -- stays blocking and the
     * shell never inherits a non-blocking tty. Anything else on stdin (a pipe
     * in a test) keeps the uv_poll + read() path. */
    /* Heap handles, each freed by its close callback: the editor round trip
     * (tc_shutdown, $EDITOR, tc_init + attach) re-attaches before the loop
     * has run the previous handles' closes, and a handle's memory must not
     * be initialised again while it is still on the loop's closing list. */
    uv_tty_t        *stdin_tty;
    uv_poll_t       *stdin_poll;
    int              use_tty;      /* attached through stdin_tty, not stdin_poll */
    int              read_paused;  /* uv_read_stop'd because inbuf was full      */
    uv_timer_t      *escape_timer; /* armed only for an incomplete ESC sequence */
    int              escape_waiting, escape_expired;
    int              attached;
    int              saved_infl;  /* infd's O_NONBLOCK state before we attached  */
    int              title_pushed; /* tc_title saved the terminal's title (XTWINOPS 22) */
    int              truecolor;    /* emit TC_RGB as 38;2 rather than quantise   */
} T;

/* =====================================================================
 * Low-level tty writes (used from normal code AND signal handlers, so
 * they must stay write(2)-only and allocation-free).
 * ===================================================================== */
static void raw_write(const char *s, size_t n) {
    while (n) {
        ssize_t k = write(T.outfd, s, n);
        if (k < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                /* The tty is non-blocking -- uv_poll set it so when stdin went on
                 * the loop, and stdin/stdout share one file description, so a big
                 * frame's write() can return short here. Wait for the tty to drain
                 * and finish the write rather than dropping the tail (which would
                 * leave the bottom of the screen -- status + input -- unpainted).
                 * poll(2) is async-signal-safe, so this is fine on the signal path. */
                struct pollfd pfd;
                pfd.fd = T.outfd; pfd.events = POLLOUT; pfd.revents = 0;
                if (poll(&pfd, 1, 2000) <= 0) break; /* dead tty: give up rather than hang */
                continue;
            }
            break;
        }
        s += k;
        n -= (size_t)k;
    }
}
static void raw_str(const char *s) { raw_write(s, strlen(s)); }

/* Sequences */
#define SEQ_ALT_ON   "\x1b[?1049h"
#define SEQ_ALT_OFF  "\x1b[?1049l"
#define SEQ_CUR_HIDE "\x1b[?25l"
#define SEQ_CUR_SHOW "\x1b[?25h"
#define SEQ_CLEAR    "\x1b[2J\x1b[H"
#define SEQ_SGR_RST  "\x1b[0m"
#define SEQ_MOUSE_ON  "\x1b[?1000h\x1b[?1006h"
#define SEQ_MOUSE_OFF "\x1b[?1006l\x1b[?1000l"
#define SEQ_FOCUS_ON  "\x1b[?1004h"
#define SEQ_FOCUS_OFF "\x1b[?1004l"
#define SEQ_PASTE_ON  "\x1b[?2004h"
#define SEQ_PASTE_OFF "\x1b[?2004l"

/* Async-signal-safe terminal restore. Safe to call more than once. */
static void restore_tty(void) {
    if (T.tty_out) {
        raw_str(SEQ_SGR_RST);
        raw_str(SEQ_MOUSE_OFF);
        raw_str(SEQ_FOCUS_OFF);
        raw_str(SEQ_PASTE_OFF);
        raw_str(SEQ_CUR_SHOW);
        raw_str(SEQ_ALT_OFF);
        /* give back the title tc_title replaced */
        if (T.title_pushed) { raw_str("\x1b[23;0t"); T.title_pushed = 0; }
    }
    if (T.raw_active) {
        tcsetattr(T.infd, TCSANOW, &T.orig);
        /* Going back to canonical mode, BSD kernels set PENDIN ("retype the
         * pending input") in the tty's flags, and only a look at the input
         * queue clears it. A uv_poll left registered on the fd used to do
         * that look by accident; the uv_tty is closed first, so ask for the
         * queue length here, or the shell gets back flags that differ from
         * the ones it had (bmux_ctui compares `stty -g`). */
        int pending = 0;
        ioctl(T.infd, FIONREAD, &pending);
        T.raw_active = 0;
    }
}

/* ============================================================= signals == */
void (*tc_before_death)(void) = NULL;

static void on_signal(int sig) {
    if (sig == SIGWINCH) {
        T.resized = 1;
        return;
    }
    /* Termination / crash: put the tty back, then die with the default
     * disposition so the exit status reflects the signal. */
    /* First: restoring waits for a terminal that has stopped reading. */
    if (tc_before_death) tc_before_death();
    restore_tty();
    signal(sig, SIG_DFL);
    raise(sig);
}

/* Crash signals CHAIN: put the tty back, then hand the original signal --
 * siginfo and all, so the fault address survives -- to whatever handler was
 * there before us (boggart's crash reporter, src/bogcrash.c), and only fall
 * back to the default action when there was none. Replacing it outright
 * meant a crash in the TUI produced no report at all (BOG-9). */
static struct sigaction prev_crash[NSIG];
static void on_crash_signal(int sig, siginfo_t *info, void *uctx) {
    restore_tty();
    struct sigaction *p = (sig > 0 && sig < NSIG) ? &prev_crash[sig] : NULL;
    if (p && (p->sa_flags & SA_SIGINFO) && p->sa_sigaction) {
        p->sa_sigaction(sig, info, uctx);
        return;
    }
    if (p && !(p->sa_flags & SA_SIGINFO) && p->sa_handler != SIG_DFL && p->sa_handler != SIG_IGN && p->sa_handler) {
        p->sa_handler(sig);
        return;
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void install_signals(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);

    /* SIGWINCH must interrupt poll() (no SA_RESTART) so a resize is noticed. */
    sa.sa_flags = 0;
    sigaction(SIGWINCH, &sa, NULL);

    int fatal[] = { SIGINT, SIGTERM, SIGHUP, SIGQUIT };
    for (size_t i = 0; i < sizeof(fatal) / sizeof(fatal[0]); i++)
        sigaction(fatal[i], &sa, NULL);

    struct sigaction cs;
    memset(&cs, 0, sizeof(cs));
    cs.sa_sigaction = on_crash_signal;
    cs.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&cs.sa_mask);
    int crash[] = { SIGSEGV, SIGBUS, SIGABRT, SIGFPE, SIGILL, SIGTRAP };
    for (size_t i = 0; i < sizeof(crash) / sizeof(crash[0]); i++)
        sigaction(crash[i], &cs, &prev_crash[crash[i]]);

    /* Never die from writing to a closed pipe; we handle short writes. */
    signal(SIGPIPE, SIG_IGN);
}

static void atexit_handler(void) { tc_shutdown(); }

/* ============================================================ geometry == */
static void query_size(int *w, int *h) {
    struct winsize ws;
    if (T.tty_out && ioctl(T.outfd, TIOCGWINSZ, &ws) == 0 &&
        ws.ws_col > 0 && ws.ws_row > 0) {
        *w = ws.ws_col;
        *h = ws.ws_row;
    } else {
        *w = 80;
        *h = 24;
    }
}

static void blank_cell(tc_cell *c) {
    release_cell(c);
    c->ch = ' ';
    c->fg = -1;
    c->bg = -1;
    c->attr = 0;
    c->width = 1;
}

/* (Re)allocate the grid to w*h. front is filled with an impossible sentinel so
 * the next flush repaints every cell; back is filled with blanks. */
static int alloc_grid(int w, int h) {
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    size_t n = (size_t)w * (size_t)h;
    if (n > SIZE_MAX / sizeof(tc_cell)) return -1;
    tc_cell *nf = (tc_cell *)calloc(n, sizeof(tc_cell));
    tc_cell *nb = (tc_cell *)calloc(n, sizeof(tc_cell));
    if (!nf || !nb) {
        free(nf);
        free(nb);
        return -1;
    }
    free_grid(T.front, (size_t)T.w * (size_t)T.h);
    free_grid(T.back, (size_t)T.w * (size_t)T.h);
    T.front = nf;
    T.back = nb;
    T.w = w;
    T.h = h;
    for (size_t i = 0; i < n; i++) {
        T.front[i].ch = 0xFFFFFFFFu; /* sentinel: forces full repaint */
        T.front[i].fg = T.front[i].bg = -2;
        T.front[i].attr = 0xFF;
        blank_cell(&T.back[i]);
    }
    return 0;
}

/* Called from tc_poll after a SIGWINCH. Resizes the grid if needed. */
static void update_size(void) {
    int w, h;
    query_size(&w, &h);
    if (w != T.w || h != T.h)
        alloc_grid(w, h); /* on OOM the old grid is kept */
}

/* ============================================================ utf-8 ===== */
/* Number of bytes in the UTF-8 sequence introduced by lead byte c (1..4);
 * 1 for an invalid lead so we can resync on a replacement char. */
static int utf8_len(unsigned char c) {
    if (c < 0x80) return 1;
    if ((c & 0xE0) == 0xC0) return 2;
    if ((c & 0xF0) == 0xE0) return 3;
    if ((c & 0xF8) == 0xF0) return 4;
    return 1;
}

/* Decode exactly `len` bytes (as returned by utf8_len) into a scalar. */
static uint32_t utf8_decode(const unsigned char *b, int len) {
    uint32_t cp;
    switch (len) {
        case 2:
            if ((b[1] & 0xC0) != 0x80) return 0xFFFD;
            cp = ((uint32_t)(b[0] & 0x1F) << 6) | (b[1] & 0x3F);
            return cp < 0x80 ? 0xFFFD : cp;
        case 3:
            if ((b[1] & 0xC0) != 0x80 || (b[2] & 0xC0) != 0x80) return 0xFFFD;
            cp = ((uint32_t)(b[0] & 0x0F) << 12) |
                 ((uint32_t)(b[1] & 0x3F) << 6) | (b[2] & 0x3F);
            return cp < 0x800 ? 0xFFFD : cp;
        case 4:
            if ((b[1] & 0xC0) != 0x80 || (b[2] & 0xC0) != 0x80 ||
                (b[3] & 0xC0) != 0x80)
                return 0xFFFD;
            cp = ((uint32_t)(b[0] & 0x07) << 18) |
                 ((uint32_t)(b[1] & 0x3F) << 12) |
                 ((uint32_t)(b[2] & 0x3F) << 6) | (b[3] & 0x3F);
            return (cp < 0x10000 || cp > 0x10FFFF) ? 0xFFFD : cp;
        default:
            return b[0];
    }
}

static int utf8_encode(uint32_t cp, char *out) {
    if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) cp = 0xFFFD;
    if (cp < 0x80) {
        out[0] = (char)cp;
        return 1;
    } else if (cp < 0x800) {
        out[0] = (char)(0xC0 | (cp >> 6));
        out[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        out[0] = (char)(0xE0 | (cp >> 12));
        out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    } else {
        out[0] = (char)(0xF0 | (cp >> 18));
        out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[3] = (char)(0x80 | (cp & 0x3F));
        return 4;
    }
}

/* ============================================================ wcwidth === */
int tc_wcwidth(uint32_t cp) {
    return bunicode_width(cp);
}

/* ============================================================ painting == */
void tc_size(int *w, int *h) {
    if (w) *w = T.w;
    if (h) *h = T.h;
}

void tc_request_resize(void) { T.resized = 1; }

/* The on-screen (front) buffer as UTF-8, one row per line, into `out`
 * (NUL-terminated, at most cap bytes). Exactly what the terminal is showing, for
 * tests and verification. Returns the byte length written. */
size_t tc_snapshot_size(void) {
    size_t n = 0;
    if (!T.front) return 0;
    for (int y = 0; y < T.h; y++) {
        for (int x = 0; x < T.w; x++) {
            tc_cell *c = &T.front[y * T.w + x];
            if (!c->ch) continue;
            char scalar[4];
            n += c->cluster ? c->cluster->length : (size_t)utf8_encode(c->ch, scalar);
        }
        n++;
    }
    return n;
}

size_t tc_snapshot(char *out, size_t cap) {
    size_t o = 0;
    if (cap == 0 || !out) return 0;
    if (!T.front) { out[0] = '\0'; return 0; }
    for (int y = 0; y < T.h; y++) {
        for (int x = 0; x < T.w; x++) {
            tc_cell *c = &T.front[y * T.w + x];
            if (c->ch == 0) continue; /* right half of a wide glyph */
            char u[4];
            size_t n = c->cluster ? c->cluster->length : (size_t)utf8_encode(c->ch, u);
            if (n >= cap - o) goto done;
            memcpy(out + o, c->cluster ? c->cluster->text : u, n);
            o += n;
        }
        if (o + 1 >= cap) goto done;
        out[o++] = '\n';
    }
done:
    out[o] = '\0';
    return o;
}

void tc_clear(void) {
    if (!T.back) return;
    size_t n = (size_t)T.w * (size_t)T.h;
    for (size_t i = 0; i < n; i++) blank_cell(&T.back[i]);
}

/* Clear the complete owner of either half, including a wide glyph to the
 * right of a new wide write. No continuation may outlive its owner. */
static void erase_at(int x, int y) {
    int idx = y * T.w + x;
    if (!T.back[idx].ch && x > 0) blank_cell(&T.back[idx - 1]);
    if (T.back[idx].width == 2 && x + 1 < T.w) blank_cell(&T.back[idx + 1]);
    blank_cell(&T.back[idx]);
}

/* ---- colour ---- */
/* The six component levels of the xterm 6x6x6 colour cube (indices 16..231).
 * Not evenly spaced: xterm jumps 0->95 then steps by 40, so a nearest match by
 * value (rather than v/51) is what lands on the right cube cell. */
static const int CUBE[6] = {0, 95, 135, 175, 215, 255};

static int nearest_cube(int v) {
    int best = 0, bestd = 1 << 30;
    for (int i = 0; i < 6; i++) {
        int d = v - CUBE[i];
        if (d < 0) d = -d;
        if (d < bestd) { bestd = d; best = i; }
    }
    return best;
}

static int dist2(int r, int g, int b, int r2, int g2, int b2) {
    int dr = r - r2, dg = g - g2, db = b - b2;
    return dr * dr + dg * dg + db * db;
}

/* Choose between the best cube cell and the best grey-ramp step (232..255,
 * values 8 + 10*i) by true RGB distance: a near-grey the cube would quantise
 * badly reads correctly off the ramp, and vice versa. */
int tc_rgb_to_256(int r, int g, int b) {
    int ri = nearest_cube(r), gi = nearest_cube(g), bi = nearest_cube(b);
    int cube_idx = 16 + 36 * ri + 6 * gi + bi;
    int cube_d = dist2(r, g, b, CUBE[ri], CUBE[gi], CUBE[bi]);
    int ramp = ((r + g + b) / 3 - 8 + 5) / 10;
    if (ramp < 0) ramp = 0;
    if (ramp > 23) ramp = 23;
    int gv = 8 + 10 * ramp;
    return dist2(r, g, b, gv, gv, gv) < cube_d ? 232 + ramp : cube_idx;
}

static int valid_colour(int c) {
    if (c >= -1 && c <= 255) return c;
    if ((c & ~0xffffff) == TC_RGB_FLAG) return c;
    return -1;
}

/* Front cells keep their colour values across a truecolor switch, so without
 * this the diff would see nothing to repaint and the old encoding would stay
 * on screen. */
static void invalidate_front(void) {
    if (!T.front) return;
    size_t n = (size_t)T.w * (size_t)T.h;
    for (size_t i = 0; i < n; i++) T.front[i].fg = -2;
}

int tc_truecolor(int on) {
    if (on >= 0 && !!on != T.truecolor) {
        T.truecolor = !!on;
        invalidate_front();
    }
    return T.truecolor;
}

int tc_put_cluster(int x, int y, const char *text, size_t length, int width,
                   int fg, int bg, int attr) {
    if (!T.back || x < 0 || y < 0 || x >= T.w || y >= T.h) return 0;
    if (!text || !length || length > LG_LIMIT * 4 || (width != 1 && width != 2)) return 0;
    const char *p = text, *end = text + length;
    bunicode_grapheme_state state = {0};
    btunicode_state native = {0};
    int uax_cluster = 1, native_cluster = 1;
    uint32_t first = 0;
    size_t scalars = 0;
    while (p < end) {
        uint32_t cp;
        const char *next = bunicode_utf8_next(p, end, &cp);
        char encoded[4];
        size_t n = bunicode_utf8_put(cp, encoded);
        if ((size_t)(next - p) != n || memcmp(p, encoded, n) ||
            cp < 32 || (cp >= 0x7f && cp <= 0x9f) || ++scalars > LG_LIMIT)
            return 0;
        int boundary = bunicode_grapheme_break(&state, cp);
        int native_boundary = btunicode_break(&native, cp);
        if (p != text) {
            if (boundary) uax_cluster = 0;
            if (cp <= 255 || native_boundary) native_cluster = 0;
            if (!uax_cluster && !native_cluster) return 0;
        }
        if (p == text) first = cp;
        p = next;
    }
    tc_cluster *cluster = NULL;
    if (scalars > 1) {
        cluster = malloc(sizeof(*cluster) + length);
        if (!cluster) return 0;
        cluster->refs = 1;
        cluster->length = length;
        memcpy(cluster->text, text, length);
    }
    fg = valid_colour(fg);
    bg = valid_colour(bg);
    int idx = y * T.w + x;
    erase_at(x, y);
    int clipped = width == 2 && x + 1 == T.w;
    if (width == 2 && !clipped) erase_at(x + 1, y);
    if (clipped) { free(cluster); cluster = NULL; first = ' '; width = 1; }
    T.back[idx].ch = first;
    T.back[idx].cluster = cluster;
    T.back[idx].width = (uint8_t)width;
    T.back[idx].fg = fg;
    T.back[idx].bg = bg;
    T.back[idx].attr = (uint8_t)attr;

    if (width == 2) {
            T.back[idx + 1].ch = 0; /* continuation marker */
            T.back[idx + 1].fg = fg;
            T.back[idx + 1].bg = bg;
            T.back[idx + 1].attr = (uint8_t)attr;
            T.back[idx + 1].width = 0;
    }
    return !clipped;
}

void tc_set(int x, int y, uint32_t cp, int fg, int bg, int attr) {
    /* Scalar convenience API: controls become a printable replacement. */
    if (cp < 32 || (cp >= 0x7f && cp <= 0x9f)) cp = 0xfffd;
    char text[4];
    size_t n = bunicode_utf8_put(cp, text);
    int width = tc_wcwidth(cp);
    (void)tc_put_cluster(x, y, text, n, width ? width : 1, fg, bg, attr);
}

int tc_puts(int x, int y, const char *s, int fg, int bg, int attr) {
    if (!s) return x;
    const char *end = s + strlen(s);
    while (s < end && x < T.w) {
        btunicode_text_cluster cluster;
        s += btunicode_text_next(s, (size_t)(end - s), true, &cluster);
        if (!cluster.width) continue;
        /* The SDK regards UTF-8 C1 values as printable. Do not emit these
         * control values to the host terminal. */
        uint32_t first;
        (void)bunicode_utf8_next(cluster.text, cluster.text + cluster.length, &first);
        if (first >= 0x7f && first <= 0x9f) continue;
        (void)tc_put_cluster(x, y, cluster.text, cluster.length, (int)cluster.width, fg, bg, attr);
        x += (int)cluster.width;
    }
    return x;
}

/* ---- output buffer helpers ---- */
static void ob_reset(void) { T.oblen = 0; }
static void ob_ensure(size_t extra) {
    if (T.oblen + extra <= T.obcap) return;
    size_t cap = T.obcap ? T.obcap : 4096;
    while (cap < T.oblen + extra) cap *= 2;
    char *p = (char *)realloc(T.ob, cap);
    if (!p) return; /* drop output rather than crash */
    T.ob = p;
    T.obcap = cap;
}
static void ob_mem(const char *p, size_t n) {
    ob_ensure(n);
    if (T.oblen + n > T.obcap) return;
    memcpy(T.ob + T.oblen, p, n);
    T.oblen += n;
}
static void ob_str(const char *s) { ob_mem(s, strlen(s)); }
static void ob_uint(unsigned v) {
    char tmp[12];
    int i = 12;
    tmp[--i] = (char)('0' + (v % 10));
    while ((v /= 10)) tmp[--i] = (char)('0' + (v % 10));
    ob_mem(tmp + i, (size_t)(12 - i));
}

/* One colour parameter group. base is 38 (fg) or 48 (bg); default is base+1. */
static void ob_colour(int c, unsigned base) {
    ob_str(";");
    if (c < 0) {
        ob_uint(base + 1);
        return;
    }
    ob_uint(base);
    if (c & TC_RGB_FLAG) {
        int r = (c >> 16) & 0xff, g = (c >> 8) & 0xff, b = c & 0xff;
        if (T.truecolor) {
            ob_str(";2;");
            ob_uint((unsigned)r); ob_str(";");
            ob_uint((unsigned)g); ob_str(";");
            ob_uint((unsigned)b);
            return;
        }
        c = tc_rgb_to_256(r, g, b);
    }
    ob_str(";5;");
    ob_uint((unsigned)c);
}

/* Emit a full SGR for (fg,bg,attr): reset, then attrs, then colours. */
static void ob_sgr(int fg, int bg, int attr) {
    ob_str("\x1b[0");
    if (attr & TC_BOLD) ob_str(";1");
    if (attr & TC_DIM) ob_str(";2");
    if (attr & TC_ITALIC) ob_str(";3");
    if (attr & TC_UNDERLINE) ob_str(";4");
    if (attr & TC_REVERSE) ob_str(";7");
    if (attr & TC_STRIKE) ob_str(";9");
    ob_colour(fg, 38);
    ob_colour(bg, 48);
    ob_str("m");
}

/* Cursor Position (1-based rows/cols). */
static void ob_cup(int x, int y) {
    ob_str("\x1b[");
    ob_uint((unsigned)(y + 1));
    ob_str(";");
    ob_uint((unsigned)(x + 1));
    ob_str("H");
}

void tc_flush(void) {
    if (!T.back || !T.front) return;
    ob_reset();

    int have_style = 0;
    int cur_fg = -999, cur_bg = -999, cur_attr = -1;
    int cx = -1, cy = -1; /* unknown cursor position */

    for (int y = 0; y < T.h; y++) {
        for (int x = 0; x < T.w; x++) {
            int idx = y * T.w + x;
            tc_cell *b = &T.back[idx];
            tc_cell *f = &T.front[idx];
            if (cell_eq(b, f)) continue;

            if (b->ch == 0) {
                /* wide continuation: drawn by its left neighbour */
                copy_cell(f, b);
                continue;
            }

            if (cx != x || cy != y) {
                ob_cup(x, y);
                cx = x;
                cy = y;
            }
            if (!have_style || b->fg != cur_fg || b->bg != cur_bg ||
                (int)b->attr != cur_attr) {
                ob_sgr(b->fg, b->bg, b->attr);
                cur_fg = b->fg;
                cur_bg = b->bg;
                cur_attr = b->attr;
                have_style = 1;
            }

            char utf[4];
            size_t n = b->cluster ? b->cluster->length : (size_t)utf8_encode(b->ch, utf);
            ob_mem(b->cluster ? b->cluster->text : utf, n);
            cx += b->width;
            copy_cell(f, b);
        }
    }

    if (T.oblen) {
        /* reset SGR so a subsequent partial frame starts clean */
        ob_str(SEQ_SGR_RST);
        raw_write(T.ob, T.oblen);
    }
}

/* ============================================================ input ===== */
static void inbuf_consume(int n) {
    if (n <= 0) return;
    if (n >= T.inlen) {
        T.inlen = 0;
        return;
    }
    memmove(T.inbuf, T.inbuf + n, (size_t)(T.inlen - n));
    T.inlen -= n;
}

static void set_key(tc_event *ev, int key) {
    ev->type = TCEV_KEY;
    ev->key = key;
}

static int paste_append(const void *s, size_t n) {
    if (n == 0) return 0;
    if (T.pastelen + n + 1 > T.pastecap) {
        size_t cap = T.pastecap ? T.pastecap * 2 : 4096;
        while (cap < T.pastelen + n + 1) cap *= 2;
        if (cap > 1024 * 1024) cap = 1024 * 1024;
        if (T.pastelen + n + 1 > cap) n = cap - T.pastelen - 1;
        char *p = (char *)realloc(T.paste, cap);
        if (!p) return -1;
        T.paste = p;
        T.pastecap = cap;
    }
    memcpy(T.paste + T.pastelen, s, n);
    T.pastelen += n;
    T.paste[T.pastelen] = 0;
    return 0;
}

const char *tc_paste_text(void) { return T.paste ? T.paste : ""; }
size_t      tc_paste_len(void)  { return T.pastelen; }

static void emit_paste(tc_event *ev) {
    ev->type = TCEV_PASTE;
    T.pasting = 0;
}

/* Map an xterm function/key number (the CSI ~ parameter) onto a logical key. */
static int tilde_key(int num) {
    switch (num) {
        case 1: case 7: return TCK_HOME;
        case 2:         return TCK_INSERT;
        case 3:         return TCK_DELETE;
        case 4: case 8: return TCK_END;
        case 5:         return TCK_PAGEUP;
        case 6:         return TCK_PAGEDOWN;
        case 11:        return TCK_F1;
        case 12:        return TCK_F2;
        case 13:        return TCK_F3;
        case 14:        return TCK_F4;
        case 15:        return TCK_F5;
        case 17:        return TCK_F6;
        case 18:        return TCK_F7;
        case 19:        return TCK_F8;
        case 20:        return TCK_F9;
        case 21:        return TCK_F10;
        case 23:        return TCK_F11;
        case 24:        return TCK_F12;
        default:        return TCK_NONE;
    }
}

static int letter_key(unsigned char f) {
    switch (f) {
        case 'A': return TCK_UP;
        case 'B': return TCK_DOWN;
        case 'C': return TCK_RIGHT;
        case 'D': return TCK_LEFT;
        case 'H': return TCK_HOME;
        case 'F': return TCK_END;
        case 'P': return TCK_F1;
        case 'Q': return TCK_F2;
        case 'R': return TCK_F3;
        case 'S': return TCK_F4;
        default:  return TCK_NONE;
    }
}

/* Find ESC [ 201 ~ in b[0..n). Returns start index or -1. */
static int find_paste_end(const unsigned char *b, int n) {
    for (int i = 0; i + 6 <= n; i++) {
        if (b[i] == 0x1b && b[i + 1] == '[' && b[i + 2] == '2' &&
            b[i + 3] == '0' && b[i + 4] == '1' && b[i + 5] == '~')
            return i;
    }
    return -1;
}

/* Parse a single event from the front of inbuf. Returns the number of bytes
 * consumed, or 0 if the buffer holds an incomplete sequence and we should wait
 * for more input (unless at EOF, in which case we always make progress).
 * A return > 0 with ev->type == TCEV_NONE means bytes were swallowed (paste
 * payload) without producing an event yet. */
static int parse_one(tc_event *ev) {
    unsigned char *b = T.inbuf;
    int n = T.inlen;
    if (n == 0) return 0;

    /* ---- bracketed paste payload --------------------------------------- */
    if (T.pasting) {
        int end = find_paste_end(b, n);
        if (end < 0) {
            if (!T.eof) {
                /* Preserve a possible split closing delimiter for next read. */
                int keep = n < 5 ? n : 5;
                paste_append(b, (size_t)(n - keep));
                return n - keep;
            }
            paste_append(b, (size_t)n);
            emit_paste(ev);
            return n;
        }
        paste_append(b, (size_t)end);
        emit_paste(ev);
        return end + 6;                    /* ... ESC [ 2 0 1 ~ */
    }

    unsigned char c = b[0];

    if (c == 0x1b) { /* ESC */
        if (T.escape_expired) { set_key(ev, TCK_ESC); return 1; }
        if (n == 1) {
            if (!T.eof) return 0;
            set_key(ev, TCK_ESC);
            return 1;
        }

        /* Alt+key: ESC followed by a non-CSI byte. */
        if (b[1] != '[' && b[1] != 'O') {
            if (b[1] == '\r' || b[1] == '\n') {
                set_key(ev, TCK_ENTER);
                ev->mods = TC_MOD_ALT;
                return 2;
            }
            if (b[1] == '\t') {
                set_key(ev, TCK_TAB);
                ev->mods = TC_MOD_ALT;
                return 2;
            }
            if (b[1] >= 0x20) {
                int len = utf8_len(b[1]);
                if (1 + len > n) {
                    if (!T.eof) return 0;
                    set_key(ev, TCK_ESC);
                    return 1;
                }
                set_key(ev, TCK_CHAR);
                ev->mods = TC_MOD_ALT;
                ev->codepoint = utf8_decode(b + 1, len);
                return 1 + len;
            }
            set_key(ev, TCK_ESC);
            return 1;
        }

        char t = (char)b[1];
        if (n < 3) {
            if (!T.eof) return 0;
            set_key(ev, TCK_ESC);
            return 1;
        }
        unsigned char f = b[2];

        /* Focus report (mode 1004): ESC [ I gained, ESC [ O lost */
        if (t == '[' && (f == 'I' || f == 'O')) {
            ev->type = TCEV_FOCUS;
            ev->focused = f == 'I';
            return 3;
        }

        /* X10 mouse: ESC [ M b x y */
        if (t == '[' && f == 'M') {
            if (n < 6) {
                if (!T.eof) return 0;
                set_key(ev, TCK_ESC);
                return 1;
            }
            ev->type = TCEV_MOUSE;
            {
                int code = (int)b[3] - 32;
                ev->mbutton = (code & 0x40) ? 64 + (code & 0x01) : (code & 0x03);
            }
            ev->mx = (int)b[4] - 33;
            ev->my = (int)b[5] - 33;
            if (ev->mx < 0) ev->mx = 0;
            if (ev->my < 0) ev->my = 0;
            return 6;
        }

        /* SGR mouse: ESC [ < b ; x ; y (M|m) */
        if (t == '[' && f == '<') {
            int i = 3, fin = -1;
            while (i < n) {
                if (b[i] == 'M' || b[i] == 'm') { fin = i; break; }
                i++;
            }
            if (fin < 0) {
                if (!T.eof) return 0;
                set_key(ev, TCK_ESC);
                return 1;
            }
            int bt = 0, mx = 0, my = 0, field = 0;
            for (int j = 3; j < fin; j++) {
                if (b[j] == ';') field++;
                else if (b[j] >= '0' && b[j] <= '9') {
                    int d = b[j] - '0';
                    if (field == 0) bt = bt * 10 + d;
                    else if (field == 1) mx = mx * 10 + d;
                    else my = my * 10 + d;
                }
            }
            ev->type = TCEV_MOUSE;
            ev->mbutton = (bt & 0x40) ? 64 + (bt & 0x01) : b[fin] == 'm' ? 3 : (bt & 0x03);
            ev->mx = mx > 0 ? mx - 1 : 0;
            ev->my = my > 0 ? my - 1 : 0;
            return fin + 1;
        }

        /* CSI / SS3 with optional numeric parameters: ESC [ / ESC O ... final */
        {
            int i = 2;
            int params[8];
            int np = 0;
            int cur = 0;
            int saw_digit = 0;
            unsigned char fin = 0;
            while (i < n) {
                unsigned char ch = b[i];
                if (ch >= '0' && ch <= '9') {
                    saw_digit = 1;
                    cur = cur * 10 + (ch - '0');
                    if (cur > 1000000) cur = 1000000;
                    i++;
                } else if (ch == ';') {
                    if (np < 8) params[np++] = cur;
                    cur = 0;
                    saw_digit = 0;
                    i++;
                } else if ((ch >= 0x40 && ch <= 0x7E) || ch == '~' || ch == 'u') {
                    if (saw_digit || np > 0 || ch == 'Z' || (ch >= 'A' && ch <= 'Z')) {
                        if (np < 8) params[np++] = cur;
                    }
                    fin = ch;
                    i++;
                    break;
                } else {
                    break;
                }
            }
            if (!fin) {
                if (!T.eof) return 0;
                set_key(ev, TCK_ESC);
                return 1;
            }

            int mods = 0;
            /* xterm: CSI 1 ; <1+mods> <letter>   or   CSI <num> ; <1+mods> ~ */
            if (np >= 2 && params[1] > 0) mods = params[1] - 1;
            /* kitty CSI u: ESC [ code ; mods u */
            if (fin == 'u' && np >= 2 && params[1] > 0) mods = params[1] - 1;
            /* xterm modifyOtherKeys: ESC [ 27 ; mods ; key ~ */
            if (fin == '~' && np >= 3 && params[0] == 27) {
                mods = params[1] > 0 ? params[1] - 1 : 0;
                int key = params[2];
                if (key == 13) { set_key(ev, TCK_ENTER); ev->mods = mods; return i; }
                if (key == 9)  { set_key(ev, TCK_TAB);   ev->mods = mods; return i; }
                if (key == 27) { set_key(ev, TCK_ESC);   ev->mods = mods; return i; }
                if (key >= 32 && key < 127) {
                    set_key(ev, TCK_CHAR);
                    ev->codepoint = (uint32_t)key;
                    ev->mods = mods;
                    return i;
                }
            }

            if (fin == '~') {
                int num = np > 0 ? params[0] : 0;
                if (num == 200) {          /* paste start */
                    T.pasting = 1;
                    T.pastelen = 0;
                    if (T.paste) T.paste[0] = 0;
                    return i;              /* NONE: wait for payload */
                }
                if (num == 201) {          /* stray paste end */
                    emit_paste(ev);
                    return i;
                }
                int k = tilde_key(num);
                if (k != TCK_NONE) {
                    set_key(ev, k);
                    ev->mods = mods;
                    return i;
                }
                set_key(ev, TCK_ESC);
                return 1;
            }

            if (fin == 'u') {              /* kitty CSI u */
                int code = np > 0 ? params[0] : 0;
                if (code == 13) { set_key(ev, TCK_ENTER); ev->mods = mods; return i; }
                if (code == 9)  { set_key(ev, TCK_TAB);   ev->mods = mods; return i; }
                if (code == 27) { set_key(ev, TCK_ESC);   ev->mods = mods; return i; }
                if (code == 127 || code == 8) {
                    set_key(ev, TCK_BACKSPACE); ev->mods = mods; return i;
                }
                set_key(ev, TCK_CHAR);
                ev->codepoint = (uint32_t)code;
                ev->mods = mods;
                return i;
            }

            if (fin == 'Z') {              /* Shift-Tab */
                set_key(ev, TCK_TAB);
                ev->mods = TC_MOD_SHIFT;
                return i;
            }

            int k = letter_key(fin);
            if (k != TCK_NONE) {
                set_key(ev, k);
                ev->mods = mods;
                return i;
            }

            set_key(ev, TCK_ESC);
            return 1;
        }
    }

    /* Named control keys. Enter is CR; LF is Ctrl-J (newline without submit). */
    if (c == '\r') { set_key(ev, TCK_ENTER); return 1; }
    if (c == '\n') { set_key(ev, TCK_ENTER); ev->mods = TC_MOD_CTRL; return 1; }
    if (c == '\t') { set_key(ev, TCK_TAB);   return 1; }
    if (c == 0x7F || c == 0x08) { set_key(ev, TCK_BACKSPACE); return 1; }

    if (c < 0x20) { /* other control byte -> ctrl-<letter> */
        set_key(ev, TCK_CTRL);
        if (c == 0)              ev->codepoint = ' ';          /* ctrl-@   */
        else if (c < 27)         ev->codepoint = 'a' + c - 1;  /* ctrl-a.. */
        else                     ev->codepoint = '@' + c;      /* \ ] ^ _  */
        return 1;
    }

    /* Printable ASCII / UTF-8 */
    {
        int len = utf8_len(c);
        if (len > n) {
            if (!T.eof) return 0;
            set_key(ev, TCK_CHAR);
            ev->codepoint = 0xFFFD;
            return 1;
        }
        set_key(ev, TCK_CHAR);
        ev->codepoint = utf8_decode(b, len);
        return len;
    }
}

static void nap_ms(int ms) {
    if (ms <= 0) return;
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

/* Read whatever is available on stdin into inbuf, non-blocking: the uv_poll
 * path only (stdin is not a terminal). It never sets T.eof, as before; the
 * unattached tc_poll path, which reads only after poll() reports the fd
 * readable, keeps its own genuine-EOF detection. */
static void inbuf_fill(void) {
    int space = (int)sizeof(T.inbuf) - T.inlen;
    if (space <= 0) return; /* full: tc_poll will parse and drain it first */
    ssize_t got = read(T.infd, T.inbuf + T.inlen, (size_t)space);
    if (got > 0) T.inlen += (int)got;
}

/* uv callback: stdin is readable. Buffer the bytes; parsing into events happens
 * in tc_poll, which the front end calls after uv.run returns. Firing this at all
 * is what wakes the front end's uv.run the instant a key is pressed. */
static void on_stdin_readable(uv_poll_t *h, int status, int events) {
    (void)h; (void)events;
    if (status < 0) return;
    inbuf_fill();
}

/* uv_tty read path: libuv reads straight into inbuf's free tail. */
static void on_tty_alloc(uv_handle_t *h, size_t suggested, uv_buf_t *buf) {
    (void)h; (void)suggested;
    int space = (int)sizeof(T.inbuf) - T.inlen;
    if (space <= 0) { buf->base = NULL; buf->len = 0; return; }
    buf->base = (char *)T.inbuf + T.inlen;
    buf->len = (size_t)space;
}

static void on_tty_read(uv_stream_t *s, ssize_t nread, const uv_buf_t *buf) {
    (void)buf;
    if (nread > 0) { T.inlen += (int)nread; return; }
    if (nread == UV_ENOBUFS) {
        /* inbuf is full of unparsed bytes: stop reading until tc_poll drains
         * it, or the readable fd would wake the loop over and over. */
        uv_read_stop(s);
        T.read_paused = 1;
        return;
    }
    if (nread < 0) {
        /* EOF or EIO: the terminal went away (a hangup) */
        uv_read_stop(s);
        T.eof = 1;
    }
}

static void tty_resume_read(void) {
    if (T.attached && T.use_tty && T.read_paused && T.inlen < (int)sizeof(T.inbuf)) {
        if (uv_read_start((uv_stream_t *)T.stdin_tty, on_tty_alloc, on_tty_read) == 0)
            T.read_paused = 0;
    }
}

static void free_handle(uv_handle_t *h) { free(h); }

static void on_escape_timeout(uv_timer_t *timer) {
    (void)timer;
    T.escape_waiting = 0;
    T.escape_expired = 1;
}

/* Put stdin on `loop`. After this, tc_poll no longer polls the fd itself -- the
 * callback owns the read and the caller sleeps in that loop's uv.run. Idempotent.
 * Returns 0 on success. Safe to call with a non-tty stdin (EOF path still works;
 * we simply do not attach so the reader stays synchronous). */
int tc_attach_loop(void *loop) {
    if (T.attached) return 0;
    if (!T.inited || T.eof) return -1;
    /* uv_poll_init makes infd non-blocking, and stdin/stdout share one file
     * description, so this also makes our output non-blocking. uv_tty_init
     * does the same when it cannot reopen the tty. Remember the original
     * flags so detach can put the tty back the way we found it -- else the
     * shell inherits a non-blocking tty after boggart exits. raw_write
     * already handles the EAGAIN this introduces. */
    T.saved_infl = fcntl(T.infd, F_GETFL, 0);
    T.use_tty = 0;
    T.read_paused = 0;
    T.escape_timer = (uv_timer_t *)malloc(sizeof *T.escape_timer);
    if (!T.escape_timer) return -1;
    if (uv_timer_init(loop, T.escape_timer) != 0) { free(T.escape_timer); T.escape_timer = NULL; return -1; }
    T.stdin_tty = T.tty_in ? (uv_tty_t *)malloc(sizeof *T.stdin_tty) : NULL;
    if (T.stdin_tty && uv_tty_init(loop, T.stdin_tty, T.infd, 1) != 0) { free(T.stdin_tty); T.stdin_tty = NULL; }
    if (T.stdin_tty) {
        if (uv_read_start((uv_stream_t *)T.stdin_tty, on_tty_alloc, on_tty_read) == 0) {
            T.use_tty = 1;
        } else {
            uv_close((uv_handle_t *)T.stdin_tty, free_handle);
            goto fail;
        }
    } else {
        T.stdin_poll = (uv_poll_t *)malloc(sizeof *T.stdin_poll);
        if (!T.stdin_poll) goto fail;
        if (uv_poll_init(loop, T.stdin_poll, T.infd) != 0) { free(T.stdin_poll); goto fail; }
        if (uv_poll_start(T.stdin_poll, UV_READABLE, on_stdin_readable) != 0) {
            uv_close((uv_handle_t *)T.stdin_poll, free_handle);
            goto fail;
        }
    }
    T.attached = 1;
    return 0;
fail:
    uv_close((uv_handle_t *)T.escape_timer, free_handle);
    T.escape_timer = NULL; T.stdin_tty = NULL; T.stdin_poll = NULL;
    if (T.saved_infl >= 0) fcntl(T.infd, F_SETFL, T.saved_infl);
    return -1;
}

const char *tc_input_kind(void) {
    if (!T.attached) return NULL;
    return T.use_tty ? "uv_tty" : "uv_poll";
}

void tc_detach_loop(void) {
    if (!T.attached) return;
    uv_timer_stop(T.escape_timer);
    uv_close((uv_handle_t *)T.escape_timer, free_handle);
    if (T.use_tty) {
        /* closes only libuv's reopened fd; it never closes stdio fds */
        uv_read_stop((uv_stream_t *)T.stdin_tty);
        uv_close((uv_handle_t *)T.stdin_tty, free_handle);
    } else {
        uv_poll_stop(T.stdin_poll);
        uv_close((uv_handle_t *)T.stdin_poll, free_handle);
    }
    T.escape_timer = NULL; T.stdin_tty = NULL; T.stdin_poll = NULL;
    T.use_tty = 0;
    T.read_paused = 0;
    if (T.saved_infl >= 0) fcntl(T.infd, F_SETFL, T.saved_infl); /* restore blocking */
    T.attached = 0;
}

/* Parse buffered input into one event. Returns 1 if ev is filled. Consumes
 * paste-payload bytes that produce no event and keeps going. */
static int take_event(tc_event *ev) {
    while (T.inlen > 0) {
        memset(ev, 0, sizeof(*ev));
        int used = parse_one(ev);
        if (used <= 0) {
            if (T.attached && !T.pasting && T.inlen > 0 && T.inbuf[0] == 0x1b && !T.escape_waiting) {
                T.escape_waiting = 1;
                uv_timer_start(T.escape_timer, on_escape_timeout, 30, 0);
            }
            return 0;
        }
        if (T.attached && T.escape_waiting) uv_timer_stop(T.escape_timer);
        T.escape_waiting = T.escape_expired = 0;
        inbuf_consume(used);
        if (ev->type != TCEV_NONE) return 1;
    }
    return 0;
}

tc_event tc_poll(int timeout_ms) {
    tc_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = TCEV_NONE;
    ev.key = TCK_NONE;

    /* A pending resize takes priority and is reported immediately. */
    if (T.resized) {
        T.resized = 0;
        update_size();
        ev.type = TCEV_RESIZE;
        ev.mx = T.w;
        ev.my = T.h;
        return ev;
    }

    /* Drain any already-buffered event without polling. */
    if (take_event(&ev)) return ev;

    /* Attached: the uv callback owns the fd read and the caller does the waiting
     * in uv.run. Here we never poll or block -- we parse what has been buffered
     * and return (NONE if nothing complete yet). One more opportunistic read
     * covers bytes that arrived between the callback and now. */
    if (T.attached) {
        /* Through the uv_tty the callback is the only reader: fd 0 itself
         * stays blocking, so a read() on it here could hang the loop. */
        if (!T.eof && !T.use_tty) inbuf_fill();
        take_event(&ev);
        tty_resume_read();
        return ev;
    }

    if (T.eof) {
        /* stdin is closed: honour the timeout so callers don't busy-spin,
         * then report NONE (or a resize that arrived while sleeping). */
        nap_ms(timeout_ms);
        if (T.resized) {
            T.resized = 0;
            update_size();
            ev.type = TCEV_RESIZE;
            ev.mx = T.w;
            ev.my = T.h;
        }
        return ev;
    }

    /* Exactly one poll() per call. */
    struct pollfd pfd;
    pfd.fd = T.infd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int r = poll(&pfd, 1, timeout_ms);
    if (r < 0) {
        if (errno == EINTR && T.resized) {
            T.resized = 0;
            update_size();
            ev.type = TCEV_RESIZE;
            ev.mx = T.w;
            ev.my = T.h;
        }
        return ev; /* NONE */
    }
    if (r == 0) return ev; /* timed out -> NONE */

    int space = (int)sizeof(T.inbuf) - T.inlen;
    if (space <= 0) { /* pathological: buffer full of an unparsed blob */
        T.inlen = 0;
        space = (int)sizeof(T.inbuf);
    }
    ssize_t got = read(T.infd, T.inbuf + T.inlen, (size_t)space);
    if (got <= 0) {
        T.eof = 1;
        return ev; /* NONE */
    }
    T.inlen += (int)got;

    take_event(&ev);
    return ev; /* event, or NONE if still incomplete */
}

/* ============================================================ lifecycle = */
int tc_init(void) {
    if (T.inited) return 0;

    T.infd = STDIN_FILENO;
    T.outfd = STDOUT_FILENO;
    T.tty_in = isatty(T.infd);
    T.tty_out = isatty(T.outfd);
    T.inlen = 0;
    T.eof = 0;
    T.resized = 0;
    T.pasting = 0;
    T.pastelen = 0;
    T.escape_waiting = T.escape_expired = 0;

    /* Raw mode (only meaningful on a real tty). */
    if (T.tty_in && tcgetattr(T.infd, &T.orig) == 0) {
        struct termios raw = T.orig;
        raw.c_iflag &= ~(unsigned)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
        raw.c_oflag &= ~(unsigned)(OPOST);
        raw.c_cflag |= (unsigned)(CS8);
        raw.c_lflag &= ~(unsigned)(ECHO | ICANON | IEXTEN | ISIG);
        /* VMIN=1, not 0: libuv's tty stream takes a read() of 0 for EOF and
         * stops reading, and with VMIN=0 an empty raw tty reads 0. Nothing
         * reads fd 0 without first being told it is readable (poll()
         * unattached, libuv attached), so no read waits for input. */
        raw.c_cc[VMIN] = 1;
        raw.c_cc[VTIME] = 0;
        if (tcsetattr(T.infd, TCSAFLUSH, &raw) == 0) T.raw_active = 1;
    }

    /* COLORTERM is the de-facto truecolor advertisement (set by iTerm2, kitty,
     * WezTerm, Ghostty, VTE, Windows Terminal, and forwarded by tmux when the
     * outer terminal has it). Without it, quantising is the safe default. */
    const char *colorterm = getenv("COLORTERM");
    T.truecolor = colorterm && (!strcmp(colorterm, "truecolor") ||
                                !strcmp(colorterm, "24bit"));

    query_size(&T.w, &T.h);
    if (alloc_grid(T.w, T.h) != 0) {
        restore_tty();
        return -1;
    }

    install_signals();
    atexit(atexit_handler);

    if (T.tty_out) {
        raw_str(SEQ_ALT_ON);
        raw_str(SEQ_CUR_HIDE);
        /* Mouse tracking is NOT enabled here: with it on, the terminal routes
         * click-drag to us and native text selection stops working. The front
         * end opts in via tc_mouse(1) (see tc.mouse / the TUI's /mouse toggle)
         * when it wants wheel scrolling instead. */
        raw_str(SEQ_PASTE_ON);
        raw_str(SEQ_CLEAR);
    }

    T.inited = 1;
    return 0;
}

/* Toggle mouse tracking. Off (the default) leaves click-drag to the terminal so
 * native text selection works; on gives us wheel-scroll events at the cost of
 * selection. restore_tty always sends MOUSE_OFF, so a crash can't leave it on. */
void tc_mouse(int on) {
    if (T.tty_out) raw_str(on ? SEQ_MOUSE_ON : SEQ_MOUSE_OFF);
}

void tc_focus(int on) {
    if (T.tty_out) raw_str(on ? SEQ_FOCUS_ON : SEQ_FOCUS_OFF);
}

/* Set the window/tab title (OSC 2). The first call saves the terminal's own
 * title (XTWINOPS 22) and restore_tty gives it back (23). Control bytes, C1
 * as UTF-8 and anything past 256 bytes never reach the terminal; the cut
 * falls between characters. */
void tc_title(const char *s, size_t n) {
    char buf[8 + 256];
    size_t o = 0;
    if (!T.tty_out) return;
    if (!T.title_pushed) { raw_str("\x1b[22;0t"); T.title_pushed = 1; }
    memcpy(buf, "\x1b]2;", 4); o = 4;
    for (size_t i = 0; i < n && o < 4 + 256; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x20 || c == 0x7f) continue;
        if (c == 0xc2 && i + 1 < n && (unsigned char)s[i + 1] >= 0x80 && (unsigned char)s[i + 1] <= 0x9f) { i++; continue; }
        buf[o++] = (char)c;
    }
    if (o == 4 + 256) {
        /* full: drop a last UTF-8 sequence the cut left short */
        size_t lead = o - 1;
        while (lead > 4 && o - lead < 4 && ((unsigned char)buf[lead] & 0xc0) == 0x80) lead--;
        unsigned char c = (unsigned char)buf[lead];
        size_t want = c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : c >= 0xc0 ? 2 : 1;
        if (o - lead < want) o = lead;
    }
    buf[o++] = '\x07';
    raw_write(buf, o);
}

/* OSC 52 for copy-mode yank (BMUX-323). The caller encodes; only the base64
 * alphabet passes, so a yank cannot smuggle an escape sequence out. */
int tc_clipboard(const char *b64, size_t n) {
    if (!T.tty_out || n > TC_CLIPBOARD_MAX) return 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)b64[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
              || c == '+' || c == '/' || c == '=')) return 0;
    }
    raw_str("\x1b]52;c;");
    raw_write(b64, n);
    raw_str("\x07");
    return 1;
}

void tc_shutdown(void) {
    if (!T.inited) return;
    tc_detach_loop();
    restore_tty();
    free_grid(T.front, (size_t)T.w * (size_t)T.h);
    free_grid(T.back, (size_t)T.w * (size_t)T.h);
    free(T.ob);
    free(T.paste);
    T.front = T.back = NULL;
    T.ob = T.paste = NULL;
    T.oblen = T.obcap = 0;
    T.pastecap = T.pastelen = 0;
    T.pasting = 0;
    T.w = T.h = 0;
    T.inited = 0;
}
