#!/bin/sh
# Live check of the Bmux threads home (BMUX-149, BMUX-43, BMUX-192, BMUX-158,
# BTEAM-54, BMUX-198), driven from outside through tmux send-keys and
# capture-pane, the way a person uses it: Ctrl-B T opens Threads, n makes a
# thread, p prompts it (the stand-in model writes hello.txt), the parked
# approval is answered with a, Tab shows the diff with the new file, c commits
# (confirmed with y), P pushes to a bare origin, o opens a pull request against
# a fake gh on PATH, and the sidebar then shows #7. Then serve and bmux are
# both restarted, and Enter on the thread shows its transcript (the prompt and
# the reply) and the last turn's state, read back from the store (BMUX-234).
# A second turn writes second.txt and commits it locally; the diff panel's
# modes are walked (branch, uncommitted, turn 2 and turn 1, the two commits,
# find, a turn opened from the turn list); t opens the turn list, [ picks turn 1, R reverts (y, then a typed yes for the unpushed
# commit) and second.txt is gone. Last, T opens the ticket picker and a
# thread starts from tracker ticket T-1 on t-1-<slug> (BMUX-167), and s on
# its row opens its terminal in the worktree, then focuses it (BMUX-203).
#
# usage: tests/bmux_threads_tmux.sh <boggart binary>   (run from the source root)
# Exits 77 when tmux, git, python3 or curl is missing. Everything it starts runs
# under its own tmux -L socket and a private t3-tm.* root in TMPDIR; both are gone
# on exit, passed or failed (a failure prints the screen and the serve log).
set -u
BIN=${1:-${BOGGART_TEST_BIN:-}}
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "bmux_threads_tmux: no boggart binary"; exit 77; }
case "$BIN" in /*) ;; *) BIN="$(pwd)/$BIN" ;; esac
for t in tmux git python3 curl; do command -v "$t" >/dev/null 2>&1 || { echo "bmux_threads_tmux: skipped ($t missing)"; exit 77; }; done
SRC=$(pwd)
ROOT=$(mktemp -d "${BOGGART_TEST_SHORT_TMP:-${TMPDIR:-/tmp}}/t3-tm.XXXXXX") || exit 1
chmod 700 "$ROOT"
mkdir -m 700 "$ROOT/home" "$ROOT/srv" "$ROOT/bin"
SOCK="$ROOT/srv/c.sock"
TMUX_L="t3tm$$"
SERVE_PID=""; MODEL_PID=""
cleanup() {
  tmux -L "$TMUX_L" kill-server >/dev/null 2>&1
  [ -n "$SERVE_PID" ] && kill -TERM "$SERVE_PID" >/dev/null 2>&1
  [ -n "$MODEL_PID" ] && kill -TERM "$MODEL_PID" >/dev/null 2>&1
  wait >/dev/null 2>&1
  echo 'sys.rmtree(os.getenv("T3_TM_ROOT"))' > "$ROOT/sweep.lua"
  T3_TM_ROOT="$ROOT" BOGGART_HOME="$ROOT/home/.boggart" "$BIN" --eval "$ROOT/sweep.lua" >/dev/null 2>&1 < /dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM
fail() { echo "FAIL bmux_threads_tmux: $*"; echo "---- screen"; screen; echo "---- serve log"; tail -40 "$ROOT/serve.log"; exit 1; }
screen() { tmux -L "$TMUX_L" capture-pane -p -t t3 2>/dev/null; }
keys() { tmux -L "$TMUX_L" send-keys -t t3 "$@"; }
text() { tmux -L "$TMUX_L" send-keys -t t3 -l "$1"; }
# wait_for <fixed text> [seconds]
wait_for() {
  n=0; lim=$(( ${2:-20} * 10 ))
  while [ $n -lt $lim ]; do
    screen | grep -qF -- "$1" && return 0
    sleep 0.1; n=$((n + 1))
  done
  fail "screen never showed: $1"
}

export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
# repository and its bare origin
git init -q --bare -b main "$ROOT/origin.git"
git init -q -b main "$ROOT/repo"
echo one > "$ROOT/repo/a.txt"
git -C "$ROOT/repo" add -A && git -C "$ROOT/repo" -c commit.gpgsign=false commit -q -m init
git -C "$ROOT/repo" remote add origin "$ROOT/origin.git"
git -C "$ROOT/repo" push -q -u origin main && git -C "$ROOT/repo" remote set-head origin main

# fake gh on PATH
cat > "$ROOT/bin/gh" <<EOF
#!/bin/sh
# only the create call is kept: the row's state is read back with "pr view"
# right after, and once overwrote it before it was checked (BTEST-40)
[ "\$1 \$2" = "pr create" ] && printf '%s\n' "\$@" > "$ROOT/gh.argv"
echo "https://github.com/o/r/pull/7"
EOF
chmod 755 "$ROOT/bin/gh"

# the stand-in model: one write, then text; the third answer is the PR title
# and body the utility model writes for the blank title (BMUX-193)
cat > "$ROOT/script.json" <<'EOF'
[{"tool_use": {"id": "toolu_w1", "name": "write", "input": {"path": "hello.txt", "content": "hi\n"}}},
 {"text": "made hello"},
 {"text": "Add hello.txt\n\nWrites hello.txt."},
 {"tool_use": {"id": "toolu_w2", "name": "write", "input": {"path": "second.txt", "content": "two\n"}}},
 {"text": "made second"}]
EOF
python3 "$SRC/tests/fixtures/http/messages_server.py" "$ROOT/requests.jsonl" 120 "$ROOT/script.json" > "$ROOT/model.port" &
MODEL_PID=$!
n=0; while [ ! -s "$ROOT/model.port" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done
MPORT=$(head -1 "$ROOT/model.port")
[ -n "$MPORT" ] || fail "stand-in model did not start"

start_serve() {
  ( cd "$ROOT" && exec env -u BOGGART_SERVE_TOKEN HOME="$ROOT/home" BOGGART_HOME="$ROOT/home/.boggart" PATH="$ROOT/bin:$PATH" \
      BOGGART_HEADLESS_POLICY=deny ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL="http://127.0.0.1:$MPORT" \
      "$BIN" serve --socket "$SOCK" --model claude-test-local >> "$ROOT/serve.log" 2>&1 < /dev/null ) &
  SERVE_PID=$!
  n=0; while [ ! -S "$SOCK" ] && [ $n -lt 200 ]; do sleep 0.1; n=$((n+1)); done
  [ -S "$SOCK" ] || fail "serve socket did not appear"
}
start_bmux() {
  tmux -L "$TMUX_L" -f /dev/null new-session -d -s t3 -x 150 -y 42 \
    "env HOME=$ROOT/home BOGGART_HOME=$ROOT/home/.boggart $BIN bmux --socket $SOCK"
  wait_for "Bmux |"
}
start_serve
start_bmux
keys C-b T
wait_for "Bmux | Threads | live"
wait_for "No threads. n opens one."

# new thread
keys n; wait_for "New thread: title"
text "demo"; keys Enter
wait_for "New thread: repository"
text "$ROOT/repo"; keys Enter
wait_for "New thread: base"
keys Enter
wait_for "boggart/demo-"
wait_for "+0 -0"

# prompt it; the write parks as an approval
keys p; wait_for "Prompt demo"
text "write hello"; keys Enter
wait_for "> write hello"
wait_for "approval: write" 30
wait_for "!1"
keys a
wait_for "Approved write"
wait_for "made hello" 30
wait_for "turn done" 30

# the diff panel lists the new file and its hunk
keys Tab
wait_for "[diff:branch]"
wait_for "A hello.txt"
wait_for "+hi"
wait_for "+1 -0"
[ -n "${T3_SHOW:-}" ] && screen

# commit (message, then y), push (y), pull request (blank title, y)
keys c; wait_for "Commit message for boggart/demo-"
text "feat: hello"; keys Enter
wait_for "(y confirms"
keys y
wait_for "Committed " 30
keys P; wait_for "to origin? (y confirms"
keys y
wait_for "Pushed boggart/demo-" 30
BR=$(git -C "$ROOT/origin.git" for-each-ref --format='%(refname:short)' refs/heads/boggart/)
[ -n "$BR" ] || fail "the thread branch did not reach origin"
[ "$(git -C "$ROOT/origin.git" rev-parse main)" = "$(git -C "$ROOT/repo" rev-parse main)" ] || fail "origin main moved"
git -C "$ROOT/origin.git" log -1 --format=%B "$BR" | grep -q "Boggart-Thread: t_" || fail "pushed commit lacks the thread trailer"
keys o; wait_for "Pull request title"
keys Enter; wait_for "open a pull request? (y confirms"
keys y
wait_for "Pull request https://github.com/o/r/pull/7" 30
wait_for "#7"
grep -qx -- "--head" "$ROOT/gh.argv" && grep -qx -- "$BR" "$ROOT/gh.argv" && grep -qx main "$ROOT/gh.argv" \
  || fail "gh argv: $(tr '\n' ' ' < "$ROOT/gh.argv")"
grep -qx "Add hello.txt" "$ROOT/gh.argv" || fail "PR title is not the one the utility model wrote"
[ -n "${T3_SHOW:-}" ] && screen

# restart serve and bmux: the thread, its transcript and its last turn come
# back from the store (BMUX-234); the live feed of the new serve is empty
tmux -L "$TMUX_L" kill-server >/dev/null 2>&1
kill -TERM "$SERVE_PID" >/dev/null 2>&1
n=0; while kill -0 "$SERVE_PID" 2>/dev/null && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done
kill -0 "$SERVE_PID" 2>/dev/null && fail "serve did not stop on SIGTERM"
SERVE_PID=""
start_serve
start_bmux
keys C-b T
wait_for "Bmux | Threads | live"
wait_for "boggart/demo-"
wait_for "#7"
keys Enter
wait_for "> write hello"
wait_for "made hello"
wait_for "tool write hello.txt"
wait_for "turn done"
screen | grep -qF "No turn yet" && fail "the turn pane says No turn yet after a restart"
[ -n "${T3_SHOW:-}" ] && screen

WT=$(ls -d "$ROOT"/home/.boggart/worktrees/*/t_* 2>/dev/null | head -1)
[ -d "$WT" ] || fail "no thread worktree under BOGGART_HOME"

