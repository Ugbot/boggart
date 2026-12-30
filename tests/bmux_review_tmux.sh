#!/bin/sh
# Review depth in the Bmux threads home, driven through tmux send-keys and
# capture-pane the way a person uses it (BMUX-160, BMUX-211): a thread whose
# turn edits two separate lines of big.txt; Tab shows the diff panel, whose
# top line is the cursor; } moves it onto the first hunk, D discards that hunk
# (y), and line 2 is back while line 19 keeps the change (index untouched, a
# pre-reject ref kept); ctrl-e walks the cursor onto +X19, C adds a comment
# there, S sends it, and the stand-in model receives one prompt anchored at
# big.txt:19.
#
# usage: tests/bmux_review_tmux.sh <boggart binary>   (run from the source root)
# Exits 77 when tmux, git or python3 is missing. Everything it starts runs
# under its own tmux -L socket and a private t3-rv.* root in TMPDIR, and is stopped
# on exit.
set -u
BIN=${1:-${BOGGART_TEST_BIN:-}}
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "bmux_review_tmux: no boggart binary"; exit 77; }
case "$BIN" in /*) ;; *) BIN="$(pwd)/$BIN" ;; esac
for t in tmux git python3; do command -v "$t" >/dev/null 2>&1 || { echo "bmux_review_tmux: skipped ($t missing)"; exit 77; }; done
SRC=$(pwd)
ROOT=$(mktemp -d "${BOGGART_TEST_SHORT_TMP:-${TMPDIR:-/tmp}}/t3-rv.XXXXXX") || exit 1
chmod 700 "$ROOT"
mkdir -m 700 "$ROOT/home" "$ROOT/srv"
SOCK="$ROOT/srv/c.sock"
TMUX_L="t3rv$$"
SERVE_PID=""; MODEL_PID=""
cleanup() {
  tmux -L "$TMUX_L" kill-server >/dev/null 2>&1
  [ -n "$SERVE_PID" ] && kill -TERM "$SERVE_PID" >/dev/null 2>&1
  [ -n "$MODEL_PID" ] && kill -TERM "$MODEL_PID" >/dev/null 2>&1
  wait >/dev/null 2>&1
}
trap cleanup EXIT INT TERM
fail() { echo "FAIL bmux_review_tmux: $*"; echo "---- screen"; screen; echo "---- serve log"; tail -40 "$ROOT/serve.log"; exit 1; }
screen() { tmux -L "$TMUX_L" capture-pane -p -t t3 2>/dev/null; }
keys() { tmux -L "$TMUX_L" send-keys -t t3 "$@"; }
text() { tmux -L "$TMUX_L" send-keys -t t3 -l "$1"; }
# wait_for <fixed text> [seconds]; the bounds are for a loaded machine (a
# ctest -j8 beside other work), not for how long a step takes here
wait_for() {
  n=0; lim=$(( ${2:-30} * 10 ))
  while [ $n -lt $lim ]; do
    screen | grep -qF -- "$1" && return 0
    sleep 0.1; n=$((n + 1))
  done
  fail "screen never showed: $1"
}

export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
# repository (big.txt: line 1 .. line 20) and its bare origin
git init -q --bare -b main "$ROOT/origin.git"
git init -q -b main "$ROOT/repo"
i=1; : > "$ROOT/repo/big.txt"
while [ $i -le 20 ]; do echo "line $i" >> "$ROOT/repo/big.txt"; i=$((i + 1)); done
git -C "$ROOT/repo" add -A && git -C "$ROOT/repo" -c commit.gpgsign=false commit -q -m init
git -C "$ROOT/repo" remote add origin "$ROOT/origin.git"
git -C "$ROOT/repo" push -q -u origin main && git -C "$ROOT/repo" remote set-head origin main

# the stand-in model: big.txt with lines 2 and 19 changed, then text; then
# the reply to the comments turn
python3 - "$ROOT/script.json" <<'PY'
import json, sys
lines = ["line %d" % i for i in range(1, 21)]
lines[1], lines[18] = "X2", "X19"
json.dump([
    {"tool_use": {"id": "toolu_w1", "name": "write", "input": {"path": "big.txt", "content": "\n".join(lines) + "\n"}}},
    {"text": "edited big"},
    {"text": "addressed the comment"},
], open(sys.argv[1], "w"))
PY
python3 "$SRC/tests/fixtures/http/messages_server.py" "$ROOT/requests.jsonl" 170 "$ROOT/script.json" > "$ROOT/model.port" &
MODEL_PID=$!
n=0; while [ ! -s "$ROOT/model.port" ] && [ $n -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
MPORT=$(head -1 "$ROOT/model.port")
[ -n "$MPORT" ] || fail "stand-in model did not start"

( cd "$ROOT" && exec env -u BOGGART_SERVE_TOKEN HOME="$ROOT/home" BOGGART_HOME="$ROOT/home/.boggart" \
    BOGGART_HEADLESS_POLICY=deny ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL="http://127.0.0.1:$MPORT" \
    "$BIN" serve --socket "$SOCK" --model claude-test-local >> "$ROOT/serve.log" 2>&1 < /dev/null ) &
SERVE_PID=$!
n=0; while [ ! -S "$SOCK" ] && [ $n -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
[ -S "$SOCK" ] || fail "serve socket did not appear"
tmux -L "$TMUX_L" -f /dev/null new-session -d -s t3 -x 150 -y 42 \
  "env HOME=$ROOT/home BOGGART_HOME=$ROOT/home/.boggart $BIN bmux --socket $SOCK"
wait_for "Bmux |"
keys C-b T
wait_for "Bmux | Threads | live"
wait_for "No threads. n opens one."

keys n; wait_for "New thread: title"
text "review"; keys Enter
wait_for "New thread: repository"
text "$ROOT/repo"; keys Enter
wait_for "New thread: base"
keys Enter
wait_for "boggart/review-"
# the branch shows before the thread view takes keys; p sent then is lost
wait_for "Press p to prompt this thread."

keys p; wait_for "Prompt review"
text "edit big"; keys Enter
wait_for "approval: write" 60
keys a
wait_for "edited big" 60
wait_for "turn done" 60
WT=$(ls -d "$ROOT"/home/.boggart/worktrees/*/t_* 2>/dev/null | head -1)
[ -n "$WT" ] && grep -qx X2 "$WT/big.txt" && grep -qx X19 "$WT/big.txt" || fail "the turn did not edit big.txt"

