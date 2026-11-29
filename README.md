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

While the auto-deploy drop-in is installed the timer usually gets there first
and the button finds nothing to do. Remove the drop-in to make the button the
only path. Break-glass without GitHub:
`sudo -n -u <checkout owner> scripts/update <sha>` on Core.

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
