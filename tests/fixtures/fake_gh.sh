#!/bin/sh
# fake_gh.sh -- a stand-in for the gh CLI in the thread PR tests
# (tests/thread_pr.lua, tests/thread_pr_routes.lua). State lives in
# $FAKEGH_DIR: every call is appended to calls.log; `pr view` prints
# view.json (exit code from view.exit when present); `pr create` prints
# create.url (default a pull/7 URL); `pr merge` appends its arguments to
# merge.log and, unless merge.fail exists (printed, exit 1), turns OPEN into
# MERGED in view.json; `run view` prints runlog.txt; `issue view` prints
# issue.json (exit code from issue.exit when present; tests/thread_from_issue.lua).
# view.sleep (seconds) makes `pr view` slow, to show the serve keeps answering
# meanwhile.
D="${FAKEGH_DIR:?FAKEGH_DIR is not set}"
echo "$*" >> "$D/calls.log"
case "$1 $2" in
  "pr view")
    if [ -f "$D/view.sleep" ]; then sleep "$(cat "$D/view.sleep")"; fi
    cat "$D/view.json"
    if [ -f "$D/view.exit" ]; then exit "$(cat "$D/view.exit")"; fi
    ;;
  "pr create")
    if [ -f "$D/create.url" ]; then cat "$D/create.url"; else echo "https://github.com/o/r/pull/7"; fi
    ;;
  "pr merge")
    echo "$*" >> "$D/merge.log"
    if [ -f "$D/merge.fail" ]; then cat "$D/merge.fail"; exit 1; fi
    sed 's/"OPEN"/"MERGED"/' "$D/view.json" > "$D/view.tmp" && mv "$D/view.tmp" "$D/view.json"
    ;;
  "run view")
    cat "$D/runlog.txt"
    ;;
  "issue view")
    cat "$D/issue.json"
    if [ -f "$D/issue.exit" ]; then exit "$(cat "$D/issue.exit")"; fi
    ;;
  *)
    echo "fake gh: unknown command: $*" >&2
    exit 1
    ;;
esac