# the diff panel: one file, two hunks
keys Tab
wait_for "[diff:branch]"
wait_for "M big.txt"
wait_for "@@ -16,5 +16,5 @@"
wait_for "D Discard"
# } puts the first hunk on the cursor line; D discards it
keys "}"
keys D
wait_for "Discard hunk 1 of big.txt back to the base?"
keys y
wait_for "Discarded" 30
grep -qx "line 2" "$WT/big.txt" || fail "hunk 1 was not discarded: $(tr '\n' ' ' < "$WT/big.txt")"
grep -qx X19 "$WT/big.txt" || fail "hunk 2 should be kept"
git -C "$WT" for-each-ref --format='%(refname)' refs/boggart/ | grep -q '/pre-reject-1$' || fail "no pre-reject ref"
[ -z "$(git -C "$WT" diff --cached --name-only)" ] || fail "the discard staged something"
n=0; while screen | grep -qF -- "+X2" && [ $n -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
screen | grep -qF -- "+X2" && fail "the diff still shows +X2"
wait_for "+X19"
[ -n "${T3_SHOW:-}" ] && screen

# back to the top, } onto the one hunk left, then ctrl-e down its lines:
# line 16, 17, 18, -line 19 (old side), +X19. Keys are read in order, so this
# needs no sleeps; the old walk pressed C and read the screen after a fixed
# 0.15 s, which a loaded machine outran (BTEST-33).
keys K; keys K; keys K
keys "}"
for _ in 1 2 3 4 5; do keys C-e; done
keys C
wait_for "Enter submits"
screen | grep -qE "^Comment on big.txt:19 *$" || fail "the cursor did not reach big.txt:19 (new)"
text "why X19?"; keys Enter
wait_for "Comment on big.txt:19 added (1 pending"
keys S
wait_for "Sent 1 comment(s)"
grep -q 'big.txt:19: why X19?' "$ROOT/requests.jsonl" || {
  n=0; while ! grep -q 'big.txt:19: why X19?' "$ROOT/requests.jsonl" && [ $n -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
}
grep -q 'big.txt:19: why X19?' "$ROOT/requests.jsonl" || fail "the model did not get the anchored comment"
keys Tab; keys Tab
wait_for "addressed the comment" 60
[ -n "${T3_SHOW:-}" ] && screen
echo "ok  bmux_review_tmux: discard a hunk and send an anchored comment from the diff panel"
