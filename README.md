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

### Deploy on demand

Actions → Deploy → Run workflow → pick an app (or `all`). The run executes on
the self-hosted runner on the VPS, pulls Core to current master, then runs
`sudo scripts/deploy <app>` on Core over Tailscale SSH. Auto-deploy still runs
every 5 minutes; the button is for redeploying now or deploying the manual apps
(qbittorrent, stirling-pdf, vaultwarden). If a run reports the mutator lock
held, another deploy is in progress; wait a few minutes and run it again.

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
| `scripts/` | `deploy`, `reconcile`, `status`, `stop`, `rollback`, `diff`, `serve`, `new`, `retire`, `backup`, `seed-kuma`, `test` |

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
