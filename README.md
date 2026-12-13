# homelab

The apps, deploy tooling and backups for **Core**, the Debian host that runs
the homelab. Core checks this repository out at `/srv/homelab/infra` and runs
straight from it.

## How a change reaches Core

1. Open a pull request. CI runs `bash scripts/test` on GitHub-hosted runners.
2. Merge to `master`. `.github/workflows/auto-merge.yaml` turns on auto-merge
   for every non-draft PR, so it squash-merges once approved with `test` green.
   Paths listed in `.github/CODEOWNERS` (hosts, deploy scripts, config,
   backups, workflows) also need the owner's approval, enforced by the
   "Require review from Code Owners" rule on `master`.
3. Core's `homelab-git-pull.timer` checks `origin/master` every 5 minutes,
   fast-forwards the checkout and sends one ntfy message per merge pulled.
4. Apps deploy with Ansible, after a preview:
   [`ansible/README.md`](ansible/README.md#core-apps). Merging alone does not
   change a running app.

### The one merge path, in order

1. Spotter approves the exact head. A request-changes blocks the path until a
   new head is approved. No approval carries over to a different head.
2. Harbour flips the PR ready and posts the merge record. The merge record
   is mandatory and states the exact head SHA, Spotter's approval, and the
   required-check results on that head; once merged, Harbour completes it
   with whether the post-merge test ran on the merge commit (item 4).
3. The enable check arms: `.github/workflows/auto-merge.yaml` enables squash
   auto-merge on a non-draft PR.
4. Merge, once the `Protect master` ruleset is satisfied.

Owner exception, for PRs authored by Leon (the code owner, `@KGBos` in
`.github/CODEOWNERS`): Leon's ready flip is recorded in the merge record as
the code-owner approval, because author and code owner are the same person.
Spotter's exact-head approval (a request-changes still blocks), Harbour's
merge record, and green required checks remain mandatory. The platform
mechanism behind this for owner-authored PRs is unverified (see required
checks below); this wording does not change any GitHub setting.

### Required checks (read from the ruleset API, 2026-12-13)

Ruleset "Protect master" (id 28347404, active), read 2026-12-13:

- Required status check: `test`.
- Pull request rule: at least 1 approval, code-owner review required,
  review threads resolved, stale approvals dismissed on push.
- Deletion blocked, linear history required, non-fast-forward blocked.

Unknown remainder: how code-owner review is satisfied in practice for
owner-authored PRs (an author cannot approve their own PR in the GitHub UI)
is unverified from API evidence. The `Analyze` checks run on push but are
not in this required list.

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
