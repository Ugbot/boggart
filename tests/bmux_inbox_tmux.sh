#!/bin/sh
# Live check of the Bmux approval inbox (BMUX-164, over BMUX-163/165 and
# BSWARM-43), driven through tmux send-keys and capture-pane. serve runs with
# BOGGART_HEADLESS_POLICY=inbox on a unix socket. Thread alpha parks a write,
# serve is restarted (the ask survives as a waitpoint), thread bravo parks a
# write in the new process: two pending approvals from two threads. In bmux,
# Ctrl-B T opens Threads and I the inbox: two rows, the selected one's hunk;
# a approves alpha's, r denies bravo's, the inbox says nothing needs you, and
# alpha's approved call then runs once in its worktree (queued behind bravo's
# turn, since turns run one at a time).
#
# usage: tests/bmux_inbox_tmux.sh <boggart binary>   (run from the source root)
# Exits 77 when tmux, git, curl or python3 is missing. Everything runs under
# its own tmux -L socket and a private t3-ib.* root in TMPDIR, stopped on exit.
set -u
BIN=${1:-${BOGGART_TEST_BIN:-}}
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "bmux_inbox_tmux: no boggart binary"; exit 77; }
case "$BIN" in /*) ;; *) BIN="$(pwd)/$BIN" ;; esac
for t in tmux git python3 curl; do command -v "$t" >/dev/null 2>&1 || { echo "bmux_inbox_tmux: skipped ($t missing)"; exit 77; }; done
SRC=$(pwd)
ROOT=$(mktemp -d "${BOGGART_TEST_SHORT_TMP:-${TMPDIR:-/tmp}}/t3-ib.XXXXXX") || exit 1
chmod 700 "$ROOT"
mkdir -m 700 "$ROOT/home" "$ROOT/srv"
SOCK="$ROOT/srv/c.sock"
TMUX_L="t3ib$$"
SERVE_PID=""; MODEL_PID=""
stop_serve() {
  [ -n "$SERVE_PID" ] || return 0
  kill -TERM "$SERVE_PID" >/dev/null 2>&1
  n=0; while kill -0 "$SERVE_PID" >/dev/null 2>&1 && [ $n -lt 80 ]; do sleep 0.1; n=$((n+1)); done
  kill -KILL "$SERVE_PID" >/dev/null 2>&1
  SERVE_PID=""
}
cleanup() {
  tmux -L "$TMUX_L" kill-server >/dev/null 2>&1
  stop_serve
  [ -n "$MODEL_PID" ] && kill -TERM "$MODEL_PID" >/dev/null 2>&1
  wait >/dev/null 2>&1
}
trap cleanup EXIT INT TERM
fail() { echo "FAIL bmux_inbox_tmux: $*"; echo "---- screen"; screen; echo "---- serve log"; tail -30 "$ROOT"/serve*.log; exit 1; }
screen() { tmux -L "$TMUX_L" capture-pane -p -t ib 2>/dev/null; }
keys() { tmux -L "$TMUX_L" send-keys -t ib "$@"; }
wait_for() {
  n=0; lim=$(( ${2:-20} * 10 ))
  while [ $n -lt $lim ]; do
    screen | grep -qF -- "$1" && return 0
    sleep 0.1; n=$((n + 1))
  done
  fail "screen never showed: $1"
}
api() { curl -s --max-time 10 --unix-socket "$SOCK" -X "$1" -H 'content-type: application/json' ${3:+--data-binary "$3"} "http://localhost$2"; }
pending() { api GET /approvals | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["approvals"]))'; }
wait_pending() {
  n=0; while [ $n -lt 150 ]; do [ "$(pending 2>/dev/null)" = "$1" ] && return 0; sleep 0.1; n=$((n+1)); done
  fail "GET /approvals never had $1 item(s) (has $(pending))"
}

export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git init -q --bare -b main "$ROOT/origin.git"
git init -q -b main "$ROOT/repo"
echo one > "$ROOT/repo/a.txt"
git -C "$ROOT/repo" add -A && git -C "$ROOT/repo" -c commit.gpgsign=false commit -q -m init
git -C "$ROOT/repo" remote add origin "$ROOT/origin.git"
git -C "$ROOT/repo" push -q -u origin main && git -C "$ROOT/repo" remote set-head origin main

cat > "$ROOT/script.json" <<'EOF'
[{"tool_use": {"id": "toolu_a", "name": "write", "input": {"path": "alpha.txt", "content": "alpha survived\n"}}},
 {"tool_use": {"id": "toolu_b", "name": "write", "input": {"path": "bravo.txt", "content": "bravo line\n"}}},
 {"text": "bravo was denied"}]
EOF
python3 "$SRC/tests/fixtures/http/messages_server.py" "$ROOT/requests.jsonl" 120 "$ROOT/script.json" > "$ROOT/model.port" &
MODEL_PID=$!
n=0; while [ ! -s "$ROOT/model.port" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done
MPORT=$(head -1 "$ROOT/model.port")
[ -n "$MPORT" ] || fail "stand-in model did not start"

STARTS=0
start_serve() {
  STARTS=$((STARTS+1))
  ( cd "$ROOT" && exec env -u BOGGART_SERVE_TOKEN HOME="$ROOT/home" BOGGART_HOME="$ROOT/home/.boggart" \
      BOGGART_HEADLESS_POLICY=inbox ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL="http://127.0.0.1:$MPORT" \
      "$BIN" serve --socket "$SOCK" --model claude-test-local > "$ROOT/serve$STARTS.log" 2>&1 < /dev/null ) &
  SERVE_PID=$!
  n=0; while ! api GET /health >/dev/null 2>&1 && [ $n -lt 200 ]; do sleep 0.1; n=$((n+1)); done
  api GET /health | grep -q '"ok":true' || fail "serve did not answer"
}
tid() { python3 -c 'import json,sys; print(json.load(sys.stdin)["thread"]["id"])'; }

start_serve
A=$(api POST /threads "{\"repo\":\"$ROOT/repo\",\"title\":\"alpha\"}" | tid)
B=$(api POST /threads "{\"repo\":\"$ROOT/repo\",\"title\":\"bravo\"}" | tid)
api POST "/threads/$A/prompt" '{"text":"write alpha"}' >/dev/null
wait_pending 1
stop_serve
start_serve
wait_pending 1
api POST "/threads/$B/prompt" '{"text":"write bravo"}' >/dev/null
wait_pending 2

tmux -L "$TMUX_L" -f /dev/null new-session -d -s ib -x 150 -y 40 \
  "env HOME=$ROOT/home BOGGART_HOME=$ROOT/home/.boggart $BIN bmux --socket $SOCK"
wait_for "Bmux |"
keys C-b T
wait_for "Bmux | Threads | live"
keys I
wait_for "Bmux | Inbox | 2 pending"
wait_for "[waitpoint] write"
wait_for "(parked before a restart)"
wait_for "[serve] write"
wait_for "+ alpha survived"
[ -n "${T3_SHOW:-}" ] && screen
# BMUX-236: 'always' takes A then A again as the very next key on the same
# row. Navigating away and back, or leaving and reopening the inbox, disarms
# it, so a later single A only arms again and decides nothing.
keys j
wait_for "+ bravo line"
keys A
wait_for "Press A again"
keys k; keys j; keys A
sleep 1
screen | grep -qF "Always allowed" && fail "A after j/k applied 'always' without a fresh confirm"
[ "$(pending)" = "2" ] || fail "A after j/k decided an approval"
keys q
wait_for "Bmux | Threads | live"
keys I
wait_for "Bmux | Inbox | 2 pending"
keys j
wait_for "+ bravo line"
keys A
wait_for "Press A again"
keys q
wait_for "Bmux | Threads | live"
keys I
wait_for "Bmux | Inbox | 2 pending"
keys A
sleep 1
screen | grep -qF "Always allowed" && fail "A after leaving the inbox applied 'always'"
[ "$(pending)" = "2" ] || fail "A after leaving the inbox decided an approval"
keys k
wait_for "+ alpha survived"
keys a
wait_for "Approved write"
wait_for "Bmux | Inbox | 1 pending"
wait_for "+ bravo line"
keys r
wait_for "Denied write"
wait_for "Nothing needs you."
wait_for "Bmux | Inbox | 0 pending"
# alpha's replay is queued behind bravo's parked turn (turns run one at a
# time); once bravo's ask is answered it runs and creates the file
WT_A=$(ls -d "$ROOT"/home/.boggart/worktrees/*/"$A" 2>/dev/null | head -1)
n=0; while [ ! -f "$WT_A/alpha.txt" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done
[ "$(cat "$WT_A/alpha.txt" 2>/dev/null)" = "alpha survived" ] || fail "approving the restarted ask did not create alpha.txt"
WT_B=$(ls -d "$ROOT"/home/.boggart/worktrees/*/"$B" 2>/dev/null | head -1)
sleep 0.5
[ ! -f "$WT_B/bravo.txt" ] || fail "the denied write happened"
[ "$(pending)" = "0" ] || fail "the inbox is not empty over HTTP"
[ -n "${T3_SHOW:-}" ] && screen
keys q
wait_for "Bmux | Threads | live"
echo "ok  bmux_inbox_tmux: two pending approvals from two threads, one after a restart; a approves, r denies"