# turn list and revert (BMUX-140, BMUX-145): a second turn, a local commit,
# then back to turn 1 from the turn list
keys Enter; wait_for "[turn]"
keys p; wait_for "Prompt demo"
text "write second"; keys Enter
wait_for "approval: write" 30
keys a
wait_for "made second" 30
[ -f "$WT/second.txt" ] || fail "the second turn did not write second.txt"
# the reply shows before the turn ends: wait for turn 2's checkpoint, or the
# files written below land in it and "turn 2: 1 file" never shows
n=0; until git -C "$WT" rev-parse -q --verify "refs/boggart/$(basename "$WT")/turn-2" >/dev/null || [ $n -ge 200 ]; do
  sleep 0.1; n=$((n+1)); done
git -C "$WT" add -A && git -C "$WT" -c commit.gpgsign=false commit -q -m "local only" || fail "local commit"

# the diff panel's modes (BMUX-192): branch, uncommitted, turn (exact per
# turn, from the checkpoints), commits (one at a time), find, and a turn
# opened from the turn list
echo u > "$WT/u.txt"
keys d; wait_for "[diff:branch]"
wait_for "A second.txt"; wait_for "A u.txt"; wait_for "A hello.txt"
keys m; wait_for "[diff:uncommitted]"
wait_for "uncommitted, against HEAD"
wait_for "A u.txt"
[ -n "${T3_SHOW:-}" ] && screen
screen | grep -qF "second.txt" && fail "uncommitted mode lists a committed file"
keys m; wait_for "[diff:turn]"
wait_for "turn 2: 1 file"
wait_for "A second.txt"
[ -n "${T3_SHOW:-}" ] && screen
screen | grep -qF "hello.txt" && fail "turn 2's diff lists turn 1's file"
keys "<"; wait_for "turn 1: 1 file"
wait_for "A hello.txt"
screen | grep -qF "second.txt" && fail "turn 1's diff lists turn 2's file"
keys ">"; wait_for "turn 2: 1 file"
keys m; wait_for "[diff:commits]"
wait_for "local only: 1 file"
wait_for "[2 of 2, < older > newer]"
wait_for "A second.txt"
keys "<"; wait_for "feat: hello: 1 file"
wait_for "[1 of 2, < older > newer]"
[ -n "${T3_SHOW:-}" ] && screen
wait_for "A hello.txt"
keys "/"; wait_for "Find in diff"
text "+hi"; keys Enter
wait_for "Found in hello.txt  @@"
[ -n "${T3_SHOW:-}" ] && screen
keys m; wait_for "[diff:branch]"
rm_u() { git -C "$WT" clean -fq -- u.txt; }
rm_u
keys t; wait_for "[turns]"
wait_for "current"
keys "["; keys Enter
wait_for "[diff:turn]"
wait_for "turn 1: 1 file"
keys t; wait_for "[turns]"
keys "]"
wait_for "current"
wait_for "R Revert"
keys "["
keys R; wait_for "to turn 1? Files and conversation after it are dropped (y confirms"
keys y; wait_for "unpushed commit would be dropped: type yes" 15
text "yes"; keys Enter
wait_for "Reverted demo to turn 1" 30
[ ! -f "$WT/second.txt" ] || fail "revert left second.txt"
[ "$(cat "$WT/hello.txt")" = "hi" ] || fail "revert lost turn 1's hello.txt"
git -C "$WT" rev-parse --verify -q "refs/boggart/$(basename "$WT")/turn-2" >/dev/null && fail "turn-2 ref survived the revert"
[ -n "${T3_SHOW:-}" ] && screen
keys Tab; wait_for "[turn]"

