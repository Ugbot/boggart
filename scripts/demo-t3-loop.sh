#!/bin/sh
# scripts/demo-t3-loop.sh -- run the whole thread loop against a boggart binary.
#
#   scripts/demo-t3-loop.sh [path/to/boggart]
#
# Default binary: ~/.local/opt/boggart/current/bin/boggart. Runs the steps of
# tests/t3_loop_e2e.lua with that binary, all through the threads/1 API of
# `boggart serve` on a unix socket: temp repo + bare remote, POST /threads
# (managed worktree), one scripted turn against
# tests/fixtures/http/messages_server.py, the parked write approved after
# reading its hunk, diff, commit, push, a serve restart, removal. It prints one
# line per step: 'ok', 'SKIP <step>: blocked by <ticket>' for a step this build
# cannot do yet (a release without /threads skips the thread steps), or FAIL.
# No model is called: the stand-in server plays a fixed script.
#
# Everything lives in a private /tmp/gd-demo-N (mode 0700): HOME, BOGGART_HOME,
# the repo, the remote and the serve socket. On exit the stand-in server and
# serve are stopped and the directory goes to ~/.Trash (removed when there is
# no Trash). Exits non-zero when a step fails or a process outlives the demo.
set -u

real_home=${HOME:-}
bin=${1:-$real_home/.local/opt/boggart/current/bin/boggart}
here=$(cd "$(dirname "$0")/.." && pwd)
test_file=$here/tests/t3_loop_e2e.lua

if [ ! -x "$bin" ]; then
  echo "demo-t3-loop: no boggart binary at $bin (pass one as the first argument)" >&2
  exit 2
fi
for need in git python3; do
  command -v "$need" >/dev/null 2>&1 || { echo "demo-t3-loop: needs $need" >&2; exit 2; }
done

n=$$
dir=/tmp/gd-demo-$n
while [ -e "$dir" ]; do n=$((n + 1)); dir=/tmp/gd-demo-$n; done
mkdir -m 700 "$dir" || exit 2

stop_all() {
  # The stand-in server and serve both carry a path under the demo directory in
  # their argv. Match "$dir/" so /tmp/gd-demo-12 never matches gd-demo-120's.
  pkill -TERM -f "$dir/" 2>/dev/null
  i=0
  while pgrep -f "$dir/" >/dev/null 2>&1 && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  pkill -KILL -f "$dir/" 2>/dev/null
  return 0
}
cleanup() {
  stop_all
  if [ -d "$dir" ]; then
    if [ -n "$real_home" ] && [ -d "$real_home/.Trash" ]; then
      mv "$dir" "$real_home/.Trash/gd-demo-$n-$(date +%s)" 2>/dev/null || rm -rf "$dir"
    else
      rm -rf "$dir"
    fi
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

echo "demo-t3-loop: $bin in $dir"
cd "$here" || exit 2
env HOME="$dir/h" BOGGART_HOME="$dir/h/.boggart" T3_E2E_ROOT="$dir" BOGGART_TEST_BIN="$bin" \
  "$bin" --eval "$test_file"
status=$?

# The test stops what it started; anything still here is a leak (the trap
# still kills it).
sleep 0.2
if pgrep -f "$dir/" >/dev/null 2>&1; then
  echo "demo-t3-loop: processes outlived the demo:" >&2
  pgrep -fl "$dir/" >&2
  [ $status -eq 0 ] && status=1
fi
[ $status -eq 0 ] && echo "demo-t3-loop: ok, no processes left"
exit $status
