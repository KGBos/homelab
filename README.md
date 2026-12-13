# homelab

The apps, deploy tooling and backups for **Core**, the Debian host that runs
the homelab. Core checks this repository out at `/srv/homelab/infra` and runs
straight from it.

## How a change reaches Core

1. Open a draft pull request. CI runs `bash scripts/test` on GitHub-hosted runners.
2. Follow the [merge checklist](#the-one-merge-path-in-order) before merging to
   `master`.
3. Core's `homelab-git-pull.timer` checks `origin/master` every 5 minutes,
   fast-forwards the checkout and sends one ntfy message per merge pulled.
4. Apps deploy with Ansible, after a preview:
   [`ansible/README.md`](ansible/README.md#core-apps). Merging alone does not
   change a running app.

### The one merge path, in order

1. While the PR is a draft, Spotter approves its exact head and Harbour checks
   that the required GitHub checks passed on that SHA. A request for changes
   blocks the checklist until Spotter approves the updated head.
2. Harbour posts the merge record before anyone marks the PR ready. It records
   the head SHA, Spotter's approval, and the required-check results. Harbour
   confirms that the record still matches the current PR head.
3. Leon marks the PR ready after those checks. For a same-repository PR,
   `.github/workflows/auto-merge.yaml` can enable squash auto-merge as soon as
   the ready event fires. The workflow also runs when a non-draft PR is opened
   or reopened, so keep it in draft until the record is complete.
4. GitHub allows the merge once `Protect master` is satisfied. Check the PR
   merge box for any outstanding required reviews, including code-owner
   review for paths covered by `.github/CODEOWNERS`. After the merge, Harbour
   records the merge SHA and its post-merge test state.

If the head needs to change after the PR is ready, disable auto-merge and
return the PR to draft before pushing. If it has already changed, disable
auto-merge immediately if it is still enabled, then return it to draft.
Repeat the approval, CI, and merge-record checks on the new SHA before marking
it ready again.

For Leon-authored PRs, Harbour records Leon's ready action as owner sign-off
in the merge record. Honour GitHub's code-owner review requirement separately.
If GitHub still shows a required code-owner review on a Leon-authored PR, keep
the merge blocked until Leon confirms a path that satisfies branch protection.
Spotter's approval, the merge record, and green required checks still apply.

### Required checks (read from the ruleset API, 2026-12-13)

Ruleset "Protect master" (id 28347404, active), read 2026-12-13:

- Required status check: `test`.
- Pull request rule: at least 1 approval, code-owner review required,
  review threads resolved, stale approvals dismissed on push.
- Deletion blocked, linear history required, non-fast-forward blocked.

GitHub's handling of required code-owner review when Leon authors a PR is
unverified. The PR merge box shows whether GitHub still requires that review.
The `Analyze` checks appear outside the required list.

### Post-merge test: known blocker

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

### Work discipline

- A task waiting over 5 minutes states its wait reason, expected length,
  and resume trigger in its first line, so a deliberate wait never looks stuck.
- One live change at a time.
- Ask the owning seat before cancelling a running task.
- Verify current head, code, issue, and open PRs before creating anything.
- Seat names and titles in this section are frozen; they change only when
  the behaviour they name changes.

To update Core's checkout without waiting for the next tick, see
"Deploy now" in [`hosts/core/systemd/README.md`](hosts/core/systemd/README.md).
To stop Core pulling merges during risky host work, run
`sudo systemctl stop homelab-git-pull.timer` and start it again afterwards.

`unattended-upgrades` on Core covers Debian and Tailscale updates once the
one-time install in [`hosts/core/README.md`](hosts/core/README.md#updates) has
been run. The earlier custom
host-maintenance code was removed
([#61](https://github.com/KGBos/homelab/issues/61)) and remains in Git history.

Data safety comes from the nightly Kopia snapshots to Nexus and restore tests,
not from deploys. Before a risky update, run `scripts/backup run` by hand.

## Layout

| Path | What it holds |
| --- | --- |
| `apps/<app>/` | `compose.yaml`, config and `APP.md` (the app's contract) |
| `config/` | App rosters: managed, stateful, retired; dashboard/monitor intent; Kopia vault sources |
| `hosts/core/` | Firewall, Samba, Docker, apt sources, Tailscale services, systemd units |
| `hosts/nexus/kopia-server-start` | Starts the Kopia repository server on Nexus |
| `hosts/nexus/storage-dropout-watch/` | External-storage watcher on Nexus; see [`hosts/nexus/README.md`](hosts/nexus/README.md) |
| `ansible/` | Core's system settings and apps, and a Nexus trial; see [`ansible/README.md`](ansible/README.md) |
| `backups/` | Backup and restore payloads, restore runbooks and drill records |
| `scripts/` | `deploy`, `reconcile`, `status`, `stop`, `rollback`, `diff`, `serve`, `new`, `retire`, `backup`, `seed-kuma`, `test` |

## Common commands (on Core, from `/srv/homelab/infra`)

```bash
scripts/status                       # health of every managed app
scripts/reconcile --check            # does Core match the repo?
scripts/rollback <app> --to <commit> # roll one app back
scripts/backup status                # newest backup stamp
```

Restore: [`backups/RESTORE.md`](backups/RESTORE.md).

Retired and parked apps, older docs and the full history live in the
read-only archive, `KGBos/homelab-infra`.