# remove: a dirty worktree needs a typed yes; anything else keeps it. The
# thread also has a commit no remote has, so after the dirty override bmux
# asks a second time (for force) instead of refusing on 'unpushed'.
git -C "$WT" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
  commit -q --allow-empty -m "local only" || fail "could not make the unpushed commit"
echo scratch > "$WT/scratch.txt"
keys x; wait_for "(worktree removed, branch kept)? (y confirms"
keys y; wait_for "type yes to remove anyway"
text "no"; keys Enter; wait_for "Kept demo"
[ -d "$WT" ] || fail "a refused discard removed the worktree"
keys x; wait_for "(worktree removed, branch kept)? (y confirms"
keys y; wait_for "type yes to remove anyway"
text "yes"; keys Enter; wait_for "Commits on no remote in demo"
text "yes"; keys Enter; wait_for "Removed demo"
wait_for "No threads. n opens one."
[ ! -d "$WT" ] || fail "the worktree survived remove"
git -C "$ROOT/repo" rev-parse --verify -q "refs/heads/$BR" >/dev/null || fail "remove dropped the branch"
# BMUX-139: the discarded file is still readable at the final checkpoint
TID=$(basename "$WT")
[ "$(git -C "$ROOT/repo" show "refs/boggart/$TID/final:scratch.txt")" = scratch ] \
  || fail "the final checkpoint does not hold the discarded file"

