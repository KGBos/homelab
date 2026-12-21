# Contributing

Run `bash scripts/test` from the repository root before pushing. The
[CI workflow](.github/workflows/ci.yaml) runs the same suite on pull requests.

## Review and merge

Draft and ready pull requests are both eligible for review.

1. Spotter approves the current head commit. A request for changes blocks
   approval until Spotter reviews the updated head. Harbour checks that
   required CI passed on that same commit.
2. Harbour records the head SHA, Spotter's approval and the required-check
   results, and confirms the record still matches the current head.
3. Before merging, check GitHub's merge box for any outstanding requirements.
   After merging, Harbour records the merge SHA and the post-merge test state.

The [auto-merge workflow](.github/workflows/auto-merge.yaml) can arm squash
auto-merge when a same-repository PR is opened or reopened as ready, or
marked ready. An armed PR can merge as soon as GitHub's rules pass, including
when an approval clears the last rule. GitHub does not check Harbour's merge
record. If the record is still pending, disable auto-merge before the last
required check or approval clears. Coordinate the record and approval before
clearing that gate.

Disable auto-merge on a ready PR before pushing changes if it is armed. If
the head has already changed, disable it promptly if still enabled. Repeat
the approval, CI and merge-record checks for the new head.

For Leon-authored PRs, Harbour records Leon's ready action as owner sign-off.
Check code-owner review separately. If GitHub still requires it, keep the
merge blocked until Leon confirms a path that satisfies branch protection.

### GitHub requirements

The `Protect master` rules require the `test` check, at least one approval,
code-owner review for paths covered by [CODEOWNERS](.github/CODEOWNERS), and
resolved review threads. A push dismisses stale approvals. The rules also
require linear history and block branch deletion and non-fast-forward pushes.

### Post-merge test

`.github/workflows/ci.yaml` runs `bash scripts/test` on pushes to `master`
as well as on PRs, and the required test should also run on the merge
commit after landing. It does not reliably do so today: squash merges
armed by auto-merge are performed with the workflow token, and pushes made
by that token do not trigger a new CI run (for example merge commits
`19a25fd`, `d166268` and `e87c683` have no `test` check-run, while direct
pushes do). Making the test run per merge commit needs a token decision by
the owner (for example a GitHub App token for the enable step); that change
is not drafted here. Until then the merge record must state plainly whether
the post-merge test ran on the merge commit or is pending or blocked.

## Maintainer coordination

- A task waiting over 5 minutes states its wait reason, expected length,
  and resume trigger in its first line, so a deliberate wait never looks stuck.
- One live change at a time.
- Ask the owning seat before cancelling a running task.
- Verify current head, code, issue, and open PRs before creating anything.
- Seat names and titles in this section are frozen; they change only when
  the behaviour they name changes.
