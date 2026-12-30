#!/bin/sh
# Live check of permission modes, plan mode and agent questions in the Bmux
# threads home (BMUX-194, BMUX-195, BMUX-197), driven from outside through
# tmux send-keys and capture-pane. The serve runs in smart mode. Ctrl-B T
# opens Threads, n makes a thread, m sets its mode to edits (the sidebar shows
# it), L runs a plan turn (the model's write is refused, its last message is
# the plan; the row shows "plan"), y accepts it and the execute turn writes
# plan.txt with no approval (edits mode). Then p prompts a turn in which the
# model asks a question; the question bar appears, ? answers b, and the turn
# carries on with the answer.
#
# usage: tests/bmux_thread_modes_tmux.sh <boggart binary>  (from the source root)
# Exits 77 when tmux, git or python3 is missing. Everything runs under its own
# tmux -L socket and a private root in TMPDIR, and is stopped on exit.
set -u
BIN=${1:-${BOGGART_TEST_BIN:-}}
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "bmux_thread_modes_tmux: no boggart binary"; exit 77; }
case "$BIN" in /*) ;; *) BIN="$(pwd)/$BIN" ;; esac
for t in tmux git python3; do command -v "$t" >/dev/null 2>&1 || { echo "bmux_thread_modes_tmux: skipped ($t missing)"; exit 77; }; done
SRC=$(pwd)
ROOT=$(mktemp -d "${BOGGART_TEST_SHORT_TMP:-${TMPDIR:-/tmp}}/t3-md.XXXXXX") || exit 1
chmod 700 "$ROOT"
mkdir -m 700 "$ROOT/home" "$ROOT/srv"
SOCK="$ROOT/srv/c.sock"
TMUX_L="t3md$$"
SERVE_PID=""; MODEL_PID=""
cleanup() {
  tmux -L "$TMUX_L" kill-server >/dev/null 2>&1
  [ -n "$SERVE_PID" ] && kill -TERM "$SERVE_PID" >/dev/null 2>&1
  [ -n "$MODEL_PID" ] && kill -TERM "$MODEL_PID" >/dev/null 2>&1
  wait >/dev/null 2>&1
}
trap cleanup EXIT INT TERM
fail() { echo "FAIL bmux_thread_modes_tmux: $*"; echo "---- screen"; screen; echo "---- serve log"; tail -40 "$ROOT/serve.log"; exit 1; }
screen() { tmux -L "$TMUX_L" capture-pane -p -t t3 2>/dev/null; }
keys() { tmux -L "$TMUX_L" send-keys -t t3 "$@"; }
text() { tmux -L "$TMUX_L" send-keys -t t3 -l "$1"; }
wait_for() {
  n=0; lim=$(( ${2:-20} * 10 ))
  while [ $n -lt $lim ]; do
    screen | grep -qF -- "$1" && return 0
    sleep 0.1; n=$((n + 1))
  done
  fail "screen never showed: $1"
}

export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git init -q -b main "$ROOT/repo"
echo one > "$ROOT/repo/a.txt"
git -C "$ROOT/repo" add -A && git -C "$ROOT/repo" -c commit.gpgsign=false commit -q -m init

cat > "$ROOT/script.json" <<'EOF'
[{"tool_use": {"id": "toolu_p1", "name": "write", "input": {"path": "early.txt", "content": "no\n"}}},
 {"text": "PLAN: 1. write plan.txt"},
 {"tool_use": {"id": "toolu_x1", "name": "write", "input": {"path": "plan.txt", "content": "planned\n"}}},
 {"text": "executed the plan"},
 {"tool_use": {"id": "toolu_q1", "name": "choose", "input": {"prompt": "Which colour?", "options": [{"label": "red"}, {"label": "blue"}]}}},
 {"text": "blue it is"}]
EOF
python3 "$SRC/tests/fixtures/http/messages_server.py" "$ROOT/requests.jsonl" 120 "$ROOT/script.json" > "$ROOT/model.port" &
MODEL_PID=$!
n=0; while [ ! -s "$ROOT/model.port" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done
MPORT=$(head -1 "$ROOT/model.port")
[ -n "$MPORT" ] || fail "stand-in model did not start"

( cd "$ROOT" && exec env -u BOGGART_SERVE_TOKEN -u BOGGART_HEADLESS_POLICY HOME="$ROOT/home" BOGGART_HOME="$ROOT/home/.boggart" \
    BOGGART_PERM_MODE=smart ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL="http://127.0.0.1:$MPORT" \
    "$BIN" serve --socket "$SOCK" --model claude-test-local >> "$ROOT/serve.log" 2>&1 < /dev/null ) &
SERVE_PID=$!
n=0; while [ ! -S "$SOCK" ] && [ $n -lt 200 ]; do sleep 0.1; n=$((n+1)); done
[ -S "$SOCK" ] || fail "serve socket did not appear"
tmux -L "$TMUX_L" -f /dev/null new-session -d -s t3 -x 170 -y 42 \
  "env HOME=$ROOT/home BOGGART_HOME=$ROOT/home/.boggart $BIN bmux --socket $SOCK"
wait_for "Bmux |"
keys C-b T
wait_for "Bmux | Threads | live"

keys n; wait_for "New thread: title"
text "modes"; keys Enter
wait_for "New thread: repository"
text "$ROOT/repo"; keys Enter
wait_for "New thread: base"
keys Enter
wait_for "boggart/modes-"
wait_for "(smart)"

# the mode: edits
keys m; wait_for "Mode for modes"
keys C-u; text "edits"; keys Enter
wait_for "Mode edits"
wait_for "  edits"

# a plan turn: the write is refused, the plan is stored
keys L; wait_for "Plan in modes"
text "plan the file"; keys Enter
wait_for "[plan] plan the file"
wait_for "PLAN: 1. write plan.txt" 30
wait_for "plan proposed" 30
wait_for "y Accept plan"
[ ! -f "$ROOT"/home/.boggart/worktrees/*/t_*/early.txt ] || fail "plan mode let a write through"
[ -n "${T3_SHOW:-}" ] && screen

# accept: back to edits, the plan runs and writes without an approval
keys y
wait_for "Plan accepted; running it in edits"
wait_for "executed the plan" 30
WT=$(ls -d "$ROOT"/home/.boggart/worktrees/*/t_* 2>/dev/null | head -1)
[ "$(cat "$WT/plan.txt" 2>/dev/null)" = "planned" ] || fail "the accepted plan did not write plan.txt"
screen | grep -qF "approval:" && fail "edits mode asked for the write"

# a question answered inline
keys p; wait_for "Prompt modes"
text "ask me"; keys Enter
wait_for "? Which colour?" 30
wait_for "question from the agent"
keys "?"
wait_for "a) red  b) blue"
text "b"; keys Enter
wait_for "Answered: b) blue"
wait_for "blue it is" 30
[ -n "${T3_SHOW:-}" ] && screen

keys q; wait_for "Ctrl-B commands"
keys C-b q
n=0; while tmux -L "$TMUX_L" has-session -t t3 2>/dev/null && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done
echo "bmux_thread_modes_tmux: ok"
