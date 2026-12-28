#!/bin/sh
# fake_gh.sh -- a stand-in for the gh CLI in the thread PR tests
# (tests/thread_pr.lua, tests/thread_pr_routes.lua). State lives in
# $FAKEGH_DIR: every call is appended to calls.log; `pr view` prints
# view.json (exit code from view.exit when present); `pr create` prints
# create.url (default a pull/7 URL); `pr merge` appends its arguments to
# merge.log and, unless merge.fail exists (printed, exit 1), turns OPEN into
# MERGED in view.json (merge.queue, when present, leaves it OPEN as a merge
# queue does, and when it is not empty also makes the next `pr view` fail);
# `run view` prints runlog.txt; `issue view` prints
# issue.json (exit code from issue.exit when present; tests/thread_from_issue.lua).
# view.sleep (seconds) makes `pr view` slow, to show the serve keeps answering
# meanwhile. `pr comment` appends its arguments to comment.log and prints a
# comment URL; `api` prints inline.json for a GET of a PR's line comments, and
# for a POST (a reply) appends its arguments to reply.log and prints a reply
# object (tests/thread_pr.lua, BMUX-333). A POST to a PR's /reviews appends
# its arguments to review.log, copies its --input file to review.N.json and
# prints a review object (tests/review_cmd.lua, BTEAM-13). When view.sh
# exists, `pr view` runs it instead of printing view.json, so a test can answer
# from live state (tests/build_cmd.lua: the checks of whatever head was
# pushed); `pr create` appends its arguments to create.log, one call per line,
# and fails printing create.fail when that exists.
D="${FAKEGH_DIR:?FAKEGH_DIR is not set}"
echo "$*" >> "$D/calls.log"
case "$1 $2" in
  "pr view")
    if [ -f "$D/view.sleep" ]; then sleep "$(cat "$D/view.sleep")"; fi
    if [ -f "$D/view.sh" ]; then sh "$D/view.sh"; exit $?; fi
    cat "$D/view.json"
    if [ -f "$D/view.exit" ]; then exit "$(cat "$D/view.exit")"; fi
    ;;
  "pr create")
    printf '%s\n' "$*" | tr '\n' ' ' >> "$D/create.log"; echo >> "$D/create.log"
    if [ -f "$D/create.fail" ]; then cat "$D/create.fail"; exit 1; fi
    if [ -f "$D/create.url" ]; then cat "$D/create.url"; else echo "https://github.com/o/r/pull/7"; fi
    ;;
  "pr merge")
    echo "$*" >> "$D/merge.log"
    if [ -f "$D/merge.fail" ]; then cat "$D/merge.fail"; exit 1; fi
    if [ -f "$D/merge.queue" ]; then
      if [ -s "$D/merge.queue" ]; then echo 1 > "$D/view.exit"; fi
      exit 0
    fi
    sed 's/"OPEN"/"MERGED"/' "$D/view.json" > "$D/view.tmp" && mv "$D/view.tmp" "$D/view.json"
    ;;
  "pr comment")
    printf '%s\n' "$*" >> "$D/comment.log"
    echo "https://github.com/o/r/pull/7#issuecomment-900"
    ;;
  "api "*)
    case "$*" in
      *"--method POST"*"/reviews"*)
        printf '%s\n' "$*" >> "$D/review.log"
        n=$(wc -l < "$D/review.log" | tr -d ' ')
        input=""; prev=""
        for a in "$@"; do
          if [ "$prev" = "--input" ]; then input="$a"; fi
          prev="$a"
        done
        if [ -n "$input" ]; then cp "$input" "$D/review.$n.json"; fi
        echo '{"id": 950, "html_url": "https://github.com/o/r/pull/7#pullrequestreview-950"}'
        ;;
      *"--method POST"*)
        printf '%s\n' "$*" >> "$D/reply.log"
        echo '{"id": 901, "html_url": "https://github.com/o/r/pull/7#discussion_r901"}'
        ;;
      *)
        if [ -f "$D/inline.json" ]; then cat "$D/inline.json"; else echo '[]'; fi
        ;;
    esac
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