# a thread from a ticket (BMUX-167): T lists the tracker's open tickets, /
# filters them, Enter asks for the repository (empty here: bmux restarted and
# the last thread is gone) and opens the thread on t-1-<slug>; the row
# carries the key
cat > "$ROOT/seed.lua" <<'LUA'
if not bog.db then bog.store.open() end
local tc = require("tracker_core")
assert(not tostring(tc.native{ noun = "project", action = "create", key = "T", name = "Test" }):find("^Error"))
assert(not tostring(tc.native{ noun = "task", action = "create", project = "T", title = "Fix the login flow" }):find("^Error"))
assert(not tostring(tc.native{ noun = "criteria", action = "add", key = "T-1", text = "login opens the form" }):find("^Error"))
assert(not tostring(tc.native{ noun = "task", action = "create", project = "T", title = "Other ticket" }):find("^Error"))
LUA
( cd "$ROOT" && env HOME="$ROOT/home" BOGGART_HOME="$ROOT/home/.boggart" "$BIN" --eval "$ROOT/seed.lua" < /dev/null ) \
  >> "$ROOT/seed.log" 2>&1 || fail "could not seed the tracker: $(cat "$ROOT/seed.log")"
keys T; wait_for "Start a thread from a ticket"
wait_for "T-1        open        Fix the login flow"
wait_for "T-2        open        Other ticket"
keys "/"; wait_for "Tickets: title contains"
text "login"; keys Enter
wait_for "/login"
screen | grep -qF "Other ticket" && fail "the ticket filter kept a ticket that does not match"
keys Enter; wait_for "Thread for T-1: repository"
text "$ROOT/repo"; keys Enter
wait_for "t-1-fix-the-login-flow" 30
wait_for "T-1 +0 -0" 30
git -C "$ROOT/repo" rev-parse --verify -q refs/heads/t-1-fix-the-login-flow >/dev/null || fail "no t-1 branch"
[ -n "${T3_SHOW:-}" ] && screen

# s on the thread row: its terminal (BMUX-203), a server terminal whose shell
# starts in the thread's worktree; a second s focuses it rather than opening
# another
keys s; wait_for "[read-only]" 20
keys C-b c; wait_for "[controlling]"
text 'echo "WT:$(git branch --show-current) PANE:${BOGGART_PANE_ID:+yes}"'; keys Enter
wait_for "WT:t-1-fix-the-login-flow PANE:yes"
keys C-b T; wait_for "Bmux | Threads | live"
wait_for "s Terminal"
keys s; wait_for "WT:t-1-fix-the-login-flow PANE:yes"
nterm=$(curl -s --unix-socket "$SOCK" "http://localhost/threads?view=all" | grep -o '"id":"term-' | wc -l | tr -d ' ')
[ "$nterm" = 1 ] || fail "s twice left $nterm terminals on the thread"
keys C-b T; wait_for "Bmux | Threads | live"

# close Threads, detach
keys q; wait_for "Ctrl-B commands"
keys C-b q
n=0; while tmux -L "$TMUX_L" has-session -t t3 2>/dev/null && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done
echo "bmux_threads_tmux: ok ($BR)"
