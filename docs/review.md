# `boggart review`: a pull request reviewed on GitHub

`boggart review <pr>` reads a GitHub pull request, asks a model for findings
and posts them as one review: a finding on a changed line is a line comment on
that line, everything else goes in the review's body. Code: `lua/prreview.lua`.
Test: `tests/review_cmd.lua` (ctest `review_cmd`).

```sh
boggart review 123                 # review PR 123 of the current clone and post
boggart review 123 --dry-run       # review and print; post nothing
boggart review <url> --json        # print the review artifact as JSON
boggart review 123 --model strong  # a model or preset other than the current one
boggart review 123 --team eng      # also share the review with team eng (see below)
boggart review 123 --swarm         # one reviewer per lens, each finding checked (see below)
```

It needs `gh` signed in (or `GH_TOKEN` set) and a clone of the repository as
the current directory. `BOGGART_GH` names another gh binary.

## What it does

1. `gh pr view` gives the PR's number, URL, base branch, title and description.
2. `git fetch <remote>` (default `origin`) brings the base branch and
   `refs/pull/N/head` into `refs/boggart/review/N/{base,head}`. No local
   branch is created or moved, so a PR from a fork works the same way.
3. A detached worktree at the fetched head. The review reads the PR's own
   standards files (`CONTRIBUTING.md`, `CODING_STANDARDS.md`, `AGENTS.md`,
   `CLAUDE.md`, `CONTEXT.md`) from there, never from the caller's checkout.
4. The diff from the merge-base to the head goes to the model with each line
   numbered as it is in the new file, so the line a finding names is the line
   the model read. The PR's text is the author's: the prompt says to treat it
   as data.
5. The model answers JSON: `file`, `line`, `severity`
   (`critical|high|medium|low|nit`), `title`, `body`, and optionally `fix` and
   `replacement` (the new text of that one line, posted as a GitHub
   suggestion). Findings are sorted by severity and cut to `--max-findings`
   (default 30).
6. A finding on an added line becomes a line comment. A finding on a context
   line, in a file the PR does not touch or with no line goes in the review
   body. Nothing is dropped, and GitHub never refuses the review because a
   comment sits outside the diff.
7. The review artifact is written (`--out FILE`, default
   `<data dir>/reviews/<owner>-<repo>-pr<N>-<sha>.json`). It is
   `{kind = "boggart.review", version = 1, pr, model, at, summary, findings}`
   and each finding carries its `placement` (`line` or `body`). The review
   that is posted is rendered from the artifact, so someone reading the
   artifact sees the same findings as the PR.
   With `--team TEAM` the same artifact is also written as a moot `review`
   artifact, id `<owner>-<repo>-pr<N>-<sha12>`, into the caller's
   `.boggart/team/TEAM/review/` ([moot](moot.md); `_private` keeps it to its
   author). Committed and pulled, it lets a teammate read exactly the findings
   the PR shows; `boggart team artifacts` lists it.
8. One `POST repos/<owner>/<repo>/pulls/N/reviews` with event `COMMENT` on the
   reviewed commit. A bot review never approves or requests changes.
9. Follow-ups. Each line comment carries a hidden key for its finding (a hash
   of the file and the title, not the line, so it survives lines moving).
   Before posting, the PR's line comments are read (every page); after
   posting, each earlier boggart comment on another commit whose finding this
   review no longer makes gets one reply, "boggart review of <sha> no longer
   finds this". A comment already answered is not answered again. A failure
   here is reported (`followup_error`) and does not undo the review.

## The swarm

`--swarm` replaces the single pass of step 4 with one reviewer per lens:
`correctness`, `security`, `performance` and `standards`, each told to stay in
its area. `--lenses correctness,security` picks some. Every lens must answer:
a lens that fails fails the review and nothing is posted, because a review
missing one area would read as clean.

The answers are merged: two reviewers on the same line are one finding, the
more severe wording kept, and `lens` names both (`correctness,security`).
After the cut to `--max-findings`, each finding goes to a checker whose job is
to refute it, with that file's diff. A refuted finding is kept in the
artifact's `refuted` list with the checker's reason and is not posted. A
checker that gives no verdict leaves the finding in, marked
`verdict = "unverified"`, and the comment says it was not checked. The
review's body says which lenses ran and how many findings were refuted.

`--no-verify` runs the swarm without the check; `--verify` adds the check to
a single pass. The reviewers run one after another, so a swarm review costs
one model call per lens plus one per finding kept.

The worktree and the fetched refs are removed on every exit, including errors.
Exit status: 0 reviewed, 1 an error (nothing posted), 2 a usage error.

## In CI

[`examples/ci/boggart.yml`](../examples/ci/boggart.yml) is one workflow file
that runs `boggart review` on each pull request and
[`boggart build`](build.md) on each issue labelled `boggart-build`. Copy it to
`.github/workflows/`, then set the secret `ANTHROPIC_API_KEY` and the variables
`BOGGART_VERSION` (a release tag) and `BOGGART_VERIFY` (the command a build
must pass).

Each job is ephemeral: it installs the released static binary, checks its
SHA-256, and starts with an empty data directory. The review records
(`<data dir>/reviews/`) are uploaded as the artifact `boggart-review-<PR>` and
restored at the start of the next run on that PR, so they add up; a build's
journals do the same as `boggart-build-<issue>`. A pull request from a fork
gets no secrets, so it is not reviewed. The ctest `ci_home` checks that the
file's commands and options are ones this Boggart has.

## On a running serve

`boggart serve` can start a review for each pull request GitHub reports to it
by webhook, in a clone it already has. See
[control-surfaces.md](control-surfaces.md#33-the-inbound-control-plane--c-transport--lua-routes),
"A webhook that starts `boggart review` or `boggart build`".

## Not built yet

- A review of a later push replies under the comments it no longer makes but
  does not mark their threads resolved (that is GitHub's GraphQL
  `resolveReviewThread`, not called).
- There is no packaged GitHub Action (`uses: ...`) yet: the workflow file
  installs and runs the binary itself.
