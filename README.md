# homelab

The apps, deploy tooling and backups for **Core**, the Debian host that runs
the homelab. Core checks this repository out at `/srv/homelab/infra` and runs
straight from it.

## How a change reaches Core

1. Open a pull request. CI runs `bash scripts/test` on GitHub-hosted runners.
2. Merge to `master`.
3. Every 5 minutes `homelab-git-pull.timer` fast-forwards Core's checkout and
   runs `scripts/reconcile --auto`, which deploys the apps listed in
   `config/auto-deploy-apps.txt` whose inputs changed. Other apps deploy by
   hand: `sudo scripts/deploy <app>`.

### Deploy button

Actions → Deploy → Run workflow (on `master`). The **plan** job lists the
commits, apps and image versions that changed since the last button deploy,
with a compare link. Nothing touches Core until you approve the **apply** job
(the `production` environment). It then runs `scripts/update <sha>` on Core
over Tailscale: a fast-forward to exactly that commit, then `scripts/reconcile
--auto` for the range. qbittorrent and stirling-pdf still deploy by hand.

`scripts/update` is then the only thing that moves Core's checkout. It writes
the range to `/srv/homelab/runtime/git-pull-reconcile-pending` before the
fast-forward and clears it only after reconcile succeeds, so pressing the button
again after a failure retries that range. It refuses to run while
`homelab-git-pull.timer` is active.

Cutover from the timer (once, on Core):

1. Check the timer is idle and its last run succeeded:
   `systemctl status homelab-git-pull.service`. A range it left pending is
   picked up by the first button run; any other leftover state is not.
2. Stop it from moving the checkout:
   `sudo systemctl disable --now homelab-git-pull.timer`, then remove
   `/etc/systemd/system/homelab-git-pull.service.d/auto-deploy.conf` and
   `sudo systemctl daemon-reload`.
3. Run the button. Core's current HEAD is the baseline: everything up to it was
   deployed by the timer, and the run reconciles HEAD up to the approved commit.

Break-glass without GitHub: `sudo -n -u <checkout owner> scripts/update <sha>`
on Core. To go back to the timer, re-enable it; it reads the same pending file.

Data safety comes from the nightly Kopia snapshots to Nexus and restore tests,
not from deploys. Before a risky merge, run `scripts/backup run` by hand.

## Layout

| Path | What it holds |
| --- | --- |
| `apps/<app>/` | `compose.yaml`, config and `APP.md` (the app's contract) |
| `config/` | App rosters: managed, auto-deploy, stateful, retired; dashboard/monitor intent; Kopia vault sources |
| `hosts/core/` | Firewall, Samba, Docker, apt sources, Tailscale services, systemd units |
| `hosts/nexus/kopia-server-start` | Starts the Kopia repository server on Nexus |
| `backups/` | Backup and restore payloads, restore runbooks and drill records |
| `scripts/` | `deploy`, `update`, `reconcile`, `status`, `stop`, `rollback`, `diff`, `serve`, `new`, `retire`, `backup`, `seed-kuma`, `test` |

## Common commands (on Core, from `/srv/homelab/infra`)

```bash
scripts/status                       # health of every managed app
scripts/reconcile --check            # does Core match the repo?
sudo scripts/deploy <app>            # deploy one app
scripts/rollback <app> --to <commit> # roll one app back
scripts/backup status                # newest backup stamp
```

Restore: [`backups/RESTORE.md`](backups/RESTORE.md).

Retired and parked apps, older docs and the full history live in the
read-only archive, `KGBos/homelab-infra`.
